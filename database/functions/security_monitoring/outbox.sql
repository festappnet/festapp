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
