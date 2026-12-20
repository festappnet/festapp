-- Reuse recent manual spam feedback within the receiving organization.

-- SOURCE: webmail/spam_feedback.sql
ALTER TABLE mail.webmail_items ADD COLUMN spam_fingerprint text
 CHECK (spam_fingerprint ~ '^[0-9a-f]{64}$');

CREATE TABLE mail.webmail_spam_feedback (
 organization bigint NOT NULL REFERENCES mail.webmail_settings ON DELETE CASCADE,
 fingerprint text NOT NULL CHECK (fingerprint ~ '^[0-9a-f]{64}$'),
 spam boolean NOT NULL,
 expires_at timestamptz NOT NULL,
 PRIMARY KEY (organization,fingerprint)
);
CREATE INDEX webmail_spam_feedback_expiry ON mail.webmail_spam_feedback(expires_at);
ALTER TABLE mail.webmail_spam_feedback ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_spam_feedback FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_reserve_classification(
 p_mailbox uuid,p_recipient text,p_digest text,p_authenticated_from text,p_spam_fingerprint text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE permit jsonb;
BEGIN
 PERFORM public.require_service_role();
 -- Check paid participants without making an AI reservation.
 permit:=public.webmail_reserve_classification(p_mailbox,p_recipient,NULL,p_authenticated_from);
 IF permit->'paidParticipant'='true' THEN RETURN permit; END IF;
 IF lower(btrim(p_authenticated_from)) ~ '^[^@[:space:]]+@[^@[:space:]]+$' AND EXISTS(
  SELECT 1 FROM mail.webmail_addresses a JOIN mail.webmail_settings s USING(organization)
  JOIN mail.webmail_domains d ON d.organization=a.organization AND d.domain=a.domain
  JOIN mail.webmail_spam_feedback f ON f.organization=s.organization AND f.fingerprint=p_spam_fingerprint
  WHERE a.address=lower(btrim(p_recipient)) AND a.mailbox=p_mailbox
   AND s.enabled AND s.receive AND d.receive AND s.spam_enabled AND f.spam AND f.expires_at>now()
 ) THEN RETURN '{"allowed":false,"reuseSpam":true}'; END IF;
 RETURN public.webmail_reserve_classification(p_mailbox,p_recipient,p_digest);
END $$;
REVOKE ALL ON FUNCTION public.webmail_reserve_classification(uuid,text,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_reserve_classification(uuid,text,text,text,text) TO service_role;

-- SOURCE: webmail/transport.sql
CREATE OR REPLACE FUNCTION public.webmail_receive(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid; b mail.webmail_boxes; new_id uuid:=gen_random_uuid(); parent uuid; original uuid; original_key text; stored_size bigint;
 fingerprint text:=p_data->>'digest'; parent_subject text; rule jsonb; destination text:='inbox';
 tags text[]:='{}'; content_data jsonb; reply mail.webmail_items; sender text; incoming_from text:=lower(p_data->>'from');
 delivery text:=p_data->>'deliveryId'; raw_hash text:=p_data->>'rawHash'; receipt mail.webmail_inbound_receipts;
 delivery_result jsonb; silent_recovery boolean:=coalesce(p_data->'recoverySilent'='true',false);
 spam_allowlisted boolean:=coalesce(p_data->'spamAllowlisted'='true'::jsonb,false);
 spam_verdict text;
 spam_fingerprint text:=p_data->>'spamFingerprint';
BEGIN
 PERFORM public.require_service_role();
 IF p_data ? 'deliveryId' THEN
  IF coalesce(delivery,'') !~ '^[0-9a-f]{64}$' OR coalesce(raw_hash,'') !~ '^[0-9a-f]{64}$'
   OR p_data->>'mailboxId' IS NULL THEN RAISE EXCEPTION 'webmail_invalid_delivery'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('webmail:inbound:'||delivery,0));
  SELECT * INTO receipt FROM mail.webmail_inbound_receipts r WHERE r.delivery_id=delivery;
  IF FOUND THEN
   IF receipt.mailbox IS DISTINCT FROM (p_data->>'mailboxId')::uuid OR receipt.raw_hash IS DISTINCT FROM raw_hash
    THEN RETURN '{"blocked":"receipt_conflict"}'; END IF;
   RETURN receipt.result;
  END IF;
 END IF;
 box:=(public.webmail_resolve_recipient(p_data->>'recipient')->>'mailboxId')::uuid;
 IF box IS NULL OR (p_data ? 'mailboxId' AND (p_data->>'mailboxId')::uuid IS DISTINCT FROM box) THEN
  IF delivery IS NOT NULL THEN RETURN '{"blocked":"route_changed"}'; END IF;
  RAISE EXCEPTION 'webmail_invalid_route';
 END IF;
 IF coalesce(fingerprint,'') !~ '^[0-9a-f]{64}$' OR p_data->>'rawKey' IS NULL
  OR p_data->>'rawKey' !~ ('^mail/'||box||'/incoming/'||fingerprint||'/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/original[.]eml$')
  OR coalesce((p_data->>'rawSize')::bigint,-1) NOT BETWEEN 0 AND 26214400
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_data->'attachments') f WHERE (f->>'id')::uuid IS NULL
    OR coalesce((f->>'size')::bigint,-1) NOT BETWEEN 0 AND 26214400)
 THEN RAISE EXCEPTION 'webmail_invalid_route'; END IF;
 PERFORM 1 FROM mail.webmail_settings s JOIN mail.webmail_boxes x ON x.organization=s.organization WHERE x.id=box FOR SHARE OF s;
 SELECT * INTO b FROM mail.webmail_boxes WHERE id=box FOR UPDATE;
 IF NOT FOUND OR (public.webmail_resolve_recipient(p_data->>'recipient')->>'mailboxId')::uuid IS DISTINCT FROM box THEN
  IF delivery IS NOT NULL THEN RETURN '{"blocked":"route_changed"}'; END IF;
  RAISE EXCEPTION 'webmail_invalid_route';
 END IF;
 SELECT id,raw_key INTO original,original_key FROM mail.webmail_items WHERE mailbox=box AND digest=fingerprint;
 IF FOUND THEN
  IF original_key IS DISTINCT FROM p_data->>'rawKey' THEN
   PERFORM public.webmail_detach_incoming_internal(p_data->>'rawKey',p_data->'attachments');
  END IF;
  delivery_result:=jsonb_build_object('mailboxId',box,'id',original,'duplicate',true);
  IF delivery IS NOT NULL THEN
   INSERT INTO mail.webmail_inbound_receipts(delivery_id,mailbox,raw_hash,result) VALUES(delivery,box,raw_hash,delivery_result);
  END IF;
  RETURN delivery_result;
 END IF;
 -- Prefer the explicit parent, then walk References from newest to oldest.
 -- Resolve SES identifiers in that same order because SES rewrites Message-ID.
 WITH headers AS (
  SELECT trim(both '<>' FROM p_data->>'inReplyTo') AS internet_id,0::bigint AS priority
  UNION ALL
  SELECT trim(both '<>' FROM value),-ord
  FROM jsonb_array_elements_text(p_data->'references') WITH ORDINALITY AS refs(value,ord)
 ), candidates AS (
  SELECT h.priority,0 AS source,i.id,i.changed_at,i.thread_id,i.content->>'subject' AS subject
  FROM headers h JOIN mail.webmail_items i ON i.mailbox=box AND i.internet_id=h.internet_id
  UNION ALL
  SELECT h.priority,1,i.id,i.changed_at,i.thread_id,i.content->>'subject'
  FROM headers h JOIN public.email_messages q ON q.provider_message_id=split_part(h.internet_id,'@',1)
  JOIN mail.webmail_deliveries d ON d.queue_id=q.message_id AND d.mailbox=box
  JOIN mail.webmail_items i ON (i.mailbox,i.id,i.revision)=(d.mailbox,d.item,d.revision)
  WHERE split_part(h.internet_id,'@',2)='amazonses.com' OR h.internet_id LIKE '%@%.amazonses.com'
 )
 SELECT thread_id,subject INTO parent,parent_subject FROM candidates
 ORDER BY (priority=0) DESC,priority,source,changed_at DESC,id LIMIT 1;
 IF lower(regexp_replace(btrim(coalesce(parent_subject,'')),'^((re|aw|sv)[[:space:]]*:[[:space:]]*)+','','i'))
  <> lower(regexp_replace(btrim(coalesce(p_data->>'subject','')),'^((re|aw|sv)[[:space:]]*:[[:space:]]*)+','','i'))
 THEN parent:=NULL; END IF;
 IF silent_recovery OR spam_allowlisted OR coalesce(spam_fingerprint,'') !~ '^[0-9a-f]{64}$' THEN
  spam_fingerprint:=NULL;
 END IF;
 -- A mailbox's explicit folder rules win over automatic filing.
 IF p_data ? 'classification' THEN
  BEGIN
   IF public.webmail_settle_classification_internal(b.organization,box,fingerprint,p_data->'classification')
    AND NOT spam_allowlisted AND NOT silent_recovery THEN
     spam_verdict:=CASE WHEN p_data#>>'{classification,outcome}'='spam' THEN 'spam' ELSE 'suspicious' END;
     IF spam_verdict='spam' THEN destination:='spam'; END IF;
   END IF;
  EXCEPTION WHEN OTHERS THEN
   destination:='inbox';
   spam_verdict:=NULL;
  END;
 END IF;
 IF p_data->'reuseSpam'='true' AND EXISTS(
  SELECT 1 FROM mail.webmail_spam_feedback f JOIN mail.webmail_settings s USING(organization)
  WHERE f.organization=b.organization AND f.fingerprint=spam_fingerprint
   AND f.spam AND f.expires_at>now() AND s.spam_enabled
 ) THEN
  destination:='spam';
  spam_verdict:='spam';
 END IF;
 FOR rule IN SELECT value FROM jsonb_array_elements(b.rules) LOOP
  IF rule->>'field' IN ('from','subject') AND length(rule->>'contains')>0 AND
   strpos(lower(p_data->>(rule->>'field')),lower(rule->>'contains'))>0 THEN
   IF rule->>'folder'=ANY(b.folders||ARRAY['inbox','archive','trash','spam'])
    AND NOT (spam_allowlisted AND rule->>'folder'='spam') THEN destination:=rule->>'folder'; END IF;
   IF rule->>'label'=ANY(b.labels) THEN tags:=array_append(tags,rule->>'label'); END IF;
  END IF;
 END LOOP;
 content_data:=public.webmail_reference_data_internal(p_data)||jsonb_build_object('from',coalesce(p_data->>'from',''),'to',coalesce(p_data->'to','[]'),
  'replyTo',coalesce(p_data->'replyTo','[]'),'cc',coalesce(p_data->'cc','[]'),'bcc','[]'::jsonb,'subject',coalesce(p_data->>'subject',''),
  'html',coalesce(p_data->>'html',''),'text',coalesce(p_data->>'text',''),'attachments',coalesce((SELECT jsonb_agg(value-'key') FROM jsonb_array_elements(p_data->'attachments')),'[]'));
 IF spam_verdict IS NOT NULL THEN
  content_data:=content_data||jsonb_build_object('spamVerdict',spam_verdict);
 END IF;
 stored_size:=(p_data->>'rawSize')::bigint+coalesce((SELECT sum((value->>'size')::bigint) FROM jsonb_array_elements(p_data->'attachments')),0);
 IF NOT public.webmail_space_internal(box,stored_size+octet_length(content_data::text))
  OR EXISTS(SELECT 1 FROM mail.webmail_purge_jobs j WHERE j.object_key=p_data->>'rawKey') THEN
  IF delivery IS NULL THEN
   PERFORM public.webmail_detach_incoming_internal(p_data->>'rawKey',p_data->'attachments');
  END IF;
  RETURN jsonb_build_object('mailboxId',box,'id',NULL,'quotaExceeded',true);
 END IF;
 UPDATE mail.webmail_boxes SET used_bytes=used_bytes+stored_size+octet_length(content_data::text) WHERE id=box;
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,labels,digest,raw_key,internet_id,from_name,content,incoming_bytes,trashed_at,spammed_at,spam_fingerprint)
 VALUES(box,new_id,coalesce(parent,new_id),'received',destination,tags,fingerprint,p_data->>'rawKey',
  nullif(trim(both '<>' FROM p_data->>'messageId'),''),
  nullif(btrim(left(p_data->>'fromName',160)),''),content_data,stored_size,
  CASE WHEN destination='trash' THEN now() END,CASE WHEN destination='spam' THEN now() END,spam_fingerprint);
 IF NOT (delivery IS NOT NULL AND silent_recovery) AND destination='inbox' AND p_data->'digestEligible'='true' THEN
  BEGIN
   PERFORM public.webmail_digest_receive_internal(box,new_id);
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target) VALUES(b.organization,'digest_capture_failed',box,new_id::text);
  END;
 END IF;
 -- Do not let a bad or rate-limited automatic response roll back inbound mail.
 IF NOT (delivery IS NOT NULL AND silent_recovery) AND p_data->'autoReplyAllowed'='true' AND destination NOT IN ('trash','spam') AND b.vacation<>''
  AND (b.absence_enabled IS NULL OR (b.absence_enabled AND b.absence_auto_reply
   AND (b.absence_starts_at IS NULL OR b.absence_starts_at<=statement_timestamp())
   AND (b.absence_ends_at IS NULL OR b.absence_ends_at>statement_timestamp())))
  AND incoming_from ~ '^[a-z0-9._%+-]+@[a-z0-9.-]+$'
  AND NOT EXISTS(SELECT 1 FROM mail.webmail_addresses WHERE address=incoming_from)
  AND NOT EXISTS(SELECT 1 FROM mail.webmail_items i WHERE i.mailbox=box AND i.changed_at>now()-interval '7 days'
   AND i.content->'automatic'='true' AND i.content->'to' ? incoming_from) THEN
  BEGIN
   SELECT address INTO sender FROM mail.webmail_addresses WHERE mailbox=box AND is_primary;
   IF public.can_send_webmail(box,b.vacation_actor,sender) THEN
    INSERT INTO mail.webmail_items(mailbox,id,thread_id,author,kind,folder,reply_to_id,content)
    VALUES(box,gen_random_uuid(),coalesce(parent,new_id),b.vacation_actor,'draft','drafts',new_id,
     jsonb_build_object('from',sender,'to',jsonb_build_array(incoming_from),'cc','[]'::jsonb,'bcc','[]'::jsonb,
      'subject','Automatická odpověď','text',b.vacation,'html','','automatic',true,'attachments','[]'::jsonb))
    RETURNING * INTO reply;
    IF NOT public.webmail_space_internal(box,reply.body_bytes) THEN RAISE EXCEPTION 'webmail_quota_exceeded'; END IF;
    UPDATE mail.webmail_boxes SET used_bytes=used_bytes+reply.body_bytes WHERE id=box;
    PERFORM public.webmail_submit_internal(reply,now());
   END IF;
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target) VALUES(b.organization,'vacation_failed',box,new_id::text);
  END;
 END IF;
 IF NOT (delivery IS NOT NULL AND silent_recovery) AND destination NOT IN ('trash','spam') THEN
  BEGIN
   PERFORM public.webmail_enqueue_incoming_push_internal(box,new_id);
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target)
    VALUES(b.organization,'incoming_push_failed',box,new_id::text);
  END;
 END IF;
 delivery_result:=jsonb_build_object('mailboxId',box,'id',new_id,'duplicate',false);
 IF delivery IS NOT NULL THEN
  INSERT INTO mail.webmail_inbound_receipts(delivery_id,mailbox,raw_hash,result) VALUES(delivery,box,raw_hash,delivery_result);
 END IF;
 RETURN delivery_result;
END $$;

-- SOURCE: webmail/rpc.sql
CREATE OR REPLACE FUNCTION public.webmail(p_action text,p_data jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 who uuid:=auth.uid(); box uuid:=(p_data->>'mailboxId')::uuid; b mail.webmail_boxes;
 item_id uuid; i mail.webmail_items; result jsonb; attachment jsonb; files jsonb; payload jsonb;
 expected integer; reply_id uuid; thread uuid; ids uuid[]; new_folder text:=p_data->>'folder';
 group_inbox boolean:=coalesce(p_action='list_snapshot' AND new_folder='inbox' AND p_data->'conversations'='true'
  AND p_data->'allMail' IS DISTINCT FROM 'true' AND p_data->'olderMail' IS DISTINCT FROM 'true',false);
 file_id uuid; assurance text; contact_query text; history_boundary timestamptz;
 absence jsonb; absence_start timestamptz; absence_end timestamptz;
BEGIN
 IF p_action IS NULL OR who IS NULL OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR octet_length(p_data::text)>2400000
 THEN RAISE EXCEPTION 'webmail_invalid_request'; END IF;
 assurance:=public.get_account_assurance_v1();
 IF assurance IS DISTINCT FROM 'allowed' OR auth.jwt()->>'sub' IS DISTINCT FROM who::text
 THEN RAISE insufficient_privilege USING MESSAGE=coalesce(nullif(assurance,'allowed'),'invalid_session'); END IF;
 IF p_action='context' THEN
  RETURN jsonb_build_object('profile',(SELECT jsonb_build_object('name',nullif(btrim(concat_ws(' ',u.name,u.surname)),''),
   'email',u.email_readonly) FROM public.user_info u WHERE u.id=who),
   'organizations',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'id',o.id,'name',o.title,'admin',public.can_manage_organization_settings(o.id),
   'enabled',coalesce(s.enabled,false),'receive',coalesce(s.receive,false),
   'signatureTemplate',coalesce(s.signature_template,'off'),
   'trashRetentionDays',coalesce(s.trash_retention_days,30),'mailboxQuotaBytes',coalesce(s.mailbox_quota_bytes,1073741824),
   'digestAgeHours',CASE WHEN c.started_at<=statement_timestamp() THEN s.digest_age_hours END,
   'digestIntervalHours',CASE WHEN c.started_at<=statement_timestamp() THEN s.digest_interval_hours END,
   'historyCutoff',s.history_cutoff,'mobileIos',coalesce(s.mobile_ios,false),'mobileAndroid',coalesce(s.mobile_android,false)) ORDER BY o.id)
   FROM public.organizations o LEFT JOIN mail.webmail_settings s ON s.organization=o.id
   LEFT JOIN mail.webmail_digest_config c ON c.organization=o.id
   WHERE public.can_manage_organization_settings(o.id) OR EXISTS(SELECT 1 FROM mail.webmail_boxes x
    WHERE x.organization=o.id AND public.can_read_webmail(x.id,who))),'[]'),
   'mailboxes',coalesce((SELECT jsonb_agg(public.webmail_box_internal(x,who) ORDER BY x.name,x.id)
    FROM mail.webmail_boxes x JOIN mail.webmail_members m ON m.mailbox=x.id AND m.actor=who
    WHERE public.can_read_webmail(x.id,who)),'[]'));
 END IF;
 IF p_action='read_push_items' THEN
  IF jsonb_typeof(p_data->'items') IS DISTINCT FROM 'array' OR octet_length(p_data::text)>8192 THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_request';
  END IF;
  IF jsonb_array_length(p_data->'items')>64 THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_request';
  END IF;
  WITH requested AS (
   SELECT DISTINCT mailbox,message FROM jsonb_to_recordset(p_data->'items') AS x(mailbox uuid,message uuid)
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object('mailbox',push_item.mailbox,'message',push_item.id)),'[]'::jsonb) INTO result
  FROM requested x
  JOIN mail.webmail_boxes mb ON mb.id=x.mailbox AND mb.organization=(p_data->>'organization')::bigint
  JOIN mail.webmail_items push_item ON push_item.mailbox=mb.id AND push_item.id=x.message AND push_item.kind='received' AND push_item.deleted_at IS NULL
  LEFT JOIN mail.webmail_flags f ON f.mailbox=push_item.mailbox AND f.item=push_item.id AND f.actor=who
  WHERE public.can_read_webmail(mb.id,who)
   AND coalesce(f.read_by_actor,(push_item.content->>'initialRead')::boolean,false);
  RETURN result;
 END IF;
 IF p_action='search_mailboxes' THEN
  RETURN public.webmail_search_mailboxes_internal((p_data->>'organization')::bigint,who,p_data);
 END IF;
 IF p_action IN ('admin','configure','domain','mailbox','member','organization_users','mail_admin_directory','user_mailboxes') THEN
  RETURN public.webmail_admin_internal(p_action,p_data);
 END IF;
 IF NOT public.can_read_webmail(box,who) THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
 IF p_action='sender_profile' THEN
  -- A shared mailbox confers no participant rights. Resolve only the stored
  -- From address, and check ambiguity before projecting any event roles.
  IF p_data-ARRAY['mailboxId','messageId']<>'{}'::jsonb THEN RAISE EXCEPTION 'webmail_invalid_request'; END IF;
  SELECT lower(btrim(x.content->>'from')),mb.organization INTO contact_query,b.organization
   FROM mail.webmail_items x JOIN mail.webmail_boxes mb ON mb.id=x.mailbox
   WHERE x.mailbox=box AND x.id=(p_data->>'messageId')::uuid AND x.deleted_at IS NULL
    AND x.kind='received' AND x.folder NOT IN ('sent','drafts')
    AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(x.content->'gmailLabels') l(label)
     WHERE lower(btrim(l.label)) IN ('draft','drafts','koncept','koncepty','sent','odeslané','odeslané zprávy'));
  IF nullif(contact_query,'') IS NULL THEN RETURN 'null'::jsonb; END IF;
  WITH matches AS MATERIALIZED (
   SELECT u.id, nullif(btrim(concat_ws(' ',u.name,u.surname)),'') AS name,
    o.id AS occasion,o.title,ou.data->>'is_volunteer'='true' AS volunteer
   FROM public.user_info u JOIN public.occasion_users ou ON ou."user"=u.id
   JOIN public.occasions o ON o.id=ou.occasion AND o.organization=b.organization
   WHERE lower(btrim(u.email_readonly))=contact_query
    AND public.can_read_participant_contacts(o.id) IS TRUE
    AND public.organization_member_visible_internal(b.organization,u.id)
  )
  SELECT jsonb_build_object('name',min(p.name),'events',jsonb_agg(jsonb_build_object(
   'title',p.title,'role',CASE WHEN p.volunteer THEN 'volunteer' ELSE 'participant' END)
   ORDER BY p.title,p.occasion)) INTO result
  FROM matches p WHERE public.can_manage_occasion_participants(p.occasion) IS TRUE
   AND (SELECT count(DISTINCT id) FROM matches)=1
  HAVING count(*)>0;
  RETURN coalesce(result,'null'::jsonb);
 END IF;
 IF p_action='recipient_suggestions' THEN
  SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box;
  IF NOT public.can_send_webmail(box,who,NULL) THEN RAISE insufficient_privilege USING MESSAGE='webmail_send_denied'; END IF;
  contact_query:=lower(btrim(p_data->>'query'));
  IF contact_query IS NULL OR length(contact_query) NOT BETWEEN 2 AND 80 THEN RETURN '[]'::jsonb; END IF;
  RETURN public.webmail_recipient_suggestions_internal(box,b.organization,contact_query);
 END IF;
 -- Serialize authorization changes with writes, including toggling an organization off.
 IF p_action NOT IN ('list','list_snapshot','unread_counts','get','thread','attachment_scope') THEN
  PERFORM 1 FROM mail.webmail_settings s JOIN mail.webmail_boxes x ON x.organization=s.organization
   WHERE x.id=box FOR SHARE OF s;
  PERFORM 1 FROM mail.webmail_members WHERE mailbox=box AND actor=who FOR SHARE;
  IF NOT public.can_read_webmail(box,who) THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
 END IF;
 SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box;
 IF p_action IN ('list','list_snapshot','unread_counts','thread') THEN
  SELECT s.history_cutoff INTO history_boundary FROM mail.webmail_settings s WHERE s.organization=b.organization;
  IF p_action='unread_counts' THEN
   RETURN jsonb_build_object('inboxUnread',public.webmail_unread_counts_internal(b.organization,who,history_boundary));
  END IF;
  -- Keep the page and exact total on one snapshot with the same predicates.
  -- Inline matches so the indexed page can stop early. Only projected page rows
  -- need message content beyond the fields used for filtering.
  WITH matches AS NOT MATERIALIZED (
   SELECT x.id,x.thread_id,x.changed_at,
    coalesce(x.seen,(x.content->>'initialRead')::boolean,x.kind<>'received') AS seen
   FROM mail.webmail_items x
   CROSS JOIN LATERAL (SELECT CASE WHEN x.folder='outbox' THEN
     (SELECT d.folder FROM public.webmail_delivery_internal(x.mailbox,x.id,x.revision,x.send_at,x.folder) d)
    ELSE x.folder END AS folder) visible
   WHERE x.mailbox=box AND x.deleted_at IS NULL AND (p_action<>'thread' OR x.thread_id=(p_data->>'threadId')::uuid)
    AND (p_action='thread' OR
     CASE
     WHEN p_data->'allMail'='true' OR p_data->'olderMail'='true' THEN
      (p_data->'olderMail' IS DISTINCT FROM 'true'::jsonb OR x.changed_at<history_boundary)
      AND x.folder NOT IN ('trash','spam','drafts')
      AND (x.folder<>'outbox' OR visible.folder='sent')
     -- System workflows use their own queue. Vacation replies are mailbox
     -- items and remain in their threads, but are not personal Sent mail.
     WHEN new_folder='sent' THEN x.content->'automatic' IS DISTINCT FROM 'true'::jsonb
      AND visible.folder='sent'
     WHEN new_folder='inbox' THEN x.folder IN ('inbox','archive') AND public.webmail_inbox_item(history_boundary,x)
     ELSE new_folder IS NULL OR visible.folder=new_folder END)
    AND (nullif(p_data->>'query','') IS NULL OR strpos(lower((x.content-ARRAY['html','spamVerdict'])::text),lower(p_data->>'query'))>0)
    AND (p_data->>'after' IS NULL OR x.changed_at>=(p_data->>'after')::timestamptz)
    AND (p_data->>'before' IS NULL OR x.changed_at<(p_data->>'before')::timestamptz)
    AND (NOT coalesce((p_data->>'unread')::boolean,false) OR NOT coalesce(x.seen,(x.content->>'initialRead')::boolean,x.kind<>'received'))
    AND (NOT coalesce((p_data->>'hasAttachments')::boolean,false) OR jsonb_array_length(x.content->'attachments')>0)
  ), inbox_threads AS (
   SELECT DISTINCT ON (thread_id) id,thread_id,changed_at,
    bool_and(seen) OVER (PARTITION BY thread_id) AS seen
   FROM matches WHERE group_inbox ORDER BY thread_id,changed_at DESC,id
  ), message_page AS (
   SELECT id,changed_at AS activity_at,NULL::boolean AS conversation_read
   FROM matches WHERE NOT group_inbox ORDER BY changed_at DESC,id
   LIMIT greatest(1,least(coalesce((p_data->>'limit')::int,200),500))
    OFFSET greatest(0,(p_data->>'offset')::int)
  ), conversation_page AS (
   SELECT id,changed_at AS activity_at,seen AS conversation_read
   FROM inbox_threads ORDER BY changed_at DESC,id
   LIMIT greatest(1,least(coalesce((p_data->>'limit')::int,200),500))
    OFFSET greatest(0,(p_data->>'offset')::int)
  ), page AS MATERIALIZED (
   SELECT x.id,x.thread_id,p.activity_at,public.webmail_item_internal(x,who)||
    CASE WHEN group_inbox THEN jsonb_build_object('conversationRead',p.conversation_read,'conversationSuspicious',EXISTS(
      SELECT 1 FROM mail.webmail_items warned
      WHERE warned.mailbox=box AND warned.thread_id=x.thread_id AND warned.deleted_at IS NULL
       AND warned.folder IN ('inbox','archive') AND public.webmail_inbox_item(history_boundary,warned)
       AND warned.content->>'spamVerdict'='suspicious'))
     ELSE '{}'::jsonb END AS item
   FROM (SELECT * FROM message_page UNION ALL SELECT * FROM conversation_page) p JOIN mail.webmail_items x ON x.mailbox=box AND x.id=p.id
  ), participants AS MATERIALIZED (
   SELECT t.thread_id,public.webmail_thread_participants_internal(box,t.thread_id,who) AS summary
   FROM (SELECT DISTINCT thread_id FROM page WHERE p_action<>'thread' AND new_folder='inbox') t
  ), messages AS (
   SELECT coalesce(jsonb_agg(v.item||coalesce(p.summary,'{}'::jsonb) ORDER BY
    CASE WHEN p_action='thread' THEN v.activity_at END ASC,
    v.activity_at DESC,v.id),'[]') AS items
   FROM page v LEFT JOIN participants p USING(thread_id)
  )
  SELECT CASE WHEN p_action<>'list_snapshot' THEN messages.items ELSE
   jsonb_build_object('rows',messages.items,'total',CASE WHEN group_inbox THEN (SELECT count(*) FROM inbox_threads) ELSE (SELECT count(*) FROM matches) END,'inboxUnread',public.webmail_unread_counts_internal(b.organization,who,history_boundary)
   ) END INTO result FROM messages
  WHERE public.can_read_webmail(box,who);
  IF NOT FOUND THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
  RETURN result;
 ELSIF p_action IN ('empty_trash','delete_trash_selection') THEN
  IF NOT public.can_manage_webmail(box,who) THEN RAISE EXCEPTION 'webmail_manage_denied'; END IF;
  IF p_action='delete_trash_selection' THEN
   IF p_data-ARRAY['mailboxId','ids']<>'{}'::jsonb OR jsonb_typeof(p_data->'ids') IS DISTINCT FROM 'array'
    THEN RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_update'; END IF;
   IF jsonb_array_length(p_data->'ids') NOT BETWEEN 1 AND 500
    THEN RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_update'; END IF;
   ids:=ARRAY(SELECT DISTINCT value::uuid FROM jsonb_array_elements_text(p_data->'ids'));
   PERFORM 1 FROM mail.webmail_items WHERE mailbox=box AND folder='trash' AND id=ANY(ids) ORDER BY id FOR UPDATE;
   GET DIAGNOSTICS expected=ROW_COUNT;
   IF expected<>cardinality(ids) THEN RAISE invalid_parameter_value USING MESSAGE='webmail_trash_changed'; END IF;
  END IF;
  UPDATE mail.webmail_items SET deleted_at=clock_timestamp()
  WHERE mailbox=box AND folder='trash' AND deleted_at IS NULL AND (p_action='empty_trash' OR id=ANY(ids));
  GET DIAGNOSTICS expected=ROW_COUNT;
  IF expected>0 OR p_action='empty_trash' THEN
   INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(b.organization,who,p_action,box,expected::text);
  END IF;
  RETURN jsonb_build_object('ok',true,'count',expected);
 ELSIF p_action='settings' THEN
  IF p_data ?| ARRAY['folders','labels','vacation','rules','absence'] THEN
   IF NOT public.can_manage_webmail(box,who) THEN RAISE EXCEPTION 'webmail_manage_denied'; END IF;
   IF EXISTS(SELECT 1 FROM jsonb_array_elements_text(p_data->'folders') WHERE value IN
     ('inbox','archive','trash','spam','sent','drafts','outbox','starred')) OR jsonb_array_length(p_data->'rules')>100 OR length(p_data->>'vacation')>16000 OR
    EXISTS(SELECT 1 FROM jsonb_array_elements_text(coalesce(p_data->'folders','[]')||coalesce(p_data->'labels','[]'))
      WHERE value IS NULL OR length(value) NOT BETWEEN 1 AND 120) THEN RAISE EXCEPTION 'webmail_invalid_settings'; END IF;
   IF p_data ? 'absence' THEN
    absence:=p_data->'absence';
    IF jsonb_typeof(absence) IS DISTINCT FROM 'object' THEN
     RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_settings';
    END IF;
    IF absence-ARRAY['enabled','startsAt','endsAt','autoReply']<>'{}'::jsonb
     OR jsonb_typeof(absence->'enabled') IS DISTINCT FROM 'boolean'
     OR jsonb_typeof(absence->'autoReply') IS DISTINCT FROM 'boolean'
     OR NOT (absence ?& ARRAY['startsAt','endsAt'])
     OR EXISTS(SELECT 1 FROM jsonb_each(absence) field
      WHERE field.key IN ('startsAt','endsAt') AND field.value<>'null'::jsonb
       AND (jsonb_typeof(field.value)<>'string' OR field.value#>>'{}' !~
        '^[0-9]{4}-[0-9]{2}-[0-9]{2}T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]([.][0-9]{1,6})?(Z|[+-][0-9]{2}:[0-9]{2})$'))
    THEN RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_settings'; END IF;
    BEGIN
     absence_start:=(absence->>'startsAt')::timestamptz;
     absence_end:=(absence->>'endsAt')::timestamptz;
    EXCEPTION WHEN invalid_datetime_format OR datetime_field_overflow OR invalid_time_zone_displacement_value THEN
     RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_settings';
    END;
   END IF;
   UPDATE mail.webmail_boxes SET
    folders=CASE WHEN p_data ? 'folders' THEN ARRAY(SELECT jsonb_array_elements_text(p_data->'folders')) ELSE folders END,
    labels=CASE WHEN p_data ? 'labels' THEN ARRAY(SELECT jsonb_array_elements_text(p_data->'labels')) ELSE labels END,
    rules=coalesce(p_data->'rules',rules),vacation=coalesce(p_data->>'vacation',vacation),
    absence_enabled=CASE WHEN absence IS NOT NULL THEN (absence->>'enabled')::boolean ELSE absence_enabled END,
    absence_starts_at=CASE WHEN absence IS NOT NULL THEN absence_start ELSE absence_starts_at END,
    absence_ends_at=CASE WHEN absence IS NOT NULL THEN absence_end ELSE absence_ends_at END,
    absence_auto_reply=CASE WHEN absence IS NOT NULL THEN (absence->>'autoReply')::boolean
     WHEN p_data->>'vacation' !~ '[^[:space:]]' THEN false ELSE absence_auto_reply END,
    vacation_actor=CASE WHEN p_data ? 'vacation' OR absence @> '{"enabled":true,"autoReply":true}'
     THEN who ELSE vacation_actor END WHERE id=box RETURNING * INTO b;
   INSERT INTO mail.webmail_audit(organization,actor,action,mailbox) VALUES(b.organization,who,'settings',box);
  END IF;
  IF p_data ? 'unreadDigest' THEN
   IF jsonb_typeof(p_data->'unreadDigest') IS DISTINCT FROM 'boolean' OR NOT EXISTS(
    SELECT 1 FROM mail.webmail_digest_config WHERE organization=b.organization AND started_at<=statement_timestamp())
    THEN RAISE EXCEPTION 'webmail_invalid_settings'; END IF;
   INSERT INTO mail.webmail_digest_profiles AS p(organization,actor,enabled,since_at)
   VALUES(b.organization,who,(p_data->>'unreadDigest')::boolean,clock_timestamp())
   ON CONFLICT(organization,actor) DO UPDATE SET enabled=excluded.enabled,since_at=excluded.since_at,due_at=NULL
    WHERE p.enabled IS DISTINCT FROM excluded.enabled;
  END IF;
  IF (p_data ? 'signatureUseTemplate' AND jsonb_typeof(p_data->'signatureUseTemplate')<>'boolean')
    OR (p_data ? 'signatureHtml' AND
    (jsonb_typeof(p_data->'signatureHtml') NOT IN ('string','null') OR octet_length(p_data->>'signatureHtml')>300000))
    OR (p_data ? 'signaturePhoto' AND
      (jsonb_typeof(p_data->'signaturePhoto') NOT IN ('string','null') OR octet_length(p_data->>'signaturePhoto')>262180
        OR p_data->>'signaturePhoto' !~ '^data:image/(png|jpeg|gif);base64,[A-Za-z0-9+/]+={0,2}$'))
  THEN RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_settings'; END IF;
  UPDATE mail.webmail_members SET notify=coalesce((p_data->>'notify')::boolean,notify),
   extended_preview=coalesce((p_data->>'extendedPreview')::boolean,extended_preview),
   signature=coalesce(p_data->>'signature',signature),
   signature_html=CASE WHEN p_data ? 'signatureHtml' THEN p_data->>'signatureHtml'
    WHEN p_data->>'signature' IS NOT NULL AND p_data->>'signature' IS DISTINCT FROM signature THEN NULL
    ELSE signature_html END,
   signature_use_template=CASE WHEN p_data ? 'signatureUseTemplate' THEN (p_data->>'signatureUseTemplate')::boolean
    WHEN p_data->>'signature' IS NOT NULL AND p_data->>'signature' IS DISTINCT FROM signature THEN false
    ELSE signature_use_template END,
   signature_photo=CASE WHEN p_data ? 'signaturePhoto' THEN p_data->>'signaturePhoto' ELSE signature_photo END
   WHERE mailbox=box AND actor=who;
  RETURN public.webmail_box_internal(b,who);
 ELSIF p_action='attachment_scope' THEN
  IF (p_data->>'write')::boolean THEN
   IF NOT public.can_send_webmail(box,who,NULL) THEN RAISE EXCEPTION 'webmail_send_denied'; END IF;
   IF NOT public.webmail_space_internal(box,coalesce((p_data->>'size')::bigint,0)) THEN RAISE EXCEPTION 'webmail_quota_exceeded'; END IF;
   RETURN '{"ok":true}';
  END IF;
  SELECT * INTO STRICT i FROM mail.webmail_items WHERE mailbox=box AND id=(p_data->>'messageId')::uuid AND deleted_at IS NULL;
  IF (p_data->>'raw')::boolean THEN
   IF i.kind<>'received' OR i.raw_key IS NULL THEN RAISE EXCEPTION 'webmail_original_missing'; END IF;
   RETURN jsonb_build_object('ok',true,'key',i.raw_key,'name',i.id||'.eml','type','message/rfc822',
    'size',i.incoming_bytes-coalesce((SELECT sum((value->>'size')::bigint) FROM jsonb_array_elements(i.content->'attachments')),0));
  END IF;
  file_id:=(p_data->>'attachmentId')::uuid;
  SELECT value INTO STRICT attachment FROM jsonb_array_elements(i.content->'attachments') WHERE value->>'id'=file_id::text;
  RETURN attachment||jsonb_build_object('ok',true,'key',
   CASE WHEN i.kind='received' THEN left(i.raw_key,-length('original.eml'))||'attachments/' ELSE 'mail/'||box||'/uploads/' END||file_id);
 ELSIF p_action='update' THEN
  ids:=ARRAY(SELECT DISTINCT value::uuid FROM jsonb_array_elements_text(p_data->'ids'));
  IF cardinality(ids) NOT BETWEEN 1 AND 500 OR (new_folder IS NOT NULL AND
    NOT new_folder=ANY(b.folders||ARRAY['inbox','archive','trash','spam','sent','drafts']))
   THEN RAISE EXCEPTION 'webmail_invalid_update'; END IF;
  PERFORM 1 FROM mail.webmail_items WHERE mailbox=box AND id=ANY(ids) AND deleted_at IS NULL ORDER BY id FOR UPDATE;
  GET DIAGNOSTICS expected=ROW_COUNT;
  IF expected<>cardinality(ids) THEN RAISE EXCEPTION 'webmail_missing_item'; END IF;
  IF p_data->>'read' IS NOT NULL THEN
   UPDATE mail.webmail_items SET seen=(p_data->>'read')::boolean
    WHERE mailbox=box AND id=ANY(ids) AND seen IS DISTINCT FROM (p_data->>'read')::boolean;
   INSERT INTO mail.webmail_flags AS flags(mailbox,item,actor,read_by_actor,starred)
    SELECT box,id,who,(p_data->>'read')::boolean,coalesce((content->>'initialStarred')::boolean,false)
    FROM mail.webmail_items WHERE mailbox=box AND id=ANY(ids) AND kind='received'
    ON CONFLICT(mailbox,item,actor) DO UPDATE SET read_by_actor=excluded.read_by_actor
    WHERE flags.read_by_actor IS DISTINCT FROM excluded.read_by_actor;
  END IF;
  IF p_data->>'starred' IS NOT NULL THEN
   INSERT INTO mail.webmail_flags(mailbox,item,actor,starred)
    SELECT box,id,who,(p_data->>'starred')::boolean
    FROM mail.webmail_items WHERE mailbox=box AND id=ANY(ids)
    ON CONFLICT(mailbox,item,actor) DO UPDATE SET starred=excluded.starred;
  END IF;
  IF p_data ?| ARRAY['folder','labels'] THEN
   IF new_folder IS NOT NULL AND EXISTS (SELECT 1 FROM mail.webmail_items x WHERE x.mailbox=box AND x.id=ANY(ids)
     AND ((x.kind='draft' AND (x.author<>who OR (new_folder NOT IN ('drafts','trash') AND NOT (x.folder='trash' AND new_folder='inbox'))))
       OR (x.kind<>'draft' AND new_folder='drafts') OR (x.kind<>'outgoing' AND new_folder='sent')
       OR (x.kind='outgoing' AND public.webmail_item_internal(x,who)->>'folder'='outbox')))
   THEN RAISE EXCEPTION 'webmail_invalid_move'; END IF;
   IF new_folder='inbox' OR (new_folder='spam' AND EXISTS(
    SELECT 1 FROM mail.webmail_settings s WHERE s.organization=b.organization AND s.spam_enabled
   )) THEN
    INSERT INTO mail.webmail_spam_feedback(organization,fingerprint,spam,expires_at)
    SELECT DISTINCT b.organization,x.spam_fingerprint,new_folder='spam',now()+interval '30 days'
    FROM mail.webmail_items x WHERE x.mailbox=box AND x.id=ANY(ids) AND x.kind='received'
     AND x.spam_fingerprint IS NOT NULL AND ((new_folder='spam' AND x.folder<>'spam')
      OR (new_folder='inbox' AND x.folder='spam'))
    ORDER BY x.spam_fingerprint
    ON CONFLICT(organization,fingerprint) DO UPDATE SET spam=excluded.spam,expires_at=excluded.expires_at;
   END IF;
   UPDATE mail.webmail_items SET folder=CASE WHEN kind='draft' AND new_folder='inbox' THEN 'drafts' ELSE coalesce(new_folder,folder) END,
    trashed_at=CASE WHEN new_folder IS NULL THEN trashed_at WHEN new_folder='trash' THEN coalesce(trashed_at,clock_timestamp()) END,
    spammed_at=CASE WHEN new_folder IS NULL OR (new_folder='spam' AND folder='spam') THEN spammed_at
     WHEN new_folder='spam' THEN clock_timestamp() END,
    revision=revision+CASE WHEN kind='draft' AND new_folder IS NOT NULL THEN 1 ELSE 0 END,
    workspace_folder_changed=workspace_folder_changed OR (new_folder IS NOT NULL AND
     coalesce(content->'archivedSource'='true',false)),
    labels=CASE WHEN p_data ? 'labels' THEN ARRAY(SELECT jsonb_array_elements_text(p_data->'labels')) ELSE labels END
    WHERE mailbox=box AND id=ANY(ids);
  END IF;
  RETURN '{"ok":true}';
 END IF;
 item_id:=(p_data->>'id')::uuid;
 IF p_action='get' THEN
  SELECT * INTO STRICT i FROM mail.webmail_items WHERE mailbox=box AND id=item_id AND deleted_at IS NULL;
  RETURN public.webmail_item_internal(i,who);
 END IF;
 IF p_action NOT IN ('save','send','cancel','discard_draft') OR item_id IS NULL THEN RAISE EXCEPTION 'webmail_invalid_action'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(box::text||item_id,0));
 SELECT * INTO i FROM mail.webmail_items WHERE mailbox=box AND id=item_id FOR UPDATE;
 IF p_action='discard_draft' THEN
  expected:=(p_data->>'revision')::int;
  IF i.id IS NULL OR i.deleted_at IS NOT NULL THEN RETURN jsonb_build_object('conflict',true,'current',NULL); END IF;
  IF i.author IS DISTINCT FROM who THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
  -- Retry a lost response without extending retention or repeating the move.
  IF i.kind='draft' AND i.folder='trash' AND expected>0 AND i.revision-1=expected
   THEN RETURN '{"ok":true}'; END IF;
  IF i.kind<>'draft' OR i.folder<>'drafts' OR expected IS DISTINCT FROM i.revision OR expected<1 THEN
   RETURN jsonb_build_object('conflict',true,'current',public.webmail_item_internal(i,who));
  END IF;
  UPDATE mail.webmail_items SET folder='trash',trashed_at=clock_timestamp(),revision=revision+1
   WHERE mailbox=box AND id=item_id;
  RETURN '{"ok":true}';
 END IF;
 IF i.deleted_at IS NOT NULL THEN RAISE EXCEPTION 'webmail_missing_item'; END IF;
 expected:=(p_data->>'revision')::int;
 IF p_action='save' THEN
  IF NOT public.can_send_webmail(box,who,p_data->>'from') OR p_data->>'from' IS NULL THEN RAISE EXCEPTION 'webmail_send_denied'; END IF;
  IF expected IS DISTINCT FROM coalesce(i.revision,0) OR i.author<>who OR i.kind<>'draft' OR i.folder='trash' THEN
   RETURN jsonb_build_object('conflict',true,'current',CASE WHEN i.id IS NOT NULL THEN public.webmail_item_internal(i,who) END);
  END IF;
  reply_id:=(p_data->>'replyToId')::uuid;
  IF reply_id IS NOT NULL THEN
   SELECT thread_id INTO STRICT thread FROM mail.webmail_items WHERE mailbox=box AND id=reply_id AND kind<>'draft' AND deleted_at IS NULL;
  END IF;
  PERFORM 1 FROM mail.webmail_boxes WHERE id=box FOR UPDATE;
  SELECT coalesce(jsonb_agg(u.metadata ORDER BY ord),'[]') INTO files
   FROM jsonb_array_elements(p_data->'attachments') WITH ORDINALITY t(file,ord)
   JOIN mail.webmail_uploads u ON u.mailbox=box AND u.id=(file->>'id')::uuid AND u.actor=who;
  IF jsonb_array_length(files)<>coalesce(jsonb_array_length(p_data->'attachments'),0)
   OR jsonb_array_length(files)>50 OR (SELECT sum((value->>'size')::bigint) FROM jsonb_array_elements(files))>7340032
   THEN RAISE EXCEPTION 'webmail_invalid_attachments'; END IF;
  payload:=jsonb_build_object('from',p_data->>'from','to',coalesce(p_data->'to','[]'),'cc',coalesce(p_data->'cc','[]'),
   'bcc',coalesce(p_data->'bcc','[]'),'subject',coalesce(p_data->>'subject',''),'text',coalesce(p_data->>'text',''),
   'html',coalesce(p_data->>'html',''),'attachments',files);
  IF EXISTS(SELECT 1 FROM unnest(ARRAY['to','cc','bcc']) k WHERE jsonb_typeof(payload->k)<>'array')
  THEN RAISE EXCEPTION 'webmail_invalid_message'; END IF;
  IF NOT public.webmail_space_internal(box,octet_length(payload::text)-coalesce(i.body_bytes,0))
  THEN RAISE EXCEPTION 'webmail_quota_exceeded'; END IF;
  UPDATE mail.webmail_boxes SET used_bytes=used_bytes+octet_length(payload::text)-coalesce(i.body_bytes,0) WHERE id=box;
  INSERT INTO mail.webmail_items AS existing_item(mailbox,id,thread_id,author,kind,folder,content,reply_to_id)
   VALUES(box,item_id,coalesce(thread,item_id),who,'draft','drafts',payload,reply_id)
   ON CONFLICT(mailbox,id) DO UPDATE SET content=excluded.content,revision=existing_item.revision+1,
    changed_at=clock_timestamp(),thread_id=excluded.thread_id,reply_to_id=excluded.reply_to_id
    RETURNING * INTO i;
 ELSIF i.author IS DISTINCT FROM who OR i.id IS NULL THEN RAISE EXCEPTION 'webmail_missing_item';
 ELSIF p_action='send' THEN
  IF i.revision IS DISTINCT FROM expected OR i.folder='trash' THEN RAISE EXCEPTION 'webmail_revision_conflict'; END IF;
  IF NOT public.can_send_webmail(box,who,i.content->>'from') THEN RAISE EXCEPTION 'webmail_send_denied'; END IF;
  IF i.kind='draft' THEN
   PERFORM public.webmail_submit_internal(i,coalesce((p_data->>'sendAt')::timestamptz,now()));
   SELECT * INTO STRICT i FROM mail.webmail_items WHERE mailbox=box AND id=item_id;
  END IF;
 ELSE
  IF expected IS NOT NULL AND i.revision<>expected THEN RAISE EXCEPTION 'webmail_revision_conflict'; END IF;
  IF i.kind<>'outgoing' THEN RAISE EXCEPTION 'webmail_not_queued'; END IF;
  SELECT count(*) INTO expected FROM mail.webmail_deliveries WHERE mailbox=box AND item=item_id AND revision=i.revision;
  UPDATE public.email_messages q SET workflow_state='cancelled',last_error='webmail_cancelled'
   FROM mail.webmail_deliveries d WHERE d.mailbox=box AND d.item=item_id AND d.revision=i.revision
   AND q.message_id=d.queue_id AND q.workflow_state IN ('pending','blocked','retry_wait');
  IF NOT FOUND OR expected<>(SELECT count(*) FROM mail.webmail_deliveries d JOIN public.email_messages q ON q.message_id=d.queue_id
   WHERE d.mailbox=box AND d.item=item_id AND d.revision=i.revision AND q.last_error='webmail_cancelled')
  THEN RAISE EXCEPTION 'webmail_already_claimed'; END IF;
  UPDATE mail.webmail_items SET kind='draft',folder='drafts',revision=revision+1,send_at=NULL,changed_at=clock_timestamp()
   WHERE mailbox=box AND id=item_id RETURNING * INTO i;
  INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(b.organization,who,'cancel',box,item_id::text);
 END IF;
 RETURN public.webmail_item_internal(i,who);
END $$;

-- SOURCE: webmail/storage.sql
CREATE OR REPLACE FUNCTION public.webmail_purge_batch(p_limit integer DEFAULT 50)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE n integer:=greatest(1,least(p_limit,200)); remaining integer:=n; box record; i mail.webmail_items; removed int; jobs jsonb;
 spam_cutoff timestamptz:=now()-interval '30 days';
BEGIN
 PERFORM public.require_service_role();
 DELETE FROM mail.webmail_spam_feedback f WHERE (f.organization,f.fingerprint) IN (
  SELECT x.organization,x.fingerprint FROM mail.webmail_spam_feedback x
  WHERE x.expires_at<=now() ORDER BY x.expires_at LIMIT n FOR UPDATE SKIP LOCKED
 );
 -- A save locks the same mailbox before it validates attachment metadata.
 -- Concurrent sends lock the item first, so skip any busy rows here.
 FOR box IN
  SELECT b.id,b.organization,s.trash_retention_days,s.spam_retention_started_at FROM mail.webmail_boxes b
  JOIN mail.webmail_settings s ON s.organization=b.organization
  WHERE EXISTS(SELECT 1 FROM mail.webmail_items x WHERE x.mailbox=b.id AND x.folder='trash'
    AND x.purged_at IS NULL AND (x.deleted_at IS NOT NULL OR x.trashed_at<=now()-make_interval(days=>s.trash_retention_days)))
   OR (s.spam_retention_started_at<=spam_cutoff AND EXISTS(
    SELECT 1 FROM mail.webmail_items x WHERE x.mailbox=b.id AND x.folder='spam' AND x.purged_at IS NULL
     AND (x.spammed_at IS NULL OR x.spammed_at<=spam_cutoff)))
   OR EXISTS(SELECT 1 FROM mail.webmail_uploads u WHERE u.mailbox=b.id AND u.created_at<=now()-interval '24 hours'
    AND NOT EXISTS(SELECT 1 FROM mail.webmail_items x WHERE x.mailbox=u.mailbox AND x.kind<>'received'
     AND x.purged_at IS NULL AND x.content->'attachments' @> jsonb_build_array(jsonb_build_object('id',u.id))))
  ORDER BY b.id LIMIT n FOR UPDATE OF b SKIP LOCKED FOR SHARE OF s SKIP LOCKED
 LOOP
  FOR i IN SELECT x.* FROM mail.webmail_items x WHERE x.mailbox=box.id AND x.purged_at IS NULL
   AND ((x.folder='trash' AND (x.deleted_at IS NOT NULL OR x.trashed_at<=now()-make_interval(days=>box.trash_retention_days)))
    OR (x.folder='spam' AND box.spam_retention_started_at<=spam_cutoff AND (x.spammed_at IS NULL OR x.spammed_at<=spam_cutoff)))
   AND NOT EXISTS(SELECT 1 FROM mail.webmail_deliveries d JOIN public.email_messages q ON q.message_id=d.queue_id
    WHERE d.mailbox=x.mailbox AND d.item=x.id AND q.workflow_state IN ('pending','blocked','preparing','sending','retry_wait','unknown'))
   ORDER BY CASE WHEN x.folder='trash' THEN x.trashed_at ELSE greatest(x.spammed_at,box.spam_retention_started_at) END,x.id LIMIT remaining FOR UPDATE OF x SKIP LOCKED
  LOOP
   IF i.raw_key IS NOT NULL THEN
    PERFORM public.webmail_detach_incoming_internal(i.raw_key,i.content->'attachments');
   END IF;
   -- Keep the deduplication tombstone and delivery history.
   UPDATE mail.webmail_items SET content='{}',labels='{}',from_name=NULL,raw_key=NULL,incoming_bytes=0,internet_id=NULL,spam_fingerprint=NULL,
    deleted_at=coalesce(deleted_at,now()),purged_at=now() WHERE mailbox=i.mailbox AND id=i.id;
   UPDATE mail.webmail_boxes SET used_bytes=used_bytes-i.body_bytes-i.incoming_bytes WHERE id=box.id;
   DELETE FROM mail.webmail_flags WHERE mailbox=i.mailbox AND item=i.id;
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target) VALUES(box.organization,'purge',box.id,i.id::text);
   remaining:=remaining-1;
  END LOOP;
  EXIT WHEN remaining=0;
  WITH expired AS (
   DELETE FROM mail.webmail_uploads u WHERE u.mailbox=box.id AND u.id IN (
    SELECT a.id FROM mail.webmail_uploads a WHERE a.mailbox=box.id AND a.created_at<=now()-interval '24 hours'
     AND NOT EXISTS(SELECT 1 FROM mail.webmail_items x WHERE x.mailbox=box.id AND x.kind<>'received'
      AND x.purged_at IS NULL AND x.content->'attachments' @> jsonb_build_array(jsonb_build_object('id',a.id)))
    ORDER BY a.created_at LIMIT remaining)
   RETURNING u.id,(u.metadata->>'size')::bigint AS bytes
  ), released AS (
   UPDATE mail.webmail_boxes SET used_bytes=used_bytes-coalesce((SELECT sum(bytes) FROM expired),0) WHERE id=box.id
  )
  INSERT INTO mail.webmail_purge_jobs(object_key)
   SELECT 'mail/'||box.id||'/uploads/'||id FROM expired ON CONFLICT(object_key) DO NOTHING;
  GET DIAGNOSTICS removed=ROW_COUNT;
  remaining:=remaining-removed;
  EXIT WHEN remaining=0;
 END LOOP;
 WITH due AS (
  SELECT id FROM mail.webmail_purge_jobs WHERE available_at<=now()
  ORDER BY available_at,id LIMIT n FOR UPDATE SKIP LOCKED
 ), leased AS (
  UPDATE mail.webmail_purge_jobs j SET available_at=now()+interval '10 minutes',attempts=attempts+1
  FROM due WHERE j.id=due.id RETURNING j.id,j.object_key
 ) SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'key',object_key)),'[]') INTO jobs FROM leased;
 RETURN jobs;
END $$;
