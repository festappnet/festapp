-- Allow a form to adopt the organizer's cancellation policy directly.

-- SOURCE: cancellation_settlement/policy.sql
CREATE OR REPLACE FUNCTION public.validate_cancellation_rules_internal(p_rules jsonb)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE band jsonb; reason record;
BEGIN
 IF jsonb_typeof(p_rules) IS DISTINCT FROM 'object'
   OR length(btrim(coalesce(p_rules->>'name',''))) NOT BETWEEN 1 AND 120
   OR NOT EXISTS(SELECT 1 FROM pg_timezone_names WHERE name=p_rules->>'timezone')
   OR coalesce(p_rules->>'basis','') NOT IN ('gross','net')
   OR coalesce(p_rules->>'currency','') NOT IN ('CZK','EUR')
   OR coalesce(p_rules->>'collectionCurrency',p_rules->>'currency','') NOT IN ('CZK','EUR')
   OR coalesce(p_rules->>'startSource','') NOT IN ('occasion','first_service')
   OR jsonb_typeof(p_rules->'bands') IS DISTINCT FROM 'array'
   OR jsonb_array_length(p_rules->'bands')>50
   OR jsonb_typeof(p_rules->'reasons') IS DISTINCT FROM 'object'
   OR jsonb_typeof(p_rules->'formIds') IS DISTINCT FROM 'array'
   OR coalesce(p_rules->>'fallbackDays','0') !~ '^[0-9]{1,2}$'
   OR coalesce(p_rules->>'dueDays','') !~ '^[0-9]{1,3}$'
   OR coalesce(p_rules->>'refundDueDays',p_rules->>'dueDays','') !~ '^[0-9]{1,3}$'
   OR coalesce(p_rules->>'fxMode','cnb') NOT IN ('cnb','contract','historical')
   OR (p_rules->>'fxMode' IN ('contract','historical') AND
       coalesce(p_rules->>'fixingDate','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$')
   OR (p_rules->>'fxMode'='contract' AND
       (coalesce(p_rules->>'fixedRate','') !~ '^[0-9]{1,7}(\.[0-9]{1,6})?$'
        OR (p_rules->>'fixedRate')::numeric<=0
        OR length(btrim(coalesce(p_rules->>'fixingEvidence',''))) NOT BETWEEN 1 AND 1000))
   OR coalesce(p_rules->>'scope','') NOT IN ('disabled','unit','forms','occasion','inherit')
   OR (p_rules->>'scope' IN ('occasion','inherit') AND NOT p_rules ? 'occasionId')
   OR (p_rules ? 'occasionId' AND (
     coalesce((p_rules->'occasionId')::text,'') !~ '^[1-9][0-9]{0,17}$'
     OR p_rules->>'scope'='unit' OR jsonb_array_length(p_rules->'formIds')>1
     OR (p_rules->>'scope'='occasion' AND jsonb_array_length(p_rules->'formIds')<>0)))
   OR (p_rules->>'scope'='forms' AND jsonb_array_length(p_rules->'formIds')=0)
   OR (p_rules ? 'inheritFrom' AND (
     p_rules->>'inheritFrom' IS DISTINCT FROM 'unit'
     OR p_rules->>'scope' IS DISTINCT FROM 'inherit'
     OR NOT p_rules ? 'occasionId' OR jsonb_array_length(p_rules->'formIds')<>1))
   OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_rules->'formIds') f WHERE f::text !~ '^[1-9][0-9]{0,17}$')
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_RULES_INVALID'; END IF;

 IF p_rules->>'fxMode' IN ('contract','historical') AND NOT isfinite((p_rules->>'fixingDate')::date) THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_FIXING_INVALID'; END IF;

 FOR band IN SELECT value FROM jsonb_array_elements(p_rules->'bands') LOOP
  IF coalesce(band->>'from','') !~ '^[0-9]{1,5}$'
     OR NOT (band ? 'to') OR (band->>'to') !~ '^[0-9]{1,5}$'
     OR coalesce(band->>'method','') NOT IN ('percent','fixed','zero','review')
     OR (band->>'from')::int > (band->>'to')::int
     OR (band->>'method' IN ('percent','fixed') AND
        coalesce(band->>'value','') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$')
     OR (band->>'method'='percent' AND (band->>'value')::numeric>100)
     OR (band->>'method'='fixed' AND
         (coalesce(band->>'currency','') NOT IN ('CZK','EUR')
          OR coalesce(band->>'per','') NOT IN ('ticket','order')))
  THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_BAND_INVALID'; END IF;
 END LOOP;

 IF EXISTS (
  SELECT 1 FROM jsonb_array_elements(p_rules->'bands') WITH ORDINALITY a(band,n)
  JOIN jsonb_array_elements(p_rules->'bands') WITH ORDINALITY b(band,n) ON a.n<b.n
  WHERE int4range((a.band->>'from')::int,(a.band->>'to')::int,'[]')
     && int4range((b.band->>'from')::int,(b.band->>'to')::int,'[]')
 ) THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_BANDS_OVERLAP'; END IF;

 IF p_rules ? 'reasonLabels' AND (jsonb_typeof(p_rules->'reasonLabels')<>'object' OR EXISTS(
   SELECT 1 FROM jsonb_each(p_rules->'reasonLabels') l
   WHERE NOT ((p_rules->'reasons') ? l.key) OR jsonb_typeof(l.value)<>'string'
    OR length(btrim(l.value#>>'{}')) NOT BETWEEN 1 AND 120
 )) THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_REASON_INVALID'; END IF;
 FOR reason IN SELECT key,value FROM jsonb_each_text(p_rules->'reasons') LOOP
  IF length(btrim(reason.key)) NOT BETWEEN 1 AND 100
     OR reason.value IS NULL OR reason.value NOT IN ('bands','zero','review')
  THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_REASON_INVALID'; END IF;
 END LOOP;
END $$;
CREATE OR REPLACE FUNCTION public.cancellation_assignment_at_internal(
 p_unit bigint,p_occasion bigint,p_form bigint,p_at timestamptz,p_candidate eshop.cancellation_policies
) RETURNS eshop.cancellation_policies LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH revisions AS (
  SELECT * FROM eshop.cancellation_policies WHERE unit_id=p_unit AND effective_at<=p_at
  UNION ALL
  SELECT (p_candidate).* WHERE p_candidate.unit_id=p_unit AND p_candidate.effective_at<=p_at
 ), current_profiles AS (
  SELECT DISTINCT ON (profile_id) * FROM revisions ORDER BY profile_id,version DESC
 ), levels AS (
  SELECT p AS policy,CASE public.cancellation_source_internal(p.rules)
                     WHEN 'form' THEN 3 WHEN 'occasion' THEN 2 ELSE 1 END AS priority
  FROM current_profiles p
  WHERE (NOT p.rules ? 'occasionId' OR p.rules->'occasionId'=to_jsonb(p_occasion))
    AND (public.cancellation_source_internal(p.rules)<>'form'
      OR (p_form IS NOT NULL AND p.rules->'formIds' @> jsonb_build_array(p_form)))
 ), winners AS (
  SELECT DISTINCT ON (priority) * FROM levels ORDER BY priority,(policy).version DESC
 )
 SELECT (policy).* FROM winners
 WHERE (policy).rules->>'scope'<>'inherit'
 AND (priority<>2 OR NOT EXISTS (
   SELECT 1 FROM winners form_policy WHERE form_policy.priority=3
   AND (form_policy.policy).rules @> '{"scope":"inherit","inheritFrom":"unit"}'
 ))
 ORDER BY priority DESC LIMIT 1;
$$;
CREATE OR REPLACE FUNCTION public.get_cancellation_policy_context(
 p_unit bigint,p_occasion bigint,p_form bigint DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE owner_unit bigint; profile uuid; editor jsonb; transitions jsonb; organizer eshop.cancellation_policies;
BEGIN
 SELECT oc.unit INTO owner_unit FROM public.occasions oc WHERE oc.id=p_occasion;
 IF auth.uid() IS NULL OR owner_unit IS NULL OR (p_unit IS NOT NULL AND owner_unit<>p_unit)
  OR public.can_manage_unit_configuration(owner_unit) IS NOT TRUE
  OR (p_form IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.forms WHERE id=p_form AND occasion=p_occasion))
 THEN RAISE insufficient_privilege; END IF;
 profile:=public.cancellation_context_profile_internal(owner_unit,p_occasion,p_form);
 editor:=public.cancellation_editor_internal(owner_unit,profile,p_occasion,p_form);
 WITH instants AS (
  SELECT now() AS instant UNION SELECT effective_at FROM eshop.cancellation_policies
   WHERE unit_id=owner_unit AND effective_at>now()
 ), states AS (
  SELECT instant,public.cancellation_context_at_internal(owner_unit,p_occasion,p_form,instant)
    - ARRAY['currentRules','inheritedRules'] AS state FROM instants
 ), changes AS (
  SELECT *,lag(state) OVER (ORDER BY instant) AS prior FROM states
 )
 SELECT jsonb_agg(state||jsonb_build_object('effectiveAt',instant) ORDER BY instant)
 INTO transitions FROM changes WHERE instant>now() AND state IS DISTINCT FROM prior;
 IF p_form IS NOT NULL THEN
  organizer:=public.cancellation_assignment_at_internal(owner_unit,NULL,NULL,now(),NULL);
  editor:=editor||jsonb_build_object('organizer',public.cancellation_assignment_summary_internal(organizer),
    'organizerRules',organizer.rules-'formIds');
 END IF;
 RETURN editor||public.cancellation_context_at_internal(owner_unit,p_occasion,p_form,now())
  ||jsonb_build_object('unit',owner_unit,'transitions',coalesce(transitions,'[]'));
END $$;
