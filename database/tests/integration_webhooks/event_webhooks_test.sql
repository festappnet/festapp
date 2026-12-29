-- test-setup: database/tests/helpers/payment_lifecycle_fixture.sql
CREATE FUNCTION pg_temp.event_fixture() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE x jsonb:=pg_temp.payment_fixture(300);
BEGIN
 UPDATE public.unit_users SET is_editor=true WHERE unit=(SELECT unit FROM public.occasions WHERE id=(x->>'occasion')::bigint) AND "user"=(x->>'actor')::uuid;
 PERFORM public.provision_event_webhook_worker_internal(encode(extensions.digest(convert_to(repeat('k',43),'UTF8'),'sha256'),'hex'));
 PERFORM public.event_webhook_worker_v1(repeat('k',43),'claim');
 RETURN x;
END $$;
CREATE FUNCTION pg_temp.event_create(x jsonb,sid uuid DEFAULT gen_random_uuid(),f bigint DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.create_event_webhook((x->>'occasion')::bigint,gen_random_uuid(),sid,'Accounting','https://receiver.example/hook?token=private',f);
$$;
CREATE FUNCTION pg_temp.event_authorize(c jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.event_webhook_worker_v1(repeat('k',43),'authorize',jsonb_build_object('deliveryId',c->'id','lease',c->'lease','version',c->'version'));
$$;
CREATE FUNCTION pg_temp.event_complete(c jsonb,status integer DEFAULT 200) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.event_webhook_worker_v1(repeat('k',43),'complete',jsonb_build_object('deliveryId',c->'id','lease',c->'lease',
  'state',CASE WHEN status=200 THEN 'succeeded' ELSE 'blocked' END,'httpStatus',status,'errorCategory',CASE WHEN status=200 THEN NULL ELSE 'http' END));
$$;
CREATE FUNCTION pg_temp.event_claim(sid uuid,supports_order_created boolean DEFAULT true) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb;
BEGIN
 -- Isolate this transaction's other fixtures without changing recipient ownership.
 UPDATE public.integration_webhook_subscriptions SET state='paused' WHERE owner='occasion' AND id<>sid AND state='active';
 c:=public.event_webhook_worker_v1(repeat('k',43),'claim',jsonb_build_object('orderCreated',supports_order_created));
 RETURN c;
END $$;
CREATE FUNCTION pg_temp.event_denied(oc bigint) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM assert_true(NOT public.can_manage_event_webhooks(oc),'permission fails closed');
 BEGIN
  PERFORM public.get_event_webhooks(oc); RAISE EXCEPTION 'forbidden read accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
  PERFORM public.create_event_webhook(oc,gen_random_uuid(),gen_random_uuid(),'Test','https://receiver.example');
  RAISE EXCEPTION 'forbidden mutation accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); other jsonb; oc bigint:=(x->>'occasion')::bigint; un bigint;
BEGIN
 SELECT unit INTO un FROM public.occasions WHERE id=oc;
 PERFORM assert_true(public.can_manage_event_webhooks(oc),'event editor with order rights');
 UPDATE public.unit_users SET is_editor=false WHERE unit=un;
 PERFORM pg_temp.event_denied(oc); -- Order editor without event settings rights.
 UPDATE public.unit_users SET is_editor=true WHERE unit=un;
 UPDATE public.occasion_users SET is_editor_order=false,is_editor_order_view=false WHERE occasion=oc;
 PERFORM pg_temp.event_denied(oc); -- Settings editor without order write.
 UPDATE public.occasion_users SET is_editor_order_view=true,is_editor=false,is_editor_view=true WHERE occasion=oc;
 UPDATE public.unit_users SET is_editor=false WHERE unit=un;
 PERFORM pg_temp.event_denied(oc); -- Viewer.
 UPDATE public.unit_users SET is_editor=true WHERE unit=un;
 UPDATE public.occasion_users SET is_editor_order=true,is_editor_order_view=true,is_editor=true WHERE occasion=oc;
 other:=pg_temp.payment_fixture();
 PERFORM set_config('request.jwt.claim.sub',x->>'actor',true);
 PERFORM pg_temp.event_denied((other->>'occasion')::bigint);
 UPDATE public.user_info SET organization=(other->>'organization')::bigint WHERE id=(x->>'actor')::uuid;
 PERFORM pg_temp.event_denied(oc);
 UPDATE public.user_info SET organization=(x->>'organization')::bigint WHERE id=(x->>'actor')::uuid;
 PERFORM set_config('request.jwt.claim.sub','',true);
 PERFORM pg_temp.event_denied(oc);
 PERFORM set_config('request.jwt.claim.sub',x->>'actor',true);
 INSERT INTO public.demo_occasions(occasion,organization,demo_key,fixture_version,bank_account,sort_order,description,reference_at)
 VALUES(oc,(x->>'organization')::bigint,'concert','webhooks',(x->>'bank')::bigint,1,'Demo concert',now());
 PERFORM pg_temp.event_denied(oc);
 DELETE FROM public.demo_occasions WHERE occasion=oc;
 -- Readiness comes only from a recent authenticated worker heartbeat.
 UPDATE public.event_webhook_worker_keys SET last_seen_at=clock_timestamp()-interval '6 minutes';
 PERFORM assert_eq(public.get_event_webhooks(oc)->'ready','false'::jsonb,'stale worker unavailable');
 BEGIN
  PERFORM pg_temp.event_create(x); RAISE EXCEPTION 'offline creation accepted';
 EXCEPTION WHEN SQLSTATE '55000' THEN PERFORM assert_eq(SQLERRM,'webhook delivery unavailable','generic readiness error'); END;
 PERFORM public.event_webhook_worker_v1(repeat('k',43),'claim');
 PERFORM assert_eq(public.get_event_webhooks(oc)->'ready','true'::jsonb,'worker heartbeat restores readiness');
END $$;

DO $$
DECLARE url text;
BEGIN
 FOREACH url IN ARRAY ARRAY['http://receiver.example','https://user:pass@receiver.example','https://receiver.example:8443','https://receiver.example/#fragment',
  'https://127.0.0.1','https://2130706433','https://127.1','https://0x7f000001','https://[::1]','https://localhost','https://a.local','https://a.internal',
  'https://a.123','https://a.0xff','https://%72eceiver.example','https://receiver.example'||chr(92)||'@evil.example','https://příjemce.example',
  'https://receiver.example/'||chr(10),'https://receiver.example/'||repeat('x',2048)] LOOP
  BEGIN PERFORM public.event_webhook_url_host_internal(url); RAISE EXCEPTION 'invalid destination accepted';
  EXCEPTION WHEN invalid_parameter_value THEN PERFORM assert_eq(SQLERRM,'invalid webhook destination','destination errors contain no input'); END;
 END LOOP;
 PERFORM assert_eq(public.event_webhook_url_host_internal('https://RECEIVER.Example:443/path?token=x'),'receiver.example','canonical host');
END $$;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); oc bigint:=(x->>'occasion')::bigint; sid uuid:=gen_random_uuid(); cmd uuid:=gen_random_uuid();
 r jsonb; replay jsonb; rot jsonb; c jsonb; audit_text text; i int; other_actor uuid; login text:=gen_random_uuid()::text;
BEGIN
 r:=public.create_event_webhook(oc,cmd,sid,'Accounting','https://receiver.example/private');
 replay:=public.create_event_webhook(oc,cmd,sid,'Accounting','https://receiver.example/private');
 PERFORM assert_true(r->>'signingSecret' ~ '^whsec_[A-Za-z0-9+/]{43}=$','Standard Webhooks key encoding');
 PERFORM assert_eq(replay->'replayed','true'::jsonb,'create replay');
 PERFORM assert_eq(replay->'signingSecret',r->'signingSecret','same secret on replay');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_audit WHERE subscription=sid),1::bigint,'one command receipt');
 PERFORM public.create_user_for_test(login,login||'@example.invalid'); other_actor:=public.get_user_id(login);
 UPDATE public.user_info SET organization=(x->>'organization')::bigint WHERE id=other_actor;
 INSERT INTO public.unit_users(unit,"user",is_editor) SELECT unit,other_actor,true FROM public.occasions WHERE id=oc;
 INSERT INTO public.occasion_users(occasion,"user",is_editor_order,is_editor_order_view) VALUES(oc,other_actor,true,true);
 PERFORM set_config('request.jwt.claim.sub',other_actor::text,true);
 BEGIN PERFORM public.create_event_webhook(oc,cmd,sid,'Accounting','https://receiver.example/private'); RAISE EXCEPTION 'another actor replayed receipt';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 PERFORM set_config('request.jwt.claim.sub',x->>'actor',true);
 BEGIN PERFORM public.create_event_webhook(oc,cmd,sid,'Changed','https://receiver.example/private'); RAISE EXCEPTION 'changed receipt accepted';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 BEGIN PERFORM public.set_event_webhook_state(oc,gen_random_uuid(),sid,99,'paused'); RAISE EXCEPTION 'version conflict accepted';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN PERFORM assert_eq(SQLERRM,'webhook version changed','exact version error'); END;
 cmd:=gen_random_uuid();
 rot:=public.rotate_event_webhook_secret(oc,cmd,sid,1);
 PERFORM assert_eq(public.rotate_event_webhook_secret(oc,cmd,sid,1)->'signingSecret',rot->'signingSecret','rotation replay');
 PERFORM assert_true(rot->>'signingSecret'<>r->>'signingSecret','rotation makes new key');
 BEGIN PERFORM public.rotate_event_webhook_secret(oc,gen_random_uuid(),sid,2); RAISE EXCEPTION 'overlapping rotation accepted';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN PERFORM assert_eq(SQLERRM,'webhook secret rotation in progress','overlap conflict'); END;
 BEGIN PERFORM public.create_event_webhook(oc,(SELECT command FROM public.integration_webhook_audit WHERE subscription=sid AND action='created'),sid,'Accounting','https://receiver.example/private');
  RAISE EXCEPTION 'stale secret receipt accepted'; EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 r:=public.test_event_webhook(oc,gen_random_uuid(),sid);
 BEGIN PERFORM public.test_event_webhook(oc,gen_random_uuid(),sid); RAISE EXCEPTION 'two outstanding tests accepted';
 EXCEPTION WHEN program_limit_exceeded THEN NULL; END;
 c:=pg_temp.event_claim(sid);
 PERFORM assert_eq((c->>'id')::uuid,(r->>'deliveryId')::uuid,'synthetic test claim');
 PERFORM assert_eq(c->'keys',NULL::jsonb,'claim reveals no keys');
 PERFORM assert_eq((SELECT attempts FROM public.integration_webhook_deliveries WHERE id=(c->>'id')::uuid),0,'claim is not an attempt');
 r:=pg_temp.event_authorize(c);
 PERFORM assert_eq(jsonb_array_length(r->'keys'),2,'rotation overlap signs both keys');
 PERFORM assert_eq(pg_temp.event_authorize(c)->'attempt','1'::jsonb,'authorize once per lease');
 PERFORM pg_temp.event_complete(c);
 PERFORM assert_eq(public.get_event_webhook_activity(oc,sid)#>>'{deliveries,0,type}','test','activity type');
 FOR i IN 1..9 LOOP PERFORM pg_temp.event_create(x); END LOOP;
 BEGIN PERFORM pg_temp.event_create(x); RAISE EXCEPTION 'eleventh subscription accepted'; EXCEPTION WHEN program_limit_exceeded THEN NULL; END;
 SELECT string_agg(detail::text,'') INTO audit_text FROM public.integration_webhook_audit WHERE occasion=oc;
 PERFORM assert_true(position('whsec_' IN audit_text)=0 AND position('https://' IN audit_text)=0,'audit excludes credentials');
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE owner='occasion'
  AND (position('whsec_' IN row_to_json(integration_webhook_subscriptions)::text)>0 OR position('https://' IN row_to_json(integration_webhook_subscriptions)::text)>0)),'tables exclude credentials');
 cmd:=gen_random_uuid();
 PERFORM public.delete_event_webhook(oc,cmd,sid,2);
 PERFORM assert_eq(public.delete_event_webhook(oc,cmd,sid,2)->'replayed','true'::jsonb,'delete command replay');
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM vault.secrets WHERE name='event_webhook:'||sid),'delete removes secret immediately');
END $$;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); oc bigint:=(x->>'occasion')::bigint; sid uuid:=(pg_temp.event_create(x)#>>'{webhook,id}')::uuid;
 grant_id uuid:=gen_random_uuid(); original text; c jsonb; r jsonb; deletion_hash text; deletion_id uuid;
BEGIN
 UPDATE eshop.orders SET data=coalesce(data,'{}')||'{"name":"Buyer","surname":"Private","email":"buyer@example.invalid","phone":"123","fields":[{"answer":"private"}]}' WHERE id=(x->>'order')::bigint;
 PERFORM pg_temp.payment_pair(x,300);
 SELECT body INTO original FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint;
 PERFORM assert_eq(original::jsonb#>'{data,customer}','{"name":null,"surname":null,"email":null,"phone":null}'::jsonb,'occasion-only receipt stores no contacts');
 c:=pg_temp.event_claim(sid); PERFORM pg_temp.event_authorize(c); PERFORM pg_temp.event_complete(c);
 INSERT INTO public.integration_webhook_subscriptions(id,actor,organization,occasion,unit,form,binding,expires_at,event_types)
 SELECT grant_id,(x->>'actor')::uuid,organization,id,unit,(x->>'form')::bigint,repeat('a',64),clock_timestamp()+interval '1 day',ARRAY['net.festapp.order.payment_received.v1']
 FROM public.occasions WHERE id=oc;
 PERFORM pg_temp.payment_pair(x,700);
 SELECT body INTO original FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint AND pending_recipients @> ARRAY[pg_temp.webhook_route(grant_id)];
 PERFORM assert_eq(original::jsonb#>>'{data,customer,email}','buyer@example.invalid','OAuth snapshot unchanged');
 c:=pg_temp.event_claim(sid);
 PERFORM assert_eq((c->>'body')::jsonb#>'{data,customer}','{"name":null,"surname":null,"email":null,"phone":null}'::jsonb,'shared receipt redacts event delivery');
 PERFORM assert_true(position('buyer@example.invalid' IN (c->>'body'))=0,'no contacts delivered');
 PERFORM pg_temp.event_authorize(c); PERFORM pg_temp.event_complete(c);
 r:=public.integration_webhook_api_v1(oc,(x->>'organization')::bigint,NULL,repeat('a',64),'claim_typed',jsonb_build_object('subscriptionId',grant_id));
 PERFORM assert_eq(r->>'body',original,'OAuth body is byte-for-byte unchanged');
 PERFORM assert_eq(public.event_webhook_worker_v1(repeat('k',43),'authorize',jsonb_build_object('deliveryId',r->'id','lease',r->'lease','version',r->'version')),'{"authorized":false}'::jsonb,'worker cannot authorize grant delivery');
 PERFORM assert_eq(public.event_webhook_worker_v1(repeat('k',43),'complete',jsonb_build_object('deliveryId',r->'id','lease',r->'lease','state','succeeded','httpStatus',200)),'{"completed":false}'::jsonb,'worker cannot complete grant delivery');
 PERFORM assert_eq(jsonb_array_length(public.integration_webhook_api_v1(oc,(x->>'organization')::bigint,NULL,repeat('a',64),'list')->'subscriptions'),1,'OAuth list excludes occasion rows');
 BEGIN PERFORM public.integration_webhook_api_v1(oc,(x->>'organization')::bigint,NULL,repeat('a',64),'claim_typed',jsonb_build_object('subscriptionId',sid));
  RAISE EXCEPTION 'OAuth accessed occasion subscription'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 -- Late cash is still an actual incoming payment with only the event recipient.
 UPDATE public.integration_webhook_subscriptions SET state='paused' WHERE id=grant_id;
 UPDATE eshop.payment_info SET deadline=now()-interval '1 day',deposit_deadline=now()-interval '1 hour' WHERE id=(x->>'payment')::bigint;
 PERFORM public.write_cash_movement_internal(10,'CZK',(SELECT unit FROM public.occasions WHERE id=oc),NULL,now(),NULL,(x->>'payment')::bigint,'correction',NULL);
 c:=pg_temp.event_claim(sid);
 PERFORM assert_eq((c->>'body')::jsonb#>>'{data,method}','cash','cash writer');
 PERFORM assert_eq((c->>'body')::jsonb#>'{data,late}','true'::jsonb,'late payment');
 PERFORM pg_temp.event_authorize(c); PERFORM pg_temp.event_complete(c);
 -- Subscription is event-owned even when its creator loses membership and account.
 DELETE FROM public.occasion_users WHERE occasion=oc AND "user"=(x->>'actor')::uuid;
 PERFORM pg_temp.payment_pair(x,10);
 c:=pg_temp.event_claim(sid); PERFORM assert_eq(pg_temp.event_authorize(c)->'authorized','true'::jsonb,'removed creator still delivers'); PERFORM pg_temp.event_complete(c);
 deletion_hash:=encode(extensions.digest(gen_random_uuid()::text,'sha256'),'hex');
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 r:=public.create_account_deletion_request((x->>'actor')::uuid,(x->>'organization')::bigint,deletion_hash,clock_timestamp()+interval '24 hours','b***@example.invalid');
 deletion_id:=(r->>'requestId')::uuid;
 PERFORM public.set_account_deletion_email_state(deletion_id,true);
 PERFORM public.claim_account_deletion(deletion_hash);
 PERFORM public.cleanup_account_deletion_domain(deletion_id);
 DELETE FROM auth.users WHERE id=(x->>'actor')::uuid;
 PERFORM assert_true(EXISTS(SELECT 1 FROM public.integration_webhook_audit
  WHERE subscription=sid AND action='created' AND actor IS NULL AND actor_reference ~ '^[a-f0-9]{64}$'),
  'account erasure clears the live actor but retains the event-scoped audit reference');
 PERFORM set_config('request.jwt.claim.sub','',true);
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 PERFORM pg_temp.payment_pair(x,10);
 c:=pg_temp.event_claim(sid); PERFORM assert_eq(pg_temp.event_authorize(c)->'authorized','true'::jsonb,'deleted creator still delivers'); PERFORM pg_temp.event_complete(c);
END $$;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); oc bigint:=(x->>'occasion')::bigint; sid uuid:=(pg_temp.event_create(x)#>>'{webhook,id}')::uuid;
 c jsonb; r jsonb; worker_key uuid;
BEGIN
 PERFORM pg_temp.payment_pair(x,300); c:=pg_temp.event_claim(sid);
 PERFORM public.set_event_webhook_state(oc,gen_random_uuid(),sid,1,'paused');
 PERFORM assert_eq(pg_temp.event_authorize(c),' {"authorized":false}'::jsonb,'pause withholds');
 PERFORM assert_eq((SELECT attempts FROM public.integration_webhook_deliveries WHERE id=(c->>'id')::uuid),0,'withheld consumes no attempt');
 PERFORM pg_temp.payment_pair(x,1);
 PERFORM assert_eq((public.get_event_webhooks(oc)#>>'{webhooks,0,queued}')::int,1,'paused receipts stay queued');
 PERFORM public.set_event_webhook_state(oc,gen_random_uuid(),sid,2,'active'); c:=pg_temp.event_claim(sid);
 PERFORM public.rotate_event_webhook_secret(oc,gen_random_uuid(),sid,3);
 PERFORM assert_eq(pg_temp.event_authorize(c),'{"authorized":false}'::jsonb,'rotation withholds');
 c:=pg_temp.event_claim(sid); PERFORM pg_temp.event_authorize(c);
 PERFORM public.set_event_webhook_state(oc,gen_random_uuid(),sid,4,'paused');
 PERFORM assert_eq(pg_temp.event_complete(c)->'completed','true'::jsonb,'completion permitted after authorized pause');
 PERFORM public.set_event_webhook_state(oc,gen_random_uuid(),sid,5,'active');
 PERFORM pg_temp.payment_pair(x,10); c:=pg_temp.event_claim(sid);
 UPDATE public.integration_webhook_deliveries SET lease_until=clock_timestamp()-interval '1 second' WHERE id=(c->>'id')::uuid;
 PERFORM assert_eq(pg_temp.event_authorize(c),'{"authorized":false}'::jsonb,'expired lease rejected');
 r:=pg_temp.event_claim(sid); PERFORM assert_true(r->'lease'<>c->'lease','expired lease reclaimed');
 PERFORM pg_temp.event_authorize(r); PERFORM pg_temp.event_complete(r,410);
 PERFORM assert_eq((SELECT state FROM public.integration_webhook_subscriptions WHERE id=sid),'disabled','410 disables');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_audit WHERE subscription=sid AND action='disabled_by_receiver' AND actor IS NULL),1::bigint,'410 audit');
 PERFORM public.set_event_webhook_state(oc,gen_random_uuid(),sid,7,'active');
 PERFORM pg_temp.payment_pair(x,10); c:=pg_temp.event_claim(sid);
 PERFORM public.delete_event_webhook(oc,gen_random_uuid(),sid,8);
 PERFORM assert_eq(pg_temp.event_authorize(c),'{"authorized":false}'::jsonb,'delete withholds');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=sid AND state IN ('pending','leased')),0::bigint,'delete blocks queue');
 BEGIN PERFORM public.event_webhook_worker_v1(repeat('x',43),'claim'); RAISE EXCEPTION 'wrong key accepted';
 EXCEPTION WHEN insufficient_privilege THEN PERFORM assert_eq(SQLERRM,'webhook worker unavailable','generic key denial'); END;
 SELECT k.key_id INTO worker_key FROM public.event_webhook_worker_keys k WHERE key_hash=encode(extensions.digest(convert_to(repeat('k',43),'UTF8'),'sha256'),'hex');
 PERFORM public.revoke_event_webhook_worker_internal(worker_key);
 BEGIN PERFORM public.event_webhook_worker_v1(repeat('k',43),'claim'); RAISE EXCEPTION 'revoked key accepted'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 -- Restore a different key for later cases (hashes cannot resurrect revoked identities).
 UPDATE public.event_webhook_worker_keys SET revoked_at=NULL WHERE key_id=worker_key;
END $$;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); other jsonb:=pg_temp.payment_fixture(); oc bigint:=(x->>'occasion')::bigint;
 sid uuid; whole_id uuid; c jsonb; form2 bigint; orphan uuid; result jsonb; copy_id bigint; command uuid:=gen_random_uuid();
BEGIN
 PERFORM set_config('request.jwt.claim.sub',x->>'actor',true);
 BEGIN PERFORM pg_temp.event_create(x,gen_random_uuid(),(other->>'form')::bigint); RAISE EXCEPTION 'cross-tenant form accepted';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 INSERT INTO public.forms(occasion,title,link) VALUES(oc,'Other form','other-'||gen_random_uuid()) RETURNING id INTO form2;
 sid:=(pg_temp.event_create(x,gen_random_uuid(),form2)#>>'{webhook,id}')::uuid;
 whole_id:=(pg_temp.event_create(x)#>>'{webhook,id}')::uuid;
 PERFORM pg_temp.payment_pair(x,300);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE pending_recipients @> ARRAY[pg_temp.webhook_route(sid)]),0::bigint,'form routing isolated');
 UPDATE public.forms SET title=NULL WHERE id=form2;
 PERFORM assert_eq((SELECT v->>'formTitle' FROM jsonb_array_elements(public.get_event_webhooks(oc)->'webhooks') v WHERE v->>'id'=sid::text),'#'||form2,'untitled form stays distinguishable from all forms');
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM jsonb_array_elements(public.get_event_webhooks(oc)->'forms') v WHERE v->>'title' IS NULL),'every form choice has a label');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE pending_recipients @> ARRAY[pg_temp.webhook_route(whole_id)]),1::bigint,'event-wide route');
 PERFORM pg_temp.payment_pair(other,1);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE occasion=(other->>'occasion')::bigint AND pending_recipients @> ARRAY[pg_temp.webhook_route(whole_id)]),0::bigint,'tenant routing isolated');
 UPDATE public.integration_webhook_subscriptions SET state='paused' WHERE id=whole_id;
 PERFORM assert_eq((SELECT (v->>'queued')::int FROM jsonb_array_elements(public.get_event_webhooks(oc)->'webhooks') v WHERE v->>'id'=whole_id::text),1,'unmaterialized paused receipt counted');
 PERFORM public.set_event_webhook_state(oc,gen_random_uuid(),whole_id,1,'active');
 c:=pg_temp.event_claim(whole_id);
 UPDATE eshop.orders SET form=form2 WHERE id=(x->>'order')::bigint;
 PERFORM assert_eq(pg_temp.event_authorize(c),'{"authorized":false}'::jsonb,'moved order blocked');
 UPDATE eshop.orders SET form=NULL WHERE id=(x->>'order')::bigint;
 UPDATE eshop.orders SET data=jsonb_build_object('name',repeat('x',1000000),'email','legacy@example.invalid') WHERE id=(x->>'order')::bigint;
 PERFORM pg_temp.payment_pair(x,10);
 c:=pg_temp.event_claim(whole_id);
 PERFORM assert_eq((c->>'body')::jsonb#>'{data,formId}','null'::jsonb,'no-form payment delivered');
 PERFORM assert_eq((c->>'body')::jsonb#>'{data,customer}','{"name":null,"surname":null,"email":null,"phone":null}'::jsonb,'oversized legacy contacts not stored');
 PERFORM pg_temp.event_authorize(c); PERFORM pg_temp.event_complete(c);
 PERFORM pg_temp.payment_pair(x,10);
 UPDATE public.integration_webhook_events SET created_at=clock_timestamp()-interval '8 days' WHERE pending_recipients @> ARRAY[pg_temp.webhook_route(whole_id)];
 PERFORM public.purge_integration_webhooks_internal();
 PERFORM assert_true(EXISTS(SELECT 1 FROM public.integration_webhook_deliveries WHERE subscription=whole_id AND state='exhausted' AND error_category='expired'),'expired unmaterialized receipt retained as diagnostic');
 -- Cascaded forms never broaden an event filter; orphan secrets await bounded purge.
 SELECT vault_secret INTO orphan FROM public.integration_webhook_subscriptions WHERE id=sid;
 DELETE FROM public.forms WHERE id=form2;
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE id=sid),'form cascade removes subscription');
 PERFORM public.purge_integration_webhooks_internal();
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM vault.secrets WHERE id=orphan),'purge removes form orphan');
 PERFORM public.delete_event_webhook(oc,gen_random_uuid(),whole_id,2);
 UPDATE public.integration_webhook_subscriptions SET expires_at=clock_timestamp()-interval '31 days' WHERE id=whole_id;
 UPDATE public.integration_webhook_audit SET at=clock_timestamp()-interval '3 years' WHERE subscription=whole_id;
 PERFORM public.purge_integration_webhooks_internal();
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE id=whole_id),'deleted row purged');
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.integration_webhook_audit WHERE subscription=whole_id),'old audit purged');
 -- Exercise the real event copy owner with an active subscription on the source.
 sid:=(pg_temp.event_create(x)#>>'{webhook,id}')::uuid;
 result:=public.start_occasion_lifecycle((SELECT unit FROM public.occasions WHERE id=oc),(x->>'organization')::bigint,oc,'copy',command);
 copy_id:=(result#>>'{data,occasionId}')::bigint;
 PERFORM assert_true(copy_id IS NOT NULL,'occasion copy succeeds');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_subscriptions WHERE occasion=copy_id),0::bigint,'copy has no subscriptions');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_audit WHERE occasion=copy_id),0::bigint,'copy has no audit');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE occasion=copy_id),0::bigint,'copy has no payment receipts');
 DELETE FROM public.occasion_users WHERE occasion=copy_id AND "user"=(x->>'actor')::uuid;
 INSERT INTO public.occasion_users(occasion,"user",is_editor_order,is_editor_order_view,is_editor) VALUES(copy_id,(x->>'actor')::uuid,true,true,true);
 sid:=(pg_temp.event_create(jsonb_set(x,'{occasion}',to_jsonb(copy_id)))#>>'{webhook,id}')::uuid;
 SELECT vault_secret INTO orphan FROM public.integration_webhook_subscriptions WHERE id=sid;
 result:=public.start_occasion_lifecycle((SELECT unit FROM public.occasions WHERE id=oc),(x->>'organization')::bigint,copy_id,'delete',gen_random_uuid());
 PERFORM assert_eq(result->>'code','200','empty occasion deleted by lifecycle owner');
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE id=sid),'occasion deletion cascades');
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_audit WHERE occasion=copy_id),0::bigint,'occasion audit cascades');
 PERFORM public.purge_integration_webhooks_internal();
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM vault.secrets WHERE id=orphan),'purge removes occasion orphan');
END $$;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); oc bigint:=(x->>'occasion')::bigint; sid uuid:=(pg_temp.event_create(x)#>>'{webhook,id}')::uuid;
 c jsonb; cmd uuid:=gen_random_uuid(); r jsonb; i int;
BEGIN
 r:=public.test_event_webhook(oc,cmd,sid);
 PERFORM assert_eq(public.test_event_webhook(oc,cmd,sid)->'deliveryId',r->'deliveryId','test command replay');
 c:=pg_temp.event_claim(sid); PERFORM pg_temp.event_authorize(c); PERFORM pg_temp.event_complete(c);
 FOR i IN 2..10 LOOP
  PERFORM public.test_event_webhook(oc,gen_random_uuid(),sid);
  c:=pg_temp.event_claim(sid); PERFORM pg_temp.event_authorize(c); PERFORM pg_temp.event_complete(c);
 END LOOP;
 BEGIN PERFORM public.test_event_webhook(oc,gen_random_uuid(),sid); RAISE EXCEPTION 'hourly cap exceeded'; EXCEPTION WHEN program_limit_exceeded THEN NULL; END;
 UPDATE public.integration_webhook_audit SET at=clock_timestamp()-interval '2 hours' WHERE subscription=sid;
 FOR i IN 1..16 LOOP
  UPDATE public.integration_webhook_audit SET at=clock_timestamp()-interval '2 hours' WHERE subscription=sid;
  PERFORM public.test_event_webhook(oc,gen_random_uuid(),sid);
  c:=pg_temp.event_claim(sid); PERFORM pg_temp.event_authorize(c); PERFORM pg_temp.event_complete(c);
 END LOOP;
 r:=public.get_event_webhook_activity(oc,sid);
 PERFORM assert_eq(jsonb_array_length(r->'deliveries'),25,'activity page size');
 PERFORM assert_true(r->'next'<>'null'::jsonb,'activity cursor');
 r:=public.get_event_webhook_activity(oc,sid,r->'next');
 PERFORM assert_eq(jsonb_array_length(r->'deliveries'),1,'keyset next page');
 PERFORM assert_eq(r->'changes','[]'::jsonb,'changes only first page');
END $$;

DO $$
BEGIN
 PERFORM assert_true(NOT has_table_privilege('anon','public.event_webhook_worker_keys','SELECT'),'worker key table private');
 PERFORM assert_true(NOT has_table_privilege('authenticated','public.integration_webhook_audit','SELECT'),'audit table private');
 PERFORM assert_true(NOT has_function_privilege('anon','public.get_event_webhooks(bigint)','EXECUTE'),'admin RPC denies anon');
 PERFORM assert_true(NOT has_function_privilege('authenticated','public.provision_event_webhook_worker_internal(text)','EXECUTE'),'provision postgres only');
END $$;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); sid uuid:=(pg_temp.event_create(x)#>>'{webhook,id}')::uuid; c jsonb;
BEGIN
 PERFORM pg_temp.payment_pair(x,300);
 c:=pg_temp.event_claim(sid);
 PERFORM assert_eq((c->>'body')::jsonb#>>'{data,remaining}','700.00','occasion-only deposit');
 PERFORM pg_temp.event_authorize(c); PERFORM pg_temp.event_complete(c);
 PERFORM pg_temp.payment_pair(x,700);
 c:=pg_temp.event_claim(sid);
 PERFORM assert_eq((c->>'body')::jsonb#>'{data,fullyPaid}','true'::jsonb,'occasion-only balance');
 PERFORM pg_temp.event_authorize(c); PERFORM pg_temp.event_complete(c);
 UPDATE eshop.payment_info SET deadline=now()-interval '1 day',deposit_deadline=now()-interval '1 hour' WHERE id=(x->>'payment')::bigint;
 PERFORM pg_temp.payment_pair(x,10);
 c:=pg_temp.event_claim(sid);
 PERFORM assert_eq((c->>'body')::jsonb#>'{data,late}','true'::jsonb,'occasion-only late bank payment');
 PERFORM pg_temp.event_authorize(c); PERFORM pg_temp.event_complete(c);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint),3::bigint,'each incoming payment has its own receipt');
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.integration_webhook_events WHERE order_id=(x->>'order')::bigint
  AND body::jsonb#>'{data,customer}'<>'{"name":null,"surname":null,"email":null,"phone":null}'::jsonb),'occasion-only receipts always omit contacts');
END $$;

SET LOCAL ROLE anon;
DO $$ BEGIN
 BEGIN PERFORM public.get_event_webhooks(1); RAISE EXCEPTION 'anon accessed admin RPC'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN PERFORM public.event_webhook_worker_v1(repeat('x',43),'claim'); RAISE EXCEPTION 'anon worker accepted wrong key';
 EXCEPTION WHEN insufficient_privilege THEN PERFORM assert_eq(SQLERRM,'webhook worker unavailable','anonymous key denial is generic'); END;
END $$;
RESET ROLE;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); oc bigint:=(x->>'occasion')::bigint; sid uuid:=gen_random_uuid(); cmd uuid:=gen_random_uuid();
 c jsonb; r jsonb;
BEGIN
 r:=public.create_event_webhook(oc,cmd,sid,'Audit','https://receiver.example/secret');
 UPDATE public.integration_webhook_audit SET at=clock_timestamp()-interval '16 minutes' WHERE occasion=oc AND command=cmd;
 BEGIN PERFORM public.create_event_webhook(oc,cmd,sid,'Audit','https://receiver.example/secret'); RAISE EXCEPTION 'expired secret replay accepted';
 EXCEPTION WHEN invalid_parameter_value THEN PERFORM assert_eq(SQLERRM,'webhook command expired','expired receipt generic error'); END;
 BEGIN PERFORM public.event_webhook_vault_internal('read',gen_random_uuid(),NULL,NULL); RAISE EXCEPTION 'missing vault secret accepted';
 EXCEPTION WHEN SQLSTATE '55000' THEN PERFORM assert_eq(SQLERRM,'webhook delivery unavailable','Vault exceptions scrubbed'); END;
 -- A mismatched stored organization is not routable, even with an active lease.
 PERFORM pg_temp.payment_pair(x,300); c:=pg_temp.event_claim(sid);
 UPDATE public.integration_webhook_subscriptions SET organization=organization+1000000000 WHERE id=sid;
 PERFORM assert_eq(pg_temp.event_authorize(c),'{"authorized":false}'::jsonb,'scope mismatch withholds');
 UPDATE public.integration_webhook_subscriptions SET organization=(x->>'organization')::bigint WHERE id=sid;
 PERFORM pg_temp.payment_pair(x,10); c:=pg_temp.event_claim(sid);
 UPDATE public.integration_webhook_events SET created_at=clock_timestamp()-interval '8 days' WHERE id=(c->>'eventId')::uuid;
 PERFORM assert_eq(pg_temp.event_authorize(c),'{"authorized":false}'::jsonb,'body expiry withholds');
 PERFORM assert_eq((SELECT state FROM public.integration_webhook_deliveries WHERE id=(c->>'id')::uuid),'exhausted','expired body exhausted');
 PERFORM pg_temp.payment_pair(x,10); c:=pg_temp.event_claim(sid);
 UPDATE public.integration_webhook_deliveries SET attempts=16 WHERE id=(c->>'id')::uuid;
 PERFORM assert_eq(pg_temp.event_authorize(c),'{"authorized":false}'::jsonb,'attempt cap withholds');
 PERFORM pg_temp.payment_pair(x,10); c:=pg_temp.event_claim(sid);
 UPDATE public.integration_webhook_deliveries SET first_attempt_at=clock_timestamp()-interval '73 hours' WHERE id=(c->>'id')::uuid;
 PERFORM assert_eq(pg_temp.event_authorize(c),'{"authorized":false}'::jsonb,'attempt lifetime withholds');
END $$;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); y jsonb; broken uuid; healthy uuid; c jsonb;
BEGIN
 -- An unreadable secret or a stale queue uses only its own turn.
 UPDATE public.integration_webhook_subscriptions SET state='paused' WHERE owner='occasion' AND state='active';
 broken:=(pg_temp.event_create(x)#>>'{webhook,id}')::uuid; y:=pg_temp.event_fixture(); PERFORM pg_temp.payment_pair(x,300);
 healthy:=(pg_temp.event_create(y)#>>'{webhook,id}')::uuid; PERFORM pg_temp.payment_pair(y,300);
 DELETE FROM vault.secrets WHERE name='event_webhook:'||broken;
 UPDATE public.integration_webhook_subscriptions SET last_served_at=clock_timestamp()-interval '1 hour' WHERE id=healthy;
 PERFORM assert_eq(public.event_webhook_worker_v1(repeat('k',43),'claim'),'{"skipped":true}'::jsonb,'unreadable secret is skipped');
 PERFORM assert_true((SELECT state='pending' AND attempts=0 AND next_due>clock_timestamp() AND error_category='destination'
  FROM public.integration_webhook_deliveries WHERE subscription=broken),'unreadable secret keeps the receipt for a later try');
 c:=public.event_webhook_worker_v1(repeat('k',43),'claim');
 PERFORM assert_true(EXISTS(SELECT 1 FROM public.integration_webhook_deliveries WHERE id=(c->>'id')::uuid AND subscription=healthy),'other events are still served');
 PERFORM pg_temp.event_authorize(c); PERFORM pg_temp.event_complete(c);
 PERFORM pg_temp.payment_pair(y,1); PERFORM pg_temp.payment_pair(y,1);
 c:=public.event_webhook_worker_v1(repeat('k',43),'claim');
 UPDATE public.integration_webhook_deliveries SET lease_until=clock_timestamp()-interval '1 second',first_attempt_at=clock_timestamp()-interval '73 hours' WHERE id=(c->>'id')::uuid;
 PERFORM assert_eq(public.event_webhook_worker_v1(repeat('k',43),'claim'),'{"skipped":true}'::jsonb,'expired delivery does not end the worker round');
 c:=public.event_webhook_worker_v1(repeat('k',43),'claim');
 PERFORM assert_true(c ? 'id','next receipt follows immediately');
 PERFORM assert_true((pg_temp.event_authorize(c)->>'now')::timestamptz>clock_timestamp()-interval '5 seconds','authorization reports the database clock');
 PERFORM assert_eq(public.event_webhook_worker_v1(repeat('k',43),'complete',jsonb_build_object('deliveryId',c->'id','lease',c->'lease','state','pending','httpStatus',503,'errorCategory','http',
  'retryInMs',10000,'nextDue','2000-01-01T00:00:00Z'))->'completed','true'::jsonb,'relative retry delay accepted');
 PERFORM assert_true((SELECT state='pending' AND next_due BETWEEN clock_timestamp()+interval '5 seconds' AND clock_timestamp()+interval '10 seconds' AND http_status=503
  FROM public.integration_webhook_deliveries WHERE id=(c->>'id')::uuid),'retry is scheduled on the database clock');
 PERFORM public.set_event_webhook_state((y->>'occasion')::bigint,gen_random_uuid(),healthy,1,'paused');
 BEGIN PERFORM public.test_event_webhook((y->>'occasion')::bigint,gen_random_uuid(),healthy); RAISE EXCEPTION 'paused webhook accepted a test';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL; END;
END $$;

DO $$
DECLARE second_key uuid; replacement uuid; h text:=encode(extensions.digest(gen_random_uuid()::text,'sha256'),'hex');
BEGIN
 second_key:=public.provision_event_webhook_worker_internal(encode(extensions.digest(gen_random_uuid()::text,'sha256'),'hex'));
 BEGIN PERFORM public.provision_event_webhook_worker_internal(h); RAISE EXCEPTION 'third active worker key accepted';
 EXCEPTION WHEN program_limit_exceeded THEN NULL; END;
 PERFORM public.revoke_event_webhook_worker_internal(second_key);
 replacement:=public.provision_event_webhook_worker_internal(h);
 PERFORM assert_true(replacement IS NOT NULL,'revocation frees worker key slot');
 PERFORM public.revoke_event_webhook_worker_internal(replacement);
END $$;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); oc bigint:=(x->>'occasion')::bigint; org bigint:=(x->>'organization')::bigint;
 legacy uuid:=gen_random_uuid(); event_hook uuid:=gen_random_uuid(); payment_hook uuid:=gen_random_uuid();
 target_order bigint; f bigint:=(x->>'form')::bigint; form_key uuid; c jsonb; checkout jsonb;
 event_type constant text:='net.festapp.order.created.v1';
BEGIN
 BEGIN
  PERFORM public.create_event_webhook_v2(oc,gen_random_uuid(),event_hook,'Orders','https://receiver.example',f,ARRAY[event_type,event_type]);
  RAISE EXCEPTION 'duplicate event types accepted';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 UPDATE public.event_webhook_worker_keys SET order_created_seen_at=NULL;
 BEGIN
  PERFORM public.create_event_webhook_v2(oc,gen_random_uuid(),event_hook,'Orders','https://receiver.example',f,ARRAY[event_type]);
  RAISE EXCEPTION 'order creation enabled without a compatible worker';
 EXCEPTION WHEN SQLSTATE '55000' THEN NULL; END;
 PERFORM public.event_webhook_worker_v1(repeat('k',43),'claim','{"orderCreated":true}');
 PERFORM assert_eq(public.create_event_webhook_v2(oc,gen_random_uuid(),event_hook,'Orders','https://receiver.example',f,
  ARRAY[event_type])#>'{webhook,eventTypes}',to_jsonb(ARRAY[event_type]),'selected event type returned');
 PERFORM pg_temp.event_create(x,payment_hook);
 PERFORM public.test_event_webhook(oc,gen_random_uuid(),payment_hook);
 INSERT INTO public.integration_webhook_subscriptions(id,actor,organization,occasion,unit,binding,expires_at)
 SELECT legacy,(x->>'actor')::uuid,org,oc,unit,repeat('b',64),clock_timestamp()+interval '1 day' FROM public.occasions WHERE id=oc;
 WITH backlog AS (
  INSERT INTO public.integration_webhook_events(organization,occasion,event_type,body)
  SELECT org,oc,'net.festapp.webhook.test.v1','{}' FROM generate_series(1,100000)
  RETURNING id
 )
 INSERT INTO public.integration_webhook_deliveries(subscription,event) SELECT legacy,id FROM backlog;
 SELECT key INTO form_key FROM public.forms WHERE id=f;
 SET LOCAL ROLE authenticated;
 checkout:=public.create_ticket_order_client_sync_v1(jsonb_build_object(
  'form',form_key,'email','buyer@example.invalid','ticket',jsonb_build_array(
   jsonb_build_object('fields',jsonb_build_array(jsonb_build_object('product_type',(x->>'product')::bigint))))),
  gen_random_uuid(),gen_random_uuid());
 RESET ROLE;
 PERFORM assert_eq(checkout->>'status','applied','checkout commits with saturated legacy backlog');
 target_order:=(checkout#>>'{data,order,id}')::bigint;
 PERFORM assert_true(EXISTS(SELECT 1 FROM public.integration_webhook_events e
  WHERE e.pending_recipients @> ARRAY[pg_temp.webhook_route(legacy),pg_temp.webhook_route(event_hook)]
   AND cardinality(e.pending_recipients)=2 AND e.order_id=target_order AND e.event_type='net.festapp.order.created.v1'
   AND e.body::jsonb#>>'{data,customer,email}'='buyer@example.invalid'),
  'only subscribed destinations get the order, legacy snapshot retains its contract');
 PERFORM assert_eq(pg_temp.event_claim(event_hook,false),'{}'::jsonb,'old worker cannot claim order webhook');
 c:=pg_temp.event_claim(event_hook);
 PERFORM assert_eq((c->>'body')::jsonb->'data',jsonb_build_object('orderId',target_order,'occasionId',oc,'formId',f),
  'worker sees only order identifiers even when legacy destination receives contacts');
 PERFORM assert_eq(pg_temp.event_authorize(c)->'authorized','true'::jsonb,'claim authorizes for sending');
 PERFORM assert_eq(pg_temp.event_complete(c)->'completed','true'::jsonb,'worker completes order delivery');
 PERFORM assert_eq(public.get_event_webhook_activity(oc,event_hook)#>>'{deliveries,0,type}','orderCreated','history identifies the order event');
END $$;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); oc bigint:=(x->>'occasion')::bigint; sid uuid:=gen_random_uuid(); replacement uuid:=gen_random_uuid();
BEGIN
 PERFORM pg_temp.event_create(x,sid);
 INSERT INTO public.integration_webhook_audit(occasion,subscription,action)
 SELECT oc,sid,'tested' FROM generate_series(1,100);
 PERFORM public.delete_event_webhook(oc,gen_random_uuid(),sid,1);
 PERFORM pg_temp.event_create(x,replacement);
 BEGIN
  PERFORM public.test_event_webhook(oc,gen_random_uuid(),replacement);
  RAISE EXCEPTION 'a replacement subscription reset the event test budget';
 EXCEPTION WHEN program_limit_exceeded THEN NULL; END;
END $$;

DO $$
DECLARE x jsonb:=pg_temp.event_fixture(); oc bigint:=(x->>'occasion')::bigint; oid bigint:=(x->>'order')::bigint;
 tid bigint:=(x->>'ticket')::bigint; f bigint:=(x->>'form')::bigint; other_form bigint; sid uuid:=gen_random_uuid();
 cancelled constant text:='net.festapp.order.cancelled.v1'; admitted constant text:='net.festapp.ticket.checked_in.v1';
 caps jsonb:=jsonb_build_object('eventTypes',public.event_webhook_types_internal());
 settings jsonb; c jsonb; retry jsonb; body jsonb; cmd uuid:=gen_random_uuid(); bad text[];
BEGIN
 UPDATE public.integration_webhook_subscriptions SET state='paused' WHERE owner='occasion' AND state='active';
 PERFORM assert_true(NOT has_function_privilege('authenticated','public.emit_admission_webhook_internal(bigint,bigint)','EXECUTE'),'private producer');
 PERFORM assert_true(NOT (public.get_event_webhooks(oc)->'supportedEventTypes' ? admitted),'legacy worker does not advertise check-in');
 BEGIN
  PERFORM public.create_event_webhook_v2(oc,gen_random_uuid(),sid,'Admissions','https://receiver.example',f,ARRAY[admitted]);
  RAISE EXCEPTION 'incompatible destination accepted';
 EXCEPTION WHEN SQLSTATE '55000' THEN NULL; END;
 PERFORM public.event_webhook_worker_v1(repeat('k',43),'claim',caps);
 settings:=public.get_event_webhooks(oc);
 PERFORM assert_eq(settings->'supportedEventTypes',caps->'eventTypes','new worker enables full catalog');
 PERFORM assert_true(EXISTS(SELECT 1 FROM jsonb_array_elements(settings->'eventCatalog') e
  WHERE e->>'id'=cancelled AND e#>>'{labels,cs}'='Storno objednávky'),'localized catalog');
 FOREACH bad SLICE 1 IN ARRAY ARRAY[['*'],['net.festapp.webhook.test.v1'],['unknown'],[NULL]]::text[][] LOOP
  BEGIN
   PERFORM public.create_event_webhook_v2(oc,gen_random_uuid(),sid,'Admissions','https://receiver.example',f,bad);
   RAISE EXCEPTION 'unsupported type accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 END LOOP;
 PERFORM public.create_event_webhook_v2(oc,gen_random_uuid(),sid,'Admissions','https://receiver.example',f,ARRAY[admitted,cancelled]);
 INSERT INTO public.forms(occasion,title,link) VALUES(oc,'Other form',gen_random_uuid()::text) RETURNING id INTO other_form;
 PERFORM public.create_event_webhook_v2(oc,gen_random_uuid(),gen_random_uuid(),'Other form','https://receiver.example',other_form,ARRAY[admitted,cancelled]);
 PERFORM pg_temp.event_create(x);
 PERFORM public.update_ticket_to_used_ws(tid);
 BEGIN
  PERFORM public.scanner_admit_ticket_internal(tid); RAISE EXCEPTION 'duplicate admission accepted';
 EXCEPTION WHEN raise_exception THEN PERFORM assert_eq(SQLERRM,'already_used','duplicate scan refused'); END;
 PERFORM assert_eq((SELECT pending_recipients FROM public.integration_webhook_events WHERE order_id=oid AND event_type=admitted),
  ARRAY[pg_temp.webhook_route(sid)],'only explicit same-form route');
 PERFORM assert_eq(public.event_webhook_worker_v1(repeat('k',43),'claim','{"orderCreated":true}'),'{}'::jsonb,'old worker leaves the new delivery intact');
 c:=public.event_webhook_worker_v1(repeat('k',43),'claim',caps);
 body:=(c->>'body')::jsonb;
 PERFORM assert_eq(body->>'subject','tickets/'||tid,'admission ticket subject');
 PERFORM assert_eq(body->'data',jsonb_build_object('orderId',oid,'occasionId',oc,'formId',f,'ticketId',tid),'no ticket symbols or contact data');
 PERFORM pg_temp.event_authorize(c);
 PERFORM public.event_webhook_worker_v1(repeat('k',43),'complete',jsonb_build_object('deliveryId',c->'id','lease',c->'lease',
  'state','pending','retryInMs',5000,'httpStatus',503,'errorCategory','http'));
 UPDATE public.integration_webhook_deliveries SET next_due=clock_timestamp()-interval '1 second' WHERE id=(c->>'id')::uuid;
 retry:=public.event_webhook_worker_v1(repeat('k',43),'claim',caps);
 PERFORM assert_eq(retry->'id',c->'id','retry keeps delivery identity');
 PERFORM assert_eq(retry->'body',c->'body','retry keeps exact snapshot');
 PERFORM pg_temp.event_authorize(retry);
 PERFORM pg_temp.event_complete(retry);
 PERFORM public.update_ticket_to_unused_ws(tid);
 PERFORM public.update_ticket_to_used_ws(tid);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=oid AND event_type=admitted),2::bigint,'readmission is a distinct event');
 c:=public.event_webhook_worker_v1(repeat('k',43),'claim',caps);
 PERFORM pg_temp.event_authorize(c);
 PERFORM pg_temp.event_complete(c);
 PERFORM public.update_ticket_to_unused_ws(tid);
 PERFORM public.storno_order_client_sync_v1(oid,cmd);
 PERFORM public.storno_order_client_sync_v1(oid,cmd);
 PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=oid AND event_type=cancelled),1::bigint,'one cancellation on replay');
 c:=public.event_webhook_worker_v1(repeat('k',43),'claim',caps);
 body:=(c->>'body')::jsonb;
 PERFORM assert_eq(body->>'subject','orders/'||oid,'cancellation order subject');
 PERFORM assert_eq(body->'data',jsonb_build_object('orderId',oid,'occasionId',oc,'formId',f),'minimal cancellation snapshot');
 PERFORM assert_eq(public.get_event_webhook_activity(oc,sid)#>>'{deliveries,0,eventType}',cancelled,'typed activity');
 PERFORM pg_temp.event_authorize(c);
 PERFORM pg_temp.event_complete(c);
 UPDATE public.event_webhook_worker_keys SET advertised_at=clock_timestamp()-interval '6 minutes';
 PERFORM assert_true(NOT (public.get_event_webhooks(oc)->'supportedEventTypes' ? admitted),'legacy heartbeat cannot keep stale capability alive');
 PERFORM assert_eq(public.event_webhook_dto_internal(sid)->'deliveryReady','false'::jsonb,'no compatible worker for this subscription');
 BEGIN
  PERFORM public.test_event_webhook(oc,gen_random_uuid(),sid);
  RAISE EXCEPTION 'synthetic test queued without a compatible worker';
 EXCEPTION WHEN SQLSTATE '55000' THEN NULL; END;
 PERFORM public.event_webhook_worker_v1(repeat('k',43),'claim',caps);
 PERFORM assert_eq(public.event_webhook_dto_internal(sid)->'deliveryReady','true'::jsonb,'compatible worker recovered');
 PERFORM public.test_event_webhook(oc,gen_random_uuid(),sid);
 c:=public.event_webhook_worker_v1(repeat('k',43),'claim',caps);
 PERFORM assert_eq((c->>'body')::jsonb->>'type','net.festapp.webhook.test.v1','synthetic test remains separate');
 PERFORM pg_temp.event_authorize(c);
 PERFORM pg_temp.event_complete(c);
END $$;

DO $$
DECLARE x jsonb; oc bigint; oid bigint; conn uuid; transition text; sid uuid;
BEGIN
 FOREACH transition IN ARRAY ARRAY['expired','storno'] LOOP
  x:=pg_temp.event_fixture(); oc:=(x->>'occasion')::bigint; oid:=(x->>'order')::bigint; sid:=gen_random_uuid();
  INSERT INTO eshop.stripe_connections(organization_id,unit_id,account_id,livemode,state)
  SELECT organization,unit,'acct_'||replace(gen_random_uuid()::text,'-',''),true,'connected'
  FROM public.occasions WHERE id=oc RETURNING id INTO conn;
  UPDATE eshop.payment_info SET payment_method='stripe',stripe_connection_id=conn,bank_account=NULL,
   variable_symbol=NULL,creditor_reference=NULL,deposit_amount=NULL WHERE id=(x->>'payment')::bigint;
  PERFORM public.create_event_webhook_v2(oc,gen_random_uuid(),sid,'Cancelled orders','https://receiver.example',NULL,ARRAY['net.festapp.order.cancelled.v1']);
  PERFORM public.cancel_online_order_admission_internal(oid,transition);
  PERFORM public.cancel_online_order_admission_internal(oid,transition);
  PERFORM assert_eq((SELECT count(*) FROM public.integration_webhook_events WHERE order_id=oid AND event_type='net.festapp.order.cancelled.v1'
   AND pending_recipients=ARRAY[pg_temp.webhook_route(sid)]),CASE WHEN transition='storno' THEN 1 ELSE 0 END::bigint,'only full online cancellation emits once');
 END LOOP;
END $$;
