BEGIN;
CREATE FUNCTION security.expire_events() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,security AS $$
DECLARE deleted integer;
BEGIN
 DELETE FROM security.events e USING (
  SELECT x.environment,x.source,x.id FROM security.events x
  WHERE x.received_at<clock_timestamp()-interval '30 days' AND x.evaluated_at IS NOT NULL
    AND NOT EXISTS (SELECT FROM security.evidence l WHERE (l.environment,l.source,l.event)=(x.environment,x.source,x.id))
  ORDER BY x.received_at LIMIT 1000 FOR UPDATE OF x SKIP LOCKED
 ) due WHERE (e.environment,e.source,e.id)=(due.environment,due.source,due.id);
 GET DIAGNOSTICS deleted=ROW_COUNT;
 RETURN deleted;
END $$;
REVOKE ALL ON FUNCTION security.expire_events() FROM PUBLIC;
COMMIT;
