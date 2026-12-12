-- Resolve fixed contribution settings in the authoritative order currency.

-- SOURCE: eshop_forms/contribution_settings.sql
CREATE OR REPLACE FUNCTION public.validate_contribution_settings_internal(p_settings jsonb)
RETURNS void LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 v_limit integer;
 v_level jsonb;
 v_previous integer := 0;
 v_max numeric;
 v_step numeric;
 v_amount numeric;
 v_default numeric;
 v_note record;
 v_profile record;
BEGIN
 IF p_settings IS NULL THEN RETURN; END IF;
 IF jsonb_typeof(p_settings) IS DISTINCT FROM 'object'
    OR NOT p_settings ?& ARRAY['presentation','basis','allowCustom','presets','max','step']
    OR (p_settings - ARRAY['presentation','basis','allowCustom','presets','max','step','showSliderPoints','impact','defaultLevel','autoPresets','currencyProfiles']) <> '{}'::jsonb
    OR coalesce(p_settings->>'presentation','') NOT IN ('presets','slider','both')
    OR coalesce(p_settings->>'basis','') NOT IN ('percent','fixed')
    OR jsonb_typeof(p_settings->'allowCustom') IS DISTINCT FROM 'boolean'
    OR jsonb_typeof(p_settings->'presets') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_settings->'max') IS DISTINCT FROM 'number'
    OR jsonb_typeof(p_settings->'step') IS DISTINCT FROM 'number'
    OR (p_settings ? 'showSliderPoints' AND jsonb_typeof(p_settings->'showSliderPoints') IS DISTINCT FROM 'boolean')
    OR (p_settings ? 'autoPresets' AND jsonb_typeof(p_settings->'autoPresets') IS DISTINCT FROM 'boolean')
    OR (p_settings ? 'defaultLevel' AND jsonb_typeof(p_settings->'defaultLevel') IS DISTINCT FROM 'number')
    OR (p_settings ? 'impact' AND jsonb_typeof(p_settings->'impact') IS DISTINCT FROM 'object') THEN
  RAISE EXCEPTION '%', jsonb_build_object('code',400,'errorCode','INVALID_CONTRIBUTION_SETTINGS',
   'message','Invalid contribution settings')::text;
 END IF;
 v_limit := CASE WHEN p_settings->>'basis'='percent' THEN 100 ELSE 1000000 END;
 v_max := (p_settings->>'max')::numeric;
 v_step := (p_settings->>'step')::numeric;
 IF v_max NOT BETWEEN 1 AND v_limit OR v_step NOT BETWEEN 1 AND v_max
    OR v_max <> trunc(v_max) OR v_step <> trunc(v_step) OR mod(v_max,v_step) <> 0
    OR jsonb_array_length(p_settings->'presets') NOT BETWEEN 1 AND 6 THEN
  RAISE EXCEPTION '%', jsonb_build_object('code',400,'errorCode','INVALID_CONTRIBUTION_SETTINGS',
   'message','Invalid contribution levels or slider range')::text;
 END IF;
 FOR v_level IN SELECT value FROM jsonb_array_elements(p_settings->'presets') LOOP
  IF jsonb_typeof(v_level) IS DISTINCT FROM 'number' THEN
   RAISE EXCEPTION '%', jsonb_build_object('code',400,'errorCode','INVALID_CONTRIBUTION_SETTINGS',
    'message','Contribution levels must be numbers')::text;
  END IF;
  v_amount := (v_level #>> '{}')::numeric;
  IF v_amount <= v_previous OR v_amount > v_limit OR v_amount <> trunc(v_amount) THEN
   RAISE EXCEPTION '%', jsonb_build_object('code',400,'errorCode','INVALID_CONTRIBUTION_SETTINGS',
    'message','Contribution levels must be increasing whole values')::text;
  END IF;
  IF p_settings->>'presentation'='slider' AND p_settings->'showSliderPoints'='true'::jsonb
     AND (v_amount > v_max OR mod(v_amount,v_step) <> 0) THEN
   RAISE EXCEPTION '%', jsonb_build_object('code',400,'errorCode','INVALID_CONTRIBUTION_SETTINGS',
    'message','Slider points must be offered steps')::text;
  END IF;
  v_previous := v_amount;
 END LOOP;
 IF p_settings ? 'defaultLevel' THEN
  v_default := (p_settings->>'defaultLevel')::numeric;
  IF v_default NOT BETWEEN 1 AND v_limit OR v_default <> trunc(v_default)
     OR NOT (
      (p_settings->>'presentation' IN ('presets','both') AND EXISTS (
       SELECT 1 FROM jsonb_array_elements_text(p_settings->'presets') level
       WHERE level::numeric=v_default
      ))
      OR (p_settings->>'presentation' IN ('slider','both') AND v_default <= v_max AND mod(v_default,v_step)=0)
     ) THEN
   RAISE EXCEPTION '%', jsonb_build_object('code',400,'errorCode','INVALID_CONTRIBUTION_SETTINGS',
    'message','Choose an offered default contribution level')::text;
  END IF;
 END IF;
 FOR v_note IN SELECT key,value FROM jsonb_each(p_settings->'impact') LOOP
  IF jsonb_typeof(v_note.value) IS DISTINCT FROM 'string'
     OR length(btrim(v_note.value #>> '{}')) NOT BETWEEN 1 AND 240
     OR NOT EXISTS (
      SELECT 1 FROM jsonb_array_elements_text(p_settings->'presets') level
      WHERE level::numeric::integer::text=v_note.key
     ) THEN
   RAISE EXCEPTION '%', jsonb_build_object('code',400,'errorCode','INVALID_CONTRIBUTION_SETTINGS',
    'message','Each contribution impact note needs an offered preset and up to 240 characters')::text;
  END IF;
 END LOOP;
 IF p_settings ? 'currencyProfiles' THEN
  IF p_settings->>'basis' <> 'fixed'
     OR jsonb_typeof(p_settings->'currencyProfiles') IS DISTINCT FROM 'object'
     OR p_settings->'currencyProfiles' = '{}'::jsonb THEN
   RAISE EXCEPTION '%', jsonb_build_object('code',400,'errorCode','INVALID_CONTRIBUTION_SETTINGS',
    'message','Currency profiles require fixed contribution amounts')::text;
  END IF;
  IF (SELECT count(*) FROM jsonb_object_keys(p_settings->'currencyProfiles')) > 16 THEN
   RAISE EXCEPTION '%', jsonb_build_object('code',400,'errorCode','INVALID_CONTRIBUTION_SETTINGS',
    'message','Too many contribution currency profiles')::text;
  END IF;
  FOR v_profile IN SELECT key,value FROM jsonb_each(p_settings->'currencyProfiles') LOOP
   IF v_profile.key !~ '^[A-Z]{3}$' OR jsonb_typeof(v_profile.value) <> 'object'
      OR v_profile.value ? 'currencyProfiles' OR v_profile.value->>'basis' IS DISTINCT FROM 'fixed' THEN
    RAISE EXCEPTION '%', jsonb_build_object('code',400,'errorCode','INVALID_CONTRIBUTION_SETTINGS',
     'message','Invalid contribution currency profile')::text;
   END IF;
   PERFORM public.validate_contribution_settings_internal(v_profile.value);
  END LOOP;
 END IF;
END $$;
CREATE OR REPLACE FUNCTION public.validate_contribution_selection_internal(p_contribution jsonb,p_subtotal numeric,p_currency text)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 v_settings jsonb;
 v_amount numeric := (p_contribution->>'amount')::numeric;
 v_presentation text;
 v_percent boolean;
 v_step integer;
 v_max integer;
BEGIN
 SELECT data->'contribution' INTO v_settings FROM public.form_fields
 WHERE id=(p_contribution->>'fieldId')::bigint;
 IF v_settings IS NULL THEN RETURN; END IF;
 PERFORM public.validate_contribution_settings_internal(v_settings);
 IF v_settings ? 'currencyProfiles' THEN
  v_settings := coalesce(
   v_settings #> ARRAY['currencyProfiles',trim(p_currency)],
   CASE WHEN trim(p_currency) IN ('EUR','GBP','USD')
    THEN '{"presentation":"both","basis":"fixed","allowCustom":true,"presets":[5,10,15],"max":20,"step":1}'::jsonb
    ELSE '{"presentation":"both","basis":"fixed","allowCustom":true,"presets":[50,100,150],"max":200,"step":10}'::jsonb
   END
  );
 END IF;
 IF (v_settings->>'allowCustom')::boolean THEN RETURN; END IF;
 v_presentation := v_settings->>'presentation';
 v_percent := v_settings->>'basis'='percent';
 IF v_presentation IN ('presets','both') AND EXISTS (
  SELECT 1 FROM jsonb_array_elements_text(v_settings->'presets') level
  WHERE public.contribution_level_amount_internal(v_percent,level::numeric,p_subtotal,p_currency)=v_amount
 ) THEN RETURN; END IF;
 IF v_presentation IN ('slider','both') THEN
  v_step := (v_settings->>'step')::numeric::integer;
  v_max := (v_settings->>'max')::numeric::integer;
  IF NOT v_percent AND v_amount <= v_max AND mod(v_amount,v_step)=0 THEN RETURN; END IF;
  IF v_percent AND EXISTS (
   SELECT 1 FROM generate_series(v_step,v_max,v_step) level
   WHERE public.contribution_level_amount_internal(true,level,p_subtotal,p_currency)=v_amount
  ) THEN RETURN; END IF;
 END IF;
 RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','CONTRIBUTION_NOT_OFFERED',
  'fieldId',p_contribution->'fieldId','message','Choose an offered contribution amount')::text;
END $$;
REVOKE ALL ON FUNCTION public.validate_contribution_settings_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.validate_contribution_selection_internal(jsonb,numeric,text) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_forms/contribution.sql
CREATE OR REPLACE FUNCTION public.form_requires_contribution_client_internal(p_form bigint,p_capabilities jsonb)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS (
  SELECT 1 FROM public.form_fields WHERE form=p_form AND type='contribution' AND NOT is_hidden
   AND (is_required AND NOT coalesce(p_capabilities ? 'contribution_v1',false)
        OR data ? 'contribution' AND NOT coalesce(p_capabilities ? 'contribution_settings_v1',false)
        OR (data->'contribution') ? 'currencyProfiles'
           AND NOT coalesce(p_capabilities ? 'contribution_currency_settings_v1',false))
 );
$$;
REVOKE ALL ON FUNCTION public.form_requires_contribution_client_internal(bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;
