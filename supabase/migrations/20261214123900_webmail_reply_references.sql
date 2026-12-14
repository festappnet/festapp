-- Preserve parsed reply ancestry for new inbound messages and Workspace imports.

-- SOURCE: webmail/transport.sql
-- Only transport and archive ingestion supply these headers. Keep them out
-- of client projections, and count them in the same quota as message content.
CREATE OR REPLACE FUNCTION public.webmail_reference_data_internal(p_data jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 WITH candidates AS (
  SELECT value,ord FROM jsonb_array_elements_text(p_data->'references') WITH ORDINALITY AS refs(value,ord)
  UNION ALL
  SELECT p_data->>'inReplyTo',1 WHERE p_data->'singleParent'='true'
    AND coalesce(jsonb_array_length(p_data->'references'),0)=0
 ), bounded AS (
  SELECT substr(value,2,length(value)-2) AS id,ord FROM candidates
  WHERE octet_length(value)<=252 AND value COLLATE "C" ~ '^<[!-;=?A-~]+@[!-;=?A-~]+>$'
  ORDER BY ord DESC LIMIT 100
 )
 SELECT jsonb_strip_nulls(jsonb_build_object('rfcReferences',jsonb_agg(id ORDER BY ord))) FROM bounded;
$$;
REVOKE ALL ON FUNCTION public.webmail_reference_data_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_receive(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid; b mail.webmail_boxes; new_id uuid:=gen_random_uuid(); parent uuid; original uuid; original_key text; stored_size bigint;
 fingerprint text:=p_data->>'digest'; header_ids text[]; rule jsonb; destination text:='inbox';
 tags text[]:='{}'; content_data jsonb; reply mail.webmail_items; sender text; incoming_from text:=lower(p_data->>'from');
BEGIN
 PERFORM public.require_service_role();
 box:=(public.webmail_resolve_recipient(p_data->>'recipient')->>'mailboxId')::uuid;
 IF box IS NULL OR (p_data ? 'mailboxId' AND (p_data->>'mailboxId')::uuid IS DISTINCT FROM box)
  OR coalesce(fingerprint,'') !~ '^[0-9a-f]{64}$' OR p_data->>'rawKey' IS NULL
  OR p_data->>'rawKey' !~ ('^mail/'||box||'/incoming/'||fingerprint||'/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/original[.]eml$')
  OR coalesce((p_data->>'rawSize')::bigint,-1) NOT BETWEEN 0 AND 26214400
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_data->'attachments') f WHERE (f->>'id')::uuid IS NULL
    OR coalesce((f->>'size')::bigint,-1) NOT BETWEEN 0 AND 26214400)
 THEN RAISE EXCEPTION 'webmail_invalid_route'; END IF;
 PERFORM 1 FROM mail.webmail_settings s JOIN mail.webmail_boxes x ON x.organization=s.organization WHERE x.id=box FOR SHARE OF s;
 SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box FOR UPDATE;
 IF (public.webmail_resolve_recipient(p_data->>'recipient')->>'mailboxId')::uuid IS DISTINCT FROM box
 THEN RAISE EXCEPTION 'webmail_invalid_route'; END IF;
 SELECT id,raw_key INTO original,original_key FROM mail.webmail_items WHERE mailbox=box AND digest=fingerprint;
 IF FOUND THEN
  IF original_key IS DISTINCT FROM p_data->>'rawKey' THEN
   PERFORM public.webmail_detach_incoming_internal(p_data->>'rawKey',p_data->'attachments');
  END IF;
  RETURN jsonb_build_object('mailboxId',box,'id',original,'duplicate',true);
 END IF;
 header_ids:=ARRAY[trim(both '<>' FROM p_data->>'inReplyTo')]||
  ARRAY(SELECT trim(both '<>' FROM value) FROM jsonb_array_elements_text(p_data->'references'));
 SELECT i.thread_id INTO parent FROM mail.webmail_items i WHERE i.mailbox=box AND i.internet_id=ANY(header_ids)
 ORDER BY array_position(header_ids,i.internet_id),changed_at DESC LIMIT 1;
 IF parent IS NULL THEN
  SELECT i.thread_id INTO parent FROM mail.webmail_items i JOIN mail.webmail_deliveries d
   ON (d.mailbox,d.item,d.revision)=(i.mailbox,i.id,i.revision)
   JOIN public.email_messages q ON q.message_id=d.queue_id
   WHERE i.mailbox=box AND q.provider_message_id IN
    (SELECT split_part(h,'@',1) FROM unnest(header_ids) h WHERE h LIKE '%amazonses.com')
   ORDER BY i.changed_at DESC LIMIT 1;
 END IF;
 FOR rule IN SELECT value FROM jsonb_array_elements(b.rules) LOOP
  IF rule->>'field' IN ('from','subject') AND length(rule->>'contains')>0 AND
   strpos(lower(p_data->>(rule->>'field')),lower(rule->>'contains'))>0 THEN
   IF rule->>'folder'=ANY(b.folders||ARRAY['inbox','archive','trash','spam']) THEN destination:=rule->>'folder'; END IF;
   IF rule->>'label'=ANY(b.labels) THEN tags:=array_append(tags,rule->>'label'); END IF;
  END IF;
 END LOOP;
 content_data:=public.webmail_reference_data_internal(p_data)||jsonb_build_object('from',coalesce(p_data->>'from',''),'to',coalesce(p_data->'to','[]'),
  'replyTo',coalesce(p_data->'replyTo','[]'),'cc',coalesce(p_data->'cc','[]'),'bcc','[]'::jsonb,'subject',coalesce(p_data->>'subject',''),
  'html',coalesce(p_data->>'html',''),'text',coalesce(p_data->>'text',''),'attachments',coalesce((SELECT jsonb_agg(value-'key') FROM jsonb_array_elements(p_data->'attachments')),'[]'));
 stored_size:=(p_data->>'rawSize')::bigint+coalesce((SELECT sum((value->>'size')::bigint) FROM jsonb_array_elements(p_data->'attachments')),0);
 IF NOT public.webmail_space_internal(box,stored_size+octet_length(content_data::text))
  OR EXISTS(SELECT 1 FROM mail.webmail_purge_jobs j WHERE j.object_key=p_data->>'rawKey') THEN
  PERFORM public.webmail_detach_incoming_internal(p_data->>'rawKey',p_data->'attachments');
  RETURN jsonb_build_object('mailboxId',box,'id',NULL,'quotaExceeded',true);
 END IF;
 UPDATE mail.webmail_boxes SET used_bytes=used_bytes+stored_size+octet_length(content_data::text) WHERE id=box;
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,labels,digest,raw_key,internet_id,content,incoming_bytes,trashed_at)
 VALUES(box,new_id,coalesce(parent,new_id),'received',destination,tags,fingerprint,p_data->>'rawKey',
  nullif(trim(both '<>' FROM p_data->>'messageId'),''),content_data,stored_size,CASE WHEN destination='trash' THEN now() END);
 -- Do not let a bad or rate-limited automatic response roll back inbound mail.
 IF p_data->'autoReplyAllowed'='true' AND destination NOT IN ('trash','spam') AND b.vacation<>''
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
 IF destination NOT IN ('trash','spam') THEN
  BEGIN
   PERFORM public.webmail_enqueue_incoming_push_internal(box,new_id);
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target)
    VALUES(b.organization,'incoming_push_failed',box,new_id::text);
  END;
 END IF;
 RETURN jsonb_build_object('mailboxId',box,'id',new_id,'duplicate',false);
END $$;

-- SOURCE: webmail/workspace.sql
CREATE OR REPLACE FUNCTION public.webmail_import_workspace(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 org bigint:=(p_data->>'organization')::bigint; box uuid:=(p_data->>'mailboxId')::uuid;
 source_id text:=p_data->>'sourceKey'; source_conversation text:=nullif(p_data->>'sourceThread','');
 fingerprint text:=p_data->>'digest'; raw text:=p_data->>'rawKey'; raw_size_bytes bigint:=(p_data->>'rawSize')::bigint;
 archived_at timestamptz:=(p_data->>'date')::timestamptz; destination text:=p_data->>'folder';
 entry uuid:=gen_random_uuid(); parent uuid; existing mail.webmail_workspace_imports;
 files jsonb:=coalesce(p_data->'attachments','[]'); labels_in text[]; body jsonb; storage_bytes bigint;
BEGIN
 PERFORM public.require_service_role();
 -- Lock in the same order used by configuration, mailbox writes and garbage collection.
 PERFORM 1 FROM mail.webmail_settings WHERE organization=org FOR SHARE;
 PERFORM 1 FROM mail.webmail_boxes WHERE id=box AND organization=org FOR UPDATE;
 IF NOT FOUND OR box IS DISTINCT FROM (public.webmail_workspace_target(org,p_data->>'recipient')->>'mailboxId')::uuid
 THEN RAISE EXCEPTION 'webmail_invalid_target'; END IF;
 IF coalesce(length(source_id),0) NOT BETWEEN 1 AND 512 OR length(source_conversation)>512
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
 SELECT i.thread_id INTO parent FROM mail.webmail_workspace_imports r JOIN mail.webmail_items i
  ON (i.mailbox,i.id)=(r.mailbox,r.item) WHERE r.mailbox=box AND r.source_thread=source_conversation LIMIT 1;
 IF parent IS NULL AND source_conversation IS NULL THEN
  SELECT thread_id INTO parent FROM mail.webmail_items WHERE mailbox=box AND internet_id=ANY(
    ARRAY[trim(both '<>' FROM p_data->>'inReplyTo')]||ARRAY(SELECT trim(both '<>' FROM value) FROM jsonb_array_elements_text(p_data->'references')))
   ORDER BY changed_at DESC LIMIT 1;
 END IF;
 -- Use received storage semantics even for historical Sent/Drafts. An archive
 -- item can never satisfy webmail_submit_internal's live draft condition.
 -- Gmail Trash is historical placement. Only a later local move starts
 -- retention; explicitly emptying Trash still sets deleted_at.
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,changed_at,folder,labels,raw_key,internet_id,content,incoming_bytes)
 VALUES(box,entry,coalesce(parent,entry),'received',archived_at,destination,labels_in,raw,
  nullif(trim(both '<>' FROM p_data->>'messageId'),''),body,storage_bytes);
 INSERT INTO mail.webmail_workspace_imports(mailbox,source_key,source_thread,item,source_digest,raw_sha256,raw_size)
 VALUES(box,source_id,source_conversation,entry,fingerprint,p_data->>'rawSha256',raw_size_bytes);
 UPDATE mail.webmail_boxes SET used_bytes=used_bytes+storage_bytes+octet_length(body::text) WHERE id=box;
 RETURN jsonb_build_object('id',entry,'mailboxId',box,'duplicate',false);
END $$;

-- SOURCE: webmail/projections.sql
CREATE OR REPLACE FUNCTION public.webmail_item_internal(i mail.webmail_items,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH deliveries AS (
  SELECT d.recipient, CASE WHEN q.complained_at IS NOT NULL THEN 'complained'
   WHEN q.bounced_at IS NOT NULL THEN 'bounced' WHEN q.delivered_at IS NOT NULL THEN 'delivered'
   ELSE coalesce(q.workflow_state,'unknown') END AS state
  FROM mail.webmail_deliveries d LEFT JOIN public.email_messages q ON q.message_id=d.queue_id
  WHERE d.mailbox=i.mailbox AND d.item=i.id AND d.revision=i.revision
 ), summary AS (
  SELECT CASE WHEN bool_or(state='blocked') THEN 'paused'
   WHEN bool_or(state='unknown') THEN 'unknown'
   WHEN bool_or(state='retry_wait') THEN 'retry'
   WHEN bool_and(state='pending') AND i.send_at>now() THEN 'scheduled'
   WHEN bool_or(state IN ('pending','preparing','sending')) THEN 'queued'
   WHEN bool_and(state='suppressed') THEN 'suppressed'
   WHEN bool_and(state='bounced') THEN 'bounced'
   WHEN bool_and(state='delivered') THEN 'delivered'
   WHEN bool_and(state IN ('accepted','delivered')) THEN 'sent'
   WHEN bool_or(state IN ('accepted','delivered')) THEN 'partial' ELSE 'failed' END AS status,
   coalesce(jsonb_object_agg(recipient,state),'{}') AS recipients FROM deliveries
 )
 SELECT (i.content-'rfcReferences')||jsonb_build_object('id',i.id,'mailboxId',i.mailbox,'threadId',i.thread_id,
  'author',CASE WHEN i.author IS NOT NULL THEN coalesce((
    SELECT nullif(btrim(concat_ws(' ',u.name,u.surname)),'') FROM public.user_info u
    JOIN mail.webmail_boxes b ON b.organization=u.organization WHERE b.id=i.mailbox AND u.id=i.author),i.author::text) END,
  'folder',CASE WHEN i.folder='outbox' AND s.status IN ('sent','delivered','partial','bounced') THEN 'sent' ELSE i.folder END,
  'labels',i.labels,'read',coalesce(f.seen,(i.content->>'initialRead')::boolean,i.kind<>'received'),'starred',coalesce(f.starred,(i.content->>'initialStarred')::boolean,false),
  'date',i.changed_at,'revision',i.revision,'replyToId',i.reply_to_id,'sendAt',i.send_at,
  'status',CASE WHEN i.kind='outgoing' THEN s.status WHEN i.content->'archivedSource'='true' THEN 'imported' ELSE i.kind END,'delivery',s.recipients)
 FROM summary s LEFT JOIN mail.webmail_flags f ON f.mailbox=i.mailbox AND f.item=i.id AND f.actor=p_actor;
$$;

-- SOURCE: webmail/delivery.sql
CREATE OR REPLACE FUNCTION public.get_webmail_render_context(p_message uuid,p_token uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE q public.email_messages;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO q FROM public.email_messages WHERE message_id=p_message AND lease_token=p_token
  AND workflow_state IN ('preparing','sending') AND lease_until>now();
 IF NOT FOUND OR NOT public.webmail_intent_valid_internal(q) THEN RETURN NULL; END IF;
 RETURN (SELECT (i.content-'bcc')||jsonb_build_object('mailboxId',i.mailbox,'inReplyTo',r.internet_id,
   'references',coalesce(r.content->'rfcReferences','[]'::jsonb))
   FROM mail.webmail_deliveries d JOIN mail.webmail_items i ON i.id=d.item AND i.mailbox=d.mailbox
   LEFT JOIN mail.webmail_items r ON r.mailbox=i.mailbox AND r.id=i.reply_to_id WHERE d.queue_id=q.message_id);
END $$;
REVOKE ALL ON FUNCTION public.get_webmail_render_context(uuid,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_webmail_render_context(uuid,uuid) TO service_role;
