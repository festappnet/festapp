-- test-setup: database/tests/helpers/form_measurement_fixture.sql
-- Independent buyers keep the real shared recipient budget scoped per scenario.
CREATE OR REPLACE FUNCTION pg_temp.checkout(x jsonb,tickets bigint[] DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('form',x->'key','email','discount-'||(x->>'form')||'@example.invalid','ticket',
 CASE WHEN tickets IS NULL THEN jsonb_build_array(jsonb_build_object('fields',jsonb_build_array(jsonb_build_object('product_type',x->'product'))))
 ELSE (SELECT jsonb_agg(jsonb_build_object('ticketId',id,'fields',jsonb_build_array(jsonb_build_object('product_type',x->'product')))) FROM unnest(tickets) id) END);
$$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(NULL); oc bigint:=(x->>'occasion')::bigint; c jsonb; q jsonb; payload jsonb;
 result jsonb; replay jsonb; cmd uuid:=gen_random_uuid(); client uuid:=gen_random_uuid(); oid bigint; failed boolean; token text:=encode(extensions.gen_random_bytes(32),'hex');
BEGIN
 UPDATE public.forms SET is_open=true WHERE id=(x->>'form')::bigint;
 payload:=pg_temp.checkout(x);
 PERFORM assert_eq(public.quote_order_discount(payload||'{"discount":{"code":"TEST10"}}')->>'errorCode','DISCOUNT_INVALID','missing feature fails closed');
 UPDATE public.occasions SET features='[{"code":"discount_codes","is_enabled":true}]' WHERE id=oc;
 failed:=false;BEGIN PERFORM public.save_discount_code(oc,'{"code":"ŠLEVA","kind":"percent","value":1000}');EXCEPTION WHEN OTHERS THEN failed:=true;END;
 PERFORM assert_true(failed,'ASCII code alphabet is enforced by SQL');
 c:=public.save_discount_code(oc,jsonb_build_object('code','test10','kind','percent','value',1000,'isActive',true,'usageLimit',1));
 payload:=payload||'{"discount":{"code":" test10 "}}';
 q:=public.quote_order_discount(payload);
 PERFORM assert_eq(q->>'code','200','quote accepted');
 PERFORM assert_eq((q#>>'{quote,net}')::numeric,90::numeric,'10 percent quote');
 PERFORM assert_true(NOT (q->'quote' ?| ARRAY['codeId','uses','usage_limit','definition']),'quote keeps definitions private');
 payload:=jsonb_set(payload,'{discount,fingerprint}',q#>'{quote,fingerprint}');
 result:=public.create_ticket_order_client_sync_v1(payload,cmd,client);
 PERFORM assert_eq(result#>>'{data,code}','200','discounted checkout succeeds: '||result::text);
 oid:=(result#>>'{data,order,id}')::bigint;
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=oid),90::numeric,'order net');
 PERFORM assert_eq((SELECT amount FROM eshop.payment_info WHERE id=(SELECT payment_info FROM eshop.orders WHERE id=oid)),90::numeric,'payment net');
 PERFORM assert_eq((SELECT sum(net_price) FROM eshop.order_product_ticket WHERE "order"=oid),90::numeric,'line net');
 PERFORM public.issue_order_overview_internal(oid,jsonb_build_object('tokenHash',encode(extensions.digest(token,'sha256'),'hex'),'contentHash',repeat('f',64),'sealed',jsonb_build_object('ciphertext','sealed-test-double')),gen_random_uuid());
 q:=public.get_customer_order_overview(jsonb_build_object('token',token,'order_id',oid,'client_capabilities','["cash_reservations","no_payment_deadline"]'::jsonb));
 PERFORM assert_eq(q->>'code','200','email link overview capability: '||q::text);
 PERFORM assert_eq((q#>>'{orders,0,discount,net}')::numeric,90::numeric,'customer overview shows granted net');
 PERFORM assert_eq((q#>>'{orders,0,items,0,price}')::numeric,90::numeric,'customer line uses sold net');
 UPDATE public.user_info SET organization=(x->>'organization')::bigint WHERE id=(x->>'actor')::uuid;
 PERFORM pg_temp.adopt_public_link_fixtures();
 q:=public.get_report_ws(x->>'link');
 PERFORM assert_eq(q->>'code','200','authorized report: '||q::text);
 PERFORM assert_eq((q#>>'{report,money_by_currency,0,current_order_value}')::numeric,90::numeric,'report uses order net');
 PERFORM assert_eq((q#>>'{report,discounts_by_currency,0,discount_amount}')::numeric,10::numeric,'report retains grant breakdown');

 PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts WHERE code_id=(c->>'id')::bigint),1::bigint,'one use');
 replay:=public.create_ticket_order_client_sync_v1(payload,cmd,client);
 PERFORM assert_eq(replay#>>'{data,order,id}',result#>>'{data,order,id}','same receipt on retry');
 PERFORM assert_eq(public.quote_order_discount(payload)->>'errorCode','DISCOUNT_INVALID','exhausted code generic error');
 failed:=false; BEGIN PERFORM public.update_ticket_products_client_sync_v1((SELECT ticket FROM eshop.order_product_ticket WHERE "order"=oid LIMIT 1),jsonb_build_array(jsonb_build_object('id',x->'product','price',80)),gen_random_uuid()); EXCEPTION WHEN OTHERS THEN failed:=SQLERRM='DISCOUNTED_ORDER_PRICE_IMMUTABLE'; END;
 PERFORM assert_true(failed,'product repricing rejected');
 UPDATE public.occasions SET features='[]' WHERE id=oc;
 replay:=public.create_ticket_order_client_sync_v1(payload,cmd,client);
 PERFORM assert_eq(replay#>>'{data,order,id}',result#>>'{data,order,id}','receipt survives feature off');
 PERFORM assert_eq(public.quote_order_discount(payload)->>'errorCode','DISCOUNT_INVALID','off denies new quote');
 q:=public.get_customer_order_overview(jsonb_build_object('token',token,'order_id',oid,'client_capabilities','["cash_reservations","no_payment_deadline"]'::jsonb));
 PERFORM assert_eq((q#>>'{orders,0,discount,net}')::numeric,90::numeric,'existing email overview still shows net after feature off');
 PERFORM assert_eq((SELECT net_amount FROM eshop.order_discounts WHERE order_id=oid),90::numeric,'snapshot survives off');
 UPDATE eshop.discount_codes SET value=2500 WHERE id=(c->>'id')::bigint;
 q:=public.get_order_agreement_data_v1(oid);
 PERFORM assert_true(q#>'{data,agreement_discount}' IS NOT DISTINCT FROM
  '{"amount":10,"currency":"CZK","basis_points":1000}'::jsonb,'agreement preserves the original granted rate and amount');
 PERFORM assert_true(NOT has_table_privilege('anon','eshop.discount_codes','SELECT'),'no public listing');
 PERFORM assert_true(NOT has_table_privilege('authenticated','eshop.order_discounts','INSERT'),'no direct write');
 PERFORM assert_true(NOT has_function_privilege('service_role','public.apply_order_discount_internal(bigint,jsonb,jsonb)','EXECUTE'),'private commit');
END $$;
DO $$
DECLARE q jsonb; lines jsonb:='[{"base":0.01,"deposit":0,"eligible":true},{"base":0.01,"deposit":0,"eligible":true},{"base":0.01,"deposit":0,"eligible":true}]';
BEGIN
 q:=public.calculate_order_discount_internal(lines,'percent',5000,2);
 PERFORM assert_eq((q->>'discount')::numeric,0.02::numeric,'round once');
 PERFORM assert_eq((q#>>'{lines,0,discount}')::numeric,0.01::numeric,'first stable remainder');
 PERFORM assert_eq((q#>>'{lines,2,discount}')::numeric,0::numeric,'last stable remainder');
 q:=public.calculate_order_discount_internal(lines,'fixed',100,2);
 PERFORM assert_eq((q->>'net')::numeric,0::numeric,'fixed capped at eligible');
 q:=public.calculate_order_discount_internal('[{"base":100,"deposit":90,"eligible":true}]','percent',1000,2);
 PERFORM assert_eq((q->>'deposit')::numeric,90::numeric,'net equal to deposit remains payable');
 q:=public.calculate_order_discount_internal(
  '[{"base":100,"deposit":90,"eligible":true},{"base":50,"deposit":10,"eligible":false}]','fixed',60,2);
 PERFORM assert_eq((q->>'deposit')::numeric,50::numeric,'cap each discounted item without increasing anyone else’s deposit');
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(NULL); oc bigint:=(x->>'occasion')::bigint; code jsonb; payload jsonb; q jsonb; r jsonb; oid bigint; n bigint; failed boolean;
BEGIN
 UPDATE public.forms SET is_open=true WHERE id=(x->>'form')::bigint;
 UPDATE public.occasions SET features='[{"code":"discount_codes","is_enabled":true}]' WHERE id=oc;
 code:=public.save_discount_code(oc,'{"code":"MATRIX","kind":"percent","value":1000,"isActive":true}');
 payload:=pg_temp.checkout(x)||'{"discount":{"code":"MATRIX"}}';
 q:=public.quote_order_discount(payload);payload:=jsonb_set(payload,'{discount,fingerprint}',q#>'{quote,fingerprint}');
 UPDATE eshop.products SET price=200 WHERE id=(x->>'product')::bigint;
 r:=public.create_ticket_order_client_sync_v1(payload,gen_random_uuid(),gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,errorCode}','DISCOUNT_QUOTE_CHANGED','price wave requires new confirmation');
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts WHERE code_id=(code->>'id')::bigint),0::bigint,'stale quote consumes nothing');
 UPDATE eshop.products SET price=100,data='{"deposit":{"amount":90}}' WHERE id=(x->>'product')::bigint;
 PERFORM assert_eq((public.quote_order_discount(payload)#>>'{quote,deposit}')::numeric,90::numeric,'organizer can quote full-price deposit');
 PERFORM set_config('request.jwt.claim.sub','',true);
 SET LOCAL ROLE anon;
 q:=public.quote_order_discount(payload);
 RESET ROLE;
 PERFORM assert_eq((q#>>'{quote,deposit}')::numeric,90::numeric,'visitor gets the same adjusted deposit');
 PERFORM set_config('request.jwt.claim.sub',x->>'actor',true);
 UPDATE eshop.products SET data='{}' WHERE id=(x->>'product')::bigint;
 UPDATE eshop.discount_codes SET valid_from=clock_timestamp()+interval '1 hour' WHERE id=(code->>'id')::bigint;
 PERFORM assert_eq(public.quote_order_discount(payload)->>'reason','DISCOUNT_OUTSIDE_VALIDITY','before start rejected');
 UPDATE eshop.discount_codes SET valid_from=NULL,valid_until=clock_timestamp() WHERE id=(code->>'id')::bigint;
 PERFORM assert_eq(public.quote_order_discount(payload)->>'reason','DISCOUNT_OUTSIDE_VALIDITY','end instant excluded');
 UPDATE eshop.discount_codes SET valid_until=NULL,is_active=false WHERE id=(code->>'id')::bigint;
 PERFORM assert_eq(public.quote_order_discount(payload)->>'reason','DISCOUNT_INACTIVE','inactive rejected');
 UPDATE eshop.discount_codes SET is_active=true,form_ids=ARRAY[-1::bigint] WHERE id=(code->>'id')::bigint;
 PERFORM assert_eq(public.quote_order_discount(payload)->>'reason','DISCOUNT_FORM_SCOPE','form scope enforced');
 UPDATE eshop.discount_codes SET form_ids='{}',product_ids=ARRAY[-1::bigint] WHERE id=(code->>'id')::bigint;
 PERFORM assert_eq(public.quote_order_discount(payload)->>'reason','DISCOUNT_PRODUCT_SCOPE','product scope enforced');
 UPDATE eshop.discount_codes SET product_ids='{}',kind='fixed',value=50,currency_code='EUR' WHERE id=(code->>'id')::bigint;
 PERFORM assert_eq(public.quote_order_discount(payload)->>'reason','DISCOUNT_CURRENCY_MISMATCH','fixed currency enforced');
 UPDATE eshop.discount_codes SET kind='percent',value=10000,currency_code=NULL WHERE id=(code->>'id')::bigint;
 q:=public.quote_order_discount(payload);payload:=jsonb_set(payload,'{discount,fingerprint}',q#>'{quote,fingerprint}');
 r:=public.create_ticket_order_client_sync_v1(payload,gen_random_uuid(),gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,code}','200','100 percent checkout');oid:=(r#>>'{data,order,id}')::bigint;
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=oid),0::numeric,'zero net');
 PERFORM assert_eq((SELECT state FROM eshop.orders WHERE id=oid),'paid','existing free order transition');
 PERFORM assert_true((SELECT p.variable_symbol IS NULL AND p.bank_account IS NULL AND p.amount=0 FROM eshop.orders o JOIN eshop.payment_info p ON p.id=o.payment_info WHERE o.id=oid),'no bank reference on free purchase');
 UPDATE public.occasions SET features='[]' WHERE id=oc;
 PERFORM public.cancel_order_domain_internal_v1(oid,false);
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts WHERE order_id=oid),1::bigint,'cancellation retains use');
 PERFORM assert_eq((SELECT (snapshot#>>'{tickets,0,products,0,base_price}')::numeric FROM eshop.order_discounts WHERE order_id=oid),100::numeric,'sale snapshot survives detached products');
 DELETE FROM eshop.products WHERE id=(x->>'product')::bigint;
 PERFORM assert_eq((SELECT base_amount FROM eshop.order_discounts WHERE order_id=oid),100::numeric,'catalog deletion cannot change original price');
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(NULL); code jsonb; payload jsonb; q jsonb; r jsonb; oid bigint; failed boolean; orig uuid:=gen_random_uuid();
BEGIN
 UPDATE public.forms SET is_open=true,data='{"payments":{"bankEnabled":false,"cashEnabled":true,"cashInstructions":"Pay at entrance","providerConnections":{}},"payment_deadline":{"mode":"none"}}',bank_account=NULL WHERE id=(x->>'form')::bigint;
 UPDATE public.occasions SET features='[{"code":"discount_codes","is_enabled":true}]' WHERE id=(x->>'occasion')::bigint;
 code:=public.save_discount_code((x->>'occasion')::bigint,'{"code":"CASH10","kind":"fixed","value":10,"currency":"CZK","isActive":true}');
 payload:=pg_temp.checkout(x)||'{"payment_method":"cash","client_capabilities":["cash_reservations","no_payment_deadline"],"discount":{"code":"CASH10"}}';
 q:=public.quote_order_discount(payload);payload:=jsonb_set(payload,'{discount,fingerprint}',q#>'{quote,fingerprint}');
 r:=public.create_ticket_order_client_sync_v1(payload,orig,gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,code}','200','cash discounted purchase: '||r::text);oid:=(r#>>'{data,order,id}')::bigint;
 PERFORM assert_eq(r#>>'{data,order,payment_info,payment_method}','cash','same cash engine');
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=oid),90::numeric,'cash net 90');
 q:=public.get_order_agreement_data_v1(oid);
 PERFORM assert_true(q#>'{data,agreement_discount}' IS NOT DISTINCT FROM
  '{"amount":10,"currency":"CZK"}'::jsonb,'agreement shows only an amount for a fixed discount');
 failed:=false;BEGIN
  PERFORM public.create_ticket_order_client_sync_v1(jsonb_set(payload,'{discount,code}','"OTHER"'),orig,gen_random_uuid());
 EXCEPTION WHEN OTHERS THEN failed:=true;END;
 PERFORM assert_true(failed,'same command different code conflicts');
 failed:=false;BEGIN PERFORM public.save_discount_code((x->>'occasion')::bigint,'{"code":"CHANGED","kind":"fixed","value":10,"currency":"CZK","isActive":true}',(code->>'id')::bigint,1);
 EXCEPTION WHEN OTHERS THEN failed:=SQLERRM='DISCOUNT_IDENTITY_IMMUTABLE';END;
 PERFORM assert_true(failed,'used identity cannot be renamed');
 failed:=false;BEGIN PERFORM public.save_discount_code((x->>'occasion')::bigint,'{"code":"CASH10","kind":"fixed","value":10,"currency":"CZK","isActive":false}',(code->>'id')::bigint,0);
 EXCEPTION WHEN OTHERS THEN failed:=SQLERRM='DISCOUNT_REVISION_CONFLICT';END;
 PERFORM assert_true(failed,'stale editor cannot reactivate a code');
 code:=public.save_discount_code((x->>'occasion')::bigint,'{"code":"CASH10","kind":"fixed","value":10,"currency":"CZK","isActive":false}',(code->>'id')::bigint,1);
 failed:=false;BEGIN PERFORM public.save_discount_code((x->>'occasion')::bigint,'{"code":"CASH10","kind":"fixed","value":10,"currency":"CZK","isActive":true}',(code->>'id')::bigint,1);
 EXCEPTION WHEN OTHERS THEN failed:=SQLERRM='DISCOUNT_REVISION_CONFLICT';END;
 PERFORM assert_true(failed AND NOT (SELECT is_active FROM eshop.discount_codes WHERE id=(code->>'id')::bigint),'paused revision cannot be revived by stale editor');
 INSERT INTO public.unit_users(unit,"user",is_manager,is_editor) VALUES((x->>'unit')::bigint,(x->>'actor')::uuid,true,true);
 PERFORM public.insert_manual_transaction_internal_v1(90,'CZK',(x->>'unit')::bigint,NULL,now(),'cash',(SELECT payment_info FROM eshop.orders WHERE id=oid));
 UPDATE public.occasions SET features='[]' WHERE id=(x->>'occasion')::bigint;
 r:=public.command_payment_operation(jsonb_build_object('operation','prepare_refund','orderId',oid,'method','cash','amount','90','receivedAt',now(),'note','Refund'),gen_random_uuid());
 PERFORM assert_eq((SELECT amount FROM eshop.payment_info WHERE id=(SELECT payment_info FROM eshop.orders WHERE id=oid)),90::numeric,'refund keeps charged net amount');
 PERFORM assert_eq((SELECT returned FROM eshop.payment_info WHERE id=(SELECT payment_info FROM eshop.orders WHERE id=oid)),90::numeric,'cash refund works after feature off');
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts WHERE order_id=oid),1::bigint,'refund does not restore coupon use');
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(NULL); c jsonb; p jsonb; q jsonb; r jsonb; oid bigint; cmd uuid:=gen_random_uuid(); claim jsonb; vs bigint;
BEGIN
 UPDATE public.forms SET is_open=true WHERE id=(x->>'form')::bigint;
 UPDATE public.occasions SET features='[{"code":"discount_codes","is_enabled":true}]' WHERE id=(x->>'occasion')::bigint;
 INSERT INTO eshop.external_services(unit,type,data) VALUES((x->>'unit')::bigint,'FAKTUROID','{}');
 c:=public.save_discount_code((x->>'occasion')::bigint,'{"code":"INVOICE10","kind":"percent","value":1000,"isActive":true}');
 p:=pg_temp.checkout(x)||'{"discount":{"code":"INVOICE10"}}';q:=public.quote_order_discount(p);p:=jsonb_set(p,'{discount,fingerprint}',q#>'{quote,fingerprint}');
 r:=public.create_ticket_order_client_sync_v1(p,cmd,gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,code}','200','invoice discount order');oid:=(r#>>'{data,order,id}')::bigint;
 PERFORM assert_eq((SELECT state FROM eshop.orders WHERE id=oid),'preparing_payment','existing invoice gate');
 claim:=public.claim_replacement_invoice_preparation(oid,cmd);
 PERFORM assert_eq(claim->>'status','claimed','discount receipt uses existing lease');
 PERFORM assert_eq(claim->'allowCreate','true'::jsonb,'initial dispatch allowed once');
 PERFORM public.mark_replacement_invoice_dispatch(oid,cmd,(claim->>'token')::uuid);
 PERFORM public.release_replacement_invoice_preparation(oid,cmd,(claim->>'token')::uuid,false);
 UPDATE public.occasions SET features='[]' WHERE id=(x->>'occasion')::bigint;
 claim:=public.claim_replacement_invoice_preparation(oid,cmd);
 PERFORM assert_eq(claim->'allowCreate','false'::jsonb,'unknown outcome requires lookup after off');
 SELECT p.variable_symbol INTO vs FROM eshop.payment_info p JOIN eshop.orders o ON o.payment_info=p.id WHERE o.id=oid;
 PERFORM public.complete_replacement_invoice_preparation(oid,cmd,(claim->>'token')::uuid,vs);
 PERFORM assert_eq((SELECT amount FROM eshop.payment_info WHERE id=(SELECT payment_info FROM eshop.orders WHERE id=oid)),90::numeric,'invoice completion retains net');
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts WHERE order_id=oid),1::bigint,'invoice retry does not use code twice');
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(NULL); c jsonb; p jsonb; q jsonb; r jsonb; preview jsonb; oid bigint;
BEGIN
 UPDATE public.user_info SET organization=(x->>'organization')::bigint WHERE id=(x->>'actor')::uuid;
 UPDATE public.forms SET is_open=true WHERE id=(x->>'form')::bigint;
 UPDATE public.occasions SET features='[{"code":"discount_codes","is_enabled":true}]' WHERE id=(x->>'occasion')::bigint;
 c:=public.save_discount_code((x->>'occasion')::bigint,'{"code":"ADMIN10","kind":"percent","value":1000,"usageLimit":1,"isActive":true}');
 p:=pg_temp.checkout(x)||'{"discount":{"code":"ADMIN10"}}';q:=public.quote_order_discount(p);p:=jsonb_set(p,'{discount,fingerprint}',q#>'{quote,fingerprint}');
 preview:=public.preview_admin_form_order((x->>'occasion')::bigint,(x->>'organization')::bigint,(x->>'unit')::bigint,(x->>'form')::bigint,p);
 PERFORM assert_eq(preview#>>'{quote,newOrder,amount}','90.00','admin preview uses net');
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts WHERE code_id=(c->>'id')::bigint),0::bigint,'admin preview is rolled back');
 r:=public.create_admin_form_order((x->>'occasion')::bigint,(x->>'organization')::bigint,(x->>'unit')::bigint,(x->>'form')::bigint,p,preview->>'confirmationHash',(x->>'actor')::uuid,gen_random_uuid(),gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,code}','200','admin commit: '||r::text);
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts WHERE code_id=(c->>'id')::bigint),1::bigint,'admin commit consumes once');
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(1); c jsonb; p jsonb; q jsonb; r jsonb; registration jsonb; offer jsonb; source bigint; regular bigint; oid bigint; gift bigint; ids bigint[]; acceptance_command uuid:=gen_random_uuid(); acceptance_client uuid:=gen_random_uuid(); offer_token text:=encode(extensions.gen_random_bytes(32),'hex');
BEGIN
 UPDATE public.forms SET is_open=true WHERE id=(x->>'form')::bigint;
 UPDATE public.occasions SET features='[{"code":"discount_codes","is_enabled":true}]' WHERE id=(x->>'occasion')::bigint;
 c:=public.save_discount_code((x->>'occasion')::bigint,'{"code":"WAIT10","kind":"percent","value":1000,"isActive":true}');
 INSERT INTO public.form_fields(form,type,title,is_required,is_hidden,is_ticket_field)
 VALUES((x->>'form')::bigint,'contribution','Event support',true,false,false) RETURNING id INTO gift;
 PERFORM pg_temp.adopt_public_link_fixtures();
 r:=public.get_form_by_link(x->>'link')::jsonb;
 PERFORM assert_eq(r->>'errorCode','CONTRIBUTION_CLIENT_UPDATE_REQUIRED','A required contribution needs an updated client: '||r::text);
 PERFORM assert_true(r#>>'{data,header_off}' LIKE '%Festapp%','Legacy client sees an update instruction');
 r:=public.get_form_by_link(jsonb_build_object('form_link',x->'link','client_capabilities','["contribution_v1"]'::jsonb));
 PERFORM assert_eq(r->>'code','200','Updated clients can load the form: '||r::text);
 r:=public.create_ticket_order_client_sync_v1(pg_temp.checkout(x)||jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(gift,3))),gen_random_uuid(),gen_random_uuid());regular:=(r#>>'{data,order,id}')::bigint;
 r:=public.get_form_by_link(x->>'link')::jsonb;
 PERFORM assert_eq(r#>>'{data,registrationMode}','waitlist','Old clients can join the waitlist: '||r::text);
 registration:=pg_temp.register(x,2);source:=(registration->>'order')::bigint;
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts WHERE code_id=(c->>'id')::bigint),0::bigint,'waitlist registration consumes nothing');
 PERFORM public.cancel_order_domain_internal_v1(regular,false);
 offer:=pg_temp.offer(x,source,1,offer_token);ids:=ARRAY[(pg_temp.ticket_ids(source))[1]];
 r:=public.get_waitlist_offer_form(offer_token,(offer->>'id')::uuid,source,NULL);
 PERFORM assert_eq(r->>'errorCode','CONTRIBUTION_CLIENT_UPDATE_REQUIRED','Active offers require a contribution-capable client');
 UPDATE public.form_fields SET data='{"contribution":{"presentation":"slider","basis":"percent","allowCustom":false,"presets":[5,10,15],"max":25,"step":5.0}}' WHERE id=gift;
 r:=public.get_waitlist_offer_form(offer_token,(offer->>'id')::uuid,source,'["contribution_v1"]'::jsonb);
 PERFORM assert_eq(r->>'errorCode','CONTRIBUTION_CLIENT_UPDATE_REQUIRED','Configured offers require the settings-capable client');
 r:=public.get_waitlist_offer_form(offer_token,(offer->>'id')::uuid,source,'["contribution_v1","contribution_settings_v1"]'::jsonb);
 PERFORM assert_eq(r->>'code','200','Updated clients can load the offer: '||r::text);
 p:=pg_temp.checkout(x,ids)||jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(gift,5)))||'{"discount":{"code":"WAIT10"}}';q:=public.quote_order_discount(p);p:=jsonb_set(p,'{discount,fingerprint}',q#>'{quote,fingerprint}');
 r:=public.execute_waitlist_command_client_sync_v1('accept',jsonb_build_object('offerId',offer->'id','ticketIds',to_jsonb(ids),
   'token',offer_token,'orderDetails',jsonb_set(p,ARRAY['fields','0',gift::text],'5.01')),gen_random_uuid(),acceptance_client,NULL);
 PERFORM assert_eq(r#>>'{data,errorCode}','CONTRIBUTION_WHOLE_CZK','Reject fractional CZK before consuming the offer');
 r:=public.execute_waitlist_command_client_sync_v1('accept',jsonb_build_object('offerId',offer->'id','ticketIds',to_jsonb(ids),
   'token',offer_token,'orderDetails',jsonb_set(p,ARRAY['fields','0',gift::text],'7')),gen_random_uuid(),acceptance_client,NULL);
 PERFORM assert_eq(r#>>'{data,errorCode}','CONTRIBUTION_NOT_OFFERED','Invalid slider level cannot consume an offer');
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts WHERE code_id=(c->>'id')::bigint),0::bigint,'Rejected contribution does not consume discount');
 r:=public.execute_waitlist_command_client_sync_v1('accept',jsonb_build_object('offerId',offer->'id','ticketIds',to_jsonb(ids),'token',offer_token,'orderDetails',p),acceptance_command,acceptance_client,NULL);
 PERFORM assert_eq(r#>>'{data,code}','200','partial waitlist accept: '||r::text);oid:=(r#>>'{data,order,id}')::bigint;
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=oid),95::numeric,'Offer adds the contribution once after the product discount');
 PERFORM assert_eq((SELECT net_amount FROM eshop.order_discounts WHERE order_id=oid),90::numeric,'Contribution excluded from discount');
 UPDATE public.form_fields SET is_required=false,data=NULL WHERE id=gift;
 PERFORM assert_true(NOT public.form_requires_contribution_client_internal((x->>'form')::bigint,NULL),'Optional contributions support older clients');
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts WHERE code_id=(c->>'id')::bigint),1::bigint,'partial acceptance uses once');
 UPDATE public.occasions SET features='[]' WHERE id=(x->>'occasion')::bigint;
 r:=public.execute_waitlist_command_client_sync_v1('accept',jsonb_build_object('offerId',offer->'id','ticketIds',to_jsonb(ids),'token',offer_token,'orderDetails',p),acceptance_command,acceptance_client,NULL);
 PERFORM assert_eq((r#>>'{data,order,id}')::bigint,oid,'guest retry after offer consumption and feature off returns the same order');
 PERFORM public.cancel_order_domain_internal_v1(oid,false);
 offer:=pg_temp.offer(x,source,1);ids:=pg_temp.ticket_ids(source);
 r:=pg_temp.accept(x,offer,ids);
 PERFORM assert_eq(r#>>'{data,code}','200','second partial acceptance succeeds without a code');
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=(r#>>'{data,order,id}')::bigint),100::numeric,'coupon is not inherited');
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts WHERE code_id=(c->>'id')::bigint),1::bigint,'cancellation and no-code acceptance retain usage');
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(NULL); c jsonb; p jsonb; q jsonb; r jsonb; oid bigint; conn uuid; source jsonb;
 attempt eshop.stripe_checkout_attempts; claim jsonb; facts jsonb; event jsonb; prior_role text:=current_setting('request.jwt.claim.role',true);
BEGIN
 UPDATE public.forms SET is_open=true WHERE id=(x->>'form')::bigint;
 UPDATE public.occasions SET features='[{"code":"discount_codes","is_enabled":true}]' WHERE id=(x->>'occasion')::bigint;
 INSERT INTO eshop.organization_payment_method_policies(organization_id,method,enabled) VALUES((x->>'organization')::bigint,'stripe',true);
 UPDATE public.organizations SET data=coalesce(data,'{}')||'{"DEFAULT_URL":"https://tickets.example"}' WHERE id=(x->>'organization')::bigint;
 INSERT INTO eshop.stripe_connections(organization_id,unit_id,account_id,livemode,state,paused,model_verified,charges_enabled,card_payments_active)
 VALUES((x->>'organization')::bigint,(x->>'unit')::bigint,'acct_discountFixture',false,'connected',false,true,true,true) RETURNING id INTO conn;
 INSERT INTO eshop.stripe_runtime_policy(organization_id,livemode,new_payments_enabled,online_admission_verified,reservation_policy_verified,dispute_policy_accepted,supported_surfaces)
 VALUES((x->>'organization')::bigint,false,true,true,true,true,ARRAY['web']);
 INSERT INTO analytics.organization_policy(organization,enabled,revision,operator,reason,card_return_origins)
 VALUES((x->>'organization')::bigint,true,1,'fixture','discount conversion',ARRAY['https://tickets.example']);
 UPDATE public.forms SET data=jsonb_build_object('analytics',jsonb_build_object('enabled',true),'payments',jsonb_build_object('bankEnabled',false,'providerConnections',jsonb_build_object('stripe',conn))) WHERE id=(x->>'form')::bigint;
 c:=public.save_discount_code((x->>'occasion')::bigint,'{"code":"CARD10","kind":"percent","value":1000,"isActive":true}');
 source:=jsonb_build_object('tokenHash',encode(extensions.digest(repeat('1',64),'sha256'),'hex'),'returnHash',encode(extensions.digest(repeat('2',64),'sha256'),'hex'),'contentHash',repeat('c',64),'sealed',jsonb_build_object('v','1','iv','fixture','ciphertext','fixture'));
 p:=pg_temp.checkout(x)||jsonb_build_object('payment_method','stripe','payment_type','full','expected_payment_amount_minor',9000,'expected_payment_currency','CZK','stripe_connection_id',conn,'payment_surface','web','stripePaymentSource',source,'discount',jsonb_build_object('code','CARD10'));
 q:=public.quote_order_discount(p);p:=jsonb_set(p,'{discount,fingerprint}',q#>'{quote,fingerprint}');
 PERFORM set_config('request.jwt.claim.sub','',true);
 r:=public.create_ticket_order_client_sync_v1(p,gen_random_uuid(),gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,code}','200','online discounted order: '||r::text);oid:=(r#>>'{data,order,id}')::bigint;
 PERFORM assert_eq((SELECT amount_minor FROM eshop.stripe_checkout_attempts WHERE order_id=oid),9000::bigint,'installed online connector receives net');
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=oid),90::numeric,'online order receives same net');
 PERFORM assert_true(r#>'{data,analytics}' IS NULL OR r#>'{data,analytics}'='null'::jsonb,'a hosted card order waits for provider confirmation');
 UPDATE eshop.orders SET state='paid' WHERE id=oid;
 PERFORM assert_true(public.form_purchase_datalayer_internal(oid) IS NULL,'an admission state without the full-payment fact releases no card purchase');
 INSERT INTO analytics.conversion_facts("order",kind,event_id,payload) VALUES(oid,'order_fully_paid',gen_random_uuid(),'{"value":90,"currency":"CZK"}');
 PERFORM assert_true(public.form_purchase_datalayer_internal(oid) IS NULL,'a stored fact without settled funds releases no card purchase');
 DELETE FROM analytics.conversion_facts WHERE "order"=oid AND kind='order_fully_paid';
 UPDATE eshop.orders SET state='ordered' WHERE id=oid;
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 SELECT * INTO STRICT attempt FROM eshop.stripe_checkout_attempts WHERE order_id=oid;
 claim:=public.claim_stripe_checkout_internal(repeat('1',64),false);
 PERFORM assert_eq(claim->>'disposition','dispatch','discounted order can start Stripe checkout');
 PERFORM public.commit_stripe_checkout_session_internal(attempt.id,(claim->>'lease')::uuid,'cs_test_discountCard',
  'https://checkout.stripe.com/c/pay/cs_test_discountCard',extract(epoch FROM attempt.reservation_expires_at)::bigint);
 claim:=public.claim_stripe_sync_internal('acct_discountFixture',false,attempt.id,'cs_test_discountCard',NULL);
 facts:=jsonb_build_object('observedAt',clock_timestamp(),'sessionId','cs_test_discountCard','paymentIntentId','pi_discountCard','sessionStatus','complete',
  'movements',jsonb_build_array(jsonb_build_object('providerId','pi_discountCard','kind','payment','amountMinor',9000,'currency','CZK',
   'occurredAt',extract(epoch FROM attempt.created_at)::bigint)), 'disputes','[]'::jsonb);
 event:=jsonb_build_object('id','evt_discountCardPaid','bodyHash',repeat('a',64),'accountId','acct_discountFixture','livemode',false,
  'type','checkout.session.completed','created',extract(epoch FROM now())::bigint);
 r:=public.ingest_stripe_payment_internal(attempt.id,(claim->>'lease')::uuid,event,facts);
 PERFORM assert_eq(r#>>'{data,committed}','true','provider settlement commits the discounted payment');
 PERFORM set_config('request.jwt.claim.role',coalesce(prior_role,''),true);
 PERFORM assert_eq(public.form_purchase_datalayer_internal(oid)->>'event','purchase','the confirmed card order releases the discounted purchase');
 PERFORM assert_eq((public.form_purchase_datalayer_internal(oid)#>>'{ecommerce,value}')::numeric,90::numeric,'purchase uses the charged discounted value');
 PERFORM assert_eq(public.form_purchase_datalayer_internal(oid)->>'event_id',public.form_purchase_datalayer_internal(oid)#>>'{ecommerce,transaction_id}','discounted purchase shares its UUID');
 PERFORM assert_eq(public.form_purchase_datalayer_internal(oid)->>'payment_status','paid','the confirmed card purchase is marked paid');
 PERFORM assert_eq(public.form_purchase_datalayer_internal(oid)#>>'{ecommerce,coupon}',
  (SELECT public.order_discount_analytics_coupon_internal(code_id) FROM eshop.order_discounts WHERE order_id=oid),
  'the card-return purchase keeps the analytics coupon reference');
 PERFORM assert_eq((public.form_purchase_datalayer_internal(oid)#>>'{ecommerce,items,0,discount}')::numeric,10::numeric,'the card-return purchase keeps the item discount');
END $$;

-- Browser purchase snapshots carry the applied code and the sold per-unit allocation.
DO $$
DECLARE x jsonb:=pg_temp.fixture(NULL); oc bigint:=(x->>'occasion')::bigint; parking bigint; support_id bigint; scenario record; p jsonb; r jsonb;
 measured jsonb:='{}'; orders jsonb:='{}'; quote_coupons jsonb:='{}'; quoted jsonb; a jsonb; unit_items jsonb; oid bigint; bad record;
BEGIN
 UPDATE public.forms SET is_open=true,data=data||'{"analytics":{"enabled":true}}' WHERE id=(x->>'form')::bigint;
 UPDATE public.occasions SET features='[{"code":"discount_codes","is_enabled":true}]' WHERE id=oc;
 INSERT INTO analytics.organization_policy(organization,enabled,revision,operator,reason)
 VALUES((x->>'organization')::bigint,true,1,'fixture','discount measurement');
 INSERT INTO eshop.products(title,product_type,price,currency_code,occasion) VALUES('Parking',(x->>'type')::bigint,20,'CZK',oc) RETURNING id INTO parking;
 PERFORM public.save_discount_code(oc,jsonb_build_object('code','SPLIT-2001','kind','fixed','value',20.01,'currency','CZK','isActive',true,'productIds',jsonb_build_array(x->'product')));
 PERFORM public.save_discount_code(oc,'{"code":"TEN-PCT","kind":"percent","value":1000,"isActive":true}');
 PERFORM public.save_discount_code(oc,'{"code":"FREE-ALL","kind":"percent","value":10000,"isActive":true}');
 PERFORM public.save_discount_code(oc,jsonb_build_object('code','QUARTER-ADM','kind','percent','value',2500,'isActive',true,'productIds',jsonb_build_array(x->'product')));
 PERFORM public.save_discount_code(oc,jsonb_build_object('code','FREE-ADM','kind','percent','value',10000,'isActive',true,'productIds',jsonb_build_array(x->'product')));
 PERFORM set_config('request.jwt.claim.sub','',true);
 INSERT INTO public.form_fields(form,type,title,is_hidden,is_required,is_ticket_field)
 VALUES((x->>'form')::bigint,'contribution','Support our event',false,false,false) RETURNING id INTO support_id;
 FOR scenario IN SELECT * FROM (VALUES
  ('support','FREE-ALL',ARRAY[(x->>'product')::bigint,(x->>'product')::bigint]),
  ('split','SPLIT-2001',ARRAY[(x->>'product')::bigint,(x->>'product')::bigint,parking]),
  ('percent','ten-pct',ARRAY[(x->>'product')::bigint,(x->>'product')::bigint]),
  ('partial','QUARTER-ADM',ARRAY[parking,(x->>'product')::bigint]),
  ('free-item','FREE-ADM',ARRAY[(x->>'product')::bigint,parking]),
  ('plain',NULL,ARRAY[(x->>'product')::bigint,parking]),
  ('free','FREE-ALL',ARRAY[(x->>'product')::bigint])) s(label,code,products) LOOP
  p:=jsonb_build_object('form',x->'key','email','discount-measure-'||scenario.label||'@example.invalid','ticket',
   (SELECT jsonb_agg(jsonb_build_object('fields',jsonb_build_array(jsonb_build_object('product_type',id))) ORDER BY n) FROM unnest(scenario.products) WITH ORDINALITY u(id,n)));
  IF scenario.label='support' THEN
   p:=p||jsonb_build_object('fields',jsonb_build_array(jsonb_build_object(support_id,7)));
  END IF;
  IF scenario.code IS NOT NULL THEN
   p:=p||jsonb_build_object('discount',jsonb_build_object('code',scenario.code));
   quoted:=public.quote_order_discount(p)->'quote';
   quote_coupons:=quote_coupons||jsonb_build_object(scenario.label,quoted->'analyticsCoupon');
   p:=jsonb_set(p,'{discount,fingerprint}',quoted->'fingerprint');
  END IF;
  r:=public.create_ticket_order_client_sync_v1(p,gen_random_uuid(),gen_random_uuid());
  PERFORM assert_eq(r#>>'{data,code}','200',scenario.label||' checkout: '||r::text);
  measured:=measured||jsonb_build_object(scenario.label,r#>'{data,analytics}');
  orders:=orders||jsonb_build_object(scenario.label,r#>'{data,order,id}');
 END LOOP;

 a:=measured->'support';
 PERFORM assert_eq(a->>'event','purchase','A contribution keeps fully discounted tickets payable: '||a::text);
 PERFORM assert_eq((a#>>'{ecommerce,value}')::numeric,7::numeric,'Charge one contribution for both tickets');
 PERFORM assert_eq(a#>'{ecommerce,items,1}',jsonb_build_object('item_id','contribution_'||support_id,
  'item_name','Support our event','quantity',1,'price',7),'Analytics line reconciles products to the amount paid');

 a:=measured->'split';
 PERFORM assert_eq(a->>'event','purchase','fixed discounted checkout releases purchase: '||a::text);
 PERFORM assert_eq(a#>>'{ecommerce,coupon}',quote_coupons->>'split','quote and purchase share the discount reference');
 PERFORM assert_true(a#>>'{ecommerce,coupon}' ~ '^DISCOUNT-[0-9A-F]{32}$','the reference is separate from redeemable text');
 PERFORM assert_false(a::text LIKE '%SPLIT-2001%','redeemable text is private');
 PERFORM assert_true(quote_coupons->>'split' IS DISTINCT FROM quote_coupons->>'percent','separate codes have separate references');
 PERFORM assert_eq((a#>>'{ecommerce,value}')::numeric,199.99,'value is the charged net total');
 SELECT jsonb_agg(jsonb_build_object('id',i->'item_id','price',i->'price','discount',i->'discount','quantity',i->'quantity') ORDER BY i->>'item_id'=('product_'||parking),(i->>'price')::numeric)
  INTO unit_items FROM jsonb_array_elements(a#>'{ecommerce,items}') i;
 PERFORM assert_eq(unit_items,jsonb_build_array(
  jsonb_build_object('id','product_'||(x->>'product'),'price',89.99,'discount',10.01,'quantity',1),
  jsonb_build_object('id','product_'||(x->>'product'),'price',90,'discount',10,'quantity',1),
  jsonb_build_object('id','product_'||parking,'price',20,'discount',NULL,'quantity',1)),'rounded allocation splits lines; an ineligible line has no discount: '||unit_items::text);
 PERFORM assert_eq((SELECT sum((i->>'price')::numeric*(i->>'quantity')::numeric) FROM jsonb_array_elements(a#>'{ecommerce,items}') i),199.99,'items sum net once');
 PERFORM assert_false(EXISTS(SELECT FROM jsonb_array_elements(a#>'{ecommerce,items}') i WHERE i->>'item_id'='product_'||parking AND i ? 'discount'),'the ineligible item has no discount key');
 PERFORM assert_eq(public.form_purchase_datalayer_internal((orders->>'split')::bigint)#>'{ecommerce,coupon}',a#>'{ecommerce,coupon}','the stored purchase reader keeps the coupon');
 PERFORM assert_eq(public.form_purchase_datalayer_internal((orders->>'split')::bigint)#>'{ecommerce,items}',a#>'{ecommerce,items}','the stored purchase reader keeps item discounts');

 a:=measured->'percent';
 PERFORM assert_eq(a#>>'{ecommerce,coupon}',quote_coupons->>'percent','typed lower-case code maps to the quote reference');
 PERFORM assert_eq(jsonb_array_length(a#>'{ecommerce,items}'),1,'equal allocations group per unit');
 PERFORM assert_eq((a#>>'{ecommerce,items,0,discount}')::numeric,10::numeric,'percent per-unit discount');
 PERFORM assert_eq((a#>>'{ecommerce,items,0,price}')::numeric,90::numeric,'percent net unit price');
 PERFORM assert_eq(a#>>'{ecommerce,items,0,quantity}','2','grouped quantity');

 a:=measured->'partial';
 PERFORM assert_eq(a->>'event','purchase','partially eligible percent checkout releases purchase: '||a::text);
 PERFORM assert_eq(a#>>'{ecommerce,coupon}',quote_coupons->>'partial','percent coupon reference in the purchase snapshot');
 PERFORM assert_eq((a#>>'{ecommerce,value}')::numeric,95::numeric,'value is the charged net total');
 SELECT jsonb_agg(jsonb_build_object('id',i->'item_id','price',i->'price','discount',i->'discount','quantity',i->'quantity') ORDER BY i->>'item_id'=('product_'||parking))
  INTO unit_items FROM jsonb_array_elements(a#>'{ecommerce,items}') i;
 PERFORM assert_eq(unit_items,jsonb_build_array(
  jsonb_build_object('id','product_'||(x->>'product'),'price',75,'discount',25,'quantity',1),
  jsonb_build_object('id','product_'||parking,'price',20,'discount',NULL,'quantity',1)),'only the eligible product carries the percent discount: '||unit_items::text);
 PERFORM assert_false(EXISTS(SELECT FROM jsonb_array_elements(a#>'{ecommerce,items}') i WHERE i->>'item_id'='product_'||parking AND i ? 'discount'),'the ineligible percent item has no discount key');
 PERFORM assert_eq(a#>>'{ecommerce,items,0,discount}','25.00','the sold amount is exported in cents scale');

 a:=measured->'free-item';
 PERFORM assert_eq(a->>'event','purchase','one fully discounted item with a paid item stays a purchase: '||a::text);
 PERFORM assert_eq(a#>>'{ecommerce,coupon}',quote_coupons->>'free-item','coupon reference on a partially free purchase');
 PERFORM assert_eq((a#>>'{ecommerce,value}')::numeric,20::numeric,'only the paid item is charged');
 SELECT jsonb_agg(jsonb_build_object('id',i->'item_id','price',(i->>'price')::numeric,'discount',(i->>'discount')::numeric,'quantity',i->'quantity') ORDER BY i->>'item_id'=('product_'||parking))
  INTO unit_items FROM jsonb_array_elements(a#>'{ecommerce,items}') i;
 PERFORM assert_eq(unit_items,jsonb_build_array(
  jsonb_build_object('id','product_'||(x->>'product'),'price',0,'discount',100,'quantity',1),
  jsonb_build_object('id','product_'||parking,'price',20,'discount',NULL,'quantity',1)),'a free item keeps price 0 and its full discount: '||unit_items::text);

 a:=measured->'plain';
 PERFORM assert_eq(a->>'event','purchase','undiscounted purchase');
 PERFORM assert_false(a->'ecommerce' ? 'coupon','no code means no coupon key');
 PERFORM assert_false(jsonb_path_exists(a,'$.ecommerce.items[*].discount'),'no code means no item discount');

 -- Malformed sold amounts keep the purchase; its coupon reference comes from the receipt.
 oid:=(orders->>'percent')::bigint;
 FOR bad IN SELECT * FROM (VALUES ('"bad"'::jsonb,'"ten pct"'::jsonb),('"-5"','"X@Y"'),('-5','123'),('0.004','null'),('"NaN"','"ten-pct"'),('{"x":1}','""')) v(amount,code) LOOP
  DELETE FROM analytics.conversion_facts WHERE "order"=oid AND kind='purchase';
  UPDATE eshop.orders SET data=jsonb_set(jsonb_set(jsonb_set(data,'{tickets,0,products,0,discount_amount}',bad.amount),
   '{tickets,1,products,0,discount_amount}','-5'),'{discount,code}',bad.code) WHERE id=oid;
  PERFORM public.publish_form_measurement_event_internal('checkout_finalized',oid);
  SELECT payload INTO a FROM analytics.conversion_facts WHERE "order"=oid AND kind='purchase';
  PERFORM assert_eq(a->>'event','purchase','malformed '||bad.amount::text||' keeps the purchase: '||coalesce(a::text,'null'));
  PERFORM assert_eq(a#>>'{ecommerce,coupon}',quote_coupons->>'percent','coupon reference comes from the discount receipt');
  PERFORM assert_eq(jsonb_array_length(a#>'{ecommerce,items}'),1,'invalid amounts never split a row: '||a::text);
  PERFORM assert_eq((a#>>'{ecommerce,items,0,price}')::numeric,90::numeric,'net price stays');
  PERFORM assert_eq(a#>>'{ecommerce,items,0,quantity}','2','both units stay in one row');
  PERFORM assert_false(jsonb_path_exists(a,'$.ecommerce.items[*].discount'),'malformed '||bad.amount::text||' is no discount');
 END LOOP;

 a:=measured->'free';
 PERFORM assert_eq(a->>'event','generate_lead','a fully discounted order remains a free registration lead: '||a::text);
 PERFORM assert_eq(a->>'lead_source','free_registration','free lead source');
 PERFORM assert_false(a ? 'coupon' OR a ? 'ecommerce','the lead keeps its fixed contract without coupon');
END $$;
DO $$
DECLARE role_name text; q jsonb;
BEGIN
 FOREACH role_name IN ARRAY ARRAY['anon','authenticated'] LOOP
  PERFORM assert_true(NOT has_column_privilege(role_name,'public.occasions','features','UPDATE'),'feature writes require the canonical fenced owner');
  PERFORM assert_true(NOT has_column_privilege(role_name,'eshop.orders','price','UPDATE'),'direct order price writes denied');
  PERFORM assert_true(NOT has_column_privilege(role_name,'eshop.orders','data','UPDATE'),'direct sale JSON writes denied');
  PERFORM assert_true(NOT has_column_privilege(role_name,'eshop.order_product_ticket','net_price','UPDATE'),'direct net writes denied');
  PERFORM assert_true(NOT has_column_privilege(role_name,'eshop.payment_info','amount','UPDATE'),'direct payment amount writes denied');
 END LOOP;
 q:=public.calculate_order_discount_internal('[{"base":2,"deposit":0,"eligible":true},{"base":3,"deposit":0,"eligible":true}]','percent',5000,0);
 PERFORM assert_eq((q->>'discount')::numeric,3::numeric,'zero-decimal currency rounds once');
 q:=public.calculate_order_discount_internal('[{"base":100,"deposit":0,"eligible":true},{"base":20,"deposit":0,"eligible":false}]','percent',10000,2);
 PERFORM assert_eq((q->>'net')::numeric,20::numeric,'ineligible fee is not discounted');
END $$;

-- Product edits and ticket cancellations must retain the original order-level amount.
DO $$
DECLARE x jsonb:=pg_temp.fixture(NULL); f bigint:=(x->>'form')::bigint; gift bigint; p jsonb;
 r jsonb; oid bigint; ids bigint[]; token text:=encode(extensions.gen_random_bytes(32),'hex'); overview jsonb;
BEGIN
 UPDATE public.forms SET is_open=true WHERE id=f;
 INSERT INTO public.form_fields(form,type,title,is_hidden,is_required,is_ticket_field)
 VALUES(f,'contribution','Event support',false,false,false) RETURNING id INTO gift;
 p:=pg_temp.checkout(x);
 p:=p||jsonb_build_object('ticket',(p->'ticket')||(p->'ticket'),'fields',jsonb_build_array(jsonb_build_object(gift,8)));
 r:=public.create_ticket_order_client_sync_v1(p,gen_random_uuid(),gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,code}','200','Two-ticket contribution checkout: '||r::text);
 oid:=(r#>>'{data,order,id}')::bigint;
 ids:=pg_temp.ticket_ids(oid);
 PERFORM public.issue_order_overview_internal(oid,jsonb_build_object('tokenHash',encode(extensions.digest(token,'sha256'),'hex'),
  'contentHash',repeat('f',64),'sealed',jsonb_build_object('ciphertext','sealed-test-double')),gen_random_uuid());
 overview:=jsonb_build_object('token',token,'order_id',oid,'client_capabilities','["cash_reservations","no_payment_deadline"]'::jsonb);
 UPDATE public.form_fields SET is_hidden=true,title='New label' WHERE id=gift;
 UPDATE public.forms SET deadline_duration_seconds=259200 WHERE id=f;
 UPDATE eshop.payment_info SET deadline=now()-interval '1 day'
 WHERE id=(SELECT payment_info FROM eshop.orders WHERE id=oid);
 UPDATE eshop.bank_accounts SET account_number='CZ6508000000192000145399'
 WHERE id=(SELECT pi.bank_account FROM eshop.payment_info pi JOIN eshop.orders o ON o.payment_info=pi.id WHERE o.id=oid);
 PERFORM public.cancel_ticket_selection_domain_internal(ARRAY[ids[1]],false);
 r:=public.get_customer_order_overview(overview);
 PERFORM assert_eq(r#>>'{orders,0,payment,instructionsAvailable}','true','Removing one ticket restores collection on the overdue bank order');
 PERFORM assert_eq((SELECT pi.deadline FROM eshop.payment_info pi JOIN eshop.orders o ON o.payment_info=pi.id WHERE o.id=oid),
   now()+interval '3 days','Partial cancellation renews the deadline using the form settings');
 PERFORM assert_eq(public.get_order_details_for_email(oid)#>>'{data,payment_info,collectionAction,allowed}','true',
   'The update email receives the same renewed collection decision');
 PERFORM assert_eq(r#>>'{orders,0,contribution,title}','Event support','Historical label survives form edits');
 PERFORM assert_eq((r#>>'{orders,0,payment,dueNow}')::numeric,108::numeric,'Partial cancellation keeps original contribution');
 PERFORM public.cancel_ticket_selection_domain_internal(ARRAY[ids[2]],false);
 r:=public.get_customer_order_overview(overview);
 PERFORM assert_eq((r#>>'{orders,0,payment,dueNow}')::numeric,0::numeric,'Final cancellation removes the complete balance');
 PERFORM assert_true(r#>>'{orders,0,contribution}' IS NULL,'A cancelled order shows no active contribution');
 PERFORM assert_true(EXISTS(SELECT FROM eshop.orders WHERE id=oid AND state='storno' AND price=0
  AND (data#>>'{contribution,amount}')::numeric=8),'Cancellation retains the original contribution for reconciliation');
END $$;

-- Real checkout, bank pairing and organizer storno in disposable events.
DO $$
<<trial>>
DECLARE
 currency text; received numeric; installment numeric; tx bigint; buyer jsonb;
 event_id bigint; form_id bigint; bank_id bigint; order_id bigint; payment_id bigint;
 coupon jsonb; input jsonb; quote jsonb; result jsonb; payment jsonb; overview_token text;
BEGIN
 FOREACH currency IN ARRAY ARRAY['CZK','EUR'] LOOP
  FOREACH received IN ARRAY ARRAY[0,500,900]::numeric[] LOOP
   buyer:=pg_temp.fixture(NULL);
   event_id:=(buyer->>'occasion')::bigint;
   form_id:=(buyer->>'form')::bigint;
   UPDATE public.occasions
   SET features='[{"code":"discount_codes","is_enabled":true},{"code":"deposit","is_enabled":true,"deposit_deadline_days":7}]'
   WHERE id=event_id;
   UPDATE public.forms SET is_open=true WHERE id=form_id RETURNING bank_account INTO bank_id;
   UPDATE eshop.bank_accounts SET supported_currencies=ARRAY[currency],
    account_number=CASE currency WHEN 'EUR' THEN 'DE71110220330123456789' ELSE 'CZ6508000000192000145399' END
   WHERE id=bank_id;
   UPDATE eshop.products SET price=1000,currency_code=currency,data='{"deposit":{"amount":500}}'
   WHERE id=(buyer->>'product')::bigint;

   coupon:=public.save_discount_code(event_id,'{"code":"MORE10","kind":"percent","value":1000,"isActive":true,"usageLimit":1}');
   input:=pg_temp.checkout(buyer)||'{"discount":{"code":"MORE10"}}';
   quote:=public.quote_order_discount(input);
   PERFORM assert_eq((quote#>>'{quote,net}')::numeric,900::numeric,'discounted total');
   input:=jsonb_set(input,'{discount,fingerprint}',quote#>'{quote,fingerprint}');
   result:=public.create_ticket_order_client_sync_v1(input,gen_random_uuid(),gen_random_uuid());
   PERFORM assert_eq(result#>>'{data,code}','200','discounted deposit checkout: '||result::text);
   order_id:=(result#>>'{data,order,id}')::bigint;
   SELECT o.payment_info INTO STRICT payment_id FROM eshop.orders o WHERE o.id=order_id;

   FOREACH installment IN ARRAY (
    CASE received WHEN 0 THEN '{}'::numeric[] WHEN 500 THEN ARRAY[500]::numeric[] ELSE ARRAY[500,400]::numeric[] END
   ) LOOP
    INSERT INTO eshop.transactions(date,amount,currency,bank_account_id,transaction_type)
    VALUES(now(),installment,currency,bank_id,'manual') RETURNING id INTO tx;
    result:=public.apply_transaction_pairing(tx,payment_id,'test','system');
    PERFORM assert_eq(result->>'status','paired','simulated installment paired');
   END LOOP;

   overview_token:=encode(extensions.gen_random_bytes(32),'hex');
   PERFORM public.issue_order_overview_internal(order_id,jsonb_build_object(
    'tokenHash',encode(extensions.digest(overview_token,'sha256'),'hex'),
    'contentHash',repeat('f',64),'sealed',jsonb_build_object('ciphertext','sealed-test-double')),gen_random_uuid());
   result:=public.get_customer_order_overview(jsonb_build_object('token',overview_token,'order_id',order_id,
    'client_capabilities','["cash_reservations","no_payment_deadline"]'::jsonb));
   payment:=result#>'{orders,0,payment}';
   PERFORM assert_eq((payment->>'depositAmount')::numeric,500::numeric,'discount keeps the deposit fixed');
   PERFORM assert_eq((payment->>'totalOutstanding')::numeric,900-received,'balance before storno');
   PERFORM assert_eq((payment->>'dueNow')::numeric,
    CASE received WHEN 0 THEN 500 WHEN 500 THEN 400 ELSE 0 END::numeric,'correct next installment');

   PERFORM set_config('request.jwt.claim.role','authenticated',true);
   SET LOCAL ROLE authenticated;
   result:=public.storno_order_client_sync_v1(order_id,gen_random_uuid());
   RESET ROLE;
   PERFORM set_config('request.jwt.claim.role','service_role',true);
   PERFORM assert_eq(result->>'code','200','organizer storno: '||result::text);
   result:=public.get_customer_order_overview(jsonb_build_object('token',overview_token,'order_id',order_id,
    'client_capabilities','["cash_reservations","no_payment_deadline"]'::jsonb));
   payment:=result#>'{orders,0,payment}';
   PERFORM assert_eq(payment->>'status','cancelled','customer sees cancelled payment');
   PERFORM assert_eq((payment->>'totalOutstanding')::numeric,0::numeric,'no outstanding ticket balance after storno');
   PERFORM assert_eq((payment->>'remaining')::numeric,0::numeric,'legacy balance agrees');
   PERFORM assert_eq((payment->>'dueNow')::numeric,0::numeric,'nothing collectable');
   PERFORM assert_false((payment->>'overdue')::boolean,'storno is not overdue');
   PERFORM assert_false((payment->>'instructionsAvailable')::boolean,'no payment instructions');
   PERFORM assert_eq(payment->'qrPayment','null'::jsonb,'no payment QR');
   PERFORM assert_eq((payment->>'amount')::numeric,900::numeric,'discounted original amount remains visible');
   PERFORM assert_eq((payment->>'received')::numeric,received,'receipts remain visible');
   PERFORM assert_eq((payment->>'returned')::numeric,0::numeric,'storno does not silently refund');
   PERFORM assert_eq((SELECT available FROM public.payment_financial_totals_internal(payment_id)),received,'funds remain available for refund');
   PERFORM assert_true(EXISTS(SELECT 1 FROM eshop.tickets t JOIN eshop.order_product_ticket opt ON opt.ticket=t.id
    WHERE opt."order"=order_id AND t.state='storno'),'ticket is cancelled');
   PERFORM assert_eq((SELECT count(*) FROM public.email_messages m
    WHERE m.order_id=trial.order_id AND m.message_kind='order_storno'),1::bigint,'one cancellation email');
   PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.email_messages m WHERE m.order_id=trial.order_id
    AND m.code='TICKET_ORDER_REMINDER' AND m.workflow_state NOT IN ('cancelled','expired')
    AND public.email_intent_valid(m)),'no active payment reminder');
   PERFORM assert_eq((SELECT count(*) FROM eshop.order_discounts d
    WHERE d.order_id=trial.order_id AND d.code_id=(coupon->>'id')::bigint),1::bigint,'coupon use is retained');
  END LOOP;
 END LOOP;
END $$;

-- The same committed amount feeds the order, collection instructions and agreement.
DO $$
DECLARE scenario record; x jsonb; request jsonb; q jsonb; r jsonb; oid bigint; info eshop.payment_info; agreement jsonb;
BEGIN
 FOR scenario IN SELECT * FROM (VALUES
   ('regular',1000,4050,2000,2000),
   ('equal',5000,2250,2250,2250),
   ('capped',6000,1800,1800,1800),
   ('free',10000,0,NULL,0)
 ) s(label,rate,net,deposit,due_now) LOOP
  x:=pg_temp.fixture(NULL);
  UPDATE public.forms SET is_open=true WHERE id=(x->>'form')::bigint;
  UPDATE public.occasions SET features='[{"code":"discount_codes","is_enabled":true},{"code":"deposit","is_enabled":true,"deposit_deadline_days":7}]'
  WHERE id=(x->>'occasion')::bigint;
  UPDATE eshop.products SET price=4500,data=jsonb_build_object('deposit',jsonb_build_object('amount',
   CASE WHEN scenario.label='equal' THEN 2250 ELSE 2000 END)) WHERE id=(x->>'product')::bigint;
  PERFORM public.save_discount_code((x->>'occasion')::bigint,jsonb_build_object('code','DEPOSIT-TEST','kind','percent','value',scenario.rate,'isActive',true));
  request:=pg_temp.checkout(x)||'{"discount":{"code":"DEPOSIT-TEST"}}';
  q:=public.quote_order_discount(request);
  PERFORM assert_eq(q->>'code','200',scenario.label||' quote accepted');
  PERFORM assert_eq((q#>>'{quote,net}')::numeric,scenario.net::numeric,'net quote');
  PERFORM assert_eq((q#>>'{quote,deposit}')::numeric,
   coalesce(scenario.deposit,0)::numeric,'deposit quote');
  request:=jsonb_set(request,'{discount,fingerprint}',q#>'{quote,fingerprint}');
  r:=public.create_ticket_order_client_sync_v1(request,gen_random_uuid(),gen_random_uuid());
  PERFORM assert_eq(r#>>'{data,code}','200',scenario.label||' checkout succeeds: '||r::text);
  oid:=(r#>>'{data,order,id}')::bigint;
  SELECT p.* INTO STRICT info FROM eshop.payment_info p JOIN eshop.orders o ON o.payment_info=p.id WHERE o.id=oid;
  PERFORM assert_eq(info.amount,scenario.net::numeric,'stored total');
  PERFORM assert_eq(info.deposit_amount,scenario.deposit::numeric,'stored deposit');
  PERFORM assert_eq((r#>>'{data,payment,dueNow}')::numeric,
   scenario.due_now::numeric,'amount requested now');
  IF scenario.label IN ('equal','capped','free') THEN
   PERFORM assert_true(info.deposit_deadline IS NULL,'no separate deadline if the first payment settles the whole order');
  END IF;
  agreement:=public.get_order_agreement_data_v1(oid);
  PERFORM assert_eq((agreement#>>'{data,payment_info,amount}')::numeric,info.amount,'agreement receives actual order price');
  PERFORM assert_eq((agreement#>>'{data,payment_info,deposit_amount}')::numeric,info.deposit_amount,'agreement receives actual deposit');
  PERFORM assert_eq((agreement#>>'{data,agreement_discount,amount}')::numeric,4500-info.amount,'agreement retains discount');
 END LOOP;
END $$;
