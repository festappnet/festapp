-- Resolve mailbox threads consistently and expose paged reader summaries.

-- SOURCE: webmail/workspace_thread_schema.sql
-- Keep historical receipts and namespace new provider thread identities by the import manifest account.
ALTER TABLE mail.webmail_workspace_imports ADD COLUMN IF NOT EXISTS source_account text CHECK(source_account ~ '^[0-9a-f]{64}$');
CREATE INDEX IF NOT EXISTS webmail_workspace_account_thread ON mail.webmail_workspace_imports(mailbox,source_account,source_thread)
 WHERE source_account IS NOT NULL AND source_thread IS NOT NULL;

-- SOURCE: webmail/transport.sql
CREATE OR REPLACE FUNCTION public.webmail_header_parent_internal(p_box uuid,p_data jsonb)
RETURNS TABLE(item uuid,thread uuid) LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH headers AS (
  SELECT p_data->>'inReplyTo' AS value,0::bigint AS priority
  UNION ALL
  SELECT value,-ord FROM jsonb_array_elements_text(
    CASE WHEN jsonb_typeof(p_data->'references')='array' THEN p_data->'references' ELSE '[]' END
   ) WITH ORDINALITY AS refs(value,ord)
 ), valid AS (
  SELECT substr(value,2,length(value)-2) AS id,priority FROM headers
  WHERE octet_length(value)<=252 AND value COLLATE "C" ~ '^<[!-;=?A-~]+@[!-;=?A-~]+>$'
  ORDER BY (priority=0) DESC,priority LIMIT 101
 ), candidates AS (
  SELECT h.priority,i.id FROM valid h JOIN mail.webmail_items i
   ON i.mailbox=p_box AND i.internet_id=h.id AND i.kind<>'draft' AND i.deleted_at IS NULL
  UNION
  SELECT h.priority,i.id FROM valid h JOIN public.email_messages q ON q.provider_message_id=split_part(h.id,'@',1)
  JOIN mail.webmail_deliveries d ON d.queue_id=q.message_id AND d.mailbox=p_box
  JOIN mail.webmail_items i ON (i.mailbox,i.id,i.revision)=(d.mailbox,d.item,d.revision)
  WHERE lower(split_part(h.id,'@',2)) COLLATE "C" ~ '^([a-z0-9-]+[.])*amazonses[.]com$'
   AND i.kind='outgoing' AND i.deleted_at IS NULL
 ), nearest AS (
  SELECT id,count(*) OVER (PARTITION BY priority) AS matches FROM candidates
  ORDER BY (priority=0) DESC,priority LIMIT 1
 )
 SELECT i.id,i.thread_id FROM nearest n JOIN mail.webmail_items i ON (i.mailbox,i.id)=(p_box,n.id)
 WHERE n.matches=1 AND
  lower(regexp_replace(btrim(coalesce(i.content->>'subject','')),'^((re|aw|sv)[[:space:]]*:[[:space:]]*)+','','i'))=
  lower(regexp_replace(btrim(coalesce(p_data->>'subject','')),'^((re|aw|sv)[[:space:]]*:[[:space:]]*)+','','i'));
$$;
CREATE OR REPLACE FUNCTION public.webmail_receive(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid; b mail.webmail_boxes; new_id uuid:=gen_random_uuid(); parent uuid; original uuid; original_key text; stored_size bigint;
 fingerprint text:=p_data->>'digest'; parent_item uuid; rule jsonb; destination text:='inbox';
 tags text[]:='{}'; content_data jsonb; reply mail.webmail_items; sender text; incoming_from text:=lower(p_data->>'from');
 delivery text:=p_data->>'deliveryId'; raw_hash text:=p_data->>'rawHash'; receipt mail.webmail_inbound_receipts;
 delivery_result jsonb; silent_recovery boolean:=coalesce(p_data->'recoverySilent'='true',false);
 spam_allowlisted boolean:=coalesce(p_data->'spamAllowlisted'='true'::jsonb,false);
 spam_verdict text; shared_spam boolean;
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
 SELECT item,thread INTO parent_item,parent FROM public.webmail_header_parent_internal(box,p_data);
 IF silent_recovery OR spam_allowlisted OR coalesce(spam_fingerprint,'') !~ '^[0-9a-f]{64}$' THEN
  spam_fingerprint:=NULL;
 ELSE
  SELECT f.spam INTO shared_spam
  FROM mail.webmail_spam_feedback f JOIN mail.webmail_settings s USING(organization)
  WHERE f.organization=b.organization AND f.fingerprint=spam_fingerprint
   AND f.expires_at>now() AND s.spam_enabled;
 END IF;
 -- A mailbox's explicit folder rules win over automatic filing.
 IF p_data ? 'classification' THEN
  BEGIN
   IF public.webmail_settle_classification_internal(b.organization,box,fingerprint,p_data->'classification')
    AND NOT spam_allowlisted AND NOT silent_recovery AND shared_spam IS DISTINCT FROM false THEN
     spam_verdict:=CASE WHEN p_data#>>'{classification,outcome}'='spam' THEN 'spam' ELSE 'suspicious' END;
     IF spam_verdict='spam' THEN destination:='spam'; END IF;
   END IF;
  EXCEPTION WHEN OTHERS THEN
   destination:='inbox';
   spam_verdict:=NULL;
  END;
 END IF;
 IF p_data->'reuseSpam'='true' AND shared_spam THEN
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
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,reply_to_id,kind,folder,labels,digest,raw_key,internet_id,from_name,content,incoming_bytes,trashed_at,spammed_at,spam_fingerprint)
 VALUES(box,new_id,coalesce(parent,new_id),parent_item,'received',destination,tags,fingerprint,p_data->>'rawKey',
  nullif(trim(both '<>' FROM p_data->>'messageId'),''),
  nullif(btrim(left(p_data->>'fromName',160)),''),content_data,stored_size,
  CASE WHEN destination='trash' THEN now() END,CASE WHEN destination='spam' THEN now() END,spam_fingerprint);
 -- Learn only from clear, successfully delivered spam with a fresh AI verdict.
 -- Repeated deliveries and races with manual feedback cannot refresh an active rule.
 IF destination='spam' AND spam_verdict='spam' AND spam_fingerprint IS NOT NULL
  AND p_data->'reuseSpam' IS DISTINCT FROM 'true'::jsonb THEN
  INSERT INTO mail.webmail_spam_feedback AS feedback(organization,fingerprint,spam,expires_at)
  VALUES(b.organization,spam_fingerprint,true,now()+interval '30 days')
  ON CONFLICT ON CONSTRAINT webmail_spam_feedback_pkey DO UPDATE SET spam=true,expires_at=excluded.expires_at
  WHERE feedback.expires_at<=now();
 END IF;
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
REVOKE ALL ON FUNCTION public.webmail_header_parent_internal(uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: webmail/workspace.sql
CREATE OR REPLACE FUNCTION public.webmail_import_workspace(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 org bigint:=(p_data->>'organization')::bigint; box uuid:=(p_data->>'mailboxId')::uuid;
 source_id text:=p_data->>'sourceKey'; source_conversation text:=nullif(p_data->>'sourceThread','');
 source_account_key text:=nullif(p_data->>'sourceAccount','');
 fingerprint text:=p_data->>'digest'; raw text:=p_data->>'rawKey'; raw_size_bytes bigint:=(p_data->>'rawSize')::bigint;
 archived_at timestamptz:=(p_data->>'date')::timestamptz; destination text:=p_data->>'folder';
 entry uuid:=gen_random_uuid(); parent uuid; parent_item uuid; header_thread uuid; existing mail.webmail_workspace_imports;
 files jsonb:=coalesce(p_data->'attachments','[]'); labels_in text[]; body jsonb; storage_bytes bigint;
BEGIN
 PERFORM public.require_service_role();
 -- Lock in the same order used by configuration, mailbox writes and garbage collection.
 PERFORM 1 FROM mail.webmail_settings WHERE organization=org FOR SHARE;
 PERFORM 1 FROM mail.webmail_boxes WHERE id=box AND organization=org FOR UPDATE;
 IF NOT FOUND OR box IS DISTINCT FROM (public.webmail_workspace_target(org,p_data->>'recipient')->>'mailboxId')::uuid
 THEN RAISE EXCEPTION 'webmail_invalid_target'; END IF;
 IF coalesce(length(source_id),0) NOT BETWEEN 1 AND 512 OR length(source_conversation)>512
  OR (source_account_key IS NOT NULL AND source_account_key !~ '^[0-9a-f]{64}$')
  OR coalesce(fingerprint,'') !~ '^[0-9a-f]{64}$' OR p_data->>'rawSha256' !~ '^[0-9a-f]{64}$'
  OR coalesce(raw_size_bytes,-1) NOT BETWEEN 0 AND 268435456
  OR coalesce(raw,'') !~ ('^mail/'||box||'/incoming/'||fingerprint||'/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/original[.]eml$')
  OR archived_at IS NULL OR NOT isfinite(archived_at) OR coalesce(destination,'') NOT IN ('inbox','sent','archive','spam','trash','drafts')
  OR jsonb_typeof(files)<>'array' OR EXISTS(SELECT 1 FROM jsonb_array_elements(files) f
   WHERE (f->>'id')::uuid IS NULL OR coalesce((f->>'size')::bigint,-1) NOT BETWEEN 0 AND 268435456)
 THEN RAISE EXCEPTION 'webmail_invalid_source'; END IF;
 SELECT * INTO existing FROM mail.webmail_workspace_imports WHERE mailbox=box AND source_key=source_id;
 IF FOUND THEN
  IF existing.source_digest<>fingerprint OR existing.raw_size<>raw_size_bytes
    OR existing.raw_sha256 IS DISTINCT FROM p_data->>'rawSha256'
   THEN RAISE EXCEPTION 'webmail_source_conflict'; END IF;
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_items WHERE raw_key=raw) THEN
   PERFORM public.webmail_detach_incoming_internal(raw,files);
  END IF;
  RETURN jsonb_build_object('id',existing.item,'mailboxId',box,'duplicate',true);
 END IF;
 IF EXISTS(SELECT 1 FROM mail.webmail_items WHERE raw_key=raw) THEN RAISE EXCEPTION 'webmail_object_in_use'; END IF;
 SELECT coalesce(jsonb_agg(value-'key'),'[]') INTO files FROM jsonb_array_elements(files);
 labels_in:=ARRAY(SELECT jsonb_array_elements_text(p_data->'gmailLabels'));
 body:=public.webmail_reference_data_internal(p_data)||jsonb_build_object('from',coalesce(p_data->>'from',''),'to',coalesce(p_data->'to','[]'),
  'replyTo',coalesce(p_data->'replyTo','[]'),'cc',coalesce(p_data->'cc','[]'),'bcc',coalesce(p_data->'bcc','[]'),
  'subject',coalesce(p_data->>'subject',''),'html',coalesce(p_data->>'html',''),'text',coalesce(p_data->>'text',''),
  'attachments',files,'archivedSource',true,'sourceKey',source_id,'sourceThread',source_conversation,
  'gmailLabels',labels_in,'initialRead',coalesce((p_data->>'read')::boolean,true),
  'initialStarred',coalesce((p_data->>'starred')::boolean,false));
 storage_bytes:=raw_size_bytes+coalesce((SELECT sum((value->>'size')::bigint) FROM jsonb_array_elements(files)),0);
 IF NOT public.webmail_space_internal(box,storage_bytes+octet_length(body::text))
  OR EXISTS(SELECT 1 FROM mail.webmail_purge_jobs j WHERE j.object_key=raw) THEN
  PERFORM public.webmail_detach_incoming_internal(raw,files);
  RETURN jsonb_build_object('mailboxId',box,'id',NULL,'quotaExceeded',true);
 END IF;
 SELECT item,thread INTO parent_item,header_thread FROM public.webmail_header_parent_internal(box,p_data);
 IF source_conversation IS NOT NULL AND source_account_key IS NOT NULL THEN
  SELECT (array_agg(DISTINCT i.thread_id))[1] INTO parent
  FROM mail.webmail_workspace_imports r JOIN mail.webmail_items i ON (i.mailbox,i.id)=(r.mailbox,r.item)
  WHERE r.mailbox=box AND r.source_thread=source_conversation AND r.source_account=source_account_key
  HAVING count(DISTINCT i.thread_id)=1;
  IF parent IS DISTINCT FROM header_thread THEN parent_item:=NULL; END IF;
 ELSE
  parent:=header_thread;
 END IF;
 -- Use received storage semantics even for historical Sent/Drafts. An archive
 -- item can never satisfy webmail_submit_internal's live draft condition.
 -- Gmail Trash is historical placement. Only a later local move starts
 -- retention; explicitly emptying Trash still sets deleted_at.
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,reply_to_id,kind,changed_at,folder,labels,raw_key,internet_id,from_name,content,incoming_bytes,spammed_at)
 VALUES(box,entry,coalesce(parent,entry),parent_item,'received',archived_at,destination,labels_in,raw,
  nullif(trim(both '<>' FROM p_data->>'messageId'),''),
  nullif(btrim(left(p_data->>'fromName',160)),''),body,storage_bytes,CASE WHEN destination='spam' THEN now() END);
 INSERT INTO mail.webmail_workspace_imports(mailbox,source_key,source_thread,source_account,item,source_digest,raw_sha256,raw_size)
 VALUES(box,source_id,source_conversation,source_account_key,entry,fingerprint,p_data->>'rawSha256',raw_size_bytes);
 UPDATE mail.webmail_boxes SET used_bytes=used_bytes+storage_bytes+octet_length(body::text) WHERE id=box;
 RETURN jsonb_build_object('id',entry,'mailboxId',box,'duplicate',false);
END $$;

-- SOURCE: webmail/projections.sql
CREATE OR REPLACE FUNCTION public.webmail_thread_page_internal(
 p_box uuid,p_thread uuid,p_actor uuid,p_data jsonb)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH members AS NOT MATERIALIZED (
  SELECT x AS item,x.id,x.changed_at,x.seen,x.kind,x.content FROM mail.webmail_items x
  WHERE x.mailbox=p_box AND x.thread_id=p_thread AND x.deleted_at IS NULL
   AND (x.kind<>'draft' OR (x.folder='trash' AND x.id=(p_data->>'anchorId')::uuid))
 ), target AS (
  SELECT x.id,x.changed_at FROM members x
  WHERE p_data ? 'anchorId' AND x.id=(p_data->>'anchorId')::uuid
  UNION ALL
  (SELECT x.id,x.changed_at FROM members x
   WHERE NOT (p_data ? 'anchorId' OR p_data ? 'cursor' OR p_data->'latest' IS NOT DISTINCT FROM 'true'::jsonb)
   ORDER BY coalesce(x.seen,(x.content->>'initialRead')::boolean,x.kind<>'received'),x.changed_at DESC,x.id DESC LIMIT 1)
 ), page AS MATERIALIZED (
  (SELECT x.* FROM members x
   WHERE p_data->>'direction' IS DISTINCT FROM 'newer'
    AND CASE WHEN p_data ? 'cursor' THEN
     (x.changed_at,x.id)<((p_data#>>'{cursor,date}')::timestamptz,(p_data#>>'{cursor,id}')::uuid)
    WHEN EXISTS(SELECT 1 FROM target) THEN (x.changed_at,x.id)<=(SELECT changed_at,id FROM target)
    ELSE true END
   ORDER BY x.changed_at DESC,x.id DESC LIMIT 25)
  UNION ALL
  (SELECT x.* FROM members x
   WHERE p_data->>'direction'='newer'
    AND (x.changed_at,x.id)>((p_data#>>'{cursor,date}')::timestamptz,(p_data#>>'{cursor,id}')::uuid)
   ORDER BY x.changed_at,x.id LIMIT 25)
 ), first_item AS (
  SELECT p.changed_at,p.id FROM page p ORDER BY p.changed_at,p.id LIMIT 1
 ), last_item AS (
  SELECT p.changed_at,p.id FROM page p ORDER BY p.changed_at DESC,p.id DESC LIMIT 1
 )
 SELECT jsonb_build_object(
   'rows',coalesce((SELECT jsonb_agg(
    (public.webmail_item_internal(p.item,p_actor)-ARRAY['text','html','attachments','delivery'])||
     jsonb_build_object('preview',left(btrim(regexp_replace(
      coalesce(nullif(p.content->>'text',''),regexp_replace(left(p.content->>'html',2000),'<[^>]*>',' ','g'),''),
      '[[:space:]]+',' ','g')),240))
    ORDER BY p.changed_at,p.id) FROM page p),'[]'),
   'total',(SELECT count(*) FROM members),
   'targetId',(SELECT id FROM target),
   'older',(SELECT jsonb_build_object('date',f.changed_at,'id',f.id) FROM first_item f WHERE EXISTS(
     SELECT 1 FROM members x WHERE (x.changed_at,x.id)<(f.changed_at,f.id))),
   'newer',(SELECT jsonb_build_object('date',l.changed_at,'id',l.id) FROM last_item l WHERE EXISTS(
     SELECT 1 FROM members x WHERE (x.changed_at,x.id)>(l.changed_at,l.id))),
   'latestId',(SELECT x.id FROM members x ORDER BY x.changed_at DESC,x.id DESC LIMIT 1));
$$;
REVOKE ALL ON FUNCTION public.webmail_thread_page_internal(uuid,uuid,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;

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
 IF p_action IN ('admin','configure','domain','mailbox','alias_add','alias_remove','member','organization_users','mail_admin_directory','user_mailboxes') THEN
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
  IF p_action='settings' THEN
   PERFORM 1 FROM mail.webmail_members WHERE mailbox=box AND actor=who FOR UPDATE;
  ELSE
   PERFORM 1 FROM mail.webmail_members WHERE mailbox=box AND actor=who FOR SHARE;
  END IF;
  IF NOT public.can_read_webmail(box,who) THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
 END IF;
 SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box;
 IF p_action IN ('list','list_snapshot','unread_counts','thread') THEN
  SELECT s.history_cutoff INTO history_boundary FROM mail.webmail_settings s WHERE s.organization=b.organization;
  IF p_action='unread_counts' THEN
   RETURN jsonb_build_object('inboxUnread',public.webmail_unread_counts_internal(b.organization,who,history_boundary));
  END IF;
  IF p_action='thread' AND p_data->'page'='true' THEN
   SELECT public.webmail_thread_page_internal(box,(p_data->>'threadId')::uuid,who,p_data)
    INTO result WHERE public.can_read_webmail(box,who);
   IF NOT FOUND THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
   RETURN result;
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
    CASE WHEN group_inbox THEN jsonb_build_object('conversationRead',p.conversation_read,'threadSize',(
      SELECT count(*) FROM mail.webmail_items member
      WHERE member.mailbox=box AND member.thread_id=x.thread_id AND member.deleted_at IS NULL AND member.kind<>'draft'
     ),'conversationSuspicious',EXISTS(
      SELECT 1 FROM mail.webmail_items warned
      WHERE warned.mailbox=box AND warned.thread_id=x.thread_id AND warned.deleted_at IS NULL
       AND warned.folder IN ('inbox','archive') AND public.webmail_inbox_item(history_boundary,warned)
       AND warned.content->>'spamVerdict'='suspicious'))
     ELSE '{}'::jsonb END AS item
   FROM (SELECT * FROM message_page UNION ALL SELECT * FROM conversation_page) p JOIN mail.webmail_items x ON x.mailbox=box AND x.id=p.id
  ), participants AS MATERIALIZED (
   SELECT t.thread_id,public.webmail_thread_participants_internal(box,t.thread_id,who) AS summary
   FROM (SELECT DISTINCT thread_id FROM page WHERE p_action<>'thread' AND new_folder='inbox' AND p_data->'conversations' IS DISTINCT FROM 'false') t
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
  IF (p_data ? 'preferredSender' AND (
    jsonb_typeof(p_data->'preferredSender') NOT IN ('string','null')
    OR (p_data->>'preferredSender' IS NOT NULL AND NOT public.can_send_webmail(box,who,p_data->>'preferredSender'))))
   OR (p_data ? 'replySenderMode' AND coalesce(p_data->>'replySenderMode','') NOT IN ('default','delivered'))
  THEN RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_sender_settings'; END IF;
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
  UPDATE mail.webmail_members SET
   preferred_sender=CASE WHEN p_data ? 'preferredSender' THEN p_data->>'preferredSender' ELSE preferred_sender END,
   reply_sender_mode=coalesce(p_data->>'replySenderMode',reply_sender_mode),
   notify=coalesce((p_data->>'notify')::boolean,notify),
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
  RETURN public.webmail_item_internal(i,who) || CASE WHEN p_data->'includeThreadSize'='true' THEN
   jsonb_build_object('threadSize',(SELECT count(*) FROM mail.webmail_items x
    WHERE x.mailbox=box AND x.thread_id=i.thread_id AND x.deleted_at IS NULL AND (x.kind<>'draft' OR x.id=i.id)))
   ELSE '{}'::jsonb END;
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
   AND q.message_id=d.queue_id AND (q.workflow_state IN ('pending','blocked','retry_wait')
    OR (d.sender_revoked AND q.workflow_state='cancelled' AND q.last_error='intent_invalid' AND q.attempt_count=0));
  IF NOT FOUND OR expected<>(SELECT count(*) FROM mail.webmail_deliveries d JOIN public.email_messages q ON q.message_id=d.queue_id
   WHERE d.mailbox=box AND d.item=item_id AND d.revision=i.revision AND q.last_error='webmail_cancelled')
  THEN RAISE EXCEPTION 'webmail_already_claimed'; END IF;
  UPDATE mail.webmail_items SET kind='draft',folder='drafts',revision=revision+1,send_at=NULL,changed_at=clock_timestamp()
   WHERE mailbox=box AND id=item_id RETURNING * INTO i;
  INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(b.organization,who,'cancel',box,item_id::text);
 END IF;
 RETURN public.webmail_item_internal(i,who);
END $$;
