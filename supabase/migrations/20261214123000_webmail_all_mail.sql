-- Combine active and historical mail with an optional organization-level edition boundary.

ALTER TABLE mail.webmail_settings ADD COLUMN history_cutoff timestamptz CHECK(isfinite(history_cutoff));
ALTER TABLE mail.webmail_items ADD COLUMN workspace_folder_changed boolean NOT NULL DEFAULT false;

-- SOURCE: webmail/projections.sql
CREATE OR REPLACE FUNCTION public.webmail_box_internal(b mail.webmail_boxes,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',b.id,'organization',b.organization,'name',b.name,'usedBytes',b.used_bytes,
  'address',(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND is_primary),
  'hasImportedHistory',EXISTS(SELECT 1 FROM mail.webmail_workspace_imports r WHERE r.mailbox=b.id),
  'aliases',ARRAY(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND NOT is_primary ORDER BY address),
  'sendAs',ARRAY(SELECT address FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(domain)
   WHERE mailbox=b.id AND address=ANY(m.send_as) AND d.send ORDER BY is_primary DESC,address),
  'notify',m.notify,'signature',m.signature,'manage',m.manage,'labels',b.labels,'folders',b.folders,
  'rules',b.rules,'vacation',b.vacation)
 FROM mail.webmail_members m WHERE m.actor=p_actor AND m.mailbox=b.id AND public.can_read_webmail(b.id,p_actor);
$$;
CREATE OR REPLACE FUNCTION public.webmail_inbox_item(p_cutoff timestamptz, i mail.webmail_items)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT (p_cutoff IS NULL OR i.changed_at>=p_cutoff) AND
  (i.folder='inbox' OR (p_cutoff IS NOT NULL AND i.folder='archive' AND i.kind='received'
   AND i.content->'archivedSource'='true' AND NOT i.workspace_folder_changed
   AND NOT coalesce(i.content->'gmailLabels' ? 'Google Skupiny: čeká na moderaci',false)));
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
 SELECT i.content||jsonb_build_object('id',i.id,'mailboxId',i.mailbox,'threadId',i.thread_id,
  'author',CASE WHEN i.author IS NOT NULL THEN coalesce((
    SELECT nullif(btrim(concat_ws(' ',u.name,u.surname)),'') FROM public.user_info u
    JOIN mail.webmail_boxes b ON b.organization=u.organization WHERE b.id=i.mailbox AND u.id=i.author),i.author::text) END,
  'folder',CASE WHEN i.folder='outbox' AND s.status IN ('sent','delivered','partial','bounced') THEN 'sent' ELSE i.folder END,
  'labels',i.labels,'read',coalesce(f.seen,(i.content->>'initialRead')::boolean,i.kind<>'received'),'starred',coalesce(f.starred,(i.content->>'initialStarred')::boolean,false),
  'date',i.changed_at,'revision',i.revision,'replyToId',i.reply_to_id,'sendAt',i.send_at,
  'status',CASE WHEN i.kind='outgoing' THEN s.status WHEN i.content->'archivedSource'='true' THEN 'imported' ELSE i.kind END,'delivery',s.recipients)
 FROM summary s LEFT JOIN mail.webmail_flags f ON f.mailbox=i.mailbox AND f.item=i.id AND f.actor=p_actor;
$$;
REVOKE ALL ON FUNCTION public.webmail_box_internal(mail.webmail_boxes,uuid),
 public.webmail_inbox_item(timestamptz,mail.webmail_items),
 public.webmail_item_internal(mail.webmail_items,uuid) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: webmail/manage.sql
CREATE OR REPLACE FUNCTION public.webmail_admin_internal(p_action text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE org bigint:=(p_data->>'organization')::bigint; box uuid:=(p_data->>'mailboxId')::uuid;
 actor_id uuid:=nullif(p_data->>'userId','')::uuid;
 login_email text:=lower(btrim(p_data->>'email')); matches uuid[];
 address_list text[]; result jsonb:='{"ok":true}';
BEGIN
 IF public.can_manage_organization_settings(org) IS NOT TRUE THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
 IF p_action='organization_users' THEN
  RETURN public.webmail_organization_users_internal(org,p_data->>'query',(p_data->>'limit')::integer,(p_data->>'offset')::integer);
 END IF;
 IF p_action='admin' THEN
  RETURN jsonb_build_object('domains',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'domain',d.domain,'receive',d.receive,'send',d.send) ORDER BY d.domain)
   FROM mail.webmail_domains d WHERE d.organization=org),'[]'),
   'mailboxes',coalesce((SELECT jsonb_agg(jsonb_build_object('id',b.id,'name',b.name,
    'address',(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND is_primary),
    'aliases',ARRAY(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND NOT is_primary),
    'members',coalesce((SELECT jsonb_agg(jsonb_build_object('userId',m.actor,'manage',m.manage,
     'email',(SELECT u.email_readonly FROM public.user_info u JOIN auth.users a ON a.id=u.id
       WHERE u.id=m.actor AND u.organization=org AND a.deleted_at IS NULL
       AND lower(a.email)=org::text||'+'||lower(btrim(u.email_readonly))),
     'sendAs',m.send_as)) FROM mail.webmail_members m WHERE m.mailbox=b.id),'[]')) ORDER BY b.name)
    FROM mail.webmail_boxes b WHERE b.organization=org),'[]'));
 END IF;
 INSERT INTO mail.webmail_settings(organization) VALUES(org) ON CONFLICT DO NOTHING;
 PERFORM 1 FROM mail.webmail_settings WHERE organization=org FOR UPDATE;
 IF p_action='user_mailboxes' THEN
  IF public.can_manage_organization_settings(org) IS NOT TRUE THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
  RETURN public.webmail_set_user_mailboxes_internal(org,actor_id,p_data->'grants',p_data->>'expectedRevision');
 END IF;
 IF p_action='configure' THEN
  UPDATE mail.webmail_settings SET enabled=coalesce((p_data->>'enabled')::boolean,enabled),
   history_cutoff=CASE WHEN p_data ? 'historyCutoff' THEN (p_data->>'historyCutoff')::timestamptz ELSE history_cutoff END,
   receive=coalesce((p_data->>'receive')::boolean,receive),mobile_ios=coalesce((p_data->>'mobileIos')::boolean,mobile_ios),
   trash_retention_days=coalesce((p_data->>'trashRetentionDays')::int,trash_retention_days),
   mailbox_quota_bytes=coalesce((p_data->>'mailboxQuotaBytes')::bigint,mailbox_quota_bytes),
   mobile_android=coalesce((p_data->>'mobileAndroid')::boolean,mobile_android) WHERE organization=org;
  IF (p_data->>'enabled')::boolean IS FALSE THEN
   -- Sending/unknown attempts must finish or reconcile under the normal SES fence.
   UPDATE public.email_attempts a SET state='cancelled',finished_at=clock_timestamp(),error_code='webmail_disabled'
    FROM public.email_messages q WHERE q.organization=org AND q.message_kind='webmail'
    AND q.message_id=a.message_id AND q.lease_token=a.lease_token AND q.workflow_state='preparing' AND a.state='preparing';
   UPDATE public.email_messages SET workflow_state='blocked',last_error='webmail_review_required',
    lease_token=NULL,lease_until=NULL WHERE organization=org AND message_kind='webmail'
    AND workflow_state IN ('pending','retry_wait','preparing');
  END IF;
 ELSIF p_action='domain' THEN
  -- Request only. A trusted operator enables each direction after DNS/SES verification.
  INSERT INTO mail.webmail_domains(domain,organization) VALUES(lower(btrim(p_data->>'domain')),org);
 ELSIF p_action='mailbox' THEN
  box:=(p_data->>'id')::uuid;
  IF box IS NULL THEN
   INSERT INTO mail.webmail_boxes(organization,name) VALUES(org,p_data->>'name') RETURNING id INTO box;
  ELSE
   UPDATE mail.webmail_boxes SET name=p_data->>'name' WHERE id=box AND organization=org;
   IF NOT FOUND THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
   DELETE FROM mail.webmail_addresses WHERE mailbox=box;
  END IF;
  address_list:=ARRAY[lower(btrim(p_data->>'address'))]||ARRAY(SELECT lower(btrim(value)) FROM jsonb_array_elements_text(p_data->'aliases'));
  INSERT INTO mail.webmail_addresses(address,mailbox,organization,is_primary)
   SELECT a,box,org,idx=1 FROM unnest(address_list) WITH ORDINALITY AS t(a,idx);
  UPDATE mail.webmail_members SET send_as=ARRAY(SELECT a FROM unnest(send_as) a WHERE a=ANY(address_list)) WHERE mailbox=box;
  result:=jsonb_build_object('id',box);
 ELSIF p_action='member' THEN
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_boxes WHERE id=box AND organization=org) THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
  -- Resolve only the tenant's exact sign-in identity. Delivery aliases and
  -- similarly spelled Gmail addresses do not identify a mailbox principal.
  IF p_data ? 'email' THEN
   IF coalesce(login_email,'') !~ '^[^@[:space:]]+@[^@[:space:]]+$'
      OR octet_length(org::text||'+'||login_email)>254 THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
   SELECT array_agg(u.id) INTO matches FROM public.user_info u
    WHERE u.organization=org AND lower(btrim(u.email_readonly))=login_email;
   IF coalesce(cardinality(matches),0)<>1 OR (actor_id IS NOT NULL AND actor_id<>matches[1]) OR
    NOT EXISTS(SELECT 1 FROM auth.users a WHERE a.id=matches[1] AND a.email=public.format_auth_email(org,login_email)
     AND a.deleted_at IS NULL AND NOT a.is_anonymous) THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
   actor_id:=matches[1];
  END IF;
  IF actor_id IS NULL THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
  result:=jsonb_build_object('ok',true,'userId',actor_id);
  IF (p_data->>'remove')::boolean THEN
   DELETE FROM mail.webmail_members WHERE actor=actor_id AND mailbox=box;
  ELSE
   address_list:=ARRAY(SELECT DISTINCT lower(value) FROM jsonb_array_elements_text(p_data->'sendAs'));
   IF NOT public.webmail_organization_member_internal(org,actor_id)
    OR EXISTS(SELECT unnest(address_list) EXCEPT SELECT address FROM mail.webmail_addresses WHERE mailbox=box)
   THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
   INSERT INTO mail.webmail_members(mailbox,actor,manage,send_as)
    VALUES(box,actor_id,coalesce((p_data->>'manage')::boolean,false),address_list)
    ON CONFLICT(mailbox,actor) DO UPDATE SET manage=excluded.manage,send_as=excluded.send_as;
  END IF;
 ELSE RAISE EXCEPTION 'webmail_invalid_action'; END IF;
 INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(org,auth.uid(),p_action,box,
   CASE WHEN p_action='configure' THEN (p_data-'organization')::text ELSE coalesce(actor_id::text,p_data->>'domain',p_data->>'address') END);
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.webmail_admin_internal(text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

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
