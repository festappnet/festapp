import test from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { fixture } from '../../../automation/authorization/benchmark.mjs';
import { openDisposableDatabase } from './postgres.mjs';
import { Operations } from '../src/operations/catalog.mjs';
import {enableFixtureBankPayments} from './form-fixtures.mjs';
import { orderDescriptors } from '../src/operations/orders.mjs';

test('order MCP executor uses real SQL owners for scoped reads, edits, products, payments, queueing and replay',
 {skip:!process.env.FESTAPP_MCP_TEST_DATABASE_URL},async t=>{
 const db=await openDisposableDatabase(process.env.FESTAPP_MCP_TEST_DATABASE_URL);await db.query('BEGIN');
 assert.equal((await db.query('select bool_and(paused AND worker_url IS NULL) safe from email_capacity')).rows[0].safe,true);
 t.after(async()=>{await db.query('ROLLBACK');await db.end();});
 const f=await fixture(db,1);await enableFixtureBankPayments(db,f,{cash:true});
 const form=Number((await db.query("insert into forms(occasion,title,link,key,data) values($1,'Order MCP form',gen_random_uuid()::text,gen_random_uuid(),'{}') returning id",[f.occasion])).rows[0].id);
 const field=Number((await db.query("insert into form_fields(form,title,type) values($1,'Email','email') returning id",[form])).rows[0].id);
 const commentField=Number((await db.query("insert into form_fields(form,title,type) values($1,'Preference','text') returning id",[form])).rows[0].id);
 const documentField=Number((await db.query("insert into form_fields(form,title,type) values($1,'Document','id_document') returning id",[form])).rows[0].id);
 const bank=Number((await db.query("insert into eshop.bank_accounts(title,type,supported_currencies) values('Order fixture bank','FIO',ARRAY['CZK']) returning id")).rows[0].id);
 await db.query('insert into eshop.unit_bank_accounts(unit,bank_account) values($1,$2)',[f.unit,bank]);
 const productType=Number((await db.query("insert into eshop.product_types(occasion,title,type) values($1,'Admission','entry') returning id",[f.occasion])).rows[0].id);
 const product=Number((await db.query("insert into eshop.products(occasion,product_type,title,price,currency_code,maximum) values($1,$2,'Admission',100,'CZK',100) returning id",[f.occasion,productType])).rows[0].id);
 const product2=Number((await db.query("insert into eshop.products(occasion,product_type,title,price,currency_code,maximum) values($1,$2,'Dinner',50,'CZK',100) returning id",[f.occasion,productType])).rows[0].id);
 async function createOrder(state='ordered'){
  await db.query('RESET ROLE');
  const pi=Number((await db.query("insert into eshop.payment_info(amount,paid,returned,currency_code,variable_symbol,payment_method,bank_account) values(200,0,0,'CZK',12345,'bank',$1) returning id",[bank])).rows[0].id);
  const id=Number((await db.query("insert into eshop.orders(occasion,form,payment_info,state,price,currency_code,order_sequence,order_symbol,data) values($1,$2,$3,$4,200,'CZK',next_order_sequence($1),generate_order_symbol(),$5) returning id",[f.occasion,form,pi,state,{email:'buyer@example.invalid',name:'ABCDEFGHIJ',fields:[{[field]:'buyer@example.invalid'},{[commentField]:'PRIVATE_ORDER_ANSWER'},{[documentField]:'PRIVATE_DOCUMENT'}],tickets:[]}])).rows[0].id);
  const tickets=[];
  for(let i=0;i<2;i++){
   const ticket=Number((await db.query("insert into eshop.tickets(occasion,state,ticket_symbol) values($1,$2,gen_random_uuid()::text) returning id",[f.occasion,state])).rows[0].id);tickets.push(ticket);
   await db.query('insert into eshop.order_product_ticket("order",product,ticket) values($1,$2,$3)',[id,product,ticket]);
  }
  await db.query("update eshop.orders set data=data||jsonb_build_object('tickets',$2::jsonb) where id=$1",[id,JSON.stringify(tickets.map(ticket=>({id:ticket,products:[{id:product,price:100}]})))]);
  await db.query('SET LOCAL ROLE authenticated');return {id,pi,tickets};
 }
 const a=await createOrder();const b=await createOrder();
 for(const signature of ['operator_order_revision_internal_v1(bigint)','operator_order_snapshot_internal_v1(bigint,boolean)','get_order_allowed_actions_internal_v1(bigint,jsonb)','check_operator_order_scope_internal_v1(bigint,bigint,bigint,boolean)']) assert.equal((await db.query("select has_function_privilege('authenticated',$1,'EXECUTE') allowed",['public.'+signature])).rows[0].allowed,false);
 const publicFns=['get_operator_mcp_orders_v1(bigint,bigint,bigint,integer,bigint,text,text,bigint)','get_operator_mcp_order_data_v1(bigint,bigint,bigint,bigint,text,text[])','get_operator_order_report_v1(bigint,bigint,bigint)','get_operator_orders_v1(bigint,bigint,bigint,integer,bigint,text,text,bigint)','manage_operator_order_v1(bigint,bigint,bigint,bigint,uuid,text,text,jsonb)'];
 for(const signature of publicFns) assert.deepEqual((await db.query("select has_function_privilege('authenticated',$1,'EXECUTE') allowed,has_function_privilege('anon',$1,'EXECUTE') anon,has_function_privilege('service_role',$1,'EXECUTE') service",['public.'+signature])).rows[0],{allowed:true,anon:false,service:false});
 const safeRead=async(symbol,orderId,limit=25,before=null)=>(await db.query(
  'select get_operator_mcp_orders_v1($1,$2,$3,$4,$5,NULL,$6,$7) value',[f.occasion,f.org,f.unit,limit,before,symbol,orderId])).rows[0].value;
 const safeDetail=(await safeRead(null,a.id)).orders[0];
 assert.equal(safeDetail.revision.length,64);
 assert(safeDetail.allowedActions.includes('view'));
 assert.equal(safeDetail.tickets.length,2);
 for(const key of ['customer','note','responses','formFields']) assert(!Object.hasOwn(safeDetail,key));
 assert(!JSON.stringify(safeDetail).includes('PRIVATE_'));
 assert.deepEqual((await safeRead('ABCDEFGHIJ',null)).orders,[]);
 assert.deepEqual((await safeRead(safeDetail.symbol,null)).orders.map(o=>o.id),[a.id]);
 const safePage=await safeRead(null,null,1);
 assert.equal(safePage.orders[0].id,b.id);
 assert.equal(safePage.nextCursor,b.id);
 assert.equal((await safeRead(null,null,1,b.id)).orders[0].id,a.id);
 const privateRead=async(kind,fields)=>(await db.query(
  'select get_operator_mcp_order_data_v1($1,$2,$3,$4,$5,$6) value',[f.occasion,f.org,f.unit,a.id,kind,fields])).rows[0].value;
 assert.deepEqual((await privateRead('contacts',['email'])).values,{email:'buyer@example.invalid'});
 assert.deepEqual((await privateRead('responses',[field,commentField,documentField].map(String))).values,
  {[commentField]:'PRIVATE_ORDER_ANSWER'});
 // The SQL adapter exercises the same executor and decoder as the remote tools.
 let loseNextResponse=false;
 const client={rpc:async(name,args)=>{
  await db.query('SAVEPOINT rpc');
  try{
   let sql,values;
   if(name==='get_operator_order_report_v1'){sql='select get_operator_order_report_v1($1,$2,$3) value';values=[args.p_occasion,args.p_organization,args.p_unit];}
   else if(name==='get_operator_orders_v1'){sql='select get_operator_orders_v1($1,$2,$3,$4,$5,$6,$7,$8) value';values=[args.p_occasion,args.p_organization,args.p_unit,args.p_limit,args.p_before,args.p_state,args.p_search,args.p_order];}
   else {assert.equal(name,'manage_operator_order_v1');sql='select manage_operator_order_v1($1,$2,$3,$4,$5,$6,$7,$8) value';values=[args.p_occasion,args.p_organization,args.p_unit,args.p_order,args.p_command_id,args.p_expected_revision,args.p_action,args.p_changes];}
   const data=(await db.query(sql,values)).rows[0].value;await db.query('RELEASE SAVEPOINT rpc');
   if(loseNextResponse && name==='manage_operator_order_v1'){loseNextResponse=false;return {data:null,error:{code:'ECONNRESET',status:503}};}
   return {data,error:null};
  }catch(e){await db.query('ROLLBACK TO SAVEPOINT rpc');await db.query('RELEASE SAVEPOINT rpc');return {data:null,error:{code:e.code,message:e.message,status:e.code==='42501'?403:400}};}
 }};
 const owner={root:'/tmp/festapp-orders-test',profile:{organizationId:f.org,tenantId:'fixture',name:'orders-fixture',backendOrigin:'http://127.0.0.1:61022'},allowedOperations:orderDescriptors.map(d=>d.id),
  authorized:action=>action(client,{userId:f.actor}),delegatedContext:async()=>({organizationId:f.org,unitId:f.unit})};
 const ops=new Operations(owner);
 const invoke=async(operation,args={})=>ops.invoke(operation,{occasionId:f.occasion,...args});
 const inspect=async id=>{const r=await invoke('orders.inspect',{orderId:id});assert.equal(r.ok,true,JSON.stringify(r));return r.data.orders[0];};
 let r=await invoke('orders.report');assert.equal(r.ok,true,JSON.stringify(r));assert.equal(r.data.report.valid.tickets.total,4);assert.equal(r.data.report.valid.orders.total,2);
 r=await invoke('orders.list',{limit:1});assert.equal(r.ok,true,JSON.stringify(r));assert.equal(r.data.orders.length,1);assert.equal(r.data.orders[0].id,b.id);assert.equal(r.data.nextCursor,b.id);
 r=await invoke('orders.list',{before:b.id,limit:1});assert.equal(r.data.orders[0].id,a.id);assert.equal(r.data.nextCursor,null);
 const admin=(await db.query('select get_orders($1::text,NULL::text,NULL::jsonb) value',[f.link])).rows[0].value;
 let row=await inspect(a.id);assert.deepEqual(admin.data.orders.find(o=>o.id===a.id).allowedActions,row.allowedActions);assert.equal(row.ticketCount,2);assert(!JSON.stringify(row).includes('ticket_symbol'));assert(!JSON.stringify(row).includes('requestSecret'));
 const units=async id=>{const r=await invoke('orders.productUnits',{orderId:id});assert.equal(r.ok,true,JSON.stringify(r));return r.data;};
 assert(!JSON.stringify(row).includes('orderItemId'),'released orders.inspect shape remains stable');
 const legacyDetail=(await db.query('select get_products_for_ticket($1) value',[a.tickets[0]])).rows[0].value;
 assert.equal(legacyDetail.data.ticket.products[0].order_product_ticket_id,
    (await units(a.id)).tickets.find(t=>t.id===a.tickets[0]).products[0].orderItemId,'legacy editor resolves the same unique purchased unit');
 const note={orderId:a.id,commandId:randomUUID(),expectedRevision:row.revision,changes:{note:'Reviewed',responses:{[field]:'new@example.invalid'}}};
 r=await invoke('orders.update',note);assert.equal(r.ok,true,JSON.stringify(r));assert.equal(r.data.replayed,false);
 const repeated=await invoke('orders.update',note);assert.equal(repeated.ok,true,JSON.stringify(repeated));assert.equal(repeated.data.replayed,true);assert.equal(repeated.data.revision,r.data.revision);
 assert.equal((await inspect(a.id)).customer.email,'new@example.invalid');
 r=await invoke('orders.update',{...note,commandId:randomUUID(),changes:{note:'Stale'}});assert.equal(r.error.code,'ORDER_CHANGED_RELOAD_REQUIRED');
 assert.equal((await invoke('orders.update',{...note,changes:{note:'Reused UUID with different content'}})).ok,false);
 row=await inspect(a.id);
 r=await invoke('orders.update',{orderId:a.id,commandId:randomUUID(),expectedRevision:row.revision,changes:{tickets:[{ticketId:a.tickets[0],products:[{productId:product,price:'100'},{productId:product2,price:'50'}]}]}});assert.equal(r.ok,true,JSON.stringify(r));
 assert.equal((await inspect(a.id)).price,'250.00');
 await db.query('RESET ROLE');
 // Model two purchased dinner units with independent sold prices.
 await db.query('SAVEPOINT repeated_units');
 const dinner=Number((await db.query('SELECT id FROM eshop.order_product_ticket WHERE ticket=$1 AND product=$2',[a.tickets[0],product2])).rows[0].id);
 const secondDinner=Number((await db.query('INSERT INTO eshop.order_product_ticket("order",ticket,product,net_price) VALUES($1,$2,$3,49) RETURNING id',[a.id,a.tickets[0],product2])).rows[0].id);
 await db.query(`UPDATE eshop.orders SET data=jsonb_set(data,'{tickets,0,products}',(data#>'{tickets,0,products}')||$2::jsonb) WHERE id=$1`,
    [a.id,JSON.stringify([{id:product2,order_product_ticket_id:secondDinner,price:49,buyer_answers:[{id:'note',value:'PRIVATE_ORDER_TEST'}]}])]);
 await db.query('SET LOCAL ROLE authenticated');
 const repeatedRow=await units(a.id);
 const sold=repeatedRow.tickets.find(t=>t.id===a.tickets[0]).products;
 assert.deepEqual(sold.filter(p=>p.id===product2).map(p=>[p.orderItemId,Number(p.price)]),[[dinner,50],[secondDinner,49]]);
 assert(!JSON.stringify(repeatedRow).includes('PRIVATE_ORDER_TEST'));
 const updateUnits=products=>invoke('orders.update',{orderId:a.id,commandId:randomUUID(),expectedRevision:repeatedRow.revision,
    changes:{tickets:[{ticketId:a.tickets[0],products}]}});
 const payload=sold.map(p=>({productId:p.id,orderItemId:p.orderItemId,price:p.orderItemId===secondDinner?'48':p.price}));
 assert.equal((await updateUnits(payload.map(({orderItemId,...rest})=>rest))).error.code,'ORDER_PRODUCT_UNIT_ID_REQUIRED');
 assert.equal((await updateUnits(payload)).ok,true);
 const edited=(await units(a.id)).tickets.find(t=>t.id===a.tickets[0]).products.filter(p=>p.id===product2);
 assert.deepEqual(edited.map(p=>[p.orderItemId,Number(p.price)]),[[dinner,50],[secondDinner,48]]);
 await db.query('ROLLBACK TO SAVEPOINT repeated_units');
 const admissionType=(await db.query("insert into eshop.product_types(occasion,title,type) values($1,'Standing','spot') returning id",[f.occasion])).rows[0].id;
 const admissionProduct=Number((await db.query("insert into eshop.products(occasion,product_type,title,price,currency_code) values($1,$2,'Standing',80,'CZK') returning id",[f.occasion,admissionType])).rows[0].id);
 await db.query('SET LOCAL ROLE authenticated');
 row=await inspect(a.id);
 const rejected=await invoke('orders.update',{orderId:a.id,commandId:randomUUID(),expectedRevision:row.revision,
  changes:{note:'Must roll back',tickets:[{ticketId:a.tickets[0],products:[
   {productId:product,price:'100'},{productId:product2,price:'50'},{productId:admissionProduct,price:'80'}
  ]}]}});
 assert.equal(rejected.error.code,'ADMISSION_CHANGE_REQUIRES_COMMAND');
 assert.deepEqual(await inspect(a.id),row,'failed admission edit keeps order data and revision');

 row=await inspect(a.id);const payment={orderId:a.id,commandId:randomUUID(),expectedRevision:row.revision,amount:'250.00',currency:'CZK',receivedAt:'2026-10-22T18:00:00Z'};
 loseNextResponse=true;r=await invoke('payments.record',payment);assert.equal(r.ok,false);assert.equal(r.error.retryable,true);
 r=await invoke('payments.record',payment);assert.equal(r.ok,true,JSON.stringify(r));assert.equal(r.data.replayed,true);
 assert.equal((await inspect(a.id)).state,'paid');
 await db.query('RESET ROLE');assert.equal(Number((await db.query('select count(*) n from eshop.transactions where payment_info=$1',[a.pi])).rows[0].n),1);await db.query('SET LOCAL ROLE authenticated');
 row=await inspect(a.id);const send={orderId:a.id,commandId:randomUUID(),expectedRevision:row.revision};
 r=await invoke('orders.send_tickets',send);assert.equal(r.ok,true,JSON.stringify(r));assert.equal(r.data.delivery,'queued');
 const message=r.data.messageId;assert.equal((await invoke('orders.send_tickets',send)).data.messageId,message);
 await db.query('RESET ROLE');const queued=(await db.query('select recipient from email_messages where message_id=$1',[message])).rows[0];assert.equal(queued.recipient,'new@example.invalid');await db.query('SET LOCAL ROLE authenticated');
 row=await inspect(b.id);r=await invoke('orders.mark_paid',{orderId:b.id,commandId:randomUUID(),expectedRevision:row.revision});assert.equal(r.ok,true,JSON.stringify(r));assert.equal((await inspect(b.id)).state,'paid');
 row=await inspect(b.id);const cancel={orderId:b.id,commandId:randomUUID(),expectedRevision:row.revision};r=await invoke('orders.cancel',cancel);assert.equal(r.ok,true,JSON.stringify(r));assert.equal((await invoke('orders.cancel',cancel)).data.replayed,true);assert.equal((await inspect(b.id)).state,'storno');
 r=await invoke('orders.report');assert.equal(r.ok,true,JSON.stringify(r));assert.equal(r.data.report.valid.tickets.total,2);
 // Currency and manager checks still belong to the canonical payment owner.
 row=await inspect(a.id);
 const extra={orderId:a.id,commandId:randomUUID(),expectedRevision:row.revision,amount:'1.00',currency:'EUR',receivedAt:'2026-10-22T18:00:00Z'};
 assert.equal((await invoke('payments.record',extra)).ok,false);
 await db.query('RESET ROLE');await db.query('update unit_users set is_manager=false where unit=$1 and "user"=$2',[f.unit,f.actor]);await db.query('SET LOCAL ROLE authenticated');
 assert.equal((await invoke('payments.record',{...extra,commandId:randomUUID(),currency:'CZK'})).ok,false);
 // A known order ID does not authorize another event or organizer.
 const scope=owner.delegatedContext;owner.delegatedContext=async()=>({organizationId:f.org,unitId:f.unit+999999});assert.equal((await invoke('orders.inspect',{orderId:a.id})).error.code,'FORBIDDEN');owner.delegatedContext=scope;
 // Bounded reads exercise canonical SQL with more than one maximum-size page.
 for(let i=0;i<51;i++) await createOrder();
 const savedPermit=owner.permitsOperation;
 owner.permitsOperation=id=>['orders.report','orders.list','orders.inspect'].includes(id);
 r=await invoke('orders.list',{limit:50});assert.equal(r.ok,true);assert.equal(r.data.orders.length,50);assert(r.data.nextCursor);
 assert(r.data.orders.every(o=>o.allowedActions.length===1&&o.allowedActions[0]==='view'));
 const tail=await invoke('orders.list',{limit:50,before:r.data.nextCursor});assert.equal(tail.data.orders.length,3);assert.equal(tail.data.nextCursor,null);
 assert.equal((await invoke('orders.list',{search:'no-matching-synthetic-symbol'})).data.orders.length,0);
 const unpaid=await invoke('orders.list',{state:'ordered',limit:50});assert.equal(unpaid.data.orders.length,50);assert(unpaid.data.orders.every(o=>o.state==='ordered'));
 owner.permitsOperation=savedPermit;
 await db.query('RESET ROLE');await db.query('update occasion_users set is_editor_order=false,is_editor_order_view=false where occasion=$1 and "user"=$2',[f.occasion,f.actor]);await db.query('SET LOCAL ROLE authenticated');
 assert.equal((await invoke('orders.inspect',{orderId:a.id})).error.code,'FORBIDDEN');assert.equal((await invoke('payments.record',payment)).error.code,'FORBIDDEN');
});
