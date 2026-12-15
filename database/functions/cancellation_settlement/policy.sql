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
   OR coalesce(p_rules->>'scope','') NOT IN ('disabled','inherit','unit','forms')
   OR (p_rules->>'scope'='forms' AND jsonb_array_length(p_rules->'formIds')=0)
   OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_rules->'formIds') f WHERE f::text !~ '^[1-9][0-9]{0,17}$')
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_RULES_INVALID'; END IF;

 IF p_rules->>'fxMode' IN ('contract','historical') AND NOT isfinite((p_rules->>'fixingDate')::date) THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_FIXING_INVALID'; END IF;

 FOR band IN SELECT value FROM jsonb_array_elements(p_rules->'bands') LOOP
  IF coalesce(band->>'from','') !~ '^[0-9]{1,5}$'
     OR coalesce(band->>'to','') !~ '^[0-9]{1,5}$'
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
  WHERE (a.band->>'from')::int <= (b.band->>'to')::int
    AND (b.band->>'from')::int <= (a.band->>'to')::int
 ) THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_BANDS_OVERLAP'; END IF;

 FOR reason IN SELECT key,value FROM jsonb_each_text(p_rules->'reasons') LOOP
  IF length(btrim(reason.key)) NOT BETWEEN 1 AND 100
     OR reason.value IS NULL OR reason.value NOT IN ('bands','zero','review')
  THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_REASON_INVALID'; END IF;
 END LOOP;
END $$;

CREATE OR REPLACE FUNCTION public.cancellation_policy_owner_internal(p_unit bigint,p_organization bigint)
RETURNS bigint LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE v_organization bigint;
BEGIN
 IF auth.uid() IS NULL OR (p_unit IS NULL)=(p_organization IS NULL) THEN RAISE insufficient_privilege; END IF;
 IF p_unit IS NULL THEN
  IF public.can_manage_organization_settings(p_organization) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
  RETURN p_organization;
 END IF;
 IF public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 SELECT organization INTO STRICT v_organization FROM public.units WHERE id=p_unit;
 RETURN v_organization;
END $$;
REVOKE ALL ON FUNCTION public.cancellation_policy_owner_internal(bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_cancellation_policy(p_unit bigint,p_profile uuid DEFAULT NULL,p_organization bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_profile uuid; latest eshop.cancellation_policies; draft eshop.cancellation_policy_drafts; v_version integer; v_org bigint;
BEGIN
 v_org:=public.cancellation_policy_owner_internal(p_unit,p_organization);
 SELECT coalesce(max(version),0) INTO v_version FROM eshop.cancellation_policies
 WHERE organization_id=v_org AND scope_unit=coalesce(p_unit,0);
 SELECT * INTO latest FROM eshop.cancellation_policies
 WHERE organization_id=v_org AND scope_unit=coalesce(p_unit,0) AND (p_profile IS NULL OR profile_id=p_profile) ORDER BY version DESC LIMIT 1;
 v_profile:=coalesce(p_profile,latest.profile_id,'00000000-0000-0000-0000-000000000000');
 SELECT * INTO draft FROM eshop.cancellation_policy_drafts WHERE organization_id=v_org AND scope_unit=coalesce(p_unit,0) AND profile_id=v_profile;
 RETURN jsonb_build_object(
  'version',v_version,'profileVersion',latest.version,'profile',v_profile,'effectiveAt',latest.effective_at,
  'rules',latest.rules,'draftRules',draft.rules,'draftEffectiveAt',draft.effective_at,'draftVersion',coalesce(draft.revision,0),
  'inherited',CASE WHEN p_unit IS NOT NULL THEN (
   SELECT CASE WHEN rules->>'scope'='unit' THEN rules->>'name' END FROM eshop.cancellation_policies
   WHERE organization_id=v_org AND unit_id IS NULL AND effective_at<=now()
   ORDER BY version DESC LIMIT 1
  ) END,
  'profiles',coalesce((
   SELECT jsonb_agg(jsonb_build_object('id',p.profile_id,'name',p.rules->>'name') ORDER BY p.version DESC)
   FROM (SELECT DISTINCT ON (profile_id) profile_id,rules,version FROM eshop.cancellation_policies
    WHERE organization_id=v_org AND scope_unit=coalesce(p_unit,0) ORDER BY profile_id,version DESC) p
  ),'[]'),
  'forms',coalesce((
   SELECT jsonb_agg(jsonb_build_object('id',f.id,'label',oc.title||' / '||coalesce(nullif(f.title,''),f.link))
                   ORDER BY oc.start_time DESC,f.id)
   FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion WHERE oc.unit=p_unit
  ),'[]'));
END $$;

CREATE OR REPLACE FUNCTION public.check_cancellation_publication_internal(
 p_unit bigint,p_expected_version int,p_effective_at timestamptz,p_rules jsonb,p_expected_draft int,p_organization bigint
) RETURNS uuid LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE v_profile uuid; v_version int; v_draft int; v_org bigint;
BEGIN
 v_org:=public.cancellation_policy_owner_internal(p_unit,p_organization);
 IF p_unit IS NULL THEN
  PERFORM 1 FROM public.organizations WHERE id=v_org FOR UPDATE;
 ELSE
  PERFORM 1 FROM public.units WHERE id=p_unit FOR UPDATE;
 END IF;
 v_org:=public.cancellation_policy_owner_internal(p_unit,p_organization);
 PERFORM public.validate_cancellation_rules_internal(p_rules);
 v_profile:=coalesce((p_rules->>'profileId')::uuid,
  (SELECT profile_id FROM eshop.cancellation_policies WHERE organization_id=v_org AND scope_unit=coalesce(p_unit,0)
   ORDER BY version DESC LIMIT 1),
  '00000000-0000-0000-0000-000000000000');
 IF (v_profile<>'00000000-0000-0000-0000-000000000000'
     AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_policies WHERE organization_id=v_org AND scope_unit=coalesce(p_unit,0) AND profile_id=v_profile))
  OR (p_unit IS NULL AND (p_rules->>'scope' NOT IN ('unit','disabled') OR jsonb_array_length(p_rules->'formIds')<>0))
  OR p_effective_at IS NULL OR NOT isfinite(p_effective_at)
  OR EXISTS(SELECT 1 FROM jsonb_array_elements_text(p_rules->'formIds') f(id)
            WHERE NOT EXISTS(SELECT 1 FROM public.forms form JOIN public.occasions oc ON oc.id=form.occasion
                             WHERE form.id=f.id::bigint AND oc.unit=p_unit))
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_SCOPE_INVALID'; END IF;
 SELECT coalesce(max(version),0) INTO v_version FROM eshop.cancellation_policies WHERE organization_id=v_org AND scope_unit=coalesce(p_unit,0);
 SELECT coalesce(max(revision),0) INTO v_draft FROM eshop.cancellation_policy_drafts WHERE organization_id=v_org AND scope_unit=coalesce(p_unit,0) AND profile_id=v_profile;
 IF v_version IS DISTINCT FROM p_expected_version OR v_draft IS DISTINCT FROM p_expected_draft THEN
  RAISE serialization_failure USING MESSAGE='CANCELLATION_POLICY_CHANGED'; END IF;
 RETURN v_profile;
END $$;

CREATE OR REPLACE FUNCTION public.publish_cancellation_policy(
 p_unit bigint,p_expected_version int,p_effective_at timestamptz,p_rules jsonb,p_expected_draft int DEFAULT 0,p_organization bigint DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_profile uuid; v_target uuid; v_org bigint;
BEGIN
 v_profile:=public.check_cancellation_publication_internal(p_unit,p_expected_version,p_effective_at,p_rules,p_expected_draft,p_organization);
 v_org:=public.cancellation_policy_owner_internal(p_unit,p_organization);
 v_target:=CASE WHEN v_profile='00000000-0000-0000-0000-000000000000' THEN gen_random_uuid() ELSE v_profile END;
 INSERT INTO eshop.cancellation_policies(organization_id,unit_id,profile_id,version,effective_at,published_by,rules)
 VALUES(v_org,p_unit,v_target,p_expected_version+1,p_effective_at,auth.uid(),p_rules-'profileId');
 DELETE FROM eshop.cancellation_policy_drafts WHERE organization_id=v_org AND scope_unit=coalesce(p_unit,0) AND profile_id=v_profile;
 RETURN public.get_cancellation_policy(p_unit,v_target,p_organization);
END $$;

CREATE OR REPLACE FUNCTION public.save_cancellation_policy_draft(
 p_unit bigint,p_expected_version int,p_effective_at timestamptz,p_rules jsonb,p_expected_draft int,p_organization bigint DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_profile uuid; v_org bigint;
BEGIN
 v_profile:=public.check_cancellation_publication_internal(p_unit,p_expected_version,p_effective_at,p_rules,p_expected_draft,p_organization);
 v_org:=public.cancellation_policy_owner_internal(p_unit,p_organization);
 INSERT INTO eshop.cancellation_policy_drafts(organization_id,unit_id,profile_id,revision,base_version,rules,effective_at,author)
 VALUES(v_org,p_unit,v_profile,p_expected_draft+1,p_expected_version,p_rules-'profileId',p_effective_at,auth.uid())
 ON CONFLICT(organization_id,scope_unit,profile_id) DO UPDATE SET revision=excluded.revision,base_version=excluded.base_version,
  rules=excluded.rules,effective_at=excluded.effective_at,author=excluded.author,updated_at=clock_timestamp();
 RETURN public.get_cancellation_policy(p_unit,v_profile,p_organization);
END $$;

CREATE OR REPLACE FUNCTION public.resolve_cancellation_policy_internal(p_unit bigint,p_form bigint,p_at timestamptz)
RETURNS eshop.cancellation_policies LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH current_profiles AS (
  SELECT DISTINCT ON (p.profile_id) p.* FROM eshop.cancellation_policies p
  WHERE p.organization_id=(SELECT organization FROM public.units WHERE id=p_unit)
   AND p.scope_unit IN (0,p_unit) AND p.effective_at<=p_at ORDER BY p.profile_id,p.version DESC
 ), resolved AS (
  SELECT p.* FROM current_profiles p
  WHERE p.rules->>'scope'='unit'
   OR (p.rules->>'scope'='forms' AND p.rules->'formIds' @> jsonb_build_array(p_form))
   OR (p.rules->>'scope'='disabled' AND (p.rules->'formIds' @> jsonb_build_array(p_form)
                                       OR jsonb_array_length(p.rules->'formIds')=0))
  ORDER BY (p.rules->>'scope'<>'unit' AND p.rules->'formIds' @> jsonb_build_array(p_form)) DESC,
   p.scope_unit DESC,p.version DESC LIMIT 1
 )
 SELECT * FROM resolved WHERE rules->>'scope'<>'disabled';
$$;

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

REVOKE ALL ON FUNCTION public.validate_cancellation_rules_internal(jsonb),
 public.resolve_cancellation_policy_internal(bigint,bigint,timestamptz),
 public.capture_cancellation_contract_internal(bigint,timestamptz)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.check_cancellation_publication_internal(bigint,int,timestamptz,jsonb,int,bigint)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.get_cancellation_policy(bigint,uuid,bigint),
 public.publish_cancellation_policy(bigint,int,timestamptz,jsonb,int,bigint),
 public.save_cancellation_policy_draft(bigint,int,timestamptz,jsonb,int,bigint) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_cancellation_policy(bigint,uuid,bigint),
 public.publish_cancellation_policy(bigint,int,timestamptz,jsonb,int,bigint),
 public.save_cancellation_policy_draft(bigint,int,timestamptz,jsonb,int,bigint) TO authenticated;
