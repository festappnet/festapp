-- Project conversation direction and page attachment metadata through the authorized thread reader.

-- SOURCE: webmail/projections.sql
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
