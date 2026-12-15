-- Add private, versioned cancellation settlement without activating any organizer.

-- SOURCE: cancellation_settlement/schema.sql
-- Private versioned policy, contract evidence and settlement journal.
CREATE TABLE eshop.cancellation_policies (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id bigint NOT NULL REFERENCES public.organizations(id),
  unit_id bigint REFERENCES public.units(id),
  scope_unit bigint GENERATED ALWAYS AS (coalesce(unit_id,0)) STORED,
  profile_id uuid NOT NULL,
  version integer NOT NULL CHECK (version > 0),
  effective_at timestamptz NOT NULL,
  published_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  published_by uuid NOT NULL,
  rules jsonb NOT NULL,
  UNIQUE (organization_id, scope_unit, version)
);

CREATE TABLE eshop.cancellation_contracts (
  order_id bigint PRIMARY KEY REFERENCES eshop.orders(id) ON DELETE CASCADE,
  policy_id bigint REFERENCES eshop.cancellation_policies(id),
  starts_at timestamptz NOT NULL,
  captured_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  lines jsonb NOT NULL,
  evidence text NOT NULL,
  incomplete boolean NOT NULL DEFAULT false
);

CREATE TABLE eshop.cancellation_cnb_rates (
  requested_on date PRIMARY KEY,
  fixing_on date NOT NULL CHECK (fixing_on <= requested_on),
  units integer NOT NULL CHECK (units > 0),
  rate numeric(14,6) NOT NULL CHECK (rate > 0),
  source text NOT NULL CHECK (source IN ('CNB_API','CNB_TXT')),
  verified_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX cancellation_cnb_rates_fixing_idx ON eshop.cancellation_cnb_rates(fixing_on DESC);

CREATE TABLE eshop.cancellation_cases (
  id uuid PRIMARY KEY,
  order_id bigint NOT NULL REFERENCES eshop.orders(id) ON DELETE RESTRICT,
  policy_id bigint REFERENCES eshop.cancellation_policies(id),
  tickets bigint[] NOT NULL,
  requested_at timestamptz NOT NULL,
  effective_at timestamptz NOT NULL,
  reason text NOT NULL,
  recorded_by uuid NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  admission_xid xid8,
  UNIQUE (id, order_id)
);
CREATE INDEX cancellation_cases_order_idx ON eshop.cancellation_cases(order_id);

CREATE TABLE eshop.cancellation_revisions (
  case_id uuid NOT NULL REFERENCES eshop.cancellation_cases(id),
  revision integer NOT NULL CHECK (revision > 0),
  command_id uuid NOT NULL UNIQUE,
  command_payload jsonb NOT NULL,
  author uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  calculation jsonb NOT NULL,
  confirmed_fee numeric(14,2) CHECK (confirmed_fee >= 0),
  confirmed_balance numeric(14,2),
  note text,
  fallback_accepted boolean NOT NULL DEFAULT false,
  receipt jsonb,
  PRIMARY KEY (case_id, revision)
);

-- An allocation references the actual movement and preserves its original currency.
CREATE TABLE eshop.cancellation_movement_allocations (
  case_id uuid NOT NULL REFERENCES eshop.cancellation_cases(id),
  transaction_id bigint NOT NULL REFERENCES eshop.transactions(id) ON DELETE RESTRICT,
  amount numeric(14,2) NOT NULL CHECK (amount > 0),
  author uuid NOT NULL,
  evidence text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (case_id, transaction_id)
);
CREATE INDEX cancellation_movement_allocations_source_idx ON eshop.cancellation_movement_allocations(transaction_id);

ALTER TABLE eshop.cancellation_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE eshop.cancellation_contracts ENABLE ROW LEVEL SECURITY;
ALTER TABLE eshop.cancellation_cnb_rates ENABLE ROW LEVEL SECURITY;
ALTER TABLE eshop.cancellation_cases ENABLE ROW LEVEL SECURITY;
ALTER TABLE eshop.cancellation_revisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE eshop.cancellation_movement_allocations ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON eshop.cancellation_policies, eshop.cancellation_contracts,
  eshop.cancellation_cnb_rates, eshop.cancellation_cases, eshop.cancellation_revisions,
  eshop.cancellation_movement_allocations FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE eshop.cancellation_contract_addenda (
  order_id bigint NOT NULL REFERENCES eshop.cancellation_contracts(order_id) ON DELETE CASCADE,
  version int NOT NULL,
  starts_at timestamptz NOT NULL,
  lines jsonb NOT NULL,
  evidence text NOT NULL,
  author uuid NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (order_id,version)
);
ALTER TABLE eshop.cancellation_contract_addenda ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_contract_addenda FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE eshop.cancellation_payment_instructions (
  case_id uuid NOT NULL,
  revision int NOT NULL,
  payment_info_id bigint NOT NULL UNIQUE REFERENCES eshop.payment_info(id),
  details jsonb NOT NULL,
  PRIMARY KEY (case_id,revision),
  FOREIGN KEY (case_id,revision) REFERENCES eshop.cancellation_revisions(case_id,revision)
);
ALTER TABLE eshop.cancellation_payment_instructions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_payment_instructions FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE eshop.cancellation_refund_links (
  request_id uuid PRIMARY KEY REFERENCES eshop.refund_requests(id),
  case_id uuid NOT NULL,
  revision int NOT NULL,
  FOREIGN KEY (case_id,revision) REFERENCES eshop.cancellation_revisions(case_id,revision)
);
CREATE INDEX cancellation_refund_links_case_idx ON eshop.cancellation_refund_links(case_id);
ALTER TABLE eshop.cancellation_refund_links ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_refund_links FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE eshop.cancellation_cnb_fetches (
  requested_on date PRIMARY KEY,
  attempted_at timestamptz NOT NULL
);
ALTER TABLE eshop.cancellation_cnb_fetches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_cnb_fetches FROM PUBLIC,anon,authenticated,service_role;

-- Supporting evidence points at the existing transaction ledger. Linking an
-- on-site payment does not change ordinary checkout or admit another person.
CREATE TABLE eshop.cancellation_external_receipts (
  transaction_id bigint PRIMARY KEY REFERENCES eshop.transactions(id) ON DELETE RESTRICT,
  order_id bigint NOT NULL REFERENCES eshop.orders(id) ON DELETE RESTRICT,
  command_id uuid NOT NULL UNIQUE,
  evidence text NOT NULL,
  author uuid NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX cancellation_external_receipts_order_idx ON eshop.cancellation_external_receipts(order_id);
ALTER TABLE eshop.cancellation_external_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_external_receipts FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE eshop.cancellation_review_drafts (
  order_id bigint PRIMARY KEY REFERENCES eshop.orders(id) ON DELETE CASCADE,
  input jsonb NOT NULL,
  fingerprint text NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  assigned_to uuid NOT NULL
);
ALTER TABLE eshop.cancellation_review_drafts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_review_drafts FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE eshop.cancellation_policy_drafts (
  organization_id bigint NOT NULL REFERENCES public.organizations(id),
  unit_id bigint REFERENCES public.units(id),
  scope_unit bigint GENERATED ALWAYS AS (coalesce(unit_id,0)) STORED,
  profile_id uuid NOT NULL,
  revision int NOT NULL,
  base_version int NOT NULL,
  rules jsonb NOT NULL,
  effective_at timestamptz NOT NULL,
  author uuid NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (organization_id,scope_unit,profile_id)
);
ALTER TABLE eshop.cancellation_policy_drafts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_policy_drafts FROM PUBLIC,anon,authenticated,service_role;
CREATE INDEX cancellation_policies_profile_idx ON eshop.cancellation_policies(organization_id,scope_unit,profile_id,version DESC);

CREATE TABLE eshop.cancellation_receipt_review (
  transaction_id bigint PRIMARY KEY REFERENCES eshop.transactions(id) ON DELETE CASCADE,
  order_id bigint NOT NULL REFERENCES eshop.orders(id) ON DELETE CASCADE,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  reviewed_at timestamptz,
  reviewed_by uuid,
  CHECK ((reviewed_at IS NULL)=(reviewed_by IS NULL))
);
CREATE INDEX cancellation_receipt_review_open_idx ON eshop.cancellation_receipt_review(order_id) WHERE reviewed_at IS NULL;
ALTER TABLE eshop.cancellation_receipt_review ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_receipt_review FROM PUBLIC,anon,authenticated,service_role;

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

-- SOURCE: cancellation_settlement/calculation.sql
CREATE OR REPLACE FUNCTION public.cancellation_fx_internal(p_amount numeric,p_from text,p_to text,p_czk_per_eur numeric)
RETURNS numeric LANGUAGE sql IMMUTABLE STRICT SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN p_from=p_to THEN p_amount
  WHEN p_from='EUR' AND p_to='CZK' THEN p_amount*p_czk_per_eur
  WHEN p_from='CZK' AND p_to='EUR' THEN p_amount/p_czk_per_eur END;
$$;

CREATE OR REPLACE FUNCTION public.store_cancellation_cnb_rate(p_requested date,p_fixing date,p_units integer,p_rate numeric,p_source text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF p_requested>(clock_timestamp() AT TIME ZONE 'Europe/Prague')::date
   OR p_requested-p_fixing NOT BETWEEN 0 AND 7 THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_FIXING_INVALID'; END IF;
 INSERT INTO eshop.cancellation_cnb_rates(requested_on,fixing_on,units,rate,source)
 VALUES(p_requested,p_fixing,p_units,p_rate,p_source)
 ON CONFLICT(requested_on) DO NOTHING;
END $$;
REVOKE ALL ON FUNCTION public.store_cancellation_cnb_rate(date,date,integer,numeric,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.store_cancellation_cnb_rate(date,date,integer,numeric,text) TO service_role;

CREATE OR REPLACE FUNCTION public.resolve_cancellation_fx_internal(p_day date,p_fallback_days integer,p_now timestamptz)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE rate eshop.cancellation_cnb_rates; mode text:='exact';
 today date:=(p_now AT TIME ZONE 'Europe/Prague')::date;
BEGIN
 SELECT * INTO rate FROM eshop.cancellation_cnb_rates WHERE requested_on=p_day;
 IF rate.requested_on IS NULL THEN
  SELECT * INTO rate FROM eshop.cancellation_cnb_rates
   WHERE fixing_on<=p_day
   ORDER BY fixing_on DESC,requested_on DESC LIMIT 1;
  mode:=CASE
   WHEN p_day>today OR (p_day=today AND extract(isodow FROM p_day)<6
                       AND (p_now AT TIME ZONE 'Europe/Prague')::time<time '14:30')
     THEN 'unpublished'
   WHEN rate.fixing_on IS NULL OR p_fallback_days=0 OR p_day-rate.fixing_on>p_fallback_days
     THEN 'missing'
   ELSE 'fallback' END;
 END IF;
 RETURN jsonb_build_object('mode',mode,'requestedOn',p_day,'fixingOn',rate.fixing_on,
  'ageDays',p_day-rate.fixing_on,'source',rate.source,'units',rate.units,'rate',rate.rate,
  'pair','EUR/CZK','rounding','half_away_from_zero_2');
END $$;

-- The same pure calculation serves the simulator and persisted previews.
-- Positive balance is due from the buyer; negative is due back to the buyer.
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
   WHERE v_days BETWEEN (value->>'from')::int AND (value->>'to')::int;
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

CREATE OR REPLACE FUNCTION public.simulate_cancellation_policy(
 p_unit bigint,p_rules jsonb,p_starts_at timestamptz,p_effective_at timestamptz,
 p_reason text,p_tickets bigint[],p_lines jsonb,p_movements jsonb,p_surcharges jsonb DEFAULT '[]',p_organization bigint DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.cancellation_policy_owner_internal(p_unit,p_organization);
 PERFORM public.validate_cancellation_rules_internal(p_rules);
 RETURN public.calculate_cancellation_internal(
  p_rules,p_starts_at,p_effective_at,p_reason,p_tickets,p_lines,p_movements,p_surcharges,now());
END $$;

REVOKE ALL ON FUNCTION public.cancellation_fx_internal(numeric,text,text,numeric),
 public.resolve_cancellation_fx_internal(date,integer,timestamptz),
 public.calculate_cancellation_internal(jsonb,timestamptz,timestamptz,text,bigint[],jsonb,jsonb,jsonb,timestamptz,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.simulate_cancellation_policy(bigint,jsonb,timestamptz,timestamptz,text,bigint[],jsonb,jsonb,jsonb,bigint)
 FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.simulate_cancellation_policy(bigint,jsonb,timestamptz,timestamptz,text,bigint[],jsonb,jsonb,jsonb,bigint)
 TO authenticated;

CREATE OR REPLACE FUNCTION public.claim_cancellation_cnb_date(p_day date)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_now timestamptz:=clock_timestamp();
BEGIN
 PERFORM public.require_service_role();
 IF p_day NOT BETWEEN date '1999-01-01' AND (v_now AT TIME ZONE 'Europe/Prague')::date THEN
  RAISE invalid_parameter_value;
 END IF;
 IF EXISTS(SELECT 1 FROM eshop.cancellation_cnb_rates WHERE requested_on=p_day) THEN RETURN 'cached'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('cancellation_cnb_fetch',0));
 IF EXISTS(SELECT 1 FROM eshop.cancellation_cnb_rates WHERE requested_on=p_day) THEN RETURN 'cached'; END IF;
 IF (SELECT count(*) FROM eshop.cancellation_cnb_fetches WHERE attempted_at>=v_now-interval '1 minute')>=12 THEN
  RETURN 'busy';
 END IF;
 INSERT INTO eshop.cancellation_cnb_fetches(requested_on,attempted_at)
 VALUES(p_day,v_now) ON CONFLICT(requested_on) DO UPDATE SET attempted_at=excluded.attempted_at
 WHERE eshop.cancellation_cnb_fetches.attempted_at<v_now-interval '2 minutes';
 IF NOT FOUND THEN RETURN 'busy'; END IF;
 RETURN 'fetch';
END $$;
REVOKE ALL ON FUNCTION public.claim_cancellation_cnb_date(date) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.claim_cancellation_cnb_date(date) TO service_role;

-- Configured by the canonical runtime setup during an authorized deployment.
-- The job remains idle until a unit has published usable cancellation terms.
CREATE OR REPLACE FUNCTION public.configure_cancellation_cnb_refresh(p_project_url text)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF to_regnamespace('cron') IS NULL OR to_regnamespace('net') IS NULL THEN RETURN; END IF;
 IF p_project_url IS NULL OR p_project_url !~ '^https?://[[:alnum:].:_/-]+$' THEN
  RAISE invalid_parameter_value;
 END IF;
 PERFORM cron.schedule('festapp_cancellation_cnb_daily','40 12,13,14 * * *',format($job$
  SELECT net.http_post(
   url:=%L||'/functions/v1/report-exchange-rates?date='||
     to_char(now() AT TIME ZONE 'Europe/Prague','YYYY-MM-DD'),
   headers:=jsonb_build_object('X-Cancellation-Refresh',public.generate_request_secret(120)),
   body:='{}',timeout_milliseconds:=20000)
  WHERE (now() AT TIME ZONE 'Europe/Prague')::time>=time '14:35'
    AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_cnb_rates
                   WHERE requested_on=(now() AT TIME ZONE 'Europe/Prague')::date)
    AND EXISTS(SELECT 1 FROM eshop.cancellation_policies p WHERE p.effective_at<=now() AND p.rules->>'scope'<>'disabled');
 $job$,rtrim(p_project_url,'/')));
END $$;
REVOKE ALL ON FUNCTION public.configure_cancellation_cnb_refresh(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.configure_cancellation_cnb_refresh(text) TO service_role;

-- SOURCE: cancellation_settlement/contracts.sql
CREATE OR REPLACE FUNCTION public.can_adjust_cancellation_settlement(p_order bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT coalesce((SELECT public.can_write_orders(o.occasion)
  AND public.can_manage_unit_configuration(oc.unit) AND NOT public.is_demo_occasion(o.occasion)
  FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion WHERE o.id=p_order),false);
$$;
REVOKE ALL ON FUNCTION public.can_adjust_cancellation_settlement(bigint) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.can_adjust_cancellation_settlement(bigint) TO authenticated;

CREATE OR REPLACE FUNCTION public.cancellation_active_tickets_internal(p_order bigint)
RETURNS bigint[] LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT ARRAY(SELECT DISTINCT x.ticket FROM eshop.order_product_ticket x
  JOIN eshop.tickets t ON t.id=x.ticket WHERE x."order"=p_order AND t.state IS DISTINCT FROM 'storno'
  ORDER BY x.ticket);
$$;

CREATE OR REPLACE FUNCTION public.record_cancellation_contract_addendum(
 p_order bigint,p_expected_version int,p_starts_at timestamptz,p_lines jsonb,p_evidence text
) RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; v_version integer; v_active bigint[];
 line jsonb; gross numeric; net numeric; discounts numeric;
BEGIN
 IF auth.uid() IS NULL OR public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 IF public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 v_active:=ARRAY(
  SELECT DISTINCT ticket FROM (
   SELECT unnest(public.cancellation_active_tickets_internal(p_order)) ticket
   UNION ALL SELECT unnest(tickets) FROM eshop.cancellation_cases WHERE order_id=p_order
  ) t ORDER BY ticket
 );
 IF p_starts_at IS NULL OR NOT isfinite(p_starts_at) OR length(btrim(coalesce(p_evidence,''))) NOT BETWEEN 1 AND 2000
  OR jsonb_typeof(p_lines) IS DISTINCT FROM 'array' OR jsonb_array_length(p_lines) NOT BETWEEN 1 AND 1000
  OR v_active='{}' OR o.state IN ('waitlisted','stock','preparing_payment')
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_INVALID'; END IF;
 FOR line IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
  IF NOT coalesce((line->>'ticket')::bigint=ANY(v_active),false)
   OR coalesce(line->>'currency','') NOT IN ('CZK','EUR')
   OR coalesce(line->>'gross','') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$'
   OR coalesce(line->>'net','') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$'
   OR jsonb_typeof(line->'discounts') IS DISTINCT FROM 'array'
  THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_LINE_INVALID'; END IF;
  gross:=(line->>'gross')::numeric; net:=(line->>'net')::numeric;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(line->'discounts') d WHERE
   coalesce(d->>'type','') NOT IN ('code','price','individual')
   OR length(btrim(coalesce(d->>'source',''))) NOT BETWEEN 1 AND 250
   OR coalesce(d->>'amount','') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$')
  THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_DISCOUNT_INVALID'; END IF;
  SELECT coalesce(sum((d->>'amount')::numeric),0) INTO discounts FROM jsonb_array_elements(line->'discounts') d;
  IF gross-net<>discounts THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_DISCOUNT_MISMATCH'; END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM unnest(v_active) t WHERE NOT p_lines @> jsonb_build_array(jsonb_build_object('ticket',t))) THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_TICKET_MISSING';
 END IF;
 SELECT coalesce(max(version),0) INTO v_version FROM eshop.cancellation_contract_addenda WHERE order_id=p_order;
 IF v_version IS DISTINCT FROM p_expected_version THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_CONTRACT_CHANGED'; END IF;
 INSERT INTO eshop.cancellation_contracts(order_id,starts_at,lines,evidence,incomplete)
 VALUES(p_order,oc.start_time,'[]','legacy',true) ON CONFLICT (order_id) DO NOTHING;
 INSERT INTO eshop.cancellation_contract_addenda(order_id,version,starts_at,lines,evidence,author)
 VALUES(p_order,v_version+1,p_starts_at,p_lines,btrim(p_evidence),auth.uid());
 RETURN v_version+1;
END $$;

REVOKE ALL ON FUNCTION public.cancellation_active_tickets_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.record_cancellation_contract_addendum(bigint,int,timestamptz,jsonb,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.record_cancellation_contract_addendum(bigint,int,timestamptz,jsonb,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.record_cancellation_external_receipt(
 p_order bigint,p_command_id uuid,p_currency text,p_amount numeric,p_received_at timestamptz,p_evidence text,
 p_transaction bigint DEFAULT NULL
) RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; existing eshop.cancellation_external_receipts; tx eshop.transactions; unit_id bigint; new_id bigint;
BEGIN
 IF auth.uid() IS NULL OR public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 IF p_transaction IS NOT NULL THEN
  SELECT * INTO STRICT tx FROM eshop.transactions WHERE id=p_transaction FOR UPDATE;
  IF public.can_manage_bank_account(tx.bank_account_id) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 IF public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 IF p_command_id IS NULL OR length(btrim(coalesce(p_evidence,''))) NOT BETWEEN 1 AND 1000
   OR p_currency IS NULL OR p_currency NOT IN ('CZK','EUR') OR p_amount IS NULL OR p_amount<=0
   OR p_amount>99999999.99 OR round(p_amount,2)<>p_amount OR p_received_at IS NULL
   OR NOT isfinite(p_received_at) OR p_received_at>now()+interval '5 minutes'
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_EXTERNAL_RECEIPT_INVALID'; END IF;
 SELECT * INTO existing FROM eshop.cancellation_external_receipts WHERE command_id=p_command_id;
 IF existing.command_id IS NOT NULL THEN
  IF existing.order_id<>p_order OR existing.author<>auth.uid() OR existing.evidence<>btrim(p_evidence)
   OR (p_transaction IS NOT NULL AND p_transaction<>existing.transaction_id)
   OR NOT EXISTS(SELECT 1 FROM eshop.transactions t WHERE t.id=existing.transaction_id
       AND t.amount=p_amount AND trim(t.currency)=p_currency AND t.date=p_received_at AT TIME ZONE 'UTC')
  THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_COMMAND_REUSED'; END IF;
  RETURN existing.transaction_id;
 END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT unit INTO STRICT unit_id FROM public.occasions WHERE id=o.occasion;
 IF p_transaction IS NULL THEN
  new_id:=public.write_cash_movement_internal(p_amount,p_currency,unit_id,NULL,p_received_at,
   btrim(p_evidence),NULL,'correction',NULL);
 ELSE
  IF tx.payment_info IS NOT NULL OR tx.amount<>p_amount OR trim(tx.currency)<>p_currency
   OR tx.date IS DISTINCT FROM p_received_at AT TIME ZONE 'UTC'
   OR EXISTS(SELECT 1 FROM eshop.refund_settlements WHERE transaction_id=tx.id)
   OR EXISTS(SELECT 1 FROM eshop.ticket_resale_bank_facts WHERE transaction_id=tx.id)
   OR NOT EXISTS(SELECT 1 FROM eshop.unit_bank_accounts WHERE unit=unit_id AND bank_account=tx.bank_account_id)
  THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_EXTERNAL_RECEIPT_SCOPE_INVALID'; END IF;
  new_id:=tx.id;
 END IF;
 INSERT INTO eshop.cancellation_external_receipts(transaction_id,order_id,command_id,evidence,author)
 VALUES(new_id,p_order,p_command_id,btrim(p_evidence),auth.uid());
 RETURN new_id;
END $$;
REVOKE ALL ON FUNCTION public.record_cancellation_external_receipt(bigint,uuid,text,numeric,timestamptz,text,bigint)
 FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.record_cancellation_external_receipt(bigint,uuid,text,numeric,timestamptz,text,bigint)
 TO authenticated;

-- SOURCE: cancellation_settlement/preview.sql
CREATE OR REPLACE FUNCTION public.cancellation_movements_internal(
 p_order bigint,p_case uuid,p_full boolean,p_allocations jsonb
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; pi eshop.payment_info; m jsonb;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO pi FROM eshop.payment_info WHERE id=o.payment_info;
 WITH ledger AS (
  SELECT x.* FROM public.payment_transaction_movements_bulk_internal(ARRAY(
   SELECT o.payment_info WHERE o.payment_info IS NOT NULL
   UNION SELECT i.payment_info_id FROM eshop.cancellation_payment_instructions i WHERE i.case_id=p_case
  )) x
  UNION ALL
  SELECT t.id,NULL::bigint,t.amount,trim(t.currency),t.date AT TIME ZONE 'UTC',false,false
  FROM eshop.cancellation_external_receipts e JOIN eshop.transactions t ON t.id=e.transaction_id
  WHERE e.order_id=p_order
 ), movements AS (
  SELECT x.*, coalesce(a.assigned,0) assigned,coalesce(a.in_case,0) in_case,
   coalesce((p_allocations->>x.transaction_id::text)::numeric,0) proposed,
   refund.case_id refund_case, collection.case_id collection_case,
   collection.valuation_multiplier
  FROM ledger x
  LEFT JOIN LATERAL (
   SELECT sum(amount) assigned,sum(amount) FILTER(WHERE case_id=p_case) in_case
   FROM eshop.cancellation_movement_allocations WHERE transaction_id=x.transaction_id
  ) a ON true
  LEFT JOIN eshop.refund_settlements settled ON settled.transaction_id=x.transaction_id
  LEFT JOIN eshop.cancellation_refund_links refund ON refund.request_id=settled.request_id
  LEFT JOIN LATERAL (
   SELECT i.case_id,r.confirmed_balance/nullif((i.details->>'amount')::numeric,0) valuation_multiplier
   FROM eshop.cancellation_payment_instructions i JOIN eshop.cancellation_revisions r
     ON r.case_id=i.case_id AND r.revision=i.revision WHERE i.payment_info_id=x.payment_info
  ) collection ON true WHERE NOT x.voided
 ), applied AS (
  SELECT transaction_id,currency,is_refund,abs(amount) original, assigned,proposed,valuation_multiplier,
   refund_case IS NULL AND collection_case IS NULL assignable,
   CASE WHEN refund_case=p_case OR collection_case=p_case THEN abs(amount)
    WHEN p_full THEN abs(amount)-assigned+in_case
    ELSE in_case+proposed END * CASE WHEN amount<0 AND NOT is_refund THEN -1 ELSE 1 END applied
  FROM movements
 )
 SELECT jsonb_build_object(
   'movements',coalesce(jsonb_agg(jsonb_build_object('id',transaction_id,'amount',applied,'currency',currency,
     'kind',CASE WHEN is_refund THEN 'refund' ELSE 'income' END,'valuation',applied*valuation_multiplier) ORDER BY transaction_id)
      FILTER(WHERE applied<>0),'[]'::jsonb),
   'candidates',coalesce(jsonb_agg(jsonb_build_object('id',transaction_id,'available',original-assigned,'currency',currency,
     'kind',CASE WHEN is_refund THEN 'refund' ELSE 'income' END) ORDER BY transaction_id)
      FILTER(WHERE assignable AND original>assigned),'[]'::jsonb),
   'valid',coalesce(bool_and(proposed=0 OR (assignable AND proposed>=0 AND proposed<=original-assigned)),true)
     AND (SELECT count(*) FROM applied WHERE proposed>0)=(SELECT count(*) FROM jsonb_object_keys(p_allocations))
 ) INTO m FROM applied;
 RETURN m||jsonb_build_object('external',coalesce(pi.paid_externally,0),
   'paymentMethod',pi.payment_method,'paymentCurrency',pi.currency_code);
END $$;

CREATE OR REPLACE FUNCTION public.preview_cancellation_internal(p_order bigint,p_input jsonb,p_case uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; policy eshop.cancellation_policies;
 contract eshop.cancellation_contracts; addendum eshop.cancellation_contract_addenda;
 settlement eshop.cancellation_cases; prior eshop.cancellation_revisions;
 active bigint[]; chosen bigint[]; v_full boolean; v_auto boolean; effective timestamptz;
 rules jsonb; lines jsonb; amounts jsonb; money jsonb; pending jsonb; surcharge jsonb;
 allocations jsonb:=coalesce(p_input->'allocations','{}'); v_result jsonb; v_note text;
 adjusted numeric; fee numeric; balance numeric; v_currency text; v_collection_currency text; account eshop.bank_accounts; reason text; v_status text;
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
 v_currency:=rules->>'currency';
 v_collection_currency:=coalesce(rules->>'collectionCurrency',v_currency);
 IF v_currency NOT IN ('CZK','EUR') THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CURRENCY_UNSUPPORTED'; END IF;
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
 v_result:=public.calculate_cancellation_internal(rules,
  coalesce(CASE WHEN prior.confirmed_fee IS NOT NULL AND p_input->'recalculate' IS DISTINCT FROM 'true'
   THEN (prior.calculation->>'startsAt')::timestamptz END,addendum.starts_at,contract.starts_at,oc.start_time),
  effective,reason,chosen,lines,amounts,surcharge,now(),
  CASE WHEN prior.confirmed_fee IS NOT NULL AND p_input->'recalculate' IS DISTINCT FROM 'true' THEN prior.calculation->'fx' END);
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
   AND v_status<>'waiting_rate' THEN
  fee:=prior.confirmed_fee;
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
 IF balance>0 THEN account:=public.cancellation_receiving_account_internal(p_order,v_collection_currency); END IF;
 RETURN v_result||jsonb_build_object(
  'showBreakdown',coalesce(rules->'showBreakdown','false'::jsonb),
  'dueOn',(effective AT TIME ZONE (rules->>'timezone'))::date+
   coalesce((CASE WHEN balance<0 THEN rules->>'refundDueDays' END)::int,(rules->>'dueDays')::int,14),
  'status',v_status,'enabled',policy.id IS NOT NULL,'collectionCurrency',v_collection_currency,
  'collectionAmount',CASE WHEN balance>0 THEN nullif(round(public.cancellation_fx_internal(balance,v_currency,v_collection_currency,
    coalesce((v_result#>>'{fx,rate}')::numeric/(v_result#>>'{fx,units}')::numeric,1)),2),0) END,
  'collectionAccount',account.account_number,'policyId',policy.id,'policyVersion',policy.version,
  'order',p_order,'orderState',o.state,'orderVersion',o.email_payment_version,'case',p_case,
  'revision',coalesce(prior.revision,0)+1,'ticketIds',chosen,'full',v_full,'reason',reason,
  'reasons',coalesce(rules->'reasons','{}'),'effectiveAt',effective,
  'startsAt',coalesce(CASE WHEN prior.confirmed_fee IS NOT NULL AND p_input->'recalculate' IS DISTINCT FROM 'true'
   THEN (prior.calculation->>'startsAt')::timestamptz END,addendum.starts_at,contract.starts_at,oc.start_time),
  'contractVersion',addendum.version,'contractLines',lines,'surcharges',surcharge,
  'automaticAllocation',v_auto,'allocationCandidates',money->'candidates','allocations',allocations,
  'movementFacts',amounts,'confirmedFee',fee,'confirmedBalance',balance,
  'availableRefund',greatest(0,-balance-(v_result->>'pending')::numeric),
  'directionBlocked',coalesce(balance>0 AND (v_result->>'pending')::numeric>0,false),
  'canAdjust',public.can_adjust_cancellation_settlement(p_order),'note',v_note);
END $$;

CREATE OR REPLACE FUNCTION public.preview_cancellation_settlement(p_order bigint,p_input jsonb,p_case uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_preview jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=p_order AND public.can_write_orders(o.occasion)) THEN
  RAISE insufficient_privilege;
 END IF;
 v_preview:=public.preview_cancellation_internal(p_order,p_input,p_case);
 RETURN (v_preview-ARRAY['contractLines','movementFacts'])||jsonb_build_object('fingerprint',
  encode(extensions.digest(v_preview::text,'sha256'),'hex'));
END $$;

CREATE OR REPLACE FUNCTION public.get_cancellation_context(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; result jsonb;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF auth.uid() IS NULL OR o.id IS NULL OR public.can_read_orders(o.occasion) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 SELECT jsonb_build_object('configured',p.id IS NOT NULL,'canCancel',public.can_write_orders(o.occasion),
   'canAdjust',public.can_adjust_cancellation_settlement(p_order),'reasons',coalesce(p.rules->'reasons','{}'),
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

REVOKE ALL ON FUNCTION public.cancellation_movements_internal(bigint,uuid,boolean,jsonb),
 public.preview_cancellation_internal(bigint,jsonb,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.preview_cancellation_settlement(bigint,jsonb,uuid),
 public.get_cancellation_context(bigint) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.preview_cancellation_settlement(bigint,jsonb,uuid),
 public.get_cancellation_context(bigint) TO authenticated;

-- SOURCE: cancellation_settlement/finance.sql
-- Participation payments retain their original facts. The projection removes
-- the part applied to a cancellation case, and restores case-owned debits.
CREATE OR REPLACE FUNCTION public.cancellation_has_pending_allocation_internal(p_payment bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(
  SELECT 1 FROM eshop.orders o JOIN eshop.cancellation_receipt_review r ON r.order_id=o.id
  WHERE o.payment_info=p_payment AND r.reviewed_at IS NULL
 );
$$;
REVOKE ALL ON FUNCTION public.cancellation_has_pending_allocation_internal(bigint)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.cancellation_participation_delta_internal(p_payment bigint)
RETURNS numeric LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN p_payment IS NULL OR NOT EXISTS(
  SELECT 1 FROM eshop.orders o JOIN eshop.cancellation_cases c ON c.order_id=o.id
  WHERE o.payment_info=p_payment
 ) THEN 0 ELSE (
  SELECT coalesce(sum(CASE WHEN m.is_refund THEN abs(m.amount) ELSE 0 END)
   FILTER(WHERE refunds.case_id IS NOT NULL),0)
      -coalesce(sum(CASE WHEN m.is_refund THEN -a.amount ELSE a.amount END),0)
      -coalesce(sum(greatest(0,m.amount-coalesce(a.amount,0)))
        FILTER(WHERE review.transaction_id IS NOT NULL AND NOT m.is_refund),0)
  FROM public.payment_transaction_movements_internal(p_payment) m
  LEFT JOIN LATERAL (
   SELECT sum(amount) amount FROM eshop.cancellation_movement_allocations WHERE transaction_id=m.transaction_id
  ) a ON true
  LEFT JOIN eshop.cancellation_receipt_review review ON review.transaction_id=m.transaction_id AND review.reviewed_at IS NULL
  LEFT JOIN eshop.refund_settlements s ON s.transaction_id=m.transaction_id
  LEFT JOIN eshop.cancellation_refund_links refunds ON refunds.request_id=s.request_id
  WHERE NOT m.voided AND (a.amount IS NOT NULL OR refunds.case_id IS NOT NULL OR review.transaction_id IS NOT NULL)
 ) END;
$$;

CREATE OR REPLACE FUNCTION public.cancellation_case_balance_internal(p_case uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; facts jsonb; target text;
 rate numeric; v_paid numeric; v_returned numeric; reserved numeric; balance numeric; v_unmatched boolean;
 v_source_available numeric; v_source_reserved numeric; v_source_payment bigint;
BEGIN
 SELECT * INTO STRICT c FROM eshop.cancellation_cases WHERE id=p_case;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case ORDER BY revision DESC LIMIT 1;
 target:=r.calculation->>'currency';
 rate:=coalesce((r.calculation#>>'{fx,rate}')::numeric/(r.calculation#>>'{fx,units}')::numeric,1);
 facts:=public.cancellation_movements_internal(c.order_id,c.id,
  coalesce((r.calculation->>'automaticAllocation')::boolean,false),'{}');
 WITH m AS (
  SELECT j->>'kind' kind,coalesce((j->>'valuation')::numeric,public.cancellation_fx_internal((j->>'amount')::numeric,j->>'currency',target,rate)) amount
  FROM jsonb_array_elements(facts->'movements') j
 )
 SELECT round(coalesce(sum(amount) FILTER(WHERE kind='income'),0),2),
  round(coalesce(sum(amount) FILTER(WHERE kind='refund'),0),2)
 INTO v_paid,v_returned FROM m;
 SELECT round(coalesce(sum(public.cancellation_fx_internal(rr.amount,trim(rr.currency),target,rate)),0),2)
 INTO reserved FROM eshop.refund_requests rr LEFT JOIN eshop.cancellation_refund_links l ON l.request_id=rr.id
 WHERE rr.order_id=c.order_id AND (l.case_id=c.id OR l.case_id IS NULL)
 AND rr.status IN ('pending','processing','unknown');
 SELECT payment_info INTO v_source_payment FROM eshop.orders WHERE id=c.order_id;
 SELECT coalesce(sum(CASE WHEN j->>'kind'='refund' THEN -(j->>'amount')::numeric ELSE (j->>'amount')::numeric END),0)
 INTO v_source_available FROM jsonb_array_elements(facts->'movements') j
 JOIN eshop.transactions t ON t.id=(j->>'id')::bigint AND t.payment_info=v_source_payment;
 SELECT coalesce(sum(rr.amount),0) INTO v_source_reserved
 FROM eshop.refund_requests rr LEFT JOIN eshop.cancellation_refund_links link ON link.request_id=rr.id
 WHERE rr.payment_info=v_source_payment AND (link.case_id=c.id OR link.case_id IS NULL)
 AND rr.status IN ('pending','processing','unknown');
 balance:=r.confirmed_fee-v_paid+v_returned;
 v_unmatched:=coalesce(r.calculation->'observedAllocationCandidates',r.calculation->'allocationCandidates')
  IS DISTINCT FROM facts->'candidates';
 RETURN jsonb_build_object('fee',r.confirmed_fee,'balance',balance,'pending',reserved,'paid',v_paid,'returned',v_returned,
  'availableRefund',greatest(0,-balance-reserved),'currency',target,
  'sourceRefundAmount', greatest(0,least(v_source_available-v_source_reserved,trunc(public.cancellation_fx_internal(
   least(greatest(-r.confirmed_balance,0),greatest(0,-balance-reserved)),target,facts->>'paymentCurrency',rate),2))),
  'canRefund',public.can_prepare_order_bank_refund(c.order_id) OR public.can_record_order_cash(c.order_id),
  'needsReview',v_unmatched OR (balance IS DISTINCT FROM r.confirmed_balance AND balance<>0),
  'directionBlocked',coalesce(balance>0 AND reserved>0,false));
END $$;

CREATE OR REPLACE FUNCTION public.check_cancellation_refund_internal(p_order bigint,p_amount numeric,p_input jsonb)
RETURNS eshop.cancellation_revisions LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; v_balance jsonb; v_max numeric;
BEGIN
 IF NOT (p_input ? 'cancellationCase') THEN
  IF EXISTS(SELECT 1 FROM eshop.cancellation_cases WHERE order_id=p_order) THEN
   RAISE EXCEPTION 'CANCELLATION_REFUND_CASE_REQUIRED' USING ERRCODE='PT409';
  END IF;
  RETURN NULL;
 END IF;
 SELECT * INTO STRICT c FROM eshop.cancellation_cases
  WHERE id=(p_input->>'cancellationCase')::uuid AND order_id=p_order;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=c.id ORDER BY revision DESC LIMIT 1;
 IF r.revision IS DISTINCT FROM (p_input->>'cancellationRevision')::int THEN
  RAISE serialization_failure USING MESSAGE='CANCELLATION_PREVIEW_CHANGED';
 END IF;
 v_balance:=public.cancellation_case_balance_internal(c.id);
 -- A change to the obligation requires a reviewed revision. A reservation or
 -- confirmation of an already authorized refund merely reduces what can go out.
 v_max:=(v_balance->>'sourceRefundAmount')::numeric;
 IF r.confirmed_balance IS NULL OR v_max<=0 OR v_balance->'directionBlocked'='true'::jsonb
  OR p_amount>v_max
 THEN RAISE EXCEPTION 'CANCELLATION_REFUND_LIMIT' USING ERRCODE='PT409'; END IF;
 RETURN r;
END $$;

REVOKE ALL ON FUNCTION public.cancellation_participation_delta_internal(bigint),
 public.cancellation_case_balance_internal(uuid),
 public.check_cancellation_refund_internal(bigint,numeric,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.notify_cancellation_payment_review_internal(p_order bigint,p_transaction bigint)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c record;
BEGIN
 FOR c IN SELECT id FROM eshop.cancellation_cases WHERE order_id=p_order AND admission_xid IS NULL LOOP
  IF public.cancellation_case_balance_internal(c.id)->'needsReview'='true'::jsonb THEN
   PERFORM public.notification_center_order_internal(p_order,'payment_problem',
    'cancellation:'||c.id||':transaction:'||p_transaction,NULL,
    jsonb_build_object('reason','cancellation_settlement_needs_review','cancellationCase',c.id));
  END IF;
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.notify_cancellation_payment_review_internal(bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: cancellation_settlement/instructions.sql
CREATE OR REPLACE FUNCTION public.cancellation_receiving_account_internal(p_order bigint,p_currency text)
RETURNS eshop.bank_accounts LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT b.* FROM eshop.orders o JOIN public.forms f ON f.id=o.form
 JOIN public.occasions oc ON oc.id=o.occasion
 JOIN eshop.unit_bank_accounts link ON link.unit=oc.unit JOIN eshop.bank_accounts b ON b.id=link.bank_account
 WHERE o.id=p_order AND b.type IS DISTINCT FROM 'CASH'
  AND (f.bank_account IS NULL OR f.bank_account=b.id)
  AND b.supported_currencies @> ARRAY[p_currency]
  AND public.payment_method_policy_enabled_internal(oc.unit,'bank')
  AND public.payment_reference_scope_enabled_internal(f.id)
  AND EXISTS(SELECT 1 FROM eshop.payment_reference_accounts a JOIN eshop.payment_reference_namespaces n ON n.id=a.namespace_id
             WHERE a.bank_account_id=b.id AND n.allocation_enabled
             AND n.canonical_account=public.try_payment_reference_account_internal(b.account_number))
  AND (p_currency<>'EUR' OR public.is_valid_iban(b.account_number))
 ORDER BY link.priority,b.id LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.issue_cancellation_payment_internal(p_case uuid,p_revision int)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; o eshop.orders; account eshop.bank_accounts;
 v_currency text; v_payment bigint; v_symbol bigint; v_reference text; v_creditor text; v_details jsonb; v_amount numeric; v_rate numeric;
BEGIN
 SELECT * INTO STRICT c FROM eshop.cancellation_cases WHERE id=p_case;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case AND revision=p_revision;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=c.order_id;
 IF coalesce(r.confirmed_balance,0)<=0 OR r.calculation->'directionBlocked'='true'::jsonb THEN RETURN NULL; END IF;
 v_currency:=coalesce(r.calculation->>'collectionCurrency',r.calculation->>'currency');
 v_rate:=coalesce((r.calculation#>>'{fx,rate}')::numeric/(r.calculation#>>'{fx,units}')::numeric,1);
 v_amount:=round(public.cancellation_fx_internal(r.confirmed_balance,r.calculation->>'currency',v_currency,v_rate),2);
 IF v_amount<=0 THEN RETURN NULL; END IF;
 account:=public.cancellation_receiving_account_internal(o.id,v_currency);
 IF account.id IS NULL THEN RETURN NULL; END IF;
 v_creditor:=nullif(btrim(account.creditor_name),'');
 IF v_creditor IS NULL THEN
  SELECT left(trim(regexp_replace(org.title,'[[:space:][:cntrl:]]+',' ','g')),70) INTO v_creditor
  FROM public.occasions oc JOIN public.organizations org ON org.id=oc.organization WHERE oc.id=o.occasion;
 END IF;
 IF v_currency='EUR' AND (v_creditor IS NULL OR length(v_creditor) NOT BETWEEN 1 AND 70) THEN RETURN NULL; END IF;
 INSERT INTO eshop.payment_info(amount,currency_code,bank_account,payment_method,created_at)
 VALUES(v_amount,v_currency,account.id,'bank',now()) RETURNING id INTO v_payment;
 -- Register scope before invoking the single account-scoped reference allocator.
 INSERT INTO eshop.cancellation_payment_instructions(case_id,revision,payment_info_id,details)
 VALUES(p_case,p_revision,v_payment,'{}');
 v_symbol:=public.reserve_order_payment_reference_internal(v_payment,o.form);
 IF v_currency='EUR' THEN v_reference:=public.generate_creditor_reference(v_symbol); END IF;
 UPDATE eshop.payment_info SET variable_symbol=v_symbol,creditor_reference=v_reference WHERE id=v_payment;
 v_details:=jsonb_build_object('amount',v_amount,'currency',v_currency,'dueOn',r.calculation->>'dueOn',
   'account',account.account_number,'creditor',v_creditor,'variableSymbol',v_symbol,'creditorReference',v_reference);
 UPDATE eshop.cancellation_payment_instructions SET details=v_details WHERE case_id=p_case AND revision=p_revision;
 RETURN v_details;
END $$;

REVOKE ALL ON FUNCTION public.cancellation_receiving_account_internal(bigint,text),
 public.issue_cancellation_payment_internal(uuid,int) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: cancellation_settlement/commands.sql
-- Only a private command may stage an admission change. Bind it to the
-- transaction and exact stored selection so legacy and bulk RPCs cannot bypass it.
CREATE OR REPLACE FUNCTION public.assert_cancellation_settlement_internal(p_order bigint,p_tickets bigint[])
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM eshop.cancellation_contracts WHERE order_id=p_order AND policy_id IS NOT NULL)
   AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_cases c
     WHERE c.order_id=p_order AND c.admission_xid=pg_current_xact_id_if_assigned()
       AND c.tickets=p_tickets)
 THEN RAISE EXCEPTION 'CANCELLATION_SETTLEMENT_PREVIEW_REQUIRED' USING ERRCODE='PT409'; END IF;
END $$;

CREATE OR REPLACE FUNCTION public.enqueue_cancellation_settlement_internal(p_case uuid,p_revision int,p_resend uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; o eshop.orders; oc public.occasions;
 v_payment jsonb; v_snapshot jsonb; v_recipient text;
BEGIN
 SELECT * INTO STRICT c FROM eshop.cancellation_cases WHERE id=p_case;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case AND revision=p_revision;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=c.order_id;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 SELECT details INTO v_payment FROM eshop.cancellation_payment_instructions WHERE case_id=p_case AND revision=p_revision;
 v_recipient:=public.normalize_order_email_contact(o.data->>'email');
 IF v_recipient IS NULL OR position('@' in v_recipient)=0 THEN RETURN '{"state":"skipped","reason":"no_recipient"}'; END IF;
 v_snapshot:=jsonb_build_object('caseId',p_case,'revision',p_revision,'full',r.calculation->'full',
  'ticketCount',cardinality(c.tickets),'currency',r.calculation->>'currency','balance',r.confirmed_balance,
  'fee',r.confirmed_fee,'paid',r.calculation->'paid','returned',r.calculation->'returned',
  'priceSummary',r.calculation->'prices','basis',r.calculation->'basis',
  'showBreakdown',r.calculation->'showBreakdown',
  'dueOn',r.calculation->>'dueOn','payment',v_payment,'collectionAmount',r.calculation->'collectionAmount',
  'collectionCurrency',r.calculation->'collectionCurrency','directionBlocked',r.calculation->'directionBlocked',
  'pending',r.calculation->'pending','originalPrice',r.calculation->'originalPrice','originalCurrency',o.currency_code);
 RETURN public.enqueue_email('order_storno',jsonb_build_object('organization',oc.organization,'occasion',oc.id,'unit',oc.unit),
  v_recipient,jsonb_build_object('order_id',o.id,'cancellationSettlement',v_snapshot),
  'settlement:'||p_case||':'||p_revision||coalesce(':resend:'||p_resend,''),'TICKET_ORDER_STORNO',
  now(),NULL,o.id,o.email_payment_version);
END $$;

CREATE OR REPLACE FUNCTION public.confirm_cancellation_settlement(
 p_order bigint,p_input jsonb,p_fingerprint text,p_command_id uuid,p_case uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; v_case_id uuid:=coalesce(p_case,p_command_id); preview jsonb; saved eshop.cancellation_revisions;
 request jsonb; response jsonb; notice jsonb; v_tickets bigint[]; v_revision int; instruction jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND public.can_write_orders(occasion)) THEN
  RAISE insufficient_privilege;
 END IF;
 IF p_command_id IS NULL OR p_fingerprint IS NULL THEN RAISE invalid_parameter_value; END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 IF NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND public.can_write_orders(occasion)) THEN RAISE insufficient_privilege; END IF;
 IF (p_case IS NOT NULL OR p_input ?| ARRAY['fee','balance','allocations','surcharges','allocationConfirmed'])
  AND public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 request:=jsonb_build_object('order',p_order,'case',p_case,'preview',p_fingerprint,'input',p_input);
 SELECT * INTO saved FROM eshop.cancellation_revisions WHERE command_id=p_command_id;
 IF saved.command_id IS NOT NULL THEN
  IF saved.command_payload IS DISTINCT FROM request OR saved.author IS DISTINCT FROM auth.uid()
  THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_COMMAND_REUSED'; END IF;
  RETURN saved.receipt||jsonb_build_object('replayed',true);
 END IF;

 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 preview:=public.preview_cancellation_internal(p_order,p_input,p_case);
 IF encode(extensions.digest(preview::text,'sha256'),'hex') IS DISTINCT FROM p_fingerprint THEN
  RAISE serialization_failure USING MESSAGE='CANCELLATION_PREVIEW_CHANGED';
 END IF;
 IF preview->>'status'<>'calculated' AND p_input->'defer' IS DISTINCT FROM 'true'::jsonb THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_DEFER_CONFIRMATION_REQUIRED'; END IF;
 IF preview->>'status'='calculated' AND preview#>>'{fx,mode}'='fallback'
   AND p_input->'acceptFallback' IS DISTINCT FROM 'true'::jsonb
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_FALLBACK_CONFIRMATION_REQUIRED'; END IF;
 IF p_case IS NULL AND p_input->'defer'='true'::jsonb AND preview->>'status'='calculated' THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_DEFER_REQUIRES_REVIEW';
 END IF;

 v_tickets:=ARRAY(SELECT value::bigint FROM jsonb_array_elements_text(preview->'ticketIds'));
 IF p_case IS NULL THEN
  IF EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE ticket=ANY(v_tickets) AND "order"<>p_order) THEN
   RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_TICKET_SCOPE_CHANGED';
  END IF;
  INSERT INTO eshop.cancellation_cases(id,order_id,policy_id,tickets,requested_at,effective_at,reason,recorded_by,admission_xid)
  VALUES(v_case_id,p_order,(preview->>'policyId')::bigint,v_tickets,now(),(preview->>'effectiveAt')::timestamptz,
    preview->>'reason',auth.uid(),pg_current_xact_id());
 ELSE
  -- Same order lock also fences preparation and sending of the replaced notice.
  IF EXISTS(SELECT 1 FROM public.email_messages m WHERE m.order_id=o.id
    AND m.data#>>'{cancellationSettlement,caseId}'=v_case_id::text AND m.workflow_state IN ('sending','unknown')) THEN
   RAISE serialization_failure USING MESSAGE='CANCELLATION_EMAIL_OUTCOME_UNKNOWN';
  END IF;
  UPDATE public.email_messages SET workflow_state='cancelled',last_error='settlement_revised',lease_token=NULL,lease_until=NULL
  WHERE order_id=o.id AND data#>>'{cancellationSettlement,caseId}'=v_case_id::text
    AND workflow_state IN ('pending','preparing','retry_wait','blocked');
 END IF;

 INSERT INTO eshop.cancellation_movement_allocations(case_id,transaction_id,amount,author,evidence)
 SELECT v_case_id,key::bigint,value::numeric,auth.uid(),p_input->>'allocationEvidence'
 FROM jsonb_each_text(preview->'allocations')
 ON CONFLICT ON CONSTRAINT cancellation_movement_allocations_pkey DO UPDATE
  SET amount=eshop.cancellation_movement_allocations.amount+EXCLUDED.amount,
      evidence=EXCLUDED.evidence,author=EXCLUDED.author;

 IF p_input->'allocationConfirmed'='true' THEN
  UPDATE eshop.cancellation_receipt_review SET reviewed_by=auth.uid(),reviewed_at=clock_timestamp()
  WHERE order_id=p_order AND reviewed_at IS NULL;
 ELSIF p_case IS NULL AND preview->'full'='false' AND preview->>'status'='review_allocation' THEN
  INSERT INTO eshop.cancellation_receipt_review(transaction_id,order_id)
  SELECT t.id,p_order FROM jsonb_array_elements(preview->'allocationCandidates') info
  JOIN eshop.transactions t ON t.id=(info->>'id')::bigint
  WHERE info->>'kind'='income' AND t.amount>0 AND t.payment_info=o.payment_info
  ON CONFLICT(transaction_id) DO NOTHING;
 END IF;

 IF p_case IS NULL THEN
  IF preview->'full'='true'::jsonb THEN
   response:=public.storno_order_client_sync_v1(p_order,p_command_id);
  ELSE
   response:=public.storno_tickets_client_sync_v1(v_tickets,p_command_id);
  END IF;
  IF EXISTS(SELECT 1 FROM eshop.tickets WHERE id=ANY(v_tickets) AND state IS DISTINCT FROM 'storno')
     OR (preview->'full'='true'::jsonb AND (SELECT state FROM eshop.orders WHERE id=p_order)<>'storno')
  THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_ADMISSION_CHANGED'; END IF;
  UPDATE eshop.cancellation_cases SET admission_xid=NULL WHERE id=v_case_id;
  DELETE FROM eshop.cancellation_review_drafts WHERE order_id=p_order;
 ELSIF (preview->'allocations'<>'{}' OR p_input->'allocationConfirmed'='true') AND o.state<>'storno' THEN
  PERFORM public.reconcile_order_payment_internal_v1(p_order,'payment_fact');
 END IF;

 v_revision:=(preview->>'revision')::int;
 INSERT INTO eshop.cancellation_revisions(case_id,revision,command_id,command_payload,author,calculation,confirmed_fee,
  confirmed_balance,note,fallback_accepted)
 VALUES(v_case_id,v_revision,p_command_id,request,auth.uid(),preview||jsonb_build_object('originalPrice',coalesce(
   (SELECT (r.calculation->>'originalPrice')::numeric FROM eshop.cancellation_revisions r
    WHERE r.case_id=v_case_id ORDER BY r.revision LIMIT 1),o.price),
   'observedAllocationCandidates',public.cancellation_movements_internal(p_order,v_case_id,
     (preview->>'automaticAllocation')::boolean,'{}')->'candidates'),
   (preview->>'confirmedFee')::numeric,(preview->>'confirmedBalance')::numeric,preview->>'note',
   coalesce(p_input->'acceptFallback'='true',false));
 instruction:=public.issue_cancellation_payment_internal(v_case_id,v_revision);
  UPDATE public.notification_center_events e SET status='resolved'
 FROM public.occasions oc WHERE oc.id=o.occasion AND e.organization=oc.organization AND e.occasion=oc.id
  AND e.kind='payment_problem' AND e.data->>'cancellationCase'=v_case_id::text AND e.status<>'resolved';
 notice:=public.enqueue_cancellation_settlement_internal(v_case_id,v_revision);
 PERFORM public.wake_email_worker();
 response:=coalesce(response,'{}')||jsonb_build_object('caseId',v_case_id,'revision',v_revision,'payment',instruction,
   'balance',preview->'confirmedBalance','email',notice);
 UPDATE eshop.cancellation_revisions SET receipt=response WHERE case_id=v_case_id AND revision=v_revision;
 RETURN response;
END $$;

CREATE OR REPLACE FUNCTION public.resend_cancellation_settlement(p_order bigint,p_case uuid,p_revision int,p_request uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE result jsonb;
BEGIN
 IF auth.uid() IS NULL OR p_request IS NULL
  OR NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND public.can_write_orders(occasion)) THEN RAISE insufficient_privilege; END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 IF NOT EXISTS(SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=p_order AND c.id=p_case)
  OR NOT EXISTS(SELECT 1 FROM eshop.cancellation_revisions WHERE case_id=p_case GROUP BY case_id HAVING max(revision)=p_revision)
  OR EXISTS(SELECT 1 FROM public.email_messages WHERE order_id=p_order
      AND data#>>'{cancellationSettlement,caseId}'=p_case::text AND workflow_state IN ('sending','unknown'))
 THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_EMAIL_UNAVAILABLE'; END IF;
 result:=public.enqueue_cancellation_settlement_internal(p_case,p_revision,p_request);
 PERFORM public.wake_email_worker();
 RETURN result;
END $$;

REVOKE ALL ON FUNCTION public.assert_cancellation_settlement_internal(bigint,bigint[]),
  public.enqueue_cancellation_settlement_internal(uuid,int,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.confirm_cancellation_settlement(bigint,jsonb,text,uuid,uuid),
 public.resend_cancellation_settlement(bigint,uuid,int,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.confirm_cancellation_settlement(bigint,jsonb,text,uuid,uuid),
 public.resend_cancellation_settlement(bigint,uuid,int,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.save_cancellation_review(p_order bigint,p_input jsonb,p_fingerprint text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE preview jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND public.can_write_orders(occasion)) THEN
  RAISE insufficient_privilege;
 END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 IF NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND public.can_write_orders(occasion)) THEN
  RAISE insufficient_privilege;
 END IF;
 IF p_input ?| ARRAY['fee','balance','allocations','surcharges','allocationConfirmed'] AND public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN
  RAISE insufficient_privilege;
 END IF;
 preview:=public.preview_cancellation_internal(p_order,p_input);
 IF encode(extensions.digest(preview::text,'sha256'),'hex') IS DISTINCT FROM p_fingerprint THEN
  RAISE serialization_failure USING MESSAGE='CANCELLATION_PREVIEW_CHANGED'; END IF;
 INSERT INTO eshop.cancellation_review_drafts(order_id,input,fingerprint,assigned_to)
 VALUES(p_order,p_input,p_fingerprint,auth.uid())
 ON CONFLICT(order_id) DO UPDATE SET input=excluded.input,fingerprint=excluded.fingerprint,
  updated_at=clock_timestamp(),assigned_to=excluded.assigned_to;
END $$;

REVOKE ALL ON FUNCTION public.save_cancellation_review(bigint,jsonb,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.save_cancellation_review(bigint,jsonb,text) TO authenticated;

-- SOURCE: eshop/finalize_ticket_order.sql
CREATE OR REPLACE FUNCTION public.finalize_ticket_order_internal_v1(p_target_order bigint,input_data JSONB,p_offer boolean DEFAULT false)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, extensions
AS $$
<<checkout>>
DECLARE
    result JSONB;
    admission_detail text;
    selected_payment_options jsonb;
    order_id BIGINT;
    assigned_order_symbol TEXT;
    assigned_order_sequence BIGINT;
    allocation_attempt INTEGER;
    ticket_data JSONB;
    spot_data RECORD;
    spot_id BIGINT;
    spot_product RECORD;
    now TIMESTAMPTZ := NOW();
    calculated_price NUMERIC(10,2) := 0;
    spot_secret UUID;
    product_id BIGINT;
    ordered_count BIGINT;
    used_spots JSONB := '[]'::JSONB;
    occasion_id BIGINT;
    organization_id BIGINT;
    unit_id BIGINT;
    occasion_title TEXT;
    occasion_features JSONB;
    account_number TEXT;
    account_number_human_readable TEXT;
    creditor_name TEXT;
    generated_creditor_reference TEXT;
    ticket_details JSONB := '[]'::JSONB;
    product_data RECORD;
    ticket_id BIGINT;
    order_product_ticket_id BIGINT;
    v_ticket_symbol TEXT;
    ticket_products JSONB := '[]'::JSONB;
    payment_info_id BIGINT;
    generated_variable_symbol BIGINT;
    bank_account_id BIGINT;
    form_key UUID;
    deadline TIMESTAMPTZ;
    form_deadline_duration BIGINT;
    form_data JSONB;
    currency_code TEXT;
    first_currency_code TEXT := NULL;
    field_item JSONB;
    products_array BIGINT[] := '{}';
    form_id BIGINT;
    form_blueprint BIGINT;
    selected_spots BIGINT[];
    field_type TEXT;
    key_val RECORD;
    order_data JSONB;
    order_note TEXT;
    ticket_note TEXT;
    v_room_sex text;
    reply_to TEXT;
    is_open_val BOOLEAN;
    is_editor BOOLEAN;
    v_product_deposit NUMERIC;
    v_total_deposit NUMERIC := 0;
    v_payment_method text;
    v_payment_instructions jsonb;
    v_provider_payment jsonb;
    v_payment_policy jsonb;
    v_discount jsonb;
    v_contribution jsonb;
    v_contribution_subtotal numeric;
BEGIN
    PERFORM public.lock_blueprint_scope_internal(ARRAY[(SELECT occasion FROM public.forms WHERE key=(input_data->>'form')::uuid)]);
    PERFORM public.check_occasion_writable((SELECT occasion FROM public.forms WHERE key=(input_data->>'form')::uuid));
    -- Wrap the entirelogic in a subtransaction block
    BEGIN
        PERFORM public.check_blueprint_selection_units_internal(ARRAY(SELECT (t->>'spot')::bigint FROM jsonb_array_elements(coalesce(input_data->'ticket','[]')) t WHERE t->>'spot' IS NOT NULL));
        -- Validate input_data and extract form key and email
        IF input_data IS NULL OR input_data->'form' IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1001, 'message', 'Missing form key in input data')::TEXT;
        END IF;

        IF input_data ?| ARRAY['order_symbol','orderSymbol','order_sequence','orderSequence']
            OR COALESCE(input_data->'data', '{}'::jsonb) ?| ARRAY['order_symbol','orderSymbol','order_sequence','orderSequence'] THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1001, 'message', 'Order symbol is server assigned')::TEXT;
        END IF;

        IF jsonb_typeof(input_data->'ticket') = 'array' AND
            jsonb_array_length(input_data->'ticket') > public.ticket_order_limit() THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1023,
                'message', 'Maximum number of tickets per order exceeded',
                'limit', public.ticket_order_limit())::TEXT;
        END IF;

        form_key := (input_data->>'form')::UUID;
        PERFORM public.payment_policy_fence_internal(oc.organization) FROM public.forms f
          JOIN public.occasions oc ON oc.id=f.occasion WHERE f.key=form_key;
        SELECT id, occasion, bank_account, deadline_duration_seconds, data, is_open, blueprint
        INTO form_id, occasion_id, bank_account_id, form_deadline_duration, form_data, is_open_val, form_blueprint
        FROM public.forms
        WHERE key = form_key FOR UPDATE;

        now:=clock_timestamp();
        IF occasion_id IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1003, 'message', 'Form is not linked to any occasion')::TEXT;
        END IF;


        -- The order payload captures the effective tone for its confirmation email.
        form_data := public.get_effective_form_data(form_id);

        is_editor := public.can_write_orders(occasion_id);

        -- Fetch organization, unit, and occasion title from the occasion
        SELECT organization, unit, title, features
        INTO organization_id, unit_id, occasion_title, occasion_features
        FROM public.occasions
        WHERE id = occasion_id;

        IF organization_id IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1005, 'message', 'No organization found for the occasion')::TEXT;
        END IF;

        IF unit_id IS NULL THEN RAISE EXCEPTION 'PAYMENT_POLICY_SCOPE_MISMATCH'; END IF;
        PERFORM public.resolve_payment_method_policy_internal(organization_id,unit_id);

        -- Never accept a buyer-supplied pricing snapshot.
        input_data:=input_data-'contribution';
        v_contribution:=public.form_contribution_internal(form_id,input_data->'fields');
        IF input_data ? 'fields' THEN
            DECLARE
                valid_fields JSONB := '[]'::JSONB;
                elem JSONB;
                field_key TEXT;
            BEGIN
                FOR elem IN SELECT * FROM jsonb_array_elements(input_data->'fields')
                LOOP
                    field_key := (SELECT key FROM jsonb_object_keys(elem) AS key);

                    IF field_key IS NULL THEN
                        CONTINUE;
                    END IF;

                    -- Validate the field against the form_fields table
                    SELECT ff.type INTO field_type
                    FROM public.form_fields ff
                    WHERE ff.id = field_key::BIGINT AND ff.form = form_id AND ff.is_hidden = false;

                    IF FOUND THEN
                        valid_fields := valid_fields || elem;

                        IF field_type IN ('email', 'name', 'surname', 'phone', 'note') THEN
                            input_data := jsonb_set(input_data, ARRAY[field_type], elem->field_key, true);
                        END IF;
                    END IF;
                END LOOP;

                input_data := jsonb_set(input_data, '{fields}', valid_fields);
            END;
        END IF;

        IF input_data->>'email' IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1002, 'message', 'Missing email in input data')::TEXT;
        END IF;

        input_data:=jsonb_set(input_data,'{ticket}',public.normalize_form_ticket_answers_internal(form_id,input_data->'ticket'));

        SELECT id,order_symbol,order_sequence INTO order_id,assigned_order_symbol,assigned_order_sequence
        FROM eshop.orders WHERE id=p_target_order AND form=form_id FOR UPDATE;
        IF order_id IS NULL OR EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE "order"=order_id AND (NOT p_offer OR product IS NOT NULL)) THEN
          RAISE EXCEPTION 'Invalid finalization target'; END IF;
        IF NOT p_offer AND (SELECT participant_capacity IS NOT NULL FROM public.forms WHERE id=form_id)
           AND jsonb_array_length(input_data->'ticket') >
           (public.get_form_capacity_snapshot_internal(form_id)->>'remainingPublic')::bigint THEN
          RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','FORM_CAPACITY_EXCEEDED',
            'capacity',public.get_form_capacity_snapshot_internal(form_id))::text; END IF;
        PERFORM public.lock_ticket_order_products_internal(order_id,input_data);
        SELECT coalesce(array_agg((t->>'spot')::bigint),'{}') INTO selected_spots
        FROM jsonb_array_elements(input_data->'ticket') t WHERE t->>'spot' IS NOT NULL;
        IF cardinality(selected_spots)<>(SELECT count(DISTINCT id) FROM unnest(selected_spots) id) THEN
          RAISE EXCEPTION '%',jsonb_build_object('code',1007,'message','Duplicate spot')::text; END IF;
        -- Admission locks product/inventory parents before any seat row. The
        -- occasion scope is acquired by every caller before form/order parents.
        PERFORM 1 FROM eshop.spots WHERE id=ANY(selected_spots) ORDER BY id FOR UPDATE;
        now:=clock_timestamp();
        IF NOT is_editor AND NOT p_offer THEN
            IF is_open_val IS NOT TRUE THEN
                 RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1021, 'message', 'Form is closed')::TEXT;
            END IF;

            -- Check for start_time and end_time constraints only if not editor
            IF COALESCE(form_data->'schedule'->>'start_time', form_data->>'start_time') IS NOT NULL THEN
                IF now < (COALESCE(form_data->'schedule'->>'start_time', form_data->>'start_time'))::TIMESTAMPTZ THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1019, 'message', 'Form is not yet open')::TEXT;
                END IF;
            END IF;

            IF COALESCE(form_data->'schedule'->>'end_time', form_data->>'end_time') IS NOT NULL THEN
                IF now > (COALESCE(form_data->'schedule'->>'end_time', form_data->>'end_time'))::TIMESTAMPTZ THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1020, 'message', 'Form is closed')::TEXT;
                END IF;
            END IF;
        END IF;

        UPDATE eshop.orders SET state='ordered' WHERE id=order_id;

        PERFORM public.validate_waitlist_answers_internal(form_id,input_data,input_data->'ticket',false);
        -- Identity is explicit: offers reuse the waiting ticket; checkout creates it.
        FOR ticket_data IN SELECT * FROM jsonb_array_elements(input_data->'ticket') LOOP
            SELECT value->>'note' INTO ticket_note FROM jsonb_array_elements(coalesce(ticket_data->'fields','[]'))
              WHERE value ? 'note' LIMIT 1;
            v_ticket_symbol := generate_ticket_symbol(organization_id, occasion_id);
            IF p_offer THEN
              ticket_id:=(ticket_data->>'ticketId')::bigint;
              UPDATE eshop.tickets t SET state='ordered',ticket_symbol=v_ticket_symbol,
                note=ticket_note,data=public.extract_ticket_answers_internal(form_id,ticket_data),updated_at=now
              WHERE t.id=ticket_id AND t.state='waitlisted' AND t.ticket_symbol IS NULL
                AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=t.id AND x."order"=order_id AND x.product IS NULL)
                AND EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots x WHERE x.ticket_id=t.id AND x.outcome='accepted');
              IF NOT FOUND THEN RAISE EXCEPTION 'Invalid waiting ticket finalization'; END IF;
              DELETE FROM eshop.order_product_ticket WHERE "order"=order_id AND ticket=ticket_id AND product IS NULL;
            ELSE
              IF ticket_data ? 'ticketId' THEN RAISE EXCEPTION 'Ticket identity is server assigned'; END IF;
              INSERT INTO eshop.tickets (state,occasion,ticket_symbol,note,data,created_at,updated_at)
              VALUES('ordered',occasion_id,v_ticket_symbol,ticket_note,public.extract_ticket_answers_internal(form_id,ticket_data),now,now) RETURNING id INTO ticket_id;
            END IF;
            result:=public.materialize_ticket_products_internal_v1(order_id,form_id,ticket_id,ticket_data,(input_data->>'secret')::uuid);
            IF EXISTS (
                SELECT 1 FROM eshop.order_product_ticket opt
                JOIN eshop.product_inventory_contexts pic ON pic.product = opt.product
                JOIN public.inventory_contexts c ON c.id = pic.inventory_context
                WHERE opt.ticket = ticket_id AND opt."order" = order_id
                  AND pic.quantity > 0 AND public.room_rules_apply_to_pool_internal(c.inventory_pool)
            ) THEN
                v_room_sex := public.room_ticket_answer_internal(form_id, ticket_data);
                IF v_room_sex IS NULL THEN
                    RAISE object_not_in_prerequisite_state USING MESSAGE = jsonb_build_object(
                        'code', 1017, 'errorCode', 'ROOM_SEX_REQUIRED')::text;
                END IF;
                INSERT INTO eshop.ticket_room_preferences(ticket, sex) VALUES (ticket_id, v_room_sex)
                ON CONFLICT (ticket) DO UPDATE SET sex = excluded.sex;
            END IF;
            -- An application can have no catalog items. Keep its person linked
            -- to the order for capacity, cancellation and order history.
            IF v_contribution IS NOT NULL AND result->'products'='[]'::jsonb THEN
              INSERT INTO eshop.order_product_ticket("order",ticket,product) VALUES(order_id,ticket_id,NULL);
            END IF;
            IF first_currency_code IS NULL THEN first_currency_code:=result->>'currency_code';
            ELSIF first_currency_code IS DISTINCT FROM result->>'currency_code'
              AND (v_contribution IS NULL OR result->>'currency_code' IS NOT NULL) THEN
              RAISE EXCEPTION '%',jsonb_build_object('code',1014,'message','Products in the order must have the same currency',
                'expected_currency',first_currency_code,'actual_currency',result->>'currency_code')::text;
            END IF;
            calculated_price:=calculated_price+(result->>'price')::numeric;
            v_total_deposit:=v_total_deposit+(result->>'deposit')::numeric;
            IF result->>'spot' IS NOT NULL THEN used_spots:=used_spots||jsonb_build_array((result->>'spot')::bigint); END IF;
            ticket_details:=ticket_details||jsonb_build_object('id',ticket_id,'ticket_symbol',v_ticket_symbol,
              'note',ticket_note,'products',result->'products');
        END LOOP;

        v_contribution_subtotal:=calculated_price;
        IF input_data ? 'discount' THEN
          v_discount:=public.apply_order_discount_internal(order_id,input_data,ticket_details);
          calculated_price:=(v_discount->>'price')::numeric;
          ticket_details:=v_discount->'tickets';
        END IF;

        IF v_contribution IS NOT NULL THEN
          first_currency_code:=coalesce(first_currency_code,'CZK');
          IF first_currency_code='CZK' AND mod((v_contribution->>'amount')::numeric,1)<>0 THEN
            RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','CONTRIBUTION_WHOLE_CZK',
              'fieldId',v_contribution->'fieldId','message','CZK contributions must be whole korunas')::text;
          END IF;
          PERFORM public.validate_contribution_selection_internal(v_contribution,v_contribution_subtotal,first_currency_code);
          v_contribution:=v_contribution||jsonb_build_object('currency',first_currency_code);
          calculated_price:=calculated_price+(v_contribution->>'amount')::numeric;
          input_data:=input_data||jsonb_build_object('contribution',v_contribution);
        END IF;

        -- Persist the same canonical placement snapshot in the order and its creation history.
        ticket_details := public.order_tickets_with_seating_internal(order_id, ticket_details);
        order_data := public.strip_payment_sources_internal(input_data) - ARRAY['ticket','discount','discount_command_id','form_revision'] || JSONB_BUILD_OBJECT('tickets', ticket_details);

        IF v_discount IS NOT NULL THEN order_data:=order_data||jsonb_build_object('discount',v_discount->'discount'); END IF;

        v_payment_method:=input_data->>'payment_method';
        IF v_payment_method IS NULL THEN
          IF calculated_price=0 THEN
            -- Released no-money registration rows retain their bank-shaped storage
            -- identity only. No bank service, account, reference or action is issued.
            v_payment_method:=CASE WHEN form_data#>'{payments,cashEnabled}'='true'::jsonb THEN 'cash' ELSE 'bank' END;
          ELSE
            selected_payment_options:=public.form_payment_availability_internal(form_id)->'available';
            IF jsonb_array_length(selected_payment_options)<>1 THEN RAISE EXCEPTION 'PAYMENT_METHOD_REQUIRED'; END IF;
            v_payment_method:=selected_payment_options->>0;
          END IF;
        END IF;
        IF NOT public.payment_method_registered_internal(v_payment_method) THEN RAISE EXCEPTION 'PAYMENT_METHOD_INVALID'; END IF;
        -- Selection exclusivity applies to free orders too; repricing must retain
        -- a method that the form actually offered. Online readiness and recipient
        -- changes remain owned by the provider's locked initialization below.
        IF coalesce(form_data#>'{payments,cashEnabled}'='true'::jsonb,false)
             IS DISTINCT FROM (v_payment_method='cash') THEN
          RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
        v_payment_policy:=public.resolve_form_payment_policy_internal(form_id,v_payment_method);
        PERFORM public.check_payment_client_capabilities_internal(v_payment_policy,v_payment_method,input_data->'client_capabilities');
        IF calculated_price>0 AND NOT public.payment_method_is_online_internal(v_payment_method)
          AND NOT (public.form_payment_availability_internal(form_id)->'available' ? v_payment_method) THEN
          RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
        IF v_payment_method='cash' THEN v_total_deposit:=0; END IF;
        IF calculated_price=0 THEN
          IF public.payment_method_is_online_internal(v_payment_method) THEN
            IF public.payment_provider_connection_internal(form_data->'payments',v_payment_method) IS NULL THEN RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
            -- A selected hosted method still needs no provider identity for a
            -- no-money registration. Reuse the bounded released storage shape.
            v_payment_method:='bank';
          END IF;
          bank_account_id:=NULL;
          INSERT INTO eshop.payment_info(amount,currency_code,created_at,payment_method) VALUES(0,first_currency_code,now,v_payment_method) RETURNING id INTO payment_info_id;
        ELSE
          v_provider_payment:=public.payment_provider_call_internal(v_payment_method,'initialize_payment',jsonb_build_object(
            'formId',form_id,'input',input_data,'amount',calculated_price,'currency',first_currency_code,'deposit',v_total_deposit,'createdAt',now));
          payment_info_id:=(v_provider_payment->>'paymentInfoId')::bigint;
          IF payment_info_id IS NULL OR NOT EXISTS(SELECT 1 FROM eshop.payment_info provider_payment
            WHERE provider_payment.id=payment_info_id AND provider_payment.payment_method=v_payment_method
              AND provider_payment.amount=calculated_price AND provider_payment.currency_code=first_currency_code) THEN
            RAISE EXCEPTION 'PAYMENT_PROVIDER_PREPARATION_INVALID'; END IF;
          bank_account_id:=NULL;
        END IF;

        -- The locked connector first validates its original recipient identity,
        -- preserving the released stale-recipient rejection. Full configuration
        -- validation still runs before the order/attempt commits; failure rolls
        -- back the local preparation and never dispatches a remote request.
        PERFORM public.validate_form_payment_configuration_internal(form_id);

        UPDATE eshop.payment_info SET data=coalesce(data,'{}')||jsonb_build_object('no_money_registration',calculated_price=0,'payment_policy',v_payment_policy-'durationSeconds') WHERE id=payment_info_id;
        PERFORM public.notification_center_prepared_invalidate_order(order_id);
        -- persist all of the non‐state fields
        UPDATE eshop.orders
        SET
          price         = calculated_price,
          currency_code = first_currency_code,
          payment_info  = payment_info_id,
          data          = order_data,
          updated_at    = now
        WHERE id = order_id;

        v_payment_instructions:=public.ensure_order_payment_instructions_internal(order_id);
        bank_account_id:=(v_payment_instructions->>'bank_account')::bigint;
        generated_variable_symbol:=(v_payment_instructions->>'variable_symbol')::bigint;
        generated_creditor_reference:=v_payment_instructions->>'creditor_reference';
        account_number:=v_payment_instructions->>'account_number';
        account_number_human_readable:=v_payment_instructions->>'account_number_human_readable';
        creditor_name:=v_payment_instructions->>'creditor_name';

        -- Apply inventory allocations. This will raise an overbooking error if spots are unavailable.
        PERFORM apply_allocations(order_id);

        -- Always mark as 'ordered' initially to satisfy state requirements
        IF calculated_price = 0 THEN
          PERFORM update_order_and_tickets_to_paid(order_id);
        ELSE
          UPDATE eshop.orders
          SET state      = 'ordered'
          WHERE id = order_id;

          IF public.payment_method_is_online_internal(v_payment_method) THEN
              v_provider_payment:=public.payment_provider_call_internal(v_payment_method,'create_attempt',jsonb_build_object('orderId',order_id));
              deadline:=(v_provider_payment->>'expiresAt')::timestamptz;
              IF deadline IS NULL THEN RAISE EXCEPTION 'PAYMENT_PROVIDER_DEADLINE_INVALID'; END IF;
          ELSIF v_payment_policy->>'mode'='custom' THEN
              deadline:=now+make_interval(secs=>(v_payment_policy->>'durationSeconds')::bigint);
              UPDATE eshop.payment_info SET deadline=checkout.deadline WHERE id=payment_info_id;
              PERFORM public.queue_payment_reminders_internal(occasion_id,payment_info_id);
          END IF;
        END IF;

        -- Check via Unified Helper if order is already paid (e.g. price is 0)
        PERFORM public.recalculate_order_payment_status(order_id);

        -- Queue deposit reminder if deposit exists and deadline is days-based (not "on site")
        IF v_total_deposit > 0 AND v_payment_policy->>'mode'<>'none' THEN
            DECLARE
                v_occ_start_time TIMESTAMPTZ;
                v_deposit_deadline_days INT;
                v_deposit_deadline TEXT;
                v_deposit_deadline_ts TIMESTAMPTZ;
                v_deposit_feature JSONB;
            BEGIN
                -- Read occasion start_time
                SELECT start_time INTO v_occ_start_time
                FROM public.occasions WHERE id = occasion_id;

                -- Get deposit feature config from features JSONB
                SELECT elem INTO v_deposit_feature
                FROM jsonb_array_elements(occasion_features) elem
                WHERE elem->>'code' = 'deposit';

                v_deposit_deadline_days := (v_deposit_feature->>'deposit_deadline_days')::int;
                v_deposit_deadline := v_deposit_feature->>'deposit_deadline';

                -- Store deposit deadline on payment_info and queue reminder
                IF v_deposit_deadline IS DISTINCT FROM 'on_site' AND v_deposit_deadline_days IS NOT NULL THEN
                    v_deposit_deadline_ts := v_occ_start_time - make_interval(days => v_deposit_deadline_days);

                    -- Store the calculated deposit deadline on the payment_info record
                    UPDATE eshop.payment_info
                    SET deposit_deadline = v_deposit_deadline_ts
                    WHERE id = payment_info_id;

                    -- One queue boundary resolves form and occasion reminder settings.
                    PERFORM public.queue_payment_reminders_internal(occasion_id,payment_info_id);
                END IF;
                -- Note: if deposit_deadline = 'on_site', deposit_deadline stays NULL → means "Na místě"
            END;
        END IF;

        -- Log the order to orders_history with details
        INSERT INTO eshop.orders_history (created_at, data, "order", state, price, currency_code)
        VALUES (
            now,
            JSONB_BUILD_OBJECT('input_data', jsonb_set(input_data-ARRAY['discount','discount_command_id'],'{ticket}',public.without_product_customization_internal(input_data->'ticket')), 'discount',v_discount->'discount', 'tickets', ticket_details,'payment_policy',v_payment_policy-'durationSeconds'),
            order_id,
            'ordered',
            calculated_price,
            first_currency_code
        );

        PERFORM public.capture_cancellation_contract_internal(order_id,now);

        UPDATE public.forms SET capacity_revision=capacity_revision+1 WHERE id=form_id;
        -- Get the reply-to email for the order
        reply_to := get_reply_to_email_for_order(order_id);

        -- Check features and auto-import users if enabled
        PERFORM public.process_occasion_auto_import(occasion_id);

        -- Prepare the success response JSON
        result := JSONB_BUILD_OBJECT(
            'code', 200,
            'payment',public.customer_order_payment_internal(order_id),
            'order', JSONB_BUILD_OBJECT(
                'id', order_id,
                'order_symbol', assigned_order_symbol,
                'data', order_data,
                'form', JSONB_BUILD_OBJECT(
                    'id', form_id,
                    'data', form_data
                ),
                'payment_info', JSONB_BUILD_OBJECT(
                    'id', payment_info_id,
                    'payment_method',v_payment_method,
                    'data',jsonb_build_object('payment_policy',v_payment_policy-'durationSeconds'),
                    'variable_symbol', generated_variable_symbol,
                    'creditor_reference', generated_creditor_reference,
                    'creditor_name', creditor_name,
                    'amount', calculated_price,
                    'deposit_amount', NULLIF(v_total_deposit, 0),
                    'deposit_deadline', (SELECT deposit_deadline FROM eshop.payment_info WHERE id = payment_info_id),
                    'deadline', deadline,
                    'account_number', account_number,
                    'account_number_human_readable', account_number_human_readable,
                    'currency_code', first_currency_code
                ),
                'occasion', JSONB_BUILD_OBJECT(
                    'id', occasion_id,
                    'organization', organization_id,
                    'unit', unit_id,
                    'title', occasion_title,
                    'features', occasion_features,
                    'data', (SELECT data FROM public.occasions WHERE id = occasion_id)
                ),
                'reply_to', reply_to
            )
        );

        IF v_discount IS NOT NULL THEN result:=result||jsonb_build_object('paymentPreparationPolicy','leased_keep_pending'); END IF;

    EXCEPTION WHEN SQLSTATE 'PT429' THEN
        -- Keep admission failures recognizable through checkout and waitlist
        -- receipts. This block has already rolled back payment and seat writes.
        GET STACKED DIAGNOSTICS admission_detail = PG_EXCEPTION_DETAIL;
        RAISE LOG 'checkout_admission_limited %', jsonb_build_object(
            'ruleKey',admission_detail::jsonb->'ruleKey',
            'retryAfterSeconds',admission_detail::jsonb->'retryAfterSeconds');
        result := jsonb_build_object('code',429,'errorCode','ABUSE_LIMIT_EXCEEDED',
            'message','Capacity is temporarily limited. Try again later.',
            'retryAfterSeconds',admission_detail::jsonb->'retryAfterSeconds',
            'needsPolicyChange',admission_detail::jsonb->'needsPolicyChange');
    WHEN OTHERS THEN
        IF SQLERRM='DISCOUNT_INVALID' THEN RETURN jsonb_build_object('code',400,'errorCode','DISCOUNT_INVALID'); END IF;
        -- In case of any error, the inner block is rolled back and we capture the error message.
        result := CASE
            WHEN SQLERRM = 'STRIPE_RECIPIENT_CHANGED' THEN
                JSONB_BUILD_OBJECT('code',409,'errorCode','STRIPE_RECIPIENT_CHANGED',
                    'message','The payment recipient changed. Review the current form.')
            WHEN left(SQLERRM, 1) = '{' THEN SQLERRM::JSONB
            ELSE JSONB_BUILD_OBJECT('code', 1013, 'message', SQLERRM)
        END;
    END;

    PERFORM public.notification_center_order_capacity_internal(order_id);
    RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.finalize_ticket_order_internal_v1(bigint,jsonb,boolean) FROM PUBLIC,anon,authenticated;

-- SOURCE: eshop_orders/update_order_and_tickets_to_storno.sql
CREATE OR REPLACE FUNCTION public.cancel_order_domain_internal_v1(order_id BIGINT,p_notify boolean)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
    ticket_ids BIGINT[];
    updated_order_data jsonb;
    v_order eshop.orders;
    v_occasion public.occasions;
    v_notice jsonb;
BEGIN
    PERFORM public.lock_blueprint_scope_internal(ARRAY[(SELECT occasion FROM eshop.orders WHERE id=order_id)]);
    PERFORM public.lock_order_capacity_scope_internal(ARRAY[order_id]);
    SELECT * INTO v_order FROM eshop.orders WHERE id=order_id FOR UPDATE;
    IF v_order.id IS NULL THEN RAISE EXCEPTION 'Order not found'; END IF;
    IF v_order.state='storno' THEN RETURN; END IF;
    IF NOT (p_notify IS FALSE AND EXISTS(SELECT 1 FROM public.email_messages m
     WHERE m.order_id=v_order.id AND m.data->>'fakturoid_pending'='true' AND m.last_error='fakturoid_aborted')) THEN
      PERFORM public.assert_cancellation_settlement_internal(order_id,public.cancellation_active_tickets_internal(order_id));
    END IF;
    PERFORM public.check_order_is_mutable(order_id);
    -- Card finances and admission are resolved by provider facts and the
    -- audited refund decision, never by resetting an order's original price.
    IF EXISTS(SELECT 1 FROM eshop.payment_info pi
      WHERE pi.id=v_order.payment_info AND public.payment_method_is_online_internal(pi.payment_method)) THEN
        RAISE EXCEPTION 'STRIPE_USE_REFUND_ADMISSION_DECISION';
    END IF;
    PERFORM public.cancel_order_email_intents(order_id);
    -- Retrieve all ticket ids associated with the order
    SELECT ARRAY_AGG(t.id) INTO ticket_ids
    FROM eshop.tickets t
    JOIN eshop.order_product_ticket opt ON opt.ticket = t.id
    WHERE opt."order" = order_id;

    -- Check if the order exists and has associated tickets
    IF ticket_ids IS NULL THEN
        -- This is not an error, just an order with no tickets yet.
        -- But we can still storno the order itself.
        RAISE NOTICE 'No tickets found for order %, proceeding to storno order shell.', order_id;
    END IF;

    -- Call the helper to storno all tickets and their relations
    -- The helper function gracefully handles an empty/NULL array
    PERFORM internal_storno_tickets_221(ticket_ids);

    -- Set the order state to 'storno', price to 0, and update the data field
    UPDATE eshop.orders
    SET state = 'storno',
        price = 0,
        data = COALESCE(data, '{}'::jsonb) || jsonb_build_object('tickets', '[]'::jsonb),
        updated_at = NOW()
    WHERE id = order_id
    RETURNING data INTO updated_order_data;
    PERFORM public.notification_center_order_state_internal(order_id);

    -- Finish the original email recovery task in the same cancellation transaction.
    -- Keep provider messages and delivery history intact.
    UPDATE public.notification_center_events e SET status='recovered'
    FROM public.email_messages m
    WHERE m.order_id=v_order.id AND m.occasion=v_order.occasion
      AND m.message_kind<>'order_storno' AND e.organization=m.organization
      AND e.kind='email_problem' AND e.source_key='email:'||m.message_id;


    -- Save the change to orders_history by inserting the updated order row
    INSERT INTO eshop.orders_history (
        "order",
        state,
        price,
        data,
        created_at
    )
    VALUES (
        order_id,
        'storno',
        0,
        updated_order_data,
        NOW()
    );

    -- The full transition owns the durable automatic commitment for every caller.
    SELECT * INTO v_occasion FROM public.occasions WHERE id=v_order.occasion;
    IF p_notify AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_cases c
      WHERE c.order_id=v_order.id AND c.admission_xid=pg_current_xact_id_if_assigned())
      AND position('@' in v_order.data->>'email')>0
      AND length(v_order.data->>'email')<=320 THEN
      v_notice:=public.enqueue_order_email('TICKET_ORDER_STORNO',
        jsonb_build_object('order_id',order_id),v_occasion.organization,
        v_occasion.id,v_occasion.unit);
    END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.cancel_order_domain_internal_v1(bigint,boolean)
 FROM PUBLIC,anon,authenticated,service_role;
-- Compatibility for trusted SQL callers; domain logic exists only above.
CREATE OR REPLACE FUNCTION public.update_order_and_tickets_to_storno_221(order_id bigint)
RETURNS void LANGUAGE sql SET search_path=public,extensions AS $$
 SELECT public.cancel_order_domain_internal_v1(order_id,true);
$$;
REVOKE ALL ON FUNCTION public.update_order_and_tickets_to_storno_221(bigint)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_orders/storno_tickets_bulk.sql
CREATE OR REPLACE FUNCTION public.cancel_ticket_selection_domain_internal(p_ticket_ids BIGINT[], p_send_email BOOLEAN DEFAULT TRUE)
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, extensions
AS $$
DECLARE
    v_order_id BIGINT;
    v_occasion_id BIGINT;
    v_tickets_in_order BIGINT[];
    v_tickets_to_cancel_in_order BIGINT[];
    v_remaining_count INT;
    v_ticket_id_to_remove BIGINT;
    v_original_data JSONB;
    v_updated_tickets_json JSONB;
    v_ticket_elem JSONB;
    v_product_elem JSONB;
    v_removed_price NUMERIC(10, 2);
    v_current_price NUMERIC(10, 2);
BEGIN
    PERFORM public.lock_blueprint_scope_internal(ARRAY(SELECT DISTINCT occasion FROM eshop.tickets WHERE id=ANY(p_ticket_ids)));
    PERFORM public.check_blueprint_selection_units_internal(ARRAY(SELECT s.id FROM eshop.spots s JOIN eshop.order_product_ticket opt ON opt.id=s.order_product_ticket WHERE opt.ticket=ANY(p_ticket_ids)));
    PERFORM public.lock_order_capacity_scope_internal(ARRAY(SELECT DISTINCT "order" FROM eshop.order_product_ticket WHERE ticket=ANY(p_ticket_ids)));
    -- 1. Identify all unique orders involved in this batch AND their occasion
    -- We need the occasion ID to perform the security check
    FOR v_order_id, v_occasion_id IN
        SELECT DISTINCT o.id, o.occasion
        FROM eshop.tickets t
        JOIN eshop.order_product_ticket opt ON t.id = opt.ticket
        JOIN eshop.orders o ON opt."order" = o.id
        WHERE t.id = ANY(p_ticket_ids)
        ORDER BY o.id
    LOOP
        -- Repeated selected tickets in an otherwise active order are a no-op.
        IF NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket opt JOIN eshop.tickets t ON t.id=opt.ticket
          WHERE opt."order"=v_order_id AND t.id=ANY(p_ticket_ids) AND t.state IS DISTINCT FROM 'storno') THEN
          CONTINUE;
        END IF;
        PERFORM public.check_order_is_mutable(v_order_id);
        IF EXISTS(SELECT 1 FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info WHERE o.id=v_order_id AND public.payment_method_is_online_internal(pi.payment_method)) THEN
            RAISE EXCEPTION 'STRIPE_USE_REFUND_ADMISSION_DECISION'; END IF;

        -- Serialize cancellations on the same order before counting survivors.
        PERFORM 1 FROM eshop.orders WHERE id = v_order_id FOR UPDATE;

        -- 3. Get all active tickets currently in this order
        SELECT ARRAY_AGG(t.id)
        INTO v_tickets_in_order
        FROM eshop.tickets t
        JOIN eshop.order_product_ticket opt ON t.id = opt.ticket
        WHERE opt."order" = v_order_id
        AND (t.state IS NULL OR t.state != 'storno');

        -- 4. Get intersection: Tickets in this order that we want to cancel
        SELECT ARRAY_AGG(id)
        INTO v_tickets_to_cancel_in_order
        FROM UNNEST(v_tickets_in_order) AS id
        WHERE id = ANY(p_ticket_ids);

        -- A replay or a selection containing only cancelled tickets has no effect.
        IF coalesce(cardinality(v_tickets_to_cancel_in_order), 0) = 0 THEN
            CONTINUE;
        END IF;

        PERFORM public.assert_cancellation_settlement_internal(v_order_id,
          ARRAY(SELECT DISTINCT x FROM unnest(v_tickets_to_cancel_in_order) x ORDER BY x));

        -- 5. Calculate how many would remain
        v_remaining_count := array_length(v_tickets_in_order, 1) - array_length(v_tickets_to_cancel_in_order, 1);

        -- -----------------------------------------------------
        -- SCENARIO A: Full Order Cancellation
        -- -----------------------------------------------------
        IF v_remaining_count <= 0 THEN
            -- Helper function to cancel the entire order
            PERFORM public.cancel_order_domain_internal_v1(v_order_id,p_send_email);

        -- -----------------------------------------------------
        -- SCENARIO B: Partial Cancellation (Modify Order)
        -- -----------------------------------------------------
        ELSE
            -- 1. Mark specific tickets as storno in DB
            PERFORM internal_storno_tickets_221(v_tickets_to_cancel_in_order);

            -- 2. Fetch Order Data
            SELECT data, price INTO v_original_data, v_current_price
            FROM eshop.orders WHERE id = v_order_id;

            v_updated_tickets_json := '[]'::JSONB;
            v_removed_price := 0;

            -- 3. Rebuild JSON data, filtering out cancelled tickets and summing price to remove
            FOR v_ticket_elem IN SELECT * FROM jsonb_array_elements(v_original_data->'tickets')
            LOOP
                v_ticket_id_to_remove := (v_ticket_elem->>'id')::BIGINT;

                -- If this ticket is one of the ones being cancelled
                IF v_ticket_id_to_remove = ANY(v_tickets_to_cancel_in_order) THEN
                    -- Sum up price to deduct
                    FOR v_product_elem IN SELECT * FROM jsonb_array_elements(v_ticket_elem->'products')
                    LOOP
                        v_removed_price := v_removed_price + COALESCE((v_product_elem->>'price')::NUMERIC, 0);
                    END LOOP;
                ELSE
                    -- Keep this ticket in the new JSON
                    v_updated_tickets_json := v_updated_tickets_json || v_ticket_elem;
                END IF;
            END LOOP;

            -- Fence unsent snapshots of the previous ticket set, and keep the
            -- payment amount aligned with the new order total.
            PERFORM public.cancel_order_email_intents(v_order_id);
            UPDATE eshop.payment_info SET amount=GREATEST(0, COALESCE(v_current_price,0)-v_removed_price),
              deposit_amount=CASE WHEN deposit_amount IS NOT NULL AND EXISTS(
                  SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=v_order_id AND c.admission_xid=pg_current_xact_id_if_assigned())
                THEN greatest(0,deposit_amount-coalesce((SELECT sum((p#>>'{data,deposit,amount}')::numeric)
                  FROM jsonb_array_elements(v_original_data->'tickets') t
                  CROSS JOIN LATERAL jsonb_array_elements(t->'products') p
                  WHERE (t->>'id')::bigint=ANY(v_tickets_to_cancel_in_order)),0))
                ELSE deposit_amount END
            WHERE id=(SELECT payment_info FROM eshop.orders WHERE id=v_order_id);

            -- 4. Update Order (Data & Price)
            UPDATE eshop.orders
            SET
                data = v_original_data || JSONB_BUILD_OBJECT('tickets', v_updated_tickets_json),
                price = GREATEST(0, COALESCE(v_current_price, 0) - v_removed_price),
                email_payment_version = email_payment_version + 1,
                updated_at = NOW()
            WHERE id = v_order_id;

            IF EXISTS(SELECT 1 FROM eshop.cancellation_cases c
             WHERE c.order_id=v_order_id AND c.admission_xid=pg_current_xact_id_if_assigned()) THEN
                PERFORM public.reconcile_order_payment_internal_v1(v_order_id,'payment_fact');
            END IF;
            -- Refresh only this order's existing reminder schedule for its new amount.
            PERFORM public.set_payment_deadline(pi.id,pi.deadline)
            FROM eshop.payment_info pi JOIN eshop.orders o ON o.payment_info=pi.id
            WHERE o.id=v_order_id AND o.state='ordered' AND pi.deadline IS NOT NULL;

            -- Existing delivery policy prepares the surviving tickets if their
            -- paid order has not finished sending yet; sent orders stay untouched.
            PERFORM public.enqueue_paid_order_tickets(v_order_id);

            -- 5. Insert ONE history record for this modification
            INSERT INTO eshop.orders_history (
                "order",
                data,
                state,
                price,
                created_at
            )
            VALUES (
                v_order_id,
                v_original_data || JSONB_BUILD_OBJECT('tickets', v_updated_tickets_json),
                (SELECT state FROM eshop.orders WHERE id=v_order_id),
                GREATEST(0, COALESCE(v_current_price, 0) - v_removed_price),
                NOW()
            );
        END IF;
    END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_ticket_selection_domain_internal(bigint[],boolean) FROM PUBLIC, anon, authenticated,service_role;

CREATE OR REPLACE FUNCTION public.storno_tickets_bulk_internal_v1(p_ticket_ids bigint[],p_send_email boolean DEFAULT true)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.lock_blueprint_scope_internal(ARRAY(SELECT DISTINCT occasion FROM eshop.tickets WHERE id=ANY(p_ticket_ids)));
 PERFORM public.lock_order_capacity_scope_internal(ARRAY(SELECT DISTINCT "order" FROM eshop.order_product_ticket WHERE ticket=ANY(p_ticket_ids)));
 IF EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.orders o ON o.id=x."order"
   WHERE x.ticket=ANY(p_ticket_ids) AND public.can_write_orders(o.occasion) IS NOT TRUE) THEN
  RAISE insufficient_privilege USING MESSAGE='order editor required'; END IF;
 PERFORM public.cancel_ticket_selection_domain_internal(p_ticket_ids,p_send_email);
END $$;
REVOKE ALL ON FUNCTION public.storno_tickets_bulk_internal_v1(bigint[],boolean) FROM PUBLIC,anon,authenticated;

-- SOURCE: eshop_payment_references/allocation.sql
CREATE OR REPLACE FUNCTION public.reserve_payment_reference_internal(
 p_payment bigint,p_form bigint,p_source text,p_policy jsonb,p_payload_sha256 text)
RETURNS bigint LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE pi eshop.payment_info; account text; ns eshop.payment_reference_namespaces; previous eshop.payment_reference_reservations;
 phase text; mode text:=p_policy->>'mode'; value bigint; floor bigint; cursor bigint; digits integer; preferred integer; maximum integer; attempt integer;
 high bigint; normalized jsonb;
BEGIN
 SELECT s.phase INTO phase FROM eshop.payment_reference_scopes s JOIN public.occasions o ON o.organization=s.organization_id
 JOIN public.forms f ON f.occasion=o.id WHERE f.id=p_form;
 IF phase IS DISTINCT FROM 'active' THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_SCOPE_NOT_ACTIVE'; END IF;
 PERFORM public.check_occasion_writable((SELECT occasion FROM public.forms WHERE id=p_form));
 IF p_source IS NULL OR length(p_source) NOT BETWEEN 1 AND 255 OR p_payload_sha256 IS NULL OR p_payload_sha256 !~ '^[a-f0-9]{64}$'
 OR p_policy IS NULL OR jsonb_typeof(p_policy)<>'object' THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_POLICY_INVALID'; END IF;
 IF mode='exact' THEN
  IF (p_policy-'mode'-'value')<>'{}'::jsonb OR jsonb_typeof(p_policy->'value') IS DISTINCT FROM 'string' OR coalesce(p_policy->>'value','') !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_POLICY_INVALID'; END IF;
  value:=(p_policy->>'value')::bigint;
  IF value=0 THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_POLICY_INVALID'; END IF;
  normalized:=jsonb_build_object('mode',mode,'value',value::text);
 ELSIF mode='sequence' THEN
  IF (p_policy-'mode'-'from')<>'{}'::jsonb OR jsonb_typeof(p_policy->'from') IS DISTINCT FROM 'string' OR coalesce(p_policy->>'from','') !~ '^[0-9]{1,10}$'
   OR (p_policy->>'from')::bigint<1 THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_POLICY_INVALID'; END IF;
  normalized:=jsonb_build_object('mode',mode,'from',((p_policy->>'from')::bigint)::text);
 ELSIF mode='random' THEN
  IF (p_policy-'mode'-'preferred_digits'-'max_digits')<>'{}'::jsonb OR jsonb_typeof(p_policy->'preferred_digits') IS DISTINCT FROM 'number'
   OR (p_policy ? 'max_digits' AND jsonb_typeof(p_policy->'max_digits') IS DISTINCT FROM 'number')
   OR coalesce(p_policy->>'preferred_digits','') !~ '^[0-9]{1,2}$' OR coalesce(p_policy->>'max_digits','10') !~ '^[0-9]{1,2}$' THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_POLICY_INVALID'; END IF;
  digits:=(p_policy->>'preferred_digits')::integer;maximum:=coalesce((p_policy->>'max_digits')::integer,10);
  IF digits NOT BETWEEN 1 AND 10 OR maximum NOT BETWEEN digits AND 10 THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_POLICY_INVALID'; END IF;
  normalized:=jsonb_build_object('mode',mode,'preferred_digits',digits,'max_digits',maximum);
 ELSE RAISE EXCEPTION 'PAYMENT_REFERENCE_POLICY_INVALID'; END IF;
 -- Same lock order as the finalizer: form, namespace, then new payment. The
 -- namespace lock serializes aliases and separate forms inside this database.
 PERFORM 1 FROM public.forms WHERE id=p_form FOR UPDATE;
 SELECT * INTO STRICT pi FROM eshop.payment_info WHERE id=p_payment;
 IF pi.amount<=0 OR NOT (
  EXISTS(SELECT 1 FROM eshop.orders WHERE payment_info=p_payment AND form=p_form)
  OR EXISTS(SELECT 1 FROM eshop.cancellation_payment_instructions i
   JOIN eshop.cancellation_cases c ON c.id=i.case_id JOIN eshop.orders o ON o.id=c.order_id
   WHERE i.payment_info_id=p_payment AND o.form=p_form)
 ) THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_PAYMENT_SCOPE_INVALID'; END IF;
 SELECT n.* INTO ns FROM eshop.payment_reference_namespaces n JOIN eshop.payment_reference_accounts a ON a.namespace_id=n.id
 WHERE a.bank_account_id=pi.bank_account FOR UPDATE OF n;
 IF ns.id IS NULL THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_ACCOUNT_NOT_ENROLLED'; END IF;
 SELECT public.canonical_payment_reference_account_internal(b.account_number) INTO account FROM eshop.bank_accounts b WHERE b.id=pi.bank_account AND b.type IS DISTINCT FROM 'CASH';
 IF account IS DISTINCT FROM ns.canonical_account THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_ACCOUNT_IDENTITY_IMMUTABLE'; END IF;
 SELECT * INTO previous FROM eshop.payment_reference_reservations WHERE namespace_id=ns.id AND source_ref=p_source;
 IF previous.id IS NOT NULL THEN
  IF previous.payload_sha256<>p_payload_sha256 OR previous.policy<>normalized OR previous.original_payment_info_id IS DISTINCT FROM p_payment THEN
   RAISE EXCEPTION 'PAYMENT_REFERENCE_SOURCE_CONFLICT'; END IF;
  RETURN previous.variable_symbol;
 END IF;
 IF NOT ns.allocation_enabled THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_REGISTRY_LOCKED'; END IF;
 IF mode='sequence' THEN
  SELECT greatest(coalesce(max(p.variable_symbol),0),coalesce((SELECT high_water FROM eshop.payment_reference_form_watermarks WHERE form_id=p_form),0)) INTO high
   FROM eshop.orders o JOIN eshop.payment_info p ON p.id=o.payment_info WHERE o.form=p_form;
  SELECT high_water INTO cursor FROM eshop.payment_reference_sequences WHERE namespace_id=ns.id AND form_id=p_form;
  floor:=greatest((normalized->>'from')::bigint,high+1,coalesce(cursor+1,1));
  IF floor>9999999999 THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_SEQUENCE_EXHAUSTED'; END IF;
  IF NOT EXISTS(SELECT 1 FROM eshop.payment_reference_reservations WHERE namespace_id=ns.id AND variable_symbol=floor) THEN value:=floor;
  ELSE
   SELECT r.variable_symbol+1 INTO value FROM eshop.payment_reference_reservations r
    WHERE r.namespace_id=ns.id AND r.variable_symbol>=floor AND r.variable_symbol<9999999999
    AND NOT EXISTS(SELECT 1 FROM eshop.payment_reference_reservations used WHERE used.namespace_id=ns.id AND used.variable_symbol=r.variable_symbol+1)
    ORDER BY r.variable_symbol LIMIT 1;
  END IF;
  IF value IS NULL THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_SEQUENCE_EXHAUSTED'; END IF;
 ELSIF mode='random' THEN
  preferred:=digits;
  <<find_random>>
  FOR digits IN preferred..maximum LOOP
   FOR attempt IN 1..16 LOOP
    value:=public.random_payment_reference_digits_internal(digits);
    EXIT find_random WHEN NOT EXISTS(SELECT 1 FROM eshop.payment_reference_reservations WHERE namespace_id=ns.id AND variable_symbol=value);
    value:=NULL;
   END LOOP;
  END LOOP;
  IF value IS NULL THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_RETRY_REQUIRED'; END IF;
 END IF;
 IF EXISTS(SELECT 1 FROM eshop.payment_reference_reservations WHERE namespace_id=ns.id AND variable_symbol=value) THEN RAISE EXCEPTION 'PAYMENT_REFERENCE_CONFLICT'; END IF;
 INSERT INTO eshop.payment_reference_reservations(namespace_id,variable_symbol,source_ref,policy,payload_sha256,payment_info_id,original_payment_info_id,form_id)
 VALUES(ns.id,value,p_source,normalized,p_payload_sha256,p_payment,p_payment,p_form);
 IF mode='sequence' THEN
  INSERT INTO eshop.payment_reference_sequences(namespace_id,form_id,high_water) VALUES(ns.id,p_form,value)
  ON CONFLICT(namespace_id,form_id) DO UPDATE SET high_water=greatest(eshop.payment_reference_sequences.high_water,excluded.high_water);
 END IF;
 INSERT INTO eshop.payment_reference_form_watermarks(form_id,high_water) VALUES(p_form,value)
 ON CONFLICT(form_id) DO UPDATE SET high_water=greatest(eshop.payment_reference_form_watermarks.high_water,excluded.high_water);
 RETURN value;
END $$;

-- SOURCE: emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.email_intent_valid(p_message public.email_messages) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_order eshop.orders; v_pi eshop.payment_info; v_occ public.occasions; v_form public.forms; v_feature jsonb; v_deposit jsonb; v_template_epoch bigint; template_audit jsonb; bank_enabled boolean;
BEGIN
 IF p_message.message_kind='webmail_unread_digest' THEN
  PERFORM public.require_service_role();
  RETURN public.webmail_digest_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='webmail' THEN
  PERFORM public.require_service_role();
  RETURN public.webmail_intent_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='newsletter' THEN
  PERFORM public.require_service_role();
  RETURN public.newsletter_intent_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='buyer_notice' THEN
  PERFORM public.require_service_role();
  RETURN public.buyer_email_intent_valid_internal(p_message,clock_timestamp());
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='MEASUREMENT_APPROVAL_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM analytics.unit_measurement_request q JOIN public.units u ON u.id=q.unit
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE q.unit=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND q.revision=coalesce((p_message.data->>'request_revision')::integer,1)
    AND public.unit_measurement_approval_internal(u.id)->'approved'='false'::jsonb
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 -- Messages queued by older releases expire without notifying anyone.
 IF p_message.message_kind='custom' AND p_message.code='META_CAPI_APPROVAL_REQUEST' THEN
  RETURN false;
 END IF;
 IF p_message.message_kind='admin_notification_digest' THEN
  RETURN p_message.recipient IS NOT DISTINCT FROM public.get_user_delivery_email(p_message.recipient_user)
   AND coalesce(jsonb_array_length(public.notification_center_email_context_internal(p_message.notification_dispatch_id,p_message.recipient_user)->'items'),0)>0;
 END IF;

 PERFORM public.require_service_role();
 IF public.is_demo_occasion(p_message.occasion) THEN RETURN false; END IF;
 IF p_message.expires_at<=now() THEN RETURN false; END IF;
 IF p_message.message_kind='sign_in' AND EXISTS(SELECT 1 FROM public.occasion_users ou
   WHERE ou.occasion=p_message.occasion AND ou."user"=p_message.recipient_user AND (ou.is_editor OR ou.is_editor_view OR ou.is_manager)) THEN
  RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_INVITATION' THEN
  RETURN EXISTS(SELECT 1 FROM public.access_invitations i WHERE i.message_id=p_message.message_id
   AND i.accepted_at IS NULL AND public.access_invitation_valid_internal_v1(i)
   AND i.email=p_message.recipient AND i.occasion IS NOT DISTINCT FROM p_message.occasion AND i.unit=p_message.unit AND i.organization=p_message.organization);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_ACCESS_NOTICE' THEN
  RETURN public.can_manage_member_access_as_actor_internal_v1(p_message.producer_actor,
   CASE WHEN p_message.occasion IS NULL THEN 'unit' ELSE 'occasion' END,coalesce(p_message.occasion,p_message.unit))
   AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
   AND CASE WHEN p_message.occasion IS NULL THEN EXISTS(SELECT 1 FROM public.unit_users WHERE unit=p_message.unit AND "user"=p_message.recipient_user)
    ELSE EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=p_message.occasion AND "user"=p_message.recipient_user) END;
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND p.status='pending'
    AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_APPROVED' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organizations o ON o.id=u.organization
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND o.data->'UNIT_VERIFICATION_APPROVAL_EMAIL'='true'::jsonb
    AND p.status='verified' AND p.reviewed_organization_id=u.organization AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
    AND ((p.reviewed_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.organization_users ou
     WHERE ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin))
    OR (p.submitted_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.unit_users uu
     WHERE uu.unit=u.id AND uu."user"=p_message.recipient_user AND uu.is_manager))));
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_confirmation' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_opened' THEN
  RETURN public.sale_opening_intent_valid_internal(p_message);
 END IF;
 IF p_message.order_id IS NULL THEN
  IF p_message.recipient_user IS NOT NULL AND p_message.message_kind<>'deletion_complete' THEN
   IF p_message.message_kind<>'gotrue' AND public.get_user_delivery_email(p_message.recipient_user) IS DISTINCT FROM p_message.recipient THEN RETURN false; END IF;
   IF p_message.data ? 'sign_in_code_version' AND NOT EXISTS(SELECT 1 FROM public.sign_in_codes WHERE user_id=p_message.recipient_user AND version::text=p_message.data->>'sign_in_code_version' AND expires_at>now() AND consumed_at IS NULL AND attempts<5) THEN RETURN false; END IF;
   IF p_message.data ? 'password_version' AND NOT EXISTS(SELECT 1 FROM auth.users WHERE id=p_message.recipient_user AND encode(extensions.digest(encrypted_password,'sha256'),'hex')=p_message.data->>'password_version') THEN RETURN false; END IF;
   IF p_message.data ? 'reset_hash' AND NOT EXISTS(SELECT 1 FROM public.user_reset_token WHERE "user"=p_message.recipient_user AND encode(extensions.digest(token::text,'sha256'),'hex')=p_message.data->>'reset_hash') THEN RETURN false; END IF;
  END IF;
  IF p_message.data ? 'deletion_request' AND NOT EXISTS(SELECT 1 FROM public.account_deletion_requests WHERE id=(p_message.data->>'deletion_request')::uuid AND status IN ('email_pending','email_sent') AND expires_at>now()) THEN RETURN false; END IF;
  IF p_message.data ? 'google_attempt' AND NOT EXISTS(SELECT 1 FROM public.external_login_attempts WHERE id=(p_message.data->>'google_attempt')::uuid AND mailbox_hash=p_message.data->>'mailbox_hash' AND expires_at>now() AND NOT mailbox_verified) THEN RETURN false; END IF;
  RETURN true;
 END IF;
 SELECT * INTO v_order FROM eshop.orders WHERE id=p_message.order_id;
 IF v_order.id IS NULL OR v_order.occasion<>p_message.occasion THEN RETURN false; END IF;
 IF p_message.data->>'repair_payment_fingerprint' IS NOT NULL AND p_message.data->>'repair_payment_fingerprint' IS DISTINCT FROM public.order_email_payment_fingerprint(v_order.id) THEN RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN
  RETURN v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.order_overview_sources s JOIN eshop.waitlist_capabilities c USING(token_hash)
   WHERE s.command_id=(p_message.data->>'order_overview_command')::uuid AND c.kind='order_view'
   AND c.order_id=v_order.id AND c.form_id=v_order.form AND c.organization_id=p_message.organization
   AND c.revoked_at IS NULL AND c.expires_at>now() AND s.expires_at=c.expires_at);
 END IF;
 IF p_message.message_kind='waitlist_confirmation' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='waitlist_offer' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.waitlist_offers w JOIN eshop.waitlist_offer_slots s ON s.offer_id=w.id
   WHERE w.id=(p_message.data->>'offer_id')::uuid AND w.order_id=v_order.id AND w.expires_at>clock_timestamp() AND s.outcome='pending');
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  v_template_epoch:=coalesce((SELECT e.revision FROM eshop.payment_template_epochs e WHERE e.occasion_id=v_order.occasion),0);
  bank_enabled:=coalesce(public.payment_method_policy_enabled_internal(v_occ.unit,'bank'),false);
  IF p_message.data ? 'paymentTemplateEpoch' THEN
   IF (p_message.data->>'paymentTemplateEpoch')::bigint IS DISTINCT FROM v_template_epoch THEN RETURN false; END IF;
  ELSIF p_message.prepared IS NOT NULL AND (NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method)) THEN
   -- An encrypted legacy snapshot has no attestation for the current template.
   -- Preserve it as audit; a new authorized preparation must replace the intent.
   RETURN false;
  END IF;
  IF NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method) THEN
   template_audit:=public.payment_template_audit_internal(v_order.occasion);
   IF template_audit->'compatible' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  END IF;
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice') THEN
  IF p_message.data#>>'{collectionAction,policyRevision}' IS NULL THEN RETURN false; END IF;
  IF public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}' THEN RETURN false; END IF;
 END IF;
 IF p_message.data#>'{collectionAction,allowed}'='true'::jsonb THEN
 IF (
  public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb OR
  public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}') THEN RETURN false; END IF;
 END IF;
 IF p_message.message_kind='order_storno' THEN
  IF NOT p_message.data ? 'cancellationSettlement' THEN RETURN true; END IF;
  RETURN public.normalize_order_email_contact(v_order.data->>'email')=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.cancellation_cases c JOIN eshop.cancellation_revisions r ON r.case_id=c.id
   LEFT JOIN eshop.cancellation_payment_instructions i ON i.case_id=r.case_id AND i.revision=r.revision
   WHERE c.order_id=v_order.id AND c.id::text=p_message.data#>>'{cancellationSettlement,caseId}'
    AND r.revision::text=p_message.data#>>'{cancellationSettlement,revision}'
    AND r.revision=(SELECT max(newer.revision) FROM eshop.cancellation_revisions newer WHERE newer.case_id=c.id)
    AND coalesce(i.details,'null'::jsonb)=p_message.data#>'{cancellationSettlement,payment}'
    AND (r.confirmed_balance IS NULL OR (public.cancellation_case_balance_internal(c.id)->>'balance')::numeric=r.confirmed_balance)
  );
 END IF;
 IF v_order.state IN ('storno','expired','preparing_payment') THEN RETURN false; END IF;
 IF p_message.message_kind='order_tickets'
  AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x."order"=v_order.id AND public.ticket_transfer_completed_internal(x.ticket))
  AND NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.tickets t ON t.id=x.ticket
    WHERE x."order"=v_order.id AND t.state IN ('paid','sent','used') AND NOT public.ticket_transfer_completed_internal(t.id)) THEN
  RETURN false;
 END IF;
 IF p_message.message_kind IN ('order_payment_notice','order_tickets') THEN
  IF EXISTS(SELECT 1 FROM eshop.payment_info WHERE id=v_order.payment_info AND public.payment_method_is_online_internal(payment_method))
   AND public.provider_order_payment_projection_internal(v_order.id)->>'admissionState' IS DISTINCT FROM 'valid' THEN RETURN false; END IF;
  RETURN v_order.state IN ('paid','sent') AND v_order.email_payment_version=p_message.source_version
   AND (p_message.data->>'manual'='true' OR v_order.data->>'email'=p_message.recipient);
 END IF;
 IF p_message.message_kind='order_confirmation' THEN
  RETURN public.order_checkout_email_kind_internal(v_order.id)='order_confirmation'
   AND v_order.state IN ('ordered','paid') AND v_order.email_payment_version=p_message.source_version
   AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='order_reminder' THEN
  IF public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  IF v_pi.payment_method<>'bank' OR v_pi.data#>>'{payment_policy,mode}'='none' THEN RETURN false; END IF;
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_form FROM public.forms WHERE id=v_order.form;
  SELECT x INTO v_feature FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='form';
  SELECT x INTO v_deposit FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='deposit';
  IF p_message.target_time<now()-interval '7 days' OR p_message.source_version IS DISTINCT FROM v_pi.email_reminder_version
   OR coalesce((v_feature->>'is_enabled')::boolean,false)=false
   OR coalesce((v_form.data->>'is_reminder_enabled')::boolean,(v_feature->>'reminder_is_enabled')::boolean,true)=false THEN RETURN false; END IF;
  IF (p_message.data->>'is_deposit_reminder')::boolean IS TRUE THEN
   RETURN v_order.state IN ('paid','sent') AND v_pi.deposit_amount IS NOT NULL AND coalesce(v_pi.paid,0)-coalesce(v_pi.returned,0)+public.cancellation_participation_delta_internal(v_pi.id)<v_pi.amount
    AND (v_deposit->>'is_enabled')::boolean IS TRUE AND v_deposit->>'deposit_deadline' IS DISTINCT FROM 'on_site';
  END IF;
  RETURN v_order.state='ordered' AND v_pi.deadline IS NOT NULL AND coalesce((v_pi.data->>'current_version_reminded')::boolean,false)=false;
 END IF;
 RETURN true;
END $$;

-- SOURCE: emails/email_domain.sql
CREATE OR REPLACE FUNCTION public.enqueue_order_email(p_code text,p_data jsonb,p_org bigint,p_occ bigint,p_unit bigint,p_time timestamptz DEFAULT now(),p_request text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE v_order eshop.orders; v_pi eshop.payment_info; v_kind text; v_version bigint; v_key text; v_recipient text; v_existing public.email_messages; v_base_key text;
BEGIN
 IF current_user NOT IN ('postgres','service_role') THEN PERFORM public.require_service_role(); END IF;
 -- Only private domain producers running as the canonical SQL owner can assign provenance.
 IF current_user<>'postgres' THEN p_data:=p_data-'systemOrderDelivery'; END IF;
 SELECT * INTO v_order FROM eshop.orders WHERE id=coalesce((p_data->>'order_id')::bigint,(p_data#>>'{ticket_order,order,id}')::bigint) FOR UPDATE;
 SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
 IF v_order.id IS NULL OR v_order.occasion<>p_occ THEN RAISE EXCEPTION 'invalid_order_email'; END IF;
 IF v_order.state='stock' THEN RAISE EXCEPTION 'ORDER_ACTION_NOT_ALLOWED'; END IF;
 IF v_order.data ? 'ticketBatchOrigin' AND nullif(trim(v_order.data->>'email'),'') IS NULL THEN
  RETURN jsonb_build_object('state','skipped','reason','no_recipient'); END IF;
 IF v_order.state='storno' AND p_code<>'TICKET_ORDER_STORNO' THEN
  RAISE EXCEPTION 'ORDER_CANCELLED: Cancelled orders are read-only' USING ERRCODE='55000';
 END IF;
 p_data:=p_data-'cancellationSettlement';
 v_kind:=CASE p_code WHEN 'TICKET_ORDER_CONFIRMATION' THEN 'order_confirmation' WHEN 'TICKET_ORDER_PAYMENT_DONE' THEN 'order_payment_notice'
  WHEN 'TICKET_ORDER_REMINDER' THEN 'order_reminder' WHEN 'TICKET_ORDER_STORNO' THEN 'order_storno' WHEN 'TICKET_ORDER_UPDATE' THEN 'order_update'
  WHEN 'ORDER_TICKETS' THEN 'order_tickets' END;
 IF v_kind IS NULL THEN RAISE EXCEPTION 'unsupported_order_email'; END IF;
 v_version:=CASE WHEN v_kind='order_reminder' THEN v_pi.email_reminder_version ELSE v_order.email_payment_version END;
 v_recipient:=coalesce(p_data->>'recipient',v_order.data->>'email');
 v_key:=coalesce(p_request,p_data->>'command_id',v_order.id||':'||v_version||':'||coalesce(v_recipient,'')||':'||coalesce(p_data->>'is_deposit_reminder','false'));
 IF v_kind='order_storno' AND EXISTS(SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=v_order.id) THEN
  IF coalesce(p_request,'') LIKE 'manual:%' THEN
   RAISE EXCEPTION 'CANCELLATION_SETTLEMENT_REVISION_REQUIRED' USING ERRCODE='PT409';
  END IF;
  SELECT * INTO v_existing FROM public.email_messages m WHERE m.order_id=v_order.id
   AND m.message_kind='order_storno' AND m.data ? 'cancellationSettlement'
   ORDER BY m.id DESC LIMIT 1;
  IF v_existing.id IS NOT NULL THEN
   RETURN jsonb_build_object('message_id',v_existing.message_id,'state',v_existing.workflow_state,'replayed',true);
  END IF;
  RETURN '{"state":"skipped","reason":"settlement_pending"}'::jsonb;
 END IF;
 IF v_kind='order_storno' AND coalesce(p_request,'') NOT LIKE 'manual:%' THEN
  -- requested_by is audit metadata, never proof of an explicit resend.
  v_recipient:=v_order.data->>'email';
  p_data:=jsonb_build_object('order_id',v_order.id);
  v_key:=v_order.id||':'||v_version||':'||coalesce(v_recipient,'')||':storno';
  -- Older Edge follow-ups carried requested_by but no explicit resend ID and
  -- used the generic :false key. Reuse that committed identity rather than
  -- manufacture a second automatic message, including cancelled/expired rows.
  SELECT * INTO v_existing FROM public.email_messages
    WHERE organization=p_org AND order_id=v_order.id AND message_kind='order_storno'
      AND recipient=v_recipient AND source_version=v_version
      AND dedupe_key IN (v_key,v_order.id||':'||v_version||':'||coalesce(v_recipient,'')||':false')
    ORDER BY (dedupe_key=v_key) DESC,id LIMIT 1;
  IF v_existing.id IS NOT NULL THEN v_key:=v_existing.dedupe_key; END IF;
 END IF;
 IF v_kind IN ('order_tickets','order_confirmation') THEN
  SELECT * INTO v_existing FROM public.email_messages WHERE order_id=v_order.id AND message_kind=v_kind AND recipient=v_recipient AND source_version=v_version
    AND workflow_state IN ('pending','preparing','sending','retry_wait','unknown') ORDER BY id DESC LIMIT 1;
  IF v_existing.id IS NOT NULL THEN
   IF p_data->>'requested_by' IS NOT NULL THEN UPDATE public.email_messages SET post_action=post_action||jsonb_build_object('last_manual_request',jsonb_build_object('actor',p_data->>'requested_by','request',p_request,'at',now())) WHERE id=v_existing.id; END IF;
   RETURN jsonb_build_object('message_id',v_existing.message_id,'state',v_existing.workflow_state,'replayed',true);END IF;
  v_base_key:=public.order_email_automatic_key_internal(v_order.id,v_version,v_recipient);
  IF p_request IS NULL OR NOT EXISTS(SELECT 1 FROM public.email_messages WHERE order_id=v_order.id AND message_kind=v_kind AND recipient=v_recipient AND source_version=v_version) THEN v_key:=v_base_key;END IF;
 END IF;
 RETURN public.enqueue_email(v_kind,jsonb_build_object('organization',p_org,'occasion',p_occ,'unit',p_unit),v_recipient,p_data,v_key,
 CASE WHEN p_code='ORDER_TICKETS' THEN 'TICKET_ORDER_PAYMENT_DONE' ELSE p_code END,p_time,
 CASE WHEN v_kind='order_reminder' THEN p_time+interval '7 days' ELSE NULL END,v_order.id,v_version);
END $$;

-- SOURCE: customer_order_changes/preview.sql
CREATE OR REPLACE FUNCTION public.preview_customer_order_change_internal(p_order bigint,p_operation text,p_payload jsonb,p_staff boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; rule jsonb; rev bigint; effect text; blocked text; reason text;
 f public.form_fields; ticket_id bigint; patch record; finance jsonb; amount numeric:=0;
 selected bigint[]; partial boolean:=false; selected_price numeric;
 snapshot jsonb; fields jsonb; current_value jsonb; all_payload jsonb;
BEGIN
 IF p_operation='edit' THEN RAISE insufficient_privilege USING MESSAGE='CUSTOMER_ANSWERS_READ_ONLY'; END IF;
 IF p_operation='transfer' AND NOT p_staff THEN
  RETURN public.preview_ticket_transfer_internal(p_order,p_payload);
 END IF;
 IF p_operation IS NULL OR p_operation NOT IN ('cancel','withdraw') OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
  OR octet_length(p_payload::text)>32768 THEN RAISE invalid_parameter_value USING MESSAGE='CUSTOMER_CHANGE_INPUT_INVALID'; END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 SELECT revision,policy->p_operation INTO rev,rule FROM eshop.customer_order_change_policies WHERE form_id=o.form;
 IF NOT p_staff AND NOT (CASE WHEN p_operation='withdraw' THEN public.customer_order_feature_enabled_internal(o.form) ELSE public.customer_order_operation_enabled_internal(o.form,p_operation) END) THEN
  RAISE insufficient_privilege USING MESSAGE='CUSTOMER_CHANGE_UNAVAILABLE'; END IF;
 IF p_operation='withdraw' THEN
  IF p_payload-ARRAY['requestId']<>'{}'::jsonb OR NOT EXISTS(SELECT 1 FROM eshop.customer_order_change_requests
   WHERE id=(p_payload->>'requestId')::uuid AND order_id=o.id AND status='open') THEN
   RAISE EXCEPTION 'CUSTOMER_CHANGE_CONFLICT' USING ERRCODE='40001'; END IF;
  effect:='withdraw';
 ELSE
  IF NOT p_staff AND p_operation='cancel' AND EXISTS(SELECT 1 FROM eshop.customer_order_change_requests WHERE order_id=o.id AND operation=p_operation AND status='open') THEN RAISE EXCEPTION 'CUSTOMER_REQUEST_ALREADY_OPEN' USING ERRCODE='40001'; END IF;
  IF o.state NOT IN ('created','ordered','paid','sent') OR o.source_waitlist_order_id IS NOT NULL
   OR EXISTS(SELECT 1 FROM eshop.orders WHERE source_waitlist_order_id=o.id)
   OR EXISTS(SELECT 1 FROM public.get_order_tickets_internal(o.id) WHERE state IN ('waitlisted','stock','preparing_payment')) THEN
   RAISE EXCEPTION 'CUSTOMER_ORDER_UNAVAILABLE' USING ERRCODE='40001'; END IF;
  IF EXISTS(SELECT 1 FROM eshop.order_deletion_fences WHERE order_id=o.id) THEN RAISE EXCEPTION 'CUSTOMER_ORDER_UNAVAILABLE' USING ERRCODE='40001'; END IF;
  IF p_operation='cancel' AND p_payload ? 'ticketIds' THEN
   IF jsonb_typeof(p_payload->'ticketIds') IS DISTINCT FROM 'array' OR jsonb_array_length(p_payload->'ticketIds') NOT BETWEEN 1 AND 1000
    OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_payload->'ticketIds') id WHERE jsonb_typeof(id)<>'number' OR id::text!~'^[1-9][0-9]*$') THEN RAISE invalid_parameter_value USING MESSAGE='CUSTOMER_TICKET_SELECTION_INVALID'; END IF;
   SELECT array_agg(value::bigint ORDER BY value::bigint) INTO selected FROM jsonb_array_elements_text(p_payload->'ticketIds');
   IF cardinality(selected)<>(SELECT count(DISTINCT id) FROM unnest(selected) id) OR EXISTS(SELECT 1 FROM unnest(selected) chosen(id) WHERE NOT EXISTS(SELECT 1 FROM public.get_order_tickets_internal(o.id) t WHERE t.id=chosen.id AND t.state NOT IN ('storno','expired','stock','waitlisted','preparing_payment'))) THEN RAISE invalid_parameter_value USING MESSAGE='CUSTOMER_TICKET_SELECTION_INVALID'; END IF;
   IF EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=ANY(selected) AND x."order"<>o.id) THEN RAISE insufficient_privilege USING MESSAGE='CUSTOMER_TICKET_SCOPE_INVALID'; END IF;
   partial:=cardinality(selected)<(SELECT count(*) FROM public.get_order_tickets_internal(o.id) WHERE state NOT IN ('storno','expired'));
  ELSE SELECT array_agg(id ORDER BY id) INTO selected FROM public.get_order_tickets_internal(o.id); END IF;
  IF p_operation='cancel' AND EXISTS(SELECT 1 FROM unnest(coalesce(selected,'{}')) id
     WHERE public.ticket_transfer_admission_online_only_internal(id)) THEN
   RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_CANCELLATION_REQUIRES_SUPPORT';
  END IF;
  -- Mutability/print guards below are translated into a request only for a
  -- supported request operation. No exception can commit a partial mutation.
  IF EXISTS(SELECT 1 FROM public.get_order_tickets_internal(o.id) WHERE state='used' AND id=ANY(selected)) THEN blocked:='used_ticket'; END IF;
  BEGIN
   PERFORM public.check_batch_ticket_print_immutable_internal(selected);
  EXCEPTION WHEN SQLSTATE '55000' THEN blocked:='immutable_print'; END;
  IF EXISTS(SELECT 1 FROM eshop.orders WHERE id=o.id AND (data ? 'fakturoid_invoice_id' OR data ? 'invoice_id'))
   OR EXISTS(SELECT 1 FROM eshop.external_services WHERE unit=oc.unit AND type='FAKTUROID')
   OR EXISTS(SELECT 1 FROM eshop.replacement_invoice_preparations WHERE order_id=o.id AND state NOT IN ('failed','cancelled')) THEN blocked:='invoice_review'; END IF;
  -- All provider/bank/cash facts and reservations come from the existing engine.
  finance:=public.payment_method_context_internal(o.id);
  amount:=coalesce((finance->>'net')::numeric,0);
  IF p_operation='cancel' THEN
   IF p_payload-ARRAY['reason','ticketIds']<>'{}'::jsonb OR (p_payload ? 'reason' AND jsonb_typeof(p_payload->'reason')<>'string') THEN
    RAISE invalid_parameter_value USING MESSAGE='CUSTOMER_CHANGE_INPUT_INVALID'; END IF;
   reason:=public.validate_customer_cancellation_reason_internal(rule,p_payload->>'reason');
   effect:=CASE WHEN NOT p_staff AND rule->>'mode'='approval_required' THEN 'request_cancel'
    WHEN blocked IS NOT NULL THEN 'request_cancel' ELSE 'cancel' END;
   IF amount>0 THEN
    IF rule->>'refund_mode'='none' THEN effect:='request_cancel';blocked:='paid_order_requires_review';
    ELSIF rule->>'refund_mode'='manual' THEN effect:=CASE WHEN effect='cancel' THEN 'cancel_manual_refund' ELSE effect END;
    ELSIF effect='cancel' THEN
     IF finance->'invalidIdentity' IS DISTINCT FROM 'false'::jsonb OR (finance->>'pending')::numeric<>0
      OR (finance->>'available')::numeric IS DISTINCT FROM amount
      OR public.provider_order_payment_projection_internal(o.id)->>'status' IN ('disputed','unknown','action_required')
      OR public.provider_order_payment_projection_internal(o.id)->'reconciliationPending'='true'::jsonb
      OR NOT EXISTS(SELECT 1 FROM eshop.payment_info pi JOIN eshop.payment_providers pp ON pp.provider_key=pi.payment_method
        WHERE pi.id=o.payment_info AND pp.hosted_checkout AND pp.refund_write_supported AND pp.refund_write_enabled
        AND public.payment_provider_call_internal(pi.payment_method,'refund_binding',jsonb_build_object('orderId',o.id)) IS NOT NULL) THEN
       effect:='request_cancel';blocked:='refund_requires_review';
     ELSE effect:='cancel_refund'; END IF;
    END IF;
   ELSIF amount<0 OR finance->'invalidIdentity'='true'::jsonb OR coalesce((finance->>'pending')::numeric,0)>0
    OR EXISTS(SELECT 1 FROM eshop.payment_info pi WHERE pi.id=o.payment_info AND public.payment_method_is_online_internal(pi.payment_method)) THEN
    -- No-money online checkout may still collect. Customer cannot manufacture
    -- provider expiry or free a reservation while collection is uncertain.
    effect:='request_cancel';blocked:='collection_unresolved';
   END IF;
   IF partial THEN
    -- The existing bank/cash partial-cancellation owner reduces only selected
    -- sale lines. Online admission/refund selection stays with its provider owner.
    SELECT coalesce(sum((product->>'price')::numeric),0) INTO selected_price FROM jsonb_array_elements(coalesce(o.data->'tickets','[]')) ticket CROSS JOIN LATERAL jsonb_array_elements(coalesce(ticket->'products','[]')) product WHERE (ticket->>'id')::bigint=ANY(selected);
    IF EXISTS(SELECT 1 FROM eshop.payment_info pi WHERE pi.id=o.payment_info AND (public.payment_method_is_online_internal(pi.payment_method) OR pi.deposit_amount IS NOT NULL)) OR (amount>0 AND amount<o.price) OR o.data ? 'discount' OR selected_price<0 OR selected_price>o.price THEN effect:='request_cancel';blocked:='partial_finance_requires_review'; END IF;
    BEGIN PERFORM public.assert_order_discount_unchanged_internal(o.id);
    EXCEPTION WHEN raise_exception THEN IF SQLERRM='DISCOUNTED_ORDER_PRICE_IMMUTABLE' THEN effect:='request_cancel';blocked:='discount_requires_review'; ELSE RAISE;END IF;END;
    IF (SELECT count(*) FROM jsonb_array_elements(coalesce(o.data->'tickets','[]')) sale_ticket WHERE (sale_ticket->>'id')::bigint=ANY(selected))<>cardinality(selected)
     OR (SELECT coalesce(sum((product->>'price')::numeric),0) FROM jsonb_array_elements(coalesce(o.data->'tickets','[]')) sale_ticket CROSS JOIN LATERAL jsonb_array_elements(coalesce(sale_ticket->'products','[]')) product)
       + coalesce((o.data#>>'{contribution,amount}')::numeric,0) IS DISTINCT FROM o.price THEN effect:='request_cancel';blocked:='partial_snapshot_requires_review'; END IF;
    amount:=least(greatest(amount,0),selected_price);
   END IF;
   BEGIN PERFORM public.check_blueprint_selection_units_internal(ARRAY(SELECT s.id FROM eshop.spots s JOIN eshop.order_product_ticket x ON x.id=s.order_product_ticket WHERE x.ticket=ANY(selected)));
   EXCEPTION WHEN invalid_parameter_value OR check_violation THEN effect:='request_cancel';blocked:='seat_selection_requires_review'; END;
   IF finance->'invalidIdentity'='true'::jsonb OR coalesce((finance->>'pending')::numeric,0)>0
    OR public.provider_order_payment_projection_internal(o.id)->>'status' IN ('disputed','unknown','action_required')
    OR public.provider_order_payment_projection_internal(o.id)->'reconciliationPending'='true'::jsonb THEN
    effect:='request_cancel';blocked:='finance_requires_review'; END IF;
  END IF;
 END IF;
 snapshot:=jsonb_build_object('form',o.form,'state',o.state,'data',o.data,'price',o.price,'payment',o.payment_info,
  'policyRevision',rev,'epoch',oc.customer_self_service_epoch,'effect',effect,'payload',p_payload,'finance',finance-ARRAY['methods','requests'],
  'refunds',(SELECT jsonb_agg(jsonb_build_object('id',rr.id,'status',rr.status,'amount',rr.amount) ORDER BY rr.id) FROM eshop.refund_requests rr WHERE rr.order_id=o.id),
  'requests',public.customer_order_change_requests_internal(o.id),
  'definitions',(SELECT jsonb_agg(to_jsonb(definition) ORDER BY definition.id) FROM public.form_fields definition WHERE definition.form=o.form),
  'allocations',(SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM eshop.order_product_ticket x WHERE x."order"=o.id),
  'tickets',(SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.get_order_tickets_internal(o.id) t));
 IF p_operation='cancel' AND EXISTS(SELECT 1 FROM eshop.cancellation_contracts c WHERE c.order_id=o.id AND c.policy_id IS NOT NULL) THEN
  effect:='request_cancel'; blocked:='cancellation_settlement_requires_review';
 END IF;
 RETURN jsonb_build_object('code',200,'operation',p_operation,'effect',effect,'reason',blocked,'refundAmount',CASE WHEN effect='cancel_refund' THEN amount ELSE 0 END,
  'partial',partial,'ticketIds',to_jsonb(selected),'currency',o.currency_code,'policyRevision',rev,'expiresAt',statement_timestamp()+interval '5 minutes',
  'fingerprint',encode(extensions.digest(snapshot::text,'sha256'),'hex'));
END $$;

-- SOURCE: eshop_transactions/payment_totals.sql
CREATE OR REPLACE FUNCTION public.check_order_refund_delete_internal(p_order bigint)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM eshop.cancellation_cases WHERE order_id=p_order)
 OR EXISTS(SELECT 1 FROM eshop.cancellation_external_receipts WHERE order_id=p_order) THEN
  RAISE EXCEPTION 'ORDER_HAS_CANCELLATION_SETTLEMENT_HISTORY';
 END IF;
 IF EXISTS(SELECT 1 FROM eshop.refund_requests WHERE order_id=p_order)
 OR EXISTS(SELECT 1 FROM eshop.orders o JOIN eshop.transactions t ON t.payment_info=o.payment_info
   JOIN eshop.refund_settlements s ON s.transaction_id=t.id WHERE o.id=p_order) THEN
  RAISE EXCEPTION 'ORDER_HAS_REFUND_HISTORY';
 END IF;
END $$;

-- SOURCE: payment_providers/operations.sql
CREATE OR REPLACE FUNCTION public.prepare_order_refund_internal(
 p_order bigint,p_method text,p_amount numeric,p_command uuid,p_input jsonb,p_existing_debits bigint[] DEFAULT '{}'
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; pi eshop.payment_info; c jsonb; cap jsonb; req eshop.refund_requests;
 result jsonb; observed jsonb; debit_id bigint; v_method text:=p_method; amount numeric:=p_amount;
 existing_debits bigint[]:=p_existing_debits; p_command_id uuid:=p_command; input_data jsonb:=p_input;
 op text:='prepare_refund'; cancellation_revision eshop.cancellation_revisions;
BEGIN
 IF jsonb_typeof(input_data) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'PAYMENT_INPUT_INVALID'; END IF;
 input_data:=input_data||jsonb_build_object('operation',op,'orderId',p_order,'method',p_method,'amount',p_amount::text);
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order FOR UPDATE;
 SELECT * INTO STRICT pi FROM eshop.payment_info WHERE id=o.payment_info FOR UPDATE;
 IF p_command IS NULL OR amount IS NULL OR amount<=0 OR amount*100<>trunc(amount*100)
  OR amount>99999999.99 THEN RAISE EXCEPTION 'PAYMENT_AMOUNT_INVALID'; END IF;
 IF public.payment_method_is_online_internal(pi.payment_method) AND v_method IS DISTINCT FROM pi.payment_method THEN
  RAISE EXCEPTION 'PAYMENT_SOURCE_MISMATCH'; END IF;
 IF EXISTS(SELECT 1 FROM eshop.order_deletion_fences WHERE order_id=o.id) THEN RAISE EXCEPTION 'ORDER_DELETION_IN_PROGRESS'; END IF;
 cancellation_revision:=public.check_cancellation_refund_internal(o.id,amount,input_data);
 c:=public.payment_method_context_internal(o.id);
 -- No synthetic manager permission is passed to a connector. Online connector
 -- capability is independent of the caller; bank/cash retain their own checks.
 cap:=public.payment_provider_call_internal(v_method,'operation_capabilities',jsonb_build_object('orderId',o.id));
 IF cap->'refund' IS DISTINCT FROM 'true'::jsonb OR NOT EXISTS(
   SELECT 1 FROM eshop.payment_providers WHERE provider_key=v_method AND refund_write_supported AND refund_write_enabled)
  OR c->'invalidIdentity' IS DISTINCT FROM 'false'::jsonb
  OR EXISTS(SELECT 1 FROM eshop.refund_requests rr WHERE rr.payment_info=pi.id AND rr.result->'deviation'='true'::jsonb) THEN
  RAISE EXCEPTION 'PAYMENT_REFUND_UNAVAILABLE'; END IF;
   IF EXISTS(SELECT 1 FROM eshop.payment_providers WHERE provider_key=v_method AND NOT partial_refund_supported) AND amount IS DISTINCT FROM (c->>'net')::numeric THEN RAISE EXCEPTION 'PAYMENT_PARTIAL_REFUND_UNSUPPORTED'; END IF;
   IF amount>(c->>'available')::numeric THEN RAISE EXCEPTION 'REFUND_AVAILABLE_EXCEEDED'; END IF;
   IF public.payment_method_verification_internal(v_method)='bank_event' THEN
    PERFORM 1 FROM eshop.unit_bank_accounts link JOIN public.occasions oc ON oc.unit=link.unit
     WHERE oc.id=o.occasion AND link.bank_account=pi.bank_account FOR SHARE OF link;
    IF NOT FOUND THEN RAISE EXCEPTION 'BANK_REFUND_SOURCE_UNLINKED'; END IF;
    -- An already imported debit with the same owned reference is evidence that
    -- must be reconciled before another instruction can be issued. No reverse locks.
    IF EXISTS(SELECT 1 FROM eshop.transactions t WHERE t.amount<0 AND t.payment_info IS NULL AND NOT t.id=ANY(coalesce(existing_debits,'{}'::bigint[]))
     AND (t.bank_account_id=pi.bank_account OR public.bank_sync_accounts_match(t.id,pi.bank_account))
     AND (trim(t.vs)=pi.variable_symbol::text OR (pi.currency_code='EUR' AND public.normalize_creditor_reference(t.payer_reference)=pi.creditor_reference))) THEN
      RAISE EXCEPTION 'REFUND_RETRY_NEW_BANK_FACT' USING ERRCODE='40001'; END IF;
   END IF;
   INSERT INTO eshop.refund_requests(id,order_id,payment_info,method,amount,currency,status,payload,created_by)
    VALUES(p_command_id,o.id,pi.id,v_method,amount,trim(pi.currency_code),'pending',input_data||jsonb_build_object('existingDebits',coalesce(to_jsonb(existing_debits),'[]')),auth.uid()) RETURNING * INTO req;
   IF cancellation_revision.case_id IS NOT NULL THEN
    INSERT INTO eshop.cancellation_refund_links(request_id,case_id,revision)
    VALUES(req.id,cancellation_revision.case_id,cancellation_revision.revision);
   END IF;
   IF public.payment_method_verification_internal(v_method)='verified_provider_observation' THEN
    UPDATE eshop.refund_requests SET payload=payload||jsonb_build_object('binding',public.payment_provider_call_internal(v_method,'refund_binding',jsonb_build_object('orderId',o.id))) WHERE id=req.id;
    result:=jsonb_build_object('nextAction','processing');
   ELSE
    result:=public.payment_provider_call_internal(v_method,op,input_data||jsonb_build_object('requestId',req.id));
    IF public.payment_method_verification_internal(v_method)='bank_event' AND cardinality(existing_debits)>0 THEN
     FOREACH debit_id IN ARRAY existing_debits LOOP
      observed:=public.observe_bank_refund_internal(debit_id);
      IF observed->'matched' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'REFUND_EXISTING_DEBIT_REQUIRES_RECONCILIATION'; END IF;
     END LOOP;
     result:=jsonb_build_object('nextAction','recorded');
    END IF;
   END IF;
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION public.preview_payment_operation(input_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; pi eshop.payment_info; c jsonb; cap jsonb; amount numeric; threshold numeric;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=(input_data->>'orderId')::bigint;
 IF NOT public.can_read_orders(o.occasion) THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT pi FROM eshop.payment_info WHERE id=o.payment_info;
 c:=public.payment_method_context_internal(o.id);
 SELECT value INTO cap FROM jsonb_array_elements(c->'methods') WHERE value->>'id'=input_data->>'method';
 IF cap->'refund' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'PAYMENT_REFUND_UNAVAILABLE'; END IF;
 IF jsonb_typeof(input_data->'amount') IS DISTINCT FROM 'string' OR input_data->>'amount' !~ '^[0-9]{1,8}(\.[0-9]{1,2})?$' THEN RAISE EXCEPTION 'PAYMENT_AMOUNT_INVALID'; END IF;
 amount:=(input_data->>'amount')::numeric;
 PERFORM public.check_cancellation_refund_internal(o.id,amount,input_data);
 IF EXISTS(SELECT 1 FROM eshop.payment_providers WHERE provider_key=input_data->>'method' AND NOT partial_refund_supported) AND amount IS DISTINCT FROM (c->>'net')::numeric THEN RAISE EXCEPTION 'PAYMENT_PARTIAL_REFUND_UNSUPPORTED'; END IF;
 IF amount<=0 OR amount>(c->>'available')::numeric THEN RAISE EXCEPTION 'REFUND_AVAILABLE_EXCEEDED'; END IF;
 threshold:=least(coalesce(pi.deposit_amount,o.price),o.price);
 RETURN jsonb_build_object('code',200,'preview',jsonb_build_object('netAfter',((c->>'net')::numeric-amount)::text,
  'availableAfter',((c->>'available')::numeric-amount)::text,'paidThreshold',threshold::text,
  'eligibleAfter',(c->>'net')::numeric-amount>=threshold,'lifecyclePreserved',o.state IN ('storno','expired') OR public.payment_method_is_online_internal(pi.payment_method),
  'currency',trim(pi.currency_code)));
END $$;
CREATE OR REPLACE FUNCTION public.get_bank_refund_instructions(input_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; pi eshop.payment_info; c jsonb; cap jsonb; amount numeric; iban text; name text;
 bank_account bigint; requested_transfer uuid; payout record;
BEGIN
 IF input_data ? 'transferId' THEN
  bank_account:=(input_data->>'bankAccountId')::bigint;
  requested_transfer:=(input_data->>'transferId')::uuid;
  IF public.can_manage_bank_account(bank_account) IS NOT TRUE
   OR public.get_is_admin_on_bank_account(bank_account) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
  SELECT t.gross-t.fee amount,trim(t.currency) currency,f.payout_reference reference,recipient.iban,recipient.recipient_name
  INTO payout
  FROM eshop.ticket_transfers t
  JOIN eshop.ticket_resale_finances f ON f.transfer_id=t.id
  CROSS JOIN LATERAL public.bank_transfer_recipient_internal(t.seller_iban,t.seller_name,trim(t.currency)) recipient
  WHERE t.id=requested_transfer AND t.payout_bank_account_id=bank_account AND t.state='completed'
   AND f.payout_due_at IS NOT NULL AND f.payout_settled_at IS NULL
   AND f.stripe_refund_observed_at IS NULL AND f.stripe_dispute_observed_at IS NULL
   AND NOT EXISTS(SELECT 1 FROM eshop.ticket_resale_bank_facts b
    WHERE b.transfer_id=t.id AND b.purpose='payout' AND b.result='review');
  IF NOT FOUND THEN RAISE EXCEPTION 'TICKET_RESALE_PAYOUT_UNAVAILABLE'; END IF;
  RETURN jsonb_build_object('code',200,'instructions',jsonb_build_object(
   'purpose','ticket_resale_payout_instruction','method','bank','verification','bank_event','allowed',true,
   'transferId',requested_transfer,'bankAccountId',bank_account,'recipientIban',payout.iban,'recipientName',payout.recipient_name,
   'amount',payout.amount::text,'currency',payout.currency,'reference',payout.reference));
 END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=(input_data->>'orderId')::bigint;
 IF NOT public.can_read_orders(o.occasion) THEN RAISE insufficient_privilege; END IF;
 PERFORM public.payment_policy_fence_internal(oc.organization) FROM public.occasions oc WHERE oc.id=o.occasion;
 SELECT * INTO STRICT pi FROM eshop.payment_info WHERE id=o.payment_info;
 c:=public.payment_method_context_internal(o.id);
 SELECT value INTO cap FROM jsonb_array_elements(c->'methods') WHERE value->>'id'='bank';
 IF cap->'instructions' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'PAYMENT_REFUND_UNAVAILABLE'; END IF;
 IF input_data->>'currency' IS DISTINCT FROM trim(pi.currency_code) THEN RAISE EXCEPTION 'PAYMENT_CURRENCY_MISMATCH'; END IF;
 IF jsonb_typeof(input_data->'amount') IS DISTINCT FROM 'string' OR input_data->>'amount' !~ '^[0-9]{1,8}(\.[0-9]{1,2})?$' THEN RAISE EXCEPTION 'PAYMENT_AMOUNT_INVALID'; END IF;
 amount:=(input_data->>'amount')::numeric;
 PERFORM public.check_cancellation_refund_internal(o.id,amount,input_data);
 IF amount<=0 OR amount>(c->>'available')::numeric THEN RAISE EXCEPTION 'REFUND_AVAILABLE_EXCEEDED'; END IF;
 SELECT recipient.iban,recipient.recipient_name INTO STRICT iban,name
 FROM public.bank_transfer_recipient_internal(input_data->>'recipientIban',input_data->>'recipientName',trim(pi.currency_code)) recipient;
 RETURN jsonb_build_object('code',200,'sourceOrderId',o.id,'instructions',jsonb_build_object('purpose','bank_refund_instruction','method','bank','verification','bank_event','allowed',true,'sourceOrderId',o.id,'sourcePaymentId',pi.id,'sourceMethod',pi.payment_method,'recipientIban',iban,'recipientName',name,
  'amount',amount::text,'currency',trim(pi.currency_code),'variableSymbol',pi.variable_symbol::text,
  'creditorReference',pi.creditor_reference,'reference',CASE WHEN trim(pi.currency_code)='EUR' THEN pi.creditor_reference ELSE pi.variable_symbol::text END));
END $$;

-- SOURCE: eshop_transactions/apply_transaction_pairing.sql
CREATE OR REPLACE FUNCTION public.apply_transaction_pairing(
  p_transaction_id bigint,
  p_payment_info_id bigint,
  p_method text,
  p_actor_kind text DEFAULT 'system',
  p_details jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_transaction eshop.transactions%ROWTYPE;
  v_target eshop.payment_info%ROWTYPE;
  v_old_payment_info_id bigint;
  v_order_id bigint;
  v_order eshop.orders;
  v_order_ids bigint[];
  v_order_bindings jsonb;
  v_locked_order_bindings jsonb;
  v_api_review eshop.bank_sync_inbox;
  v_bank_refund boolean;
  v_payment_reason text;
  v_payment_movement record;
  v_received_at timestamptz;
  v_cancellation_orders bigint[];
BEGIN
  PERFORM public.check_bank_account_writable((SELECT bank_account_id FROM eshop.transactions WHERE id=p_transaction_id));
  PERFORM public.check_bank_account_writable((SELECT bank_account FROM eshop.payment_info WHERE id=p_payment_info_id));
  IF p_method IS NULL OR p_method !~ '^[a-z0-9_]{1,64}$' THEN
    RAISE EXCEPTION 'PAIRING_INVALID_METHOD';
  END IF;
  IF p_actor_kind NOT IN ('service', 'user', 'system') THEN
    RAISE EXCEPTION 'PAIRING_INVALID_ACTOR_KIND';
  END IF;

  SELECT * INTO v_transaction
  FROM eshop.transactions
  WHERE id = p_transaction_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'PAIRING_TRANSACTION_NOT_FOUND'; END IF;
  IF EXISTS(SELECT 1 FROM eshop.ticket_resale_bank_facts f WHERE f.transaction_id=p_transaction_id) THEN
    RAISE EXCEPTION 'TICKET_RESALE_MOVEMENT_ALREADY_CLASSIFIED';
  END IF;
  v_old_payment_info_id := v_transaction.payment_info;
  v_bank_refund := v_transaction.amount<0 AND v_transaction.ingest_source IN ('banksync_api','fio_api')
    AND v_transaction.transaction_type IS DISTINCT FROM 'manual';
  v_payment_reason := CASE WHEN v_bank_refund THEN 'refund_fact' ELSE 'payment_fact' END;

  IF p_payment_info_id IS NOT NULL AND v_transaction.ingest_source='banksync_api' THEN
    v_api_review:=public.bank_sync_api_review_row_internal(p_transaction_id);
    IF v_api_review.delivery_id IS NOT NULL AND
      v_api_review.resolution->>'action' IS DISTINCT FROM 'api_distinct' THEN
      RAISE EXCEPTION 'BANK_SYNC_API_DUPLICATE_REVIEW_REQUIRED';
    END IF;
  END IF;

  -- The transaction row stabilizes the old target (also held by ingest/matcher).
  -- Acquire every stored old/new form and order before either payment row,
  -- matching product edit and cancellation. Never trust a caller's scope list.
  SELECT coalesce(array_agg(id ORDER BY id),'{}'::bigint[]),
    coalesce(jsonb_agg(jsonb_build_array(id,form,payment_info) ORDER BY id),'[]'::jsonb)
  INTO v_order_ids,v_order_bindings
  FROM eshop.orders WHERE payment_info IN (v_old_payment_info_id,p_payment_info_id);
  SELECT array_agg(DISTINCT c.order_id) INTO v_cancellation_orders
  FROM eshop.cancellation_payment_instructions i JOIN eshop.cancellation_cases c ON c.id=i.case_id
  WHERE i.payment_info_id IN (v_old_payment_info_id,p_payment_info_id);
  PERFORM public.lock_order_capacity_scope_internal(v_order_ids||coalesce(v_cancellation_orders,'{}'));
  SELECT coalesce(jsonb_agg(jsonb_build_array(id,form,payment_info) ORDER BY id),'[]'::jsonb)
  INTO v_locked_order_bindings
  FROM eshop.orders WHERE payment_info IN (v_old_payment_info_id,p_payment_info_id);
  IF v_order_bindings IS DISTINCT FROM v_locked_order_bindings THEN
    RAISE EXCEPTION 'PAIRING_ORDER_SCOPE_CHANGED' USING ERRCODE='40001';
  END IF;
  PERFORM 1 FROM eshop.payment_info WHERE id IN (v_old_payment_info_id,p_payment_info_id)
  ORDER BY id FOR UPDATE;

  -- A settled movement is immutable through the generic attach/unlink API.
  -- Cash voids and evidenced bank reclassification have their explicit owner.
  IF EXISTS(SELECT 1 FROM eshop.refund_settlements WHERE transaction_id=p_transaction_id)
     AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id THEN
    RAISE EXCEPTION 'REFUND_SETTLEMENT_REQUIRES_EXPLICIT_CORRECTION';
  END IF;
  IF p_payment_info_id IS NOT NULL AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id AND v_transaction.amount<0
     AND NOT (v_bank_refund AND p_method IN ('automatic_reference','manual_attach'))
     AND NOT EXISTS(SELECT 1 FROM eshop.bank_accounts b WHERE b.id=v_transaction.bank_account_id
       AND upper(b.type)='CASH' AND v_transaction.transaction_type='manual'
       AND v_transaction.ingest_source='manual') THEN
    RAISE EXCEPTION 'OUTGOING_REQUIRES_REFUND_CLASSIFICATION';
  END IF;
  IF v_old_payment_info_id IS NOT NULL AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id AND NOT v_bank_refund THEN
    PERFORM public.assert_payment_refund_reservations_internal(v_old_payment_info_id,greatest(v_transaction.amount,0));
  END IF;
  IF p_payment_info_id IS NOT NULL AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id AND v_transaction.amount<0 AND NOT v_bank_refund THEN
    PERFORM public.assert_payment_refund_reservations_internal(p_payment_info_id,-v_transaction.amount);
  END IF;

  IF p_actor_kind='user' THEN
    -- The manual bank commands mutate the current and requested bindings.
    -- Authorize the stored orders and their payment accounts under their locks.
    IF v_old_payment_info_id IS NOT NULL AND p_method IN ('manual_attach','manual_unlink') THEN
      PERFORM public.check_is_admin_for_bank_account(pi.bank_account)
      FROM eshop.payment_info pi WHERE pi.id IN (v_old_payment_info_id,p_payment_info_id);
      PERFORM public.check_is_editor_order_on_occasion(o.occasion)
      FROM eshop.orders o WHERE o.payment_info IN (v_old_payment_info_id,p_payment_info_id);
    END IF;
    FOR v_order IN SELECT * FROM eshop.orders
      WHERE payment_info IN (v_old_payment_info_id,p_payment_info_id) ORDER BY id LOOP
      -- Correcting a bank link can change the ledger, but cannot undo cancellation.
      IF v_order.state='storno' AND (v_bank_refund OR
        (p_method='manual_unlink' AND p_payment_info_id IS NULL
          AND v_transaction.transaction_type IS DISTINCT FROM 'manual'
          AND EXISTS (
            SELECT FROM public.occasions oc JOIN public.units u ON u.id=oc.unit
            JOIN public.organizations org ON org.id=u.organization
            WHERE oc.id=v_order.occasion AND org.data->'CANCELLED_ORDER_BANK_UNLINK_ENABLED'='true'::jsonb
          ))) THEN
        PERFORM public.check_occasion_writable(v_order.occasion);
      ELSE
        PERFORM public.check_order_is_mutable(v_order.id);
      END IF;
    END LOOP;
  END IF;

  IF v_old_payment_info_id IS DISTINCT FROM p_payment_info_id THEN
    IF EXISTS(SELECT 1 FROM eshop.cancellation_movement_allocations a WHERE a.transaction_id=p_transaction_id)
       OR EXISTS(SELECT 1 FROM eshop.cancellation_external_receipts e WHERE e.transaction_id=p_transaction_id)
    THEN RAISE EXCEPTION 'CANCELLATION_MOVEMENT_REQUIRES_EXPLICIT_CORRECTION'; END IF;
    IF v_cancellation_orders IS NOT NULL AND p_actor_kind='user' AND EXISTS(
      SELECT 1 FROM eshop.orders o WHERE o.id=ANY(v_cancellation_orders)
      AND (public.can_adjust_cancellation_settlement(o.id) IS NOT TRUE OR
           public.can_manage_bank_account(v_transaction.bank_account_id) IS NOT TRUE))
    THEN RAISE insufficient_privilege; END IF;
  END IF;
  IF v_old_payment_info_id IS NOT DISTINCT FROM p_payment_info_id THEN
    RETURN jsonb_build_object('status', 'unchanged', 'transaction_id', p_transaction_id,
      'payment_info_id', p_payment_info_id);
  END IF;

  IF p_payment_info_id IS NOT NULL THEN
    SELECT * INTO v_target FROM eshop.payment_info WHERE id = p_payment_info_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'PAIRING_PAYMENT_INFO_NOT_FOUND'; END IF;
    IF v_bank_refund AND v_target.payment_method IS DISTINCT FROM 'bank' THEN
      RAISE EXCEPTION 'OUTGOING_REQUIRES_BANK_PAYMENT';
    END IF;
    IF public.payment_method_is_online_internal(v_target.payment_method) THEN RAISE EXCEPTION 'STRIPE_BANK_PAIRING_UNSUPPORTED'; END IF;
    IF v_target.payment_method='cash' AND NOT EXISTS(SELECT 1 FROM eshop.bank_accounts b
      WHERE b.id=v_transaction.bank_account_id AND b.type='CASH' AND v_transaction.transaction_type='manual') THEN
      RAISE EXCEPTION 'CASH_BANK_PAIRING_UNSUPPORTED'; END IF;
    IF v_transaction.transaction_type='manual' THEN
      IF NOT EXISTS(SELECT 1 FROM eshop.unit_bank_accounts link JOIN public.occasions oc ON oc.unit=link.unit
        JOIN eshop.orders o ON o.occasion=oc.id JOIN eshop.bank_accounts b ON b.id=link.bank_account
        WHERE o.payment_info=v_target.id AND b.id=v_transaction.bank_account_id ) THEN
        RAISE EXCEPTION 'CASH_ORDER_SCOPE_MISMATCH'; END IF;
    END IF;
    IF upper(trim(v_transaction.currency::text)) <> upper(trim(v_target.currency_code::text)) THEN
      RAISE EXCEPTION 'PAIRING_CURRENCY_MISMATCH';
    END IF;
    IF v_transaction.transaction_type IS DISTINCT FROM 'manual'
       AND v_transaction.bank_account_id <> v_target.bank_account
       AND NOT public.bank_sync_accounts_match(p_transaction_id,v_target.bank_account) THEN
      RAISE EXCEPTION 'PAIRING_BANK_ACCOUNT_MISMATCH';
    END IF;
  END IF;

  UPDATE eshop.transactions SET payment_info = p_payment_info_id WHERE id = p_transaction_id;
  DELETE FROM eshop.cancellation_receipt_review
  WHERE transaction_id=p_transaction_id AND reviewed_at IS NULL;
  IF v_transaction.amount>0 AND p_payment_info_id IS NOT NULL THEN
    INSERT INTO eshop.cancellation_receipt_review(transaction_id,order_id)
    SELECT p_transaction_id,o.id FROM eshop.orders o WHERE o.payment_info=p_payment_info_id
      AND o.state<>'storno' AND EXISTS(SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=o.id)
    ON CONFLICT(transaction_id) DO NOTHING;
  END IF;

  IF v_old_payment_info_id IS NOT NULL THEN
    PERFORM public.refresh_payment_info_totals_internal(v_old_payment_info_id);
    SELECT o.id INTO v_order_id FROM eshop.orders o WHERE o.payment_info = v_old_payment_info_id;
    IF v_order_id IS NOT NULL THEN
      PERFORM public.reconcile_order_payment_internal_v1(v_order_id,v_payment_reason);
      IF v_bank_refund THEN PERFORM public.record_payment_fact_sync_internal(v_order_id); END IF;
    END IF;
  END IF;

  IF p_payment_info_id IS NOT NULL THEN
    PERFORM public.refresh_payment_info_totals_internal(p_payment_info_id);
    SELECT o.id INTO v_order_id FROM eshop.orders o WHERE o.payment_info = p_payment_info_id;
    IF v_order_id IS NOT NULL THEN
      PERFORM public.reconcile_order_payment_internal_v1(v_order_id,v_payment_reason);
      IF v_bank_refund THEN PERFORM public.record_payment_fact_sync_internal(v_order_id); END IF;
      IF v_transaction.amount>0 AND v_transaction.transaction_type IS DISTINCT FROM 'manual'
        AND v_transaction.ingest_source IS DISTINCT FROM 'manual' THEN
        PERFORM public.publish_form_measurement_event_internal('order_fully_paid',v_order_id);
      END IF;
      IF v_transaction.amount>0 AND p_method<>'manual_cash_correction' AND NOT EXISTS(
        SELECT 1 FROM eshop.transaction_pairing_events e
        WHERE e.transaction_snapshot_id=p_transaction_id
          AND (p_payment_info_id IN (e.old_payment_info_id,e.new_payment_info_id) OR e.method='manual_cash_correction')
      ) AND NOT (v_transaction.transaction_type IS NOT DISTINCT FROM 'manual' AND EXISTS(
        SELECT 1 FROM eshop.transaction_pairing_events e
        WHERE e.method='exact_cash_correction' AND e.details->>'correctionTransactionId'=p_transaction_id::text
      )) THEN
        SELECT * INTO STRICT v_payment_movement
        FROM public.payment_transaction_movements_internal(p_payment_info_id) m
        WHERE m.transaction_id=p_transaction_id;
        IF NOT v_payment_movement.is_refund AND NOT v_payment_movement.voided THEN
          v_received_at:=coalesce(v_payment_movement.occurred_at,transaction_timestamp());
          PERFORM public.emit_payment_received_webhook_internal(v_order_id,'transaction:'||p_transaction_id,
            CASE WHEN EXISTS(SELECT 1 FROM eshop.bank_accounts WHERE id=v_transaction.bank_account_id AND upper(type)='CASH')
              THEN 'cash' ELSE 'bank_transfer' END,
            v_payment_movement.amount,upper(trim(v_payment_movement.currency)),v_received_at,
            coalesce(v_received_at>public.payment_due_at_internal(
              coalesce(v_target.paid,0)-coalesce(v_target.returned,0),
              v_target.deposit_amount,v_target.deposit_deadline,v_target.deadline),false),false);
        END IF;
      END IF;
    END IF;
  END IF;


  IF v_old_payment_info_id IS DISTINCT FROM p_payment_info_id THEN
    PERFORM public.notification_center_prepared_invalidate(e.id) FROM public.notification_center_events e
     JOIN eshop.orders o ON o.occasion=e.occasion AND o.id=(e.data->>'orderId')::bigint
     WHERE e.kind='order_payment_received' AND e.data->>'paymentFact'='transaction:'||p_transaction_id AND o.payment_info=v_old_payment_info_id;
    UPDATE public.notification_center_events e SET status='resolved' FROM eshop.orders o
     WHERE e.kind='order_payment_received' AND e.data->>'paymentFact'='transaction:'||p_transaction_id
      AND o.id=(e.data->>'orderId')::bigint AND o.occasion=e.occasion AND o.payment_info=v_old_payment_info_id;
    IF p_payment_info_id IS NOT NULL AND v_transaction.amount>0 THEN
      FOR v_order_id IN SELECT id FROM eshop.orders WHERE payment_info=p_payment_info_id LOOP
       PERFORM public.notification_center_payment_fact_internal(v_order_id,'transaction',p_transaction_id::text,
        v_transaction.amount,upper(trim(v_transaction.currency::text)),coalesce(v_transaction.date AT TIME ZONE 'UTC',now()),
        EXISTS(SELECT 1 FROM eshop.transaction_pairing_events WHERE transaction_id=p_transaction_id AND new_payment_info_id IS NOT NULL));
      END LOOP;
    END IF;
  END IF;
  PERFORM public.notify_cancellation_payment_review_internal(o.id,p_transaction_id)
  FROM eshop.orders o WHERE o.payment_info IN (v_old_payment_info_id,p_payment_info_id)
    OR o.id=ANY(v_cancellation_orders);

  INSERT INTO eshop.transaction_pairing_events (
    transaction_snapshot_id, transaction_id, old_payment_info_id,
    new_payment_info_id, action, method, actor_id, actor_kind, details
  ) VALUES (
    p_transaction_id, p_transaction_id, v_old_payment_info_id,
    p_payment_info_id, CASE WHEN p_payment_info_id IS NULL THEN 'unpaired' ELSE 'paired' END,
    p_method, auth.uid(), p_actor_kind, COALESCE(p_details, '{}'::jsonb)
  );

  RETURN jsonb_build_object('status', CASE WHEN p_payment_info_id IS NULL THEN 'unpaired' ELSE 'paired' END,
    'transaction_id', p_transaction_id, 'payment_info_id', p_payment_info_id);
END;
$$;

REVOKE ALL ON FUNCTION public.apply_transaction_pairing(bigint,bigint,text,text,jsonb)
  FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: eshop_orders/recalculate_order_payment_status.sql
-- One financial eligibility decision for bank facts and actual product changes.
-- Callers own authorization; this private invoker owns no history snapshots.
CREATE OR REPLACE FUNCTION public.reconcile_order_payment_internal_v1(p_order_id bigint, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY INVOKER
SET search_path = public, extensions
AS $$
DECLARE
    v_order eshop.orders;
    v_payment eshop.payment_info;
    v_eligible boolean;
    v_was_eligible boolean;
    v_transition jsonb;
    v_final_state text;
    v_final_version bigint;
    v_promote boolean;
BEGIN
    IF p_reason IS NULL OR p_reason NOT IN ('payment_fact','product_edit','refund_fact') THEN
        RAISE EXCEPTION 'INVALID_PAYMENT_RECONCILIATION_REASON';
    END IF;
    PERFORM public.lock_order_capacity_scope_internal(ARRAY[p_order_id]);
    SELECT * INTO v_order FROM eshop.orders WHERE id=p_order_id FOR UPDATE;
    SELECT * INTO v_payment FROM eshop.payment_info WHERE id=v_order.payment_info FOR UPDATE;
    v_was_eligible := coalesce(v_order.state IN ('paid','sent'),false);
    -- Online payment prices are immutable at the mutation boundary. A seat-only
    -- edit still invalidates queued content, without reinterpreting provider facts.
    IF p_reason='product_edit' AND public.payment_method_is_online_internal(v_payment.payment_method)
       AND v_order.state IN ('created','ordered','expired','paid','sent') THEN
        PERFORM public.cancel_order_email_intents(p_order_id);
        UPDATE eshop.orders SET email_payment_version=email_payment_version+1,updated_at=now()
        WHERE id=p_order_id RETURNING email_payment_version INTO v_final_version;
        PERFORM public.enqueue_paid_order_tickets(p_order_id);
        PERFORM public.enqueue_order_wallet_internal(p_order_id);
        RETURN jsonb_build_object('previous_state',v_order.state,'final_state',v_order.state,
            'eligibility_changed',false,'email_payment_version',v_final_version);
    END IF;
    -- Provider facts and non-admission shells retain their existing owners.
    IF v_payment.id IS NULL OR public.payment_method_is_online_internal(v_payment.payment_method)
       OR v_order.state NOT IN ('created','ordered','expired','paid','sent') THEN
        RETURN jsonb_build_object('previous_state',v_order.state,'final_state',v_order.state,
            'eligibility_changed',false,'email_payment_version',v_order.email_payment_version);
    END IF;

    IF p_reason='refund_fact' AND v_order.state IN ('storno','expired') THEN
        RETURN jsonb_build_object('previous_state',v_order.state,'final_state',v_order.state,
            'eligibility_changed',false,'email_payment_version',v_order.email_payment_version);
    END IF;

    IF p_reason='product_edit' THEN
        PERFORM public.ensure_order_payment_instructions_internal(p_order_id);
        SELECT * INTO v_payment FROM eshop.payment_info WHERE id=v_order.payment_info;
    END IF;

    -- The saved deposit is a commercial snapshot, capped by the current price.
    v_eligible := coalesce(v_order.price,0)<=0 OR (coalesce(v_payment.paid,0)-coalesce(v_payment.returned,0)+public.cancellation_participation_delta_internal(v_payment.id))>=
        least(coalesce(v_payment.deposit_amount,v_order.price),v_order.price);
    IF public.cancellation_has_pending_allocation_internal(v_payment.id) THEN
        v_eligible := v_was_eligible;
    END IF;
    v_promote := v_eligible AND NOT v_was_eligible;

    IF p_reason='product_edit' OR v_eligible IS DISTINCT FROM v_was_eligible THEN
        PERFORM public.cancel_order_email_intents(p_order_id);
        -- The paid primitive owns the single version bump when promoting.
        IF NOT v_promote THEN
            UPDATE eshop.orders SET email_payment_version=email_payment_version+1,updated_at=now()
            WHERE id=p_order_id;
        END IF;
    END IF;

    IF v_promote THEN
        -- Reuse the existing atomic primitive and delivery boundary. A failed
        -- receipt must abort its outer pairing or receipted product command.
        v_transition := public.update_order_and_tickets_to_paid(p_order_id);
        IF v_transition->>'code' IS DISTINCT FROM '200' THEN
            RAISE EXCEPTION 'ORDER_PAID_TRANSITION_FAILED: %',
                coalesce(v_transition->>'message','invalid transition receipt');
        END IF;
    ELSIF NOT v_eligible AND v_was_eligible THEN
        UPDATE eshop.orders SET state='ordered',updated_at=now() WHERE id=p_order_id;
        UPDATE eshop.tickets t SET state='ordered',updated_at=now()
        FROM eshop.order_product_ticket opt
        WHERE opt.ticket=t.id AND opt."order"=p_order_id AND t.state IN ('paid','sent');
    ELSIF p_reason='product_edit' THEN
        -- An eligible paid order needs the edited content at its final version.
        -- Already sent admission stays sent; used/cancelled tickets stay intact.
        PERFORM public.enqueue_paid_order_tickets(p_order_id);
    END IF;

    -- Cancellation above invalidates the old reminder version. Rebuild only this
    -- payment's eligible reminders, including the balance after a paid deposit.
    IF p_reason='product_edit' OR v_eligible IS DISTINCT FROM v_was_eligible THEN
        PERFORM public.queue_payment_reminders_internal(v_order.occasion,v_payment.id);
    END IF;

    PERFORM public.enqueue_order_wallet_internal(p_order_id);
    PERFORM public.notification_center_order_state_internal(p_order_id);
    SELECT state,email_payment_version INTO v_final_state,v_final_version FROM eshop.orders WHERE id=p_order_id;
    RETURN jsonb_build_object('previous_state',v_order.state,'final_state',v_final_state,
        'eligibility_changed',v_eligible IS DISTINCT FROM v_was_eligible,
        'email_payment_version',v_final_version);
END;
$$;
REVOKE ALL ON FUNCTION public.reconcile_order_payment_internal_v1(bigint,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.reconcile_order_payment_internal_v1(bigint,text) TO postgres,service_role;

CREATE OR REPLACE FUNCTION public.recalculate_order_payment_status(p_order_id bigint)
RETURNS void
LANGUAGE plpgsql SECURITY INVOKER
SET search_path = public, extensions
AS $$
BEGIN
    PERFORM public.reconcile_order_payment_internal_v1(p_order_id,'payment_fact');
END;
$$;

-- SOURCE: emails/queue_payment_reminders.sql
CREATE OR REPLACE FUNCTION public.queue_payment_reminders_internal(p_occasion_id BIGINT, p_payment_info_id BIGINT)
RETURNS VOID
SET search_path = public, extensions AS $$
-- NULL payment scope is reserved for explicit occasion-wide settings changes.
-- Checkout and deadline changes only replace reminders for their own payment.
BEGIN
  IF public.is_demo_occasion(p_occasion_id) THEN RETURN; END IF;

  UPDATE public.email_messages SET workflow_state='cancelled',last_error='reminder_superseded',lease_token=NULL,lease_until=NULL
  WHERE ((p_payment_info_id IS NULL AND occasion=p_occasion_id) OR order_id IN (SELECT id FROM eshop.orders WHERE payment_info IN (SELECT payment_info FROM eshop.orders WHERE occasion=p_occasion_id AND (p_payment_info_id IS NULL OR payment_info=p_payment_info_id)))) AND message_kind='order_reminder' AND workflow_state IN ('pending','retry_wait','blocked','preparing');
  UPDATE eshop.payment_info pi SET email_reminder_version=email_reminder_version+1
  WHERE EXISTS(SELECT 1 FROM eshop.orders o WHERE o.payment_info=pi.id AND o.occasion=p_occasion_id AND (p_payment_info_id IS NULL OR pi.id=p_payment_info_id));

  PERFORM public.enqueue_order_email('TICKET_ORDER_REMINDER',jsonb_build_object(
      'systemOrderDelivery', 'payment_reminder', 'order_id', o.id
    ),occ.organization,o.occasion,occ.unit,pi.deadline - make_interval(secs=>coalesce((f.data->>'reminder_interval_seconds')::bigint,(form_settings.feature->>'reminder_interval_seconds')::bigint,86400))) FROM eshop.payment_info pi
  JOIN
    eshop.orders o ON pi.id = o.payment_info
  JOIN
    public.occasions occ ON o.occasion = occ.id

  LEFT JOIN LATERAL (
      SELECT elem AS feature
      FROM jsonb_array_elements(occ.features) elem
      WHERE elem->>'code' = 'form'
  ) form_settings ON TRUE

  LEFT JOIN public.forms f ON f.id = o.form
  WHERE
    o.payment_info IN (SELECT payment_info FROM eshop.orders WHERE occasion=p_occasion_id AND (p_payment_info_id IS NULL OR payment_info=p_payment_info_id))
    AND o.state = 'ordered'
    AND pi.payment_method='bank' AND public.payment_collection_action_internal(o.id)->'allowed'='true'::jsonb
    AND pi.data#>>'{payment_policy,mode}' IS DISTINCT FROM 'none'
    AND pi.deadline IS NOT NULL

    AND (pi.data->>'current_version_reminded')::boolean IS NOT TRUE

    AND (form_settings.feature->>'is_enabled')::boolean IS TRUE

    AND COALESCE((f.data->>'is_reminder_enabled')::boolean, (form_settings.feature->>'reminder_is_enabled')::boolean, TRUE) IS TRUE;

  PERFORM public.enqueue_order_email('TICKET_ORDER_REMINDER',jsonb_build_object(
      'systemOrderDelivery', 'payment_reminder', 'order_id', o.id,
      'is_deposit_reminder', true
    ),occ.organization,o.occasion,occ.unit,(occ.start_time - make_interval(days => (deposit_settings.feature->>'deposit_deadline_days')::int)) - make_interval(secs=>coalesce((f.data->>'reminder_interval_seconds')::bigint,(form_settings.feature->>'reminder_interval_seconds')::bigint,86400))) FROM eshop.payment_info pi
  JOIN
    eshop.orders o ON pi.id = o.payment_info
  JOIN
    public.occasions occ ON o.occasion = occ.id

  LEFT JOIN LATERAL (
      SELECT elem AS feature
      FROM jsonb_array_elements(occ.features) elem
      WHERE elem->>'code' = 'deposit'
  ) deposit_settings ON TRUE

  LEFT JOIN LATERAL (
      SELECT elem AS feature
      FROM jsonb_array_elements(occ.features) elem
      WHERE elem->>'code' = 'form'
  ) form_settings ON TRUE
  LEFT JOIN public.forms f ON f.id = o.form
  WHERE
    o.payment_info IN (SELECT payment_info FROM eshop.orders WHERE occasion=p_occasion_id AND (p_payment_info_id IS NULL OR payment_info=p_payment_info_id))
    -- Schedule the balance reminder before deposit payment, as order creation always did.
    AND o.state IN ('ordered','paid')
    AND pi.payment_method='bank' AND public.payment_collection_action_internal(o.id)->'allowed'='true'::jsonb
    AND pi.data#>>'{payment_policy,mode}' IS DISTINCT FROM 'none'
    AND pi.deposit_amount IS NOT NULL
    AND coalesce(pi.paid,0)-coalesce(pi.returned,0)+public.cancellation_participation_delta_internal(pi.id) < pi.amount

    AND (deposit_settings.feature->>'is_enabled')::boolean IS TRUE

    AND (deposit_settings.feature->>'deposit_deadline') IS DISTINCT FROM 'on_site'

    AND (deposit_settings.feature->>'deposit_deadline_days') IS NOT NULL

    AND occ.start_time IS NOT NULL

    AND (form_settings.feature->>'is_enabled')::boolean IS TRUE
    AND COALESCE((f.data->>'is_reminder_enabled')::boolean, (form_settings.feature->>'reminder_is_enabled')::boolean, TRUE) IS TRUE;

END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION public.queue_payment_reminders_internal(bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Preserve the published occasion-wide scheduling boundary and interval argument.
CREATE OR REPLACE FUNCTION public.queue_payment_reminders(p_occasion_id BIGINT,p_seconds_before_deadline BIGINT)
RETURNS void LANGUAGE sql SET search_path=public,extensions AS $$
 SELECT public.queue_payment_reminders_internal(p_occasion_id,NULL);
$$;

-- SOURCE: eshop/get_report_ws.sql
CREATE OR REPLACE FUNCTION public.get_report_ws(occasion_link text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE r jsonb; invalid_payment boolean;
BEGIN
  WITH scope AS MATERIALIZED (
    SELECT o.id, o.title FROM public.occasions o
    JOIN public.user_info u ON u.organization = o.organization AND u.id = auth.uid()
    WHERE o.id = public.resolve_occasion_link_internal(occasion_link) AND public.can_read_orders(o.id)
  ), orders_scope AS MATERIALIZED (
    SELECT o.* FROM eshop.orders o JOIN scope s ON s.id = o.occasion WHERE o.state IS DISTINCT FROM 'stock'
  ), payments AS MATERIALIZED (
    SELECT p.* FROM eshop.payment_info p
    WHERE p.id IN (
      SELECT payment_info FROM orders_scope
      UNION SELECT i.payment_info_id FROM orders_scope o JOIN eshop.cancellation_cases c ON c.order_id=o.id
      JOIN eshop.cancellation_payment_instructions i ON i.case_id=c.id
    )
  ), invalid AS (
    SELECT EXISTS (SELECT 1 FROM payments p JOIN eshop.orders o ON o.payment_info = p.id
      WHERE o.occasion IS DISTINCT FROM (SELECT id FROM scope)
         OR o.currency_code IS DISTINCT FROM p.currency_code) AS value
  ), transactions_scope AS MATERIALIZED (
    SELECT t.* FROM payments p CROSS JOIN LATERAL public.payment_transaction_movements_internal(p.id) t
    WHERE t.currency=p.currency_code AND NOT t.voided
  ), stripe_movements AS MATERIALIZED (
    SELECT m.*,p.id AS payment_info_id FROM payments p
    CROSS JOIN LATERAL public.provider_payment_movements_internal(p.id) m WHERE m.currency=p.currency_code::text
  ), financial_totals AS MATERIALIZED (
    SELECT p.id,t.* FROM payments p CROSS JOIN LATERAL public.payment_financial_totals_internal(p.id) t
  ), stripe_money AS (
    SELECT payment_info_id,(coalesce(sum(amount_minor) FILTER(WHERE kind='payment'),0)/100)::numeric(30,2) AS received,
     (coalesce(sum(amount_minor) FILTER(WHERE kind='refund'),0)/100)::numeric(30,2) AS returned
    FROM stripe_movements GROUP BY payment_info_id
  ), documented_receipts AS MATERIALIZED (
    SELECT t.amount,t.currency,coalesce(t.transaction_type='manual',false) is_manual,
     (t.date AT TIME ZONE 'UTC')::date AS occurred_on
    FROM orders_scope o JOIN eshop.cancellation_external_receipts r ON r.order_id=o.id
    JOIN eshop.transactions t ON t.id=r.transaction_id
  ), order_days AS (
    SELECT (created_at AT TIME ZONE 'Europe/Prague')::date AS day,currency_code::text AS currency,count(*) AS count
    FROM orders_scope GROUP BY 1,2
  ), payment_days AS (
    SELECT day,currency,sum(received)::text AS received,sum(returned)::text AS returned FROM (
     SELECT occurred_at::date AS day,currency::text AS currency,
      coalesce(sum(amount) FILTER (WHERE NOT is_refund),0) AS received,
      coalesce(-sum(amount) FILTER (WHERE is_refund),0) AS returned
      FROM transactions_scope GROUP BY 1,2
     UNION ALL
     SELECT occurred_on,currency::text,sum(amount),0 FROM documented_receipts GROUP BY 1,2
     UNION ALL
     SELECT (occurred_at AT TIME ZONE 'Europe/Prague')::date,currency,
      (coalesce(sum(amount_minor) FILTER(WHERE kind='payment'),0)/100)::numeric(30,2),
      (coalesce(sum(amount_minor) FILTER(WHERE kind='refund'),0)/100)::numeric(30,2) FROM stripe_movements GROUP BY 1,2
    ) facts GROUP BY day,currency
  ), manual AS (
    SELECT t.payment_info, sum(t.amount) FILTER (WHERE t.transaction_type = 'manual') AS received
    FROM eshop.transactions t JOIN payments p ON p.id=t.payment_info
    JOIN LATERAL public.payment_transaction_movements_internal(p.id) m ON m.transaction_id=t.id
    WHERE NOT m.voided AND NOT m.is_refund GROUP BY t.payment_info
  ), order_money AS (
    SELECT currency_code AS currency, sum(coalesce(price,0)) AS value
    FROM orders_scope GROUP BY currency_code
  ), payment_money AS (
    SELECT p.currency_code AS currency, sum(coalesce(ft.gross_received,0)) AS received,
      sum(coalesce(ft.refunded,0)) AS returned, sum(coalesce(m.received,0)) AS manual,
      sum(coalesce(sm.received,0)) AS stripe_received,sum(coalesce(sm.returned,0)) AS stripe_refunded,
      sum(coalesce(ft.disputed,0)) AS disputed,sum(coalesce(p.paid_externally,0)) AS external_unattributed,
      bool_or(p.deposit_amount IS NOT NULL) AS deposits,
      sum(CASE WHEN p.deposit_amount IS NOT NULL THEN least(coalesce(ft.gross_received,0),p.deposit_amount) ELSE 0 END) AS deposit,
      sum(CASE WHEN p.deposit_amount IS NOT NULL THEN greatest(coalesce(ft.gross_received,0)-p.deposit_amount,0) ELSE 0 END) AS beyond,
      sum(CASE WHEN p.deposit_amount IS NOT NULL THEN least(coalesce(ft.net_received,0)+public.cancellation_participation_delta_internal(p.id),p.deposit_amount) ELSE 0 END) AS deposit_net,
      sum(CASE WHEN p.deposit_amount IS NOT NULL THEN greatest(coalesce(ft.net_received,0)+public.cancellation_participation_delta_internal(p.id)-p.deposit_amount,0) ELSE 0 END) AS beyond_net
    FROM payments p LEFT JOIN manual m ON m.payment_info=p.id LEFT JOIN stripe_money sm ON sm.payment_info_id=p.id
     LEFT JOIN financial_totals ft ON ft.id=p.id GROUP BY p.currency_code
  ), documented_money AS (
    SELECT currency,sum(amount) AS received,coalesce(sum(amount) FILTER(WHERE is_manual),0) AS manual
    FROM documented_receipts GROUP BY currency
  ), money AS (
    SELECT coalesce(o.currency,p.currency,d.currency)::text AS currency, coalesce(o.value,0) AS value,
      coalesce(p.received,0)+coalesce(d.received,0) AS received, coalesce(p.returned,0) AS returned,
      coalesce(p.manual,0)+coalesce(d.manual,0) AS manual, coalesce(p.deposits,false) AS deposits,
      coalesce(p.stripe_received,0) AS stripe_received,coalesce(p.stripe_refunded,0) AS stripe_refunded,
      coalesce(p.disputed,0) AS disputed,coalesce(p.external_unattributed,0) AS external_unattributed,
      coalesce(p.deposit,0) AS deposit, coalesce(p.beyond,0) AS beyond,
      coalesce(p.deposit_net,0) AS deposit_net,coalesce(p.beyond_net,0) AS beyond_net
    FROM order_money o FULL JOIN payment_money p USING(currency) FULL JOIN documented_money d USING(currency)
  ), ticket_scope AS (
    SELECT t.* FROM eshop.tickets t JOIN scope s ON s.id=t.occasion
    WHERE EXISTS (SELECT 1 FROM eshop.order_product_ticket i JOIN orders_scope o ON o.id=i."order" WHERE i.ticket=t.id)
  ), valid_orders AS MATERIALIZED (
    SELECT * FROM orders_scope WHERE state IS DISTINCT FROM 'storno' AND state IS DISTINCT FROM 'waitlisted'
  ), valid_tickets AS MATERIALIZED (
    SELECT t.* FROM ticket_scope t
    WHERE t.state IS DISTINCT FROM 'storno' AND EXISTS (
      SELECT 1 FROM eshop.order_product_ticket i JOIN valid_orders o ON o.id=i."order"
      WHERE i.ticket=t.id
    )
  ), valid_order_days AS (
    SELECT (created_at AT TIME ZONE 'Europe/Prague')::date AS day,currency_code::text AS currency,count(*) AS count
    FROM valid_orders GROUP BY 1,2
  ), ticket_order_dates AS (
    SELECT DISTINCT ON (t.id) t.id,CASE WHEN EXISTS(SELECT 1 FROM eshop.ticket_batch_items b WHERE b.ticket_id=t.id AND b.sale_order_id=o.id) THEN o.created_at ELSE t.created_at END AS created_at,o.currency_code
    FROM ticket_scope t JOIN eshop.order_product_ticket i ON i.ticket=t.id
    JOIN orders_scope o ON o.id=i."order"
    ORDER BY t.id,o.created_at,o.id
  ), valid_ticket_order_dates AS (
    SELECT DISTINCT ON (t.id) t.id,CASE WHEN EXISTS(SELECT 1 FROM eshop.ticket_batch_items b WHERE b.ticket_id=t.id AND b.sale_order_id=o.id) THEN o.created_at ELSE t.created_at END AS created_at,o.currency_code
    FROM valid_tickets t JOIN eshop.order_product_ticket i ON i.ticket=t.id
    JOIN valid_orders o ON o.id=i."order"
    ORDER BY t.id,o.created_at,o.id
  ), ticket_days AS (
    SELECT (created_at AT TIME ZONE 'Europe/Prague')::date AS day,
      currency_code::text AS currency,count(*) AS count
    FROM ticket_order_dates GROUP BY 1,2
  ), valid_ticket_days AS (
    SELECT (created_at AT TIME ZONE 'Europe/Prague')::date AS day,
      currency_code::text AS currency,count(*) AS count
    FROM valid_ticket_order_dates GROUP BY 1,2
  ), order_states AS (
    SELECT coalesce(state,'unknown') AS state,count(*) AS count FROM orders_scope GROUP BY 1
  ), ticket_states AS (
    SELECT coalesce(state,'unknown') AS state,count(*) AS count FROM ticket_scope GROUP BY 1
  ), spots AS (
    SELECT count(*) AS total,count(*) FILTER (WHERE order_product_ticket IS NOT NULL) AS occupied,
      count(*) FILTER (WHERE order_product_ticket IS NULL) AS free
    FROM eshop.spots WHERE occasion IN (SELECT id FROM scope)
  ), form_capacity AS (
    SELECT coalesce(sum(f.participant_capacity),0) AS total,
      coalesce(sum((public.get_form_capacity_snapshot_internal(f.id,statement_timestamp())->>'occupiedPeople')::bigint),0) AS occupied
    FROM public.forms f JOIN scope s ON s.id=f.occasion
    WHERE f.participant_capacity IS NOT NULL
  ), confirmed_products AS (
    SELECT i.product,count(*) AS confirmed_count
    FROM orders_scope o JOIN eshop.order_product_ticket i ON i."order"=o.id
    WHERE o.state IN ('paid','sent','used') GROUP BY i.product
  ), seating_plans AS MATERIALIZED (
    SELECT b.id,b.occasion FROM eshop.blueprints b JOIN scope s ON s.id=b.occasion
    WHERE EXISTS (SELECT 1 FROM public.blueprint_seating_sources_internal(b.id))
  ), seat_capacity AS (
    SELECT sp.product,count(*) FILTER (WHERE sb.blocked IS NOT TRUE) AS capacity
    FROM eshop.spots sp JOIN seating_plans b ON b.id=sp.blueprint AND b.occasion=sp.occasion
    JOIN confirmed_products c ON c.product=sp.product
    LEFT JOIN eshop.blueprint_seat_bindings sb ON sb.spot=sp.id AND sb.blueprint=b.id
    GROUP BY sp.product
  ), products AS (
    SELECT p.id::text AS product_id,coalesce(p.title,'') AS product_title,
      pt.id::text AS type_id,pt.title AS type_title,c.confirmed_count,
      CASE WHEN p.occasion IN (SELECT id FROM scope) THEN least(
        -- Shared stock is a pool limit, not a capacity allocated to this row.
        CASE WHEN EXISTS (
          SELECT 1 FROM eshop.product_inventory_contexts pic WHERE pic.product=p.id
        ) AND NOT EXISTS (
          SELECT 1 FROM eshop.product_inventory_contexts own
          JOIN eshop.product_inventory_contexts other
            ON other.inventory_context=own.inventory_context AND other.product<>own.product
          WHERE own.product=p.id
        ) THEN (public.blueprint_product_availability_internal(p.id)->>'capacity')::bigint
          WHEN p.maximum>0 THEN p.maximum
        END,
        -- Assigned seating is an additional ceiling for seat-only products.
        CASE WHEN NOT EXISTS (
          SELECT 1 FROM eshop.blueprint_area_bindings a JOIN seating_plans b ON b.id=a.blueprint
          WHERE a.product=p.id
        ) THEN sc.capacity END
      ) END AS capacity
    FROM confirmed_products c JOIN eshop.products p ON p.id=c.product
    LEFT JOIN eshop.product_types pt ON pt.id=p.product_type
    LEFT JOIN seat_capacity sc ON sc.product=p.id
  ), warnings AS (
    SELECT 'missing_order_price' AS code,count(*) AS count FROM orders_scope WHERE price IS NULL AND state IS DISTINCT FROM 'waitlisted' HAVING count(*)>0
    UNION ALL SELECT 'transaction_currency_mismatch',count(*) FROM eshop.transactions t JOIN payments p ON p.id=t.payment_info WHERE t.currency<>p.currency_code HAVING count(*)>0
    UNION ALL SELECT 'negative_other_received',count(*) FROM money WHERE received-manual<0 HAVING count(*)>0
    UNION ALL SELECT 'external_unattributed',count(*) FROM payments WHERE coalesce(paid_externally,0)<>0 HAVING count(*)>0
    UNION ALL SELECT 'payment_total_without_ledger',count(*) FROM payments p JOIN financial_totals ft ON ft.id=p.id
     WHERE coalesce(p.paid,0)<>ft.gross_received OR coalesce(p.returned,0)<>ft.refunded HAVING count(*)>0
  )
  SELECT jsonb_build_object(
    'schema_version',1,'occasion',jsonb_build_object('id',s.id::text,'title',coalesce(s.title,'')),
    'generated_at',to_char(statement_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'spots',(SELECT to_jsonb(spots) FROM spots),
    'form_capacity',(SELECT to_jsonb(form_capacity) FROM form_capacity),
    'orders',jsonb_build_object('total',(SELECT count(*) FROM orders_scope),'by_state',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY state) FROM order_states x),'[]'::jsonb)),
    'tickets',jsonb_build_object('total',(SELECT count(*) FROM ticket_scope),'by_state',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY state) FROM ticket_states x),'[]'::jsonb)),
    'valid',jsonb_build_object(
      'orders',jsonb_build_object('total',(SELECT count(*) FROM valid_orders),'by_state',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY state) FROM (SELECT coalesce(state,'unknown') AS state,count(*) AS count FROM valid_orders GROUP BY 1) x),'[]'::jsonb)),
      'tickets',jsonb_build_object('total',(SELECT count(*) FROM valid_tickets),'by_state',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY state) FROM (SELECT coalesce(state,'unknown') AS state,count(*) AS count FROM valid_tickets GROUP BY 1) x),'[]'::jsonb)),
      'ticket_days',coalesce((SELECT jsonb_agg(to_jsonb(d) ORDER BY day,currency) FROM valid_ticket_days d),'[]'::jsonb),
      'order_days',coalesce((SELECT jsonb_agg(to_jsonb(d) ORDER BY day,currency) FROM valid_order_days d),'[]'::jsonb)
    ),
    'money_by_currency',coalesce((SELECT jsonb_agg(jsonb_build_object(
      'currency',currency,'current_order_value',value::text,'received',received::text,'returned',returned::text,
      'net_received',(received-returned)::text,'manual_received',manual::text,'other_received',(received-manual)::text,
      'has_deposits',deposits,'deposit_received_gross',deposit::text,'beyond_deposit_received_gross',beyond::text,
      'deposit_received_net',deposit_net::text,'beyond_deposit_received_net',beyond_net::text
    ) || CASE WHEN stripe_received>0 OR stripe_refunded>0 OR disputed>0 THEN jsonb_build_object(
      'stripe_received',stripe_received::numeric(30,2)::text,'stripe_refunded',stripe_refunded::numeric(30,2)::text,'disputed',disputed::numeric(30,2)::text,
      'available_after_disputes',greatest(received-returned-disputed,0)::numeric(30,2)::text) ELSE '{}'::jsonb END
      || CASE WHEN external_unattributed<>0 THEN jsonb_build_object('external_unattributed',external_unattributed::text) ELSE '{}'::jsonb END
     ORDER BY currency) FROM money),'[]'::jsonb),
    'timeline',jsonb_build_object(
      'order_timezone','Europe/Prague','payment_date_basis','bank_transaction_date_and_provider_occurrence',
      'tickets',coalesce((SELECT jsonb_agg(to_jsonb(d) ORDER BY day,currency) FROM ticket_days d),'[]'::jsonb),
      'orders',coalesce((SELECT jsonb_agg(to_jsonb(d) ORDER BY day) FROM order_days d),'[]'::jsonb),
      'payments',coalesce((SELECT jsonb_agg(to_jsonb(d) ORDER BY day,currency) FROM payment_days d),'[]'::jsonb)
    ),
    'discounts_by_currency',coalesce((SELECT jsonb_agg(to_jsonb(d) ORDER BY currency_code) FROM (
      SELECT d.currency_code,count(*) uses,sum(d.base_amount)::text base_amount,sum(d.discount_amount)::text discount_amount,sum(d.net_amount)::text net_amount
      FROM eshop.order_discounts d JOIN eshop.discount_codes c ON c.id=d.code_id WHERE c.occasion IN (SELECT id FROM scope) GROUP BY d.currency_code
    ) d),'[]'::jsonb),
    'products',coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY type_id,product_id) FROM products p),'[]'::jsonb),
     'ticket_batches', (SELECT jsonb_build_object('total',count(*),'available',count(*) FILTER(WHERE i.sale_order_id IS NULL AND t.state<>'storno'),
      'sold_active',count(*) FILTER(WHERE i.sale_order_id IS NOT NULL AND t.state<>'storno'),
      'voided_unsold',count(*) FILTER(WHERE i.sale_order_id IS NULL AND t.state='storno'),
      'cancelled_after_sale',count(*) FILTER(WHERE i.sale_order_id IS NOT NULL AND t.state='storno'))
      FROM eshop.ticket_batch_items i JOIN eshop.ticket_batches b ON b.id=i.batch_id JOIN eshop.tickets t ON t.id=i.ticket_id
      WHERE b.occasion IN(SELECT id FROM scope)),
    'warnings',coalesce((SELECT jsonb_agg(to_jsonb(w) ORDER BY code) FROM warnings w),'[]'::jsonb)
  ), invalid.value INTO r,invalid_payment FROM scope s CROSS JOIN invalid;
  IF r IS NULL THEN RETURN jsonb_build_object('code',403,'message','Report unavailable or access denied.'); END IF;
  IF invalid_payment THEN RETURN jsonb_build_object('code',409,'message','Report payment allocation is inconsistent.'); END IF;
  RETURN jsonb_build_object('code',200,'data',public.format_occasion_report_text(r),'report',r);
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object('code',500,'message','Report could not be generated.');
END;
$$;
REVOKE ALL ON FUNCTION public.get_report_ws(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_report_ws(text) TO authenticated;

-- SOURCE: payment_providers/collection_action.sql
-- Customer-facing collection eligibility is separate from financial history.
CREATE OR REPLACE FUNCTION public.payment_collection_action_internal(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; pi eshop.payment_info; oc public.occasions; policy jsonb; allowed boolean; reason text; fin record; template_audit jsonb; availability jsonb;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO pi FROM eshop.payment_info WHERE id=o.payment_info;
 IF pi.id IS NULL THEN RETURN jsonb_build_object('action','collect_payment','purpose','collect_payment','method',NULL,'sourceOrderId',o.id,'allowed',false,'policyRevision','0','reason','no_payment_identity'); END IF;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 IF NOT EXISTS(SELECT 1 FROM public.units WHERE id=oc.unit AND organization=oc.organization) THEN
  RETURN jsonb_build_object('action','collect_payment','purpose','collect_payment','method',pi.payment_method,'sourceOrderId',o.id,'allowed',false,'policyRevision','0','reason','payment_policy_scope_mismatch');
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.forms WHERE id=o.form AND occasion=o.occasion) THEN
  RETURN jsonb_build_object('action','collect_payment','purpose','collect_payment','method',pi.payment_method,'sourceOrderId',o.id,'allowed',false,'policyRevision','0','reason','collection_form_unavailable');
 END IF;
 policy:=public.resolve_payment_method_policy_internal(oc.organization,oc.unit);
 SELECT * INTO fin FROM public.payment_financial_totals_bulk_internal(ARRAY[pi.id]);
 availability:=public.form_payment_availability_internal(o.form);
 allowed:=coalesce(policy#>ARRAY['methods',pi.payment_method,'policyEnabled']='true'::jsonb,false)
  AND o.state IN ('ordered','created','paid','sent') AND pi.amount>coalesce(fin.net_received,0)+public.cancellation_participation_delta_internal(pi.id)
  AND NOT public.cancellation_has_pending_allocation_internal(pi.id)
  AND NOT coalesce(fin.invalid_identity,true) AND coalesce(fin.disputed,0)=0
  AND (pi.deadline>now() OR (pi.payment_method IN ('bank','cash') AND (pi.data#>>'{payment_policy,mode}'='none' OR pi.deposit_amount IS NOT NULL)))
  AND CASE WHEN public.payment_method_is_online_internal(pi.payment_method) THEN availability#>ARRAY['providers',pi.payment_method,'collectionAvailable']='true'::jsonb ELSE availability->'available' ? pi.payment_method END;
 template_audit:=public.payment_template_audit_internal(o.occasion);
 IF public.payment_method_is_online_internal(pi.payment_method) THEN
  allowed:=allowed AND template_audit->'compatible'='true'::jsonb AND (
   public.payment_method_policy_enabled_internal(oc.unit,'bank') OR template_audit->'reviewed'='true'::jsonb);
 END IF;
 reason:=CASE WHEN policy#>ARRAY['methods',pi.payment_method,'policyEnabled'] IS DISTINCT FROM 'true'::jsonb THEN 'method_policy_disabled'
  WHEN NOT coalesce(allowed,false) THEN 'collection_unavailable' END;
 RETURN jsonb_build_object('action','collect_payment','purpose','collect_payment','method',pi.payment_method,'sourceOrderId',o.id,
  'allowed',coalesce(allowed,false),'policyRevision',coalesce(policy#>>ARRAY['methods',pi.payment_method,'revision'],'0')||':'||coalesce(template_audit->>'revision',''),'reason',reason);
END $$;
REVOKE ALL ON FUNCTION public.payment_collection_action_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_orders/ensure_order_payment_instructions.sql
-- One owner for issuing payment instructions, at checkout and on repricing.
-- The authorized caller owns its transaction; no provider charge is dispatched.
CREATE OR REPLACE FUNCTION public.ensure_order_payment_instructions_internal(p_order_id bigint)
RETURNS jsonb
LANGUAGE plpgsql SECURITY INVOKER
SET search_path = public, extensions
AS $$
DECLARE o eshop.orders; pi eshop.payment_info; f public.forms;
 account eshop.bank_accounts; receiving_account bigint; unit_id bigint; org_id bigint;
 form_data jsonb; symbol bigint; reference text; recipient text;
BEGIN
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[p_order_id]);
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order_id FOR UPDATE;
 SELECT * INTO STRICT pi FROM eshop.payment_info WHERE id=o.payment_info FOR UPDATE;
 IF NOT public.payment_method_registered_internal(pi.payment_method) OR pi.payment_method IS NULL THEN
   RAISE EXCEPTION 'PAYMENT_METHOD_INVALID'; END IF;
 IF pi.amount IS DISTINCT FROM o.price OR pi.currency_code IS DISTINCT FROM o.currency_code THEN
   RAISE EXCEPTION 'PAYMENT_ORDER_AMOUNT_MISMATCH'; END IF;
 IF pi.payment_method<>'bank' AND (pi.bank_account IS NOT NULL
   OR pi.variable_symbol IS NOT NULL OR pi.creditor_reference IS NOT NULL) THEN
   RAISE EXCEPTION 'STRIPE_BANK_INSTRUCTIONS_FORBIDDEN'; END IF;
 -- Stripe creates references/attempts through its provider lifecycle. Bank
 -- instructions must never be fabricated for a card payment or a free order.
 IF pi.amount>0 AND pi.amount>coalesce(pi.paid,0)-coalesce(pi.returned,0)+public.cancellation_participation_delta_internal(pi.id) AND pi.payment_method='bank' THEN
   SELECT * INTO STRICT f FROM public.forms WHERE id=o.form;
   SELECT unit,organization INTO unit_id,org_id FROM public.occasions WHERE id=o.occasion;
   IF NOT coalesce(public.payment_method_policy_enabled_internal(unit_id,'bank'),false) THEN RAISE EXCEPTION 'PAYMENT_METHOD_POLICY_DISABLED'; END IF;
   IF pi.bank_account IS NULL THEN
     IF pi.variable_symbol IS NOT NULL OR pi.creditor_reference IS NOT NULL THEN
       RAISE EXCEPTION 'PAYMENT_RECIPIENT_REQUIRED'; END IF;
     form_data:=public.get_effective_form_data(f.id);
     IF coalesce(form_data#>'{payments,bankEnabled}','false'::jsonb)<>'true'::jsonb THEN
       RAISE EXCEPTION 'BANK_PAYMENT_NOT_CONFIGURED'; END IF;
     SELECT b.id INTO receiving_account
     FROM eshop.unit_bank_accounts uba JOIN eshop.bank_accounts b ON b.id=uba.bank_account
     WHERE uba.unit=unit_id AND (f.bank_account IS NULL OR b.id=f.bank_account)
       AND b.supported_currencies @> ARRAY[trim(pi.currency_code)]
       AND b.type IS DISTINCT FROM 'CASH'
     ORDER BY uba.priority ASC,b.id ASC LIMIT 1;
     IF receiving_account IS NULL THEN
       RAISE EXCEPTION '%',jsonb_build_object('code',1018,
         'message','No available bank account supports the required currency',
         'required_currency',pi.currency_code)::text;
     END IF;
     UPDATE eshop.payment_info SET bank_account=receiving_account WHERE id=pi.id;
     pi.bank_account:=receiving_account;
   END IF;
   SELECT * INTO STRICT account FROM eshop.bank_accounts WHERE id=pi.bank_account FOR SHARE;
   -- Existing references retain their receiving account across price changes.
   IF pi.variable_symbol IS NULL THEN
     IF NOT EXISTS(SELECT 1 FROM eshop.unit_bank_accounts uba
       WHERE uba.unit=unit_id AND uba.bank_account=account.id)
       OR NOT account.supported_currencies @> ARRAY[trim(pi.currency_code)]
       OR account.type='CASH' THEN
       RAISE EXCEPTION 'BANK_PAYMENT_NOT_CONFIGURED'; END IF;
     IF public.payment_reference_scope_enabled_internal(f.id) THEN
       symbol:=public.reserve_order_payment_reference_internal(pi.id,f.id);
     ELSE
       symbol:=public.generate_payment_variable_symbol(account.id,f.id);
     END IF;
     UPDATE eshop.payment_info SET variable_symbol=symbol WHERE id=pi.id;
     pi.variable_symbol:=symbol;
   END IF;
   recipient:=nullif(trim(account.creditor_name),'');
   IF trim(pi.currency_code)='EUR' THEN
     IF recipient IS NULL THEN
       SELECT left(trim(regexp_replace(title,'[[:space:][:cntrl:]]+',' ','g')),70)
       INTO recipient FROM public.organizations WHERE id=org_id;
     END IF;
     IF recipient IS NULL OR length(recipient) NOT BETWEEN 1 AND 70 THEN
       RAISE EXCEPTION 'EUR_CREDITOR_NAME_REQUIRED'; END IF;
     IF account.account_number IS NULL OR NOT public.is_valid_iban(account.account_number) THEN
       RAISE EXCEPTION 'EUR_VALID_IBAN_REQUIRED'; END IF;
     IF pi.creditor_reference IS NULL THEN
       reference:=public.generate_creditor_reference(pi.variable_symbol);
       UPDATE eshop.payment_info SET creditor_reference=reference WHERE id=pi.id;
       pi.creditor_reference:=reference;
     END IF;
   END IF;
 ELSIF pi.bank_account IS NOT NULL THEN
   SELECT * INTO account FROM eshop.bank_accounts WHERE id=pi.bank_account;
   recipient:=account.creditor_name;
 END IF;
 RETURN jsonb_build_object('bank_account',pi.bank_account,
   'account_number',account.account_number,'account_number_human_readable',account.account_number_human_readable,
   'creditor_name',recipient,'variable_symbol',pi.variable_symbol,'creditor_reference',pi.creditor_reference);
END;
$$;
REVOKE ALL ON FUNCTION public.ensure_order_payment_instructions_internal(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ensure_order_payment_instructions_internal(bigint) TO postgres,service_role;

-- SOURCE: eshop_orders/update_order_and_tickets_to_paid.sql
CREATE OR REPLACE FUNCTION public.update_order_and_tickets_to_paid(order_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = public, extensions
AS $function$
DECLARE
    occasion_id bigint;
    transition_result jsonb;
BEGIN
    transition_result := public.mark_order_and_tickets_paid_internal_v1(order_id);
    IF transition_result->>'code' IS DISTINCT FROM '200' THEN
        RETURN transition_result;
    END IF;
    SELECT occasion INTO occasion_id FROM eshop.orders WHERE id=order_id;

    -- Queue deposit-paid or fully-paid email for orders with deposit
    DECLARE
        v_deposit_amount NUMERIC;
        v_total_amount NUMERIC;
        v_total_paid NUMERIC;
        v_email_code TEXT;
        v_org_id BIGINT;
        v_unit_id BIGINT;
    BEGIN
        -- Fetch payment info for this order
        SELECT pi.deposit_amount, pi.amount, coalesce(pi.paid,0)-coalesce(pi.returned,0)+public.cancellation_participation_delta_internal(pi.id)
        INTO v_deposit_amount, v_total_amount, v_total_paid
        FROM eshop.payment_info pi
        JOIN eshop.orders o ON o.payment_info = pi.id
        WHERE o.id = order_id;

        -- Only queue emails for deposit orders. The template handler branches
        -- internally on amountPaid >= totalAmount to render either the
        -- deposit-paid copy (with remaining balance + QR) or the fully-paid copy.
        IF v_deposit_amount IS NOT NULL AND v_total_paid >= v_deposit_amount THEN
            -- Get organization and unit from occasion
            SELECT occ.organization, occ.unit
            INTO v_org_id, v_unit_id
            FROM public.occasions occ
            WHERE occ.id = occasion_id;

            v_email_code := 'TICKET_ORDER_PAYMENT_DONE';

            IF v_email_code IS NOT NULL THEN
                PERFORM public.enqueue_order_email(v_email_code,jsonb_build_object('order_id',order_id),v_org_id,occasion_id,v_unit_id);
            END IF;
        END IF;
    END;

    PERFORM public.enqueue_paid_order_tickets(order_id);

    -- Return a success message with a status code 200
    RETURN jsonb_build_object('code', 200, 'message', 'Update successful');
EXCEPTION WHEN OTHERS THEN
    -- Rollback is automatic on exception
    RETURN jsonb_build_object(
        'code', 500,
        'message', SQLERRM,
        'detail', coalesce(SQLERRM, 'An unexpected error occurred')
    );
END;
$function$;

-- SOURCE: eshop_orders/scan_ticket.sql
CREATE OR REPLACE FUNCTION public.scan_ticket(scanned_id TEXT, scanned_code TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    ticket_row RECORD;
    order_json JSONB;
    products_json JSONB;
    spot_json JSONB;
    groups_json JSONB; -- New variable for groups
    order_id BIGINT;
    occasion_id BIGINT;
    hide_price BOOLEAN := FALSE;
    target_user_id UUID; -- New variable to store the resolved User ID
    expected_scan_code TEXT;
    is_uuid BOOLEAN;
    -- Deposit info variables
    v_deposit_amount NUMERIC;
    v_paid NUMERIC;
    v_amount NUMERIC;
    v_deposit_deadline_days INT;
    v_deposit_deadline TEXT;
    v_occ_start_time TIMESTAMPTZ;
    v_occ_features JSONB;
    v_deposit_feature JSONB;
    v_deposit_info JSONB;
BEGIN
    IF NOT public.check_scan_attempt_budget_v1((SELECT occasion FROM eshop.tickets WHERE ticket_symbol=scanned_id LIMIT 1)) THEN
        RETURN jsonb_build_object('code',429,'message','abuse_limit_exceeded');
    END IF;
    -----------------------------------------------------
    -- 1. Attempt to find ticket by Ticket Symbol
    -----------------------------------------------------
    SELECT *
      INTO ticket_row
    FROM eshop.tickets
    WHERE ticket_symbol = scanned_id
    LIMIT 1;

    -----------------------------------------------------
    -- 1.a. Fallback: Scan by User ID if Ticket Symbol not found
    -----------------------------------------------------
    IF ticket_row IS NULL THEN
        -- Check if the scanned_id is a valid UUID format
        is_uuid := scanned_id ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$';

        IF is_uuid THEN
            -- If scanned by UUID, we know the user immediately
            target_user_id := scanned_id::UUID;

            SELECT t.*
              INTO ticket_row
            FROM public.occasion_users ou
            JOIN public.occasions o ON ou.occasion = o.id
            JOIN public.occasions_hidden oh ON o.occasion_hidden = oh.id
            JOIN eshop.tickets t ON ou.ticket = t.id
            WHERE ou.user = target_user_id
              AND oh.secret = scanned_code
              AND NOT public.ticket_transfer_completed_internal(t.id)
            LIMIT 1;
        END IF;
    END IF;

    -----------------------------------------------------
    -- 1.b. Final Check if Ticket is still missing
    -----------------------------------------------------
    IF ticket_row IS NULL OR ticket_row.state='waitlisted' OR ticket_row.ticket_symbol IS NULL THEN
        PERFORM public.admit_scan_access_v1(NULL,false);
        RETURN jsonb_build_object('code', 404, 'message', 'Ticket or User with valid ticket not found');
    END IF;

    -----------------------------------------------------
    -- 2. Retrieve the associated order ID
    -----------------------------------------------------
    SELECT opt."order" INTO order_id
    FROM eshop.order_product_ticket opt
    WHERE opt.ticket = ticket_row.id
    LIMIT 1;

    IF order_id IS NULL THEN
        PERFORM public.admit_scan_access_v1(NULL,false);
        RETURN jsonb_build_object('code', 404, 'message', 'Order for ticket not found');
    END IF;

    -----------------------------------------------------
    -- 3. Retrieve the occasion ID from the order
    -----------------------------------------------------
    SELECT o.occasion, NOT coalesce((ss.config#>>'{sensitive,price}')::boolean,true)
      INTO occasion_id, hide_price
    FROM eshop.orders o
    JOIN public.occasions occ ON occ.id = o.occasion
    LEFT JOIN public.scanner_settings ss ON ss.occasion_id=occ.id
    WHERE o.id = order_id
    LIMIT 1;

    PERFORM public.check_occasion_writable(occasion_id);
    IF occasion_id IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Occasion for order not found');
    END IF;

    -----------------------------------------------------
    -- 3.b. Resolve User ID if not already found via UUID scan
    -----------------------------------------------------
    -- If we found the ticket via Symbol (Step 1), we need to find who holds it
    IF target_user_id IS NULL THEN
        SELECT "user" INTO target_user_id
        FROM public.occasion_users
        WHERE ticket = ticket_row.id
          AND occasion = occasion_id
        LIMIT 1;
    END IF;

    -----------------------------------------------------
    -- 4. Retrieve the expected scan_code
    -----------------------------------------------------
    SELECT oh.secret
      INTO expected_scan_code
    FROM public.occasions_hidden oh
    JOIN public.occasions o ON o.occasion_hidden = oh.id
    WHERE o.id = occasion_id
    LIMIT 1;

    IF expected_scan_code IS NULL THEN
        PERFORM public.admit_scan_access_v1(occasion_id,false);
        RETURN jsonb_build_object('code', 400, 'message', 'Scan code not defined for this occasion');
    END IF;

    -----------------------------------------------------
    -- 5. Validate the scanned_code
    -----------------------------------------------------
    IF scanned_code IS DISTINCT FROM expected_scan_code OR NOT EXISTS (
        SELECT 1 FROM public.get_scanner_occasion_for_scan_code_internal(scanned_code) proof
        WHERE proof.id=occasion_id
    ) THEN
        PERFORM public.admit_scan_access_v1(occasion_id,false);
        RETURN jsonb_build_object('code', 401, 'message', 'Scan code is not correct');
    END IF;

    -----------------------------------------------------
    -- 6. Fetch order, products, spot, AND GROUPS
    -----------------------------------------------------

    IF NOT public.admit_scan_access_v1(occasion_id,true) THEN
        RETURN jsonb_build_object('code',429,'message','abuse_limit_exceeded');
    END IF;
    IF NOT public.provider_ticket_admission_allowed_internal(ticket_row.id) THEN
        RETURN jsonb_build_object('code',403,'message','stripe_admission_hold');
    END IF;

    -- A. Fetch Order
    SELECT CASE
             WHEN hide_price THEN
               (to_jsonb(o) - 'price') || jsonb_build_object(
                 'data',
                 CASE
                   WHEN jsonb_typeof(o.data->'tickets') = 'array' THEN
                     jsonb_set(
                       o.data,
                       '{tickets}',
                       COALESCE(
                         (
                           SELECT jsonb_agg(
                             CASE
                               WHEN jsonb_typeof(ticket->'products') = 'array' THEN
                                 jsonb_set(
                                   ticket,
                                   '{products}',
                                   COALESCE(
                                     (
                                       SELECT jsonb_agg(product - 'price')
                                       FROM jsonb_array_elements(ticket->'products') AS product
                                     ),
                                     '[]'::jsonb
                                   ),
                                   FALSE
                                 )
                               ELSE ticket
                             END
                           )
                           FROM jsonb_array_elements(o.data->'tickets') AS ticket
                         ),
                         '[]'::jsonb
                       ),
                       FALSE
                     )
                   ELSE o.data
                 END
               )
             ELSE to_jsonb(o)
           END
      INTO order_json
    FROM eshop.orders o
    WHERE o.id = order_id;

    -- B. Fetch Products
    SELECT jsonb_agg(
             CASE
               WHEN hide_price THEN
                 jsonb_build_object(
                   'id', p.id,
                   'title', p.title,
                   'order', p."order",
                   'description', p.description,
                   'currency_code', p.currency_code
                 )
               ELSE
                 jsonb_build_object(
                   'id', p.id,
                   'title', p.title,
                   'price', p.price,
                   'order', p."order",
                   'description', p.description,
                   'currency_code', p.currency_code
                 )
             END
           )
      INTO products_json
    FROM eshop.products p
    WHERE p.id IN (
        SELECT opt.product
          FROM eshop.order_product_ticket opt
         WHERE opt.ticket = ticket_row.id
    );

    -- C. Fetch Spot
    SELECT row_to_json(s) INTO spot_json
    FROM eshop.spots s
    WHERE s.order_product_ticket IN (
        SELECT opt.id
          FROM eshop.order_product_ticket opt
         WHERE opt.ticket = ticket_row.id
    )
    LIMIT 1;

    -- D. Fetch User Groups (New Logic)
    IF target_user_id IS NOT NULL THEN
        -- We construct a JSON object compatible with UserGroupInfoModel
        -- We join user_groups -> user_group_info -> places to get full context
        SELECT jsonb_agg(
                 to_jsonb(ugi) ||
                 jsonb_build_object(
                    'place_object', row_to_json(p)
                 )
               )
        INTO groups_json
        FROM public.user_groups ug
        JOIN public.user_group_info ugi ON ug."group" = ugi.id
        LEFT JOIN public.places p ON ugi.place = p.id
        WHERE ug."user" = target_user_id
          AND ugi.occasion = occasion_id;
    END IF;

    -----------------------------------------------------
    -- 6E. Fetch deposit info for deposit orders
    -----------------------------------------------------
    SELECT pi.deposit_amount, coalesce(pi.paid,0)-coalesce(pi.returned,0)+public.cancellation_participation_delta_internal(pi.id), pi.amount
    INTO v_deposit_amount, v_paid, v_amount
    FROM eshop.payment_info pi
    JOIN eshop.orders o ON o.payment_info = pi.id
    WHERE o.id = order_id;

    IF v_deposit_amount IS NOT NULL THEN
        -- Get occasion features and start_time for deposit deadline
        SELECT occ.features, occ.start_time
        INTO v_occ_features, v_occ_start_time
        FROM public.occasions occ
        WHERE occ.id = occasion_id;

        -- Read deposit deadline from deposit feature in features JSONB
        SELECT elem INTO v_deposit_feature
        FROM jsonb_array_elements(v_occ_features) elem
        WHERE elem->>'code' = 'deposit';

        v_deposit_deadline_days := (v_deposit_feature->>'deposit_deadline_days')::int;
        v_deposit_deadline := v_deposit_feature->>'deposit_deadline';

        v_deposit_info := jsonb_build_object(
            'remaining_amount', GREATEST(0, COALESCE(v_amount, 0) - COALESCE(v_paid, 0)),
            'is_fully_paid', COALESCE(v_paid, 0) >= COALESCE(v_amount, 0),
            'deadline_type', CASE
                WHEN v_deposit_deadline = 'on_site' THEN 'on_site'
                WHEN v_deposit_deadline_days IS NOT NULL THEN 'date'
                ELSE NULL
            END,
            'deadline_date', CASE
                WHEN v_deposit_deadline_days IS NOT NULL AND v_deposit_deadline IS DISTINCT FROM 'on_site'
                THEN (v_occ_start_time - make_interval(days => v_deposit_deadline_days))::text
                ELSE NULL
            END,
            'deposit_amount', v_deposit_amount,
            'total_amount', v_amount,
            'paid_amount', COALESCE(v_paid, 0)
        );
    END IF;

    -----------------------------------------------------
    -- 7. Return the compiled JSONB response
    -----------------------------------------------------
    RETURN jsonb_build_object(
        'code', 200,
        'ticket', to_jsonb(ticket_row)||jsonb_build_object('online_required',(public.provider_ticket_requires_online_internal(ticket_row.id) OR public.ticket_transfer_admission_online_only_internal(ticket_row.id)),'batch',(SELECT jsonb_build_object('title',b.title) FROM eshop.ticket_batch_items i JOIN eshop.ticket_batches b ON b.id=i.batch_id WHERE i.ticket_id=ticket_row.id AND b.occasion=occasion_id)),
        'order', public.redact_product_buyer_data_internal(order_json),
        'products', products_json,
        'spot', spot_json,
        'groups', COALESCE(groups_json, '[]'::jsonb),
        'deposit_info', v_deposit_info
    );

EXCEPTION
    WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'code', 500,
            'message', 'An unexpected error occurred: ' || SQLERRM
        );
END;
$$;

-- SOURCE: eshop_orders/get_orders.sql
CREATE OR REPLACE FUNCTION public.get_orders(
    p_occasion_link TEXT,
    p_form_link TEXT DEFAULT NULL,
    p_options JSONB DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_occasion_id BIGINT;
    v_form_id BIGINT;
    spotsData JSONB;
    productsData JSONB;
    productTypesData JSONB;
    ticketsData JSONB;
    ordersData JSONB;
    ordersHistoryData JSONB;
    orderProductTicketsData JSONB;
    paymentInfoData JSONB;
    formsData JSONB;
    usersData JSONB; -- ADDED: Variable for user info data
BEGIN
    -- This function retrieves order and reservation details for a given occasion.
    -- It can conditionally include related data like spots, history, and users.
    --
    -- 'include_orders_history': If true, it fetches 'orders_history' and the
    --                           associated 'users' who created those history records.

    -- 1. Input Validation: Ensure at least one link is provided.
    IF p_occasion_link IS NULL AND p_form_link IS NULL THEN
        RETURN jsonb_build_object('code', 400, 'message', 'Either occasion_link or form_link must be provided');
    END IF;

    -- 2. Determine occasion_id based on the provided link.
    IF p_occasion_link IS NOT NULL THEN
        SELECT id
        INTO v_occasion_id
        FROM public.occasions
        WHERE id = public.resolve_occasion_link_internal(p_occasion_link)
          AND organization = (SELECT ui.organization FROM public.user_info ui WHERE ui.id = auth.uid());
    ELSE
        SELECT occasion, id
        INTO v_occasion_id, v_form_id
        FROM public.forms
        WHERE id = public.resolve_form_link_internal(p_form_link)
          AND occasion IN (SELECT o.id FROM public.occasions o WHERE o.organization = (SELECT ui.organization FROM public.user_info ui WHERE ui.id = auth.uid()));
    END IF;

    -- 3. Check if a valid occasion was found.
    IF v_occasion_id IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'The provided link is invalid or not linked to any occasion');
    END IF;

    -- 4. Authorization check.
    IF (SELECT can_read_orders(v_occasion_id)) <> TRUE THEN
        RETURN jsonb_build_object('code', 403, 'message', 'User is not authorized to access this occasion');
    END IF;

    -- Conditionally fetch spots based on p_options for optimization
    IF (p_options->>'include_spots')::BOOLEAN = TRUE THEN
        SELECT jsonb_agg(jsonb_build_object(
            'id', s.id,
            'title', s.title,
            'product', s.product,
            'order_product_ticket', s.order_product_ticket,
            'state', CASE
                WHEN s.order_product_ticket IS NOT NULL THEN 'ordered'
                WHEN s.secret IS NOT NULL AND s.secret_expiration_time > now() THEN 'selected'
                ELSE 'available'
            END
        ))
        INTO spotsData
        FROM eshop.spots s
        WHERE s.occasion = v_occasion_id
          AND s.order_product_ticket IS NOT NULL;
    END IF;

    -- Fetch all products linked to the occasion
    SELECT jsonb_agg(jsonb_build_object(
        'id', p.id,
        'title', p.title,
        'price', p.price,
        'currency_code', p.currency_code,
        'type', pt.type
    ))
    INTO productsData
    FROM eshop.products p
    JOIN eshop.product_types pt ON pt.id = p.product_type
    WHERE pt.occasion = v_occasion_id;

    -- Fetch product types for the occasion
    SELECT jsonb_agg(jsonb_build_object(
        'id', pt.id,
        'type', pt.type,
        'title', pt.title,
        'description', pt.description
    ))
    INTO productTypesData
    FROM eshop.product_types pt
    WHERE pt.occasion = v_occasion_id;

    -- Fetch tickets linked to the occasion
    SELECT jsonb_agg(jsonb_build_object(
        'id', t.id,
        'created_at', t.created_at,
        'updated_at', t.updated_at,
        'ticket_symbol', t.ticket_symbol,
        'state', t.state,
        'note', t.note,
        'note_hidden', t.note_hidden,
        'batch', (SELECT jsonb_build_object('id',i.batch_id,'title',b.title,'ordinal',i.ordinal,'saleOrderId',i.sale_order_id) FROM eshop.ticket_batch_items i JOIN eshop.ticket_batches b ON b.id=i.batch_id WHERE i.ticket_id=t.id),
        'allowedActions',CASE WHEN EXISTS(SELECT 1 FROM eshop.ticket_batch_items i WHERE i.ticket_id=t.id) THEN
          jsonb_build_array('view') || CASE WHEN EXISTS(SELECT 1 FROM eshop.ticket_batch_document_parts d WHERE d.kind='single' AND d.ticket_ids=ARRAY[t.id] AND d.state='ready') THEN jsonb_build_array('download') ELSE '[]'::jsonb END ||
          CASE WHEN public.can_write_orders(t.occasion) THEN jsonb_build_array('note') ||
            CASE WHEN t.state<>'storno' AND EXISTS(SELECT 1 FROM eshop.ticket_batch_items i WHERE i.ticket_id=t.id AND i.sale_order_id IS NOT NULL)
              THEN jsonb_build_array('use','reset','cancel') ELSE '[]'::jsonb END ELSE '[]'::jsonb END END,
        'data', t.data
    ))
    INTO ticketsData
    FROM eshop.tickets t
    WHERE t.occasion = v_occasion_id;

    -- Fetch forms linked to the occasion
    SELECT jsonb_agg(jsonb_build_object(
        'id', f.id,
        'data', f.data,
        'key', f.key,
        'occasion', f.occasion,
        'type', f.type,
        'deadline_duration_seconds', f.deadline_duration_seconds,
        'participant_capacity',f.participant_capacity,
        'waitlist_enabled',f.waitlist_enabled,
        'show_remaining_capacity',f.show_remaining_capacity,
        'waitlist_offer_duration_seconds',f.waitlist_offer_duration_seconds,
        'capacity',public.get_form_capacity_snapshot_internal(f.id),
        'registrationMode',public.get_form_registration_mode_internal(f.id),
        'is_open', f.is_open,
        'link', f.link,
        'blueprint', f.blueprint,
        'title', f.title
    ))
    INTO formsData
    FROM public.forms f
    WHERE f.occasion = v_occasion_id;

    -- Ordinary orders need only activity/actions. Resolve ticket/offer lifecycles
    -- once only for orders that expose a full waitlist summary.
    WITH selected_orders AS MATERIALIZED (
        SELECT o.*, CASE WHEN o.state='waitlisted' OR o.source_waitlist_order_id IS NOT NULL
          OR EXISTS(SELECT 1 FROM eshop.waitlist_offers WHERE order_id=o.id)
          THEN public.get_waitlist_summary_internal(o.id)
          ELSE public.get_order_action_summary_internal(o.state)
        END AS waitlist_summary
        FROM eshop.orders o
        WHERE o.occasion = v_occasion_id
          AND (v_form_id IS NULL OR o.form = v_form_id)
    ), seating_data AS MATERIALIZED (
        SELECT CASE WHEN (p_options->>'include_full_order_data')::boolean = TRUE
            THEN public.order_tickets_with_seating_bulk_internal(coalesce(jsonb_object_agg(o.id,coalesce(o.data->'tickets','[]')),'{}')) END snapshots
        FROM selected_orders o WHERE (p_options->>'include_full_order_data')::boolean = TRUE
    )
        SELECT jsonb_agg(jsonb_build_object(
            'id', o.id, 'order_symbol', o.order_symbol, 'order_sequence', o.order_sequence, 'created_at', o.created_at, 'updated_at', o.updated_at, 'price', o.price, 'state', o.state, 'currency_code', o.currency_code,
            'waitlistSummary',CASE WHEN o.state='waitlisted' OR o.source_waitlist_order_id IS NOT NULL
              OR EXISTS(SELECT 1 FROM eshop.waitlist_offers WHERE order_id=o.id)
              THEN o.waitlist_summary END,
            'isActive',(o.waitlist_summary->>'isActive')::boolean,
            'allowedActions',public.get_order_allowed_actions_internal_v1(o.id,o.waitlist_summary),
            'paymentChannel',CASE WHEN o.data ? 'ticketBatchOrigin' THEN 'cash' END,
            'batchId',(SELECT b.id FROM eshop.ticket_batches b WHERE b.stock_order_id=o.id),
            'source_waitlist_order_id',o.source_waitlist_order_id,
            'form_id', o.form,
            'form', jsonb_build_object('id', o.form),
            'data', CASE
                WHEN (p_options->>'include_full_order_data')::BOOLEAN = TRUE THEN o.data || jsonb_build_object('tickets', sd.snapshots->o.id::text)
                ELSE jsonb_build_object('name', o.data->>'name', 'surname', o.data->>'surname', 'email', o.data->>'email', 'note', o.data->>'note')
            END,
            'payment_info', o.payment_info, 'note_hidden', o.note_hidden
        ))
        INTO ordersData
        FROM selected_orders o CROSS JOIN seating_data sd;

    -- Extract order IDs from the (potentially filtered) ordersData JSONB
    WITH order_ids AS (
        SELECT (order_obj->>'id')::BIGINT AS id
        FROM jsonb_array_elements(COALESCE(ordersData, '[]'::jsonb)) order_obj
    )
    -- Fetch relevant order-product-ticket data based on extracted order IDs
    SELECT jsonb_agg(jsonb_build_object('id', opt.id, 'order', opt."order", 'product', opt.product, 'ticket', opt.ticket))
    INTO orderProductTicketsData
    FROM eshop.order_product_ticket opt
    WHERE opt."order" IN (SELECT id FROM order_ids);

    -- One statement keeps the bulk context and stored payment values on the
    -- same snapshot. Reuse pending totals and each account's warning as well.
    WITH payment_contexts AS MATERIALIZED (
        SELECT jsonb_object_agg(c.order_id,c.context) AS contexts
        FROM public.payment_method_contexts_internal(ARRAY(
            SELECT (order_obj->>'id')::bigint
            FROM jsonb_array_elements(COALESCE(ordersData,'[]'::jsonb)) order_obj
        )) c
    ), selected_payments AS MATERIALIZED (
        SELECT pi.*,pc.contexts->(SELECT id::text FROM eshop.orders WHERE payment_info=pi.id) AS operation_context
        FROM eshop.payment_info pi CROSS JOIN payment_contexts pc
        WHERE pi.id IN (
            SELECT DISTINCT (order_obj->>'payment_info')::bigint
            FROM jsonb_array_elements(COALESCE(ordersData,'[]'::jsonb)) order_obj
            WHERE order_obj->>'payment_info' IS NOT NULL
        )
    ), bank_warnings AS MATERIALIZED (
        SELECT scope.bank_account,public.bank_sync_warning(scope.bank_account) AS warning
        FROM (SELECT DISTINCT bank_account FROM selected_payments) scope
    )
    SELECT jsonb_agg(jsonb_build_object(
        'id', pi.id, 'payment_method', pi.payment_method, 'bank_account', pi.bank_account, 'variable_symbol', pi.variable_symbol, 'amount', pi.amount, 'deposit_amount', pi.deposit_amount,
        'deposit_deadline', pi.deposit_deadline, 'paid', pi.paid, 'returned', pi.returned, 'net',coalesce(pi.paid,0)-coalesce(pi.returned,0)+public.cancellation_participation_delta_internal(pi.id),
        'pending',coalesce((pi.operation_context->>'pending')::numeric,0),
        'paymentOperations',pi.operation_context, 'deadline', pi.deadline, 'currency_code', pi.currency_code, 'data', pi.data,
        'bank_sync_warning', bw.warning
    ))
    INTO paymentInfoData
    FROM selected_payments pi
    JOIN bank_warnings bw ON bw.bank_account IS NOT DISTINCT FROM pi.bank_account;

    -- Conditionally fetch orders history and related users based on p_options
    IF (p_options->>'include_orders_history')::BOOLEAN = TRUE THEN
        -- First, fetch the history records
        WITH order_ids AS (
            SELECT (order_obj->>'id')::BIGINT AS id
            FROM jsonb_array_elements(COALESCE(ordersData, '[]'::jsonb)) order_obj
        )
        SELECT jsonb_agg(jsonb_build_object(
            'id', oh.id, 'created_at', oh.created_at, 'created_by', oh.created_by, 'data', oh.data,
            'order', oh."order", 'order_symbol', (SELECT o.order_symbol FROM eshop.orders o WHERE o.id=oh."order"), 'order_sequence', (SELECT o.order_sequence FROM eshop.orders o WHERE o.id=oh."order"), 'state', oh.state, 'price', oh.price, 'currency_code', oh.currency_code
        ))
        INTO ordersHistoryData
        FROM eshop.orders_history oh
        WHERE oh."order" IN (SELECT id FROM order_ids);

        -- Second, fetch the unique users who created those history records
        WITH user_ids AS (
            SELECT DISTINCT (history_obj->>'created_by')::UUID AS id
            FROM jsonb_array_elements(COALESCE(ordersHistoryData, '[]'::jsonb)) history_obj
            WHERE history_obj->>'created_by' IS NOT NULL
        )
        SELECT jsonb_agg(jsonb_build_object(
            'id', ui.id,
            'name', ui.name,
            'surname', ui.surname,
            'email_readonly', ui.email_readonly
        ))
        INTO usersData
        FROM public.user_info ui
        WHERE ui.id IN (SELECT id FROM user_ids);
    END IF;


    -- Return combined data
    RETURN jsonb_build_object(
        'code', 200,
        'occasion_id', v_occasion_id,
        'data', jsonb_build_object(
            'spots', COALESCE(spotsData, '[]'::jsonb),
            'products', COALESCE(productsData, '[]'::jsonb),
            'product_types', COALESCE(productTypesData, '[]'::jsonb),
            'tickets', COALESCE(ticketsData, '[]'::jsonb),
            'orders', COALESCE(ordersData, '[]'::jsonb),
            'order_product_ticket', COALESCE(orderProductTicketsData, '[]'::jsonb),
            'payment_info', COALESCE(paymentInfoData, '[]'::jsonb),
            'forms', COALESCE(formsData, '[]'::jsonb),
            'orders_history', COALESCE(ordersHistoryData, '[]'::jsonb),
            'users', COALESCE(usersData, '[]'::jsonb)
        )
    );
END;
$$;

-- SOURCE: eshop_waitlist/order_overview.sql
CREATE OR REPLACE FUNCTION public.customer_order_payment_internal(p_order bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH facts AS (
 SELECT o.*,public.payment_collection_action_internal(o.id) collection_action,p.payment_method,p.amount,coalesce(p.paid,0) received,coalesce(p.returned,0) returned,
 coalesce(p.paid,0)-coalesce(p.returned,0)+public.cancellation_participation_delta_internal(p.id) net,
 (SELECT coalesce(sum(r.amount),0) FROM eshop.refund_requests r WHERE r.payment_info=p.id AND r.status IN ('pending','processing','unknown')) pending,
 p.data->'payment_policy' payment_policy,p.deposit_amount,p.deposit_deadline,p.deadline,p.variable_symbol,p.creditor_reference,
 b.account_number,b.account_number_human_readable,
 coalesce(nullif(trim(b.creditor_name),''),(SELECT left(trim(regexp_replace(org.title,'[[:space:][:cntrl:]]+',' ','g')),70) FROM public.occasions occ JOIN public.organizations org ON org.id=occ.organization WHERE occ.id=o.occasion)) creditor_name,
 CASE WHEN o.state='preparing_payment' THEN 'preparing'
 WHEN o.state='storno' THEN 'cancelled'
 WHEN o.state='expired' THEN 'expired'
 WHEN o.state='waitlisted' AND p.id IS NULL THEN 'not_required_yet'
 WHEN o.price=0 THEN 'free'
 WHEN p.id IS NULL OR p.currency_code IS DISTINCT FROM o.currency_code OR p.amount IS NULL OR p.amount<0 OR coalesce(p.paid,0)<0 OR coalesce(p.paid_externally,0)<>0
  OR (o.state IN ('paid','sent') AND o.price>0 AND coalesce(p.paid,0)=0) THEN 'unknown'
 WHEN coalesce(p.paid,0)-coalesce(p.returned,0)+public.cancellation_participation_delta_internal(p.id)>=p.amount THEN 'fully_paid'
 WHEN coalesce(p.paid,0)-coalesce(p.returned,0)+public.cancellation_participation_delta_internal(p.id)<=0 THEN 'unpaid'
 WHEN p.deposit_amount>0 AND coalesce(p.paid,0)-coalesce(p.returned,0)+public.cancellation_participation_delta_internal(p.id)>=p.deposit_amount THEN 'deposit_paid'
 ELSE 'partially_paid' END status
 FROM eshop.orders o LEFT JOIN eshop.payment_info p ON p.id=o.payment_info
 LEFT JOIN eshop.bank_accounts b ON b.id=p.bank_account WHERE o.id=p_order),
 due AS (SELECT *,greatest(amount-net,0) outstanding,
 CASE WHEN deposit_amount>net THEN greatest(deposit_amount-net,0) ELSE greatest(amount-net,0) END due_now,
 public.payment_due_at_internal(net,deposit_amount,deposit_deadline,deadline) due_at FROM facts)
 SELECT CASE WHEN public.payment_method_is_online_internal(payment_method) THEN public.provider_order_payment_projection_internal(p_order)||jsonb_build_object('allowedActions',CASE WHEN collection_action->'allowed'='true'::jsonb THEN public.provider_order_payment_projection_internal(p_order)->'allowedActions' ELSE '["refresh"]'::jsonb END,'net',net,'pending',pending,'totalOutstanding',outstanding,'overpaid',greatest(net-amount,0)) ELSE jsonb_build_object('method',payment_method,'deadlinePolicy',payment_policy->>'mode','instructions',jsonb_build_object('cashInstructions',payment_policy->>'cashInstructions'),'currency',trim(currency_code),'paid',received,'remaining',outstanding,'status',status,'amount',amount,'received',received,'returned',returned,'net',net,'pending',pending,
 'totalOutstanding',outstanding,'overpaid',greatest(net-amount,0),'depositAmount',deposit_amount,
 'depositDeadline',deposit_deadline,'finalDeadline',deadline,
 'dueNow',CASE WHEN status IN ('unpaid','partially_paid','deposit_paid') THEN due_now ELSE 0 END,
 'dueAt',due_at,'overdue',coalesce(due_at<statement_timestamp() AND due_now>0,false),
 'instructionsAvailable',collection_action->'allowed'='true'::jsonb AND status IN ('unpaid','partially_paid','deposit_paid') AND (payment_method='cash' OR account_number IS NOT NULL)
  AND (payment_method='cash' OR CASE WHEN currency_code='EUR' THEN creditor_reference IS NOT NULL ELSE variable_symbol IS NOT NULL END),
 'reference',CASE WHEN collection_action->'allowed'='true'::jsonb AND status IN ('unpaid','partially_paid','deposit_paid') THEN
  CASE WHEN currency_code='EUR' THEN creditor_reference ELSE variable_symbol::text END END,
 'qrPayment',CASE WHEN collection_action->'allowed'='true'::jsonb AND payment_method='bank' AND status IN ('unpaid','partially_paid','deposit_paid') AND due_now>0 AND account_number IS NOT NULL
  AND CASE WHEN currency_code='EUR' THEN creditor_reference IS NOT NULL ELSE variable_symbol IS NOT NULL END
 THEN jsonb_build_object('amount',due_now,'currency_code',trim(currency_code),'account_number',account_number,
  'account_number_human_readable',account_number_human_readable,'creditor_name',creditor_name,
  'variable_symbol',variable_symbol,'creditor_reference',creditor_reference) END,
 'referenceKind',CASE WHEN currency_code='EUR' THEN 'RF' ELSE 'VS' END,
 'transactions',(SELECT coalesce(jsonb_agg(jsonb_build_object(
  'date',t.date::date,'recordedAt',t.created_at,'amount',t.amount,'currency',trim(t.currency),
  'kind',CASE WHEN m.voided THEN 'payment_adjustment_voided' WHEN m.is_refund THEN 'refund' WHEN t.amount>0 THEN 'payment_received' ELSE 'payment_adjustment' END)
  ORDER BY t.created_at NULLS LAST,t.id),'[]') FROM eshop.transactions t JOIN LATERAL public.payment_transaction_movements_internal(due.payment_info) m ON m.transaction_id=t.id WHERE t.payment_info=due.payment_info),
 'publicAccount',CASE WHEN collection_action->'allowed'='true'::jsonb AND payment_method='bank' AND status IN ('unpaid','partially_paid','deposit_paid') THEN coalesce(account_number_human_readable,account_number) END)
 END FROM due;
$$;

-- SOURCE: eshop/get_order_details_for_email.sql
CREATE OR REPLACE FUNCTION public.get_order_details_for_email(p_order_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
    result_data jsonb;
    v_changes jsonb;
    form_fields_data jsonb;
    form_data jsonb;
    form_key uuid;
    latest_history_id bigint;
    v_reply_to_email TEXT;
BEGIN
    -- Retrieve the order, occasion, payment info, and bank account as separate objects
    SELECT jsonb_build_object(
        'order', to_jsonb(o.*) || jsonb_build_object('data', o.data || jsonb_build_object(
          'tickets', public.order_tickets_with_seating_internal(o.id,o.data->'tickets'))),
        'occasion', to_jsonb(occ)||jsonb_build_object('locale',coalesce((SELECT data->>'DEFAULT_LANGUAGE' FROM public.organizations WHERE id=occ.organization),'cs')),
        -- Same statement snapshot as the ticket feature used by delivery.
        'wallet', jsonb_build_object(
          'feature',(SELECT f FROM jsonb_array_elements(occ.features) f WHERE f->>'code'='ticket'),
          'fingerprint',public.ticket_wallet_fingerprint(occ.id)),
        'payment_info', to_jsonb(pi.*)||jsonb_build_object('participation_net',coalesce(pi.paid,0)-coalesce(pi.returned,0)+public.cancellation_participation_delta_internal(pi.id),'collectionAction',public.payment_collection_action_internal(o.id),'providerPayment',CASE WHEN public.payment_method_is_online_internal(pi.payment_method) THEN public.provider_order_payment_projection_internal(o.id) END),
        'bank_account', CASE
            WHEN upper(o.currency_code) = 'EUR'
              AND ba.id IS NOT NULL
              AND nullif(trim(ba.creditor_name), '') IS NULL
            THEN jsonb_set(
              to_jsonb(ba.*),
              '{creditor_name}',
              to_jsonb(left(trim(regexp_replace(org.title, '[[:space:][:cntrl:]]+', ' ', 'g')), 70))
            )
            ELSE to_jsonb(ba.*)
        END
    )
    INTO result_data
    FROM eshop.orders AS o
    LEFT JOIN public.occasions AS occ ON o.occasion = occ.id
    LEFT JOIN public.organizations AS org ON occ.organization = org.id
    LEFT JOIN eshop.payment_info AS pi ON o.payment_info = pi.id
    LEFT JOIN eshop.bank_accounts AS ba ON pi.bank_account = ba.id
    WHERE o.id = p_order_id;

    -- Check if the order was found
    IF result_data IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Order not found.');
    END IF;

    -- Call the function you provided to get the email
    SELECT get_reply_to_email_for_order(p_order_id) INTO v_reply_to_email;

    -- Add the email to the result data. jsonb_build_object handles NULLs gracefully.
    result_data := result_data || jsonb_build_object('reply_to', v_reply_to_email);


    v_changes := public.get_order_change_summary_v1(p_order_id);
    latest_history_id := (v_changes->>'latestHistoryId')::bigint;
    result_data := result_data || jsonb_build_object(
      'latest_history_id', latest_history_id,
      'reference_history', v_changes#>'{referenceOrder,data}',
      'order_changes', v_changes);

    -- Extract the form's unique key from the order's data
    form_key := (result_data->'order'->'data'->>'form')::uuid;

    -- If a form key exists, fetch all associated form fields
    IF form_key IS NOT NULL THEN
        -- 2. Modified query to fetch both form_fields and form_data at the same time
        SELECT
            jsonb_object_agg(ff.id, to_jsonb(ff.*)), -- All fields
            public.effective_form_metadata_internal(f.data, u.data) -- Communication metadata without analytics policy
        INTO
            form_fields_data,
            form_data
        FROM
            public.form_fields AS ff
        JOIN
            public.forms AS f ON ff.form = f.id
        JOIN public.occasions form_occasion ON form_occasion.id = f.occasion
        JOIN public.units u ON u.id = form_occasion.unit
        WHERE
            f.key = form_key
        GROUP BY
            f.id, u.data; -- Group by the form used for effective data

        -- If form fields were found, add them to the result data
        IF form_fields_data IS NOT NULL THEN
            result_data := result_data || jsonb_build_object('form_fields', form_fields_data);
        END IF;

        -- 3. Added this block to merge the form_data
        IF form_data IS NOT NULL THEN
            result_data := result_data || jsonb_build_object('form_data', form_data);
        END IF;
    END IF;

    -- Return a success response with the collected data
    RETURN jsonb_build_object('code', 200, 'data', public.redact_product_buyer_data_internal(result_data));

END;
$$;
-- The worker is the external consumer. Already-authorized definer commands
-- (contact repair) share this read owner without granting it to clients.
REVOKE ALL ON FUNCTION public.get_order_details_for_email(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_order_details_for_email(bigint) TO service_role;

-- SOURCE: seed/crons.sql
CREATE OR REPLACE FUNCTION public.setup_crons(p_project_url TEXT)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = public, extensions, pg_temp
AS $func$
BEGIN
  PERFORM public.require_service_role();

  -- Schedule the apply_planned_changes cron job (runs every minute)
  PERFORM cron.schedule(
    'apply_planned_changes',
    '*/1 * * * *',
    'SELECT apply_planned_changes()'
  );

  -- BankSync owns bank polling. This job recovers durable control intents.
  -- Scoped health observation is configured explicitly with configure_bank_sync_health_monitor.
  PERFORM cron.schedule('festapp_canonical_bank_sync_reconcile','*/5 * * * *',
    format($$SELECT net.http_post(url:='%s/functions/v1/bank-sync-reconcile',
      body:=jsonb_build_object('requestSecret',public.generate_request_secret(3600)),
      timeout_milliseconds:=360000)$$,p_project_url));

  -- The protected worker alternates delivery/repair/backfill with a commit per RPC.
  -- Retire direct, co-timed drains to avoid starving a work class on the lease.
  PERFORM cron.unschedule(jobid) FROM cron.job WHERE jobname IN ('festapp_canonical_notification_center_delivery','festapp_canonical_notification_center_prepare');
  PERFORM public.configure_notification_center_worker(p_project_url);
  PERFORM cron.schedule('festapp_canonical_notification_center_wake','1 second','SELECT public.wake_notification_center()');
  PERFORM cron.schedule('festapp_canonical_notification_center_project','*/1 * * * *','SELECT public.maintain_notification_center(100)');
  PERFORM cron.schedule('festapp_canonical_sale_opening_notifications','*/1 * * * *','SELECT public.maintain_sale_opening_notifications(100)');
  PERFORM cron.schedule('festapp_canonical_waitlist_expiry','*/1 * * * *','SELECT public.expire_waitlist_offers(100)');
  PERFORM cron.schedule('festapp_canonical_process_email_queue','*/1 * * * *','SELECT public.recover_email_delivery()');
  PERFORM public.configure_cancellation_cnb_refresh(p_project_url);
END;
$func$;
