import test from 'node:test';
import assert from 'node:assert/strict';
import { createWebhookEvent, WEBHOOK_TYPES } from '../src/remote/webhook-protocol.mjs';
import { validateWebhookEvent } from '../src/remote/webhook-events.mjs';
const eventId='11111111-1111-4111-8111-111111111111';
const event=()=>createWebhookEvent({eventId,organizationId:3,orderId:7,type:WEBHOOK_TYPES.orderCreated,occurredAt:'2026-11-14T12:00:00Z',data:{
 orderId:7,occasionId:8,formId:9,customer:{name:'Jana',surname:null,email:'jana@example.invalid',phone:null},
 responses:[{'10':true},{'11':['A','B']}],formFields:[{id:10,title:'Souhlas',type:'checkbox'}],tickets:[{id:12,responses:[{'13':'Bezlepková strava'}]}],
}});
test('outgoing event contract preserves typed answers and rejects additional disclosures before dispatch',()=>{
 assert.deepEqual(validateWebhookEvent(event(),8),event());
 for(const changed of [
  {...event(),data:{...event().data,paymentSecret:'private'}},
  {...event(),data:{...event().data,customer:{...event().data.customer,password:'private'}}},
  {...event(),data:{...event().data,tickets:[{id:12,responses:[],ticket_symbol:'private'}]}},
  {...event(),data:{...event().data,responses:[{internal_token:'private'}]}},
  {...event(),data:{...event().data,orderId:99}},
 ])assert.throws(()=>validateWebhookEvent(changed,8));
 assert.throws(()=>validateWebhookEvent(event(),99));
});
test('event-owned order creation accepts only the three order identifiers',()=>{
 const organizerEvent={...event(),data:{orderId:7,occasionId:8,formId:9}};
 assert.deepEqual(validateWebhookEvent(organizerEvent,8,{strict:true}),organizerEvent);
 assert.throws(()=>validateWebhookEvent(event(),8,{strict:true}));
 assert.throws(()=>validateWebhookEvent(organizerEvent,8));
 assert.throws(()=>validateWebhookEvent({...organizerEvent,data:{...organizerEvent.data,responses:[]}},8,{strict:true}));
});
test('synthetic event contract cannot be used to transport real customer data',()=>{
 const test=createWebhookEvent({eventId,organizationId:3,type:WEBHOOK_TYPES.test,occurredAt:'2026-11-14T12:00:00Z',data:{test:true,occasionId:8}});
 assert.equal(validateWebhookEvent(test,8).data.test,true);
 assert.throws(()=>validateWebhookEvent({...test,data:{...test.data,customer:{email:'private'}}},8));
});

test('published operator projections describe all signed outgoing events; summary profiles advertise neither data nor signatures',async()=>{
 const {readFileSync}=await import('node:fs');
 const {PUBLIC_API_FACADES,API_DATA_PROFILES,API_PROOF_PROFILES,apiProjectionDirectory}=await import('../src/remote/endpoints.mjs');
 for(const endpoint of PUBLIC_API_FACADES)for(const profile of API_DATA_PROFILES)for(const proof of API_PROOF_PROFILES){
  const spec=JSON.parse(readFileSync(new URL('../contracts/api-v1/'+apiProjectionDirectory(endpoint.endpointId,profile,proof)+'/openapi.json',import.meta.url)));
  if(profile==='order-summary'){assert.equal(spec.webhooks,undefined);assert.equal(spec.components.securitySchemes.webhookSignature,undefined);continue;}
  assert.deepEqual(Object.keys(spec.webhooks).sort(),Object.values(WEBHOOK_TYPES).sort());
  for(const type of Object.values(WEBHOOK_TYPES)){
   const op=spec.webhooks[type].post;
   assert.equal(op.operationId,({[WEBHOOK_TYPES.orderCreated]:'receiveOrderCreated',[WEBHOOK_TYPES.orderPaymentReceived]:'receiveOrderPaymentReceived',[WEBHOOK_TYPES.test]:'receiveWebhookTest'})[type]);
   assert.deepEqual(op.security,[{webhookSignature:[]}]);
   assert.deepEqual(op.parameters.filter(p=>p.required).map(p=>p.name).sort(),['webhook-id','webhook-signature','webhook-timestamp']);
   const ref=op.requestBody.content['application/cloudevents+json'].schema.$ref;
   const schema=spec.components.schemas[ref.split('/').at(-1)];
   assert.equal(schema.properties.data.additionalProperties,false);
  }
 }
});

const payment=()=>createWebhookEvent({eventId,organizationId:3,orderId:7,type:WEBHOOK_TYPES.orderPaymentReceived,occurredAt:'2026-11-30T12:00:00Z',data:{
 orderId:7,occasionId:8,formId:9,paymentId:'cash:123:7',method:'cash',amount:'20.00',currency:'CZK',
 paidTotal:'20.00',orderPrice:'100.00',remaining:'80.00',fullyPaid:false,late:true,awaitingDecision:true,
 paidAt:'2026-11-30T11:59:59.123456+01:00',transactionId:null,
 customer:{name:'Jana',surname:null,email:'jana@example.invalid',phone:null},
}});
test('payment movement contract allows deposits, late payments and nullable purchase identity without additional disclosures',()=>{
 for(const method of ['card','bank_transfer','cash']){
  const value=payment();value.data.method=method;
  assert.deepEqual(validateWebhookEvent(value,8),value);
 }
 const value=payment();
 assert.equal(validateWebhookEvent({...value,data:{...value.data,formId:null}},8).data.formId,null);
 assert.equal(validateWebhookEvent({...value,data:{...value.data,awaitingDecision:null}},8).data.awaitingDecision,null);
 for(const patch of [
  {amount:'0.00'},{amount:'-1'},{amount:20},{amount:'1e2'},{currency:'czk'},
  {method:'manual'},{remaining:'-1'},{paymentId:''},{formId:'9'},{paidAt:'yesterday'},
  {transactionId:123},{customer:{...value.data.customer,token:'private'}},{internal:'private'},
 ]) assert.throws(()=>validateWebhookEvent({...value,data:{...value.data,...patch}},8));
 assert.throws(()=>validateWebhookEvent({...value,subject:'orders/99'},8));
 assert.throws(()=>validateWebhookEvent({...value,subject:'webhooks/test'},8));
 assert.throws(()=>validateWebhookEvent(value,99));
 for(const field of Object.keys(value.data)){
  const data={...value.data};delete data[field];
  assert.throws(()=>validateWebhookEvent({...value,data},8),field);
 }
 const full=payment();Object.assign(full.data,{amount:'80.00',paidTotal:'100.00',remaining:'0.00',fullyPaid:true,transactionId:'browser-purchase-id'});
 assert.equal(validateWebhookEvent(full,8).data.transactionId,'browser-purchase-id');
});

test('create supports explicit event selection and forwards it durably while preserving released subscription outputs',async()=>{
 const {webhookDescriptors,invokeWebhookOperation,webhookBinding,webhookDataSchemas}=await import('../src/operations/webhooks.mjs');
 const descriptor=webhookDescriptors.find(d=>d.id==='webhooks.create');
 const args={occasionId:8,commandId:eventId,expectedContractVersion:1,eventTypes:[WEBHOOK_TYPES.orderCreated],url:'https://receiver.example/hook'};
 assert.deepEqual(descriptor.input.parse(args),args);
 assert.deepEqual(descriptor.input.parse({...args,eventTypes:[WEBHOOK_TYPES.orderPaymentReceived]}).eventTypes,[WEBHOOK_TYPES.orderPaymentReceived]);
 for(const types of [[],[WEBHOOK_TYPES.test],['unknown'],[WEBHOOK_TYPES.orderCreated,WEBHOOK_TYPES.orderCreated]])
  assert.equal(descriptor.input.safeParse({...args,eventTypes:types}).success,false);
 const records=new Map();let calls=0;
 const storage={get:(type,key)=>records.get(type+key),runSessionExclusive:async(key,fn)=>fn(),
  stageWebhookCommand:(key,intent,skey,config)=>{records.set('WebhookCommand'+key,intent);records.set('WebhookSubscription'+skey,config);},
  finishWebhookCommand:(key,intent,skey,config)=>{records.set('WebhookCommand'+key,intent);records.set('WebhookSubscription'+skey,config);},
 };
 const grant={id:eventId,clientId:'client',userId:'user',resource:'resource',profileBinding:'binding',expiresAt:Date.now()+3600000};
 const owner={storage,current:()=>grant,delegatedContext:async()=>({organizationId:3,unitId:4})};
 const types=[WEBHOOK_TYPES.orderCreated,WEBHOOK_TYPES.orderPaymentReceived];
 const client={rpc:async(name,params)=>{
  calls++;assert.equal(params.p_action,'create_typed');assert.deepEqual(params.p_input.eventTypes,types);
  return {data:{commandId:eventId,replayed:calls>1,eventTypes:types,subscription:{id:params.p_input.subscriptionId,occasionId:8,formId:null,version:1,state:'active',expiresAt:new Date(grant.expiresAt).toISOString()}}};
 }};
 const selected=descriptor.input.parse({...args,eventTypes:types});
 const first=await invokeWebhookOperation(owner,client,'webhooks.create',selected);
 assert.equal(Object.hasOwn(first.subscription,'eventTypes'),false);
 webhookDataSchemas['webhooks.create'].parse(first);
 const second=await invokeWebhookOperation(owner,client,'webhooks.create',selected);
 assert.equal(second.subscription.id,first.subscription.id);assert.equal(second.signingSecret,first.signingSecret);
 assert.deepEqual(storage.get('WebhookSubscription',webhookBinding(owner)+':'+first.subscription.id).eventTypes,types);
});


test('compatibility keeps released outgoing event identities, signatures and bodies stable while allowing opt-in types',async()=>{
 const {compatibilityBreaks}=await import('../scripts/check-api-compatibility.mjs');
 const op={operationId:'receiveOrderCreated',security:[{webhookSignature:[]}],parameters:[{name:'webhook-id',required:true}],requestBody:{content:{'application/cloudevents+json':{schema:{$ref:'#/components/schemas/Created'}}}},responses:{'2XX':{description:'Accepted'}}};
 const before={paths:{},webhooks:{[WEBHOOK_TYPES.orderCreated]:{post:op}}};
 const added=structuredClone(before);added.webhooks[WEBHOOK_TYPES.orderPaymentReceived]={post:{...op,operationId:'receiveOrderPaymentReceived'}};
 assert.deepEqual(compatibilityBreaks(before,added),[]);
 for(const field of ['operationId','security','parameters','requestBody','responses']){
  const changed=structuredClone(before);delete changed.webhooks[WEBHOOK_TYPES.orderCreated].post[field];
  assert.ok(compatibilityBreaks(before,changed).length,field);
 }
 assert.ok(compatibilityBreaks(before,{paths:{}}).length);
});

test('worker sends a validated payment body unchanged and blocks extra customer disclosures before sending',async()=>{
 const {createWebhookWorker}=await import('../src/remote/webhook-worker.mjs');
 const {webhookBinding}=await import('../src/operations/webhooks.mjs');
 const grant={id:eventId,clientId:'client',userId:'user',resource:'resource',profileBinding:'binding',lifecycle:'legacy',expiresAt:Date.now()+3600000};
 const record={id:eventId,grantId:eventId,occasionId:8,state:'active',version:1,url:'https://receiver.example/hook',eventTypes:[WEBHOOK_TYPES.orderPaymentReceived],expiresAt:grant.expiresAt,secrets:[{key:'unused-by-fake-sender'}]};
 let body,sent=0,authorized=0,completed=0,allow=true,withdrawDuringAuthorization=false;
 const client={rpc:async(name,{p_action})=>({data:p_action==='claim_typed'?{id:eventId,eventId,body,version:1,lease:eventId,attempt:1,firstAttemptAt:new Date().toISOString()}:p_action==='authorize'?(authorized++,allow=allow&&!withdrawDuringAuthorization,{authorized:true}):(completed++,{completed:true})})};
 const owner={current:()=>grant,profile:{organizationId:3},authorizeOperation:async()=>{},requireOperation:()=>{if(!allow)throw new Error('Consent removed');},delegatedContext:async()=>({organizationId:3,unitId:4}),authorized:async fn=>fn(client)};
 record.binding=webhookBinding(owner);
 const storage={values:()=>[record],get:type=>type==='Delegation'?grant:record,runSessionExclusive:async(key,fn)=>fn()};
 const worker=createWebhookWorker({storage,ownerForGrant:()=>owner,send:async request=>{
  await request.beforeSend();sent++;assert.equal(request.body,body);return {status:204};
 }});
 body=JSON.stringify(payment());await worker.drain();
 assert.equal(sent,1);assert.equal(authorized,1);assert.equal(completed,1);
 const invalid=payment();invalid.data.customer.secret='private';body=JSON.stringify(invalid);
 await worker.drain();assert.equal(sent,1);assert.equal(authorized,1);assert.equal(completed,1);
 await worker.close();
});
