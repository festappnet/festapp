-- test-setup: database/tests/helpers/payment_lifecycle_fixture.sql
-- The SQL runner rolls back the transaction. Tests use the canonical writers
-- and only create transaction-local helpers and fixtures.
CREATE FUNCTION pg_temp.webhook_sub(x jsonb, types text[] DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE sid uuid:=gen_random_uuid();
BEGIN
 IF types IS NULL THEN
  INSERT INTO public.integration_webhook_subscriptions(id,actor,organization,occasion,unit,form,binding,expires_at)
  SELECT sid,(x->>'actor')::uuid,(x->>'organization')::bigint,o.id,o.unit,(x->>'form')::bigint,repeat('a',64),now()+interval '1 day'
  FROM public.occasions o WHERE o.id=(x->>'occasion')::bigint;
  RETURN sid;
 END IF;
 INSERT INTO public.integration_webhook_subscriptions(id,actor,organization,occasion,unit,form,binding,expires_at,event_types)
 SELECT sid,(x->>'actor')::uuid,(x->>'organization')::bigint,o.id,o.unit,(x->>'form')::bigint,repeat('a',64),now()+interval '1 day',types
 FROM public.occasions o WHERE o.id=(x->>'occasion')::bigint;
 RETURN sid;
END $$;
CREATE FUNCTION pg_temp.payment_payload(x jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT body::jsonb->'data' FROM public.integration_webhook_events
 WHERE order_id=(x->>'order')::bigint AND event_type='net.festapp.order.payment_received.v1'
 ORDER BY created_at DESC,id DESC LIMIT 1;
$$;
CREATE FUNCTION pg_temp.webhook_measurement(x jsonb) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 UPDATE public.organizations SET data=coalesce(data,'{}')||'{"FORM_MEASUREMENT_ENABLED":true}' WHERE id=(x->>'organization')::bigint;
 UPDATE public.units SET data=coalesce(data,'{}')||'{"measurement_privacy_url":"https://organizer.example/privacy","measurement_enabled":true,"measurement_gtm_container":"GTM-AB12"}'
 WHERE id=(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint);
 INSERT INTO analytics.organization_policy(organization,enabled,revision,operator,reason)
 VALUES((x->>'organization')::bigint,true,1,'fixture','webhook purchase parity');
 UPDATE public.forms SET data=coalesce(data,'{}')||'{"analytics":{"enabled":true}}' WHERE id=(x->>'form')::bigint;
END $$;
CREATE FUNCTION pg_temp.webhook_bank(x jsonb,amount numeric,at_time timestamptz DEFAULT now()) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE tid bigint;
BEGIN
 INSERT INTO eshop.transactions(date,amount,currency,bank_account_id,transaction_type,ingest_source)
 VALUES(at_time,amount,'CZK',(x->>'bank')::bigint,'bank','fio_api') RETURNING id INTO tid;
 PERFORM public.apply_transaction_pairing(tid,(x->>'payment')::bigint,'test','system'); RETURN tid;
END $$;
CREATE FUNCTION pg_temp.webhook_card(x jsonb,live_mode boolean DEFAULT true) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE conn uuid; attempt uuid;
BEGIN
 INSERT INTO eshop.stripe_connections(organization_id,unit_id,account_id,livemode,state)
 SELECT (x->>'organization')::bigint,unit,'acct_'||replace(gen_random_uuid()::text,'-',''),live_mode,'connected'
 FROM public.occasions WHERE id=(x->>'occasion')::bigint RETURNING id INTO conn;
 UPDATE eshop.payment_info SET payment_method='stripe',stripe_connection_id=conn,bank_account=NULL,variable_symbol=NULL,creditor_reference=NULL,deposit_amount=NULL
 WHERE id=(x->>'payment')::bigint;
 INSERT INTO eshop.stripe_checkout_attempts(order_id,payment_info_id,organization_id,unit_id,connection_id,livemode,amount_minor,currency,order_revision,idempotency_key,created_at,reservation_expires_at,state)
 SELECT (x->>'order')::bigint,(x->>'payment')::bigint,(x->>'organization')::bigint,unit,conn,live_mode,100000,'CZK',1,
 'webhook:'||gen_random_uuid(),now()-interval '2 days',now()+interval '1 day','open'
 FROM public.occasions WHERE id=(x->>'occasion')::bigint RETURNING id INTO attempt;
 RETURN attempt;
END $$;

CREATE FUNCTION pg_temp.payment_routes(sid uuid) RETURNS bigint LANGUAGE sql AS $$
 SELECT count(*) FROM public.integration_webhook_events WHERE event_type='net.festapp.order.payment_received.v1' AND pending_recipients @> ARRAY[pg_temp.webhook_route(sid)];
$$;
CREATE FUNCTION pg_temp.webhook_observe_stripe(attempt uuid,received_at timestamptz,refunded boolean DEFAULT false,refund_cursor text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE a eshop.stripe_checkout_attempts; c eshop.stripe_connections; event_id text; event jsonb; facts jsonb; movements jsonb;
 lease uuid:=gen_random_uuid(); previous_role text:=current_setting('request.jwt.claim.role',true);
 previous_actor text:=current_setting('request.jwt.claim.sub',true); receipt jsonb;
BEGIN
 SELECT * INTO STRICT a FROM eshop.stripe_checkout_attempts WHERE id=attempt;
 SELECT * INTO STRICT c FROM eshop.stripe_connections WHERE id=a.connection_id;
 UPDATE eshop.stripe_checkout_attempts SET lease_token=lease,lease_expires_at=clock_timestamp()+interval '1 minute' WHERE id=attempt;
 event_id:='evt_'||replace(gen_random_uuid()::text,'-','');
 event:=jsonb_build_object('id',event_id,'bodyHash',repeat('a',64),'accountId',c.account_id,'livemode',a.livemode,
   'type','checkout.session.completed','created',extract(epoch FROM now())::bigint);
 movements:=jsonb_build_array(jsonb_build_object('providerId','pi_webhook','kind','payment','amountMinor',a.amount_minor,'currency',a.currency,
   'occurredAt',extract(epoch FROM received_at)::bigint));
 IF refunded THEN
   movements:=movements||jsonb_build_array(jsonb_build_object('providerId','re_webhook','kind','refund','amountMinor',a.amount_minor,
     'currency',a.currency,'occurredAt',extract(epoch FROM received_at+interval '1 second')::bigint));
 END IF;
 facts:=jsonb_build_object('observedAt',clock_timestamp(),'sessionId','cs_webhook','paymentIntentId','pi_webhook',
   'sessionStatus','complete','movements',movements,'disputes','[]'::jsonb);
 IF refund_cursor IS NOT NULL THEN facts:=facts||jsonb_build_object('refundCursor',refund_cursor); END IF;
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('request.jwt.claim.sub','',true);
 receipt:=public.ingest_stripe_payment_internal(attempt,lease,event,facts);
 PERFORM set_config('request.jwt.claim.role',previous_role,true);
 PERFORM set_config('request.jwt.claim.sub',previous_actor,true);
 RETURN receipt;
END $$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(300); sid uuid; old_sid uuid; tid bigint; cash_id bigint; payload jsonb; before_count bigint;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 old_sid:=pg_temp.webhook_sub(x);
 -- Use real bank pairing with a deposit, independent of order paid-state.
 INSERT INTO eshop.transactions(date,amount,currency,bank_account_id,transaction_type,ingest_source)
 VALUES(now(),300,'CZK',(x->>'bank')::bigint,'bank','banksync_api') RETURNING id INTO tid;
 PERFORM public.apply_transaction_pairing(tid,(x->>'payment')::bigint,'test','system');
 payload:=pg_temp.payment_payload(x);
 PERFORM assert_eq(payload->>'method','bank_transfer','bank method');
 PERFORM assert_eq((payload->>'paidTotal')::numeric,300::numeric,'deposit total');
 PERFORM assert_eq((payload->>'remaining')::numeric,700::numeric,'deposit remaining');
 PERFORM assert_eq(payload->'fullyPaid','false'::jsonb,'paid deposit is not full payment');
 PERFORM assert_eq(payload->'transactionId','null'::jsonb,'no analytics snapshot needed');
 PERFORM assert_eq((SELECT count(*) FROM jsonb_object_keys(payload)),16::bigint,'strict data keys');
 PERFORM public.apply_transaction_pairing(tid,(x->>'payment')::bigint,'test','system');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint),1::bigint,'replay is deduplicated');
 PERFORM pg_temp.payment_pair(x,700);
 payload:=pg_temp.payment_payload(x);
 PERFORM assert_eq((payload->>'remaining')::numeric,0::numeric,'balance paid');
 PERFORM assert_eq(payload->'fullyPaid','true'::jsonb,'full price reached');
 PERFORM assert_eq(pg_temp.payment_routes(sid),2::bigint,'deposit plus balance: two routed facts');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=old_sid),0::bigint,'legacy created subscriber is not opted in');
 PERFORM public.emit_order_webhook_internal((x->>'order')::bigint);
 PERFORM assert_true(EXISTS(SELECT 1 FROM public.integration_webhook_events
  WHERE event_type='net.festapp.order.created.v1' AND order_id=(x->>'order')::bigint AND pending_recipients=ARRAY[pg_temp.webhook_route(old_sid)]),
  'existing created routing is captured without a delivery row');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=old_sid),0::bigint,'no eager fanout');
 PERFORM assert_eq(pg_temp.payment_routes(sid),2::bigint,'payment-only subscriber excludes created');
 -- Real cash owner creates and pairs one movement in the same transaction.
 UPDATE eshop.payment_info SET deadline=now()-interval '1 day',deposit_deadline=now()-interval '1 hour' WHERE id=(x->>'payment')::bigint;
 cash_id:=public.write_cash_movement_internal(10,'CZK',(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint),
  NULL,now(),NULL,(x->>'payment')::bigint,'correction',NULL);
 payload:=pg_temp.payment_payload(x);
 PERFORM assert_eq(payload->>'method','cash','cash writer emits');
 PERFORM assert_eq(payload->'late','true'::jsonb,'deadline comparison uses movement time');
 PERFORM assert_eq(payload->'awaitingDecision','false'::jsonb,'bank/cash have no provider late decision');
 PERFORM public.apply_transaction_pairing(cash_id,(x->>'payment')::bigint,'test','system');
 PERFORM assert_eq(pg_temp.payment_routes(sid),3::bigint,'cash replay is deduplicated');
 before_count:=(SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint);
 PERFORM public.emit_payment_received_webhook_internal((x->>'order')::bigint,'refund','cash',-10,'CZK',now(),false,false);
 UPDATE eshop.orders SET price=0 WHERE id=(x->>'order')::bigint;
 PERFORM public.emit_payment_received_webhook_internal((x->>'order')::bigint,'free','cash',10,'CZK',now(),false,false);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint),before_count,'refund and free order excluded');
END $test$;

-- A new subscription has no historical routing. The source ledger, not the
-- retained event body, prevents a previous attribution from being published.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); tid bigint; sid uuid;
BEGIN
 tid:=pg_temp.webhook_bank(x,100);
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 PERFORM public.apply_transaction_pairing(tid,NULL,'test','system');
 PERFORM public.apply_transaction_pairing(tid,(x->>'payment')::bigint,'test','system');
 PERFORM assert_eq(pg_temp.payment_routes(sid),0::bigint,'later opt-in cannot backfill a fact');
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); attempt uuid; sid uuid; payload jsonb;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 attempt:=pg_temp.webhook_card(x);
 UPDATE eshop.orders SET state='expired' WHERE id=(x->>'order')::bigint;
 UPDATE eshop.stripe_checkout_attempts SET reservation_expires_at=now()-interval '1 day' WHERE id=attempt;
 PERFORM pg_temp.webhook_observe_stripe(attempt,now());
 payload:=pg_temp.payment_payload(x);
 PERFORM assert_eq(payload->>'method','card','live card movement emitted');
 PERFORM assert_eq(payload->'late','true'::jsonb,'late card time');
 PERFORM assert_eq(payload->'awaitingDecision','true'::jsonb,'late decision pending in actual provider owner');
 PERFORM assert_eq(payload->'fullyPaid','true'::jsonb,'late money is financially fully paid');
 PERFORM pg_temp.webhook_observe_stripe(attempt,now());
 PERFORM assert_eq(pg_temp.payment_routes(sid),1::bigint,'a new observation of the same ledger movement does not duplicate');
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); attempt uuid:=pg_temp.webhook_card(x,false); sid uuid;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 PERFORM pg_temp.webhook_observe_stripe(attempt,now());
 PERFORM assert_eq((SELECT count(*) FROM eshop.stripe_payment_movements WHERE attempt_id=attempt),1::bigint,'sandbox money goes through the normal ledger');
 PERFORM assert_eq(pg_temp.payment_routes(sid),0::bigint,'sandbox card does not leave as a real payment event');
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); attempt uuid:=pg_temp.webhook_card(x); sid uuid; payload jsonb;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 PERFORM pg_temp.webhook_observe_stripe(attempt,now(),true);
 payload:=pg_temp.payment_payload(x);
 PERFORM assert_eq(pg_temp.payment_routes(sid),1::bigint,'one payment event when the refund is in the same observation');
 PERFORM assert_eq(payload->>'paidTotal','0.00','totals represent the complete observation');
 PERFORM assert_eq(payload->'fullyPaid','false'::jsonb,'a refunded order has no net paid balance');
END $test$;

-- A failed write of the transactional fact also rolls back the payment and receipt.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; tid bigint; failed boolean:=false;
BEGIN
 BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 INSERT INTO eshop.transactions(date,amount,currency,bank_account_id,transaction_type)
 VALUES(now(),100,'CZK',(x->>'bank')::bigint,'bank') RETURNING id INTO tid;
 ALTER TABLE public.integration_webhook_events ADD CONSTRAINT webhook_test_fact_failure CHECK(false) NOT VALID;
 BEGIN
  PERFORM public.apply_transaction_pairing(tid,(x->>'payment')::bigint,'test','system');
 EXCEPTION WHEN check_violation THEN
  IF SQLERRM NOT LIKE '%webhook_test_fact_failure%' THEN RAISE; END IF; failed:=true;
 END;
 ALTER TABLE public.integration_webhook_events DROP CONSTRAINT webhook_test_fact_failure;
 PERFORM assert_true(failed,'injected failure reached the durable fact insert');
 PERFORM assert_eq((SELECT payment_info FROM eshop.transactions WHERE id=tid),NULL::bigint,'money pairing rolled back');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint),0::bigint,'outbox rolled back');
 PERFORM assert_eq((SELECT count(*) FROM eshop.transaction_pairing_events WHERE transaction_id=tid),0::bigint,'receipt audit rolled back');
 RAISE SQLSTATE 'ZP002' USING MESSAGE='rollback successful fault-injection fixture';
 EXCEPTION WHEN SQLSTATE 'ZP002' THEN NULL;
 END;
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.integration_webhook_events'::regclass
  AND conname='webhook_test_fact_failure'),'fault fixture restores shared constraint state');
END $test$;

-- Financial publication is private to the canonical owners.
DO $test$
BEGIN
 PERFORM assert_true(NOT has_function_privilege('authenticated','public.emit_payment_received_webhook_internal(bigint,text,text,numeric,text,timestamptz,boolean,boolean)','EXECUTE'),'not a client money emitter');
 PERFORM assert_true(NOT has_function_privilege('service_role','public.emit_payment_received_webhook_internal(bigint,text,text,numeric,text,timestamptz,boolean,boolean)','EXECUTE'),'not a direct machine money emitter');
 PERFORM assert_true(NOT has_function_privilege('service_role','public.publish_new_provider_payment_webhooks_internal(text,uuid,text[])','EXECUTE'),'provider publication requires the ingest owner');
END $test$;

-- Disable delivery materialization while the BankSync receipt commits.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; instance text:='webhook-'||gen_random_uuid(); event jsonb; receipt jsonb;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 UPDATE eshop.bank_accounts SET account_number='8888/2010' WHERE id=(x->>'bank')::bigint;
 INSERT INTO eshop.bank_sync_connections(instance_id,consumer_app_id,remote_bank_account_id,bank_account_id,physical_account,
  provider,mode,state,pairing_code,manifest_sha256,legacy_blocked_at)
 VALUES(instance,'festapp','44',(x->>'bank')::bigint,'8888/2010','FIO','api','connected','abcdef0123',repeat('a',64),now());
 event:=jsonb_build_object('event','transaction.received','event_version','2','delivery_id','01K00000000000000000000001','pairing_code','abcdef0123',
  'data',jsonb_build_object('id',1,'bank_account_id',44,'amount_cents',10000,'currency','CZK','date',to_char(now() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"'),
   'direction','incoming','identity_kind','movement','identity_provenance','fio_api_column22','source','fio_api','transaction_id','990001',
   'raw_vs',(SELECT variable_symbol::text FROM eshop.payment_info WHERE id=(x->>'payment')::bigint),'payer_reference',NULL));
 ALTER TABLE public.integration_webhook_deliveries ADD CONSTRAINT webhook_test_banksync_failure CHECK(false) NOT VALID;
 receipt:=public.ingest_bank_sync_transaction(instance,'festapp',repeat('a',64),event);
 ALTER TABLE public.integration_webhook_deliveries DROP CONSTRAINT webhook_test_banksync_failure;
 PERFORM assert_eq(receipt->>'outcome','paired','BankSync commits with delivery writes unavailable');
 PERFORM assert_eq(receipt->>'receipt_version','1','BankSync receipt version unchanged');
 PERFORM assert_eq(public.ingest_bank_sync_transaction(instance,'festapp',repeat('a',64),event),receipt,'BankSync replay returns exact original receipt');
 PERFORM assert_eq(pg_temp.payment_routes(sid),1::bigint,'one bank receipt fact with stable routing');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),0::bigint,'payment commit does not write deliveries');
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
END $test$;

-- Historical provider movements are recognized by the provider ledger itself.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); attempt uuid:=pg_temp.webhook_card(x); conn uuid; sid uuid;
 received_at timestamptz:=date_trunc('second',now()-interval '1 day');
BEGIN
 SELECT connection_id INTO conn FROM eshop.stripe_checkout_attempts WHERE id=attempt;
 INSERT INTO eshop.stripe_payment_movements(connection_id,provider_id,attempt_id,kind,amount_minor,currency,occurred_at)
 VALUES(conn,'pi_webhook',attempt,'payment',100000,'CZK',received_at);
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 PERFORM pg_temp.webhook_observe_stripe(attempt,received_at);
 PERFORM assert_eq(pg_temp.payment_routes(sid),0::bigint,'historical Stripe reconciliation never backfills');
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(300); sid uuid; tid bigint;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 UPDATE eshop.payment_info SET deadline=now()+interval '1 day',deposit_deadline=now()-interval '1 day'
 WHERE id=(x->>'payment')::bigint;
 PERFORM assert_eq(public.customer_order_payment_internal((x->>'order')::bigint)->'overdue','true'::jsonb,'buyer sees overdue deposit');
 PERFORM pg_temp.webhook_bank(x,300);
 PERFORM assert_eq(pg_temp.payment_payload(x)->'late','true'::jsonb,'payment uses overdue deposit deadline');
 PERFORM pg_temp.webhook_bank(x,400);
 PERFORM assert_eq(pg_temp.payment_payload(x)->'late','false'::jsonb,'balance uses the future final deadline');
 UPDATE eshop.payment_info SET deadline=now()-interval '1 hour',deposit_deadline=NULL WHERE id=(x->>'payment')::bigint;
 PERFORM pg_temp.webhook_bank(x,300);
 PERFORM assert_eq(pg_temp.payment_payload(x)->'late','true'::jsonb,'covered deposit no longer controls the deadline');
 -- Occasion subscriptions also support historical orders without a form.
 UPDATE public.integration_webhook_subscriptions SET form=NULL WHERE id=sid;
 UPDATE eshop.orders SET form=NULL WHERE id=(x->>'order')::bigint;
 tid:=pg_temp.webhook_bank(x,10);
 PERFORM assert_eq(pg_temp.payment_payload(x)->'formId','null'::jsonb,'form-less order still emits');
 PERFORM public.emit_payment_received_webhook_internal((x->>'order')::bigint,'currency-test','bank_transfer',10,'czk',now(),false,false);
 PERFORM assert_eq(pg_temp.payment_payload(x)->>'currency','CZK','currency normalized at private emitter boundary');
END $test$;

-- Real unpair/re-pair and refund owners must preserve per-order movement identity
-- and report financial totals rather than administrative state.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); y jsonb; sid uuid; tid bigint; debit bigint; payload jsonb; first_id text; n bigint; request uuid; cash bigint;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 PERFORM public.mark_order_and_tickets_paid_internal_v1((x->>'order')::bigint);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint),0::bigint,'manual mark-paid is not money');
 tid:=pg_temp.webhook_bank(x,1000); first_id:=pg_temp.payment_payload(x)->>'paymentId';
 INSERT INTO eshop.transactions(date,amount,currency,bank_account_id,transaction_type,ingest_source)
 VALUES(now(),-300,'CZK',(x->>'bank')::bigint,'bank','fio_api') RETURNING id INTO debit;
 PERFORM public.apply_transaction_pairing(debit,(x->>'payment')::bigint,'automatic_reference','system');
 PERFORM assert_eq(pg_temp.payment_routes(sid),1::bigint,'real bank refund emits no incoming payment');
 PERFORM pg_temp.webhook_bank(x,100);
 payload:=pg_temp.payment_payload(x);
 PERFORM assert_eq(payload->>'paidTotal','800.00','new receipt after partial refund reports net money');
 PERFORM assert_eq(payload->>'remaining','200.00','partial refund balance is financial');
 PERFORM assert_eq(payload->'fullyPaid','false'::jsonb,'partial refund is not fully paid');
 PERFORM public.apply_transaction_pairing(tid,NULL,'test','system');
 PERFORM pg_temp.webhook_bank(x,50);
 PERFORM assert_eq(pg_temp.payment_payload(x)->>'paidTotal','-150.00','unpaired money is removed from net');
 PERFORM assert_eq(pg_temp.payment_payload(x)->>'remaining','1150.00','remaining after unpair is derived from net');
 -- A second independently valid order uses the same linked receiving bank.
 y:=pg_temp.payment_fixture();
 INSERT INTO eshop.unit_bank_accounts(unit,bank_account)
 SELECT unit,(x->>'bank')::bigint FROM public.occasions WHERE id=(y->>'occasion')::bigint;
 UPDATE eshop.payment_info SET bank_account=(x->>'bank')::bigint WHERE id=(y->>'payment')::bigint;
 PERFORM pg_temp.webhook_sub(y,ARRAY['net.festapp.order.payment_received.v1']);
 PERFORM public.apply_transaction_pairing(tid,(y->>'payment')::bigint,'test','system');
 PERFORM assert_true(pg_temp.payment_payload(y)->>'paymentId'<>first_id,'re-pair to another order uses distinct paymentId');
 n:=pg_temp.payment_routes(sid);
 PERFORM public.apply_transaction_pairing(tid,(x->>'payment')::bigint,'test','system');
 PERFORM assert_eq(pg_temp.payment_routes(sid),n,'re-pair back to original order is deduplicated');
 -- Real cash refund branch is separate from signed manual corrections.
 PERFORM set_config('request.jwt.claim.sub',x->>'actor',true);
 cash:=public.write_cash_movement_internal(100,'CZK',(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint),NULL,now(),NULL,(x->>'payment')::bigint,'correction',NULL);
 INSERT INTO eshop.refund_requests(order_id,payment_info,method,amount,currency,status)
 VALUES((x->>'order')::bigint,(x->>'payment')::bigint,'cash',10,'CZK','pending') RETURNING id INTO request;
 n:=pg_temp.payment_routes(sid);
 cash:=public.write_cash_movement_internal(-10,'CZK',(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint),NULL,now(),NULL,(x->>'payment')::bigint,'refund',request);
 PERFORM assert_eq(pg_temp.payment_routes(sid),n,'real cash refund emits no incoming payment');
END $test$;

-- Publisher cohort-only path has no browser ecommerce identity, for every cohort.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; timing text; tid bigint;
BEGIN
 PERFORM pg_temp.webhook_measurement(x);
 UPDATE eshop.orders SET data=jsonb_set(data,'{tickets}','[]') WHERE id=(x->>'order')::bigint;
 PERFORM public.publish_form_measurement_event_internal('checkout_finalized',(x->>'order')::bigint);
 PERFORM assert_true(EXISTS(SELECT 1 FROM analytics.conversion_facts WHERE "order"=(x->>'order')::bigint AND NOT payload ? 'ecommerce'),'real publisher preserved only cohort');
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 FOREACH timing IN ARRAY ARRAY['order','card_paid','paid'] LOOP
  UPDATE analytics.conversion_facts SET payload=jsonb_set(payload,'{purchase_timing}',to_jsonb(timing)) WHERE "order"=(x->>'order')::bigint AND kind='purchase';
  tid:=pg_temp.webhook_bank(x,100);
  PERFORM assert_eq(pg_temp.payment_payload(x)->'transactionId','null'::jsonb,'cohort-only '||timing);
  PERFORM assert_true(public.form_purchase_datalayer_internal((x->>'order')::bigint) IS NULL,'browser has no cohort-only projection');
 END LOOP;
END $test$;

-- Compare actual browser transaction_id with actual money-owner payloads.
DO $test$
DECLARE x jsonb; timing text; sid uuid; tid bigint; browser jsonb; attempt uuid;
BEGIN
 FOREACH timing IN ARRAY ARRAY['order','paid','card_paid'] LOOP
  x:=pg_temp.payment_fixture(300);
  PERFORM pg_temp.webhook_measurement(x);
  IF timing='card_paid' THEN attempt:=pg_temp.webhook_card(x); END IF;
  PERFORM public.publish_form_measurement_event_internal('checkout_finalized',(x->>'order')::bigint);
  UPDATE analytics.conversion_facts SET payload=jsonb_set(payload,'{purchase_timing}',to_jsonb(timing)) WHERE "order"=(x->>'order')::bigint AND kind='purchase';
  sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
  IF timing='card_paid' THEN
   PERFORM pg_temp.webhook_observe_stripe(attempt,now());
  ELSE
   tid:=pg_temp.webhook_bank(x,300);
   IF timing='paid' THEN
    PERFORM assert_eq(pg_temp.payment_payload(x)->'transactionId','null'::jsonb,'paid-mode deposit has no paid fact yet');
   END IF;
   tid:=pg_temp.webhook_bank(x,700);
  END IF;
  browser:=public.form_purchase_datalayer_internal((x->>'order')::bigint);
  PERFORM assert_true(browser#>>'{ecommerce,transaction_id}' IS NOT NULL,'real browser projection exists for '||timing);
  PERFORM assert_eq(pg_temp.payment_payload(x)->>'transactionId',browser#>>'{ecommerce,transaction_id}','transactionId parity for '||timing);
 END LOOP;
END $test$;

DO $test$
DECLARE amount numeric; x jsonb:=pg_temp.payment_fixture(); failed boolean;
BEGIN
 FOREACH amount IN ARRAY ARRAY['NaN'::numeric,'Infinity'::numeric,'-Infinity'::numeric] LOOP
  failed:=false;
  BEGIN
   PERFORM public.emit_payment_received_webhook_internal((x->>'order')::bigint,'invalid','cash',amount,'CZK',now(),false,false);
  EXCEPTION WHEN invalid_parameter_value THEN failed:=true; END;
  PERFORM assert_true(failed,'all nonfinite amounts rejected before signed-amount exclusion');
 END LOOP;
END $test$;

-- A hostile/stale delivery row cannot bypass the selected type at dispatch.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; old_sid uuid; ev uuid; did uuid; dispatch_lease uuid:=gen_random_uuid(); result jsonb; denied boolean:=false; un bigint;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']); old_sid:=pg_temp.webhook_sub(x);
 PERFORM public.emit_order_webhook_internal((x->>'order')::bigint);
 SELECT id INTO STRICT ev FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint AND event_type='net.festapp.order.created.v1';
 INSERT INTO public.integration_webhook_deliveries(subscription,event) VALUES(sid,ev) RETURNING id INTO did;
 SELECT unit INTO un FROM public.occasions WHERE id=(x->>'occasion')::bigint;
 result:=public.integration_webhook_api_v1((x->>'occasion')::bigint,(x->>'organization')::bigint,un,repeat('a',64),'claim',jsonb_build_object('subscriptionId',sid));
 PERFORM assert_eq(result,'{}'::jsonb,'claim rejects unselected event type');
 PERFORM assert_eq((SELECT state FROM public.integration_webhook_deliveries WHERE id=did),'blocked','mismatched type is blocked');
 UPDATE public.integration_webhook_deliveries SET state='leased',lease=dispatch_lease,lease_until=now()+interval '1 minute' WHERE id=did;
 BEGIN
  PERFORM public.integration_webhook_api_v1((x->>'occasion')::bigint,(x->>'organization')::bigint,un,repeat('a',64),'authorize',
   jsonb_build_object('subscriptionId',sid,'deliveryId',did,'lease',dispatch_lease,'expectedVersion',1));
 EXCEPTION WHEN insufficient_privilege THEN denied:=true; END;
 PERFORM assert_true(denied,'authorize rejects unselected type even with a valid lease');
END $test$;

-- Previous bank/cash attributions stay historical. A never-paired movement
-- emits on first pairing even when its bank timestamp predates subscription.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); current_tid bigint; detached_tid bigint; cash_tid bigint; unpaired_tid bigint; sid uuid;
BEGIN
  current_tid:=pg_temp.webhook_bank(x,100);
  detached_tid:=pg_temp.webhook_bank(x,200);
  PERFORM public.apply_transaction_pairing(detached_tid,NULL,'test','system');
  cash_tid:=public.write_cash_movement_internal(100,'CZK',(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint),
   NULL,now(),NULL,(x->>'payment')::bigint,'correction',NULL);
  INSERT INTO eshop.transactions(date,amount,currency,bank_account_id,transaction_type,ingest_source)
  VALUES(now()-interval '10 days',250,'CZK',(x->>'bank')::bigint,'bank','fio_api') RETURNING id INTO unpaired_tid;
  sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
  PERFORM public.apply_transaction_pairing(current_tid,NULL,'test','system');
  PERFORM public.apply_transaction_pairing(current_tid,(x->>'payment')::bigint,'test','system');
  PERFORM public.apply_transaction_pairing(detached_tid,(x->>'payment')::bigint,'test','system');
  PERFORM public.apply_transaction_pairing(cash_tid,NULL,'test','system');
  PERFORM public.apply_transaction_pairing(cash_tid,(x->>'payment')::bigint,'test','system');
  PERFORM assert_eq(pg_temp.payment_routes(sid),0::bigint,'historical bank/current/cash re-pairing never backfills');
  PERFORM public.apply_transaction_pairing(unpaired_tid,(x->>'payment')::bigint,'test','system');
  PERFORM assert_eq(pg_temp.payment_routes(sid),1::bigint,'old unpaired transaction emits at its first attribution');
  PERFORM pg_temp.webhook_bank(x,50);
  PERFORM assert_eq(pg_temp.payment_routes(sid),2::bigint,'new bank receipt still emits');
END $test$;

-- Late card_paid money has no browser purchase fact, even with a valid snapshot.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; attempt uuid;
BEGIN
 PERFORM pg_temp.webhook_measurement(x);
 attempt:=pg_temp.webhook_card(x);
 PERFORM public.publish_form_measurement_event_internal('checkout_finalized',(x->>'order')::bigint);
 UPDATE analytics.conversion_facts SET payload=jsonb_set(payload,'{purchase_timing}','"card_paid"') WHERE "order"=(x->>'order')::bigint AND kind='purchase';
 UPDATE eshop.stripe_checkout_attempts SET reservation_expires_at=now()-interval '1 day' WHERE id=attempt;
 UPDATE eshop.orders SET state='expired' WHERE id=(x->>'order')::bigint;
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 PERFORM pg_temp.webhook_observe_stripe(attempt,now());
 PERFORM assert_eq(pg_temp.payment_payload(x)->'awaitingDecision','true'::jsonb,'real late-payment decision pending');
 PERFORM assert_eq(pg_temp.payment_payload(x)->'transactionId','null'::jsonb,'late card_paid has no browser transactionId');
 PERFORM assert_true(public.form_purchase_datalayer_internal((x->>'order')::bigint) IS NULL,'browser suppresses late card_paid purchase');
END $test$;

-- A paid fact for an edited price cannot correlate to the immutable old snapshot.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; tid bigint;
BEGIN
 PERFORM pg_temp.webhook_measurement(x);
 PERFORM public.publish_form_measurement_event_internal('checkout_finalized',(x->>'order')::bigint);
 UPDATE analytics.conversion_facts SET payload=jsonb_set(payload,'{purchase_timing}','"paid"') WHERE "order"=(x->>'order')::bigint AND kind='purchase';
 PERFORM pg_temp.payment_edit(x,1200);
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 tid:=pg_temp.webhook_bank(x,1200);
 PERFORM assert_true(EXISTS(SELECT 1 FROM analytics.conversion_facts WHERE "order"=(x->>'order')::bigint
  AND kind=public.form_measurement_subscription_kind_internal('web_paid_purchase') AND payload->'value'='1200'::jsonb),'edited order has a real paid fact');
 PERFORM assert_eq(pg_temp.payment_payload(x)->'transactionId','null'::jsonb,'edited paid value differs from stored purchase value');
 PERFORM assert_true(public.form_purchase_datalayer_internal((x->>'order')::bigint) IS NULL,'browser also suppresses changed-price paid purchase');
 -- Isolate currency equality as well, without coupling to current opt-in.
 UPDATE analytics.conversion_facts SET payload=jsonb_set(payload,'{ecommerce,value}','1200') WHERE "order"=(x->>'order')::bigint AND kind='purchase';
 UPDATE analytics.conversion_facts SET payload=jsonb_set(payload,'{ecommerce,currency}','"EUR"') WHERE "order"=(x->>'order')::bigint AND kind='purchase';
 tid:=pg_temp.webhook_bank(x,1);
 PERFORM assert_eq(pg_temp.payment_payload(x)->'transactionId','null'::jsonb,'currency mismatch prevents browser correlation');
 PERFORM assert_true(public.form_purchase_datalayer_internal((x->>'order')::bigint) IS NULL,'browser also suppresses changed-currency paid purchase');
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); amount numeric; failed boolean;
BEGIN
 FOREACH amount IN ARRAY ARRAY[0.001::numeric,0.005::numeric,1.001::numeric,-1.001::numeric] LOOP
  failed:=false;
  BEGIN
   PERFORM public.emit_payment_received_webhook_internal((x->>'order')::bigint,'subcent-test','cash',amount,'CZK',now(),false,false);
  EXCEPTION WHEN invalid_parameter_value THEN failed:=true; END;
  PERFORM assert_true(failed,'fractional-cent amount rejected before rounding or signed exclusion');
 END LOOP;
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint),0::bigint,'invalid amount has no outbox side effect');
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(300); oid bigint:=(x->>'order')::bigint; sid uuid; tid bigint;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 PERFORM pg_temp.webhook_measurement(x);
 PERFORM public.publish_form_measurement_event_internal('checkout_finalized',oid);
 PERFORM assert_true(public.form_purchase_datalayer_internal(oid) IS NOT NULL,'browser purchase originally exists');
 UPDATE analytics.organization_policy SET enabled=false WHERE organization=(x->>'organization')::bigint;
 UPDATE eshop.payment_info SET deposit_deadline='2026-12-01 12:00Z' WHERE id=(x->>'payment')::bigint;
 SET LOCAL TIME ZONE 'Europe/Prague';
 INSERT INTO eshop.transactions(date,amount,currency,bank_account_id,transaction_type,ingest_source)
 VALUES('2026-12-01 12:30',1,'CZK',(x->>'bank')::bigint,'return','fio_api') RETURNING id INTO tid;
 PERFORM public.apply_transaction_pairing(tid,(x->>'payment')::bigint,'test','system');
 PERFORM assert_eq(pg_temp.payment_routes(sid),0::bigint,'ledger refund classification takes precedence over sign');
 INSERT INTO eshop.transactions(date,amount,currency,bank_account_id,transaction_type,ingest_source)
 VALUES('2026-12-01 12:30',100,'CZK',(x->>'bank')::bigint,'bank','fio_api') RETURNING id INTO tid;
 PERFORM public.apply_transaction_pairing(tid,(x->>'payment')::bigint,'test','system');
 PERFORM assert_eq((SELECT occurred_at FROM public.payment_transaction_movements_internal((x->>'payment')::bigint)
   WHERE transaction_id=tid),'2026-12-01 12:30Z'::timestamptz,'canonical ledger time is independent of session timezone');
 PERFORM assert_eq(pg_temp.payment_payload(x)->>'paidAt','2026-12-01T12:30:00.000000Z','ledger time is UTC in a non-UTC session');
 PERFORM assert_eq(pg_temp.payment_payload(x)->'late','true'::jsonb,'late compares absolute times');
 PERFORM assert_eq(pg_temp.payment_payload(x)->'transactionId','null'::jsonb,'disabled measurement has no browser correlation');
 tid:=public.write_cash_movement_internal(100,'CZK',(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint),
  NULL,'2026-12-02 00:30+01',NULL,(x->>'payment')::bigint,'correction',NULL);
 PERFORM assert_eq((SELECT occurred_at FROM public.payment_transaction_movements_internal((x->>'payment')::bigint)
   WHERE transaction_id=tid),'2026-12-02 00:30+01'::timestamptz,'cash round-trips the timestamp at local midnight');
 PERFORM assert_eq(pg_temp.payment_payload(x)->>'paidAt','2026-12-01T23:30:00.000000Z','cash webhook uses the same canonical time');
 SET LOCAL TIME ZONE 'UTC';
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(300); oid bigint:=(x->>'order')::bigint; tid bigint;
BEGIN
 PERFORM pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 UPDATE eshop.orders SET data=data||jsonb_build_object('name',repeat('x',300000)) WHERE id=oid;
 tid:=pg_temp.webhook_bank(x,100);
 PERFORM assert_eq((SELECT payment_info FROM eshop.transactions WHERE id=tid),(x->>'payment')::bigint,
   'large persisted contact does not roll back payment');
 PERFORM assert_eq(pg_temp.payment_payload(x)#>'{customer,name}','null'::jsonb,'oversized contact is omitted');
 PERFORM assert_true(pg_temp.payment_payload(x)#>>'{customer,email}' IS NOT NULL,'other valid contacts are preserved');
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(300);
BEGIN
 PERFORM pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 UPDATE eshop.payment_info SET deposit_deadline=NULL,deadline=now()-interval '1 hour' WHERE id=(x->>'payment')::bigint;
 PERFORM pg_temp.webhook_bank(x,300);
 PERFORM assert_eq(pg_temp.payment_payload(x)->'late','false'::jsonb,'open on-site deposit has no deadline');
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); pay bigint:=(x->>'payment')::bigint;
 sid uuid; wrong_tx bigint; correction bigint; stamp timestamptz:='2026-12-01T22:30:00Z';
BEGIN
 PERFORM pg_temp.webhook_bank(x,100);
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 SET LOCAL TIME ZONE 'Europe/Prague';
 wrong_tx:=public.write_cash_movement_internal(-50,'CZK',(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint),
  NULL,stamp,NULL,pay,'correction',NULL);
 SET LOCAL ROLE authenticated;
 PERFORM public.delete_manual_transaction_ws(wrong_tx,pay);
 RESET ROLE;
 SELECT (e.details->>'correctionTransactionId')::bigint INTO STRICT correction FROM eshop.transaction_pairing_events e
 WHERE e.method='exact_cash_correction' AND e.transaction_snapshot_id=wrong_tx;
 PERFORM assert_eq((SELECT amount FROM eshop.transactions WHERE id=correction),50::numeric,'exact correction reverses the signed ledger entry');
 PERFORM assert_eq((SELECT occurred_at FROM public.payment_transaction_movements_internal(pay) WHERE transaction_id=correction),
   stamp,'legacy correction retains the original ledger time in UTC');
 PERFORM assert_eq(pg_temp.payment_routes(sid),0::bigint,'cash correction is not an incoming receipt');
 PERFORM public.apply_transaction_pairing(correction,NULL,'test','system');
 -- Model the pre-feature audit. The original source row still identifies its reversal.
 DELETE FROM eshop.transaction_pairing_events WHERE transaction_snapshot_id=correction;
 PERFORM public.apply_transaction_pairing(correction,pay,'test','system');
 PERFORM assert_eq(pg_temp.payment_routes(sid),0::bigint,'legacy correction does not emit after manual re-pairing');
 SET LOCAL TIME ZONE 'UTC';
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); attempt uuid:=pg_temp.webhook_card(x); sid uuid;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 UPDATE eshop.orders SET state='expired' WHERE id=(x->>'order')::bigint;
 UPDATE eshop.stripe_checkout_attempts SET reservation_expires_at=now()-interval '1 day' WHERE id=attempt;
 PERFORM pg_temp.webhook_observe_stripe(attempt,now(),false,'re_pendingPagination');
 PERFORM assert_eq(pg_temp.payment_payload(x)->'late','true'::jsonb,'late arrival is already known');
 PERFORM assert_eq(pg_temp.payment_payload(x)->'awaitingDecision','null'::jsonb,'pending reconciliation does not imply no decision');
 PERFORM pg_temp.webhook_observe_stripe(attempt,now());
 PERFORM assert_true(public.payment_provider_call_internal('stripe','effect_context',jsonb_build_object('attemptId',attempt))
   ->'decisions' ? 'late_payment','complete observation requires late-payment decision');
 PERFORM assert_eq(pg_temp.payment_routes(sid),1::bigint,'later decision does not emit another receipt for the same payment');
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; idle_sid uuid; ev uuid; did uuid; un bigint;
 oc bigint:=(x->>'occasion')::bigint; org bigint:=(x->>'organization')::bigint;
BEGIN
 sid:=pg_temp.webhook_sub(x);
 idle_sid:=pg_temp.webhook_sub(x);
 SELECT unit INTO un FROM public.occasions WHERE id=oc;
 UPDATE eshop.orders SET data=data||jsonb_build_object('name',repeat('x',262145)) WHERE id=(x->>'order')::bigint;
 PERFORM public.emit_order_webhook_internal((x->>'order')::bigint);
 SELECT id INTO STRICT ev FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint AND event_type='net.festapp.order.created.v1';
 PERFORM assert_eq((SELECT body FROM public.integration_webhook_events WHERE id=ev),'','oversized data is omitted from the order receipt');
 PERFORM assert_eq(public.integration_webhook_api_v1(oc,org,un,repeat('a',64),'claim',jsonb_build_object('subscriptionId',sid)),
  '{}'::jsonb,'oversized order event cannot be leased');
 SELECT id INTO STRICT did FROM public.integration_webhook_deliveries
  WHERE subscription=sid AND event=ev AND state='exhausted' AND error_category='payload_too_large' AND attempts=0;
 BEGIN
  PERFORM public.integration_webhook_api_v1(oc,org,un,repeat('a',64),'redeliver',
   jsonb_build_object('subscriptionId',sid,'deliveryId',did,'commandId',gen_random_uuid()));
  RAISE EXCEPTION 'oversized order delivery could be retried';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 UPDATE public.integration_webhook_events SET created_at=clock_timestamp()-interval '8 days' WHERE id=ev;
 PERFORM public.purge_integration_webhooks_internal();
 PERFORM assert_true(EXISTS(SELECT 1 FROM public.integration_webhook_deliveries
  WHERE subscription=idle_sid AND event=ev AND state='exhausted' AND error_category='payload_too_large' AND attempts=0),
  'retention preserves the reason for an unclaimed oversized order');
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; job jsonb; un bigint;
 oc bigint:=(x->>'occasion')::bigint; org bigint:=(x->>'organization')::bigint; target bigint:=(x->>'order')::bigint;
 types text[]:=ARRAY['net.festapp.order.created.v1','net.festapp.order.payment_received.v1'];
BEGIN
 sid:=pg_temp.webhook_sub(x,types);
 SELECT unit INTO un FROM public.occasions WHERE id=oc;
 -- Existing subscriptions and their queued routes retain their original key.
 UPDATE public.integration_webhook_subscriptions SET route_key=NULL WHERE id=sid;
 PERFORM public.emit_payment_received_webhook_internal(target,'pre-upgrade','cash',10,'CZK',now(),false,false);
 job:=public.integration_webhook_api_v1(oc,org,un,repeat('a',64),'claim_typed',jsonb_build_object('subscriptionId',sid));
 PERFORM assert_true(job->>'id' IS NOT NULL,'a recipient key from before the migration still claims');
 PERFORM public.emit_payment_received_webhook_internal(target,'stranded','cash',10,'CZK',now(),false,false);
 PERFORM public.emit_order_webhook_internal(target);
 -- Cascading account removal may delete the row before the snapshots expire.
 DELETE FROM public.integration_webhook_subscriptions WHERE id=sid;
 PERFORM public.integration_webhook_api_v1(oc,org,un,repeat('a',64),'create_typed',
  jsonb_build_object('subscriptionId',sid,'commandId',gen_random_uuid(),'expiresAt',now()+interval '1 day','eventTypes',types));
 PERFORM assert_true(pg_temp.webhook_route(sid)<>sid,'a recreated ID has a distinct routing key');
 PERFORM assert_eq(public.integration_webhook_api_v1(oc,org,un,repeat('a',64),'claim_typed',jsonb_build_object('subscriptionId',sid)),
  '{}'::jsonb,'replacement cannot claim any of the removed subscription snapshots');
 UPDATE public.integration_webhook_events SET created_at=clock_timestamp()-interval '8 days' WHERE order_id=target;
 PERFORM public.purge_integration_webhooks_internal();
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries WHERE subscription=sid),
  'retention does not attribute the removed subscription history to its replacement');
END $test$;
