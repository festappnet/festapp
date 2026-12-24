-- Transition-only capability bootstrap. v217/v218 remain unchanged for
-- released clients; a context selects legacy or client_sync_v1 exactly once.
CREATE OR REPLACE FUNCTION public.get_app_config_v219(data_in jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_result jsonb;
  v_occasion bigint;
  v_enabled boolean := false;
  v_legacy_occasion bigint;
  v_legacy_context jsonb;
BEGIN
  v_result := public.get_app_config_v218(data_in);
  v_occasion := (v_result#>>'{occasion,id}')::bigint;
  IF v_occasion IS NOT NULL THEN
    SELECT COALESCE((o.data->>'client_sync_v1')::boolean, false)
      AND NOT EXISTS (
        SELECT 1 FROM public.client_sync_component_sources s
        WHERE s.registry_version=(SELECT max(v.registry_version)
          FROM public.client_sync_component_sources v)
          AND NOT s.cutover_ready)
      INTO v_enabled
    FROM public.occasions o
    WHERE o.id = v_occasion;
  END IF;
  -- A direct unit route receives its catalogue and screen metadata in the
  -- existing context request. Occasion/public contexts keep their old payload.
  IF (v_result->>'code')::integer=200 AND data_in->>'unit_id' IS NOT NULL
     AND public.can_read_unit_occasion_catalog((data_in->>'unit_id')::bigint) THEN
    v_result := v_result || jsonb_build_object('unit_dashboard',
      public.get_unit_occasion_dashboard_internal((data_in->>'unit_id')::bigint));
  END IF;
  -- Some published native apps open the organizer catalogue in their home
  -- tab. That unit-only refresh replaced the already loaded app occasion.
  -- Opt in for the affected tenant and release and keep all unit capabilities,
  -- dashboard and identity data from the original response.
  IF v_occasion IS NULL AND (v_result->>'code')::integer = 200
     AND data_in->>'unit_id' IS NOT NULL
     AND nullif(data_in->>'link','') IS NULL
     AND nullif(data_in->>'form_link','') IS NULL
     AND data_in#>>'{platform,platform}' IN ('droid','ios') THEN
    SELECT o.id INTO v_legacy_occasion
    FROM public.organizations org
    JOIN public.occasions o ON o.organization = org.id
      AND o.id = coalesce(org.data->>'REPRESENTATIVE_OCCASION',
                          org.data->>'DEFAULT_OCCASION')::bigint
    WHERE org.id = (data_in->>'organization')::bigint
      AND org.data->>'NATIVE_UNIT_LANDING_LEGACY_VERSION' =
        (data_in#>>'{platform,version}') || '+' || (data_in#>>'{platform,buildNumber}')
      AND o.unit = (data_in->>'unit_id')::bigint
      AND o.is_open AND NOT public.is_demo_occasion(o.id)
      -- A unit-only refresh must not create an occasion membership.
      AND (auth.uid() IS NULL OR EXISTS (
        SELECT 1 FROM public.occasion_users member
        WHERE member.occasion = o.id AND member."user" = auth.uid()
      ));
    IF v_legacy_occasion IS NOT NULL THEN
      v_legacy_context := public.get_app_config_v218(data_in - 'unit_id');
      IF (v_legacy_context->>'code')::integer = 200
         AND (v_legacy_context#>>'{occasion,id}')::bigint = v_legacy_occasion THEN
        v_result := jsonb_set(v_result, '{occasion}', v_legacy_context->'occasion');
      END IF;
    END IF;
  END IF;
  RETURN v_result || jsonb_build_object('client_sync_v1', v_enabled);
END;
$$;

REVOKE ALL ON FUNCTION public.get_app_config_v219(jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_app_config_v219(jsonb)
  TO anon, authenticated;

-- Retain the Medjugorje app context for the published Hvezda Morska build.
UPDATE public.organizations org
SET data = jsonb_set(org.data, '{NATIVE_UNIT_LANDING_LEGACY_VERSION}', '"0.20.658+1213"')
WHERE org.id = 7
  AND coalesce(org.data->>'REPRESENTATIVE_OCCASION', org.data->>'DEFAULT_OCCASION') = '1072508'
  AND EXISTS (
    SELECT 1 FROM public.occasions o
    WHERE o.id = 1072508 AND o.organization = org.id AND o.unit = 983 AND o.is_open
  );
