DO $$ DECLARE u uuid;old_token uuid:=gen_random_uuid();new_token uuid:=gen_random_uuid();r jsonb;r2 jsonb;BEGIN
 PERFORM create_user_for_test('email_atomic','atomic@example.invalid');u:=get_user_id('email_atomic');
 INSERT INTO public.user_reset_token("user",token,created_at) VALUES(u,old_token,now());
 BEGIN
  PERFORM public.enqueue_account_email('reset_token',jsonb_build_object('user_id',u,'token',new_token),'{"organization":1}','invalid-recipient','{"v":"1"}',repeat('a',64),'atomic-rollback','RESET_PASSWORD',now()+interval '1 hour');
  RAISE EXCEPTION 'invalid enqueue succeeded';
 EXCEPTION WHEN invalid_parameter_value THEN IF SQLERRM<>'invalid_email_contact' THEN RAISE;END IF;END;
 PERFORM assert_eq((SELECT token::text FROM public.user_reset_token WHERE "user"=u),old_token::text,'failed enqueue rolls back proof rotation');
 r:=public.enqueue_account_email('reset_token',jsonb_build_object('user_id',u,'token',new_token),'{"organization":1}','atomic@example.invalid','{"v":"1"}',repeat('a',64),'atomic-first','RESET_PASSWORD',now()+interval '1 hour');
 UPDATE public.email_messages SET workflow_state='unknown' WHERE message_id=(r->>'message_id')::uuid;
 r2:=public.enqueue_account_email('reset_token',jsonb_build_object('user_id',u,'token',gen_random_uuid()),'{"organization":1}','atomic@example.invalid','{"v":"1"}',repeat('b',64),'old-client-timeout-next-window','RESET_PASSWORD',now()+interval '1 hour');
 PERFORM assert_eq(r->>'message_id',r2->>'message_id','old client retry joins unresolved message across request windows');
 PERFORM assert_eq((SELECT token::text FROM public.user_reset_token WHERE "user"=u),new_token::text,'unknown send does not invalidate original proof');

 -- The older queue deadline can outlive the 30-minute reset proof.
 UPDATE public.email_messages
 SET workflow_state='accepted', accepted_at=now(), delivered_at=now()
 WHERE message_id=(r->>'message_id')::uuid;
 UPDATE public.user_reset_token SET created_at=now()-interval '31 minutes' WHERE "user"=u;
 new_token:=gen_random_uuid();
 r2:=public.enqueue_account_email('reset_token',jsonb_build_object('user_id',u,'token',new_token),
   '{"organization":1}','atomic@example.invalid','{"v":"1"}',repeat('c',64),'after-proof-expiry','RESET_PASSWORD',now()+interval '1 hour');
 PERFORM assert_true(r2->>'message_id'<>r->>'message_id','an expired proof does not block a new request');
 PERFORM assert_true(public.check_password_reset_token_v1(new_token,1),'freshly enqueued reset link is usable');
 PERFORM assert_true((SELECT expires_at<=statement_timestamp()+interval '30 minutes'
   FROM public.email_messages WHERE message_id=(r2->>'message_id')::uuid),'delivery expires with its reset proof');

 UPDATE public.email_messages SET workflow_state='accepted', accepted_at=now()
 WHERE message_id=(r2->>'message_id')::uuid;
 r:=public.enqueue_account_email('reset_token',jsonb_build_object('user_id',u,'token',gen_random_uuid()),
   '{"organization":1}','atomic@example.invalid','{"v":"1"}',repeat('d',64),'awaiting-delivery','RESET_PASSWORD',now()+interval '1 hour');
 PERFORM assert_eq(r->>'message_id',r2->>'message_id','retry keeps the valid proof while delivery is pending');
 PERFORM assert_true(public.check_password_reset_token_v1(new_token,1),'delivery retry keeps the original link usable');

 UPDATE public.email_messages SET delivered_at=now() WHERE message_id=(r2->>'message_id')::uuid;
 new_token:=gen_random_uuid();
 r:=public.enqueue_account_email('reset_token',jsonb_build_object('user_id',u,'token',new_token),
   '{"organization":1}','atomic@example.invalid','{"v":"1"}',repeat('e',64),'after-confirmed-delivery','RESET_PASSWORD',now()+interval '1 hour');
 PERFORM assert_true(r->>'message_id'<>r2->>'message_id','a distinct request after confirmed delivery sends a fresh message');
 PERFORM assert_true(public.check_password_reset_token_v1(new_token,1),'the replacement link is usable');
 PERFORM assert_true(NOT has_function_privilege('authenticated','public.enqueue_account_email(text,jsonb,jsonb,text,jsonb,text,text,text,timestamptz)','EXECUTE'),'account atomic producer remains internal');
END $$;
