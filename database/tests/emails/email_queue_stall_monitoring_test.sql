-- Disposable local database only; the enclosing harness always rolls back.
DO $$
DECLARE token text:=repeat('stall-test-capability-',3); org bigint; v jsonb; state text;
BEGIN
 SELECT id INTO org FROM public.organizations ORDER BY id LIMIT 1;
 IF org IS NULL THEN RAISE EXCEPTION 'local organization fixture required'; END IF;
 INSERT INTO public.festapp_monitoring_credentials(token_hash,expires_at)
 VALUES(encode(extensions.digest(token,'sha256'),'hex'),now()+interval '1 day');
 -- Isolate health observations from unrelated local queue fixtures.
 UPDATE public.email_messages SET workflow_state='cancelled';
 INSERT INTO public.email_messages(id,created_at,target_time,code,organization,message_kind,dedupe_key,input_hash,recipient)
 VALUES(-96534,now()-interval '2 days',now()-interval '1 minute','TEST',org,'custom','stall-fixture',repeat('a',64),'test@example.invalid');
 v:=public.get_festapp_monitoring_health_v1(token);
 IF v->'alerts' ? 'email_backlog' THEN RAISE EXCEPTION 'newly due scheduled mail falsely overdue'; END IF;
 UPDATE public.email_messages SET target_time=now()-interval '6 minutes' WHERE id=-96534;
 FOREACH state IN ARRAY ARRAY['pending','retry_wait','preparing','sending'] LOOP
  UPDATE public.email_messages SET workflow_state=state WHERE id=-96534;
  v:=public.get_festapp_monitoring_health_v1(token);
  IF NOT(v->'alerts' ? 'email_backlog') THEN RAISE EXCEPTION 'stalled % message not detected',state; END IF;
 END LOOP;
 UPDATE public.email_messages SET workflow_state='accepted' WHERE id=-96534;
 v:=public.get_festapp_monitoring_health_v1(token);
 IF v->'alerts' ? 'email_backlog' THEN RAISE EXCEPTION 'accepted mail still reported stalled'; END IF;
 IF has_function_privilege('authenticated','public.get_festapp_monitoring_health_v1(text)','EXECUTE') THEN RAISE EXCEPTION 'authenticated gained capability RPC access'; END IF;
END $$;
-- A delivered test retry resolves only the matching, conclusively rejected send.
DO $$
DECLARE
 token text:=repeat('newsletter-recovery-capability-',2);
 org bigint; un bigint;
 campaign uuid:=gen_random_uuid(); run_id uuid:=gen_random_uuid(); actor uuid:=gen_random_uuid();
 failed uuid:=gen_random_uuid(); replacement uuid:=gen_random_uuid();
 address_digest bytea:=extensions.digest('owner@example.invalid','sha256');
BEGIN
 SELECT id INTO org FROM public.organizations ORDER BY id LIMIT 1;
 INSERT INTO public.units(title,organization) VALUES('Newsletter recovery test',org) RETURNING id INTO un;
 INSERT INTO public.festapp_monitoring_credentials(token_hash,expires_at,registered_at)
 VALUES(encode(extensions.digest(token,'sha256'),'hex'),now()+interval '1 day',now()-interval '10 minutes');
 INSERT INTO public.newsletter_campaigns(id,organization,unit_id,actor,title,form_ids,content_hash,content)
 VALUES(campaign,org,un,actor,'Newsletter recovery test','{}','fixture','{}');
 INSERT INTO public.newsletter_runs(id,campaign_id,actor,content,render_context,expires_at)
 VALUES(run_id,campaign,actor,'{}','{"from":"newsletter@example.invalid"}',now()+interval '1 day');
 INSERT INTO public.email_messages(id,message_id,created_at,target_time,code,organization,
  message_kind,dedupe_key,input_hash,recipient,workflow_state,last_error,accepted_at)
 VALUES
  (-96535,failed,now()-interval '5 minutes',now()-interval '5 minutes','NEWSLETTER',org,'newsletter',
   'newsletter-recovery-failed',repeat('a',64),'owner@example.invalid','dead','provider_access_denied',NULL),
  (-96536,replacement,now()-interval '2 minutes',now()-interval '2 minutes','NEWSLETTER',org,'newsletter',
   'newsletter-recovery-retry',repeat('a',64),'owner@example.invalid','accepted',NULL,now()-interval '2 minutes');
 INSERT INTO public.email_attempts(message_id,lease_token,state,finished_at,error_code)
 VALUES(failed,gen_random_uuid(),'not_accepted',now()-interval '4 minutes','provider_access_denied');
 INSERT INTO public.newsletter_recipients(campaign_id,run_id,email_digest,test,request_id,message_id)
 VALUES(campaign,run_id,address_digest,true,gen_random_uuid(),failed),
  (campaign,run_id,address_digest,true,gen_random_uuid(),replacement);

 IF NOT (public.get_festapp_monitoring_health_v1(token)->'alerts' ? 'email_delivery_failed') THEN
  RAISE EXCEPTION 'provider acceptance alone cleared a failed test';
 END IF;
 UPDATE public.email_messages SET delivered_at=now()-interval '1 minute' WHERE message_id=replacement;
 UPDATE public.newsletter_recipients SET email_digest=extensions.digest('another@example.invalid','sha256')
 WHERE message_id=replacement;
 IF NOT (public.get_festapp_monitoring_health_v1(token)->'alerts' ? 'email_delivery_failed') THEN
  RAISE EXCEPTION 'delivery to another address cleared a failed test';
 END IF;
 UPDATE public.newsletter_recipients SET email_digest=address_digest WHERE message_id=replacement;
 IF public.get_festapp_monitoring_health_v1(token)->'alerts' ? 'email_delivery_failed' THEN
  RAISE EXCEPTION 'confirmed delivery of replacement test did not clear the alert';
 END IF;
 IF NOT EXISTS (SELECT 1 FROM public.email_messages WHERE message_id=failed AND workflow_state='dead') THEN
  RAISE EXCEPTION 'failed test was removed from the delivery journal';
 END IF;
 UPDATE public.email_messages SET workflow_state='unknown' WHERE message_id=failed;
 IF NOT (public.get_festapp_monitoring_health_v1(token)->'alerts' ? 'email_delivery_failed') THEN
  RAISE EXCEPTION 'ambiguous outcome was treated as a confirmed rejection';
 END IF;
END $$;
SET LOCAL ROLE anon;
DO $$ BEGIN
 BEGIN
  PERFORM public.get_festapp_monitoring_health_v1(repeat('invalid-',8));
  RAISE EXCEPTION 'invalid monitoring capability accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 IF public.get_festapp_monitoring_health_v1(repeat('stall-test-capability-',3))->'alerts' IS NULL THEN RAISE EXCEPTION 'valid capability unavailable'; END IF;
END $$;
RESET ROLE;
