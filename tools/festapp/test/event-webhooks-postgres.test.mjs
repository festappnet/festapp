import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomBytes, randomUUID } from 'node:crypto';
import { fixture, input } from './form-completion-fixtures.mjs';
import { connection, options } from './form-fixtures.mjs';
import { openDisposableDatabase } from './postgres.mjs';
import { createEventWebhookWorker } from '../src/remote/event-webhook-worker.mjs';
import { createWebhookWorker } from '../src/remote/webhook-worker.mjs';
import { webhookReceiver } from './webhook-tls-fixture.mjs';

const workerRpc=async(db,key,action,value={})=>(await db.query('select event_webhook_worker_v1($1,$2,$3) value',[key,action,value])).rows[0].value;
async function setup(t){
 const s=await fixture(t),{db,f}=s,key=randomBytes(32).toString('base64url');
 await db.query('RESET ROLE');
 await db.query('select provision_event_webhook_worker_internal($1)',[createHash('sha256').update(key).digest('hex')]);
 await workerRpc(db,key,'claim');
 await db.query('SET LOCAL ROLE authenticated');
 const created=(await db.query('select create_event_webhook($1,$2,$3,$4,$5,$6) value',[f.occasion,randomUUID(),randomUUID(),'Payments','https://hooks.example.com/payment',s.made.formId])).rows[0].value;
 return {...s,key,created,sid:created.webhook.id};
}
async function queue(s){return (await s.db.query('select test_event_webhook($1,$2,$3) value',[s.f.occasion,randomUUID(),s.sid])).rows[0].value;}
async function payment(s){
 const {db,f,made}=s;
 await db.query('RESET ROLE');await db.query('update forms set is_open=true where id=$1',[made.formId]);
 const form=(await db.query('select key from forms where id=$1',[made.formId])).rows[0].key;
 await db.query("select set_config('request.jwt.claim.sub','',true),set_config('request.jwt.claim.role','anon',true)");await db.query('SET LOCAL ROLE anon');
 const order=(await db.query('select create_ticket_order_client_sync_v1($1,$2,$3) value',[{...input(s),form,payment_method:'bank'},randomUUID(),randomUUID()])).rows[0].value;
 assert.equal(order.code,200,JSON.stringify(order));
 await db.query('RESET ROLE');
 const p=(await db.query('select p.id,p.bank_account,p.currency_code from eshop.orders o join eshop.payment_info p on p.id=o.payment_info where o.id=$1',[order.data.order.id])).rows[0];
 const movement=(await db.query("insert into eshop.transactions(bank_account_id,amount,currency,date,transaction_type,ingest_source) values($1,1,$2,now(),'bank','fio_api') returning id",[p.bank_account,p.currency_code])).rows[0].id;
 assert.equal((await db.query("select apply_transaction_pairing($1,$2,'test','system') value",[movement,p.id])).rows[0].value.status,'paired');
 await db.query("select set_config('request.jwt.claim.sub',$1,true),set_config('request.jwt.claim.role','authenticated',true)",[f.actor]);
 return Number(order.data.order.id);
}
function runtime(s,send){
 return createEventWebhookWorker({config:{profile:{backendOrigin:'https://backend.example.com',publicApiKey:'public',tenantId:'fixture'}},eventWebhookWorkerKey:s.key,send,
  clientForProfile:()=>({rpc(name,args){assert.equal(name,'event_webhook_worker_v1');return {abortSignal:async()=>({data:await workerRpc(s.db,args.p_key,args.p_action,args.p_input)})};}})});
}
test('real payment reaches signed TLS without contacts after creator loses access; OAuth revocation stays isolated',options,async t=>{
 const s=await setup(t),sink=await webhookReceiver(t),grantSid=randomUUID();
 await s.db.query("select integration_webhook_api_v1($1,$2,$3,$4,'create_typed',$5)",[s.f.occasion,s.f.org,s.f.unit,'a'.repeat(64),{subscriptionId:grantSid,commandId:randomUUID(),expiresAt:new Date(Date.now()+86400000).toISOString(),eventTypes:['net.festapp.order.payment_received.v1']}]);
 const orderId=await payment(s);
 await s.db.query('delete from occasion_users where "user"=$1',[s.f.actor]);await s.db.query('delete from unit_users where "user"=$1',[s.f.actor]);
 const eventWorker=runtime(s,sink.send);t.after(()=>eventWorker.close());
 let oauthCalls=0;
 const oauth=createWebhookWorker({config:{},storage:{values:()=>[{grantId:'revoked',state:'active',expiresAt:Date.now()+60000}],get:()=>({lifecycle:'legacy',expiresAt:Date.now()+60000,revoked:true})},ownerForGrant:()=>{oauthCalls++;throw Error('revoked grant');}});t.after(()=>oauth.close());
 await Promise.all([eventWorker.drain(),oauth.drain()]);assert.equal(oauthCalls,0);assert.equal(sink.receipts.length,1);
 assert.equal((await s.db.query('select count(*) n from integration_webhook_deliveries where subscription=$1',[grantSid])).rows[0].n,'0');
 sink.verify(sink.receipts[0],s.created.signingSecret);const body=JSON.parse(sink.receipts[0].body);assert.equal(body.data.orderId,orderId);assert.deepEqual(body.data.customer,{name:null,surname:null,email:null,phone:null});
 const d=(await s.db.query('select state,attempts from integration_webhook_deliveries where subscription=$1',[s.sid])).rows[0];assert.equal(d.state,'succeeded');assert.equal(d.attempts,1);
});
for(const action of ['pause','delete'])test(`${action} while claimed denies authorize without consuming an attempt`,options,async t=>{
 const s=await setup(t);await queue(s);await s.db.query('SET LOCAL ROLE anon');const job=await workerRpc(s.db,s.key,'claim');assert(job.id);
 await s.db.query('SET LOCAL ROLE authenticated');
 if(action==='pause')await s.db.query("select set_event_webhook_state($1,$2,$3,$4,'paused')",[s.f.occasion,randomUUID(),s.sid,job.version]);
 else await s.db.query('select delete_event_webhook($1,$2,$3,$4)',[s.f.occasion,randomUUID(),s.sid,job.version]);
 await s.db.query('SET LOCAL ROLE anon');assert.deepEqual(await workerRpc(s.db,s.key,'authorize',{deliveryId:job.id,lease:job.lease,version:job.version}),{authorized:false});
 await s.db.query('RESET ROLE');const d=(await s.db.query('select state,attempts,lease from integration_webhook_deliveries where id=$1',[job.id])).rows[0];assert.equal(d.attempts,0);assert.equal(d.lease,null);assert.equal(d.state,action==='pause'?'pending':'blocked');
});
test('two SQL sessions claim one live lease and authorize rechecks time after waiting on subscription',options,async t=>{
 const s=await setup(t),{db,key,sid}=s;await queue(s);await db.query('COMMIT');
 const a=await openDisposableDatabase(connection),b=await openDisposableDatabase(connection);
 t.after(async()=>{await a.query('ROLLBACK');await b.query('ROLLBACK');await a.query('RESET ROLE');await a.query('delete from integration_webhook_subscriptions where id=$1',[sid]);await a.query('delete from event_webhook_worker_keys where key_hash=$1',[createHash('sha256').update(key).digest('hex')]);await a.end();await b.end();});
 async function begin(c){await c.query('BEGIN');await c.query("SET LOCAL statement_timeout='5s'");await c.query('SET LOCAL ROLE anon');}
 await begin(a);const job=await workerRpc(a,key,'claim');assert(job.id);
 await begin(b);assert.deepEqual(await workerRpc(b,key,'claim'),{});await b.query('COMMIT');await a.query('COMMIT');
 assert.deepEqual(await workerRpc(b,key,'claim'),{},'a committed lease prevents a second claim');
 await db.query('BEGIN');await db.query('RESET ROLE');await db.query("update integration_webhook_deliveries set lease_until=clock_timestamp()+interval '200 milliseconds' where id=$1",[job.id]);await db.query('COMMIT');
 await db.query('BEGIN');await db.query('select id from integration_webhook_subscriptions where id=$1 for no key update',[sid]);
 await begin(b);let settled=false;const pending=workerRpc(b,key,'authorize',{deliveryId:job.id,lease:job.lease,version:job.version}).then(value=>{settled=true;return value;});
 await new Promise(resolve=>setTimeout(resolve,300));assert.equal(settled,false,'authorization waits for the real subscription lock');
 await db.query('COMMIT');assert.deepEqual(await pending,{authorized:false});await b.query('COMMIT');
 const row=(await db.query('select attempts from integration_webhook_deliveries where id=$1',[job.id])).rows[0];assert.equal(row.attempts,0);
});
test('a form-scoped webhook command and an event settings save take locks in one order',options,async t=>{
 const s=await setup(t),{db,f,made}=s;
 const sid=(await db.query('select create_event_webhook($1,$2,$3,$4,$5,$6) value',[f.occasion,randomUUID(),randomUUID(),'Scoped','https://hooks.example.com/scoped',made.formId])).rows[0].value.webhook.id;
 await db.query('RESET ROLE');await db.query('COMMIT');
 const command=await openDisposableDatabase(connection);
 t.after(async()=>{await command.query('ROLLBACK');await command.query('RESET ROLE');await command.query("delete from integration_webhook_subscriptions where id=any($1)",[[sid,s.sid]]);await command.query('delete from event_webhook_worker_keys where key_hash=$1',[createHash('sha256').update(s.key).digest('hex')]);await command.end();});
 await db.query('BEGIN');
 await db.query('select 1 from forms where occasion=$1 order by id for update',[f.occasion]);
 await command.query('BEGIN');await command.query("SET LOCAL statement_timeout='5s'");
 await command.query("select set_config('request.jwt.claim.sub',$1,true),set_config('request.jwt.claim.role','authenticated',true)",[f.actor]);await command.query('SET LOCAL ROLE authenticated');
 let settled=false;
 const pending=command.query("select set_event_webhook_state($1,$2,$3,1,'paused') value",[f.occasion,randomUUID(),sid]).then(r=>{settled=true;return r.rows[0].value;});
 await new Promise(resolve=>setTimeout(resolve,300));assert.equal(settled,false,'the command waits for the settings save');
 await db.query('select 1 from occasions where id=$1 for update',[f.occasion]);
 await db.query('COMMIT');assert.equal((await pending).webhook.state,'paused');await command.query('COMMIT');
});

test('the organizer catalog drives signed check-in and cancellation deliveries from real transitions',options,async t=>{
 const s=await setup(t),{db,f,made}=s,sink=await webhookReceiver(t);
 const worker=runtime(s,sink.send);t.after(()=>worker.close());
 await worker.drain();
 const settings=(await db.query('select get_event_webhooks($1) value',[f.occasion])).rows[0].value;
 const types=['net.festapp.ticket.checked_in.v1','net.festapp.order.cancelled.v1'];
 for(const type of types){
  assert(settings.supportedEventTypes.includes(type));
  assert(settings.eventCatalog.find(item=>item.id===type)?.labels.en);
 }
 await db.query("select set_event_webhook_state($1,$2,$3,1,'paused')",[f.occasion,randomUUID(),s.sid]);
 const created=(await db.query('select create_event_webhook_v2($1,$2,$3,$4,$5,$6,$7) value',
  [f.occasion,randomUUID(),randomUUID(),'Admission','https://hooks.example.com/entry',made.formId,types])).rows[0].value;
 const orderId=await payment(s);
 const ticketId=Number((await db.query('select distinct ticket from eshop.order_product_ticket where "order"=$1',[orderId])).rows[0].ticket);
 await db.query('SET LOCAL ROLE authenticated');
 await db.query('select update_ticket_to_used_ws($1)',[ticketId]);
 await db.query('select update_ticket_to_unused_ws($1)',[ticketId]);
 const cancel=await db.query('select storno_order_client_sync_v1($1,$2) value',[orderId,randomUUID()]);
 assert.equal(cancel.rows[0].value.status,'applied');
 await worker.drain();
 assert.equal(sink.receipts.length,2);
 const expected={orderId,occasionId:Number(f.occasion),formId:Number(made.formId)};
 for(const [index,receipt] of sink.receipts.entries()){
  sink.verify(receipt,created.signingSecret);
  const event=JSON.parse(receipt.body);
  assert.equal(event.type,types[index]);
  assert.equal(event.subject,index===0?`tickets/${ticketId}`:`orders/${orderId}`);
  assert.deepEqual(event.data,index===0?{...expected,ticketId}:expected);
 }
});
