-- test-setup: database/tests/helpers/buyer_email_fixture.sql
DO $$
DECLARE f jsonb:=pg_temp.buyer_fixture(); second jsonb:=pg_temp.buyer_fixture();
 actor uuid:=(f->>'actor')::uuid; oc bigint:=(f->>'occasion')::bigint; i integer;
 p jsonb; b jsonb; request jsonb; began timestamptz; blocked_address text;
 draft jsonb:=jsonb_build_object('contentHash',repeat('a',64),'content','{"ciphertext":"fixture"}'::jsonb);
BEGIN
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('festapp.email_wake','scheduled',true);
 UPDATE public.email_capacity SET quota_at=now(),daily_quota=10000,provider_sent_24h=0,shared_account=false;
 FOR i IN 1..500 LOOP
  PERFORM pg_temp.buyer_order(f,'load-fixture-'||i||'@example.invalid','sent',NULL);
 END LOOP;
 began:=clock_timestamp();
 p:=public.buyer_email_command(actor,oc,'preview',draft);
 RAISE NOTICE 'TEST_TIMING {"phase":"buyer-preview-500","ms":%}',round(extract(epoch FROM clock_timestamp()-began)*1000,1);
 PERFORM assert_eq(p->>'recipients','500','full preview');
 request:=draft||jsonb_build_object('previewId',p->'previewId','requestId',gen_random_uuid(),'confirmedCount',500,'operational',true);
 UPDATE public.email_capacity SET provider_sent_24h=7000;
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request); RAISE EXCEPTION 'shared reserve consumed';
 EXCEPTION WHEN SQLSTATE 'PT429' THEN PERFORM assert_eq(SQLERRM,'buyer_email_capacity','shared reserve gate'); END;
 UPDATE public.email_capacity SET provider_sent_24h=0;
 began:=clock_timestamp();
 b:=public.buyer_email_command(actor,oc,'send',request);
 RAISE NOTICE 'TEST_TIMING {"phase":"buyer-enqueue-500","ms":%}',round(extract(epoch FROM clock_timestamp()-began)*1000,1);
 PERFORM assert_eq(b->>'total','500','full batch enqueued after rejected capacity attempt');
 PERFORM pg_temp.buyer_order(f,'overflow@example.invalid','sent',NULL);
 PERFORM assert_eq(public.buyer_email_command(actor,oc,'preview',draft)->>'error','buyer_email_audience_limit','501 addresses reject entire request');
 PERFORM assert_eq((SELECT sum(u.amount)::text FROM public.abuse_budget_usage u WHERE u.scope_id=actor::text
   AND u.rule_key='buyer_email.preview.actor'),'2','oversized preview still consumes inspection budget');

 INSERT INTO eshop.orders(occasion,order_sequence,order_symbol,state,price,currency_code,data)
 SELECT (f->>'other')::bigint,n,public.generate_order_symbol(),'paid',0,'CZK','{"email":"same-buyer@example.invalid"}'
 FROM generate_series(1,5001) n;
 PERFORM assert_eq(public.buyer_email_command(actor,(f->>'other')::bigint,'preview',draft)->>'error',
  'buyer_email_audience_limit','source-order scan is bounded even when addresses repeat');

 actor:=(second->>'actor')::uuid;
 oc:=(second->>'occasion')::bigint;
 PERFORM pg_temp.buyer_order(second,'first-unique@example.invalid','sent',NULL);
 PERFORM pg_temp.buyer_order(second,'budget-exhausted@example.invalid','sent',NULL);
 SELECT address INTO blocked_address FROM (VALUES ('first-unique@example.invalid'),('budget-exhausted@example.invalid')) AS targets(address)
 ORDER BY public.abuse_recipient_key_v1(address) DESC LIMIT 1;
 FOR i IN 1..6 LOOP
  PERFORM public.enqueue_email('custom',jsonb_build_object('organization',second->'org','occasion',oc,'unit',second->'unit'),
    blocked_address,'{}','buyer-budget-fixture-'||i);
 END LOOP;
 p:=public.buyer_email_command(actor,oc,'preview',draft);
 request:=draft||jsonb_build_object('previewId',p->'previewId','requestId',gen_random_uuid(),'confirmedCount',2,'operational',true);
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request); RAISE EXCEPTION 'recipient budget allowed partial batch';
 EXCEPTION WHEN SQLSTATE 'PT429' THEN NULL; END;
 PERFORM assert_eq((SELECT count(*) FROM public.buyer_email_batches z WHERE z.occasion=oc),0::bigint,'admission failure rolled back batch');
 PERFORM assert_eq((SELECT count(*) FROM public.email_messages m WHERE m.occasion=oc AND m.message_kind='buyer_notice'),0::bigint,'admission failure rolled back intents');
 PERFORM assert_eq((SELECT count(*) FROM public.abuse_budget_usage u WHERE u.scope_id=actor::text AND u.rule_key='buyer_email.notice.actor'),0::bigint,'admission failure rolled back budget');
END $$;
