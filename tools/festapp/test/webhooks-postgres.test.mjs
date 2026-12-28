import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from '../../../automation/lib/migration_inputs.mjs';
import {openDisposableDatabase} from './postgres.mjs';
import { randomUUID } from 'node:crypto';
import { fixture as formFixture, input } from './form-completion-fixtures.mjs';
import { connection, options, denied } from './form-fixtures.mjs';
import { setup as apiSetup, connect, apiRequest } from './api-fixture.mjs';
import { profile, reply } from './fixture.mjs';
import { webhookDescriptors, webhookBinding } from '../src/operations/webhooks.mjs';
import { createWebhookWorker, webhookDispatchOwner } from '../src/remote/webhook-worker.mjs';
import { WEBHOOK_BUYER_DATA_SCOPE } from '../../../packages/festapp_contracts/mcp-permissions.mjs';
import { WEBHOOK_TYPES } from '../src/remote/webhook-protocol.mjs';
import { READ_SCOPE } from '../src/remote/config.mjs';
import { webhookReceiver } from './webhook-tls-fixture.mjs';
const scopes=[READ_SCOPE,'festapp:orders:read','festapp:webhooks:read','festapp:webhooks:write',WEBHOOK_BUYER_DATA_SCOPE];

test('webhook migration installs when application database pg_cron is disabled',options,async t=>{
 const db=await openDisposableDatabase(connection,{administrative:true});
 t.after(async()=>{try{await db.query('ROLLBACK');}finally{await db.end();}});
 await db.query('BEGIN');
 const args=(await db.query("SELECT pg_get_function_identity_arguments('cron.schedule(text,text,text)'::regprocedure) args")).rows[0].args;
 await db.query(`CREATE OR REPLACE FUNCTION cron.schedule(${args}) RETURNS bigint LANGUAGE plpgsql AS $$
 BEGIN RAISE EXCEPTION 'pg_cron is disabled in isolated rehearsal databases'; END $$`);
 // Replay the actual schema migration at the production scheduler boundary.
 // Only the canonical control-plane installer may register the retention job.
 await db.query(readFileSync(new URL('../../../supabase/migrations/20261114120000_integration_webhooks.sql',import.meta.url),'utf8'));
 assert.equal((await db.query("SELECT to_regprocedure('public.purge_integration_webhooks_internal()') IS NOT NULL ready")).rows[0].ready,true);
 await db.query(readFileSync(new URL('../../../supabase/migrations/20261201150000_payment_received_webhook.sql',import.meta.url),'utf8'));
 const locks=await db.query(`SELECT mode FROM pg_locks WHERE pid=pg_backend_pid()
  AND relation IN ('eshop.orders'::regclass,'eshop.transactions'::regclass,'eshop.stripe_payment_movements'::regclass,'eshop.barion_movements'::regclass,'eshop.gopay_movements'::regclass)
  AND mode<>'AccessShareLock'`);
 assert.deepEqual(locks.rows,[],'no financial backfill or write fence during webhook upgrade');
});


async function setup(t){
 const s=await formFixture(t),{db,f}=s;
 let drop=false;const errors=[];
 const remote=await apiSetup(t,{userId:f.actor,profileValue:profile(undefined,f.org),apiPolicy:{
  allowedScopes:scopes,allowedOperations:['context.inspect','access.inspect',...webhookDescriptors.map(d=>d.id)]},
  fetchImpl:async(url,init)=>{
   if(!url.pathname.startsWith('/rest/v1/rpc/'))return;
   const name=url.pathname.split('/').at(-1);
   if(!['integration_webhook_api_v1','get_operator_access_v1'].includes(name))return;
   await db.query('SAVEPOINT rpc');
   try{
    const args=JSON.parse(init.body),keys=Object.keys(args);
    const data=(await db.query('select '+name+'('+keys.map((n,i)=>n+'=> $'+(i+1)).join(',')+') value',Object.values(args))).rows[0].value;
    await db.query('RELEASE SAVEPOINT rpc');
    if(drop&&name==='integration_webhook_api_v1'){drop=false;return reply({code:'fixture_drop'},503);}
    return reply(data);
   }catch(error){await db.query('ROLLBACK TO SAVEPOINT rpc');await db.query('RELEASE SAVEPOINT rpc');errors.push({name,code:error.code,message:error.message});return reply({code:error.code,message:error.message},error.code==='42501'?403:400);}
  }});
 await db.query('SET LOCAL ROLE authenticated');
 const {tokens}=await connect(remote,{scope:scopes.join(' '),occasionIds:[String(f.occasion)],consentFields:{sensitivePermission:WEBHOOK_BUYER_DATA_SCOPE}});
 async function call(operation,args,status=200){const r=await apiRequest(remote,tokens,'webhooks.'+operation,{occasionId:f.occasion,...args});const body=await r.json();assert.equal(r.status,status,JSON.stringify({body,errors}));return body;}
 return{...s,remote,tokens,call,errors,drop:()=>{drop=true;}};
}
async function checkout(s,{command=randomUUID(),email='jana-'+randomUUID()+'@example.invalid',extra={}}={}){
 const {db,f,made}=s;
 await db.query('RESET ROLE');
 await db.query('update forms set is_open=true where id=$1',[made.formId]);
 const key=(await db.query('select key from forms where id=$1',[made.formId])).rows[0].key;
 const order={...input(s,email),...extra,form:key,payment_method:'bank'};
 // Actual anonymous public checkout, not a fabricated outbox row.
 await db.query("select set_config('request.jwt.claim.sub','',true),set_config('request.jwt.claim.role','anon',true)");
 await db.query('SET LOCAL ROLE anon');
 const value=(await db.query('select create_ticket_order_client_sync_v1($1,$2,$3) value',[order,command,randomUUID()])).rows[0].value;
 await db.query('RESET ROLE');
 await db.query("select set_config('request.jwt.claim.sub',$1,true),set_config('request.jwt.claim.role','authenticated',true)",[f.actor]);
 await db.query('SET LOCAL ROLE authenticated');
 assert.equal(value.code,200,JSON.stringify(value));return value;
}
const creation=(s,extra={})=>({commandId:randomUUID(),expectedContractVersion:1,eventTypes:[WEBHOOK_TYPES.orderCreated],url:'https://hooks.example.com/festapp',formId:s.made.formId,...extra});

async function routeKey(db,sid){
 return (await db.query('select coalesce(route_key,id) as route from integration_webhook_subscriptions where id=$1',[sid])).rows[0].route;
}

test('real API/OAuth -> anonymous checkout -> durable SQL -> signed TLS, retry, redelivery, rotation, pause and deletion',options,async t=>{
 const s=await setup(t),sink=await webhookReceiver(t),{db,remote,call}=s;
 const args=creation(s),created=(await call('create',args)).data;
 assert.match(created.signingSecret,/^whsec_/);const sid=created.subscription.id;
 assert.equal((await call('create',args)).data.signingSecret,created.signingSecret);
 assert.equal((await call('list',{})).data.subscriptions.length,1);
 await db.query('RESET ROLE');
 const ticketField=Number((await db.query("insert into form_fields(form,title,type,is_ticket_field,is_hidden) values($1,'Stravování','text',true,false) returning id",[s.made.formId])).rows[0].id);
 await db.query('SET LOCAL ROLE authenticated');
 const emailField=s.made.authoring.fields.find(x=>x.type==='email'),customerEmail='jana-'+randomUUID()+'@example.invalid';
 const initial=await checkout(s,{email:customerEmail,extra:{private_token:'never-in-public-event',phone:'+420777123456',fields:[{[emailField.id]:customerEmail}],ticket:input(s).ticket.map(x=>({...x,fields:[...x.fields,{[ticketField]:'Bezlepková strava'}]}))}});const orderId=Number(initial.data.order.id);
 await db.query('RESET ROLE');assert.equal((await db.query('select count(*) n from integration_webhook_events where order_id=$1',[orderId])).rows[0].n,'1');
 // Duplicate producer invocation cannot duplicate the durable fact or recipient.
 await db.query('select emit_order_webhook_internal($1)',[orderId]);
 const pending=(await db.query('select pending_recipients from integration_webhook_events where order_id=$1',[orderId])).rows[0];
 assert.deepEqual(pending.pending_recipients,[await routeKey(db,sid)]);
 assert.equal((await db.query('select count(*) n from integration_webhook_deliveries where subscription=$1',[sid])).rows[0].n,'0');
 await db.query('SET LOCAL ROLE authenticated');
 const audit=[];const worker=createWebhookWorker({config:remote.config,storage:remote.storage,fetchImpl:remote.owner.fetch,send:sink.send,audit:x=>audit.push(x)});t.after(()=>worker.close());
 const grant=remote.storage.values('Delegation')[0];
 remote.storage.putUntil('Delegation',grant.id,{...grant,permissions:grant.permissions.filter(scope=>scope!==WEBHOOK_BUYER_DATA_SCOPE)},grant.expiresAt);
 await worker.drain();
 assert.equal(sink.receipts.length,0,'A previously active webhook cannot disclose without the separate approval');
 assert.equal(audit.at(-1)?.event,'webhook_blocked');
 remote.storage.putUntil('Delegation',grant.id,grant,grant.expiresAt);
 sink.status(503);await worker.drain();assert.equal(sink.receipts.length,1,JSON.stringify({audit,errors:s.errors}));sink.verify(sink.receipts[0],created.signingSecret);
 const snapshot=sink.receipts[0].body,ev=JSON.parse(snapshot);assert.equal(ev.data.orderId,orderId);assert.equal(ev.data.customer.email,customerEmail);assert.equal(ev.data.customer.phone,'+420777123456');assert(!snapshot.includes('ticket_symbol'));assert(!snapshot.includes('private_token'));assert(!snapshot.includes('never-in-public-event'));assert.equal(ev.data.responses[0][String(emailField.id)],customerEmail);assert.equal(ev.data.tickets[0].responses[0][String(ticketField)],'Bezlepková strava');
 await db.query('RESET ROLE');
 await db.query("update eshop.orders set data=data||'{\"email\":\"changed@example.invalid\"}'::jsonb where id=$1",[orderId]);
 await db.query('update integration_webhook_deliveries set next_due=clock_timestamp() where subscription=$1',[sid]);await db.query('SET LOCAL ROLE authenticated');
 sink.status(202);await worker.drain();assert.equal(sink.receipts.length,2,JSON.stringify({audit,errors:s.errors}));assert.equal(sink.receipts[1].body,snapshot);assert.equal(sink.receipts[1].headers['webhook-id'],sink.receipts[0].headers['webhook-id']);
 let history=(await call('deliveries',{subscriptionId:sid})).data.deliveries;assert.equal(history[0].state,'succeeded');assert.equal(history[0].attempts,2);assert.equal(history[0].history.length,2);assert(!JSON.stringify(history).includes(customerEmail));
 const retryArgs={subscriptionId:sid,deliveryId:history[0].id,commandId:randomUUID()};await call('redeliver',retryArgs);await call('redeliver',retryArgs);await worker.drain();assert.equal(sink.receipts.length,3);assert.equal(sink.receipts[2].body,snapshot);
 const rotated=(await call('rotate_secret',{subscriptionId:sid,commandId:randomUUID(),expectedVersion:1})).data;assert.notEqual(rotated.signingSecret,created.signingSecret);assert.equal(rotated.subscription.version,2);
 const testArgs={subscriptionId:sid,commandId:randomUUID()};await call('test',testArgs);await call('test',testArgs);await worker.drain();assert.equal(sink.receipts.length,4);assert.equal(JSON.parse(sink.receipts[3].body).type,WEBHOOK_TYPES.test);sink.verify(sink.receipts[3],rotated.signingSecret);sink.verify(sink.receipts[3],created.signingSecret);
 const paused=(await call('update',{subscriptionId:sid,expectedVersion:2,commandId:randomUUID(),state:'paused'})).data;assert.equal(paused.subscription.version,3);
 await checkout(s,{email:'paused@example.invalid'});await worker.drain();assert.equal(sink.receipts.length,4);
 await call('update',{subscriptionId:sid,expectedVersion:3,commandId:randomUUID(),state:'active'});
 await call('delete',{subscriptionId:sid,expectedVersion:4,commandId:randomUUID()});assert.equal((await call('list',{})).data.subscriptions.length,0);
 await call('create',args,403);assert.equal(audit.some(x=>JSON.stringify(x).includes('example.com')),false);
});

test('SQL-response loss reconciles the same encrypted key/intent; stale version and changed command cannot mutate',options,async t=>{
 const s=await setup(t),args=creation(s);s.drop();await s.call('create',args,503);
 const intents=s.remote.storage.values('WebhookCommand');assert.equal(intents.length,1);const key=intents[0].config.secrets[0].key;
 const replay=(await s.call('create',args)).data;assert.equal(replay.signingSecret,key);assert.equal(replay.replayed,true);
 await s.call('create',{...args,url:'https://hooks.example.com/changed'},422);
 const target={subscriptionId:replay.subscription.id,expectedVersion:99,commandId:randomUUID(),state:'paused'};
 await s.call('update',target,409);
 // A known rejected conflict leaves the existing subscription usable. Only an
 // uncertain transport outcome retains its pending-command dispatch fence.
 assert.equal(s.remote.storage.values('WebhookSubscription')[0].pendingCommand,undefined);
});

test('live rights, tenant/resource binding and private table ACLs fence dispatch and command replay',options,async t=>{
 const s=await setup(t),{db,f}=s,created=(await s.call('create',creation(s))).data;
 for(const table of ['integration_webhook_events','integration_webhook_subscriptions','integration_webhook_deliveries','integration_webhook_commands'])
  for(const role of ['anon','authenticated','service_role'])assert.equal((await db.query('select has_table_privilege($1,$2,\'SELECT\') allowed',[role,'public.'+table])).rows[0].allowed,false);
 await checkout(s);
 const grant=s.remote.storage.values('Delegation')[0],owner=webhookDispatchOwner(s.remote.config,s.remote.storage,grant,{fetchImpl:s.remote.owner.fetch}),binding=webhookBinding(owner);
 await denied(db,'select integration_webhook_api_v1($1,$2,$3,$4,\'claim\',$5)',[f.occasion,f.org+1,f.unit,binding,{subscriptionId:created.subscription.id}]);
 await db.query('RESET ROLE');await db.query('update occasion_users set is_editor_order=false,is_editor_order_view=false,is_manager=false,is_editor=false,is_editor_view=false where occasion=$1',[f.occasion]);await db.query('update unit_users set is_manager=false,is_editor=false,is_editor_view=false where unit=$1',[f.unit]);await db.query('SET LOCAL ROLE authenticated');
 let sent=0;const worker=createWebhookWorker({config:s.remote.config,storage:s.remote.storage,fetchImpl:s.remote.owner.fetch,send:async()=>{sent++;return {status:202};}});await worker.drain();await worker.close();assert.equal(sent,0);
 await s.call('list',{},403);
});

test('real SQL leases serialize claimants, recover after restart, reject stale completion and hide uncommitted/rolled-back events',options,async t=>{
 const s=await formFixture(t),{db,f}=s,binding='a'.repeat(64),sid=randomUUID();
 const params=[f.occasion,f.org,f.unit,binding];
 const rpc=async(c,action,args)=>(await c.query('select integration_webhook_api_v1($1,$2,$3,$4,$5,$6) value',[...params,action,{subscriptionId:sid,...args}])).rows[0].value;
 await rpc(db,'create',{commandId:randomUUID(),expiresAt:new Date(Date.now()+86400000).toISOString(),formId:s.made.formId});
 const first=await checkout(s);await db.query('COMMIT');
 const {openDisposableDatabase}=await import('./postgres.mjs');
 const a=await openDisposableDatabase(process.env.FESTAPP_MCP_TEST_DATABASE_URL),b=await openDisposableDatabase(process.env.FESTAPP_MCP_TEST_DATABASE_URL);
 t.after(async()=>{await a.query('ROLLBACK');await b.query('ROLLBACK');await a.end();await b.end();});
 async function begin(c){await c.query('BEGIN');await c.query("SET LOCAL statement_timeout='5s'");await c.query("select set_config('request.jwt.claim.sub',$1,true),set_config('request.jwt.claim.role','authenticated',true)",[f.actor]);await c.query('SET LOCAL ROLE authenticated');}
 await begin(a);const one=await rpc(a,'claim',{});assert(one.id);
 await begin(b);const competing=rpc(b,'claim',{});await a.query('COMMIT');assert.deepEqual(await competing,{});await b.query('COMMIT');
 await db.query('BEGIN');await db.query('RESET ROLE');await db.query("update integration_webhook_deliveries set lease_until=clock_timestamp()-interval '1 second' where id=$1",[one.id]);await db.query('COMMIT');
 await begin(b);const recovered=await rpc(b,'claim',{});assert.equal(recovered.id,one.id);assert.notEqual(recovered.lease,one.lease);assert.equal(recovered.attempt,2);await b.query('COMMIT');
 await begin(a);const stale=await rpc(a,'complete',{deliveryId:one.id,lease:one.lease,state:'succeeded',httpStatus:202,errorCategory:null,nextDue:null});assert.equal(stale.completed,false);await a.query('COMMIT');
 await begin(b);assert.equal((await rpc(b,'complete',{deliveryId:one.id,lease:recovered.lease,state:'succeeded',httpStatus:202,errorCategory:null,nextDue:null})).completed,true);await b.query('COMMIT');
 await db.query('BEGIN');const uncommitted=await checkout(s);const newOrder=Number(uncommitted.data.order.id);
 await begin(a);assert.deepEqual(await rpc(a,'claim',{}),{});await a.query('COMMIT');
 await db.query('COMMIT');await begin(a);const visible=await rpc(a,'claim',{});assert.equal(JSON.parse(visible.body).data.orderId,newOrder);await a.query('COMMIT');
 await db.query('BEGIN');await db.query('select id from forms where id=$1 for update',[s.made.formId]);
 await begin(a);const registering=a.query('select integration_webhook_api_v1($1,$2,$3,$4,\'create\',$5) value',[...params,{subscriptionId:randomUUID(),commandId:randomUUID(),formId:s.made.formId,expiresAt:new Date(Date.now()+86400000).toISOString()}]);
 // Give the contender a chance to wait on the already-held form lock.
 await new Promise(resolve=>setTimeout(resolve,30));
 await checkout(s);await db.query('COMMIT');assert((await registering).rows[0].value.subscription);await a.query('COMMIT');
 await db.query('BEGIN');await db.query("update integration_webhook_deliveries set state='pending',lease=null,lease_until=null,attempts=16,next_due='2000-01-01' where id=$1",[visible.id]);await db.query('COMMIT');
 await begin(a);assert.deepEqual(await rpc(a,'claim',{}),{});await a.query('COMMIT');
 assert.equal((await db.query('select state from integration_webhook_deliveries where id=$1',[visible.id])).rows[0].state,'exhausted');
 await db.query('BEGIN');await db.query("update integration_webhook_deliveries set state='pending',attempts=1,first_attempt_at=clock_timestamp()-interval '73 hours',next_due='2000-01-01' where id=$1",[visible.id]);await db.query('COMMIT');
 await begin(a);assert.deepEqual(await rpc(a,'claim',{}),{});await a.query('COMMIT');
 assert.equal((await db.query('select state from integration_webhook_deliveries where id=$1',[visible.id])).rows[0].state,'exhausted');
 await db.query('BEGIN');const rolled=await checkout(s);const rolledId=Number(rolled.data.order.id);await db.query('ROLLBACK');
 assert.equal((await db.query('select count(*) n from integration_webhook_events where order_id=$1',[rolledId])).rows[0].n,'0');
 // Mechanical FK deletion removes the private snapshot and makes replay impossible.
 await begin(db);await db.query('select delete_order_client_sync_v1($1,$2)',[Number(first.data.order.id),randomUUID()]);await db.query('COMMIT');
 assert.equal((await db.query('select count(*) n from integration_webhook_events where order_id=$1',[Number(first.data.order.id)])).rows[0].n,'0');
 await begin(b);await denied(b,'select integration_webhook_api_v1($1,$2,$3,$4,\'redeliver\',$5)',[...params,{subscriptionId:sid,commandId:randomUUID(),deliveryId:one.id}],'22023');await b.query('COMMIT');
});

test('retention does not depend on live consent; 410 disables, expiry and attempt bounds prevent more sends',options,async t=>{
 const s=await setup(t),{db}=s,created=(await s.call('create',creation(s))).data,sid=created.subscription.id;
 await s.call('test',{subscriptionId:sid,commandId:randomUUID()});
 const sink=await webhookReceiver(t);sink.status(410);
 const worker=createWebhookWorker({config:s.remote.config,storage:s.remote.storage,fetchImpl:s.remote.owner.fetch,send:sink.send});await worker.drain();await worker.drain();await worker.close();assert.equal(sink.receipts.length,1);
 const disabled=(await s.call('list',{})).data.subscriptions[0];assert.equal(disabled.state,'disabled');
 await s.call('update',{subscriptionId:sid,commandId:randomUUID(),expectedVersion:disabled.version,state:'paused'});
 await db.query('RESET ROLE');await db.query("update integration_webhook_events set created_at=clock_timestamp()-interval '8 days' where id in (select event from integration_webhook_deliveries where subscription=$1)",[sid]);
 await db.query("update integration_webhook_deliveries set state='pending' where subscription=$1",[sid]);
 await db.query('select purge_integration_webhooks_internal()');assert.equal((await db.query('select body from integration_webhook_events where id in(select event from integration_webhook_deliveries where subscription=$1)',[sid])).rows[0].body,null);
 assert.equal((await db.query('select state from integration_webhook_deliveries where subscription=$1',[sid])).rows[0].state,'exhausted');
 await db.query('SET LOCAL ROLE authenticated');const active=(await s.call('list',{})).data.subscriptions[0];await s.call('update',{subscriptionId:sid,commandId:randomUUID(),expectedVersion:active.version,state:'active'});await s.call('redeliver',{subscriptionId:sid,commandId:randomUUID(),deliveryId:(await s.call('deliveries',{subscriptionId:sid})).data.deliveries[0].id},422);
});

test('restart after HTTPS acceptance recovers the encrypted key and retries the same delivery; revocation removes dispatch material',options,async t=>{
 const s=await setup(t),{db,remote}=s,sink=await webhookReceiver(t),created=(await s.call('create',creation(s))).data;
 await checkout(s);
 let closed,worker;
 worker=createWebhookWorker({config:remote.config,storage:remote.storage,fetchImpl:remote.owner.fetch,send:async args=>{const result=await sink.send(args);closed=worker.close();return result;}});
 await worker.drain();await closed;assert.equal(sink.receipts.length,1);
 const {readFile}=await import('node:fs/promises');const {join}=await import('node:path');
 const bytes=await readFile(join(remote.root,'remote.sqlite'));assert.equal(bytes.includes(Buffer.from(created.signingSecret)),false);
 await remote.storage.close();
 const {openRemoteStorage}=await import('../src/remote/storage.mjs');const storage=await openRemoteStorage(remote.root,remote.key);
 try{
  assert.equal(storage.values('WebhookSubscription')[0].secrets[0].key,created.signingSecret);
  await db.query('RESET ROLE');await db.query("update integration_webhook_deliveries set lease_until=clock_timestamp()-interval '1 second' where subscription=$1",[created.subscription.id]);await db.query('SET LOCAL ROLE authenticated');
  const restarted=createWebhookWorker({config:remote.config,storage,fetchImpl:remote.owner.fetch,send:sink.send});await restarted.drain();await restarted.close();
  assert.equal(sink.receipts.length,2);assert.equal(sink.receipts[1].body,sink.receipts[0].body);assert.equal(sink.receipts[1].headers['webhook-id'],sink.receipts[0].headers['webhook-id']);sink.verify(sink.receipts[1],created.signingSecret);
  const grant=storage.values('Delegation')[0];storage.revoke(grant.id);assert.equal(storage.values('WebhookSubscription').length,0);assert.equal(storage.values('WebhookCommand').length,0);
 }finally{await storage.close();}
});

test('pending intent reconciles automatically and expired consent never dispatches',options,async t=>{
 const s=await setup(t),args=creation(s);s.drop();await s.call('create',args,503);
 const sink=await webhookReceiver(t),worker=createWebhookWorker({config:s.remote.config,storage:s.remote.storage,fetchImpl:s.remote.owner.fetch,send:sink.send});
 await worker.drain();assert.equal(s.remote.storage.values('WebhookCommand')[0].phase,'completed');assert.equal(s.remote.storage.values('WebhookSubscription')[0].pendingCommand,undefined);
 await checkout(s);const grant=s.remote.storage.values('Delegation')[0];s.remote.storage.putUntil('Delegation',grant.id,{...grant,expiresAt:Date.now()-1000},Date.now()+60000);
 await worker.drain();await worker.close();assert.equal(sink.receipts.length,0);
 await s.call('list',{},401);
});

test('a saturated delivery backlog leaves checkout and payment commits independent',options,async t=>{
 const s=await formFixture(t),{db,f,made}=s,sid=randomUUID();
 await db.query('select integration_webhook_api_v1($1,$2,$3,$4,\'create\',$5)',[f.occasion,f.org,f.unit,'b'.repeat(64),{subscriptionId:sid,commandId:randomUUID(),formId:made.formId,expiresAt:new Date(Date.now()+86400000).toISOString()}]);
 const paymentSubscription=randomUUID();
 const before=await checkout(s);
 const orderId=Number(before.data.order.id);
 await db.query("select integration_webhook_api_v1($1,$2,$3,$4,'create_typed',$5)",[f.occasion,f.org,f.unit,'b'.repeat(64),{
  subscriptionId:paymentSubscription,commandId:randomUUID(),formId:made.formId,expiresAt:new Date(Date.now()+86400000).toISOString(),
  eventTypes:[WEBHOOK_TYPES.orderPaymentReceived],
 }]);
 await db.query('RESET ROLE');
 const start=performance.now();
 await db.query("insert into integration_webhook_events(organization,occasion,event_type,body) select $1,$2,'net.festapp.webhook.test.v1','{}' from generate_series(1,100000)",[f.org,f.occasion]);
 await db.query('insert into integration_webhook_deliveries(subscription,event) select $1,id from integration_webhook_events where organization=$2 and order_id is null',[sid,f.org]);
 const key=(await db.query('select key from forms where id=$1',[made.formId])).rows[0].key;
 const result=(await db.query('select create_ticket_order_client_sync_v1($1,$2,$3) value',[{...input(s),form:key,payment_method:'bank'},randomUUID(),randomUUID()])).rows[0].value;
 assert.equal(result.code,200);
 const newOrderId=Number(result.data.order.id);
 assert.notEqual(newOrderId,orderId);
 assert.equal((await db.query('select count(*) n from eshop.orders where form=$1',[made.formId])).rows[0].n,'2');
 const event=(await db.query('select id,pending_recipients from integration_webhook_events where order_id=$1 and event_type=$2',[
  newOrderId,WEBHOOK_TYPES.orderCreated,
 ])).rows[0];
 assert.deepEqual(event.pending_recipients,[await routeKey(db,sid)]);
 assert.equal((await db.query('select count(*) n from integration_webhook_deliveries where event=$1',[event.id])).rows[0].n,'0');
 const payment=(await db.query(`select p.id,p.bank_account,p.currency_code from eshop.orders o
  join eshop.payment_info p on p.id=o.payment_info where o.id=$1`,[orderId])).rows[0];
 const movement=(await db.query(`insert into eshop.transactions(bank_account_id,amount,currency,date,transaction_type,ingest_source)
  values($1,1,$2,now(),'bank','fio_api') returning id`,[payment.bank_account,payment.currency_code])).rows[0].id;
 const pairing=(await db.query("select apply_transaction_pairing($1,$2,'test','system') value",[movement,payment.id])).rows[0].value;
 assert.equal(pairing.status,'paired');
 assert.equal((await db.query('select count(*) n from integration_webhook_events where order_id=$1 and pending_recipients @> array[$2::uuid]',[orderId,await routeKey(db,paymentSubscription)])).rows[0].n,'1');
 assert.equal((await db.query(`select count(*) n from integration_webhook_deliveries d
  join integration_webhook_events e on e.id=d.event where d.subscription=$1 and e.order_id is null`,[sid])).rows[0].n,'100000');
 assert.equal((await db.query('select count(*) n from integration_webhook_deliveries where subscription=$1',[paymentSubscription])).rows[0].n,'0');
 t.diagnostic('100000-row backlog fixture and independent commits: '+Math.round(performance.now()-start)+' ms');
});

test('a later test delivery cannot overtake the oldest eligible order receipt',options,async t=>{
 const s=await setup(t),{db,remote,call}=s;
 const {subscription:{id:sid}}=(await call('create',creation(s))).data;
 const health=async()=>(await db.query(readFileSync(new URL('../../../automation/webhooks/payment-delivery-health.sql',import.meta.url),'utf8'))).rows[0];
 await db.query('RESET ROLE');
 const before=await health();
 await db.query('SET LOCAL ROLE authenticated');
 const order=await checkout(s),orderId=Number(order.data.order.id);
 await db.query('RESET ROLE');
 await db.query("update integration_webhook_events set created_at=clock_timestamp()-interval '5 seconds' where order_id=$1",[orderId]);
 const pending=await health();
 assert.equal(pending.eligible_routes,before.eligible_routes,'the existing payment metrics remain payment-only');
 assert.equal(Number(pending.order_created_eligible_routes),Number(before.order_created_eligible_routes)+1);
 assert.ok(Number(pending.order_created_oldest_eligible_receipt_seconds)>=5);
 await db.query('SET LOCAL ROLE authenticated');
 await call('test',{subscriptionId:sid,commandId:randomUUID()});
 const received=[];
 const worker=createWebhookWorker({config:remote.config,storage:remote.storage,fetchImpl:remote.owner.fetch,send:async request=>{
  await request.beforeSend();received.push(JSON.parse(request.body));return {status:204};
 }});
 try{await worker.drain();await worker.drain();}finally{await worker.close();}
 assert.deepEqual(received.map(event=>event.type),[WEBHOOK_TYPES.orderCreated,WEBHOOK_TYPES.test]);
 assert.equal(received[0].data.orderId,orderId);
 await db.query('RESET ROLE');
 assert.equal((await health()).order_created_eligible_routes,before.order_created_eligible_routes);
});

test('idle dispatch avoids per-tick cleanup and paused/expired subscriptions make no backend calls',options,async t=>{
 const s=await setup(t),created=(await s.call('create',creation(s))).data,sid=created.subscription.id;
 const calls=[];
 const worker=createWebhookWorker({config:s.remote.config,storage:s.remote.storage,fetchImpl:async(url,init)=>{
  const location=new URL(url.url??url);
  calls.push({path:location.pathname,action:location.pathname.endsWith('/integration_webhook_api_v1')?JSON.parse(init.body).p_action:undefined});
  return s.remote.owner.fetch(url,init);
 }});t.after(()=>worker.close());
 await worker.drain();assert.deepEqual(calls.filter(c=>c.action).map(c=>c.action),['claim']);
 await s.call('update',{subscriptionId:sid,expectedVersion:1,commandId:randomUUID(),state:'paused'});
 calls.length=0;await worker.drain();assert.equal(calls.length,0,'paused endpoint must not refresh backend credentials or poll SQL');
 await s.call('update',{subscriptionId:sid,expectedVersion:2,commandId:randomUUID(),state:'active'});
 calls.length=0;await worker.drain();assert.deepEqual(calls.filter(c=>c.action).map(c=>c.action),['claim']);
 const local=s.remote.storage.values('WebhookSubscription')[0];
 s.remote.storage.putUntil('WebhookSubscription',local.binding+':'+local.id,{...local,expiresAt:Date.now()-1000},Date.now()+60000);
 calls.length=0;await worker.drain();assert.equal(calls.length,0,'expired endpoint must not refresh backend credentials or poll SQL');
});

test('SQL webhook registration defaults to created, validates eventTypes and tests payment-only subscriptions',options,async t=>{
 const s=await formFixture(t),{db,f}=s,binding='b'.repeat(64);
 const sql='select integration_webhook_api_v1($1,$2,$3,$4,$5,$6) value';
 const params=[f.occasion,f.org,f.unit,binding];
 await db.query('SET LOCAL ROLE authenticated');
 const rpc=async(action,args)=>(await db.query(sql,[...params,action,args])).rows[0].value;
 const create=extra=>({subscriptionId:randomUUID(),commandId:randomUUID(),expiresAt:new Date(Date.now()+86400000).toISOString(),...extra});
 const cases=[
  {input:create({}),expected:[WEBHOOK_TYPES.orderCreated]},
  {input:create({eventTypes:[WEBHOOK_TYPES.orderPaymentReceived]}),expected:[WEBHOOK_TYPES.orderPaymentReceived]},
  {input:create({eventTypes:[WEBHOOK_TYPES.orderCreated,WEBHOOK_TYPES.orderPaymentReceived]}),expected:[WEBHOOK_TYPES.orderCreated,WEBHOOK_TYPES.orderPaymentReceived]},
 ];
 for(const c of cases){
  const action=c.input.eventTypes?'create_typed':'create';
  const result=await rpc(action,c.input);assert.equal(result.subscription.id,c.input.subscriptionId);
  assert.deepEqual(result.eventTypes,c.input.eventTypes);
  assert.equal(Object.hasOwn(result.subscription,'eventTypes'),false,'released output stays unchanged');
  await db.query('RESET ROLE');
  const selected=(await db.query('select event_types from integration_webhook_subscriptions where id=$1',[c.input.subscriptionId])).rows[0].event_types;
  assert.deepEqual([...selected].sort(),[...c.expected].sort());
  await db.query('SET LOCAL ROLE authenticated');
  assert.equal((await rpc(action,c.input)).replayed,true);
 }
 for(const eventTypes of [[],['unknown'],[WEBHOOK_TYPES.test],[WEBHOOK_TYPES.orderCreated,'unknown'],[WEBHOOK_TYPES.orderPaymentReceived,WEBHOOK_TYPES.orderPaymentReceived],null,42,'payment',{}]){
  await denied(db,sql,[...params,'create_typed',create({eventTypes})],'22023');
 }
 await denied(db,sql,[...params,'create',create({eventTypes:[WEBHOOK_TYPES.orderPaymentReceived]})],'22023');
 const sid=cases[1].input.subscriptionId;
 const result=await rpc('test',{subscriptionId:sid,commandId:randomUUID()});assert(result.deliveryId);
 const job=await rpc('claim',{subscriptionId:sid});assert.equal(job.id,result.deliveryId);
 const {validateWebhookEvent}=await import('../src/remote/webhook-events.mjs');
 assert.equal(validateWebhookEvent(JSON.parse(job.body),f.occasion).type,WEBHOOK_TYPES.test);
 const proof=await rpc('authorize',{subscriptionId:sid,deliveryId:job.id,lease:job.lease,expectedVersion:job.version});
 assert.equal(proof.authorized,true,'synthetic test is authorized on a payment-only subscription');
});

test('payment producer SQL snapshots validate against the dispatch contract with and without a form',options,async t=>{
 const s=await formFixture(t),{db,f}=s,binding='c'.repeat(64),sid=randomUUID();
 await db.query('SET LOCAL ROLE authenticated');
 await db.query('select integration_webhook_api_v1($1,$2,$3,$4,\'create_typed\',$5)',[f.occasion,f.org,f.unit,binding,{
  subscriptionId:sid,commandId:randomUUID(),expiresAt:new Date(Date.now()+86400000).toISOString(),eventTypes:[WEBHOOK_TYPES.orderPaymentReceived],
 }]);
 const order=await checkout(s),orderId=Number(order.data.order.id);
 const {validateWebhookEvent}=await import('../src/remote/webhook-events.mjs');
 for(const formId of [s.made.formId,null]){
  const movement='contract:'+randomUUID();
  await db.query('RESET ROLE');
  await db.query('update eshop.orders set form=$2 where id=$1',[orderId,formId]);
  await db.query('select emit_payment_received_webhook_internal($1,$2,$3,$4,$5,$6,$7,$8)',[
   orderId,movement,'bank_transfer','12.3400000000000000','CZK','2026-11-30T12:00:00.123456Z',true,false,
  ]);
  const event=(await db.query('select body from integration_webhook_events where order_id=$1 and event_type=$2 and payment_movement=$3',[
   orderId,WEBHOOK_TYPES.orderPaymentReceived,movement,
  ])).rows[0];assert(event?.body,'actual SQL producer persisted an event body');
  const snapshot=JSON.parse(event.body),validated=validateWebhookEvent(snapshot,f.occasion);
  assert.deepEqual(validated,snapshot);
  assert.equal(validated.data.formId,formId);
  assert.equal(validated.subject,`orders/${orderId}`);
  assert.equal(validated.data.paidAt,'2026-11-30T12:00:00.123456Z');
  assert.equal(Number(validated.data.amount),12.34);
  assert.equal(validated.data.awaitingDecision,false);
  const deliveries=(await db.query('select count(*) n from integration_webhook_deliveries where event=$1 and subscription=$2',[validated.id,sid])).rows[0].n;
  assert.equal(deliveries,'0','the payment transaction never writes deliveries');
  const args=[f.occasion,f.org,f.unit,binding,{subscriptionId:sid}];
  const claim=async action=>(await db.query('select integration_webhook_api_v1($1,$2,$3,$4,$6,$5) job',[...args,action])).rows[0].job;
  assert.deepEqual(await claim('claim'),{},'legacy claim cannot materialize the payment');
  const job=await claim('claim_typed');assert.equal(job.eventId,validated.id);
  await db.query("update integration_webhook_deliveries set lease_until=clock_timestamp()-interval '1 second' where id=$1",[job.id]);
  assert.deepEqual(await claim('claim'),{},'legacy claim cannot consume a materialized payment even after lease expiry');
  assert.equal((await claim('claim_typed')).id,job.id,'retry uses the existing delivery identity');
  await db.query("update integration_webhook_deliveries set state='succeeded',lease=null,lease_until=null where id=$1",[job.id]);
 }
});

test('HTTP webhook create persists payment-only and combined filters and dispatches a payment-only test',options,async t=>{
 const s=await setup(t),{db}=s;
 const paymentOnly=(await s.call('create',creation(s,{eventTypes:[WEBHOOK_TYPES.orderPaymentReceived]}))).data;
 const combined=(await s.call('create',creation(s,{eventTypes:[WEBHOOK_TYPES.orderCreated,WEBHOOK_TYPES.orderPaymentReceived]}))).data;
 const paymentId=paymentOnly.subscription.id;
 await s.call('update',{subscriptionId:paymentId,commandId:randomUUID(),expectedVersion:1,url:'https://new-recipient.example/festapp'},422);
 const replacement=(await s.call('create',creation(s,{
  url:'https://new-recipient.example/festapp',eventTypes:[WEBHOOK_TYPES.orderPaymentReceived],
 }))).data;
 assert.notEqual(replacement.subscription.id,paymentId);
 assert.notEqual(replacement.signingSecret,paymentOnly.signingSecret);
 const paused=(await s.call('update',{subscriptionId:paymentId,commandId:randomUUID(),expectedVersion:1,state:'paused'})).data;
 const resumed=(await s.call('update',{subscriptionId:paymentId,commandId:randomUUID(),expectedVersion:paused.subscription.version,state:'active'})).data;
 assert.equal(resumed.subscription.state,'active');
 const binding=webhookBinding(webhookDispatchOwner(s.remote.config,s.remote.storage,s.remote.storage.values('Delegation')[0],{fetchImpl:s.remote.owner.fetch}));
 await denied(db,"select integration_webhook_api_v1($1,$2,$3,$4,'update',$5)",[s.f.occasion,s.f.org,s.f.unit,binding,{
  subscriptionId:paymentId,commandId:randomUUID(),expectedVersion:resumed.subscription.version,state:'active',
 }],'22023');
 await db.query('RESET ROLE');
 const subscriptions=(await db.query('select id,event_types from integration_webhook_subscriptions where id=ANY($1::uuid[])',[[paymentOnly.subscription.id,combined.subscription.id]])).rows;
 assert.deepEqual(subscriptions.find(x=>x.id===paymentOnly.subscription.id).event_types,[WEBHOOK_TYPES.orderPaymentReceived]);
 assert.deepEqual(subscriptions.find(x=>x.id===combined.subscription.id).event_types.sort(),[WEBHOOK_TYPES.orderCreated,WEBHOOK_TYPES.orderPaymentReceived].sort());
 await db.query('SET LOCAL ROLE authenticated');
 for(const eventTypes of [[],[WEBHOOK_TYPES.test],['unknown'],null,[WEBHOOK_TYPES.orderPaymentReceived,WEBHOOK_TYPES.orderPaymentReceived]])
  await s.call('create',creation(s,{eventTypes}),422);
 const missing=creation(s);delete missing.eventTypes;
 await s.call('create',missing,422); // SQL defaults omitted types; the released API still requires the list.
 const queued=(await s.call('test',{subscriptionId:paymentOnly.subscription.id,commandId:randomUUID()})).data;
 const received=[];
 const worker=createWebhookWorker({config:s.remote.config,storage:s.remote.storage,fetchImpl:s.remote.owner.fetch,send:async request=>{
  await request.beforeSend();received.push(request);return {status:204};
 }});
 try{await worker.drain();}finally{await worker.close();}
 assert.equal(received.length,1);assert.equal(received[0].deliveryId,queued.deliveryId);
 assert.equal(JSON.parse(received[0].body).type,WEBHOOK_TYPES.test);
 const delivery=(await s.call('deliveries',{subscriptionId:paymentOnly.subscription.id})).data.deliveries.find(x=>x.id===queued.deliveryId);
 assert.equal(delivery.state,'succeeded');
});

test('new runtime refuses payment registration against a legacy database without falling back',options,async t=>{
 const s=await setup(t);
 const released=readFileSync(new URL('../../../supabase/migrations/20261114120000_integration_webhooks.sql',import.meta.url),'utf8');
 const legacyRpc=released.match(/CREATE OR REPLACE FUNCTION public\.integration_webhook_api_v1\([\s\S]*?\nEND \$\$;/)?.[0];
 assert(legacyRpc,'released migration owns the legacy RPC');
 await s.db.query('RESET ROLE');
 await s.db.query(legacyRpc);
 await s.db.query('SET LOCAL ROLE authenticated');
 await s.call('create',creation(s,{eventTypes:[WEBHOOK_TYPES.orderPaymentReceived]}),422);
 await s.db.query('RESET ROLE');
 assert.equal((await s.db.query('select count(*) n from integration_webhook_subscriptions where occasion=$1',[s.f.occasion])).rows[0].n,'0');
 await s.db.query('SET LOCAL ROLE authenticated');
 await s.call('create',creation(s));
});

test('a backed-off payment leaves newer receipts eligible and retention records unclaimed expiry',options,async t=>{
 const s=await formFixture(t),{db,f}=s,binding='d'.repeat(64),sid=randomUUID();
 const rpc=async(action,more={})=>(await db.query('select integration_webhook_api_v1($1,$2,$3,$4,$5,$6) value',[
  f.occasion,f.org,f.unit,binding,action,{subscriptionId:sid,...more},
 ])).rows[0].value;
 await rpc('create_typed',{commandId:randomUUID(),expiresAt:new Date(Date.now()+86400000).toISOString(),
  eventTypes:[WEBHOOK_TYPES.orderPaymentReceived]});
 const order=await checkout(s),orderId=Number(order.data.order.id);
 await db.query('RESET ROLE');
 async function record(identity){
  await db.query("select emit_payment_received_webhook_internal($1,$2,'bank_transfer',10,'CZK',now(),false,false)",[orderId,identity]);
  return (await db.query('select id from integration_webhook_events where order_id=$1 and payment_movement=$2',[orderId,identity])).rows[0].id;
 }
 const first=await record('contract:first');
 const health=async()=>(await db.query(readFileSync(new URL('../../../automation/webhooks/payment-delivery-health.sql',import.meta.url),'utf8'))).rows[0];
 const before=await health();
 assert.equal(before.eligible_routes,'1');
 assert.ok(Number(before.oldest_eligible_receipt_seconds)>=0);
 await db.query("update integration_webhook_subscriptions set state='paused' where id=$1",[sid]);
 assert.equal((await health()).inactive_routes,'1');
 await db.query("update integration_webhook_subscriptions set state='active' where id=$1",[sid]);
 const one=await rpc('claim_typed');
 assert.equal(one.eventId,first);
 assert.equal((await db.query('select pending_recipients from integration_webhook_events where id=$1',[first])).rows[0].pending_recipients,null);
 const retry=(await rpc('complete',{deliveryId:one.id,lease:one.lease,state:'pending',httpStatus:500,
  errorCategory:null,nextDue:new Date(Date.now()+60_000).toISOString()}));
 assert.equal(retry.completed,true);
 const second=await record('contract:second');
 assert.equal((await rpc('claim_typed')).eventId,second,'first receipt backoff cannot prevent the next first attempt');
 const expired=await record('contract:expired');
 await db.query("update integration_webhook_events set created_at=clock_timestamp()-interval '8 days' where id=$1",[expired]);
 await db.query(`insert into integration_webhook_events(organization,occasion,event_type,body,created_at)
  select $1,$2,'net.festapp.webhook.test.v1','{}',clock_timestamp()-interval '9 days'
  from generate_series(1,10000)`,[f.org,f.occasion]);
 await db.query('select purge_integration_webhooks_internal()');
 const pending=(await db.query('select body,pending_recipients from integration_webhook_events where id=$1',[expired])).rows[0];
 assert.ok(pending.body,'an event beyond the retention batch remains for the next sweep');
 assert.deepEqual(pending.pending_recipients,[await routeKey(db,sid)]);
 await db.query('select purge_integration_webhooks_internal()');
 const retained=(await db.query(`select e.body,q.state,q.error_category,q.attempts from integration_webhook_events e
  join integration_webhook_deliveries q on q.event=e.id where e.id=$1 and q.subscription=$2`,[expired,sid])).rows[0];
 assert.deepEqual(retained,{body:null,state:'exhausted',error_category:'expired',attempts:0});
 assert.equal((await health()).expired_without_attempt_last_24h,'1');
});
