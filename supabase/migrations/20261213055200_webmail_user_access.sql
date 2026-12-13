-- Search canonical organization users and replace mailbox grants with optimistic concurrency.

-- SOURCE: webmail/user_access.sql
-- Scope the directory before searching. A cross-organization membership
-- identifies a specific Auth UUID, never another profile with a similar email.
CREATE OR REPLACE FUNCTION public.webmail_organization_users_internal(
 p_organization bigint,p_query text,p_limit integer,p_offset integer,p_actor uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH candidates AS (
  SELECT u.id,btrim(concat_ws(' ',u.name,u.surname)) AS name,lower(btrim(u.email_readonly)) AS email
  FROM public.user_info u JOIN auth.users a ON a.id=u.id
  WHERE (p_actor IS NULL OR u.id=p_actor)
   AND (u.organization=p_organization OR EXISTS(SELECT 1 FROM public.organization_users ou
    WHERE ou.organization=p_organization AND ou."user"=u.id))
   AND public.webmail_organization_member_internal(p_organization,u.id)
   AND u.email_readonly IS NOT NULL AND a.email=u.organization::text||'+'||lower(btrim(u.email_readonly))
 ), page AS MATERIALIZED (
  SELECT * FROM candidates
  WHERE strpos(lower(name||' '||email||' '||id::text),lower(btrim(coalesce(p_query,''))))>0
  ORDER BY lower(name),email,id LIMIT greatest(1,least(coalesce(p_limit,50),100)) OFFSET greatest(0,p_offset)
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('userId',p.id,'name',p.name,'email',p.email,
    'mailboxes',access.grants,'revision',encode(extensions.digest(
      jsonb_build_array(p_organization,p.id,access.grants)::text,'sha256'),'hex'))
    ORDER BY lower(p.name),p.email,p.id),'[]')
 FROM page p CROSS JOIN LATERAL (
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',b.id,'name',b.name,'address',a.address,
    'manage',m.manage,'sendAs',ARRAY(SELECT addr FROM unnest(m.send_as) addr ORDER BY addr))
    ORDER BY b.name,b.id),'[]') AS grants
  FROM mail.webmail_members m JOIN mail.webmail_boxes b ON b.id=m.mailbox
  JOIN mail.webmail_addresses a ON a.mailbox=b.id AND a.is_primary
  WHERE m.actor=p.id AND b.organization=p_organization
 ) access;
$$;

-- Caller holds the same organization settings lock as the single-member and
-- mailbox editors. Validate a complete replacement before changing any grants.
CREATE OR REPLACE FUNCTION public.webmail_set_user_mailboxes_internal(
 p_organization bigint,p_actor uuid,p_grants jsonb,p_expected_revision text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE prior jsonb; current_row jsonb; requested uuid[]; entry jsonb; box uuid; addresses text[];
BEGIN
 IF p_actor IS NULL OR jsonb_typeof(p_grants) IS DISTINCT FROM 'array'
  THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
 PERFORM 1 FROM public.user_info WHERE id=p_actor FOR SHARE;
 PERFORM 1 FROM public.organization_users WHERE organization=p_organization AND "user"=p_actor FOR SHARE;
 prior:=public.webmail_organization_users_internal(p_organization,NULL,1,0,p_actor)->0;
 IF prior IS NULL THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
 IF prior->>'revision' IS DISTINCT FROM p_expected_revision THEN RAISE EXCEPTION 'webmail_revision_conflict'; END IF;
 requested:=ARRAY(SELECT DISTINCT (value->>'mailboxId')::uuid FROM jsonb_array_elements(p_grants));
 IF cardinality(requested)<>jsonb_array_length(p_grants)
  OR (SELECT count(*) FROM mail.webmail_boxes WHERE organization=p_organization AND id=ANY(requested))<>cardinality(requested)
 THEN RAISE EXCEPTION 'webmail_invalid_grants'; END IF;
 FOR entry IN SELECT value FROM jsonb_array_elements(p_grants) LOOP
  box:=(entry->>'mailboxId')::uuid;
  IF jsonb_typeof(entry->'manage') IS DISTINCT FROM 'boolean' OR jsonb_typeof(entry->'sendAs') IS DISTINCT FROM 'array'
   THEN RAISE EXCEPTION 'webmail_invalid_grants'; END IF;
  addresses:=ARRAY(SELECT DISTINCT lower(btrim(value)) FROM jsonb_array_elements_text(entry->'sendAs') ORDER BY 1);
  IF EXISTS(SELECT unnest(addresses) EXCEPT SELECT address FROM mail.webmail_addresses WHERE mailbox=box AND organization=p_organization)
   THEN RAISE EXCEPTION 'webmail_invalid_grants'; END IF;
  INSERT INTO mail.webmail_members AS m(mailbox,actor,manage,send_as)
   VALUES(box,p_actor,(entry->>'manage')::boolean,addresses)
   ON CONFLICT(mailbox,actor) DO UPDATE SET manage=excluded.manage,send_as=excluded.send_as
    WHERE (m.manage,m.send_as) IS DISTINCT FROM (excluded.manage,excluded.send_as);
 END LOOP;
 DELETE FROM mail.webmail_members m USING mail.webmail_boxes b
  WHERE m.actor=p_actor AND b.id=m.mailbox AND b.organization=p_organization AND NOT m.mailbox=ANY(requested);
 current_row:=public.webmail_organization_users_internal(p_organization,NULL,1,0,p_actor)->0;
 IF current_row IS NULL THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
 INSERT INTO mail.webmail_audit(organization,actor,action,target)
 VALUES(p_organization,auth.uid(),'user_mailboxes',jsonb_build_object(
   'userId',p_actor,'before',prior->'mailboxes','after',current_row->'mailboxes')::text);
 RETURN current_row;
END $$;
REVOKE ALL ON FUNCTION public.webmail_organization_users_internal(bigint,text,integer,integer,uuid),
 public.webmail_set_user_mailboxes_internal(bigint,uuid,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;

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
 file_id uuid; assurance text;
BEGIN
 IF p_action IS NULL OR who IS NULL OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR octet_length(p_data::text)>2400000
 THEN RAISE EXCEPTION 'webmail_invalid_request'; END IF;
 assurance:=public.get_account_assurance_v1();
 IF assurance IS DISTINCT FROM 'allowed' OR auth.jwt()->>'sub' IS DISTINCT FROM who::text
 THEN RAISE insufficient_privilege USING MESSAGE=coalesce(nullif(assurance,'allowed'),'invalid_session'); END IF;
 IF p_action='context' THEN
  RETURN jsonb_build_object('organizations',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'id',o.id,'name',o.title,'admin',public.can_manage_organization_settings(o.id),
   'enabled',coalesce(s.enabled,false),'receive',coalesce(s.receive,false),
   'trashRetentionDays',coalesce(s.trash_retention_days,30),'mailboxQuotaBytes',coalesce(s.mailbox_quota_bytes,1073741824),
   'mobileIos',coalesce(s.mobile_ios,false),'mobileAndroid',coalesce(s.mobile_android,false)) ORDER BY o.id)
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
 -- Serialize authorization changes with writes, including toggling an organization off.
 IF p_action NOT IN ('list','get','thread','attachment_scope') THEN
  PERFORM 1 FROM mail.webmail_settings s JOIN mail.webmail_boxes x ON x.organization=s.organization
   WHERE x.id=box FOR SHARE OF s;
  PERFORM 1 FROM mail.webmail_members WHERE mailbox=box AND actor=who FOR SHARE;
  IF NOT public.can_read_webmail(box,who) THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
 END IF;
 SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box;
 IF p_action IN ('list','thread') THEN
  SELECT coalesce(jsonb_agg(v.item ORDER BY v.changed_at DESC,v.id),'[]') INTO result FROM (
   SELECT x.id,x.changed_at,public.webmail_item_internal(x,who) item FROM mail.webmail_items x
   WHERE x.mailbox=box AND x.deleted_at IS NULL AND (p_action='list' OR x.thread_id=(p_data->>'threadId')::uuid)
    AND (p_action='thread' OR new_folder IS NULL OR public.webmail_item_internal(x,who)->>'folder'=new_folder)
    AND (nullif(p_data->>'query','') IS NULL OR strpos(lower((x.content-'html')::text),lower(p_data->>'query'))>0)
    AND (p_data->>'after' IS NULL OR x.changed_at>=(p_data->>'after')::timestamptz)
    AND (p_data->>'before' IS NULL OR x.changed_at<(p_data->>'before')::timestamptz)
    AND (NOT coalesce((p_data->>'unread')::boolean,false) OR public.webmail_item_internal(x,who)->'read'='false')
    AND (NOT coalesce((p_data->>'hasAttachments')::boolean,false) OR jsonb_array_length(x.content->'attachments')>0)
   ORDER BY x.changed_at DESC,x.id LIMIT greatest(1,least(coalesce((p_data->>'limit')::int,200),500))
    OFFSET greatest(0,(p_data->>'offset')::int)
  ) v;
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
 IF p_action NOT IN ('save','send','cancel') OR item_id IS NULL THEN RAISE EXCEPTION 'webmail_invalid_action'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(box::text||item_id,0));
 SELECT * INTO i FROM mail.webmail_items WHERE mailbox=box AND id=item_id FOR UPDATE;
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
