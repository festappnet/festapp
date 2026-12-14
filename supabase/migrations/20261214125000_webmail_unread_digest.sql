-- Optional tenant-scoped summaries for unread live mail. No tenant activation.

-- SOURCE: webmail/unread_digest.sql
-- Provision only the reviewed tenant after its configured unit sender is verified.
-- No activation, backfill, public RPC, or independent scheduler in this migration.
ALTER TABLE mail.webmail_settings
 ADD COLUMN digest_age_hours integer NOT NULL DEFAULT 48 CHECK(digest_age_hours BETWEEN 24 AND 168),
 ADD COLUMN digest_interval_hours integer NOT NULL DEFAULT 24 CHECK(digest_interval_hours BETWEEN 24 AND 168);
CREATE TABLE mail.webmail_digest_config (
 organization bigint PRIMARY KEY REFERENCES mail.webmail_settings ON DELETE CASCADE,
 started_at timestamptz, unit_id bigint NOT NULL REFERENCES public.units ON DELETE CASCADE,
 sender_id uuid NOT NULL REFERENCES public.organizer_email_senders ON DELETE CASCADE,
 mail_origin text NOT NULL CHECK(mail_origin ~ '^https://[a-z0-9.-]+$')
);
CREATE TABLE mail.webmail_digest_profiles (
 organization bigint NOT NULL REFERENCES mail.webmail_settings ON DELETE CASCADE,
 actor uuid NOT NULL REFERENCES public.user_info ON DELETE CASCADE,
 enabled boolean NOT NULL DEFAULT true, since_at timestamptz NOT NULL DEFAULT '-infinity',
 due_at timestamptz, next_allowed timestamptz NOT NULL DEFAULT '-infinity',
 last_message uuid, PRIMARY KEY(organization,actor)
);
CREATE INDEX webmail_digest_due ON mail.webmail_digest_profiles(due_at) WHERE due_at IS NOT NULL;
-- One opportunity for each reader at live intake. Removing membership also
-- invalidates pending evidence, including when a grant is subsequently restored.
CREATE TABLE mail.webmail_digest_items (
 organization bigint NOT NULL, actor uuid NOT NULL, mailbox uuid NOT NULL, item uuid NOT NULL,
 received_at timestamptz NOT NULL, dispatch uuid,
 PRIMARY KEY(mailbox,item,actor),
 FOREIGN KEY(organization,actor) REFERENCES mail.webmail_digest_profiles ON DELETE CASCADE,
 FOREIGN KEY(organization,mailbox) REFERENCES mail.webmail_boxes(organization,id) ON DELETE CASCADE,
 FOREIGN KEY(mailbox,actor) REFERENCES mail.webmail_members ON DELETE CASCADE,
 FOREIGN KEY(mailbox,item) REFERENCES mail.webmail_items ON DELETE CASCADE
);
CREATE INDEX webmail_digest_pending ON mail.webmail_digest_items(organization,actor,received_at,mailbox,item) WHERE dispatch IS NULL;
CREATE INDEX webmail_digest_dispatch ON mail.webmail_digest_items(dispatch) WHERE dispatch IS NOT NULL;
CREATE INDEX webmail_digest_expire ON mail.webmail_digest_items(received_at);
CREATE INDEX webmail_digest_grants ON mail.webmail_digest_items(mailbox,actor);
ALTER TABLE mail.webmail_digest_config ENABLE ROW LEVEL SECURITY;
ALTER TABLE mail.webmail_digest_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE mail.webmail_digest_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_digest_config,mail.webmail_digest_profiles,mail.webmail_digest_items FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_digest_receive_internal(p_box uuid,p_item uuid)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE org bigint; age_interval interval; receipt timestamptz:=clock_timestamp();
BEGIN
 SELECT b.organization,make_interval(hours=>s.digest_age_hours) INTO org,age_interval FROM mail.webmail_boxes b
 JOIN mail.webmail_digest_config c ON c.organization=b.organization AND c.started_at<=receipt
 JOIN mail.webmail_settings s ON s.organization=b.organization AND s.enabled AND s.receive
 WHERE b.id=p_box;
 IF NOT FOUND THEN RETURN; END IF;
 WITH readers AS (
  INSERT INTO mail.webmail_digest_profiles AS p(organization,actor,due_at)
  SELECT org,m.actor,receipt+age_interval FROM mail.webmail_members m
  WHERE m.mailbox=p_box AND public.can_read_webmail(p_box,m.actor) ORDER BY m.actor
  ON CONFLICT(organization,actor) DO UPDATE
  SET due_at=greatest(p.next_allowed,least(p.due_at,excluded.due_at))
  WHERE p.enabled AND p.since_at<=receipt RETURNING actor
 )
 INSERT INTO mail.webmail_digest_items(organization,actor,mailbox,item,received_at)
 SELECT org,actor,p_box,p_item,receipt FROM readers ON CONFLICT DO NOTHING;
END $$;
REVOKE ALL ON FUNCTION public.webmail_digest_receive_internal(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Called for a bounded, server-assigned dispatch on collection, claim and send.
CREATE OR REPLACE FUNCTION public.webmail_digest_snapshot_internal(p_org bigint,p_actor uuid,p_dispatch uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH recipient AS MATERIALIZED (
  SELECT c.unit_id,c.mail_origin,s.digest_age_hours,s.digest_interval_hours,public.get_user_delivery_email(p_actor) address,
   greatest(c.started_at,p.since_at) cutoff
  FROM mail.webmail_digest_profiles p
  JOIN mail.webmail_digest_config c USING(organization)
  JOIN mail.webmail_settings s USING(organization)
  JOIN public.user_info u ON u.id=p.actor AND u.organization=p.organization
  JOIN auth.users a ON a.id=u.id AND CASE WHEN u.email_readonly ~ '^[^@[:space:]]+@[^@[:space:]]+$'
    AND octet_length(u.organization::text||'+'||u.email_readonly)<=254
   THEN a.email=public.format_auth_email(u.organization,u.email_readonly) ELSE false END
  WHERE p.organization=p_org AND p.actor=p_actor AND p.enabled AND s.enabled AND s.receive
   AND c.started_at<=statement_timestamp()
   AND public.organizer_order_sender_internal(c.unit_id,p_org)->>'id'=c.sender_id::text
 ), boxes AS (
  SELECT x.mailbox,a.address,count(*) AS unread
  FROM mail.webmail_digest_items x JOIN recipient r ON x.received_at>=r.cutoff
  JOIN mail.webmail_items i ON i.mailbox=x.mailbox AND i.id=x.item
  JOIN mail.webmail_addresses a ON a.mailbox=x.mailbox AND a.is_primary
  JOIN mail.webmail_domains d ON d.domain=a.domain AND d.receive
  LEFT JOIN mail.webmail_flags f ON f.mailbox=x.mailbox AND f.item=x.item AND f.actor=x.actor
  WHERE x.dispatch=p_dispatch AND x.actor=p_actor AND x.organization=p_org
   AND x.received_at<=statement_timestamp()-make_interval(hours=>r.digest_age_hours)
   AND x.received_at>statement_timestamp()-interval '21 days'
   AND i.kind='received' AND i.folder='inbox' AND i.deleted_at IS NULL AND i.trashed_at IS NULL
   AND i.purged_at IS NULL
   AND NOT coalesce(f.seen,false) AND public.can_read_webmail(x.mailbox,p_actor)
  GROUP BY x.mailbox,a.address
 )
 SELECT jsonb_build_object('address',r.address,'unit',r.unit_id,'payload',jsonb_build_object(
   'dispatch',p_dispatch,'origin',r.mail_origin,'ageHours',r.digest_age_hours,'intervalHours',r.digest_interval_hours,
   'boxes',(SELECT jsonb_agg(jsonb_build_object('id',mailbox,'address',address,'count',unread) ORDER BY mailbox) FROM boxes)))
 FROM recipient r WHERE public.email_address_is_valid(r.address) AND EXISTS(SELECT 1 FROM boxes)
 AND NOT EXISTS(SELECT 1 FROM mail.webmail_addresses WHERE address=r.address);
$$;
REVOKE ALL ON FUNCTION public.webmail_digest_snapshot_internal(bigint,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_digest_valid_internal(m public.email_messages)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT coalesce(m.expires_at>statement_timestamp() AND m.tracking_policy='disabled'
  AND EXISTS(SELECT 1 FROM mail.webmail_digest_profiles p WHERE p.organization=m.organization
   AND p.actor=m.recipient_user AND p.last_message=m.message_id)
  AND public.webmail_digest_snapshot_internal(m.organization,m.recipient_user,(m.data->>'dispatch')::uuid)
    =jsonb_build_object('address',m.recipient,'unit',m.unit,'payload',m.data),false);
$$;
REVOKE ALL ON FUNCTION public.webmail_digest_valid_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.enqueue_webmail_digests_internal(p_limit integer)
RETURNS integer LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE p mail.webmail_digest_profiles; age_interval interval; spacing interval; prior public.email_messages; snap jsonb; batch uuid;
 result jsonb; n integer:=0; next_due timestamptz; at_time timestamptz:=statement_timestamp();
BEGIN
 DELETE FROM mail.webmail_digest_items WHERE ctid IN (
  SELECT ctid FROM mail.webmail_digest_items WHERE received_at<=at_time-interval '21 days'
  ORDER BY received_at LIMIT 500 FOR UPDATE SKIP LOCKED);
 FOR p IN SELECT * FROM mail.webmail_digest_profiles WHERE due_at<=at_time ORDER BY due_at
  LIMIT least(greatest(1,p_limit),10) FOR UPDATE SKIP LOCKED LOOP
  SELECT make_interval(hours=>s.digest_age_hours),make_interval(hours=>s.digest_interval_hours)
   INTO age_interval,spacing FROM mail.webmail_settings s WHERE s.organization=p.organization;
  SELECT * INTO prior FROM public.email_messages WHERE message_id=p.last_message;
  IF prior.workflow_state IN ('blocked','pending','preparing','sending','retry_wait','unknown') THEN
   UPDATE mail.webmail_digest_profiles SET due_at=at_time+interval '1 hour'
   WHERE organization=p.organization AND actor=p.actor;
   CONTINUE;
  END IF;
  IF prior.accepted_at>at_time-spacing THEN
   UPDATE mail.webmail_digest_profiles SET next_allowed=prior.accepted_at+spacing,
    due_at=prior.accepted_at+spacing WHERE organization=p.organization AND actor=p.actor;
   CONTINUE;
  END IF;
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_digest_config c JOIN mail.webmail_settings s USING(organization)
    WHERE c.organization=p.organization AND c.started_at<=at_time AND s.enabled AND s.receive
     AND public.organizer_order_sender_internal(c.unit_id,c.organization)->>'id'=c.sender_id::text) THEN
   UPDATE mail.webmail_digest_profiles SET due_at=at_time+interval '1 hour'
    WHERE organization=p.organization AND actor=p.actor;
   CONTINUE;
  END IF;
  BEGIN
   IF prior.workflow_state='cancelled' AND prior.last_error='intent_invalid'
     AND prior.accepted_at IS NULL AND prior.attempt_count=0 THEN
    UPDATE mail.webmail_digest_items SET dispatch=NULL
     WHERE dispatch=(prior.data->>'dispatch')::uuid AND actor=p.actor AND organization=p.organization
      AND received_at>=p.since_at;
    p.last_message:=NULL;
   END IF;
   batch:=gen_random_uuid();
   WITH chosen AS (
    SELECT ctid FROM mail.webmail_digest_items WHERE organization=p.organization AND actor=p.actor
     AND dispatch IS NULL AND received_at<=at_time-age_interval
    ORDER BY received_at,mailbox,item LIMIT 250
   )
   UPDATE mail.webmail_digest_items SET dispatch=batch WHERE ctid IN (SELECT ctid FROM chosen);
   snap:=public.webmail_digest_snapshot_internal(p.organization,p.actor,batch);
   IF snap IS NOT NULL THEN
    result:=public.enqueue_email('webmail_unread_digest',jsonb_build_object('organization',p.organization,
     'unit',snap->'unit','recipient_user',p.actor),snap->>'address',snap->'payload',
     'webmail-unread:'||batch,'WEBMAIL_UNREAD_DIGEST',now(),at_time+interval '12 hours');
    p.next_allowed:=at_time+spacing;
    p.last_message:=(result->>'message_id')::uuid;
    n:=n+1;
   END IF;
   SELECT min(received_at)+age_interval INTO next_due FROM mail.webmail_digest_items
    WHERE organization=p.organization AND actor=p.actor AND dispatch IS NULL;
   -- Revisit a queued batch even without new mail. A cancelled snapshot
   -- may still contain unread items in another mailbox.
   UPDATE mail.webmail_digest_profiles SET last_message=p.last_message,next_allowed=p.next_allowed,
    due_at=CASE WHEN snap IS NOT NULL THEN p.next_allowed
     WHEN next_due IS NOT NULL THEN greatest(p.next_allowed,next_due) END
    WHERE organization=p.organization AND actor=p.actor;
  EXCEPTION WHEN SQLSTATE 'PT429' THEN
   UPDATE mail.webmail_digest_profiles SET due_at=at_time+interval '1 hour'
    WHERE organization=p.organization AND actor=p.actor;
  END;
 END LOOP;
 RETURN n;
END $$;
REVOKE ALL ON FUNCTION public.enqueue_webmail_digests_internal(integer) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: webmail/projections.sql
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

-- SOURCE: webmail/transport.sql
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
 content_data:=public.webmail_reference_data_internal(p_data)||jsonb_build_object('from',coalesce(p_data->>'from',''),'to',coalesce(p_data->'to','[]'),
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
 IF destination='inbox' AND p_data->'digestEligible'='true' THEN
  BEGIN
   PERFORM public.webmail_digest_receive_internal(box,new_id);
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target) VALUES(b.organization,'digest_capture_failed',box,new_id::text);
  END;
 END IF;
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
 IF destination NOT IN ('trash','spam') THEN
  BEGIN
   PERFORM public.webmail_enqueue_incoming_push_internal(box,new_id);
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target)
    VALUES(b.organization,'incoming_push_failed',box,new_id::text);
  END;
 END IF;
 RETURN jsonb_build_object('mailboxId',box,'id',new_id,'duplicate',false);
END $$;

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
   digest_age_hours=coalesce((p_data->>'digestAgeHours')::integer,digest_age_hours),
   digest_interval_hours=coalesce((p_data->>'digestIntervalHours')::integer,digest_interval_hours),
   trash_retention_days=coalesce((p_data->>'trashRetentionDays')::int,trash_retention_days),
   mailbox_quota_bytes=coalesce((p_data->>'mailboxQuotaBytes')::bigint,mailbox_quota_bytes),
   mobile_android=coalesce((p_data->>'mobileAndroid')::boolean,mobile_android) WHERE organization=org;
  IF p_data ?| ARRAY['digestAgeHours','digestIntervalHours'] THEN
   -- Re-evaluate the oldest pending receipt against the new thresholds on the next tick.
   UPDATE mail.webmail_digest_profiles SET due_at=statement_timestamp()
    WHERE organization=org AND due_at IS NOT NULL;
  END IF;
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
 IF p_action='search_mailboxes' THEN
  RETURN public.webmail_search_mailboxes_internal((p_data->>'organization')::bigint,who,p_data);
 END IF;
 IF p_action IN ('admin','configure','domain','mailbox','member','organization_users','user_mailboxes') THEN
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
     -- System workflows use their own queue. Vacation replies are mailbox
     -- items and remain in their threads, but are not personal Sent mail.
     WHEN new_folder='sent' THEN x.content->'automatic' IS DISTINCT FROM 'true'::jsonb
      AND public.webmail_item_internal(x,who)->>'folder'='sent'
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
  IF p_data ? 'unreadDigest' THEN
   IF jsonb_typeof(p_data->'unreadDigest') IS DISTINCT FROM 'boolean' OR NOT EXISTS(
    SELECT 1 FROM mail.webmail_digest_config WHERE organization=b.organization AND started_at<=statement_timestamp())
    THEN RAISE EXCEPTION 'webmail_invalid_settings'; END IF;
   INSERT INTO mail.webmail_digest_profiles AS p(organization,actor,enabled,since_at)
   VALUES(b.organization,who,(p_data->>'unreadDigest')::boolean,clock_timestamp())
   ON CONFLICT(organization,actor) DO UPDATE SET enabled=excluded.enabled,since_at=excluded.since_at,due_at=NULL
    WHERE p.enabled IS DISTINCT FROM excluded.enabled;
  END IF;
  UPDATE mail.webmail_members SET notify=coalesce((p_data->>'notify')::boolean,notify),
   extended_preview=coalesce((p_data->>'extendedPreview')::boolean,extended_preview),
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
 IF (v_org IS NULL AND p_kind<>'admin_notification_digest') OR p_kind NOT IN ('webmail','webmail_unread_digest','newsletter','buyer_notice','admin_notification_digest','order_confirmation','order_payment_notice','order_tickets','order_reminder','order_update','order_storno','custom','registration','sign_in','reset_password','app_links','deletion_confirm','deletion_complete','google_mailbox','gotrue','waitlist_confirmation','waitlist_offer','sale_opening_opened')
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
 IF p_kind='webmail_unread_digest' AND (
   v_unit IS NULL OR v_occ IS NOT NULL OR p_order IS NOT NULL OR p_expires IS NULL
   OR p_code IS DISTINCT FROM 'WEBMAIL_UNREAD_DIGEST'
   OR p_dedupe IS DISTINCT FROM 'webmail-unread:'||(p_data->>'dispatch')
   OR public.webmail_digest_snapshot_internal(v_org,(p_context->>'recipient_user')::uuid,(p_data->>'dispatch')::uuid)
    IS DISTINCT FROM jsonb_build_object('address',p_recipient,'unit',v_unit,'payload',p_data))
 THEN RAISE EXCEPTION 'email_recipient_scope_mismatch'; END IF;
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
 IF p_message.message_kind='webmail_unread_digest' THEN
  PERFORM public.require_service_role();
  RETURN public.webmail_digest_valid_internal(p_message);
 END IF;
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
CREATE OR REPLACE FUNCTION public.recover_email_delivery() RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 -- Admit a bounded batch before taking the global worker gate.
 PERFORM public.continue_newsletters_internal();
 BEGIN
  PERFORM public.enqueue_webmail_digests_internal(10);
 EXCEPTION WHEN OTHERS THEN
  -- Keep unrelated recovery available even if a tenant configuration fails.
  RAISE WARNING 'webmail_digest_recovery_failed %',SQLSTATE;
 END;
 PERFORM 1 FROM public.email_capacity FOR UPDATE;
 PERFORM public.recover_email_leases();
 UPDATE public.email_messages SET workflow_state='expired',lease_token=NULL,lease_until=NULL
 WHERE expires_at<now() AND workflow_state IN ('pending','retry_wait','blocked','preparing');
 -- Erase sensitive body after terminal state/expiry; retain correlation and dedupe tombstones.
 UPDATE public.email_messages SET prepared=NULL,data=CASE WHEN message_kind='webmail_unread_digest'
  THEN jsonb_build_object('dispatch',data->'dispatch') ELSE data-'ciphertext' END
 WHERE message_kind IN ('webmail_unread_digest','registration','sign_in','reset_password','google_mailbox','gotrue','deletion_confirm','deletion_complete','sale_opening_opened','newsletter')
 AND (workflow_state IN ('accepted','dead','cancelled','suppressed','expired') OR expires_at<now()) AND prepared IS NOT NULL;
 UPDATE public.email_messages SET prepared=NULL,data=jsonb_build_object('command_id',data->'command_id')
 WHERE created_at<now()-interval '30 days' AND workflow_state IN ('accepted','dead','cancelled','suppressed','expired') AND prepared IS NOT NULL;
 PERFORM public.notification_center_prepared_invalidate(e.id) FROM public.email_messages m JOIN public.notification_center_events e
  ON e.organization=m.organization AND e.kind='email_problem' AND e.data->>'messageId'=m.message_id::text
  WHERE m.message_kind='sale_opening_opened' AND m.expires_at<now()-interval '30 days' AND m.workflow_state NOT IN ('sending','unknown') AND m.recipient IS NOT NULL;
 UPDATE public.email_messages SET recipient=NULL,prepared=NULL,data='{}'
 WHERE message_kind IN ('sale_opening_opened','newsletter') AND expires_at<now()-interval '30 days'
 AND workflow_state NOT IN ('sending','unknown');
 UPDATE public.newsletter_runs run SET content='{}',render_context='{}'
 WHERE run.expires_at<now()-interval '30 days'
   AND run.content<>'{}'::jsonb
   AND NOT EXISTS(SELECT FROM public.newsletter_campaigns c WHERE c.id=run.campaign_id
     AND c.confirm_id=run.id AND c.state='queued' AND c.next_batch_at IS NOT NULL)
   AND NOT EXISTS(SELECT 1 FROM public.newsletter_recipients r JOIN public.email_messages m ON m.message_id=r.message_id
     WHERE r.run_id=run.id AND m.workflow_state IN ('pending','retry_wait','blocked','preparing','sending','unknown'));
 PERFORM public.maintain_buyer_email_internal();
 DELETE FROM public.email_confirmation_receipts WHERE expires_at<now();
 DELETE FROM public.email_delivery_events WHERE received_at<now()-interval '90 days';
 PERFORM public.apply_email_post_actions();
 PERFORM public.reconcile_email_events();
 PERFORM public.wake_email_worker();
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
 SELECT id,message_id,message_kind,recipient,order_id,(SELECT o.order_symbol FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion WHERE o.id=m.order_id AND oc.organization=m.organization AND o.occasion=m.occasion) order_symbol,created_at,accepted_at,delivered_at,bounced_at,complained_at,opened_at,clicked_at,
 public.email_reporting_state(m) state,tracking_policy,post_action_state,last_error FROM public.email_messages m
 WHERE organization=v_org AND message_kind NOT IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter') AND (p_occasion IS NULL OR occasion=p_occasion OR (p_user IS NOT NULL AND occasion IS NULL))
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
 IF m.message_kind IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter') THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF m.message_id IS NULL THEN RAISE EXCEPTION 'email_detail_not_available'; END IF;
 IF NOT (CASE WHEN m.message_kind IN ('sale_opening_confirmation','sale_opening_opened') THEN public.can_read_sale_opening_subscribers(m.occasion) ELSE coalesce(public.email_report_allowed(m.organization,m.occasion),false) END) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN public.email_delivery_detail_internal(m);
END $$;
CREATE OR REPLACE FUNCTION public.get_email_delivery_overview(p_occasion bigint,p_organization bigint DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_org bigint;
BEGIN
 v_org:=coalesce(p_organization,(SELECT organization FROM public.occasions WHERE id=p_occasion));
 IF NOT coalesce(public.email_report_allowed(v_org,p_occasion),false) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN (SELECT jsonb_build_object('messages',count(*),'accepted',count(*) FILTER(WHERE accepted_at IS NOT NULL),
 'delivered',count(*) FILTER(WHERE delivered_at IS NOT NULL),'bounced',count(*) FILTER(WHERE bounced_at IS NOT NULL),
 'complained',count(*) FILTER(WHERE complained_at IS NOT NULL),'opened_messages',count(*) FILTER(WHERE opened_at IS NOT NULL),
 'clicked_messages',count(*) FILTER(WHERE clicked_at IS NOT NULL),'tracking_coverage',count(*) FILTER(WHERE tracking_policy<>'disabled'),
 'unknown',count(*) FILTER(WHERE workflow_state='unknown'),'dead',count(*) FILTER(WHERE workflow_state='dead'),
 'feedback_overdue',count(*) FILTER(WHERE accepted_at BETWEEN now()-interval '1 day' AND now()-interval '30 minutes' AND NOT EXISTS(SELECT 1 FROM public.email_delivery_events e WHERE e.message_id=email_messages.message_id))) FROM public.email_messages WHERE organization=v_org AND message_kind NOT IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter') AND (p_occasion IS NULL OR occasion=p_occasion));
END $$;

-- SOURCE: notification_center/email.sql
CREATE OR REPLACE FUNCTION public.notification_center_email_internal(p_message uuid,p_at timestamptz DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE m public.email_messages; a public.notification_center_organizations; old public.notification_center_source_state;
 reason text; fact_at timestamptz; ev uuid; seen jsonb; key text:='email:'||p_message; due_at timestamptz;
BEGIN
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter','webmail') THEN RETURN; END IF;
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

-- SOURCE: organizer_email/order_delivery.sql
CREATE OR REPLACE FUNCTION public.get_organizer_order_email_sender(p_message uuid,p_token uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN (
  SELECT jsonb_build_object('sender',public.organizer_order_sender_internal(m.unit,m.organization))
  FROM public.email_messages m
  WHERE m.message_id=p_message AND m.lease_token=p_token AND m.lease_until>now()
   AND m.workflow_state IN ('preparing','sending') AND m.message_kind='webmail_unread_digest'
   AND CASE WHEN m.message_kind='webmail_unread_digest' THEN public.webmail_digest_valid_internal(m) ELSE false END
  UNION ALL
  SELECT jsonb_build_object('sender',public.organizer_order_sender_internal(o.unit,m.organization),
    'priorResolution',(SELECT a.sender_resolution FROM public.email_attempts a
      WHERE a.message_id=m.message_id AND a.lease_token IS DISTINCT FROM p_token AND a.sender_resolution IS NOT NULL
      ORDER BY a.began_at DESC,a.attempt_id DESC LIMIT 1))
  FROM public.email_messages m
  JOIN public.occasions o ON o.id=m.occasion AND o.unit=m.unit AND o.organization=m.organization
  JOIN eshop.orders ord ON ord.id=m.order_id AND ord.occasion=o.id
  WHERE m.message_id=p_message AND m.lease_token=p_token AND m.lease_until>now()
   AND m.workflow_state IN ('preparing','sending') AND NOT public.is_demo_occasion(o.id)
   AND m.message_kind IN ('order_confirmation','order_reminder','order_payment_notice','order_update','order_storno','order_tickets')
 );
END $$;
CREATE OR REPLACE FUNCTION public.record_organizer_order_sender_attempt(p_attempt uuid,p_token uuid,p_address text,p_resolution text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF public.email_address_is_valid(p_address) IS NOT TRUE OR p_resolution NOT IN ('organizer','platform_fallback') THEN
  RETURN false;
 END IF;
 UPDATE public.email_attempts a SET submitted_from=p_address,sender_resolution=p_resolution
 FROM public.email_messages m WHERE a.attempt_id=p_attempt AND a.lease_token=p_token AND a.state='sending'
   AND a.submitted_from IS NULL AND m.message_id=a.message_id AND m.lease_token=p_token
   AND m.lease_until>now() AND (
    (m.message_kind='webmail_unread_digest' AND p_resolution='organizer'
     AND public.organizer_order_sender_internal(m.unit,m.organization)->>'address'=p_address
     AND CASE WHEN m.message_kind='webmail_unread_digest' THEN public.webmail_digest_valid_internal(m) ELSE false END)
    OR (m.order_id IS NOT NULL
   AND m.message_kind IN ('order_confirmation','order_reminder','order_payment_notice','order_update','order_storno','order_tickets')));
 RETURN FOUND;
END $$;
