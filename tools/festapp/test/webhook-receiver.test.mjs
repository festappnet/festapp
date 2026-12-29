import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { DatabaseSync } from 'node:sqlite';
import { receiver, verifyWebhook } from '../examples/webhook-receiver.mjs';
import { signWebhook, createWebhookEvent, serializeWebhookEvent, WEBHOOK_TYPES } from '../src/remote/webhook-protocol.mjs';
const secret='whsec_'+Buffer.alloc(32,2).toString('base64'),deliveryId='11111111-1111-4111-8111-111111111111';
test('example receiver verifies raw bytes/time and acknowledges only its deduplicated durable inbox',async t=>{
 const dir=await mkdtemp(join(tmpdir(),'festapp-receiver-')),file=join(dir,'inbox.sqlite');
 const server=receiver({secret,file});await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
 t.after(async()=>{await new Promise(resolve=>server.close(resolve));await rm(dir,{recursive:true,force:true});});
 const event=createWebhookEvent({eventId:deliveryId,organizationId:1,orderId:7,type:WEBHOOK_TYPES.orderCreated,occurredAt:new Date().toISOString(),data:{orderId:7}});
 const body=serializeWebhookEvent(event),timestamp=Math.floor(Date.now()/1000),headers=signWebhook({body,deliveryId,secrets:[secret],timestamp});
 assert.equal(verifyWebhook(Buffer.from(body),headers,secret,timestamp),true);
 assert.equal(verifyWebhook(Buffer.from(body+' '),headers,secret,timestamp),false);
 assert.equal(verifyWebhook(Buffer.from(body),headers,secret,timestamp+301),false);
 assert.equal(verifyWebhook(Buffer.from(body),headers,secret,timestamp-301),false);
 const url=`http://127.0.0.1:${server.address().port}/webhooks/festapp`;
 for(let i=0;i<2;i++)assert.equal((await fetch(url,{method:'POST',headers,body})).status,202);
 const second=signWebhook({body,deliveryId:'22222222-2222-4222-8222-222222222222',secrets:[secret],timestamp});
 assert.equal((await fetch(url,{method:'POST',headers:second,body})).status,202);
 const db=new DatabaseSync(file);assert.equal(db.prepare('select count(*) n from inbox').get().n,1);db.close();
 assert.equal((await fetch(url,{method:'POST',headers,body:body+' '})).status,401);
});

test('example receiver durably accepts payment notifications and deduplicates events independently of purchase identity',async t=>{
 const {Readable}=await import('node:stream');
 const dir=await mkdtemp(join(tmpdir(),'festapp-payment-receiver-')),file=join(dir,'inbox.sqlite');
 const server=receiver({secret,file});
 t.after(async()=>{await new Promise(resolve=>server.close(resolve));await rm(dir,{recursive:true,force:true});});
 // Exercise the HTTP request listener and real durable inbox without requiring
 // a listening socket. Signature verification sees the exact streamed bytes.
 const post=(body,headers)=>new Promise(resolve=>{
  const req=Readable.from([Buffer.from(body)]);Object.assign(req,{method:'POST',url:'/webhooks/festapp',headers});
  let status;const res={writeHead:value=>{status=value;},end:()=>resolve(status)};
  server.emit('request',req,res);
 });
 const event=createWebhookEvent({eventId:deliveryId,organizationId:1,orderId:7,type:WEBHOOK_TYPES.orderPaymentReceived,occurredAt:new Date().toISOString(),data:{
  orderId:7,occasionId:8,formId:null,paymentId:'transaction:42:order:7',method:'bank_transfer',amount:'20.00',currency:'CZK',
  paidTotal:'20.00',orderPrice:'100.00',remaining:'80.00',fullyPaid:false,late:false,awaitingDecision:false,
  paidAt:'2026-11-30T12:00:00Z',transactionId:'shared-purchase',customer:{name:'Jana',surname:null,email:'jana@example.invalid',phone:null},
 }});
 const timestamp=Math.floor(Date.now()/1000),body=serializeWebhookEvent(event);
 const headers=signWebhook({body,deliveryId,secrets:[secret],timestamp});
 for(let i=0;i<2;i++)assert.equal(await post(body,headers),202);
 const secondId='22222222-2222-4222-8222-222222222222';
 assert.equal(await post(body,signWebhook({body,deliveryId:secondId,secrets:[secret],timestamp})),202);
 const next=serializeWebhookEvent({...event,id:secondId,data:{...event.data,paymentId:'transaction:43:order:7',paidTotal:'40.00',remaining:'60.00'}});
 assert.equal(await post(next,signWebhook({body:next,deliveryId:secondId,secrets:[secret],timestamp})),202);
 assert.equal(await post(body+' ',headers),401);
 const unsupported=JSON.stringify({...event,type:'net.festapp.order.unknown.v1'});
 assert.equal(await post(unsupported,signWebhook({body:unsupported,deliveryId:secondId,secrets:[secret],timestamp})),400);
 const db=new DatabaseSync(file);
 try{
  const rows=db.prepare('select body,state from inbox order by event_id').all();
  assert.equal(rows.length,2);
  assert.equal(rows[0].body,body);assert.equal(rows[1].body,next);
  assert.deepEqual(rows.map(x=>x.state),['pending','pending']);
 }finally{db.close();}
});

test('example receiver persists signed organizer cancellation and check-in notifications',async t=>{
 const dir=await mkdtemp(join(tmpdir(),'festapp-organizer-receiver-'));
 const file=join(dir,'inbox.sqlite');
 const server=receiver({secret,file});
 await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
 t.after(async()=>{
  await new Promise(resolve=>server.close(resolve));
  await rm(dir,{recursive:true,force:true});
 });
 const url=`http://127.0.0.1:${server.address().port}/webhooks/festapp`;
 const timestamp=Math.floor(Date.now()/1000);
 const cancellation={
  specversion:'1.0',
  id:deliveryId,
  source:'https://api.festapp.net/integrations/organizations/1',
  type:'net.festapp.order.cancelled.v1',
  subject:'orders/7',
  time:new Date().toISOString(),
  datacontenttype:'application/json',
  data:{orderId:7,occasionId:8,formId:null},
 };
 const checkIn={
  ...cancellation,
  id:'22222222-2222-4222-8222-222222222222',
  type:'net.festapp.ticket.checked_in.v1',
  subject:'tickets/9',
  data:{...cancellation.data,ticketId:9},
 };
 for(const event of [cancellation,checkIn]){
  const body=JSON.stringify(event);
  const headers=signWebhook({body,deliveryId:event.id,secrets:[secret],timestamp});
  for(let attempt=0;attempt<2;attempt++){
   assert.equal((await fetch(url,{method:'POST',headers,body})).status,202);
  }
 }
 const db=new DatabaseSync(file);
 try{
  const rows=db.prepare('select body,state from inbox order by event_id').all();
  assert.deepEqual(rows.map(row=>JSON.parse(row.body)),[cancellation,checkIn]);
  assert.deepEqual(rows.map(row=>row.state),['pending','pending']);
 }finally{db.close();}
});
