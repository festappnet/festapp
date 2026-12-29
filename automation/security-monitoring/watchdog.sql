BEGIN;
CREATE TABLE security.watch_state (
 environment text NOT NULL,
 organization bigint NOT NULL,
 target text NOT NULL,
 failed_since timestamptz,
 episode uuid,
 incident uuid REFERENCES security.incidents,
 last_lost bigint,
 PRIMARY KEY (environment,organization,target)
);

CREATE FUNCTION security.watch(
 p_env text,p_org bigint,p_target text,p_reason text,p_grace integer,p_lost bigint
) RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,security AS $$
DECLARE v security.watch_state; reason text:=p_reason;
BEGIN
 INSERT INTO security.watch_state(environment,organization,target)
 VALUES(p_env,p_org,p_target) ON CONFLICT DO NOTHING;
 SELECT * INTO STRICT v FROM security.watch_state
 WHERE (environment,organization,target)=(p_env,p_org,p_target) FOR UPDATE;
 IF p_lost>coalesce(v.last_lost,0) THEN
  reason:='source_records_lost';
  p_grace:=0;
 END IF;
 IF reason IS NULL THEN
  UPDATE security.incidents SET resolved_at=clock_timestamp()
  WHERE id=v.incident AND resolved_at IS NULL;
  v.failed_since:=NULL;
  v.episode:=NULL;
  v.incident:=NULL;
 ELSE
  v.failed_since:=coalesce(v.failed_since,clock_timestamp());
  v.episode:=coalesce(v.episode,gen_random_uuid());
  IF clock_timestamp()>=v.failed_since+make_interval(secs=>p_grace) THEN
   v.incident:=coalesce(security.open_incident(p_env,p_org,'collection_gap',p_target||'/'||v.episode,
      'critical',reason,v.failed_since),v.incident);
  END IF;
 END IF;
 UPDATE security.watch_state SET failed_since=v.failed_since,episode=v.episode,incident=v.incident,
   last_lost=greatest(v.last_lost,p_lost)
 WHERE (environment,organization,target)=(p_env,p_org,p_target);
 RETURN v.incident;
END $$;
REVOKE ALL ON ALL TABLES IN SCHEMA security FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA security FROM PUBLIC;
COMMIT;
