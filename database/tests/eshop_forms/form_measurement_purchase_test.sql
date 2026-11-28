-- test-setup: database/tests/helpers/form_measurement_fixture.sql
SELECT public.purge_meta_purchase_data_internal();
DO $$
DECLARE
 fixture jsonb:=pg_temp.fixture(NULL);
 form_id bigint:=(fixture->>'form')::bigint;
 command_id uuid:=gen_random_uuid();
 client_id uuid:=gen_random_uuid();
 checkout jsonb:=pg_temp.checkout(fixture);
 receipt jsonb;
 v_order_id bigint;
 payment_id bigint;
 bank_id bigint;
 deposit_id bigint;
 balance_id bigint;
 paid_id uuid; snapshot_id uuid;
 paid_created_at timestamptz;
 claimed uuid;
 prepared jsonb;
 first_event_time bigint;
 buyer_token text:=repeat('a',64);
 connector_unit bigint:=(fixture->>'unit')::bigint;
 unconsented_id bigint;
 second_order_id bigint;
BEGIN
 PERFORM set_config('request.jwt.claim.sub','',true);
 INSERT INTO analytics.organization_policy(organization,enabled,revision,operator,reason)
 VALUES ((fixture->>'organization')::bigint,true,1,'fixture','confirmed purchase');
 UPDATE public.forms SET is_open=true,data=data||'{"analytics":{"enabled":true}}' WHERE id=form_id;
 PERFORM public.reserve_public_link_internal('form',form_id,fixture->>'link',true);
 -- Default order mode restores accepted-order purchase without changing lead semantics.
 PERFORM assert_eq((SELECT purchase_timing FROM public.form_measurement_decision_internal(form_id)),'order','missing timing defaults to order');
 receipt:=public.create_ticket_order_client_sync_v1(checkout,gen_random_uuid(),client_id);
 PERFORM assert_eq(receipt#>>'{data,analytics,event}','purchase','default emits accepted-order purchase');
 unconsented_id:=(receipt#>>'{data,order,id}')::bigint;
 PERFORM assert_eq(receipt#>>'{data,analytics,event_id}',receipt#>>'{data,analytics,ecommerce,transaction_id}','order event_id equals transaction UUID');
 PERFORM assert_eq((public.apply_form_settings_internal('{}','{"analytics":{"purchase_timing":"paid"}}')#>>'{analytics,purchase_timing}'),'paid','editor saves paid mode');
 BEGIN
  PERFORM public.apply_form_settings_internal('{}','{"analytics":{"purchase_timing":"invalid"}}');
  RAISE EXCEPTION 'invalid timing accepted';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 UPDATE public.organizations SET data=coalesce(data,'{}')||'{"DEFAULT_URL":"https://tickets.example"}' WHERE id=(fixture->>'organization')::bigint;
 INSERT INTO analytics.meta_purchase_connectors(unit,dataset,vault_secret,website_origin,enabled,test_event_code)
 VALUES(connector_unit,'123456',vault.create_secret(repeat('t',40),'meta-purchase-fixture'),
  'https://tickets.example',true,'TEST4242');
 INSERT INTO analytics.meta_purchase_forms(form,unit) VALUES(form_id,connector_unit);
 PERFORM assert_eq(public.form_order_purchase_timing_internal(unconsented_id),'order','CAPI activation cannot change an existing order cohort');
 PERFORM assert_false(public.form_order_purchase_capi_required_internal(unconsented_id),'CAPI activation cannot adopt an existing non-CAPI cohort');
 UPDATE public.forms SET data=jsonb_set(data,'{analytics,purchase_timing}','"paid"') WHERE id=form_id;
 PERFORM assert_eq(public.form_order_purchase_timing_internal(unconsented_id),'order','editing timing cannot change an existing order cohort');
 PERFORM assert_true(public.form_purchase_datalayer_internal(unconsented_id) IS NOT NULL,'old cohort retains accepted-order event');
 PERFORM assert_eq(public.form_purchase_datalayer_internal(unconsented_id)->'meta_purchase_allowed','true'::jsonb,'fresh non-CAPI purchase may reach Pixel');
 UPDATE analytics.conversion_facts SET created_at=created_at-interval '48 hours' WHERE "order"=unconsented_id AND kind='purchase';
 PERFORM assert_eq(public.form_purchase_datalayer_internal(unconsented_id)->'meta_purchase_allowed','false'::jsonb,'a later overview visit cannot repeat Pixel Purchase beyond Meta deduplication');
 PERFORM assert_true(public.form_purchase_datalayer_internal(unconsented_id) IS NOT NULL,'a later overview visit keeps general purchase analytics');
 UPDATE analytics.conversion_facts SET created_at=created_at+interval '48 hours' WHERE "order"=unconsented_id AND kind='purchase';
 UPDATE analytics.conversion_facts SET payload=payload-'purchase_timing' WHERE "order"=unconsented_id AND kind='purchase';
 PERFORM assert_eq(public.form_order_purchase_timing_internal(unconsented_id),'order','legacy snapshots remain order cohort');
 UPDATE public.forms SET data=jsonb_set(data,'{analytics,purchase_timing}','"order"') WHERE id=form_id;
 checkout:=checkout||jsonb_build_object('metaPurchaseConsent',jsonb_build_object(
  'revision',public.get_meta_purchase_consent(fixture->>'link')->>'revision','userAgent','Test checkout',
  'ad_storage',true,'ad_user_data',true,'ad_personalization',true,'source','klaro',
  'timestamp',to_char(statement_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
  'consentRevision',public.unit_measurement_consent_scope_internal(connector_unit)->>'consentRevision',
  'websiteOrigin','https://tickets.example'));
 PERFORM assert_true(checkout#>>'{metaPurchaseConsent,revision}' IS NOT NULL,'enabled connector exposes the bound notice');

 receipt:=public.create_ticket_order_client_sync_v1(checkout,command_id,client_id);
 PERFORM assert_eq(receipt#>>'{data,code}','200','bank checkout succeeds');
 PERFORM assert_eq(receipt#>>'{data,analytics,event}','purchase','an unpaid bank checkout releases Purchase at order acceptance');
 PERFORM assert_eq(receipt#>>'{data,analytics,payment_status}','pending','the unpaid bank order is marked pending');
 PERFORM assert_eq(receipt#>'{data,analytics,meta_purchase_allowed}','false'::jsonb,'a CAPI order keeps Purchase out of Pixel');
 snapshot_id:=(receipt#>>'{data,analytics,event_id}')::uuid;
 PERFORM assert_eq(snapshot_id,(SELECT event_id FROM analytics.conversion_facts WHERE "order"=(receipt#>>'{data,order,id}')::bigint AND kind='purchase'),
  'the order-time purchase uses the immutable order identity');
 v_order_id:=(receipt#>>'{data,order,id}')::bigint;
 SELECT payment_info INTO STRICT payment_id FROM eshop.orders WHERE id=v_order_id;
 PERFORM assert_true(EXISTS(SELECT FROM analytics.meta_purchase_deliveries d WHERE d.order_id=v_order_id),
  'checkout atomically binds explicit consent to the order');
 PERFORM assert_false((SELECT data ? 'metaPurchaseConsent' FROM eshop.orders WHERE id=v_order_id),
  'measurement evidence is private and absent from commerce data');
 PERFORM assert_eq((SELECT count(*) FROM public.claim_meta_purchase_deliveries(8)),0::bigint,'no work before full payment');

 UPDATE eshop.payment_info SET deposit_amount=30 WHERE id=payment_id RETURNING bank_account INTO bank_id;

 PERFORM assert_eq((SELECT purchase_timing FROM public.form_measurement_decision_internal(form_id)),'order','CAPI no longer delays the browser purchase');
 PERFORM assert_eq(public.create_ticket_order_client_sync_v1(checkout,command_id,client_id)#>>'{data,analytics,event_id}',
  snapshot_id::text,'checkout replay keeps the same order-time purchase');

 UPDATE eshop.payment_info SET paid_externally=70 WHERE id=payment_id;
 INSERT INTO eshop.transactions(bank_account_id,amount,currency,date,ingest_source,vs)
 SELECT bank_id,30,'CZK',now(),'fio_api',variable_symbol::text FROM eshop.payment_info WHERE id=payment_id
 RETURNING id INTO deposit_id;
 PERFORM assert_eq(public.match_bank_transaction(deposit_id)->>'verdict','paired','automatic deposit match');
 PERFORM assert_true((SELECT state IN ('paid','sent') FROM eshop.orders WHERE id=v_order_id),'deposit activates admission');
 PERFORM assert_eq(public.form_purchase_datalayer_internal(v_order_id)->>'payment_status','pending','a paid deposit is still awaiting full payment');
 PERFORM assert_false(EXISTS(SELECT FROM analytics.conversion_facts WHERE "order"=v_order_id AND kind='order_fully_paid'),
  'deposit and external settlement cannot produce a purchase');

 INSERT INTO eshop.transactions(bank_account_id,amount,currency,date,ingest_source)
 VALUES (bank_id,70,'CZK',now(),'fio_api') RETURNING id INTO balance_id;
 -- A failed conversion write must leave payment pairing retryable.
 ALTER TABLE analytics.conversion_facts ADD CONSTRAINT measurement_payment_write_fault
 CHECK(kind<>'order_fully_paid') NOT VALID;
 BEGIN
  PERFORM public.apply_transaction_pairing(balance_id,payment_id,'manual_attach','user');
  RAISE EXCEPTION 'conversion failure unexpectedly committed the pairing';
 EXCEPTION WHEN check_violation THEN NULL;
 END;
 PERFORM assert_true((SELECT payment_info IS NULL FROM eshop.transactions WHERE id=balance_id),
  'the payment is still unpaired after a failed write');
 PERFORM assert_eq((SELECT paid FROM eshop.payment_info WHERE id=payment_id),30::numeric,
  'payment totals roll back with pairing');
 ALTER TABLE analytics.conversion_facts DROP CONSTRAINT measurement_payment_write_fault;

 -- The same private pairing boundary used by the admin RPC after permission checks.
 PERFORM public.apply_transaction_pairing(balance_id,payment_id,'manual_attach','user');
 SELECT event_id INTO STRICT paid_id FROM analytics.conversion_facts WHERE "order"=v_order_id AND kind='order_fully_paid';
 PERFORM assert_eq((SELECT payload FROM analytics.conversion_facts WHERE event_id=paid_id),
  '{"currency":"CZK","value":100}'::jsonb,'actual bank receipts cover the full order');
 PERFORM assert_eq(public.form_order_purchase_timing_internal(v_order_id),'order','CAPI order creation keeps the order-time browser cohort');
 PERFORM assert_true(public.form_order_purchase_capi_required_internal(v_order_id),'CAPI order creation freezes server-send requirement');
 PERFORM assert_eq(public.form_purchase_datalayer_internal(v_order_id)->>'event_id',snapshot_id::text,'payment does not create a second browser purchase identity');
 PERFORM assert_eq(public.form_purchase_datalayer_internal(v_order_id)->>'payment_status','paid','a fully paid order is marked paid');
 PERFORM public.issue_order_overview_internal(v_order_id,pg_temp.delivery('fixture',repeat('d',64),v_order_id),gen_random_uuid());
 PERFORM assert_eq(coalesce(jsonb_typeof(public.get_customer_order_overview_internal(repeat('d',64),v_order_id)#>'{orders,0,analytics}'),'null'),'null',
  'a bank order never repeats its purchase from the order overview');
 PERFORM assert_eq(public.form_purchase_datalayer_internal(v_order_id)->'meta_purchase_allowed','false'::jsonb,'general purchase suppresses early Pixel for original CAPI cohort');
 PERFORM assert_true(public.form_meta_purchase_datalayer_internal(v_order_id) IS NULL,'pending CAPI blocks only Meta companion');
 UPDATE analytics.meta_purchase_connectors SET enabled=false WHERE unit=connector_unit;
 PERFORM assert_true(public.form_meta_purchase_datalayer_internal(v_order_id) IS NULL,'CAPI disable cannot remove frozen Meta server-send requirement');
 UPDATE analytics.meta_purchase_connectors SET enabled=true WHERE unit=connector_unit;
 PERFORM assert_eq(public.create_ticket_order_client_sync_v1(checkout,command_id,client_id)#>>'{data,analytics,event_id}',
  snapshot_id::text,'authorized replay keeps the order-time purchase before CAPI send');
 PERFORM assert_true(public.get_customer_order_overview_internal(repeat('b',64),v_order_id)->>'code'<>'200','invalid capability cannot read purchase');
 INSERT INTO eshop.bank_account_users(bank_account,"user",is_admin) VALUES(bank_id,(fixture->>'actor')::uuid,true);
 INSERT INTO public.unit_users(unit,"user",is_manager) VALUES(connector_unit,(fixture->>'actor')::uuid,true);
 PERFORM set_config('request.jwt.claim.sub',fixture->>'actor',true);
 PERFORM public.remove_transaction_from_payment_info_ws(balance_id,payment_id);
 PERFORM public.add_transaction_to_payment_info_ws(balance_id,payment_id);
 PERFORM set_config('request.jwt.claim.sub','',true);
 PERFORM assert_eq((SELECT event_id FROM analytics.conversion_facts WHERE "order"=v_order_id AND kind='order_fully_paid'),
  paid_id,'unlink and re-pair preserve the original event ID');

 SELECT d.lease INTO STRICT claimed FROM public.claim_meta_purchase_deliveries(8) d WHERE d.order_id=v_order_id;
 PERFORM assert_eq((SELECT count(*) FROM public.claim_meta_purchase_deliveries(8)),0::bigint,'active lease excludes a second worker');
 prepared:=public.prepare_meta_purchase_delivery(v_order_id,claimed);
 PERFORM assert_eq(prepared->>'eventId',snapshot_id::text,'CAPI shares the order-time purchase identity with the browser');
 PERFORM assert_eq((prepared->>'eventTime')::bigint,floor(extract(epoch FROM (SELECT created_at FROM analytics.conversion_facts WHERE event_id=paid_id)))::bigint,
  'CAPI still reports the settlement time');
 PERFORM assert_eq(prepared->>'testEventCode','TEST4242','test code is bound to the dataset and consent');
 PERFORM assert_eq(prepared->>'emailHash',encode(extensions.digest('regression@example.invalid','sha256'),'hex'),
  'only the normalized hash is returned to the worker');
 PERFORM assert_true(public.prepare_meta_purchase_delivery(v_order_id,claimed) IS NULL,'one prepare per lease');
 first_event_time:=(prepared->>'eventTime')::bigint;
 PERFORM assert_true(public.finish_meta_purchase_delivery(v_order_id,claimed,'retry'),'transient result acknowledges the lease');
 PERFORM assert_true(public.form_meta_purchase_datalayer_internal(v_order_id) IS NULL,'CAPI retry still blocks only Meta companion');
 PERFORM assert_true(public.form_purchase_datalayer_internal(v_order_id) IS NOT NULL,'CAPI retry preserves general paid analytics');
 PERFORM assert_eq((SELECT count(*) FROM public.claim_meta_purchase_deliveries(8)),0::bigint,'retry backs off');
 UPDATE analytics.meta_purchase_deliveries d SET next_attempt_at=now()-interval '1 second' WHERE d.order_id=v_order_id;
 SELECT d.lease INTO STRICT claimed FROM public.claim_meta_purchase_deliveries(8) d WHERE d.order_id=v_order_id;
 prepared:=public.prepare_meta_purchase_delivery(v_order_id,claimed);
 PERFORM assert_eq(prepared->>'eventId',snapshot_id::text,'retry preserves event ID');
 PERFORM assert_eq((prepared->>'eventTime')::bigint,first_event_time,'retry preserves settlement time');
 PERFORM assert_true(public.finish_meta_purchase_delivery(v_order_id,claimed,'credentials'),'bad token reports to the connector');
 PERFORM assert_true((SELECT paused_at IS NOT NULL FROM analytics.meta_purchase_connectors WHERE unit=connector_unit),'bad credentials pause the connector');
 UPDATE analytics.meta_purchase_connectors SET paused_at=NULL WHERE unit=connector_unit;
 UPDATE analytics.meta_purchase_deliveries d SET next_attempt_at=now()-interval '1 second' WHERE d.order_id=v_order_id;
 SELECT d.lease INTO STRICT claimed FROM public.claim_meta_purchase_deliveries(8) d WHERE d.order_id=v_order_id;
 PERFORM public.issue_order_overview_internal(v_order_id,pg_temp.delivery('fixture',buyer_token,v_order_id),gen_random_uuid());
 PERFORM assert_eq(public.get_customer_order_overview_internal(buyer_token,v_order_id)#>'{orders,0,metaAnalytics}','null'::jsonb,'authorized Meta companion cannot precede CAPI send');
 PERFORM assert_false(public.revoke_meta_purchase_consent(repeat('b',64),v_order_id),'invalid buyer capability cannot revoke');
 PERFORM assert_true(public.revoke_meta_purchase_consent(buyer_token,v_order_id),'buyer can revoke in order overview');
 PERFORM assert_true(public.prepare_meta_purchase_delivery(v_order_id,claimed) IS NULL,'withdrawal invalidates an outstanding claim');
 PERFORM assert_true((SELECT status='revoked' AND email_hash IS NULL AND client_agent IS NULL
  FROM analytics.meta_purchase_deliveries d WHERE d.order_id=v_order_id),'withdrawal erases matching data');

 receipt:=public.create_ticket_order_client_sync_v1(checkout-'metaPurchaseConsent',gen_random_uuid(),client_id);
 unconsented_id:=(receipt#>>'{data,order,id}')::bigint;
 PERFORM assert_true(unconsented_id IS NOT NULL,'checkout without consent succeeds');
 PERFORM assert_false(EXISTS(SELECT FROM analytics.meta_purchase_deliveries d WHERE d.order_id=unconsented_id),
  'checkout without consent never queues a delivery');
 SELECT payment_info INTO STRICT payment_id FROM eshop.orders WHERE id=unconsented_id;
 INSERT INTO eshop.transactions(bank_account_id,amount,currency,date,ingest_source)
 VALUES(bank_id,100,'CZK',now(),'fio_api') RETURNING id INTO balance_id;
 PERFORM public.apply_transaction_pairing(balance_id,payment_id,'manual_attach','user');
 PERFORM assert_true(public.form_purchase_datalayer_internal(unconsented_id) IS NOT NULL,'advertising denial cannot suppress general paid analytics');
 PERFORM assert_eq(public.form_purchase_datalayer_internal(unconsented_id)->'meta_purchase_allowed','false'::jsonb,'advertising-denied CAPI cohort cannot send early Pixel');
 PERFORM assert_true(public.form_meta_purchase_datalayer_internal(unconsented_id) IS NULL,'advertising-denied purchase has no Meta companion');


 receipt:=public.create_ticket_order_client_sync_v1(checkout,gen_random_uuid(),client_id);
 second_order_id:=(receipt#>>'{data,order,id}')::bigint;
 SELECT payment_info INTO STRICT payment_id FROM eshop.orders WHERE id=second_order_id;
 INSERT INTO eshop.transactions(bank_account_id,amount,currency,date,ingest_source)
 VALUES (bank_id,110,'CZK',now(),'fio_api') RETURNING id INTO balance_id;
 PERFORM public.apply_transaction_pairing(balance_id,payment_id,'manual_attach','user');
 SELECT d.lease INTO STRICT claimed FROM public.claim_meta_purchase_deliveries(8) d WHERE d.order_id=second_order_id;
 prepared:=public.prepare_meta_purchase_delivery(second_order_id,claimed);
 PERFORM assert_eq((prepared->>'value')::numeric,100::numeric,'overpayment does not inflate purchase value');
 PERFORM assert_true(public.finish_meta_purchase_delivery(second_order_id,claimed,'sent'),'a confirmed Meta receipt completes delivery');
 PERFORM assert_false(public.finish_meta_purchase_delivery(second_order_id,claimed,'sent'),'replaying acknowledgment does not deliver twice');
 SELECT event_id,created_at INTO STRICT paid_id,paid_created_at FROM analytics.conversion_facts WHERE "order"=second_order_id AND kind='order_fully_paid';
 PERFORM assert_eq(prepared->>'eventId',(SELECT event_id::text FROM analytics.conversion_facts WHERE "order"=second_order_id AND kind='purchase'),
  'a sent CAPI purchase uses the order-time purchase identity');
 PERFORM assert_eq(public.form_purchase_datalayer_internal(second_order_id)->>'event_id',prepared->>'eventId','browser and CAPI share one purchase identity');
 PERFORM assert_true(public.form_meta_purchase_datalayer_internal(second_order_id) IS NULL,'order-time cohorts have no Meta companion');
 -- Orders created before this change keep the paid cohort and its companion.
 UPDATE analytics.conversion_facts SET payload=payload||'{"purchase_timing":"paid"}' WHERE "order"=second_order_id AND kind='purchase';
 PERFORM assert_eq(public.form_purchase_datalayer_internal(second_order_id)->>'event_id',paid_id::text,'general purchase retains shared UUID');
 PERFORM assert_eq(public.form_meta_purchase_datalayer_internal(second_order_id)->>'event_id',paid_id::text,'sent CAPI exposes matching Meta companion UUID');
 PERFORM assert_eq(public.form_meta_purchase_datalayer_internal(second_order_id)->>'event','meta_purchase','Meta companion has a dedicated destination event');
 PERFORM assert_eq(public.form_purchase_datalayer_internal(second_order_id)#>>'{ecommerce,transaction_id}',paid_id::text,'sent CAPI and browser share the same UUID');
 UPDATE analytics.meta_purchase_connectors SET enabled=false WHERE unit=connector_unit;
 PERFORM assert_eq(public.form_purchase_datalayer_internal(second_order_id)->>'event_id',paid_id::text,'CAPI disable preserves the sent paid cohort UUID');
 UPDATE analytics.meta_purchase_connectors SET enabled=true WHERE unit=connector_unit;
 PERFORM public.issue_order_overview_internal(second_order_id,pg_temp.delivery('fixture',repeat('c',64),second_order_id),gen_random_uuid());
 PERFORM assert_eq(public.get_customer_order_overview_internal(repeat('c',64),second_order_id)#>>'{orders,0,metaAnalytics,event_id}',paid_id::text,'authorized overview recovers a sent Meta companion');
 UPDATE analytics.conversion_facts SET created_at=statement_timestamp()-interval '48 hours' WHERE "order"=second_order_id AND kind='order_fully_paid';
 PERFORM assert_true(public.form_meta_purchase_datalayer_internal(second_order_id) IS NULL,'late return cannot emit Meta companion beyond dedup window');
 PERFORM assert_true(public.form_purchase_datalayer_internal(second_order_id) IS NOT NULL,'late return preserves general purchase analytics');
 -- Restore the precise original instant, not the start of this DO statement:
 -- that would put the fact before its consent and invalidate prepare evidence.
 UPDATE analytics.conversion_facts SET created_at=paid_created_at WHERE "order"=second_order_id AND kind='order_fully_paid';
 PERFORM assert_eq(public.form_meta_purchase_datalayer_internal(second_order_id)->>'event_id',paid_id::text,'restoring original paid timestamp restores sent Meta companion');
 PERFORM assert_true((SELECT status='sent' AND email_hash IS NULL AND client_agent IS NULL
  FROM analytics.meta_purchase_deliveries d WHERE d.order_id=second_order_id),'success retains only operational evidence');
 PERFORM assert_true(public.revoke_meta_purchase_consent(repeat('c',64),second_order_id),'buyer can withdraw after a successful send');
 PERFORM assert_true(public.form_meta_purchase_datalayer_internal(second_order_id) IS NULL,'withdrawal after send blocks the Meta companion');
 PERFORM assert_eq(coalesce(jsonb_typeof(public.get_customer_order_overview_internal(repeat('c',64),second_order_id)#>'{orders,0,metaAnalytics}'),'null'),'null','overview stops recovering a withdrawn Meta companion');
 PERFORM assert_true(public.form_purchase_datalayer_internal(second_order_id) IS NOT NULL,'withdrawal keeps general purchase analytics');

 -- The original timestamp-only checkout above remains a compatibility case.
 -- The new format needs neither a browser capture time nor a decision date.
 checkout:=jsonb_set(checkout,'{metaPurchaseConsent}',(checkout->'metaPurchaseConsent')-'timestamp'-'decidedAt'-'capturedAt');
 receipt:=public.create_ticket_order_client_sync_v1(checkout,gen_random_uuid(),client_id);
 PERFORM assert_eq(receipt#>>'{data,code}','200','new consent format does not affect checkout');
 PERFORM assert_true(EXISTS(SELECT FROM analytics.meta_purchase_deliveries WHERE order_id=(receipt#>>'{data,order,id}')::bigint
  AND consent_snapshot ? 'capturedAt' AND consent_decided_at IS NULL),'server captures the new format without client dates');
END $$;
