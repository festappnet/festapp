BEGIN;
DO $$
DECLARE directory_row jsonb; change_request jsonb; second_box uuid; first_claims jsonb; first_address text; second_address text; member_email text; selection jsonb;
 org bigint; person uuid; box uuid; first_box uuid; first_actor uuid; draft uuid:=gen_random_uuid();
 upload uuid:=gen_random_uuid(); domain_name text; address text; params jsonb; msg jsonb; inbound jsonb; sent jsonb;
 sess uuid; claims jsonb; jobs jsonb; extra uuid:=gen_random_uuid(); archive_data jsonb; archived jsonb; receipts jsonb; next_item jsonb; stored public.email_messages; attempt uuid:=gen_random_uuid(); payload jsonb;
 search_hidden uuid; search_first uuid:=gen_random_uuid(); search_second uuid:=gen_random_uuid(); search_draft uuid:=gen_random_uuid(); first_org bigint; search_results jsonb;
 contacts_unit bigint; private_contacts_unit bigint; contacts_event bigint; push_id uuid; shared_push_id uuid; push_delivery jsonb;
 spam_entry uuid; legacy_spam uuid; other_spam uuid:=gen_random_uuid(); spam_move_time timestamptz;
 read_request jsonb; shared_viewer uuid:=gen_random_uuid(); shared_session uuid:=gen_random_uuid();
 shared_reply uuid:=gen_random_uuid(); shared_thread uuid; shared_item jsonb; shared_search jsonb; unread_before int;
 absence_case record; absence_result jsonb; received_id uuid; absence_digest text;
BEGIN
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('festapp.email_wake','scheduled',true);
 UPDATE public.notification_runtime SET endpoint=NULL WHERE singleton;
 IF EXISTS(SELECT 1 FROM unnest(ARRAY['anon','authenticated','service_role']) r
   WHERE has_schema_privilege(r,'mail','USAGE') OR has_schema_privilege(r,'mail','CREATE'))
  OR EXISTS(SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
   WHERE c.relname LIKE 'webmail\_%' AND c.relkind IN ('r','p','S','i') AND n.nspname='public')
  OR (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname='mail' AND c.relkind='r' AND c.relrowsecurity)<>22
  OR EXISTS(SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='mail')
  OR to_regclass('public.email_messages') IS NULL
 THEN RAISE EXCEPTION 'webmail private schema boundary'; END IF;
 IF EXISTS(SELECT 1 FROM unnest(ARRAY['anon','authenticated','service_role']) r
   WHERE has_schema_privilege(r,'billing','USAGE,CREATE')
    OR has_table_privilege(r,'billing.webmail_ai_months','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    OR has_table_privilege(r,'billing.webmail_ai_attempts','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER'))
  OR (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
   WHERE n.nspname='billing' AND c.relname IN ('webmail_ai_months','webmail_ai_attempts')
    AND c.relkind='r' AND c.relrowsecurity)<>2
  OR to_regclass('billing.webmail_ai_expiration') IS NULL
  OR to_regclass('mail.webmail_ai_attempts') IS NOT NULL OR to_regclass('mail.webmail_ai_months') IS NOT NULL
 THEN RAISE EXCEPTION 'private mail billing boundary'; END IF;
 IF has_function_privilege('authenticated','public.webmail_reserve_classification(uuid,text,text)','EXECUTE') OR
    has_function_privilege('authenticated','public.webmail_reserve_classification(uuid,text,text,text)','EXECUTE') OR
    has_function_privilege('authenticated','public.webmail_reserve_classification(uuid,text,text,text,text)','EXECUTE') OR
    has_table_privilege('authenticated','mail.webmail_spam_feedback','SELECT') OR
    has_function_privilege('service_role','public.webmail_settle_classification_internal(bigint,uuid,text,jsonb)','EXECUTE') OR
    has_function_privilege('authenticated','public.webmail_receive(jsonb)','EXECUTE') OR
    has_function_privilege('authenticated','public.webmail_inbound_receipts(text[])','EXECUTE') OR
    has_function_privilege('anon','public.webmail_inbound_receipts(text[])','EXECUTE') OR
    has_table_privilege('service_role','mail.webmail_inbound_receipts','SELECT') OR
    has_function_privilege('authenticated','public.webmail_thread_participants_internal(uuid,uuid,uuid)','EXECUTE') OR
    has_function_privilege('authenticated','public.webmail_thread_page_internal(uuid,uuid,uuid,jsonb)','EXECUTE') OR
    has_function_privilege('service_role','public.webmail_header_parent_internal(uuid,jsonb)','EXECUTE') OR
    has_function_privilege('authenticated','public.webmail_purge_batch(integer)','EXECUTE') OR
    has_function_privilege('authenticated','public.webmail_recipient_suggestions_internal(uuid,bigint,text)','EXECUTE') OR
    has_function_privilege('authenticated','public.webmail_directory_internal(bigint,text,integer,integer,uuid,boolean)','EXECUTE') OR
    has_function_privilege('authenticated','public.webmail_unread_counts_internal(bigint,uuid,timestamptz)','EXECUTE') OR
    has_function_privilege('authenticated','public.webmail_delivery_internal(uuid,uuid,integer,timestamptz,text)','EXECUTE') OR
    has_function_privilege('authenticated','public.webmail_search_mailboxes_internal(bigint,uuid,jsonb)','EXECUTE') OR
    has_table_privilege('authenticated','mail.webmail_items','SELECT') OR
    has_table_privilege('authenticated','mail.webmail_mailbox_navigation','SELECT') OR
    has_table_privilege('service_role','mail.webmail_mailbox_navigation','SELECT') OR
    has_function_privilege('anon','public.webmail(text,jsonb)','EXECUTE')
 THEN RAISE EXCEPTION 'webmail ACL exposed'; END IF;
 FOR idx IN 1..2 LOOP
  person:=gen_random_uuid();
  INSERT INTO public.organizations(title) VALUES('Mail fixture '||idx) RETURNING id INTO org;
  member_email:='member-'||org||'@test.invalid';
  INSERT INTO auth.users(id,email) VALUES(person,public.format_auth_email(org,member_email));
  INSERT INTO public.user_info(id,organization,email_readonly) VALUES(person,org,member_email);
  INSERT INTO public.organization_users(organization,"user",is_admin) VALUES(org,person,true);
  PERFORM set_config('request.jwt.claim.sub',person::text,true);
  sess:=gen_random_uuid();
  INSERT INTO auth.sessions(id,user_id,aal) VALUES(sess,person,'aal1');
  claims:=jsonb_build_object('role','authenticated','session_id',sess,'sub',person,'aal','aal1','exp',extract(epoch FROM now())::bigint+3600);
  PERFORM set_config('request.jwt.claims',(claims||'{"exp":1}')::text,true);
  BEGIN
   PERFORM public.webmail('context');
   RAISE EXCEPTION 'expired session allowed';
  EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'invalid_session' THEN RAISE; END IF; END;
  PERFORM set_config('request.jwt.claims',claims::text,true);
  domain_name:='test-'||org||'.invalid';
  address:='hello@'||domain_name;
  params:=jsonb_build_object('organization',org);
  PERFORM public.webmail('configure',params||jsonb_build_object('enabled',true,'receive',true,'mobileIos',idx=1));
  INSERT INTO mail.webmail_push_settings(organization,app_id,api_key) VALUES(org,gen_random_uuid(),'fixture-key');
  PERFORM public.webmail('domain',params||jsonb_build_object('domain',domain_name));
  box:=(public.webmail('mailbox',params||jsonb_build_object('name','Hello','address',address,
   'aliases',jsonb_build_array('alias@'||domain_name)))->>'id')::uuid;
  params:=params||jsonb_build_object('mailboxId',box);
  IF public.webmail_resolve_recipient(address) IS NOT NULL OR public.can_read_webmail(box,person)
   THEN RAISE EXCEPTION 'unverified address or implicit admin access'; END IF;
  PERFORM public.webmail('member',params||jsonb_build_object('userId',person,'manage',true,'sendAs',jsonb_build_array(address)));
  IF public.webmail('context')#>'{mailboxes,0,transportDisabled}' IS DISTINCT FROM 'true'::jsonb
   THEN RAISE EXCEPTION 'disabled mail transport is missing from mailbox context'; END IF;
  IF public.webmail('context')#>>'{mailboxes,0,navigationGroup}' IS DISTINCT FROM 'archive'
   THEN RAISE EXCEPTION 'inactive mailbox is missing the default archive group'; END IF;
  PERFORM public.webmail_verify_domain(org,domain_name,true,true);
  IF public.webmail('context')#>'{mailboxes,0,transportDisabled}' IS DISTINCT FROM 'false'::jsonb
   THEN RAISE EXCEPTION 'enabled mail transport was incorrectly marked disabled'; END IF;
  IF public.webmail('context')#>>'{mailboxes,0,navigationGroup}' IS DISTINCT FROM 'main'
   THEN RAISE EXCEPTION 'active mailbox is missing the default main group'; END IF;
  INSERT INTO mail.webmail_mailbox_navigation(organization,address,navigation_group) VALUES(org,address,'service');
  IF NOT public.webmail('context')->'mailboxes' @> '[{"navigationGroup":"service","transportDisabled":false}]'::jsonb
   THEN RAISE EXCEPTION 'explicit mailbox group changed transport or was not applied'; END IF;
  IF jsonb_array_length(public.webmail('context')->'mailboxes')<>1 OR jsonb_array_length(public.webmail('admin',params)->'domains')<>1
   THEN RAISE EXCEPTION 'mailbox visibility'; END IF;
  UPDATE public.user_info SET name='Jana',surname='Nováková' WHERE id=person;
  PERFORM public.webmail('configure',params||'{"signatureTemplate":"portrait"}');
  IF NOT public.webmail('context')->'mailboxes' @>
    jsonb_build_array(jsonb_build_object('id',box,'signatureTemplate','portrait',
     'signatureProfile',jsonb_build_object('name','Jana Nováková','organization','Mail fixture '||idx)))
   THEN RAISE EXCEPTION 'organization signature lacks its canonical profile'; END IF;
  PERFORM public.webmail('settings',params||'{"signature":"Jana","signatureHtml":"<p><strong>Jana</strong></p>"}');
  IF NOT public.webmail('settings',params||'{"signatureUseTemplate":true}') @>
    '{"signatureUseTemplate":true,"signature":"Jana","signatureHtml":"<p><strong>Jana</strong></p>"}'::jsonb
   THEN RAISE EXCEPTION 'switching to the template lost the saved personal signature'; END IF;
  PERFORM public.webmail('settings',params||'{"signature":"Jana","notify":false}');
  IF public.webmail('context')#>>'{mailboxes,0,signatureHtml}' IS DISTINCT FROM '<p><strong>Jana</strong></p>'
   THEN RAISE EXCEPTION 'an unrelated save removed the formatted signature'; END IF;
  IF (public.webmail('settings',params||'{"signature":"Jana Nováková","notify":true}')->>'signatureHtml') IS NOT NULL
   THEN RAISE EXCEPTION 'a plain signature edit left stale markup'; END IF;
  BEGIN
   PERFORM public.webmail('settings',params||'{"signaturePhoto":"https://example.org/photo"}');
   RAISE EXCEPTION 'remote signature photo accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  PERFORM public.webmail('settings',params||'{"labels":["work"],"rules":[{"field":"subject","contains":"reply","label":"work"}]}');
  inbound:=jsonb_build_object('recipient','alias@'||domain_name,'digest',repeat('a',64),'from','person@test.invalid',
   'rawSize',150,'rawKey','mail/'||box||'/incoming/'||repeat('a',64)||'/'||gen_random_uuid()||'/original.eml','subject','Reply','text','A short update','messageId','<hello@example.invalid>',
   'references',jsonb_build_array('<root@example.invalid>','<bad id@example.invalid>','<middle@example.invalid>'),
   'inReplyTo','<ignored@example.invalid>');
  inbound:=inbound||'{"fromName":"Alice Nováková"}';
  -- Exercise the real transport in isolation from the rest of the mailbox fixture.
  BEGIN
   IF public.webmail_reserve_classification(box,address,repeat('a',64))<>'{"allowed":false}'::jsonb OR
     NOT public.webmail('admin',params||'{"classificationSettings":true}') @> '{"spamEnabled":false,"budgetCents":100}'::jsonb
    THEN RAISE EXCEPTION 'classification enabled by default'; END IF;
   PERFORM public.webmail('configure',params||'{"spamEnabled":true,"spamBudgetCents":1}');
   IF public.webmail_reserve_classification(gen_random_uuid(),address,repeat('a',64))<>'{"allowed":false}'::jsonb
    OR public.webmail_reserve_classification(box,address,repeat('a',64))<>'{"allowed":true}'::jsonb
    THEN RAISE EXCEPTION 'invalid classification route'; END IF;
   IF public.webmail_reserve_classification(box,address,repeat('a',64))<>'{"allowed":false}'::jsonb
    THEN RAISE EXCEPTION 'duplicate reservation'; END IF;
   msg:=public.webmail_receive(inbound||'{"classification":{"outcome":"spam","model":"clef-flash","tokens":1000,"outputTokens":0,"latencyMs":120,"requestSource":"provider","requestId":"fixture-1"}}');
   IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE id=(msg->>'id')::uuid AND folder='spam' AND spammed_at IS NOT NULL
     AND content->>'spamVerdict'='spam')
    OR EXISTS(SELECT 1 FROM public.log_notifications WHERE data->>'message'=msg->>'id')
    OR NOT public.webmail('admin',params||'{"classificationSettings":true}')
     @> '{"spentNanos":38000,"reservedNanos":0,"spam":1,"attempts":1,"completed":1}'::jsonb
    THEN RAISE EXCEPTION 'spam routing or metering'; END IF;
   PERFORM public.webmail('update',params||jsonb_build_object('ids',jsonb_build_array(msg->>'id'),'folder','inbox'));
   IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE id=(msg->>'id')::uuid AND folder='inbox')
    THEN RAISE EXCEPTION 'spam cannot be restored'; END IF;
   DECLARE
    suspect_digest text:=repeat('e',64); followup_digest text:=repeat('f',64);
    suspect_id uuid; followup_id uuid; snapshot jsonb;
   BEGIN
    IF public.webmail_reserve_classification(box,address,suspect_digest)<>'{"allowed":true}'::jsonb
     THEN RAISE EXCEPTION 'suspected spam reservation denied'; END IF;
    suspect_id:=(public.webmail_receive(inbound||jsonb_build_object('digest',suspect_digest,
     'rawKey','mail/'||box||'/incoming/'||suspect_digest||'/'||gen_random_uuid()||'/original.eml',
     'messageId','<suspect@example.invalid>','inReplyTo',NULL,'references','[]'::jsonb,
     'classification','{"outcome":"keep","verdict":"suspicious","model":"clef-flash","tokens":100,"promptVersion":"mail-spam-v2"}'::jsonb))->>'id')::uuid;
    followup_id:=(public.webmail_receive(inbound||jsonb_build_object('digest',followup_digest,
     'rawKey','mail/'||box||'/incoming/'||followup_digest||'/'||gen_random_uuid()||'/original.eml',
     'messageId','<suspect-reply@example.invalid>','inReplyTo','<suspect@example.invalid>','references','[]'::jsonb,
     'classification','{"outcome":"keep","verdict":"suspicious","model":"clef-flash","tokens":100,"promptVersion":"mail-spam-v2"}'::jsonb))->>'id')::uuid;
    UPDATE mail.webmail_items SET changed_at=changed_at-interval '1 second',seen=true WHERE mailbox=box AND id=suspect_id;
    snapshot:=public.webmail('list_snapshot',params||'{"folder":"inbox"}');
    IF NOT snapshot->'rows' @> jsonb_build_array(jsonb_build_object('id',suspect_id,'folder','inbox','spamVerdict','suspicious'))
     OR EXISTS(SELECT 1 FROM jsonb_array_elements(snapshot->'rows') x WHERE x->>'id'=followup_id::text AND x ? 'spamVerdict')
     OR public.webmail('list_snapshot',params||'{"folder":"inbox","query":"suspicious"}')->'rows'<>'[]'::jsonb
     OR NOT public.webmail('list_snapshot',params||'{"folder":"inbox","conversations":true,"unread":true}')->'rows'
      @> jsonb_build_array(jsonb_build_object('id',followup_id,'threadId',suspect_id,'conversationSuspicious',true))
     OR NOT EXISTS(SELECT 1 FROM billing.webmail_ai_attempts WHERE mailbox=box AND digest=suspect_digest
      AND outcome='suspicious' AND prompt_version='mail-spam-v2')
     THEN RAISE EXCEPTION 'suspected mail filing, conversation warning or reservation validation failed'; END IF;
    RAISE SQLSTATE 'Z0002';
   EXCEPTION WHEN SQLSTATE 'Z0002' THEN NULL; END;
   PERFORM public.webmail('settings',params||'{"labels":["work"],"rules":[{"field":"subject","contains":"reply","folder":"spam","label":"work"}]}');
   msg:=public.webmail_receive(inbound||jsonb_build_object('digest',repeat('c',64),'messageId','<allowed@example.invalid>',
    'rawKey','mail/'||box||'/incoming/'||repeat('c',64)||'/'||gen_random_uuid()||'/original.eml','spamAllowlisted',true));
   IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE id=(msg->>'id')::uuid AND folder='inbox' AND 'work'=ANY(labels))
    THEN RAISE EXCEPTION 'allowlisted mail was filed as spam or lost its label'; END IF;
   msg:=public.webmail_receive(inbound||jsonb_build_object('digest',repeat('d',64),'messageId','<other@example.invalid>',
    'rawKey','mail/'||box||'/incoming/'||repeat('d',64)||'/'||gen_random_uuid()||'/original.eml'));
   IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE id=(msg->>'id')::uuid AND folder='spam')
    THEN RAISE EXCEPTION 'existing spam rule was ignored for regular mail'; END IF;
   FOR n IN 1..10 LOOP
    IF public.webmail_reserve_classification(box,address,lpad(n::text,64,'0'))<>'{"allowed":true}'::jsonb
     THEN RAISE EXCEPTION 'premature exhaustion'; END IF;
   END LOOP;
   IF public.webmail_reserve_classification(box,address,repeat('b',64))<>'{"allowed":false}'::jsonb
    OR NOT public.webmail('admin',params||'{"classificationSettings":true}') @> '{"exhausted":true,"attempts":11}'::jsonb
    THEN RAISE EXCEPTION 'monetary limit exceeded'; END IF;
   IF NOT EXISTS(SELECT 1 FROM billing.webmail_ai_attempts WHERE mailbox=box AND provider_request_id='fixture-1'
     AND latency_ms=120 AND input_tokens=1000 AND output_tokens=0)
    THEN RAISE EXCEPTION 'provider receipt lost'; END IF;
   PERFORM public.webmail_settle_classification_internal(org,box,lpad('2',64,'0'),
    '{"outcome":"error","error":"invalid","model":"clef-flash","tokens":350,"latencyMs":200}');
   PERFORM public.webmail_settle_classification_internal(org,box,lpad('3',64,'0'),
    '{"outcome":"error","error":"timeout","latencyMs":3500}');
   PERFORM public.webmail_settle_classification_internal(org,box,lpad('3',64,'0'),
    '{"outcome":"spam","model":"clef-flash","tokens":1}');
   IF NOT public.webmail('admin',params||'{"classificationSettings":true}') @>
    '{"failures":2,"lastFailure":"timeout","skipped":1,"spentNanos":51300,"reservedNanos":8404992,"inputTokens":1350,"outputTokens":0,"avgLatencyMs":1273,"completed":1}'::jsonb
    THEN RAISE EXCEPTION 'unknown receipt, billed invalid response or deduplication'; END IF;
   PERFORM public.webmail('configure',params||'{"spamEnabled":false}');
   IF public.webmail_settle_classification_internal(org,box,lpad('1',64,'0'),'{"outcome":"spam","model":"clef-flash","tokens":200}')
    THEN RAISE EXCEPTION 'in-flight classification after disable'; END IF;
   RAISE SQLSTATE 'Z0001';
  EXCEPTION WHEN SQLSTATE 'Z0001' THEN NULL; END;
  IF idx=1 THEN
   INSERT INTO auth.users(id,email) VALUES(shared_viewer,public.format_auth_email(org,'shared-viewer@test.invalid'));
   INSERT INTO auth.sessions(id,user_id,aal) VALUES(shared_session,shared_viewer,'aal1');
   INSERT INTO public.user_info(id,organization,email_readonly) VALUES(shared_viewer,org,'shared-viewer@test.invalid');
   INSERT INTO mail.webmail_members(mailbox,actor) VALUES(box,shared_viewer);
  END IF;
  msg:=public.webmail_receive(inbound);
  IF NOT public.webmail('list_snapshot',params||'{"folder":"inbox"}')->'rows'
    @> '[{"fromName":"Alice Nováková","from":"person@test.invalid","sentByViewer":false}]'::jsonb
   THEN RAISE EXCEPTION 'inbound sender metadata'; END IF;
  IF (SELECT public.webmail_item_internal(i,person) ? 'rfcReferences' FROM mail.webmail_items i
      WHERE i.mailbox=box AND i.id=(msg->>'id')::uuid)
    OR public.webmail_reference_data_internal('{"inReplyTo":"<ignored@example.invalid>","singleParent":false}')<>'{}'::jsonb
    OR jsonb_array_length(public.webmail_reference_data_internal(jsonb_build_object('references',
      (SELECT jsonb_agg('<'||n||'@example.invalid>') FROM generate_series(1,110) n)))->'rfcReferences')<>100
   THEN RAISE EXCEPTION 'reference visibility, ambiguity or limit'; END IF;
  IF msg->>'mailboxId'<>box::text OR msg->>'duplicate'<>'false' OR public.webmail_receive(inbound)->>'duplicate'<>'true'
    OR public.webmail('list',params||'{"query":"reply"}')#>>'{0,labels,0}'<>'work' THEN RAISE EXCEPTION 'inbound routing'; END IF;
  IF idx=2 AND public.webmail('search_mailboxes',jsonb_build_object('organization',first_org,'query','Reply'))<>'[]'::jsonb
   THEN RAISE EXCEPTION 'cross-organization search leaked'; END IF;
  IF idx=1 THEN
   SELECT id INTO STRICT push_id FROM public.log_notifications
   WHERE organization=org AND occasion IS NULL AND "to"=to_jsonb(person)
    AND data=jsonb_build_object('kind','webmail_incoming','mailbox',box,'message',msg->>'id')
    AND heading='Pošta' AND content='Přišla vám nová zpráva.';
   push_delivery:=public.admit_notification_delivery_v1(push_id);
   IF push_delivery->>'mobile_ios'<>'true' OR push_delivery->>'notification_subject'<>'Reply'
    OR push_delivery->>'notification_sender' IS DISTINCT FROM 'Alice Nováková'
    OR push_delivery->>'notification_text'<>'A short update'
    OR push_delivery->'extended_preview' IS DISTINCT FROM 'false'::jsonb
    OR push_delivery->'can_reply' IS DISTINCT FROM 'true'::jsonb
    THEN RAISE EXCEPTION 'expected short preview and send grant on authorized iOS push'; END IF;
   IF public.webmail('settings',params||'{"extendedPreview":true}')->'extendedPreview' IS DISTINCT FROM 'true'::jsonb
    THEN RAISE EXCEPTION 'extended preview preference was not saved'; END IF;
   UPDATE mail.webmail_members SET send_as='{}' WHERE mailbox=box AND actor=person;
   IF public.admit_notification_delivery_v1(push_id)->'can_reply' IS DISTINCT FROM 'true'::jsonb
    THEN RAISE EXCEPTION 'push did not recognize the inherited manager sender'; END IF;
   UPDATE mail.webmail_members SET manage=false WHERE mailbox=box AND actor=person;
   UPDATE mail.webmail_items SET from_name=NULL WHERE mailbox=box AND id=(msg->>'id')::uuid;
   push_delivery:=public.admit_notification_delivery_v1(push_id);
   IF push_delivery->'extended_preview' IS DISTINCT FROM 'true'::jsonb
    OR push_delivery->>'notification_sender' IS DISTINCT FROM 'person@test.invalid'
    OR push_delivery->'can_reply' IS DISTINCT FROM 'false'::jsonb
    THEN RAISE EXCEPTION 'push did not respect preview choice or read-only grant'; END IF;
   UPDATE mail.webmail_items SET from_name='Alice Nováková' WHERE mailbox=box AND id=(msg->>'id')::uuid;
   UPDATE mail.webmail_members SET manage=true,send_as=ARRAY[address] WHERE mailbox=box AND actor=person;
   PERFORM public.webmail('settings',params||'{"notify":false}');
   IF public.admit_notification_delivery_v1(push_id)->>'discarded'<>'true' THEN RAISE EXCEPTION 'disabled mail preference was ignored'; END IF;
   PERFORM public.webmail('settings',params||'{"notify":true}');
   SET LOCAL ROLE authenticated;
   BEGIN
    PERFORM 1 FROM mail.webmail_items LIMIT 1;
    RAISE EXCEPTION 'authenticated direct read of private mail allowed';
   EXCEPTION WHEN insufficient_privilege THEN NULL; END;
   IF jsonb_array_length(public.webmail('list',params))<>1 THEN RAISE EXCEPTION 'member RPC visibility'; END IF;
   RESET ROLE;
  END IF;
  IF public.webmail('context')#>>'{profile,email}' IS DISTINCT FROM member_email
    OR public.webmail('recipient_suggestions',params||'{"query":"Person"}')#>>'{0,email}' IS DISTINCT FROM 'person@test.invalid'
    OR public.webmail('recipient_suggestions',params||'{"query":"p"}')<>'[]'::jsonb
   THEN RAISE EXCEPTION 'account profile or mailbox contact history'; END IF;
  read_request:=jsonb_build_object('organization',org,'items',jsonb_build_array(
   jsonb_build_object('mailbox',box,'message',msg->>'id'),
   jsonb_build_object('mailbox',gen_random_uuid(),'message',msg->>'id')));
  IF public.webmail('read_push_items',read_request) IS DISTINCT FROM '[]'::jsonb THEN
   RAISE EXCEPTION 'unread mail matched a dismissal'; END IF;
  PERFORM public.webmail('update',params||jsonb_build_object('ids',jsonb_build_array(msg->>'id'),'read',true,'starred',true));
  IF public.webmail('read_push_items',read_request) IS DISTINCT FROM jsonb_build_array(read_request->'items'->0)
   OR public.webmail('read_push_items',read_request||jsonb_build_object('organization',org+100000)) IS DISTINCT FROM '[]'::jsonb
   THEN RAISE EXCEPTION 'read dismissal must match the message, mailbox and organization'; END IF;
  IF idx=1 THEN
   IF public.admit_notification_delivery_v1(push_id)->'discarded' IS DISTINCT FROM 'true'::jsonb THEN
    RAISE EXCEPTION 'queued push for read mail was admitted'; END IF;
   SELECT id INTO STRICT shared_push_id FROM public.log_notifications
   WHERE organization=org AND "to"=to_jsonb(shared_viewer)
    AND data=jsonb_build_object('kind','webmail_incoming','mailbox',box,'message',msg->>'id');
   IF public.admit_notification_delivery_v1(shared_push_id)->'allowed' IS DISTINCT FROM 'true'::jsonb THEN
    RAISE EXCEPTION 'a shared reader suppressed a different recipient push'; END IF;
   PERFORM set_config('request.jwt.claim.sub',shared_viewer::text,true);
   PERFORM set_config('request.jwt.claims',(claims||jsonb_build_object('sub',shared_viewer,'session_id',shared_session))::text,true);
   IF public.webmail('context')#>>'{mailboxes,0,signature}' IS DISTINCT FROM ''
    THEN RAISE EXCEPTION 'another member received the personal signature'; END IF;
   BEGIN
    PERFORM public.webmail('configure',params||'{"signatureTemplate":"classic"}');
    RAISE EXCEPTION 'mailbox viewer changed the organization signature';
   EXCEPTION WHEN raise_exception THEN
    IF SQLERRM<>'webmail_admin_denied' THEN RAISE; END IF;
   END;
   shared_item:=jsonb_build_object('id',msg->>'id');
   shared_search:=jsonb_build_object('organization',org,'query','Reply','unread',true);
   IF NOT public.webmail('get',params||shared_item) @> '{"read":true,"readByViewer":false,"starred":false}'
    OR public.webmail('read_push_items',read_request) IS DISTINCT FROM '[]'::jsonb
    OR public.webmail('list',params||'{"folder":"inbox","unread":true}') @> jsonb_build_array(shared_item)
    OR public.webmail('search_mailboxes',shared_search) @> jsonb_build_array(shared_item)
    THEN RAISE EXCEPTION 'shared read or personal star was not respected'; END IF;
   unread_before:=(public.webmail('unread_counts',params)#>>'{inboxUnread,0,count}')::int;
   PERFORM public.webmail('update',params||jsonb_build_object('ids',jsonb_build_array(msg->>'id'),'read',true));
   IF NOT public.webmail('get',params||shared_item) @> '{"read":true,"readByViewer":true,"starred":false}'
    OR public.webmail('read_push_items',read_request) IS DISTINCT FROM jsonb_build_array(read_request->'items'->0)
    OR public.admit_notification_delivery_v1(shared_push_id)->'discarded' IS DISTINCT FROM 'true'::jsonb
    OR (public.webmail('unread_counts',params)#>>'{inboxUnread,0,count}')::int IS DISTINCT FROM unread_before
    THEN RAISE EXCEPTION 'opening shared-read mail did not update only the recipient receipt'; END IF;
   PERFORM public.webmail('update',params||jsonb_build_object('ids',jsonb_build_array(msg->>'id'),'read',false));
   PERFORM set_config('request.jwt.claim.sub',person::text,true);
   PERFORM set_config('request.jwt.claims',claims::text,true);
   IF NOT public.webmail('get',params||shared_item) @> '{"read":false,"readByViewer":true,"starred":true}'
    OR public.webmail('read_push_items',read_request) IS DISTINCT FROM jsonb_build_array(read_request->'items'->0)
    OR NOT public.webmail('list',params||'{"folder":"inbox","unread":true}') @> jsonb_build_array(shared_item)
    OR NOT public.webmail('search_mailboxes',shared_search) @> jsonb_build_array(shared_item)
    OR (public.webmail('unread_counts',params)#>>'{inboxUnread,0,count}')::int IS DISTINCT FROM unread_before+1
    THEN RAISE EXCEPTION 'shared unread did not update the folder, search and count independently of the first reader notification'; END IF;
   PERFORM public.webmail('update',params||jsonb_build_object('ids',jsonb_build_array(msg->>'id'),'read',true));
   INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,content)
    SELECT mailbox,shared_reply,thread_id,'received','inbox','{"subject":"New reply"}'
    FROM mail.webmail_items WHERE mailbox=box AND id=(msg->>'id')::uuid
   RETURNING thread_id INTO STRICT shared_thread;
   IF NOT public.webmail('thread',params||jsonb_build_object('threadId',shared_thread))
    @> jsonb_build_array(shared_item||'{"read":true}',jsonb_build_object('id',shared_reply,'read',false))
    THEN RAISE EXCEPTION 'a new message inherited the read state of its thread'; END IF;
   DELETE FROM mail.webmail_items WHERE mailbox=box AND id=shared_reply;
   DELETE FROM mail.webmail_members WHERE mailbox=box AND actor=shared_viewer;
  END IF;

  PERFORM public.webmail('update',params||jsonb_build_object('ids',jsonb_build_array(msg->>'id'),'folder','archive'));
  IF public.webmail('get',params||jsonb_build_object('id',msg->>'id'))->>'read'<>'true' THEN RAISE EXCEPTION 'flags'; END IF;
  IF idx=1 THEN
   first_box:=box; first_actor:=person; first_claims:=claims; first_address:=address;
   second_address:='other@'||domain_name;
   second_box:=(public.webmail('mailbox',params||jsonb_build_object('name','Other','address',second_address))->>'id')::uuid;
   selection:=public.webmail('member',params||jsonb_build_object('mailboxId',second_box,'email',' '||upper(member_email)||' ',
     'sendAs',jsonb_build_array(second_address)));
   IF selection->>'userId' IS DISTINCT FROM person::text OR jsonb_array_length(public.webmail('context')->'mailboxes')<>2
      OR public.webmail('admin',params)#>>'{mailboxes,1,members,0,email}' IS DISTINCT FROM member_email
    THEN RAISE EXCEPTION 'exact canonical login email grant'; END IF;
   first_org:=org;
   INSERT INTO mail.webmail_boxes(organization,name) VALUES(org,'Unshared search fixture') RETURNING id INTO search_hidden;
   UPDATE mail.webmail_settings SET history_cutoff=now()-interval '30 days' WHERE organization=org;
   INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,changed_at,content) VALUES
    (box,search_first,search_first,'received','archive',now()-interval '60 days',
     '{"subject":"Školení","text":"Výuka","bcc":["bladework@example.invalid"],"attachments":[]}'::jsonb),
    (second_box,search_second,search_second,'received','inbox',now(),
     '{"subject":"Program","text":"Školení týmu","attachments":[{"name":"Podklady-výuka.pdf"}]}'::jsonb),
    (second_box,search_draft,search_draft,'draft','drafts',now(),
     '{"subject":"Školení","text":"Soukromý koncept","attachments":[]}'::jsonb),
    (search_hidden,search_second,search_second,'received','inbox',now(),
     '{"subject":"Školení","text":"Nepřístupná zpráva","attachments":[]}'::jsonb);
   UPDATE mail.webmail_items SET author=gen_random_uuid() WHERE mailbox=second_box AND id=search_draft;
   search_results:=public.webmail('search_mailboxes',jsonb_build_object('organization',org,'query','skoleni'));
   IF jsonb_array_length(search_results)<>2 OR search_results#>>'{0,mailboxId}' IS DISTINCT FROM second_box::text
    OR search_results#>>'{1,mailboxId}' IS DISTINCT FROM box::text OR search_results->1->'bcc' IS DISTINCT FROM '[]'::jsonb
    OR public.webmail('search_mailboxes',jsonb_build_object('organization',org,'query','bladework'))<>'[]'::jsonb
    OR public.webmail('search_mailboxes',jsonb_build_object('organization',org,'query','vyuka','hasAttachments',true))#>>'{0,id}' IS DISTINCT FROM search_second::text
    OR public.webmail('search_mailboxes',jsonb_build_object('organization',org,'mailboxId',box,'query','skol'))#>>'{0,id}' IS DISTINCT FROM search_first::text
    OR public.webmail('search_mailboxes',jsonb_build_object('organization',org,'query','skoleni','limit',1,'offset',1))#>>'{0,id}' IS DISTINCT FROM search_first::text
    OR public.webmail('search_mailboxes',jsonb_build_object('organization',org,'query','_'))<>'[]'::jsonb
   THEN RAISE EXCEPTION 'mailbox search scope, ranking, filtering or result privacy'; END IF;
   IF public.webmail('search_mailboxes',jsonb_build_object('organization',org,'query','skoleni','includeTotal',true,'limit',1,'offset',1))
       IS DISTINCT FROM jsonb_build_object('rows',jsonb_build_array(search_results->1),'total',2)
    OR public.webmail('search_mailboxes',jsonb_build_object('organization',org,'query','skoleni','includeTotal',true,'offset',3))
       IS DISTINCT FROM '{"rows":[],"total":2}'::jsonb
    OR public.webmail('search_mailboxes',jsonb_build_object('organization',org,'query','skoleni','includeTotal',true,'mailboxId',box))->'total'
       IS DISTINCT FROM '1'::jsonb
    OR public.webmail('search_mailboxes',jsonb_build_object('organization',org,'query','skoleni','includeTotal',true,'hasAttachments',true))->'total'
       IS DISTINCT FROM '1'::jsonb
    OR public.webmail('search_mailboxes',jsonb_build_object('organization',org,'query','bladework','includeTotal',true))
       IS DISTINCT FROM '{"rows":[],"total":0}'::jsonb
    THEN RAISE EXCEPTION 'search totals must respect authorized matches, filters and private drafts before pagination'; END IF;
   UPDATE mail.webmail_items SET author=person WHERE mailbox=second_box AND id=search_draft;
   search_results:=public.webmail('search_mailboxes',jsonb_build_object('organization',org,'query','skoleni'));
   IF jsonb_array_length(search_results)<>3 OR NOT search_results @> jsonb_build_array(
     jsonb_build_object('id',search_draft,'mailboxId',second_box,'folder','drafts'))
    THEN RAISE EXCEPTION 'own draft missing from mailbox search'; END IF;
   DELETE FROM mail.webmail_items WHERE (mailbox,id) IN ((box,search_first),(second_box,search_second),(second_box,search_draft));
   DELETE FROM mail.webmail_boxes WHERE id=search_hidden;
   UPDATE mail.webmail_settings SET history_cutoff=NULL WHERE organization=org;
   BEGIN
    PERFORM public.webmail('member',params||jsonb_build_object('email',member_email,'userId',gen_random_uuid()));
    RAISE EXCEPTION 'mismatched login and ID';
   EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_member' THEN RAISE; END IF; END;
   -- A failure on the second mailbox must roll back earlier grant edits.
   directory_row:=public.webmail('organization_users',params||jsonb_build_object('query',person))->0;
   change_request:=params||jsonb_build_object('userId',person,'expectedRevision',directory_row->>'revision',
     'grants',jsonb_build_array(
       jsonb_build_object('mailboxId',box,'manage',false,'sendAs','[]'::jsonb),
       jsonb_build_object('mailboxId',second_box,'manage',true,'sendAs',jsonb_build_array(address))));
   BEGIN
    PERFORM public.webmail('user_mailboxes',change_request);
    RAISE EXCEPTION 'cross-mailbox send-as allowed';
   EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_grants' THEN RAISE; END IF; END;
   IF public.webmail('organization_users',params||jsonb_build_object('query',person))->0 IS DISTINCT FROM directory_row
    THEN RAISE EXCEPTION 'partial grant update'; END IF;
   change_request:=jsonb_set(change_request,'{grants,1,sendAs}',jsonb_build_array(second_address));
   directory_row:=public.webmail('user_mailboxes',change_request);
   IF public.can_send_webmail(box,person,address) OR NOT public.can_manage_webmail(second_box,person)
    THEN RAISE EXCEPTION 'multiple grants not applied'; END IF;
   PERFORM public.webmail('user_mailboxes',params||jsonb_build_object('userId',person,
     'expectedRevision',directory_row->>'revision','grants',jsonb_build_array(
       jsonb_build_object('mailboxId',box,'manage',true,'sendAs',jsonb_build_array(address)),
       jsonb_build_object('mailboxId',second_box,'manage',false,'sendAs',jsonb_build_array(second_address)))));
   -- A matching display login without the tenant-prefixed Auth identity
   -- must fail, as must two profiles claiming the same display address.
   BEGIN
    UPDATE auth.users SET email=member_email WHERE id=person;
    PERFORM public.webmail('member',params||jsonb_build_object('email',member_email));
    RAISE EXCEPTION 'standalone unprefixed Auth identity accepted';
   EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_member' THEN RAISE; END IF; END;
   BEGIN
    INSERT INTO auth.users(id) VALUES(extra);
    INSERT INTO public.user_info(id,organization,email_readonly) VALUES(extra,org,upper(member_email));
    PERFORM public.webmail('member',params||jsonb_build_object('email',member_email));
    RAISE EXCEPTION 'ambiguous display address accepted';
   EXCEPTION WHEN unique_violation THEN NULL;
    WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_member' THEN RAISE; END IF; END;
   CONTINUE;
  END IF;
  BEGIN
   PERFORM public.webmail('unread_counts',jsonb_build_object('mailboxId',first_box));
   RAISE EXCEPTION 'foreign mailbox unread counts exposed';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_access_denied' THEN RAISE; END IF; END;
  BEGIN
   PERFORM public.webmail('list',jsonb_build_object('mailboxId',first_box));
   RAISE EXCEPTION 'cross organization allowed';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_access_denied' THEN RAISE; END IF; END;
  BEGIN
   PERFORM public.webmail('member',params||jsonb_build_object('userId',first_actor));
   RAISE EXCEPTION 'foreign user allowed';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_member' THEN RAISE; END IF; END;
  BEGIN
   PERFORM public.webmail('member',params||jsonb_build_object('email',(SELECT email_readonly FROM public.user_info WHERE id=first_actor)));
   RAISE EXCEPTION 'foreign sign-in address allowed';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_member' THEN RAISE; END IF; END;
  IF public.webmail('organization_users',params||jsonb_build_object('query',first_actor))<>'[]'::jsonb
    THEN RAISE EXCEPTION 'foreign user discoverable'; END IF;
  BEGIN
   PERFORM public.webmail('user_mailboxes',params||jsonb_build_object('userId',first_actor,'grants','[]'::jsonb));
   RAISE EXCEPTION 'foreign grants edited';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_member' THEN RAISE; END IF; END;
  INSERT INTO public.organization_users(organization,"user",is_admin) VALUES(org,first_actor,false);
  UPDATE public.user_info SET name='Pavel',surname='Novák' WHERE id=first_actor;
  -- The alphabetically earlier member has access in another organization only.
  UPDATE public.user_info SET name='Zuzana' WHERE id=person;
  IF public.webmail('organization_users',params||'{"limit":1}'::jsonb)#>>'{0,userId}' IS DISTINCT FROM person::text
    OR public.webmail('organization_users',params||'{"limit":1,"offset":1}'::jsonb)#>>'{0,userId}' IS DISTINCT FROM first_actor::text
    OR public.webmail('organization_users',params)#>>'{0,total}' IS DISTINCT FROM '2'
    OR public.webmail('organization_users',params)#>>'{0,userId}' IS DISTINCT FROM person::text
    THEN RAISE EXCEPTION 'organization holders must precede pagination'; END IF;
  directory_row:=public.webmail('organization_users',params||'{"query":" PAVEL novák "}'::jsonb)->0;
  IF directory_row->>'total' IS DISTINCT FROM '1'
   OR public.webmail('organization_users',params||'{"query":"pavel novak"}'::jsonb)->0 IS DISTINCT FROM directory_row
   OR directory_row->>'userId' IS DISTINCT FROM first_actor::text OR directory_row->'mailboxes' IS DISTINCT FROM '[]'::jsonb
   OR directory_row->>'email' IS DISTINCT FROM (SELECT email_readonly FROM public.user_info WHERE id=first_actor)
   OR public.webmail('organization_users',params||jsonb_build_object('query',upper(directory_row->>'email')))->0 IS DISTINCT FROM directory_row
   OR jsonb_array_length(public.webmail('organization_users',params||'{"limit":1,"offset":1}'::jsonb))<>1
   OR public.webmail('organization_users',params||'{"limit":1,"offset":2}'::jsonb)<>'[]'::jsonb
  THEN RAISE EXCEPTION 'scoped user search or pagination'; END IF;
  -- A non-admin with grants in another organization is not a candidate here.
  IF directory_row ? 'organizationAdmin' OR public.webmail('mail_admin_directory',params||'{"query":"pavel novak","scope":"all"}')<>'[]'::jsonb
    OR public.webmail('mail_admin_directory',params)#>>'{0,total}' IS DISTINCT FROM '1'
   THEN RAISE EXCEPTION 'organization directory scope or legacy result changed'; END IF;
  UPDATE public.organization_users SET is_admin=true WHERE organization=org AND "user"=first_actor;
  selection:=public.webmail('mail_admin_directory',params||'{"limit":1,"offset":1}')->0;
  IF selection IS DISTINCT FROM (directory_row||'{"organizationAdmin":true,"total":2}'::jsonb)
   THEN RAISE EXCEPTION 'admin without grants missing or sorted before mailbox holders'; END IF;
  UPDATE public.organization_users SET is_admin=false WHERE organization=org AND "user"=first_actor;
  change_request:=params||jsonb_build_object('userId',first_actor,'expectedRevision',directory_row->>'revision',
    'grants',jsonb_build_array(jsonb_build_object('mailboxId',box,'manage',true,'sendAs',jsonb_build_array(address))));
  BEGIN
   PERFORM public.webmail('user_mailboxes',change_request||jsonb_build_object('grants',
     jsonb_build_array(jsonb_build_object('mailboxId',first_box,'manage',true,'sendAs','[]'::jsonb))));
   RAISE EXCEPTION 'foreign mailbox grant accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_grants' THEN RAISE; END IF; END;
  BEGIN
   PERFORM public.webmail('user_mailboxes',jsonb_set(change_request,'{grants,0,sendAs}',jsonb_build_array(first_address)));
   RAISE EXCEPTION 'foreign alias grant accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_grants' THEN RAISE; END IF; END;
  directory_row:=public.webmail('user_mailboxes',change_request);
  IF public.webmail('mail_admin_directory',params||'{"query":"pavel novak"}')->0
     IS DISTINCT FROM (directory_row||'{"organizationAdmin":false}'::jsonb)
   THEN RAISE EXCEPTION 'non-admin mailbox holder missing from scoped directory'; END IF;
  IF NOT public.can_send_webmail(box,first_actor,address) OR NOT public.can_manage_webmail(box,first_actor)
   OR directory_row#>>'{mailboxes,0,id}' IS DISTINCT FROM box::text THEN RAISE EXCEPTION 'user mailbox grant'; END IF;
  BEGIN
   PERFORM public.webmail('user_mailboxes',change_request||'{"grants":[]}'::jsonb);
   RAISE EXCEPTION 'stale administrator revision accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_revision_conflict' THEN RAISE; END IF; END;
  IF NOT public.can_send_webmail(box,first_actor,address) THEN RAISE EXCEPTION 'stale edit changed grants'; END IF;
  directory_row:=public.webmail('user_mailboxes',change_request||jsonb_build_object('expectedRevision',directory_row->>'revision','grants','[]'::jsonb));
  IF public.can_read_webmail(box,first_actor) OR NOT public.can_read_webmail(first_box,first_actor)
    OR directory_row->'mailboxes' IS DISTINCT FROM '[]'::jsonb
    OR (SELECT count(*) FROM mail.webmail_audit WHERE organization=org AND action='user_mailboxes' AND actor=person)<>2
   THEN RAISE EXCEPTION 'membership revocation scope or audit'; END IF;
  PERFORM public.webmail('member',params||jsonb_build_object('userId',first_actor));
  IF NOT public.can_read_webmail(box,first_actor) THEN RAISE EXCEPTION 'explicit cross-organization membership'; END IF;
  -- Isolate synthetic pagination and race fixtures from the delivery and quota assertions below.
  DECLARE snapshot jsonb; edit jsonb; stale jsonb; move jsonb; discarded_at timestamptz;
  BEGIN
   PERFORM public.webmail('mailbox',params||jsonb_build_object('name','Private','address','private@'||domain_name));
   PERFORM public.webmail('update',params||jsonb_build_object('ids',jsonb_build_array(msg->>'id'),'folder','inbox'));
   INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,content,deleted_at)
    SELECT box,gen_random_uuid(),gen_random_uuid(),'received','inbox',
     CASE WHEN n=52 THEN '{"initialRead":true}'::jsonb ELSE '{"initialRead":false}'::jsonb END,
     CASE WHEN n=53 THEN now() END FROM generate_series(1,53) n;
   snapshot:=public.webmail('list_snapshot',params||'{"folder":"archive","offset":4,"limit":1,"unread":true}');
   IF snapshot->'rows' IS DISTINCT FROM '[]'::jsonb OR snapshot->'inboxUnread' IS DISTINCT FROM
    jsonb_build_array(jsonb_build_object('mailboxId',box,'count',51))
    THEN RAISE EXCEPTION 'inbox count affected by page, filters, initial state, deletion or implicit admin access'; END IF;
   IF public.webmail('unread_counts',params||jsonb_build_object('organization',first_org))
      IS DISTINCT FROM jsonb_build_object('inboxUnread',snapshot->'inboxUnread')
    THEN RAISE EXCEPTION 'count-only response must match readable inboxes without any message payload'; END IF;
   IF snapshot->'total' IS DISTINCT FROM '0'::jsonb THEN RAISE EXCEPTION 'empty folder count'; END IF;
   snapshot:=public.webmail('list_snapshot',params||'{"folder":"inbox","offset":50,"limit":5,"unread":true}');
   IF snapshot->'total' IS DISTINCT FROM '51'::jsonb OR jsonb_array_length(snapshot->'rows')<>1
    THEN RAISE EXCEPTION 'filtered total must precede offset and limit'; END IF;
   snapshot:=public.webmail('list_snapshot',params||'{"folder":"inbox","offset":100,"limit":1,"unread":true}');
   IF snapshot->'total' IS DISTINCT FROM '51'::jsonb OR snapshot->'rows' IS DISTINCT FROM '[]'::jsonb
    THEN RAISE EXCEPTION 'out-of-range page lost its filtered total'; END IF;
   edit:=public.webmail('save',params||jsonb_build_object('id',gen_random_uuid(),'revision',0,'from',address));
   PERFORM set_config('request.jwt.claim.sub',first_actor::text,true);
   PERFORM set_config('request.jwt.claims',first_claims::text,true);
   snapshot:=public.webmail('list_snapshot',params||'{"folder":"inbox","limit":1}');
   IF snapshot->'rows' IS DISTINCT FROM public.webmail('list',params||'{"folder":"inbox","limit":1}')
    OR snapshot->'inboxUnread' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('mailboxId',box,'count',51))
    THEN RAISE EXCEPTION 'shared read counts, tenant isolation or list compatibility'; END IF;
   snapshot:=public.webmail('list_snapshot',jsonb_build_object('mailboxId',first_box,'organization',org));
   IF jsonb_array_length(snapshot->'inboxUnread')<>2 OR NOT snapshot->'inboxUnread' @> jsonb_build_array(
    jsonb_build_object('mailboxId',first_box,'count',0),jsonb_build_object('mailboxId',second_box,'count',0))
    THEN RAISE EXCEPTION 'readable sibling counts or selected organization spoofing'; END IF;
   BEGIN
    PERFORM public.webmail('discard_draft',edit);
    RAISE EXCEPTION 'other author discarded draft';
   EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_access_denied' THEN RAISE; END IF; END;
   PERFORM set_config('request.jwt.claim.sub',person::text,true);
   PERFORM set_config('request.jwt.claims',claims::text,true);
   stale:=edit;
   edit:=public.webmail('save',edit||'{"text":"Updated"}');
   IF public.webmail('discard_draft',stale)->'current' IS DISTINCT FROM edit
    OR public.webmail('discard_draft',edit-'revision')->'current' IS DISTINCT FROM edit
    THEN RAISE EXCEPTION 'stale or absent discard revision accepted'; END IF;
   IF public.webmail('discard_draft',edit) IS DISTINCT FROM '{"ok":true}'::jsonb THEN RAISE EXCEPTION 'discard failed'; END IF;
   SELECT trashed_at INTO discarded_at FROM mail.webmail_items WHERE mailbox=box AND id=(edit->>'id')::uuid;
   IF discarded_at IS NULL OR public.webmail('discard_draft',edit) IS DISTINCT FROM '{"ok":true}'::jsonb
    OR public.webmail('save',edit)#>>'{current,folder}' IS DISTINCT FROM 'trash'
    THEN RAISE EXCEPTION 'discard retry or stale autosave after discard'; END IF;
   IF NOT EXISTS (SELECT 1 FROM mail.webmail_items WHERE mailbox=box AND id=(edit->>'id')::uuid
    AND trashed_at=discarded_at AND revision=3) THEN RAISE EXCEPTION 'retry changed retention or revision'; END IF;
   move:=params||jsonb_build_object('ids',jsonb_build_array(edit->>'id'),'folder','inbox');
   PERFORM public.webmail('update',move);
   IF NOT public.webmail('discard_draft',edit) @> '{"conflict":true,"current":{"folder":"drafts","text":"Updated","revision":4}}'::jsonb
    THEN RAISE EXCEPTION 'retry discarded a restored draft'; END IF;
   RAISE SQLSTATE 'Z0001';
  EXCEPTION WHEN SQLSTATE 'Z0001' THEN NULL; END;
  -- One live Auth session switches A -> B -> another organization -> A.
  PERFORM set_config('request.jwt.claim.sub',first_actor::text,true);
  PERFORM set_config('request.jwt.claims',first_claims::text,true);
  BEGIN
   PERFORM public.webmail('recipient_suggestions',params||'{"query":"person"}');
   RAISE EXCEPTION 'read-only mailbox yielded recipient suggestions';
  EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'webmail_send_denied' THEN RAISE; END IF; END;
  BEGIN
   PERFORM public.webmail('mail_admin_directory',params);
   RAISE EXCEPTION 'non-admin read mail admin directory';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_admin_denied' THEN RAISE; END IF; END;
  BEGIN
   PERFORM public.webmail('admin',params||'{"classificationSettings":true}');
   RAISE EXCEPTION 'non-admin read classification usage';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_admin_denied' THEN RAISE; END IF; END;
  BEGIN
   PERFORM public.webmail('organization_users',params);
   RAISE EXCEPTION 'non-admin read member directory';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_admin_denied' THEN RAISE; END IF; END;
  BEGIN
   PERFORM public.webmail('user_mailboxes',change_request);
   RAISE EXCEPTION 'non-admin attempted self grant';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_admin_denied' THEN RAISE; END IF; END;
  selection:=public.webmail('context');
  IF jsonb_array_length(selection->'organizations')<>2 OR jsonb_array_length(selection->'mailboxes')<>3
    OR NOT selection->'mailboxes' @> jsonb_build_array(
       jsonb_build_object('id',first_box,'sendAs',jsonb_build_array(first_address),'manage',true),
       jsonb_build_object('id',second_box,'sendAs',jsonb_build_array(second_address),'manage',false),
       jsonb_build_object('id',box,'sendAs','[]'::jsonb,'manage',false))
  THEN RAISE EXCEPTION 'independent mailbox grants'; END IF;
  IF jsonb_array_length(public.webmail('list',jsonb_build_object('mailboxId',first_box)))<>1
   THEN RAISE EXCEPTION 'first mailbox unavailable'; END IF;
  PERFORM public.webmail('save',jsonb_build_object('mailboxId',second_box,'id',gen_random_uuid(),'revision',0,'from',second_address));
  BEGIN
   PERFORM public.webmail('save',jsonb_build_object('mailboxId',second_box,'id',gen_random_uuid(),'revision',0,'from',first_address));
   RAISE EXCEPTION 'first mailbox send-as leaked into second mailbox';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_send_denied' THEN RAISE; END IF; END;
  IF public.webmail('list',jsonb_build_object('mailboxId',second_box))#>>'{0,folder}' IS DISTINCT FROM 'drafts'
   OR public.webmail('list',params)#>>'{0,read}' IS DISTINCT FROM 'true'
   OR public.webmail('list',jsonb_build_object('mailboxId',first_box))#>>'{0,read}' IS DISTINCT FROM 'true'
   OR jsonb_array_length(public.webmail('context')->'mailboxes')<>3
   THEN RAISE EXCEPTION 'mailbox switching changed access or shared read state'; END IF;
  PERFORM set_config('request.jwt.claim.sub',person::text,true);
  PERFORM set_config('request.jwt.claims',claims::text,true);
  DELETE FROM public.organization_users WHERE organization=org AND "user"=first_actor;
  IF public.can_read_webmail(box,first_actor) THEN RAISE EXCEPTION 'stale cross-organization membership'; END IF;
 END LOOP;
 INSERT INTO public.units(title,organization) VALUES('Recipient suggestions fixture',org) RETURNING id INTO contacts_unit;
 INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time)
 VALUES('Recipient suggestions fixture',org,contacts_unit,gen_random_uuid()::text,now(),now()+interval '1 day') RETURNING id INTO contacts_event;
 INSERT INTO public.occasion_users(occasion,"user",is_editor) VALUES(contacts_event,person,false),(contacts_event,first_actor,false);
 IF public.webmail('recipient_suggestions',params||'{"query":"pavel"}')<>'[]'::jsonb
  THEN RAISE EXCEPTION 'participant without event contact rights'; END IF;
 UPDATE public.occasion_users SET is_editor=true WHERE occasion=contacts_event AND "user"=person;
 INSERT INTO public.organization_users(organization,"user",is_admin) VALUES(org,first_actor,true);
 INSERT INTO public.units(title,organization) VALUES('Soukromá jednotka',org) RETURNING id INTO private_contacts_unit;
 INSERT INTO public.unit_users(unit,"user",is_manager,is_editor_view)
 VALUES(contacts_unit,first_actor,true,false),(contacts_unit,person,false,true),(private_contacts_unit,first_actor,true,false);
 DECLARE attendee uuid:=gen_random_uuid(); holder uuid:=gen_random_uuid(); outsider uuid;
 BEGIN
  FOREACH outsider IN ARRAY ARRAY[attendee,holder] LOOP
   INSERT INTO auth.users(id,email) VALUES(outsider,public.format_auth_email(org,outsider::text||'@test.invalid'));
   INSERT INTO public.user_info(id,organization,email_readonly) VALUES(outsider,org,outsider::text||'@test.invalid');
  END LOOP;
  INSERT INTO public.occasion_users(occasion,"user",is_editor) VALUES(contacts_event,attendee,false);
  INSERT INTO public.unit_users(unit,"user",is_manager) VALUES(contacts_unit,holder,true);
  IF public.webmail('organization_users',params)#>>'{0,total}' IS DISTINCT FROM '4'
    OR public.webmail('mail_admin_directory',params)#>>'{0,total}' IS DISTINCT FROM '2'
    OR public.webmail('mail_admin_directory',params||jsonb_build_object('query',attendee))<>'[]'::jsonb
    OR public.webmail('mail_admin_directory',params||jsonb_build_object('query',holder))<>'[]'::jsonb
   THEN RAISE EXCEPTION 'attendee or unit manager exposed in mail admin directory'; END IF;
 END;
 -- Resolve the stored sender in the reader's scope, independently of send-as.
 DECLARE profile_id uuid:=gen_random_uuid(); request jsonb:=jsonb_build_object('mailboxId',box,'messageId',profile_id);
  sender_email text:=(SELECT email_readonly FROM public.user_info WHERE id=first_actor);
  auto_id uuid:=gen_random_uuid(); manual_id uuid:=gen_random_uuid(); older_id uuid:=gen_random_uuid();
  sent_filter jsonb:=params||'{"folder":"sent"}'::jsonb;
 BEGIN
  INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,content) VALUES
   (box,profile_id,profile_id,'received','inbox',jsonb_build_object('from',upper(sender_email))),
   (box,auto_id,profile_id,'outgoing','sent','{"automatic":true}'),
   (box,manual_id,profile_id,'outgoing','sent','{}'),
   (box,older_id,profile_id,'received','sent','{"archivedSource":true,"gmailLabels":["Sent"]}');
  IF jsonb_array_length(public.webmail('list',sent_filter))<>2
   OR public.webmail('list_snapshot',sent_filter)->'rows' @> jsonb_build_array(jsonb_build_object('id',auto_id))
   OR NOT public.webmail('list',sent_filter) @> jsonb_build_array(jsonb_build_object('id',manual_id),jsonb_build_object('id',older_id))
   OR NOT public.webmail('list',params||'{"allMail":true}') @> jsonb_build_array(jsonb_build_object('id',auto_id))
   OR NOT public.webmail('thread',params||jsonb_build_object('threadId',profile_id)) @> jsonb_build_array(jsonb_build_object('id',auto_id))
   THEN RAISE EXCEPTION 'Sent must hide only automated replies and keep them available outside Sent'; END IF;
  UPDATE mail.webmail_members SET send_as='{}',manage=false WHERE mailbox=box AND actor=person;
  IF public.webmail('sender_profile',request) IS DISTINCT FROM
    '{"name":"Pavel Novák","events":[{"title":"Recipient suggestions fixture","role":"participant"}]}'::jsonb
   THEN RAISE EXCEPTION 'read-only mailbox participant profile'; END IF;
  UPDATE public.occasion_users SET data='{"is_volunteer":true}' WHERE occasion=contacts_event AND "user"=first_actor;
  IF public.webmail('sender_profile',request)#>>'{events,0,role}' IS DISTINCT FROM 'volunteer'
   THEN RAISE EXCEPTION 'authorized volunteer role'; END IF;
  BEGIN
   PERFORM public.webmail('sender_profile',request||jsonb_build_object('mailboxId',first_box));
   RAISE EXCEPTION 'foreign mailbox profile lookup allowed';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_access_denied' THEN RAISE; END IF; END;
  BEGIN
   PERFORM public.webmail('sender_profile',request||jsonb_build_object('email',sender_email));
   RAISE EXCEPTION 'arbitrary sender profile input accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_request' THEN RAISE; END IF; END;
  PERFORM set_config('request.jwt.claim.sub',first_actor::text,true);
  PERFORM set_config('request.jwt.claims',first_claims::text,true);
  IF public.webmail('sender_profile',request) IS DISTINCT FROM 'null'::jsonb
    OR public.webmail('sender_profile',request||jsonb_build_object('mailboxId',first_box)) IS DISTINCT FROM 'null'::jsonb
   THEN RAISE EXCEPTION 'shared mailbox granted event visibility or resolved wrong mailbox'; END IF;
  PERFORM set_config('request.jwt.claim.sub',person::text,true);
  PERFORM set_config('request.jwt.claims',claims::text,true);
  UPDATE public.user_info SET email_readonly=sender_email WHERE id=person;
  IF public.webmail('sender_profile',request) IS DISTINCT FROM 'null'::jsonb
   THEN RAISE EXCEPTION 'ambiguous participant profile exposed'; END IF;
  RAISE SQLSTATE 'Z0001';
 EXCEPTION WHEN SQLSTATE 'Z0001' THEN NULL; END;
 directory_row:=public.webmail('recipient_suggestions',params||'{"query":"novak pavel"}')->0;
 IF directory_row->>'name' IS DISTINCT FROM 'Pavel Novák'
  OR directory_row->>'organizationAdmin' IS DISTINCT FROM 'true'
  OR directory_row->'units' IS DISTINCT FROM '[{"title":"Recipient suggestions fixture","role":"manager"}]'::jsonb
  OR (public.webmail('recipient_suggestions',params||'{"query":"NOVÁK"}')->0) IS DISTINCT FROM directory_row
  OR (public.webmail('recipient_suggestions',params||'{"query":"pavel novak"}')->0) IS DISTINCT FROM directory_row
  THEN RAISE EXCEPTION 'accent-folded surname query or scoped contact roles'; END IF;
 UPDATE public.organization_users SET is_admin=false WHERE organization=org AND "user"=person;
 UPDATE public.unit_users SET is_editor_view=false WHERE unit=contacts_unit AND "user"=person;
 directory_row:=public.webmail('recipient_suggestions',params||'{"query":"novak"}')->0;
 IF directory_row->>'name' IS DISTINCT FROM 'Pavel Novák' OR directory_row ?| ARRAY['organizationAdmin','units']
  THEN RAISE EXCEPTION 'unreadable directory roles exposed'; END IF;
 UPDATE public.organization_users SET is_admin=true WHERE organization=org AND "user"=person;
 UPDATE public.organization_users SET is_hidden=true WHERE organization=org AND "user"=first_actor;
 IF public.webmail('recipient_suggestions',params||'{"query":"pavel"}')<>'[]'::jsonb
  THEN RAISE EXCEPTION 'hidden participant exposed'; END IF;
 PERFORM public.webmail('configure',params||'{"mailboxQuotaBytes":1048576,"trashRetentionDays":2}');
 IF public.webmail('context')#>>'{organizations,0,mailboxQuotaBytes}' IS DISTINCT FROM '1048576'
   THEN RAISE EXCEPTION 'custom quota'; END IF;
 BEGIN
  PERFORM public.webmail_register_upload(params||jsonb_build_object('id',extra,'userId',person,'name','doc.pdf','type','application/pdf','size',1048576));
  RAISE EXCEPTION 'quota not enforced';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_quota_exceeded' THEN RAISE; END IF; END;
 IF public.webmail_receive(inbound||jsonb_build_object('rawSize',1048576,'digest',repeat('b',64),
    'rawKey',replace(inbound->>'rawKey',repeat('a',64),repeat('b',64))))->>'quotaExceeded' IS DISTINCT FROM 'true'
   THEN RAISE EXCEPTION 'incoming quota not enforced'; END IF;
 jobs:=public.webmail_purge_batch();
 IF jsonb_array_length(jobs)<>1 OR public.webmail_purge_batch()<>'[]'::jsonb THEN RAISE EXCEPTION 'purge claim not exclusive'; END IF;
 UPDATE mail.webmail_purge_jobs SET available_at=now()-interval '1 minute' WHERE id=(jobs#>>'{0,id}')::uuid;
 IF public.webmail_purge_batch() IS DISTINCT FROM jobs OR public.webmail_purge_ack(ARRAY[(jobs#>>'{0,id}')::uuid])->>'count'<>'1'
  THEN RAISE EXCEPTION 'purge retry or acknowledgment'; END IF;
 UPDATE mail.webmail_members SET manage=false WHERE mailbox=box AND actor=person;
 BEGIN
  PERFORM public.webmail('save',params||jsonb_build_object('id',draft,'revision',0,'from','alias@'||domain_name));
  RAISE EXCEPTION 'ordinary mailbox member sent from an ungranted alias';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_send_denied' THEN RAISE; END IF; END;
 UPDATE mail.webmail_members SET manage=true WHERE mailbox=box AND actor=person;
 PERFORM public.webmail_register_upload(params||jsonb_build_object('id',upload,'userId',person,'name','doc.pdf','type','application/pdf','size',42));
 payload:=params||jsonb_build_object('id',draft,'revision',0,'replyToId',msg->>'id','subject','Re: Reply',
  'from',address,'to',jsonb_build_array('one@test.invalid'),
  'bcc',jsonb_build_array('hidden@test.invalid'),'attachments',jsonb_build_array(jsonb_build_object('id',upload,'name','fake')));
 BEGIN
  PERFORM public.webmail('save',payload||jsonb_build_object('attachments',jsonb_build_array(jsonb_build_object('id',gen_random_uuid()))));
  RAISE EXCEPTION 'forged attachment allowed';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_attachments' THEN RAISE; END IF; END;
 msg:=public.webmail('save',payload||'{"automatic":true}');
 IF msg ? 'automatic' THEN RAISE EXCEPTION 'manual draft forged an automatic reply'; END IF;
 IF public.webmail('attachment_scope',params||jsonb_build_object('messageId',draft,'attachmentId',upload))->>'key'
   IS DISTINCT FROM 'mail/'||box||'/uploads/'||upload THEN RAISE EXCEPTION 'upload path'; END IF;
 IF jsonb_array_length(public.webmail('thread',params||jsonb_build_object('threadId',msg->>'threadId')))<>2
   THEN RAISE EXCEPTION 'mailbox thread projection'; END IF;
 IF public.webmail('get',params||jsonb_build_object('id',msg->>'replyToId'))->'replied' IS DISTINCT FROM 'false'::jsonb
  THEN RAISE EXCEPTION 'draft shown as a sent reply'; END IF;
 IF msg#>>'{attachments,0,name}' IS DISTINCT FROM 'doc.pdf' OR public.webmail('save',payload)->>'conflict' IS DISTINCT FROM 'true'
  THEN RAISE EXCEPTION 'attachment integrity or stale write'; END IF;
 PERFORM public.webmail_register_upload(params||jsonb_build_object('id',extra,'userId',person,'name','unused.pdf','type','application/pdf','size',42));
 UPDATE mail.webmail_uploads SET created_at=now()-interval '2 days' WHERE mailbox=box;
 jobs:=public.webmail_purge_batch();
 IF jsonb_array_length(jobs)<>1 OR jobs#>>'{0,key}' IS DISTINCT FROM 'mail/'||box||'/uploads/'||extra
   OR NOT EXISTS(SELECT 1 FROM mail.webmail_uploads WHERE mailbox=box AND id=upload)
   THEN RAISE EXCEPTION 'purge failed to protect referenced uploads'; END IF;
 PERFORM public.webmail_purge_ack(ARRAY[(jobs#>>'{0,id}')::uuid]);
 msg:=public.webmail('save',msg||'{"text":"Hello"}');
 IF msg->>'revision'<>'2' THEN RAISE EXCEPTION 'draft revision failed'; END IF;
 DECLARE
  recipient_key text:=public.abuse_recipient_key_v1('one@test.invalid');
  bucket timestamptz:=date_trunc('minute',statement_timestamp());
  limit_detail text;
 BEGIN
  INSERT INTO public.abuse_budget_usage VALUES
   ('email.ordinary.recipient.burst',recipient_key,bucket,10,bucket+interval '2 minutes'),
   ('email.webmail.recipient.burst',recipient_key,bucket,30,bucket+interval '2 minutes');
  BEGIN
   PERFORM public.webmail('send',msg);
   RAISE EXCEPTION 'webmail accepted a submission over the recipient limit';
  EXCEPTION WHEN SQLSTATE 'PT429' THEN
   GET STACKED DIAGNOSTICS limit_detail=PG_EXCEPTION_DETAIL;
   IF (limit_detail::jsonb->>'ruleKey') IS DISTINCT FROM 'email.webmail.recipient.burst'
    OR coalesce((limit_detail::jsonb->>'retryAfterSeconds')::int,0) NOT BETWEEN 1 AND 120
   THEN RAISE EXCEPTION 'wrong webmail limit response: %',limit_detail; END IF;
  END;
  IF EXISTS(SELECT FROM mail.webmail_deliveries WHERE mailbox=box AND item=draft)
   OR (public.webmail('get',msg)->>'folder') IS DISTINCT FROM 'drafts'
  THEN RAISE EXCEPTION 'recipient limit partially sent a draft'; END IF;
  UPDATE public.abuse_budget_usage SET amount=9
   WHERE rule_key='email.webmail.recipient.burst' AND scope_id=recipient_key AND bucket_at=bucket;
 END;
 sent:=public.webmail('send',msg||jsonb_build_object('sendAt',now()+interval '1 day'));
 IF public.webmail('discard_draft',sent)->>'conflict' IS DISTINCT FROM 'true'
  THEN RAISE EXCEPTION 'discard moved scheduled mail'; END IF;
 PERFORM public.webmail('send',msg);
 IF (SELECT count(*) FROM mail.webmail_deliveries WHERE mailbox=box)<>2 OR sent->>'status' IS DISTINCT FROM 'scheduled'
  OR public.webmail('save',msg)->>'conflict' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'duplicate send or stale autosave'; END IF;
 msg:=public.webmail('cancel',params||jsonb_build_object('id',draft));
 IF msg->>'revision'<>'3' OR msg->>'folder'<>'drafts' THEN RAISE EXCEPTION 'cancel failed'; END IF;
 PERFORM public.webmail('send',msg);
 PERFORM public.webmail('configure',params||'{"enabled":false}');
 IF public.can_read_webmail(box,person) OR public.webmail_resolve_recipient(address) IS NULL
  OR EXISTS(SELECT 1 FROM public.email_messages WHERE organization=org AND message_kind='webmail' AND workflow_state='pending')
  THEN RAISE EXCEPTION 'switch isolation'; END IF;
 PERFORM public.webmail('configure',params||'{"enabled":true}');
 IF public.webmail('get',msg)->>'status'<>'paused' THEN RAISE EXCEPTION 'must require review'; END IF;
 msg:=public.webmail('cancel',msg);
 PERFORM public.webmail('send',msg);
 UPDATE public.email_messages SET lease_token=attempt,lease_until=now()+interval '1 minute',workflow_state='preparing'
 WHERE organization=org AND message_kind='webmail' AND recipient='one@test.invalid' AND workflow_state='pending' RETURNING * INTO STRICT stored;
 DECLARE
  recipient_key text:=public.abuse_recipient_key_v1(stored.recipient);
  bucket timestamptz:=date_trunc('minute',statement_timestamp());
 BEGIN
  INSERT INTO public.abuse_budget_usage VALUES
   ('email.send.ordinary.recipient.burst',recipient_key,bucket,10,bucket+interval '2 minutes'),
   ('email.send.webmail.recipient.burst',recipient_key,bucket,9,bucket+interval '2 minutes');
  PERFORM public.charge_email_send_recipient_internal_v1(stored);
  IF (SELECT amount FROM public.abuse_budget_usage
      WHERE rule_key='email.send.webmail.recipient.burst' AND scope_id=recipient_key AND bucket_at=bucket)
     IS DISTINCT FROM 10::bigint
  THEN RAISE EXCEPTION 'webmail dispatch did not meter its own recipient budget'; END IF;
 END;
 IF NOT public.webmail_intent_valid_internal(stored) OR public.get_webmail_render_context(stored.message_id,attempt) ? 'bcc'
  OR public.get_webmail_render_context(stored.message_id,attempt)->'references' IS DISTINCT FROM '["root@example.invalid","middle@example.invalid"]'::jsonb
  OR public.get_webmail_render_context(stored.message_id,attempt)->>'inReplyTo' IS DISTINCT FROM 'hello@example.invalid'
  THEN RAISE EXCEPTION 'recipient privacy or threading'; END IF;
 BEGIN
  PERFORM public.webmail('cancel',msg);
  RAISE EXCEPTION 'cancellation passed claim fence';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_already_claimed' THEN RAISE; END IF; END;
 IF (SELECT count(*) FROM public.email_messages WHERE organization=org AND message_kind='webmail' AND workflow_state='pending')<>1
   THEN RAISE EXCEPTION 'partial cancellation'; END IF;
 -- A shared sender address cannot identify the operator. Test actual
 -- acceptance independently of read flags, page boundaries and message IDs.
 BEGIN
  UPDATE mail.webmail_items SET folder='inbox' WHERE mailbox=box AND id=(msg->>'replyToId')::uuid;
  IF public.webmail('list_snapshot',params||'{"folder":"inbox"}')#>'{rows,0,threadParticipants}' IS NOT NULL
   OR public.webmail('get',params||jsonb_build_object('id',msg->>'replyToId'))->'replied' IS DISTINCT FROM 'false'::jsonb
   THEN RAISE EXCEPTION 'pending reply shown as sent'; END IF;
  UPDATE public.email_messages SET workflow_state='accepted',accepted_at=now(),lease_until=NULL,lease_token=NULL
   WHERE message_id=stored.message_id;
  BEGIN
   UPDATE public.email_messages q SET workflow_state='accepted',accepted_at=now()
    FROM mail.webmail_deliveries d WHERE d.queue_id=q.message_id AND d.mailbox=box
     AND d.item=draft AND d.revision=(msg->>'revision')::int AND q.workflow_state='pending';
   IF NOT EXISTS(SELECT FROM public.webmail_export_selection_internal(box,person,'{"folders":["sent"]}') s
      WHERE s.item=draft AND s.bcc_from=address)
    OR NOT EXISTS(SELECT FROM public.webmail_export_selection_internal(box,first_actor,'{"folders":["sent"]}') s
      WHERE s.item=draft AND s.bcc_from=address)
   THEN RAISE EXCEPTION 'Sent export must follow delivery and Bcc visibility'; END IF;
   selection:=public.webmail('get',params||jsonb_build_object('id',draft));
   IF selection->>'direction' IS DISTINCT FROM 'outgoing'
    OR selection->'bcc' IS DISTINCT FROM '["hidden@test.invalid"]'::jsonb
    OR NOT (selection->'delivery' ? 'hidden@test.invalid') THEN
    RAISE EXCEPTION 'authorized Sent reader lost Bcc delivery details';
   END IF;
   PERFORM set_config('request.jwt.claim.sub',first_actor::text,true);
   PERFORM set_config('request.jwt.claims',first_claims::text,true);
   selection:=public.webmail('get',params||jsonb_build_object('id',draft));
   IF selection->'bcc' IS DISTINCT FROM '["hidden@test.invalid"]'::jsonb
    OR NOT (selection->'delivery' ? 'hidden@test.invalid')
    OR NOT (selection->'delivery' ? 'one@test.invalid')
    OR public.webmail('list_snapshot',params||'{"folder":"sent","query":"hidden@test.invalid"}')->'rows' IS DISTINCT FROM '[]'::jsonb
    THEN RAISE EXCEPTION 'shared Sent reader lost Bcc details'; END IF;
   DELETE FROM mail.webmail_members WHERE mailbox=box AND actor=first_actor;
   IF public.get_email_delivery_page(NULL,p_kind=>'webmail',p_organization=>org) IS DISTINCT FROM '[]'::jsonb
    THEN RAISE EXCEPTION 'organization report exposed personal mailbox deliveries'; END IF;
   BEGIN
    PERFORM public.get_email_delivery_detail(stored.message_id);
    RAISE EXCEPTION 'organization report exposed personal mailbox delivery detail';
   EXCEPTION WHEN raise_exception THEN
    IF SQLERRM<>'email_read_denied' THEN RAISE; END IF;
   END;
   PERFORM set_config('request.jwt.claim.sub',person::text,true);
   PERFORM set_config('request.jwt.claims',claims::text,true);
   UPDATE mail.webmail_members SET send_as='{}' WHERE mailbox=box AND actor=person;
   selection:=public.webmail('get',params||jsonb_build_object('id',draft));
   IF selection->'bcc' IS DISTINCT FROM '["hidden@test.invalid"]'::jsonb
    OR NOT (selection->'delivery' ? 'hidden@test.invalid')
    THEN RAISE EXCEPTION 'shared Sent reader lost Bcc when sending grant was removed'; END IF;
   RAISE SQLSTATE 'P0101';
  EXCEPTION WHEN SQLSTATE 'P0101' THEN NULL;
  END;
  INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,content) VALUES
   (box,gen_random_uuid(),(msg->>'threadId')::uuid,'received','archive','{"from":"PERSON@test.invalid"}'),
   (box,gen_random_uuid(),(msg->>'threadId')::uuid,'received','spam','{"from":"spam@test.invalid"}'),
   (first_box,gen_random_uuid(),(msg->>'threadId')::uuid,'received','inbox','{"from":"other@test.invalid"}');
  selection:=public.webmail('list_snapshot',params||'{"folder":"inbox","limit":1}')#>'{rows,0,threadParticipants}';
  IF jsonb_array_length(selection) IS DISTINCT FROM 2 OR NOT selection @> jsonb_build_array(
    jsonb_build_object('from',address,'sentByViewer',true),
    jsonb_build_object('fromName','Alice Nováková','from','person@test.invalid','sentByViewer',false))
    OR (SELECT public.webmail_item_internal(i,first_actor)->'sentByViewer' FROM mail.webmail_items i
     WHERE i.mailbox=box AND i.id=draft) IS DISTINCT FROM 'false'::jsonb
   THEN RAISE EXCEPTION 'thread participant scope or sender ownership'; END IF;
  DECLARE
   original_id uuid:=(msg->>'replyToId')::uuid;
   thread_id uuid:=(msg->>'threadId')::uuid;
   other_id uuid; changed_id uuid; reply_id uuid; other_ses_reply uuid; snapshot jsonb;
   inbox jsonb:=params||'{"folder":"inbox","conversations":true,"limit":1}';
   -- Isolate thread ordering from unrelated inbox fixtures.
   receive jsonb:=inbound||'{"autoReplyAllowed":false,"references":[],"inReplyTo":null}';
  BEGIN
   UPDATE mail.webmail_items SET changed_at=now()-interval '2 hours' WHERE mailbox=box AND id=original_id;
   other_id:=(public.webmail_receive(receive||jsonb_build_object('digest',repeat('1',64),'messageId','<same@example.invalid>',
    'rawKey','mail/'||box||'/incoming/'||repeat('1',64)||'/'||gen_random_uuid()||'/original.eml'))->>'id')::uuid;
   UPDATE mail.webmail_items SET changed_at=now()-interval '1 hour' WHERE mailbox=box AND id=other_id;
   UPDATE public.email_messages SET workflow_state='dead',accepted_at=NULL WHERE message_id=stored.message_id;
   IF public.webmail('get',params||jsonb_build_object('id',original_id))->'replied' IS DISTINCT FROM 'false'::jsonb
    OR public.webmail('list_snapshot',inbox)#>>'{rows,0,id}' IS DISTINCT FROM other_id::text
    THEN RAISE EXCEPTION 'failed reply affected Inbox activity'; END IF;
   UPDATE public.email_messages SET workflow_state='accepted',accepted_at=now(),provider_message_id='reply-fixture'
    WHERE message_id=stored.message_id;
   UPDATE mail.webmail_items SET content=content||'{"automatic":true}' WHERE mailbox=box AND id=draft;
   IF public.webmail('get',params||jsonb_build_object('id',original_id))->'replied' IS DISTINCT FROM 'false'::jsonb
    THEN RAISE EXCEPTION 'automatic reply marked the message as answered'; END IF;
   UPDATE mail.webmail_items SET content=content-'automatic' WHERE mailbox=box AND id=draft;
   snapshot:=public.webmail('list_snapshot',inbox||'{"offset":1}');
   IF NOT snapshot @> jsonb_build_object('total',2,'rows',jsonb_build_array(
    jsonb_build_object('id',original_id,'replied',true,'date',now()-interval '2 hours')))
    OR public.webmail('list_snapshot',inbox)#>>'{rows,0,id}' IS DISTINCT FROM other_id::text
    THEN RAISE EXCEPTION 'accepted reply changed Inbox order or did not mark the original: %', snapshot; END IF;
   reply_id:=(public.webmail_receive(receive||jsonb_build_object('digest',repeat('2',64),'messageId','<reply@example.invalid>',
    'from','someone-else@example.invalid','subject','Re: Reply','inReplyTo','<reply-fixture@email.amazonses.com>',
    'references',jsonb_build_array('<same@example.invalid>'),
    'rawKey','mail/'||box||'/incoming/'||repeat('2',64)||'/'||gen_random_uuid()||'/original.eml'))->>'id')::uuid;
   UPDATE mail.webmail_items SET changed_at=now()+interval '1 minute' WHERE mailbox=box AND id=reply_id;
   IF public.webmail('get',params||jsonb_build_object('id',reply_id))->>'replyToId' IS DISTINCT FROM draft::text
    THEN RAISE EXCEPTION 'SES reply did not store the mapped parent'; END IF;
   snapshot:=public.webmail('list_snapshot',inbox);
   IF NOT snapshot @> jsonb_build_object('total',2,'rows',jsonb_build_array(
    jsonb_build_object('id',reply_id,'replied',false,'conversationRead',false,'date',now()+interval '1 minute')))
    OR public.webmail('thread',params||jsonb_build_object('threadId',thread_id))#>>'{0,id}' IS DISTINCT FROM original_id::text
    OR public.webmail('thread',params||jsonb_build_object('threadId',thread_id))->-1->>'id' IS DISTINCT FROM reply_id::text
    THEN RAISE EXCEPTION 'incoming reply was split, misplaced or marked as answered'; END IF;
   UPDATE mail.webmail_items SET seen=(id=reply_id) WHERE mailbox=box AND id IN (original_id,reply_id);
   IF NOT public.webmail('list_snapshot',inbox) @> jsonb_build_object('rows',jsonb_build_array(
    jsonb_build_object('id',reply_id,'read',true,'conversationRead',false)))
    THEN RAISE EXCEPTION 'Inbox ignored an older unread message in the group'; END IF;
   changed_id:=(public.webmail_receive(receive||jsonb_build_object('digest',repeat('3',64),'messageId','<changed@example.invalid>',
    'subject','Different subject','inReplyTo','<hello@example.invalid>',
    'rawKey','mail/'||box||'/incoming/'||repeat('3',64)||'/'||gen_random_uuid()||'/original.eml'))->>'id')::uuid;
   IF public.webmail('get',params||jsonb_build_object('id',changed_id))->>'threadId' IS DISTINCT FROM changed_id::text
    THEN RAISE EXCEPTION 'changed subject merged into old thread'; END IF;
   UPDATE public.email_messages q SET workflow_state='accepted',accepted_at=now(),provider_message_id='other-ses-recipient'
    FROM mail.webmail_deliveries d WHERE q.message_id=d.queue_id AND d.mailbox=box AND d.item=draft
     AND d.revision=(msg->>'revision')::int AND q.workflow_state='pending';
   other_ses_reply:=(public.webmail_receive(receive||jsonb_build_object('digest',repeat('4',64),
    'from','another-attendee@example.invalid','subject','AW: Reply','inReplyTo','<other-ses-recipient@amazonses.com>',
    'rawKey','mail/'||box||'/incoming/'||repeat('4',64)||'/'||gen_random_uuid()||'/original.eml'))->>'id')::uuid;
   IF NOT public.webmail('get',params||jsonb_build_object('id',other_ses_reply)) @>
    jsonb_build_object('threadId',thread_id,'replyToId',draft)
    THEN RAISE EXCEPTION 'second SES recipient did not resolve to the same outgoing revision'; END IF;
  END;
  RAISE SQLSTATE 'Z0001';
 EXCEPTION WHEN SQLSTATE 'Z0001' THEN NULL; END;
 PERFORM public.webmail('update',params||jsonb_build_object('ids',jsonb_build_array(msg->>'replyToId'),'folder','trash'));
 IF public.webmail_purge_batch()<>'[]'::jsonb THEN RAISE EXCEPTION 'trash removed before retention expired'; END IF;
 UPDATE mail.webmail_items SET trashed_at=now()-interval '3 days' WHERE mailbox=box AND folder='trash';
 jobs:=public.webmail_purge_batch();
 IF jsonb_array_length(jobs)<>1 OR jobs#>>'{0,key}' IS DISTINCT FROM inbound->>'rawKey'
   OR EXISTS(SELECT FROM mail.webmail_items WHERE mailbox=box AND kind='received' AND (purged_at IS NULL OR content<>'{}'::jsonb OR from_name IS NOT NULL))
   OR NOT EXISTS(SELECT FROM mail.webmail_uploads WHERE mailbox=box AND id=upload)
   THEN RAISE EXCEPTION 'retention did not protect active send or detach expired mail'; END IF;
 -- Workspace migration is service-only, targets an exact primary address and never sends.
 PERFORM public.webmail('configure',params||'{"enabled":false,"receive":false}');
 IF has_function_privilege('authenticated','public.webmail_import_workspace(jsonb)','EXECUTE')
    OR has_table_privilege('authenticated','mail.webmail_workspace_imports','SELECT')
    OR public.webmail_workspace_target(org,'alias@'||domain_name) IS NOT NULL
    OR public.webmail_workspace_target(org+1,address) IS NOT NULL
    OR public.webmail_workspace_target(org,address)->>'mailboxId' IS DISTINCT FROM box::text
 THEN RAISE EXCEPTION 'workspace target isolation'; END IF;
 archive_data:=params||jsonb_build_object('recipient',address,'sourceKey','gmail:one','sourceThread','topic','sourceAccount',repeat('a',64),
  'singleParent',true,'inReplyTo','<prior@example.invalid>',
  'digest',repeat('c',64),'rawSize',335,'rawSha256',repeat('d',64),'subject','Reply','from','user@test.invalid',
  'to',jsonb_build_array('legacy-recipient@test.invalid'),'bcc',jsonb_build_array('private@test.invalid'),
  'read',true,'starred',true,'gmailLabels',jsonb_build_array('Sent','Saved'),
  'folder','sent','date','2018-03-04T10:00:00Z','rawKey','mail/'||box||'/incoming/'||repeat('c',64)||'/'||gen_random_uuid()||'/original.eml');
 BEGIN
  PERFORM public.webmail_import_workspace(archive_data||jsonb_build_object('mailboxId',first_box));
  RAISE EXCEPTION 'cross-mailbox import';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_invalid_target' THEN RAISE; END IF; END;
 archive_data:=archive_data||'{"fromName":"Pavel Novák"}';
 archived:=public.webmail_import_workspace(archive_data);
 IF (SELECT content->'rfcReferences' FROM mail.webmail_items WHERE mailbox=box AND id=(archived->>'id')::uuid)
     IS DISTINCT FROM '["prior@example.invalid"]'::jsonb THEN RAISE EXCEPTION 'archive single parent fallback'; END IF;
 IF archived->>'duplicate' IS DISTINCT FROM 'false' OR public.webmail_import_workspace(archive_data)->>'duplicate' IS DISTINCT FROM 'true'
  THEN RAISE EXCEPTION 'workspace retry'; END IF;
 BEGIN
  PERFORM public.webmail_import_workspace(archive_data||'{"rawSize":550}');
  RAISE EXCEPTION 'source key collision accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_source_conflict' THEN RAISE; END IF; END;
 next_item:=public.webmail_import_workspace(archive_data||jsonb_build_object('sourceKey','gmail:two','folder','drafts',
   'digest',repeat('e',64),'rawKey',replace(archive_data->>'rawKey',repeat('c',64),repeat('e',64))));
 receipts:=public.webmail_workspace_receipts(org,address,ARRAY['gmail:one','gmail:two','not-seen']);
 IF jsonb_array_length(receipts)<>2 OR receipts#>>'{0,rawSha256}' IS DISTINCT FROM repeat('d',64)
   OR (public.webmail_workspace_counts(org,address)->>'rawBytes')::int<>670
   OR (SELECT count(*) FROM mail.webmail_deliveries WHERE mailbox=box)<>6
  THEN RAISE EXCEPTION 'archive receipts or unexpected outbound'; END IF;
 PERFORM public.webmail('configure',params||'{"enabled":true}');
 archived:=public.webmail('get',archived);
 IF NOT archived @> '{"fromName":"Pavel Novák","sentByViewer":false}'::jsonb
  THEN RAISE EXCEPTION 'historical Sent attributed to current viewer'; END IF;
 IF NOT public.webmail('attachment_scope',params||jsonb_build_object('messageId',archived->>'id','raw',true))
  @> jsonb_build_object('key',archive_data->>'rawKey','allowRawBcc',true)
  THEN RAISE EXCEPTION 'historical Sent original unavailable'; END IF;
 BEGIN
  UPDATE mail.webmail_items i SET folder='inbox',content=i.content-'gmailLabels'
   WHERE i.mailbox=box AND i.id=(archived->>'id')::uuid;
  IF public.webmail('get',archived)->'bcc' IS DISTINCT FROM '[]'::jsonb THEN
   RAISE EXCEPTION 'incoming copy exposed hidden recipients'; END IF;
  PERFORM public.webmail('attachment_scope',params||jsonb_build_object('messageId',archived->>'id','raw',true));
  RAISE EXCEPTION 'incoming original with hidden recipients available';
 EXCEPTION WHEN insufficient_privilege THEN
  IF SQLERRM<>'webmail_original_denied' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM public.webmail('attachment_scope',params||jsonb_build_object('messageId',draft,'raw',true));
  RAISE EXCEPTION 'outgoing original exposed';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_original_missing' THEN RAISE; END IF; END;
 IF archived->>'status' IS DISTINCT FROM 'imported' OR archived->>'read' IS DISTINCT FROM 'true' OR archived->>'starred'<>'true'
   OR archived->'bcc' IS DISTINCT FROM '["private@test.invalid"]'::jsonb OR archived->'labels'<>'["Sent","Saved"]'
   OR (archived->>'date')::timestamptz<>'2018-03-04T10:00:00Z'::timestamptz
   OR jsonb_array_length(public.webmail('thread',archived))<>2
   OR public.webmail('save',public.webmail('get',next_item)||jsonb_build_object('from',address))->>'conflict' IS DISTINCT FROM 'true'
 THEN RAISE EXCEPTION 'archive projection or immutability'; END IF;
 IF public.webmail('recipient_suggestions',params||'{"query":"legacy-recipient"}')#>>'{0,email}' IS DISTINCT FROM 'legacy-recipient@test.invalid'
  OR public.webmail('recipient_suggestions',params||'{"query":"private"}')<>'[]'::jsonb
  OR public.webmail('recipient_suggestions',params||'{"query":"hidden"}')<>'[]'::jsonb
 THEN RAISE EXCEPTION 'archived Sent suggestions or Bcc privacy'; END IF;
 -- The original Gmail folder must not start a local deletion timer.
 archived:=public.webmail_import_workspace(archive_data||jsonb_build_object('sourceKey','gmail:trash','folder','trash',
   'digest',repeat('f',64),'rawKey',replace(archive_data->>'rawKey',repeat('c',64),repeat('f',64))));
 IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=box AND id=(archived->>'id')::uuid
   AND folder='trash' AND trashed_at IS NULL AND deleted_at IS NULL)
   OR public.webmail_purge_batch()<>'[]'::jsonb THEN RAISE EXCEPTION 'import started trash expiry'; END IF;
 IF (SELECT value->'hasImportedHistory' FROM jsonb_array_elements(public.webmail('context')->'mailboxes')
       WHERE value->>'id'=box::text) IS DISTINCT FROM 'true'::jsonb
  OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(public.webmail('list_snapshot',params||'{"allMail":true}')->'rows')
       WHERE value->>'subject'='Reply' AND value->>'folder'='sent')
  OR EXISTS (SELECT 1 FROM jsonb_array_elements(public.webmail('list_snapshot',params||'{"allMail":true}')->'rows')
       WHERE value->>'folder' IN ('trash','spam','drafts','outbox'))
 THEN RAISE EXCEPTION 'combined history excludes archived Sent or includes special folders'; END IF;
 payload:=params||jsonb_build_object('ids',jsonb_build_array(archived->>'id'));
 PERFORM public.webmail('update',payload||'{"folder":"archive"}');
 IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(public.webmail('list_snapshot',params||'{"allMail":true}')->'rows')
      WHERE value->>'id'=archived->>'id' AND value->>'folder'='archive')
 THEN RAISE EXCEPTION 'combined history omitted an archived original'; END IF;
 PERFORM public.webmail('update',payload||'{"folder":"trash"}');
 IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=box AND id=(archived->>'id')::uuid AND trashed_at IS NOT NULL)
   THEN RAISE EXCEPTION 'manual move did not start trash expiry'; END IF;
 UPDATE mail.webmail_items SET trashed_at=now()-interval '3 days' WHERE mailbox=box AND id=(archived->>'id')::uuid;
 IF public.webmail_purge_batch()#>>'{0,key}' IS DISTINCT FROM replace(archive_data->>'rawKey',repeat('c',64),repeat('f',64))
   THEN RAISE EXCEPTION 'manually trashed archive did not expire'; END IF;
 archived:=public.webmail_import_workspace(archive_data||jsonb_build_object('sourceKey','gmail:empty','folder','trash',
   'digest',repeat('0',64),'rawKey',replace(archive_data->>'rawKey',repeat('c',64),repeat('0',64))));
 PERFORM public.webmail('empty_trash',params);
 IF public.webmail_purge_batch()#>>'{0,key}' IS DISTINCT FROM replace(archive_data->>'rawKey',repeat('c',64),repeat('0',64))
   THEN RAISE EXCEPTION 'empty trash did not remove archived item'; END IF;
 archived:=public.webmail_import_workspace(archive_data||jsonb_build_object('sourceKey','gmail:delete-selection','folder','trash',
   'digest',repeat('a',64),'rawKey','mail/'||box||'/incoming/'||repeat('a',64)||'/'||gen_random_uuid()||'/original.eml'));
 next_item:=public.webmail_import_workspace(archive_data||jsonb_build_object('sourceKey','gmail:keep-selection','folder','trash',
   'digest',repeat('b',64),'rawKey','mail/'||box||'/incoming/'||repeat('b',64)||'/'||gen_random_uuid()||'/original.eml'));
 payload:=params-ARRAY['organization']||jsonb_build_object('ids',jsonb_build_array(archived->>'id'));
 UPDATE mail.webmail_members SET manage=false WHERE mailbox=box AND actor=person;
 BEGIN
  PERFORM public.webmail('delete_trash_selection',payload);
  RAISE EXCEPTION 'a non-manager permanently deleted mail';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_manage_denied' THEN RAISE; END IF; END;
 UPDATE mail.webmail_members SET manage=true WHERE mailbox=box AND actor=person;
 BEGIN
  PERFORM public.webmail('delete_trash_selection',payload||jsonb_build_object('ids',jsonb_build_array(archived->>'id',gen_random_uuid())));
  RAISE EXCEPTION 'a stale trash selection was accepted';
 EXCEPTION WHEN invalid_parameter_value THEN IF SQLERRM<>'webmail_trash_changed' THEN RAISE; END IF; END;
 IF EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=box AND id=(archived->>'id')::uuid AND deleted_at IS NOT NULL)
  THEN RAISE EXCEPTION 'a stale request partially deleted trash'; END IF;
 IF public.webmail('delete_trash_selection',payload)->>'count' IS DISTINCT FROM '1'
  OR public.webmail('delete_trash_selection',payload)->>'count' IS DISTINCT FROM '0'
  OR NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=box AND id=(next_item->>'id')::uuid AND deleted_at IS NULL)
  THEN RAISE EXCEPTION 'permanent deletion was not selective and idempotent'; END IF;
 -- Inbox spans all editions. The optional time filter uses an exact boundary.
 PERFORM public.webmail('configure',params||'{"historyCutoff":"2019-09-01T00:00:00Z"}');
 archived:=public.webmail_import_workspace(archive_data||jsonb_build_object('sourceKey','group:current','folder','archive',
  'digest',repeat('1',64),'rawKey',replace(archive_data->>'rawKey',repeat('c',64),repeat('1',64)),
  'subject','Current edition','read',false,'gmailLabels','[]'::jsonb,'date','2019-09-01T00:00:00Z'));
 msg:=public.webmail_import_workspace(archive_data||jsonb_build_object('sourceKey','group:previous','folder','archive',
  'digest',repeat('2',64),'rawKey',replace(archive_data->>'rawKey',repeat('c',64),repeat('2',64)),
  'subject','Previous edition','read',false,'gmailLabels','[]'::jsonb,'date','2019-08-31T23:59:59Z'));
 IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(public.webmail('list_snapshot',params||'{"folder":"inbox"}')->'rows')
       WHERE value->>'id'=archived->>'id' AND value->>'folder'='archive')
  OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(public.webmail('list_snapshot',params||'{"folder":"inbox"}')->'rows')
       WHERE value->>'id'=msg->>'id' AND value->>'folder'='archive')
  OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(public.webmail('list_snapshot',params||'{"folder":"inbox","before":"2019-09-01T00:00:00Z"}')->'rows')
       WHERE value->>'id'=msg->>'id')
  OR EXISTS (SELECT 1 FROM jsonb_array_elements(public.webmail('list_snapshot',params||'{"folder":"inbox","after":"2019-09-01T00:00:00Z"}')->'rows')
       WHERE value->>'id'=msg->>'id')
  OR EXISTS (SELECT 1 FROM jsonb_array_elements(public.webmail('list_snapshot',params||'{"olderMail":true}')->'rows')
       WHERE value->>'id'=archived->>'id')
  OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(public.webmail('list_snapshot',params||'{"olderMail":true}')->'rows')
       WHERE value->>'subject'='Reply' AND value->>'folder'='sent')
 THEN RAISE EXCEPTION 'edition split lost current or older mail'; END IF;
 PERFORM public.webmail('update',params||jsonb_build_object('ids',jsonb_build_array(archived->>'id'),'folder','archive'));
 IF EXISTS (SELECT 1 FROM jsonb_array_elements(public.webmail('list_snapshot',params||'{"folder":"inbox"}')->'rows')
      WHERE value->>'id'=archived->>'id')
 THEN RAISE EXCEPTION 'explicit archive did not remove the imported message from Inbox'; END IF;
 -- A prior edition's paid registration contact is eligible in its own organization.
 PERFORM public.webmail('configure',params||'{"receive":true}');
 INSERT INTO eshop.orders(occasion,order_sequence,order_symbol,state,price,data)
 SELECT contacts_event,public.next_order_sequence(contacts_event),public.generate_order_symbol(),v.state,v.price,
  jsonb_build_object('email',v.email)
 FROM (VALUES ('sent',100,' Former@Example.invalid '),('ordered',100,'unpaid@example.invalid'),
  ('paid',0,'free@example.invalid'),('storno',100,'cancelled@example.invalid')) v(state,price,email);
 IF public.webmail_reserve_classification(box,address,NULL,'former@example.invalid')<>'{"allowed":false}'::jsonb
  THEN RAISE EXCEPTION 'paid sender allowlist was enabled by default'; END IF;
 UPDATE mail.webmail_settings SET paid_participant_allowlist=true WHERE organization IN (org,first_org);
 IF public.webmail_reserve_classification(box,address,NULL,'former@example.invalid') IS DISTINCT FROM
  '{"allowed":false,"paidParticipant":true}'::jsonb
  OR public.webmail_reserve_classification(first_box,first_address,NULL,'former@example.invalid')<>'{"allowed":false}'::jsonb
  OR public.webmail_reserve_classification(first_box,address,NULL,'former@example.invalid')<>'{"allowed":false}'::jsonb
  OR public.webmail_reserve_classification(box,address,NULL,'unpaid@example.invalid')<>'{"allowed":false}'::jsonb
  OR public.webmail_reserve_classification(box,address,NULL,'free@example.invalid')<>'{"allowed":false}'::jsonb
  OR public.webmail_reserve_classification(box,address,NULL,'cancelled@example.invalid')<>'{"allowed":false}'::jsonb
  OR public.webmail_reserve_classification(box,address,NULL,'former+alias@example.invalid')<>'{"allowed":false}'::jsonb
  THEN RAISE EXCEPTION 'paid sender allowlist lost address, payment or organization scope'; END IF;
 -- Manual feedback is shared across mailboxes without creating a billable attempt.
 DECLARE
  template text:=repeat('b',64); sender_email text:='campaign@example.invalid';
  repeat_box uuid; repeat_address text:='repeat@'||split_part(address,'@',2);
  first_digest text:=repeat('6',64); next_digest text:=repeat('7',64);
  seed jsonb; repeated jsonb; move_params jsonb;
 BEGIN
  UPDATE mail.webmail_settings SET spam_enabled=true WHERE organization IN (org,first_org);
  repeat_box:=(public.webmail('mailbox',params||jsonb_build_object('name','Repeat','address',repeat_address))->>'id')::uuid;
  PERFORM public.webmail('member',params||jsonb_build_object('mailboxId',repeat_box,'userId',person));
  seed:=public.webmail_receive(jsonb_build_object('recipient',address,'from',sender_email,'digest',first_digest,
   'rawSize',150,'rawKey','mail/'||box||'/incoming/'||first_digest||'/'||gen_random_uuid()||'/original.eml',
   'subject','Campaign','text','Same campaign','attachments','[]'::jsonb,'spamFingerprint',template));
  PERFORM public.webmail('update',params||jsonb_build_object('ids',jsonb_build_array(seed->>'id'),'folder','spam'));
  IF public.webmail_reserve_classification(repeat_box,repeat_address,next_digest,sender_email,template)
       IS DISTINCT FROM '{"allowed":false,"reuseSpam":true}'::jsonb
   OR EXISTS(SELECT 1 FROM billing.webmail_ai_attempts WHERE mailbox=repeat_box AND digest=next_digest)
   OR public.webmail_reserve_classification(first_box,first_address,NULL,sender_email,template) ? 'reuseSpam'
   OR public.webmail_reserve_classification(repeat_box,repeat_address,NULL,NULL,template) ? 'reuseSpam'
   OR public.webmail_reserve_classification(repeat_box,repeat_address,NULL,'former@example.invalid',template)
       IS DISTINCT FROM '{"allowed":false,"paidParticipant":true}'::jsonb
  THEN RAISE EXCEPTION 'spam feedback scope, budget reservation or allowlist'; END IF;
  repeated:=jsonb_build_object('recipient',repeat_address,'from',sender_email,'digest',next_digest,
   'rawSize',150,'rawKey','mail/'||repeat_box||'/incoming/'||next_digest||'/'||gen_random_uuid()||'/original.eml',
   'subject','Campaign','text','Same campaign','attachments','[]'::jsonb,'spamFingerprint',template,'reuseSpam',true);
  msg:=public.webmail_receive(repeated);
  move_params:=params||jsonb_build_object('mailboxId',repeat_box,'ids',jsonb_build_array(msg->>'id'));
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=repeat_box AND id=(msg->>'id')::uuid
   AND folder='spam' AND content->>'spamVerdict'='spam' AND NOT content ? 'spamFingerprint') THEN
   RAISE EXCEPTION 'repeat spam was not filed or its fingerprint leaked';
  END IF;
  PERFORM public.webmail('update',move_params||'{"folder":"inbox"}');
  IF public.webmail_reserve_classification(repeat_box,repeat_address,next_digest,sender_email,template) ? 'reuseSpam'
  THEN RAISE EXCEPTION 'restoring a repeat did not cancel feedback'; END IF;
  -- An in-flight lookup cannot reapply feedback that was cancelled before delivery.
  next_digest:=repeat('8',64);
  msg:=public.webmail_receive(repeated||jsonb_build_object('digest',next_digest,
   'rawKey','mail/'||repeat_box||'/incoming/'||next_digest||'/'||gen_random_uuid()||'/original.eml'));
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=repeat_box AND id=(msg->>'id')::uuid AND folder='inbox')
  THEN RAISE EXCEPTION 'delivery reapplied cancelled feedback'; END IF;
  PERFORM public.webmail('update',params||jsonb_build_object('mailboxId',repeat_box,
   'ids',jsonb_build_array(msg->>'id'),'folder','spam'));
  UPDATE mail.webmail_spam_feedback SET expires_at=now() WHERE organization=org AND fingerprint=template;
  IF public.webmail_reserve_classification(repeat_box,repeat_address,NULL,sender_email,template) ? 'reuseSpam'
  THEN RAISE EXCEPTION 'expired feedback was reused'; END IF;
  PERFORM public.webmail_purge_batch(50);
  IF EXISTS(SELECT 1 FROM mail.webmail_spam_feedback WHERE organization=org AND fingerprint=template)
  THEN RAISE EXCEPTION 'expired feedback was not cleaned up'; END IF;
  -- Only a settled clear verdict seeds the rule. A manual correction takes
  -- precedence over a fresh reservation and an AI check already in flight.
  repeated:=repeated-'reuseSpam';
  next_digest:=repeat('9',64);
  IF public.webmail_reserve_classification(repeat_box,repeat_address,next_digest,sender_email,template)
    IS DISTINCT FROM '{"allowed":true}'::jsonb THEN RAISE EXCEPTION 'missing suspicious reservation'; END IF;
  PERFORM public.webmail_receive(repeated||jsonb_build_object('digest',next_digest,
   'rawKey','mail/'||repeat_box||'/incoming/'||next_digest||'/'||gen_random_uuid()||'/original.eml',
   'classification','{"outcome":"keep","verdict":"suspicious","model":"clef-flash","tokens":100,"promptVersion":"mail-spam-v2"}'::jsonb));
  IF EXISTS(SELECT 1 FROM mail.webmail_spam_feedback WHERE organization=org AND fingerprint=template)
  THEN RAISE EXCEPTION 'suspicious verdict seeded spam feedback'; END IF;

  next_digest:=repeat('a',64);
  IF public.webmail_reserve_classification(repeat_box,repeat_address,next_digest,sender_email,template)
    IS DISTINCT FROM '{"allowed":true}'::jsonb THEN RAISE EXCEPTION 'missing clear spam reservation'; END IF;
  repeated:=repeated||'{"classification":{"outcome":"spam","model":"clef-flash","tokens":100,"promptVersion":"mail-spam-v2"}}';
  msg:=public.webmail_receive(repeated||jsonb_build_object('digest',next_digest,
   'rawKey','mail/'||repeat_box||'/incoming/'||next_digest||'/'||gen_random_uuid()||'/original.eml'));
  next_digest:=repeat('b',64);
  IF public.webmail_reserve_classification(box,address,next_digest,sender_email,template)
    IS DISTINCT FROM '{"allowed":false,"reuseSpam":true}'::jsonb
   OR EXISTS(SELECT 1 FROM billing.webmail_ai_attempts WHERE mailbox=box AND digest=next_digest)
   OR public.webmail_reserve_classification(repeat_box,repeat_address,next_digest)
    IS DISTINCT FROM '{"allowed":true}'::jsonb
  THEN RAISE EXCEPTION 'clear spam verdict was not reused before reservation'; END IF;

  PERFORM public.webmail('update',params||jsonb_build_object('mailboxId',repeat_box,
   'ids',jsonb_build_array(msg->>'id'),'folder','inbox'));
  IF public.webmail_reserve_classification(box,address,next_digest,sender_email,template)
    IS DISTINCT FROM '{"allowed":false}'::jsonb
  THEN RAISE EXCEPTION 'manual correction permitted another AI check'; END IF;
  msg:=public.webmail_receive(repeated||jsonb_build_object('digest',next_digest,
   'rawKey','mail/'||repeat_box||'/incoming/'||next_digest||'/'||gen_random_uuid()||'/original.eml'));
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=repeat_box AND id=(msg->>'id')::uuid
   AND folder='inbox' AND NOT content ? 'spamVerdict')
   OR NOT EXISTS(SELECT 1 FROM mail.webmail_spam_feedback WHERE organization=org AND fingerprint=template AND NOT spam)
  THEN RAISE EXCEPTION 'in-flight AI verdict overrode manual correction'; END IF;
  RAISE SQLSTATE 'Z0003';
 EXCEPTION WHEN SQLSTATE 'Z0003' THEN NULL; END;
 -- A new import uses the time it entered Spam here, not the date of the email.
 archived:=public.webmail_import_workspace(archive_data||jsonb_build_object('sourceKey','gmail:spam','folder','spam',
  'digest',repeat('3',64),'rawKey',replace(archive_data->>'rawKey',repeat('c',64),repeat('3',64))));
 spam_entry:=(archived->>'id')::uuid;
 IF (SELECT spammed_at FROM mail.webmail_items WHERE mailbox=box AND id=spam_entry) IS DISTINCT FROM now()
  THEN RAISE EXCEPTION 'import did not start spam retention at import time'; END IF;
 UPDATE mail.webmail_items SET spammed_at=now()-interval '30 days' WHERE mailbox=box AND id=spam_entry;
 payload:=params||jsonb_build_object('ids',jsonb_build_array(spam_entry));
 PERFORM public.webmail('update',payload||'{"folder":"spam","labels":[]}');
 IF (SELECT spammed_at FROM mail.webmail_items WHERE mailbox=box AND id=spam_entry) IS DISTINCT FROM now()-interval '30 days'
  THEN RAISE EXCEPTION 'retry or label update reset spam retention'; END IF;
 PERFORM public.webmail('update',payload||'{"folder":"inbox"}');
 IF EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=box AND id=spam_entry AND spammed_at IS NOT NULL)
  THEN RAISE EXCEPTION 'restoring mail did not clear spam retention'; END IF;
 PERFORM public.webmail('update',payload||'{"folder":"spam"}');
 SELECT spammed_at INTO spam_move_time FROM mail.webmail_items WHERE mailbox=box AND id=spam_entry;
 IF spam_move_time IS NULL OR spam_move_time<now() THEN RAISE EXCEPTION 'new spam move did not start a new clock'; END IF;

 archived:=public.webmail_import_workspace(archive_data||jsonb_build_object('sourceKey','gmail:legacy-spam','folder','spam',
  'digest',repeat('4',64),'rawKey',replace(archive_data->>'rawKey',repeat('c',64),repeat('4',64))));
 legacy_spam:=(archived->>'id')::uuid;
 UPDATE mail.webmail_items SET spammed_at=NULL WHERE mailbox=box AND id=legacy_spam;
 UPDATE mail.webmail_items SET spammed_at=now()-interval '30 days' WHERE mailbox=box AND id=spam_entry;
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,content,spammed_at)
 VALUES(first_box,other_spam,other_spam,'received','spam','{}',now()-interval '60 days');

 UPDATE mail.webmail_settings SET spam_retention_started_at=now()-interval '30 days'+interval '1 second' WHERE organization=org;
 PERFORM public.webmail_purge_batch();
 IF EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=box AND id IN (spam_entry,legacy_spam) AND purged_at IS NOT NULL)
  THEN RAISE EXCEPTION 'activation grace did not protect existing spam'; END IF;
 UPDATE mail.webmail_settings SET spam_retention_started_at=now()-interval '30 days' WHERE organization=org;
 UPDATE mail.webmail_items SET spammed_at=now()-interval '30 days'+interval '1 second' WHERE mailbox=box AND id=spam_entry;
 jobs:=public.webmail_purge_batch();
 IF NOT jobs @> jsonb_build_array(jsonb_build_object('key',replace(archive_data->>'rawKey',repeat('c',64),repeat('4',64))))
  OR NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=box AND id=legacy_spam AND purged_at IS NOT NULL AND content='{}')
  OR EXISTS(SELECT 1 FROM mail.webmail_items WHERE id IN (spam_entry,other_spam) AND purged_at IS NOT NULL)
  THEN RAISE EXCEPTION 'legacy spam grace, recent spam or tenant isolation failed'; END IF;
 UPDATE mail.webmail_items SET spammed_at=now()-interval '30 days' WHERE mailbox=box AND id=spam_entry;
 jobs:=public.webmail_purge_batch();
 IF NOT jobs @> jsonb_build_array(jsonb_build_object('key',replace(archive_data->>'rawKey',repeat('c',64),repeat('3',64))))
  OR NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=box AND id=spam_entry AND purged_at IS NOT NULL AND content='{}')
  OR EXISTS(SELECT 1 FROM mail.webmail_items WHERE id=other_spam AND purged_at IS NOT NULL)
  THEN RAISE EXCEPTION 'spam cutoff or attachment cleanup failed'; END IF;
 IF (SELECT used_bytes FROM mail.webmail_boxes WHERE id=box) IS DISTINCT FROM
  ((SELECT sum(body_bytes+incoming_bytes) FROM mail.webmail_items WHERE mailbox=box AND purged_at IS NULL)
    +(SELECT sum((metadata->>'size')::bigint) FROM mail.webmail_uploads WHERE mailbox=box))::bigint
 THEN RAISE EXCEPTION 'storage counter drift'; END IF;
 absence_result:=public.webmail('settings',params||'{"vacation":"Děkujeme za zprávu."}');
 IF NOT absence_result @> '{"absence":null,"absenceReplyAvailable":true}'::jsonb
  THEN RAISE EXCEPTION 'legacy automatic reply projection changed'; END IF;
 UPDATE mail.webmail_members SET manage=false WHERE mailbox=box AND actor=person;
 IF NOT public.webmail('context')->'mailboxes' @>
  jsonb_build_array(jsonb_build_object('id',box,'manage',false,'absenceReplyAvailable',true))
  THEN RAISE EXCEPTION 'read-only mailbox member cannot see automatic reply status'; END IF;
 BEGIN
  PERFORM public.webmail('settings',params||'{"absence":{"enabled":false,"startsAt":null,"endsAt":null,"autoReply":false}}');
  RAISE EXCEPTION 'read-only mailbox member changed the absence';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'webmail_manage_denied' THEN RAISE; END IF; END;
 UPDATE mail.webmail_members SET manage=true WHERE mailbox=box AND actor=person;
 BEGIN
  PERFORM public.webmail('settings',params||'{"absence":{"enabled":true,"startsAt":"2026-02-31T12:00:00Z","endsAt":null,"autoReply":true}}');
  RAISE EXCEPTION 'invalid calendar date accepted';
 EXCEPTION WHEN invalid_parameter_value THEN IF SQLERRM<>'webmail_invalid_settings' THEN RAISE; END IF; END;
 FOR absence_case IN SELECT * FROM (VALUES
  ('legacy',NULL::boolean,NULL::timestamptz,NULL::timestamptz,true,true),
  ('upcoming',true,statement_timestamp()+interval '1 hour',NULL,true,false),
  ('start',true,statement_timestamp(),statement_timestamp()+interval '1 hour',true,true),
  ('end',true,statement_timestamp()-interval '1 hour',statement_timestamp(),true,false),
  ('no-reply',true,NULL,NULL,false,false),
  ('disabled',false,NULL,NULL,true,false)
 ) AS cases(label,enabled,starts_at,ends_at,auto_reply,expected_reply)
 LOOP
  IF absence_case.enabled IS NOT NULL THEN
   payload:=jsonb_build_object('enabled',absence_case.enabled,'startsAt',absence_case.starts_at,
    'endsAt',absence_case.ends_at,'autoReply',absence_case.auto_reply);
   absence_result:=public.webmail('settings',params||jsonb_build_object('absence',payload));
   IF absence_result->'absence' IS DISTINCT FROM payload OR absence_result->>'vacation' IS DISTINCT FROM 'Děkujeme za zprávu.'
    THEN RAISE EXCEPTION 'absence setting or saved reply lost in %',absence_case.label; END IF;
  END IF;
  absence_digest:=repeat(md5('absence-fixture-'||absence_case.label),2);
  received_id:=(public.webmail_receive(jsonb_build_object('recipient',address,'digest',absence_digest,
   'from','absence-'||absence_case.label||'@example.invalid','subject','Dotaz k programu',
   'rawSize',150,'rawKey','mail/'||box||'/incoming/'||absence_digest||'/'||gen_random_uuid()||'/original.eml',
   'attachments','[]'::jsonb,'autoReplyAllowed',true))->>'id')::uuid;
  IF received_id IS NULL OR EXISTS(
   SELECT 1 FROM mail.webmail_items i JOIN mail.webmail_deliveries d ON (d.mailbox,d.item)=(i.mailbox,i.id)
   WHERE i.mailbox=box AND i.reply_to_id=received_id AND i.content @> '{"automatic":true,"text":"Děkujeme za zprávu."}'
  ) IS DISTINCT FROM absence_case.expected_reply
  THEN RAISE EXCEPTION 'automatic reply window failed in %',absence_case.label; END IF;
 END LOOP;
 -- Exercise both real ingest paths with unrelated messages that share a subject.
 DECLARE
  sample record; attrs jsonb; received jsonb; digest_key text;
  samples uuid[]:='{}'; root_item uuid; expected_parent uuid; expected_thread uuid;
  page_info jsonb; cursor jsonb; all_ids uuid[]:='{}'; expected_ids uuid[];
  subject_name text:='Příjezd v pátek'; thread_args jsonb;
 BEGIN
  PERFORM public.webmail('configure',params||'{"enabled":true,"receive":true}');
  FOR sample IN SELECT * FROM (VALUES
   (1,'live','anna','first',NULL,NULL,'Příjezd v pátek',NULL,NULL,0),
   (2,'archive','pavel','parallel',NULL,NULL,'Příjezd v pátek',NULL,NULL,0),
   (3,'archive','tomas','second','first',ARRAY['parallel'],'Re: Příjezd v pátek',NULL,NULL,1),
   (4,'live','klara','third','missing',ARRAY['parallel','first','second'],'SV: Re: Příjezd v pátek',NULL,NULL,3),
   (5,'live','tomas','changed','second',ARRAY['first'],'Jiný termín příjezdu',NULL,NULL,0),
   (6,'archive','klara','changed-import','second',ARRAY['first'],'Jiný termín příjezdu',NULL,NULL,0),
   (7,'archive','jana','original-copy',NULL,NULL,'Příjezd v pátek',NULL,NULL,0),
   (8,'live','jana','original-copy',NULL,NULL,'Příjezd v pátek',NULL,NULL,0),
   (9,'live','klara','ambiguous','original-copy',ARRAY['first'],'Příjezd v pátek',NULL,NULL,0),
   (10,'archive','klara','ambiguous-import','original-copy',ARRAY['first'],'Příjezd v pátek',NULL,NULL,0),
   (11,'live','tomas','forward',NULL,NULL,'Fwd: Příjezd v pátek',NULL,NULL,0),
   (12,'live','tomas','early','late',NULL,'Příjezd v pátek',NULL,NULL,0),
   (13,'live','anna','late',NULL,NULL,'Příjezd v pátek',NULL,NULL,0),
   (14,'archive','anna','gmail-root',NULL,NULL,'Příjezd v pátek','provider-thread','a',0),
   (15,'archive','tomas','gmail-reply','gmail-root',NULL,'Příjezd v pátek','provider-thread','a',14),
   (16,'archive','pavel','gmail-parallel',NULL,NULL,'Příjezd v pátek','provider-thread','b',0),
   (17,'archive','jana','gmail-other-subject',NULL,NULL,'Jiný předmět ve zdrojovém vlákně','provider-thread','a',0),
   (18,'archive','jana','unscoped',NULL,NULL,'Příjezd v pátek','provider-thread',NULL,0)
  ) AS t(n,channel,sender,identity,parent,refs,subject,source_thread,source_account,parent_index)
  LOOP
   digest_key:=repeat(md5('threading-fixture-'||sample.n),2);
   attrs:=params||jsonb_build_object('recipient',address,'from',sample.sender||'@fixture.invalid',
    'digest',digest_key,'rawSize',120,'rawKey','mail/'||box||'/incoming/'||digest_key||'/'||gen_random_uuid()||'/original.eml',
    'messageId','<'||sample.identity||'@fixture.invalid>','inReplyTo','<'||sample.parent||'@fixture.invalid>',
    'references',to_jsonb(ARRAY(SELECT '<'||r||'@fixture.invalid>' FROM unnest(sample.refs) r)),
    'subject',sample.subject,'autoReplyAllowed',false,'attachments','[]'::jsonb);
   IF sample.channel='archive' THEN
    received:=public.webmail_import_workspace(attrs||jsonb_build_object('sourceKey','verified-'||sample.n,
     'sourceThread',sample.source_thread,'sourceAccount',repeat(sample.source_account,64),'rawSha256',digest_key,
     'folder','inbox','gmailLabels','[]'::jsonb,'read',false,'date','2026-12-22 12:00:00+00'::timestamptz));
   ELSE
    received:=public.webmail_receive(attrs);
   END IF;
   root_item:=(received->>'id')::uuid;
   samples:=array_append(samples,root_item);
   expected_parent:=samples[sample.parent_index];
   expected_thread:=CASE WHEN sample.n=17 THEN samples[14]
    WHEN expected_parent IS NULL THEN root_item
    ELSE (SELECT thread_id FROM mail.webmail_items WHERE mailbox=box AND id=expected_parent) END;
   IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=box AND id=root_item AND thread_id=expected_thread
    AND reply_to_id IS NOT DISTINCT FROM expected_parent)
   THEN RAISE EXCEPTION 'thread membership or parent for % (%)',sample.identity,sample.channel; END IF;
  END LOOP;
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=box AND id=samples[12] AND thread_id=id AND reply_to_id IS NULL)
   THEN RAISE EXCEPTION 'late parent silently changed existing membership'; END IF;
  IF (SELECT count(*) FROM jsonb_array_elements(public.webmail('list_snapshot',params||
    jsonb_build_object('folder','inbox','conversations',true,'query',subject_name))->'rows') row
    WHERE (row->>'threadId')::uuid IN (samples[1],samples[2]))<>2
   THEN RAISE EXCEPTION 'independent same subject inbox conversations disappeared'; END IF;
  IF (SELECT count(*) FROM jsonb_array_elements(public.webmail('list_snapshot',params||
    jsonb_build_object('folder','inbox','conversations',false,'query',subject_name))->'rows') row
    WHERE (row->>'threadId')::uuid IN (samples[1],samples[2]))<>4
   THEN RAISE EXCEPTION 'messages mode grouped separate rows'; END IF;

  UPDATE mail.webmail_items SET changed_at='2026-12-22T11:00:00.123456Z'
   WHERE mailbox=box AND id=ANY(ARRAY[samples[1],samples[3],samples[4]]);
  INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,changed_at,content,seen)
   SELECT box,gen_random_uuid(),samples[1],'received','inbox','2026-12-22T11:00:00.123456Z',
    jsonb_build_object('subject',subject_name,'text','Obsah dlouhého vlákna','html','<p>Obsah dlouhého vlákna</p>'),true
   FROM generate_series(1,203);
  INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,content) VALUES
   (box,gen_random_uuid(),samples[1],'draft','drafts','{}');
  thread_args:=params||jsonb_build_object('threadId',samples[1],'page',true);
  page_info:=public.webmail('thread',thread_args||jsonb_build_object('anchorId',samples[3]));
  IF (page_info->>'total')::integer<>206 OR page_info->>'targetId'<>samples[3]::text
   OR page_info#>>'{rows,-1,id}'<>samples[3]::text
   OR EXISTS(SELECT 1 FROM jsonb_array_elements(page_info->'rows') row WHERE row ?| ARRAY['text','html','attachments'])
   THEN RAISE EXCEPTION 'anchored conversation summary exposed body, lost target or counted draft'; END IF;
  page_info:=public.webmail('thread',thread_args);
  IF (page_info->>'targetId')::uuid<>greatest(samples[1],samples[3],samples[4])
   THEN RAISE EXCEPTION 'default target is not the latest unread message'; END IF;
  page_info:=public.webmail('thread',thread_args||'{"latest":true}');
  LOOP
   all_ids:=ARRAY(SELECT (row->>'id')::uuid FROM jsonb_array_elements(page_info->'rows') row)||all_ids;
   cursor:=page_info->'older';
   EXIT WHEN cursor='null'::jsonb;
   page_info:=public.webmail('thread',thread_args||jsonb_build_object('cursor',cursor,'direction','older'));
  END LOOP;
  SELECT array_agg(id ORDER BY changed_at,id) INTO expected_ids FROM mail.webmail_items
   WHERE mailbox=box AND thread_id=samples[1] AND kind<>'draft';
  IF all_ids IS DISTINCT FROM expected_ids OR cardinality(all_ids)<>206
   THEN RAISE EXCEPTION 'thread cursor skipped, repeated or reordered tied messages'; END IF;
  page_info:=public.webmail('thread',thread_args||jsonb_build_object('anchorId',all_ids[1]));
  page_info:=public.webmail('thread',thread_args||jsonb_build_object('cursor',page_info->'newer','direction','newer'));
  IF ARRAY(SELECT (row->>'id')::uuid FROM jsonb_array_elements(page_info->'rows') row) IS DISTINCT FROM all_ids[2:26]
   THEN RAISE EXCEPTION 'newer cursor did not continue from the exact anchor'; END IF;

  -- Attachments have their own cursor and include a file outside the initial
  -- message page. A genuinely embedded image is omitted, but CID alone is
  -- insufficient to hide a file.
  UPDATE mail.webmail_items SET content=content||jsonb_build_object(
   'html','<img src="cid:used@test.invalid">',
   'attachments',jsonb_build_array(
    jsonb_build_object('id',gen_random_uuid(),'name','program.pdf','type','application/pdf','size',42),
    jsonb_build_object('id',gen_random_uuid(),'name','inline.png','type','image/png','size',43,'cid','used@test.invalid'),
    jsonb_build_object('id',gen_random_uuid(),'name','map.png','type','image/png','size',44,'cid','unreferenced@test.invalid')))
   WHERE mailbox=box AND id=all_ids[1];
  UPDATE mail.webmail_items SET content=content||jsonb_build_object('attachments',jsonb_build_array(
   jsonb_build_object('id',gen_random_uuid(),'name','program.pdf','type','application/pdf','size',45)))
   WHERE mailbox=box AND id=ANY(all_ids[2:26]);
  page_info:=public.webmail('thread',thread_args||'{"latest":true}');
  IF page_info->>'hasAttachments' IS DISTINCT FROM 'true'
   OR EXISTS(SELECT FROM jsonb_array_elements(page_info->'rows') row WHERE row->>'id'=all_ids[1]::text)
   THEN RAISE EXCEPTION 'attachment overview is limited to loaded messages'; END IF;
  page_info:=public.webmail('thread',thread_args||'{"attachmentsOnly":true}');
  IF jsonb_array_length(page_info->'rows')<>25
   OR page_info#>>'{rows,0,id}' IS DISTINCT FROM all_ids[1]::text
   OR page_info#>>'{rows,0,attachments,0,name}' IS DISTINCT FROM 'program.pdf'
   OR page_info#>>'{rows,0,attachments,1,name}' IS DISTINCT FROM 'map.png'
   OR jsonb_array_length(page_info#>'{rows,0,attachments}')<>2
   OR page_info#>>'{rows,1,attachments,0,name}' IS DISTINCT FROM 'program.pdf'
   OR EXISTS(SELECT FROM jsonb_array_elements(page_info->'rows') row WHERE row ?| ARRAY['text','html','to','bcc'])
   THEN RAISE EXCEPTION 'conversation attachment projection or first page differs'; END IF;
  page_info:=public.webmail('thread',thread_args||jsonb_build_object('attachmentsOnly',true,'cursor',page_info->'next'));
  IF jsonb_array_length(page_info->'rows')<>1 OR page_info#>>'{rows,0,id}' IS DISTINCT FROM all_ids[26]::text
   OR page_info->'next'<>'null'::jsonb
   THEN RAISE EXCEPTION 'conversation attachment cursor skipped or repeated a file'; END IF;
  BEGIN
   PERFORM public.webmail('thread',thread_args||jsonb_build_object('attachmentsOnly',true,'mailboxId',gen_random_uuid()));
   RAISE EXCEPTION 'attachment overview allowed an inaccessible mailbox';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'webmail_access_denied' THEN RAISE; END IF; END;
 END;
 -- A Lark archive never gains or loses Sent provenance through local movement.
 payload:=archive_data||jsonb_build_object('archiveProvider','lark','archiveSpam',false,
  'archiveLabels',jsonb_build_array('Lark/Program'),'archiveSentCopy',false,'sourceKey','lark:received','folder','inbox',
  'digest',repeat('7',64),'rawKey','mail/'||box||'/incoming/'||repeat('7',64)||'/'||gen_random_uuid()||'/original.eml');
 BEGIN
  PERFORM public.webmail_import_workspace(payload||'{"archiveSpam":true}');
  RAISE EXCEPTION 'spam in a Lark archive was accepted';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'webmail_invalid_source' THEN RAISE; END IF; END;
 archived:=public.webmail_import_workspace(payload);
 UPDATE mail.webmail_items SET folder='sent' WHERE mailbox=box AND id=(archived->>'id')::uuid;
 IF public.webmail('get',archived)->'bcc' IS DISTINCT FROM '[]'::jsonb
  OR public.webmail('get',archived)->'labels' IS DISTINCT FROM '["Lark/Program"]'::jsonb
  THEN RAISE EXCEPTION 'local Sent position changed Lark provenance or labels'; END IF;
 BEGIN
  PERFORM public.webmail('attachment_scope',params||jsonb_build_object('messageId',archived->>'id','raw',true));
  RAISE EXCEPTION 'Lark incoming original exposed after a folder move';
 EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'webmail_original_denied' THEN RAISE; END IF; END;
 next_item:=public.webmail_import_workspace(payload||jsonb_build_object('archiveSentCopy',true,'sourceKey','lark:sent',
  'folder','sent','digest',repeat('8',64),'rawKey','mail/'||box||'/incoming/'||repeat('8',64)||'/'||gen_random_uuid()||'/original.eml'));
 UPDATE mail.webmail_items SET folder='archive' WHERE mailbox=box AND id=(next_item->>'id')::uuid;
 IF public.webmail('get',next_item)->'bcc' IS DISTINCT FROM '["private@test.invalid"]'::jsonb
  OR public.webmail('attachment_scope',params||jsonb_build_object('messageId',next_item->>'id','raw',true))->'allowRawBcc'
   IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'verified Lark Sent provenance lost after a folder move'; END IF;
 PERFORM public.webmail('member',params||jsonb_build_object('userId',person,'remove',true));
 IF public.webmail_intent_valid_internal(stored) OR public.get_webmail_render_context(stored.message_id,attempt) IS NOT NULL
  THEN RAISE EXCEPTION 'revoked send allowed'; END IF;
END $$;
DO $$
DECLARE
 org bigint; foreign_org bigint; box uuid; admin_id uuid:=gen_random_uuid(); member_id uuid:=gen_random_uuid();
 session_id uuid; actor_id uuid; claims jsonb; admin_claims jsonb; params jsonb; primary_address text;
 alias_address text; domain_name text; draft_id uuid:=gen_random_uuid(); saved jsonb; queue_row public.email_messages;
 legacy jsonb; member_revision text; queue_token uuid:=gen_random_uuid(); queue_attempt uuid;
 managed_box uuid; managed_params jsonb; managed_alias text; limit_count integer;
BEGIN
 INSERT INTO public.organizations(title) VALUES('Finance team') RETURNING id INTO org;
 INSERT INTO public.organizations(title) VALUES('Another organization') RETURNING id INTO foreign_org;
 FOREACH actor_id IN ARRAY ARRAY[admin_id,member_id] LOOP
  INSERT INTO auth.users(id,email) VALUES(actor_id,public.format_auth_email(org,actor_id||'@test.invalid'));
  INSERT INTO public.user_info(id,organization,email_readonly) VALUES(actor_id,org,actor_id||'@test.invalid');
  session_id:=gen_random_uuid();
  INSERT INTO auth.sessions(id,user_id,aal) VALUES(session_id,actor_id,'aal1');
  claims:=jsonb_build_object('role','authenticated','session_id',session_id,'sub',actor_id,'aal','aal1',
   'exp',extract(epoch FROM now())::bigint+3600);
  IF actor_id=admin_id THEN admin_claims:=claims; END IF;
 END LOOP;
 INSERT INTO public.organization_users(organization,"user",is_admin) VALUES(org,admin_id,true);
 PERFORM set_config('request.jwt.claim.sub',admin_id::text,true);
 PERFORM set_config('request.jwt.claims',admin_claims::text,true);
 domain_name:='finance-'||org||'.invalid';
 primary_address:='team@'||domain_name;
 alias_address:='finance@'||domain_name;
 params:=jsonb_build_object('organization',org);
 PERFORM public.webmail('configure',params||'{"enabled":true,"receive":true}');
 PERFORM public.webmail('domain',params||jsonb_build_object('domain',domain_name));
 box:=(public.webmail('mailbox',params||jsonb_build_object('name','Finance','address',primary_address))->>'id')::uuid;
 params:=params||jsonb_build_object('mailboxId',box);
 legacy:=params||jsonb_build_object('id',box,'name','Finance team','address',primary_address,'aliases','[]'::jsonb);
 BEGIN
  PERFORM public.webmail('alias_add',params||jsonb_build_object('address',alias_address));
  RAISE EXCEPTION 'inactive alias accepted';
 EXCEPTION WHEN invalid_parameter_value THEN IF SQLERRM<>'webmail_address_domain_unavailable' THEN RAISE; END IF; END;
 PERFORM public.webmail_verify_domain(org,domain_name,true,true);
 BEGIN
  PERFORM public.webmail('alias_add',params||jsonb_build_object('address','finance team@'||domain_name));
  RAISE EXCEPTION 'invalid alias accepted';
 EXCEPTION WHEN invalid_parameter_value THEN IF SQLERRM<>'webmail_invalid_address' THEN RAISE; END IF; END;
 PERFORM public.webmail('mailbox',legacy);
 PERFORM public.webmail('alias_add',params||jsonb_build_object('address','  '||upper(alias_address)||' '));
 BEGIN
  PERFORM public.webmail('mailbox',legacy);
  RAISE EXCEPTION 'stale editor permitted to overwrite aliases';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'webmail_revision_conflict' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.webmail('alias_add',params||jsonb_build_object('address',primary_address));
  RAISE EXCEPTION 'occupied address accepted';
 EXCEPTION WHEN unique_violation THEN IF SQLERRM<>'webmail_address_taken' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.webmail('alias_remove',params||jsonb_build_object('organization',foreign_org,'address',alias_address));
  RAISE EXCEPTION 'cross-tenant admin accepted';
 EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'webmail_access_denied' THEN RAISE; END IF; END;
 IF (public.webmail_resolve_recipient(alias_address)->>'mailboxId')::uuid IS DISTINCT FROM box
  OR (public.webmail_resolve_recipient(primary_address)->>'mailboxId')::uuid IS DISTINCT FROM box
  THEN RAISE EXCEPTION 'alias routing or primary address lost'; END IF;
 PERFORM public.webmail('member',params||jsonb_build_object('userId',admin_id,'sendAs',jsonb_build_array(primary_address,alias_address)));
 PERFORM public.webmail('member',params||jsonb_build_object('userId',member_id,'sendAs',jsonb_build_array(primary_address)));
 saved:=public.webmail('settings',params||jsonb_build_object('preferredSender',alias_address,'replySenderMode','delivered'));
 IF saved->>'effectiveSender' IS DISTINCT FROM alias_address THEN RAISE EXCEPTION 'alias preference ignored'; END IF;
 PERFORM set_config('request.jwt.claim.sub',member_id::text,true);
 PERFORM set_config('request.jwt.claims',claims::text,true);
 BEGIN
  PERFORM public.webmail('settings',params||jsonb_build_object('preferredSender',alias_address));
  RAISE EXCEPTION 'ungranted preference accepted';
 EXCEPTION WHEN invalid_parameter_value THEN IF SQLERRM<>'webmail_invalid_sender_settings' THEN RAISE; END IF; END;
 saved:=public.webmail('settings',params||'{"notify":false}');
 IF saved->>'effectiveSender' IS DISTINCT FROM primary_address OR saved->>'replySenderMode' IS DISTINCT FROM 'default'
  OR NOT saved->'aliases' ? alias_address OR saved->'sendAs' ? alias_address
  THEN RAISE EXCEPTION 'preferences or sending rights shared between members'; END IF;
 PERFORM set_config('request.jwt.claim.sub',admin_id::text,true);
 PERFORM set_config('request.jwt.claims',admin_claims::text,true);
 PERFORM public.webmail_verify_domain(org,domain_name,true,false);
 saved:=public.webmail('settings',params||'{"notify":false}');
 IF saved->>'effectiveSender' IS NOT NULL OR saved->>'preferredSender' IS DISTINCT FROM alias_address
  THEN RAISE EXCEPTION 'temporary transport change lost preference or exposed address'; END IF;
 PERFORM public.webmail_verify_domain(org,domain_name,true,true);
 PERFORM public.webmail('member',params||jsonb_build_object('userId',admin_id,'manage',true,'sendAs',jsonb_build_array(primary_address)));
 saved:=public.webmail('settings',params);
 IF saved->>'preferredSender' IS DISTINCT FROM alias_address OR saved->>'effectiveSender' IS DISTINCT FROM alias_address
  OR NOT saved->'sendAs' ? alias_address
  OR EXISTS(SELECT 1 FROM mail.webmail_members WHERE mailbox=box AND actor=admin_id AND alias_address=ANY(send_as))
  THEN RAISE EXCEPTION 'manager inheritance did not preserve the alias preference without a direct grant'; END IF;
 saved:=public.webmail('save',params||jsonb_build_object('id',draft_id,'revision',0,'from',alias_address,
  'to','["recipient@test.invalid"]'::jsonb,'subject','Finance','text','Scheduled mail'));
 PERFORM public.webmail('send',params||jsonb_build_object('id',draft_id,'revision',saved->'revision','sendAt',now()+interval '1 hour'));
 SELECT q.* INTO STRICT queue_row FROM public.email_messages q JOIN mail.webmail_deliveries d ON d.queue_id=q.message_id
  WHERE d.mailbox=box AND d.item=draft_id;
 IF NOT public.webmail_intent_valid_internal(queue_row) THEN RAISE EXCEPTION 'valid alias intent denied'; END IF;
 UPDATE public.email_messages SET workflow_state='preparing',lease_token=queue_token,
  lease_until=now()+interval '60 seconds',prepared='{}' WHERE message_id=queue_row.message_id;
 INSERT INTO public.email_attempts(message_id,lease_token,state) VALUES(queue_row.message_id,queue_token,'preparing')
  RETURNING attempt_id INTO queue_attempt;
 IF public.get_webmail_render_context(queue_row.message_id,queue_token)->>'from' IS DISTINCT FROM alias_address
  THEN RAISE EXCEPTION 'render context changed the authorized alias'; END IF;
 SELECT d->>'revision' INTO STRICT member_revision
 FROM jsonb_array_elements(public.webmail('organization_users',params||jsonb_build_object('query',admin_id||'@test.invalid'))) AS d;
 PERFORM public.webmail('user_mailboxes',params||jsonb_build_object('userId',admin_id,'expectedRevision',member_revision,
  'grants',jsonb_build_array(jsonb_build_object('mailboxId',box,'manage',false,'sendAs',jsonb_build_array(primary_address)))));
 saved:=public.webmail('settings',params||'{"notify":true}');
 IF saved->>'preferredSender' IS NOT NULL OR saved->>'effectiveSender' IS DISTINCT FROM primary_address
  OR saved->>'replySenderMode' IS DISTINCT FROM 'delivered' OR public.webmail_intent_valid_internal(queue_row)
  THEN RAISE EXCEPTION 'revocation lost behavior or left a permitted queue intent'; END IF;
 PERFORM public.webmail('member',params||jsonb_build_object('userId',admin_id,'manage',true,'sendAs',jsonb_build_array(primary_address)));
 IF NOT public.can_send_webmail(box,admin_id,alias_address) OR public.webmail_intent_valid_internal(queue_row)
  THEN RAISE EXCEPTION 'restoring the grant must not resume a revoked queue intent'; END IF;
 saved:=public.webmail('get',params||jsonb_build_object('id',draft_id));
 IF saved->>'status' IS DISTINCT FROM 'paused' THEN RAISE EXCEPTION 'revoked send must show as paused'; END IF;
 saved:=public.begin_email_send(queue_attempt,queue_token);
 IF saved->>'disposition' IS DISTINCT FROM 'cancelled'
  OR EXISTS(SELECT 1 FROM public.email_messages WHERE message_id=queue_row.message_id AND workflow_state<>'cancelled')
  THEN RAISE EXCEPTION 'revoked alias reached a send permit: %',saved->>'disposition'; END IF;
 saved:=public.webmail('get',params||jsonb_build_object('id',draft_id));
 IF saved->>'from' IS DISTINCT FROM alias_address OR saved->>'text' IS DISTINCT FROM 'Scheduled mail'
  THEN RAISE EXCEPTION 'revocation rewrote queued content'; END IF;
 saved:=public.webmail('cancel',params||jsonb_build_object('id',draft_id));
 IF saved->>'folder' IS DISTINCT FROM 'drafts' OR saved->>'from' IS DISTINCT FROM alias_address
  OR saved->>'text' IS DISTINCT FROM 'Scheduled mail'
  THEN RAISE EXCEPTION 'safe cancellation did not recover the original draft'; END IF;
 PERFORM public.webmail('send',params||jsonb_build_object('id',draft_id,'revision',saved->'revision','sendAt',now()+interval '1 hour'));
 SELECT q.* INTO STRICT queue_row FROM public.email_messages q JOIN mail.webmail_deliveries d ON d.queue_id=q.message_id
  JOIN mail.webmail_items i ON (i.mailbox,i.id,i.revision)=(d.mailbox,d.item,d.revision)
  WHERE d.mailbox=box AND d.item=draft_id;
 IF NOT public.webmail_intent_valid_internal(queue_row) THEN RAISE EXCEPTION 'explicitly rescheduled draft incorrectly inherited a revocation'; END IF;
 PERFORM public.webmail('settings',params||jsonb_build_object('preferredSender',alias_address));
 PERFORM public.webmail('member',params||jsonb_build_object('userId',member_id,'manage',true,'sendAs','[]'::jsonb));
 PERFORM set_config('request.jwt.claim.sub',member_id::text,true);
 PERFORM set_config('request.jwt.claims',claims::text,true);
 PERFORM public.webmail('alias_remove',jsonb_build_object('mailboxId',box,'address',upper(alias_address)));
 IF public.webmail_resolve_recipient(alias_address) IS NOT NULL
  OR EXISTS(SELECT 1 FROM mail.webmail_members WHERE mailbox=box AND (alias_address=ANY(send_as) OR preferred_sender=alias_address))
  OR public.webmail_intent_valid_internal(queue_row)
  OR NOT EXISTS(SELECT 1 FROM mail.webmail_deliveries WHERE queue_id=queue_row.message_id AND sender_revoked)
  OR NOT EXISTS(SELECT 1 FROM mail.webmail_audit WHERE mailbox=box AND actor=member_id AND action='alias_remove' AND target=alias_address)
  THEN RAISE EXCEPTION 'manager alias removal left a route, preference or send intent, or was not audited'; END IF;
 PERFORM set_config('request.jwt.claim.sub',admin_id::text,true);
 PERFORM set_config('request.jwt.claims',admin_claims::text,true);

 limit_count:=public.webmail_alias_limit_internal();
 managed_alias:='support-it@'||domain_name;
 managed_box:=(public.webmail('mailbox',jsonb_build_object('organization',org,'name','IT team',
  'address','team-it@'||domain_name,'aliases',(SELECT jsonb_agg('existing-'||n||'@'||domain_name)
   FROM generate_series(1,limit_count-1) n)))->>'id')::uuid;
 managed_params:=jsonb_build_object('organization',org,'mailboxId',managed_box);
 PERFORM public.webmail('member',managed_params||jsonb_build_object('userId',member_id,'sendAs','[]'::jsonb));
 PERFORM set_config('request.jwt.claim.sub',member_id::text,true);
 PERFORM set_config('request.jwt.claims',claims::text,true);
 BEGIN
  PERFORM public.webmail('alias_add',managed_params||jsonb_build_object('address',managed_alias));
  RAISE EXCEPTION 'reader could create an alias';
 EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'webmail_access_denied' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.webmail('alias_remove',managed_params||jsonb_build_object('address','existing-1@'||domain_name));
  RAISE EXCEPTION 'reader could remove an alias';
 EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'webmail_access_denied' THEN RAISE; END IF; END;
 PERFORM set_config('request.jwt.claim.sub',admin_id::text,true);
 PERFORM set_config('request.jwt.claims',admin_claims::text,true);
 PERFORM public.webmail('member',managed_params||jsonb_build_object('userId',member_id,'manage',true,'sendAs','[]'::jsonb));
 PERFORM set_config('request.jwt.claim.sub',member_id::text,true);
 PERFORM set_config('request.jwt.claims',claims::text,true);
 BEGIN
  PERFORM public.webmail('alias_add',managed_params||jsonb_build_object('address',primary_address));
  RAISE EXCEPTION 'an existing primary address could be claimed as an alias';
 EXCEPTION WHEN unique_violation THEN IF SQLERRM<>'webmail_address_taken' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.webmail('alias_add',managed_params||jsonb_build_object('organization',foreign_org,'address',managed_alias));
  RAISE EXCEPTION 'manager could change the organization of a mailbox';
 EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'webmail_access_denied' THEN RAISE; END IF; END;
 PERFORM public.webmail('alias_add',jsonb_build_object('mailboxId',managed_box,'address',upper(managed_alias)));
 saved:=public.webmail('settings',managed_params);
 IF jsonb_array_length(saved->'aliases')<>limit_count
  OR (saved->>'aliasLimit')::integer IS DISTINCT FROM limit_count
  OR NOT saved->'aliasDomains' ? domain_name
  OR jsonb_array_length(saved->'sendAs')<>limit_count
  OR NOT saved->'sendAs' ? managed_alias
  OR public.can_send_webmail(managed_box,member_id,'team-it@'||domain_name)
  OR (public.webmail_resolve_recipient(managed_alias)->>'mailboxId')::uuid IS DISTINCT FROM managed_box
  THEN RAISE EXCEPTION 'alias creation did not preserve manager scope, limit or inherited sending rights'; END IF;
 PERFORM public.webmail_verify_domain(org,domain_name,true,false);
 IF public.can_send_webmail(managed_box,member_id,managed_alias)
  THEN RAISE EXCEPTION 'manager bypassed disabled sending for the domain'; END IF;
 PERFORM public.webmail_verify_domain(org,domain_name,true,true);
 BEGIN
  PERFORM public.webmail('alias_add',managed_params||jsonb_build_object('address','over-limit@'||domain_name));
  RAISE EXCEPTION 'manager exceeded the mailbox alias limit';
 EXCEPTION WHEN invalid_parameter_value THEN IF SQLERRM<>'webmail_alias_limit' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.webmail('alias_remove',managed_params||jsonb_build_object('organization',foreign_org,'address',managed_alias));
  RAISE EXCEPTION 'manager could remove an alias outside its organization';
 EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'webmail_access_denied' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.webmail('alias_remove',managed_params||jsonb_build_object('address','team-it@'||domain_name));
  RAISE EXCEPTION 'manager could remove a primary address';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'webmail_alias_missing' THEN RAISE; END IF; END;
 PERFORM set_config('request.jwt.claim.sub',admin_id::text,true);
 PERFORM set_config('request.jwt.claims',admin_claims::text,true);
 BEGIN
  PERFORM public.webmail('alias_add',managed_params||jsonb_build_object('address','over-limit@'||domain_name));
  RAISE EXCEPTION 'organization administrator exceeded the mailbox alias limit';
 EXCEPTION WHEN invalid_parameter_value THEN IF SQLERRM<>'webmail_alias_limit' THEN RAISE; END IF; END;
END $$;
ROLLBACK;
