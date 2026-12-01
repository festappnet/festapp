-- test-setup: database/tests/helpers/payment_lifecycle_fixture.sql
-- The SQL runner owns BEGIN/ROLLBACK and DISCARD ALL. Helpers live in pg_temp;
-- all settings are transaction-local. Upgrade simulations additionally roll back
-- their own savepoint immediately, restoring the global activation marker and
-- seeded identities before later cases. Fault cases also roll back immediately
-- after assertions, releasing their shared DDL locks and restoring local claims.
-- No shared canonical functions are replaced by this test.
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
CREATE FUNCTION pg_temp.webhook_card(x jsonb) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE conn uuid; attempt uuid;
BEGIN
 INSERT INTO eshop.stripe_connections(organization_id,unit_id,account_id,livemode,state)
 SELECT (x->>'organization')::bigint,unit,'acct_'||replace(gen_random_uuid()::text,'-',''),false,'connected'
 FROM public.occasions WHERE id=(x->>'occasion')::bigint RETURNING id INTO conn;
 UPDATE eshop.payment_info SET payment_method='stripe',stripe_connection_id=conn,bank_account=NULL,variable_symbol=NULL,creditor_reference=NULL,deposit_amount=NULL
 WHERE id=(x->>'payment')::bigint;
 INSERT INTO eshop.stripe_checkout_attempts(order_id,payment_info_id,organization_id,unit_id,connection_id,livemode,amount_minor,currency,order_revision,idempotency_key,created_at,reservation_expires_at,state)
 SELECT (x->>'order')::bigint,(x->>'payment')::bigint,(x->>'organization')::bigint,unit,conn,false,100000,'CZK',1,
 'webhook:'||gen_random_uuid(),now()-interval '2 days',now()+interval '1 day','open'
 FROM public.occasions WHERE id=(x->>'occasion')::bigint RETURNING id INTO attempt;
 RETURN attempt;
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
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),2::bigint,'deposit plus balance: two deliveries');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=old_sid),0::bigint,'legacy created subscriber is not opted in');
 PERFORM public.emit_order_webhook_internal((x->>'order')::bigint);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=old_sid),1::bigint,'existing created routing preserved');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),2::bigint,'payment-only subscriber excludes created');
 -- Real cash owner creates and pairs one movement in the same transaction.
 UPDATE eshop.payment_info SET deadline=now()-interval '1 day',deposit_deadline=now()-interval '1 hour' WHERE id=(x->>'payment')::bigint;
 cash_id:=public.write_cash_movement_internal(10,'CZK',(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint),
  NULL,now(),NULL,(x->>'payment')::bigint,'correction',NULL);
 payload:=pg_temp.payment_payload(x);
 PERFORM assert_eq(payload->>'method','cash','cash writer emits');
 PERFORM assert_eq(payload->'late','true'::jsonb,'deadline comparison uses movement time');
 PERFORM assert_eq(payload->'awaitingDecision','false'::jsonb,'bank/cash have no provider late decision');
 PERFORM public.apply_transaction_pairing(cash_id,(x->>'payment')::bigint,'test','system');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),3::bigint,'cash replay is deduplicated');
 before_count:=(SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint);
 PERFORM public.emit_payment_received_webhook_internal((x->>'order')::bigint,'refund','cash',-10,'CZK',now(),false,false);
 UPDATE eshop.orders SET price=0 WHERE id=(x->>'order')::bigint;
 PERFORM public.emit_payment_received_webhook_internal((x->>'order')::bigint,'free','cash',10,'CZK',now(),false,false);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint),before_count,'refund and free order excluded');
END $test$;

-- No subscribers at receipt time: later opt-in/replay is not a backfill.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; tid bigint;
BEGIN
 tid:=pg_temp.payment_pair(x,100);
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 PERFORM public.emit_payment_received_webhook_internal((x->>'order')::bigint,'transaction:'||tid,'bank_transfer',100,'CZK',now(),false,false);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),0::bigint,'later opt-in cannot backfill a fact');
 UPDATE public.integration_webhook_events SET created_at=now()-interval '31 days' WHERE order_id=(x->>'order')::bigint;
 PERFORM public.purge_integration_webhooks_internal();
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint),1::bigint,'body-free movement identity survives retention');
END $test$;

-- A late card payment uses provider effects and its real late decision owner.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); conn uuid; attempt uuid; sid uuid; payload jsonb; result jsonb;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 INSERT INTO eshop.stripe_connections(organization_id,unit_id,account_id,livemode,state)
 SELECT (x->>'organization')::bigint,unit,'acct_'||replace(gen_random_uuid()::text,'-',''),false,'connected'
 FROM public.occasions WHERE id=(x->>'occasion')::bigint RETURNING id INTO conn;
 UPDATE eshop.payment_info SET payment_method='stripe',stripe_connection_id=conn,bank_account=NULL,variable_symbol=NULL,creditor_reference=NULL,deposit_amount=NULL WHERE id=(x->>'payment')::bigint;
 UPDATE eshop.orders SET state='expired' WHERE id=(x->>'order')::bigint;
 INSERT INTO eshop.stripe_checkout_attempts(order_id,payment_info_id,organization_id,unit_id,connection_id,livemode,amount_minor,currency,order_revision,idempotency_key,created_at,reservation_expires_at,state)
 SELECT (x->>'order')::bigint,(x->>'payment')::bigint,(x->>'organization')::bigint,unit,conn,false,100000,'CZK',1,
 'webhook:'||gen_random_uuid(),now()-interval '2 days',now()-interval '1 day','open' FROM public.occasions WHERE id=(x->>'occasion')::bigint RETURNING id INTO attempt;
 INSERT INTO eshop.stripe_payment_movements(connection_id,provider_id,attempt_id,kind,amount_minor,currency,occurred_at)
 VALUES(conn,'pi_webhook_'||gen_random_uuid(),attempt,'payment',100000,'CZK',now());
 result:=public.apply_provider_payment_effects_internal('stripe',attempt,'webhook-test',NULL);
 payload:=pg_temp.payment_payload(x);
 PERFORM assert_eq(payload->>'method','card','card movement emitted');
 PERFORM assert_eq(payload->'late','true'::jsonb,'late card time');
 PERFORM assert_eq(payload->'awaitingDecision','true'::jsonb,'late decision pending in actual provider owner');
 PERFORM assert_eq(payload->'fullyPaid','true'::jsonb,'late money is financially fully paid');
 result:=public.apply_provider_payment_effects_internal('stripe',attempt,'webhook-test-replay',NULL);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),1::bigint,'provider replay does not duplicate');
END $test$;

-- Fault injection AFTER outbox and money writes: no pairing receipt may survive.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; tid bigint; failed boolean:=false;
BEGIN
 BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 INSERT INTO eshop.transactions(date,amount,currency,bank_account_id,transaction_type)
 VALUES(now(),100,'CZK',(x->>'bank')::bigint,'bank') RETURNING id INTO tid;
 ALTER TABLE public.integration_webhook_deliveries ADD CONSTRAINT webhook_test_delivery_failure CHECK(false) NOT VALID;
 BEGIN
  PERFORM public.apply_transaction_pairing(tid,(x->>'payment')::bigint,'test','system');
 EXCEPTION WHEN check_violation THEN
  IF SQLERRM NOT LIKE '%webhook_test_delivery_failure%' THEN RAISE; END IF; failed:=true;
 END;
 ALTER TABLE public.integration_webhook_deliveries DROP CONSTRAINT webhook_test_delivery_failure;
 PERFORM assert_true(failed,'injected failure reached after successful payment and event');
 PERFORM assert_eq((SELECT payment_info FROM eshop.transactions WHERE id=tid),NULL::bigint,'money pairing rolled back');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint),0::bigint,'outbox rolled back');
 PERFORM assert_eq((SELECT count(*) FROM eshop.transaction_pairing_events WHERE transaction_id=tid),0::bigint,'receipt audit rolled back');
 RAISE SQLSTATE 'ZP002' USING MESSAGE='rollback successful fault-injection fixture';
 EXCEPTION WHEN SQLSTATE 'ZP002' THEN NULL;
 END;
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.integration_webhook_deliveries'::regclass
  AND conname='webhook_test_delivery_failure'),'fault fixture restores shared constraint state');
END $test$;

-- Immutable purchase identity is available without current analytics opt-in.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; snapshot uuid:=gen_random_uuid(); paid uuid:=gen_random_uuid(); timing text;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 INSERT INTO analytics.conversion_facts("order",kind,event_id,payload)
 VALUES((x->>'order')::bigint,public.form_measurement_subscription_kind_internal('web_purchase_snapshot'),snapshot,
  jsonb_build_object('purchase_timing','order','ecommerce',jsonb_build_object('transaction_id',snapshot::text,'value',1000,'currency','CZK')));
 FOREACH timing IN ARRAY ARRAY['order','card_paid','paid'] LOOP
  UPDATE analytics.conversion_facts SET payload=jsonb_set(payload,'{purchase_timing}',to_jsonb(timing))
  WHERE "order"=(x->>'order')::bigint AND event_id=snapshot;
  IF timing='card_paid' THEN
   INSERT INTO analytics.conversion_facts("order",kind,event_id,payload)
   VALUES((x->>'order')::bigint,public.form_measurement_subscription_kind_internal('web_paid_purchase'),paid,'{"value":1000,"currency":"CZK"}');
  END IF;
  PERFORM public.emit_payment_received_webhook_internal((x->>'order')::bigint,'identity-test:'||timing,'cash',1,'CZK',now(),false,false);
  PERFORM assert_eq(pg_temp.payment_payload(x)->>'transactionId',CASE WHEN timing='paid' THEN paid ELSE snapshot END::text,'transactionId follows immutable cohort '||timing);
 END LOOP;
 PERFORM assert_true(NOT has_function_privilege('authenticated','public.emit_payment_received_webhook_internal(bigint,text,text,numeric,text,timestamptz,boolean,boolean)','EXECUTE'),'not a client money emitter');
 PERFORM assert_true(NOT has_function_privilege('service_role','public.emit_payment_received_webhook_internal(bigint,text,text,numeric,text,timestamptz,boolean,boolean)','EXECUTE'),'not a direct machine money emitter');
END $test$;

-- Exercise the full BankSync inbox -> ledger -> pairing -> outbox -> receipt
-- boundary, including failure and retry with the exact existing v1 receipt.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; instance text:='webhook-'||gen_random_uuid(); event jsonb; receipt jsonb; failed boolean:=false;
BEGIN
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
 BEGIN
  PERFORM public.ingest_bank_sync_transaction(instance,'festapp',repeat('a',64),event);
 EXCEPTION WHEN check_violation THEN
  IF SQLERRM NOT LIKE '%webhook_test_banksync_failure%' THEN RAISE; END IF; failed:=true;
 END;
 ALTER TABLE public.integration_webhook_deliveries DROP CONSTRAINT webhook_test_banksync_failure;
 PERFORM assert_true(failed,'outbox failure aborts BankSync ingestion');
 PERFORM assert_eq((SELECT count(*) FROM eshop.bank_sync_inbox WHERE instance_id=instance),0::bigint,'no BankSync success receipt without event');
 PERFORM assert_eq((SELECT count(*) FROM eshop.bank_transaction_identities WHERE instance_id=instance),0::bigint,'failed webhook rolls back bank identity');
 PERFORM assert_eq((SELECT count(*) FROM eshop.transactions WHERE bank_account_id=(x->>'bank')::bigint),0::bigint,'failed webhook rolls back bank money');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint),0::bigint,'failed webhook leaves no outbox event');
 receipt:=public.ingest_bank_sync_transaction(instance,'festapp',repeat('a',64),event);
 PERFORM assert_eq(receipt->>'outcome','paired','BankSync retry keeps original outcome vocabulary');
 PERFORM assert_eq(receipt->>'receipt_version','1','BankSync receipt version unchanged');
 PERFORM assert_eq(public.ingest_bank_sync_transaction(instance,'festapp',repeat('a',64),event),receipt,'BankSync replay returns exact original receipt');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),1::bigint,'one bank receipt movement delivery');
 RAISE SQLSTATE 'ZP002' USING MESSAGE='rollback successful fault-injection fixture';
 EXCEPTION WHEN SQLSTATE 'ZP002' THEN NULL;
 END;
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.integration_webhook_deliveries'::regclass
  AND conname='webhook_test_banksync_failure'),'fault fixture restores shared constraint state');
END $test$;

-- Upgrade boundary: historical provider money is adopted without deliveries.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); attempt uuid; conn uuid; sid uuid; result jsonb; activation_before jsonb;
BEGIN
 SELECT to_jsonb(a) INTO activation_before FROM public.integration_payment_webhook_activation a;
 BEGIN
 attempt:=pg_temp.webhook_card(x);
 SELECT connection_id INTO conn FROM eshop.stripe_checkout_attempts WHERE id=attempt;
 INSERT INTO eshop.stripe_payment_movements(connection_id,provider_id,attempt_id,kind,amount_minor,currency,occurred_at)
 VALUES(conn,'pi_historical',attempt,'payment',100000,'CZK',now()-interval '1 day');
 UPDATE eshop.stripe_checkout_attempts SET state='paid' WHERE id=attempt;
 UPDATE eshop.orders SET state='paid' WHERE id=(x->>'order')::bigint;
 PERFORM public.refresh_payment_info_totals_internal((x->>'payment')::bigint);
 -- Simulate the upgrade with money committed before the emitter was installed.
 DELETE FROM public.integration_payment_webhook_activation;
 PERFORM public.initialize_payment_webhook_history_internal();
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 result:=public.apply_provider_payment_effects_internal('stripe',attempt,'old-reconciliation',NULL);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),0::bigint,'historical Stripe reconciliation never backfills');
 -- A newly observed payment from a second provider attempt is still a new
 -- movement even for an already fully paid order (a financial conflict).
 INSERT INTO eshop.stripe_checkout_attempts(order_id,payment_info_id,organization_id,unit_id,connection_id,livemode,amount_minor,currency,order_revision,idempotency_key,created_at,reservation_expires_at,state)
 SELECT order_id,payment_info_id,organization_id,unit_id,connection_id,livemode,amount_minor,currency,order_revision,
 'webhook-new:'||gen_random_uuid(),created_at,reservation_expires_at,'open' FROM eshop.stripe_checkout_attempts WHERE id=attempt
 RETURNING id INTO attempt;
 INSERT INTO eshop.stripe_payment_movements(connection_id,provider_id,attempt_id,kind,amount_minor,currency,occurred_at)
 VALUES(conn,'pi_newly_discovered',attempt,'payment',10000,'CZK',now()-interval '3 days');
 -- Replaying the activation owner must not adopt a newly discovered late fact.
 PERFORM public.initialize_payment_webhook_history_internal();
 result:=public.apply_provider_payment_effects_internal('stripe',attempt,'new-reconciliation',NULL);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),1::bigint,'new movement still emits even with an old paidAt');
 PERFORM assert_eq(pg_temp.payment_payload(x)->>'amount','100.00','card movement uses two decimals');
 PERFORM assert_eq(pg_temp.payment_payload(x)->>'paidTotal','1100.00','card net total uses two decimals');
 RAISE SQLSTATE 'ZP001' USING MESSAGE='rollback successful upgrade fixture';
 EXCEPTION WHEN SQLSTATE 'ZP001' THEN NULL;
 END;
 PERFORM assert_eq((SELECT to_jsonb(a) FROM public.integration_payment_webhook_activation a),activation_before,'provider upgrade fixture restores activation marker');
END $test$;

DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(300); sid uuid; tid bigint;
BEGIN
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 UPDATE eshop.payment_info SET deadline=now()+interval '1 hour',deposit_deadline=now()+interval '20 days' WHERE id=(x->>'payment')::bigint;
 tid:=pg_temp.webhook_bank(x,300);
 UPDATE eshop.payment_info SET deadline=now()-interval '1 day' WHERE id=(x->>'payment')::bigint;
 tid:=pg_temp.webhook_bank(x,400);
 PERFORM assert_eq(pg_temp.payment_payload(x)->'late','false'::jsonb,'balance uses future deposit_deadline, not elapsed deposit deadline');
 UPDATE eshop.payment_info SET deposit_deadline=NULL WHERE id=(x->>'payment')::bigint;
 tid:=pg_temp.webhook_bank(x,300);
 PERFORM assert_eq(pg_temp.payment_payload(x)->'late','false'::jsonb,'balance payable on site has no late deadline');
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
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),1::bigint,'real bank refund emits no incoming payment');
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
 n:=(SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid);
 PERFORM public.apply_transaction_pairing(tid,(x->>'payment')::bigint,'test','system');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),n,'re-pair back to original order is deduplicated');
 -- Real cash refund branch is separate from signed manual corrections.
 PERFORM set_config('request.jwt.claim.sub',x->>'actor',true);
 cash:=public.write_cash_movement_internal(100,'CZK',(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint),NULL,now(),NULL,(x->>'payment')::bigint,'correction',NULL);
 INSERT INTO eshop.refund_requests(order_id,payment_info,method,amount,currency,status)
 VALUES((x->>'order')::bigint,(x->>'payment')::bigint,'cash',10,'CZK','pending') RETURNING id INTO request;
 n:=(SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid);
 cash:=public.write_cash_movement_internal(-10,'CZK',(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint),NULL,now(),NULL,(x->>'payment')::bigint,'refund',request);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),n,'real cash refund emits no incoming payment');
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
DECLARE x jsonb; timing text; sid uuid; tid bigint; browser jsonb; attempt uuid; conn uuid;
BEGIN
 FOREACH timing IN ARRAY ARRAY['order','paid','card_paid'] LOOP
  x:=pg_temp.payment_fixture(300);
  PERFORM pg_temp.webhook_measurement(x);
  IF timing='card_paid' THEN attempt:=pg_temp.webhook_card(x); END IF;
  PERFORM public.publish_form_measurement_event_internal('checkout_finalized',(x->>'order')::bigint);
  UPDATE analytics.conversion_facts SET payload=jsonb_set(payload,'{purchase_timing}',to_jsonb(timing)) WHERE "order"=(x->>'order')::bigint AND kind='purchase';
  sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
  IF timing='card_paid' THEN
   SELECT connection_id INTO conn FROM eshop.stripe_checkout_attempts WHERE id=attempt;
   INSERT INTO eshop.stripe_payment_movements(connection_id,provider_id,attempt_id,kind,amount_minor,currency,occurred_at)
   VALUES(conn,'pi_ontime',attempt,'payment',100000,'CZK',now());
   PERFORM public.apply_provider_payment_effects_internal('stripe',attempt,'on-time-test',NULL);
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

-- Upgrade adopts both current and historical bank/cash bindings, while an old
-- never-paired movement is still a new occurrence on its first pairing.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); current_tid bigint; detached_tid bigint; cash_tid bigint; unpaired_tid bigint; sid uuid; activation_before jsonb;
BEGIN
 SELECT to_jsonb(a) INTO activation_before FROM public.integration_payment_webhook_activation a;
 BEGIN
  current_tid:=pg_temp.webhook_bank(x,100);
  detached_tid:=pg_temp.webhook_bank(x,200);
  PERFORM public.apply_transaction_pairing(detached_tid,NULL,'test','system');
  cash_tid:=public.write_cash_movement_internal(100,'CZK',(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint),
   NULL,now(),NULL,(x->>'payment')::bigint,'correction',NULL);
  INSERT INTO eshop.transactions(date,amount,currency,bank_account_id,transaction_type,ingest_source)
  VALUES(now()-interval '10 days',250,'CZK',(x->>'bank')::bigint,'bank','fio_api') RETURNING id INTO unpaired_tid;
  -- Strip the post-upgrade emitter output to model the pre-upgrade ledger.
  DELETE FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint;
  DELETE FROM public.integration_payment_webhook_activation;
  PERFORM public.initialize_payment_webhook_history_internal();
  sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
  PERFORM public.apply_transaction_pairing(current_tid,NULL,'test','system');
  PERFORM public.apply_transaction_pairing(current_tid,(x->>'payment')::bigint,'test','system');
  PERFORM public.apply_transaction_pairing(detached_tid,(x->>'payment')::bigint,'test','system');
  PERFORM public.apply_transaction_pairing(cash_tid,NULL,'test','system');
  PERFORM public.apply_transaction_pairing(cash_tid,(x->>'payment')::bigint,'test','system');
  PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),0::bigint,'historical bank/current/cash re-pairing never backfills');
  PERFORM public.apply_transaction_pairing(unpaired_tid,(x->>'payment')::bigint,'test','system');
  PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),1::bigint,'old unpaired transaction emits on first pairing after activation');
  PERFORM pg_temp.webhook_bank(x,50);
  PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid),2::bigint,'new bank receipt still emits');
  RAISE SQLSTATE 'ZP001' USING MESSAGE='rollback successful upgrade fixture';
 EXCEPTION WHEN SQLSTATE 'ZP001' THEN NULL;
 END;
 PERFORM assert_eq((SELECT to_jsonb(a) FROM public.integration_payment_webhook_activation a),activation_before,'bank upgrade fixture restores activation marker');
END $test$;

-- Late card_paid money has no browser purchase fact, even with a valid snapshot.
DO $test$
DECLARE x jsonb:=pg_temp.payment_fixture(); sid uuid; attempt uuid; conn uuid;
BEGIN
 PERFORM pg_temp.webhook_measurement(x);
 attempt:=pg_temp.webhook_card(x);
 PERFORM public.publish_form_measurement_event_internal('checkout_finalized',(x->>'order')::bigint);
 UPDATE analytics.conversion_facts SET payload=jsonb_set(payload,'{purchase_timing}','"card_paid"') WHERE "order"=(x->>'order')::bigint AND kind='purchase';
 UPDATE eshop.stripe_checkout_attempts SET reservation_expires_at=now()-interval '1 day' WHERE id=attempt;
 UPDATE eshop.orders SET state='expired' WHERE id=(x->>'order')::bigint;
 sid:=pg_temp.webhook_sub(x,ARRAY['net.festapp.order.payment_received.v1']);
 SELECT connection_id INTO conn FROM eshop.stripe_checkout_attempts WHERE id=attempt;
 INSERT INTO eshop.stripe_payment_movements(connection_id,provider_id,attempt_id,kind,amount_minor,currency,occurred_at)
 VALUES(conn,'pi_late_cohort',attempt,'payment',100000,'CZK',now());
 PERFORM public.apply_provider_payment_effects_internal('stripe',attempt,'late-cohort-test',NULL);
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
