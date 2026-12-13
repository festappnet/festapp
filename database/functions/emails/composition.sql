-- Authoring only. Already accepted messages render from their sealed snapshot.
CREATE OR REPLACE FUNCTION public.email_composition_enabled_internal(p_organization bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT FROM public.organizations org WHERE org.id=p_organization
   AND org.data->'EMAIL_COMPOSITION_ENABLED'='true'::jsonb);
$$;
REVOKE ALL ON FUNCTION public.email_composition_enabled_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Resolve the same event, Unit and organization timezone precedence as waitlist.
-- The local timestamp has no offset so clients never use the device timezone.
CREATE OR REPLACE FUNCTION public.email_composition_event_internal(o public.occasions)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH config AS (
  SELECT array_remove(ARRAY[nullif(o.data->>'timezone',''),nullif(u.data->>'timezone',''),
    nullif(org.data->>'timezone','')],NULL) zones
  FROM public.units u JOIN public.organizations org ON org.id=u.organization
  WHERE u.id=o.unit AND org.id=o.organization
 ), resolved AS MATERIALIZED (
  SELECT CASE WHEN cardinality(zones)=0 THEN 'Europe/Prague' ELSE coalesce((
    SELECT name FROM pg_timezone_names WHERE name=ANY(config.zones)
    ORDER BY array_position(config.zones,name) LIMIT 1
   ),'Europe/Prague') END AS zone FROM config
 )
 SELECT jsonb_build_object('occasionId',o.id,'occasionTitle',o.title,'startTime',o.start_time,
  'timezone',zone,'localStartTime',o.start_time AT TIME ZONE zone,
  'venue',nullif(btrim(o.data->>'place_name'),'')) FROM resolved;
$$;
REVOKE ALL ON FUNCTION public.email_composition_event_internal(public.occasions) FROM PUBLIC,anon,authenticated,service_role;

-- A campaign's opt-in sources can be older forms. They never authorize the
-- destination event. Only expose events independently readable by this actor.
CREATE OR REPLACE FUNCTION public.email_composition_targets_internal(
 p_actor uuid,p_unit bigint,p_organization bigint,p_occasion bigint
) RETURNS TABLE(kind text,occasion_id bigint,title text,url text)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH events AS MATERIALIZED (
  SELECT o.id,o.title,o.link,o.features,o.is_open,o.is_hidden,
    org.data->>'IS_APP_SUPPORTED'='true' AS app,
    CASE WHEN org.data->>'DEFAULT_URL' ~ '^https://[a-zA-Z0-9.-]+(/[a-zA-Z0-9/_-]*)?$'
      THEN rtrim(org.data->>'DEFAULT_URL','/') END AS site
  FROM public.occasions o JOIN public.organizations org ON org.id=o.organization
  WHERE o.unit=p_unit AND o.organization=p_organization AND (p_occasion IS NULL OR o.id=p_occasion)
    AND public.email_composition_enabled_internal(o.organization)
    AND public.newsletter_authority_internal(p_actor,o.id)
 )
 SELECT 'information',e.id,e.title,CASE WHEN e.app AND e.is_open AND NOT e.is_hidden
    AND e.link ~ '^[A-Za-z0-9_-]+$'
    AND e.features @> '[{"code":"timetable","is_enabled":true}]'::jsonb
    THEN e.site||'/'||e.link||'/timetable' END FROM events e
 UNION ALL
 SELECT 'invitation',e.id,f.title,e.site||'/form/'||f.link
 FROM events e JOIN public.forms f ON f.occasion=e.id
 WHERE e.site IS NOT NULL AND f.is_open AND f.link ~ '^[A-Za-z0-9_-]+$';
$$;
REVOKE ALL ON FUNCTION public.email_composition_targets_internal(uuid,bigint,bigint,bigint)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.check_newsletter_composition_internal(
 p_actor uuid,p_unit bigint,p_organization bigint,p_occasion bigint,p_target jsonb
) RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE target_id bigint:=(p_target->>'occasionId')::bigint;
BEGIN
 IF p_target IS NULL THEN RETURN; END IF;
 IF NOT public.email_composition_enabled_internal(p_organization) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_composition_unavailable';
 END IF;
 IF target_id IS NULL OR (p_occasion IS NOT NULL AND target_id<>p_occasion) OR NOT EXISTS(
  SELECT FROM public.email_composition_targets_internal(p_actor,p_unit,p_organization,target_id) t
  WHERE t.kind=p_target->>'kind' AND (t.url=p_target->>'url' OR
    (t.kind='information' AND p_target->>'url' IS NULL))
 ) THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_target';
 END IF;
END $$;
REVOKE ALL ON FUNCTION public.check_newsletter_composition_internal(uuid,bigint,bigint,bigint,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;
