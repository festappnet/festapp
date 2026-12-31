import assert from "node:assert/strict";
import { execFileSync,spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { createServer,request } from "node:http";
import { mkdtemp,readFile,realpath,rm,stat,writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";

import { compare } from "../../../automation/security-monitoring/compare-snapshots.mjs";
import { createArchive } from "../../../automation/security-monitoring/archive.mjs";
import { collector } from "../../../automation/security-monitoring/collector.mjs";
import { authenticatedDenial,createDenialRelay } from "../../../automation/security-monitoring/db-log.mjs";
import { database } from "../../../automation/security-monitoring/db.mjs";
import { acknowledge,deliver,readIncident } from "../../../automation/security-monitoring/delivery.mjs";
import { listenRelayBroker,relayDatabase } from "../../../automation/security-monitoring/relay-broker.mjs";
import { post,sendAuth,sendOutbox,sourceStatements } from "../../../automation/security-monitoring/sender.mjs";
import { createMonitoringHeartbeat,inspectCollector } from "../../../automation/security-monitoring/watchdog.mjs";

const sqlDir = new URL("../../../automation/security-monitoring/",import.meta.url);
const fixtureEnvironment = "fixture";
const writers = [
  { token:randomUUID(),organization:"11",environment:fixtureEnvironment,source:"app-11",kinds:["permission_changed","export_page","auth","export_denied"] },
  { token:randomUUID(),organization:"22",environment:fixtureEnvironment,source:"app-22",kinds:["permission_changed","export_page","auth","export_denied"] },
];
const operator = { token:randomUUID(),environment:fixtureEnvironment,organization:"11",operator:"fixture-oncall" };
const otherOperator = { ...operator,token:randomUUID(),organization:"22",operator:"fixture-other" };
const observer = { ...operator,token:randomUUID() };
const psql = (dsn,args = [],input) => execFileSync("psql",["-XqAt","-v","ON_ERROR_STOP=1","-d",dsn,...args],{
  input,encoding:"utf8",stdio:["pipe","pipe","pipe"],
});
const value = (sql) => `SELECT to_jsonb((${sql}));`;
const ownedProject = process.env.FESTAPP_LOCAL_DB_PROJECT_ID;
const sourceURL = process.env.DATABASE_URL;
const adminURL = process.env.FESTAPP_TEST_ADMIN_DATABASE_URL;
function proveOwnership() {
  assert.ok(ownedProject && /^[a-z0-9][a-z0-9-]+$/.test(ownedProject),"owned workspace required");
  for (const dsn of [sourceURL,adminURL]) {
    const url = new URL(dsn);
    assert.equal(url.hostname,"127.0.0.1");
    assert.equal(url.port,process.env.FESTAPP_LOCAL_DB_PORT);
    assert.equal(psql(dsn,[],"SELECT project FROM festapp_test_support.disposable_environment;").trim(),ownedProject);
  }
}
function createDatabase(t, suffix) {
  proveOwnership();
  const name = `sec_${randomUUID().replaceAll("-","").slice(0,12)}_${suffix}`;
  psql(adminURL,[],`CREATE DATABASE ${name};`);
  t.after(() => psql(adminURL,[],`DROP DATABASE ${name};`));
  const url = new URL(adminURL);
  url.pathname = `/${name}`;
  return url.href;
}
async function listen(t, server) {
  await new Promise((resolve,reject) => {
    server.once("error",reject);
    server.listen(0,"127.0.0.1",resolve);
  });
  t.after(() => server.listening && new Promise((resolve) => server.close(resolve)));
  return `http://127.0.0.1:${server.address().port}`;
}
function setupStore(dsn) {
  for (const name of ["store","rules","watchdog","maintenance"]) {
    psql(dsn,["-f",new URL(`${name}.sql`,sqlDir).pathname]);
  }
  return database(dsn,{ fixtureDiagnostics:(data) => process.stderr.write(data) });
}
function provisionStoreRoles(t,dsn) {
  const name = `secdb_${randomUUID().replaceAll("-","").slice(0,12)}`;
  const maintenance = name+"_retention";
  const password = randomUUID();
  psql(adminURL,[],`CREATE ROLE ${name} LOGIN NOINHERIT PASSWORD '${password}';
    CREATE ROLE ${maintenance} LOGIN NOINHERIT PASSWORD '${password}';`);
  t.after(() => psql(adminURL,[],`DROP ROLE ${name},${maintenance};`));
  psql(dsn,["-v",`runtime=${name}`,"-v",`retention=${maintenance}`,"-f",new URL("runtime-grants.sql",sqlDir).pathname]);
  const connect = (role) => {
    const url = new URL(dsn);
    url.username=role;
    url.password=password;
    return database(url.href,{ fixtureDiagnostics:(data) => process.stderr.write(data) });
  };
  return { runtime:connect(name),retention:connect(maintenance) };
}
function operatorRequest(origin,path,who,method="GET") {
  return fetch(origin+path,{ method,headers:{ Authorization:`Bearer ${who.token}` } });
}

test("isolated collector persists replay, rules, incidents, critical receipts, recovery and retention",async (t) => {
  const dsn = createDatabase(t,"collector");
  const db = setupStore(dsn);
  const watchDSN = createDatabase(t,"watch");
  const watch = setupStore(watchDSN);
  const { runtime,retention } = provisionStoreRoles(t,dsn);
  const { runtime:watchRuntime } = provisionStoreRoles(t,watchDSN);
  const broken = new URL(dsn);
  broken.pathname += "_absent";
  const config = { writers,observers:[observer],operators:[operator,otherOperator],acknowledge,readIncident };
  let storage = runtime;
  let archiveBlocked = false;
  const archive = async () => { if (archiveBlocked) throw new Error("archive_readback_unavailable"); };
  let server = collector({ ...config,db:(...args) => storage(...args),archive });
  let origin = await listen(t,server);
  const timeline = Math.floor(Date.now()/1000)*1000-45_000;
  const actor = randomUUID();
  const subject = randomUUID();
  const sample = (kind,type,i,fields = {}) => ({
    id:randomUUID(),version:1,kind,occurredAt:new Date(timeline+i*1000).toISOString(),
    actor,outcome:type.action==="failure" ? "failure" : "success",service:null,delegatedActor:null,subject:null,unit:"77",occasion:"88",correlation:null,context:type,...fields,
  });
  const granted = sample("permission_changed",{ before:[],after:["is_manager"],path:"occasion_edit" },13,{ subject });
  const approval = sample("permission_changed",{ before:[],after:["is_editor"],path:"occasion_edit" },13,{ subject:randomUUID() });
  const login = sample("auth",{ action:"login",privilege:true,contextChanged:null },10);
  const unknown = sample("auth",{ action:"login",privilege:null,contextChanged:true },10,{ actor:randomUUID() });
  const failures = [1,2,3].map((i) => sample("auth",{ action:"failure",privilege:null,contextChanged:null },i));
  const pages = [20,30].map((i) => sample("export_page",{ dataset:"people",rows:30 },i,{ actor:subject }));
  const slowActor = randomUUID();
  const slow = [sample("export_page",{ dataset:"orders",rows:50 },-3600,{ actor:slowActor }),
    sample("export_page",{ dataset:"orders",rows:50 },19,{ actor:slowActor })];
  const routine = sample("export_page",{ dataset:"people",rows:2 },1,{ actor:randomUUID() });
  const noMetrics = sample("export_page",{ dataset:"people",rows:1,email:"fixture@example.invalid" },20);
  await db(`INSERT INTO security.policies(environment,organization,rule,mode,version,short_rows,long_rows)
    SELECT 'fixture',org,rule,'alert',1,50,100 FROM unnest(ARRAY[11,22]) org CROSS JOIN
    unnest(ARRAY['permission_change','admin_auth','data_release','privileged_data_release','collection_gap']) rule;`);
  await watch(`INSERT INTO security.policies VALUES('fixture',11,'collection_gap','record',1,NULL,NULL);`);
  await db(`WITH j AS (SELECT $input x)
    INSERT INTO security.approved_grants SELECT 'fixture',11,(x->>'actor')::uuid,(x->>'subject')::uuid,77,88,
    '[]','["is_editor"]',now()-interval '10 minutes',now()+interval '10 minutes','local authorization fixture' FROM j;`,approval);

  const unauthorized = await fetch(origin+"/v1/events",{ method:"POST",headers:{ "Content-Type":"application/json" },body:"[]" });
  assert.equal(unauthorized.status,403);
  const destination = () => origin+"/v1/events";
  const push = (events,org = writers[0]) => post(destination(),org.token,events);
  assert.deepEqual((await push([noMetrics])).results,["invalid"]);
  storage = database(broken.href);
  await assert.rejects(() => push([granted]),/destination_unavailable/);
  storage = runtime;
  assert.equal(await db(value("SELECT count(*) FROM security.events")),0);
  archiveBlocked = true;
  await assert.rejects(() => push([granted]),/destination_unavailable/);
  assert.equal(await db(value("SELECT count(*) FROM security.events")),1,"database commit cannot acknowledge a failed off-host write");
  archiveBlocked = false;

  assert.deepEqual((await push([...pages,granted,login,unknown,approval,routine,...slow])).results,Array(9).fill("recorded"));
  assert.deepEqual((await push([pages[0],pages[1]],writers[1])).results,["recorded","recorded"]);
  while (await runtime("SELECT to_jsonb(security.evaluate(10));")) {}
  assert.equal(await db(value("SELECT count(*) FROM security.incidents WHERE rule='privileged_data_release'")),0);
  const results = await Promise.all([push(failures),push([...failures].reverse())]);
  assert.ok(results.flatMap((r) => r.results).every((status)=>status==="recorded"));
  assert.deepEqual((await push([{ ...granted,context:{ ...granted.context,after:["is_editor"] } }])).results,["conflict"]);
  while (await runtime("SELECT to_jsonb(security.evaluate(10));")) {}
  assert.equal(await db(value("SELECT count(*) FROM security.events")),14);
  assert.equal(await db(value("SELECT count(*) FROM security.incidents WHERE rule='admin_auth'")),1);
  assert.equal(await db(value("SELECT count(*) FROM security.incidents WHERE rule='permission_change'")),1);
  assert.equal(await db(value("SELECT count(*) FROM security.incidents WHERE reason='rows_24h'")),1);
  assert.equal(await db(value("SELECT count(*) FROM security.incidents WHERE rule='privileged_data_release'")),1);
  assert.equal(await db(value("SELECT count(*) FROM security.incidents WHERE organization=22 AND rule<>'data_release'")),0);
  await push([login,granted,...pages]);
  assert.equal(await db("SELECT to_jsonb(security.evaluate(10));"),0);

  const deliveries = new Map();
  const monitoring = new Map();
  const notifyOrigin = await listen(t,createServer(async (req,res) => {
    let raw = "";
    for await (const chunk of req) raw += chunk;
    const eventId = req.headers["idempotency-key"];
    const body = JSON.parse(raw);
    assert.deepEqual(Object.keys(body).sort(),["code","environment","evidence","occurredAt","organization","severity"]);
    const state = deliveries.get(eventId) ?? { count:0,receipt:randomUUID(),body };
    state.count++;
    deliveries.set(eventId,state);
    assert.deepEqual(body,state.body);
    if (state.count===1 && req.url==="/critical") return req.socket.destroy();
    res.writeHead(202,{ "Content-Type":"application/json" });
    res.end(JSON.stringify({ eventId,receipt:state.receipt,status:state.count===2 ? "accepted" : "delivered" }));
  }));
  const monitorOrigin = await listen(t,createServer(async (req,res) => {
    assert.equal(req.url,"/v1/observations");
    let raw = "";
    for await (const chunk of req) raw += chunk;
    const { major,events:[event] } = JSON.parse(raw);
    assert.equal(major,1);
    assert.equal(event.kind,"condition");
    const replayed = monitoring.has(event.event_id);
    monitoring.set(event.event_id,event);
    // Persist observations even when the shared mail budget is exhausted.
    res.writeHead(replayed ? 409 : 202,{ "Content-Type":"application/json" });
    res.end(JSON.stringify({ results:[{ eventId:event.event_id,recorded:true,replayed,notification:"rate_limited" }] }));
  }));
  const targets = {
    evidence:origin,monitoring:{ origin:monitorOrigin,token:randomUUID(),service:"security",release:"fixture" },
    critical:{ url:notifyOrigin+"/critical",token:randomUUID() },
    escalation:{ url:notifyOrigin+"/escalation",token:randomUUID() },
  };
  const id = await db(value("SELECT id FROM security.incidents WHERE rule='privileged_data_release'"));
  const link = `/v1/incidents/${id}`;
  assert.equal((await operatorRequest(origin,link,otherOperator)).status,404);
  assert.equal((await operatorRequest(origin,link+"/ack",operator,"POST")).status,404);
  assert.equal((await operatorRequest(origin,link,operator)).status,200);

  await deliver(runtime,targets);
  const critical = `incident='${id}'::uuid AND channel='critical'`;
  assert.equal(await db(value("SELECT submitted_at FROM security.delivery WHERE "+critical)),null);
  await delay(2150);
  await deliver(runtime,targets);
  assert.ok(await db(value("SELECT submitted_at FROM security.delivery WHERE "+critical)));
  assert.equal(await db(value("SELECT delivered_at FROM security.delivery WHERE "+critical)),null);
  await delay(4150);
  await deliver(runtime,targets);
  const receiptReport = await db(`SELECT jsonb_build_object('beforeHumanAck',i.acknowledged_at IS NULL,
    'secondsToCriticalDelivery',extract(epoch FROM d.delivered_at-i.opened_at),
    'secondsFromSyntheticSignal',extract(epoch FROM d.delivered_at-i.observed_at))
    FROM security.incidents i JOIN security.delivery d ON d.incident=i.id WHERE d.${critical};`);
  assert.equal(receiptReport.beforeHumanAck,true);
  assert.ok(receiptReport.secondsToCriticalDelivery>=0 && receiptReport.secondsToCriticalDelivery<300);
  assert.ok(receiptReport.secondsFromSyntheticSignal<300);
  t.diagnostic(`critical delivery: ${receiptReport.secondsToCriticalDelivery} s from incident, ${receiptReport.secondsFromSyntheticSignal} s from synthetic signal`);
  const human = await operatorRequest(origin,link+"/ack",operator,"POST");
  assert.equal(human.status,200);
  assert.equal((await human.json()).operator,operator.operator);
  assert.equal(deliveries.size,1);
  assert.equal([...deliveries.values()][0].count,3);
  assert.ok(monitoring.size>=1);
  await db(`UPDATE security.delivery SET next_attempt=now() WHERE incident='${id}' AND channel='escalation';`);
  await deliver(runtime,targets);
  assert.equal(deliveries.size,1,"acknowledged alert is not escalated");

  const target = { origin,token:observer.token,environment:"fixture",organization:"11",sources:["app-11"],grace:180 };
  const pulse = { pending:0,lost:"0",quarantined:0,oldestSeconds:0,cursorStalled:false,remainingPriority:1000,remainingStandard:5000 };
  await post(origin+"/v1/pulse",writers[0].token,pulse);
  await inspectCollector(watchRuntime,target);
  assert.equal(await watch(value("SELECT count(*) FROM security.incidents")),0);
  await inspectCollector(watchRuntime,target,{ now:() => Date.now()+181_000 });
  await inspectCollector(watchRuntime,target,{ now:() => Date.now()+182_000 });
  assert.equal(await watch(value("SELECT count(*) FROM security.incidents WHERE reason='source_receipt_missing'")),1);
  assert.equal(await watch(value("SELECT count(*) FROM security.delivery")),0);
  await watch("UPDATE security.policies SET mode='alert' WHERE rule='collection_gap';");
  await inspectCollector(watchRuntime,target,{ now:() => Date.now()+183_000 });
  await inspectCollector(watchRuntime,target,{ now:() => Date.now()+184_000 });
  assert.equal(await watch(value("SELECT count(*) FROM security.delivery")),3,"promotion dispatches the same existing episode");
  const watchdogRoute = await listen(t,collector({ ...config,db:watchRuntime }));
  const watchTargets = { ...targets,evidence:watchdogRoute };
  await deliver(watchRuntime,watchTargets);
  await watch("UPDATE security.delivery SET next_attempt=now() WHERE channel IN ('critical','escalation');");
  await deliver(watchRuntime,watchTargets);
  await watch("UPDATE security.delivery SET next_attempt=now() WHERE channel='critical';");
  await deliver(watchRuntime,watchTargets);
  assert.equal(await watch(value("SELECT count(*) FROM security.delivery WHERE delivered_at IS NOT NULL")),2,
    "outage notification and independent escalation were delivered");
  const watchId = await watch(value("SELECT id FROM security.incidents WHERE reason='source_receipt_missing'"));
  assert.equal((await operatorRequest(watchdogRoute,`/v1/incidents/${watchId}/ack`,operator,"POST")).status,200);

  await new Promise((resolve) => server.close(resolve));
  await inspectCollector(watchRuntime,target);
  await watch("UPDATE security.watch_state SET failed_since=now()-interval '4 minutes' WHERE target='collector';");
  await inspectCollector(watchRuntime,target);
  assert.equal(await watch(value("SELECT count(*) FROM security.incidents WHERE reason='collector_unreachable'")),1);
  server = collector({ ...config,db:runtime });
  origin = await listen(t,server);
  await post(origin+"/v1/pulse",writers[0].token,pulse);
  await inspectCollector(watchRuntime,{ ...target,origin });
  assert.equal(await watch(value("SELECT count(*) FROM security.incidents WHERE resolved_at IS NOT NULL")),2);
  assert.equal(await db(value("SELECT count(*) FROM security.events")),14,"collector restart retains receipt and evidence");
  await inspectCollector(watchRuntime,{ ...target,origin },{ now:() => Date.now()+181_000 });
  assert.equal(await watch(value("SELECT count(*) FROM security.incidents WHERE reason='source_receipt_missing'")),2,
    "a new outage after recovery is a distinct episode");

  await db("UPDATE security.events SET received_at=now()-interval '31 days';");
  await assert.rejects(() => runtime("SELECT to_jsonb(security.expire_events());"),/database_operation_failed/);
  await assert.rejects(() => retention(value("SELECT count(*) FROM security.events")),/database_operation_failed/);
  const pruned = await retention("SELECT to_jsonb(security.expire_events());");
  assert.ok(pruned>0);
  assert.ok(await db(value("SELECT count(*) FROM security.events"))>0,"linked evidence retained");
  const databaseName = new URL(dsn).pathname.slice(1);
  const dump=execFileSync("docker",["exec",`supabase_db_${ownedProject}`,"pg_dump",
    "--no-owner","--no-acl","-U","supabase_admin","-d",databaseName],{ maxBuffer:4_000_000 });
  const restore=createDatabase(t,"restore");
  psql(restore,[],dump);
  const restored = await readIncident(database(restore),operator,id);
  assert.equal(restored.id,id);
  assert.ok(restored.acknowledged_at);
  assert.ok(restored.evidence.some(({ event }) => event.id===login.id));
  const secondActor = randomUUID();
  const unitLogin = sample("auth",{ action:"login",privilege:true,contextChanged:true },10,{
    actor:secondActor,occasion:null,
  });
  const unitGrant = sample("permission_changed",{ before:[],after:["is_manager"],path:"unit_edit" },13,{
    actor:secondActor,subject:secondActor,occasion:null,
  });
  const inFirst = sample("export_page",{ dataset:"people",rows:50 },20,{ actor:secondActor });
  const inSecond = sample("export_page",{ dataset:"people",rows:50 },25,{ actor:secondActor,occasion:"89" });
  await push([unitLogin,unitGrant,inFirst]);
  while (await runtime("SELECT to_jsonb(security.evaluate(10));")) {}
  assert.equal(await db(value("SELECT count(*) FROM security.incidents WHERE rule='privileged_data_release'")),2);
  await push([inSecond,inSecond]);
  while (await runtime("SELECT to_jsonb(security.evaluate(10));")) {}
  assert.equal(await db(value("SELECT count(*) FROM security.incidents WHERE rule='privileged_data_release'")),3,
    "one login may support independent episodes in two occasions");

});

test("shared Monitoring confirms critical delivery using the exact incident receipt",async (t) => {
  const db = setupStore(createDatabase(t,"shared_monitoring"));
  await db("INSERT INTO security.policies VALUES('fixture',11,'privileged_data_release','alert',1,NULL,NULL);");
  const id = await db("SELECT to_jsonb(security.open_incident('fixture',11,'privileged_data_release','episode','critical','synthetic',now()));");
  const target = { origin:"https://monitoring.test",service:"security",release:"fixture",token:"write",readerToken:"read" };
  const primary = { evidence:"https://evidence.test",viaMonitoring:true,monitoring:target,critical:target };
  const escalation = await db(value("SELECT event_id FROM security.delivery WHERE channel='escalation'"));
  const posted = new Set();
  let delivered = false;
  const fetcher = async (url,options) => {
    if (url.pathname==="/v1/observations") {
      const { events:[event] } = JSON.parse(options.body);
      assert.ok([id,escalation].includes(event.event_id));
      assert.equal(event.kind,"error");
      posted.add(event.event_id);
      return Response.json({ results:[{ eventId:event.event_id,recorded:true,incidentId:event.event_id }] },{ status:202 });
    }
    const receipt = url.pathname.split("/").at(-1);
    assert.ok([id,escalation].includes(receipt));
    assert.equal(options.headers.Authorization,"Bearer read");
    return Response.json({ incidentId:delivered ? receipt : randomUUID(),delivered:true });
  };
  await deliver(db,primary,{ fetcher });
  assert.equal(await db(value("SELECT count(*) FROM security.delivery WHERE submitted_at IS NOT NULL")),2);
  assert.equal(await acknowledge(db,operator,id),null,"another incident cannot prove delivery");
  assert.equal(posted.size,1,"critical and observation jobs share one incident");
  delivered = true;
  await db("UPDATE security.delivery SET first_due_at=now(),next_attempt=now() WHERE channel IN ('critical','escalation');");
  await deliver(db,primary,{ fetcher });
  assert.equal((await acknowledge(db,operator,id)).operator,operator.operator);
  assert.deepEqual([...posted],[id,escalation],"reminder uses the same destination");
});

test("shared Monitoring receives bounded collector health and recovery heartbeats",async () => {
  let time = Date.now();
  let stale = false;
  const events = [];
  const target = { origin:"http://127.0.0.1:8123",token:"observer",environment:"fixture",
    organization:"11",checkId:"security-collection-11",grace:180,sources:["outbox"] };
  const monitor = { origin:"https://monitoring.test",token:"write",service:"security",release:"fixture" };
  const reporter = createMonitoringHeartbeat([target],monitor,{ now:() => time,fetcher:async (url,options) => {
    if (url.pathname==="/v1/health") {
      assert.equal(options.headers.Authorization,"Bearer observer");
      return Response.json({ evaluation:[],deliveryOldestSeconds:0,sources:[{
        environment:"fixture",organization:"11",source:"outbox",observedAt:new Date(time-(stale ? 181_000 : 0)),
        health:{ pending:0,lost:"0",quarantined:0,oldestSeconds:0,cursorStalled:false,remainingPriority:100,remainingStandard:100 },
      }] });
    }
    assert.equal(url.pathname,"/v1/heartbeats");
    const { events:batch } = JSON.parse(options.body);
    events.push(...batch);
    return Response.json({ results:batch.map((event) => ({ eventId:event.event_id,recorded:true })) },{ status:202 });
  } });
  await reporter();
  await reporter();
  stale = true;
  time+=60_000;
  await reporter();
  stale = false;
  time+=60_000;
  await reporter();
  assert.deepEqual(events.map(({ sequence,outcome,context }) => [sequence,outcome,context.reason]),
    [[1,"success","healthy"],[2,"failure","source_receipt_missing"],[3,"success","healthy"]]);
  assert.equal(new Set(events.map(({ instance }) => instance)).size,1);
});

test("relays fence concurrent claims, survive lost ACKs, preserve late commits and scan GoTrue safely",async (t) => {
  proveOwnership();
  const outboxDb = database(sourceURL,{ fixtureDiagnostics:(data) => process.stderr.write(data) });
  const remote = setupStore(createDatabase(t,"relay_receiver"));
  const appRole = `secrelay_${randomUUID().replaceAll("-","").slice(0,12)}`;
  const otherRole = appRole+"_other";
  const password = randomUUID();
  psql(adminURL,[],`CREATE ROLE ${appRole} LOGIN NOINHERIT PASSWORD '${password}';
    CREATE ROLE ${otherRole} LOGIN NOINHERIT PASSWORD '${password}';`);
  t.after(() => psql(adminURL,[],`DROP OWNED BY ${appRole},${otherRole}; DROP ROLE ${appRole},${otherRole};`));
  for (const role of [appRole,otherRole]) {
    psql(sourceURL,["-v",`relay=${role}`,"-f",new URL("relay-grants.sql",sqlDir).pathname]);
  }
  const organizations = await outboxDb(`WITH a AS (
    INSERT INTO public.organizations(title,data) VALUES ('Source 1','{}'),('Source 2','{}') RETURNING id
   ) SELECT jsonb_agg(id::text ORDER BY id) FROM a;`);
  const [organization,otherOrg] = organizations;
  const credentials = writers.map((writer,i) => ({
    ...writer,organization:organizations[i],source:`outbox-${i}`,
  }));
  const authWriter = { ...credentials[0],source:"gotrue-fixture",token:randomUUID(),kinds:["auth"] };
  const origin = await listen(t,collector({
    db:remote,writers:[...credentials,authWriter],observers:[],operators:[],readIncident,acknowledge,
  }));
  const relayConnection = (role) => {
    const url = new URL(sourceURL);
    url.username=role;
    url.password=password;
    return url.href;
  };
  const relay = database(relayConnection(appRole));
  const otherRelay = database(relayConnection(otherRole),{ fixtureDiagnostics:(data) => process.stderr.write(data) });
  await assert.rejects(() => relay(value("SELECT count(*) FROM security_monitoring.outbox")),/database_operation_failed/);
  const socketDirectory = await realpath(await mkdtemp(join(tmpdir(),"fr-")));
  const socket = join(socketDirectory,"db");
  t.after(() => rm(socketDirectory,{ recursive:true,force:true }));
  const closeBroker = await listenRelayBroker([{ path:socket,gid:process.getgid(),dsn:relayConnection(appRole) }]);
  t.after(closeBroker);
  const brokeredRelay = relayDatabase(socket);
  assert.equal((await stat(socket)).mode&0o777,0o660);
  await assert.rejects(() => brokeredRelay(value("SELECT 1")),/invalid_source_operation/);
  const status = (path,input) => new Promise((resolve,reject) => {
    const req = request({ socketPath:socket,path,method:"POST",
      headers:{ "Content-Type":"application/json" } },(response) => {
      response.resume();
      resolve(response.statusCode);
    });
    req.on("error",reject);
    req.end(JSON.stringify(input));
  });
  assert.equal(await status("/query",{ sql:"SELECT 1" }),404);
  assert.equal(await status("/claim",{ organization:"22" }),422);
  assert.equal(await status("/auth-finish",{ lease:"invalid" }),422);
  const actor = randomUUID();
  const subject = randomUUID();
  const seed = await outboxDb(`WITH q AS (
    INSERT INTO public.units(title,organization) VALUES ('Synthetic unit',${organization}) RETURNING id
   ), o AS (
    INSERT INTO public.occasions(title,link,unit,organization,start_time,end_time)
    SELECT 'Synthetic occasion',gen_random_uuid()::text,id,${organization},now(),now()+interval '1 day' FROM q RETURNING id,unit
   ) SELECT to_jsonb(o) FROM o;`);
  psql(sourceURL,[],`INSERT INTO security_monitoring.source_scope(organization,sender,permissions,exports,auth)
    VALUES(${organization},'${appRole}',true,true,true),(${otherOrg},'${otherRole}',true,true,false);`);
  const enqueue = (kind,org=organization) => `SELECT public.security_monitoring_enqueue_internal('${kind}',
    ${org},${seed.unit},${seed.id},'${actor}','${subject}',NULL,
    '${kind==="permission_changed" ? '{"path":"occasion_edit","before":[],"after":["is_manager"]}' : '{"dataset":"orders","rows":20}'}',true);`;
  psql(sourceURL,[],[enqueue("permission_changed"),enqueue("permission_changed"),enqueue("export_page"),
    enqueue("export_page"),enqueue("export_page",otherOrg)].join("\n"));
  const claim = () => relay("SELECT public.security_monitoring_claim(2);");
  const [first,second] = await Promise.all([claim(),claim()]);
  assert.equal(first.length,2);
  assert.equal(second.length,2);
  assert.equal(new Set([...first,...second].map(({ event }) => event.id)).size,4);
  const item = first[0];
  const finish = (connection,record) => connection(`SELECT to_jsonb(public.security_monitoring_finish(
    ($input->>'id')::uuid,($input->>'lease')::uuid,'confirmed'));`,
    { id:record.event.id,lease:record.lease });
  assert.equal(await finish(otherRelay,item),false);
  assert.equal(await finish(relay,{ ...item,lease:randomUUID() }),false);
  assert.equal((await otherRelay("SELECT public.security_monitoring_claim(50);")).length,1);
  psql(sourceURL,[],`UPDATE security_monitoring.outbox SET lease_until=now()-interval '1 second';`);
  assert.equal(await finish(relay,item),false);

  const lostAcknowledgement = async (url,token,body) => {
    const response = await post(url,token,body);
    if (url.pathname==="/v1/events") throw new Error("synthetic_lost_ack");
    return response;
  };
  await sendOutbox(brokeredRelay,origin,credentials[0].token,{ transmit:lostAcknowledgement });
  assert.equal((await brokeredRelay(sourceStatements.health)).pending,4);
  assert.equal(await remote(value("SELECT count(*) FROM security.events")),4);
  psql(sourceURL,[],`UPDATE security_monitoring.outbox SET next_attempt=now();
    UPDATE security_monitoring.source_scope SET exports=false,permissions=false WHERE organization=${organization};`);
  const relayConfig = join(socketDirectory,"relay.json");
  await writeFile(relayConfig,JSON.stringify({ socket,origin,token:credentials[0].token }),{ mode:0o600 });
  const serviceFile = new URL("service.mjs",sqlDir).pathname;
  const relayExit = await new Promise((resolve,reject) => {
    const child = spawn(process.execPath,[serviceFile,"relay",relayConfig,"--once"],{
      stdio:["ignore","ignore","inherit"],signal:AbortSignal.timeout(30_000),
    });
    child.once("error",reject);
    child.once("close",resolve);
  });
  assert.equal(relayExit,0);
  await sendOutbox(otherRelay,origin,credentials[1].token);
  assert.equal((await relay("SELECT public.security_monitoring_source_health();")).pending,0);
  assert.equal(await remote(value("SELECT count(*) FROM security.events")),5);
  psql(sourceURL,[],`UPDATE security_monitoring.source_scope SET exports=true,permissions=true WHERE organization=${organization};`);
  assert.equal(await remote(value(`SELECT count(*) FROM security.events WHERE organization=${otherOrg}`)),1);

  const child = spawn("psql",["-XqAt","-v","ON_ERROR_STOP=1","-d",sourceURL],{ stdio:["pipe","pipe","pipe"] });
  const completion = new Promise((resolve,reject) => {
    child.once("error",reject);
    child.once("close",(code) => code===0 ? resolve() : reject(new Error("delayed source transaction failed")));
  });
  const pending = new Promise((resolve,reject) => {
    child.stdout.on("data",(chunk) => { if (chunk.includes("inserted")) resolve(); });
    child.once("error",reject);
    child.once("close",() => reject(new Error("source transaction exited before marker")));
  });
  child.stdin.write(`BEGIN;\n${enqueue("permission_changed")}\n\\echo inserted\n`);
  try {
    await pending;
    psql(sourceURL,[],enqueue("export_page"));
    await sendOutbox(relay,origin,credentials[0].token);
    assert.equal(await remote(value("SELECT count(*) FROM security.events")),6);
  } finally { child.stdin.end("COMMIT;\n"); await completion; }
  await sendOutbox(relay,origin,credentials[0].token);
  assert.equal(await remote(value("SELECT count(*) FROM security.events")),7);

  psql(adminURL,["-f",new URL("auth-scan-index.sql",sqlDir).pathname]);
  const authId = await outboxDb(`SELECT to_jsonb(public.create_user_in_organization_with_data_pure(
    ${organization},'auth-snapshot@example.invalid','synthetic-fixture-password','{}'));`);
  const eventIds = await outboxDb(`WITH inserted AS (
   INSERT INTO auth.audit_log_entries(id,created_at,payload,ip_address)
   SELECT gen_random_uuid(),clock_timestamp()-interval '30 seconds',
     json_build_object('actor_id','${authId}','action',action,'actor_username','${organization}+auth-snapshot@example.invalid','traits',json_build_object('factor_status','verified')),'192.0.2.3'
   FROM unnest(ARRAY['login','token_refreshed','factor_in_progress','factor_unenrolled']) action RETURNING id,payload
  ) SELECT jsonb_object_agg(payload->>'action',id) FROM inserted;`);
  assert.equal(await sendAuth(brokeredRelay,origin,authWriter.token),3);
  assert.equal(await sendAuth(brokeredRelay,origin,authWriter.token),0);
  const observations = await remote(`SELECT jsonb_object_agg(id,body) FROM security.events WHERE source='gotrue-fixture';`);
  assert.equal(Object.keys(observations).length,3);
  assert.equal(observations[eventIds.login].context.privilege,null);
  assert.equal(observations[eventIds.token_refreshed],undefined);
  assert.equal(observations[eventIds.factor_in_progress].context.action,"mfa_enroll_started");
  assert.doesNotMatch(JSON.stringify(observations),/example\.invalid|192\.0\.2/);
  const snapshot = () => JSON.parse(psql(sourceURL,["-v",`organization=${organization}`,
    "-f",new URL("grant-snapshot.sql",sqlDir).pathname]));
  const before = snapshot();
  const member = await outboxDb(`SELECT to_jsonb(public.create_user_in_organization_with_data_pure(
    ${organization},'audit-member@example.invalid','synthetic-fixture-password','{}'));`);
  psql(sourceURL,[],`INSERT INTO public.occasion_users(occasion,"user",is_manager)
    VALUES (${seed.id},'${authId}',true),(${seed.id},'${member}',false);`);
  const after = snapshot();
  assert.ok(compare(before,after).changes.some((change) => change.subject===authId && change.after.includes("is_manager")));
  assert.throws(() => compare(before,{ ...after,organization:otherOrg }),/incomparable_snapshots/);
  const claims = `SET request.jwt.claim.role='authenticated'; SET request.jwt.claim.sub='${authId}'; SET ROLE authenticated;`;
  const authorized = psql(sourceURL,[],`${claims} SELECT public.can_manage_occasion_participants(${seed.id});`).trim();
  assert.equal(authorized,"t");
  await remote(`INSERT INTO security.policies(environment,organization,rule,mode,version,short_rows,long_rows)
    SELECT 'fixture',${organization},rule,'record',1,2,100 FROM
    unnest(ARRAY['permission_change','admin_auth','data_release','privileged_data_release']) rule;`);
  psql(adminURL,[],`UPDATE security_monitoring.source_scope SET auth_hooks=true WHERE organization=${organization};
    SET ROLE supabase_auth_admin;
    SELECT public.password_verification_attempt_v1(jsonb_build_object('user_id','${authId}','valid',false))
    FROM generate_series(1,3);
    SELECT public.password_verification_attempt_v1(jsonb_build_object('user_id','${authId}','valid',true));`);
  const changed = JSON.parse(psql(sourceURL,[],`${claims} SELECT public.save_profile_client_sync_v1(
    ${seed.id},'${member}','${randomUUID()}',0,
    jsonb_build_object('occasion',${seed.id},'user','${member}','is_editor_order',true,'data','{}'::jsonb));`));
  assert.equal(changed.status,"applied");
  const readPage = (afterSql) => `public.get_authoring_export_page(${seed.id},${organization},${seed.unit},
    'people','["userId"]',${afterSql},1)`;
  const exports = JSON.parse(psql(sourceURL,[],`${claims}
    WITH one AS MATERIALIZED (SELECT ${readPage("NULL")} AS page)
    SELECT jsonb_build_array(page,${readPage("page->>'nextCursor'")}) FROM one;`));
  assert.equal(exports.flatMap((page) => page.rows).length,2);
  assert.equal(await sendOutbox(relay,origin,credentials[0].token),7);
  while (await remote("SELECT to_jsonb(security.evaluate(10));")) {}
  assert.equal(await remote(value("SELECT count(*) FROM security.incidents WHERE rule='privileged_data_release'")),1);
  assert.equal(await remote(value("SELECT count(*) FROM security.delivery")),0,"record mode produces evidence without delivery");
  assert.equal(await remote(value("SELECT count(*) FROM security.incidents WHERE reason='verified_password_after_failures'")),1);

  const logKey = Buffer.from(randomUUID().replaceAll("-","")+randomUUID().replaceAll("-",""),"hex");
  psql(sourceURL,[],`INSERT INTO security_monitoring.log_signing_key(signing_key)
    VALUES(decode('${logKey.toString("hex")}','hex'));`);
  const outside = await outboxDb(`SELECT to_jsonb(public.create_user_in_organization_with_data_pure(
    ${otherOrg},'no-export-access@example.invalid','synthetic-fixture-password','{}'));`);
  const denied = spawn("psql",["-Xq","-v","ON_ERROR_STOP=1","-d",sourceURL],{ stdio:["pipe","ignore","pipe"] });
  denied.stdin.end(`SET client_min_messages='log';
    SET request.jwt.claim.role='authenticated'; SET request.jwt.claim.sub='${outside}'; SET ROLE authenticated;
    SELECT ${readPage("NULL")};`);
  let stderr = "";
  denied.stderr.on("data",(bytes) => { stderr+=bytes; });
  assert.equal(await new Promise((resolve,reject) => {
    denied.once("error",reject);
    denied.once("close",resolve);
  }),3);
  const eventLine = stderr.split("\n").find((line) => authenticatedDenial(line,logKey));
  assert.ok(eventLine);
  assert.equal(authenticatedDenial(eventLine,logKey).event.actor,null);
  assert.equal(authenticatedDenial(eventLine.replace('people','orders'),logKey),null);
  const folder = await mkdtemp(join(tmpdir(),"festapp-denials-"));
  t.after(() => rm(folder,{ recursive:true,force:true }));
  const cursor = join(folder,"checkpoint.json");
  const config = { signatureKey:logKey.toString("hex"),container:"supabase-db",cursor,
    startAt:new Date(Date.now()-10_000).toISOString(),origin,scopes:credentials };
  const lost = async (url,token,body) => {
    const reply = await post(url,token,body);
    if (url.pathname==="/v1/events") throw new Error("synthetic_log_receipt_loss");
    return reply;
  };
  await assert.rejects(() => createDenialRelay(config,{ read:async () => eventLine,transmit:lost })(),
    /synthetic_log_receipt_loss/);
  await assert.rejects(() => readFile(cursor),{ code:"ENOENT" });
  await createDenialRelay(config,{ read:async () => eventLine })();
  assert.ok(JSON.parse(await readFile(cursor)).last>0);
  assert.equal(await remote(value("SELECT count(*) FROM security.events WHERE body->>'kind'='export_denied'")),1);


  const exercise = async (enabled) => {
    psql(sourceURL,[],`UPDATE security_monitoring.source_scope SET exports=${enabled} WHERE organization=${organization};`);
    const started = performance.now();
    const sql = `${claims} SELECT sum(jsonb_array_length(${readPage("NULL")}->'rows')) FROM generate_series(1,50);`;
    await Promise.all(Array.from({ length:4 },() => new Promise((resolve,reject) => {
      const session = spawn("psql",["-XqAt","-v","ON_ERROR_STOP=1","-d",sourceURL],{ stdio:["pipe","pipe","pipe"] });
      let stdout = "";
      session.stdout.on("data",(bytes) => { stdout+=bytes; });
      session.once("error",reject);
      session.once("close",(status) => status===0 && stdout.trim()==="50" ? resolve() : reject(new Error("synthetic traffic failed")));
      session.stdin.end(sql);
    })));
    return Math.round(performance.now()-started);
  };
  const withoutMonitoring = await exercise(false);
  const withMonitoring = await exercise(true);
  const queued = await relay("SELECT public.security_monitoring_source_health();");
  assert.equal(queued.pending,200);
  assert.equal(queued.remainingStandard,4800);
  assert.equal(queued.remainingPriority,1000);
  let emitted = 0;
  while ((await relay("SELECT public.security_monitoring_source_health();")).pending) {
    const next = await sendOutbox(relay,origin,credentials[0].token);
    assert.ok(next>0);
    emitted+=next;
  }
  assert.equal(emitted,200);
  t.diagnostic(`200 synthetic one-row pages in 4 sessions: off ${withoutMonitoring} ms, on ${withMonitoring} ms, drained ${emitted}`);

});

test("off-host archive requires an encrypted byte-for-byte readback and recognizes a verified replay",async (t) => {
  const folder = await mkdtemp(join(tmpdir(),"festapp-archive-"));
  t.after(() => rm(folder,{ recursive:true,force:true }));
  const configFile = join(folder,"service-config");
  await writeFile(configFile,"fixture",{ mode:0o600 });
  const retained = new Map();
  let breakReadback = true;
  const run = async (tool,args,input) => {
    if (tool==="age") {
      assert.match(input,/"kind":"auth"/);
      await writeFile(args[3],Buffer.from("synthetic encrypted fixture "+randomUUID()));
      return Buffer.alloc(0);
    }
    const verb = args[2];
    if (verb==="copyto") {
      if (retained.has(args[4])) throw new Error("object_locked");
      const data = await readFile(args[3]);
      const metadata = Object.fromEntries(args.flatMap((arg,i) => arg==="--metadata-set"
        ? [args[i+1].split("=")] : []));
      retained.set(args[4],{ data,metadata });
      return Buffer.alloc(0);
    }
    const stored = retained.get(args[3]);
    if (verb==="lsjson") return Buffer.from(JSON.stringify({ Size:stored.data.length,Metadata:stored.metadata }));
    assert.equal(verb,"cat");
    return breakReadback ? Buffer.from(stored.data).fill(0) : stored.data;
  };
  const archive = await createArchive({
    remote:"r2:fixture-bucket/security-audit/v1",configFile,recipient:"age1"+"a".repeat(58),
  },{ run });
  const batch = { environment:"production",organization:"11",source:"auth-11",events:[{ kind:"auth",id:randomUUID() }] };
  await assert.rejects(() => archive(batch),/archive_readback_mismatch/);
  breakReadback = false;
  await archive(batch);
  assert.equal(retained.size,1);
});
