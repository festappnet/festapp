-- Search across the mailboxes readable within an organization without changing private message state.

-- SOURCE: webmail/search.sql
CREATE OR REPLACE FUNCTION public.webmail_search_headers_internal(p_content jsonb)
RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path=public,extensions AS $$
 SELECT public.f_unaccent(concat_ws(' ',p_content->>'subject',p_content->>'from',
  p_content->>'replyTo',p_content->>'to',p_content->>'cc',
  (SELECT string_agg(file->>'name',' ' ORDER BY ordinal)
   FROM jsonb_array_elements(p_content->'attachments') WITH ORDINALITY AS files(file,ordinal))));
$$;
REVOKE ALL ON FUNCTION public.webmail_search_headers_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_search_vector_internal(p_content jsonb)
RETURNS tsvector LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path=public,extensions AS $$
 SELECT setweight(to_tsvector('simple',public.f_unaccent(left(coalesce(p_content->>'subject',''),2048))),'A')
  ||setweight(to_tsvector('simple',left(public.webmail_search_headers_internal(p_content-'subject'),16384)),'B')
  ||setweight(to_tsvector('simple',public.f_unaccent(left(coalesce(p_content->>'text',''),120000))),'D');
$$;
REVOKE ALL ON FUNCTION public.webmail_search_vector_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE INDEX IF NOT EXISTS webmail_message_search_headers_trgm ON mail.webmail_items
 USING gin (public.webmail_search_headers_internal(content) extensions.gin_trgm_ops)
 WHERE deleted_at IS NULL AND kind<>'draft' AND folder NOT IN ('trash','spam','drafts');
CREATE INDEX IF NOT EXISTS webmail_message_search_vector ON mail.webmail_items
 USING gin (public.webmail_search_vector_internal(content))
 WHERE deleted_at IS NULL AND kind<>'draft' AND folder NOT IN ('trash','spam','drafts');

CREATE OR REPLACE FUNCTION public.webmail_search_mailboxes_internal(p_organization bigint,p_actor uuid,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE
 v_query text:=public.f_unaccent(btrim(p_data->>'query'));
 v_mailbox uuid:=(p_data->>'mailboxId')::uuid;
 v_limit integer:=coalesce((p_data->>'limit')::int,50);
 v_offset integer:=coalesce((p_data->>'offset')::int,0);
 v_after timestamptz:=(p_data->>'after')::timestamptz;
 v_before timestamptz:=(p_data->>'before')::timestamptz;
 v_pattern text;
 v_full tsquery;
 v_prefix tsquery:=''::tsquery;
BEGIN
 IF p_organization IS NULL OR v_query IS NULL OR length(v_query) NOT BETWEEN 1 AND 160
    OR v_limit NOT BETWEEN 1 AND 101 OR v_offset<0 THEN
  RAISE EXCEPTION 'webmail_invalid_request';
 END IF;
 v_pattern:='%'||replace(replace(replace(v_query,chr(92),chr(92)||chr(92)),'%',chr(92)||'%'),'_',chr(92)||'_')||'%';
 v_full:=websearch_to_tsquery('simple',v_query);
 -- Build prefixes only from plain alphanumeric tokens. Keep punctuation and quoted phrases literal in headers.
 IF v_query ~ '^[[:alnum:][:space:]]+$' THEN
  SELECT coalesce(to_tsquery('simple',string_agg(quote_literal(token[1])||CASE WHEN length(token[1])>1 THEN ':*' ELSE '' END,' & ' ORDER BY ordinal)),''::tsquery)
  INTO v_prefix FROM regexp_matches(v_query,'[[:alnum:]]+','g') WITH ORDINALITY AS terms(token,ordinal);
 END IF;
 RETURN (
  WITH accessible AS MATERIALIZED (
   SELECT b.id,s.history_cutoff FROM mail.webmail_members m JOIN mail.webmail_boxes b ON b.id=m.mailbox
   JOIN mail.webmail_settings s ON s.organization=b.organization
   WHERE m.actor=p_actor AND b.organization=p_organization AND (v_mailbox IS NULL OR b.id=v_mailbox)
    AND public.can_read_webmail(b.id,p_actor)
  ), page AS MATERIALIZED (
   SELECT x AS item,x.changed_at,x.id,x.mailbox,
    (b.history_cutoff IS NULL OR x.changed_at>=b.history_cutoff) AS current_edition,
    CASE
     WHEN v_query IN (public.f_unaccent(x.content->>'subject'),public.f_unaccent(x.content->>'from')) THEN 3
     WHEN public.f_unaccent(x.content->>'subject') LIKE v_pattern THEN 2
     WHEN public.webmail_search_headers_internal(x.content) LIKE v_pattern THEN 1 ELSE 0
    END AS header_rank,
    greatest(ts_rank_cd(public.webmail_search_vector_internal(x.content),v_full),
     ts_rank_cd(public.webmail_search_vector_internal(x.content),v_prefix)) AS text_rank
   FROM accessible b JOIN mail.webmail_items x ON x.mailbox=b.id
   LEFT JOIN mail.webmail_flags f ON f.mailbox=x.mailbox AND f.item=x.id AND f.actor=p_actor
   WHERE x.deleted_at IS NULL AND x.kind<>'draft' AND x.folder NOT IN ('trash','spam','drafts')
    AND (public.webmail_search_headers_internal(x.content) LIKE v_pattern
      OR public.webmail_search_vector_internal(x.content) @@ v_full
      OR public.webmail_search_vector_internal(x.content) @@ v_prefix)
    AND (v_after IS NULL OR x.changed_at>=v_after) AND (v_before IS NULL OR x.changed_at<v_before)
    AND (p_data->'unread' IS DISTINCT FROM 'true'::jsonb
      OR NOT coalesce(f.seen,(x.content->>'initialRead')::boolean,x.kind<>'received'))
    AND (p_data->'hasAttachments' IS DISTINCT FROM 'true'::jsonb OR jsonb_array_length(x.content->'attachments')>0)
    AND (x.folder<>'outbox' OR public.webmail_item_internal(x,p_actor)->>'folder'='sent')
   ORDER BY current_edition DESC,header_rank DESC,text_rank DESC,x.changed_at DESC,x.id,x.mailbox LIMIT v_limit OFFSET v_offset
  )
  SELECT coalesce(jsonb_agg(
    (public.webmail_item_internal(p.item,p_actor)-'html'-'bcc'-'delivery')
    ||jsonb_build_object('bcc','[]'::jsonb,'text',left((p.item).content->>'text',160))
    ORDER BY p.current_edition DESC,p.header_rank DESC,p.text_rank DESC,p.changed_at DESC,p.id,p.mailbox),'[]'::jsonb) FROM page p
 );
END $$;
REVOKE ALL ON FUNCTION public.webmail_search_mailboxes_internal(bigint,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: webmail/rpc.sql
CREATE OR REPLACE FUNCTION public.webmail(p_action text,p_data jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 who uuid:=auth.uid(); box uuid:=(p_data->>'mailboxId')::uuid; b mail.webmail_boxes;
 item_id uuid; i mail.webmail_items; result jsonb; attachment jsonb; files jsonb; payload jsonb;
 expected integer; reply_id uuid; thread uuid; ids uuid[]; new_folder text:=p_data->>'folder';
 file_id uuid; assurance text; contact_query text; history_boundary timestamptz;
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
   'trashRetentionDays',coalesce(s.trash_retention_days,30),'mailboxQuotaBytes',coalesce(s.mailbox_quota_bytes,1073741824),
   'historyCutoff',s.history_cutoff,'mobileIos',coalesce(s.mobile_ios,false),'mobileAndroid',coalesce(s.mobile_android,false)) ORDER BY o.id)
   FROM public.organizations o LEFT JOIN mail.webmail_settings s ON s.organization=o.id
   WHERE public.can_manage_organization_settings(o.id) OR EXISTS(SELECT 1 FROM mail.webmail_boxes x
    WHERE x.organization=o.id AND public.can_read_webmail(x.id,who))),'[]'),
   'mailboxes',coalesce((SELECT jsonb_agg(public.webmail_box_internal(x,who) ORDER BY x.name,x.id)
    FROM mail.webmail_boxes x JOIN mail.webmail_members m ON m.mailbox=x.id AND m.actor=who
    WHERE public.can_read_webmail(x.id,who)),'[]'));
 END IF;
 IF p_action='search_mailboxes' THEN
  RETURN public.webmail_search_mailboxes_internal((p_data->>'organization')::bigint,who,p_data);
 END IF;
 IF p_action IN ('admin','configure','domain','mailbox','member','organization_users','user_mailboxes') THEN
  RETURN public.webmail_admin_internal(p_action,p_data);
 END IF;
 IF NOT public.can_read_webmail(box,who) THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
 IF p_action='recipient_suggestions' THEN
  SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box;
  IF NOT public.can_send_webmail(box,who,NULL) THEN RAISE insufficient_privilege USING MESSAGE='webmail_send_denied'; END IF;
  contact_query:=lower(btrim(p_data->>'query'));
  IF contact_query IS NULL OR length(contact_query) NOT BETWEEN 2 AND 80 THEN RETURN '[]'::jsonb; END IF;
  RETURN public.webmail_recipient_suggestions_internal(box,b.organization,contact_query);
 END IF;
 -- Serialize authorization changes with writes, including toggling an organization off.
 IF p_action NOT IN ('list','list_snapshot','get','thread','attachment_scope') THEN
  PERFORM 1 FROM mail.webmail_settings s JOIN mail.webmail_boxes x ON x.organization=s.organization
   WHERE x.id=box FOR SHARE OF s;
  PERFORM 1 FROM mail.webmail_members WHERE mailbox=box AND actor=who FOR SHARE;
  IF NOT public.can_read_webmail(box,who) THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
 END IF;
 SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box;
 IF p_action IN ('list','list_snapshot','thread') THEN
  SELECT s.history_cutoff INTO history_boundary FROM mail.webmail_settings s WHERE s.organization=b.organization;
  -- Materialize just the requested page. The unread aggregate shares its MVCC snapshot
  -- but is independent of page, folder and filters. Never project full mail for counts.
  WITH page AS (
   SELECT x.id,x.changed_at,public.webmail_item_internal(x,who) item FROM mail.webmail_items x
   WHERE x.mailbox=box AND x.deleted_at IS NULL AND (p_action<>'thread' OR x.thread_id=(p_data->>'threadId')::uuid)
    AND (p_action='thread' OR
     CASE
     WHEN p_data->'allMail'='true' OR p_data->'olderMail'='true' THEN
      (p_data->'olderMail' IS DISTINCT FROM 'true'::jsonb OR x.changed_at<history_boundary)
      AND x.folder NOT IN ('trash','spam','drafts')
      AND (x.folder<>'outbox' OR public.webmail_item_internal(x,who)->>'folder'='sent')
     WHEN new_folder='inbox' THEN x.folder IN ('inbox','archive') AND public.webmail_inbox_item(history_boundary,x)
     ELSE new_folder IS NULL OR public.webmail_item_internal(x,who)->>'folder'=new_folder END)
    AND (nullif(p_data->>'query','') IS NULL OR strpos(lower((x.content-'html')::text),lower(p_data->>'query'))>0)
    AND (p_data->>'after' IS NULL OR x.changed_at>=(p_data->>'after')::timestamptz)
    AND (p_data->>'before' IS NULL OR x.changed_at<(p_data->>'before')::timestamptz)
    AND (NOT coalesce((p_data->>'unread')::boolean,false) OR public.webmail_item_internal(x,who)->'read'='false')
    AND (NOT coalesce((p_data->>'hasAttachments')::boolean,false) OR jsonb_array_length(x.content->'attachments')>0)
   ORDER BY x.changed_at DESC,x.id LIMIT greatest(1,least(coalesce((p_data->>'limit')::int,200),500))
    OFFSET greatest(0,(p_data->>'offset')::int)
  ), messages AS (
   SELECT coalesce(jsonb_agg(v.item ORDER BY v.changed_at DESC,v.id),'[]') AS items FROM page v
  )
  SELECT CASE WHEN p_action<>'list_snapshot' THEN messages.items ELSE
   jsonb_build_object('rows',messages.items,'inboxUnread',(
    SELECT jsonb_agg(jsonb_build_object('mailboxId',counts.mailbox,'count',counts.unread) ORDER BY counts.mailbox)
    FROM (
     SELECT m.mailbox,count(x.id) FILTER (
       WHERE NOT coalesce(f.seen,(x.content->>'initialRead')::boolean,x.kind<>'received')
     ) AS unread
     FROM mail.webmail_members m JOIN mail.webmail_boxes other ON other.id=m.mailbox
     LEFT JOIN mail.webmail_items x ON x.mailbox=m.mailbox AND x.folder IN ('inbox','archive') AND x.deleted_at IS NULL
      AND public.webmail_inbox_item(history_boundary,x)
     LEFT JOIN mail.webmail_flags f ON f.mailbox=x.mailbox AND f.item=x.id AND f.actor=who
     WHERE other.organization=b.organization AND m.actor=who AND public.can_read_webmail(m.mailbox,who)
     GROUP BY m.mailbox
    ) counts
   )) END INTO result FROM messages
  WHERE public.can_read_webmail(box,who);
  IF NOT FOUND THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
  RETURN result;
 ELSIF p_action='empty_trash' THEN
  IF NOT public.can_manage_webmail(box,who) THEN RAISE EXCEPTION 'webmail_manage_denied'; END IF;
  UPDATE mail.webmail_items SET deleted_at=clock_timestamp() WHERE mailbox=box AND folder='trash' AND deleted_at IS NULL;
  GET DIAGNOSTICS expected=ROW_COUNT;
  INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(b.organization,who,'empty_trash',box,expected::text);
  RETURN jsonb_build_object('ok',true,'count',expected);
 ELSIF p_action='settings' THEN
  IF p_data ?| ARRAY['folders','labels','vacation','rules'] THEN
   IF NOT public.can_manage_webmail(box,who) THEN RAISE EXCEPTION 'webmail_manage_denied'; END IF;
   IF EXISTS(SELECT 1 FROM jsonb_array_elements_text(p_data->'folders') WHERE value IN
     ('inbox','archive','trash','spam','sent','drafts','outbox','starred')) OR jsonb_array_length(p_data->'rules')>100 OR length(p_data->>'vacation')>16000 OR
    EXISTS(SELECT 1 FROM jsonb_array_elements_text(coalesce(p_data->'folders','[]')||coalesce(p_data->'labels','[]'))
      WHERE value IS NULL OR length(value) NOT BETWEEN 1 AND 120) THEN RAISE EXCEPTION 'webmail_invalid_settings'; END IF;
   UPDATE mail.webmail_boxes SET
    folders=CASE WHEN p_data ? 'folders' THEN ARRAY(SELECT jsonb_array_elements_text(p_data->'folders')) ELSE folders END,
    labels=CASE WHEN p_data ? 'labels' THEN ARRAY(SELECT jsonb_array_elements_text(p_data->'labels')) ELSE labels END,
    rules=coalesce(p_data->'rules',rules),vacation=coalesce(p_data->>'vacation',vacation),
    vacation_actor=CASE WHEN p_data ? 'vacation' THEN who ELSE vacation_actor END WHERE id=box RETURNING * INTO b;
   INSERT INTO mail.webmail_audit(organization,actor,action,mailbox) VALUES(b.organization,who,'settings',box);
  END IF;
  UPDATE mail.webmail_members SET notify=coalesce((p_data->>'notify')::boolean,notify),
   signature=coalesce(p_data->>'signature',signature) WHERE mailbox=box AND actor=who;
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
   RETURN jsonb_build_object('ok',true,'key',i.raw_key,'name',i.id||'.eml','type','message/rfc822',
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
  IF p_data ?| ARRAY['read','starred'] THEN
   INSERT INTO mail.webmail_flags AS existing_flags(mailbox,item,actor,seen,starred)
    SELECT box,x.id,who,coalesce((p_data->>'read')::boolean,(x.content->>'initialRead')::boolean,x.kind<>'received'),coalesce((p_data->>'starred')::boolean,(x.content->>'initialStarred')::boolean,false)
    FROM mail.webmail_items x WHERE x.mailbox=box AND x.id=ANY(ids)
    ON CONFLICT(mailbox,item,actor) DO UPDATE SET seen=coalesce((p_data->>'read')::boolean,existing_flags.seen),
     starred=coalesce((p_data->>'starred')::boolean,existing_flags.starred);
  END IF;
  IF p_data ?| ARRAY['folder','labels'] THEN
   IF new_folder IS NOT NULL AND EXISTS (SELECT 1 FROM mail.webmail_items x WHERE x.mailbox=box AND x.id=ANY(ids)
     AND ((x.kind='draft' AND (x.author<>who OR (new_folder NOT IN ('drafts','trash') AND NOT (x.folder='trash' AND new_folder='inbox'))))
       OR (x.kind<>'draft' AND new_folder='drafts') OR (x.kind<>'outgoing' AND new_folder='sent')
       OR (x.kind='outgoing' AND public.webmail_item_internal(x,who)->>'folder'='outbox')))
   THEN RAISE EXCEPTION 'webmail_invalid_move'; END IF;
   UPDATE mail.webmail_items SET folder=CASE WHEN kind='draft' AND new_folder='inbox' THEN 'drafts' ELSE coalesce(new_folder,folder) END,
    trashed_at=CASE WHEN new_folder IS NULL THEN trashed_at WHEN new_folder='trash' THEN coalesce(trashed_at,clock_timestamp()) END,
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
  RETURN public.webmail_item_internal(i,who);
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
   AND q.message_id=d.queue_id AND q.workflow_state IN ('pending','blocked','retry_wait');
  IF NOT FOUND OR expected<>(SELECT count(*) FROM mail.webmail_deliveries d JOIN public.email_messages q ON q.message_id=d.queue_id
   WHERE d.mailbox=box AND d.item=item_id AND d.revision=i.revision AND q.last_error='webmail_cancelled')
  THEN RAISE EXCEPTION 'webmail_already_claimed'; END IF;
  UPDATE mail.webmail_items SET kind='draft',folder='drafts',revision=revision+1,send_at=NULL,changed_at=clock_timestamp()
   WHERE mailbox=box AND id=item_id RETURNING * INTO i;
  INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(b.organization,who,'cancel',box,item_id::text);
 END IF;
 RETURN public.webmail_item_internal(i,who);
END $$;
REVOKE ALL ON FUNCTION public.webmail(text,jsonb) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.webmail(text,jsonb) TO authenticated;
