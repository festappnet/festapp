-- test-setup: database/tests/helpers/high_volume_email_fixture.sql
-- Transaction-local fixtures. All email envelopes are sealed test doubles; no provider is invoked.
BEGIN;
SELECT set_config('request.jwt.claim.role','service_role',true);
SELECT set_config('festapp.email_wake','scheduled',true);
-- File-local identities keep parallel waitlist fixtures from sharing abuse locks.
DO $$ DECLARE alias text:='overview_'||gen_random_uuid(); BEGIN
 PERFORM create_user_for_test(alias,alias||'@example.invalid');
 PERFORM set_config('festapp.test_overview_actor',get_user_id(alias)::text,true);
 PERFORM set_config('festapp.test_overview_email',gen_random_uuid()||'@example.invalid',true);
END $$;
CREATE FUNCTION pg_temp.fixture(cap integer DEFAULT 1) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE org bigint; un bigint; oc bigint; f bigint; fk uuid; pt bigint; prod bigint; bank bigint; actor uuid; suffix text:=gen_random_uuid()::text;
BEGIN
 INSERT INTO organizations(title) VALUES('Waitlist regression '||suffix) RETURNING id INTO org;
 INSERT INTO eshop.payment_method_policy_scopes(organization_id,preferred_method) VALUES(org,'bank');
 INSERT INTO eshop.organization_payment_method_policies(organization_id,method,enabled) VALUES(org,'bank',true);
 INSERT INTO units(title,organization) VALUES('Waitlist regression',org) RETURNING id INTO un;
 INSERT INTO occasions(title,unit,organization,link,start_time,end_time) VALUES('Waitlist regression',un,org,suffix,now(),now()+interval '1 day') RETURNING id INTO oc;
 INSERT INTO forms(occasion,link,participant_capacity,waitlist_enabled,waitlist_offer_duration_seconds) VALUES(oc,suffix,cap,cap IS NOT NULL,CASE WHEN cap IS NOT NULL THEN 3600 END) RETURNING id,key INTO f,fk;
 PERFORM public.reserve_public_link_internal('occasion',oc,suffix,true);
 PERFORM public.reserve_public_link_internal('form',f,suffix,true);
 INSERT INTO eshop.bank_accounts(title,type,supported_currencies) VALUES('Regression bank','FIO',ARRAY['CZK']) RETURNING id INTO bank;
 INSERT INTO eshop.unit_bank_accounts(unit,bank_account) VALUES(un,bank);
 UPDATE public.forms SET bank_account=bank,data=coalesce(data,'{}')||'{"payments":{"bankEnabled":true}}'::jsonb WHERE id=f;
 INSERT INTO eshop.product_types(title,type,occasion) VALUES('spot','spot',oc) RETURNING id INTO pt;
 INSERT INTO eshop.products(title,product_type,price,currency_code,occasion) VALUES('Admission',pt,100,'CZK',oc) RETURNING id INTO prod;
 INSERT INTO form_fields(form,product_type,type) VALUES(f,pt,'product_type');
 actor:=current_setting('festapp.test_overview_actor')::uuid;
 IF actor IS NULL THEN RAISE EXCEPTION 'Bootstrap auth user required'; END IF;
 INSERT INTO occasion_users(occasion,"user",is_editor_order,is_editor_order_view,is_editor) VALUES(oc,actor,true,true,true);
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 RETURN jsonb_build_object('organization',org,'unit',un,'occasion',oc,'form',f,'key',fk,'type',pt,'product',prod,'actor',actor,'link',suffix);
END $$;
CREATE FUNCTION pg_temp.checkout(x jsonb,tickets bigint[] DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('form',x->'key','email',current_setting('festapp.test_overview_email'),'ticket',
 CASE WHEN tickets IS NULL THEN jsonb_build_array(jsonb_build_object('fields',jsonb_build_array(jsonb_build_object('product_type',x->'product'))))
 ELSE (SELECT jsonb_agg(jsonb_build_object('ticketId',id,'fields',jsonb_build_array(jsonb_build_object('product_type',x->'product')))) FROM unnest(tickets) id) END);
$$;
CREATE FUNCTION pg_temp.delivery(code text,token text,oid bigint DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('orderId',oid,'recipient',current_setting('festapp.test_overview_email'),'templateCode',code,
 'tokenHash',encode(extensions.digest(token,'sha256'),'hex'),'contentHash',repeat('f',64),'sealed',jsonb_build_object('ciphertext','sealed-test-double'));
$$;
CREATE FUNCTION pg_temp.register(x jsonb,n integer,token text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; payload jsonb;
BEGIN
 payload:=jsonb_build_object('form',x->'key','email',current_setting('festapp.test_overview_email'),'tickets',(SELECT jsonb_agg(jsonb_build_object('fields','[]'::jsonb)) FROM generate_series(1,n)));
 r:=public.execute_waitlist_command_client_sync_v1('register',payload,gen_random_uuid(),gen_random_uuid(),NULL,jsonb_build_array(pg_temp.delivery('waitlist_confirmation',coalesce(token,encode(extensions.gen_random_bytes(32),'hex')))));
 IF r#>>'{data,code}' IS DISTINCT FROM '200' THEN RAISE EXCEPTION 'Register failed %',r; END IF;
 RETURN jsonb_build_object('order',(r#>>'{data,order,id}')::bigint,'response',r,'payload',payload);
END $$;
CREATE FUNCTION pg_temp.offer(x jsonb,oid bigint,n integer,token text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; proposal jsonb;
BEGIN
 PERFORM set_config('request.jwt.claim.sub',x->>'actor',true);
 proposal:=public.get_waitlist_offer_proposal((x->>'form')::bigint);
 r:=public.execute_waitlist_command_client_sync_v1('send',jsonb_build_object('formId',x->'form','revision',proposal->'revision','expiresAt',clock_timestamp()+interval '1 hour','recipients',jsonb_build_array(jsonb_build_object('orderId',oid,'count',n))),gen_random_uuid(),gen_random_uuid(),(x->>'actor')::uuid,jsonb_build_array(pg_temp.delivery('waitlist_offer',coalesce(token,encode(extensions.gen_random_bytes(32),'hex')),oid)));
 IF r#>>'{data,code}' IS DISTINCT FROM '200' THEN RAISE EXCEPTION 'Offer failed %',r; END IF;
 RETURN jsonb_build_object('id',r#>>'{data,offers,0,offerId}','response',r);
END $$;
CREATE FUNCTION pg_temp.accept(x jsonb,w jsonb,tickets bigint[],command uuid DEFAULT gen_random_uuid(),token text DEFAULT NULL,actor uuid DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.execute_waitlist_command_client_sync_v1('accept',jsonb_build_object('offerId',w->'id','ticketIds',to_jsonb(tickets),'token',token,'orderDetails',pg_temp.checkout(x,tickets)),command,'ac000000-0000-0000-0000-000000000001'::uuid,coalesce(actor,(x->>'actor')::uuid));
$$;
-- Read-only test convenience view: every identity, answer and owner comes from
-- existing tickets/OPT/orders. Lifecycle is the public server projection.
CREATE VIEW pg_temp.ticket_rows AS
 SELECT t.*,o.id current_order_id,o.form form_id,coalesce(o.source_waitlist_order_id,o.id) origin_order_id,
 t.data answers,t.waitlist_queue_at queue_at,t.id ticket_id,
 public.get_effective_waitlist_ticket_lifecycle_internal(t.id) lifecycle
 FROM eshop.tickets t JOIN (SELECT DISTINCT "order",ticket FROM eshop.order_product_ticket) link ON link.ticket=t.id
 JOIN eshop.orders o ON o.id=link."order";
CREATE FUNCTION pg_temp.ticket_ids(p_order bigint) RETURNS bigint[] LANGUAGE sql AS $$
 SELECT coalesce(array_agg(DISTINCT ticket ORDER BY ticket),'{}'::bigint[]) FROM eshop.order_product_ticket WHERE "order"=p_order;
$$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(2); y jsonb:=pg_temp.fixture(1); r jsonb; oid bigint; regular bigint; other bigint;
 ids bigint[]; w jsonb; child bigint; aborted_child bigint; view_token text:=encode(extensions.gen_random_bytes(32),'hex'); manage text:=encode(extensions.gen_random_bytes(32),'hex'); offer_token text:=encode(extensions.gen_random_bytes(32),'hex');
 delivery jsonb:=jsonb_build_object('tokenHash',encode(extensions.digest(view_token,'sha256'),'hex'),'sealed',jsonb_build_object('ciphertext','synthetic'),'contentHash',repeat('f',64));
 answer_field bigint; root_field bigint; hidden_field bigint; pid bigint; status text; raw text; source jsonb; replay jsonb; command uuid:=gen_random_uuid();
BEGIN
 FOR i IN 1..2 LOOP r:=public.create_ticket_order_internal_v1(pg_temp.checkout(x)); END LOOP;
 oid:=(pg_temp.register(x,2,manage)->>'order')::bigint;
 INSERT INTO form_fields(form,type,title,is_ticket_field,is_hidden)
 VALUES((x->>'form')::bigint,'text','Arrival time',false,false) RETURNING id INTO root_field;
 INSERT INTO form_fields(form,type,title,is_ticket_field,is_hidden)
 VALUES((x->>'form')::bigint,'text','Internal note',false,true) RETURNING id INTO hidden_field;
 UPDATE eshop.orders SET data=data||jsonb_build_object('fields',jsonb_build_array(
  jsonb_build_object(root_field::text,'After 17:00'),jsonb_build_object(hidden_field::text,'INTERNAL_ONLY')
 )) WHERE id=oid;
 r:=public.create_ticket_order_internal_v1(pg_temp.checkout(y));
 other:=(pg_temp.register(y,1)->>'order')::bigint;
 ids:=pg_temp.ticket_ids(oid);
 PERFORM set_config('request.jwt.claim.sub','',true);
 source:=public.resolve_customer_order_access_v1(manage,oid,NULL,command,delivery);
 replay:=public.resolve_customer_order_access_v1(manage,oid,NULL,gen_random_uuid(),delivery);
 PERFORM assert_eq(source->'source',replay->'source','bootstrap converges to existing encrypted source');
 PERFORM assert_eq(public.get_order_email_overview_source_v1(oid,current_setting('festapp.test_overview_email'),gen_random_uuid())->'source',source->'source','ordinary email reuses initial waitlist token');
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_overview_sources s JOIN eshop.waitlist_capabilities c USING(token_hash) WHERE c.order_id=oid),1::bigint,'single generation');
 PERFORM assert_true(NOT source::text LIKE '%'||view_token||'%','resolver SQL contains no raw token');
 r:=public.get_customer_order_overview(view_token,oid);
 PERFORM assert_eq(r->>'code','200'::text,'view available while waiting');
 PERFORM assert_eq(r->>'organizerName','Waitlist regression'::text,'view shows the event unit name without a verified profile');
 UPDATE public.units SET organization=(y->>'organization')::bigint WHERE id=(x->>'unit')::bigint;
 PERFORM assert_true(public.get_customer_order_overview(view_token,oid)->>'organizerName' IS NULL,
  'view never projects a unit name from another organization');
 UPDATE public.units SET organization=(x->>'organization')::bigint WHERE id=(x->>'unit')::bigint;
 PERFORM assert_eq(r#>>'{root,communicationTone}','formal'::text,'overview defaults to formal');
 UPDATE public.units SET data=coalesce(data,'{}')||'{"communication_tone":"informal"}'::jsonb WHERE id=(x->>'unit')::bigint;
 PERFORM assert_eq(public.get_customer_order_overview(view_token,oid)#>>'{root,communicationTone}','informal'::text,'overview inherits organizer tone');
 UPDATE public.forms SET data=coalesce(data,'{}')||'{"communication_tone":"formal"}'::jsonb WHERE id=(x->>'form')::bigint;
 PERFORM assert_eq(public.get_customer_order_overview(view_token,oid)#>>'{root,communicationTone}','formal'::text,'overview respects form override');
 UPDATE public.forms SET data=data-'communication_tone' WHERE id=(x->>'form')::bigint;

 PERFORM assert_eq(jsonb_array_length(r->'orders'),0,'waiting is not free order');
 PERFORM assert_eq(r#>'{root,answers}','[{"title":"Arrival time","type":"text","value":"After 17:00"}]'::jsonb,
  'overview shows submitted waitlist answers and filters hidden fields');
 PERFORM assert_eq(jsonb_array_length(r->'people'),2,'two stable tickets');
 PERFORM assert_eq(public.get_customer_order_overview(view_token,other)->>'code','403'::text,'wrong root and tenant denied');
 PERFORM assert_eq(public.get_customer_order_overview(manage,oid)->>'code','403'::text,'manage is not view');
 PERFORM assert_eq(public.get_customer_order_overview(repeat('d',64),oid)->>'code','403'::text,'invalid token');
 FOR regular IN SELECT id FROM eshop.orders WHERE form=(x->>'form')::bigint AND state<>'waitlisted' LOOP
  PERFORM public.update_order_and_tickets_to_storno_221(regular); END LOOP;
 w:=pg_temp.offer(x,oid,2,offer_token);
 PERFORM set_config('request.jwt.claim.sub','',true);
 BEGIN PERFORM public.check_waitlist_scope_internal(oid,(w->>'id')::uuid,view_token,NULL,'accept'); RAISE EXCEPTION 'view accepted write'; EXCEPTION WHEN OTHERS THEN IF SQLERRM='view accepted write' THEN RAISE; END IF; END;
 BEGIN PERFORM public.check_waitlist_scope_internal(oid,NULL,view_token,NULL,'withdraw'); RAISE EXCEPTION 'view accepted withdraw'; EXCEPTION WHEN OTHERS THEN IF SQLERRM='view accepted withdraw' THEN RAISE; END IF; END;
 r:=pg_temp.accept(x,w,ARRAY[ids[2]],gen_random_uuid(),offer_token);
 PERFORM assert_eq(r#>>'{data,code}','200'::text,'partial acceptance'); child:=(r#>>'{data,order,id}')::bigint;
 r:=public.get_customer_order_overview(view_token,oid);
 PERFORM assert_eq(jsonb_array_length(r->'orders'),1,'partial child included');
 PERFORM assert_eq(r#>>'{root,answers,0,value}','After 17:00'::text,'partial acceptance retains the original application answers');
 PERFORM assert_eq((r#>>'{orders,0,id}')::bigint,child,'correct child');
 PERFORM assert_eq(jsonb_array_length(r#>'{orders,0,items}'),1,'stored item projection');
 PERFORM assert_eq((SELECT p->>'symbol' FROM jsonb_array_elements(r->'people') p WHERE p->>'id'=ids[2]::text),(SELECT ticket_symbol FROM eshop.tickets WHERE id=ids[2]),'known symbol belongs to scoped admission');
 INSERT INTO form_fields(form,type,title,is_ticket_field,is_hidden) VALUES((x->>'form')::bigint,'text','Meal preference',true,false) RETURNING id INTO answer_field;
 UPDATE eshop.tickets SET data=jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(answer_field::text,'Vegetarian')),'note_hidden','PRIVATE') WHERE id=ids[2];
 r:=public.get_customer_order_overview(view_token,oid);
 PERFORM assert_eq((SELECT p#>>'{answers,0,value}' FROM jsonb_array_elements(r->'people') p WHERE p->>'id'=ids[2]::text),'Vegetarian'::text,'overview includes scoped submitted answers');
 PERFORM assert_true(NOT r::text LIKE '%PRIVATE%','overview never emits raw ticket data');

 PERFORM assert_eq(public.get_customer_order_overview(view_token,child)->>'code','403'::text,'child cannot select scope');
 r:=pg_temp.accept(x,w,ARRAY[ids[1]],gen_random_uuid(),offer_token);
 PERFORM assert_eq(r#>>'{data,code}','200'::text,'remaining in-place acceptance');
 r:=public.get_customer_order_overview(view_token,oid);
 PERFORM assert_eq(jsonb_array_length(r->'orders'),2,'two distinct payments');
 PERFORM assert_eq(jsonb_array_length(r->'people'),2,'no duplicate people');
 -- An aborted split keeps an empty historical child. Only its matching recovery
 -- journal permits omission; arbitrary related orders must still fail closed.
 aborted_child:=public.allocate_ticket_order_identity_internal((x->>'form')::bigint);
 UPDATE eshop.orders SET source_waitlist_order_id=oid,state='storno',price=0 WHERE id=aborted_child;
 PERFORM assert_eq(public.get_customer_order_overview(view_token,oid)->>'code','403'::text,'unproven empty child denied');
 INSERT INTO eshop.waitlist_acceptance_attempts(command_id,source_order_id,target_order_id,offer_id,
 conversion,ticket_ids,slot_ids,previous_order_data,previous_tickets,previous_links,previous_slots,state)
 VALUES(gen_random_uuid(),oid,aborted_child,(w->>'id')::uuid,'split',ids,'{}','{}','[]','[]','[]','aborted');
 r:=public.get_customer_order_overview(view_token,oid);
 PERFORM assert_eq(r->>'code','200'::text,'aborted empty split preserves read');
 PERFORM assert_eq(jsonb_array_length(r->'orders'),2,'aborted child omitted');

 PERFORM assert_true(NOT r::text LIKE '%ticket_symbol%' AND NOT r ? 'data' AND NOT r ? 'changeToken' AND NOT r ? 'capabilities','allowlist only');
 PERFORM assert_false(EXISTS(SELECT 1 FROM jsonb_array_elements(r->'allowedActions') a WHERE a->'enabled'='true'::jsonb),'feature-off overview grants no customer operation');
 PERFORM assert_eq(r->'changeRequests','[]'::jsonb,'existing read scope has no unrelated requests');
 BEGIN PERFORM public.resolve_customer_order_access_v1(offer_token,oid,(w->>'id')::uuid,gen_random_uuid(),delivery); RAISE EXCEPTION 'terminal bootstrap'; EXCEPTION WHEN OTHERS THEN IF SQLERRM='terminal bootstrap' THEN RAISE; END IF; END;
 BEGIN PERFORM public.resolve_customer_order_access_v1(manage,oid,NULL,gen_random_uuid(),delivery); RAISE EXCEPTION 'completed manage bootstrap'; EXCEPTION WHEN OTHERS THEN IF SQLERRM='completed manage bootstrap' THEN RAISE; END IF; END;
 PERFORM assert_eq(public.get_order_email_overview_source_v1(child,current_setting('festapp.test_overview_email'),gen_random_uuid())->'source',source->'source','split child email reuses root token');
 -- Product order follows form fields, regardless of stored JSON array order.
 DECLARE extra_type bigint; extra_product bigint; stable_items jsonb;
 BEGIN
  INSERT INTO eshop.product_types(title,type,occasion) VALUES('Earlier field','product',(x->>'occasion')::bigint) RETURNING id INTO extra_type;
  INSERT INTO eshop.products(title,product_type,price,currency_code,occasion) VALUES('Earlier option',extra_type,0,'CZK',(x->>'occasion')::bigint) RETURNING id INTO extra_product;
  INSERT INTO public.form_fields(form,product_type,type,"order") VALUES((x->>'form')::bigint,extra_type,'product_type',-100);
  INSERT INTO eshop.order_product_ticket("order",ticket,product) VALUES(child,ids[2],extra_product);
  UPDATE eshop.orders SET data=jsonb_set(data,'{tickets,0,products}',(data#>'{tickets,0,products}')||jsonb_build_array(jsonb_build_object('id',extra_product,'title','Earlier option','price',0))) WHERE id=child;
  r:=public.get_customer_order_overview(view_token,oid);
  SELECT o->'items' INTO stable_items FROM jsonb_array_elements(r->'orders') o WHERE (o->>'id')::bigint=child;
  PERFORM assert_eq((stable_items#>>'{0,id}')::bigint,extra_product,'form ordering overrides snapshot order');
  UPDATE eshop.orders SET data=jsonb_set(data,'{tickets,0,products}',(SELECT jsonb_agg(item ORDER BY position DESC) FROM jsonb_array_elements(data#>'{tickets,0,products}') WITH ORDINALITY a(item,position))) WHERE id=child;
  r:=public.get_customer_order_overview(view_token,oid);
  PERFORM assert_eq((SELECT o->'items' FROM jsonb_array_elements(r->'orders') o WHERE (o->>'id')::bigint=child),stable_items,'shuffling stored products does not reorder the customer list');
 END;
 SELECT payment_info INTO pid FROM eshop.orders WHERE id=child;
 -- Customer projection exposes only matched movement facts and recorded changes.
 UPDATE eshop.bank_accounts SET account_number='CZ6508000000192000145399',account_number_human_readable='19-2000145399/0800' WHERE id=(SELECT bank_account FROM eshop.payment_info WHERE id=pid);
 INSERT INTO eshop.transactions(bank_account_id,payment_info,amount,currency,date,transaction_type,counter_account_name,comment,created_at)
 VALUES((SELECT bank_account FROM eshop.payment_info WHERE id=pid),pid,250,'CZK','2026-10-14','manual','PRIVATE PAYER','PRIVATE NOTE','2026-10-14 19:30:31+00'),
       ((SELECT bank_account FROM eshop.payment_info WHERE id=pid),pid,-50,'CZK','2026-10-15','return','PRIVATE PAYER','PRIVATE NOTE','2026-10-15 09:15:20+00'),
       ((SELECT bank_account FROM eshop.payment_info WHERE id=pid),NULL,999,'CZK','2026-10-15','manual','UNRELATED','UNRELATED','2026-10-15 09:16:00+00');
 WITH cash AS (INSERT INTO eshop.bank_accounts(title,type,supported_currencies) VALUES('Cash','CASH',ARRAY['CZK']) RETURNING id)
 INSERT INTO eshop.transactions(bank_account_id,payment_info,amount,currency,date,transaction_type,created_at)
 SELECT id,pid,25,'CZK','2026-10-15','manual','2026-10-15 10:00:00+00' FROM cash;
 INSERT INTO eshop.orders_history("order",state,price,currency_code,data,created_at)
 VALUES(child,'ordered',100,'CZK','{"tickets":[{"id":1,"products":[{"id":1,"title":"Before","price":100}]}]}',now()+interval '1 second'),
       (child,'ordered',200,'CZK','{"tickets":[{"id":1,"products":[{"id":1,"title":"After","price":200}]}],"note_hidden":"PRIVATE NOTE"}',now()+interval '2 seconds'),
       (child,'ordered',0,'CZK','{"tickets":[{"id":1,"products":[]}]}',now()+interval '3 seconds'),
       (child,'ordered',200,'CZK','{"tickets":[{"id":1,"products":[{"id":1,"title":"Restored","price":200}]}]}',now()+interval '4 seconds');
 r:=public.get_customer_order_overview(view_token,oid);
 PERFORM assert_true(EXISTS(SELECT 1 FROM jsonb_array_elements(r->'timeline') e WHERE e->>'kind'='payment_received' AND (e->>'at')::timestamptz='2026-10-14 19:30:31+00' AND e->>'timeKind'='recorded'),'timeline retains exact recording timestamp');
 PERFORM assert_eq((SELECT jsonb_array_length(o#>'{payment,transactions}') FROM jsonb_array_elements(r->'orders') o WHERE (o->>'id')::bigint=child),3,'only matched transactions');
 PERFORM assert_true(EXISTS(SELECT 1 FROM jsonb_array_elements(r->'orders') o CROSS JOIN LATERAL jsonb_array_elements(o#>'{payment,transactions}') t WHERE (t->>'recordedAt')::timestamptz='2026-10-14 19:30:31+00'),'transaction list retains exact recording timestamp');
 PERFORM assert_true(EXISTS(SELECT 1 FROM jsonb_array_elements(r->'timeline') e WHERE e->>'paymentMethod'='bank' AND e->>'recipientAccount'='19-2000145399/0800' AND (e->>'amount')::numeric=250),'actual bank recipient shown');
 PERFORM assert_true(EXISTS(SELECT 1 FROM jsonb_array_elements(r->'timeline') e WHERE e->>'paymentMethod'='cash' AND e->>'recipientAccount' IS NULL AND (e->>'amount')::numeric=25),'cash is not attributed to order bank account');
 PERFORM assert_eq((SELECT count(*) FROM jsonb_array_elements(r->'timeline') e WHERE e->>'kind'='payment_received'),2::bigint,'each incoming movement appears separately');
 PERFORM assert_true(NOT r::text LIKE '%PRIVATE%' AND NOT r::text LIKE '%UNRELATED%','transaction and history private fields excluded');
 PERFORM assert_true(EXISTS(SELECT 1 FROM jsonb_array_elements(r->'timeline') e WHERE e->>'kind'='order_changed' AND (e->>'previousTotal')::numeric=100 AND (e->>'total')::numeric=200 AND e->>'itemsChanged'='true'),'recorded edits retain before and after');
 PERFORM assert_true(EXISTS(SELECT 1 FROM jsonb_array_elements(r->'timeline') e
  WHERE e->>'kind'='order_changed' AND e->>'itemsChanged'='true' AND e->'itemsBefore'->0->>'title'='After'
   AND e->'itemsAfter'='[]'::jsonb),'removing the last item produces an empty after array');
 PERFORM assert_true(EXISTS(SELECT 1 FROM jsonb_array_elements(r->'timeline') e
  WHERE e->>'kind'='order_changed' AND e->>'itemsChanged'='true' AND e->'itemsBefore'='[]'::jsonb
   AND e->'itemsAfter'->0->>'title'='Restored'),'adding the first item produces an empty before array');
 BEGIN PERFORM public.get_order_overview_admin_context(child); RAISE EXCEPTION 'anonymous admin access';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 PERFORM set_config('request.jwt.claim.sub',x->>'actor',true);
 PERFORM assert_eq(public.get_order_overview_admin_context(child)->>'orderId',child::text,'authorized grid access');
 DELETE FROM public.occasion_users WHERE occasion=(y->>'occasion')::bigint AND "user"=(x->>'actor')::uuid;
 BEGIN PERFORM public.get_order_overview_admin_context(other); RAISE EXCEPTION 'cross tenant admin access';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 PERFORM set_config('request.jwt.claim.sub','',true);
 UPDATE eshop.bank_accounts SET account_number='CZ6508000000192000145399' WHERE id=(SELECT bank_account FROM eshop.payment_info WHERE id=pid);
 UPDATE eshop.payment_info SET amount=1000,deposit_amount=300,paid=300,deposit_deadline=now()-interval '1 day',deadline=now()+interval '1 day' WHERE id=pid;
 UPDATE eshop.orders SET state='paid',price=1000 WHERE id=child;
 r:=public.customer_order_payment_internal(child);
 PERFORM assert_eq(r->>'status','deposit_paid'::text,'paid order is only deposit paid');
 PERFORM assert_eq((r->>'dueNow')::numeric,700::numeric,'remaining deposit balance');
 PERFORM assert_eq((r#>>'{qrPayment,amount}')::numeric,700::numeric,'QR uses remaining amount');
 FOR status IN SELECT unnest(ARRAY['unpaid','partially_paid','deposit_paid','fully_paid','fully_paid']) LOOP
  UPDATE eshop.payment_info SET paid=CASE status WHEN 'unpaid' THEN 0 WHEN 'partially_paid' THEN 100 WHEN 'deposit_paid' THEN 300 ELSE 1000 END WHERE id=pid;
  UPDATE eshop.orders SET state='ordered' WHERE id=child;
  PERFORM assert_eq(public.customer_order_payment_internal(child)->>'status',status,'payment matrix');
 END LOOP;
 PERFORM assert_true(public.customer_order_payment_internal(child)->'qrPayment'='null'::jsonb,'fully paid has no QR');
 UPDATE eshop.payment_info SET paid=0 WHERE id=pid;
 r:=public.customer_order_payment_internal(child);
 PERFORM assert_eq(r->>'overdue','true'::text,'unpaid deposit overdue');
 PERFORM assert_eq((r->>'dueNow')::numeric,300::numeric,'deposit due first');
 UPDATE eshop.payment_info SET currency_code='EUR',creditor_reference=public.generate_creditor_reference(variable_symbol) WHERE id=pid;
 UPDATE eshop.orders SET currency_code='EUR' WHERE id=child;
 -- This currency variant must include the original ledger's currency identity.
 UPDATE eshop.transactions SET currency='EUR' WHERE payment_info=pid;
 UPDATE eshop.bank_accounts SET supported_currencies=ARRAY['CZK','EUR'] WHERE id=(SELECT bank_account FROM eshop.payment_info WHERE id=pid);
 r:=public.customer_order_payment_internal(child);
 PERFORM assert_eq(r->>'referenceKind','RF'::text,'EUR uses RF');
 PERFORM assert_eq(r->>'reference',(SELECT creditor_reference FROM eshop.payment_info WHERE id=pid),'existing reference fact');
 PERFORM assert_eq(r#>>'{qrPayment,creditor_reference}',r->>'reference','QR uses canonical EUR reference');
 PERFORM assert_true(length(r#>>'{qrPayment,creditor_name}')>0,'QR has canonical creditor name fallback');
 UPDATE eshop.payment_info SET currency_code='CZK' WHERE id=pid;
 PERFORM assert_eq(public.customer_order_payment_internal(child)->>'status','unknown'::text,'currency mismatch is unknown');
 UPDATE eshop.orders SET currency_code='CZK' WHERE id=child;
 UPDATE eshop.transactions SET currency='CZK' WHERE payment_info=pid;
 UPDATE eshop.payment_info SET paid=1200,returned=100 WHERE id=pid;
 r:=public.customer_order_payment_internal(child);
 PERFORM assert_eq((r->>'received')::numeric,1200::numeric,'gross receipt stays separate from returns');
 PERFORM assert_eq((r->>'net')::numeric,1100::numeric,'confirmed refund reduces net');
 PERFORM assert_eq((r->>'overpaid')::numeric,100::numeric,'overpayment is net of confirmed returns');
 PERFORM assert_eq((r->>'returned')::numeric,100::numeric,'returned independent');
 PERFORM assert_eq((r->>'totalOutstanding')::numeric,0::numeric,'refund is not another demand');
 UPDATE eshop.payment_info SET paid_externally=100 WHERE id=pid;
 PERFORM assert_eq(public.customer_order_payment_internal(child)->>'status','unknown'::text,'manual ambiguous payment');
 UPDATE eshop.payment_info SET paid_externally=NULL,paid=0 WHERE id=pid;
 UPDATE eshop.orders SET state='paid' WHERE id=child;
 PERFORM assert_eq(public.customer_order_payment_internal(child)->>'status','unknown'::text,'manual paid without bank fact');
 UPDATE eshop.orders SET state='storno' WHERE id=child;
 PERFORM assert_eq(public.customer_order_payment_internal(child)->>'instructionsAvailable','false'::text,'no payment request on cancellation');
 UPDATE eshop.orders SET state='preparing_payment' WHERE id=child;
 PERFORM assert_eq(public.customer_order_payment_internal(child)->>'status','preparing'::text,'preparing safe');
 UPDATE eshop.orders SET state='paid',price=0 WHERE id=child;
 PERFORM assert_eq(public.customer_order_payment_internal(child)->>'status','free'::text,'free not bank-paid');
 UPDATE eshop.orders SET state='ordered',price=100 WHERE id=child;
 -- Multiple products must still yield one admission.
 INSERT INTO eshop.order_product_ticket("order",ticket,product) VALUES(child,ids[2],(x->>'product')::bigint);
 FOR raw IN SELECT unnest(ARRAY['ordered','paid','sent','used','paid','storno']) LOOP
  UPDATE eshop.tickets SET state=raw WHERE id=ids[2];
  r:=public.get_customer_order_overview(view_token,oid);
  PERFORM assert_eq(r#>>'{orders,1,tickets,0,rawState}',raw,'ticket refresh including unused reversal');
  PERFORM assert_eq(jsonb_array_length(r#>'{orders,1,tickets}'),1,'one distinct ticket');
 END LOOP;
 UPDATE forms SET is_open=false WHERE id=(x->>'form')::bigint;
 PERFORM assert_eq(public.get_customer_order_overview(view_token,oid)->>'code','200'::text,'closed form retains read');
 UPDATE eshop.waitlist_capabilities SET revoked_at=now() WHERE token_hash=delivery->>'tokenHash';
 PERFORM assert_eq(public.get_customer_order_overview(view_token,oid)->>'code','403'::text,'revoked view cannot read terminal');
 UPDATE eshop.waitlist_capabilities SET revoked_at=NULL,expires_at=now()-interval '1 second' WHERE token_hash=delivery->>'tokenHash';
 PERFORM assert_eq(public.get_customer_order_overview(view_token,oid)->>'code','403'::text,'expired view denied');
 PERFORM assert_true(NOT has_table_privilege('anon','eshop.order_overview_sources','SELECT'),'no public source read');
 PERFORM assert_true(NOT has_function_privilege('authenticated','public.resolve_customer_order_access_v1(text,bigint,uuid,uuid,jsonb,uuid,boolean)','EXECUTE'),'no client issuance bypass');
 RAISE NOTICE 'PASS overview scope, partial/full, payment matrix, ticket refresh, expiry and revocation';
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(NULL); o eshop.orders; first_source jsonb; replay jsonb; payment_before eshop.payment_info; token text:=encode(extensions.gen_random_bytes(32),'hex');
 issued_ticket bigint; issued_symbol text;
 delivery jsonb:=jsonb_build_object('tokenHash',encode(extensions.digest(token,'sha256'),'hex'),'contentHash',repeat('f',64),'sealed',jsonb_build_object('ciphertext','synthetic'));
BEGIN
 PERFORM public.create_ticket_order_internal_v1(pg_temp.checkout(x));
 SELECT * INTO STRICT o FROM eshop.orders WHERE form=(x->>'form')::bigint;
 first_source:=public.get_order_email_overview_source_v1(o.id,current_setting('festapp.test_overview_email'),gen_random_uuid());
 PERFORM assert_true(first_source->'source'='null'::jsonb,'first ordinary confirmation needs a source');
 first_source:=public.get_order_email_overview_source_v1(o.id,current_setting('festapp.test_overview_email'),gen_random_uuid(),delivery);
 replay:=public.get_order_email_overview_source_v1(o.id,current_setting('festapp.test_overview_email'),gen_random_uuid(),delivery);
 PERFORM assert_eq(replay->'source',first_source->'source','ordinary email retry preserves exact source');
 PERFORM assert_eq(public.get_customer_order_overview(token,o.id)->>'code','200'::text,'ordinary order has public overview');
 -- Use the same paid ticket and genuinely issued capability for both payment variants.
 SELECT t.id,t.ticket_symbol INTO STRICT issued_ticket,issued_symbol
 FROM public.get_order_tickets_internal(o.id) t;
 UPDATE public.occasions SET features='[{"code":"ticket","is_enabled":true}]' WHERE id=o.occasion;
 UPDATE eshop.orders SET state='paid' WHERE id=o.id;
 UPDATE eshop.tickets SET state='paid' WHERE id=issued_ticket;
 SELECT * INTO STRICT payment_before FROM eshop.payment_info WHERE id=o.payment_info;
 UPDATE eshop.payment_info SET data=coalesce(data,'{}')||'{"payment_policy":{"mode":"none"}}',deadline=NULL,deposit_deadline=NULL WHERE id=o.payment_info;
 PERFORM set_config('request.jwt.claim.role','anon',true);
 SET LOCAL ROLE anon;
 PERFORM assert_eq(public.get_customer_order_overview(token,o.id)->>'errorCode','PAYMENT_CLIENT_UPDATE_REQUIRED','legacy overview refuses bank none');
 replay:=public.get_customer_order_overview(jsonb_build_object('token',token,'order_id',o.id,'client_capabilities','["no_payment_deadline","cash_reservations"]'::jsonb));
 RESET ROLE;
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM assert_eq(replay->>'code','200','capable anonymous reader accepts bank none');
 SET LOCAL ROLE service_role;
 PERFORM assert_eq(public.get_customer_ticket_document_data_v1(token,o.id,issued_ticket)#>>'{ticket,ticket_symbol}',
  issued_symbol,'paid bank none order returns the correct ticket for PDF rendering');
 RESET ROLE;
 UPDATE eshop.payment_info SET payment_method='cash',bank_account=NULL,variable_symbol=NULL,creditor_reference=NULL,
  data='{"payment_policy":{"mode":"none","cashInstructions":"U vstupu"}}' WHERE id=o.payment_info;
 PERFORM set_config('request.jwt.claim.role','anon',true);
 SET LOCAL ROLE anon;
 PERFORM assert_eq(public.get_customer_order_overview(token,o.id)->>'errorCode','PAYMENT_CLIENT_UPDATE_REQUIRED','legacy overview refuses cash');
 replay:=public.get_customer_order_overview(jsonb_build_object('token',token,'order_id',o.id,'client_capabilities','["no_payment_deadline","cash_reservations"]'::jsonb));
 RESET ROLE;
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM assert_eq(replay->>'code','200','capable anonymous reader accepts cash');
 SET LOCAL ROLE service_role;
 PERFORM assert_eq(public.get_customer_ticket_document_data_v1(token,o.id,issued_ticket)#>>'{ticket,ticket_symbol}',
  issued_symbol,'paid cash order returns the correct ticket for PDF rendering');
 PERFORM assert_true(public.get_customer_ticket_document_data_v1(token,o.id+1,issued_ticket) IS NULL,
  'customer document service denies the ticket for an unrelated order');
 RESET ROLE;
 PERFORM assert_true(NOT has_function_privilege('anon','public.get_customer_order_overview_internal(text,bigint)','EXECUTE'),'anonymous reader cannot bypass capability fence');
 UPDATE eshop.payment_info SET payment_method=payment_before.payment_method,bank_account=payment_before.bank_account,
  variable_symbol=payment_before.variable_symbol,creditor_reference=payment_before.creditor_reference,
  data=payment_before.data,deadline=payment_before.deadline,deposit_deadline=payment_before.deposit_deadline WHERE id=o.payment_info;

 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM jsonb_array_elements(public.get_all_email_templates(jsonb_build_object('occasion',x->'occasion'))) t WHERE t->>'code'='ORDER_OVERVIEW'),'no standalone template card');
 PERFORM assert_true(NOT public.email_intent_valid(jsonb_populate_record(NULL::public.email_messages,jsonb_build_object('message_kind','custom','code','ORDER_OVERVIEW','occasion',x->'occasion'))),'retired email rejected even without an order');
 PERFORM assert_true(to_regprocedure('public.enqueue_order_overview_reissue_v1(bigint,uuid,uuid,jsonb,text)') IS NULL,'standalone email producer removed');
 BEGIN
  PERFORM public.get_order_email_overview_source_v1(o.id,'other@example.invalid',gen_random_uuid());
  RAISE EXCEPTION 'recipient bypass';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM='recipient bypass' THEN RAISE; END IF; END;
 UPDATE eshop.waitlist_capabilities SET revoked_at=now() WHERE token_hash=delivery->>'tokenHash';
 PERFORM assert_true(public.get_order_email_overview_source_v1(o.id,current_setting('festapp.test_overview_email'),gen_random_uuid(),delivery) IS NULL,'revoked token never replaced automatically');
 PERFORM assert_true(NOT has_function_privilege('authenticated','public.get_order_email_overview_source_v1(bigint,text,uuid,jsonb)','EXECUTE'),'issuance remains service only');
 RAISE NOTICE 'PASS stable ordinary and waitlist email links; no standalone delivery';
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(NULL); y jsonb:=pg_temp.fixture(NULL); visible bigint; hidden bigint; foreign_id bigint; result jsonb;
BEGIN
 INSERT INTO form_fields(form,type,title,is_ticket_field,is_hidden) VALUES((x->>'form')::bigint,'text','Meal preference',true,false) RETURNING id INTO visible;
 INSERT INTO form_fields(form,type,title,is_ticket_field,is_hidden) VALUES((x->>'form')::bigint,'text','Internal',true,true) RETURNING id INTO hidden;
 INSERT INTO form_fields(form,type,title,is_ticket_field,is_hidden) VALUES((y->>'form')::bigint,'text','Foreign',true,false) RETURNING id INTO foreign_id;
 result:=public.customer_order_answers_internal((x->>'form')::bigint,jsonb_build_object('note_hidden','PRIVATE', 'fields',jsonb_build_array(
  jsonb_build_object(visible::text,'Vegetarian'),jsonb_build_object(hidden::text,'PRIVATE'),jsonb_build_object(foreign_id::text,'FOREIGN'))),true);
 PERFORM assert_eq(jsonb_array_length(result),1,'visible same-form fields only');
 PERFORM assert_eq(result#>>'{0,value}','Vegetarian'::text,'customer answer projected');
 PERFORM assert_true(NOT result::text LIKE '%PRIVATE%' AND NOT result::text LIKE '%FOREIGN%','private fields excluded');
 PERFORM assert_eq(public.customer_order_answers_internal((x->>'form')::bigint,jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(visible::text,'Vegetarian'))),false),'[]'::jsonb,'ticket answer excluded from order scope');
 PERFORM assert_eq(public.customer_order_answers_internal((x->>'form')::bigint,jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(visible::text,jsonb_build_object('private','secret')))),true),'[]'::jsonb,'object payload excluded');
 PERFORM assert_true(NOT has_function_privilege('anon','public.customer_order_answers_internal(bigint,jsonb,boolean)','EXECUTE'),'answer helper is private');
END $$;

DO $$
DECLARE x jsonb:=pg_temp.fixture(NULL); field bigint; result jsonb;
 document jsonb:='{"id_document_number":"AB123456","id_document_expiry_date":"2031-06-30","private":"SECRET"}';
BEGIN
 INSERT INTO form_fields(form,type,title,is_ticket_field,is_hidden)
 VALUES((x->>'form')::bigint,'id_document','Passport',false,false) RETURNING id INTO field;
 result:=public.customer_order_answers_internal((x->>'form')::bigint,
  jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(field::text,document))),false);
 PERFORM assert_eq(jsonb_array_length(result),1,'identity document is included');
 PERFORM assert_eq(result#>'{0,value}',document-'private','only document number and expiry are exposed');
 PERFORM assert_eq(public.customer_order_answers_internal((x->>'form')::bigint,
  jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(field::text,document))),true),'[]'::jsonb,'document scope is respected');
 PERFORM assert_eq(public.customer_order_answers_internal((x->>'form')::bigint,
  jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(field::text,jsonb_build_object('id_document_number','AB123456')))),false)#>>'{0,value,id_document_number}',
  'AB123456'::text,'document without optional expiry is included');
 PERFORM assert_eq(public.customer_order_answers_internal((x->>'form')::bigint,
  jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(field::text,'LEGACY123'))),false)#>>'{0,value}',
  'LEGACY123'::text,'legacy number-only document is included');
 PERFORM assert_eq(public.customer_order_answers_internal((x->>'form')::bigint,
  jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(field::text,jsonb_build_object('id_document_number',jsonb_build_object('private','SECRET'))))),false),
  '[]'::jsonb,'nested document number is excluded');
 UPDATE form_fields SET is_hidden=true WHERE id=field;
 PERFORM assert_eq(public.customer_order_answers_internal((x->>'form')::bigint,
  jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(field::text,document))),false),'[]'::jsonb,'hidden document is excluded');
END $$;

ROLLBACK;
