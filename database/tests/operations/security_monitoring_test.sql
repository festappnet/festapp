DO $$
DECLARE
 v_org bigint; v_other bigint; v_unit bigint; v_occasion bigint; v_other_unit bigint; v_other_occasion bigint;
 v_actor uuid; v_subject uuid; v_outsider uuid; v_cmd uuid:=gen_random_uuid(); test_role text;
 v_data jsonb; page jsonb; result jsonb; response jsonb; baseline bigint;
BEGIN
 INSERT INTO organizations(title,data) VALUES('Monitoring fixture','{"DEFAULT_URL":"https://example.invalid","APP_NAME":"Festapp"}')
 RETURNING id INTO v_org;
 INSERT INTO organizations(title,data) VALUES('Other fixture','{"DEFAULT_URL":"https://example.invalid","APP_NAME":"Other"}')
 RETURNING id INTO v_other;
 INSERT INTO units(title,organization) VALUES('Monitoring unit',v_org) RETURNING id INTO v_unit;
 INSERT INTO units(title,organization) VALUES('Other unit',v_other) RETURNING id INTO v_other_unit;
 INSERT INTO occasions(title,link,unit,organization,start_time,end_time)
 VALUES('Monitoring occasion',gen_random_uuid()::text,v_unit,v_org,now(),now()+interval '1 day') RETURNING id INTO v_occasion;
 INSERT INTO occasions(title,link,unit,organization,start_time,end_time)
 VALUES('Other occasion',gen_random_uuid()::text,v_other_unit,v_other,now(),now()+interval '1 day') RETURNING id INTO v_other_occasion;
 v_actor:=create_user_in_organization_with_data_pure(v_org,'manager@example.invalid','synthetic-test1','{}');
 v_subject:=create_user_in_organization_with_data_pure(v_org,'member@example.invalid','synthetic-test2','{}');
 v_outsider:=create_user_in_organization_with_data_pure(v_other,'manager@example.invalid','synthetic-test3','{}');
 INSERT INTO occasion_users(occasion,"user",is_manager) VALUES
  (v_occasion,v_actor,true),(v_occasion,v_subject,false),(v_other_occasion,v_outsider,true);
 INSERT INTO unit_users(unit,"user",is_manager) VALUES(v_unit,v_actor,true),(v_unit,v_subject,false);

 FOREACH test_role IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
  PERFORM assert_true(NOT has_schema_privilege(test_role,'security_monitoring','USAGE'),test_role||' schema ACL');
  PERFORM assert_true(NOT has_table_privilege(test_role,'security_monitoring.outbox','SELECT,INSERT,UPDATE,DELETE'),test_role||' outbox ACL');
  PERFORM assert_true(NOT has_function_privilege(test_role,'public.security_monitoring_claim(integer)','EXECUTE'),test_role||' claim ACL');
  PERFORM assert_true(NOT has_function_privilege(test_role,'public.security_monitoring_auth_claim()','EXECUTE'),test_role||' auth claim ACL');
  PERFORM assert_true(NOT has_function_privilege(test_role,'public.security_monitoring_roles_internal(jsonb)','EXECUTE'),test_role||' helper ACL');
 END LOOP;
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 PERFORM set_config('request.jwt.claim.sub',v_actor::text,true);
 page:=get_authoring_export_page(v_occasion,v_org,v_unit,'people','["userId"]',NULL,1);
 PERFORM assert_true(NOT EXISTS(SELECT FROM security_monitoring.outbox WHERE organization=v_org),'disabled by default');
 INSERT INTO security_monitoring.source_scope(organization,permissions,exports) VALUES(v_org,true,true);
 -- The existing Auth hook observes attributable password attempts only when
 -- the opted-in organization has a persisted elevated membership.
 UPDATE security_monitoring.source_scope SET auth_hooks=true WHERE organization=v_org;
 PERFORM assert_true(public.password_verification_attempt_v1(jsonb_build_object('user_id',v_actor,'valid',false))->>'decision'
   ='continue','native Auth retains decision ownership');
 PERFORM assert_true(public.password_verification_attempt_v1(jsonb_build_object('user_id',v_actor,'valid',true))->>'decision'
   ='continue','correct verification remains usable');
 PERFORM public.password_verification_attempt_v1(jsonb_build_object('user_id',v_outsider,'valid',false));
 PERFORM public.password_verification_attempt_v1(jsonb_build_object('user_id',v_subject,'valid',true));
 PERFORM assert_true((SELECT count(*)=2 AND count(DISTINCT context->>'action')=2 FROM security_monitoring.outbox
   WHERE organization=v_org AND kind='auth' AND actor=v_actor AND service='gotrue'
    AND context->'privilege'='true'::jsonb AND context->'contextChanged'='null'::jsonb),
   'only the privileged scope is observed with its point-in-time proof');
 PERFORM assert_true(NOT EXISTS(SELECT FROM security_monitoring.outbox WHERE kind='auth' AND
   (organization=v_other OR actor=v_subject OR actor=v_outsider)), 'no other cohort observed');
 UPDATE security_monitoring.source_scope SET auth_hooks=false WHERE organization=v_org;
 PERFORM public.password_verification_attempt_v1(jsonb_build_object('user_id',v_actor,'valid',false));
 PERFORM assert_true((SELECT count(*)=2 FROM security_monitoring.outbox WHERE organization=v_org AND kind='auth'),
   'switch stops fresh native observations');

 v_data:=jsonb_build_object('occasion',v_occasion,'user',v_subject,'is_manager',true,'data','{}'::jsonb);
 BEGIN
  response:=save_profile_client_sync_v1(v_occasion,v_subject,v_cmd,0,v_data);
  PERFORM assert_true(response->>'status'='applied','canonical grant applied: '||response::text);
  PERFORM assert_true(EXISTS(SELECT FROM security_monitoring.outbox WHERE organization=v_org
    AND actor=v_actor AND subject=v_subject AND context@>'{"after":["is_manager"],"before":[],"path":"occasion_edit"}'),
    'grant observed inside the mutating transaction');
  RAISE SQLSTATE 'P0710';
 EXCEPTION WHEN SQLSTATE 'P0710' THEN NULL;
 END;
 PERFORM assert_true(NOT EXISTS(SELECT FROM security_monitoring.outbox WHERE organization=v_org AND kind='permission_changed'),'audit rolled back');
 PERFORM assert_true(NOT (SELECT is_manager FROM occasion_users WHERE occasion=v_occasion AND "user"=v_subject),'role rolled back');
 response:=save_profile_client_sync_v1(v_occasion,v_subject,v_cmd,0,v_data);
 PERFORM assert_true(response->>'status'='applied','reapplied after rollback');
 response:=save_profile_client_sync_v1(v_occasion,v_subject,v_cmd,0,v_data);
 PERFORM assert_true((SELECT count(*)=1 FROM security_monitoring.outbox WHERE organization=v_org AND kind='permission_changed'),'command replay deduplicated');
 result:=save_occasion_user_for_edit(v_data);
 PERFORM assert_true(result->>'code'='200','legacy facade works');
 PERFORM assert_true((SELECT count(*)=1 FROM security_monitoring.outbox WHERE organization=v_org AND kind='permission_changed'),'unchanged roles excluded');

 result:=update_unit_user(jsonb_build_object('unit',v_unit,'user',v_subject,'is_manager',true,'is_editor',false,'is_editor_view',false));
 PERFORM assert_true(result->>'code'='200','unit grant applied');
 PERFORM assert_true(EXISTS(SELECT FROM security_monitoring.outbox WHERE organization=v_org AND occasion_id IS NULL AND unit_id=v_unit
   AND context->>'path'='unit_edit'),'unit grant observed');
 PERFORM delete_unit_user(v_subject,v_unit);
 PERFORM assert_true(EXISTS(SELECT FROM security_monitoring.outbox WHERE organization=v_org AND context->>'path'='unit_remove'),'unit removal observed');
 PERFORM assert_true(authorize_authoring_export(v_occasion,v_org,v_unit,'people','["userId"]'),'export authorized');
 page:=get_authoring_export_page(v_occasion,v_org,v_unit,'people','["userId"]',NULL,1);
 IF page->>'nextCursor' IS NULL THEN RAISE EXCEPTION 'expected next cursor'; END IF;
 page:=get_authoring_export_page(v_occasion,v_org,v_unit,'people','["userId"]',page->>'nextCursor',1);
 PERFORM assert_true((SELECT sum((context->>'rows')::int)=2 FROM security_monitoring.outbox
   WHERE organization=v_org AND kind='export_page'),'two pages record two actually returned rows');
 PERFORM assert_true(NOT EXISTS(SELECT FROM security_monitoring.outbox WHERE organization=v_org
   AND (context::text LIKE '%@example.invalid%' OR context::text LIKE '%userId%')),'audit contains no returned columns or content');
 PERFORM set_config('request.jwt.claim.sub',v_outsider::text,true);
 BEGIN
  PERFORM get_authoring_export_page(v_occasion,v_org,v_unit,'people','["email"]',NULL,1);
  RAISE EXCEPTION 'foreign scope allowed';
 EXCEPTION WHEN insufficient_privilege THEN NULL;
 END;
 PERFORM get_authoring_export_page(v_other_occasion,v_other,v_other_unit,'people','["userId"]',NULL,1);
 PERFORM assert_true(NOT EXISTS(SELECT FROM security_monitoring.outbox WHERE organization=v_other OR actor=v_outsider),
   'foreign and inactive organizations have no success observations');

 PERFORM set_config('request.jwt.claim.sub',v_actor::text,true);
 UPDATE security_monitoring.capacity SET pending=1000 WHERE organization=v_org AND priority;
 result:=save_occasion_user_for_edit(v_data);
 PERFORM assert_true(result->>'code'='500','grant is blocked when reserved queue full');
 PERFORM assert_true(NOT (SELECT is_manager FROM occasion_users WHERE occasion=v_occasion AND "user"=v_subject),
   'failed audit prevents grant');
 UPDATE occasion_users SET is_manager=true WHERE occasion=v_occasion AND "user"=v_subject;
 result:=save_occasion_user_for_edit(v_data||'{"is_manager":false}'::jsonb);
 PERFORM assert_true(result->>'code'='200','revocation remains available when reserved queue full');
 PERFORM assert_true((SELECT lost=1 FROM security_monitoring.capacity WHERE organization=v_org AND priority),
   'lost audit visible to independent health');
 UPDATE security_monitoring.capacity SET pending=5000 WHERE organization=v_org AND NOT priority;
 page:=get_authoring_export_page(v_occasion,v_org,v_unit,'people','["userId"]',NULL,1);
 PERFORM assert_true(jsonb_array_length(page->'rows')=1,'capacity preserves existing export contract');
 PERFORM assert_true((SELECT lost=1 FROM security_monitoring.capacity WHERE organization=v_org AND NOT priority),
   'loss of export telemetry visible');

 SELECT count(*) INTO baseline FROM security_monitoring.outbox WHERE organization=v_org;
 UPDATE security_monitoring.outbox SET confirmed_at=now()-interval '8 days' WHERE id=(
  SELECT id FROM security_monitoring.outbox WHERE organization=v_org LIMIT 1);
 PERFORM assert_true(security_monitoring_expire_confirmed()=1,'confirmed expiry bounded');
 PERFORM assert_true((SELECT count(*)=baseline-1 FROM security_monitoring.outbox WHERE organization=v_org),'pending rows retained');
END $$;
