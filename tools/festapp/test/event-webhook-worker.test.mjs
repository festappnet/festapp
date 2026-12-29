import test from 'node:test';
import assert from 'node:assert/strict';
import { createEventWebhookWorker } from '../src/remote/event-webhook-worker.mjs';
import { createWebhookWorker } from '../src/remote/webhook-worker.mjs';
import { createWebhookSender } from '../src/remote/webhook-delivery.mjs';
import { organizerWebhookTypes, validateWebhookEvent } from '../src/remote/webhook-events.mjs';
import { WEBHOOK_TYPES } from '../src/remote/webhook-protocol.mjs';
import { webhookReceiver } from './webhook-tls-fixture.mjs';
const key=Buffer.alloc(32,7).toString('base64url'),secret='whsec_'+Buffer.alloc(32,1).toString('base64');
const profile={backendOrigin:'https://backend.example.com',publicApiKey:'public',tenantId:'a'},config={profile};
function job(extra={}){
 const body={specversion:'1.0',id:'11111111-1111-4111-8111-111111111111',type:WEBHOOK_TYPES.orderPaymentReceived,source:'https://api.festapp.net/integrations/organizations/1',subject:'orders/1',time:new Date().toISOString(),datacontenttype:'application/json',data:{orderId:1,occasionId:2,formId:3,paymentId:'cash:1',method:'cash',amount:'10',currency:'CZK',paidTotal:'10',orderPrice:'10',remaining:'0',fullyPaid:true,late:false,awaitingDecision:null,paidAt:new Date().toISOString(),transactionId:null,customer:{name:null,surname:null,email:null,phone:null}}};
 return {id:'22222222-2222-4222-8222-222222222222',eventId:body.id,lease:'33333333-3333-4333-8333-333333333333',version:1,occasionId:2,organizationId:1,url:'https://hooks.example.com/payment',destinationHost:'hooks.example.com',body:JSON.stringify(body),...extra};
}
function setup({jobs=[job()],authorize,send,configValue=config,rpcError,clock,...options}={}){
 const calls=[],audit=[],queue=[...jobs];
 const client={rpc(name,args){assert.equal(name,'event_webhook_worker_v1');assert.equal(args.p_key,key);return {abortSignal:async signal=>{
  calls.push({action:args.p_action,input:args.p_input,signal});
  if(rpcError)return {error:rpcError};
  return {data:args.p_action==='claim'?queue.shift()??{}:args.p_action==='authorize'?(await authorize?.(args.p_input,signal))??{authorized:true,keys:[{key:secret}],attempt:1,firstAttemptAt:new Date().toISOString(),now:new Date().toISOString()}:{completed:true}};
 }};}};
 const worker=createEventWebhookWorker({config:configValue,eventWebhookWorkerKey:key,clientForProfile:()=>client,send,audit:r=>audit.push(r),...(clock?{now:clock}:{}),...options});
 return {worker,calls,audit};
}
test('event worker signs exact contact-free order and payment bodies with keys from authorize',async t=>{
 const sink=await webhookReceiver(t);
 const payment=job();
 const orderEnvelope={...JSON.parse(payment.body),type:WEBHOOK_TYPES.orderCreated,data:{orderId:1,occasionId:2,formId:3}};
 const order=job({body:JSON.stringify(orderEnvelope)});
 const cancelled=job({body:JSON.stringify({...orderEnvelope,type:'net.festapp.order.cancelled.v1'})});
 const admitted=job({body:JSON.stringify({...orderEnvelope,type:'net.festapp.ticket.checked_in.v1',subject:'tickets/7',data:{...orderEnvelope.data,ticketId:7}})});
 for(const item of [payment,order,cancelled,admitted]){
  const s=setup({jobs:[item],send:sink.send});t.after(()=>s.worker.close());
  await s.worker.drain();
  sink.verify(sink.receipts.at(-1),secret);
  assert.equal(s.calls.find(c=>c.action==='complete').input.state,'succeeded');
  assert.equal(s.calls.find(c=>c.action==='authorize').input.version,1);
  assert(!JSON.stringify(s.audit).includes(secret));assert(!JSON.stringify(s.audit).includes('https://'));
 }
 assert.equal(sink.receipts.length,4);
 for(const item of [cancelled,admitted]){
  const event=JSON.parse(item.body);
  assert(organizerWebhookTypes.includes(event.type));
  assert.throws(()=>validateWebhookEvent(event,2),'organizer-only event rejected by OAuth worker');
  for(const changed of [{...event,subject:'tickets/99'},{...event,data:{...event.data,ticketSymbol:'private'}},{...event,data:{...event.data,customer:{}}}])
   assert.throws(()=>validateWebhookEvent(changed,2,{strict:true}));
 }
 assert(!organizerWebhookTypes.includes(WEBHOOK_TYPES.test));
});
test('invalid body, contacts, host, source and occasion complete as blocked after authorization',async()=>{
 for(const change of [j=>{const b=JSON.parse(j.body);b.data.customer.email='private@example.com';j.body=JSON.stringify(b);},j=>j.destinationHost='other.example.com',j=>j.organizationId=3,j=>j.occasionId=4,j=>j.body='{invalid']){
  const j=job();change(j);let sent=0;const s=setup({jobs:[j],send:async()=>{sent++;}});
  await s.worker.drain();await s.worker.close();assert.equal(sent,0);assert.equal(s.calls.filter(c=>c.action==='authorize').length,1);const done=s.calls.find(c=>c.action==='complete').input;assert.equal(done.state,'blocked');assert.equal(done.errorCategory,'destination');assert.equal(done.retryInMs,null);assert.equal(s.audit[0].attempt,1);
 }
});
test('false authorization withholds delivery and never completes',async()=>{
 let requests=0;const send=createWebhookSender({resolve:async()=>[{address:'8.8.8.8',family:4}],requestImpl:()=>{requests++;}});
 const s=setup({send,authorize:()=>({authorized:false})});await s.worker.drain();await s.worker.close();assert.equal(requests,0);assert(!s.calls.some(c=>c.action==='complete'));
});
test('retry timing and exhaustion use authorize attempt; 410 exhausts',async()=>{
 for(const [attempt,status,state] of [[4,503,'pending'],[16,503,'exhausted'],[1,410,'exhausted']]){
  const s=setup({authorize:()=>({authorized:true,keys:[{key:secret}],attempt,firstAttemptAt:new Date().toISOString(),now:new Date().toISOString()}),send:async args=>{await args.beforeSend();return {status,errorCategory:'http'};}});
  await s.worker.drain();await s.worker.close();const done=s.calls.find(c=>c.action==='complete').input;assert.equal(done.state,state);if(state==='pending')assert(done.retryInMs>=30000);
 }
});
test('deadline before authorize records retry; close aborts an in-flight send',async()=>{
 const s=setup({send:createWebhookSender({resolve:()=>new Promise(()=>{}),timeoutMs:10})});await s.worker.drain();const done=s.calls.find(c=>c.action==='complete').input;assert.equal(done.state,'pending');assert.equal(done.errorCategory,'timeout');assert(done.retryInMs>0);await s.worker.close();
 let entered;const ready=new Promise(r=>entered=r);
 const b=setup({send:async args=>{await args.beforeSend();entered();return new Promise(resolve=>args.signal.addEventListener('abort',()=>resolve({status:null,errorCategory:'network'}),{once:true}));}});
 const drain=b.worker.drain();await ready;await b.worker.close();await drain;assert(!b.calls.some(c=>c.action==='complete'));
});
test('idle claims once per five seconds; deduplicates backend; errors back off with safe audit',async()=>{
 let now=0,tick,delay;const schedule=(fn,ms)=>{tick=fn;delay=ms;return {unref(){}};};
 const s=setup({jobs:[],configValue:{contexts:[{profile},{profile:{...profile,tenantId:'b'}}]},clock:()=>now,schedule,cancel:()=>{}});
 s.worker.start();await s.worker.drain();assert.equal(s.calls.length,1);assert.equal(delay,5000);now=5000;await tick();assert.equal(s.calls.length,2);await s.worker.close();
 const b=setup({jobs:[],rpcError:{code:'PGRST202',message:key+' https://private.example'},clock:()=>now,schedule,cancel:()=>{}});
 b.worker.start();await b.worker.drain();assert.equal(delay,60000);await b.worker.drain();assert.equal(b.calls.length,1);now+=60000;await tick();assert.equal(b.calls.length,2);assert.deepEqual(b.audit,[{event:'event_webhook_worker_unavailable'}]);await b.worker.close();
 const denied=setup({rpcError:{code:'42501',message:key},clock:()=>now});await denied.worker.drain();await denied.worker.drain();assert.equal(denied.calls.length,1);assert.deepEqual(denied.audit,[{event:'event_webhook_worker_unavailable'}]);await denied.worker.close();
});
test('two workers run independently and OAuth is not starved',async()=>{
 let release,entered;const waiting=new Promise(r=>release=r),ready=new Promise(r=>entered=r);
 const a=setup({authorize:async()=>{entered();await waiting;return {authorized:false};},send:async args=>{await args.beforeSend();return {withheld:true};}});
 const b=setup({send:async args=>{await args.beforeSend();return {status:202};}});
 const active=a.worker.drain();await ready;await b.worker.drain();assert(b.calls.some(c=>c.action==='complete'));
 let scans=0;const oauth=createWebhookWorker({config:{},storage:{values:()=>{scans++;return [];}}});await oauth.drain();assert.equal(scans,1);await oauth.close();release();await active;await Promise.all([a.worker.close(),b.worker.close()]);
});
test('without worker key no backend is polled',async()=>{
 const worker=createEventWebhookWorker({config,fetchImpl:()=>{throw Error('must not fetch');}});worker.start();await worker.drain();await worker.close();
});
test('supabase-js uses public profile key and POST RPC; close aborts the RPC',async()=>{
 let entered,aborted=false;const ready=new Promise(r=>entered=r),calls=[];
 const worker=createEventWebhookWorker({config,eventWebhookWorkerKey:key,fetchImpl:async(url,init)=>{
  calls.push({url:String(url),init});entered();return new Promise((resolve,reject)=>init.signal.addEventListener('abort',()=>{aborted=true;reject(init.signal.reason);},{once:true}));
 }});
 const running=worker.drain();await ready;await worker.close();await running;assert(aborted);
 assert.equal(calls.length,1);const {url,init}=calls[0];assert(url.endsWith('/rest/v1/rpc/event_webhook_worker_v1'));assert.equal(init.method,'POST');assert.equal(new Headers(init.headers).get('apikey'),profile.publicApiKey);
 assert.deepEqual(JSON.parse(init.body),{p_key:key,p_action:'claim',p_input:{orderCreated:true,eventTypes:organizerWebhookTypes}});
});
test('a timeout after authorization completes with retry metadata from authorize',async()=>{
 const s=setup({send:async args=>{await args.beforeSend();return {status:null,errorCategory:'timeout',retryAfterSeconds:0};}});
 await s.worker.drain();await s.worker.close();const done=s.calls.find(c=>c.action==='complete').input;assert.equal(done.state,'pending');assert.equal(done.errorCategory,'timeout');assert(done.retryInMs>0);
});
test('retry delay ignores a clock difference between the runtime and the database',async()=>{
 for(const skew of [-600000,600000]){
  const at=new Date(Date.now()+skew).toISOString();
  const s=setup({authorize:()=>({authorized:true,keys:[{key:secret}],attempt:2,firstAttemptAt:at,now:at}),send:async args=>{await args.beforeSend();return {status:503,errorCategory:'http'};}});
  await s.worker.drain();await s.worker.close();const done=s.calls.find(c=>c.action==='complete').input;
  assert.equal(done.state,'pending');assert(done.retryInMs>=7500&&done.retryInMs<=12500,String(done.retryInMs));assert.equal('nextDue' in done,false);
 }
});
test('protected secrets init, digest output and storage-only rekey preserve worker identity',async t=>{
 const {mkdtemp,readFile,writeFile,rm,chmod}=await import('node:fs/promises');
 const {tmpdir}=await import('node:os');const {join}=await import('node:path');const {spawnSync}=await import('node:child_process');const {createHash}=await import('node:crypto');
 const root=await mkdtemp(join(tmpdir(),'festapp-worker-key-'));t.after(()=>rm(root,{recursive:true,force:true}));
 const file=join(root,'secrets.json'),next=join(root,'next.json'),main=new URL('../src/remote/main.mjs',import.meta.url);
 const run=args=>spawnSync(process.execPath,[main.pathname,...args],{encoding:'utf8'});
 const initialized=run(['secrets','init',file]);assert.equal(initialized.status,0,initialized.stderr);
 const secrets=JSON.parse(await readFile(file,'utf8'));assert.match(secrets.eventWebhookWorkerKey,/^[A-Za-z0-9_-]{43}$/);
 const digest=run(['secrets','webhook-worker-hash',file]);assert.equal(digest.status,0,digest.stderr);assert.equal(digest.stdout,createHash('sha256').update(secrets.eventWebhookWorkerKey).digest('hex')+'\n');
 await writeFile(next,JSON.stringify({...secrets,storageKey:Buffer.alloc(32,8).toString('base64url')}),{mode:0o600});
 const rekey=run(['rekey-storage','--from-secrets',file,'--to-secrets',next,'--data',join(root,'data')]);assert.equal(rekey.status,0,rekey.stderr);
 await writeFile(next,JSON.stringify({...secrets,eventWebhookWorkerKey:key,storageKey:Buffer.alloc(32,9).toString('base64url')}));
 const changed=run(['rekey-storage','--from-secrets',file,'--to-secrets',next,'--data',join(root,'data')]);assert.equal(changed.status,1);assert(changed.stderr.includes('STORAGE_ONLY_ROTATION_REQUIRED'));
 await chmod(file,0o644);assert.equal(run(['secrets','webhook-worker-hash',file]).status,1);
});
test('busy cycles bound work to sixteen and four parallel sends while distinct backends progress',async()=>{
 let active=0,peak=0,sent=0;
 const s=setup({jobs:Array.from({length:100},()=>job()),send:async args=>{active++;peak=Math.max(peak,active);await args.beforeSend();await new Promise(r=>setImmediate(r));sent++;active--;return {status:202};}});
 await s.worker.drain();await s.worker.close();assert.equal(sent,16);assert.equal(peak,4);
 const calls=[];let entered;const ready=new Promise(r=>entered=r);
 const worker=createEventWebhookWorker({config:{contexts:[{profile},{profile:{...profile,backendOrigin:'https://second.example.com'}}]},eventWebhookWorkerKey:key,
  clientForProfile:p=>({rpc(){return {abortSignal:signal=>{calls.push(p.backendOrigin);if(p===profile){entered();return new Promise(resolve=>signal.addEventListener('abort',()=>resolve({data:{}}),{once:true}));}return Promise.resolve({data:{}});}};}})});
 worker.start();await ready;await new Promise(r=>setImmediate(r));assert.equal(calls.length,2);await worker.close();
});

test('DNS failures record attempts with growing backoff and exhaust at sixteen',async()=>{
 const delays=[];
 for(const attempt of [1,4,16]){
  const s=setup({authorize:()=>({authorized:true,attempt,firstAttemptAt:new Date().toISOString(),now:new Date().toISOString()}),send:createWebhookSender({resolve:async()=>{throw Error('DNS unavailable');}})});
  await s.worker.drain();await s.worker.close();assert.equal(s.calls.filter(c=>c.action==='authorize').length,1);
  const done=s.calls.find(c=>c.action==='complete').input;assert.equal(done.errorCategory,'network');assert.equal(s.audit[0].attempt,attempt);
  assert.equal(done.state,attempt===16?'exhausted':'pending');
  if(attempt===16)assert.equal(done.retryInMs,null);else delays.push(done.retryInMs);
 }
 assert(delays[0]>=3500);assert(delays[1]>delays[0]*4);
});
test('blocked DNS address completes as destination without dispatch or reading signing keys',async()=>{
 let requests=0;
 const s=setup({authorize:()=>({authorized:true,attempt:1,firstAttemptAt:new Date().toISOString(),now:new Date().toISOString(),get keys(){throw Error('must ignore signing keys');}}),
  send:createWebhookSender({resolve:async()=>[{address:'127.0.0.1',family:4}],requestImpl:()=>{requests++;}})});
 await s.worker.drain();await s.worker.close();assert.equal(requests,0);assert.equal(s.calls.filter(c=>c.action==='authorize').length,1);
 const done=s.calls.find(c=>c.action==='complete').input;assert.equal(done.state,'blocked');assert.equal(done.errorCategory,'destination');
});
test('denied fallback authorization never completes a transport or validation failure',async()=>{
 for(const jobs of [[job()],[job({body:'invalid'})]]){
  const s=setup({jobs,authorize:()=>({authorized:false}),send:createWebhookSender({resolve:async()=>{throw Error('DNS unavailable');}})});
  await s.worker.drain();await s.worker.close();assert.equal(s.calls.filter(c=>c.action==='authorize').length,1);assert(!s.calls.some(c=>c.action==='complete'));
 }
});
test('close during DNS resolution leaves the lease without authorizing or completing',async()=>{
 let entered;const ready=new Promise(r=>entered=r);
 const s=setup({send:createWebhookSender({resolve:()=>{entered();return new Promise(()=>{});}})});
 const running=s.worker.drain();await ready;await s.worker.close();await running;assert(!s.calls.some(c=>['authorize','complete'].includes(c.action)));
});
