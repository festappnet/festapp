CREATE OR REPLACE FUNCTION public.webmail_export_worker(p_action text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 j mail.webmail_exports; tid uuid; token uuid; object_path text; batch jsonb;
 failed_reason text; v_counts jsonb; complete_state text; deadline timestamptz;
BEGIN
 PERFORM public.require_service_role();
 IF p_action='download_result' THEN
  RETURN jsonb_build_object('recorded',public.security_monitoring_webmail_result_internal(
    (p_data->>'downloadId')::uuid,p_data->>'state',(p_data->>'bytes')::bigint));
 ELSIF p_action='sweep' THEN
  -- Use SKIP LOCKED so routine expiry never blocks creation or completion.
  WITH expired AS (
   SELECT id FROM mail.webmail_exports e
   WHERE e.state<>'expired' AND (e.expires_at<=clock_timestamp()
    OR e.grant_id IS DISTINCT FROM public.webmail_export_grant_internal(e.organization,e.mailbox,e.actor)
    OR (e.state IN ('ready','partial') AND NOT public.webmail_export_content_valid_internal(e)))
   ORDER BY e.expires_at LIMIT 50 FOR UPDATE SKIP LOCKED
  ), updated AS (
   UPDATE mail.webmail_exports e SET state='expired',expires_at=least(e.expires_at,clock_timestamp()),lease_until=NULL
   FROM expired WHERE e.id=expired.id RETURNING e.id,e.object_key,e.state AS current_state
  ), items AS (
   DELETE FROM mail.webmail_export_items r USING updated u WHERE r.export_id=u.id
  )
  UPDATE mail.webmail_export_objects o SET delete_after=least(o.delete_after,clock_timestamp()+
    CASE WHEN o.upload_id IS NOT NULL THEN interval '20 minutes' ELSE interval '0' END)
   FROM updated u WHERE o.object_key=u.object_key;
  DELETE FROM mail.webmail_export_proofs WHERE id IN (
   SELECT id FROM mail.webmail_export_proofs v
   WHERE greatest(v.expires_at,v.verified_until)<=clock_timestamp() LIMIT 500);
  DELETE FROM mail.webmail_exports WHERE id IN (
   SELECT id FROM mail.webmail_exports e
   WHERE e.expires_at<clock_timestamp()-interval '7 days' LIMIT 100);
  RETURN jsonb_build_object('queued',coalesce((
    SELECT jsonb_agg(q.id) FROM (SELECT e.id FROM mail.webmail_exports e
     WHERE e.expires_at>clock_timestamp() AND (e.state='queued' OR (e.state='running' AND e.lease_until<=clock_timestamp()))
     AND e.next_attempt_at<=clock_timestamp() ORDER BY e.next_attempt_at LIMIT 8) q),'[]'),
   'delete',coalesce((SELECT jsonb_agg(jsonb_build_object('key',q.object_key,'uploadId',q.upload_id)) FROM (
    SELECT object_key,upload_id FROM mail.webmail_export_objects WHERE delete_after<=clock_timestamp() ORDER BY delete_after LIMIT 50) q),'[]'));
 ELSIF p_action='deleted' THEN
  DELETE FROM mail.webmail_export_objects WHERE object_key=p_data->>'key' AND delete_after<=clock_timestamp();
  RETURN '{"ok":true}';
 END IF;

 tid:=(p_data->>'id')::uuid;
 token:=(p_data->>'lease')::uuid;
 SELECT * INTO j FROM mail.webmail_exports e WHERE e.id=tid FOR UPDATE;
 IF NOT FOUND OR j.expires_at<=clock_timestamp() OR
   j.grant_id IS DISTINCT FROM public.webmail_export_grant_internal(j.organization,j.mailbox,j.actor)
 THEN RETURN NULL; END IF;
 IF p_action='claim' THEN
  IF j.next_attempt_at>clock_timestamp() OR NOT (j.state='queued' OR (j.state='running' AND j.lease_until<=clock_timestamp()))
   THEN RETURN NULL; END IF;
  IF j.attempt>=3 THEN
   UPDATE mail.webmail_exports SET state='failed',failure='processing',lease_until=NULL WHERE id=tid;
   DELETE FROM mail.webmail_export_items WHERE export_id=tid;
   RETURN NULL;
  END IF;
  token:=gen_random_uuid();
  object_path:='mail-exports/v1/'||j.id||'/'||token||'.zip';
  -- Leave enough time for a queue consumer to exit before its failed attempt
  -- becomes eligible for object cleanup. The lifecycle also aborts multipart uploads.
  IF j.object_key IS NOT NULL THEN
   UPDATE mail.webmail_export_objects SET delete_after=least(delete_after,clock_timestamp()+interval '20 minutes')
    WHERE object_key=j.object_key;
  END IF;
  INSERT INTO mail.webmail_export_objects(object_key,delete_after) VALUES(object_path,j.expires_at+interval '20 minutes');
  UPDATE mail.webmail_export_items SET written=false WHERE export_id=tid AND written;
  UPDATE mail.webmail_exports SET state='running',lease=token,lease_until=clock_timestamp()+interval '16 minutes',
   attempt=attempt+1,object_key=object_path WHERE id=tid;
  RETURN jsonb_build_object('id',tid,'lease',token,'mailboxId',j.mailbox,'scope',j.scope,'total',j.total);
 END IF;

 IF j.state<>'running' OR j.lease IS DISTINCT FROM token OR j.lease_until<=clock_timestamp() THEN RETURN NULL; END IF;
 IF p_action='multipart' THEN
  IF length(p_data->>'uploadId') NOT BETWEEN 1 AND 2048 THEN RETURN NULL; END IF;
  UPDATE mail.webmail_export_objects SET upload_id=p_data->>'uploadId' WHERE object_key=j.object_key;
  RETURN '{"ok":true}';
 ELSIF p_action='page' THEN
  IF NOT (j.scope->'folders') ? (p_data->>'folder') THEN RETURN NULL; END IF;
  WITH page AS MATERIALIZED (
   SELECT * FROM mail.webmail_export_items r WHERE r.export_id=tid AND r.folder=p_data->>'folder'
    AND ((p_data->>'after') IS NULL OR r.item>(p_data->>'after')::uuid) ORDER BY r.item LIMIT 12
  ), sources AS MATERIALIZED (
   SELECT r.item,r.revision,r.folder,r.message_at,r.labels,i.id AS available,
    CASE WHEN i.kind='received' THEN jsonb_build_object('rawKey',i.raw_key,
      'allowRawBcc',public.webmail_sent_copy_internal(i))
     WHEN i.kind='outgoing' THEN jsonb_build_object('context',
      (i.content-'bcc'-'rfcReferences')||jsonb_build_object('mailboxId',j.mailbox,
       'inReplyTo',parent.internet_id,'references',coalesce(parent.content->'rfcReferences','[]'::jsonb)),
      'bcc',CASE WHEN public.webmail_sent_copy_internal(i) THEN i.content->'bcc' END)
    END AS source
   FROM page r LEFT JOIN mail.webmail_items i ON (i.mailbox,i.id,i.revision)=(j.mailbox,r.item,r.revision)
    AND i.deleted_at IS NULL AND i.purged_at IS NULL
    AND ((r.bcc_from IS NULL AND (i.kind<>'received' OR jsonb_array_length(coalesce(i.content->'bcc','[]'))=0))
      OR public.webmail_sent_copy_internal(i))
   LEFT JOIN mail.webmail_items parent ON parent.mailbox=j.mailbox AND parent.id=i.reply_to_id AND parent.deleted_at IS NULL
  ), recorded AS (
   UPDATE mail.webmail_export_items r SET written=(s.available IS NOT NULL)
   FROM sources s WHERE (r.export_id,r.item,r.folder)=(tid,s.item,s.folder)
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',s.item,'revision',s.revision,'folder',s.folder,
   'date',s.message_at,'labels',s.labels,'source',s.source) ORDER BY s.item),'[]') INTO batch FROM sources s;
  RETURN batch;
 ELSIF p_action IN ('finish','fail') THEN
  IF p_action='finish' THEN
   v_counts:=p_data->'counts';
   IF (v_counts->>'selected')::int IS DISTINCT FROM j.total OR
    coalesce((v_counts->>'original')::int+(v_counts->>'reconstructed')::int+(v_counts->>'skipped')::int,-1)<>j.total
    THEN RAISE invalid_parameter_value USING MESSAGE='webmail_export_counts'; END IF;
   IF public.webmail_export_content_valid_internal(j) THEN
    deadline:=clock_timestamp()+interval '24 hours';
    complete_state:=CASE WHEN (v_counts->>'skipped')::int+(v_counts->>'missingAttachments')::int>0 THEN 'partial' ELSE 'ready' END;
    UPDATE mail.webmail_exports SET state=complete_state,expires_at=deadline,lease_until=NULL,
     counts=v_counts WHERE id=tid;
    UPDATE mail.webmail_export_objects SET delete_after=deadline,upload_id=NULL WHERE object_key=j.object_key;
    INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target)
     VALUES(j.organization,j.actor,'export_complete',j.mailbox,jsonb_build_object('export',j.id,'scope',j.scope,'counts',v_counts)::text);
    RETURN '{"stored":true}';
   END IF;
  END IF;
  failed_reason:=CASE WHEN p_data->>'reason'='too_large' THEN 'too_large' ELSE 'processing' END;
  UPDATE mail.webmail_export_objects SET delete_after=clock_timestamp() WHERE object_key=j.object_key;
  UPDATE mail.webmail_exports SET state=CASE WHEN attempt>=3 OR failed_reason='too_large' THEN 'failed' ELSE 'queued' END,
   failure=failed_reason,lease_until=NULL,object_key=NULL,next_attempt_at=clock_timestamp()+make_interval(mins=>attempt)
   WHERE id=tid RETURNING * INTO j;
  IF j.state='failed' THEN DELETE FROM mail.webmail_export_items WHERE export_id=tid; END IF;
  RETURN '{"stored":false}';
 END IF;
 RAISE invalid_parameter_value USING MESSAGE='webmail_export_action';
END $$;
REVOKE ALL ON FUNCTION public.webmail_export_worker(text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.webmail_export_worker(text,jsonb) TO service_role;
