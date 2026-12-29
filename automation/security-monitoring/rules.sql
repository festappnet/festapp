BEGIN;
CREATE TABLE security.policies (
 environment text NOT NULL,
 organization bigint NOT NULL,
 rule text NOT NULL,
 mode text NOT NULL CHECK (mode IN ('off','record','alert')),
 version integer NOT NULL CHECK (version>0),
 short_rows integer CHECK (short_rows>0),
 long_rows integer CHECK (long_rows>0),
 CHECK (rule<>'data_release' OR (short_rows IS NOT NULL AND long_rows IS NOT NULL)),
 PRIMARY KEY (environment,organization,rule)
);
CREATE TABLE security.approved_grants (
 environment text NOT NULL,
 organization bigint NOT NULL,
 actor uuid NOT NULL,
 subject uuid NOT NULL,
 unit_id bigint NOT NULL,
 occasion_id bigint,
 before_roles jsonb NOT NULL,
 after_roles jsonb NOT NULL,
 starts_at timestamptz NOT NULL,
 ends_at timestamptz NOT NULL,
 reference text NOT NULL,
 CHECK (ends_at>starts_at AND ends_at-starts_at<=interval '1 hour')
);

CREATE INDEX events_actor_window ON security.events
 (environment,organization,(body->>'actor'),(body->>'kind'),occurred_at);
CREATE INDEX incidents_correlation ON security.incidents(environment,organization,rule,rule_version,observed_at);

-- Delivery is recorded in the same commit as the incident. Config is
-- independently controlled and defaults to off for every rule and tenant.
CREATE FUNCTION security.open_incident(
 p_env text,p_org bigint,p_rule text,p_episode text,p_severity text,p_reason text,
 p_at timestamptz,p_evidence jsonb DEFAULT '[]',p_hold interval DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,security AS $$
DECLARE v_id uuid; config security.policies;
BEGIN
 SELECT * INTO config FROM security.policies
 WHERE (environment,organization,rule)=(p_env,p_org,p_rule);
 IF config.mode IS NULL OR config.mode='off' THEN RETURN NULL; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(concat_ws('/',p_env,p_org,'security-incident'),0));
 IF p_hold IS NOT NULL THEN
  SELECT id INTO v_id FROM security.incidents
  WHERE (environment,organization,rule,rule_version)=(p_env,p_org,p_rule,config.version)
   AND left(episode,length(p_episode)+1)=p_episode||'/'
   AND p_at BETWEEN signal_from-p_hold AND signal_through+p_hold
  ORDER BY observed_at,id LIMIT 1;
  IF v_id IS NULL THEN p_episode:=p_episode||'/'||extract(epoch FROM p_at)::text; END IF;
 END IF;
 IF v_id IS NULL THEN
  INSERT INTO security.incidents(environment,organization,rule,rule_version,episode,severity,reason,observed_at,signal_from,signal_through)
  VALUES(p_env,p_org,p_rule,config.version,p_episode,p_severity,p_reason,p_at,p_at,p_at)
  ON CONFLICT(environment,organization,rule,rule_version,episode) DO NOTHING RETURNING id INTO v_id;
  IF v_id IS NULL THEN
   SELECT id INTO v_id FROM security.incidents
   WHERE (environment,organization,rule,rule_version,episode)=(p_env,p_org,p_rule,config.version,p_episode);
  END IF;
 END IF;
 IF v_id IS NOT NULL THEN
  IF p_hold IS NOT NULL THEN
   UPDATE security.incidents SET signal_from=least(signal_from,p_at),signal_through=greatest(signal_through,p_at)
   WHERE id=v_id AND (p_at<signal_from OR p_at>signal_through);
  END IF;
  IF config.mode='alert' AND p_severity<>'info' THEN
   INSERT INTO security.delivery(incident,channel)
   VALUES(v_id,'monitoring') ON CONFLICT DO NOTHING;
   IF p_severity='critical' THEN
    INSERT INTO security.delivery(incident,channel,first_due_at,next_attempt)
    VALUES(v_id,'critical',clock_timestamp(),clock_timestamp()),
          (v_id,'escalation',clock_timestamp()+interval '5 minutes',clock_timestamp()+interval '5 minutes')
    ON CONFLICT DO NOTHING;
   END IF;
  END IF;
  INSERT INTO security.evidence(incident,environment,source,event)
  SELECT v_id,p_env,e.source,e.id FROM jsonb_to_recordset(p_evidence) AS r(source text,id uuid)
  JOIN security.events e ON (e.environment,e.source,e.id,e.organization)=(p_env,r.source,r.id,p_org)
  ON CONFLICT DO NOTHING;
 END IF;
 RETURN v_id;
END $$;

CREATE FUNCTION security.grant_approved(e security.events)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,security AS $$
 SELECT EXISTS(SELECT FROM security.approved_grants g WHERE g.environment=e.environment
  AND g.organization=e.organization AND g.actor::text=e.body->>'actor'
  AND g.subject::text=e.body->>'subject' AND g.unit_id::text=e.body->>'unit'
  AND g.occasion_id::text IS NOT DISTINCT FROM e.body->>'occasion'
  AND e.occurred_at BETWEEN g.starts_at AND g.ends_at
  AND g.before_roles=e.body#>'{context,before}' AND g.after_roles=e.body#>'{context,after}');
$$;

CREATE FUNCTION security.scope_contains(p_parent jsonb,p_child jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,security AS $$
 SELECT (p_parent->>'unit' IS NULL OR p_parent->>'unit'=p_child->>'unit')
  AND (p_parent->>'occasion' IS NULL OR p_parent->>'occasion'=p_child->>'occasion');
$$;

CREATE FUNCTION security.evaluate_event(e security.events)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,security AS $$
DECLARE
 v_kind text := e.body->>'kind';
 v_actor text := e.body->>'actor';
 v_dataset text := e.body#>>'{context,dataset}';
 candidate security.events;
 grant_event security.events;
 cfg security.policies;
 wait_window interval;
 threshold integer;
 total bigint;
 proofs jsonb;
 auth_proofs jsonb;
 auth_reason text;
 final_page security.events;
 v_anchor timestamptz;
 v_export_actor text;
 v_high_impact boolean;
BEGIN
 IF v_kind='permission_changed' AND NOT security.grant_approved(e) THEN
  v_high_impact:=EXISTS (SELECT FROM jsonb_array_elements_text(e.body#>'{context,after}') r
    WHERE r IN ('is_manager','is_editor_order') AND NOT (e.body#>'{context,before}' ? r));
  PERFORM security.open_incident(e.environment,e.organization,'permission_change',e.source||'/'||e.id,
   CASE WHEN v_high_impact THEN 'warning' ELSE 'info' END,
   CASE WHEN v_high_impact THEN 'unapproved_high_impact_grant' ELSE 'unexpected_permission_change' END,
   e.occurred_at,jsonb_build_array(jsonb_build_object('source',e.source,'id',e.id)));
 END IF;
 IF v_actor IS NULL THEN RETURN; END IF;
 SELECT * INTO cfg FROM security.policies
 WHERE (environment,organization,rule)=(e.environment,e.organization,'data_release');

 IF v_kind='export_page' AND cfg.mode IN ('record','alert') THEN
  FOREACH wait_window IN ARRAY ARRAY[interval '15 minutes',interval '24 hours']
  LOOP
   threshold:=CASE WHEN wait_window=interval '15 minutes' THEN cfg.short_rows ELSE cfg.long_rows END;
   SELECT min(windowed.occurred_at) INTO v_anchor FROM (
    SELECT p.occurred_at,sum((p.body#>>'{context,rows}')::int) OVER (
      ORDER BY p.occurred_at RANGE BETWEEN wait_window PRECEDING AND CURRENT ROW) AS row_count
    FROM security.events p
    WHERE (p.environment,p.organization,p.body->>'actor',p.body->>'kind')=(e.environment,e.organization,v_actor,'export_page')
     AND p.body->>'occasion'=e.body->>'occasion' AND p.body#>>'{context,dataset}'=v_dataset
     AND p.occurred_at BETWEEN e.occurred_at-wait_window AND e.occurred_at+wait_window
   ) windowed WHERE windowed.occurred_at>=e.occurred_at AND windowed.row_count>=threshold;
   IF v_anchor IS NULL THEN CONTINUE; END IF;
   SELECT jsonb_agg(jsonb_build_object('source',p.source,'id',p.id)) INTO proofs FROM security.events p
   WHERE (p.environment,p.organization,p.body->>'actor',p.body->>'kind')=(e.environment,e.organization,v_actor,'export_page')
    AND p.body->>'occasion'=e.body->>'occasion' AND p.body#>>'{context,dataset}'=v_dataset
    AND p.occurred_at BETWEEN v_anchor-wait_window AND v_anchor;
   PERFORM security.open_incident(e.environment,e.organization,'data_release',
    concat_ws('/',v_actor,e.body->>'occasion',v_dataset,extract(epoch FROM wait_window)::integer),
    'warning',CASE WHEN wait_window=interval '15 minutes' THEN 'rows_15m' ELSE 'rows_24h' END,
    v_anchor,proofs,wait_window);
  END LOOP;
 END IF;

 IF v_kind NOT IN ('auth','permission_changed','export_page') THEN RETURN; END IF;
 FOR candidate IN SELECT a.* FROM security.events a
  WHERE (a.environment,a.organization,a.body->>'kind')=(e.environment,e.organization,'auth')
   AND (a.body->>'actor'=v_actor OR v_kind='export_page' AND EXISTS (
    SELECT FROM security.events g WHERE (g.environment,g.organization,g.body->>'actor',g.body->>'kind')
      =(a.environment,a.organization,a.body->>'actor','permission_changed')
     AND g.body->>'subject'=v_actor AND security.scope_contains(g.body,e.body)
     AND g.occurred_at BETWEEN a.occurred_at AND e.occurred_at))
   AND a.body#>'{context,privilege}'='true'::jsonb
   AND a.body#>>'{context,action}' IN ('login','password_verified','mfa_enrolled','mfa_removed')
   AND a.occurred_at BETWEEN e.occurred_at-interval '15 minutes' AND e.occurred_at+interval '15 minutes'
  ORDER BY a.occurred_at,a.id
 LOOP
  auth_reason:=NULL;
  auth_proofs:=jsonb_build_array(jsonb_build_object('source',candidate.source,'id',candidate.id));
  IF candidate.body#>>'{context,action}' IN ('mfa_enrolled','mfa_removed') THEN
   auth_reason:='privileged_mfa_change';
  ELSIF candidate.body#>'{context,contextChanged}'='true'::jsonb THEN
   auth_reason:='changed_privileged_auth_context';
  ELSE
   SELECT count(*), jsonb_agg(jsonb_build_object('source',f.source,'id',f.id)) INTO total,proofs
   FROM security.events f
   WHERE (f.environment,f.organization,f.body->>'actor',f.body->>'kind')=(candidate.environment,candidate.organization,candidate.body->>'actor','auth')
    AND f.body#>>'{context,action}'='failure'
    AND security.scope_contains(f.body,candidate.body)
    AND f.occurred_at BETWEEN candidate.occurred_at-interval '15 minutes' AND candidate.occurred_at;
   IF total>=3 THEN
    auth_reason:=CASE WHEN candidate.body#>>'{context,action}'='password_verified'
       THEN 'verified_password_after_failures' ELSE 'login_after_failures' END;
    auth_proofs:=auth_proofs||proofs;
   END IF;
  END IF;
  IF auth_reason IS NULL THEN CONTINUE; END IF;
  PERFORM security.open_incident(e.environment,e.organization,'admin_auth',candidate.source||'/'||candidate.id,
    'warning',auth_reason,candidate.occurred_at,auth_proofs);

  IF cfg.mode NOT IN ('record','alert') OR cfg.mode IS NULL
     OR candidate.body#>>'{context,action}' NOT IN ('login','password_verified') THEN CONTINUE; END IF;
  FOR grant_event IN SELECT g.* FROM security.events g
   WHERE (g.environment,g.organization,g.body->>'actor',g.body->>'kind')=(e.environment,e.organization,candidate.body->>'actor','permission_changed')
    AND g.occurred_at BETWEEN candidate.occurred_at AND candidate.occurred_at+interval '15 minutes'
    AND security.scope_contains(candidate.body,g.body)
    AND NOT ((g.body#>'{context,before}') @> (g.body#>'{context,after}'))
    AND NOT security.grant_approved(g)
   ORDER BY g.occurred_at,g.id
  LOOP
   -- Check each dataset independently. The grant's scope is the same scope
   -- or an ancestor of the export, including the unit-to-occasion relation.
   FOR final_page IN SELECT DISTINCT ON (p.body->>'occasion') p.* FROM security.events p
    WHERE (p.environment,p.organization,p.body->>'kind')=(e.environment,e.organization,'export_page')
     AND p.body->>'actor' IN (candidate.body->>'actor',grant_event.body->>'subject')
     AND security.scope_contains(grant_event.body,p.body)
     AND p.occurred_at BETWEEN grant_event.occurred_at AND candidate.occurred_at+interval '15 minutes'
     AND EXISTS (SELECT FROM security.events q
       WHERE (q.environment,q.organization,q.body->>'actor',q.body->>'kind')=(p.environment,p.organization,p.body->>'actor','export_page')
        AND q.body->>'occasion'=p.body->>'occasion' AND q.body#>>'{context,dataset}'=p.body#>>'{context,dataset}'
        AND q.occurred_at BETWEEN grant_event.occurred_at AND p.occurred_at
       HAVING sum((q.body#>>'{context,rows}')::int)>=cfg.short_rows)
    ORDER BY p.body->>'occasion',p.occurred_at,p.id
   LOOP
   v_export_actor:=final_page.body->>'actor';
   SELECT jsonb_agg(jsonb_build_object('source',q.source,'id',q.id)) INTO proofs
    FROM security.events q
    WHERE (q.environment,q.organization,q.body->>'actor',q.body->>'kind')=(e.environment,e.organization,v_export_actor,'export_page')
     AND q.body->>'occasion'=final_page.body->>'occasion' AND q.body#>>'{context,dataset}'=final_page.body#>>'{context,dataset}'
     AND q.occurred_at BETWEEN grant_event.occurred_at AND final_page.occurred_at;
   PERFORM security.open_incident(e.environment,e.organization,'privileged_data_release',
    concat_ws('/',candidate.source,candidate.id,final_page.body->>'unit',final_page.body->>'occasion'),
    'critical','suspicious_auth_then_grant_and_export',final_page.occurred_at,
    auth_proofs||jsonb_build_array(jsonb_build_object('source',grant_event.source,'id',grant_event.id))||proofs);
   END LOOP;
  END LOOP;
 END LOOP;
END $$;

CREATE FUNCTION security.evaluate(p_limit integer,p_env text DEFAULT NULL,p_org bigint DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql SET search_path=pg_catalog,security AS $$
DECLARE e security.events; v_env text; v_org bigint; completed integer:=0;
BEGIN
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE invalid_parameter_value; END IF;
 SELECT environment,organization INTO v_env,v_org FROM security.events WHERE evaluated_at IS NULL
 AND (p_env IS NULL OR environment=p_env AND organization=p_org)
 ORDER BY received_at LIMIT 1;
 IF NOT FOUND OR NOT pg_try_advisory_xact_lock(hashtextextended(concat_ws('/',v_env,v_org,'security-incident'),0)) THEN
  RETURN 0;
 END IF;
 FOR e IN SELECT * FROM security.events
  WHERE evaluated_at IS NULL AND (environment,organization)=(v_env,v_org)
  ORDER BY received_at,source,id LIMIT p_limit FOR UPDATE
 LOOP
  PERFORM security.evaluate_event(e);
  UPDATE security.events SET evaluated_at=clock_timestamp()
  WHERE (environment,source,id)=(e.environment,e.source,e.id);
  completed:=completed+1;
 END LOOP;
 RETURN completed;
END $$;

ALTER TABLE security.delivery ADD COLUMN event_id uuid NOT NULL DEFAULT gen_random_uuid() UNIQUE;
REVOKE ALL ON ALL TABLES IN SCHEMA security FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA security FROM PUBLIC;
COMMIT;
