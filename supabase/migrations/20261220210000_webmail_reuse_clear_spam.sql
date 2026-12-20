-- Reuse clear spam verdicts and honor manual corrections before classification.

-- SOURCE: webmail/spam_feedback.sql
CREATE OR REPLACE FUNCTION public.webmail_reserve_classification(
 p_mailbox uuid,p_recipient text,p_digest text,p_authenticated_from text,p_spam_fingerprint text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE permit jsonb; shared_spam boolean;
BEGIN
 PERFORM public.require_service_role();
 -- Check paid participants without making an AI reservation.
 permit:=public.webmail_reserve_classification(p_mailbox,p_recipient,NULL,p_authenticated_from);
 IF permit->'paidParticipant'='true' THEN RETURN permit; END IF;
 IF lower(btrim(p_authenticated_from)) ~ '^[^@[:space:]]+@[^@[:space:]]+$' THEN
  SELECT f.spam INTO shared_spam FROM mail.webmail_addresses a JOIN mail.webmail_settings s USING(organization)
  JOIN mail.webmail_domains d ON d.organization=a.organization AND d.domain=a.domain
  JOIN mail.webmail_spam_feedback f ON f.organization=s.organization AND f.fingerprint=p_spam_fingerprint
  WHERE a.address=lower(btrim(p_recipient)) AND a.mailbox=p_mailbox
   AND s.enabled AND s.receive AND d.receive AND s.spam_enabled AND f.expires_at>now();
  IF FOUND THEN RETURN CASE WHEN shared_spam THEN '{"allowed":false,"reuseSpam":true}'::jsonb
   ELSE '{"allowed":false}'::jsonb END; END IF;
 END IF;
 RETURN public.webmail_reserve_classification(p_mailbox,p_recipient,p_digest);
END $$;

-- SOURCE: webmail/transport.sql
CREATE OR REPLACE FUNCTION public.webmail_receive(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid; b mail.webmail_boxes; new_id uuid:=gen_random_uuid(); parent uuid; original uuid; original_key text; stored_size bigint;
 fingerprint text:=p_data->>'digest'; parent_subject text; rule jsonb; destination text:='inbox';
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
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,labels,digest,raw_key,internet_id,from_name,content,incoming_bytes,trashed_at,spammed_at,spam_fingerprint)
 VALUES(box,new_id,coalesce(parent,new_id),'received',destination,tags,fingerprint,p_data->>'rawKey',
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
