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
