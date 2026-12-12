DO $$
DECLARE org bigint; un bigint; oc bigint; fm bigint; form_key uuid; bank bigint;
 parent bigint; pt bigint; product bigint; dinner_type bigint; dinner bigint; oid bigint;
 payload jsonb; result jsonb; replay jsonb; before_orders bigint;
 command uuid:=gen_random_uuid(); client uuid:=gen_random_uuid();
 invalid_payload jsonb; contribution_id bigint; charged jsonb; invalid_value jsonb;
BEGIN
 INSERT INTO public.organizations(title) VALUES('Application-only checkout') RETURNING id INTO org;
 INSERT INTO eshop.organization_payment_method_policies(organization_id,method,enabled) VALUES(org,'bank',true);
 INSERT INTO public.units(title,organization) VALUES('Application-only checkout',org) RETURNING id INTO un;
 INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time)
 VALUES('Application without admission ticket',org,un,gen_random_uuid()::text,now(),now()+interval '2 days') RETURNING id INTO oc;
 INSERT INTO eshop.bank_accounts(title,account_number,type,supported_currencies)
 VALUES('Fixture bank','123/0100','FIO',ARRAY['CZK']) RETURNING id INTO bank;
 INSERT INTO eshop.unit_bank_accounts(unit,bank_account,priority) VALUES(un,bank,1);
 INSERT INTO public.forms(occasion,is_open,bank_account) VALUES(oc,true,bank) RETURNING id,key INTO fm,form_key;
 UPDATE public.forms SET data='{"payments":{"bankEnabled":true}}' WHERE id=fm;
 INSERT INTO public.form_fields(form,type,is_hidden,is_required,data)
 VALUES(fm,'ticket',true,true,'{"max_tickets":1}') RETURNING id INTO parent;
 INSERT INTO eshop.product_types(occasion,title,type) VALUES(oc,'Participation fee',NULL) RETURNING id INTO pt;
 INSERT INTO eshop.products(occasion,product_type,title,price,currency_code,is_hidden)
 VALUES(oc,pt,'Participation',2650,'CZK',false) RETURNING id INTO product;
 INSERT INTO public.form_fields(form,type,product_type,is_ticket_field,is_required,is_hidden)
 VALUES(fm,'product_type',pt,true,true,false);
 INSERT INTO eshop.product_types(occasion,title,type) VALUES(oc,'Dinner',NULL) RETURNING id INTO dinner_type;
 INSERT INTO eshop.products(occasion,product_type,title,price,currency_code,is_hidden)
 VALUES(oc,dinner_type,'Dinner',150,'CZK',false) RETURNING id INTO dinner;
 INSERT INTO public.form_fields(form,type,product_type,is_ticket_field,is_required,is_hidden)
 VALUES(fm,'product_type',dinner_type,true,false,false);
 payload:=jsonb_build_object('form',form_key,'email','application-checkout@example.invalid','payment_method','bank',
   'ticket',jsonb_build_array(jsonb_build_object('fields',jsonb_build_array(jsonb_build_object('product_type',product)))));
 PERFORM set_config('request.jwt.claim.sub','',true);
 PERFORM set_config('request.jwt.claim.role','anon',true);
 EXECUTE 'SET LOCAL ROLE anon';
 result:=public.create_ticket_order_client_sync_v1(payload,command,client);
 EXECUTE 'RESET ROLE';
 PERFORM assert_eq(result#>>'{data,code}','200','Application-only paid checkout must accept ordinary fee products: '||result::text);
 oid:=(result#>>'{data,order,id}')::bigint;
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=oid),2650::numeric,'Canonical stored base price');
 PERFORM assert_eq((SELECT state FROM eshop.orders WHERE id=oid),'ordered','Unpaid transfer order remains ordered');
 PERFORM assert_eq((SELECT pi.amount FROM eshop.payment_info pi JOIN eshop.orders o ON o.payment_info=pi.id WHERE o.id=oid),2650::numeric,'Bank payment amount matches');
 PERFORM assert_true(EXISTS(SELECT 1 FROM public.email_messages WHERE order_id=oid AND message_kind='order_confirmation'),'Confirmation intent created');
 EXECUTE 'SET LOCAL ROLE anon';
 replay:=public.create_ticket_order_client_sync_v1(payload,command,client);
 EXECUTE 'RESET ROLE';
 PERFORM assert_eq(replay#>>'{data,order,id}',result#>>'{data,order,id}','Same command does not duplicate order');
 payload:=jsonb_set(payload,'{ticket,0,fields}',jsonb_build_array(jsonb_build_object('product_type',product),jsonb_build_object('product_type',dinner)));
 EXECUTE 'SET LOCAL ROLE anon';
 result:=public.create_ticket_order_client_sync_v1(payload,gen_random_uuid(),client);
 EXECUTE 'RESET ROLE';
 PERFORM assert_eq(result#>>'{data,code}','200','Optional dinner checkout succeeds');
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=(result#>>'{data,order,id}')::bigint),2800::numeric,'Base plus dinner stored at 2800');
 SELECT count(*) INTO before_orders FROM eshop.orders;
 INSERT INTO public.form_fields(form,type,title,is_hidden,is_required,is_ticket_field)
 VALUES(fm,'contribution','Support our event',false,true,false) RETURNING id INTO contribution_id;
 FOREACH invalid_value IN ARRAY ARRAY['null'::jsonb,'-1','1.001','1000000.01','"10"','{}','[]','true'] LOOP
  invalid_payload:=payload||jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(contribution_id,invalid_value)));
  result:=public.create_ticket_order_client_sync_v1(invalid_payload,gen_random_uuid(),client);
  PERFORM assert_eq(result#>>'{data,errorCode}','INVALID_CONTRIBUTION','Reject invalid amount: '||invalid_value::text||result::text);
 END LOOP;
 invalid_payload:=payload||jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(contribution_id,12.34)),
   'currency_code','EUR');
 result:=public.create_ticket_order_client_sync_v1(invalid_payload,gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,errorCode}','CONTRIBUTION_WHOLE_CZK','Product currency overrides a forged currency');
 PERFORM assert_eq(result#>>'{data,fieldId}',contribution_id::text,'Error identifies the contribution field');
 charged:=payload||jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(contribution_id,12)),
   'contribution',jsonb_build_object('amount',999));
 result:=public.create_ticket_order_client_sync_v1(charged||jsonb_build_object('fields',(charged->'fields')||(charged->'fields')),gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,errorCode}','INVALID_CONTRIBUTION','Duplicate contributions rejected');
 FOREACH invalid_payload IN ARRAY ARRAY[payload,payload||jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(contribution_id,0)))] LOOP
  result:=public.create_ticket_order_client_sync_v1(invalid_payload,gen_random_uuid(),client);
  PERFORM assert_eq(result#>>'{data,errorCode}','CONTRIBUTION_REQUIRED','Required contribution cannot be skipped');
 END LOOP;
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders),before_orders,'Invalid contributions leave no partial order');
 command:=gen_random_uuid();
 EXECUTE 'SET LOCAL ROLE anon';
 result:=public.create_ticket_order_client_sync_v1(charged,command,client);
 replay:=public.create_ticket_order_client_sync_v1(charged,command,client);
 EXECUTE 'RESET ROLE';
 PERFORM assert_eq(result#>>'{data,code}','200','Contribution checkout succeeds: '||result::text);
 oid:=(result#>>'{data,order,id}')::bigint;
 PERFORM assert_eq(replay#>>'{data,order,id}',oid::text,'Contribution replay is idempotent');
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=oid),2812::numeric,'Contribution charged exactly once');
 PERFORM assert_eq((SELECT pi.amount FROM eshop.payment_info pi JOIN eshop.orders o ON o.payment_info=pi.id WHERE o.id=oid),2812::numeric,'Payment includes contribution');
 PERFORM assert_eq((SELECT data->'contribution' FROM eshop.orders WHERE id=oid),
   jsonb_build_object('title','Support our event','fieldId',contribution_id,'amount',12,'currency','CZK'),'Server owns snapshot');
 UPDATE eshop.products SET data='{"deposit":{"amount":100}}' WHERE id=product;
 result:=public.create_ticket_order_client_sync_v1(charged,gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,code}','200','Contribution with deposit: '||result::text);
 PERFORM assert_true(EXISTS(SELECT FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info
   WHERE o.id=(result#>>'{data,order,id}')::bigint AND pi.deposit_amount=100 AND pi.amount=2812),
   'Product deposit is unchanged and the contribution is paid with the balance');
 UPDATE eshop.products SET data='{}' WHERE id=product;
 UPDATE public.form_fields SET is_required=false WHERE form=fm AND product_type=pt;
 result:=public.create_ticket_order_client_sync_v1(jsonb_set(jsonb_set(charged,ARRAY['fields','0',contribution_id::text],'0.01'),'{ticket,0,fields}','[]'),gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,errorCode}','CONTRIBUTION_WHOLE_CZK','Productless registrations apply the CZK fallback');
 result:=public.create_ticket_order_client_sync_v1(jsonb_set(charged,'{ticket,0,fields}','[]'),gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,code}','200','Contribution-only registration: '||result::text);
 oid:=(result#>>'{data,order,id}')::bigint;
 PERFORM assert_true(EXISTS(SELECT FROM eshop.orders o JOIN eshop.order_product_ticket x ON x."order"=o.id
   WHERE o.id=oid AND o.price=12 AND o.currency_code='CZK' AND x.ticket IS NOT NULL AND x.product IS NULL),
   'Productless applications keep their identity and use the checkout currency fallback');
 UPDATE public.form_fields SET is_required=true WHERE form=fm AND product_type=pt;
 PERFORM public.validate_contribution_settings_internal(
  '{"presentation":"slider","basis":"percent","allowCustom":false,"presets":[5,10,15],"max":25,"step":5,"showSliderPoints":true,"impact":{"10":"Help with the hall"}}');
 FOREACH invalid_value IN ARRAY ARRAY[
  '{"presentation":"slider","basis":"percent","allowCustom":false,"presets":[5,11,15],"max":25,"step":5,"showSliderPoints":true}'::jsonb,
  '{"presentation":"presets","basis":"fixed","allowCustom":false,"presets":[10,20,30],"max":30,"step":10,"impact":{"11":"Missing level"}}'::jsonb,
  '{"presentation":"presets","basis":"fixed","allowCustom":false,"presets":[10,20,30],"max":30,"step":10,"impact":{"10":{"value":"Not plain text"}}}'::jsonb
 ] LOOP
  BEGIN
   PERFORM public.validate_contribution_settings_internal(invalid_value);
   RAISE EXCEPTION 'Invalid contribution configuration was accepted';
  EXCEPTION WHEN raise_exception THEN
   IF position('INVALID_CONTRIBUTION_SETTINGS' in SQLERRM)=0 THEN RAISE; END IF;
  END;
 END LOOP;
 UPDATE public.form_fields SET data='{"contribution":{"presentation":"presets","basis":"percent","allowCustom":false,"presets":[5,10,15],"max":25,"step":1}}' WHERE id=contribution_id;
 PERFORM assert_true(public.form_requires_contribution_client_internal(fm,'["contribution_v1"]'),'Configured contribution requires the new read capability');
 PERFORM assert_true(NOT public.form_requires_contribution_client_internal(fm,'["contribution_v1","contribution_settings_v1"]'),'Configured contribution can load for the new client');
 result:=public.create_ticket_order_client_sync_v1(charged,gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,errorCode}','CONTRIBUTION_NOT_OFFERED','Arbitrary amount is refused without custom input');
 result:=public.create_ticket_order_client_sync_v1(jsonb_set(charged,ARRAY['fields','0',contribution_id::text],'140'),gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,code}','200','Five percent of 2800 CZK is accepted: '||result::text);
 UPDATE public.form_fields SET data='{"contribution":{"presentation":"slider","basis":"fixed","allowCustom":false,"presets":[10,20,30],"max":100,"step":10}}' WHERE id=contribution_id;
 result:=public.create_ticket_order_client_sync_v1(charged,gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,errorCode}','CONTRIBUTION_NOT_OFFERED','Fixed slider refuses an off-step amount');
 result:=public.create_ticket_order_client_sync_v1(jsonb_set(charged,ARRAY['fields','0',contribution_id::text],'20'),gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,code}','200','Fixed slider accepts an offered step: '||result::text);
 UPDATE public.form_fields SET data=jsonb_set(data,'{contribution,allowCustom}','true') WHERE id=contribution_id;
 result:=public.create_ticket_order_client_sync_v1(charged,gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,code}','200','Custom amount is accepted when configured: '||result::text);
 UPDATE public.form_fields SET data=NULL WHERE id=contribution_id;
 UPDATE public.form_fields SET is_required=false WHERE id=contribution_id;
 PERFORM assert_true(public.form_contribution_internal(fm,NULL) IS NULL,'Optional contribution may be omitted');
 PERFORM assert_true(public.form_contribution_internal(fm,jsonb_build_array(jsonb_build_object(contribution_id,0))) IS NULL,'Zero skips optional contribution');
 UPDATE public.form_fields SET is_hidden=true WHERE id=contribution_id;
 PERFORM assert_true(public.form_contribution_internal(fm,charged->'fields') IS NULL,'Hidden contribution is never charged');
 SELECT count(*) INTO before_orders FROM eshop.orders;
 UPDATE public.occasions SET end_time=clock_timestamp()-interval '1 minute' WHERE id=oc;
 EXECUTE 'SET LOCAL ROLE anon';
 result:=public.create_ticket_order_client_sync_v1(payload,gen_random_uuid(),client);
 EXECUTE 'RESET ROLE';
 PERFORM assert_eq(result#>>'{data,code}','1020','Anonymous checkout rejects an inherited cutoff even when the manual switch is open');
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders),before_orders,'Elapsed inherited cutoff leaves no partial order');
 UPDATE public.occasions SET end_time=now()+interval '2 days' WHERE id=oc;
 SELECT count(*) INTO before_orders FROM eshop.orders;
 FOREACH invalid_payload IN ARRAY ARRAY[
   jsonb_set(payload,'{ticket,0,fields}','[]'),
   jsonb_set(payload,'{ticket,0,fields}',jsonb_build_array(jsonb_build_object('product_type',dinner)))
 ] LOOP
  EXECUTE 'SET LOCAL ROLE anon';
  result:=public.create_ticket_order_client_sync_v1(invalid_payload,gen_random_uuid(),client);
  EXECUTE 'RESET ROLE';
  PERFORM assert_eq(result#>>'{data,errorCode}','REQUIRED_FIELD_MISSING','Required fee cannot be bypassed with empty or dinner-only selection');
  PERFORM assert_eq((SELECT count(*) FROM eshop.orders),before_orders,'Missing required fee leaves no partial order');
 END LOOP;
 UPDATE public.form_fields SET is_hidden=false WHERE id=parent;
 SELECT count(*) INTO before_orders FROM eshop.orders;
 EXECUTE 'SET LOCAL ROLE anon';
 result:=public.create_ticket_order_client_sync_v1(payload,gen_random_uuid(),client);
 EXECUTE 'RESET ROLE';
 PERFORM assert_eq(result#>>'{data,code}','1015','Ticket-enabled checkout still requires an admission product');
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders),before_orders,'Rejected ticket-enabled checkout leaves no partial order');
 DELETE FROM public.form_fields WHERE id=parent;
 EXECUTE 'SET LOCAL ROLE anon';
 result:=public.create_ticket_order_client_sync_v1(payload,gen_random_uuid(),client);
 EXECUTE 'RESET ROLE';
 PERFORM assert_eq(result#>>'{data,code}','1015','Missing container does not silently disable admission validation');
END $$;
