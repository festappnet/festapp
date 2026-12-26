-- SOURCE: activities/canonical_activity_graph.sql
CREATE OR REPLACE FUNCTION public.activity_time_internal_v1(p_value text,p_occasion bigint,p_utc boolean)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE zone text; instant timestamptz;
BEGIN
 IF p_value IS NULL THEN RETURN NULL; END IF;
 -- Canonical and explicitly offset times need no occasion timezone lookup.
 IF p_value ~ '(Z|[+-][0-9]{2}:[0-9]{2})$' THEN
  instant:=p_value::timestamptz;
 ELSIF p_utc THEN
  instant:=p_value::timestamp AT TIME ZONE 'UTC';
 ELSE
  SELECT COALESCE(data->>'timezone','Europe/Prague') INTO zone FROM public.occasions WHERE id=p_occasion;
  IF NOT EXISTS(SELECT 1 FROM pg_timezone_names WHERE name=zone) THEN zone:='Europe/Prague'; END IF;
  instant:=p_value::timestamp AT TIME ZONE zone;
 END IF;
 RETURN to_char(instant AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"');
END $$;
