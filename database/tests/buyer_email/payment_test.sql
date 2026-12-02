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
