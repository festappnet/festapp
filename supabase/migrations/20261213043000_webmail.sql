-- Webmail is disabled by default. No tenant routing or delivery permissions are provisioned here.

-- SOURCE: webmail/schema.sql
-- The application data schema is private; only audited public RPCs expose mail.
-- The shared public.email_messages queue remains the sole outbound transport.
CREATE SCHEMA mail;
REVOKE USAGE,CREATE ON SCHEMA mail FROM PUBLIC,anon,authenticated,service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA mail REVOKE ALL ON TABLES FROM PUBLIC,anon,authenticated,service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA mail REVOKE ALL ON SEQUENCES FROM PUBLIC,anon,authenticated,service_role;

-- Private by default. Only the RPCs below expose data to clients or the transport.
CREATE TABLE mail.webmail_settings (
 organization bigint PRIMARY KEY REFERENCES public.organizations(id) ON DELETE CASCADE,
 trash_retention_days integer NOT NULL DEFAULT 30 CHECK(trash_retention_days BETWEEN 1 AND 3650),
 mailbox_quota_bytes bigint NOT NULL DEFAULT 1073741824 CHECK(mailbox_quota_bytes BETWEEN 1048576 AND 1099511627776),
 enabled boolean NOT NULL DEFAULT false, receive boolean NOT NULL DEFAULT false,
 mobile_ios boolean NOT NULL DEFAULT false, mobile_android boolean NOT NULL DEFAULT false
);
CREATE TABLE mail.webmail_domains (
 domain text PRIMARY KEY CHECK (length(domain)<=253 AND domain ~ '^[a-z0-9][a-z0-9-]*(\.[a-z0-9][a-z0-9-]*)+$'),
 organization bigint NOT NULL REFERENCES mail.webmail_settings ON DELETE CASCADE,
 receive boolean NOT NULL DEFAULT false, send boolean NOT NULL DEFAULT false,
 UNIQUE (organization,domain)
);
CREATE TABLE mail.webmail_boxes (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization bigint NOT NULL REFERENCES mail.webmail_settings ON DELETE CASCADE,
 name text NOT NULL CHECK (length(name) BETWEEN 1 AND 160),
 used_bytes bigint NOT NULL DEFAULT 0 CHECK(used_bytes>=0),
 folders text[] NOT NULL DEFAULT '{}', labels text[] NOT NULL DEFAULT '{}',
 rules jsonb NOT NULL DEFAULT '[]', vacation text NOT NULL DEFAULT '', vacation_actor uuid,
 UNIQUE (organization,id)
);
CREATE TABLE mail.webmail_addresses (
 address text PRIMARY KEY CHECK (length(address)<=254 AND address ~ '^[a-z0-9._%+-]+@[a-z0-9.-]+$'),
 domain text GENERATED ALWAYS AS (split_part(address,'@',2)) STORED,
 organization bigint NOT NULL, mailbox uuid NOT NULL, is_primary boolean NOT NULL,
 FOREIGN KEY(organization,domain) REFERENCES mail.webmail_domains(organization,domain),
 FOREIGN KEY(organization,mailbox) REFERENCES mail.webmail_boxes(organization,id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX webmail_primary ON mail.webmail_addresses(mailbox) WHERE is_primary;
CREATE INDEX webmail_aliases ON mail.webmail_addresses(mailbox);
CREATE TABLE mail.webmail_members (
 mailbox uuid NOT NULL REFERENCES mail.webmail_boxes ON DELETE CASCADE,
 actor uuid NOT NULL REFERENCES public.user_info(id) ON DELETE CASCADE,
 manage boolean NOT NULL DEFAULT false, send_as text[] NOT NULL DEFAULT '{}',
 notify boolean NOT NULL DEFAULT true, signature text NOT NULL DEFAULT '',
 PRIMARY KEY(mailbox,actor)
);
CREATE INDEX webmail_access ON mail.webmail_members(actor);
CREATE TABLE mail.webmail_uploads (
 mailbox uuid NOT NULL REFERENCES mail.webmail_boxes ON DELETE CASCADE,
 id uuid NOT NULL, actor uuid NOT NULL, metadata jsonb NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY(mailbox,id)
);
CREATE TABLE mail.webmail_items (
 mailbox uuid NOT NULL REFERENCES mail.webmail_boxes ON DELETE CASCADE,
 id uuid NOT NULL, thread_id uuid NOT NULL, author uuid, changed_at timestamptz NOT NULL DEFAULT now(),
 folder text NOT NULL CHECK(length(folder) BETWEEN 1 AND 120), labels text[] NOT NULL DEFAULT '{}',
 kind text NOT NULL CHECK (kind IN ('received','draft','outgoing')),
 revision integer NOT NULL DEFAULT 1, content jsonb NOT NULL, deleted_at timestamptz,
 trashed_at timestamptz, purged_at timestamptz, incoming_bytes bigint NOT NULL DEFAULT 0 CHECK(incoming_bytes>=0),
 body_bytes bigint GENERATED ALWAYS AS (octet_length(content::text)) STORED,
 digest text, raw_key text, internet_id text, send_at timestamptz, reply_to_id uuid,
 PRIMARY KEY(mailbox,id), UNIQUE(mailbox,digest)
);
CREATE INDEX webmail_thread ON mail.webmail_items(mailbox,thread_id,changed_at);
CREATE INDEX webmail_list ON mail.webmail_items(mailbox,changed_at DESC,id);
CREATE UNIQUE INDEX webmail_raw_object ON mail.webmail_items(raw_key) WHERE raw_key IS NOT NULL;
CREATE INDEX webmail_rfc_id ON mail.webmail_items(mailbox,internet_id);
CREATE TABLE mail.webmail_flags (
 mailbox uuid NOT NULL, item uuid NOT NULL, actor uuid NOT NULL REFERENCES public.user_info(id) ON DELETE CASCADE,
 seen boolean NOT NULL, starred boolean NOT NULL, PRIMARY KEY(mailbox,item,actor),
 FOREIGN KEY(mailbox,item) REFERENCES mail.webmail_items ON DELETE CASCADE
);
CREATE TABLE mail.webmail_deliveries (
 mailbox uuid NOT NULL, item uuid NOT NULL, revision integer NOT NULL, recipient text NOT NULL,
 queue_id uuid NOT NULL UNIQUE, PRIMARY KEY(mailbox,item,revision,recipient),
 FOREIGN KEY(mailbox,item) REFERENCES mail.webmail_items ON DELETE CASCADE
);
CREATE TABLE mail.webmail_audit (
 occurred_at timestamptz NOT NULL DEFAULT now(), organization bigint NOT NULL,
 actor uuid, action text NOT NULL, mailbox uuid, target text
);
ALTER TABLE mail.webmail_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_settings FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_domains ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_domains FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_boxes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_boxes FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_addresses ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_addresses FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_members ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_members FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_uploads ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_uploads FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_items FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_flags ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_flags FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_deliveries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_deliveries FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_audit FROM PUBLIC,anon,authenticated,service_role;

-- R2 objects are detached transactionally. A failed deletion remains retryable.
CREATE TABLE mail.webmail_purge_jobs (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), object_key text NOT NULL UNIQUE,
 available_at timestamptz NOT NULL DEFAULT now(), attempts int NOT NULL DEFAULT 0
);
ALTER TABLE mail.webmail_purge_jobs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_purge_jobs FROM PUBLIC,anon,authenticated,service_role;
CREATE INDEX webmail_purge_due ON mail.webmail_purge_jobs(available_at,id);
CREATE INDEX webmail_trash ON mail.webmail_items(mailbox,trashed_at)
 WHERE folder='trash' AND purged_at IS NULL;
CREATE INDEX webmail_upload_age ON mail.webmail_uploads(mailbox,created_at);
CREATE INDEX webmail_attachment_refs ON mail.webmail_items USING gin ((content->'attachments') jsonb_path_ops)
 WHERE kind<>'received' AND purged_at IS NULL;

-- SOURCE: user_permissions/webmail.sql
-- Internal operation predicates also serve queued work after a user's session ends.
CREATE OR REPLACE FUNCTION public.webmail_organization_member_internal(p_organization bigint,p_actor uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS (SELECT 1 FROM public.user_info u JOIN auth.users a ON a.id=u.id
  WHERE u.id=p_actor AND a.deleted_at IS NULL AND NOT a.is_anonymous
   AND (a.banned_until IS NULL OR a.banned_until<=statement_timestamp())
   AND (u.organization=p_organization OR EXISTS(SELECT 1 FROM public.organization_users m
    WHERE m.organization=p_organization AND m."user"=p_actor)));
$$;
REVOKE ALL ON FUNCTION public.webmail_organization_member_internal(bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.can_read_webmail(p_mailbox uuid,p_actor uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS (SELECT 1 FROM mail.webmail_members m JOIN mail.webmail_boxes b ON b.id=m.mailbox
  JOIN mail.webmail_settings s ON s.organization=b.organization
  WHERE public.webmail_organization_member_internal(b.organization,m.actor) AND m.mailbox=p_mailbox AND m.actor=p_actor AND s.enabled);
$$;
CREATE OR REPLACE FUNCTION public.can_send_webmail(p_mailbox uuid,p_actor uuid,p_address text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.can_read_webmail(p_mailbox,p_actor) AND EXISTS (
  SELECT 1 FROM mail.webmail_members m JOIN mail.webmail_addresses a ON a.mailbox=m.mailbox
  JOIN mail.webmail_domains d ON d.domain=a.domain
  WHERE m.mailbox=p_mailbox AND m.actor=p_actor AND d.send AND a.address=ANY(m.send_as)
   AND (p_address IS NULL OR a.address=p_address));
$$;
CREATE OR REPLACE FUNCTION public.can_manage_webmail(p_mailbox uuid,p_actor uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.can_read_webmail(p_mailbox,p_actor) AND EXISTS (
  SELECT 1 FROM mail.webmail_members WHERE mailbox=p_mailbox AND actor=p_actor AND manage);
$$;
REVOKE ALL ON FUNCTION public.can_read_webmail(uuid,uuid),public.can_send_webmail(uuid,uuid,text),
 public.can_manage_webmail(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: webmail/storage.sql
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
BEGIN
 PERFORM public.require_service_role();
 -- A save locks the same mailbox before it validates attachment metadata.
 -- Concurrent sends lock the item first, so skip any busy rows here.
 FOR box IN
  SELECT b.id,b.organization,s.trash_retention_days FROM mail.webmail_boxes b
  JOIN mail.webmail_settings s ON s.organization=b.organization
  WHERE EXISTS(SELECT 1 FROM mail.webmail_items x WHERE x.mailbox=b.id AND x.folder='trash'
    AND x.purged_at IS NULL AND (x.deleted_at IS NOT NULL OR x.trashed_at<=now()-make_interval(days=>s.trash_retention_days)))
   OR EXISTS(SELECT 1 FROM mail.webmail_uploads u WHERE u.mailbox=b.id AND u.created_at<=now()-interval '24 hours'
    AND NOT EXISTS(SELECT 1 FROM mail.webmail_items x WHERE x.mailbox=u.mailbox AND x.kind<>'received'
     AND x.purged_at IS NULL AND x.content->'attachments' @> jsonb_build_array(jsonb_build_object('id',u.id))))
  ORDER BY b.id LIMIT n FOR UPDATE OF b SKIP LOCKED FOR SHARE OF s SKIP LOCKED
 LOOP
  FOR i IN SELECT x.* FROM mail.webmail_items x WHERE x.mailbox=box.id AND x.folder='trash' AND x.purged_at IS NULL
   AND (x.deleted_at IS NOT NULL OR x.trashed_at<=now()-make_interval(days=>box.trash_retention_days))
   AND NOT EXISTS(SELECT 1 FROM mail.webmail_deliveries d JOIN public.email_messages q ON q.message_id=d.queue_id
    WHERE d.mailbox=x.mailbox AND d.item=x.id AND q.workflow_state IN ('pending','blocked','preparing','sending','retry_wait','unknown'))
   ORDER BY x.trashed_at,x.id LIMIT remaining FOR UPDATE OF x SKIP LOCKED
  LOOP
   IF i.raw_key IS NOT NULL THEN
    PERFORM public.webmail_detach_incoming_internal(i.raw_key,i.content->'attachments');
   END IF;
   -- Keep the deduplication tombstone and delivery history.
   UPDATE mail.webmail_items SET content='{}',labels='{}',raw_key=NULL,incoming_bytes=0,internet_id=NULL,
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

-- SOURCE: webmail/delivery.sql
CREATE OR REPLACE FUNCTION public.webmail_intent_valid_internal(p_message public.email_messages)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS (
  SELECT 1 FROM mail.webmail_deliveries d
  JOIN mail.webmail_items i ON (i.mailbox,i.id,i.revision)=(d.mailbox,d.item,d.revision)
  JOIN mail.webmail_boxes b ON b.id=i.mailbox
  WHERE d.queue_id=p_message.message_id AND p_message.message_kind='webmail' AND i.deleted_at IS NULL
    AND i.kind='outgoing' AND p_message.producer_actor=i.author AND b.organization=p_message.organization
    AND d.recipient=p_message.recipient AND i.content->>'from' IS NOT NULL
    AND public.can_send_webmail(i.mailbox,i.author,i.content->>'from'));
$$;
REVOKE ALL ON FUNCTION public.webmail_intent_valid_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_webmail_render_context(p_message uuid,p_token uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE q public.email_messages;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO q FROM public.email_messages WHERE message_id=p_message AND lease_token=p_token
  AND workflow_state IN ('preparing','sending') AND lease_until>now();
 IF NOT FOUND OR NOT public.webmail_intent_valid_internal(q) THEN RETURN NULL; END IF;
 RETURN (SELECT (i.content-'bcc')||jsonb_build_object('mailboxId',i.mailbox,'inReplyTo',r.internet_id)
   FROM mail.webmail_deliveries d JOIN mail.webmail_items i ON i.id=d.item AND i.mailbox=d.mailbox
   LEFT JOIN mail.webmail_items r ON r.mailbox=i.mailbox AND r.id=i.reply_to_id WHERE d.queue_id=q.message_id);
END $$;
REVOKE ALL ON FUNCTION public.get_webmail_render_context(uuid,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_webmail_render_context(uuid,uuid) TO service_role;

-- The draft row is locked by the caller. A sent revision is immutable until a
-- successful cancellation fences *all* its recipients before preparation.
CREATE OR REPLACE FUNCTION public.webmail_submit_internal(i mail.webmail_items,p_when timestamptz)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE org bigint; destinations text[]; dest text; receipt jsonb;
BEGIN
 SELECT organization INTO STRICT org FROM mail.webmail_boxes WHERE id=i.mailbox FOR UPDATE;
 IF i.kind<>'draft' OR i.content->>'from' IS NULL OR NOT public.can_send_webmail(i.mailbox,i.author,i.content->>'from')
 THEN RAISE EXCEPTION 'webmail_send_denied'; END IF;
 SELECT array_agg(DISTINCT lower(btrim(value))) INTO destinations FROM jsonb_array_elements_text(
  (i.content->'to')||(i.content->'cc')||(i.content->'bcc'));
 IF coalesce(cardinality(destinations),0) NOT BETWEEN 1 AND 50 OR
  jsonb_array_length(i.content->'to')+jsonb_array_length(i.content->'cc')+jsonb_array_length(i.content->'bcc')>50 OR EXISTS (
  SELECT 1 FROM unnest(destinations) a WHERE a IS NULL OR length(a)>254 OR a !~ '^[a-z0-9._%+!-]+@[a-z0-9.-]+\.[a-z0-9-]+$')
  OR i.content->>'subject' ~ '[[:cntrl:]]' OR length(i.content->>'subject')>400
  OR NOT isfinite(p_when) THEN RAISE EXCEPTION 'webmail_invalid_message'; END IF;
 IF (SELECT count(*) FROM mail.webmail_deliveries d JOIN public.email_messages q ON q.message_id=d.queue_id
     WHERE d.mailbox=i.mailbox AND q.created_at>now()-interval '1 hour')+cardinality(destinations)>200
 THEN RAISE EXCEPTION 'webmail_hourly_limit'; END IF;
 UPDATE mail.webmail_items SET kind='outgoing',folder='outbox',send_at=p_when,changed_at=clock_timestamp()
 WHERE mailbox=i.mailbox AND id=i.id;
 FOREACH dest IN ARRAY destinations LOOP
  receipt:=public.enqueue_email('webmail',jsonb_build_object('organization',org,'actor_id',i.author),dest,
   jsonb_build_object('item',i.id,'mailbox',i.mailbox),concat_ws(':',i.mailbox,i.id,i.revision,dest),
   'WEBMAIL',p_when);
  INSERT INTO mail.webmail_deliveries VALUES(i.mailbox,i.id,i.revision,dest,(receipt->>'message_id')::uuid);
 END LOOP;
 INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(org,i.author,'send',i.mailbox,i.id::text);
END $$;
REVOKE ALL ON FUNCTION public.webmail_submit_internal(mail.webmail_items,timestamptz) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: webmail/projections.sql
CREATE OR REPLACE FUNCTION public.webmail_box_internal(b mail.webmail_boxes,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',b.id,'organization',b.organization,'name',b.name,'usedBytes',b.used_bytes,
  'address',(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND is_primary),
  'aliases',ARRAY(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND NOT is_primary ORDER BY address),
  'sendAs',ARRAY(SELECT address FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(domain)
   WHERE mailbox=b.id AND address=ANY(m.send_as) AND d.send ORDER BY is_primary DESC,address),
  'notify',m.notify,'signature',m.signature,'manage',m.manage,'labels',b.labels,'folders',b.folders,
  'rules',b.rules,'vacation',b.vacation)
 FROM mail.webmail_members m WHERE m.actor=p_actor AND m.mailbox=b.id AND public.can_read_webmail(b.id,p_actor);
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

-- SOURCE: webmail/transport.sql
CREATE OR REPLACE FUNCTION public.webmail_verify_domain(p_organization bigint,p_domain text,p_receive boolean,p_send boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 UPDATE mail.webmail_domains SET receive=p_receive,send=p_send WHERE organization=p_organization AND domain=p_domain;
 IF NOT FOUND THEN RAISE EXCEPTION 'webmail_domain_missing'; END IF;
 INSERT INTO mail.webmail_audit(organization,action,target) VALUES(p_organization,'verify_domain',concat_ws(':',p_domain,p_receive,p_send));
END $$;

CREATE OR REPLACE FUNCTION public.webmail_resolve_recipient(p_recipient text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN (SELECT jsonb_build_object('mailboxId',a.mailbox) FROM mail.webmail_addresses a
  JOIN mail.webmail_domains d ON d.domain=a.domain JOIN mail.webmail_settings s ON s.organization=a.organization
  WHERE a.address=lower(btrim(p_recipient)) AND d.receive AND s.receive);
END $$;

CREATE OR REPLACE FUNCTION public.webmail_register_upload(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid:=(p_data->>'mailboxId')::uuid; uploader uuid:=(p_data->>'userId')::uuid;
 key_id uuid:=(p_data->>'id')::uuid;
BEGIN
 PERFORM public.require_service_role();
 IF NOT public.can_send_webmail(box,uploader,NULL) OR coalesce((p_data->>'size')::bigint,-1) NOT BETWEEN 0 AND 7340032
  OR coalesce(length(p_data->>'name'),0) NOT BETWEEN 1 AND 255 OR p_data->>'name' ~ '[[:cntrl:]]'
  OR coalesce(p_data->>'type','') !~ '^[A-Za-z0-9._+-]+/[A-Za-z0-9._+-]+$'
  OR p_data->>'cid' !~ '^[A-Za-z0-9._@+-]{1,160}$'
 THEN RAISE EXCEPTION 'webmail_invalid_upload'; END IF;
 PERFORM 1 FROM mail.webmail_settings s JOIN mail.webmail_boxes x ON x.organization=s.organization WHERE x.id=box FOR SHARE OF s;
 PERFORM 1 FROM mail.webmail_boxes WHERE id=box FOR UPDATE;
 IF NOT public.can_send_webmail(box,uploader,NULL) THEN RAISE EXCEPTION 'webmail_send_denied'; END IF;
 IF NOT public.webmail_space_internal(box,(p_data->>'size')::bigint) THEN RAISE EXCEPTION 'webmail_quota_exceeded'; END IF;
 UPDATE mail.webmail_boxes SET used_bytes=used_bytes+(p_data->>'size')::bigint WHERE id=box;
 INSERT INTO mail.webmail_uploads(mailbox,id,actor,metadata) VALUES(box,key_id,uploader,
  jsonb_strip_nulls(jsonb_build_object('id',key_id,'name',p_data->>'name','type',p_data->>'type',
  'size',(p_data->>'size')::bigint,'cid',p_data->>'cid')));
 RETURN '{"ok":true}';
END $$;

CREATE OR REPLACE FUNCTION public.webmail_receive(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid; b mail.webmail_boxes; new_id uuid:=gen_random_uuid(); parent uuid; original uuid; original_key text; stored_size bigint;
 fingerprint text:=p_data->>'digest'; header_ids text[]; rule jsonb; destination text:='inbox';
 tags text[]:='{}'; content_data jsonb; reply mail.webmail_items; sender text; incoming_from text:=lower(p_data->>'from');
BEGIN
 PERFORM public.require_service_role();
 box:=(public.webmail_resolve_recipient(p_data->>'recipient')->>'mailboxId')::uuid;
 IF box IS NULL OR (p_data ? 'mailboxId' AND (p_data->>'mailboxId')::uuid IS DISTINCT FROM box)
  OR coalesce(fingerprint,'') !~ '^[0-9a-f]{64}$' OR p_data->>'rawKey' IS NULL
  OR p_data->>'rawKey' !~ ('^mail/'||box||'/incoming/'||fingerprint||'/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/original[.]eml$')
  OR coalesce((p_data->>'rawSize')::bigint,-1) NOT BETWEEN 0 AND 26214400
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_data->'attachments') f WHERE (f->>'id')::uuid IS NULL
    OR coalesce((f->>'size')::bigint,-1) NOT BETWEEN 0 AND 26214400)
 THEN RAISE EXCEPTION 'webmail_invalid_route'; END IF;
 PERFORM 1 FROM mail.webmail_settings s JOIN mail.webmail_boxes x ON x.organization=s.organization WHERE x.id=box FOR SHARE OF s;
 SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box FOR UPDATE;
 IF (public.webmail_resolve_recipient(p_data->>'recipient')->>'mailboxId')::uuid IS DISTINCT FROM box
 THEN RAISE EXCEPTION 'webmail_invalid_route'; END IF;
 SELECT id,raw_key INTO original,original_key FROM mail.webmail_items WHERE mailbox=box AND digest=fingerprint;
 IF FOUND THEN
  IF original_key IS DISTINCT FROM p_data->>'rawKey' THEN
   PERFORM public.webmail_detach_incoming_internal(p_data->>'rawKey',p_data->'attachments');
  END IF;
  RETURN jsonb_build_object('mailboxId',box,'id',original,'duplicate',true);
 END IF;
 header_ids:=ARRAY[trim(both '<>' FROM p_data->>'inReplyTo')]||
  ARRAY(SELECT trim(both '<>' FROM value) FROM jsonb_array_elements_text(p_data->'references'));
 SELECT i.thread_id INTO parent FROM mail.webmail_items i WHERE i.mailbox=box AND i.internet_id=ANY(header_ids)
 ORDER BY array_position(header_ids,i.internet_id),changed_at DESC LIMIT 1;
 IF parent IS NULL THEN
  SELECT i.thread_id INTO parent FROM mail.webmail_items i JOIN mail.webmail_deliveries d
   ON (d.mailbox,d.item,d.revision)=(i.mailbox,i.id,i.revision)
   JOIN public.email_messages q ON q.message_id=d.queue_id
   WHERE i.mailbox=box AND q.provider_message_id IN
    (SELECT split_part(h,'@',1) FROM unnest(header_ids) h WHERE h LIKE '%amazonses.com')
   ORDER BY i.changed_at DESC LIMIT 1;
 END IF;
 FOR rule IN SELECT value FROM jsonb_array_elements(b.rules) LOOP
  IF rule->>'field' IN ('from','subject') AND length(rule->>'contains')>0 AND
   strpos(lower(p_data->>(rule->>'field')),lower(rule->>'contains'))>0 THEN
   IF rule->>'folder'=ANY(b.folders||ARRAY['inbox','archive','trash','spam']) THEN destination:=rule->>'folder'; END IF;
   IF rule->>'label'=ANY(b.labels) THEN tags:=array_append(tags,rule->>'label'); END IF;
  END IF;
 END LOOP;
 content_data:=jsonb_build_object('from',coalesce(p_data->>'from',''),'to',coalesce(p_data->'to','[]'),
  'replyTo',coalesce(p_data->'replyTo','[]'),'cc',coalesce(p_data->'cc','[]'),'bcc','[]'::jsonb,'subject',coalesce(p_data->>'subject',''),
  'html',coalesce(p_data->>'html',''),'text',coalesce(p_data->>'text',''),'attachments',coalesce((SELECT jsonb_agg(value-'key') FROM jsonb_array_elements(p_data->'attachments')),'[]'));
 stored_size:=(p_data->>'rawSize')::bigint+coalesce((SELECT sum((value->>'size')::bigint) FROM jsonb_array_elements(p_data->'attachments')),0);
 IF NOT public.webmail_space_internal(box,stored_size+octet_length(content_data::text))
  OR EXISTS(SELECT 1 FROM mail.webmail_purge_jobs j WHERE j.object_key=p_data->>'rawKey') THEN
  PERFORM public.webmail_detach_incoming_internal(p_data->>'rawKey',p_data->'attachments');
  RETURN jsonb_build_object('mailboxId',box,'id',NULL,'quotaExceeded',true);
 END IF;
 UPDATE mail.webmail_boxes SET used_bytes=used_bytes+stored_size+octet_length(content_data::text) WHERE id=box;
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,labels,digest,raw_key,internet_id,content,incoming_bytes,trashed_at)
 VALUES(box,new_id,coalesce(parent,new_id),'received',destination,tags,fingerprint,p_data->>'rawKey',
  nullif(trim(both '<>' FROM p_data->>'messageId'),''),content_data,stored_size,CASE WHEN destination='trash' THEN now() END);
 -- Do not let a bad or rate-limited automatic response roll back inbound mail.
 IF p_data->'autoReplyAllowed'='true' AND destination NOT IN ('trash','spam') AND b.vacation<>''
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
 RETURN jsonb_build_object('mailboxId',box,'id',new_id,'duplicate',false);
END $$;
REVOKE ALL ON FUNCTION public.webmail_resolve_recipient(text),public.webmail_register_upload(jsonb),
 public.webmail_receive(jsonb),public.webmail_verify_domain(bigint,text,boolean,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_resolve_recipient(text),public.webmail_register_upload(jsonb),
 public.webmail_receive(jsonb),public.webmail_verify_domain(bigint,text,boolean,boolean) TO service_role;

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
 IF p_action IN ('admin','configure','domain','mailbox','member') THEN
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

-- SOURCE: notification_center/email.sql
CREATE OR REPLACE FUNCTION public.notification_center_email_internal(p_message uuid,p_at timestamptz DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE m public.email_messages; a public.notification_center_organizations; old public.notification_center_source_state;
 reason text; fact_at timestamptz; ev uuid; seen jsonb; key text:='email:'||p_message; due_at timestamptz;
BEGIN
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IN ('admin_notification_digest','buyer_notice','newsletter','webmail') THEN RETURN; END IF;
 IF NOT FOUND THEN RETURN; END IF;
 PERFORM pg_advisory_xact_lock_shared(hashtextextended('notification-center-organization:'||m.organization,0));
 p_at:=coalesce(p_at,clock_timestamp());
 SELECT * INTO a FROM public.notification_center_organizations WHERE organization=m.organization FOR SHARE;
 IF NOT FOUND THEN RETURN; END IF;
 -- Cancellation retires recovery of the original order messages. Provider
 -- callbacks can arrive later; preserve their audit facts without re-alerting.
 -- A failed cancellation notice is a separate, still relevant incident.
 IF m.order_id IS NOT NULL AND m.message_kind<>'order_storno' AND EXISTS(
  SELECT 1 FROM eshop.orders o WHERE o.id=m.order_id AND o.occasion=m.occasion AND o.state='storno') THEN
  PERFORM public.notification_center_prepared_invalidate(ev.id) FROM public.notification_center_events ev WHERE ev.organization=m.organization AND ev.source_key=key AND ev.status<>'recovered';
  UPDATE public.notification_center_events SET status='recovered'
   WHERE organization=m.organization AND source_key=key AND kind='email_problem';
  RETURN;
 END IF;
 reason:=public.email_reporting_state(m);
 -- A failed preparation/send is an incident now, even while the queue retries.
 -- Reserve the grace period for ordinary waiting and brief rate limiting.
 IF reason IN ('retry_wait','unknown') AND nullif(m.last_error,'') IS NOT NULL
    AND m.last_error<>'throttled' AND (m.expires_at IS NULL OR m.expires_at>p_at) THEN
  reason:=CASE WHEN m.last_error='preparation_failed' THEN 'rendering_failure' ELSE 'delayed' END;
 END IF;
 SELECT * INTO old FROM public.notification_center_source_state WHERE organization=m.organization AND source_key=key FOR UPDATE;
 due_at:=coalesce((old.state->>'dueAt')::timestamptz,m.target_time);
 IF reason IN ('unknown','retry_wait','pending','preparing','delay') THEN
  IF m.expires_at<=p_at OR m.workflow_state IN ('cancelled','expired') THEN reason:=NULL;
  ELSIF p_at<due_at+interval '30 minutes' AND NOT coalesce((m.message_kind='waitlist_offer' AND m.expires_at<=p_at+interval '5 minutes'),false) THEN reason:=NULL;
  ELSE reason:='delayed'; END IF;
 END IF;
 IF reason='suppressed' AND EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(m.recipient) AND created_at<m.created_at) THEN reason:=NULL; END IF;
 IF reason NOT IN ('complaint','bounce','reject','rendering_failure','dead','suppressed','delayed','post_action_failed') THEN reason:=NULL; END IF;
 fact_at:=CASE reason WHEN 'complaint' THEN m.complained_at WHEN 'bounce' THEN m.bounced_at
 WHEN 'reject' THEN (SELECT min(provider_time) FROM public.email_delivery_events WHERE message_id=m.message_id AND event_type='reject')
 WHEN 'rendering_failure' THEN (SELECT min(provider_time) FROM public.email_delivery_events WHERE message_id=m.message_id AND event_type='rendering_failure')
 WHEN 'delayed' THEN least(p_at,due_at+interval '30 minutes') ELSE p_at END;
 seen:=coalesce(old.state->'seen','[]');
 IF reason IS NOT NULL AND coalesce(fact_at,p_at)>=a.initialized_at AND NOT seen ? reason THEN
  ev:=public.notification_center_publish_internal(m.organization,m.occasion,'email_problem',key,
    jsonb_build_object('messageId',m.message_id,'messageKind',m.message_kind,'reason',reason),NULL,coalesce(fact_at,p_at));
  IF ev IS NOT NULL AND old.state->>'eventId'=ev::text THEN
   PERFORM public.notification_center_prepared_invalidate((old.state->>'eventId')::uuid);
   UPDATE public.notification_center_events SET attention_revision=attention_revision+1,status='active',
    data=data||jsonb_build_object('reason',reason) WHERE id=(old.state->>'eventId')::uuid;
   PERFORM public.notification_center_capture_recipients_internal((old.state->>'eventId')::uuid,NULL);
  END IF;
  seen:=seen||jsonb_build_array(reason);
 ELSIF reason IS NULL AND old.state->>'eventId' IS NOT NULL
  AND (m.order_id IS NULL OR m.message_kind NOT IN ('order_confirmation','order_tickets'))
  AND public.email_reporting_state(m) IN ('delivery','open','click','accepted') THEN
  PERFORM public.notification_center_prepared_invalidate((old.state->>'eventId')::uuid);
  UPDATE public.notification_center_events SET status='recovered' WHERE id=(old.state->>'eventId')::uuid;
 END IF;
 INSERT INTO public.notification_center_source_state(organization,source_key,state)
 VALUES(m.organization,key,jsonb_build_object('reason',reason,'seen',seen,'dueAt',due_at,'eventId',coalesce(ev::text,old.state->>'eventId')))
 ON CONFLICT(organization,source_key) DO UPDATE SET state=excluded.state,observed_at=p_at;
 PERFORM public.notification_center_reconcile_order_email_internal(m.order_id);
END $$;

-- SOURCE: emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.enqueue_email(p_kind text,p_context jsonb,p_recipient text,p_data jsonb,p_dedupe text,
 p_code text DEFAULT '',p_not_before timestamptz DEFAULT now(),p_expires timestamptz DEFAULT NULL,
 p_order bigint DEFAULT NULL,p_version bigint DEFAULT NULL,p_post_action jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_hash text; v_tracking_policy text; v_row public.email_messages; v_org bigint:=(p_context->>'organization')::bigint; v_occ bigint:=(p_context->>'occasion')::bigint; v_unit bigint:=(p_context->>'unit')::bigint;
BEGIN
 IF p_code='BANK_SYNC_WARNING' THEN RAISE EXCEPTION 'bank_warning_producer_retired'; END IF;
 p_recipient:=public.normalize_order_email_contact(p_recipient);
 PERFORM public.check_occasion_writable(v_occ);
 IF current_user NOT IN ('postgres','service_role') THEN PERFORM public.require_service_role(); END IF;
 IF (v_org IS NULL AND p_kind<>'admin_notification_digest') OR p_kind NOT IN ('webmail','newsletter','buyer_notice','admin_notification_digest','order_confirmation','order_payment_notice','order_tickets','order_reminder','order_update','order_storno','custom','registration','sign_in','reset_password','app_links','deletion_confirm','deletion_complete','google_mailbox','gotrue','waitlist_confirmation','waitlist_offer','sale_opening_opened')
 OR p_dedupe IS NULL OR length(p_dedupe)>512 OR (p_recipient IS NOT NULL AND (length(p_recipient)>320 OR position('@' in p_recipient)=0)) THEN RAISE EXCEPTION 'invalid_email_intent'; END IF;
 IF (v_org IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.organizations WHERE id=v_org)) OR
 (v_occ IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.occasions WHERE id=v_occ AND organization=v_org AND (NOT p_context ? 'unit' OR unit IS NOT DISTINCT FROM v_unit))) THEN RAISE EXCEPTION 'email_scope_mismatch'; END IF;
 IF p_kind='admin_notification_digest' THEN
  IF v_org IS NOT NULL OR v_occ IS NOT NULL OR v_unit IS NOT NULL OR p_order IS NOT NULL OR
   p_recipient IS DISTINCT FROM public.get_user_delivery_email((p_context->>'recipient_user')::uuid) OR
   NOT EXISTS(SELECT 1 FROM public.notification_center_email_dispatches d
    WHERE d.id=(p_data->>'dispatchId')::uuid AND d.recipient=(p_context->>'recipient_user')::uuid AND d.state IN ('collecting','queued')) THEN
   RAISE EXCEPTION 'email_recipient_scope_mismatch';
  END IF;
 END IF;
 IF p_kind='buyer_notice' THEN
  IF p_order IS NOT NULL OR p_context ? 'recipient_user' OR p_data IS DISTINCT FROM '{}'::jsonb
   OR NOT EXISTS(SELECT 1 FROM public.buyer_email_batches b
    WHERE b.id=(p_context->>'buyer_email_batch_id')::uuid AND b.occasion=v_occ
     AND b.organization=v_org AND b.unit_id=v_unit AND b.expires_at=p_expires
     AND b.actor=(p_context->>'actor_id')::uuid AND p_recipient IS NOT NULL
     AND p_dedupe=b.id||':'||public.abuse_recipient_key_v1(p_recipient))
  THEN RAISE EXCEPTION 'email_recipient_scope_mismatch'; END IF;
 END IF;
 IF p_kind='newsletter' AND (
   p_order IS NOT NULL OR p_context ? 'recipient_user' OR p_dedupe IS DISTINCT FROM p_data->>'newsletter_recipient'
   OR NOT EXISTS(SELECT 1 FROM public.newsletter_recipients r
    JOIN public.newsletter_runs run ON run.id=r.run_id
    JOIN public.newsletter_campaigns c ON c.id=r.campaign_id AND c.id=run.campaign_id
    WHERE r.id=(p_data->>'newsletter_recipient')::uuid AND c.occasion IS NOT DISTINCT FROM v_occ
      AND c.organization=v_org AND c.unit_id=v_unit AND run.actor=(p_context->>'actor_id')::uuid
      AND run.expires_at=p_expires AND r.email_digest=extensions.digest(lower(p_recipient),'sha256'))
 ) THEN RAISE EXCEPTION 'email_recipient_scope_mismatch'; END IF;
 IF p_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND occasion=v_occ) THEN RAISE EXCEPTION 'email_order_scope_mismatch'; END IF;
 IF v_occ IS NOT NULL THEN SELECT unit INTO v_unit FROM public.occasions WHERE id=v_occ; END IF;
 IF p_order IS NOT NULL AND p_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice') THEN
  p_data:=coalesce(p_data,'{}')||jsonb_build_object('collectionAction',public.payment_collection_action_internal(p_order));
 END IF;
 IF p_order IS NOT NULL AND p_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN
  p_data:=coalesce(p_data,'{}')||jsonb_build_object('paymentTemplateEpoch',coalesce((SELECT revision FROM eshop.payment_template_epochs WHERE occasion_id=v_occ),0));
 END IF;
 -- Snapshot the tenant default only for new unlocalized domain intents. Existing
 -- messages, explicit locales and prepared/encrypted Auth content are untouched.
 IF NOT coalesce(p_data,'{}'::jsonb) ? 'lang' AND
    (p_kind LIKE 'order_%' OR p_kind IN ('waitlist_confirmation','waitlist_offer','sale_opening_opened')) AND
    (SELECT data->>'DEFAULT_LANGUAGE' FROM public.organizations WHERE id=v_org)='en' THEN
   p_data:=coalesce(p_data,'{}'::jsonb)||'{"lang":"en"}'::jsonb;
 END IF;
 -- Waitlist links grant access to the order or offer and must never be click-tracked.
 v_tracking_policy:=CASE
  WHEN p_kind IN ('waitlist_confirmation','waitlist_offer') THEN 'open'
  WHEN p_kind LIKE 'order_%' OR p_kind IN ('app_links','custom') THEN
   CASE WHEN p_context->>'tracking_policy'='engagement' THEN 'engagement' ELSE 'open' END
  ELSE 'disabled'
 END;
 v_hash:=encode(extensions.digest(jsonb_build_object('context',p_context-'tracking_policy','recipient',p_recipient,'data',CASE WHEN p_order IS NOT NULL AND p_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN p_data-'requested_by'-'collectionAction'-'paymentTemplateEpoch'-'systemOrderDelivery' ELSE p_data-'requested_by' END,'code',p_code,'version',p_version,'post',p_post_action)::text,'sha256'),'hex');
 IF p_kind='admin_notification_digest' THEN
 INSERT INTO public.email_messages(target_time,code,data,organization,occasion,unit,message_kind,dedupe_key,input_hash,recipient,recipient_user,order_id,source_version,expires_at,producer_actor,priority,workflow_state,post_action,tracking_policy,notification_dispatch_id)
 VALUES(p_not_before,p_code,p_data,v_org,v_occ,v_unit,p_kind,p_dedupe,v_hash,p_recipient,(p_context->>'recipient_user')::uuid,p_order,p_version,p_expires,coalesce((p_context->>'actor_id')::uuid,auth.uid()),
 CASE WHEN p_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue') THEN 0 WHEN p_kind='order_confirmation' THEN 10 ELSE 50 END,
 CASE WHEN p_not_before='infinity' THEN 'blocked' ELSE 'pending' END,p_post_action,v_tracking_policy,CASE WHEN p_kind='admin_notification_digest' THEN (p_data->>'dispatchId')::uuid END)
 ON CONFLICT(recipient_user,message_kind,dedupe_key) WHERE message_kind='admin_notification_digest' DO NOTHING RETURNING * INTO v_row;
 ELSE
 INSERT INTO public.email_messages(target_time,code,data,organization,occasion,unit,message_kind,dedupe_key,input_hash,recipient,recipient_user,order_id,source_version,expires_at,producer_actor,priority,workflow_state,post_action,tracking_policy,notification_dispatch_id,buyer_email_batch_id)
 VALUES(p_not_before,p_code,p_data,v_org,v_occ,v_unit,p_kind,p_dedupe,v_hash,p_recipient,(p_context->>'recipient_user')::uuid,p_order,p_version,p_expires,coalesce((p_context->>'actor_id')::uuid,auth.uid()),
 CASE WHEN p_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue') THEN 0 WHEN p_kind='order_confirmation' THEN 10 WHEN p_kind='webmail' THEN 85 WHEN p_kind='buyer_notice' THEN 90 WHEN p_kind='newsletter' THEN 95 ELSE 50 END,
 CASE WHEN p_not_before='infinity' THEN 'blocked' ELSE 'pending' END,p_post_action,v_tracking_policy,CASE WHEN p_kind='admin_notification_digest' THEN (p_data->>'dispatchId')::uuid END,CASE WHEN p_kind='buyer_notice' THEN (p_context->>'buyer_email_batch_id')::uuid END)
 ON CONFLICT(organization,message_kind,dedupe_key) DO NOTHING RETURNING * INTO v_row;
 END IF;
 IF v_row.id IS NULL THEN
  SELECT * INTO v_row FROM public.email_messages WHERE (organization=v_org OR (p_kind='admin_notification_digest' AND recipient_user=(p_context->>'recipient_user')::uuid)) AND message_kind=p_kind AND dedupe_key=p_dedupe;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'email_active_notification_conflict'; END IF;
  IF v_row.input_hash<>v_hash THEN RAISE EXCEPTION 'email_dedupe_conflict'; END IF;
  RETURN jsonb_build_object('message_id',v_row.message_id,'state',v_row.workflow_state,'replayed',true);
 END IF;
 PERFORM public.admit_email_intent_v1(v_row.id);
 PERFORM public.notification_center_email_internal(v_row.message_id);
 IF p_not_before<=now() THEN PERFORM public.wake_email_worker(); END IF;
 RETURN jsonb_build_object('message_id',v_row.message_id,'state',v_row.workflow_state,'replayed',false);
END $$;
CREATE OR REPLACE FUNCTION public.email_intent_valid(p_message public.email_messages) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_order eshop.orders; v_pi eshop.payment_info; v_occ public.occasions; v_form public.forms; v_feature jsonb; v_deposit jsonb; v_template_epoch bigint; template_audit jsonb; bank_enabled boolean;
BEGIN
 IF p_message.message_kind='webmail' THEN
  PERFORM public.require_service_role();
  RETURN public.webmail_intent_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='newsletter' THEN
  PERFORM public.require_service_role();
  RETURN public.newsletter_intent_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='buyer_notice' THEN
  PERFORM public.require_service_role();
  RETURN public.buyer_email_intent_valid_internal(p_message,clock_timestamp());
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='MEASUREMENT_APPROVAL_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM analytics.unit_measurement_request q JOIN public.units u ON u.id=q.unit
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE q.unit=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND q.revision=coalesce((p_message.data->>'request_revision')::integer,1)
    AND public.unit_measurement_approval_internal(u.id)->'approved'='false'::jsonb
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 -- Messages queued by older releases expire without notifying anyone.
 IF p_message.message_kind='custom' AND p_message.code='META_CAPI_APPROVAL_REQUEST' THEN
  RETURN false;
 END IF;
 IF p_message.message_kind='admin_notification_digest' THEN
  RETURN p_message.recipient IS NOT DISTINCT FROM public.get_user_delivery_email(p_message.recipient_user)
   AND coalesce(jsonb_array_length(public.notification_center_email_context_internal(p_message.notification_dispatch_id,p_message.recipient_user)->'items'),0)>0;
 END IF;

 PERFORM public.require_service_role();
 IF public.is_demo_occasion(p_message.occasion) THEN RETURN false; END IF;
 IF p_message.expires_at<=now() THEN RETURN false; END IF;
 IF p_message.message_kind='sign_in' AND EXISTS(SELECT 1 FROM public.occasion_users ou
   WHERE ou.occasion=p_message.occasion AND ou."user"=p_message.recipient_user AND (ou.is_editor OR ou.is_editor_view OR ou.is_manager)) THEN
  RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_INVITATION' THEN
  RETURN EXISTS(SELECT 1 FROM public.access_invitations i WHERE i.message_id=p_message.message_id
   AND i.accepted_at IS NULL AND public.access_invitation_valid_internal_v1(i)
   AND i.email=p_message.recipient AND i.occasion IS NOT DISTINCT FROM p_message.occasion AND i.unit=p_message.unit AND i.organization=p_message.organization);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_ACCESS_NOTICE' THEN
  RETURN public.can_manage_member_access_as_actor_internal_v1(p_message.producer_actor,
   CASE WHEN p_message.occasion IS NULL THEN 'unit' ELSE 'occasion' END,coalesce(p_message.occasion,p_message.unit))
   AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
   AND CASE WHEN p_message.occasion IS NULL THEN EXISTS(SELECT 1 FROM public.unit_users WHERE unit=p_message.unit AND "user"=p_message.recipient_user)
    ELSE EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=p_message.occasion AND "user"=p_message.recipient_user) END;
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND p.status='pending'
    AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_APPROVED' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organizations o ON o.id=u.organization
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND o.data->'UNIT_VERIFICATION_APPROVAL_EMAIL'='true'::jsonb
    AND p.status='verified' AND p.reviewed_organization_id=u.organization AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
    AND ((p.reviewed_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.organization_users ou
     WHERE ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin))
    OR (p.submitted_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.unit_users uu
     WHERE uu.unit=u.id AND uu."user"=p_message.recipient_user AND uu.is_manager))));
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_confirmation' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_opened' THEN
  RETURN public.sale_opening_intent_valid_internal(p_message);
 END IF;
 IF p_message.order_id IS NULL THEN
  IF p_message.recipient_user IS NOT NULL AND p_message.message_kind<>'deletion_complete' THEN
   IF p_message.message_kind<>'gotrue' AND public.get_user_delivery_email(p_message.recipient_user) IS DISTINCT FROM p_message.recipient THEN RETURN false; END IF;
   IF p_message.data ? 'sign_in_code_version' AND NOT EXISTS(SELECT 1 FROM public.sign_in_codes WHERE user_id=p_message.recipient_user AND version::text=p_message.data->>'sign_in_code_version' AND expires_at>now() AND consumed_at IS NULL AND attempts<5) THEN RETURN false; END IF;
   IF p_message.data ? 'password_version' AND NOT EXISTS(SELECT 1 FROM auth.users WHERE id=p_message.recipient_user AND encode(extensions.digest(encrypted_password,'sha256'),'hex')=p_message.data->>'password_version') THEN RETURN false; END IF;
   IF p_message.data ? 'reset_hash' AND NOT EXISTS(SELECT 1 FROM public.user_reset_token WHERE "user"=p_message.recipient_user AND encode(extensions.digest(token::text,'sha256'),'hex')=p_message.data->>'reset_hash') THEN RETURN false; END IF;
  END IF;
  IF p_message.data ? 'deletion_request' AND NOT EXISTS(SELECT 1 FROM public.account_deletion_requests WHERE id=(p_message.data->>'deletion_request')::uuid AND status IN ('email_pending','email_sent') AND expires_at>now()) THEN RETURN false; END IF;
  IF p_message.data ? 'google_attempt' AND NOT EXISTS(SELECT 1 FROM public.external_login_attempts WHERE id=(p_message.data->>'google_attempt')::uuid AND mailbox_hash=p_message.data->>'mailbox_hash' AND expires_at>now() AND NOT mailbox_verified) THEN RETURN false; END IF;
  RETURN true;
 END IF;
 SELECT * INTO v_order FROM eshop.orders WHERE id=p_message.order_id;
 IF v_order.id IS NULL OR v_order.occasion<>p_message.occasion THEN RETURN false; END IF;
 IF p_message.data->>'repair_payment_fingerprint' IS NOT NULL AND p_message.data->>'repair_payment_fingerprint' IS DISTINCT FROM public.order_email_payment_fingerprint(v_order.id) THEN RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN
  RETURN v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.order_overview_sources s JOIN eshop.waitlist_capabilities c USING(token_hash)
   WHERE s.command_id=(p_message.data->>'order_overview_command')::uuid AND c.kind='order_view'
   AND c.order_id=v_order.id AND c.form_id=v_order.form AND c.organization_id=p_message.organization
   AND c.revoked_at IS NULL AND c.expires_at>now() AND s.expires_at=c.expires_at);
 END IF;
 IF p_message.message_kind='waitlist_confirmation' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='waitlist_offer' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.waitlist_offers w JOIN eshop.waitlist_offer_slots s ON s.offer_id=w.id
   WHERE w.id=(p_message.data->>'offer_id')::uuid AND w.order_id=v_order.id AND w.expires_at>clock_timestamp() AND s.outcome='pending');
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  v_template_epoch:=coalesce((SELECT e.revision FROM eshop.payment_template_epochs e WHERE e.occasion_id=v_order.occasion),0);
  bank_enabled:=coalesce(public.payment_method_policy_enabled_internal(v_occ.unit,'bank'),false);
  IF p_message.data ? 'paymentTemplateEpoch' THEN
   IF (p_message.data->>'paymentTemplateEpoch')::bigint IS DISTINCT FROM v_template_epoch THEN RETURN false; END IF;
  ELSIF p_message.prepared IS NOT NULL AND (NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method)) THEN
   -- An encrypted legacy snapshot has no attestation for the current template.
   -- Preserve it as audit; a new authorized preparation must replace the intent.
   RETURN false;
  END IF;
  IF NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method) THEN
   template_audit:=public.payment_template_audit_internal(v_order.occasion);
   IF template_audit->'compatible' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  END IF;
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice') THEN
  IF p_message.data#>>'{collectionAction,policyRevision}' IS NULL THEN RETURN false; END IF;
  IF public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}' THEN RETURN false; END IF;
 END IF;
 IF p_message.data#>'{collectionAction,allowed}'='true'::jsonb THEN
 IF (
  public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb OR
  public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}') THEN RETURN false; END IF;
 END IF;
 IF p_message.message_kind='order_storno' THEN RETURN true; END IF;
 IF v_order.state IN ('storno','expired','preparing_payment') THEN RETURN false; END IF;
 IF p_message.message_kind='order_tickets'
  AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x."order"=v_order.id AND public.ticket_transfer_completed_internal(x.ticket))
  AND NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.tickets t ON t.id=x.ticket
    WHERE x."order"=v_order.id AND t.state IN ('paid','sent','used') AND NOT public.ticket_transfer_completed_internal(t.id)) THEN
  RETURN false;
 END IF;
 IF p_message.message_kind IN ('order_payment_notice','order_tickets') THEN
  IF EXISTS(SELECT 1 FROM eshop.payment_info WHERE id=v_order.payment_info AND public.payment_method_is_online_internal(payment_method))
   AND public.provider_order_payment_projection_internal(v_order.id)->>'admissionState' IS DISTINCT FROM 'valid' THEN RETURN false; END IF;
  RETURN v_order.state IN ('paid','sent') AND v_order.email_payment_version=p_message.source_version
   AND (p_message.data->>'manual'='true' OR v_order.data->>'email'=p_message.recipient);
 END IF;
 IF p_message.message_kind='order_confirmation' THEN
  RETURN public.order_checkout_email_kind_internal(v_order.id)='order_confirmation'
   AND v_order.state IN ('ordered','paid') AND v_order.email_payment_version=p_message.source_version
   AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='order_reminder' THEN
  IF public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  IF v_pi.payment_method<>'bank' OR v_pi.data#>>'{payment_policy,mode}'='none' THEN RETURN false; END IF;
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_form FROM public.forms WHERE id=v_order.form;
  SELECT x INTO v_feature FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='form';
  SELECT x INTO v_deposit FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='deposit';
  IF p_message.target_time<now()-interval '7 days' OR p_message.source_version IS DISTINCT FROM v_pi.email_reminder_version
   OR coalesce((v_feature->>'is_enabled')::boolean,false)=false
   OR coalesce((v_form.data->>'is_reminder_enabled')::boolean,(v_feature->>'reminder_is_enabled')::boolean,true)=false THEN RETURN false; END IF;
  IF (p_message.data->>'is_deposit_reminder')::boolean IS TRUE THEN
   RETURN v_order.state IN ('paid','sent') AND v_pi.deposit_amount IS NOT NULL AND coalesce(v_pi.paid,0)-coalesce(v_pi.returned,0)<v_pi.amount
    AND (v_deposit->>'is_enabled')::boolean IS TRUE AND v_deposit->>'deposit_deadline' IS DISTINCT FROM 'on_site';
  END IF;
  RETURN v_order.state='ordered' AND v_pi.deadline IS NOT NULL AND coalesce((v_pi.data->>'current_version_reminded')::boolean,false)=false;
 END IF;
 RETURN true;
END $$;
CREATE OR REPLACE FUNCTION public.claim_email() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_row public.email_messages; v_cap public.email_capacity; v_attempt uuid; v_token uuid:=extensions.gen_random_uuid(); v_wait integer;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO v_cap FROM public.email_capacity FOR UPDATE;
 PERFORM public.recover_email_leases();
 UPDATE public.email_capacity SET heartbeat_at=now() WHERE singleton;
 IF v_cap.paused OR v_cap.quota_at IS NULL OR v_cap.quota_at<now()-interval '15 minutes' OR v_cap.circuit_until>now()
  OR (SELECT count(*) FROM public.email_messages WHERE workflow_state='preparing' AND lease_until>now())>=v_cap.max_preparing THEN RETURN NULL; END IF;
 SELECT (x->>'base_limit')::integer INTO v_wait FROM jsonb_array_elements(public.abuse_effective_rules_v1('email.dispatch',NULL,NULL)->'rules') x;
 IF v_wait IS NULL THEN RAISE configuration_limit_exceeded USING MESSAGE='abuse_policy_missing'; END IF;
 SELECT * INTO v_row FROM public.email_messages m
 WHERE workflow_state IN ('pending','retry_wait') AND target_time<=now()
 AND (m.prepared IS NOT NULL OR m.message_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue','order_confirmation')
  OR (SELECT count(*) FROM public.email_messages heavy WHERE heavy.workflow_state='preparing' AND heavy.lease_until>now() AND heavy.prepared IS NULL
   AND heavy.message_kind NOT IN ('registration','sign_in','reset_password','google_mailbox','gotrue','order_confirmation'))<greatest(1,v_cap.max_preparing-1))
 AND (m.message_kind NOT IN ('webmail','buyer_notice','newsletter') OR NOT EXISTS(
  SELECT 1 FROM public.email_messages bulk WHERE bulk.message_kind IN ('webmail','buyer_notice','newsletter')
   AND bulk.workflow_state='preparing' AND bulk.lease_until>now()))
 AND NOT EXISTS(SELECT 1 FROM public.email_messages prior WHERE prior.order_id=m.order_id AND prior.message_kind='order_confirmation'
  AND m.message_kind<>'order_confirmation' AND prior.workflow_state NOT IN ('accepted','cancelled','expired'))
 ORDER BY CASE WHEN m.message_kind='webmail' THEN 85 WHEN m.message_kind='newsletter' THEN 95 WHEN m.message_kind='buyer_notice' THEN 90 WHEN m.message_kind='admin_notification_digest' THEN 80 WHEN m.created_at<=now()-make_interval(secs=>v_wait) THEN 0 ELSE priority END,
 (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.organization=m.organization AND served.last_claimed_at IS NOT NULL) NULLS FIRST,
 CASE WHEN m.unit IS NULL THEN (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.organization=m.organization AND served.unit IS NULL AND served.last_claimed_at IS NOT NULL)
 ELSE (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.unit=m.unit AND served.last_claimed_at IS NOT NULL) END NULLS FIRST,target_time,id FOR UPDATE SKIP LOCKED LIMIT 1;
 IF v_row.id IS NULL THEN RETURN NULL; END IF;
 IF NOT public.email_intent_valid(v_row) THEN
  UPDATE public.email_messages SET workflow_state=CASE WHEN expires_at<=now() THEN 'expired' ELSE 'cancelled' END,last_error=CASE WHEN v_row.message_kind='admin_notification_digest' AND v_row.recipient IS DISTINCT FROM public.get_user_delivery_email(v_row.recipient_user) THEN 'destination_changed' ELSE 'intent_invalid' END WHERE id=v_row.id;
  RETURN jsonb_build_object('skipped',true);
 END IF;
 IF v_row.message_kind='admin_notification_digest' AND v_row.prepared IS NULL THEN
  PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.notification.prepare',NULL,NULL),
   jsonb_build_object('global','all','recipient',v_row.recipient_user::text));
 END IF;
 UPDATE public.email_messages SET workflow_state='preparing',last_claimed_at=now(),lease_token=v_token,lease_until=now()+interval '90 seconds' WHERE id=v_row.id RETURNING * INTO v_row;
 INSERT INTO public.email_attempts(message_id,lease_token,state) VALUES(v_row.message_id,v_token,'preparing') RETURNING attempt_id INTO v_attempt;
 RETURN to_jsonb(v_row)||jsonb_build_object('attempt_id',v_attempt);
END $$;
CREATE OR REPLACE FUNCTION public.begin_email_send(p_attempt uuid,p_token uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_attempt public.email_attempts; v_row public.email_messages; v_cap public.email_capacity; v_rate numeric; v_daily numeric; v_used numeric; v_detail text; v_retry integer; v_bulk_fenced boolean:=true;
BEGIN
 PERFORM public.require_service_role();
 PERFORM 1 FROM public.notification_center_email_profiles p JOIN public.email_messages m ON m.recipient_user=p.recipient
 JOIN public.email_attempts a ON a.message_id=m.message_id WHERE a.attempt_id=p_attempt AND m.message_kind='admin_notification_digest' FOR UPDATE OF p;

 PERFORM public.payment_policy_fence_internal(m.organization) FROM public.email_messages m
 JOIN public.email_attempts a ON a.message_id=m.message_id WHERE a.attempt_id=p_attempt AND m.order_id IS NOT NULL;
 PERFORM 1 FROM public.forms f JOIN public.sale_opening_campaigns c ON c.form_id=f.id
  JOIN public.email_messages m ON m.data->>'campaign_id'=c.id::text
  JOIN public.email_attempts a ON a.message_id=m.message_id
  WHERE a.attempt_id=p_attempt AND m.message_kind IN ('sale_opening_opened') FOR UPDATE OF f;
 SELECT m.* INTO v_row FROM public.email_messages m JOIN public.email_attempts a ON a.message_id=m.message_id
  WHERE a.attempt_id=p_attempt AND a.lease_token=p_token AND a.state='preparing' AND m.message_kind IN ('buyer_notice','newsletter');
 IF FOUND THEN
  v_bulk_fenced:=CASE WHEN v_row.message_kind='newsletter' THEN public.try_lock_newsletter_intent_internal(v_row)
   ELSE public.try_lock_buyer_email_intent_internal(v_row) END;
 END IF;
 SELECT * INTO v_cap FROM public.email_capacity FOR UPDATE;
 SELECT * INTO v_attempt FROM public.email_attempts WHERE attempt_id=p_attempt;
 SELECT * INTO v_row FROM public.email_messages WHERE message_id=v_attempt.message_id;
 IF v_row.order_id IS NOT NULL THEN PERFORM 1 FROM eshop.orders WHERE id=v_row.order_id FOR UPDATE; END IF;
 SELECT * INTO v_attempt FROM public.email_attempts WHERE attempt_id=p_attempt FOR UPDATE;
 SELECT * INTO v_row FROM public.email_messages WHERE message_id=v_attempt.message_id FOR UPDATE;
 IF v_attempt.lease_token IS DISTINCT FROM p_token OR v_row.lease_token IS DISTINCT FROM p_token THEN RAISE EXCEPTION 'stale_email_attempt'; END IF;
 IF v_attempt.state<>'preparing' THEN RETURN jsonb_build_object('disposition','replay','state',v_attempt.state); END IF;
 IF v_row.workflow_state<>'preparing' OR v_row.lease_until<=now() OR v_row.prepared IS NULL THEN RAISE EXCEPTION 'stale_email_attempt'; END IF;
 IF NOT v_bulk_fenced THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now()+interval '1 second',
   lease_token=NULL,lease_until=NULL,last_error='source_lock_deferred' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='source_lock_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 IF NOT public.email_intent_valid(v_row) OR EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(v_row.recipient)) THEN
  UPDATE public.email_messages SET last_error=CASE WHEN v_row.message_kind='admin_notification_digest' AND v_row.recipient IS DISTINCT FROM public.get_user_delivery_email(v_row.recipient_user) THEN 'destination_changed' ELSE 'intent_invalid' END,workflow_state=CASE WHEN EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(v_row.recipient)) THEN 'suppressed' ELSE 'cancelled' END WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now() WHERE attempt_id=p_attempt;
  PERFORM public.notification_center_email_internal(v_row.message_id);
  RETURN jsonb_build_object('disposition','cancelled');
 END IF;
 -- A partial acceptance can change a queued offer after its rendered snapshot
 -- was cached. Re-render within this same queue before granting a send permit.
 IF v_row.message_kind='waitlist_offer' AND
  (v_row.post_action->>'waitlist_pending_count')::bigint IS DISTINCT FROM
  (SELECT count(*) FROM eshop.waitlist_offer_slots
   WHERE offer_id=(v_row.data->>'offer_id')::uuid AND outcome='pending') THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now(),
   prepared=NULL,prepared_hash=NULL,prepared_at=NULL,
   post_action=post_action-'waitlist_pending_count',lease_token=NULL,lease_until=NULL,
   last_error='offer_snapshot_changed' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),
   error_code='offer_snapshot_changed' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 -- Only unstarted provider attempts can discard a stale Wallet snapshot.
 IF v_row.message_kind='order_tickets' AND v_row.post_action->>'wallet_fingerprint'
  IS DISTINCT FROM public.ticket_wallet_fingerprint(v_row.occasion) THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now(),prepared=NULL,prepared_hash=NULL,prepared_at=NULL,
   post_action=post_action-'wallet_fingerprint',lease_token=NULL,lease_until=NULL,last_error='wallet_snapshot_changed' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='wallet_snapshot_changed' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 BEGIN
 v_rate:=CASE WHEN v_cap.shared_account THEN least(v_cap.max_rate*0.8,v_cap.allocated_rate) ELSE v_cap.max_rate*0.8 END*v_cap.rate_factor;
 v_daily:=CASE WHEN v_cap.shared_account THEN least(v_cap.daily_quota,v_cap.allocated_daily) ELSE v_cap.daily_quota END*0.9;
 -- Count all local starts since snapshot plus provider's rolling usage; conservative during drift.
 SELECT count(*) INTO v_used FROM public.email_attempts WHERE began_at>now()-interval '24 hours' AND (began_at>v_cap.quota_at OR state IN ('sending','unknown')) AND state IN ('sending','accepted','unknown');
 IF v_cap.paused OR v_cap.quota_at IS NULL OR v_cap.quota_at<now()-interval '15 minutes' OR v_rate IS NULL OR v_rate<=0 OR v_daily IS NULL
 OR (v_cap.shared_account AND (v_cap.allocated_rate IS NULL OR v_cap.allocated_daily IS NULL)) OR v_cap.provider_sent_24h+v_used>=v_daily
 OR (v_row.message_kind IN ('webmail','buyer_notice','newsletter') AND (
     v_cap.provider_sent_24h+v_used>=public.buyer_email_daily_ceiling_internal(v_cap)
     OR EXISTS(SELECT 1 FROM public.email_messages m WHERE m.message_kind IN ('webmail','buyer_notice','newsletter')
       AND m.workflow_state='sending' AND m.lease_until>now())
     OR EXISTS(SELECT 1 FROM public.email_messages m WHERE m.admission_class IN ('auth','commitment','transactional')
       AND ((m.workflow_state IN ('pending','retry_wait') AND m.target_time<=now())
         OR (m.workflow_state='preparing' AND m.lease_until>now()))
       AND (m.expires_at IS NULL OR m.expires_at>now()))))
 OR (v_row.message_kind='newsletter' AND (EXISTS(
   SELECT 1 FROM public.email_attempts a JOIN public.email_messages m ON m.message_id=a.message_id
   WHERE a.began_at>clock_timestamp()-interval '1 second' AND m.message_kind='newsletter'
 ) OR EXISTS(
   SELECT 1 FROM public.email_messages m WHERE m.organization=v_row.organization AND m.message_kind='newsletter'
    AND m.complained_at>now()-interval '24 hours'
 )))
 OR v_cap.next_send_at>now() OR v_cap.circuit_until>now()
 OR (v_cap.provider_outage_streak>0 AND v_cap.probe_until>now())
 OR (SELECT count(*) FROM public.email_messages WHERE workflow_state='sending' AND lease_until>now())>=v_cap.max_sending THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=greatest(now()+interval '1 second',coalesce(v_cap.next_send_at,now()),coalesce(v_cap.circuit_until,now()),coalesce(v_cap.probe_until,now())),lease_token=NULL,lease_until=NULL,last_error='capacity_deferred' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='capacity_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 -- Recipient admission at enqueue does not protect against many future intents
 -- converging on one date. Meter the actual fenced send, with separate essential
 -- classes so ordinary bulk cannot consume Auth or accepted-order capacity.
 BEGIN
  PERFORM public.charge_email_send_recipient_internal_v1(v_row);
 EXCEPTION WHEN SQLSTATE 'PT429' THEN
  GET STACKED DIAGNOSTICS v_detail=PG_EXCEPTION_DETAIL;
  v_retry:=greatest(coalesce((v_detail::jsonb->>'retryAfterSeconds')::integer,60),1);
  UPDATE public.email_messages SET workflow_state='pending',target_time=now()+make_interval(secs=>v_retry),lease_token=NULL,lease_until=NULL,last_error='recipient_deferred' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='recipient_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END;
 UPDATE public.email_capacity SET next_send_at=clock_timestamp()+make_interval(secs=>(1/v_rate)::double precision),
 probe_until=CASE WHEN provider_outage_streak>0 THEN now()+interval '90 seconds' ELSE NULL END,
 probe_attempt=CASE WHEN provider_outage_streak>0 THEN p_attempt ELSE NULL END WHERE singleton;
 IF v_row.message_kind='admin_notification_digest' THEN
  WITH context AS MATERIALIZED(SELECT public.notification_center_email_context_internal(v_row.notification_dispatch_id,v_row.recipient_user) value),
  decision AS MATERIALIZED(SELECT CASE
   WHEN value IS NULL OR jsonb_array_length(value->'items')=0 THEN 'cancelled'
   WHEN value->>'address' IS DISTINCT FROM v_row.recipient THEN 'destination_changed'
   WHEN value->>'fingerprint' IS DISTINCT FROM v_row.post_action->>'notification_fingerprint' THEN 'snapshot_changed'
   ELSE 'send' END action FROM context),
  attempt AS(UPDATE public.email_attempts SET state=CASE WHEN decision.action='send' THEN 'sending' ELSE 'cancelled' END,
   began_at=CASE WHEN decision.action='send' THEN now() END,
   error_code=CASE WHEN decision.action<>'send' THEN decision.action END FROM decision WHERE attempt_id=p_attempt)
  UPDATE public.email_messages SET workflow_state=CASE WHEN decision.action='send' THEN 'sending' WHEN decision.action='snapshot_changed' THEN 'pending' ELSE 'cancelled' END,
   prepared=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared END,
   prepared_hash=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared_hash END,
   prepared_at=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared_at END,
   post_action=CASE WHEN decision.action='snapshot_changed' THEN post_action-'notification_fingerprint' ELSE post_action END,
   attempt_count=attempt_count+(decision.action='send')::integer,
   last_error=CASE WHEN decision.action<>'send' THEN decision.action END,
   lease_token=CASE WHEN decision.action='send' THEN lease_token END,
   lease_until=CASE WHEN decision.action='send' THEN lease_until END
   FROM decision WHERE id=v_row.id RETURNING last_error INTO v_detail;
  IF v_detail IS NOT NULL THEN
   RAISE SQLSTATE 'PN001' USING MESSAGE=v_detail;
  END IF;
 ELSE
  UPDATE public.email_attempts SET state='sending',began_at=now() WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state='sending',attempt_count=attempt_count+1,
   tracking_policy=CASE WHEN v_row.message_kind<>'newsletter' THEN tracking_policy
    WHEN v_row.post_action->>'tracking_policy' IN ('open','engagement')
     AND public.newsletter_activity_allowed_internal(v_row) THEN v_row.post_action->>'tracking_policy'
    ELSE 'disabled' END
   WHERE id=v_row.id RETURNING tracking_policy INTO v_row.tracking_policy;
 END IF;
 RETURN jsonb_build_object('disposition','send','message',to_jsonb(v_row));
 EXCEPTION WHEN SQLSTATE 'PN001' THEN
  -- Metering, capacity reservation and final state changes roll back together.
  GET STACKED DIAGNOSTICS v_detail=MESSAGE_TEXT;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code=v_detail WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state=CASE WHEN v_detail='snapshot_changed' THEN 'pending' ELSE 'cancelled' END,
   target_time=now(),prepared=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared END,
   prepared_hash=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared_hash END,
   prepared_at=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared_at END,
   post_action=post_action-'notification_fingerprint',lease_token=NULL,lease_until=NULL,last_error=v_detail WHERE id=v_row.id;
  RETURN jsonb_build_object('disposition',CASE WHEN v_detail='snapshot_changed' THEN 'deferred' ELSE 'cancelled' END);
 END;

END $$;
