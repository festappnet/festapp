BEGIN;
DO $$
DECLARE org bigint; un bigint; sender uuid; reader uuid:=gen_random_uuid(); colleague uuid:=gen_random_uuid();
 box1 uuid:=gen_random_uuid(); box2 uuid:=gen_random_uuid(); item1 uuid:=gen_random_uuid(); item2 uuid:=gen_random_uuid();
 seen_item uuid:=gen_random_uuid(); later uuid:=gen_random_uuid(); old_item uuid:=gen_random_uuid();
 q public.email_messages; inbound jsonb; received jsonb; token uuid:=gen_random_uuid(); attempt uuid:=gen_random_uuid(); cutoff timestamptz:=statement_timestamp(); claims jsonb; sess uuid:=gen_random_uuid();
BEGIN
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('festapp.email_wake','scheduled',true);
 INSERT INTO public.organizations(title) VALUES('Digest fixture') RETURNING id INTO org;
 INSERT INTO public.units(title,organization) VALUES('Digest unit',org) RETURNING id INTO un;
 INSERT INTO public.unit_legal_profiles(unit_id,revision,status,reviewed_organization_id,reviewed_at)
  VALUES(un,1,'verified',org,now());
 INSERT INTO public.organizer_email_senders(unit_id,address,verified_at)
  VALUES(un,'info@digest.invalid',now()) RETURNING id INTO sender;
 INSERT INTO public.organizer_email_sender_defaults(unit_id,order_sender_id) VALUES(un,sender);
 INSERT INTO auth.users(id,email) VALUES(reader,public.format_auth_email(org,'reader@example.invalid')),
  (colleague,public.format_auth_email(org,'other@example.invalid'));
 INSERT INTO public.user_info(id,organization,email_readonly) VALUES(reader,org,'reader@example.invalid'),
  (colleague,org,'other@example.invalid');
 INSERT INTO auth.sessions(id,user_id,aal) VALUES(sess,reader,'aal1');
 claims:=jsonb_build_object('role','authenticated','session_id',sess,'sub',reader,'aal','aal1','exp',extract(epoch FROM now())::bigint+3600);
 PERFORM set_config('request.jwt.claims',claims::text,true);
 PERFORM set_config('request.jwt.claim.sub',reader::text,true);
 INSERT INTO mail.webmail_settings(organization,enabled,receive) VALUES(org,true,true);
 INSERT INTO mail.webmail_domains(organization,domain,receive) VALUES(org,'digest.invalid',true);
 INSERT INTO mail.webmail_boxes(id,organization,name) VALUES(box1,org,'One'),(box2,org,'Two');
 INSERT INTO mail.webmail_addresses(organization,address,mailbox,is_primary) VALUES
  (org,'one@digest.invalid',box1,true),(org,'two@digest.invalid',box2,true);
 INSERT INTO mail.webmail_members(mailbox,actor,notify) VALUES(box1,reader,false),(box2,reader,false),(box1,colleague,true);
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,content) VALUES
  (box1,old_item,old_item,'received','inbox','{"archivedSource":true}'),
  (box1,item1,item1,'received','inbox','{"subject":"PRIVATE"}'),
  (box1,seen_item,seen_item,'received','inbox','{}'),(box2,item2,item2,'received','inbox','{}'),
  (box1,later,later,'received','inbox','{}');
 PERFORM public.webmail_digest_receive_internal(box1,old_item);
 IF EXISTS(SELECT FROM mail.webmail_digest_items WHERE organization=org) THEN RAISE EXCEPTION 'inactive capture'; END IF;
 INSERT INTO mail.webmail_digest_config(organization,started_at,unit_id,sender_id,mail_origin)
  VALUES(org,cutoff-interval '5 days',un,sender,'https://mail.digest.invalid');
 IF public.webmail('context')#>'{mailboxes,0,unreadDigest}' IS DISTINCT FROM 'true'::jsonb
  THEN RAISE EXCEPTION 'existing user default'; END IF;
 PERFORM public.webmail_digest_receive_internal(box1,item1);
 PERFORM public.webmail_digest_receive_internal(box2,item2);
 PERFORM public.webmail_digest_receive_internal(box1,seen_item);
 PERFORM public.webmail_digest_receive_internal(box1,later);
 PERFORM public.webmail('update',jsonb_build_object('mailboxId',box1,'ids',ARRAY[seen_item],'read',true));
 UPDATE mail.webmail_digest_items SET received_at=cutoff-interval '48 hours'+interval '1 second' WHERE organization=org;
 UPDATE mail.webmail_digest_profiles SET due_at=cutoff WHERE organization=org;
 IF public.enqueue_webmail_digests_internal(10)<>0 THEN RAISE EXCEPTION 'sent too early'; END IF;
 UPDATE mail.webmail_digest_items SET received_at=cutoff-interval '48 hours' WHERE actor=reader AND item<>later;
 UPDATE mail.webmail_digest_profiles SET due_at=cutoff WHERE actor=reader;
 IF public.enqueue_webmail_digests_internal(10)<>1 THEN RAISE EXCEPTION 'missing summary'; END IF;
 SELECT * INTO STRICT q FROM public.email_messages WHERE recipient_user=reader AND message_kind='webmail_unread_digest';
 IF q.unit<>un OR q.recipient<>'reader@example.invalid' OR q.tracking_policy<>'disabled'
  OR jsonb_array_length(q.data->'boxes')<>2 OR q.data::text LIKE '%PRIVATE%'
  OR EXISTS(SELECT FROM jsonb_array_elements(q.data->'boxes') box WHERE box->>'count'<>'1')
  OR NOT public.email_intent_valid(q) OR public.enqueue_webmail_digests_internal(10)<>0
  THEN RAISE EXCEPTION 'invalid or repeated aggregate'; END IF;
 UPDATE mail.webmail_items SET seen=true WHERE mailbox=box1 AND id=item1;
 IF public.email_intent_valid(q) THEN RAISE EXCEPTION 'shared read did not invalidate the queued digest'; END IF;
 UPDATE mail.webmail_items SET seen=false WHERE mailbox=box1 AND id=item1;
 UPDATE public.email_messages SET workflow_state='preparing',lease_token=token,lease_until=now()+interval '60 seconds'
  WHERE message_id=q.message_id;
 IF public.get_organizer_order_email_sender(q.message_id,token)#>>'{sender,address}' IS DISTINCT FROM 'info@digest.invalid'
  THEN RAISE EXCEPTION 'missing unit sender'; END IF;
 UPDATE public.email_messages SET workflow_state='sending' WHERE message_id=q.message_id;
 INSERT INTO public.email_attempts(attempt_id,message_id,lease_token,state,began_at) VALUES(attempt,q.message_id,token,'sending',now());
 IF public.record_organizer_order_sender_attempt(attempt,token,'generic@digest.invalid','platform_fallback') OR
   NOT public.record_organizer_order_sender_attempt(attempt,token,'info@digest.invalid','organizer')
  THEN RAISE EXCEPTION 'sender audit accepted fallback or rejected verified address'; END IF;
 UPDATE auth.users SET email='reader@example.invalid' WHERE id=reader;
 IF public.email_intent_valid(q) THEN RAISE EXCEPTION 'unprefixed account'; END IF;
 UPDATE auth.users SET email=public.format_auth_email(org,'reader@example.invalid') WHERE id=reader;
 UPDATE mail.webmail_settings SET digest_age_hours=72 WHERE organization=org;
 IF public.email_intent_valid(q) THEN RAISE EXCEPTION 'changed threshold ignored'; END IF;
 UPDATE mail.webmail_settings SET digest_age_hours=48 WHERE organization=org;
 UPDATE mail.webmail_items SET folder='spam' WHERE id=item1;
 IF public.email_intent_valid(q) THEN RAISE EXCEPTION 'folder changed'; END IF;
 UPDATE mail.webmail_items SET folder='inbox' WHERE id=item1;
 UPDATE public.organizer_email_senders SET disabled_at=now() WHERE id=sender;
 IF public.email_intent_valid(q) THEN RAISE EXCEPTION 'sender disabled'; END IF;
 UPDATE public.organizer_email_senders SET disabled_at=NULL WHERE id=sender;
 UPDATE public.email_messages SET workflow_state='accepted',accepted_at=cutoff-interval '23 hours' WHERE message_id=q.message_id;
 UPDATE mail.webmail_digest_items SET received_at=cutoff-interval '49 hours' WHERE actor=reader AND item=later;
 UPDATE mail.webmail_digest_profiles SET due_at=cutoff WHERE actor=reader;
 IF public.enqueue_webmail_digests_internal(10)<>0 THEN RAISE EXCEPTION 'accepted spacing'; END IF;
 UPDATE public.email_messages SET accepted_at=cutoff-interval '24 hours' WHERE message_id=q.message_id;
 UPDATE mail.webmail_digest_profiles SET due_at=cutoff WHERE actor=reader;
 IF public.enqueue_webmail_digests_internal(10)<>1 THEN RAISE EXCEPTION 'missing second summary'; END IF;
 SELECT * INTO STRICT q FROM public.email_messages WHERE recipient_user=reader AND workflow_state='pending';
 IF jsonb_array_length(q.data->'boxes')<>1 OR q.data#>>'{boxes,0,count}'<>'1' THEN RAISE EXCEPTION 'repeated earlier items'; END IF;
 UPDATE mail.webmail_digest_profiles SET enabled=false WHERE actor=reader;
 IF public.email_intent_valid(q) THEN RAISE EXCEPTION 'opt out before send'; END IF;
 UPDATE mail.webmail_digest_profiles SET enabled=true WHERE actor=reader;
 DELETE FROM mail.webmail_members WHERE actor=reader AND mailbox=box1;
 IF public.email_intent_valid(q) THEN RAISE EXCEPTION 'revoked reader'; END IF;
 PERFORM public.webmail('settings',jsonb_build_object('mailboxId',box2,'unreadDigest',false));
 IF public.webmail('context')#>'{mailboxes,0,unreadDigest}' IS DISTINCT FROM 'false'::jsonb
  OR EXISTS(SELECT FROM mail.webmail_digest_profiles WHERE actor=colleague AND NOT enabled)
  THEN RAISE EXCEPTION 'personal opt out'; END IF;
 inbound:=jsonb_build_object('recipient','two@digest.invalid','digest',repeat('d',64),'from','person@test.invalid',
  'rawSize',120,'rawKey','mail/'||box2||'/incoming/'||repeat('d',64)||'/'||gen_random_uuid()||'/original.eml',
  'digestEligible',true,'subject','PRIVATE');
 received:=public.webmail_receive(inbound);
 IF EXISTS(SELECT FROM mail.webmail_digest_items WHERE item=(received->>'id')::uuid) THEN RAISE EXCEPTION 'captured after opt out'; END IF;
 PERFORM public.webmail('settings',jsonb_build_object('mailboxId',box2,'unreadDigest',true));
 IF public.webmail_receive(inbound)->>'duplicate'<>'true' OR EXISTS(
  SELECT FROM mail.webmail_digest_items WHERE item=(received->>'id')::uuid) THEN RAISE EXCEPTION 'replayed old mail'; END IF;
 inbound:=inbound||jsonb_build_object('digest',repeat('e',64),
  'rawKey','mail/'||box2||'/incoming/'||repeat('e',64)||'/'||gen_random_uuid()||'/original.eml');
 received:=public.webmail_receive(inbound);
 IF NOT EXISTS(SELECT FROM mail.webmail_digest_items WHERE actor=reader AND item=(received->>'id')::uuid)
  THEN RAISE EXCEPTION 'no capture for new live delivery'; END IF;
END $$;
ROLLBACK;
