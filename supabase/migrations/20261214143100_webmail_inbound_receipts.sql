-- Record durable inbound delivery receipts with the webmail item transaction.

-- SOURCE: webmail/inbound_receipts.sql
-- Receipts survive message deletion, so ambiguous acknowledgements cannot
-- recreate a deleted item or repeat the original notification.
CREATE TABLE IF NOT EXISTS mail.webmail_inbound_receipts (
 delivery_id text PRIMARY KEY CHECK (delivery_id ~ '^[0-9a-f]{64}$'),
 mailbox uuid NOT NULL,
 raw_hash text NOT NULL CHECK (raw_hash ~ '^[0-9a-f]{64}$'),
 result jsonb NOT NULL,
 received_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE mail.webmail_inbound_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_inbound_receipts FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_inbound_receipts(p_ids text[])
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF coalesce(cardinality(p_ids),0)>50
  OR EXISTS(SELECT 1 FROM unnest(p_ids) AS id WHERE id IS NULL OR id !~ '^[0-9a-f]{64}$')
 THEN RAISE EXCEPTION 'webmail_invalid_receipt_ids'; END IF;
 RETURN coalesce((SELECT jsonb_agg(r.result||jsonb_build_object('deliveryId',r.delivery_id,'rawHash',r.raw_hash))
  FROM mail.webmail_inbound_receipts r WHERE r.delivery_id=ANY(p_ids)),'[]'::jsonb);
END $$;
REVOKE ALL ON FUNCTION public.webmail_inbound_receipts(text[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_inbound_receipts(text[]) TO service_role;

-- SOURCE: webmail/transport.sql
CREATE OR REPLACE FUNCTION public.webmail_receive(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid; b mail.webmail_boxes; new_id uuid:=gen_random_uuid(); parent uuid; original uuid; original_key text; stored_size bigint;
 fingerprint text:=p_data->>'digest'; header_ids text[]; rule jsonb; destination text:='inbox';
 tags text[]:='{}'; content_data jsonb; reply mail.webmail_items; sender text; incoming_from text:=lower(p_data->>'from');
 delivery text:=p_data->>'deliveryId'; raw_hash text:=p_data->>'rawHash'; receipt mail.webmail_inbound_receipts;
 delivery_result jsonb; silent_recovery boolean:=coalesce(p_data->'recoverySilent'='true',false);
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
  IF delivery IS NULL THEN
   PERFORM public.webmail_detach_incoming_internal(p_data->>'rawKey',p_data->'attachments');
  END IF;
  RETURN jsonb_build_object('mailboxId',box,'id',NULL,'quotaExceeded',true);
 END IF;
 UPDATE mail.webmail_boxes SET used_bytes=used_bytes+stored_size+octet_length(content_data::text) WHERE id=box;
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,labels,digest,raw_key,internet_id,from_name,content,incoming_bytes,trashed_at)
 VALUES(box,new_id,coalesce(parent,new_id),'received',destination,tags,fingerprint,p_data->>'rawKey',
  nullif(trim(both '<>' FROM p_data->>'messageId'),''),
  nullif(btrim(left(p_data->>'fromName',160)),''),content_data,stored_size,CASE WHEN destination='trash' THEN now() END);
 IF NOT (delivery IS NOT NULL AND silent_recovery) AND destination='inbox' AND p_data->'digestEligible'='true' THEN
  BEGIN
   PERFORM public.webmail_digest_receive_internal(box,new_id);
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target) VALUES(b.organization,'digest_capture_failed',box,new_id::text);
  END;
 END IF;
 -- Do not let a bad or rate-limited automatic response roll back inbound mail.
 IF NOT (delivery IS NOT NULL AND silent_recovery) AND p_data->'autoReplyAllowed'='true' AND destination NOT IN ('trash','spam') AND b.vacation<>''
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
REVOKE ALL ON FUNCTION public.webmail_resolve_recipient(text),public.webmail_register_upload(jsonb),
 public.webmail_receive(jsonb),public.webmail_verify_domain(bigint,text,boolean,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_resolve_recipient(text),public.webmail_register_upload(jsonb),
 public.webmail_receive(jsonb),public.webmail_verify_domain(bigint,text,boolean,boolean) TO service_role;
