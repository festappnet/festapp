-- Collect optional organizer newsletter consent with the accepted checkout.

-- SOURCE: eshop_forms/newsletter_consent.sql
CREATE OR REPLACE FUNCTION public.newsletter_collection_enabled_internal(p_features jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
  SELECT coalesce(jsonb_path_exists(p_features,
    '$[*] ? (@.code == "newsletter_collection" && @.is_enabled == true)'),false);
$$;
REVOKE ALL ON FUNCTION public.newsletter_collection_enabled_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.can_enable_newsletter_collection(p_occasion bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT auth.uid() IS NOT NULL AND public.can_edit_occasion(p_occasion) AND EXISTS(
   SELECT 1 FROM public.occasions o JOIN public.units u ON u.id=o.unit AND u.organization=o.organization
   WHERE o.id=p_occasion AND NOT public.is_demo_occasion(o.id)
     AND public.get_verified_unit_identity_internal(u.id) IS NOT NULL);
$$;
REVOKE ALL ON FUNCTION public.can_enable_newsletter_collection(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.can_enable_newsletter_collection(bigint) TO authenticated;

CREATE TABLE public.form_newsletter_consents (
  order_id bigint PRIMARY KEY REFERENCES eshop.orders(id) ON DELETE CASCADE,
  form_id bigint NOT NULL REFERENCES public.forms(id) ON DELETE CASCADE,
  unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
  email_digest bytea NOT NULL,
  consented_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  consent_version integer NOT NULL,
  locale text NOT NULL,
  organizer_revision bigint NOT NULL,
  organizer_name text NOT NULL,
  privacy_url text NOT NULL
);
CREATE INDEX form_newsletter_consents_form_idx ON public.form_newsletter_consents(form_id);
ALTER TABLE public.form_newsletter_consents ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.form_newsletter_consents FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.capture_form_newsletter_consent_internal(
  p_order bigint, p_choice jsonb
) RETURNS void LANGUAGE sql VOLATILE SET search_path=public,extensions AS $$
  INSERT INTO public.form_newsletter_consents(
    order_id,form_id,unit_id,email_digest,consent_version,locale,
    organizer_revision,organizer_name,privacy_url
  )
  SELECT ord.id,f.id,u.id,extensions.digest(lower(btrim(ord.data->>'email')),'sha256'),1,
    CASE WHEN p_choice->>'locale' IN ('cs','de','en','es','pl','sk','uk') THEN p_choice->>'locale' ELSE 'en' END,
    (identity.value->>'revision')::bigint,identity.value->>'legalName',settings.value->>'privacy_url'
  FROM eshop.orders ord
  JOIN public.forms f ON f.id=ord.form
  JOIN public.occasions o ON o.id=f.occasion
  JOIN public.units u ON u.id=o.unit AND u.organization=o.organization
  CROSS JOIN LATERAL (SELECT public.get_verified_unit_identity_internal(u.id) AS value OFFSET 0) identity
  CROSS JOIN LATERAL (SELECT public.normalize_form_metadata_internal(f.data)->'newsletter' AS value OFFSET 0) settings
  WHERE ord.id=p_order
    AND NOT public.is_demo_occasion(o.id)
    AND public.newsletter_collection_enabled_internal(o.features)
    AND settings.value->'enabled'='true'::jsonb
    AND p_choice->'version'='1'::jsonb
    AND p_choice->'unitId'=identity.value->'unitId'
    AND p_choice->'organizerRevision'=identity.value->'revision'
    AND p_choice->'privacyUrl'=settings.value->'privacy_url'
    AND settings.value->>'privacy_url' ~ '^https://[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?([/?#][^[:space:][:cntrl:]]*)?$'
    AND ord.data->>'email' IS NOT NULL AND btrim(ord.data->>'email')<>''
  ON CONFLICT (order_id) DO NOTHING;
$$;
REVOKE ALL ON FUNCTION public.capture_form_newsletter_consent_internal(bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE public.newsletter_optouts (
  unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
  email_digest bytea NOT NULL,
  withdrawn_at timestamptz NOT NULL,
  PRIMARY KEY (unit_id,email_digest)
);

ALTER TABLE public.newsletter_optouts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.newsletter_optouts FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_form_newsletter_contacts(p_form bigint,p_after bigint DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_occasion bigint; v_unit bigint;
BEGIN
  SELECT o.id,o.unit INTO v_occasion,v_unit
  FROM public.forms f JOIN public.occasions o ON o.id=f.occasion WHERE f.id=p_form;
  IF v_occasion IS NULL OR NOT coalesce(public.can_read_participant_contacts(v_occasion),false) THEN
    RAISE insufficient_privilege USING MESSAGE='newsletter contacts required';
  END IF;
  RETURN (
    SELECT coalesce(jsonb_agg(to_jsonb(page) ORDER BY page.order_id),'[]'::jsonb)
    FROM (
      SELECT c.order_id,btrim(o.data->>'email') AS email,c.consented_at
      FROM public.form_newsletter_consents c JOIN eshop.orders o ON o.id=c.order_id AND o.form=c.form_id
      LEFT JOIN public.newsletter_optouts opt ON opt.unit_id=c.unit_id AND opt.email_digest=c.email_digest
      WHERE c.form_id=p_form AND c.unit_id=v_unit AND c.order_id>p_after
        AND (opt.withdrawn_at IS NULL OR c.consented_at>opt.withdrawn_at)
        AND extensions.digest(lower(btrim(o.data->>'email')),'sha256')=c.email_digest
      ORDER BY c.order_id LIMIT 250
    ) page
  );
END $$;
REVOKE ALL ON FUNCTION public.get_form_newsletter_contacts(bigint,bigint) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_form_newsletter_contacts(bigint,bigint) TO authenticated;

-- SOURCE: others/configuration_settings_contract.sql
-- Generated from packages/festapp_contracts/configuration-settings.json.
CREATE OR REPLACE FUNCTION public.configuration_settings_contract_internal_v1() RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $contract$
 SELECT $json${"occasion":{"place_name":{"type":"string","nullable":true,"maxLength":8192},"reply_to":{"type":"email","nullable":true},"timezone":{"type":"timezone","nullable":true},"image":{"type":"string","nullable":true,"maxLength":8192}},"unit":{"reply_to":{"type":"email","nullable":true},"communication_tone":{"type":"string","enum":["formal","informal"],"nullable":true},"timezone":{"type":"timezone","nullable":true},"measurement_enabled":{"type":"boolean"},"measurement_consent_layout":{"type":"string","enum":["bar","modal"],"nullable":true},"measurement_consent_title":{"type":"string","nullable":true,"maxLength":80},"measurement_consent_text":{"type":"string","nullable":true,"maxLength":500},"measurement_gtm_container":{"type":"string","nullable":true,"maxLength":36,"pattern":"^GTM-[A-Z0-9]{4,32}$"},"measurement_scripts":{"type":"string","nullable":true,"maxLength":5000},"measurement_privacy_url":{"type":"string","nullable":true,"maxLength":2048,"pattern":"^(https://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:([0-9]{1,4}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?([/?#][^\\s\\\\]*)?)?$"},"measurement_consent_version":{"type":"integer","minimum":1,"maximum":2147483647},"measurement_consent_bridge":{"type":"boolean"},"measurement_websites":{"type":"array","maxItems":10,"items":{"type":"string","maxLength":2048,"pattern":"^https://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:([0-9]{1,4}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?$","allOf":[{"type":"string","pattern":"^https://(?:(?!(?:[a-z0-9-]+\\.)*(?:[0-9]+|0x[0-9a-f]+)(?::[0-9]+)?$)[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*|(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])(?:\\.(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])){3})(?::(?!443$)(?:0|[1-9][0-9]{0,3}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?$"}]}}},"features":{"ticket":{"is_enabled":{"type":"boolean"},"can_scan_manually":{"type":"boolean"},"show_hidden_note":{"type":"boolean"}},"form":{"is_enabled":{"type":"boolean"},"external_form_link":{"type":"string","nullable":true,"maxLength":8192},"external_price":{"type":"string","nullable":true,"maxLength":8192},"reserve_button_title":{"type":"string","nullable":true,"maxLength":8192},"use_external_form":{"type":"boolean"},"reminder_is_enabled":{"type":"boolean","nullable":true},"reminder_interval_seconds":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000},"deadline_duration_seconds":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000}},"songbook":{"is_enabled":{"type":"boolean"}},"game":{"is_enabled":{"type":"boolean"}},"user_groups":{"is_enabled":{"type":"boolean"}},"my_schedule":{"is_enabled":{"type":"boolean"}},"services":{"is_enabled":{"type":"boolean"},"services_mode":{"type":"string","enum":["stay","capacity_groups"]},"allow_accommodation":{"type":"boolean"},"allow_food":{"type":"boolean"}},"entry_code":{"is_enabled":{"type":"boolean"}},"companions":{"is_enabled":{"type":"boolean"},"max_companions":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000},"allow_user_create":{"type":"boolean"},"allow_admin_assign":{"type":"boolean"}},"blueprint":{"is_enabled":{"type":"boolean"}},"timetable":{"is_enabled":{"type":"boolean"}},"map":{"is_enabled":{"type":"boolean"},"defaultMapZoom":{"type":"number","minimum":0,"maximum":24},"defaultMapLocation":{"type":"object","properties":{"lat":{"type":"number","minimum":-90,"maximum":90},"lng":{"type":"number","minimum":-180,"maximum":180}},"required":["lat","lng"]},"map_layer":{"type":"object","properties":{"logo":{"type":"string","nullable":true,"maxLength":8192},"text":{"type":"string","nullable":true,"maxLength":8192},"logo_link":{"type":"string","nullable":true,"maxLength":8192},"text_link":{"type":"string","nullable":true,"maxLength":8192},"layer_link":{"type":"string","nullable":true,"maxLength":8192},"offlineMapBundleManifestURL":{"type":"string","nullable":true,"maxLength":8192},"forceOfflineMap":{"type":"boolean"}}},"map_layer_offline":{"type":"object","properties":{"logo":{"type":"string","nullable":true,"maxLength":8192},"text":{"type":"string","nullable":true,"maxLength":8192},"logo_link":{"type":"string","nullable":true,"maxLength":8192},"text_link":{"type":"string","nullable":true,"maxLength":8192},"layer_link":{"type":"string","nullable":true,"maxLength":8192},"offlineMapBundleManifestURL":{"type":"string","nullable":true,"maxLength":8192},"forceOfflineMap":{"type":"boolean"}}}},"quotes":{"is_enabled":{"type":"boolean"}},"workshops":{"is_enabled":{"type":"boolean"},"start_time":{"type":"datetime","nullable":true},"registration_not_open_message":{"type":"string","nullable":true,"maxLength":8192}},"volunteers":{"is_enabled":{"type":"boolean"}},"schedule":{"is_enabled":{"type":"boolean"},"schedule_type":{"type":"string","nullable":true,"enum":["basic","advanced","light"]},"enable_children":{"type":"boolean"},"break_definition":{"type":"string","enum":["time","place"]},"afternoon_break_time":{"type":"string","pattern":"^([01][0-9]|2[0-3]):[0-5][0-9]$"},"evening_break_time":{"type":"string","pattern":"^([01][0-9]|2[0-3]):[0-5][0-9]$"},"event_types":{"type":"array","maxItems":100,"items":{"type":"object","properties":{"code":{"type":"string","maxLength":512},"title":{"type":"string","maxLength":512},"colorDefinition":{"type":"string","maxLength":512}},"required":["code","title","colorDefinition"]}}},"contract":{"is_enabled":{"type":"boolean"},"transport":{"type":"string","nullable":true,"maxLength":8192},"departure_point":{"type":"string","nullable":true,"maxLength":8192},"place_of_stay":{"type":"string","nullable":true,"maxLength":8192},"tour_name":{"type":"string","nullable":true,"maxLength":8192},"tour_date":{"type":"string","nullable":true,"maxLength":8192},"notes":{"type":"string","nullable":true,"maxLength":8192},"number_of_days":{"type":"string","nullable":true,"maxLength":8192},"payment_info":{"type":"string","nullable":true,"maxLength":8192}},"deposit":{"is_enabled":{"type":"boolean"},"deposit_mode":{"type":"string","enum":["real","virtual"]},"deposit_deadline":{"type":"string","nullable":true,"maxLength":8192},"deposit_deadline_days":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000},"meta_surcharge_description":{"type":"string","nullable":true,"maxLength":8192}},"import":{"is_enabled":{"type":"boolean"},"import_from_csv":{"type":"boolean"},"import_from_tickets":{"type":"boolean"},"auto_import":{"type":"boolean"}},"global_search":{"is_enabled":{"type":"boolean"}},"event_feedback":{"is_enabled":{"type":"boolean"}},"program_notifications":{"is_enabled":{"type":"boolean"}},"counseling":{"is_enabled":{"type":"boolean"},"counseling_event_type":{"type":"string","nullable":true,"maxLength":8192},"registration_start_time":{"type":"datetime","nullable":true},"max_active_bookings":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000}},"cleaning":{"is_enabled":{"type":"boolean"}},"reception":{"is_enabled":{"type":"boolean"}}},"nativeFeatures":{"services":{"room_rules_enabled":{"type":"boolean"}},"ticket":{"delivery_mode":{"type":"string","enum":["pdf_attachment","inline_qr","both"]},"wallet_enabled":{"type":"boolean"},"pregenerated_tickets":{"type":"boolean"},"wallet_appearance":{"type":"object","properties":{"background_color":{"type":"string","nullable":true},"logo":{"type":"string","nullable":true},"hero_image":{"type":"string","nullable":true}}}},"form":{"payment_deadline":{"type":"object","properties":{"mode":{"type":"string","enum":["custom","none"]}},"required":["mode"]}},"customer_self_service":{"is_enabled":{"type":"boolean"}},"discount_codes":{"is_enabled":{"type":"boolean"}},"newsletter_collection":{"is_enabled":{"type":"boolean"}}},"appOnly":["workshops","map","songbook","game","my_schedule","user_groups","entry_code","timetable","volunteers","companions","schedule","import","global_search","event_feedback","program_notifications","counseling","cleaning","reception"]}$json$::jsonb;
$contract$;
REVOKE ALL ON FUNCTION public.configuration_settings_contract_internal_v1() FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_forms/get_effective_form_data.sql
CREATE OR REPLACE FUNCTION public.get_effective_form_data(p_form_id bigint)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = public, extensions
AS $$
    WITH form_metadata AS MATERIALIZED (
        SELECT public.effective_form_metadata_internal(f.data,u.data) AS metadata,
               o.end_time,
               public.newsletter_collection_enabled_internal(o.features)
                 AND public.get_verified_unit_identity_internal(u.id) IS NOT NULL AS newsletter_enabled
        FROM public.forms f
        JOIN public.occasions o ON o.id = f.occasion
        JOIN public.units u ON u.id = o.unit
        WHERE f.id = p_form_id
    )
    SELECT (CASE WHEN newsletter_enabled THEN metadata ELSE metadata-'newsletter' END) || jsonb_build_object(
        'schedule', coalesce(metadata->'schedule','{}'::jsonb) || jsonb_build_object(
            'end_time', coalesce(nullif(metadata#>'{schedule,end_time}','null'::jsonb),to_jsonb(end_time))
        ),
        'analytics', public.form_measurement_runtime_internal(p_form_id)
    )
    FROM form_metadata;
$$;
REVOKE ALL ON FUNCTION public.get_effective_form_data(bigint)
FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: others/configuration_settings.sql
CREATE OR REPLACE FUNCTION public.apply_occasion_settings_intent_internal_v1(p_occasion bigint, intent jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE current_row public.occasions%ROWTYPE; result jsonb:=intent; f jsonb; old_f jsonb;
 features jsonb; patch jsonb; code text; k text; rule jsonb; supported boolean;
 feature_rules jsonb; cleared text[];
 spec jsonb:=public.configuration_settings_contract_internal_v1();
BEGIN
 SELECT * INTO STRICT current_row FROM public.occasions WHERE id=p_occasion;
 SELECT COALESCE((data->>'IS_APP_SUPPORTED')::boolean,false) INTO supported FROM public.organizations WHERE id=current_row.organization;
 IF intent ? 'settings' THEN
  IF intent ? 'data' THEN RAISE invalid_parameter_value USING MESSAGE='choose settings intent or legacy data'; END IF;
  result:=(result-'settings')||jsonb_build_object('data',public.merge_configuration_settings_internal_v1(current_row.data,intent->'settings','occasion'));
 ELSIF intent ? 'data' THEN
  -- Released full-snapshot clients retain their boundary; known fields share validation.
  IF jsonb_typeof(intent->'data')<>'object' THEN RAISE invalid_parameter_value USING MESSAGE='invalid occasion metadata'; END IF;
  FOR k,rule IN SELECT * FROM jsonb_each(spec->'occasion') LOOP
   IF intent->'data' ? k THEN PERFORM public.validate_configuration_value_internal_v1(intent->'data'->k,rule); END IF;
  END LOOP;
 END IF;
 IF result#>>'{data,image}' IS DISTINCT FROM current_row.data->>'image' AND result#>>'{data,image}' IS NOT NULL
  AND NOT EXISTS(SELECT FROM public.images WHERE link=result#>>'{data,image}' AND (occasion=p_occasion OR unit=current_row.unit)) THEN
  RAISE invalid_parameter_value USING MESSAGE='image must belong to the occasion or its organizer'; END IF;
 IF result ? 'data' THEN result:=jsonb_set(result,'{data}',jsonb_set(result->'data','{client_sync_v1}',COALESCE(current_row.data->'client_sync_v1','false'),true)); END IF;
 IF intent ? 'feature_changes' THEN
  IF intent ? 'features' OR jsonb_typeof(intent->'feature_changes')<>'array' OR jsonb_array_length(intent->'feature_changes')>27 THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid feature settings intent'; END IF;
  features:=COALESCE(current_row.features,'[]');
  IF (SELECT count(*)<>count(DISTINCT x->>'code') FROM jsonb_array_elements(intent->'feature_changes') x) THEN
   RAISE invalid_parameter_value USING MESSAGE='duplicate feature'; END IF;
  FOR patch IN SELECT * FROM jsonb_array_elements(intent->'feature_changes') LOOP
   code:=patch->>'code';
   feature_rules:=coalesce(spec#>ARRAY['features',code],'{}'::jsonb)
                 ||coalesce(spec#>ARRAY['nativeFeatures',code],'{}'::jsonb);
   IF feature_rules='{}'::jsonb THEN RAISE invalid_parameter_value USING MESSAGE='unsupported feature'; END IF;
   PERFORM public.validate_configuration_value_internal_v1(
     patch-ARRAY['code','clear_fields'],jsonb_build_object('type','object','properties',feature_rules));
   IF patch ? 'clear_fields' THEN
    PERFORM public.validate_configuration_value_internal_v1(
      patch->'clear_fields','{"type":"array","maxItems":25,"items":{"type":"string","maxLength":64}}');
   END IF;
   SELECT ARRAY(SELECT jsonb_array_elements_text(coalesce(patch->'clear_fields','[]'::jsonb))) INTO cleared;
   IF EXISTS(SELECT FROM unnest(cleared) field
     WHERE field='is_enabled' OR NOT feature_rules ? field OR patch ? field) THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid feature settings removal'; END IF;
   SELECT value INTO old_f FROM jsonb_array_elements(features) WHERE value->>'code'=code;
   f:=(COALESCE(old_f,jsonb_build_object('code',code,'is_enabled',false))-cleared)||(patch-'clear_fields');
   IF old_f IS NULL THEN
    features:=features||jsonb_build_array(f);
   ELSE
    SELECT jsonb_agg(CASE WHEN item->>'code'=code THEN f ELSE item END ORDER BY position)
    INTO features FROM jsonb_array_elements(features) WITH ORDINALITY AS current_features(item,position);
   END IF;
  END LOOP;
  result:=(result-'feature_changes')||jsonb_build_object('features',features);
 ELSIF NOT (intent ? 'features') THEN
  result:=result||jsonb_build_object('features',COALESCE(current_row.features,'[]'));
 END IF;
 -- Validate shared known settings on both current intent and released snapshots.
 IF jsonb_typeof(result->'features')<>'array' THEN RAISE invalid_parameter_value USING MESSAGE='invalid features'; END IF;
 FOR f IN SELECT * FROM jsonb_array_elements(result->'features') LOOP
  code:=f->>'code';
  SELECT value INTO old_f FROM jsonb_array_elements(COALESCE(current_row.features,'[]')) WHERE value->>'code'=code;
  IF f IS DISTINCT FROM old_f AND spec->'features' ? code THEN
   IF code='map' THEN
    FOR patch IN SELECT * FROM jsonb_array_elements(jsonb_build_array(f->'map_layer',f->'map_layer_offline')) LOOP
     IF COALESCE((patch->>'forceOfflineMap')::boolean,false) AND NULLIF(btrim(patch->>'offlineMapBundleManifestURL'),'') IS NULL THEN
      RAISE invalid_parameter_value USING MESSAGE='MapLibre requires a bundle manifest'; END IF;
    END LOOP;
   END IF;
   -- Incremental writes already validated each edited field. Legacy snapshots
   -- retain their existing shared validation, including room rules.
   IF NOT intent ? 'feature_changes' THEN
    FOR k,rule IN SELECT * FROM jsonb_each(
      (spec->'features'->code) || CASE WHEN code='services'
        THEN coalesce(spec#>ARRAY['nativeFeatures',code],'{}'::jsonb) ELSE '{}'::jsonb END
    ) LOOP
     IF f ? k THEN PERFORM public.validate_configuration_value_internal_v1(f->k,rule); END IF;
    END LOOP;
   END IF;
  END IF;
  IF code='newsletter_collection' AND f->'is_enabled'='true'::jsonb
    AND (old_f->'is_enabled' IS DISTINCT FROM 'true'::jsonb
      OR coalesce((intent->>'unit')::bigint,current_row.unit) IS DISTINCT FROM current_row.unit) THEN
   PERFORM 1 FROM public.units WHERE id=coalesce((intent->>'unit')::bigint,current_row.unit) FOR SHARE;
   PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=coalesce((intent->>'unit')::bigint,current_row.unit) FOR SHARE;
   IF public.get_verified_unit_identity_internal(coalesce((intent->>'unit')::bigint,current_row.unit)) IS NULL THEN
    RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_organizer_verification_required';
   END IF;
  END IF;
  IF code='program_notifications' AND COALESCE((f->>'is_enabled')::boolean,false) THEN RAISE invalid_parameter_value USING MESSAGE='program notifications delivery is not implemented'; END IF;
  IF NOT supported AND spec->'appOnly' ? code AND COALESCE((f->>'is_enabled')::boolean,false)
   AND NOT COALESCE((old_f->>'is_enabled')::boolean,false) THEN RAISE invalid_parameter_value USING MESSAGE='feature requires app-supported tenant'; END IF;
  IF NOT supported AND code='form' AND NOT COALESCE((f->>'is_enabled')::boolean,false) THEN
   RAISE invalid_parameter_value USING MESSAGE='form is required for this tenant'; END IF;
 END LOOP;
 IF intent ? 'title' AND intent->'title'<>'null'::jsonb AND (jsonb_typeof(intent->'title')<>'string' OR nullif(btrim(intent->>'title'),'') IS NULL OR length(intent->>'title')>512) THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid occasion title'; END IF;
 IF COALESCE((intent->>'start_time')::timestamptz,current_row.start_time)>COALESCE((intent->>'end_time')::timestamptz,current_row.end_time) THEN
  RAISE invalid_parameter_value USING MESSAGE='occasion start must precede end'; END IF;
 IF COALESCE((intent->>'is_promoted')::boolean,current_row.is_promoted) AND NULLIF(COALESCE(result->'data',current_row.data)->>'image','') IS NULL THEN
  RAISE invalid_parameter_value USING MESSAGE='promotion requires an occasion image'; END IF;
 IF COALESCE((current_row.data->>'client_sync_v1')::boolean,false) AND NOT current_row.is_hidden AND COALESCE((intent->>'is_hidden')::boolean,false) THEN
  RAISE object_not_in_prerequisite_state USING MESSAGE='disable client_sync_v1 before hiding occasion'; END IF;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.apply_occasion_settings_intent_internal_v1(bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: others/create_occasion_domain_command_internal_v1.sql
CREATE OR REPLACE FUNCTION public.create_occasion_domain_command_internal_v1(p_command_id uuid, p_config jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public, extensions
AS $function$
DECLARE v_actor uuid:=auth.uid(); v_unit bigint; v_organization bigint;
  v_occasion bigint; v_begin jsonb; v_hash text; v_commit public.client_commits%ROWTYPE;
  v_entity jsonb; v_membership jsonb;
BEGIN
  IF p_config IS NULL OR jsonb_typeof(p_config)<>'object'
    OR octet_length(p_config::text)>1048576
    OR EXISTS (SELECT 1 FROM jsonb_object_keys(p_config) key WHERE key NOT IN
      ('id','start_time','end_time','is_open','is_hidden','is_promoted','link','title',
       'description','data','services','organization','unit','features','form_link',
       'has_orders','stats'))
    OR p_config->>'id' IS NOT NULL
    OR nullif(btrim(p_config->>'title'),'') IS NULL THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid occasion aggregate'; END IF;
  v_unit:=NULLIF(p_config->>'unit','')::bigint;
  v_organization:=NULLIF(p_config->>'organization','')::bigint;
  PERFORM 1 FROM public.units u WHERE u.id=v_unit FOR SHARE;
  IF v_actor IS NULL OR v_unit IS NULL OR v_organization IS NULL
    OR NOT EXISTS (SELECT 1 FROM public.units u
      WHERE u.id=v_unit AND u.organization=v_organization)
    OR NOT public.can_create_occasion(v_unit) THEN
    RAISE insufficient_privilege USING MESSAGE='unit editor required'; END IF;
  v_hash:=encode(extensions.digest(convert_to(p_config::text,'UTF8'),'sha256'),'hex');
  v_begin:=public.begin_unit_client_mutation_v1(p_command_id,
    'occasion.create',v_unit,v_actor,v_hash);
  IF v_begin->>'disposition'='replay' THEN RETURN v_begin->'response'; END IF;
  IF public.newsletter_collection_enabled_internal(p_config->'features') THEN
    PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=v_unit FOR SHARE;
    IF public.get_verified_unit_identity_internal(v_unit) IS NULL THEN
      RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_organizer_verification_required';
    END IF;
  END IF;
  PERFORM public.admit_occasion_creation_v1(v_actor,v_unit,v_organization);
  PERFORM public.update_occasion_internal_v1(p_config);
  SELECT o.id,to_jsonb(o)||jsonb_build_object('aggregate_version',1)
    INTO v_occasion,v_entity FROM public.occasions o
    WHERE o.id=currval(pg_get_serial_sequence('public.occasions','id'));
  IF v_occasion IS NULL THEN
    RAISE data_exception USING MESSAGE='occasion create returned no aggregate'; END IF;
  -- The first administration visit normally enrolls the actor with the unit's
  -- existing roles. Creation must be usable before that transport-specific
  -- visit, using that same enrollment owner inside this one transaction.
  -- This is deliberately after receipt replay: retries never restore roles.
  v_membership:=public.add_user_to_occasion_internal_v1(v_occasion,v_actor);
  IF v_membership->>'code' IS DISTINCT FROM '200' THEN
    RAISE insufficient_privilege USING MESSAGE='occasion creator enrollment denied'; END IF;
  INSERT INTO public.client_aggregate_versions
    (aggregate_type,scope_type,scope_id,aggregate_id,version)
  VALUES ('occasion','occasion',v_occasion,v_occasion::text,1);
  INSERT INTO public.client_commits
    (unit,actor_id,actor_display,actor_kind,source,change_class)
  SELECT v_unit,v_actor,nullif(concat_ws(' ',ui.name,ui.surname),''),'user',
    'occasion.create','configuration' FROM public.user_info ui WHERE ui.id=v_actor
  RETURNING * INTO v_commit;
  INSERT INTO public.client_commit_items
    (commit_id,item_index,entity_type,entity_id,operation,safe_label,changed_fields)
  VALUES (v_commit.commit_id,0,'occasion',v_occasion::text,'insert',
    left(v_entity->>'title',240),ARRAY['aggregate']);
  PERFORM public.fanout_unit_catalog_v1(v_commit.commit_id,v_unit);
  RETURN public.finish_client_mutation_v1(p_command_id,jsonb_build_object(
    'status','applied','code',200,'data',jsonb_build_object(
      'occasionId',v_occasion,'occasion',v_entity),
    'mutation',jsonb_build_object('commandId',p_command_id,
      'receiptId',p_command_id,'commitId',v_commit.commit_id,'replayed',false,
      'occurredAt',v_commit.occurred_at),
    'sync',jsonb_build_object('replacements','[]'::jsonb)),v_commit.commit_id);
END; $function$;
REVOKE ALL ON FUNCTION public.create_occasion_domain_command_internal_v1(uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: others/duplicate_occasion.sql
CREATE OR REPLACE FUNCTION public.duplicate_occasion_internal_v1(oc bigint, p_target_unit bigint, p_locale text)
RETURNS bigint
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  new_occ         bigint;
  rec             record;
  new_info_id     bigint;
  v_new_id        bigint;
  new_place_id    bigint;
  new_event_id    bigint;
  new_bp_id       bigint;
  new_pt_id       bigint;
  new_product_id  bigint;
  new_form_id     bigint;
  form_page_maps jsonb:='{}';
  v_source_unit bigint;
  v_target_unit bigint;
  v_organization bigint;
  v_demo boolean;
  v_layout_ids jsonb; v_copied_layout jsonb; v_resource_copy jsonb;
BEGIN
  SELECT unit, organization INTO v_source_unit, v_organization
  FROM public.occasions WHERE id = oc;
  v_target_unit := COALESCE(p_target_unit, v_source_unit);
  v_demo := public.is_demo_occasion(oc);
  IF auth.uid() IS NULL OR v_source_unit IS NULL OR v_target_unit IS NULL
     OR NOT public.can_copy_occasion_source(oc)
     OR public.is_demo_unit(v_target_unit)
     OR NOT public.can_copy_occasion_target(v_target_unit)
     OR NOT EXISTS (SELECT 1 FROM public.units
       WHERE id = v_target_unit AND organization = v_organization) THEN
    RAISE insufficient_privilege USING MESSAGE = 'source and target unit manager required within one organization';
  END IF;

  PERFORM public.notification_center_initialized_internal(v_organization);
  ------------------------------------------------------------------
  -- 1. Duplicate the main occasion record.
  --    Modify the link to ensure uniqueness by appending a unique suffix.
  ------------------------------------------------------------------
  INSERT INTO public.occasions
    (created_at, updated_at, data, is_hidden, is_open, is_promoted, start_time, end_time, link, title, organization, services, unit, features, occasion_hidden, description)
  SELECT now(), now(), data, CASE WHEN v_demo THEN true ELSE is_hidden END,
         CASE WHEN v_demo THEN false ELSE is_open END, CASE WHEN v_demo THEN false ELSE is_promoted END, start_time, end_time,
         '' AS link,
         public.copy_occasion_title_internal(title,p_locale), v_organization, services, v_target_unit,
         (SELECT jsonb_agg(CASE WHEN f.item->>'code' = 'services'
                           THEN f.item - 'room_rules_enabled' ELSE f.item END ORDER BY f.position)
          FROM jsonb_array_elements(features) WITH ORDINALITY AS f(item, position)
          WHERE f.item->>'code' IS DISTINCT FROM 'newsletter_collection'),
         NULL, description
  FROM public.occasions
  WHERE id = oc
  RETURNING id INTO new_occ;

  UPDATE public.occasions SET link=public.reserve_public_link_internal('occasion',new_occ,NULL,true) WHERE id=new_occ;

  ------------------------------------------------------------------
  -- 2. Create temporary mapping tables (old id → new id)
  ------------------------------------------------------------------
  CREATE TEMP TABLE tmp_places (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_events (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_exclusive_groups (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_blueprints (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_blueprint_layout_ids (blueprint bigint,old_id uuid,new_id uuid,PRIMARY KEY(blueprint,old_id)) ON COMMIT DROP;
  PERFORM 1 FROM public.occasions WHERE id=oc FOR UPDATE;
  CREATE TEMP TABLE tmp_product_types (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_products (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_spots (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_inventory_pools (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_inventory_contexts (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_resources (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_resource_slots (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_scanner_fields (old_id bigint,new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_forms (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_information_hidden (old_id bigint, new_id bigint) ON COMMIT DROP;

  ------------------------------------------------------------------
  -- 3. Duplicate tables that reference the occasion directly
  ------------------------------------------------------------------

  -- 3a. Email Templates
  INSERT INTO public.email_templates (html, occasion, unit, subject, organization, code, title)
  SELECT DISTINCT ON (code) html, new_occ, v_target_unit, subject, v_organization, code, title
  FROM public.email_templates
  WHERE occasion = oc
  ORDER BY code, (unit IS NOT DISTINCT FROM v_source_unit) DESC,
    (organization IS NOT DISTINCT FROM v_organization) DESC, id DESC;

  -- 3b. Duplicate information_hidden rows using a loop and record mapping.
  FOR rec IN
    SELECT id, data
    FROM public.information_hidden
    WHERE occasion = oc AND NOT v_demo
  LOOP
    INSERT INTO public.information_hidden (created_at, data, occasion)
    VALUES (now(), rec.data, new_occ)
    RETURNING id INTO new_info_id;

    INSERT INTO tmp_information_hidden (old_id, new_id)
    VALUES (rec.id, new_info_id);
  END LOOP;

  -- 3c. Information – update its foreign key to information_hidden using the mapping.
  INSERT INTO public.information
    (created_at, title, description, is_hidden, "order", updated_at, type, occasion, data, information_hidden, unit)
  SELECT now(), title, description, is_hidden, "order", now(), type, new_occ, data,
         CASE WHEN information_hidden IS NOT NULL
              THEN (SELECT tih.new_id FROM tmp_information_hidden AS tih WHERE tih.old_id = information_hidden)
              ELSE NULL END,
         v_target_unit
  FROM public.information
  WHERE occasion = oc;

  -- 3d. Role Info
  INSERT INTO public.role_info (title, occasion)
  SELECT title, new_occ
  FROM public.role_info
  WHERE occasion = oc;

  ------------------------------------------------------------------
  -- 4. Duplicate tables with additional foreign keys (using loops)
  ------------------------------------------------------------------

  -- 4a. Places
  FOR rec IN
    SELECT id, title, description, type, created_at, coordinates, is_hidden, "order", icon, unit
    FROM public.places
    WHERE occasion = oc
  LOOP
    INSERT INTO public.places
      (title, description, type, created_at, coordinates, is_hidden, updated_at, occasion, "order", icon, unit)
    VALUES (rec.title, rec.description, rec.type, rec.created_at, rec.coordinates, rec.is_hidden, now(), new_occ, rec."order", rec.icon, v_target_unit)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_places (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 4b. Exclusive Groups
  FOR rec IN
    SELECT id, title
    FROM public.exclusive_groups
    WHERE occasion = oc
  LOOP
    INSERT INTO public.exclusive_groups (title, occasion)
    VALUES (rec.title, new_occ)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_exclusive_groups (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 4c. Events – adjust the "place" foreign key using tmp_places.
  FOR rec IN
    SELECT id, title, start_time, end_time, max_participants, description, place, split_for_men_women, is_group_event, is_hidden, type
    FROM public.events
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_place_id
      FROM tmp_places AS t
      WHERE t.old_id = rec.place;

    INSERT INTO public.events
      (created_at, title, start_time, end_time, max_participants, description, place, split_for_men_women, is_group_event, updated_at, is_hidden, occasion, type)
    VALUES (now(), rec.title, rec.start_time, rec.end_time, rec.max_participants, rec.description,
            COALESCE(new_place_id, rec.place), rec.split_for_men_women, rec.is_group_event, now(), rec.is_hidden, new_occ, rec.type)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_events (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 4d. Event Groups – update both parent and child using the event mapping.
  INSERT INTO public.event_groups (event_parent, event_child)
  SELECT
    (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = eg.event_parent),
    (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = eg.event_child)
  FROM public.event_groups eg
  WHERE eg.event_parent IN (SELECT old_id FROM tmp_events)
    AND eg.event_child IN (SELECT old_id FROM tmp_events);

  -- 4e. Event Roles – update event using mapping.
  INSERT INTO public.event_roles (event, role)
  SELECT (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = er.event), er.role
  FROM public.event_roles er
  WHERE er.event IN (SELECT old_id FROM tmp_events);

  -- 4f. Exclusive Events – update both event and group using mappings.
  INSERT INTO public.exclusive_events (event, "group")
  SELECT
    (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = ee.event),
    (SELECT teg.new_id FROM tmp_exclusive_groups AS teg WHERE teg.old_id = ee."group")
  FROM public.exclusive_events ee
  WHERE ee.event IN (SELECT old_id FROM tmp_events)
    AND ee."group" IN (SELECT old_id FROM tmp_exclusive_groups);

  ------------------------------------------------------------------
  -- 5. Duplicate ESHOP tables (using loops)
  ------------------------------------------------------------------

  -- 5a. Blueprints
  FOR rec IN
    SELECT id, data, title, organization, layout
    FROM eshop.blueprints
    WHERE occasion = oc
  LOOP
    PERFORM public.copy_blueprint_image_resources_internal(oc,new_occ,rec.layout);
    v_layout_ids:='{}';v_copied_layout:=rec.layout;
      -- Collect every declared record UUID, including nested preset documents.
      WITH RECURSIVE records(value) AS (
        SELECT rec.layout UNION ALL SELECT child.value FROM records CROSS JOIN LATERAL (
          SELECT item.value FROM jsonb_each(CASE WHEN jsonb_typeof(records.value)='object' THEN records.value ELSE '{}'::jsonb END) item
          UNION ALL SELECT item.value FROM jsonb_array_elements(CASE WHEN jsonb_typeof(records.value)='array' THEN records.value ELSE '[]'::jsonb END) item
        ) child
      )
      INSERT INTO tmp_blueprint_layout_ids(blueprint,old_id,new_id)
      SELECT rec.id,(value->>'id')::uuid,extensions.gen_random_uuid() FROM records WHERE jsonb_typeof(value)='object' AND value ? 'id'
      ON CONFLICT(blueprint,old_id) DO NOTHING;
      SELECT coalesce(jsonb_object_agg(old_id::text,new_id),'{}') INTO v_layout_ids FROM tmp_blueprint_layout_ids WHERE blueprint=rec.id;
      v_copied_layout:=public.remap_blueprint_layout_ids_internal(rec.layout,v_layout_ids);
      PERFORM public.validate_blueprint_layout_internal(v_copied_layout);
       PERFORM public.copy_blueprint_text_resources_internal(oc,NULL,new_occ,v_copied_layout);
       PERFORM public.check_blueprint_text_resources_internal(v_copied_layout,new_occ);
      PERFORM public.check_blueprint_image_resource_internal(v_copied_layout,new_occ);
    INSERT INTO eshop.blueprints
      (created_at, data, title, organization, occasion, updated_at,layout,layout_revision,layout_text_resource_ids)
    VALUES (now(), rec.data, rec.title, v_organization, new_occ, now(),v_copied_layout,0,public.blueprint_text_resource_ids_internal(v_copied_layout,new_occ))
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_blueprints (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 5b. Product Types
  FOR rec IN
    SELECT id, title, description, type, data
    FROM eshop.product_types
    WHERE occasion = oc
  LOOP
    INSERT INTO eshop.product_types
      (created_at, updated_at, title, description, type, data, occasion)
    VALUES (now(), now(), rec.title, rec.description, rec.type, rec.data, new_occ)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_product_types (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 5c. Products – adjust product_type via mapping.
  FOR rec IN
    SELECT id, title, description, price, data, product_type, is_hidden, currency_code, "order", maximum,buyer_fields,max_per_participant
    FROM eshop.products
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_pt_id
      FROM tmp_product_types AS t
      WHERE t.old_id = rec.product_type;

    INSERT INTO eshop.products
      (created_at, updated_at, title, description, price, data, product_type, occasion, is_hidden, currency_code, "order", maximum,buyer_fields,max_per_participant)
    VALUES (now(), now(), rec.title, rec.description, rec.price, rec.data,
            COALESCE(new_pt_id, rec.product_type), new_occ, rec.is_hidden, rec.currency_code, rec."order", rec.maximum,rec.buyer_fields,rec.max_per_participant)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_products (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- Inventory configuration is copied, never its allocations or reservations.
  FOR rec IN SELECT * FROM public.inventory_pools WHERE occasion=oc LOOP
    INSERT INTO public.inventory_pools(title,description,type,data,sellable_capacity,occasion)
    VALUES(rec.title,rec.description,rec.type,rec.data,rec.sellable_capacity,new_occ)
    RETURNING id INTO v_new_id;
    INSERT INTO tmp_inventory_pools VALUES(rec.id,v_new_id);
  END LOOP;
  FOR rec IN SELECT c.* FROM public.inventory_contexts c
    JOIN tmp_inventory_pools m ON m.old_id=c.inventory_pool LOOP
    INSERT INTO public.inventory_contexts(inventory_pool,block_date,title,"order",data)
    VALUES((SELECT new_id FROM tmp_inventory_pools WHERE old_id=rec.inventory_pool),
      rec.block_date,rec.title,rec."order",rec.data) RETURNING id INTO v_new_id;
    INSERT INTO tmp_inventory_contexts VALUES(rec.id,v_new_id);
  END LOOP;
  FOR rec IN SELECT r.* FROM public.resources r
    JOIN tmp_inventory_pools m ON m.old_id=r.inventory_pool LOOP
    v_resource_copy:=public.copy_inventory_resource_configuration_internal(rec.id,
      (SELECT new_id FROM tmp_inventory_pools WHERE old_id=rec.inventory_pool),
      (SELECT new_id FROM tmp_places WHERE old_id=rec.place));
    INSERT INTO tmp_resources VALUES(rec.id,(v_resource_copy->>'resourceId')::bigint);
    INSERT INTO tmp_resource_slots(old_id,new_id)
      SELECT key::bigint,value::text::bigint FROM jsonb_each(v_resource_copy->'slotMap');
  END LOOP;
  INSERT INTO eshop.product_inventory_contexts(product,inventory_context,quantity)
    SELECT p.new_id,c.new_id,x.quantity FROM eshop.product_inventory_contexts x
    JOIN tmp_products p ON p.old_id=x.product
    JOIN tmp_inventory_contexts c ON c.old_id=x.inventory_context;

  -- 5d. Spots – adjust foreign keys for product and blueprint.
  FOR rec IN
    SELECT id, product, secret, secret_expiration_time, title, order_product_ticket, blueprint, inventory_context, resource, resource_slot
    FROM eshop.spots
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_product_id
      FROM tmp_products AS t
      WHERE t.old_id = rec.product;

    SELECT t.new_id INTO new_bp_id
      FROM tmp_blueprints AS t
      WHERE t.old_id = rec.blueprint;

    v_new_id:=public.copy_empty_inventory_spot_internal(rec.id,new_occ,COALESCE(new_product_id, rec.product),COALESCE(new_bp_id, rec.blueprint),
      (SELECT new_id FROM tmp_inventory_contexts WHERE old_id=rec.inventory_context),
      (SELECT new_id FROM tmp_resources WHERE old_id=rec.resource),
      (SELECT new_id FROM tmp_resource_slots WHERE old_id=rec.resource_slot));

    INSERT INTO tmp_spots (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  ------------------------------------------------------------------
  -- Copied geometry and commercial state share the same new UUID mapping.
  -- Holds/orders are deliberately absent and numeric spots/products remap too.
  INSERT INTO eshop.blueprint_seat_bindings(blueprint,node_id,spot,selection_unit,group_node,blocked,product_assignment_mode)
  SELECT bp.new_id,node_map.new_id,sp.new_id,unit_map.new_id,group_map.new_id,sb.blocked,sb.product_assignment_mode
  FROM eshop.blueprint_seat_bindings sb JOIN tmp_blueprints bp ON bp.old_id=sb.blueprint JOIN tmp_spots sp ON sp.old_id=sb.spot
  JOIN tmp_blueprint_layout_ids node_map ON node_map.blueprint=sb.blueprint AND node_map.old_id=sb.node_id
  LEFT JOIN tmp_blueprint_layout_ids unit_map ON unit_map.blueprint=sb.blueprint AND unit_map.old_id=sb.selection_unit
  LEFT JOIN tmp_blueprint_layout_ids group_map ON group_map.blueprint=sb.blueprint AND group_map.old_id=sb.group_node;
  INSERT INTO eshop.blueprint_group_products(blueprint,group_node,product)
  SELECT bp.new_id,node_map.new_id,p.new_id FROM eshop.blueprint_group_products gp
  JOIN tmp_blueprints bp ON bp.old_id=gp.blueprint JOIN tmp_products p ON p.old_id=gp.product
  JOIN tmp_blueprint_layout_ids node_map ON node_map.blueprint=gp.blueprint AND node_map.old_id=gp.group_node;
  INSERT INTO eshop.blueprint_area_bindings(blueprint,node_id,inventory_context,product)
  SELECT bp.new_id,node_map.new_id,c.new_id,p.new_id FROM eshop.blueprint_area_bindings ab JOIN tmp_blueprints bp ON bp.old_id=ab.blueprint
  JOIN tmp_inventory_contexts c ON c.old_id=ab.inventory_context JOIN tmp_products p ON p.old_id=ab.product
  JOIN tmp_blueprint_layout_ids node_map ON node_map.blueprint=ab.blueprint AND node_map.old_id=ab.node_id;

  -- 7. Duplicate Forms and Form Fields
  ------------------------------------------------------------------

  -- 7a. Forms – adjust the blueprint foreign key via mapping and update the link to be unique.
  FOR rec IN
    SELECT id, data, key, type, bank_account, deadline_duration_seconds, is_open, link, blueprint, header, header_off, title, participant_capacity, waitlist_enabled, show_remaining_capacity, waitlist_offer_duration_seconds
    FROM public.forms
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_bp_id
      FROM tmp_blueprints AS t
      WHERE t.old_id = rec.blueprint;

    INSERT INTO public.forms
      (created_at, data, key, occasion, type, bank_account, deadline_duration_seconds, is_open, link, blueprint, header, header_off, updated_at, title, participant_capacity, waitlist_enabled, show_remaining_capacity, waitlist_offer_duration_seconds)
    VALUES (now(), public.normalize_form_metadata_internal(rec.data)-'sale_opening_notifications'-'analytics', uuid_generate_v4(), new_occ, rec.type,
            CASE WHEN v_demo THEN NULL WHEN v_source_unit = v_target_unit OR EXISTS (
              SELECT 1 FROM eshop.unit_bank_accounts uba
              WHERE uba.unit = v_target_unit AND uba.bank_account = rec.bank_account)
              THEN rec.bank_account ELSE NULL END,
            rec.deadline_duration_seconds,
            CASE WHEN v_demo THEN false WHEN v_source_unit <> v_target_unit AND rec.bank_account IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM eshop.unit_bank_accounts uba
                WHERE uba.unit = v_target_unit AND uba.bank_account = rec.bank_account)
              THEN false ELSE rec.is_open END,
            NULL,
            new_bp_id, rec.header, rec.header_off, now(), rec.title, rec.participant_capacity, rec.waitlist_enabled, rec.show_remaining_capacity, rec.waitlist_offer_duration_seconds)
    RETURNING id INTO v_new_id;

    UPDATE public.forms SET link=public.reserve_public_link_internal('form',v_new_id,NULL,true) WHERE id=v_new_id;

    form_page_maps:=form_page_maps||jsonb_build_object(rec.id,public.copy_form_pages_internal(rec.id,v_new_id));
    INSERT INTO tmp_forms (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 7b. Form Fields – update the "form" foreign key and product_type via mapping tables.
  FOR rec IN SELECT ff.* FROM public.form_fields ff WHERE ff.form IN (SELECT old_id FROM tmp_forms)
    AND NOT (ff.type='product_type' AND ff.is_ticket_field AND ff.is_hidden AND EXISTS(SELECT 1 FROM eshop.product_types pt WHERE pt.id=ff.product_type AND pt.type='spot')
      AND NOT EXISTS(SELECT 1 FROM eshop.products p WHERE p.product_type=ff.product_type)) LOOP
    INSERT INTO public.form_fields(created_at,title,description,data,type,is_required,form,is_hidden,"order",product_type,is_ticket_field,page_id)
    VALUES(now(),rec.title,rec.description,rec.data,rec.type,rec.is_required,
      (SELECT new_id FROM tmp_forms WHERE old_id=rec.form),
      CASE WHEN rec.type='product_type' AND rec.is_ticket_field AND EXISTS(SELECT 1 FROM eshop.product_types pt WHERE pt.id=rec.product_type AND pt.type='spot')
        THEN false ELSE rec.is_hidden END,rec."order",
      (SELECT new_id FROM tmp_product_types WHERE old_id=rec.product_type),rec.is_ticket_field,
      (form_page_maps->rec.form::text->>rec.page_id::text)::uuid) RETURNING id INTO v_new_id;
    INSERT INTO tmp_scanner_fields VALUES(rec.id,v_new_id);
  END LOOP;
  INSERT INTO public.scanner_settings(occasion_id,config)
  SELECT new_occ,jsonb_set(jsonb_set(config,'{products}',jsonb_build_object('mode',config#>>'{products,mode}',
    'ids',coalesce((SELECT jsonb_agg(m.new_id ORDER BY n) FROM jsonb_array_elements(config#>'{products,ids}') WITH ORDINALITY x(p,n) JOIN tmp_products m ON m.old_id=p::text::bigint),'[]'::jsonb),
    'order',coalesce((SELECT jsonb_agg(m.new_id ORDER BY n) FROM jsonb_array_elements(config#>'{products,order}') WITH ORDINALITY x(p,n) JOIN tmp_products m ON m.old_id=p::text::bigint),'[]'::jsonb))),
    '{fields}',coalesce((SELECT jsonb_agg(CASE WHEN f->>'source'='builtin' THEN f ELSE
      f||jsonb_build_object('form_id',fm.new_id,'field_id',ff.new_id,'key',(CASE WHEN f->>'source'='ticket_field' THEN 'ticket' ELSE 'order' END)||':'||fm.new_id||':'||ff.new_id) END ORDER BY n)
      FROM jsonb_array_elements(config->'fields') WITH ORDINALITY x(f,n)
      LEFT JOIN tmp_forms fm ON fm.old_id=(f->>'form_id')::bigint LEFT JOIN tmp_scanner_fields ff ON ff.old_id=(f->>'field_id')::bigint
      WHERE f->>'source'='builtin' OR (fm.new_id IS NOT NULL AND ff.new_id IS NOT NULL)),'[]'::jsonb))
  FROM public.scanner_settings WHERE occasion_id=oc;


  ------------------------------------------------------------------
  -- 8. Return the new occasion id
  ------------------------------------------------------------------
  -- References are remapped only after the complete type map exists.
  UPDATE public.occasions o SET features=(SELECT jsonb_agg(CASE WHEN f->>'code'='ticket' AND f ? 'layout'
    THEN jsonb_set(f,'{layout,templates}',(SELECT jsonb_object_agg(t.key,jsonb_set(t.value,'{elements}',
      (SELECT jsonb_agg(CASE WHEN e->>'binding'='productType' THEN jsonb_set(e,'{productTypeId}',
        to_jsonb((SELECT m.new_id FROM tmp_product_types m WHERE m.old_id=(e->>'productTypeId')::bigint))) ELSE e END ORDER BY n)
       FROM jsonb_array_elements(t.value->'elements') WITH ORDINALITY x(e,n)))) FROM jsonb_each(f->'layout'->'templates') t)) ELSE f END ORDER BY n)
    FROM jsonb_array_elements(o.features) WITH ORDINALITY x(f,n)) WHERE o.id=new_occ;
  PERFORM public.validate_ticket_layout_references(new_occ,f->'layout') FROM public.occasions o CROSS JOIN LATERAL jsonb_array_elements(o.features) f WHERE o.id=new_occ AND f->>'code'='ticket' AND f ? 'layout';
  DROP TABLE tmp_places, tmp_events, tmp_exclusive_groups, tmp_blueprints,tmp_blueprint_layout_ids,
    tmp_product_types, tmp_products, tmp_spots, tmp_forms, tmp_information_hidden,
    tmp_inventory_pools,tmp_inventory_contexts,tmp_resources,tmp_resource_slots,tmp_scanner_fields;
  PERFORM public.assert_form_primary_products_internal(id) FROM public.forms WHERE occasion=new_occ;
  PERFORM public.notification_center_form_created_internal(id) FROM public.forms WHERE occasion=new_occ;
  RETURN new_occ;
END;
$$ LANGUAGE plpgsql;
REVOKE ALL ON FUNCTION public.duplicate_occasion_internal_v1(bigint,bigint)
  FROM PUBLIC, anon, authenticated, service_role;

-- Existing internal callers retain same-unit semantics.
CREATE OR REPLACE FUNCTION public.duplicate_occasion_internal_v1(oc bigint)
RETURNS bigint LANGUAGE sql VOLATILE SECURITY DEFINER
SET search_path = public, extensions AS $$
  SELECT public.duplicate_occasion_internal_v1(oc, NULL);
$$;
REVOKE ALL ON FUNCTION public.duplicate_occasion_internal_v1(bigint,bigint,text) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_forms/form_settings.sql
-- Metadata patch owner for all administrative form settings. Private helpers;
-- authorization, locking, receipt and side effects stay in the form command.
CREATE OR REPLACE FUNCTION public.form_settings_keys_internal()
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT '{"is_reminder_enabled":null,"reminder_interval_seconds":null,"communication_tone":null,"show_payment_qr_in_email":null,
 "variable_symbol":["type","starting_number"],"payment_message":["type"],
 "payments":["bankEnabled","stripeConnectionId","providerConnections","cashEnabled","cashInstructions"],
 "payment_deadline":["mode"],
 "analytics":["enabled","purchase_timing"],
 "waitlist":["show_count"],
 "newsletter":["enabled","privacy_url"],
 "design":["embed_inherit_style","is_card_design","primary_color","secondary_color","background_mode","theme_mode","font_family","countdown_style","presale_header"],
 "sale_opening_notifications":["enabled","collection_paused"],
 "schedule":["start_time","end_time","enable_countdown","countdown_title"]}'::jsonb;
$$;

CREATE OR REPLACE FUNCTION public.normalize_form_metadata_internal(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE result jsonb:='{}'; item jsonb; section jsonb; k text;
BEGIN
 IF p_data IS NULL OR p_data='null'::jsonb THEN RETURN result; END IF;
 IF jsonb_typeof(p_data)='object' THEN result:=p_data;
 ELSIF jsonb_typeof(p_data)='array' THEN
  -- Released readers already normalize historical [null,{metadata}] bundles.
  FOR item IN SELECT value FROM jsonb_array_elements(p_data) LOOP
   IF item='null'::jsonb THEN CONTINUE; END IF;
   IF jsonb_typeof(item)<>'object' THEN RAISE invalid_parameter_value USING MESSAGE='invalid form metadata'; END IF;
   result:=result||item;
  END LOOP;
 ELSE RAISE invalid_parameter_value USING MESSAGE='invalid form metadata';
 END IF;
 section:=coalesce(nullif(result->'schedule','null'::jsonb),'{}'::jsonb);
 IF jsonb_typeof(section)<>'object' THEN RAISE invalid_parameter_value USING MESSAGE='invalid form schedule'; END IF;
 FOREACH k IN ARRAY ARRAY['start_time','end_time'] LOOP
  -- Match the runtime reader's historical nested/root precedence, then retire
  -- the root alias. Otherwise clearing a nested override resurrects old dates.
  IF (NOT section ? k OR section->k='null'::jsonb) AND result ? k THEN
   section:=section||jsonb_build_object(k,result->k);
  END IF;
  result:=result-k;
  IF section->>k='' THEN section:=section-k;
  ELSIF section->>k IS NOT NULL AND (section->>k) !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$' THEN
   -- Interpret released timestamps exactly as the existing runtime did. Emit
   -- an explicit instant for current editors; new patches still require ISO.
   section:=section||jsonb_build_object(k,(section->>k)::timestamptz);
  END IF;
 END LOOP;
 IF section='{}'::jsonb THEN result:=result-'schedule';
 ELSE result:=result||jsonb_build_object('schedule',section); END IF;
 RETURN result;
END $$;

-- Full released-client metadata is translated to the same known-settings patch.
CREATE OR REPLACE FUNCTION public.form_settings_from_metadata_internal(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE result jsonb:='{}'; d jsonb:=public.normalize_form_metadata_internal(p_data); spec record; k text; section jsonb;
BEGIN
 FOR spec IN SELECT * FROM jsonb_each(public.form_settings_keys_internal()) LOOP
  IF spec.key IN ('payments','sale_opening_notifications','analytics','waitlist','show_payment_qr_in_email','newsletter') AND NOT d ? spec.key THEN CONTINUE; END IF;
  IF spec.value='null'::jsonb OR NOT d ? spec.key OR d->spec.key='null'::jsonb THEN
   result:=result||jsonb_build_object(spec.key,coalesce(d->spec.key,'null'::jsonb));
  ELSE
   IF spec.key='payments' THEN result:=result||jsonb_build_object(spec.key,d->spec.key); CONTINUE; END IF;
   IF jsonb_typeof(d->spec.key)<>'object' THEN RAISE invalid_parameter_value USING MESSAGE='invalid form settings section: '||spec.key; END IF;
   section:='{}';
   FOR k IN SELECT jsonb_array_elements_text(spec.value) LOOP
    IF spec.key<>'analytics' OR (d->spec.key) ? k THEN
     section:=section||jsonb_build_object(k,coalesce(d->spec.key->k,'null'::jsonb));
    END IF;
   END LOOP;
   result:=result||jsonb_build_object(spec.key,section);
  END IF;
 END LOOP;
 RETURN result;
END $$;

CREATE OR REPLACE FUNCTION public.apply_form_settings_internal(p_data jsonb,p_patch jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE result jsonb:=public.normalize_form_metadata_internal(p_data); spec jsonb:=public.form_settings_keys_internal();
 entry record; field record; section jsonb; v jsonb; k text; path text; n numeric; starts timestamptz; ends timestamptz;
BEGIN
 IF result ? 'analytics' AND result->'analytics'<>'null'::jsonb AND (jsonb_typeof(result->'analytics')<>'object' OR
   EXISTS(SELECT 1 FROM jsonb_object_keys(result->'analytics') analytics_key WHERE analytics_key NOT IN ('enabled','purchase_timing'))) THEN
  RAISE invalid_parameter_value USING MESSAGE='unsupported analytics setting'; END IF;
 IF p_patch IS NULL OR jsonb_typeof(p_patch)<>'object' OR octet_length(p_patch::text)>131072 THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid form settings patch'; END IF;
 FOR entry IN SELECT * FROM jsonb_each(p_patch) LOOP
  IF NOT spec ? entry.key THEN RAISE invalid_parameter_value USING MESSAGE='unsupported form setting: '||entry.key; END IF;
  IF spec->entry.key='null'::jsonb THEN
   IF entry.value='null'::jsonb THEN result:=result-entry.key; CONTINUE; END IF;
   IF entry.key='is_reminder_enabled' AND jsonb_typeof(entry.value)<>'boolean' THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid reminder mode'; END IF;
   IF entry.key='show_payment_qr_in_email' AND jsonb_typeof(entry.value)<>'boolean' THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid payment QR email setting'; END IF;
   IF entry.key='reminder_interval_seconds' THEN
    IF jsonb_typeof(entry.value)<>'number' THEN RAISE invalid_parameter_value USING MESSAGE='invalid reminder interval'; END IF;
    n:=(entry.value::text)::numeric;
    IF n<>trunc(n) OR n<0 OR n>9007199254740991 THEN RAISE invalid_parameter_value USING MESSAGE='invalid reminder interval'; END IF;
   END IF;
   IF entry.key='communication_tone' AND entry.value NOT IN ('"formal"'::jsonb,'"informal"'::jsonb) THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid communication tone'; END IF;
   result:=result||jsonb_build_object(entry.key,entry.value);
   CONTINUE;
  END IF;
  IF entry.value<>'null'::jsonb AND jsonb_typeof(entry.value)<>'object' THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid form settings section: '||entry.key; END IF;
  IF entry.key='payments' THEN
   result:=jsonb_set(result,'{payments}',public.merge_form_payments_internal(result->'payments',entry.value));
   CONTINUE;
  END IF;
  section:=coalesce(nullif(result->entry.key,'null'::jsonb),'{}'::jsonb);
  IF jsonb_typeof(section)<>'object' THEN section:='{}'; END IF;
  FOR field IN
   SELECT * FROM jsonb_each(CASE WHEN entry.value='null'::jsonb THEN
    (SELECT jsonb_object_agg(value,'null'::jsonb) FROM jsonb_array_elements_text(spec->entry.key)) ELSE entry.value END)
  LOOP
   k:=field.key;v:=field.value;path:=entry.key||'.'||k;
   IF NOT (spec->entry.key) ? k THEN RAISE invalid_parameter_value USING MESSAGE='unsupported form setting: '||path; END IF;
   IF v='null'::jsonb THEN section:=section-k;CONTINUE; END IF;
   IF path IN ('newsletter.enabled','waitlist.show_count','analytics.enabled','payments.bankEnabled','design.embed_inherit_style','design.is_card_design','schedule.enable_countdown','sale_opening_notifications.enabled','sale_opening_notifications.collection_paused') THEN
    IF jsonb_typeof(v)<>'boolean' THEN RAISE invalid_parameter_value USING MESSAGE='invalid boolean setting: '||path; END IF;
   ELSIF path='newsletter.privacy_url' THEN
    IF jsonb_typeof(v)<>'string' OR length(v#>>'{}')>2048
      OR (v#>>'{}') !~ '^https://[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?([/?#][^[:space:][:cntrl:]]*)?$' THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid newsletter privacy URL';
    END IF;
   ELSIF path='analytics.purchase_timing' THEN
    IF v NOT IN ('"order"'::jsonb,'"paid"'::jsonb) THEN RAISE invalid_parameter_value USING MESSAGE='invalid purchase timing'; END IF;
   ELSIF path='payments.providerConnections' THEN
    IF jsonb_typeof(v)<>'object' THEN RAISE invalid_parameter_value USING MESSAGE='invalid provider connections'; END IF;
    IF EXISTS(SELECT 1 FROM jsonb_each(v) x WHERE jsonb_typeof(x.value)<>'string' OR NOT EXISTS(SELECT 1 FROM eshop.payment_providers WHERE provider_key=x.key AND hosted_checkout)) THEN
     RAISE invalid_parameter_value USING MESSAGE='unknown payment provider'; END IF;
    PERFORM (x.value#>>'{}')::uuid FROM jsonb_each(v) x;
   ELSIF path='variable_symbol.starting_number' THEN
    IF jsonb_typeof(v)<>'number' OR v::text !~ '^[0-9]{1,10}$' OR (v::text)::bigint NOT BETWEEN 1 AND 9999999999 THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid sequence starting number'; END IF;
   ELSE
    IF jsonb_typeof(v)<>'string' THEN RAISE invalid_parameter_value USING MESSAGE='invalid string setting: '||path; END IF;
    IF length(v#>>'{}')>(CASE WHEN path IN ('schedule.countdown_title') THEN 65536 ELSE 128 END) THEN
     RAISE invalid_parameter_value USING MESSAGE='form setting too long: '||path; END IF;
    IF path='payment_deadline.mode' AND v NOT IN ('"inherit"'::jsonb,'"custom"'::jsonb,'"none"'::jsonb) THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid payment deadline mode'; END IF;
    IF path='variable_symbol.type'  AND v NOT IN ('"random"'::jsonb,'"sequence"'::jsonb) OR
       path='payment_message.type' AND v NOT IN ('"name_surname"'::jsonb,'"none"'::jsonb,'"occasion_title"'::jsonb) THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid setting mode: '||path; END IF;
    IF path='design.presale_header' AND v NOT IN ('"event_and_date"'::jsonb,'"date"'::jsonb,'"none"'::jsonb) THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid presale header'; END IF;
    IF path='design.theme_mode'  AND v NOT IN ('"system"'::jsonb,'"light"'::jsonb,'"dark"'::jsonb) THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid form theme mode'; END IF;
    IF path='design.background_mode' AND v NOT IN ('"solid"'::jsonb,'"gradient"'::jsonb) THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid background mode'; END IF;
    IF path IN ('design.primary_color','design.secondary_color') AND (v#>>'{}') !~ '^#[0-9a-fA-F]{6}([0-9a-fA-F]{2})?$' THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid design color'; END IF;
    IF path IN ('design.font_family','design.countdown_style') AND length(btrim(v#>>'{}'))=0 THEN
     RAISE invalid_parameter_value USING MESSAGE='empty design setting'; END IF;
    IF path='payments.stripeConnectionId' THEN PERFORM (v#>>'{}')::uuid; END IF;
    IF path IN ('schedule.start_time','schedule.end_time') THEN
     IF (v#>>'{}') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$' THEN
      RAISE invalid_parameter_value USING MESSAGE='schedule requires an ISO instant with explicit timezone'; END IF;
     PERFORM (v#>>'{}')::timestamptz;
    END IF;
   END IF;
   section:=section||jsonb_build_object(k,v);
  END LOOP;
  -- Section reset removes only known authoring keys, preserving lifecycle flags
  -- (sale_preparation) and unrelated metadata owned by other contracts.
  IF section='{}'::jsonb THEN result:=result-entry.key;
  ELSE result:=result||jsonb_build_object(entry.key,section); END IF;
 END LOOP;
 IF p_patch ? 'variable_symbol' AND result#>>'{variable_symbol,type}'='sequence' AND
   (coalesce(result#>>'{variable_symbol,starting_number}','') !~ '^[0-9]{1,10}$' OR
    (result#>>'{variable_symbol,starting_number}')::bigint NOT BETWEEN 1 AND 9999999999) THEN
  RAISE invalid_parameter_value USING MESSAGE='sequence requires starting number'; END IF;
 IF p_patch ? 'schedule' THEN
  starts:=nullif(result#>>'{schedule,start_time}','')::timestamptz;
  ends:=nullif(result#>>'{schedule,end_time}','')::timestamptz;
  IF ends<starts THEN RAISE invalid_parameter_value USING MESSAGE='form sale end precedes start'; END IF;
 END IF;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.form_settings_keys_internal(),public.normalize_form_metadata_internal(jsonb),
 public.form_settings_from_metadata_internal(jsonb),public.apply_form_settings_internal(jsonb,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_forms/duplicate_form_to_occasion.sql
CREATE OR REPLACE FUNCTION public.duplicate_form_to_occasion_internal_v1(
    source_form_id BIGINT,
    target_occasion_link TEXT,
    p_locale TEXT DEFAULT 'en'
)
RETURNS BIGINT -- Returns the ID of the new form
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    user_id UUID := auth.uid();
    target_occasion_id BIGINT;
    target_organization_id BIGINT;
    source_occasion_id BIGINT;
    source_unit_id BIGINT;
    has_source_permission BOOLEAN;
    has_target_permission BOOLEAN;
    new_form_id BIGINT;
    page_map jsonb;
    v_new_form_link TEXT;
    form_field_record RECORD;
    new_product_type_id BIGINT;
    product_record RECORD;
BEGIN
    -- Step 1: Resolve the target occasion ID and its organization ID from its link.
    SELECT id, organization INTO target_occasion_id, target_organization_id
    FROM public.occasions WHERE id = public.resolve_occasion_link_internal(target_occasion_link);
    IF target_occasion_id IS NULL THEN
        RAISE EXCEPTION 'Target occasion not found for link: %', target_occasion_link;
    END IF;

    PERFORM public.check_occasion_writable(target_occasion_id);

    PERFORM public.notification_center_initialized_internal(target_organization_id);
    -- Step 2: Get the source occasion and unit IDs for permission checking.
    SELECT f.occasion, o.unit
    INTO source_occasion_id, source_unit_id
    FROM public.forms f
    JOIN public.occasions o ON f.occasion = o.id
    WHERE f.id = source_form_id;

    IF source_occasion_id IS NULL THEN
        RAISE EXCEPTION 'Source form not found.';
    END IF;

    -- Step 3: Check if the user has editor_view rights on the source occasion or its unit.
    SELECT public.can_copy_form_source(source_occasion_id)
    INTO has_source_permission;

    IF NOT has_source_permission THEN
        RAISE EXCEPTION 'Insufficient permissions to view the source form.';
    END IF;

    -- Step 4: Check if the user has editor rights on the target occasion.
    SELECT public.can_copy_form_target(target_occasion_id)
    INTO has_target_permission;

    IF NOT has_target_permission THEN
        RAISE EXCEPTION 'Insufficient permissions to create a form in the target occasion.';
    END IF;

    -- Step 6: Copy the main form record to the target occasion.
    INSERT INTO public.forms (title, data, occasion, type, bank_account, deadline_duration_seconds, is_open, link, blueprint, header, header_off,participant_capacity,waitlist_enabled,show_remaining_capacity,waitlist_offer_duration_seconds)
    SELECT
        public.copy_occasion_title_internal(title,p_locale),
        CASE WHEN source_unit_id IS DISTINCT FROM (SELECT unit FROM public.occasions WHERE id=target_occasion_id)
          THEN public.strip_form_payment_connections_internal(public.normalize_form_metadata_internal(data)) ELSE public.normalize_form_metadata_internal(data) END - 'sale_opening_notifications' - 'analytics' - 'newsletter',
        target_occasion_id,
        type,
        bank_account,
        deadline_duration_seconds,
        CASE WHEN source_unit_id IS DISTINCT FROM (SELECT unit FROM public.occasions WHERE id=target_occasion_id)
          AND data#>'{payments,bankEnabled}'='false'::jsonb THEN false ELSE is_open END,
        NULL,
        (SELECT b.id FROM eshop.blueprints b
          WHERE b.id = forms.blueprint
            AND b.occasion = target_occasion_id
            AND b.organization = target_organization_id),
        header,
        header_off,participant_capacity,waitlist_enabled,show_remaining_capacity,waitlist_offer_duration_seconds
    FROM public.forms
    WHERE id = source_form_id
    RETURNING id INTO new_form_id;

    UPDATE public.forms SET link=public.reserve_public_link_internal('form',new_form_id,NULL,true) WHERE id=new_form_id;

    -- Step 7: Loop through each field of the source form and perform a deep copy.
    page_map:=public.copy_form_pages_internal(source_form_id,new_form_id);
    FOR form_field_record IN
        SELECT ff.* FROM public.form_fields ff WHERE ff.form = source_form_id
          -- Empty hidden primary selectors are obsolete presentation fields.
          AND NOT (ff.type='product_type' AND ff.is_ticket_field AND ff.is_hidden AND EXISTS(SELECT 1 FROM eshop.product_types pt
            WHERE pt.id=ff.product_type AND pt.type='spot')
            AND NOT EXISTS(SELECT 1 FROM eshop.products p WHERE p.product_type=ff.product_type))
    LOOP
        -- Check if the field is linked to a product type.
        IF form_field_record.product_type IS NOT NULL THEN
            -- A) If yes, perform a deep copy of the product type and its products.
            INSERT INTO eshop.product_types (title, description, type, data, occasion, maximum)
            SELECT title, description, type, data, target_occasion_id, maximum
            FROM eshop.product_types
            WHERE id = form_field_record.product_type
            RETURNING id INTO new_product_type_id;

            FOR product_record IN
                SELECT * FROM eshop.products WHERE product_type = form_field_record.product_type
            LOOP
                INSERT INTO eshop.products (title, description, price, data, product_type, occasion, is_hidden, currency_code, "order", maximum,buyer_fields,max_per_participant)
                VALUES (
                    product_record.title, product_record.description, product_record.price, product_record.data,
                    new_product_type_id, target_occasion_id, product_record.is_hidden, product_record.currency_code,
                    product_record.order, product_record.maximum,product_record.buyer_fields,product_record.max_per_participant
                );
            END LOOP;

            INSERT INTO public.form_fields (title, description, data, type, is_required, form, is_hidden, "order", product_type, is_ticket_field, page_id)
            VALUES (
                form_field_record.title, form_field_record.description, form_field_record.data, form_field_record.type,
                form_field_record.is_required, new_form_id,
                CASE WHEN form_field_record.type='product_type' AND form_field_record.is_ticket_field AND EXISTS(SELECT 1 FROM eshop.product_types pt WHERE pt.id=form_field_record.product_type AND pt.type='spot')
                  THEN false ELSE form_field_record.is_hidden END, form_field_record.order,
                new_product_type_id, form_field_record.is_ticket_field, (page_map->>form_field_record.page_id::text)::uuid
            );
        ELSE
            -- B) If not, perform a simple copy of the form field.
            INSERT INTO public.form_fields (title, description, data, type, is_required, form, is_hidden, "order", product_type, is_ticket_field, page_id)
            VALUES (
                form_field_record.title, form_field_record.description, form_field_record.data, form_field_record.type,
                form_field_record.is_required, new_form_id, form_field_record.is_hidden, form_field_record.order,
                NULL, form_field_record.is_ticket_field, (page_map->>form_field_record.page_id::text)::uuid
            );
        END IF;
    END LOOP;

    -- Step 8: Return the ID of the newly created form.
    PERFORM public.notification_center_form_created_internal(new_form_id);
    PERFORM public.assert_form_seating_source_internal(new_form_id);
    PERFORM public.assert_form_primary_products_internal(new_form_id);
    RETURN new_form_id;
END;
$$;
REVOKE ALL ON FUNCTION public.duplicate_form_to_occasion_internal_v1(bigint,text,text) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_orders/create_ticket_order_client_sync_v1.sql
CREATE OR REPLACE FUNCTION public.create_ticket_order_command_internal(
  p_order jsonb,p_command_id uuid,p_client_id uuid,p_context jsonb DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_actor uuid:=auth.uid(); v_occasion bigint; v_begin jsonb; v_hash text; v_legacy_hash text; v_request jsonb;
  v_result jsonb; v_symbol text; v_before_users uuid[]; v_actor_kind text; v_origin jsonb; v_form bigint;
BEGIN
  IF p_order IS NULL OR jsonb_typeof(p_order)<>'object'
    OR octet_length(p_order::text)>4194304 OR p_command_id IS NULL
    OR (v_actor IS NULL AND p_client_id IS NULL) THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid ticket order command'; END IF;
  SELECT f.occasion INTO v_occasion FROM public.forms f
    WHERE f.key=NULLIF(p_order->>'form','')::uuid;
  IF v_occasion IS NULL THEN
    RAISE invalid_parameter_value USING MESSAGE='ticket order form not found'; END IF;
  v_request:=jsonb_build_object('occasion',v_occasion,'order',public.strip_payment_sources_internal(p_order))
    ||CASE WHEN p_context IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('administration',p_context) END;
  v_hash:=encode(extensions.digest(convert_to((v_request#-'{order,metaPurchaseConsent}')::text,'UTF8'),'sha256'),'hex');
  IF p_order ? 'metaPurchaseConsent' THEN
    -- Historical receipts may bind the original consent. Match their exact
    -- request and buyer; new claims always use the consent-independent hash.
    v_legacy_hash:=encode(extensions.digest(convert_to((v_request#-'{order,metaPurchaseConsent,matching}')::text,'UTF8'),'sha256'),'hex');
    IF EXISTS(SELECT FROM public.client_mutation_receipts r WHERE r.command_id=p_command_id
      AND r.command_name='inventory.order.create' AND r.occasion=v_occasion
      AND r.actor_id IS NOT DISTINCT FROM v_actor
      AND (v_actor IS NOT NULL OR r.actor_client_id=p_client_id)
      AND r.request_sha256=v_legacy_hash) THEN
      v_hash:=v_legacy_hash;
    END IF;
  END IF;
  IF v_actor IS NULL THEN
    v_begin:=public.begin_anonymous_client_mutation_v1(p_command_id,
      'inventory.order.create',v_occasion,p_client_id,v_hash);
    v_actor_kind:='unknown';
  ELSE
    v_begin:=public.begin_client_mutation_v1(p_command_id,
      'inventory.order.create',v_occasion,v_actor,v_hash);
    v_actor_kind:='user';
  END IF;
  IF v_begin->>'disposition'='replay' THEN
    v_result := v_begin->'response';
    IF v_result#>'{data,order}' IS NOT NULL AND v_result#>>'{data,order,order_symbol}' IS NULL THEN
      v_symbol := public.read_order_identity((v_result#>>'{data,order,id}')::bigint,
        v_occasion, (SELECT organization FROM public.occasions WHERE id=v_occasion));
      IF v_symbol IS NOT NULL THEN
        v_result := jsonb_set(v_result, '{data,order,order_symbol}', to_jsonb(v_symbol));
      END IF;
    END IF;
    IF p_context IS NULL AND public.form_measurement_visitor_role_internal(
      (SELECT form FROM eshop.orders WHERE id=(v_result#>>'{data,order,id}')::bigint)) IN ('visitor','anonymous') THEN
      v_result:=jsonb_set(v_result,'{data,analytics}',coalesce(public.form_purchase_datalayer_internal((v_result#>>'{data,order,id}')::bigint),public.form_conversion_datalayer_internal((v_result#>>'{data,order,id}')::bigint,'free_registration'),'null'::jsonb));
    END IF;
    RETURN public.project_local_payment_reference_order_internal(v_result);
  END IF;
  IF p_context IS NULL THEN
    BEGIN
      PERFORM public.payment_policy_fence_internal((SELECT organization FROM public.occasions WHERE id=v_occasion));
      PERFORM public.lock_blueprint_scope_internal(ARRAY[v_occasion]);
      SELECT id INTO v_form FROM public.forms WHERE key=(p_order->>'form')::uuid FOR UPDATE;
      PERFORM public.check_customer_form_revision_internal(v_form,'regular',p_order);
    EXCEPTION WHEN raise_exception THEN
      IF left(SQLERRM,1)<>'{' THEN RAISE; END IF;
      RETURN public.complete_client_mutation_outcome_v1(p_command_id,'rejected',409,SQLERRM::jsonb);
    END;
  END IF;
  IF p_order ? 'checkoutOrigin' THEN
    SELECT id INTO v_form FROM public.forms WHERE key=(p_order->>'form')::uuid;
    v_origin:=public.read_checkout_origin_internal(p_order->>'checkoutOrigin',v_form);
    IF v_origin IS NULL THEN
      RETURN public.complete_client_mutation_outcome_v1(p_command_id,'rejected',400,
        jsonb_build_object('code',400,'errorCode','CHECKOUT_CONTEXT_EXPIRED'));
    END IF;
  END IF;
  SELECT COALESCE(array_agg(ou."user"),'{}'::uuid[]) INTO v_before_users
    FROM public.occasion_users ou WHERE ou.occasion=v_occasion;
  v_result:=public.create_ticket_order_internal_v1((public.strip_payment_sources_internal(p_order)-ARRAY['checkoutOrigin','discount_command_id','metaPurchaseConsent','newsletterConsent'])||CASE WHEN p_order ? 'discount' THEN jsonb_build_object('discount_command_id',p_command_id) ELSE '{}'::jsonb END);
  IF COALESCE((v_result->>'code')::integer,500)<>200 THEN
    RETURN public.complete_client_mutation_outcome_v1(p_command_id,'rejected',
      CASE WHEN COALESCE((v_result->>'code')::integer,500) BETWEEN 100 AND 599
        THEN (v_result->>'code')::integer ELSE 400 END,v_result); END IF;
  IF p_context IS NULL AND p_order ? 'metaPurchaseConsent' THEN
    PERFORM public.capture_meta_purchase_consent_internal((v_result#>>'{order,id}')::bigint,p_order->'metaPurchaseConsent');
  END IF;
  IF p_context IS NULL AND p_order ? 'newsletterConsent' THEN
    PERFORM public.capture_form_newsletter_consent_internal((v_result#>>'{order,id}')::bigint,
      p_order->'newsletterConsent');
  END IF;
  PERFORM public.attach_checkout_origin_internal((v_result#>>'{order,id}')::bigint,v_origin);
  PERFORM public.attach_provider_order_source_internal((v_result#>>'{order,id}')::bigint,p_command_id,p_order);
  PERFORM public.enqueue_ticket_order_confirmation_v1(
    p_command_id,v_occasion,v_result,p_order->>'lang');
  IF p_context IS NOT NULL THEN v_result:=v_result||jsonb_build_object('adminQuote',p_context->'quote','paymentPreparationPolicy','leased_keep_pending'); END IF;
  v_result:=public.complete_profile_inventory_membership_mutation_v1(
    p_command_id,v_occasion,'inventory.order.create',jsonb_build_array(jsonb_build_object(
      'entityType','order','entityId',v_result#>>'{order,id}','operation','insert',
      'safeLabel','Ticket order','changedFields',jsonb_build_array(
        'tickets','products','allocations','membership'))),v_before_users,v_result,
    v_actor_kind);
  -- The receipt remains frozen; first response and authorized replay project the
  -- same immutable facts, filtered through current stored form policy.
  IF p_context IS NULL AND public.form_measurement_visitor_role_internal(
      (SELECT form FROM eshop.orders WHERE id=(v_result#>>'{data,order,id}')::bigint)) IN ('visitor','anonymous') THEN
    PERFORM public.publish_form_measurement_event_internal('checkout_finalized',(v_result#>>'{data,order,id}')::bigint);
  END IF;
  IF p_context IS NULL AND public.form_measurement_visitor_role_internal(
      (SELECT form FROM eshop.orders WHERE id=(v_result#>>'{data,order,id}')::bigint)) IN ('visitor','anonymous') THEN
    v_result:=jsonb_set(v_result,'{data,analytics}',coalesce(public.form_purchase_datalayer_internal((v_result#>>'{data,order,id}')::bigint),
      public.form_conversion_datalayer_internal((v_result#>>'{data,order,id}')::bigint,'free_registration'),'null'::jsonb));
  END IF;
  RETURN v_result;
END; $$;
REVOKE ALL ON FUNCTION public.create_ticket_order_command_internal(jsonb,uuid,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
