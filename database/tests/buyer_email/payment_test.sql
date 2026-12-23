-- test-setup: database/tests/helpers/buyer_email_fixture.sql
DO $$
DECLARE f jsonb:=pg_temp.buyer_fixture(); oc bigint:=(f->>'occasion')::bigint; org bigint:=(f->>'org')::bigint;
 un bigint:=(f->>'unit')::bigint; oid bigint; pi bigint; connection uuid; attempt uuid; item bigint;
BEGIN
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 oid:=pg_temp.buyer_order(f,'card-fixture@example.invalid','paid','paid');
 INSERT INTO eshop.stripe_connections(organization_id,unit_id,account_id,livemode,state)
 VALUES(org,un,'acct_buyerFixture'||org,false,'connected') RETURNING id INTO connection;
 INSERT INTO eshop.payment_info(amount,payment_method,currency_code,stripe_connection_id)
 VALUES(100,'stripe','CZK',connection) RETURNING id INTO pi;
 UPDATE eshop.orders SET price=100,payment_info=pi WHERE id=oid;
 INSERT INTO eshop.stripe_checkout_attempts(order_id,payment_info_id,organization_id,unit_id,connection_id,
  livemode,amount_minor,currency,order_revision,idempotency_key,reservation_expires_at,state)
 VALUES(oid,pi,org,un,connection,false,10000,'CZK',1,gen_random_uuid()::text,now()+interval '10 minutes','paid') RETURNING id INTO attempt;
 INSERT INTO eshop.stripe_payment_movements(connection_id,provider_id,attempt_id,kind,amount_minor,currency,occurred_at)
 VALUES(connection,'pi_buyerFixture'||org,attempt,'payment',10000,'CZK',now());
 PERFORM public.refresh_payment_info_totals_internal(pi);
 PERFORM assert_true((SELECT public.buyer_email_order_eligible_internal(o,now()) FROM eshop.orders o WHERE id=oid),'settled card order');

 INSERT INTO eshop.stripe_disputes(connection_id,provider_id,attempt_id,amount_minor,status,observed_at)
 VALUES(connection,'dp_buyerFixture'||org,attempt,10000,'under_review',now());
 PERFORM assert_false((SELECT public.buyer_email_order_eligible_internal(o,now()) FROM eshop.orders o WHERE id=oid),'active card dispute');
 DELETE FROM eshop.stripe_disputes WHERE attempt_id=attempt;

 INSERT INTO eshop.stripe_payment_movements(connection_id,provider_id,attempt_id,kind,amount_minor,currency,occurred_at)
 VALUES(connection,'re_buyerFixture'||org,attempt,'refund',2300,'CZK',now());
 PERFORM public.refresh_payment_info_totals_internal(pi);
 PERFORM assert_true((SELECT public.buyer_email_order_eligible_internal(o,now()) FROM eshop.orders o WHERE id=oid),'remaining valid item after partial card refund');
 UPDATE eshop.tickets SET state='storno' WHERE id IN (SELECT ticket FROM eshop.order_product_ticket WHERE "order"=oid);
 PERFORM assert_false((SELECT public.buyer_email_order_eligible_internal(o,now()) FROM eshop.orders o WHERE id=oid),'partial refund without valid remaining item');
 UPDATE eshop.tickets SET state='paid' WHERE id IN (SELECT ticket FROM eshop.order_product_ticket WHERE "order"=oid);
 UPDATE eshop.stripe_payment_movements SET amount_minor=10000 WHERE attempt_id=attempt AND kind='refund';
 PERFORM public.refresh_payment_info_totals_internal(pi);
 PERFORM assert_false((SELECT public.buyer_email_order_eligible_internal(o,now()) FROM eshop.orders o WHERE id=oid),'full card refund before a status refresh');

 oid:=pg_temp.buyer_order(f,'manual-cash@example.invalid','sent','paid','cash');
 UPDATE eshop.payment_info SET paid=100 WHERE id=(SELECT payment_info FROM eshop.orders WHERE id=oid);
 PERFORM assert_true((SELECT public.buyer_email_order_eligible_internal(o,now()) FROM eshop.orders o WHERE id=oid),'manual cash receipt');
 UPDATE eshop.payment_info SET returned=100 WHERE id=(SELECT payment_info FROM eshop.orders WHERE id=oid);
 PERFORM assert_false((SELECT public.buyer_email_order_eligible_internal(o,now()) FROM eshop.orders o WHERE id=oid),'no cash payment remains after refund');

 oid:=pg_temp.buyer_order(f,'free-discount@example.invalid','sent','paid');
 UPDATE eshop.orders SET data=data||'{"discount":{"baseAmount":100,"netAmount":0}}' WHERE id=oid;
 INSERT INTO eshop.tickets(occasion,state,ticket_symbol)
 VALUES(oc,'storno',public.generate_ticket_symbol(org,oc)) RETURNING id INTO item;
 INSERT INTO eshop.order_product_ticket("order",product,ticket) VALUES(oid,(f->>'product')::bigint,item);
 PERFORM assert_true((SELECT public.buyer_email_order_eligible_internal(o,now()) FROM eshop.orders o WHERE id=oid),'free sale still has a live item after partial cancellation');
END $$;

-- On registration occasions the Orders grid's active state determines the audience.
DO $$
DECLARE f jsonb:=pg_temp.buyer_fixture(); oc bigint:=(f->>'occasion')::bigint;
 waiting bigint; overdue bigint; audience jsonb; actor uuid:=(f->>'actor')::uuid;
 draft jsonb:=jsonb_build_object('contentHash',repeat('a',64),'content','{"ciphertext":"fixture"}'::jsonb);
 preview jsonb; outcome jsonb; mid uuid;
BEGIN
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 UPDATE public.email_messages SET workflow_state='cancelled' WHERE workflow_state IN ('blocked','pending','retry_wait','preparing');
 UPDATE public.email_capacity SET paused=false,shared_account=false,quota_at=now(),max_rate=10,daily_quota=1000,
  provider_sent_24h=0,worker_url=NULL,next_send_at=now(),circuit_until=NULL,probe_until=NULL,provider_outage_streak=0;
 UPDATE public.occasions SET features='[]' WHERE id=oc;
 overdue:=pg_temp.buyer_order(f,'late@example.com','ordered','ordered','bank',now()-interval '1 day');
 PERFORM pg_temp.buyer_order(f,'created@example.com','created','ordered');
 PERFORM pg_temp.buyer_order(f,'unpaid@example.com','ordered','ordered');
 PERFORM pg_temp.buyer_order(f,'paid@example.com','paid','paid');
 PERFORM pg_temp.buyer_order(f,'PAID@example.com','ordered','ordered');
 PERFORM pg_temp.buyer_order(f,'cancelled@example.com','storno','storno');
 PERFORM pg_temp.buyer_order(f,'unfinished@example.com','preparing_payment','ordered');
 waiting:=pg_temp.buyer_order(f,'waiting@example.com','waitlisted','waitlisted');
 audience:=public.buyer_email_audience_internal(oc);
 PERFORM assert_eq((SELECT array_agg(r->>'address' ORDER BY r->>'address')
   FROM jsonb_array_elements(audience->'audience') r),
   ARRAY['created@example.com','late@example.com','paid@example.com','unpaid@example.com'],
   'active registrations include unpaid and overdue, exclude waiting and deduplicate');
 preview:=public.buyer_email_command(actor,oc,'preview',draft);
 PERFORM assert_eq(preview->>'recipients','4','default preview omits waiting');
 preview:=public.buyer_email_command(actor,oc,'preview',draft||'{"includeWaitlist":true}'::jsonb);
 PERFORM assert_eq(preview->>'recipients','5','explicit preview includes waiting');
 outcome:=public.buyer_email_command(actor,oc,'send',draft||jsonb_build_object(
   'previewId',preview->>'previewId','requestId',gen_random_uuid(),'confirmedCount',5,'operational',true));
 PERFORM assert_eq(outcome->>'total','5','send inherits the preview scope');
 SELECT message_id INTO STRICT mid FROM public.email_messages WHERE buyer_email_batch_id=(outcome->>'id')::uuid AND recipient='waiting@example.com';
 PERFORM assert_true((SELECT public.buyer_email_intent_valid_internal(m,now()) FROM public.email_messages m WHERE message_id=mid),'active waiting recipient');
 UPDATE eshop.tickets SET state='storno' WHERE id IN (SELECT ticket FROM eshop.order_product_ticket WHERE "order"=waiting);
 PERFORM assert_false((SELECT public.buyer_email_intent_valid_internal(m,now()) FROM public.email_messages m WHERE message_id=mid),'recheck withdrawn waiting recipient');
 UPDATE eshop.orders SET state='storno' WHERE id=overdue;
 PERFORM assert_false((SELECT public.buyer_email_order_eligible_internal(o,now()) FROM eshop.orders o WHERE id=overdue),'recheck cancelled registration before delivery');
 PERFORM assert_eq((public.buyer_email_audience_internal(oc)->>'recipients')::int,3,'withdrawn and cancelled are excluded');
END $$;
