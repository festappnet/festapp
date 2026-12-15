-- Show current Unit policies, preview competing assignments and support open day ranges.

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
   OR coalesce(p_rules->>'scope','') NOT IN ('disabled','unit','forms')
   OR (p_rules->>'scope'='forms' AND jsonb_array_length(p_rules->'formIds')=0)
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

-- One precedence rule for checkout, effective assignments and proposed publication.
-- Retain explicit opt-outs here so a preview can distinguish them from an empty slot.
CREATE OR REPLACE FUNCTION public.resolve_cancellation_assignment_internal(
 p_unit bigint,p_form bigint,p_at timestamptz,p_candidate eshop.cancellation_policies
) RETURNS eshop.cancellation_policies LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH revisions AS (
  SELECT * FROM eshop.cancellation_policies WHERE unit_id=p_unit AND effective_at<=p_at
  UNION ALL
  SELECT (p_candidate).* WHERE p_candidate.unit_id=p_unit AND p_candidate.effective_at<=p_at
 ), current_profiles AS (
  SELECT DISTINCT ON (profile_id) * FROM revisions ORDER BY profile_id,version DESC
 )
 SELECT p.* FROM current_profiles p
 WHERE p.rules->>'scope'='unit'
  OR (p.rules->>'scope'='forms' AND p.rules->'formIds' @> jsonb_build_array(p_form))
  OR (p.rules->>'scope'='disabled' AND (p.rules->'formIds' @> jsonb_build_array(p_form)
                                      OR jsonb_array_length(p.rules->'formIds')=0))
 ORDER BY (p.rules->>'scope'<>'unit' AND p.rules->'formIds' @> jsonb_build_array(p_form)) DESC,
  p.version DESC LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.resolve_cancellation_policy_internal(p_unit bigint,p_form bigint,p_at timestamptz)
RETURNS eshop.cancellation_policies LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT p.* FROM public.resolve_cancellation_assignment_internal(p_unit,p_form,p_at,NULL) p
 WHERE p.rules->>'scope'<>'disabled';
$$;

CREATE OR REPLACE FUNCTION public.cancellation_assignment_summary_internal(p eshop.cancellation_policies)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN p.version IS NOT NULL THEN jsonb_build_object('profile',p.profile_id,
  'version',p.version,'name',p.rules->>'name','scope',p.rules->>'scope','effectiveAt',p.effective_at) END;
$$;

CREATE OR REPLACE FUNCTION public.get_cancellation_policy(p_unit bigint,p_profile uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_profile uuid; latest eshop.cancellation_policies; current_policy eshop.cancellation_policies; draft eshop.cancellation_policy_drafts; v_version integer;
BEGIN
 IF auth.uid() IS NULL OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
  RAISE insufficient_privilege;
 END IF;
 SELECT coalesce(max(version),0) INTO v_version FROM eshop.cancellation_policies
 WHERE unit_id=p_unit;
 SELECT * INTO latest FROM eshop.cancellation_policies
 WHERE unit_id=p_unit AND (p_profile IS NULL OR profile_id=p_profile) ORDER BY version DESC LIMIT 1;
 v_profile:=coalesce(p_profile,latest.profile_id,'00000000-0000-0000-0000-000000000000');
 SELECT * INTO current_policy FROM eshop.cancellation_policies
 WHERE unit_id=p_unit AND profile_id=v_profile AND effective_at<=now() ORDER BY version DESC LIMIT 1;
 SELECT * INTO draft FROM eshop.cancellation_policy_drafts WHERE unit_id=p_unit AND profile_id=v_profile;
 RETURN jsonb_build_object(
  'version',v_version,'profileVersion',latest.version,'profile',v_profile,'effectiveAt',latest.effective_at,
  'rules',latest.rules,'draftRules',draft.rules,'draftEffectiveAt',draft.effective_at,'draftVersion',coalesce(draft.revision,0),
  'effectiveRules',current_policy.rules,'effectiveVersion',current_policy.version,'effectiveSince',current_policy.effective_at,
  'scheduled',coalesce((
   SELECT jsonb_agg(jsonb_build_object('version',p.version,'rules',p.rules,'effectiveAt',p.effective_at)
                    ORDER BY p.effective_at)
   FROM eshop.cancellation_policies p
   WHERE p.unit_id=p_unit AND p.profile_id=v_profile AND p.effective_at>now()
    AND NOT EXISTS (SELECT 1 FROM eshop.cancellation_policies newer
     WHERE newer.unit_id=p_unit AND newer.profile_id=v_profile
       AND newer.version>p.version AND newer.effective_at<=p.effective_at)
  ),'[]'),
  'profiles',coalesce((
   SELECT jsonb_agg(jsonb_build_object('id',coalesce(p.profile_id,d.profile_id),
    'name',coalesce(p.rules->>'name',d.rules->>'name'),'draftVersion',coalesce(d.revision,0))
    ORDER BY p.version DESC NULLS LAST)
   FROM (SELECT DISTINCT ON (profile_id) profile_id,rules,version FROM eshop.cancellation_policies
    WHERE unit_id=p_unit ORDER BY profile_id,version DESC) p
   FULL JOIN (SELECT * FROM eshop.cancellation_policy_drafts WHERE unit_id=p_unit) d USING(profile_id)
  ),'[]'),
  'currentByForm',coalesce((
   SELECT jsonb_object_agg(f.id,public.cancellation_assignment_summary_internal(
     public.resolve_cancellation_policy_internal(p_unit,f.id,now())))
   FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion WHERE oc.unit=p_unit
  ),'{}'),
  'forms',coalesce((
   SELECT jsonb_agg(jsonb_build_object('id',f.id,'label',oc.title||' / '||coalesce(nullif(f.title,''),f.link),
     'formLabel',coalesce(nullif(f.title,''),f.link),'formLink',f.link,'occasionId',oc.id,
     'occasionLink',oc.link,'occasionTitle',oc.title,'startsAt',oc.start_time,
     'canOpenEditor',public.can_author_forms(oc.id) IS TRUE) ORDER BY oc.start_time DESC,f.id)
   FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion WHERE oc.unit=p_unit
  ),'[]'));
END $$;

CREATE OR REPLACE FUNCTION public.cancellation_candidate_profile_internal(
 p_unit bigint,p_effective_at timestamptz,p_rules jsonb
) RETURNS uuid LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE v_profile uuid;
BEGIN
 PERFORM public.validate_cancellation_rules_internal(p_rules);
 v_profile:=coalesce((p_rules->>'profileId')::uuid,
  (SELECT profile_id FROM eshop.cancellation_policies WHERE unit_id=p_unit
   ORDER BY version DESC LIMIT 1),
  '00000000-0000-0000-0000-000000000000');
 IF (v_profile<>'00000000-0000-0000-0000-000000000000'
     AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_policies WHERE unit_id=p_unit AND profile_id=v_profile))
  OR p_effective_at IS NULL OR NOT isfinite(p_effective_at)
  OR EXISTS(SELECT 1 FROM jsonb_array_elements_text(p_rules->'formIds') f(id)
            WHERE NOT EXISTS(SELECT 1 FROM public.forms form JOIN public.occasions oc ON oc.id=form.occasion
                             WHERE form.id=f.id::bigint AND oc.unit=p_unit))
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_SCOPE_INVALID'; END IF;
 RETURN v_profile;
END $$;

CREATE OR REPLACE FUNCTION public.cancellation_publication_impact_internal(
 p_unit bigint,p_profile uuid,p_version int,p_effective_at timestamptz,p_rules jsonb
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE candidate eshop.cancellation_policies; assignments jsonb; conflicts boolean;
 -- A backdated publication affects only purchases made from this point forward.
 at_time timestamptz:=greatest(now(),p_effective_at);
BEGIN
 candidate.unit_id:=p_unit;
 candidate.profile_id:=p_profile;
 candidate.version:=p_version+1;
 candidate.effective_at:=p_effective_at;
 candidate.rules:=p_rules-ARRAY['profileId','assignmentConfirmation'];
 -- A later publication outranks every older revision of the same profile, even a
 -- scheduled one. Inspect all remaining transition dates, including other profiles.
 WITH transitions AS (
  SELECT at_time AS instant
  UNION SELECT effective_at FROM eshop.cancellation_policies
   WHERE unit_id=p_unit AND effective_at>at_time
 ), impacts AS (
  SELECT f.id,t.instant,prior.version AS old_version,proposed.version AS new_version,
   public.cancellation_assignment_summary_internal(prior) AS before_policy,
   public.cancellation_assignment_summary_internal(proposed) AS after_policy,
   (prior.profile_id<>p_profile AND prior.rules->>'scope'<>'unit'
    AND prior.rules->'formIds' @> jsonb_build_array(f.id)
    AND proposed.profile_id=p_profile AND proposed.rules->>'scope'<>'unit') IS TRUE AS conflict
  FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion
  CROSS JOIN transitions t
  CROSS JOIN LATERAL public.resolve_cancellation_assignment_internal(p_unit,f.id,t.instant,NULL) prior
  CROSS JOIN LATERAL public.resolve_cancellation_assignment_internal(p_unit,f.id,t.instant,candidate) proposed
  WHERE oc.unit=p_unit AND (p_rules->>'scope'='unit' OR jsonb_array_length(p_rules->'formIds')=0
   OR p_rules->'formIds' @> jsonb_build_array(f.id) OR prior.profile_id=p_profile)
 ), changes AS (
  SELECT *,old_version IS DISTINCT FROM lag(old_version) OVER by_form
        OR new_version IS DISTINCT FROM lag(new_version) OVER by_form AS changed
  FROM impacts WINDOW by_form AS (PARTITION BY id ORDER BY instant)
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('formId',id,'before',before_policy,'after',after_policy,
   'transitionAt',nullif(instant,at_time),'conflict',conflict) ORDER BY instant,id),'[]'),bool_or(conflict)
 INTO assignments,conflicts FROM changes WHERE instant=at_time OR changed;
 RETURN jsonb_build_object('assignments',assignments,'confirmation',CASE WHEN conflicts THEN
  encode(extensions.digest(jsonb_build_array(p_unit,candidate.rules,assignments)::text,'sha256'),'hex') END);
END $$;

CREATE OR REPLACE FUNCTION public.preview_cancellation_policy_publication(
 p_unit bigint,p_effective_at timestamptz,p_rules jsonb
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_profile uuid; v_version integer;
BEGIN
 IF auth.uid() IS NULL OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
  RAISE insufficient_privilege;
 END IF;
 v_profile:=public.cancellation_candidate_profile_internal(p_unit,p_effective_at,p_rules);
 SELECT coalesce(max(version),0) INTO v_version FROM eshop.cancellation_policies WHERE unit_id=p_unit;
 RETURN public.cancellation_publication_impact_internal(p_unit,v_profile,v_version,p_effective_at,p_rules);
END $$;

CREATE OR REPLACE FUNCTION public.check_cancellation_publication_internal(
 p_unit bigint,p_expected_version int,p_effective_at timestamptz,p_rules jsonb,p_expected_draft int
) RETURNS uuid LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE v_profile uuid; v_version int; v_draft int;
BEGIN
 IF auth.uid() IS NULL OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
  RAISE insufficient_privilege;
 END IF;
 PERFORM 1 FROM public.units WHERE id=p_unit FOR UPDATE;
 IF NOT FOUND OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
  RAISE insufficient_privilege;
 END IF;
 v_profile:=public.cancellation_candidate_profile_internal(p_unit,p_effective_at,p_rules);
 SELECT coalesce(max(version),0) INTO v_version FROM eshop.cancellation_policies WHERE unit_id=p_unit;
 SELECT coalesce(max(revision),0) INTO v_draft FROM eshop.cancellation_policy_drafts WHERE unit_id=p_unit AND profile_id=v_profile;
 IF v_version IS DISTINCT FROM p_expected_version OR v_draft IS DISTINCT FROM p_expected_draft THEN
  RAISE serialization_failure USING MESSAGE='CANCELLATION_POLICY_CHANGED'; END IF;
 RETURN v_profile;
END $$;

CREATE OR REPLACE FUNCTION public.publish_cancellation_policy(
 p_unit bigint,p_expected_version int,p_effective_at timestamptz,p_rules jsonb,p_expected_draft int DEFAULT 0
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_profile uuid; v_target uuid; confirmation text;
BEGIN
 v_profile:=public.check_cancellation_publication_internal(p_unit,p_expected_version,p_effective_at,p_rules,p_expected_draft);
 confirmation:=public.cancellation_publication_impact_internal(
  p_unit,v_profile,p_expected_version,p_effective_at,p_rules)->>'confirmation';
 IF confirmation IS NOT NULL AND p_rules->>'assignmentConfirmation' IS DISTINCT FROM confirmation THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_ASSIGNMENT_CONFLICT';
 END IF;
 v_target:=CASE WHEN v_profile='00000000-0000-0000-0000-000000000000' THEN gen_random_uuid() ELSE v_profile END;
 INSERT INTO eshop.cancellation_policies(unit_id,profile_id,version,effective_at,published_by,rules)
 VALUES(p_unit,v_target,p_expected_version+1,p_effective_at,auth.uid(),p_rules-ARRAY['profileId','assignmentConfirmation']);
 DELETE FROM eshop.cancellation_policy_drafts WHERE unit_id=p_unit AND profile_id=v_profile;
 RETURN public.get_cancellation_policy(p_unit,v_target);
END $$;

CREATE OR REPLACE FUNCTION public.save_cancellation_policy_draft(
 p_unit bigint,p_expected_version int,p_effective_at timestamptz,p_rules jsonb,p_expected_draft int
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_profile uuid;
BEGIN
 v_profile:=public.check_cancellation_publication_internal(p_unit,p_expected_version,p_effective_at,p_rules,p_expected_draft);
 INSERT INTO eshop.cancellation_policy_drafts(unit_id,profile_id,revision,base_version,rules,effective_at,author)
 VALUES(p_unit,v_profile,p_expected_draft+1,p_expected_version,p_rules-ARRAY['profileId','assignmentConfirmation'],p_effective_at,auth.uid())
 ON CONFLICT(unit_id,profile_id) DO UPDATE SET revision=excluded.revision,base_version=excluded.base_version,
  rules=excluded.rules,effective_at=excluded.effective_at,author=excluded.author,updated_at=clock_timestamp();
 RETURN public.get_cancellation_policy(p_unit,v_profile);
END $$;

CREATE OR REPLACE FUNCTION public.capture_cancellation_contract_internal(p_order bigint,p_at timestamptz)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; policy eshop.cancellation_policies; lines jsonb; incomplete boolean;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 policy:=public.resolve_cancellation_policy_internal(oc.unit,o.form,p_at);
 IF policy.id IS NULL THEN RETURN; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('ticket',x.ticket,'line',x.id,'currency',o.currency_code,
   'gross',coalesce(x.base_price,x.net_price),'net',x.net_price,
   'discounts',CASE WHEN x.discount_amount>0 THEN jsonb_build_array(jsonb_build_object(
      'type','code','source',d.code_id,'amount',x.discount_amount)) ELSE '[]'::jsonb END)
   ORDER BY x.id),'[]'::jsonb),
   coalesce(bool_or(x.base_price IS NULL OR x.net_price IS NULL OR x.base_price<0 OR x.net_price<0),false)
 INTO lines,incomplete
 FROM eshop.order_product_ticket x LEFT JOIN eshop.order_discounts d ON d.order_id=x."order"
 WHERE x."order"=p_order AND x.product IS NOT NULL;
 INSERT INTO eshop.cancellation_contracts(order_id,policy_id,starts_at,lines,evidence,incomplete)
 VALUES (p_order,policy.id,oc.start_time,lines,'checkout',
  incomplete OR policy.rules->>'startSource'='first_service' OR o.currency_code NOT IN ('CZK','EUR'))
 ON CONFLICT(order_id) DO NOTHING;
END $$;

REVOKE ALL ON FUNCTION public.resolve_cancellation_assignment_internal(bigint,bigint,timestamptz,eshop.cancellation_policies),
 public.cancellation_assignment_summary_internal(eshop.cancellation_policies),
 public.cancellation_candidate_profile_internal(bigint,timestamptz,jsonb),
 public.cancellation_publication_impact_internal(bigint,uuid,int,timestamptz,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.preview_cancellation_policy_publication(bigint,timestamptz,jsonb) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.preview_cancellation_policy_publication(bigint,timestamptz,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.validate_cancellation_rules_internal(jsonb),
 public.resolve_cancellation_policy_internal(bigint,bigint,timestamptz),
 public.capture_cancellation_contract_internal(bigint,timestamptz)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.check_cancellation_publication_internal(bigint,int,timestamptz,jsonb,int)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.get_cancellation_policy(bigint,uuid),
 public.publish_cancellation_policy(bigint,int,timestamptz,jsonb,int),
 public.save_cancellation_policy_draft(bigint,int,timestamptz,jsonb,int) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_cancellation_policy(bigint,uuid),
 public.publish_cancellation_policy(bigint,int,timestamptz,jsonb,int),
 public.save_cancellation_policy_draft(bigint,int,timestamptz,jsonb,int) TO authenticated;

-- SOURCE: cancellation_settlement/calculation.sql
CREATE OR REPLACE FUNCTION public.calculate_cancellation_internal(
 p_rules jsonb,p_starts_at timestamptz,p_effective_at timestamptz,p_reason text,
 p_tickets bigint[],p_lines jsonb,p_movements jsonb,p_surcharges jsonb,p_now timestamptz,p_frozen_fx jsonb DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 v_zone text:=p_rules->>'timezone'; v_currency text:=p_rules->>'currency';
 v_day date:=(p_effective_at AT TIME ZONE v_zone)::date;
 v_days int:=(p_starts_at AT TIME ZONE v_zone)::date-v_day;
 v_branch text:=p_rules#>>ARRAY['reasons',p_reason]; v_band jsonb;
 v_fx jsonb; v_rate numeric:=1; v_status text:='calculated'; v_fixed numeric; v_fixing_on date;
 v_gross numeric; v_net numeric; v_paid numeric; v_returned numeric; v_pending numeric;
 v_fee numeric; v_balance numeric; v_surcharge numeric; v_breakdown jsonb;
BEGIN
 IF v_branch='zero' THEN v_band:='{"method":"zero"}';
 ELSIF v_branch='bands' AND p_effective_at<p_starts_at THEN
  SELECT value INTO v_band FROM jsonb_array_elements(p_rules->'bands')
   WHERE v_days <@ int4range((value->>'from')::int,(value->>'to')::int,'[]');
 END IF;
 IF v_band IS NULL OR v_band->>'method'='review' THEN v_status:='review'; END IF;

 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_lines||p_movements||p_surcharges) j
  WHERE j->>'currency' IS DISTINCT FROM v_currency)
  OR coalesce(p_rules->>'collectionCurrency',v_currency)<>v_currency
  OR (v_band->>'method'='fixed' AND v_band->>'currency'<>v_currency) THEN
  IF nullif(p_frozen_fx,'null'::jsonb) IS NOT NULL THEN
   v_fx:=p_frozen_fx;
  ELSIF p_rules->>'fxMode' IN ('historical','contract') THEN
   v_fixing_on:=(p_rules->>'fixingDate')::date;
   IF v_fixing_on>v_day THEN
    v_fx:=jsonb_build_object('mode','missing','requestedOn',v_fixing_on);
   ELSIF p_rules->>'fxMode'='contract' THEN
    v_fx:=jsonb_build_object('mode','contract','requestedOn',v_day,'fixingOn',v_fixing_on,
     'ageDays',v_day-v_fixing_on,'source',p_rules->>'fixingEvidence','units',1,'rate',(p_rules->>'fixedRate')::numeric,
     'pair','EUR/CZK','rounding','half_away_from_zero_2');
   ELSE
    v_fx:=public.resolve_cancellation_fx_internal(v_fixing_on,0,p_now);
    IF v_fx->>'mode'='exact' THEN v_fx:=v_fx||'{"mode":"historical"}'::jsonb; END IF;
   END IF;
  ELSE
   v_fx:=public.resolve_cancellation_fx_internal(v_day,coalesce((p_rules->>'fallbackDays')::int,0),p_now);
  END IF;
  v_rate:=(v_fx->>'rate')::numeric/(v_fx->>'units')::numeric;
  IF v_fx->>'mode' IN ('unpublished','missing') THEN v_status:='waiting_rate'; END IF;
 END IF;

 WITH sums AS (
  SELECT j->>'currency' currency, sum((j->>'gross')::numeric) gross,sum((j->>'net')::numeric) net
  FROM jsonb_array_elements(p_lines) j GROUP BY 1
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('currency',currency,'gross',gross,'net',net,'discount',gross-net)
  ORDER BY currency),'[]'::jsonb) INTO v_breakdown FROM sums;
 IF v_fx IS NULL OR v_fx->>'mode' IN ('exact','fallback','contract','historical') THEN
  SELECT coalesce(sum(public.cancellation_fx_internal((j->>'gross')::numeric,j->>'currency',v_currency,v_rate)),0),
   coalesce(sum(public.cancellation_fx_internal((j->>'net')::numeric,j->>'currency',v_currency,v_rate)),0)
   INTO v_gross,v_net FROM jsonb_array_elements(p_lines) j;
  SELECT round(coalesce(sum(amount) FILTER(WHERE kind='income'),0),2),
   round(coalesce(sum(amount) FILTER(WHERE kind='refund'),0),2),
   round(coalesce(sum(amount) FILTER(WHERE kind='pending'),0),2)
   INTO v_paid,v_returned,v_pending FROM (
    SELECT coalesce((j->>'valuation')::numeric,public.cancellation_fx_internal((j->>'amount')::numeric,j->>'currency',v_currency,v_rate)) amount,j->>'kind' kind
    FROM jsonb_array_elements(p_movements) j
   ) values_in_currency;
  SELECT coalesce(sum(public.cancellation_fx_internal((j->>'amount')::numeric,j->>'currency',v_currency,v_rate)),0)
   INTO v_surcharge FROM jsonb_array_elements(p_surcharges) j;
  CASE v_band->>'method'
   WHEN 'zero' THEN v_fee:=0;
   WHEN 'percent' THEN v_fee:=(CASE WHEN p_rules->>'basis'='gross' THEN v_gross ELSE v_net END)*(v_band->>'value')::numeric/100;
   WHEN 'fixed' THEN
    v_fixed:=public.cancellation_fx_internal((v_band->>'value')::numeric,v_band->>'currency',v_currency,v_rate);
    v_fee:=v_fixed*CASE WHEN v_band->>'per'='ticket' THEN cardinality(p_tickets) ELSE 1 END;
   ELSE NULL;
  END CASE;
  v_fee:=round(v_fee+v_surcharge,2);
  v_balance:=v_fee-v_paid+v_returned;
 END IF;
 RETURN jsonb_build_object('status',v_status,'days',v_days,'basis',p_rules->>'basis',
  'currency',v_currency,'band',v_band,'fx',v_fx,'prices',v_breakdown,'fee',v_fee,
  'paid',v_paid,'returned',v_returned,'pending',v_pending,'balance',v_balance,
  'availableRefund',greatest(0,-v_balance-v_pending),
  'directionBlocked',coalesce(v_balance>0 AND v_pending>0,false),
  'dueOn',v_day+coalesce((CASE WHEN v_balance<0 THEN p_rules->>'refundDueDays' END)::int,
   (p_rules->>'dueDays')::int,14));
END $$;

-- SOURCE: cancellation_settlement/preview.sql
CREATE OR REPLACE FUNCTION public.get_cancellation_context(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; result jsonb;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF auth.uid() IS NULL OR o.id IS NULL OR public.can_read_orders(o.occasion) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 SELECT jsonb_build_object('configured',p.id IS NOT NULL,'canCancel',public.can_write_orders(o.occasion),
   'canAdjust',public.can_adjust_cancellation_settlement(p_order),'reasons',coalesce(p.rules->'reasons','{}'),
   'reasonLabels',coalesce(p.rules->'reasonLabels','{}'),
   'contractVersion',coalesce((SELECT max(version) FROM eshop.cancellation_contract_addenda WHERE order_id=o.id),0),
   'startsAt',coalesce((SELECT a.starts_at FROM eshop.cancellation_contract_addenda a WHERE a.order_id=o.id
    ORDER BY a.version DESC LIMIT 1),ct.starts_at,(SELECT oc.start_time FROM public.occasions oc WHERE oc.id=o.occasion)),
   'unit',(SELECT unit FROM public.occasions WHERE id=o.occasion),
   'contractInputs',CASE WHEN public.can_adjust_cancellation_settlement(o.id) THEN
     coalesce((SELECT a.lines FROM eshop.cancellation_contract_addenda a WHERE a.order_id=o.id
       ORDER BY a.version DESC LIMIT 1),ct.lines,'[]') ELSE '[]' END,
   'contractTickets',coalesce((
    SELECT jsonb_agg(jsonb_build_object('id',t.id,'label',public.customer_ticket_label_internal(t.id,o.form)) ORDER BY t.id)
    FROM eshop.tickets t WHERE t.id IN (
      SELECT unnest(public.cancellation_active_tickets_internal(o.id))
      UNION SELECT unnest(c.tickets) FROM eshop.cancellation_cases c WHERE c.order_id=o.id
    )
   ),'[]'),
   'reviewDraft',(SELECT d.input FROM eshop.cancellation_review_drafts d WHERE d.order_id=o.id
    AND public.can_write_orders(o.occasion)),
   'cases',coalesce((
    SELECT jsonb_agg(jsonb_build_object('caseId',c.id,'tickets',c.tickets,'effectiveAt',c.effective_at,'live',public.cancellation_case_balance_internal(c.id),
      'revisions',(SELECT jsonb_agg(jsonb_build_object('revision',r.revision,'actor',r.author,'at',r.created_at,
         'proposal',r.calculation->'balance','status',r.calculation->'status','note',r.note,
         'currency',r.calculation->'currency','fee',r.confirmed_fee,'balance',r.confirmed_balance,
         'payment',i.details) ORDER BY r.revision)
       FROM eshop.cancellation_revisions r LEFT JOIN eshop.cancellation_payment_instructions i
         ON i.case_id=r.case_id AND i.revision=r.revision WHERE r.case_id=c.id))
     ORDER BY c.recorded_at,c.id)
    FROM eshop.cancellation_cases c WHERE c.order_id=o.id
   ),'[]'))
 INTO result FROM eshop.orders target
 LEFT JOIN eshop.cancellation_contracts ct ON ct.order_id=target.id
 LEFT JOIN eshop.cancellation_policies p ON p.id=ct.policy_id WHERE target.id=p_order;
 RETURN result;
END $$;
