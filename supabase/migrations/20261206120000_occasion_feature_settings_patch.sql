-- Persist only edited occasion feature settings from Flutter.
SET LOCAL ROLE postgres;

-- SOURCE: others/configuration_settings_contract.sql
-- Generated from packages/festapp_contracts/configuration-settings.json.
CREATE OR REPLACE FUNCTION public.configuration_settings_contract_internal_v1() RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $contract$
 SELECT $json${"occasion":{"place_name":{"type":"string","nullable":true,"maxLength":8192},"reply_to":{"type":"email","nullable":true},"timezone":{"type":"timezone","nullable":true},"image":{"type":"string","nullable":true,"maxLength":8192}},"unit":{"reply_to":{"type":"email","nullable":true},"communication_tone":{"type":"string","enum":["formal","informal"],"nullable":true},"timezone":{"type":"timezone","nullable":true},"measurement_enabled":{"type":"boolean"},"measurement_consent_layout":{"type":"string","enum":["bar","modal"],"nullable":true},"measurement_consent_title":{"type":"string","nullable":true,"maxLength":80},"measurement_consent_text":{"type":"string","nullable":true,"maxLength":500},"measurement_gtm_container":{"type":"string","nullable":true,"maxLength":36,"pattern":"^GTM-[A-Z0-9]{4,32}$"},"measurement_scripts":{"type":"string","nullable":true,"maxLength":5000},"measurement_privacy_url":{"type":"string","nullable":true,"maxLength":2048,"pattern":"^(https://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:([0-9]{1,4}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?([/?#][^\\s\\\\]*)?)?$"},"measurement_consent_version":{"type":"integer","minimum":1,"maximum":2147483647},"measurement_consent_bridge":{"type":"boolean"},"measurement_websites":{"type":"array","maxItems":10,"items":{"type":"string","maxLength":2048,"pattern":"^https://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:([0-9]{1,4}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?$","allOf":[{"type":"string","pattern":"^https://(?:(?!(?:[a-z0-9-]+\\.)*(?:[0-9]+|0x[0-9a-f]+)(?::[0-9]+)?$)[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*|(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])(?:\\.(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])){3})(?::(?!443$)(?:0|[1-9][0-9]{0,3}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?$"}]}}},"features":{"ticket":{"is_enabled":{"type":"boolean"},"can_scan_manually":{"type":"boolean"},"show_hidden_note":{"type":"boolean"}},"form":{"is_enabled":{"type":"boolean"},"external_form_link":{"type":"string","nullable":true,"maxLength":8192},"external_price":{"type":"string","nullable":true,"maxLength":8192},"reserve_button_title":{"type":"string","nullable":true,"maxLength":8192},"use_external_form":{"type":"boolean"},"reminder_is_enabled":{"type":"boolean","nullable":true},"reminder_interval_seconds":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000},"deadline_duration_seconds":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000}},"songbook":{"is_enabled":{"type":"boolean"}},"game":{"is_enabled":{"type":"boolean"}},"user_groups":{"is_enabled":{"type":"boolean"}},"my_schedule":{"is_enabled":{"type":"boolean"}},"services":{"is_enabled":{"type":"boolean"},"services_mode":{"type":"string","enum":["stay","capacity_groups"]},"allow_accommodation":{"type":"boolean"},"allow_food":{"type":"boolean"}},"entry_code":{"is_enabled":{"type":"boolean"}},"companions":{"is_enabled":{"type":"boolean"},"max_companions":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000},"allow_user_create":{"type":"boolean"},"allow_admin_assign":{"type":"boolean"}},"blueprint":{"is_enabled":{"type":"boolean"}},"timetable":{"is_enabled":{"type":"boolean"}},"map":{"is_enabled":{"type":"boolean"},"defaultMapZoom":{"type":"number","minimum":0,"maximum":24},"defaultMapLocation":{"type":"object","properties":{"lat":{"type":"number","minimum":-90,"maximum":90},"lng":{"type":"number","minimum":-180,"maximum":180}},"required":["lat","lng"]},"map_layer":{"type":"object","properties":{"logo":{"type":"string","nullable":true,"maxLength":8192},"text":{"type":"string","nullable":true,"maxLength":8192},"logo_link":{"type":"string","nullable":true,"maxLength":8192},"text_link":{"type":"string","nullable":true,"maxLength":8192},"layer_link":{"type":"string","nullable":true,"maxLength":8192},"offlineMapBundleManifestURL":{"type":"string","nullable":true,"maxLength":8192},"forceOfflineMap":{"type":"boolean"}}},"map_layer_offline":{"type":"object","properties":{"logo":{"type":"string","nullable":true,"maxLength":8192},"text":{"type":"string","nullable":true,"maxLength":8192},"logo_link":{"type":"string","nullable":true,"maxLength":8192},"text_link":{"type":"string","nullable":true,"maxLength":8192},"layer_link":{"type":"string","nullable":true,"maxLength":8192},"offlineMapBundleManifestURL":{"type":"string","nullable":true,"maxLength":8192},"forceOfflineMap":{"type":"boolean"}}}},"quotes":{"is_enabled":{"type":"boolean"}},"workshops":{"is_enabled":{"type":"boolean"},"start_time":{"type":"datetime","nullable":true},"registration_not_open_message":{"type":"string","nullable":true,"maxLength":8192}},"volunteers":{"is_enabled":{"type":"boolean"}},"schedule":{"is_enabled":{"type":"boolean"},"schedule_type":{"type":"string","nullable":true,"enum":["basic","advanced","light"]},"enable_children":{"type":"boolean"},"break_definition":{"type":"string","enum":["time","place"]},"afternoon_break_time":{"type":"string","pattern":"^([01][0-9]|2[0-3]):[0-5][0-9]$"},"evening_break_time":{"type":"string","pattern":"^([01][0-9]|2[0-3]):[0-5][0-9]$"},"event_types":{"type":"array","maxItems":100,"items":{"type":"object","properties":{"code":{"type":"string","maxLength":512},"title":{"type":"string","maxLength":512},"colorDefinition":{"type":"string","maxLength":512}},"required":["code","title","colorDefinition"]}}},"contract":{"is_enabled":{"type":"boolean"},"transport":{"type":"string","nullable":true,"maxLength":8192},"departure_point":{"type":"string","nullable":true,"maxLength":8192},"place_of_stay":{"type":"string","nullable":true,"maxLength":8192},"tour_name":{"type":"string","nullable":true,"maxLength":8192},"tour_date":{"type":"string","nullable":true,"maxLength":8192},"notes":{"type":"string","nullable":true,"maxLength":8192},"number_of_days":{"type":"string","nullable":true,"maxLength":8192},"payment_info":{"type":"string","nullable":true,"maxLength":8192}},"deposit":{"is_enabled":{"type":"boolean"},"deposit_mode":{"type":"string","enum":["real","virtual"]},"deposit_deadline":{"type":"string","nullable":true,"maxLength":8192},"deposit_deadline_days":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000},"meta_surcharge_description":{"type":"string","nullable":true,"maxLength":8192}},"import":{"is_enabled":{"type":"boolean"},"import_from_csv":{"type":"boolean"},"import_from_tickets":{"type":"boolean"},"auto_import":{"type":"boolean"}},"global_search":{"is_enabled":{"type":"boolean"}},"event_feedback":{"is_enabled":{"type":"boolean"}},"program_notifications":{"is_enabled":{"type":"boolean"}},"counseling":{"is_enabled":{"type":"boolean"},"counseling_event_type":{"type":"string","nullable":true,"maxLength":8192},"registration_start_time":{"type":"datetime","nullable":true},"max_active_bookings":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000}},"cleaning":{"is_enabled":{"type":"boolean"}},"reception":{"is_enabled":{"type":"boolean"}}},"nativeFeatures":{"services":{"room_rules_enabled":{"type":"boolean"}},"ticket":{"delivery_mode":{"type":"string","enum":["pdf_attachment","inline_qr","both"]},"wallet_enabled":{"type":"boolean"},"pregenerated_tickets":{"type":"boolean"},"wallet_appearance":{"type":"object","properties":{"background_color":{"type":"string","nullable":true},"logo":{"type":"string","nullable":true},"hero_image":{"type":"string","nullable":true}}}},"form":{"payment_deadline":{"type":"object","properties":{"mode":{"type":"string","enum":["custom","none"]}},"required":["mode"]}},"customer_self_service":{"is_enabled":{"type":"boolean"}},"discount_codes":{"is_enabled":{"type":"boolean"}}},"appOnly":["workshops","map","songbook","game","my_schedule","user_groups","entry_code","timetable","volunteers","companions","schedule","import","global_search","event_feedback","program_notifications","counseling","cleaning","reception"]}$json$::jsonb;
$contract$;
REVOKE ALL ON FUNCTION public.configuration_settings_contract_internal_v1() FROM PUBLIC,anon,authenticated,service_role;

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

-- SOURCE: others/configuration_authoring.sql
CREATE OR REPLACE FUNCTION public.save_configuration_settings(p_entity_type text,p_entity_id bigint,p_organization bigint,p_unit bigint,p_expected_version bigint,p_command_id uuid,p_settings jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE result jsonb; allowed text[]; key text; aggregate_key text; patch jsonb; feature_rules jsonb;
BEGIN
 PERFORM public.check_configuration_scope_internal_v1(p_entity_type,p_entity_id,p_organization,p_unit,true);
 allowed:=CASE WHEN p_entity_type='occasion' THEN ARRAY['title','description','start_time','end_time','is_open','is_hidden','is_promoted','settings','feature_changes'] ELSE ARRAY['title','settings'] END;
 IF jsonb_typeof(p_settings)<>'object' OR p_settings IS NULL OR EXISTS(SELECT FROM jsonb_object_keys(p_settings) k WHERE NOT k=ANY(allowed)) THEN
  RAISE invalid_parameter_value USING MESSAGE='unsupported configuration edit'; END IF;
 IF p_settings ? 'title' AND (jsonb_typeof(p_settings->'title')<>'string' OR nullif(btrim(p_settings->>'title'),'') IS NULL OR length(p_settings->>'title')>(CASE WHEN p_entity_type='unit' THEN 30 ELSE 512 END)) THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid title'; END IF;
 FOREACH key IN ARRAY ARRAY['is_open','is_hidden','is_promoted'] LOOP
  IF p_settings ? key AND jsonb_typeof(p_settings->key)<>'boolean' THEN RAISE invalid_parameter_value USING MESSAGE='invalid visibility flag'; END IF;
 END LOOP;
 FOREACH key IN ARRAY ARRAY['start_time','end_time'] LOOP
  IF p_settings ? key THEN PERFORM public.validate_configuration_value_internal_v1(p_settings->key,'{"type":"datetime"}'); END IF;
 END LOOP;
 IF p_settings ? 'description' THEN PERFORM public.validate_configuration_value_internal_v1(p_settings->'description','{"type":"string","maxLength":500000}'); END IF;
 -- Keep native fields and removal syntax out of the public authoring contract.
 IF p_settings ? 'feature_changes' THEN
  IF jsonb_typeof(p_settings->'feature_changes')<>'array' OR jsonb_array_length(p_settings->'feature_changes')>25 THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid feature settings intent'; END IF;
  FOR patch IN SELECT * FROM jsonb_array_elements(p_settings->'feature_changes') LOOP
   feature_rules:=public.configuration_settings_contract_internal_v1()#>ARRAY['features',patch->>'code'];
   IF feature_rules IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='unsupported feature'; END IF;
   PERFORM public.validate_configuration_value_internal_v1(patch-'code',jsonb_build_object('type','object','properties',feature_rules));
  END LOOP;
 END IF;
 IF p_entity_type='occasion' THEN
  result:=public.save_occasion_client_sync_v1(p_entity_id,p_command_id,p_expected_version,p_settings||jsonb_build_object('id',p_entity_id));
 ELSE result:=public.save_unit_client_sync_v1(p_entity_id,p_command_id,p_expected_version,p_settings||jsonb_build_object('id',p_entity_id)); END IF;
 PERFORM public.check_configuration_scope_internal_v1(p_entity_type,p_entity_id,p_organization,p_unit,true);
 aggregate_key:=p_entity_type;
 IF result#>ARRAY['data',aggregate_key] IS NOT NULL THEN
  result:=jsonb_set(result,'{data}',jsonb_build_object('configuration',public.project_configuration_settings_internal_v1(p_entity_type,result#>ARRAY['data',aggregate_key])));
 END IF;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.save_configuration_settings(text,bigint,bigint,bigint,bigint,uuid,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_configuration_settings(text,bigint,bigint,bigint,bigint,uuid,jsonb) TO authenticated;
