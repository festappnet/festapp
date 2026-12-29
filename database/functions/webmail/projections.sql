CREATE OR REPLACE FUNCTION public.webmail_box_internal(b mail.webmail_boxes,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',b.id,'organization',b.organization,'name',b.name,'usedBytes',b.used_bytes,
  'address',primary_address.address,
  'hasImportedHistory',EXISTS(SELECT 1 FROM mail.webmail_workspace_imports r WHERE r.mailbox=b.id),
  'aliases',ARRAY(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND NOT is_primary ORDER BY address),
  'aliasLimit',public.webmail_alias_limit_internal(),
  'aliasDomains',CASE WHEN m.manage THEN ARRAY(SELECT d.domain FROM mail.webmail_domains d
   WHERE d.organization=b.organization AND d.receive ORDER BY d.domain) END,
  'transportDisabled',transport.disabled,
  'navigationGroup',coalesce(navigation.navigation_group,CASE WHEN transport.disabled THEN 'archive' ELSE 'main' END),
  'sendAs',senders.addresses,
  'preferredSender',m.preferred_sender,'replySenderMode',m.reply_sender_mode,
  'effectiveSender',CASE WHEN m.preferred_sender=ANY(senders.addresses)
   THEN m.preferred_sender ELSE senders.addresses[1] END,
  'unreadDigest',(SELECT coalesce(p.enabled,true) FROM mail.webmail_digest_config c
    LEFT JOIN mail.webmail_digest_profiles p ON p.organization=c.organization AND p.actor=p_actor
    WHERE c.organization=b.organization AND c.started_at<=statement_timestamp()),
  'notify',m.notify,'extendedPreview',m.extended_preview,'signature',m.signature,
  'signatureUseTemplate',m.signature_use_template,'signatureHtml',m.signature_html,'signaturePhoto',m.signature_photo,'signatureTemplate',settings.signature_template,
  'signatureProfile',CASE WHEN u.id IS NOT NULL AND settings.signature_template<>'off' THEN
   jsonb_build_object('name',nullif(btrim(concat_ws(' ',u.name,u.surname)),''),'organization',org.title) END,
  'manage',m.manage,'labels',b.labels,'folders',b.folders,
  'rules',b.rules,'vacation',b.vacation,
  'absence',CASE WHEN b.absence_enabled IS NOT NULL THEN
   jsonb_build_object('enabled',b.absence_enabled,'startsAt',b.absence_starts_at,
    'endsAt',b.absence_ends_at,'autoReply',b.absence_auto_reply) END,
  'absenceReplyAvailable',settings.receive AND transport.can_receive AND primary_address.address IS NOT NULL
   AND public.can_send_webmail(b.id,b.vacation_actor,primary_address.address))
 FROM mail.webmail_members m
 JOIN mail.webmail_settings settings ON settings.organization=b.organization
 JOIN public.organizations org ON org.id=b.organization
 LEFT JOIN public.user_info u ON u.id=p_actor AND u.organization=b.organization
 LEFT JOIN mail.webmail_addresses primary_address
  ON primary_address.mailbox=b.id AND primary_address.is_primary
 LEFT JOIN mail.webmail_mailbox_navigation navigation
  ON navigation.organization=b.organization AND navigation.address=primary_address.address
 CROSS JOIN LATERAL (
  SELECT coalesce(bool_and(NOT d.receive AND NOT d.send),false) AS disabled,
   coalesce(bool_or(d.receive),false) AS can_receive
  FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(domain) WHERE a.mailbox=b.id
 ) transport
 CROSS JOIN LATERAL (
  SELECT ARRAY(SELECT a.address FROM public.webmail_send_addresses_internal(b.id,p_actor) a
   ORDER BY a.is_primary DESC,a.address) AS addresses
 ) senders
 WHERE m.actor=p_actor AND m.mailbox=b.id AND public.can_read_webmail(b.id,p_actor);
$$;
CREATE OR REPLACE FUNCTION public.webmail_inbox_item(p_cutoff timestamptz, i mail.webmail_items)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT i.folder='inbox' OR (p_cutoff IS NOT NULL AND i.folder='archive' AND i.kind='received'
   AND i.content->'archivedSource'='true' AND NOT i.workspace_folder_changed
   AND NOT coalesce(i.content->'gmailLabels' ? 'Google Skupiny: čeká na moderaci',false));
$$;
-- Share one actor- and tenant-scoped aggregate with background tabs. No mail
-- bodies or participants are returned by the count-only endpoint.
CREATE OR REPLACE FUNCTION public.webmail_unread_counts_internal(p_organization bigint,p_actor uuid,p_cutoff timestamptz)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_agg(jsonb_build_object('mailboxId',counts.mailbox,'count',counts.unread) ORDER BY counts.mailbox)
 FROM (
  SELECT m.mailbox,count(x.id) FILTER (
    WHERE NOT coalesce(x.seen,(x.content->>'initialRead')::boolean,x.kind<>'received')
  ) AS unread
  FROM mail.webmail_members m JOIN mail.webmail_boxes other ON other.id=m.mailbox
  LEFT JOIN mail.webmail_items x ON x.mailbox=m.mailbox AND x.folder IN ('inbox','archive') AND x.deleted_at IS NULL
   AND public.webmail_inbox_item(p_cutoff,x)
  WHERE other.organization=p_organization AND m.actor=p_actor AND public.can_read_webmail(m.mailbox,p_actor)
  GROUP BY m.mailbox
 ) counts;
$$;
REVOKE ALL ON FUNCTION public.webmail_unread_counts_internal(bigint,uuid,timestamptz)
 FROM PUBLIC,anon,authenticated,service_role;

-- Folder filtering and message details share delivery semantics. Counting an
-- outbox item requires only queue metadata, never a full message projection.
CREATE OR REPLACE FUNCTION public.webmail_delivery_internal(
 p_mailbox uuid,p_item uuid,p_revision integer,p_send_at timestamptz,p_folder text)
RETURNS TABLE(status text,recipients jsonb,folder text) LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH deliveries AS (
  SELECT d.recipient, CASE WHEN q.complained_at IS NOT NULL THEN 'complained'
   WHEN q.bounced_at IS NOT NULL THEN 'bounced' WHEN q.delivered_at IS NOT NULL THEN 'delivered'
   WHEN d.sender_revoked AND (q.workflow_state IN ('pending','retry_wait','preparing','blocked')
    OR (q.workflow_state='cancelled' AND q.last_error='intent_invalid' AND q.attempt_count=0)) THEN 'blocked'
   ELSE coalesce(q.workflow_state,'unknown') END AS state
  FROM mail.webmail_deliveries d LEFT JOIN public.email_messages q ON q.message_id=d.queue_id
  WHERE d.mailbox=p_mailbox AND d.item=p_item AND d.revision=p_revision
 ), summary AS (
  SELECT CASE WHEN bool_or(state='blocked') THEN 'paused'
   WHEN bool_or(state='unknown') THEN 'unknown'
   WHEN bool_or(state='retry_wait') THEN 'retry'
   WHEN bool_and(state='pending') AND p_send_at>now() THEN 'scheduled'
   WHEN bool_or(state IN ('pending','preparing','sending')) THEN 'queued'
   WHEN bool_and(state='suppressed') THEN 'suppressed'
   WHEN bool_and(state='bounced') THEN 'bounced'
   WHEN bool_and(state='delivered') THEN 'delivered'
   WHEN bool_and(state IN ('accepted','delivered')) THEN 'sent'
   WHEN bool_or(state IN ('accepted','delivered')) THEN 'partial' ELSE 'failed' END AS status,
   coalesce(jsonb_object_agg(recipient,state),'{}') AS recipients FROM deliveries
 )
 SELECT s.status,s.recipients,CASE WHEN p_folder='outbox' AND s.status IN ('sent','delivered','partial','bounced') THEN 'sent' ELSE p_folder END
 FROM summary s;
$$;
REVOKE ALL ON FUNCTION public.webmail_delivery_internal(uuid,uuid,integer,timestamptz,text)
 FROM PUBLIC,anon,authenticated,service_role;

-- Sent copies belong to the shared mailbox. Lark archives have explicit
-- provenance, independent of later folder moves and legacy Gmail labels.
CREATE OR REPLACE FUNCTION public.webmail_sent_copy_internal(i mail.webmail_items)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT i.kind='outgoing' OR coalesce(i.content->'archivedSource'='true' AND CASE
  WHEN i.content->>'archiveProvider'='lark' THEN i.content->'archivedSentCopy'='true'
  ELSE i.folder='sent' OR i.content->'gmailLabels' ? 'Sent'
 END,false);
$$;
REVOKE ALL ON FUNCTION public.webmail_sent_copy_internal(mail.webmail_items) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_item_internal(i mail.webmail_items,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT (i.content-ARRAY['rfcReferences','bcc'])||jsonb_build_object(
  'bcc',CASE WHEN access.show_bcc THEN coalesce(i.content->'bcc','[]') ELSE '[]'::jsonb END,'id',i.id,'mailboxId',i.mailbox,'threadId',i.thread_id,
  'fromName',i.from_name,
  'direction',CASE WHEN i.kind='outgoing' AND s.folder<>'outbox' THEN 'outgoing'
    WHEN i.kind='received' AND public.webmail_sent_copy_internal(i) THEN 'outgoing'
    WHEN i.kind='received' AND i.folder<>'drafts' THEN 'incoming' END,
  'sentByViewer',i.kind='outgoing' AND coalesce(i.author=p_actor,false) AND i.content->'automatic' IS DISTINCT FROM 'true'::jsonb,
  'author',CASE WHEN i.author IS NOT NULL THEN (
    SELECT nullif(btrim(concat_ws(' ',u.name,u.surname)),'') FROM public.user_info u
    JOIN mail.webmail_boxes b ON b.organization=u.organization WHERE b.id=i.mailbox AND u.id=i.author) END,
  'folder',s.folder,
  'labels',i.labels,'read',coalesce(i.seen,(i.content->>'initialRead')::boolean,i.kind<>'received'),
  'readByViewer',CASE WHEN i.kind='received' THEN coalesce(f.read_by_actor,(i.content->>'initialRead')::boolean,false) END,
  'replied',i.kind='received' AND EXISTS (
   SELECT 1 FROM mail.webmail_items reply
   JOIN mail.webmail_deliveries d ON (d.mailbox,d.item,d.revision)=(reply.mailbox,reply.id,reply.revision)
   JOIN public.email_messages q ON q.message_id=d.queue_id
   WHERE reply.mailbox=i.mailbox AND reply.thread_id=i.thread_id AND reply.reply_to_id=i.id
    AND reply.kind='outgoing' AND reply.deleted_at IS NULL AND reply.content->'automatic' IS DISTINCT FROM 'true'::jsonb
    AND (q.workflow_state='accepted' OR q.delivered_at IS NOT NULL)
    AND q.bounced_at IS NULL AND q.complained_at IS NULL),
  'starred',coalesce(f.starred,(i.content->>'initialStarred')::boolean,false),
  'date',i.changed_at,'revision',i.revision,'replyToId',i.reply_to_id,'sendAt',i.send_at,
  'status',CASE WHEN i.kind='outgoing' THEN s.status WHEN i.content->'archivedSource'='true' THEN 'imported' ELSE i.kind END,'delivery',CASE WHEN access.show_bcc THEN s.recipients ELSE coalesce((
   SELECT jsonb_object_agg(d.key,d.value) FROM jsonb_each(s.recipients) d
   WHERE EXISTS (SELECT FROM jsonb_array_elements_text(coalesce(i.content->'to','[]')||coalesce(i.content->'cc','[]')) a
    WHERE lower(btrim(a.value))=d.key)),'{}'::jsonb) END)
 FROM public.webmail_delivery_internal(i.mailbox,i.id,i.revision,i.send_at,i.folder) s
 CROSS JOIN LATERAL (SELECT public.webmail_sent_copy_internal(i) OR coalesce(i.kind='draft' AND i.author=p_actor,false) AS show_bcc) access
 LEFT JOIN mail.webmail_flags f ON f.mailbox=i.mailbox AND f.item=i.id AND f.actor=p_actor;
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

CREATE OR REPLACE FUNCTION public.webmail_thread_page_internal(
 p_box uuid,p_thread uuid,p_actor uuid,p_data jsonb)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH members AS NOT MATERIALIZED (
  SELECT x AS item,x.id,x.changed_at,x.seen,x.kind,x.content FROM mail.webmail_items x
  WHERE x.mailbox=p_box AND x.thread_id=p_thread AND x.deleted_at IS NULL
   AND (x.kind<>'draft' OR (x.folder='trash' AND x.id=(p_data->>'anchorId')::uuid))
 ), attachable AS NOT MATERIALIZED (
  SELECT x.id,x.changed_at,x.item,files.attachments FROM members x
  CROSS JOIN LATERAL (
   SELECT jsonb_agg(jsonb_build_object('id',part->'id','name',part->'name','type',part->'type','size',part->'size') ORDER BY ord) AS attachments
   FROM jsonb_array_elements(CASE WHEN jsonb_typeof(x.content->'attachments')='array'
    THEN x.content->'attachments' ELSE '[]'::jsonb END) WITH ORDINALITY AS a(part,ord)
   WHERE NOT CASE WHEN nullif(part->>'cid','') IS NOT NULL AND part->>'type' LIKE 'image/%' THEN
    EXISTS (SELECT FROM regexp_matches(coalesce(x.content->>'html',''),
     $re$<img(?:[^>]*[[:space:]])src[[:space:]]*=[[:space:]]*["']cid:([^"']+)["']$re$, 'gi') AS src(value)
     WHERE lower(trim(both '<' FROM trim(trailing '>' FROM src.value[1])))=
       lower(trim(both '<' FROM trim(trailing '>' FROM part->>'cid'))))
   ELSE false END
  ) files WHERE files.attachments IS NOT NULL
 ), attachment_page AS MATERIALIZED (
  SELECT x.* FROM attachable x
  WHERE NOT p_data ? 'cursor' OR
   (x.changed_at,x.id)>((p_data#>>'{cursor,date}')::timestamptz,(p_data#>>'{cursor,id}')::uuid)
  ORDER BY x.changed_at,x.id LIMIT 26
 ), attachment_rows AS MATERIALIZED (
  SELECT * FROM attachment_page ORDER BY changed_at,id LIMIT 25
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
 SELECT CASE WHEN p_data->'attachmentsOnly'='true' THEN jsonb_build_object(
   'rows',coalesce((SELECT jsonb_agg(jsonb_build_object(
    'id',a.id,'mailboxId',p_box,'date',a.changed_at,'from',(a.item).content->>'from',
    'fromName',(a.item).from_name,'sentByViewer',(a.item).kind='outgoing' AND coalesce((a.item).author=p_actor,false)
      AND (a.item).content->'automatic' IS DISTINCT FROM 'true'::jsonb,
    'attachments',a.attachments) ORDER BY a.changed_at,a.id) FROM attachment_rows a),'[]'),
   'next',CASE WHEN (SELECT count(*) FROM attachment_page)>25 THEN
    (SELECT jsonb_build_object('date',a.changed_at,'id',a.id)
     FROM attachment_rows a ORDER BY a.changed_at DESC,a.id DESC LIMIT 1) END)
  ELSE jsonb_build_object(
   'hasAttachments',EXISTS(SELECT FROM attachable),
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
   'latestId',(SELECT x.id FROM members x ORDER BY x.changed_at DESC,x.id DESC LIMIT 1)) END;
$$;
REVOKE ALL ON FUNCTION public.webmail_thread_page_internal(uuid,uuid,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
