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
  WHERE x.dispatch=p_dispatch AND x.actor=p_actor AND x.organization=p_org
   AND x.received_at<=statement_timestamp()-make_interval(hours=>r.digest_age_hours)
   AND x.received_at>statement_timestamp()-interval '21 days'
   AND i.kind='received' AND i.folder='inbox' AND i.deleted_at IS NULL AND i.trashed_at IS NULL
   AND i.purged_at IS NULL
   AND NOT coalesce(i.seen,(i.content->>'initialRead')::boolean,false) AND public.can_read_webmail(x.mailbox,p_actor)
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
 FOR p IN SELECT * FROM mail.webmail_digest_profiles WHERE due_at<=at_time ORDER BY due_at
  LIMIT least(greatest(1,p_limit),10) FOR UPDATE SKIP LOCKED LOOP
  BEGIN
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
     AND received_at>at_time-interval '21 days'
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
    WHERE organization=p.organization AND actor=p.actor AND dispatch IS NULL
     AND received_at>at_time-interval '21 days';
   -- Revisit a queued batch even without new mail. A cancelled snapshot
   -- may still contain unread items in another mailbox.
   UPDATE mail.webmail_digest_profiles SET last_message=p.last_message,next_allowed=p.next_allowed,
    due_at=CASE WHEN snap IS NOT NULL THEN p.next_allowed
     WHEN next_due IS NOT NULL THEN greatest(p.next_allowed,next_due) END
    WHERE organization=p.organization AND actor=p.actor;
  EXCEPTION WHEN SQLSTATE 'PT429' THEN
   UPDATE mail.webmail_digest_profiles SET due_at=at_time+interval '1 hour'
    WHERE organization=p.organization AND actor=p.actor;
  WHEN OTHERS THEN
   UPDATE mail.webmail_digest_profiles SET due_at=at_time+interval '5 minutes'
    WHERE organization=p.organization AND actor=p.actor;
   RAISE WARNING 'webmail digest recovery failed organization=% sqlstate=%',p.organization,SQLSTATE;
  END;
 END LOOP;
 RETURN n;
END $$;
REVOKE ALL ON FUNCTION public.enqueue_webmail_digests_internal(integer) FROM PUBLIC,anon,authenticated,service_role;
