-- Enforce recipient privacy on server projections and record the full-body identity transition.

-- SOURCE: webmail/projections.sql
CREATE OR REPLACE FUNCTION public.webmail_sent_copy_internal(i mail.webmail_items)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT i.kind='outgoing' OR coalesce(i.content->'archivedSource'='true' AND
  (i.folder='sent' OR i.content->'gmailLabels' ? 'Sent'),false);
$$;
CREATE OR REPLACE FUNCTION public.webmail_item_internal(i mail.webmail_items,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT (i.content-ARRAY['rfcReferences','bcc'])||jsonb_build_object(
  'bcc',CASE WHEN access.show_bcc THEN coalesce(i.content->'bcc','[]') ELSE '[]'::jsonb END,'id',i.id,'mailboxId',i.mailbox,'threadId',i.thread_id,
  'fromName',i.from_name,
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
REVOKE ALL ON FUNCTION public.webmail_sent_copy_internal(mail.webmail_items) FROM PUBLIC,anon,authenticated,service_role;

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
 IF p_action IN ('alias_add','alias_remove') THEN
  RETURN public.webmail_mutate_alias_internal(p_action,box,who,p_data->>'address',(p_data->>'organization')::bigint);
 END IF;
 IF p_action IN ('admin','configure','domain','mailbox','member','organization_users','mail_admin_directory','user_mailboxes') THEN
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
    AND (nullif(p_data->>'query','') IS NULL OR strpos(lower((x.content-ARRAY['html','spamVerdict','bcc'])::text),lower(p_data->>'query'))>0)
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
   IF jsonb_array_length(coalesce(i.content->'bcc','[]'))>0
    AND NOT public.webmail_sent_copy_internal(i)
    THEN RAISE insufficient_privilege USING MESSAGE='webmail_original_denied'; END IF;
   RETURN jsonb_build_object('ok',true,'key',i.raw_key,'name',i.id||'.eml','type','message/rfc822',
    'allowRawBcc',public.webmail_sent_copy_internal(i),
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

-- SOURCE: webmail/export_schema.sql
CREATE OR REPLACE FUNCTION public.webmail_export_selection_internal(p_box uuid,p_actor uuid,p_scope jsonb)
RETURNS TABLE(folder text,item uuid,revision int,message_at timestamptz,labels text[],bcc_from text,estimated_bytes bigint)
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT CASE WHEN i.folder='outbox' THEN 'sent' ELSE i.folder END,i.id,i.revision,i.changed_at,
  ARRAY(SELECT DISTINCT label FROM unnest(i.labels||ARRAY(
    SELECT value FROM jsonb_array_elements_text(coalesce(i.content->'gmailLabels','[]')))) label ORDER BY label),
  CASE WHEN (i.kind='received' OR i.folder IN ('sent','outbox')) AND jsonb_array_length(coalesce(i.content->'bcc','[]'))>0
   AND public.webmail_sent_copy_internal(i) THEN lower(i.content->>'from') END,
  CASE WHEN i.kind='received' THEN i.incoming_bytes ELSE i.body_bytes*2+coalesce(
   (SELECT sum((a->>'size')::bigint*2) FROM jsonb_array_elements(i.content->'attachments') a),0) END + 2048
 FROM mail.webmail_items i
 WHERE i.mailbox=p_box AND i.deleted_at IS NULL AND i.purged_at IS NULL
  AND i.kind IN ('received','outgoing') AND i.folder<>'drafts'
  AND (p_scope->'folders') ? (CASE WHEN i.folder='outbox' THEN 'sent' ELSE i.folder END)
  AND (p_scope->>'from' IS NULL OR i.changed_at>=((p_scope->>'from')::date::timestamp AT TIME ZONE 'UTC'))
  AND (p_scope->>'to' IS NULL OR i.changed_at<(((p_scope->>'to')::date+1)::timestamp AT TIME ZONE 'UTC'))
  AND (i.kind='received' OR EXISTS (
   SELECT FROM public.webmail_delivery_internal(i.mailbox,i.id,i.revision,i.send_at,'outbox') d WHERE d.folder='sent'))
 ORDER BY i.id LIMIT 20001;
$$;
CREATE OR REPLACE FUNCTION public.webmail_export_content_valid_internal(j mail.webmail_exports)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT NOT EXISTS (
  SELECT FROM mail.webmail_export_items r
  LEFT JOIN mail.webmail_items i ON (i.mailbox,i.id,i.revision)=(j.mailbox,r.item,r.revision)
   AND i.deleted_at IS NULL AND i.purged_at IS NULL
  WHERE r.export_id=j.id AND r.written AND
   (i.id IS NULL
    OR (i.kind='received' AND j.state IN ('ready','partial') AND j.counts->'originalHeadersChecked' IS DISTINCT FROM 'true'::jsonb)
    OR (r.bcc_from IS NOT NULL AND NOT public.webmail_sent_copy_internal(i))));
$$;

-- SOURCE: webmail/export_worker.sql
CREATE OR REPLACE FUNCTION public.webmail_export_worker(p_action text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 j mail.webmail_exports; tid uuid; token uuid; object_path text; batch jsonb;
 failed_reason text; v_counts jsonb; complete_state text; deadline timestamptz;
BEGIN
 PERFORM public.require_service_role();
 IF p_action='sweep' THEN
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

-- SOURCE: emails/email_reporting.sql
CREATE OR REPLACE FUNCTION public.get_email_delivery_page(p_occasion bigint,p_before bigint DEFAULT NULL,p_limit integer DEFAULT 30,p_order bigint DEFAULT NULL,p_kind text DEFAULT NULL,p_state text DEFAULT NULL,p_organization bigint DEFAULT NULL,p_user uuid DEFAULT NULL,p_since timestamptz DEFAULT NULL,p_orders_only boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_result jsonb;v_org bigint;
BEGIN
 v_org:=coalesce(p_organization,(SELECT organization FROM public.occasions WHERE id=p_occasion));
 IF NOT coalesce(public.email_report_allowed(v_org,p_occasion,p_user),false) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'invalid_page_limit'; END IF;
 IF p_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND occasion=p_occasion) THEN RAISE EXCEPTION 'email_scope_mismatch'; END IF;
 SELECT coalesce(jsonb_agg(x ORDER BY id DESC),'[]') INTO v_result FROM (
 SELECT id,message_id,message_kind,public.email_delivery_projection_internal(m) delivery,
 public.is_customer_change_email_internal(m) customer_change,recipient,order_id,(SELECT o.order_symbol FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion WHERE o.id=m.order_id AND oc.organization=m.organization AND o.occasion=m.occasion) order_symbol,created_at,accepted_at,delivered_at,bounced_at,complained_at,opened_at,clicked_at,
 public.email_reporting_state(m) state,tracking_policy,post_action_state,last_error FROM public.email_messages m
 WHERE organization=v_org AND message_kind NOT IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter','webmail') AND (p_occasion IS NULL OR occasion=p_occasion OR (p_user IS NOT NULL AND occasion IS NULL))
 AND (NOT public.is_customer_change_email_internal(m) OR EXISTS (
  SELECT 1 FROM eshop.orders o WHERE o.id=m.order_id AND o.occasion=m.occasion AND public.can_read_orders(o.occasion)
 ) OR (m.order_id IS NULL AND public.can_read_orders(m.occasion)))
 AND (p_user IS NULL OR recipient_user=p_user) AND (p_since IS NULL OR created_at>=p_since) AND (p_before IS NULL OR id<p_before) AND (p_order IS NULL OR order_id=p_order)
 AND (m.message_kind NOT IN ('sale_opening_confirmation','sale_opening_opened') OR public.can_read_sale_opening_subscribers(m.occasion))
 AND (NOT coalesce(p_orders_only,false) OR order_id IS NOT NULL)
 AND (p_kind IS NULL OR message_kind=p_kind) AND (p_state IS NULL OR public.email_reporting_state(m)=p_state)
 ORDER BY id DESC LIMIT p_limit) x;
 RETURN v_result;
END $$;
CREATE OR REPLACE FUNCTION public.get_email_delivery_detail(p_message uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE m public.email_messages;
BEGIN
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter','webmail') THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF m.message_id IS NULL THEN RAISE EXCEPTION 'email_detail_not_available'; END IF;
 IF NOT (CASE WHEN m.message_kind IN ('sale_opening_confirmation','sale_opening_opened') THEN public.can_read_sale_opening_subscribers(m.occasion) ELSE coalesce(public.email_report_allowed(m.organization,m.occasion),false) END) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF public.is_customer_change_email_internal(m) AND (
  public.can_read_orders(m.occasion) IS DISTINCT FROM true OR (m.order_id IS NOT NULL AND NOT EXISTS (
   SELECT 1 FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion
   WHERE o.id=m.order_id AND o.occasion=m.occasion AND oc.organization=m.organization
  ))) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN public.email_delivery_detail_internal(m);
END $$;

-- SOURCE: webmail/transport.sql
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

-- SOURCE: webmail/classification.sql
CREATE OR REPLACE FUNCTION public.webmail_settle_classification_internal(org bigint,box uuid,fingerprint text,decision jsonb)
RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE billed_month date; tokens integer; output_count integer; elapsed integer; apply_verdict boolean;
 failure_code text; provider_id text; charged boolean; result text:=decision->>'outcome';
BEGIN
 IF result IS NULL OR result NOT IN ('spam','keep','error') THEN RETURN false; END IF;
 IF result='keep' AND decision->>'verdict'='suspicious' AND decision->>'promptVersion' IN ('mail-spam-v2','mail-spam-v3') THEN
  result:='suspicious';
 END IF;
 IF decision->>'model'='clef-flash' AND decision->>'tokens' ~ '^[1-9][0-9]{0,4}$' THEN
  tokens:=(decision->>'tokens')::integer;
  IF tokens>24576 THEN tokens:=NULL; END IF;
 END IF;
 charged:=tokens IS NOT NULL;
 IF NOT charged AND result<>'error' THEN RETURN false; END IF;
 IF decision->>'outputTokens' ~ '^[0-9]{1,5}$' AND charged THEN
  output_count:=(decision->>'outputTokens')::integer;
  IF output_count>24576 THEN output_count:=NULL; END IF;
 END IF;
 IF decision->>'latencyMs' ~ '^[0-9]{1,8}$' THEN elapsed:=(decision->>'latencyMs')::integer; END IF;
 IF decision->>'requestSource'='provider' AND decision->>'requestId' ~ '^[a-zA-Z0-9._:-]{1,128}$'
  THEN provider_id:=decision->>'requestId'; END IF;
 IF result='error' THEN
  failure_code:=CASE WHEN decision->>'error' IN ('allocation','plan','provider','timeout','rate_limit','invalid')
   THEN decision->>'error' ELSE 'invalid' END;
 END IF;
 -- No content, scores or raw provider diagnostics are retained. The durable
 -- attempt UUID remains the correlation key when the provider supplies none.
 UPDATE billing.webmail_ai_attempts SET finished_at=clock_timestamp(),outcome=result,failure=failure_code,
  input_tokens=tokens,output_tokens=output_count,latency_ms=elapsed,provider_request_id=provider_id,
  prompt_version=CASE WHEN decision->>'promptVersion' IN ('mail-spam-v2','mail-spam-v3') THEN decision->>'promptVersion' ELSE prompt_version END
 WHERE organization=org AND mailbox=box AND digest=fingerprint AND finished_at IS NULL
 RETURNING period INTO billed_month;
 IF NOT FOUND THEN RETURN false; END IF;
 apply_verdict:=result IN ('spam','suspicious') AND EXISTS(SELECT 1 FROM mail.webmail_settings
  WHERE organization=org AND enabled AND spam_enabled);
 UPDATE billing.webmail_ai_months SET
  reserved_nanos=reserved_nanos-CASE WHEN charged THEN 24576*38 ELSE 0 END,
  spent_nanos=spent_nanos+coalesce(tokens,0)*38,
  completed=completed+(result<>'error')::int,spam=spam+(apply_verdict AND result='spam')::int,
  failures=failures+(result='error')::int,last_failure=coalesce(failure_code,last_failure),
  last_failure_at=CASE WHEN result='error' THEN clock_timestamp() ELSE last_failure_at END,
  input_tokens=input_tokens+coalesce(tokens,0),
  output_tokens=CASE WHEN output_count IS NULL THEN output_tokens ELSE coalesce(output_tokens,0)+output_count END,
  latency_sum_ms=latency_sum_ms+coalesce(elapsed,0),latency_samples=latency_samples+(elapsed IS NOT NULL)::int
 WHERE organization=org AND period=billed_month;
 RETURN apply_verdict;
END $$;
