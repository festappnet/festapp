import test from 'node:test';
import assert from 'node:assert/strict';
import {analyticsPayload, measurementDataLayerPayload, measurementDataLayerReset} from '../../src/components/forms/form_measurement_contract.js';
import {FormDataLayer} from '../../src/components/forms/form_datalayer.js';
import {publicFormLocation} from '../../src/utils/public_form_location.js';
import {fixture,purchase,settle} from '../support/measurement_fixture.js';
const paid={item_id:'product_11',item_name:'Concert',price:100,quantity:2};
const couponReference = 'DISCOUNT-1234567890ABCDEF1234567890ABCDEF';
const secondCouponReference = 'DISCOUNT-ABCDEF1234567890ABCDEF1234567890';

test('item labels are optional, bounded, contact-free and never change item identity or value',()=>{
 const label=(item_category,item_brand)=>({...paid,item_category,item_brand});
 const payload=item=>analyticsPayload({...purchase,ecommerce:{...purchase.ecommerce,items:[item]}}).ecommerce;
 assert.deepEqual(analyticsPayload(purchase).ecommerce.items,[paid],'stored facts without labels remain valid and unchanged');
 assert.deepEqual(payload(label('  VIP  ','Letní fest')).items,[{...paid,item_category:'VIP',item_brand:'Letní fest'}]);
 assert.equal(payload(label('x'.repeat(101),'y'.repeat(100))).items[0].item_category,'x'.repeat(100));
 assert.equal(payload(label('x'.repeat(101),'y'.repeat(100))).items[0].item_brand,'y'.repeat(100));
 for(const unsafe of ['mail@example.test','a\nb','a\u007fb','a\u0085b','   ','',7,null,{title:'x'},['x']]){
  const result=payload(label(unsafe,unsafe));
  assert.deepEqual(result.items,[paid],JSON.stringify(unsafe));assert.equal(result.value,200);
 }
 const extra=payload({...paid,item_variant:'L',coupon:'SECRET',affiliation:'Organizer',item_list_name:'x'}).items[0];
 assert.deepEqual(extra,paid,'fields without a verified Festapp source are not forwarded');
});
test('shared payload contract strips secrets and contacts, validates identities and cents',()=>{
 const dirty={...purchase,user_data:{email:'secret'},token:'secret',ecommerce:{...purchase.ecommerce,value:999,url:'secret',items:[{...paid,email:'secret'}]}};
 assert.deepEqual(analyticsPayload(dirty),analyticsPayload(purchase));
 assert.equal(analyticsPayload({...purchase,ecommerce:{...purchase.ecommerce,transaction_id:'1A2C3E4F5G'}}),null);
 assert.equal(analyticsPayload({event:'generate_lead',currency:'CZK',value:0,lead_source:'waitlist'}),null);
 for(const items of [[],[{...paid,quantity:0}],[{...paid,item_id:'seat_1'}],new Array(201).fill(paid)])assert.equal(analyticsPayload({...purchase,ecommerce:{...purchase.ecommerce,items}}),null);
 assert.equal(analyticsPayload({event:'view_item',ecommerce:{currency:'CZK',items:[{...paid,price:0.1,quantity:3}]}}).ecommerce.value,0.3);
 assert.equal(publicFormLocation(new URL('https://tickets.test/form/a?unknown=secret')),false);
});


test('catalog/cart/review/payment retain labels, price and currency without answers or page context',async t=>{
 const f=fixture(t);await f.start();f.layer.update({fields:[{4:11},{email:'PRIVATE'}],ticket:[{fields:[{product_type:11}]}]});
 f.layer.update({fields:[{4:12}]});f.layer.review({fields:[{4:11}]});f.layer.payment({fields:[{4:11}]},'stripe');
 assert.deepEqual(f.sent.map(p=>p.event),['view_item','add_to_cart','add_to_cart','remove_from_cart','begin_checkout','add_payment_info']);
 assert.equal(f.sent.some(p=>!p.event||['page_view','form_start','form_submit_error'].includes(p.event)),false,'no page context or technical event is produced');
 assert.equal(f.sent.at(-1).ecommerce.payment_type,'card');assert.equal(f.sent.at(-1).ecommerce.items[0].item_brand,'Letní fest');
 assert.equal(f.sent.at(-1).ecommerce.items[0].item_category,'Vstupenky');assert(!JSON.stringify(f.sent).includes('PRIVATE'));
 const seat={id:21,title:'Sedadlo',price:50,currency_code:'CZK',type_title:'Sezení'};
 f.layer.update({ticket:[{spot:7},{fields:[{product_type:22}]}]}, {spotModels:new Map([['7',{productModel:seat}]]),state:{tickets:[{},{_blueprintProduct:{...seat,id:22,title:'Stání',type_title:'Stání'}}]}});
 assert.deepEqual(f.sent.filter(p=>p.event==='add_to_cart').at(-1).ecommerce.items.map(p=>[p.item_id,p.item_category]).sort(),[['product_21','Sezení'],['product_22','Stání']]);
 assert.equal(f.layer.products.has('21'),false,'reading the cart never adds catalog items');
});
for(const conversion of [purchase,{event:'generate_lead',event_id:'c5c624bd-01b6-4dcf-9bf9-00dcb73a7b44',currency:'CZK',value:0,lead_source:'waitlist'},
 {event:'generate_lead',event_id:'c5c624bd-01b6-4dcf-9bf9-00dcb73a7b44',currency:'EUR',value:0,lead_source:'free_registration'}])test('confirmed SQL conversion deduplicates '+conversion.event+conversion.lead_source,async t=>{
 const f=fixture(t);await f.start();const outcome=f.layer.captureSubmission();outcome(true,{ticketOrder:{analytics:conversion}});outcome(true,{ticketOrder:{analytics:conversion}});
 assert.equal(f.sent.filter(p=>p.event===conversion.event).length,1);
});
test('a failed submit and interaction publish nothing; no synthetic conversion',async t=>{
 const f=fixture(t);await f.start();const before=f.sent.length;
 f.layer.captureSubmission()(false,{});
 f.layer.captureSubmission()(true,{ticketOrder:{order:{payment_info:{amount:0}}}});
 assert.equal(f.sent.length,before);
 f.layer.page('checkout');f.layer.started();
 assert.equal(f.sent.length,before,'legacy signals are opt-in at the form layer');
});

test('purchase event_id is the transaction UUID, including released payload normalization',()=>{
 const {event_id,...legacy}=purchase;
 assert.equal(analyticsPayload(legacy).event_id,legacy.ecommerce.transaction_id);
 assert.equal(analyticsPayload({...legacy,event_id:legacy.ecommerce.transaction_id}).event_id,legacy.ecommerce.transaction_id);
 for(const event_id of [null,'invalid','baf54edc-7e37-4d4f-98b0-455ba5a3c3fd'])
  assert.equal(analyticsPayload({...legacy,event_id}),null);
});

test('purchase and Meta companion validate distinct destination markers with the same UUID',()=>{
 assert.equal(analyticsPayload(purchase).meta_purchase_allowed,true,'released purchase defaults to non-CAPI');
 assert.equal(analyticsPayload({...purchase,meta_purchase_allowed:false}).meta_purchase_allowed,false);
 const companion=analyticsPayload({...purchase,event:'meta_purchase',meta_purchase_allowed:true,meta_purchase_expires_at:Date.now()+60000});
 assert.equal(companion.event_id,purchase.event_id);assert.equal(companion.event,'meta_purchase');
 assert.equal(analyticsPayload({...purchase,event:'meta_purchase',meta_purchase_allowed:false}),null);
 for(const marker of [null,'true',0])assert.equal(analyticsPayload({...purchase,meta_purchase_allowed:marker}),null);
});

// --- Destination behaviour of the FormDataLayer itself ---
const occasion='Letní fest';
const product=(id,price,extra={})=>({id,title:'Produkt '+id,price,currency:'CZK',...extra});
const productField=(id,options,extra={})=>({id,type:'product_type',productTypeData:{title:'Vstupenky'},options,...extra});
function layerFixture({fields=[productField(4,[product(11,100),product(12,0)])],model={},blueprintCatalog=null}={}) {
 const sent=[];const sink={record:input=>{const wire=analyticsPayload(input);if(wire)sent.push(wire);return !!wire;},capture:()=>sink.record};
 const layer=new FormDataLayer({win:{crypto:globalThis.crypto},model:{link:'summer',occasionTitle:occasion,data:{},visibleFields:fields,...model},sink,blueprintCatalog});
 const session={payload:{fields:[],ticket:[]},state:{currency:'CZK',tickets:[]},spotModels:new Map(),reservation:null,
  awaitPendingReservations(){return this.reservation ? this.reservation() : Promise.resolve();}};
 return {layer,sent,session,events:()=>sent.map(p=>p.event),last:event=>sent.filter(p=>p.event===event).at(-1)};
}
const items=payload=>payload.ecommerce.items.map(item=>[item.item_id,item.quantity,item.price]);

test('the projected embed sequence matches the public target example',async()=>{
 const f=layerFixture({fields:[productField(4,[product(2151,10)])]});
 f.layer.activate(f.session);await settle();
 f.session.payload={fields:[{4:'2151'}],ticket:[]};f.layer.observe(f.session);await settle();
 f.layer.review(f.session.payload,f.session);f.layer.payment(f.session.payload,'bank',f.session);
 const id='3b8d36e5-0c0e-4b4f-9a43-2d0d1f8c1a11';
 f.layer.captureSubmission({fields:[]});
 const layer=[...f.sent,{event:'purchase',event_id:id,payment_status:'pending',meta_purchase_allowed:false,
  ecommerce:{transaction_id:id,currency:'CZK',payment_type:'bank_transfer',items:[{item_id:'product_2151',item_name:'Produkt 2151',price:10,quantity:1}]},
  user_data:{email:'buyer@example.test',phone_number:'+420777123456'}}].map(input=>measurementDataLayerPayload(input));
 assert.deepEqual(layer.map(p=>p.event),['festapp_view_item','festapp_add_to_cart','festapp_begin_checkout','festapp_add_payment_info','festapp_purchase']);
 assert.deepEqual(layer[0],{event:'festapp_view_item',ecommerce:{currency:'CZK',value:10,items:[{item_id:'product_2151',item_name:'Produkt 2151',price:10,quantity:1,item_category:'Vstupenky',item_brand:occasion}]},_clear:true});
 assert.equal(layer[3].ecommerce.payment_type,'bank_transfer');
 assert.ok(layer.every(p=>p._clear===true));
 assert.deepEqual(measurementDataLayerReset(layer[4]),{ecommerce:null,user_data:null,event_id:null,payment_status:null,meta_purchase_allowed:null},'exactly the keys the purchase set');
 assert.ok(layer.slice(0,4).every(p=>measurementDataLayerReset(p)===null),'no reset after funnel events');
});

for(const [method,expected,detail] of [['bank','bank_transfer'],['cash','bank_transfer','cash'],['stripe','card'],['gopay','card'],['barion','card'],['future_provider','bank_transfer']])
 test(`add_payment_info reports ${method} as ${detail||expected}`,()=>{
  const f=layerFixture();f.layer.payment({fields:[{4:'11'}]},method,f.session);
  const payment=f.last('add_payment_info');
  assert.equal(payment.ecommerce.payment_type,expected);assert.equal(payment.ecommerce.payment_method,detail);
  assert.equal(measurementDataLayerPayload(payment).ecommerce.payment_type,detail||expected);
 });
test('add_payment_info is free only when every item is free',()=>{
 const f=layerFixture();
 for(const method of ['bank','stripe','cash'])f.layer.payment({fields:[{4:'12'}]},method,f.session);
 assert.deepEqual(f.sent.map(p=>p.ecommerce.payment_type),['free','free','free']);
 f.layer.payment({fields:[{4:'11 | 12'}]},'bank',f.session);assert.equal(f.sent.at(-1).ecommerce.payment_type,'bank_transfer');
});

test('view_item excludes sold-out and unavailable products and includes a hidden ticket block',async()=>{
 const ticket={id:9,type:'ticket',isHidden:true,subFields:[
  productField(10,[product(31,200),product(32,150,{isAvailable:false})]),
  productField(13,[product(33,80)],{isHidden:true})]};
 const f=layerFixture({fields:[productField(4,[product(11,100),product(14,90,{isAvailable:false}),product(15,70,{is_dynamically_available:false})]),ticket,
  {id:7,type:'text',isHidden:true,subFields:[productField(16,[product(34,1)])]}]});
 f.layer.activate(f.session);await settle();
 assert.deepEqual(items(f.last('view_item')).map(([id])=>id),['product_11','product_31']);
 // A sold-out product already in the cart still has item data.
 f.session.payload={fields:[],ticket:[{fields:[{product_type:'32'}]}]};f.layer.observe(f.session);await settle();
 assert.deepEqual(items(f.last('add_to_cart')),[['product_32',1,150]]);
});

test('view_item is sent for the active currency only and once more after a currency switch',async()=>{
 const f=layerFixture({fields:[productField(4,[product(11,100),{...product(41,4),currency:'EUR'},{...product(42,5),currency:'EUR'}])]});
 f.layer.activate(f.session);await settle();
 assert.deepEqual(f.sent.map(p=>[p.event,p.ecommerce.currency]),[['view_item','CZK']]);
 f.session.payload={fields:[{4:'11'}],ticket:[]};f.layer.observe(f.session);await settle();
 f.session.state.currency='EUR';f.session.payload={fields:[],ticket:[]};f.layer.observe(f.session);await settle();
 f.layer.observe(f.session);await settle();
 f.session.state.currency='CZK';f.layer.observe(f.session);await settle();
 assert.deepEqual(f.sent.map(p=>[p.event,p.ecommerce.currency]),[['view_item','CZK'],['add_to_cart','CZK'],['remove_from_cart','CZK'],['view_item','EUR']]);
 assert.deepEqual(items(f.sent[3]),[['product_41',1,4],['product_42',1,5]]);
});

test('seat and standing-area catalog comes from one blueprint read and a seat-only form still sends view_item',async()=>{
 let reads=0,resolve;const read=new Promise(done=>resolve=done);
 const blueprint=[{id:51,title:'Parter',type_title:'Sezení',price:300,currency_code:'CZK',isAvailable:true,is_dynamically_available:true},
  {id:52,title:'Balkon',type_title:'Sezení',price:200,currency_code:'CZK',isAvailable:false,is_dynamically_available:true},
  {id:53,title:'Stání',type_title:'Stání',price:150,currency_code:'CZK',isAvailable:true,is_dynamically_available:true},
  {id:54,title:'Euro',type_title:'Sezení',price:10,currency_code:'EUR',isAvailable:true}];
 const f=layerFixture({fields:[{id:9,type:'ticket',subFields:[{id:3,type:'text'},{id:8,type:'spot'}]}],model:{blueprint:{id:5}},blueprintCatalog:()=>{reads++;return read;}});
 f.layer.activate(f.session);f.layer.activate(f.session);await settle();
 assert.equal(f.sent.length,0,'nothing is offered before the blueprint catalog is known');
 const seat={id:51,title:'Parter',price:300,currency_code:'CZK',type_title:'Sezení'};
 f.session.spotModels.set('700',{id:700,title:'Řada 1, místo 4',productModel:seat});
 f.session.payload={fields:[],ticket:[{spot:700}]};f.layer.observe(f.session);await settle();
 resolve(blueprint);await settle();await settle();
 assert.equal(reads,1);
 assert.deepEqual(f.events(),['add_to_cart','view_item']);
 assert.deepEqual(items(f.last('view_item')),[['product_51',1,300],['product_53',1,150]]);
 assert.deepEqual(f.last('view_item').ecommerce.items.map(item=>item.item_category),['Sezení','Stání']);
 assert.doesNotMatch(JSON.stringify(f.sent),/Řada|700/,'seat labels and spot IDs never leave');
 f.layer.observe(f.session);await settle();assert.equal(f.events().filter(e=>e==='view_item').length,1);
});

const seatTicket={id:9,type:'ticket',subFields:[{id:8,type:'spot'}]};
test('a failing blueprint read still offers the form catalog',async()=>{
 const f=layerFixture({fields:[productField(4,[product(11,100),product(12,0)]),seatTicket],model:{blueprint:5},blueprintCatalog:()=>Promise.reject(new Error('offline'))});
 f.layer.activate(f.session);await settle();await settle();
 assert.deepEqual(items(f.last('view_item')).map(([id])=>id),['product_11','product_12']);
});

test('a seat plan loaded after a failed blueprint read still sends view_item',async()=>{
 const f=layerFixture({fields:[productField(4,[product(11,100)]),seatTicket],model:{blueprint:5},blueprintCatalog:()=>Promise.reject(new Error('offline'))});
 f.layer.activate(f.session);await settle();await settle();
 assert.deepEqual(items(f.last('view_item')),[ ['product_11',1,100] ]);
 // Opening the plan stores its products on the session (BlueprintLayoutAdapter).
 f.session.blueprintProducts=[{id:51,title:'Parter',type_title:'Sezení',price:300,currency_code:'CZK',isAvailable:true}];
 f.layer.observe(f.session);await settle();
 assert.deepEqual(items(f.last('view_item')),[['product_51',1,300]]);
 assert.deepEqual(f.sent.filter(p=>p.event==='view_item').map(items),[[['product_11',1,100]],[['product_51',1,300]]]);
 f.layer.observe(f.session);await settle();assert.equal(f.events().length,2);
});

test('no blueprint read without a rendered seat plan',async()=>{
 let reads=0;
 for(const fields of [[productField(4,[product(11,100)])],[productField(4,[product(11,100)]),{id:9,type:'ticket',subFields:[{id:8,type:'spot',isHidden:true}]}]]){
  const f=layerFixture({fields,model:{blueprint:5},blueprintCatalog:()=>{reads++;return Promise.resolve([{id:51,title:'Parter',price:300,currency_code:'CZK'}]);}});
  f.layer.activate(f.session);await settle();
  assert.deepEqual(items(f.last('view_item')).map(([id])=>id),['product_11']);
 }
 assert.equal(reads,0);
});

test('a refreshed model rebuilds the catalog instead of measuring stale prices and offers',async()=>{
 const f=layerFixture();f.layer.activate(f.session);await settle();
 f.layer.setModel({link:'summer',occasionTitle:occasion,data:{},visibleFields:[productField(4,[product(11,120),product(17,60)])]});
 f.layer.review({fields:[{4:'11 | 17'}]},f.session);
 assert.deepEqual(items(f.last('begin_checkout')),[['product_11',1,120],['product_17',1,60]]);
 assert.equal(f.layer.products.has('12'),false,'a product the refreshed form no longer offers is gone');
 assert.equal(f.events().filter(e=>e==='view_item').length,1,'the same currency is not viewed twice');
});

test('begin_checkout repeats only when items, quantities, prices or currency changed',()=>{
 const f=layerFixture({fields:[productField(4,[product(11,100),product(12,0),{...product(41,4),currency:'EUR'}])]});
 const review=value=>f.layer.review({fields:[{4:value}]},f.session);
 review('11');review('11');review('11');assert.equal(f.events().length,1);
 review('11 | 12');assert.equal(f.events().length,2);
 review('11 | 12');assert.equal(f.events().length,2);
 review('41');assert.deepEqual(f.sent.at(-1).ecommerce.currency,'EUR');
 f.layer.setModel({link:'summer',occasionTitle:occasion,data:{},visibleFields:[productField(4,[product(41,5,{currency:'EUR'})])]});
 review('41');assert.equal(f.events().length,4,'a changed price is a new checkout');
});

test('begin_checkout is retried when the first one could not be delivered',()=>{
 const f=layerFixture();let deliver=false;const record=f.layer.sink.record;f.layer.sink.record=input=>deliver&&record(input);
 f.layer.review({fields:[{4:'11'}]},f.session);deliver=true;f.layer.review({fields:[{4:'11'}]},f.session);
 assert.equal(f.events().length,1);
});

test('switching coupon codes repeats begin_checkout even with identical prices and discounts',()=>{
 const f=layerFixture();
 f.session.payload={fields:[],ticket:[{fields:[{product_type:11}]}]};
 f.session.discountCode={valid:true,quote:{code:'PROMO10',analyticsCoupon:couponReference,lines:[{productId:11,base:100,net:90,discount:10,currency:'CZK'}]}};
 f.layer.review(f.session.payload,f.session);f.layer.review(f.session.payload,f.session);
 assert.equal(f.sent.length,1,'the same coupon is deduplicated');
 f.session.discountCode.quote.analyticsCoupon=secondCouponReference;
 f.layer.review(f.session.payload,f.session);f.layer.review(f.session.payload,f.session);
 assert.deepEqual(f.events(),['begin_checkout','begin_checkout']);
 assert.deepEqual(f.sent.map(event=>event.ecommerce.coupon),[couponReference,secondCouponReference]);
 assert.deepEqual(f.sent[0].ecommerce.items,f.sent[1].ecommerce.items);
 assert.equal(f.sent[0].ecommerce.value,f.sent[1].ecommerce.value);
});

for(const [name,lines] of [
 ['unknown product',[{productId:11,net:80,discount:20,currency:'CZK'},{productId:999,net:1,currency:'CZK'}]],
 ['empty lines',[]],
 ['missing lines',undefined],
])test(`a valid coupon with ${name} is omitted from fallback checkout and payment items`,()=>{
 const f=layerFixture();
 f.session.payload={fields:[{4:'11'}],ticket:[]};
 f.session.discountCode={valid:true,quote:{code:'PROMO10',analyticsCoupon:couponReference,lines}};
 f.layer.review(f.session.payload,f.session);f.layer.payment(f.session.payload,'bank',f.session);
 assert.deepEqual(f.events(),['begin_checkout','add_payment_info']);
 for(const event of f.sent){
  assert.equal('coupon' in event.ecommerce,false,event.event);
  assert.deepEqual(items(event),[['product_11',1,100]],event.event);
  assert.equal(event.ecommerce.value,100,event.event);
  assert.equal('discount' in event.ecommerce.items[0],false,event.event);
 }
});

test('discount re-pricing and minor-unit rounding never invent cart changes',async()=>{
 const f=layerFixture();f.layer.activate(f.session);await settle();
 f.session.payload={fields:[],ticket:[{fields:[{product_type:'11'}]},{fields:[{product_type:'11'}]}]};f.layer.observe(f.session);await settle();
 assert.deepEqual(items(f.last('add_to_cart')),[['product_11',2,100]]);
 const count=f.sent.length;
 // 2 × 100 with 10.01 off allocates 90.00 + 89.99 to the two units.
 f.session.discountCode={valid:true,quote:{lines:[{productId:11,net:'90.00',currency:'CZK'},{productId:11,net:'89.99',currency:'CZK'}]}};
 f.layer.observe(f.session);await settle();
 assert.equal(f.sent.length,count,'re-pricing the same two tickets is neither an add nor a remove');
 f.layer.review(f.session.payload,f.session);
 assert.deepEqual(items(f.last('begin_checkout')),[['product_11',1,90],['product_11',1,89.99]]);
 assert.equal(f.last('begin_checkout').ecommerce.value,179.99);
 f.session.payload={...f.session.payload,ticket:[...f.session.payload.ticket,{fields:[{product_type:'11'}]}]};
 f.session.discountCode.quote.lines.push({productId:11,net:'90.00',currency:'CZK'});
 f.layer.observe(f.session);await settle();
 assert.equal(f.last('add_to_cart').ecommerce.items.reduce((sum,item)=>sum+item.quantity,0),1,'a third ticket is one addition');
 f.session.discountCode=null;f.layer.observe(f.session);await settle();
 assert.equal(f.events().filter(e=>e==='remove_from_cart').length,0,'removing the code is not a removal');
});

test('a quote line with an unknown product keeps the confirmed selection',async()=>{
 const f=layerFixture();f.layer.activate(f.session);await settle();
 f.session.payload={fields:[],ticket:[{fields:[{product_type:11}]}]};f.layer.observe(f.session);await settle();
 f.session.discountCode={valid:true,quote:{lines:[{productId:11,net:'80',currency:'CZK'},{productId:999,net:'1',currency:'CZK'}]}};
 f.layer.observe(f.session);await settle();
 assert.equal(f.events().includes('remove_from_cart'),false);
 f.layer.review(f.session.payload,f.session);assert.deepEqual(items(f.last('begin_checkout')),[['product_11',1,100]]);
});

test('an expired or unresolved hold freezes only the seats; other changes keep flowing until reconcile',async()=>{
 const f=layerFixture();const seat={id:51,title:'Parter',price:300,currency_code:'CZK',type_title:'Sezení'};
 f.session.spotModels.set('700',{productModel:seat});
 f.layer.activate(f.session);await settle();
 f.session.payload={fields:[],ticket:[{spot:700}]};f.layer.observe(f.session);await settle();
 assert.deepEqual(items(f.last('add_to_cart')),[['product_51',1,300]]);
 for(const reason of ['reservation_expired','reservation_state_unknown']){
  f.session.reservation=()=>Promise.reject(new Error(reason));
  f.session.payload={fields:[{4:'11'}],ticket:[{spot:700}]};f.layer.observe(f.session);await settle();
  assert.deepEqual(items(f.last('add_to_cart')),[['product_11',1,100]],reason+': an add-on still counts');
  f.session.payload={fields:[],ticket:[]};f.layer.observe(f.session);await settle();
  assert.deepEqual(f.sent.filter(p=>p.event==='remove_from_cart').map(items).at(-1),[['product_11',1,100]],reason+': the unknown seat is not removed yet');
 }
 // The authoritative read releases the expired seat.
 f.session.reservation=null;f.layer.observe(f.session);await settle();
 assert.deepEqual(items(f.last('remove_from_cart')),[['product_51',1,300]]);
 assert.equal(f.sent.filter(p=>p.event==='remove_from_cart'&&p.ecommerce.items[0].item_id==='product_51').length,1);
});

async function realSeatSession(t,{currency='CZK',price=300}={}){
 const [{FormSession},{FormModel},{DbForms}]=await Promise.all([import('../../src/components/forms/form_session.js'),
  import('../../src/components/forms/form_models.js'),import('../../src/components/forms/db_forms.js')]);
 const model=new FormModel({key:'k',secret:'s',blueprint:5,occasion:{title:occasion},fields:[{id:9,type:'ticket',order:1,data:{max_tickets:4}},
  {id:8,type:'spot',is_ticket_field:true,order:2},{id:4,type:'product_type',order:3,product_type_data:{title:'Doplňky',products:[{id:11,title:'Parkování',price:100,currency_code:currency}]}}]});
 const session=new FormSession(model,{backend:null});
 const seat={id:700,title:'Řada 1, místo 4',productModel:{id:51,title:'Parter',type_title:'Sezení',price,currency_code:currency}};
 return {model,session,seat,DbForms,mockSelect:impl=>t.mock.method(DbForms,'selectSpot',impl)};
}
test('a cleanly rejected hold from the real FormSession publishes nothing',async t=>{
 const r=await realSeatSession(t);let fail;
 r.mockSelect(()=>new Promise((_,reject)=>{fail=()=>reject(Object.assign(new Error('taken'),{reservationRejected:true}));}));
 const sent=[];const sink={record:input=>{const w=analyticsPayload(input);if(w)sent.push(w);return !!w;},capture:()=>sink.record};
 const layer=new FormDataLayer({win:{crypto:globalThis.crypto},model:r.model,sink});
 const hold=r.session.toggleSpotUnit([r.seat],true).catch(error=>error);await settle();
 assert.ok(r.session.payload.ticket.some(ticket=>ticket.spot),'the optimistic seat is in the payload while its hold is pending');
 layer.activate(r.session);await settle();
 fail();assert.equal((await hold).reservationRejected,true);
 layer.observe(r.session);await settle();await settle();
 assert.deepEqual(sent.map(p=>p.event).filter(e=>e!=='view_item'),[],'a rejected hold is neither added nor removed');
});

test('a change during the pending activation baseline is still sent',async()=>{
 const f=layerFixture();const seat={id:51,title:'Parter',price:300,currency_code:'CZK'};
 f.session.spotModels.set('700',{productModel:seat});
 let release;const pending=new Promise(done=>{release=done;});f.session.reservation=()=>pending;
 f.session.payload={fields:[],ticket:[{spot:700}]};
 f.layer.activate(f.session);await settle();
 f.session.payload={fields:[{4:'11'}],ticket:[{spot:700}]};f.layer.observe(f.session);await settle();
 assert.deepEqual(f.events().filter(e=>e!=='view_item'),[],'nothing is diffed before the hold settles');
 f.session.reservation=null;release();await settle();await settle();
 assert.deepEqual(f.sent.filter(p=>p.event!=='view_item').map(p=>[p.event,...items(p)]),[['add_to_cart',['product_11',1,100]]],
  'the add-on is added and the confirmed pre-activation seat is the baseline');
});

test('a seat whose hold is unresolved at activation is added once confirmed, never removed unadded',async()=>{
 const f=layerFixture();const seat={id:21,title:'Parter',price:300,currency_code:'CZK'};
 f.session.spotModels.set('700',{productModel:seat});
 f.session.reservation=()=>Promise.reject(new Error('reservation_state_unknown'));
 f.session.payload={fields:[{4:'11'}],ticket:[{spot:700}]};
 f.layer.activate(f.session);await settle();
 f.layer.observe(f.session);await settle();
 assert.deepEqual(f.events().filter(e=>e!=='view_item'),[]);
 f.session.reservation=null;f.layer.observe(f.session);await settle();
 assert.deepEqual(f.sent.filter(p=>p.event!=='view_item').map(p=>[p.event,...items(p)]),[['add_to_cart',['product_21',1,300]]]);
 // The reconcile dropped it again: one matching removal.
 f.session.payload={fields:[{4:'11'}],ticket:[]};f.layer.observe(f.session);await settle();
 assert.deepEqual(items(f.last('remove_from_cart')),[['product_21',1,300]]);
 const g=layerFixture();g.session.spotModels.set('700',{productModel:seat});
 g.session.reservation=()=>Promise.reject(new Error('reservation_state_unknown'));
 g.session.payload={fields:[],ticket:[{spot:700}]};g.layer.activate(g.session);await settle();
 g.session.reservation=null;g.session.payload={fields:[],ticket:[]};g.layer.observe(g.session);await settle();
 assert.deepEqual(g.events().filter(e=>e!=='view_item'),[],'an unresolved seat released by the reconcile was never added');
});

test('cart lines use the current validated seat and area product, not the catalog snapshot',async()=>{
 const catalog=[{id:51,title:'Parter',type_title:'Sezení',price:100,currency_code:'CZK',isAvailable:true},{id:53,title:'Stání',type_title:'Stání',price:50,currency_code:'CZK',isAvailable:true}];
 const f=layerFixture({fields:[seatTicket],model:{blueprint:5},blueprintCatalog:()=>Promise.resolve(catalog)});
 f.layer.activate(f.session);await settle();await settle();
 const seatAt=price=>f.session.spotModels.set('700',{productModel:{id:51,title:'Parter',type_title:'Sezení',price,currency_code:'CZK'}});
 const areaAt=price=>{f.session.state.tickets=[{},{_blueprintArea:'a1',_blueprintProduct:{id:53,title:'Stání',type_title:'Stání',price,currency_code:'CZK'}}];};
 const payload={fields:[],ticket:[{spot:700},{fields:[{product_type:53}]}]};
 seatAt(100);areaAt(50);f.layer.review(payload,f.session);
 assert.deepEqual(items(f.last('begin_checkout')).sort(),[['product_51',1,100],['product_53',1,50]]);
 seatAt(120);areaAt(60);f.layer.review(payload,f.session);
 assert.deepEqual(items(f.last('begin_checkout')).sort(),[['product_51',1,120],['product_53',1,60]],'reopening the plan with new prices is a new checkout');
 assert.deepEqual(items(f.last('view_item')),[['product_51',1,100],['product_53',1,50]],'the view_item catalog is not mutated');
 assert.equal(f.layer.products.get('51').price,100);
 seatAt(0);areaAt(0);f.layer.payment(payload,'bank',f.session);assert.equal(f.last('add_payment_info').ecommerce.payment_type,'free');
 seatAt(120);f.layer.payment(payload,'bank',f.session);assert.equal(f.last('add_payment_info').ecommerce.payment_type,'bank_transfer');
});

test('a seat-only form priced in EUR sends view_item with the real currency derivation',async t=>{
 const r=await realSeatSession(t,{currency:'EUR'});
 r.model.relatedFields=r.model.relatedFields.filter(field=>field.type!=='product_type');
 const {FormSession}=await import('../../src/components/forms/form_session.js');
 const session=new FormSession(r.model,{backend:null});
 assert.equal(session.state.currency,'CZK','the session starts with its default when no form product has a currency');
 const sent=[];const sink={record:input=>{const w=analyticsPayload(input);if(w)sent.push(w);return !!w;},capture:()=>sink.record};
 const layer=new FormDataLayer({win:{crypto:globalThis.crypto},model:r.model,sink,
  blueprintCatalog:()=>Promise.resolve([{id:51,title:'Parter',type_title:'Sezení',price:30,currency_code:'EUR',isAvailable:true}])});
 layer.activate(session);await settle();await settle();
 assert.deepEqual(sent.map(p=>[p.event,p.ecommerce.currency,...items(p)]),[['view_item','EUR',['product_51',1,30]]]);
});

test('a valid discount without quote lines keeps the selection',async()=>{
 const f=layerFixture();f.layer.activate(f.session);await settle();
 f.session.payload={fields:[{4:'11'}],ticket:[]};f.layer.observe(f.session);await settle();
 for(const quote of [{lines:[]},{},null]){
  f.session.discountCode={valid:true,quote};f.layer.observe(f.session);await settle();
 }
 assert.equal(f.events().includes('remove_from_cart'),false);
 f.layer.review(f.session.payload,f.session);f.layer.payment(f.session.payload,'bank',f.session);
 assert.deepEqual(items(f.last('begin_checkout')),[['product_11',1,100]]);assert.deepEqual(items(f.last('add_payment_info')),[['product_11',1,100]]);
});

test('an unresolved hold with a valid discount publishes add-ons at the quoted net price',async()=>{
 const f=layerFixture();const seat={id:51,title:'Parter',price:300,currency_code:'CZK'};
 f.session.spotModels.set('700',{productModel:seat});
 f.session.payload={fields:[],ticket:[{spot:700}]};f.layer.activate(f.session);await settle();
 f.session.reservation=()=>Promise.reject(new Error('reservation_expired'));
 f.session.payload={fields:[],ticket:[{spot:700},{fields:[{product_type:11}]}]};
 f.session.discountCode={valid:true,quote:{lines:[{productId:51,net:'270',currency:'CZK'},{productId:11,net:'90',currency:'CZK'}]}};
 f.layer.observe(f.session);await settle();
 assert.deepEqual(f.sent.filter(p=>p.event!=='view_item').map(p=>[p.event,...items(p)]),[['add_to_cart',['product_11',1,90]]]);
});

test('the form page rebuilds a retained layer for a refreshed model and reuses a blueprint it already read',async t=>{
 const {register}=await import('node:module');register('../css_loader.mjs',import.meta.url);
 const {JSDOM}=await import('jsdom');
 const originalGlobals=Object.fromEntries(['window','document','HTMLElement','CustomEvent'].map(key=>[key,globalThis[key]]));
 const dom=new JSDOM('<div id="page"></div>',{url:'https://tickets.test/form/summer'});
 Object.assign(globalThis,{window:dom.window,document:dom.window.document,HTMLElement:dom.window.HTMLElement,CustomEvent:dom.window.CustomEvent});
 const [{FormPage},{DbForms}]=await Promise.all([import('../../src/components/forms/form_page.js'),import('../../src/components/forms/db_forms.js')]);
 const reads=t.mock.method(DbForms,'getBlueprint',async()=>({
  layout:{nodes:[]},
  products:[{id:61,title:'Parter',price:1,currency_code:'CZK'},{id:63,title:'Balkon',price:1,currency_code:'CZK'},
   {id:64,title:'Stání',price:1,currency_code:'CZK'}],
  seatBindings:[{nodeId:'a',spotId:1,productId:61,status:'available'},{nodeId:'b',spotId:2,productId:63,status:'ordered'}],
  areaBindings:[{nodeId:'c',productId:64}],areaAvailability:[{nodeId:'c',available:0}],
 }));
 const page=new FormPage('page');t.after(()=>{page.clear();dom.window.close();Object.assign(globalThis,originalGlobals);});
 const model=fields=>({link:'summer',occasionTitle:occasion,data:{},blueprint:{id:5},key:'k',visibleFields:fields});
 const first=model([productField(4,[product(11,100)])]),refreshed=model([productField(4,[product(11,120)])]);
 const layer=page.analytics=page.createMeasurementLayer(first,{record:()=>true,capture:()=>()=>true});
 const renderedSession={formModel:refreshed,state:{tickets:[]}};page.currentSession=renderedSession;
 assert.equal(page.startMeasurement(refreshed),layer,'the same layer keeps its measurement session');
 assert.equal(layer.model,refreshed);assert.equal(layer.products.get('11').price,120);
 assert.equal(layer.session,renderedSession,'the rebuilt catalog reads the session rendered for the new model');
 page.currentSession={formModel:refreshed,blueprintProducts:[{id:62}]};
 assert.deepEqual(await page.measurementBlueprintCatalog(refreshed),[{id:62}]);assert.equal(reads.mock.callCount(),0);
 assert.deepEqual((await page.measurementBlueprintCatalog(first)).map(p=>p.id),[61]);assert.equal(reads.mock.callCount(),1);
 page.currentSession={formModel:first};await page.measurementBlueprintCatalog(first);
 assert.deepEqual(page.currentSession.blueprintProducts.map(p=>p.id),[61],'a read is kept on the matching session');
 assert.equal(reads.mock.callCount(),2);await page.measurementBlueprintCatalog(first);assert.equal(reads.mock.callCount(),2,'and reused');
 globalThis.CustomEvent=originalGlobals.CustomEvent;
 const [{FormModel},{FormSession}]=await Promise.all([import('../../src/components/forms/form_models.js'),import('../../src/components/forms/form_session.js')]);
 const areaModel=()=>new FormModel({key:'k',secret:'s',blueprint:5,occasion:{title:occasion},fields:[
  {id:9,type:'ticket',order:1,data:{max_tickets:4}},{id:8,type:'spot',is_ticket_field:true,order:2}]});
 const old=new FormSession(areaModel(),{backend:null});
 old.setAreaQuantity({nodeId:'a1',productId:53},2,10,{id:53,title:'Stání',price:50,currency_code:'CZK'});
 assert.equal(old.state.tickets[0].fields[0]._subFieldId,undefined,'there is no duplicate product field');
 const catalog=price=>[{id:53,title:'Stání',type_title:'Stání',price,currency_code:'CZK'}];
 const sent=[];const sink={record:input=>{const wire=analyticsPayload(input);if(wire)sent.push(wire);return !!wire;},capture:()=>sink.record};
 const measured=new FormDataLayer({win:{crypto:globalThis.crypto},model:old.formModel,sink,blueprintCatalog:()=>Promise.resolve(catalog(50))});
 measured.activate(old);await settle();await settle();measured.review(old.payload,old);
 assert.deepEqual(items(sent.find(p=>p.event==='begin_checkout')),[['product_53',2,50]]);
 const freshPlan=(products, bindings=[['a1',{nodeId:'a1',productId:53}]], remaining=10)=>({
  areaProducts:new Map(bindings.map(([id,binding])=>[id,products.find(p=>p.id===binding.productId)])),
  areaBindings:new Map(bindings),areaAvailability:new Map([['a1',remaining]]),
 });
 const restored=new FormSession(areaModel(),{backend:null});
 restored.restoreDraft(old,[],freshPlan(catalog(60)));
 assert.equal(restored.state.tickets.length,2);
 assert.equal(restored.state.totalPrice,120);
 assert.ok(restored.payload.ticket.every(ticket=>ticket.fields.some(field=>field.product_type===53&&field.price===60&&field.currency_code==='CZK')));
 assert.equal(restored.state.tickets[0]._blueprintProduct.price,60);
 measured.setModel(restored.formModel,restored);measured.observe(restored);await settle();await settle();
 measured.review(restored.payload,restored);measured.payment(restored.payload,'bank',restored);
 assert.equal(sent.filter(p=>p.event==='remove_from_cart').length,0,'a price refresh does not remove standing admissions');
 assert.deepEqual(items(sent.filter(p=>p.event==='begin_checkout').at(-1)),[['product_53',2,60]]);
 assert.deepEqual(items(sent.find(p=>p.event==='add_payment_info')),[['product_53',2,60]]);
 for(const invalid of [[],[{...catalog(60)[0],is_hidden:true}],[{...catalog(60)[0],isAvailable:false}],
  [{...catalog(60)[0],is_dynamically_available:false}],[{...catalog(60)[0],is_available_dynamic_capacity:false}],[{...catalog(60)[0],price:NaN}]]){
  const fresh=new FormSession(areaModel(),{backend:null});fresh.restoreDraft(old,[],freshPlan(invalid));
  assert.equal(fresh.state.tickets.length,0);assert.equal(fresh.payload.ticket.length,0);assert.equal(fresh.state.totalPrice,0);
 }
 const removedOrRebound=[
  freshPlan(catalog(60),[['a2',{nodeId:'a2',productId:53}]]),
  freshPlan([...catalog(60),{...catalog(60)[0],id:54}],[['a1',{nodeId:'a1',productId:54}],['a2',{nodeId:'a2',productId:53}]]),
 ];
 for(const plan of removedOrRebound){
  restored.restoreDraft(old,[],plan);
  assert.equal(restored.payload.ticket.length,0,'the old product offered elsewhere cannot restore this area');
 }
 restored.restoreDraft(old,[],freshPlan(catalog(60),undefined,1));
 assert.equal(restored.payload.ticket.length,1,'restoration honors the current area capacity');
 restored.restoreDraft(old,[],freshPlan(catalog(0)));assert.equal(restored.state.totalPrice,0);
 assert.ok(restored.payload.ticket.every(ticket=>ticket.fields[0].price===0));
 measured.dispose();
 assert.deepEqual(await page.measurementBlueprintCatalog({...first,blueprint:null}),[]);assert.equal(reads.mock.callCount(),2);
});


test('unrelated observations and an unresolved hold keep the activated discounted seat at net price',async t=>{
 const r=await realSeatSession(t);
 r.session.spotModels.set('700',r.seat);
 r.session.addTicket({spot:700,spotPrice:300});
 r.session.discountCode={valid:true,quote:{lines:[{productId:51,net:'270',currency:'CZK'}]}};
 const sent=[];const sink={record:input=>{const wire=analyticsPayload(input);if(wire)sent.push(wire);return !!wire;},capture:()=>sink.record};
 const layer=new FormDataLayer({win:{crypto:globalThis.crypto},model:r.model,sink});
 layer.activate(r.session);await settle();layer.review(r.session.payload,r.session);
 assert.deepEqual(items(sent.find(p=>p.event==='begin_checkout')),[['product_51',1,270]]);
 r.session.state.fields.set('unrelated', 'text changed');
 r.session._syncPayloadFromState();layer.observe(r.session);await settle();
 t.mock.method(r.session,'awaitPendingReservations',async()=>{throw new Error('reservation_state_unknown');});
 layer.observe(r.session);await settle();
 t.mock.method(r.session,'awaitPendingReservations',async()=>{});
 r.session.state.tickets=[];r.session._syncPayloadFromState();r.session.discountCode=null;
 layer.observe(r.session);await settle();
 assert.deepEqual(items(sent.find(p=>p.event==='remove_from_cart')),[['product_51',1,270]]);
 layer.dispose();
});


for (const first of ['seat','area']) for (const removed of ['seat','area']) {
 test(`removing a ${removed} uses its own rounded quote price with ${first} first`,async t=>{
  const r=await realSeatSession(t,{price:100});
  r.session.spotModels.set('700',r.seat);
  const area={nodeId:'a1',productId:51};
  const add={
   seat:()=>r.session.addTicket({spot:700,spotPrice:100}),
   area:()=>r.session.setAreaQuantity(area,1,10,r.seat.productModel),
  };
  add[first]();
  add[first==='seat'?'area':'seat']();
  r.session.discountCode={valid:true,quote:{lines:[
   {productId:51,net:'89.99',currency:'CZK'},{productId:51,net:'90.00',currency:'CZK'},
  ]}};
  const sent=[];
  const sink={record:input=>{const wire=analyticsPayload(input);if(wire)sent.push(wire);return !!wire;},capture:()=>sink.record};
  const layer=new FormDataLayer({win:{crypto:globalThis.crypto},model:r.model,sink});
  t.after(()=>layer.dispose());
  layer.activate(r.session);await settle();
  layer.review(r.session.payload,r.session);
  assert.equal(sent.find(p=>p.event==='begin_checkout').ecommerce.value,179.99);
  if(removed==='seat')await r.session.removeTicket(r.session.state.tickets.findIndex(ticket=>ticket.spot),true);
  else r.session.setAreaQuantity(area,0,10,r.seat.productModel);
  r.session.discountCode=null;
  if(removed==='seat'){
   const pending=t.mock.method(r.session,'awaitPendingReservations',async()=>{throw Error('reservation_state_unknown');});
   layer.observe(r.session);await settle();
   assert.equal(sent.some(p=>p.event==='remove_from_cart'),false,'wait for confirmed release');
   pending.mock.restore();
  }
  layer.observe(r.session);await settle();
  layer.observe(r.session);await settle();
  const events=sent.filter(p=>p.event==='remove_from_cart');
  assert.equal(events.length,1);
  assert.deepEqual(items(events[0]),[['product_51',1,removed===first?89.99:90]]);
  assert.doesNotMatch(JSON.stringify(events),/"spot"|700|a1/);
 });
}

async function draftPageFixture(t){
 const {register}=await import('node:module');register('../css_loader.mjs',import.meta.url);
 const {JSDOM}=await import('jsdom');
 const originalGlobals=Object.fromEntries(['window','document','HTMLElement'].map(key=>[key,globalThis[key]]));
 const dom=new JSDOM('<div id="page"></div>',{url:'https://tickets.test/form/summer'});
 Object.assign(globalThis,{window:dom.window,document:dom.window.document,HTMLElement:dom.window.HTMLElement});
 const [{FormPage},{FormSession},{FormModel},{FormRenderer},{DbForms}]=await Promise.all([
  import('../../src/components/forms/form_page.js'),import('../../src/components/forms/form_session.js'),
  import('../../src/components/forms/form_models.js'),import('../../src/components/forms/form_renderer.js'),
  import('../../src/components/forms/db_forms.js')]);
 const page=new FormPage('page');
 t.after(()=>{page.clear();dom.window.close();Object.assign(globalThis,originalGlobals);});
 t.mock.method(FormRenderer,'render',()=>{});
 t.mock.method(DbForms,'getMetaPurchaseConsent',async()=>null);
 t.mock.method(page,'prefetchPreview',()=>{});
 const model=(duplicate=false)=>new FormModel({link:'summer',key:'k',secret:'s',blueprint:5,occasion:{title:occasion},fields:[
  {id:9,type:'ticket',order:1,data:{max_tickets:4}},{id:8,type:'spot',is_ticket_field:true,order:2},
  ...(duplicate?[{id:10,type:'product_type',is_ticket_field:true,order:3,
   product_type_data:{title:'Vstupenky',products:[{id:53,title:'Stání',price:50,currency_code:'CZK'}]}}]:[])]});
 const old=new FormSession(model(true),{backend:null});
 old.setAreaQuantity({nodeId:'a1',productId:53},1,10,{id:53,title:'Stání',price:50,currency_code:'CZK'});
 const sent=[];const sink={record:input=>{const wire=analyticsPayload(input);if(wire)sent.push(wire);return !!wire;},capture:()=>sink.record};
 t.mock.method(page,'startMeasurement',formModel=>{
  page.analytics?.dispose();
  page.analytics=new FormDataLayer({win:{crypto:globalThis.crypto},model:formModel,sink});
  page.analytics.activate(page.currentSession);
 });
 return {page,old,model,sent};
}

test('rendering a restored draft without a fresh blueprint drops stale areas before checkout',async t=>{
 const {page,old,model,sent}=await draftPageFixture(t);
 for(const waitlist of [false,true]){
  const fresh=model();
  if(waitlist) fresh.registrationMode='waitlist';else fresh.blueprint=null;
  page.renderForm(fresh,false,{previous:old,spots:[],blueprintProducts:null});
  const session=page.currentSession;
  assert.equal(session.state.tickets.length,0);assert.equal(session.payload.ticket.length,0);
  assert.equal(session.state.totalPrice,0);assert.equal(session.blueprintProducts,undefined);
  await settle();page.analytics.review(session.payload,session);
 }
 assert.equal(sent.some(p=>p.event==='begin_checkout'),false);
});

test('restoring an area keeps its product when the duplicate sub-field disappeared',async t=>{
 const {page,old,model,sent}=await draftPageFixture(t);
 assert.equal(old.state.tickets[0].fields[0]._subFieldId,10);
 const product={id:53,title:'Stání',price:60,currency_code:'CZK'};
 const plan={areaProducts:new Map([['a1',product]]),
  areaBindings:new Map([['a1',{nodeId:'a1',productId:53}]]),areaAvailability:new Map([['a1',10]])};
 page.renderForm(model(),false,{previous:old,spots:[],blueprintProducts:[product],plan});
 const session=page.currentSession;
 assert.equal(session.state.tickets.length,1);
 assert.equal(Object.hasOwn(session.state.tickets[0].fields[0],'_subFieldId'),false);
 assert.deepEqual(session.payload.ticket[0].fields,[{product_type:53,price:60,currency_code:'CZK'}]);
 assert.equal(session.state.totalPrice,60);
 await settle();page.analytics.review(session.payload,session);
 assert.deepEqual(items(sent.find(p=>p.event==='begin_checkout')),[['product_53',1,60]]);
});

test('applied coupon and per-unit discount are optional checkout fields that never change value',()=>{
 const discounted={...paid,price:90,discount:10};
 const project=(event,ecommerce={},item=discounted)=>analyticsPayload(['purchase','meta_purchase'].includes(event)
  ? {...purchase,event,meta_purchase_allowed:true,meta_purchase_expires_at:Date.now()+60000,ecommerce:{...purchase.ecommerce,coupon:couponReference,...ecommerce,items:[item]}}
  : {event,ecommerce:{currency:'CZK',payment_type:'bank_transfer',coupon:couponReference,...ecommerce,items:[item]}}).ecommerce;
 for(const event of ['begin_checkout','add_payment_info','purchase','meta_purchase']){
  const result=project(event);
  assert.equal(result.coupon,couponReference,event);assert.deepEqual(result.items,[discounted],event);
  assert.equal(result.value,180,event+' value stays the net total');
 }
 for(const event of ['view_item','add_to_cart','remove_from_cart']){
  const result=project(event);
  assert.equal('coupon' in result,false,event);assert.deepEqual(result.items,[{...paid,price:90}],event);
 }
 for(const coupon of ['SAVE30',couponReference+'\n','summer','SUM MER','A@B','X'.repeat(65),'','A\nB',7,null,{code:'X'}]){
  const result=project('purchase',{coupon});
  assert.equal('coupon' in result,false,JSON.stringify(coupon));assert.equal(result.value,180);
 }
 for(const discount of [0,-1,Number.NaN,Infinity,'10',null,1e9]){
  const result=project('purchase',{},{...discounted,discount});
  assert.deepEqual(result.items,[{...paid,price:90}],String(discount));assert.equal(result.value,180);
 }
 assert.deepEqual(project('purchase',{},{...discounted,discount:0.005}).items[0].discount,0.01,'money rounding');
 const legacy=analyticsPayload(purchase).ecommerce;
 assert.equal('coupon' in legacy,false,'stored facts without a code remain valid');assert.deepEqual(legacy.items,[paid]);
});

test('checkout projects the confirmed quote code and allocation without merging different discounts',()=>{
 const sent=[];
 const layer=new FormDataLayer({win:{document:{documentElement:{lang:'cs'}}},model:{occasionTitle:'Letní fest',visibleFields:[
  {id:4,type:'product_type',productTypeData:{title:'Vstupenky'},options:[{id:11,title:'Concert',price:100,currency:'CZK'},{id:12,title:'Parking',price:20,currency:'CZK'}]}]},
  sink:{record:p=>{sent.push(analyticsPayload(p));return true;}}});
 const payload={ticket:[{fields:[{product_type:11}]},{fields:[{product_type:11}]},{fields:[{product_type:11}]},{fields:[{product_type:12}]}]};
 const lines=[{productId:11,base:100,discount:10,net:90,currency:'CZK'},{productId:11,base:100,discount:10.01,net:89.99,currency:'CZK'},
  {productId:11,base:100,discount:10,net:90,currency:'CZK'},{productId:12,base:20,discount:0,net:20,currency:'CZK'}];
 const session={payload,discountCode:{valid:true,quote:{code:'SAVE30',analyticsCoupon:couponReference,lines}}};
 layer.review(payload,session);layer.payment(payload,'bank',session);
 const [checkout,info]=sent.filter(p=>['begin_checkout','add_payment_info'].includes(p?.event));
 for(const event of [checkout,info]){
  assert.equal(event.ecommerce.coupon,couponReference);assert.equal(event.ecommerce.value,289.99);
  assert.deepEqual(event.ecommerce.items.map(i=>[i.item_id,i.price,i.discount,i.quantity]),
   [['product_11',90,10,2],['product_11',89.99,10.01,1],['product_12',20,undefined,1]]);
 }
 assert.equal(info.ecommerce.payment_type,'bank_transfer');
 assert.doesNotMatch(JSON.stringify(sent),/SAVE30/,'redeemable text stays in checkout');
 // Cart deltas under a valid code: adding all four, then removing parking and one concert.
 layer.update(payload,session);
 const smaller={ticket:payload.ticket.slice(0,2)};
 layer.update(smaller,{payload:smaller,discountCode:{valid:true,quote:{code:'SAVE30',analyticsCoupon:couponReference,lines:lines.slice(0,2)}}});
 const deltas=sent.filter(p=>['add_to_cart','remove_from_cart'].includes(p?.event));
 assert.deepEqual(deltas.map(p=>p.event),['add_to_cart','remove_from_cart'],'both cart deltas were sent');
 for(const delta of deltas){
  assert(delta.ecommerce.items.length>0,delta.event);
  assert.equal('coupon' in delta.ecommerce,false,delta.event+' has no coupon');
  assert(delta.ecommerce.items.every(i=>!('discount' in i)),delta.event+' items have no discount');
 }
 assert.deepEqual(deltas[1].ecommerce.items.map(i=>[i.item_id,i.quantity]),[['product_11',1],['product_12',1]]);
 sent.length=0;
 layer.review(payload,{payload,discountCode:{valid:false,quote:{code:'SAVE30',analyticsCoupon:couponReference,lines}}});
 assert.equal('coupon' in sent.find(p=>p?.event==='begin_checkout').ecommerce,false,'a stale quote has no code');
});

const quotedCheckout=lines=>{
 const sent=[];
 const layer=new FormDataLayer({win:{document:{documentElement:{lang:'cs'}}},model:{occasionTitle:'Letní fest',visibleFields:[
  {id:4,type:'product_type',productTypeData:{title:'Vstupenky'},options:[{id:11,title:'Concert',price:100,currency:'CZK'}]}]},
  sink:{record:p=>{sent.push(analyticsPayload(p));return true;}}});
 const payload={ticket:lines.map(()=>({fields:[{product_type:11}]}))};
 const session={payload,discountCode:{valid:true,quote:{code:'FREE-ALL',analyticsCoupon:couponReference,lines}}};
 layer.review(payload,session);layer.payment(payload,'bank',session);
 return sent.filter(p=>['begin_checkout','add_payment_info'].includes(p?.event));
};

test('a 100 % code keeps coupon and full per-unit discount on a net-zero checkout',()=>{
 const events=quotedCheckout([{productId:11,base:100,discount:100,net:0,currency:'CZK'},{productId:11,base:100,discount:100,net:0,currency:'CZK'}]);
 assert.deepEqual(events.map(e=>e.event),['begin_checkout','add_payment_info']);
 for(const event of events){
  assert.equal(event.ecommerce.coupon,couponReference,event.event);assert.equal(event.ecommerce.value,0,event.event);
  assert.deepEqual(event.ecommerce.items.map(i=>[i.item_id,i.price,i.discount,i.quantity]),[['product_11',0,100,2]],event.event+' discount equals the base price');
 }
 assert.equal(events[1].ecommerce.payment_type,'free','a net-zero order pays nothing');
});

test('a discount that rounds to zero cents is omitted while the item and coupon remain',()=>{
 const purchaseItem=discount=>analyticsPayload({...purchase,ecommerce:{...purchase.ecommerce,coupon:couponReference,items:[{...paid,discount}]}}).ecommerce;
 const tiny=purchaseItem(0.004);
 assert.deepEqual(tiny.items,[paid],'0.004 rounds to 0 and is dropped');assert.equal(tiny.coupon,couponReference);assert.equal(tiny.value,200);
 assert.equal(purchaseItem(0.005).items[0].discount,0.01,'half a cent still rounds up');
 const [checkout]=quotedCheckout([{productId:11,base:100,discount:0.004,net:100,currency:'CZK'}]);
 assert.deepEqual(checkout.ecommerce.items.map(i=>[i.item_id,i.price,i.quantity]),[['product_11',100,1]]);
 assert.equal('discount' in checkout.ecommerce.items[0],false,'the client allocation is dropped at the boundary');
 assert.equal(checkout.ecommerce.coupon,couponReference);assert.equal(checkout.ecommerce.value,100);
});

test('discounted purchase projection keeps coupon and clears all nested discount data in one reset',()=>{
 const projected=measurementDataLayerPayload({...purchase,ecommerce:{...purchase.ecommerce,coupon:couponReference,items:[{...paid,price:90,discount:10}]}});
 assert.equal(projected.event,'festapp_purchase');assert.equal(projected._clear,true);
 assert.equal(projected.ecommerce.coupon,couponReference);assert.equal(projected.ecommerce.value,180);
 assert.equal(projected.ecommerce.items[0].discount,10);
 const reset=measurementDataLayerReset(projected);
 assert.deepEqual(Object.keys(reset).sort(),Object.keys(projected).filter(key=>!['event','_clear'].includes(key)).sort());
 assert.ok(Object.values(reset).every(value=>value===null));
 assert.equal(reset.ecommerce,null,'one ecommerce reset clears coupon and item discounts together');
});

test('equal net prices with different discounts stay separate without creating cart quantity deltas',()=>{
 const f=layerFixture();f.session.payload={fields:[],ticket:[{fields:[{product_type:11}]},{fields:[{product_type:11}]}]};
 f.session.discountCode={valid:true,quote:{code:'SAVE',lines:[
  {productId:11,net:90,discount:10,currency:'CZK'},{productId:11,net:90,discount:20,currency:'CZK'}]}};
 f.layer.update(f.session.payload,f.session);
 f.layer.review(f.session.payload,f.session);
 assert.deepEqual(f.last('begin_checkout').ecommerce.items.map(i=>[i.price,i.discount,i.quantity]),[[90,10,1],[90,20,1]]);
 const count=f.sent.length;
 f.session.discountCode.quote.lines[1].discount=10;
 f.layer.update(f.session.payload,f.session);
 assert.equal(f.sent.length,count,'reallocation does not change the quantity');
 f.layer.review(f.session.payload,f.session);
 assert.deepEqual(f.last('begin_checkout').ecommerce.items.map(i=>[i.price,i.discount,i.quantity]),[[90,10,2]]);
});

for(const kind of ['ticket','seat','area']) for(const free of [false,true])
 test(`adversarial ${kind} checkout keeps quote rounding and coupon removal, free=${free}`,()=>{
  const f=layerFixture({fields:kind==='ticket'?[productField(4,[product(11,100)])]:[]});
  const current={id:11,title:'Vstupenka',price:100,currency_code:'CZK'};
  f.session.state.tickets=[{id:'first',_blueprintProduct:current},{id:'second',_blueprintProduct:current}];
  f.session.payload.ticket=kind==='seat' ? [{spot:1},{spot:2}] :
   [{fields:[{product_type:11}]},{fields:[{product_type:11}]}];
  if(kind==='seat') for(const id of ['1','2']) f.session.spotModels.set(id,{productModel:current});
  const nets=free?[0,0]:[89.99,90];
  f.session.discountCode={valid:true,quote:{analyticsCoupon:couponReference,lines:nets.map(net=>({
   productId:11,currency:'CZK',net,discount:100-net}))}};
  f.layer.review(f.session.payload,f.session);f.layer.payment(f.session.payload,'stripe',f.session);
  for(const event of ['begin_checkout','add_payment_info']) {
   const ecommerce=f.last(event).ecommerce;
   assert.equal(ecommerce.value,free?0:179.99);assert.equal(ecommerce.coupon,couponReference);
   assert.deepEqual(ecommerce.items.map(i=>[i.price,i.quantity,i.discount]),free?[[0,2,100]]:[[89.99,1,10.01],[90,1,10]]);
  }
  assert.equal(f.last('add_payment_info').ecommerce.payment_type,free?'free':'card');
  f.session.discountCode.valid=false;
  f.layer.review(f.session.payload,f.session);f.layer.payment(f.session.payload,'stripe',f.session);
  for(const event of ['begin_checkout','add_payment_info']) {
   const ecommerce=f.last(event).ecommerce;
   assert.equal(ecommerce.value,200);assert.equal(ecommerce.coupon,undefined);
   assert.deepEqual(ecommerce.items.map(i=>[i.price,i.quantity,i.discount]),[[100,2,undefined]]);
  }
 });
