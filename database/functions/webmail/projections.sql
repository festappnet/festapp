CREATE OR REPLACE FUNCTION public.webmail_box_internal(b mail.webmail_boxes,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',b.id,'organization',b.organization,'name',b.name,'usedBytes',b.used_bytes,
  'address',(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND is_primary),
  'hasImportedHistory',EXISTS(SELECT 1 FROM mail.webmail_workspace_imports r WHERE r.mailbox=b.id),
  'aliases',ARRAY(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND NOT is_primary ORDER BY address),
  'transportDisabled',coalesce((SELECT bool_and(NOT d.receive AND NOT d.send)
   FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(domain) WHERE a.mailbox=b.id),false),
  'sendAs',ARRAY(SELECT address FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(domain)
   WHERE mailbox=b.id AND address=ANY(m.send_as) AND d.send ORDER BY is_primary DESC,address),
  'unreadDigest',(SELECT coalesce(p.enabled,true) FROM mail.webmail_digest_config c
    LEFT JOIN mail.webmail_digest_profiles p ON p.organization=c.organization AND p.actor=p_actor
    WHERE c.organization=b.organization AND c.started_at<=statement_timestamp()),
  'notify',m.notify,'extendedPreview',m.extended_preview,'signature',m.signature,
  'manage',m.manage,'labels',b.labels,'folders',b.folders,
  'rules',b.rules,'vacation',b.vacation)
 FROM mail.webmail_members m WHERE m.actor=p_actor AND m.mailbox=b.id AND public.can_read_webmail(b.id,p_actor);
$$;
CREATE OR REPLACE FUNCTION public.webmail_inbox_item(p_cutoff timestamptz, i mail.webmail_items)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT i.folder='inbox' OR (p_cutoff IS NOT NULL AND i.folder='archive' AND i.kind='received'
   AND i.content->'archivedSource'='true' AND NOT i.workspace_folder_changed
   AND NOT coalesce(i.content->'gmailLabels' ? 'Google Skupiny: čeká na moderaci',false));
$$;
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
  'fromName',i.from_name,
  'sentByViewer',i.kind='outgoing' AND coalesce(i.author=p_actor,false) AND i.content->'automatic' IS DISTINCT FROM 'true'::jsonb,
  'author',CASE WHEN i.author IS NOT NULL THEN (
    SELECT nullif(btrim(concat_ws(' ',u.name,u.surname)),'') FROM public.user_info u
    JOIN mail.webmail_boxes b ON b.organization=u.organization WHERE b.id=i.mailbox AND u.id=i.author) END,
  'folder',CASE WHEN i.folder='outbox' AND s.status IN ('sent','delivered','partial','bounced') THEN 'sent' ELSE i.folder END,
  'labels',i.labels,'read',coalesce(f.seen,(i.content->>'initialRead')::boolean,i.kind<>'received'),'starred',coalesce(f.starred,(i.content->>'initialStarred')::boolean,false),
  'date',i.changed_at,'revision',i.revision,'replyToId',i.reply_to_id,'sendAt',i.send_at,
  'status',CASE WHEN i.kind='outgoing' THEN s.status WHEN i.content->'archivedSource'='true' THEN 'imported' ELSE i.kind END,'delivery',s.recipients)
 FROM summary s LEFT JOIN mail.webmail_flags f ON f.mailbox=i.mailbox AND f.item=i.id AND f.actor=p_actor;
$$;
REVOKE ALL ON FUNCTION public.webmail_box_internal(mail.webmail_boxes,uuid),
 public.webmail_inbox_item(timestamptz,mail.webmail_items),
 public.webmail_item_internal(mail.webmail_items,uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Participants enrich one already-authorized inbox page. The mailbox belongs
-- to the thread key. A shared From address does not establish authorship.
CREATE OR REPLACE FUNCTION public.webmail_thread_participants_internal(p_box uuid,p_thread uuid,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH participants AS (
  SELECT x.id,x.changed_at,x.content->>'from' AS address,x.from_name,
   x.kind='outgoing' AND coalesce(x.author=p_actor,false) AS mine
  FROM mail.webmail_items x
  WHERE x.mailbox=p_box AND x.thread_id=p_thread AND x.deleted_at IS NULL
   AND x.folder NOT IN ('trash','spam','drafts') AND x.content->'automatic' IS DISTINCT FROM 'true'::jsonb
   AND nullif(x.content->>'from','') IS NOT NULL
   AND (x.kind='received' OR (x.kind='outgoing' AND EXISTS (
    SELECT 1 FROM mail.webmail_deliveries d JOIN public.email_messages q ON q.message_id=d.queue_id
    WHERE d.mailbox=x.mailbox AND d.item=x.id AND d.revision=x.revision
     AND (q.workflow_state='accepted' OR q.delivered_at IS NOT NULL)
     AND q.bounced_at IS NULL AND q.complained_at IS NULL)))
 ), unique_senders AS (
  SELECT DISTINCT ON (mine,lower(address)) * FROM participants
  ORDER BY mine,lower(address),from_name IS NULL,changed_at,id
 ), sample AS (
  SELECT * FROM unique_senders ORDER BY mine DESC,changed_at,id LIMIT 3
 )
 SELECT CASE WHEN count(*)>1 THEN jsonb_build_object('threadParticipants',jsonb_agg(
  jsonb_strip_nulls(jsonb_build_object('from',address,'fromName',from_name,'sentByViewer',mine))
  ORDER BY changed_at,id)) ELSE '{}'::jsonb END FROM sample;
$$;
REVOKE ALL ON FUNCTION public.webmail_thread_participants_internal(uuid,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
