import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { setTimeout as sleep } from 'node:timers/promises';
import { assertDisposableDatabase, assertLocalDatabaseUrl } from '../../web_client/tests/database/disposable_database.js';

const require = createRequire(new URL('../../web_client/package.json', import.meta.url));
const { Client } = require('pg');
const connectionString = process.env.DATABASE_URL;
assertLocalDatabaseUrl(connectionString);
const clients = Array.from({ length: 5 }, () =>
  new Client({ connectionString, statement_timeout: 15000 }));
const [db, worker, blocker, sender, feedbackDb] = clients;
const value = async (client, sql, args) => Object.values((await client.query(sql, args)).rows[0])[0];
const recovery = 'SELECT public.recover_email_delivery()';
const timedClaim = async () => (await worker.query(`
  SELECT row,(extract(epoch FROM clock_timestamp()-(row->>'target_time')::timestamptz)*1000)::float8 AS lag_ms
  FROM (SELECT public.claim_email() AS row OFFSET 0) claimed
`)).rows[0];
const history = ['maintain_email_history','maintain_buyer_email','maintain_email_feedback_history']
  .map(name => `SELECT public.${name}()`);
const producers = 'SELECT public.recover_scheduled_emails()';

async function measureFence(split) {
  const definition = await value(db,"SELECT pg_get_functiondef('public.recover_email_delivery()'::regprocedure)");
  const fence = split ? 'PERFORM public.recover_email_leases();' : 'PERFORM 1 FROM public.email_capacity FOR UPDATE;';
  assert.ok(definition.includes(fence));
  const measured = definition.replace(fence, `PERFORM 1 FROM public.email_capacity FOR UPDATE;
    PERFORM set_config('measurement.fence_start',clock_timestamp()::text,true);
    ${split ? fence : ''}`)
    .replace(' PERFORM public.wake_email_worker();', ` PERFORM public.wake_email_worker();
     PERFORM set_config('measurement.fence_ms',
      (extract(epoch FROM clock_timestamp()-current_setting('measurement.fence_start')::timestamptz)*1000)::text,true);`);
  await db.query('BEGIN');
  try {
    await db.query(measured);
    await db.query(recovery);
    return Number(await value(db,"SELECT current_setting('measurement.fence_ms')"));
  } finally {
    await db.query('ROLLBACK');
  }
}

async function explain(sql, samples = 1) {
  const results = [];
  for (let sample = 0; sample < samples; sample++) {
    const start = performance.now();
    const [plan] = await value(db, 'EXPLAIN (ANALYZE, BUFFERS, WAL, FORMAT JSON) ' + sql);
    results.push({ sqlMs: plan['Execution Time'], elapsedMs: performance.now() - start,
      hitBlocks: plan.Plan['Shared Hit Blocks'], readBlocks: plan.Plan['Shared Read Blocks'],
      walBytes: plan.Plan['WAL Bytes'] });
  }
  return results;
}

await Promise.all(clients.map(client => client.connect()));
try {
  await assertDisposableDatabase(db);
  for (const client of clients)
    await client.query("SELECT set_config('request.jwt.claim.role','service_role',false)");
  const split = await value(db, "SELECT to_regprocedure('public.maintain_email_history()') IS NOT NULL");
  const org = await value(db, "INSERT INTO public.organizations(title) VALUES('Maintenance measurement') RETURNING id");
  await db.query("UPDATE public.email_capacity SET worker_url=NULL, paused=false, quota_at=now(), shared_account=false, daily_quota=10000, max_rate=500, provider_sent_24h=0");
  assert.equal(await value(db, "SELECT count(*)::int FROM public.email_messages WHERE workflow_state IN ('pending','retry_wait')"), 0);

  // The synthetic current mix is terminal-heavy. Aged recipient tombstones
  // model the repeat-work case separately from the due queue.
  assert.match(String(org),/^\d+$/);
  const seed = (aged) => explain(`
    INSERT INTO public.email_messages(organization,code,message_kind,dedupe_key,input_hash,recipient,data,
      created_at,target_time,expires_at,workflow_state,prepared,accepted_at,post_action_state)
    SELECT ${org},'MEASURE',CASE WHEN i%10=0 THEN 'newsletter' ELSE 'custom' END,
      '${aged ? 'archive' : 'current'}-'||i,'fixture',
      CASE WHEN NOT aged OR i%10<>0 OR i%500=10 THEN 'archive@example.invalid' END,
      CASE WHEN aged AND i%500=10 THEN '{"fixture":true}' ELSE '{}' END::jsonb,
      now()-CASE WHEN aged THEN interval '120 days' ELSE interval '7 days' END,
      now()-interval '7 days',now()-CASE WHEN aged THEN interval '119 days' ELSE interval '6 days' END,
      CASE WHEN i%1000=0 THEN 'unknown' WHEN i%100=0 THEN 'cancelled' ELSE 'accepted' END,
      CASE WHEN NOT aged AND i%100=1 THEN '{"fixture":true}'::jsonb END,
      CASE WHEN i%100<>0 THEN now()-interval '7 days' END,'done'
    FROM generate_series(1,${aged ? 30000 : 4000}) i CROSS JOIN (SELECT ${aged} AS aged) fixture`);
  const measure = async (name) => {
    await db.query('ANALYZE public.email_messages; ANALYZE public.email_delivery_events');
    await explain(recovery);
    const ordinary = await explain(recovery, 12);
    const jobs = {};
    if (split) {
      for (const sql of [producers, ...history]) jobs[sql] = await explain(sql, 12);
    }
    const due = await explain('SELECT public.get_next_email_due()', 12);
    console.log(JSON.stringify({name, ordinary, jobs, due, fenceMs:await measureFence(split), roundTrip: await explain('SELECT 1', 12)}));
  };
  console.log(JSON.stringify({name:'fixture-write-current', write:await seed(false)}));
  await measure('current-idle');
  console.log(JSON.stringify({name:'fixture-write-archive', write:await seed(true)}));
  await db.query(`INSERT INTO public.email_delivery_events(event_key,provider_message_id,recipient,
    event_type,provider_time,received_at,message_id)
    SELECT 'old-'||id,'old-provider-'||id,'archive@example.invalid','delivery',
      now()-interval '100 days', now()-interval '100 days',message_id
    FROM public.email_messages WHERE dedupe_key LIKE 'archive-%' AND id%20=0`);
  const firstPass = {};
  for (const sql of (split ? [producers, recovery, ...history] : [recovery])) firstPass[sql] = await explain(sql);
  console.log(JSON.stringify({name:'old-history-first-pass', jobs:firstPass}));
  if (split) for (let i=0; i<4; i++) await db.query('CALL public.run_email_history_maintenance()');
  await measure('old-history-steady');
  const batch = await value(db,`INSERT INTO public.buyer_email_batches(occasion,unit_id,organization,
    actor,revision,generation,kind,expires_at,content_hash,audience_hash,content,render_context,render_context_hash,total)
    VALUES(0,0,$1,gen_random_uuid(),1,gen_random_uuid(),'notice',now()-interval '31 days',
      'fixture','fixture','{}','{}','fixture',500) RETURNING id`,[org]);
  await db.query(`INSERT INTO public.email_messages(organization,code,message_kind,dedupe_key,input_hash,
    recipient,target_time,workflow_state,prepared,accepted_at,post_action_state,buyer_email_batch_id)
    SELECT $1,'MEASURE','buyer_notice','buyer-'||i,'fixture','buyer-'||i||'@example.invalid',
      now()-interval '32 days','accepted','{"fixture":true}',now()-interval '32 days','done',$2
    FROM generate_series(1,500) i`,[org,batch]);
  const buyerJobs = {};
  for (const sql of (split ? [producers,recovery,...history] : [recovery])) buyerJobs[sql] = await explain(sql);
  assert.equal(await value(db,'SELECT count(*)::int FROM public.email_messages WHERE buyer_email_batch_id=$1 AND (recipient IS NOT NULL OR prepared IS NOT NULL)',[batch]),0);
  assert.deepEqual(await value(db,'SELECT archived_counts FROM public.buyer_email_batches WHERE id=$1',[batch]),{accepted:500});
  console.log(JSON.stringify({name:'buyer-archive-batch',jobs:buyerJobs}));

  const enqueue = key => value(db, "SELECT public.enqueue_email('sign_in',jsonb_build_object('organization',$1::bigint),$2||'@example.invalid','{}',$2)", [org,key]);
  const makePermit = async key => {
    const {message_id} = await enqueue(key);
    const row = await value(worker, 'SELECT public.claim_email()');
    assert.equal(row.message_id, message_id);
    await worker.query("SELECT public.prepare_email($1,$2,'{\"fixture\":true}')",[message_id,row.lease_token]);
    await worker.query("UPDATE public.email_capacity SET next_send_at=now()");
    const permit = await value(worker,'SELECT public.begin_email_send($1,$2)',[row.attempt_id,row.lease_token]);
    assert.equal(permit.disposition,'send');
    return row;
  };
  const unknown = await makePermit('in-flight');
  const sending = await makePermit('accepted-while-maintaining');
  await worker.query("SELECT public.finish_email_attempt($1,$2,'unknown',NULL,'fixture')",[unknown.attempt_id,unknown.lease_token]);
  // The provider stays reachable in this scenario. The uncertain attempt
  // still needs feedback independently of capacity for new claims.
  await worker.query("UPDATE public.email_capacity SET circuit_until=NULL");

  const {message_id: waiting} = await enqueue('lost-wake');
  await db.query("UPDATE public.email_messages SET workflow_state='retry_wait',target_time=clock_timestamp()-interval '1 minute' WHERE message_id=$1", [waiting]);
  const receiptDue = Date.now() - 10_000;
  await db.query("INSERT INTO public.email_confirmation_receipts(token_hash,message_id,expires_at) VALUES(repeat('c',64),$1,now()-interval '10 seconds')", [waiting]);
  await blocker.query('BEGIN');
  await blocker.query("SELECT FROM public.email_confirmation_receipts WHERE token_hash=repeat('c',64) FOR UPDATE");
  const job = db.query(split ? 'CALL public.run_email_history_maintenance()' : recovery);
  void job.catch(() => {});
  let gotBlocked = false;
  if (!split) {
    for (let i=0; i<100 && !gotBlocked; i++) {
      gotBlocked = await value(worker,'SELECT $2=ANY(pg_blocking_pids($1))',[db.processID,blocker.processID]);
      if (!gotBlocked) await sleep(5);
    }
    assert.ok(gotBlocked);
  }
  const start = performance.now();
  const feedbackAt = new Date();
  const feedback = { key:'measurement-delivery', provider_id:'measurement-provider', attempt_id:unknown.attempt_id,
    recipient:'in-flight@example.invalid', type:'delivery', time:feedbackAt.toISOString() };
  const outcomes = Promise.all([
    (async () => {
      const {row, lag_ms} = await timedClaim();
      assert.equal(row.message_id, waiting);
      return {claimMs:performance.now()-start, dueToClaimMs:lag_ms};
    })(),
    sender.query("SELECT public.finish_email_attempt($1,$2,'accepted','sink-concurrent')",[sending.attempt_id,sending.lease_token])
      .then(() => ({sendCompletionMs:performance.now()-start})),
    feedbackDb.query('SELECT public.record_email_events($1)',[JSON.stringify([feedback,feedback])])
      .then(() => ({confirmationMs:performance.now()-start})),
  ]);
  void outcomes.catch(() => {});
  await sleep(125);
  await blocker.query('COMMIT');
  await job;
  const contention = Object.assign({}, ...await outcomes);
  assert.equal(await value(db,'SELECT workflow_state FROM public.email_messages WHERE message_id=$1',[unknown.message_id]),'accepted');
  if (split) {
    await db.query('CALL public.run_email_delivery_recovery()');
    await db.query('CALL public.run_email_history_maintenance()');
  }
  const receiptRedactionLagMs = Date.now() - receiptDue;
  assert.equal(await value(db,"SELECT count(*)::int FROM public.email_confirmation_receipts WHERE token_hash=repeat('c',64)"),0);
  assert.equal(await value(db,"SELECT count(*)::int FROM public.email_delivery_events WHERE event_key='measurement-delivery'"),1);
  console.log(JSON.stringify({name:'overlap', jobBlockedOnRetention:gotBlocked,
    ...contention, receiptRedactionLagMs, fixtureLockMs:125}));

  // Simulate a missed producer wake with a request intercepted in pg_net's
  // transaction-local queue. The rollback prevents any HTTP request.
  await db.query(`INSERT INTO public.email_messages(organization,code,message_kind,dedupe_key,input_hash,
    recipient,target_time,workflow_state,post_action_state)
    SELECT $1,'MEASURE','sign_in','outage-'||i,'fixture','outage-'||i||'@example.invalid',
      now()-interval '1 minute','retry_wait','done' FROM generate_series(1,6) i`,[org]);
  await db.query('BEGIN');
  try {
    await db.query("UPDATE public.email_capacity SET worker_url='http://127.0.0.1:9/no-send'");
    const requests = () => value(db,"SELECT count(*)::int FROM net.http_request_queue WHERE url='http://127.0.0.1:9/no-send'");
    await db.query(recovery);
    assert.equal(await requests(),1);
  } finally {
    await db.query('ROLLBACK');
  }
  await worker.query("UPDATE public.email_messages SET workflow_state='cancelled' WHERE message_id=$1",[waiting]);
  await worker.query("UPDATE public.email_capacity SET circuit_until=now()+interval '1 minute'");
  assert.equal(await value(worker,'SELECT public.claim_email()'),null);
  await worker.query("UPDATE public.email_capacity SET circuit_until=now(),probe_until=NULL");
  const delays = [];
  for (let i=0; i<6; i++) {
    const {row, lag_ms} = await timedClaim();
    assert.match(row.dedupe_key,/^outage-/);
    delays.push(lag_ms);
    await worker.query("SELECT public.prepare_email($1,$2,'{\"fixture\":true}')",[row.message_id,row.lease_token]);
    await worker.query('UPDATE public.email_capacity SET next_send_at=now()');
    assert.equal((await value(worker,'SELECT public.begin_email_send($1,$2)',[row.attempt_id,row.lease_token])).disposition,'send');
    await worker.query("SELECT public.finish_email_attempt($1,$2,'accepted',$3)",[row.attempt_id,row.lease_token,'sink-'+i]);
  }
  assert.equal(await value(worker,'SELECT public.claim_email()'),null);
  console.log(JSON.stringify({name:'missed-wake', delaysMs:delays}));
} finally {
  await blocker.query('ROLLBACK');
  await Promise.all(clients.map(client => client.end()));
}
