CREATE OR REPLACE FUNCTION public.webmail_verify_domain(p_organization bigint,p_domain text,p_receive boolean,p_send boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 PERFORM 1 FROM mail.webmail_settings WHERE organization=p_organization FOR UPDATE;
 UPDATE mail.webmail_domains SET receive=p_receive,send=p_send WHERE organization=p_organization AND domain=p_domain;
 IF NOT FOUND THEN RAISE EXCEPTION 'webmail_domain_missing'; END IF;
 INSERT INTO mail.webmail_audit(organization,action,target) VALUES(p_organization,'verify_domain',concat_ws(':',p_domain,p_receive,p_send));
END $$;

CREATE OR REPLACE FUNCTION public.webmail_resolve_recipient(p_recipient text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN (SELECT jsonb_build_object('mailboxId',a.mailbox) FROM mail.webmail_addresses a
  JOIN mail.webmail_domains d ON d.domain=a.domain JOIN mail.webmail_settings s ON s.organization=a.organization
  WHERE a.address=lower(btrim(p_recipient)) AND d.receive AND s.receive);
END $$;

CREATE OR REPLACE FUNCTION public.webmail_register_upload(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid:=(p_data->>'mailboxId')::uuid; uploader uuid:=(p_data->>'userId')::uuid;
 key_id uuid:=(p_data->>'id')::uuid;
BEGIN
 PERFORM public.require_service_role();
 IF NOT public.can_send_webmail(box,uploader,NULL) OR coalesce((p_data->>'size')::bigint,-1) NOT BETWEEN 0 AND 7340032
  OR coalesce(length(p_data->>'name'),0) NOT BETWEEN 1 AND 255 OR p_data->>'name' ~ '[[:cntrl:]]'
  OR coalesce(p_data->>'type','') !~ '^[A-Za-z0-9._+-]+/[A-Za-z0-9._+-]+$'
  OR p_data->>'cid' !~ '^[A-Za-z0-9._@+-]{1,160}$'
 THEN RAISE EXCEPTION 'webmail_invalid_upload'; END IF;
 PERFORM 1 FROM mail.webmail_settings s JOIN mail.webmail_boxes x ON x.organization=s.organization WHERE x.id=box FOR SHARE OF s;
 PERFORM 1 FROM mail.webmail_boxes WHERE id=box FOR UPDATE;
 IF NOT public.can_send_webmail(box,uploader,NULL) THEN RAISE EXCEPTION 'webmail_send_denied'; END IF;
 IF NOT public.webmail_space_internal(box,(p_data->>'size')::bigint) THEN RAISE EXCEPTION 'webmail_quota_exceeded'; END IF;
 UPDATE mail.webmail_boxes SET used_bytes=used_bytes+(p_data->>'size')::bigint WHERE id=box;
 INSERT INTO mail.webmail_uploads(mailbox,id,actor,metadata) VALUES(box,key_id,uploader,
  jsonb_strip_nulls(jsonb_build_object('id',key_id,'name',p_data->>'name','type',p_data->>'type',
  'size',(p_data->>'size')::bigint,'cid',p_data->>'cid')));
 RETURN '{"ok":true}';
END $$;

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

-- Headers establish relationships only within the destination mailbox. Stop at
-- the first known identity, even if it is ambiguous or has a different subject.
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
REVOKE ALL ON FUNCTION public.webmail_header_parent_internal(uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;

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
 -- A truncated legacy fingerprint is only a candidate, even for a tombstone.
 -- Preserve the new copy when a matching complete body cannot be established.
 IF p_data->>'legacyDigest' ~ '^[0-9a-f]{64}$' AND p_data->>'legacyDigest'<>fingerprint
  AND EXISTS(SELECT FROM mail.webmail_items i WHERE i.mailbox=box AND i.digest=p_data->>'legacyDigest') THEN
  INSERT INTO mail.webmail_audit(organization,action,mailbox,target)
   VALUES(b.organization,'inbound_legacy_identity_ambiguous',box,new_id::text);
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
