-- Security monitoring is opt-in and has no default scope or API grants.
SET LOCAL lock_timeout='2s';

-- SOURCE: security_monitoring/outbox.sql
CREATE SCHEMA IF NOT EXISTS security_monitoring;
REVOKE ALL ON SCHEMA security_monitoring FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE IF NOT EXISTS security_monitoring.source_scope (
 organization bigint PRIMARY KEY,
 sender name UNIQUE,
 permissions boolean NOT NULL DEFAULT false,
 exports boolean NOT NULL DEFAULT false,
 auth boolean NOT NULL DEFAULT false,
 auth_hooks boolean NOT NULL DEFAULT false
);

CREATE TABLE IF NOT EXISTS security_monitoring.capacity (
 organization bigint NOT NULL REFERENCES security_monitoring.source_scope,
 priority boolean NOT NULL,
 pending integer NOT NULL DEFAULT 0 CHECK (pending >= 0),
 lost bigint NOT NULL DEFAULT 0,
 PRIMARY KEY (organization, priority)
);

CREATE TABLE IF NOT EXISTS security_monitoring.outbox (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization bigint NOT NULL REFERENCES security_monitoring.source_scope,
 priority boolean NOT NULL,
 occurred_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 kind text NOT NULL CHECK (kind IN ('permission_changed','export_authorized','export_page','auth','webmail_export')),
 unit_id bigint,
 occasion_id bigint,
 actor uuid,
 service text,
 delegated_actor uuid,
 subject uuid,
 correlation uuid,
 context jsonb NOT NULL,
 lease uuid,
 lease_until timestamptz,
 attempts integer NOT NULL DEFAULT 0,
 next_attempt timestamptz NOT NULL DEFAULT clock_timestamp(),
 confirmed_at timestamptz,
 quarantined_at timestamptz,
 quarantine_reason text CHECK (quarantine_reason IN ('invalid','conflict'))
);

CREATE INDEX IF NOT EXISTS security_monitoring_outbox_due ON security_monitoring.outbox
 (organization, priority DESC, next_attempt, occurred_at, id) WHERE confirmed_at IS NULL AND quarantined_at IS NULL;
CREATE INDEX IF NOT EXISTS security_monitoring_outbox_confirmed ON security_monitoring.outbox
 (confirmed_at) WHERE confirmed_at IS NOT NULL;

ALTER SCHEMA security_monitoring OWNER TO postgres;
ALTER TABLE security_monitoring.source_scope OWNER TO postgres;
ALTER TABLE security_monitoring.capacity OWNER TO postgres;
ALTER TABLE security_monitoring.outbox OWNER TO postgres;
REVOKE ALL ON ALL TABLES IN SCHEMA security_monitoring FROM PUBLIC, anon, authenticated, service_role;

-- Called solely inside the existing, authorized transaction. Aggregate admission
-- reserves a separate queue for grants and revocations, independent of exports.
CREATE OR REPLACE FUNCTION public.security_monitoring_enqueue_internal(
 p_kind text, p_organization bigint, p_unit bigint, p_occasion bigint,
 p_actor uuid, p_subject uuid, p_correlation uuid, p_context jsonb, p_required boolean
) RETURNS void LANGUAGE plpgsql SET search_path = public, extensions AS $$
DECLARE
 v_priority boolean := p_kind = 'permission_changed';
BEGIN
 IF NOT EXISTS (SELECT FROM security_monitoring.source_scope s WHERE s.organization=p_organization
   AND CASE WHEN v_priority THEN permissions WHEN p_kind='auth' THEN auth_hooks ELSE exports END) THEN
  RETURN;
 END IF;
 INSERT INTO security_monitoring.capacity(organization,priority) VALUES(p_organization,v_priority)
 ON CONFLICT DO NOTHING;
 UPDATE security_monitoring.capacity
 SET pending=pending+1
 WHERE organization=p_organization AND priority=v_priority
   AND pending < CASE WHEN v_priority THEN 1000 ELSE 5000 END;
 IF NOT FOUND THEN
  IF p_required THEN
   RAISE program_limit_exceeded USING MESSAGE='security monitoring permission queue full';
  END IF;
  UPDATE security_monitoring.capacity SET lost=lost+1
  WHERE organization=p_organization AND priority=v_priority;
  RAISE LOG 'festapp_security_monitoring_loss scope=% kind=% reason=queue_full', p_organization, p_kind;
  RETURN;
 END IF;
 INSERT INTO security_monitoring.outbox(organization,priority,kind,unit_id,occasion_id,actor,service,delegated_actor,subject,correlation,context)
 VALUES(p_organization,v_priority,p_kind,p_unit,p_occasion,
   CASE WHEN auth.role()='service_role' THEN NULL ELSE p_actor END,
   CASE WHEN p_kind='auth' THEN 'gotrue' WHEN auth.role()='service_role' THEN 'service_role' END,
   CASE WHEN auth.role()='service_role' THEN p_actor END,p_subject,p_correlation,p_context);
EXCEPTION WHEN disk_full OR out_of_memory OR io_error THEN
 IF p_required THEN RAISE; END IF;
 RAISE LOG 'festapp_security_monitoring_loss scope=% kind=% reason=storage', p_organization, p_kind;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_enqueue_internal(text,bigint,bigint,bigint,uuid,uuid,uuid,jsonb,boolean)
 FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_sender_scope_internal()
RETURNS bigint LANGUAGE plpgsql STABLE SET search_path = public, extensions AS $$
DECLARE scope_id bigint;
BEGIN
 SELECT organization INTO scope_id FROM security_monitoring.source_scope WHERE sender=session_user;
 IF scope_id IS NULL THEN RAISE insufficient_privilege USING MESSAGE='security monitoring sender required'; END IF;
 RETURN scope_id;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_sender_scope_internal() FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_claim(p_limit integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE scope_id bigint := public.security_monitoring_sender_scope_internal(); result jsonb;
BEGIN
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE invalid_parameter_value; END IF;
 WITH due AS (
  SELECT id FROM security_monitoring.outbox
  WHERE organization=scope_id AND confirmed_at IS NULL AND quarantined_at IS NULL
   AND next_attempt<=clock_timestamp() AND (lease_until IS NULL OR lease_until<=clock_timestamp())
  ORDER BY priority DESC, occurred_at, id LIMIT p_limit FOR UPDATE SKIP LOCKED
 ), claimed AS (
  UPDATE security_monitoring.outbox o SET lease=gen_random_uuid(),
   lease_until=clock_timestamp()+interval '45 seconds', attempts=attempts+1
  FROM due WHERE o.id=due.id
  RETURNING o.*
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('lease',lease,'event',jsonb_build_object(
   'id',id,'version',1,'occurredAt',to_char(occurred_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'kind',kind,'outcome',CASE WHEN kind='auth' AND context->>'action'='failure' THEN 'failure'
    WHEN kind='webmail_export' AND context->>'state'<>'stream_complete' THEN 'failure' ELSE 'success' END,'unit',unit_id::text,
   'occasion',occasion_id::text,'actor',actor,'service',service,'delegatedActor',delegated_actor,'subject',subject,
   'correlation',correlation,'context',context)) ORDER BY priority DESC,occurred_at,id), '[]') INTO result FROM claimed;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_claim(integer) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_finish(p_id uuid,p_lease uuid,p_outcome text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE scope_id bigint := public.security_monitoring_sender_scope_internal(); v_priority boolean;
BEGIN
 IF p_outcome IS NULL OR p_outcome NOT IN ('confirmed','retry','invalid','conflict') THEN RAISE invalid_parameter_value; END IF;
 -- Capacity then item is the same lock order as enqueue.
 IF p_outcome='confirmed' THEN
  SELECT priority INTO v_priority FROM security_monitoring.outbox WHERE organization=scope_id AND id=p_id;
  PERFORM 1 FROM security_monitoring.capacity
  WHERE organization=scope_id AND priority=v_priority FOR UPDATE;
 END IF;
 UPDATE security_monitoring.outbox
 SET lease=NULL, lease_until=NULL,
     confirmed_at=CASE WHEN p_outcome='confirmed' THEN clock_timestamp() END,
     quarantined_at=CASE WHEN p_outcome IN ('invalid','conflict') THEN clock_timestamp() END,
     quarantine_reason=CASE WHEN p_outcome IN ('invalid','conflict') THEN p_outcome END,
     next_attempt=clock_timestamp()+make_interval(secs=>least(300,2^least(attempts,8)))
 WHERE organization=scope_id AND id=p_id AND lease=p_lease AND lease_until>clock_timestamp()
 AND confirmed_at IS NULL AND quarantined_at IS NULL;
 IF NOT FOUND THEN RETURN false; END IF;
 IF p_outcome='confirmed' THEN
  UPDATE security_monitoring.capacity SET pending=pending-1
  WHERE organization=scope_id AND priority=v_priority;
 END IF;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_finish(uuid,uuid,text) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_source_health()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE scope_id bigint := public.security_monitoring_sender_scope_internal();
BEGIN
 RETURN jsonb_build_object(
  'remainingPriority',greatest(0,1000-coalesce((SELECT pending FROM security_monitoring.capacity
   WHERE organization=scope_id AND priority),0)),
  'remainingStandard',greatest(0,5000-coalesce((SELECT pending FROM security_monitoring.capacity
   WHERE organization=scope_id AND NOT priority),0)),
  'pending',coalesce((SELECT sum(pending) FROM security_monitoring.capacity WHERE organization=scope_id),0),
  'lost',(SELECT coalesce(sum(lost),0)::text FROM security_monitoring.capacity WHERE organization=scope_id),
  'quarantined',(SELECT count(*) FROM security_monitoring.outbox WHERE organization=scope_id AND quarantined_at IS NOT NULL),
  'cursorStalled',false,
  'oldestSeconds',coalesce((SELECT greatest(0,floor(extract(epoch FROM clock_timestamp()-min(occurred_at))))
   FROM security_monitoring.outbox WHERE organization=scope_id AND confirmed_at IS NULL),0));
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_source_health() FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_expire_confirmed()
RETURNS integer LANGUAGE plpgsql SET search_path = public, extensions AS $$
DECLARE deleted integer;
BEGIN
 DELETE FROM security_monitoring.outbox o USING (
  SELECT id FROM security_monitoring.outbox WHERE confirmed_at<clock_timestamp()-interval '7 days'
  ORDER BY confirmed_at LIMIT 1000 FOR UPDATE SKIP LOCKED
 ) due WHERE o.id=due.id;
 GET DIAGNOSTICS deleted=ROW_COUNT;
 RETURN deleted;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_expire_confirmed() FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: security_monitoring/observe.sql
-- The inputs are persisted membership rows under the writer's existing locks.
-- Never persist the input object. Only explicit privilege flags cross this boundary.
CREATE OR REPLACE FUNCTION public.security_monitoring_roles_internal(p_membership jsonb)
RETURNS text[] LANGUAGE sql IMMUTABLE SET search_path = public, extensions AS $$
 SELECT ARRAY(
  SELECT key FROM unnest(ARRAY['is_manager','is_editor','is_editor_view','is_editor_order',
   'is_editor_order_view','is_receptionist','is_approver']) key
  WHERE p_membership->key='true'::jsonb
  UNION ALL SELECT 'cleaning_access'
  WHERE p_membership->'is_cleaning_crew'='true'::jsonb
    AND p_membership->'is_cleaning_blocked' IS DISTINCT FROM 'true'::jsonb
  ORDER BY 1
 );
$$;
REVOKE ALL ON FUNCTION public.security_monitoring_roles_internal(jsonb) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_membership_internal(
 p_unit bigint, p_occasion bigint, p_subject uuid, p_before jsonb, p_after jsonb,
 p_path text, p_correlation uuid DEFAULT NULL
) RETURNS void LANGUAGE plpgsql SET search_path = public, extensions AS $$
DECLARE
 v_before text[] := public.security_monitoring_roles_internal(p_before);
 v_after text[] := public.security_monitoring_roles_internal(p_after);
 v_org bigint;
BEGIN
 IF v_before=v_after THEN RETURN; END IF;
 IF p_occasion IS NULL THEN
  SELECT organization INTO STRICT v_org FROM public.units WHERE id=p_unit;
 ELSE
  SELECT organization,unit INTO STRICT v_org,p_unit FROM public.occasions WHERE id=p_occasion;
 END IF;
 PERFORM public.security_monitoring_enqueue_internal('permission_changed',v_org,p_unit,p_occasion,
  auth.uid(),p_subject,p_correlation,
  jsonb_build_object('before',v_before,'after',v_after,'path',p_path),
  NOT (v_before @> v_after));
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_membership_internal(bigint,bigint,uuid,jsonb,jsonb,text,uuid)
 FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_export_internal(
 p_occasion bigint, p_dataset text, p_rows integer
) RETURNS void LANGUAGE plpgsql SET search_path = public, extensions AS $$
DECLARE v_org bigint; v_unit bigint;
BEGIN
 IF p_dataset NOT IN ('people','orders','report','feedback') THEN RETURN; END IF;
 SELECT organization,unit INTO v_org,v_unit FROM public.occasions WHERE id=p_occasion;
 IF v_org IS NULL OR v_unit IS NULL THEN RETURN; END IF;
 PERFORM public.security_monitoring_enqueue_internal(
  CASE WHEN p_rows IS NULL THEN 'export_authorized' ELSE 'export_page' END,
  v_org,v_unit,p_occasion,auth.uid(),NULL,NULL,
  CASE WHEN p_rows IS NULL THEN jsonb_build_object('dataset',p_dataset)
       ELSE jsonb_build_object('dataset',p_dataset,'rows',p_rows) END,false);
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_export_internal(bigint,text,integer)
 FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: security_monitoring/denials.sql
CREATE TABLE IF NOT EXISTS security_monitoring.log_signing_key (
 singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
 signing_key bytea NOT NULL CHECK (octet_length(signing_key)=32)
);
ALTER TABLE security_monitoring.log_signing_key OWNER TO postgres;
REVOKE ALL ON TABLE security_monitoring.log_signing_key FROM PUBLIC, anon, authenticated, service_role;

-- The caller preserves the original insufficient_privilege error. A LOG
-- survives the transaction abort. Authenticate the envelope because stderr
-- can also contain user-influenced diagnostic text.
CREATE OR REPLACE FUNCTION public.security_monitoring_export_denied_internal(p_occasion bigint,p_dataset text)
RETURNS void LANGUAGE plpgsql SET search_path = public, extensions AS $$
DECLARE v_org bigint; v_unit bigint; v_body text; v_key bytea; v_actor uuid;
BEGIN
 IF p_dataset NOT IN ('people','orders','report','feedback') THEN RETURN; END IF;
 SELECT o.organization,o.unit INTO v_org,v_unit FROM public.occasions o
 JOIN security_monitoring.source_scope scope ON scope.organization=o.organization AND scope.exports
 WHERE o.id=p_occasion;
 IF v_org IS NULL OR v_unit IS NULL THEN RETURN; END IF;
 SELECT id INTO v_actor FROM public.user_info WHERE id=auth.uid() AND organization=v_org;
 SELECT signing_key INTO v_key FROM security_monitoring.log_signing_key;
 IF NOT FOUND THEN
  RAISE LOG 'festapp_security_monitoring_loss scope=% kind=export_denied reason=no_log_key',v_org;
  RETURN;
 END IF;
 v_body:=jsonb_build_object('organization',v_org::text,'event',jsonb_build_object(
   'id',gen_random_uuid(),'version',1,
   'occurredAt',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
   'kind','export_denied','outcome','denied','unit',v_unit::text,'occasion',p_occasion::text,
   'actor',CASE WHEN auth.role()='service_role' THEN NULL ELSE v_actor END,
   'service',CASE WHEN auth.role()='service_role' THEN 'service_role' END,
   'delegatedActor',CASE WHEN auth.role()='service_role' THEN v_actor END,
   'subject',NULL,'correlation',NULL,'context',jsonb_build_object('dataset',p_dataset)))::text;
 RAISE LOG 'festapp_security_export_denied_v1 % %',
   encode(extensions.hmac(convert_to(v_body,'UTF8'),v_key,'sha256'),'hex'),v_body;
EXCEPTION WHEN OTHERS THEN
 RAISE LOG 'festapp_security_monitoring_loss scope=% kind=export_denied reason=log_observation',v_org;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_export_denied_internal(bigint,text) FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: security_monitoring/auth.sql
CREATE TABLE IF NOT EXISTS security_monitoring.auth_cursor (
 organization bigint PRIMARY KEY REFERENCES security_monitoring.source_scope,
 through_time timestamptz NOT NULL,
 through_id uuid NOT NULL,
 ceiling timestamptz NOT NULL,
 lease uuid,
 lease_until timestamptz,
 next_time timestamptz,
 next_id uuid,
 next_ceiling timestamptz,
 next_receipts uuid[]
);
ALTER TABLE security_monitoring.auth_cursor OWNER TO postgres;
REVOKE ALL ON TABLE security_monitoring.auth_cursor FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE IF NOT EXISTS security_monitoring.auth_receipts (
 organization bigint NOT NULL REFERENCES security_monitoring.source_scope,
 id uuid NOT NULL,
 confirmed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY (organization,id)
);
CREATE INDEX IF NOT EXISTS auth_receipts_expiry ON security_monitoring.auth_receipts(organization,confirmed_at);
ALTER TABLE security_monitoring.auth_receipts OWNER TO postgres;
REVOKE ALL ON TABLE security_monitoring.auth_receipts FROM PUBLIC, anon, authenticated, service_role;

-- The cursor advances only after the collector has committed this exact page.
-- Scan closed ranges with ten minutes of overlap for late GoTrue commits.
CREATE OR REPLACE FUNCTION public.security_monitoring_auth_claim()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
 v_org bigint := public.security_monitoring_sender_scope_internal();
 v_cursor security_monitoring.auth_cursor;
 v_ceiling timestamptz := clock_timestamp()-interval '3 seconds';
 v_id uuid;
 v_time timestamptz;
 v_events jsonb;
 v_pulse jsonb;
 v_receipts uuid[];
 empty_id constant uuid := '00000000-0000-0000-0000-000000000000';
BEGIN
 IF NOT EXISTS (SELECT FROM security_monitoring.source_scope WHERE organization=v_org AND auth) THEN
  RAISE insufficient_privilege USING MESSAGE='security monitoring auth disabled';
 END IF;
 IF NOT EXISTS (SELECT FROM pg_index i WHERE i.indexrelid=to_regclass('auth.security_monitoring_auth_scan')
                AND i.indrelid='auth.audit_log_entries'::regclass AND i.indisvalid) THEN
  RAISE object_not_in_prerequisite_state USING MESSAGE='security monitoring auth index unavailable';
 END IF;
 INSERT INTO security_monitoring.auth_cursor(organization,through_time,through_id,ceiling)
 VALUES(v_org,v_ceiling-interval '10 minutes',empty_id,v_ceiling) ON CONFLICT DO NOTHING;
 SELECT * INTO STRICT v_cursor FROM security_monitoring.auth_cursor WHERE organization=v_org FOR UPDATE;
 IF v_cursor.lease_until>clock_timestamp() THEN RETURN NULL; END IF;
 WITH page AS MATERIALIZED (
  SELECT a.id,a.created_at,ui.id AS actor,
    CASE a.payload->>'action'
      WHEN 'login' THEN 'login'
      WHEN 'factor_in_progress' THEN 'mfa_enroll_started'
      WHEN 'factor_unenrolled' THEN 'mfa_removed'
    END AS action
  FROM auth.audit_log_entries a
  JOIN public.user_info ui ON ui.id=CASE WHEN (a.payload->>'actor_id') ~
    '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' THEN (a.payload->>'actor_id')::uuid END
    AND ui.organization=v_org
  WHERE (a.created_at,a.id)>(v_cursor.through_time,v_cursor.through_id)
   AND a.created_at<=v_cursor.ceiling
   AND split_part(a.payload->>'actor_username','+',1)=v_org::text
   AND left(a.payload->>'actor_username',length(v_org::text)+1)=v_org::text||'+'
   AND (a.payload->>'action'<>'factor_unenrolled'
        OR a.payload#>>'{traits,factor_status}'='verified')
   AND a.payload->>'action' IN ('login','factor_in_progress','factor_unenrolled')
   AND NOT EXISTS (SELECT FROM security_monitoring.auth_receipts r WHERE r.organization=v_org AND r.id=a.id)
  ORDER BY a.created_at,a.id LIMIT 50
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'version',1,
          'occurredAt',to_char(created_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
          'kind','auth','outcome',CASE WHEN action='mfa_enroll_started' THEN 'attempt' ELSE 'success' END,'actor',actor,'service','gotrue','delegatedActor',NULL,'subject',NULL,'unit',NULL,'occasion',NULL,'correlation',NULL,
          'context',jsonb_build_object('action',action,'privilege',NULL,'contextChanged',NULL))
          ORDER BY created_at,id),'[]'),
        (SELECT id FROM page ORDER BY created_at DESC,id DESC LIMIT 1), max(created_at), array_agg(id)
 INTO v_events,v_id,v_time,v_receipts FROM page;
 v_pulse:=jsonb_build_object('pending',0,'quarantined',0,'lost','0','oldestSeconds',0,
   'remainingPriority',NULL,'remainingStandard',NULL,
   'cursorStalled',v_id IS NOT NULL AND v_cursor.ceiling < clock_timestamp()-interval '3 minutes');
 UPDATE security_monitoring.auth_cursor
 SET lease=gen_random_uuid(),lease_until=clock_timestamp()+interval '30 seconds',
     next_time=coalesce(v_time,v_cursor.ceiling-interval '10 minutes'),
     next_id=coalesce(v_id,empty_id),next_receipts=v_receipts,
     next_ceiling=CASE WHEN v_id IS NULL THEN greatest(v_cursor.ceiling,v_ceiling) ELSE v_cursor.ceiling END
 WHERE organization=v_org RETURNING * INTO v_cursor;
 RETURN jsonb_build_object('events',v_events,'lease',v_cursor.lease,'health',v_pulse);
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_auth_claim() FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_auth_finish(p_lease uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_org bigint := public.security_monitoring_sender_scope_internal(); v_receipts uuid[];
BEGIN
 UPDATE security_monitoring.auth_cursor SET through_time=next_time,through_id=next_id,
   ceiling=next_ceiling,lease=NULL,lease_until=NULL
 WHERE organization=v_org AND lease=p_lease AND lease_until>clock_timestamp()
 RETURNING next_receipts INTO v_receipts;
 IF NOT FOUND THEN RETURN false; END IF;
 INSERT INTO security_monitoring.auth_receipts(organization,id)
 SELECT v_org,id FROM unnest(v_receipts) id ON CONFLICT DO NOTHING;
 DELETE FROM security_monitoring.auth_receipts AS r USING (
  SELECT id FROM security_monitoring.auth_receipts
  WHERE organization=v_org AND confirmed_at<clock_timestamp()-interval '30 minutes'
  ORDER BY confirmed_at LIMIT 1000
 ) old WHERE r.organization=v_org AND r.id=old.id;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_auth_finish(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Called by the existing GoTrue password abuse hook after applying its existing
-- admission policy. Snapshot elevated rights in the same statement as the
-- credential observation. Do not copy auth claims, addresses or passwords.
CREATE OR REPLACE FUNCTION public.security_monitoring_password_internal(p_actor uuid,p_valid boolean)
RETURNS void LANGUAGE plpgsql SET search_path = public, extensions SET lock_timeout = '50ms' AS $$
DECLARE v_org bigint;
BEGIN
 SELECT ui.organization INTO v_org
 FROM public.user_info ui JOIN auth.users identity ON identity.id=ui.id
 JOIN security_monitoring.source_scope scope ON scope.organization=ui.organization AND scope.auth_hooks
 WHERE ui.id=p_actor AND left(identity.email,length(ui.organization::text)+1)=ui.organization::text||'+'
 AND (
  EXISTS(SELECT FROM public.organization_users r WHERE r.organization=ui.organization
    AND r."user"=ui.id AND r.is_admin)
  OR EXISTS(SELECT FROM public.unit_users r JOIN public.units u ON u.id=r.unit
    WHERE u.organization=ui.organization AND r."user"=ui.id AND (r.is_manager OR r.is_editor))
  OR EXISTS(SELECT FROM public.occasion_users r JOIN public.occasions o ON o.id=r.occasion
    WHERE o.organization=ui.organization AND r."user"=ui.id
    AND (r.is_manager OR r.is_editor OR r.is_editor_order OR r.is_editor_order_view))
 );
 IF v_org IS NULL THEN RETURN; END IF;
 PERFORM public.security_monitoring_enqueue_internal('auth',v_org,NULL,NULL,p_actor,NULL,NULL,
   jsonb_build_object('action',CASE WHEN p_valid THEN 'password_verified' ELSE 'failure' END,
      'privilege',true,'contextChanged',NULL),false);
EXCEPTION WHEN OTHERS THEN
 RAISE LOG 'festapp_security_monitoring_loss scope=% kind=auth reason=hook_observation', v_org;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_password_internal(uuid,boolean) FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: security_monitoring/webmail.sql
CREATE TABLE IF NOT EXISTS security_monitoring.webmail_download (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 export_id uuid NOT NULL REFERENCES mail.webmail_exports(id) ON DELETE CASCADE,
 organization bigint NOT NULL,
 actor uuid NOT NULL,
 issued_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 state text CHECK (state IN ('stream_complete','stream_error','stream_cancelled','object_missing')),
 bytes bigint CHECK (bytes BETWEEN 0 AND 2147483648)
);
CREATE INDEX IF NOT EXISTS security_monitoring_webmail_download_export
 ON security_monitoring.webmail_download(export_id);
ALTER TABLE security_monitoring.webmail_download OWNER TO postgres;
REVOKE ALL ON TABLE security_monitoring.webmail_download FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_webmail_lease_internal(
 p_export uuid,p_organization bigint,p_actor uuid
) RETURNS uuid LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE v_id uuid;
BEGIN
 IF NOT EXISTS(SELECT FROM security_monitoring.source_scope WHERE organization=p_organization AND exports) THEN
  RETURN NULL;
 END IF;
 INSERT INTO security_monitoring.webmail_download(export_id,organization,actor)
 VALUES(p_export,p_organization,p_actor) RETURNING id INTO v_id;
 RETURN v_id;
EXCEPTION WHEN OTHERS THEN
 RAISE LOG 'festapp_security_monitoring_loss scope=% kind=webmail_export reason=lease_observation',p_organization;
 RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_webmail_lease_internal(uuid,bigint,uuid)
 FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_webmail_result_internal(
 p_download uuid,p_state text,p_bytes bigint
) RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE v_download security_monitoring.webmail_download;
BEGIN
 IF p_state IS NULL OR p_state NOT IN ('stream_complete','stream_error','stream_cancelled','object_missing')
   OR p_bytes IS NULL OR p_bytes NOT BETWEEN 0 AND 2147483648
   OR (p_state='object_missing' AND p_bytes<>0) THEN RETURN false; END IF;
 UPDATE security_monitoring.webmail_download SET state=p_state,bytes=p_bytes
 WHERE id=p_download AND state IS NULL
 RETURNING * INTO v_download;
 IF NOT FOUND THEN
  RETURN EXISTS(SELECT FROM security_monitoring.webmail_download
                WHERE id=p_download AND state=p_state AND bytes=p_bytes);
 END IF;
 PERFORM public.security_monitoring_enqueue_internal('webmail_export',v_download.organization,NULL,NULL,
  v_download.actor,NULL,v_download.id,jsonb_build_object('state',p_state,'bytes',p_bytes),false);
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_webmail_result_internal(uuid,text,bigint)
 FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: webmail/export.sql
-- Proof time comes from both signed GoTrue AMR and the corresponding live row.
-- Account-security assurance checks the factor, account policy and brokered
-- WebAuthn UV proof. A password-only assurance decision is insufficient here.
CREATE OR REPLACE FUNCTION public.webmail_export_proof_internal(p mail.webmail_export_proofs)
RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE
 v_session uuid:=(auth.jwt()->>'session_id')::uuid; account_org bigint; method text; proved_at timestamptz;
BEGIN
 IF p.actor IS DISTINCT FROM auth.uid() OR p.verified_until IS NOT NULL OR p.expires_at<=clock_timestamp()
  OR p.grant_id IS DISTINCT FROM public.webmail_export_grant_internal(p.organization,p.mailbox,p.actor)
  OR NOT EXISTS(SELECT FROM auth.sessions s WHERE s.id=p.session_id AND s.user_id=p.actor
    AND (s.not_after IS NULL OR s.not_after>clock_timestamp()))
 THEN RETURN false; END IF;
 SELECT organization INTO account_org FROM public.user_info WHERE id=p.actor;
 IF public.get_account_assurance_v1(account_org,true) IS DISTINCT FROM 'allowed' THEN RETURN false; END IF;
 SELECT a.authentication_method,a.updated_at INTO method,proved_at
 FROM auth.mfa_amr_claims a JOIN auth.sessions s ON s.id=a.session_id
 JOIN LATERAL jsonb_array_elements(auth.jwt()->'amr') claim ON claim->>'method'=a.authentication_method
 WHERE a.session_id=v_session AND a.updated_at>p.requested_at AND a.updated_at<=clock_timestamp()
  AND CASE WHEN claim->>'timestamp' ~ '^\d{1,12}$' THEN (claim->>'timestamp')::bigint END
    BETWEEN floor(extract(epoch FROM p.requested_at)) AND floor(extract(epoch FROM clock_timestamp()))
  AND ((a.authentication_method='passkey' AND s.created_at>p.requested_at AND EXISTS (
   SELECT FROM public.account_passkey_primary_proofs proof WHERE proof.session_id=s.id AND proof.organization=account_org
    AND proof.code_challenge=p.passkey_challenge))
   OR (a.authentication_method='totp' AND s.id=p.session_id AND s.aal::text='aal2' AND EXISTS (
    SELECT FROM auth.mfa_factors f JOIN auth.mfa_challenges c ON c.factor_id=f.id
    WHERE f.id=s.factor_id AND f.user_id=p.actor AND f.status='verified' AND f.factor_type='totp'
     AND c.id=p.totp_challenge AND c.verified_at>p.totp_bound_at AND a.updated_at>p.totp_bound_at
     AND abs(extract(epoch FROM c.verified_at-a.updated_at))<5)))
 ORDER BY a.updated_at DESC LIMIT 1;
 IF NOT FOUND THEN RETURN false; END IF;
 UPDATE mail.webmail_export_proofs SET proof_session=v_session,proof_method=method,proof_at=proved_at,
  verified_until=least(proved_at+interval '5 minutes',clock_timestamp()+interval '5 minutes')
 WHERE id=p.id;
 RETURN true;
EXCEPTION WHEN unique_violation THEN RETURN false;
END $$;
REVOKE ALL ON FUNCTION public.webmail_export_proof_internal(mail.webmail_export_proofs) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_export(p_action text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 who uuid:=auth.uid(); sid uuid; org bigint; box uuid; v_grant uuid;
 b mail.webmail_boxes; p mail.webmail_export_proofs; j mail.webmail_exports;
 scope jsonb; v_total int; size_bytes bigint; metadata_bytes bigint; result jsonb;
BEGIN
 IF public.get_account_assurance_v1() IS DISTINCT FROM 'allowed' THEN
  RAISE insufficient_privilege USING MESSAGE='webmail_export_denied';
 END IF;
 sid:=(auth.jwt()->>'session_id')::uuid;
 IF p_action='cancel_proof' THEN
  UPDATE mail.webmail_export_proofs SET expires_at=least(expires_at,clock_timestamp()),verified_until=NULL
   WHERE id=(p_data->>'challenge')::uuid AND actor=who AND session_id=sid AND used_at IS NULL;
  RETURN '{"ok":true}';
 END IF;
 IF p_action IN ('bind_passkey','bind_totp') THEN
  SELECT * INTO p FROM mail.webmail_export_proofs WHERE id=(p_data->>'challenge')::uuid AND actor=who AND session_id=sid FOR UPDATE;
  IF NOT FOUND OR p.expires_at<=clock_timestamp() OR p.verified_until IS NOT NULL
   OR p.grant_id IS DISTINCT FROM public.webmail_export_grant_internal(p.organization,p.mailbox,who)
  THEN RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required'; END IF;
  IF p_action='bind_passkey' AND coalesce(p_data->>'codeChallenge','') ~ '^[A-Za-z0-9_-]{43}$' THEN
   UPDATE mail.webmail_export_proofs SET passkey_challenge=p_data->>'codeChallenge' WHERE id=p.id;
  ELSIF p_action='bind_totp' AND EXISTS(
   SELECT FROM auth.mfa_challenges c JOIN auth.mfa_factors f ON c.factor_id=f.id
    WHERE c.id=(p_data->>'factorChallenge')::uuid AND c.verified_at IS NULL AND c.created_at>=p.requested_at
     AND f.user_id=who AND f.status='verified' AND f.factor_type='totp')
  THEN
   UPDATE mail.webmail_export_proofs SET totp_challenge=(p_data->>'factorChallenge')::uuid,totp_bound_at=clock_timestamp() WHERE id=p.id;
  ELSE
   RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required';
  END IF;
  RETURN '{"ok":true}';
 END IF;
 IF p_action='verify' THEN
  SELECT * INTO p FROM mail.webmail_export_proofs WHERE id=(p_data->>'challenge')::uuid AND actor=who FOR UPDATE;
  IF NOT FOUND OR NOT public.webmail_export_proof_internal(p) THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required';
  END IF;
  RETURN '{"ok":true}';
 END IF;

 org:=(p_data->>'organization')::bigint;
 box:=(p_data->>'mailboxId')::uuid;
 v_grant:=public.webmail_export_grant_internal(org,box,who);
 IF p_action='available' THEN RETURN to_jsonb(v_grant IS NOT NULL); END IF;
 IF v_grant IS NULL THEN RAISE insufficient_privilege USING MESSAGE='webmail_export_denied'; END IF;
 IF p_action='folders' THEN
  SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box AND organization=org;
  RETURN to_jsonb(public.webmail_export_folders_internal(b));
 END IF;
 IF p_action='list' THEN
  RETURN coalesce((SELECT jsonb_agg(public.webmail_export_status_internal(x) ORDER BY x.created_at DESC) FROM (
   SELECT * FROM mail.webmail_exports e WHERE e.organization=org AND e.mailbox=box AND e.actor=who
    AND e.grant_id=v_grant ORDER BY created_at DESC LIMIT 10) x),'[]');
 END IF;
 IF p_action IN ('begin_download','authorize','cancel') THEN
  SELECT * INTO j FROM mail.webmail_exports e WHERE e.id=(p_data->>'exportId')::uuid
   AND (e.organization,e.mailbox,e.actor,e.grant_id)=(org,box,who,v_grant);
  IF NOT FOUND THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_denied';
  END IF;
  IF p_action='cancel' THEN
   IF j.state='expired' THEN RETURN '{"ok":true}'; END IF;
   UPDATE mail.webmail_exports SET state='expired',expires_at=clock_timestamp(),lease_until=NULL
    WHERE id=j.id;
   UPDATE mail.webmail_export_objects SET delete_after=clock_timestamp()+CASE WHEN j.state='running' THEN interval '20 minutes' ELSE interval '0' END WHERE object_key=j.object_key;
   DELETE FROM mail.webmail_export_items WHERE export_id=j.id;
   RETURN '{"ok":true}';
  END IF;
  IF j.expires_at<=clock_timestamp() OR j.state NOT IN ('ready','partial') OR j.object_key IS NULL OR NOT public.webmail_export_content_valid_internal(j) THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_denied';
  END IF;
  IF EXISTS(SELECT FROM mail.webmail_export_proofs v WHERE v.export_id=j.id AND v.session_id=sid
   AND v.actor=who AND v.organization=org AND v.mailbox=box AND v.grant_id=v_grant
   AND v.scope=j.scope AND v.verified_until>clock_timestamp()) THEN
   IF p_action='begin_download' THEN RETURN '{"verified":true}'; END IF;
   INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target)
    VALUES(org,who,'export_download',box,jsonb_build_object('export',j.id,'scope',j.scope,'counts',j.counts)::text);
   RETURN jsonb_strip_nulls(jsonb_build_object('lease',j.lease,
    'downloadId',public.security_monitoring_webmail_lease_internal(j.id,org,who)));
  END IF;
  IF p_action='authorize' THEN RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required'; END IF;
  scope:=j.scope;
  v_total:=j.total;
 ELSIF p_action='begin_create' THEN
  SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box AND organization=org;
  scope:=public.webmail_export_scope_internal(b,p_data->'scope');
  SELECT count(*),coalesce(sum(s.estimated_bytes),0),coalesce(sum(octet_length(to_jsonb(s.labels)::text)),0) INTO v_total,size_bytes,metadata_bytes
  FROM public.webmail_export_selection_internal(box,who,scope) s;
  IF v_total>20000 OR size_bytes>1800000000 OR metadata_bytes>8000000 THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_export_too_large';
  END IF;
 ELSIF p_action='create' THEN
  SELECT * INTO p FROM mail.webmail_export_proofs v WHERE v.id=(p_data->>'challenge')::uuid
   AND (v.organization,v.mailbox,v.actor,v.session_id,v.grant_id)=(org,box,who,sid,v_grant) FOR UPDATE;
  IF NOT FOUND OR p.verified_until IS NULL OR p.verified_until<=clock_timestamp() THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required';
  END IF;
  IF p.used_at IS NOT NULL THEN
   SELECT * INTO j FROM mail.webmail_exports WHERE request_id=p.id;
   IF FOUND THEN RETURN public.webmail_export_status_internal(j); END IF;
   RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required';
  END IF;
  IF p.export_id IS NOT NULL THEN RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required'; END IF;

  -- Serialize against membership edits and duplicate active jobs for this actor.
  PERFORM 1 FROM mail.webmail_members m WHERE m.mailbox=box AND m.actor=who AND m.export_grant=v_grant FOR UPDATE;
  IF NOT FOUND OR v_grant IS DISTINCT FROM public.webmail_export_grant_internal(org,box,who) THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_denied';
  END IF;
  UPDATE mail.webmail_exports e SET state='expired',expires_at=clock_timestamp()
    WHERE (e.mailbox,e.actor)=(box,who) AND e.state IN ('queued','running')
     AND (e.expires_at<=clock_timestamp() OR e.grant_id<>v_grant);
  IF EXISTS(SELECT FROM mail.webmail_exports e WHERE (e.mailbox,e.actor)=(box,who) AND e.state IN ('queued','running')) THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_export_active';
  END IF;
  IF (SELECT count(*) FROM mail.webmail_exports e WHERE (e.mailbox,e.actor)=(box,who)
      AND e.state IN ('ready','partial') AND e.expires_at>clock_timestamp())>=3 THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_export_active';
  END IF;

  INSERT INTO mail.webmail_exports(organization,mailbox,actor,grant_id,request_id,scope,total)
   VALUES(org,box,who,v_grant,p.id,p.scope,0) RETURNING * INTO j;
  WITH selected AS MATERIALIZED (SELECT * FROM public.webmail_export_selection_internal(box,who,p.scope)),
   snapshot AS (INSERT INTO mail.webmail_export_items(export_id,folder,item,revision,message_at,labels,bcc_from)
    SELECT j.id,s.folder,s.item,s.revision,s.message_at,s.labels,s.bcc_from FROM selected s)
   SELECT count(*),coalesce(sum(estimated_bytes),0),coalesce(sum(octet_length(to_jsonb(labels)::text)),0) INTO v_total,size_bytes,metadata_bytes FROM selected;
  IF v_total>20000 OR size_bytes>1800000000 OR metadata_bytes>8000000 THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_export_too_large';
  END IF;
  UPDATE mail.webmail_exports SET total=v_total WHERE id=j.id RETURNING * INTO j;
  UPDATE mail.webmail_export_proofs SET used_at=clock_timestamp(),export_id=j.id WHERE id=p.id;
  INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target)
   VALUES(org,who,'export_create',box,jsonb_build_object('export',j.id,'scope',j.scope,'total',j.total)::text);
  RETURN public.webmail_export_status_internal(j);
 ELSE
  RAISE invalid_parameter_value USING MESSAGE='webmail_export_action';
 END IF;
 -- Bound outstanding challenges and the cost of speculative previews.
 PERFORM pg_advisory_xact_lock(hashtextextended('webmail-export-challenge:'||who,0));
 IF (SELECT count(*) FROM mail.webmail_export_proofs v WHERE v.actor=who AND v.expires_at>clock_timestamp())>=20 THEN
  RAISE invalid_parameter_value USING MESSAGE='webmail_export_active';
 END IF;
 INSERT INTO mail.webmail_export_proofs(organization,mailbox,actor,session_id,grant_id,scope,export_id)
  VALUES(org,box,who,sid,v_grant,scope,j.id) RETURNING * INTO p;
 SELECT jsonb_build_object('challenge',p.id,'scope',p.scope,'total',v_total,'expiresAt',p.expires_at,
  'accountOrganization',u.organization,'accountId',who) INTO result FROM public.user_info u WHERE u.id=who;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.webmail_export(text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.webmail_export(text,jsonb) TO authenticated;

-- SOURCE: webmail/export_worker.sql
CREATE OR REPLACE FUNCTION public.webmail_export_worker(p_action text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 j mail.webmail_exports; tid uuid; token uuid; object_path text; batch jsonb;
 failed_reason text; v_counts jsonb; complete_state text; deadline timestamptz;
BEGIN
 PERFORM public.require_service_role();
 IF p_action='download_result' THEN
  RETURN jsonb_build_object('recorded',public.security_monitoring_webmail_result_internal(
    (p_data->>'downloadId')::uuid,p_data->>'state',(p_data->>'bytes')::bigint));
 ELSIF p_action='sweep' THEN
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
REVOKE ALL ON FUNCTION public.webmail_export_worker(text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.webmail_export_worker(text,jsonb) TO service_role;

-- SOURCE: abuse/auth.sql
-- GoTrue explicitly invokes this PostgreSQL hook in its own committed transaction
-- BEFORE session issuance. This is not a database trigger. Returning reject keeps
-- consumption even when GoTrue subsequently rejects credentials or session work.
CREATE OR REPLACE FUNCTION public.password_verification_attempt_v1(event jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE actor uuid; allowed boolean;
BEGIN
 actor:=(event->>'user_id')::uuid;
 IF actor IS NULL OR jsonb_typeof(event->'valid') IS DISTINCT FROM 'boolean'
  OR NOT EXISTS(SELECT 1 FROM auth.users WHERE id=actor) THEN
  RETURN jsonb_build_object('decision','reject','message','Invalid login attempt','should_logout_user',false);
 END IF;
 allowed:=public.abuse_charge_v1(public.abuse_effective_rules_v1('auth.password',NULL,NULL),
  jsonb_build_object('actor',actor::text),'{}',true);
 IF allowed THEN
  PERFORM public.security_monitoring_password_internal(actor,(event->>'valid')::boolean);
 END IF;
 RETURN jsonb_build_object('decision',CASE WHEN allowed THEN 'continue' ELSE 'reject' END,
  'message',CASE WHEN allowed THEN '' ELSE 'Too many login attempts. Try again later.' END,
  'should_logout_user',false);
END $$;
REVOKE ALL ON FUNCTION public.password_verification_attempt_v1(jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.password_verification_attempt_v1(jsonb) TO supabase_auth_admin;

-- SOURCE: authoring/exports.sql
-- Export columns are generated from the shared closed contract. No selected SQL,
-- table name, raw order snapshot, QR, hold secret or credential can be requested.
CREATE OR REPLACE FUNCTION public.require_authoring_export_internal(p_occasion bigint,p_organization bigint,p_unit bigint,p_dataset text,p_columns jsonb)
RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.lock_people_scope_internal_v1(p_occasion,p_organization,p_unit);
 IF p_dataset IN ('report','orders') THEN
  IF NOT public.can_read_orders(p_occasion) THEN RAISE insufficient_privilege USING MESSAGE='order report/export denied'; END IF;
 ELSIF p_dataset='people' THEN
  IF NOT public.can_manage_occasion_participants(p_occasion) OR ((p_columns ?| ARRAY['email','phone','birthDate']) AND NOT public.can_read_participant_contacts(p_occasion)) THEN
   RAISE insufficient_privilege USING MESSAGE='participant export denied'; END IF;
 ELSIF p_dataset IN ('events','speakers','places') THEN PERFORM public.require_program_domain_internal_v1(p_occasion,p_dataset,false);
 ELSIF p_dataset='feedback' THEN
  IF NOT public.can_read_schedule_feedback(p_occasion) OR NOT public.get_is_event_feedback_enabled_on_occasion(p_occasion) THEN RAISE insufficient_privilege USING MESSAGE='feedback export denied'; END IF;
 ELSE RAISE invalid_parameter_value USING MESSAGE='unsupported export dataset'; END IF;
 RETURN true;
EXCEPTION WHEN insufficient_privilege THEN
 PERFORM public.security_monitoring_export_denied_internal(p_occasion,p_dataset);
 RAISE;
END $$;
REVOKE ALL ON FUNCTION public.require_authoring_export_internal(bigint,bigint,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.authorize_authoring_export(p_occasion bigint,p_organization bigint,p_unit bigint,p_dataset text,p_columns jsonb DEFAULT '[]')
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_authoring_export_internal(p_occasion,p_organization,p_unit,p_dataset,p_columns);
 PERFORM public.security_monitoring_export_internal(p_occasion,p_dataset,NULL);
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.authorize_authoring_export(bigint,bigint,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.authorize_authoring_export(bigint,bigint,bigint,text,jsonb) TO authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_authoring_export_page(p_occasion bigint,p_organization bigint,p_unit bigint,p_dataset text,p_columns jsonb,p_after text DEFAULT NULL,p_limit integer DEFAULT 50)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE spec jsonb:=public.authoring_export_columns_internal_v1();rows jsonb; result jsonb; next_cursor text;
BEGIN
 PERFORM public.require_authoring_export_internal(p_occasion,p_organization,p_unit,p_dataset,p_columns);
 IF (spec ? p_dataset) IS NOT TRUE OR p_limit NOT BETWEEN 1 AND 50 OR jsonb_typeof(p_columns) IS DISTINCT FROM 'array' OR jsonb_array_length(p_columns) NOT BETWEEN 1 AND 20
  OR EXISTS(SELECT 1 FROM jsonb_array_elements_text(p_columns) c WHERE NOT(spec->p_dataset->'columns' ? c))
  OR jsonb_array_length(p_columns)<>(SELECT count(DISTINCT c) FROM jsonb_array_elements_text(p_columns) c) THEN
  RAISE invalid_parameter_value USING MESSAGE='closed export columns and page required'; END IF;
 IF p_dataset='orders' THEN
  result:=public.get_operator_orders_v1(p_occasion,p_organization,p_unit,p_limit,p_after::bigint);
  next_cursor:=result->>'nextCursor';
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',r->'id','symbol',r->'symbol','state',r->'state','createdAt',r->'createdAt','ticketCount',r->'ticketCount',
   'price',r->'price','currency',r->'currency','paid',r#>'{payment,paid}') ORDER BY n),'[]'::jsonb) INTO rows FROM jsonb_array_elements(result->'orders') WITH ORDINALITY x(r,n);
 ELSIF p_dataset='people' THEN
  SELECT coalesce(jsonb_agg(to_jsonb(page) ORDER BY page."userId"),'[]'::jsonb) INTO rows FROM (
   SELECT ou."user" AS "userId",ui.name,ui.surname,ui.email_readonly AS email,ui.phone,ui.birth_date AS "birthDate",ou.role,
    coalesce((ou.data->>'is_volunteer')::boolean,false) AS "isVolunteer",coalesce(ou.is_approved,false) AS "isApproved",ou.data->>'note' AS note
   FROM public.occasion_users ou JOIN public.user_info ui ON ui.id=ou."user" WHERE ou.occasion=p_occasion AND (p_after IS NULL OR ou."user">p_after::uuid) ORDER BY ou."user" LIMIT p_limit) page;
  IF jsonb_array_length(rows)=p_limit THEN next_cursor:=rows->-1->>'userId'; END IF;
 ELSIF p_dataset='events' THEN
  SELECT coalesce(jsonb_agg(to_jsonb(page) ORDER BY page.id),'[]'::jsonb) INTO rows FROM (
   SELECT e.id,e.title,e.start_time AS "startTime",e.end_time AS "endTime",e.max_participants AS "maxParticipants",coalesce(v.version,0) AS "aggregateVersion"
   FROM public.events e LEFT JOIN public.client_aggregate_versions v ON v.aggregate_type='event' AND v.scope_type='occasion' AND v.scope_id=p_occasion AND v.aggregate_id=e.id::text
   WHERE e.occasion=p_occasion AND (p_after IS NULL OR e.id>p_after::bigint) ORDER BY e.id LIMIT p_limit) page;
  IF jsonb_array_length(rows)=p_limit THEN next_cursor:=rows->-1->>'id'; END IF;
 ELSIF p_dataset='speakers' THEN
  SELECT coalesce(jsonb_agg(to_jsonb(page) ORDER BY page.id),'[]'::jsonb) INTO rows FROM (
   SELECT e.id,e.title,e.subtitle,e.description,coalesce(v.version,0) AS "aggregateVersion" FROM public.speakers e
   LEFT JOIN public.client_aggregate_versions v ON v.aggregate_type='speaker' AND v.scope_type='occasion' AND v.scope_id=p_occasion AND v.aggregate_id=e.id::text
   WHERE e.occasion=p_occasion AND (p_after IS NULL OR e.id>p_after::bigint) ORDER BY e.id LIMIT p_limit) page;
  IF jsonb_array_length(rows)=p_limit THEN next_cursor:=rows->-1->>'id'; END IF;
 ELSIF p_dataset='places' THEN
  SELECT coalesce(jsonb_agg(to_jsonb(page) ORDER BY page.id),'[]'::jsonb) INTO rows FROM (
   SELECT e.id,e.title,e.description,e.type,coalesce(v.version,0) AS "aggregateVersion" FROM public.places e
   LEFT JOIN public.client_aggregate_versions v ON v.aggregate_type='place' AND v.scope_type='occasion' AND v.scope_id=p_occasion AND v.aggregate_id=e.id::text
   WHERE e.occasion=p_occasion AND (p_after IS NULL OR e.id>p_after::bigint) ORDER BY e.id LIMIT p_limit) page;
  IF jsonb_array_length(rows)=p_limit THEN next_cursor:=rows->-1->>'id'; END IF;
 ELSIF p_dataset='feedback' THEN
  result:=public.get_event_feedback_export_page_internal_v1(p_occasion,p_after::bigint,p_limit);
  IF result->>'code'<>'200' THEN
   PERFORM public.security_monitoring_export_denied_internal(p_occasion,p_dataset);
   RAISE insufficient_privilege USING MESSAGE='feedback export denied';
  END IF;
  -- Preserve the existing projection, but use stable feedback ID order for export pages.
  SELECT coalesce(jsonb_agg(r ORDER BY (r->>'feedback_id')::bigint),'[]'::jsonb) INTO rows FROM jsonb_array_elements(result->'data') r;
  IF jsonb_array_length(rows)=p_limit THEN next_cursor:=rows->-1->>'feedback_id'; END IF;
 END IF;
 -- Drop unselected columns in SQL before any personal data crosses the boundary.
 SELECT coalesce(jsonb_agg((SELECT jsonb_object_agg(k,v) FROM jsonb_each(r) x(k,v) WHERE p_columns ? k) ORDER BY n),'[]'::jsonb) INTO rows
 FROM jsonb_array_elements(coalesce(rows,'[]')) WITH ORDINALITY x(r,n);
 PERFORM public.security_monitoring_export_internal(p_occasion,p_dataset,jsonb_array_length(rows));
 RETURN jsonb_build_object('columns',p_columns,'rows',rows,'nextCursor',next_cursor);
END $$;
REVOKE ALL ON FUNCTION public.get_authoring_export_page(bigint,bigint,bigint,text,jsonb,text,integer) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_authoring_export_page(bigint,bigint,bigint,text,jsonb,text,integer) TO authenticated,service_role;

-- SOURCE: groups/remove_occasion_user_domain.sql
-- One occasion-user teardown handler. Authorization and receipt belong to its callers.
CREATE OR REPLACE FUNCTION public.remove_occasion_user_domain_internal_v1(p_occasion bigint,p_user uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE groups bigint[]; impacts jsonb; v_before jsonb;
BEGIN
 PERFORM public.invalidate_member_access_invitations_internal_v1((SELECT unit FROM public.occasions WHERE id=p_occasion),p_occasion,p_user);
 PERFORM public.lock_activity_aggregate_internal_v1(p_occasion);
 SELECT COALESCE(array_agg(DISTINCT g.id),'{}') INTO groups FROM public.user_group_info g LEFT JOIN public.user_groups ug ON g.id=ug."group" WHERE g.occasion=p_occasion AND (ug."user"=p_user OR g.leader=p_user);
 impacts:=public.group_profile_impacts_internal_v1(p_occasion,ARRAY(SELECT "user" FROM public.user_groups WHERE "group"=ANY(groups))||ARRAY[p_user]);
 impacts:=(SELECT COALESCE(jsonb_agg(x),'[]') FROM jsonb_array_elements(impacts) x WHERE x->>'userId'<>p_user::text)||public.remove_user_activity_internal_v1(p_occasion,ARRAY[p_user]);
 UPDATE public.news SET created_by=NULL WHERE created_by=p_user AND occasion=p_occasion;
 UPDATE public.user_group_info SET leader=NULL WHERE occasion=p_occasion AND leader=p_user;
 DELETE FROM public.user_groups WHERE "user"=p_user AND "group"=ANY(groups);
 INSERT INTO public.client_aggregate_versions(aggregate_type,scope_type,scope_id,aggregate_id,version)
 SELECT 'user_group','occasion',p_occasion,id::text,1 FROM unnest(groups) id
 ON CONFLICT(aggregate_type,scope_type,scope_id,aggregate_id) DO UPDATE
 SET version=public.client_aggregate_versions.version+1,updated_at=clock_timestamp();
 DELETE FROM public.event_users WHERE "user"=p_user AND event IN(SELECT id FROM public.events WHERE occasion=p_occasion);
 DELETE FROM public.event_users_saved WHERE "user"=p_user AND event IN(SELECT id FROM public.events WHERE occasion=p_occasion);
 DELETE FROM public.user_news WHERE "user"=p_user AND occasion=p_occasion;
 -- Membership attention belongs to the deleted application, not the account.
 PERFORM public.notification_center_prepared_delete_events(ARRAY(SELECT e.id FROM public.notification_center_events e JOIN public.occasions o ON o.id=p_occasion AND o.organization=e.organization
  WHERE e.occasion=p_occasion AND e.kind='occasion_joined' AND e.data->>'userId'=p_user::text));
 DELETE FROM public.notification_center_events e
 USING public.occasions o
 WHERE o.id=p_occasion AND e.organization=o.organization AND e.occasion=o.id
   AND e.kind='occasion_joined' AND e.data->>'userId'=p_user::text;
 DELETE FROM public.occasion_users WHERE "user"=p_user AND occasion=p_occasion
 RETURNING to_jsonb(occasion_users) INTO v_before;
 PERFORM public.security_monitoring_membership_internal(NULL,p_occasion,p_user,
  v_before,NULL,'occasion_remove');
 DELETE FROM public.client_sync_private_scopes WHERE occasion=p_occasion AND user_id=p_user;
 DELETE FROM public.client_aggregate_versions WHERE aggregate_type='occasion_user' AND scope_type='occasion' AND scope_id=p_occasion AND aggregate_id=p_user::text;
 RETURN impacts;
END $$;
REVOKE ALL ON FUNCTION public.remove_occasion_user_domain_internal_v1(bigint,uuid) FROM PUBLIC,anon,authenticated;

-- SOURCE: people/access_invitations.sql
CREATE OR REPLACE FUNCTION public.access_invitation_valid_internal_v1(i public.access_invitations)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT (i.recipient_user IS NULL OR EXISTS(SELECT 1 FROM public.user_info WHERE id=i.recipient_user)) AND i.revoked_at IS NULL AND i.expires_at>now() AND public.can_offer_member_access_as_actor_internal_v1(i.created_by,i.scope_type,
  CASE WHEN i.scope_type='unit' THEN i.unit ELSE i.occasion END,i.offered_roles)
 AND EXISTS(SELECT 1 FROM public.units u WHERE u.id=i.unit AND u.organization=i.organization)
 AND (i.scope_type='unit' OR EXISTS(SELECT 1 FROM public.occasions o WHERE o.id=i.occasion AND o.unit=i.unit AND o.organization=i.organization));
$$;
REVOKE ALL ON FUNCTION public.access_invitation_valid_internal_v1(public.access_invitations) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_access_invitation(p_token text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE invitation public.access_invitations; result jsonb; identity_match jsonb;
BEGIN
 IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' THEN RETURN NULL; END IF;
 SELECT * INTO invitation FROM public.access_invitations WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex');
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF invitation.revoked_at IS NOT NULL THEN RETURN jsonb_build_object('reasonCode','invitation_revoked'); END IF;
 IF invitation.expires_at<=now() THEN RETURN jsonb_build_object('reasonCode','invitation_expired'); END IF;
 IF NOT public.access_invitation_valid_internal_v1(invitation) THEN RETURN NULL; END IF;
 IF invitation.recipient_user IS NULL THEN
  identity_match:=public.lookup_sign_in_email_internal(invitation.organization,invitation.email);
  IF identity_match->>'status' NOT IN ('exact','absent') THEN
   RETURN jsonb_build_object('reasonCode','invitation_revoked'); END IF;
 END IF;
 SELECT jsonb_build_object('email',invitation.email,'title',coalesce(o.title,u.title),'unitTitle',u.title,'organization',invitation.organization,
  'scope',jsonb_build_object('type',invitation.scope_type,'id',coalesce(invitation.occasion,invitation.unit)),
  'link',CASE WHEN invitation.scope_type='unit' THEN invitation.unit::text ELSE o.link END,
  'destination',CASE WHEN invitation.scope_type='unit' THEN '/unit/'||invitation.unit||'/edit' ELSE '/'||o.link||'/admin' END,
  'roles',invitation.offered_roles,'role',invitation.role,'accepted',invitation.accepted_at IS NOT NULL,
  'existingAccount',invitation.recipient_user IS NOT NULL OR coalesce(identity_match->>'status'='exact',false))
 INTO result FROM public.units u LEFT JOIN public.occasions o ON o.id=invitation.occasion WHERE u.id=invitation.unit;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.get_access_invitation(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_access_invitation(text) TO anon,authenticated;

CREATE OR REPLACE FUNCTION public.accept_access_invitation(p_token text,p_password text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE invitation public.access_invitations; recipient uuid; fresh boolean:=false; roles jsonb; un bigint;
 identity_match jsonb; before_row jsonb; after_row jsonb; ver bigint; commit_row public.client_commits; projection jsonb;
BEGIN
 IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' THEN RAISE invalid_parameter_value USING MESSAGE='invalid_invitation'; END IF;
 SELECT unit INTO un FROM public.access_invitations WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex');
 IF un IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='invalid_invitation'; END IF;
 PERFORM public.lock_member_access_internal_v1(un);
 SELECT * INTO STRICT invitation FROM public.access_invitations WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex');
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('user-sign-in-email:'||invitation.organization::text,0));
 IF invitation.recipient_user IS NOT NULL THEN
  SELECT id INTO recipient FROM public.user_info WHERE id=invitation.recipient_user;
  IF recipient IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='invitation_revoked'; END IF;
 ELSE
  identity_match:=public.lookup_sign_in_email_internal(invitation.organization,invitation.email);
  IF identity_match->>'status' NOT IN ('exact','absent') THEN
   RAISE invalid_parameter_value USING MESSAGE='invitation_revoked'; END IF;
  recipient:=(identity_match->>'userId')::uuid;
 END IF;
 -- Legacy order/reception teardown owns its membership row before invalidating
 -- offers. Take that same row before the invitation row to avoid an inverted
 -- lock order while retaining the canonical unit/identity locks for creation.
 IF recipient IS NOT NULL THEN
  IF invitation.scope_type='unit' THEN
   PERFORM 1 FROM public.unit_users WHERE unit=un AND "user"=recipient FOR UPDATE;
  ELSE
   PERFORM 1 FROM public.occasion_users WHERE occasion=invitation.occasion AND "user"=recipient FOR UPDATE;
  END IF;
 END IF;
 SELECT * INTO STRICT invitation FROM public.access_invitations WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex') FOR UPDATE;
 IF invitation.revoked_at IS NOT NULL THEN RAISE invalid_parameter_value USING MESSAGE='invitation_revoked'; END IF;
 IF invitation.expires_at<=now() THEN RAISE invalid_parameter_value USING MESSAGE='invitation_expired'; END IF;
 IF NOT public.access_invitation_valid_internal_v1(invitation) THEN RAISE insufficient_privilege USING MESSAGE='scope_denied'; END IF;
 -- Fence live inviter authorization against concurrent revocation.
 PERFORM 1 FROM public.unit_users WHERE unit=un AND "user"=invitation.created_by FOR SHARE;
 PERFORM 1 FROM public.organization_users WHERE organization=invitation.organization AND "user"=invitation.created_by FOR SHARE;
 IF invitation.occasion IS NOT NULL THEN PERFORM 1 FROM public.occasion_users WHERE occasion=invitation.occasion AND "user"=invitation.created_by FOR SHARE; END IF;
 IF NOT public.access_invitation_valid_internal_v1(invitation) THEN RAISE insufficient_privilege USING MESSAGE='scope_denied'; END IF;
 IF invitation.recipient_user IS NOT NULL THEN
  SELECT id INTO recipient FROM public.user_info WHERE id=invitation.recipient_user;
  IF recipient IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='invitation_revoked'; END IF;
 ELSE
  identity_match:=public.lookup_sign_in_email_internal(invitation.organization,invitation.email);
  IF identity_match->>'status' NOT IN ('exact','absent') THEN
   RAISE invalid_parameter_value USING MESSAGE='invitation_revoked'; END IF;
  recipient:=(identity_match->>'userId')::uuid;
 END IF;
 IF invitation.accepted_at IS NOT NULL THEN
  IF auth.uid() IS DISTINCT FROM invitation.accepted_by THEN RAISE insufficient_privilege USING MESSAGE='wrong_identity'; END IF;
  RETURN public.get_access_invitation(p_token)||jsonb_build_object('accepted',true,'newAccount',false);
 END IF;
 IF recipient IS NOT NULL THEN
  IF auth.uid() IS DISTINCT FROM recipient THEN RAISE insufficient_privilege USING MESSAGE='wrong_identity'; END IF;
 ELSE
  IF auth.uid() IS NOT NULL THEN RAISE insufficient_privilege USING MESSAGE='wrong_identity'; END IF;
  IF p_password IS NULL OR length(p_password)<8 OR octet_length(p_password)>1024 THEN RAISE invalid_parameter_value USING MESSAGE='invalid_password'; END IF;
  recipient:=public.create_user_in_organization_with_data_pure(invitation.organization,invitation.email,p_password,'{}');
  fresh:=true;
 END IF;
 roles:=invitation.offered_roles;
 PERFORM public.validate_access_roles_internal_v1(invitation.scope_type,roles);
 IF invitation.scope_type='unit' THEN
  SELECT to_jsonb(m) INTO before_row FROM public.unit_users m WHERE unit=un AND "user"=recipient FOR UPDATE;
  INSERT INTO public.unit_users(unit,"user",is_manager,is_editor,is_editor_view)
  VALUES(un,recipient,coalesce((roles->>'is_manager')::boolean,false),coalesce((roles->>'is_editor')::boolean,false),coalesce((roles->>'is_editor_view')::boolean,false))
  ON CONFLICT(unit,"user") DO UPDATE SET is_manager=coalesce(public.unit_users.is_manager,false) OR excluded.is_manager,
   is_editor=coalesce(public.unit_users.is_editor,false) OR excluded.is_editor,
   is_editor_view=coalesce(public.unit_users.is_editor_view,false) OR excluded.is_editor_view
  RETURNING to_jsonb(unit_users) INTO after_row;
 ELSE
  SELECT to_jsonb(m) INTO before_row FROM public.occasion_users m WHERE occasion=invitation.occasion AND "user"=recipient FOR UPDATE;
  INSERT INTO public.occasion_users(occasion,"user",data) SELECT invitation.occasion,recipient,
   jsonb_build_object('name',ui.name,'surname',ui.surname,'email',ui.email_readonly) FROM public.user_info ui WHERE ui.id=recipient
  ON CONFLICT(occasion,"user") DO NOTHING;
  UPDATE public.occasion_users SET
   is_manager=coalesce(is_manager,false) OR coalesce((roles->>'is_manager')::boolean,false),
   is_editor=coalesce(is_editor,false) OR coalesce((roles->>'is_editor')::boolean,false),
   is_editor_view=coalesce(is_editor_view,false) OR coalesce((roles->>'is_editor_view')::boolean,false),
   is_editor_order=coalesce(is_editor_order,false) OR coalesce((roles->>'is_editor_order')::boolean,false),
   is_editor_order_view=coalesce(is_editor_order_view,false) OR coalesce((roles->>'is_editor_order_view')::boolean,false),
   is_receptionist=coalesce(is_receptionist,false) OR coalesce((roles->>'is_receptionist')::boolean,false),
   is_approver=coalesce(is_approver,false) OR coalesce((roles->>'is_approver')::boolean,false),
   is_cleaning_crew=coalesce(is_cleaning_crew,false) OR coalesce((roles->>'is_cleaning_crew')::boolean,false),
   is_cleaning_blocked=coalesce(is_cleaning_blocked,false) OR coalesce((roles->>'is_cleaning_blocked')::boolean,false)
  WHERE occasion=invitation.occasion AND "user"=recipient
  RETURNING to_jsonb(occasion_users) INTO after_row;
 END IF;
 PERFORM public.security_monitoring_membership_internal(un,invitation.occasion,recipient,
  before_row,after_row,'invitation',invitation.id);
 UPDATE public.access_invitations SET recipient_user=recipient,accepted_by=recipient,accepted_at=clock_timestamp() WHERE id=invitation.id;
 INSERT INTO public.client_aggregate_versions(aggregate_type,scope_type,scope_id,aggregate_id,version)
 VALUES(CASE WHEN invitation.scope_type='unit' THEN 'unit_user' ELSE 'occasion_user' END,invitation.scope_type,
  coalesce(invitation.occasion,un),recipient::text,1)
 ON CONFLICT(aggregate_type,scope_type,scope_id,aggregate_id) DO UPDATE SET version=public.client_aggregate_versions.version+1,updated_at=clock_timestamp()
 RETURNING version INTO ver;
 IF invitation.scope_type='occasion' THEN
  PERFORM public.record_client_sync_commit_v1(invitation.occasion,'profile.team_invitation.accept','profile',
   jsonb_build_array(jsonb_build_object('entityType','occasion_user','entityId',recipient,'operation',CASE WHEN before_row IS NULL THEN 'insert' ELSE 'update' END,
   'safeLabel','Team invitation accepted','changedFields',jsonb_build_array('membership','rights'))),'{}'::text[],
   jsonb_build_array(jsonb_build_object('component','private_profile','userId',recipient)),'[]',
   CASE WHEN auth.uid() IS NULL THEN 'unknown' ELSE 'user' END,'Invited member accepted');
 ELSE
  INSERT INTO public.client_commits(unit,actor_id,actor_kind,source,change_class)
  VALUES(un,recipient,'user','profile.team_invitation.accept','profile') RETURNING * INTO commit_row;
  INSERT INTO public.client_commit_items(commit_id,item_index,entity_type,entity_id,operation,safe_label,changed_fields)
  VALUES(commit_row.commit_id,0,'unit_user',recipient::text,'update','Team invitation accepted',ARRAY['membership','rights']);
  PERFORM public.publish_unit_user_access_change_internal_v1(commit_row.commit_id,un,recipient);
  PERFORM public.fanout_unit_catalog_v1(commit_row.commit_id,un);
 END IF;
 RETURN public.get_access_invitation(p_token)||jsonb_build_object('accepted',true,'newAccount',fresh);
END $$;
REVOKE ALL ON FUNCTION public.accept_access_invitation(text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.accept_access_invitation(text,text) TO anon,authenticated;

CREATE OR REPLACE FUNCTION public.revoke_access_invitation(p_invitation uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE invitation public.access_invitations;
BEGIN
 SELECT * INTO STRICT invitation FROM public.access_invitations WHERE id=p_invitation;
 IF NOT public.can_offer_member_access_as_actor_internal_v1(auth.uid(),invitation.scope_type,coalesce(invitation.occasion,invitation.unit),invitation.offered_roles) THEN RAISE insufficient_privilege USING MESSAGE='scope_denied'; END IF;
 PERFORM public.lock_member_access_internal_v1(invitation.unit);
 SELECT * INTO STRICT invitation FROM public.access_invitations WHERE id=p_invitation FOR UPDATE;
 IF NOT public.can_offer_member_access_as_actor_internal_v1(auth.uid(),invitation.scope_type,coalesce(invitation.occasion,invitation.unit),invitation.offered_roles) THEN RAISE insufficient_privilege USING MESSAGE='scope_denied'; END IF;
 UPDATE public.access_invitations SET revoked_at=coalesce(revoked_at,clock_timestamp()) WHERE id=p_invitation AND accepted_at IS NULL;
 UPDATE public.email_messages SET workflow_state='cancelled',last_error='invitation_revoked'
 WHERE message_id=invitation.message_id AND invitation.accepted_at IS NULL AND workflow_state IN ('pending','blocked','preparing','retry_wait');
 RETURN jsonb_build_object('revoked',invitation.accepted_at IS NULL,'accepted',invitation.accepted_at IS NOT NULL);
END $$;
REVOKE ALL ON FUNCTION public.revoke_access_invitation(uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.revoke_access_invitation(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_member_access_status(p_scope text,p_id bigint,p_user uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE result jsonb;
BEGIN
 IF NOT public.can_manage_member_access(p_scope,p_id) THEN RAISE insufficient_privilege USING MESSAGE='scope_denied'; END IF;
 SELECT jsonb_build_object('invitations',coalesce((SELECT jsonb_agg(jsonb_build_object('id',i.id,'email',i.email,'roles',i.offered_roles,
  'acceptedAt',i.accepted_at,'revokedAt',i.revoked_at,'expiresAt',i.expires_at,'messageId',i.message_id)) FROM public.access_invitations i
  WHERE (p_scope='unit' AND i.scope_type='unit' AND i.unit=p_id OR p_scope='occasion' AND i.occasion=p_id)
  AND (p_user IS NULL OR i.recipient_user=p_user OR i.email=(SELECT lower(btrim(email_readonly)) FROM public.user_info WHERE id=p_user))),'[]'),
  'messages',coalesce((SELECT jsonb_agg(jsonb_build_object('messageId',m.message_id,'userId',m.recipient_user,'recipient',m.recipient,'code',m.code,
   'state',CASE WHEN m.workflow_state='unknown' THEN 'dispatch_unresolved' WHEN m.bounced_at IS NOT NULL OR m.provider_failure IN ('reject','rendering_failure') THEN 'failed' WHEN m.workflow_state='accepted' THEN CASE WHEN m.delivered_at IS NOT NULL THEN 'delivered' ELSE 'provider_accepted' END
    WHEN m.workflow_state IN ('pending','blocked','preparing','sending','retry_wait','unknown') THEN 'queued'
    WHEN m.workflow_state='dead' THEN 'failed' ELSE m.workflow_state END,'providerAcceptedAt',m.accepted_at,'deliveredAt',m.delivered_at))
   FROM public.email_messages m WHERE (p_scope='unit' AND m.occasion IS NULL AND m.unit=p_id OR p_scope='occasion' AND m.occasion=p_id)
   AND m.code IN ('SIGN_IN_CODE','TEAM_ACCESS_NOTICE','TEAM_INVITATION') AND (p_user IS NULL OR m.recipient_user=p_user OR EXISTS
    (SELECT 1 FROM public.access_invitations i WHERE i.message_id=m.message_id AND i.email=(SELECT lower(btrim(email_readonly)) FROM public.user_info WHERE id=p_user)))),'[]')) INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.get_member_access_status(text,bigint,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_member_access_status(text,bigint,uuid) TO authenticated;

-- Published link/RPC adapters for installed clients; retire only after link expiry
-- and enforced upgrade. The public /team-invitation path remains unchanged.
CREATE OR REPLACE FUNCTION public.get_occasion_team_invitation(p_token text) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path=public,extensions AS $$ SELECT CASE WHEN r ? 'reasonCode' OR r#>>'{scope,type}'='unit' THEN NULL ELSE r END FROM (SELECT public.get_access_invitation(p_token) r) v; $$;
CREATE OR REPLACE FUNCTION public.accept_occasion_team_invitation(p_token text,p_password text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM public.access_invitations WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex') AND scope_type='unit') THEN
  RAISE invalid_parameter_value USING MESSAGE='upgrade_required'; END IF;
 RETURN public.accept_access_invitation(p_token,p_password);
END $$;
REVOKE ALL ON FUNCTION public.get_occasion_team_invitation(text),public.accept_occasion_team_invitation(text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_occasion_team_invitation(text),public.accept_occasion_team_invitation(text,text) TO anon,authenticated;

CREATE OR REPLACE FUNCTION public.resend_access_invitation(p_invitation uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE i public.access_invitations;
BEGIN
 SELECT * INTO STRICT i FROM public.access_invitations WHERE id=p_invitation;
 IF NOT public.can_offer_member_access_as_actor_internal_v1(auth.uid(),i.scope_type,coalesce(i.occasion,i.unit),i.offered_roles) THEN RAISE insufficient_privilege USING MESSAGE='scope_denied'; END IF;
 IF EXISTS(SELECT 1 FROM public.email_messages WHERE message_id=i.message_id AND workflow_state IN ('pending','preparing','sending','retry_wait','unknown')) THEN
  RAISE invalid_parameter_value USING MESSAGE='dispatch_unresolved'; END IF;
 RETURN jsonb_build_object('scope',jsonb_build_object('type',i.scope_type,'id',coalesce(i.occasion,i.unit)),
  'operation','send_invitation','communication','invite_to_accept','email',i.email,'roles',i.offered_roles,'predecessor',i.id);
END $$;
REVOKE ALL ON FUNCTION public.resend_access_invitation(uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.resend_access_invitation(uuid) TO authenticated;

-- SOURCE: users/save_occasion_user_for_edit.sql
CREATE OR REPLACE FUNCTION public.save_occasion_user_for_edit_internal_v1(input_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_occasion bigint := (input_data->>'occasion')::bigint;
    v_user uuid := (input_data->>'user')::uuid;
    v_unit bigint;
    v_data jsonb := CASE WHEN jsonb_typeof(input_data->'data') = 'object'
                         THEN (input_data->'data')-'is_invited' ELSE '{}'::jsonb END;
    v_services jsonb := CASE WHEN jsonb_typeof(input_data->'services') = 'object'
                             THEN input_data->'services' ELSE '{}'::jsonb END;
    v_catalog jsonb;
    v_existing_services jsonb;
    v_code text;
    v_global_before jsonb;
    v_membership_before jsonb;
    v_membership_after jsonb;
BEGIN
    SELECT o.unit,
           CASE WHEN jsonb_typeof(o.services) = 'object'
                THEN o.services ELSE '{}'::jsonb END
      INTO v_unit, v_catalog
      FROM public.occasions o
     WHERE o.id = v_occasion;

    IF v_unit IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Occasion not found');
    END IF;

    -- Keep the write boundary at occasion management level. In particular,
    -- a unit editor must not gain the ability to assign manager/editor flags
    -- through this SECURITY DEFINER function.
    IF NOT public.can_manage_occasion_participants(v_occasion) THEN
        RETURN jsonb_build_object('code', 403, 'message', 'Not authorized to update occasion users');
    END IF;

    SELECT CASE WHEN jsonb_typeof(ou.services) = 'object'
                THEN ou.services ELSE '{}'::jsonb END
      INTO v_existing_services
      FROM public.occasion_users ou
     WHERE ou.occasion = v_occasion AND ou."user" = v_user;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Occasion user not found');
    END IF;

    -- Every assigned accommodation code must still exist in this occasion's
    -- catalog. This keeps the grid select and persisted service data aligned.
    FOR v_code IN
        SELECT key FROM jsonb_each(
            CASE WHEN jsonb_typeof(v_services->'accommodation') = 'object'
                 THEN v_services->'accommodation' ELSE '{}'::jsonb END
        )
    LOOP
        IF NOT EXISTS (
            SELECT 1
              FROM jsonb_array_elements(
                  CASE WHEN jsonb_typeof(v_catalog->'accommodation') = 'array'
                       THEN v_catalog->'accommodation' ELSE '[]'::jsonb END
              ) item
             WHERE item->>'code' = v_code
        ) AND NOT COALESCE((
            -- Historical assignments can outlive a removed catalog item.
            -- Preserve such a code on unrelated edits, but never allow a new
            -- unknown code to be introduced.
            jsonb_typeof(v_existing_services->'accommodation') = 'object'
            AND (v_existing_services->'accommodation') ? v_code
        ), false) THEN
            RETURN jsonb_build_object('code', 400, 'message', 'Unknown accommodation code: ' || v_code);
        END IF;
    END LOOP;

    SELECT to_jsonb(ui) INTO v_global_before FROM public.user_info ui WHERE id=v_user FOR UPDATE;
    UPDATE public.user_info
       SET data = COALESCE(user_info.data, '{}'::jsonb)
                  || public.get_user_profile_data_patch(v_data),
           name = COALESCE(v_data->>'name', user_info.name),
           surname = COALESCE(v_data->>'surname', user_info.surname),
           sex = COALESCE(v_data->>'sex', user_info.sex),
           phone = CASE
               WHEN v_data ? 'phone' THEN v_data->>'phone'
               ELSE user_info.phone
           END,
           birth_date = CASE
               WHEN v_data ? 'birthDate'
                   THEN NULLIF(v_data->>'birthDate', '')::date
               ELSE user_info.birth_date
           END
     WHERE id = v_user;

    PERFORM public.publish_user_profile_change_internal_v1(v_user,v_occasion,v_global_before);

    SELECT to_jsonb(m) INTO v_membership_before FROM public.occasion_users m
     WHERE m.occasion=v_occasion AND m."user"=v_user FOR UPDATE;

    IF EXISTS(SELECT 1 FROM public.occasion_users m WHERE m.occasion=v_occasion AND m."user"=v_user
     AND EXISTS(SELECT 1 FROM jsonb_each(to_jsonb(m)) r WHERE r.key IN ('is_manager','is_editor','is_editor_view','is_editor_order','is_editor_order_view','is_receptionist','is_approver','is_cleaning_crew') AND r.value='true' AND input_data->r.key='false')) THEN
      PERFORM public.invalidate_member_access_invitations_internal_v1(v_unit,v_occasion,v_user);
    END IF;
    UPDATE public.occasion_users
       SET data = v_data,
           -- A grid may edit only one service family. Merge top-level service
           -- keys so changing accommodation never erases food (and vice versa).
           -- An explicitly supplied empty object still clears that family.
           services = COALESCE(occasion_users.services, '{}'::jsonb) || v_services,
           role = CASE WHEN input_data ? 'role' THEN (input_data->>'role')::int ELSE role END,
           is_editor = COALESCE((input_data->>'is_editor')::boolean, is_editor),
           is_editor_view = COALESCE((input_data->>'is_editor_view')::boolean, is_editor_view),
           is_editor_order = COALESCE((input_data->>'is_editor_order')::boolean, is_editor_order),
           is_editor_order_view = COALESCE((input_data->>'is_editor_order_view')::boolean, is_editor_order_view),
           is_cleaning_crew = COALESCE((input_data->>'is_cleaning_crew')::boolean, is_cleaning_crew),
           is_cleaning_blocked = COALESCE((input_data->>'is_cleaning_blocked')::boolean, is_cleaning_blocked),
           is_receptionist = COALESCE((input_data->>'is_receptionist')::boolean, is_receptionist),
           is_approver = COALESCE((input_data->>'is_approver')::boolean, is_approver),
           is_approved = COALESCE((input_data->>'is_approved')::boolean, is_approved),
           is_manager = COALESCE((input_data->>'is_manager')::boolean, is_manager)
     WHERE occasion = v_occasion AND "user" = v_user
     RETURNING to_jsonb(occasion_users) INTO v_membership_after;

    PERFORM public.security_monitoring_membership_internal(v_unit,v_occasion,v_user,
      v_membership_before,v_membership_after,'occasion_edit');

    RETURN jsonb_build_object('code', 200, 'message', 'Occasion user updated');
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('code', 500, 'message', SQLERRM);
END;
$$;

-- Released grid facade. Baseline is read under the membership lock.
CREATE OR REPLACE FUNCTION public.save_occasion_user_for_edit(input_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE oc bigint:=(input_data->>'occasion')::bigint; usr uuid:=(input_data->>'user')::uuid; ver bigint; r jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT(public.can_manage_occasion_participants(oc)) THEN RETURN jsonb_build_object('code',403); END IF;
 PERFORM public.lock_people_scope_internal_v1(oc);
 PERFORM 1 FROM public.user_info WHERE id=usr FOR UPDATE;
 PERFORM 1 FROM public.occasion_users WHERE occasion=oc AND "user"=usr FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('code',404); END IF;
 SELECT coalesce(v.version,0) INTO ver FROM (SELECT 1) seed LEFT JOIN public.client_aggregate_versions v
 ON v.aggregate_type='occasion_user' AND v.scope_type='occasion' AND v.scope_id=oc AND v.aggregate_id=usr::text;
 input_data:=jsonb_set(input_data,'{data}',CASE WHEN jsonb_typeof(input_data->'data')='object' THEN (input_data->'data')-'is_invited' ELSE '{}' END);
 r:=public.save_profile_client_sync_v1(oc,usr,extensions.gen_random_uuid(),ver,input_data);
 RETURN jsonb_build_object('code',r->'code','message',r#>'{data,message}');
END $$;
REVOKE ALL ON FUNCTION public.save_occasion_user_for_edit_internal_v1(jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.save_occasion_user_for_edit(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_occasion_user_for_edit(jsonb) TO authenticated;

-- SOURCE: users/unit_access_deletion.sql
-- Canonical owner recovered from the recorded effective main schema.
-- Public signatures, response envelopes and existing execution roles are preserved.

CREATE OR REPLACE FUNCTION public.delete_unit_user_internal_v1(usr uuid, unit_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE v_before jsonb; v_member record; v_after jsonb;
BEGIN
    IF NOT public.can_manage_unit_users(unit_id) THEN
      RAISE insufficient_privilege USING MESSAGE='unit manager required';
    END IF;
    PERFORM public.invalidate_member_access_invitations_internal_v1(unit_id,NULL,usr);
    DELETE FROM unit_users
    WHERE "user" = usr AND unit = unit_id RETURNING to_jsonb(unit_users) INTO v_before;

    PERFORM public.security_monitoring_membership_internal(unit_id,NULL,usr,v_before,NULL,'unit_remove');

    FOR v_member IN SELECT m.occasion,to_jsonb(m) AS snapshot
      FROM public.occasion_users m JOIN public.occasions o ON m.occasion=o.id
      WHERE m."user"=usr AND o.unit=unit_id ORDER BY m.occasion FOR UPDATE OF m
    LOOP
      UPDATE public.occasion_users SET is_editor=false,is_manager=false,is_editor_view=false
      WHERE "user"=usr AND occasion=v_member.occasion RETURNING to_jsonb(occasion_users) INTO v_after;
      PERFORM public.security_monitoring_membership_internal(unit_id,v_member.occasion,usr,
        v_member.snapshot,v_after,'unit_remove');
    END LOOP;

    RETURN jsonb_build_object('code', 200);
END;
$function$
;
REVOKE ALL ON FUNCTION public.delete_unit_user_internal_v1(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;

GRANT EXECUTE ON FUNCTION public.delete_unit_user_internal_v1(uuid,bigint) TO postgres;

CREATE OR REPLACE FUNCTION public.delete_unit_user_client_sync_v1(p_user uuid, p_unit bigint, p_command_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE v_actor uuid:=auth.uid(); v_begin jsonb; v_hash text; v_before jsonb;
  v_after jsonb; v_result jsonb; v_commit public.client_commits%ROWTYPE;

BEGIN
  IF v_actor IS NULL OR p_user IS NULL
    OR NOT public.can_manage_unit_users(p_unit) THEN
    RAISE insufficient_privilege USING MESSAGE='unit manager required'; END IF;
  PERFORM public.lock_people_scope_internal_v1(NULL,NULL,p_unit);
  PERFORM pg_catalog.pg_advisory_xact_lock(-p_unit);
  IF NOT public.can_manage_unit_users(p_unit) THEN RAISE insufficient_privilege USING MESSAGE='unit manager required'; END IF;
  v_hash:=encode(extensions.digest(convert_to(jsonb_build_object(
    'unit',p_unit,'userId',p_user)::text,'UTF8'),'sha256'),'hex');
  v_begin:=public.begin_unit_client_mutation_v1(p_command_id,
    'profile.unit_access.delete',p_unit,v_actor,v_hash);
  IF v_begin->>'disposition'='replay' THEN RETURN v_begin->'response'; END IF;
  SELECT jsonb_build_object('unitUser',(SELECT to_jsonb(uu)
      FROM public.unit_users uu WHERE uu.unit=p_unit AND uu."user"=p_user),
    'occasionUsers',COALESCE((SELECT jsonb_agg(to_jsonb(ou) ORDER BY ou.occasion)
      FROM public.occasion_users ou JOIN public.occasions o ON o.id=ou.occasion
      WHERE o.unit=p_unit AND ou."user"=p_user),'[]'::jsonb)) INTO v_before;
  v_result:=public.delete_unit_user_internal_v1(p_user,p_unit);
  SELECT jsonb_build_object('unitUser',(SELECT to_jsonb(uu)
      FROM public.unit_users uu WHERE uu.unit=p_unit AND uu."user"=p_user),
    'occasionUsers',COALESCE((SELECT jsonb_agg(to_jsonb(ou) ORDER BY ou.occasion)
      FROM public.occasion_users ou JOIN public.occasions o ON o.id=ou.occasion
      WHERE o.unit=p_unit AND ou."user"=p_user),'[]'::jsonb)) INTO v_after;
  IF v_before IS NOT DISTINCT FROM v_after THEN
    RETURN public.complete_client_mutation_outcome_v1(p_command_id,'unchanged',200,
      jsonb_build_object('userId',p_user)); END IF;
  INSERT INTO public.client_commits
    (unit,actor_id,actor_display,actor_kind,source,change_class)
  SELECT p_unit,v_actor,nullif(concat_ws(' ',ui.name,ui.surname),''),'user',
    'profile.unit_access.delete','profile' FROM public.user_info ui
    WHERE ui.id=v_actor RETURNING * INTO v_commit;
  INSERT INTO public.client_commit_items
    (commit_id,item_index,entity_type,entity_id,operation,safe_label,changed_fields)
  VALUES (v_commit.commit_id,0,'unit_user',p_user::text,'delete','Unit access',
    ARRAY['rights']);
  PERFORM public.publish_unit_user_access_change_internal_v1(v_commit.commit_id,p_unit,p_user);
  RETURN public.finish_client_mutation_v1(p_command_id,jsonb_build_object(
    'status','applied','code',200,'data',jsonb_build_object('userId',p_user),
    'mutation',jsonb_build_object('commandId',p_command_id,'receiptId',p_command_id,
      'commitId',v_commit.commit_id,'replayed',false,'occurredAt',v_commit.occurred_at),
    'sync',jsonb_build_object('replacements','[]'::jsonb)),v_commit.commit_id);
END; $function$
;
REVOKE ALL ON FUNCTION public.delete_unit_user_client_sync_v1(uuid,bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;

GRANT EXECUTE ON FUNCTION public.delete_unit_user_client_sync_v1(uuid,bigint,uuid) TO postgres,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.delete_unit_user(usr uuid, unit_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE v_response jsonb;
BEGIN
  v_response:=public.delete_unit_user_client_sync_v1(
    usr,unit_id,extensions.gen_random_uuid());
  RETURN jsonb_build_object('code',(v_response->>'code')::integer)
    ||COALESCE(v_response->'data','{}'::jsonb);
END; $function$
;
REVOKE ALL ON FUNCTION public.delete_unit_user(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;

GRANT EXECUTE ON FUNCTION public.delete_unit_user(uuid,bigint) TO postgres,authenticated,service_role;

-- SOURCE: users/update_unit_user.sql
CREATE OR REPLACE FUNCTION public.update_unit_user_internal_v1(
    input_data jsonb
) RETURNS jsonb
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    -- Variables extracted from input_data
    v_user uuid;
    v_unit bigint;
    v_is_manager boolean;
    v_is_editor boolean;
    v_is_editor_view boolean;
    v_data jsonb;

    -- Internal helper variables
    v_update_user_payload jsonb;
    v_update_user_result jsonb;
    v_final_user_uuid uuid;
    v_before jsonb;
    v_after jsonb;
BEGIN
    -- 1. Extract and validate fields from the input JSONB
    v_user := (input_data->>'user')::uuid;
    v_unit := (input_data->>'unit')::bigint;
    v_is_manager := (input_data->>'is_manager')::boolean;
    v_is_editor := (input_data->>'is_editor')::boolean;
    v_is_editor_view := (input_data->>'is_editor_view')::boolean;

    -- Default the 'data' field to an empty jsonb object if it's null or an empty string
    v_data := CASE
                WHEN input_data->>'data' IS NULL OR input_data->>'data' = ''
                THEN '{}'::jsonb
                ELSE input_data->'data'
              END;

    -- 2. Perform initial validation
    IF v_unit IS NULL THEN
        RETURN jsonb_build_object('code', 400, 'message', 'The "unit" field is required.');
    END IF;

    IF NOT EXISTS (SELECT 1 FROM public.units WHERE id = v_unit) THEN
      RETURN jsonb_build_object('code', 404, 'message', 'Unit not found');
    END IF;

    -- 3. Authorization Check: Verify the calling user is a manager for the specified unit
    IF NOT public.can_manage_unit_users(v_unit) THEN
      RETURN jsonb_build_object('code', 403, 'message', 'Unauthorized: You must be a manager of this unit.');
    END IF;

    -- 4. Prepare payload to call the update_user function
    -- The `update_user` function expects email, name, surname etc., to be inside its 'data' payload.
    -- We will ensure these fields are present in v_data before making the call.
    IF input_data ? 'name' THEN v_data := v_data || jsonb_build_object('name', input_data->>'name'); END IF;
    IF input_data ? 'surname' THEN v_data := v_data || jsonb_build_object('surname', input_data->>'surname'); END IF;
    IF input_data ? 'sex' THEN v_data := v_data || jsonb_build_object('sex', input_data->>'sex'); END IF;
    IF v_user IS NULL AND input_data ? 'email' THEN
        v_data := v_data || jsonb_build_object('email', input_data->>'email');
    END IF;

    v_update_user_payload := jsonb_build_object(
        'user', v_user,
        'unit', v_unit,
        'data', v_data
    );

    -- 5. Call update_user and handle its response
    v_update_user_result := public.update_user_internal_v1(v_update_user_payload);

    -- If the sub-function did not return a success code (200 or 201), pass its error response through.
    IF (v_update_user_result->>'code')::int NOT IN (200, 201) THEN
        RETURN v_update_user_result;
    END IF;

    -- Extract the definitive user UUID returned from the update_user function
    v_final_user_uuid := (v_update_user_result->>'user')::uuid;

    -- Sanity check in case update_user succeeds but doesn't return a UUID
    IF v_final_user_uuid IS NULL THEN
      RETURN jsonb_build_object('code', 500, 'message', 'Failed to retrieve user UUID after profile update.', 'lol', (v_update_user_result));
    END IF;

    PERFORM public.ensure_unit_membership_internal_v1(v_unit,v_final_user_uuid);
    SELECT to_jsonb(m) INTO v_before FROM public.unit_users m
    WHERE m.unit=v_unit AND m."user"=v_final_user_uuid FOR UPDATE;

    IF EXISTS(SELECT 1 FROM public.unit_users m WHERE m.unit=v_unit AND m."user"=v_final_user_uuid
      AND (m.is_manager AND NOT coalesce(v_is_manager,false) OR m.is_editor AND NOT coalesce(v_is_editor,false)
       OR m.is_editor_view AND NOT coalesce(v_is_editor_view,false))) THEN
      PERFORM public.invalidate_member_access_invitations_internal_v1(v_unit,NULL,v_final_user_uuid);
    END IF;
    -- 6. Insert or Update the user's roles in the unit (UPSERT)
    INSERT INTO public.unit_users("user", unit, is_manager, is_editor, is_editor_view, data)
    VALUES (v_final_user_uuid, v_unit, v_is_manager, v_is_editor, v_is_editor_view, v_data)
    ON CONFLICT ("user", unit) DO UPDATE
    SET is_manager     = EXCLUDED.is_manager,
        is_editor      = EXCLUDED.is_editor,
        is_editor_view = EXCLUDED.is_editor_view,
        data           = EXCLUDED.data
    RETURNING to_jsonb(unit_users) INTO v_after;
    PERFORM public.security_monitoring_membership_internal(v_unit,NULL,v_final_user_uuid,
      v_before,v_after,'unit_edit');

    -- 7. Return a final success response
    RETURN jsonb_build_object(
      'code', 200,
      'message', 'User role in unit updated successfully',
      'user', v_final_user_uuid::text
    );

EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'code', 500,
      'message', SQLERRM
    );
END;
$$ LANGUAGE plpgsql;
REVOKE ALL ON FUNCTION public.update_unit_user_internal_v1(jsonb) FROM PUBLIC,anon,authenticated,service_role;
