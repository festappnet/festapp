-- Charge content, raw RFC messages, extracted inbound files and each upload
-- once. Emptying trash only frees logical space when the data is detached.
CREATE OR REPLACE FUNCTION public.webmail_space_internal(p_box uuid,p_delta bigint)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM mail.webmail_boxes b JOIN mail.webmail_settings s ON b.organization=s.organization
  WHERE b.id=p_box AND (p_delta<=0 OR b.used_bytes+p_delta<=s.mailbox_quota_bytes));
$$;

-- Object keys always come from a verified path and canonical UUIDs, never
-- from an attachment's filename, Content-ID, or a client-supplied key.
CREATE OR REPLACE FUNCTION public.webmail_detach_incoming_internal(p_raw text,p_files jsonb)
RETURNS void LANGUAGE sql SET search_path=public,extensions AS $$
 INSERT INTO mail.webmail_purge_jobs(object_key)
 SELECT p_raw UNION ALL
 SELECT left(p_raw,-length('original.eml'))||'attachments/'||(value->>'id')::uuid
 FROM jsonb_array_elements(p_files) ON CONFLICT(object_key) DO NOTHING;
$$;
REVOKE ALL ON FUNCTION public.webmail_space_internal(uuid,bigint),
 public.webmail_detach_incoming_internal(text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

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

CREATE OR REPLACE FUNCTION public.webmail_purge_ack(p_ids uuid[])
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE removed int;
BEGIN
 PERFORM public.require_service_role();
 DELETE FROM mail.webmail_purge_jobs WHERE id=ANY(p_ids) AND attempts>0;
 GET DIAGNOSTICS removed=ROW_COUNT;
 RETURN jsonb_build_object('count',removed);
END $$;
REVOKE ALL ON FUNCTION public.webmail_purge_batch(integer),public.webmail_purge_ack(uuid[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_purge_batch(integer),public.webmail_purge_ack(uuid[]) TO service_role;
