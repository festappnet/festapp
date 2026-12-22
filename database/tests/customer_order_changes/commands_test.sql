-- test-setup: database/tests/helpers/payment_lifecycle_fixture.sql
-- Actual read scope, challenge queue, preview, receipt and support request.
DO $$
DECLARE x jsonb:=pg_temp.payment_fixture(); oid bigint:=(x->>'order')::bigint; fid bigint:=(x->>'form')::bigint; oc bigint:=(x->>'occasion')::bigint;
 read_token text:=repeat('a',64); write_token text:=repeat('b',64); cmd uuid:=extensions.gen_random_uuid(); result jsonb;
 preview jsonb; payload jsonb:='{"reason":"Cannot attend"}'; request uuid; data_before jsonb; expected_at timestamptz;
BEGIN
 UPDATE public.occasions SET features=features||'[{"code":"customer_self_service","is_enabled":true}]' WHERE id=oc;
 INSERT INTO public.notification_center_organizations(organization) VALUES((x->>'organization')::bigint);
 PERFORM public.save_customer_order_policy_internal(fid,jsonb_build_object('cancel',jsonb_build_object('enabled',true,'allowed_until',now()+interval '1 day','mode','approval_required','reason_required',true,'refund_mode','manual')));
 PERFORM public.issue_order_overview_internal(oid,jsonb_build_object('tokenHash',encode(extensions.digest(read_token,'sha256'),'hex'),'contentHash',repeat('a',64),'sealed','{}'::jsonb),extensions.gen_random_uuid());
 SELECT data INTO data_before FROM eshop.orders WHERE id=oid;
 PERFORM set_config('request.jwt.claim.sub','',true);PERFORM set_config('request.jwt.claim.role','service_role',true);
 SET LOCAL ROLE service_role;
 result:=public.customer_order_change_gateway('challenge_context',read_token,oid,'cancel',payload);
 PERFORM assert_eq(result->>'recipient',(x->>'link')||'@example.invalid','recipient comes from stored order');
 result:=public.customer_order_change_gateway('challenge',read_token,oid,'cancel',payload,NULL,NULL,
  jsonb_build_object('tokenHash',encode(extensions.digest(write_token,'sha256'),'hex'),'contentHash',repeat('b',64),'source','{}'::jsonb,'email','{}'::jsonb),repeat('a',64));
 PERFORM assert_eq(result->>'code','202','challenge enqueues confirmation');
 preview:=public.customer_order_change_gateway('preview',write_token,NULL,'cancel',payload,cmd);
 PERFORM assert_eq(preview->>'effect','request_cancel','approval mode is a request');
 result:=public.customer_order_change_gateway('command',write_token,NULL,'cancel',payload,cmd,preview->>'fingerprint');
 PERFORM assert_eq(result->>'code','200','customer request commits');
 result:=public.customer_order_change_gateway('command',write_token,NULL,'cancel',payload,cmd,preview->>'fingerprint');
 PERFORM assert_eq(result->>'code','200','same identity replays committed result');
 BEGIN PERFORM public.customer_order_change_gateway('command',write_token,NULL,'cancel',payload,cmd,repeat('f',64));RAISE EXCEPTION 'changed command bytes replayed';EXCEPTION WHEN invalid_parameter_value THEN NULL;END;
 BEGIN PERFORM public.customer_order_change_gateway('command',read_token,oid,'cancel',payload,extensions.gen_random_uuid(),preview->>'fingerprint');RAISE EXCEPTION 'read capability performed write';EXCEPTION WHEN insufficient_privilege THEN NULL;END;
 RESET ROLE;
 PERFORM assert_eq((SELECT count(*) FROM eshop.customer_order_change_events WHERE order_id=oid),1::bigint,'retry has one audit');
 PERFORM assert_eq((SELECT count(*) FROM public.email_messages WHERE dedupe_key='customer-change:'||cmd),1::bigint,'retry has one update email intent');
 PERFORM assert_eq((SELECT state FROM eshop.orders WHERE id=oid),'ordered','request does not cancel order');
 PERFORM assert_eq((SELECT data FROM eshop.orders WHERE id=oid),data_before,'request cannot edit submitted answers');
 SELECT id INTO STRICT request FROM eshop.customer_order_change_requests WHERE order_id=oid;
 PERFORM assert_true(EXISTS(SELECT 1 FROM public.notification_center_events WHERE kind='customer_order_request' AND occasion=oc),'request reaches notification center');
 PERFORM set_config('request.jwt.claim.sub',x->>'actor',true);PERFORM set_config('request.jwt.claim.role','authenticated',true);
 cmd:=extensions.gen_random_uuid();SELECT updated_at INTO expected_at FROM eshop.customer_order_change_requests WHERE id=request;
 SET LOCAL ROLE authenticated;
 result:=public.command_customer_order_request(request,'reject',cmd,expected_at,'Please contact us');
 RESET ROLE;
 PERFORM assert_eq((SELECT status FROM eshop.customer_order_change_requests WHERE id=request),'rejected','staff rejection recorded');
 PERFORM assert_eq((SELECT state FROM eshop.orders WHERE id=oid),'ordered','rejection preserves order');
END $$;

DO $$
DECLARE x jsonb:=pg_temp.payment_fixture(); oid bigint:=(x->>'order')::bigint;
 fid bigint:=(x->>'form')::bigint; occ bigint:=(x->>'occasion')::bigint; org bigint:=(x->>'organization')::bigint;
 token text:=repeat('e',64); cmd uuid:=gen_random_uuid(); blocked uuid:=gen_random_uuid(); delivery jsonb;
 address text:=(x->>'link')||'@example.invalid'; recipient_key text; payload jsonb:='{"reason":"Cannot attend"}';
 neutral jsonb:='{"code":200,"state":"unavailable"}'; msg public.email_messages; permit jsonb; claim jsonb;
 expiry_cmd uuid:=gen_random_uuid(); expiry_msg public.email_messages; incident uuid;
BEGIN
 PERFORM set_config('festapp.email_wake','scheduled',true);
 UPDATE public.occasions SET features=features||'[{"code":"customer_self_service","is_enabled":true}]' WHERE id=occ;
 INSERT INTO public.notification_center_organizations(organization,initialized_at) VALUES(org,now()-interval '1 hour');
 PERFORM public.save_customer_order_policy_internal(fid,jsonb_build_object('cancel',jsonb_build_object(
  'enabled',true,'allowed_until',now()+interval '1 day','mode','approval_required','reason_required',false,'refund_mode','manual')));
 PERFORM public.issue_order_overview_internal(oid,jsonb_build_object('tokenHash',encode(extensions.digest(token,'sha256'),'hex'),
  'contentHash',repeat('a',64),'sealed','{}'::jsonb),gen_random_uuid());
 recipient_key:=public.abuse_recipient_key_v1(address);
 PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.ordinary',(SELECT unit FROM public.occasions WHERE id=occ),org),
  jsonb_build_object('recipient',recipient_key,'unit',(SELECT unit FROM public.occasions WHERE id=occ),'organization',org),
  '{"email.ordinary.recipient.burst":6,"email.ordinary.unit.day":0,"email.ordinary.organization.day":0}');
 PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.send.ordinary',NULL,NULL),
  jsonb_build_object('recipient',recipient_key),'{"email.send.ordinary.recipient.burst":6}');
 PERFORM set_config('request.jwt.claim.sub','',true);
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 delivery:=jsonb_build_object('tokenHash',repeat('b',64),'contentHash',repeat('c',64),'source','{}'::jsonb,'email','{}'::jsonb,'recipient',address);
 PERFORM assert_eq(public.customer_order_change_gateway('challenge',token,oid,'cancel',payload,cmd,NULL,delivery,repeat('7',64)),
  '{"code":202}'::jsonb,'challenge HTTP envelope is neutral with ordinary capacity full');
 PERFORM assert_eq(public.customer_order_change_gateway('challenge',token,oid,'cancel',payload,cmd,NULL,delivery,repeat('7',64)),
  '{"code":202}'::jsonb,'same command replays');
 SELECT * INTO STRICT msg FROM public.email_messages WHERE order_id=oid AND code='CUSTOMER_ORDER_CHANGE';
 PERFORM assert_eq(msg.admission_class,'ordinary','challenge remains in the ordinary queue');
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',token,oid,NULL,'{}',cmd)->>'state','queued','authorized state sees canonical queue');
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',token,oid+1,NULL,'{}',cmd),neutral,'foreign order indistinguishable');
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',repeat('f',64),oid,NULL,'{}',cmd),neutral,'invalid token indistinguishable');
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',token,oid,NULL,'{}',gen_random_uuid()),neutral,'unknown attempt indistinguishable');
 DELETE FROM eshop.customer_order_change_attempts WHERE order_id=oid;
 PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.customer_change',NULL,NULL),
  jsonb_build_object('recipient',recipient_key),'{"email.customer_change.recipient.burst":1}');
 PERFORM assert_eq(public.customer_order_change_gateway('challenge',token,oid,'cancel',payload,blocked,NULL,
  delivery||'{"tokenHash":"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"}',repeat('f',64)),
  '{"code":202}'::jsonb,'own recipient limit keeps neutral 202');
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',token,oid,NULL,'{}',blocked)->>'state','not_queued','authorized rejection is visible');
 PERFORM assert_false(EXISTS(SELECT 1 FROM eshop.customer_order_change_attempts WHERE order_id=oid),'rejected enqueue rolls back accepted challenge budget');
 PERFORM assert_eq((SELECT count(*) FROM public.email_messages WHERE order_id=oid AND code='CUSTOMER_ORDER_CHANGE'),1::bigint,'rejected outcome cannot synthesize a message');
 UPDATE public.email_messages SET target_time=now()+interval '1 day' WHERE id<>msg.id AND workflow_state IN ('pending','retry_wait');
 UPDATE public.email_capacity SET paused=false,shared_account=false,daily_quota=100,provider_sent_24h=0,max_rate=100,
  rate_factor=1,max_sending=2,max_preparing=2,quota_at=now(),next_send_at=now(),circuit_until=NULL,provider_outage_streak=0,probe_until=NULL;
 claim:=public.claim_email();
 PERFORM assert_eq(claim->>'message_id',msg.message_id::text,'worker claims the actual challenge');
 permit:=public.begin_email_send((claim->>'attempt_id')::uuid,(claim->>'lease_token')::uuid);
 PERFORM assert_eq(permit->>'disposition','send','ordinary send limit does not block the genuine challenge');
 PERFORM public.finish_email_attempt((claim->>'attempt_id')::uuid,(claim->>'lease_token')::uuid,'unknown',NULL,'timeout');
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',token,oid,NULL,'{}',cmd)->>'state','unknown',
  'started send retains uncertainty without provider evidence');
 PERFORM public.record_email_event(jsonb_build_object('key','challenge-accepted-fixture','provider_id','challenge-provider-fixture',
  'attempt_id',claim->>'attempt_id','recipient',address,'type','send','time',now()));
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',token,oid,NULL,'{}',cmd)->>'state','accepted','acceptance still has no delivery proof');
 PERFORM public.record_email_event(jsonb_build_object('key','challenge-delivery-fixture','provider_id','challenge-provider-fixture',
  'recipient',address,'type','delivery','time',now()));
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',token,oid,NULL,'{}',cmd)->>'state','delivered','delivery requires provider event');
 UPDATE public.email_messages SET expires_at=now()-interval '1 second' WHERE id=msg.id;
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',token,oid,NULL,'{}',cmd)->>'state',
  'link_expired','delivery after the expiry boundary cannot validate the link');
 PERFORM assert_true((SELECT delivered_at>expires_at FROM public.email_messages WHERE id=msg.id),
  'late delivery remains visible independently of the link deadline');
 UPDATE public.email_capacity SET circuit_until=NULL,probe_until=NULL,provider_outage_streak=0;
 DELETE FROM public.abuse_budget_usage WHERE rule_key LIKE 'email.customer_change.recipient.%'
  AND scope_id=recipient_key;
 PERFORM public.customer_order_change_gateway('challenge',token,oid,'cancel',payload,expiry_cmd,NULL,
  delivery||'{"tokenHash":"8888888888888888888888888888888888888888888888888888888888888888"}',repeat('9',64));
 SELECT m.* INTO STRICT expiry_msg FROM public.email_messages m JOIN eshop.customer_order_change_delivery_results d USING(message_id)
 WHERE d.command_id=expiry_cmd;
 UPDATE public.email_capacity SET next_send_at=now();
 claim:=public.claim_email();
 PERFORM assert_eq(claim->>'message_id',expiry_msg.message_id::text,'worker claims the second challenge');
 UPDATE public.email_capacity SET paused=true;
 PERFORM assert_eq(public.begin_email_send((claim->>'attempt_id')::uuid,(claim->>'lease_token')::uuid)->>'disposition',
  'deferred','pause remains a provider boundary');
 PERFORM public.notification_center_email_internal(expiry_msg.message_id,expiry_msg.expires_at-interval '4 minutes');
 SELECT id INTO STRICT incident FROM public.notification_center_events
  WHERE source_key='email:'||expiry_msg.message_id;
 UPDATE public.email_capacity SET paused=false,next_send_at=expiry_msg.expires_at+interval '1 minute';
 PERFORM public.claim_email();
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',token,oid,NULL,'{}',expiry_cmd)->>'state',
  'expired','known next permit beyond validity expires the queued challenge');
 PERFORM assert_eq((SELECT data->>'reason' FROM public.notification_center_events WHERE id=incident),
  'capacity_expired','expiry updates the existing incident');
 PERFORM assert_eq((SELECT count(*) FROM public.notification_center_events WHERE source_key='email:'||expiry_msg.message_id),
  1::bigint,'one incident for the deferred challenge');
 PERFORM public.claim_email();
 PERFORM assert_false(EXISTS(SELECT 1 FROM public.email_attempts WHERE message_id=expiry_msg.message_id AND began_at IS NOT NULL),
  'expired challenge never reached provider');
 DELETE FROM eshop.customer_order_change_attempts WHERE order_id=oid;
 DELETE FROM public.abuse_budget_usage WHERE rule_key LIKE 'email.customer_change.recipient.%'
  AND scope_id=recipient_key;
 expiry_cmd:=gen_random_uuid();
 PERFORM public.customer_order_change_gateway('challenge',token,oid,'cancel',payload,expiry_cmd,NULL,
  delivery||'{"tokenHash":"5555555555555555555555555555555555555555555555555555555555555555"}',repeat('5',64));
 UPDATE public.email_capacity SET next_send_at=now();
 claim:=public.claim_email();
 UPDATE eshop.orders SET data=data||'{"email":"new-contact@example.invalid"}' WHERE id=oid;
 PERFORM assert_eq(public.begin_email_send((claim->>'attempt_id')::uuid,(claim->>'lease_token')::uuid)->>'disposition',
  'cancelled','changed contact invalidates the prepared challenge at the send fence');
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',token,oid,NULL,'{}',expiry_cmd)->>'state',
  'failed','changed contact has a terminal result');
 DELETE FROM eshop.customer_order_change_attempts WHERE order_id=oid;
 DELETE FROM public.abuse_budget_usage WHERE rule_key LIKE 'email.customer_change.recipient.%'
  AND scope_id=recipient_key;
 UPDATE eshop.customer_order_change_delivery_results SET created_at=now()-interval '2 minutes' WHERE order_id=oid;
 UPDATE eshop.orders SET data=data||jsonb_build_object('email',address) WHERE id=oid;
 UPDATE public.abuse_policy_rules SET base_limit=1 WHERE rule_key='email.send.customer_change.recipient.day';
 expiry_cmd:=gen_random_uuid();
 PERFORM public.customer_order_change_gateway('challenge',token,oid,'cancel',payload,expiry_cmd,NULL,
  delivery||'{"tokenHash":"4444444444444444444444444444444444444444444444444444444444444444"}',repeat('4',64));
 UPDATE public.email_capacity SET next_send_at=now();
 claim:=public.claim_email();
 PERFORM assert_eq(public.begin_email_send((claim->>'attempt_id')::uuid,(claim->>'lease_token')::uuid)->>'disposition',
  'cancelled','challenge send budget expires a link before the daily budget next opens');
 PERFORM assert_eq((SELECT last_error FROM public.email_messages WHERE message_id=(claim->>'message_id')::uuid),
  'recipient_expired','recipient expiry reason belongs to the queue');
 SET LOCAL ROLE service_role;
 PERFORM assert_true(jsonb_typeof(public.order_email_current_issues(oid))='array','existing service reader can project challenge issues');
 RESET ROLE;
 UPDATE eshop.waitlist_capabilities SET revoked_at=now() WHERE order_id=oid AND kind='order_view';
 PERFORM assert_eq(public.customer_order_change_gateway('challenge_status',token,oid,NULL,'{}',blocked),neutral,'revoked parent indistinguishable');
END $$;
