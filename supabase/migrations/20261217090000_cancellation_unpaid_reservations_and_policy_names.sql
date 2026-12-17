-- Store display names separately and honor the first-payment reservation term.

-- SOURCE: cancellation_settlement/profile_name.sql
CREATE TABLE eshop.cancellation_policy_names (
 unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
 profile_id uuid NOT NULL,
 name text NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 120),
 PRIMARY KEY (unit_id,profile_id)
);

ALTER TABLE eshop.cancellation_policy_names ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_policy_names FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.cancellation_policy_display_name_internal(p_unit bigint,p_profile uuid,p_fallback text)
RETURNS text LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT coalesce((SELECT name FROM eshop.cancellation_policy_names WHERE unit_id=p_unit AND profile_id=p_profile),p_fallback)
$$;

CREATE OR REPLACE FUNCTION public.rename_cancellation_policy(p_unit bigint,p_profile uuid,p_name text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 IF auth.uid() IS NULL OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
  RAISE insufficient_privilege;
 END IF;
 PERFORM 1 FROM public.units WHERE id=p_unit FOR UPDATE;
 IF NOT FOUND OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
  RAISE insufficient_privilege;
 END IF;
 IF length(btrim(coalesce(p_name,''))) NOT BETWEEN 1 AND 120 THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_POLICY_NAME_INVALID';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM eshop.cancellation_policies WHERE unit_id=p_unit AND profile_id=p_profile)
  AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_policy_drafts WHERE unit_id=p_unit AND profile_id=p_profile) THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_POLICY_PROFILE_UNKNOWN';
 END IF;
 INSERT INTO eshop.cancellation_policy_names(unit_id,profile_id,name)
 VALUES(p_unit,p_profile,btrim(p_name))
 ON CONFLICT(unit_id,profile_id) DO UPDATE SET name=excluded.name;
END $$;

REVOKE ALL ON FUNCTION public.cancellation_policy_display_name_internal(bigint,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.rename_cancellation_policy(bigint,uuid,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.rename_cancellation_policy(bigint,uuid,text) TO authenticated;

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
   OR (p_rules ? 'unpaidReservationFree' AND jsonb_typeof(p_rules->'unpaidReservationFree')<>'boolean')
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
CREATE OR REPLACE FUNCTION public.cancellation_assignment_summary_internal(p eshop.cancellation_policies)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN p.version IS NOT NULL THEN jsonb_build_object('profile',p.profile_id,
  'version',p.version,'name',public.cancellation_policy_display_name_internal(p.unit_id,p.profile_id,p.rules->>'name'),
  'scope',p.rules->>'scope',
  'source',public.cancellation_source_internal(p.rules),'effectiveAt',p.effective_at) END;
$$;
CREATE OR REPLACE FUNCTION public.cancellation_editor_internal(p_unit bigint,p_profile uuid,p_occasion bigint,p_form bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE v_profile uuid; latest eshop.cancellation_policies; current_policy eshop.cancellation_policies; draft eshop.cancellation_policy_drafts; v_version integer;
BEGIN
 SELECT coalesce(max(version),0) INTO v_version FROM eshop.cancellation_policies
 WHERE unit_id=p_unit;
 SELECT * INTO latest FROM eshop.cancellation_policies
 WHERE unit_id=p_unit AND (p_profile IS NULL OR profile_id=p_profile)
   AND (rules ? 'occasionId')=(p_occasion IS NOT NULL) ORDER BY version DESC LIMIT 1;
 v_profile:=coalesce(p_profile,latest.profile_id,'00000000-0000-0000-0000-000000000000');
 SELECT * INTO current_policy FROM eshop.cancellation_policies
 WHERE unit_id=p_unit AND profile_id=v_profile AND (rules ? 'occasionId')=(p_occasion IS NOT NULL)
   AND effective_at<=now() ORDER BY version DESC LIMIT 1;
 SELECT * INTO draft FROM eshop.cancellation_policy_drafts WHERE unit_id=p_unit AND profile_id=v_profile
   AND (rules ? 'occasionId')=(p_occasion IS NOT NULL);
 RETURN jsonb_build_object(
  'version',v_version,'profileVersion',latest.version,'profile',v_profile,'effectiveAt',latest.effective_at,
  'displayName',public.cancellation_policy_display_name_internal(p_unit,v_profile,NULL),
  'rules',latest.rules,'draftRules',draft.rules,'draftEffectiveAt',draft.effective_at,'draftVersion',coalesce(draft.revision,0),
  'effectiveRules',current_policy.rules,'effectiveVersion',current_policy.version,'effectiveSince',current_policy.effective_at,
  'scheduled',coalesce((
   SELECT jsonb_agg(jsonb_build_object('version',p.version,'rules',p.rules,'effectiveAt',p.effective_at)
                    ORDER BY p.effective_at)
   FROM eshop.cancellation_policies p
   WHERE p.unit_id=p_unit AND p.profile_id=v_profile AND (p.rules ? 'occasionId')=(p_occasion IS NOT NULL)
    AND p.effective_at>now()
    AND NOT EXISTS (SELECT 1 FROM eshop.cancellation_policies newer
     WHERE newer.unit_id=p_unit AND newer.profile_id=v_profile
       AND newer.version>p.version AND newer.effective_at<=p.effective_at)
  ),'[]'),
  'profiles',coalesce((
   SELECT jsonb_agg(jsonb_build_object('id',coalesce(p.profile_id,d.profile_id),
    'name',public.cancellation_policy_display_name_internal(p_unit,coalesce(p.profile_id,d.profile_id),
      coalesce(p.rules->>'name',d.rules->>'name')),'draftVersion',coalesce(d.revision,0))
    ORDER BY p.version DESC NULLS LAST)
   FROM (SELECT DISTINCT ON (profile_id) profile_id,rules,version FROM eshop.cancellation_policies
    WHERE unit_id=p_unit AND p_occasion IS NULL AND NOT rules ? 'occasionId' ORDER BY profile_id,version DESC) p
   FULL JOIN (SELECT * FROM eshop.cancellation_policy_drafts WHERE unit_id=p_unit AND p_occasion IS NULL AND NOT rules ? 'occasionId') d USING(profile_id)
  ),'[]'),
  'currentByForm',coalesce((
   SELECT jsonb_object_agg(f.id,public.cancellation_assignment_summary_internal(
     public.resolve_cancellation_policy_internal(p_unit,f.id,now())))
   FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion WHERE oc.unit=p_unit
    AND (p_occasion IS NULL OR oc.id=p_occasion) AND (p_form IS NULL OR f.id=p_form)
  ),'{}'),
  'forms',coalesce((
   SELECT jsonb_agg(jsonb_build_object('id',f.id,'label',oc.title||' / '||coalesce(nullif(f.title,''),f.link),
     'formLabel',coalesce(nullif(f.title,''),f.link),'formLink',f.link,'occasionId',oc.id,
     'occasionLink',oc.link,'occasionTitle',oc.title,'startsAt',oc.start_time,
     'canOpenEditor',public.can_author_forms(oc.id) IS TRUE) ORDER BY oc.start_time DESC,f.id)
   FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion WHERE oc.unit=p_unit
    AND (p_occasion IS NULL OR oc.id=p_occasion) AND (p_form IS NULL OR f.id=p_form)
  ),'[]'));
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
 IF v_target<>v_profile THEN
  UPDATE eshop.cancellation_policy_names SET profile_id=v_target WHERE unit_id=p_unit AND profile_id=v_profile;
 END IF;
 DELETE FROM eshop.cancellation_policy_drafts WHERE unit_id=p_unit AND profile_id=v_profile;
 IF p_rules ? 'occasionId' THEN
  RETURN public.get_cancellation_policy_context(p_unit,(p_rules->>'occasionId')::bigint,(p_rules#>>'{formIds,0}')::bigint);
 END IF;
 RETURN public.get_cancellation_policy(p_unit,v_target);
END $$;

-- SOURCE: cancellation_settlement/preview.sql
CREATE OR REPLACE FUNCTION public.preview_cancellation_internal(p_order bigint,p_input jsonb,p_case uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; policy eshop.cancellation_policies;
 contract eshop.cancellation_contracts; addendum eshop.cancellation_contract_addenda;
 settlement eshop.cancellation_cases; prior eshop.cancellation_revisions;
 active bigint[]; chosen bigint[]; v_full boolean; v_auto boolean; unpaid_reservation boolean; effective timestamptz;
 rules jsonb; lines jsonb; amounts jsonb; money jsonb; pending jsonb; surcharge jsonb;
 allocations jsonb:=coalesce(p_input->'allocations','{}'); v_result jsonb; v_note text;
 adjusted numeric; fee numeric; balance numeric; v_currency text; v_collection_currency text; account eshop.bank_accounts; reason text; v_status text; invoice_review boolean;
 manual_fx jsonb; frozen_fx jsonb; manual_rate text;
 v_effective_day date; v_due_on date; v_refund_due_override date; invoice_checkout uuid; invoice_service bigint; invoice_scope text;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 SELECT * INTO contract FROM eshop.cancellation_contracts WHERE order_id=o.id;
 SELECT * INTO addendum FROM eshop.cancellation_contract_addenda WHERE order_id=o.id ORDER BY version DESC LIMIT 1;
 SELECT * INTO policy FROM eshop.cancellation_policies WHERE id=contract.policy_id;
 IF p_case IS NOT NULL THEN
  SELECT * INTO STRICT settlement FROM eshop.cancellation_cases WHERE id=p_case AND order_id=p_order;
  SELECT * INTO STRICT prior FROM eshop.cancellation_revisions WHERE case_id=p_case ORDER BY revision DESC LIMIT 1;
 END IF;
 IF p_input ? 'manualFxRate' THEN
  IF public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
  manual_rate:=p_input->>'manualFxRate';
  IF coalesce(manual_rate,'') !~ '^[0-9]{1,7}(\.[0-9]{1,6})?$' THEN
   RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_MANUAL_RATE_INVALID'; END IF;
  IF manual_rate::numeric<=0 THEN
   RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_MANUAL_RATE_INVALID'; END IF;
  manual_fx:=jsonb_build_object('mode','manual','source','manual','units',1,
   'rate',manual_rate::numeric,'pair','EUR/CZK','rounding','half_away_from_zero_2');
 END IF;
 reason:=coalesce(settlement.reason,nullif(trim(p_input->>'reason'),''),'withdrawal');
 effective:=coalesce(settlement.effective_at,(p_input->>'effectiveAt')::timestamptz);
 IF effective IS NULL OR NOT isfinite(effective) OR effective>now()+interval '5 minutes'
  OR length(reason)>100 OR jsonb_typeof(allocations) IS DISTINCT FROM 'object'
  OR EXISTS(SELECT 1 FROM jsonb_each_text(allocations) a WHERE a.key !~ '^[1-9][0-9]{0,17}$'
            OR coalesce(a.value,'') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$' OR a.value::numeric=0)
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_PREVIEW_INPUT_INVALID'; END IF;

 active:=public.cancellation_active_tickets_internal(p_order);
 IF p_case IS NULL THEN
  IF o.state IN ('storno','expired','stock','waitlisted','preparing_payment') THEN
   RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_ORDER_UNAVAILABLE'; END IF;
  chosen:=CASE WHEN p_input ? 'tickets' THEN
   ARRAY(SELECT DISTINCT value::bigint FROM jsonb_array_elements_text(p_input->'tickets') ORDER BY 1)
   ELSE active END;
  IF NOT chosen <@ active OR array_position(chosen,NULL::bigint) IS NOT NULL
     OR (p_input ? 'tickets' AND cardinality(chosen)=0)
  THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_TICKET_SCOPE_CHANGED'; END IF;
  v_full:=chosen=active;
 ELSE
  chosen:=settlement.tickets;
  v_full:=coalesce((prior.calculation->>'full')::boolean,false);
 END IF;
 v_auto:=v_full AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_cases c
  WHERE c.order_id=o.id AND c.id IS DISTINCT FROM p_case)
  AND (p_case IS NULL OR coalesce((prior.calculation->>'automaticAllocation')::boolean,false));
 IF v_auto AND allocations<>'{}' THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_ALLOCATION_UNNEEDED'; END IF;
 IF NOT v_auto AND allocations<>'{}' AND length(btrim(coalesce(p_input->>'allocationEvidence',''))) NOT BETWEEN 1 AND 1000 THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_ALLOCATION_EVIDENCE_REQUIRED';
 END IF;
 money:=public.cancellation_movements_internal(p_order,p_case,v_auto,allocations);
 IF money->'valid' IS DISTINCT FROM 'true' THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_ALLOCATION_UNAVAILABLE'; END IF;
 IF public.payment_method_is_online_internal(money->>'paymentMethod') THEN
  RAISE invalid_parameter_value USING MESSAGE='STRIPE_USE_REFUND_ADMISSION_DECISION';
 END IF;

 SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.id,'currency',trim(r.currency),'amount',r.amount,'kind','pending')
         ORDER BY r.id),'[]'::jsonb)
 INTO pending FROM eshop.refund_requests r LEFT JOIN eshop.cancellation_refund_links link ON link.request_id=r.id
 WHERE r.order_id=p_order AND r.status IN ('pending','processing','unknown')
   AND r.payload->'additionalRefund' IS DISTINCT FROM 'true'::jsonb
   AND (link.case_id=p_case OR link.case_id IS NULL);
 amounts:=(money->'movements')||pending;
 surcharge:=coalesce(p_input->'surcharges',prior.calculation->'surcharges','[]');
 IF jsonb_typeof(surcharge) IS DISTINCT FROM 'array' OR jsonb_array_length(surcharge)>30
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(surcharge) x
   WHERE coalesce(x->>'amount','') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$'
      OR coalesce(x->>'currency','') NOT IN ('CZK','EUR')
      OR length(btrim(coalesce(x->>'evidence',''))) NOT BETWEEN 1 AND 500)
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_SURCHARGE_INVALID'; END IF;

 rules:=coalesce(policy.rules,jsonb_build_object('timezone','Europe/Prague','currency',trim(o.currency_code),
  'basis','net','dueDays',14,'reasons','{}'::jsonb,'bands','[]'::jsonb));
 -- A sale's currency governs every new settlement and payment instruction.
 -- The policy still controls rates, bands and the basis across currencies.
 v_currency:=trim(o.currency_code);
 v_collection_currency:=v_currency;
 rules:=rules||jsonb_build_object('currency',v_currency,'collectionCurrency',v_currency,
  'previousCurrency',prior.calculation->>'currency');
 IF v_currency IS NULL OR v_currency NOT IN ('CZK','EUR') THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CURRENCY_UNSUPPORTED'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(amounts) m WHERE m->>'currency' NOT IN ('CZK','EUR')) THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CURRENCY_UNSUPPORTED';
 END IF;
 IF p_case IS NULL OR (prior.confirmed_fee IS NULL AND addendum.version IS DISTINCT FROM
    (prior.calculation->>'contractVersion')::int) OR p_input->'recalculate'='true' THEN
  SELECT coalesce(jsonb_agg(j ORDER BY n),'[]'::jsonb) INTO lines
  FROM jsonb_array_elements(coalesce(addendum.lines,contract.lines,'[]')) WITH ORDINALITY l(j,n)
  WHERE (j->>'ticket')::bigint=ANY(chosen);
 ELSE
  lines:=prior.calculation->'contractLines';
 END IF;
 -- An addendum already states the complete agreed base. Existing automatic
 -- contracts can recover the amount from the original sale snapshot.
 IF addendum.version IS NULL AND (p_case IS NULL OR prior.confirmed_fee IS NULL OR p_input->'recalculate'='true')
   AND EXISTS(SELECT 1 FROM jsonb_array_elements(lines) j WHERE NOT (j ? 'onSite')) THEN
  lines:=public.cancellation_capture_onsite_internal(lines,coalesce((
   SELECT h.data FROM eshop.orders_history h WHERE h."order"=p_order AND h.state='ordered'
    AND jsonb_typeof(h.data->'tickets')='array' ORDER BY h.created_at,h.id LIMIT 1
  ),o.data),oc.features);
 END IF;
 -- This opt-in states that receipt of the initial bank payment activates the
 -- agreement. Any payment or refund evidence leaves the ordinary rules in force.
 unpaid_reservation:=CASE WHEN p_case IS NOT NULL THEN
  prior.calculation->'unpaidReservation' IS NOT DISTINCT FROM 'true'::jsonb
 ELSE
  policy.rules->'unpaidReservationFree' IS NOT DISTINCT FROM 'true'::jsonb
  AND v_auto AND o.state IN ('created','ordered') AND o.price>0
  AND addendum.version IS NULL AND amounts='[]'::jsonb AND money->'candidates'='[]'::jsonb
  AND money->>'paymentMethod'='bank' AND (money->>'external')::numeric=0
  AND EXISTS(SELECT 1 FROM eshop.payment_info p WHERE p.id=o.payment_info
    AND p.amount>0 AND coalesce(p.paid,0)=0 AND coalesce(p.returned,0)=0
    AND NOT EXISTS(SELECT 1 FROM eshop.transactions tx WHERE tx.payment_info=p.id)
    AND NOT EXISTS(SELECT 1 FROM eshop.refund_requests rr WHERE rr.payment_info=p.id))
  AND NOT EXISTS(SELECT 1 FROM eshop.refund_requests rr WHERE rr.order_id=o.id)
 END;
 frozen_fx:=CASE WHEN prior.confirmed_fee IS NOT NULL
   AND p_input->'recalculate' IS DISTINCT FROM 'true'::jsonb
  THEN nullif(prior.calculation->'fx','null'::jsonb) END;
 v_result:=public.calculate_cancellation_internal(
  CASE WHEN unpaid_reservation THEN jsonb_set(rules,ARRAY['reasons',reason],'"zero"') ELSE rules END,
  coalesce(CASE WHEN prior.confirmed_fee IS NOT NULL AND p_input->'recalculate' IS DISTINCT FROM 'true'
   THEN (prior.calculation->>'startsAt')::timestamptz END,addendum.starts_at,contract.starts_at,oc.start_time),
  effective,reason,chosen,lines,amounts,surcharge,now(),
  coalesce(manual_fx,frozen_fx));
 IF manual_fx IS NOT NULL AND v_result->'fx'='null'::jsonb THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_RATE_NOT_NEEDED'; END IF;
 v_status:=v_result->>'status';
 IF v_status='calculated' AND ((addendum.version IS NULL AND coalesce(contract.incomplete,true)
       AND v_result#>>'{band,method}'<>'zero') OR policy.rules->'simulationOnly'='true'::jsonb)
 THEN v_status:='review'; END IF;
 IF (money->>'external')::numeric<>0 THEN v_status:='review_external'; END IF;
 IF NOT v_auto AND jsonb_array_length(money->'candidates')>0 AND p_input->'allocationConfirmed' IS DISTINCT FROM 'true'::jsonb
 THEN v_status:='review_allocation'; END IF;
 v_note:=nullif(btrim(coalesce(p_input->>'note','')),'');
 IF length(v_note)>2000 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_NOTE_INVALID'; END IF;
 fee:=(v_result->>'fee')::numeric;
 balance:=(v_result->>'balance')::numeric;
 IF p_case IS NOT NULL AND prior.confirmed_fee IS NOT NULL AND p_input->'recalculate' IS DISTINCT FROM 'true'::jsonb
   AND (manual_fx IS NULL OR prior.confirmed_fee IS DISTINCT FROM (prior.calculation->>'fee')::numeric)
   AND v_status<>'waiting_rate' THEN
  fee:=round(public.cancellation_fx_internal(prior.confirmed_fee,prior.calculation->>'currency',v_currency,
   coalesce((prior.calculation#>>'{fx,rate}')::numeric/nullif((prior.calculation#>>'{fx,units}')::numeric,0),
            (v_result#>>'{fx,rate}')::numeric/nullif((v_result#>>'{fx,units}')::numeric,0),1)),2);
  balance:=fee-(v_result->>'paid')::numeric+(v_result->>'returned')::numeric;
 END IF;
 IF (p_input ? 'fee') AND (p_input ? 'balance') THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_OVERRIDE_AMBIGUOUS'; END IF;
 IF p_input ? 'fee' OR p_input ? 'balance' THEN
  IF public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
  adjusted:=coalesce(p_input->>'fee',p_input->>'balance');
  IF adjusted IS NULL OR abs(adjusted)>999999999 OR round(adjusted,2)<>adjusted THEN
   RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_OVERRIDE_INVALID';
  END IF;
  IF v_status IN ('review','calculated') AND (v_result->>'paid') IS NOT NULL
   AND policy.rules->'simulationOnly' IS DISTINCT FROM 'true'::jsonb THEN
   fee:=CASE WHEN p_input ? 'fee' THEN adjusted ELSE adjusted+(v_result->>'paid')::numeric-(v_result->>'returned')::numeric END;
   balance:=fee-(v_result->>'paid')::numeric+(v_result->>'returned')::numeric;
   IF fee<0 OR (balance<0 AND -balance>(v_result->>'paid')::numeric-(v_result->>'returned')::numeric) THEN
    RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_OVERRIDE_OUT_OF_RANGE';
   END IF;
   v_status:='calculated';
  END IF;
 END IF;
 IF v_status<>'calculated' THEN fee:=NULL; balance:=NULL; END IF;
 v_effective_day:=(effective AT TIME ZONE (rules->>'timezone'))::date;
 IF p_input ? 'refundDueOn' THEN
  IF public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
  IF p_input->'refundDueOn'<>'null'::jsonb THEN
   IF coalesce(p_input->>'refundDueOn','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
    RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_REFUND_DATE_INVALID'; END IF;
   BEGIN
    v_refund_due_override:=(p_input->>'refundDueOn')::date;
   EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_REFUND_DATE_INVALID';
   END;
   IF v_refund_due_override<v_effective_day THEN
    RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_REFUND_DATE_INVALID'; END IF;
  END IF;
 ELSIF balance<0 THEN
  v_refund_due_override:=(prior.calculation->>'refundDueOnOverride')::date;
 END IF;
 IF balance IS NULL OR balance>=0 THEN v_refund_due_override:=NULL; END IF;
 v_due_on:=coalesce(v_refund_due_override,v_effective_day+
   coalesce((CASE WHEN balance<0 THEN rules->>'refundDueDays' END)::int,(rules->>'dueDays')::int,14));

 -- Keep the confirmed settlement and the outstanding billing-document work
 -- distinct. The sale may already have an externally issued payment demand.
 invoice_review:=coalesce(o.data ?| ARRAY['fakturoid_invoice_id','invoice_id'],false)
  OR EXISTS(SELECT 1 FROM eshop.external_services WHERE unit=oc.unit AND type='FAKTUROID')
  OR EXISTS(SELECT 1 FROM eshop.replacement_invoice_preparations WHERE order_id=o.id);
 IF invoice_review AND balance>=0 THEN
  SELECT min(id), min(public.cancellation_fakturoid_scope_internal(data))
    INTO invoice_service,invoice_scope FROM eshop.external_services
    WHERE unit=oc.unit AND type='FAKTUROID' HAVING count(*)=1;
  IF invoice_scope IS NOT NULL AND p_case IS NULL AND v_auto
   AND NOT public.cancellation_invoice_has_new_payment_internal(p_order)
   AND NOT EXISTS(SELECT 1 FROM eshop.replacement_invoice_preparations WHERE order_id=o.id AND state NOT IN ('failed','cancelled'))
  THEN
   invoice_checkout:=public.cancellation_invoice_checkout_internal(p_order);
  END IF;
 END IF;
 IF balance>0 AND (NOT invoice_review OR invoice_scope IS NOT NULL) THEN
  account:=public.cancellation_receiving_account_internal(p_order,v_collection_currency);
  IF invoice_checkout IS NOT NULL AND (account.id IS NULL OR NOT public.is_valid_iban(account.account_number)
    OR v_due_on<(now() AT TIME ZONE coalesce(rules->>'timezone','Europe/Prague'))::date) THEN
   invoice_checkout:=NULL;
   account:=NULL;
  END IF;
 END IF;
 RETURN v_result||jsonb_build_object(
  'showBreakdown',coalesce(rules->'showBreakdown','false'::jsonb),
  'fxFrozen',manual_fx IS NULL AND frozen_fx IS NOT NULL,
  'dueOn',v_due_on,'effectiveDay',v_effective_day,'refundDueOnOverride',v_refund_due_override,
  'status',v_status,'enabled',policy.id IS NOT NULL,'collectionCurrency',v_collection_currency,
  'collectionAmount',CASE WHEN balance>0 THEN nullif(round(public.cancellation_fx_internal(balance,v_currency,v_collection_currency,
    coalesce((v_result#>>'{fx,rate}')::numeric/(v_result#>>'{fx,units}')::numeric,1)),2),0) END,
  'originalPrice',coalesce((prior.calculation->>'originalPrice')::numeric,o.price),
  'collectionCreditor',CASE WHEN account.id IS NOT NULL THEN public.cancellation_creditor_internal(o.occasion,account.creditor_name) END,
  'invoiceReview',invoice_review,'invoiceCheckout',invoice_checkout,
  'invoiceService',CASE WHEN invoice_scope IS NOT NULL THEN invoice_service END,
  'invoiceScope',invoice_scope,'collectionAccount',account.account_number,'collectionAccountId',account.id,'policyId',policy.id,'policyVersion',policy.version,
  'order',p_order,'orderState',o.state,'orderVersion',o.email_payment_version,'case',p_case,
  'revision',coalesce(prior.revision,0)+1,'ticketIds',chosen,'full',v_full,'reason',reason,
  'reasons',coalesce(rules->'reasons','{}'),'effectiveAt',effective,
  'startsAt',coalesce(CASE WHEN prior.confirmed_fee IS NOT NULL AND p_input->'recalculate' IS DISTINCT FROM 'true'
   THEN (prior.calculation->>'startsAt')::timestamptz END,addendum.starts_at,contract.starts_at,oc.start_time),
  'contractVersion',addendum.version,'contractLines',lines,'surcharges',surcharge,
  'automaticAllocation',v_auto,'allocationCandidates',money->'candidates','allocations',allocations,
  'movementFacts',amounts,'confirmedFee',fee,'confirmedBalance',balance,
  'paymentMethod',money->'paymentMethod',
  'availableRefund',greatest(0,-balance-(v_result->>'pending')::numeric),
  'refundRouting',CASE WHEN balance<0 THEN
   public.cancellation_refund_accounts_internal(p_order,p_case,v_currency,money->'movements') END,
  'directionBlocked',coalesce(balance>0 AND (v_result->>'pending')::numeric>0,false),
  'canAdjust',public.can_adjust_cancellation_settlement(p_order),'note',v_note)
  || CASE WHEN unpaid_reservation THEN '{"unpaidReservation":true}'::jsonb ELSE '{}'::jsonb END;
END $$;
