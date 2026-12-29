CREATE FUNCTION pg_temp.passkey_admin_session(p_actor uuid,p_age interval DEFAULT interval '1 second')
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE v_session uuid:=gen_random_uuid(); v_time timestamptz:=statement_timestamp()-p_age;
BEGIN
 INSERT INTO auth.sessions(id,user_id,created_at,updated_at,aal)
 VALUES(v_session,p_actor,v_time,v_time,'aal1');
 INSERT INTO auth.mfa_amr_claims(id,session_id,created_at,updated_at,authentication_method)
 VALUES(gen_random_uuid(),v_session,v_time,v_time,'password');
 PERFORM set_config('request.jwt.claims',jsonb_build_object(
   'role','authenticated','sub',p_actor,'session_id',v_session,'aal','aal1',
   'exp',floor(extract(epoch FROM statement_timestamp()+interval '1 hour')),
   'amr',jsonb_build_array(jsonb_build_object(
     'method','password','timestamp',floor(extract(epoch FROM v_time)))))::text,true);
END $$;

DO $$
DECLARE
 org bigint:=978921;
 other_org bigint:=978922;
 owner_id uuid;
 reviewer1 uuid;
 reviewer2 uuid;
 outsider uuid;
 member_id uuid;
 hidden_id uuid;
 admin_only uuid;
 manager_only uuid;
 owner_unit bigint;
 reviewer_unit bigint;
 request1 uuid:=gen_random_uuid();
 request2 uuid:=gen_random_uuid();
 self_request uuid:=gen_random_uuid();
 result jsonb;
 policy_preview jsonb;
 manager_since timestamptz;
 hidden_password_hash text;
BEGIN
 INSERT INTO public.organizations(id,title,data) VALUES
 (org,'Passkey workshop','{"IS_REGISTRATION_ENABLED":true,"ORGANIZATION_PASSKEYS_ENABLED":true,"DEFAULT_URL":"https://passkeys.example.invalid","DEFAULT_LANGUAGE":"en"}'),
 (other_org,'Another workshop','{"IS_REGISTRATION_ENABLED":true,"ORGANIZATION_PASSKEYS_ENABLED":true}');
 owner_id:=public.create_user_in_organization_with_data_pure(org,'owner@example.invalid','fixture-password','{}');
 reviewer1:=public.create_user_in_organization_with_data_pure(org,'reviewer1@example.invalid','fixture-password','{}');
 reviewer2:=public.create_user_in_organization_with_data_pure(org,'reviewer2@example.invalid','fixture-password','{}');
 member_id:=public.create_user_in_organization_with_data_pure(org,'member@example.invalid','fixture-password','{}');
 hidden_id:=public.create_user_in_organization_with_data_pure(org,'hidden@example.invalid','fixture-password','{}');
 admin_only:=public.create_user_in_organization_with_data_pure(org,'adminonly@example.invalid','fixture-password','{}');
 manager_only:=public.create_user_in_organization_with_data_pure(org,'manageronly@example.invalid','fixture-password','{}');
 outsider:=public.create_user_in_organization_with_data_pure(other_org,'outsider@example.invalid','fixture-password','{}');
 INSERT INTO public.organization_users(organization,"user",is_admin,is_hidden)
 VALUES(org,owner_id,true,false),(org,reviewer1,true,false),(org,reviewer2,true,false),
 (org,hidden_id,true,true),(org,admin_only,true,false),(other_org,outsider,true,false);
 INSERT INTO public.units(organization,title) VALUES(org,'Organizátor') RETURNING id INTO owner_unit;
 INSERT INTO public.units(organization,title) VALUES(org,'Druhý pořadatel') RETURNING id INTO reviewer_unit;
 INSERT INTO public.unit_users(unit,"user",is_manager) VALUES
   (owner_unit,owner_id,true),(owner_unit,manager_only,true),
   (reviewer_unit,reviewer1,true),(reviewer_unit,reviewer2,true);
 INSERT INTO public.external_login_clients(client_id,organization,platform,origin,redirect_uri,provisioned,enabled)
 VALUES('organization-passkey-fixture',org,'web','https://passkeys.example.invalid','https://passkeys.example.invalid/google-auth',true,true);
 INSERT INTO public.account_mfa_channel_methods(client_id,method,offer_enabled,registration_enabled,sign_in_enabled)
 VALUES('organization-passkey-fixture','passkey',true,true,true);

 PERFORM set_config('request.jwt.claims','{"role":"service_role"}',true);
 PERFORM assert_true(NOT has_function_privilege('anon','public.request_access_passkey_recovery_v1(bigint,text)','execute')
   AND NOT has_function_privilege('authenticated','public.request_access_passkey_recovery_v1(bigint,text)','execute'),
   'only trusted routing can learn whether the passkey path applies');
 UPDATE auth.users SET encrypted_password=NULL WHERE id=member_id;
 PERFORM assert_true(public.request_access_passkey_recovery_v1(org,'member@example.invalid') IS FALSE,
   'recovering a member with no key can proceed to password setup');
 PERFORM assert_eq(public.resolve_password_reset_account_v1(org,'member@example.invalid')->>'userId',
   member_id::text,'password setup resolves an existing member without a password');
 PERFORM assert_true(public.request_access_passkey_recovery_v1(other_org,'member@example.invalid') IS FALSE,
   'routing does not cross the organization boundary');

 PERFORM pg_temp.passkey_admin_session(owner_id);
 PERFORM assert_eq(public.get_organization_passkeys_v1(org)->'accounts','[]'::jsonb,
   'initial view is limited to accounts with active organization settings');
 result:=public.get_organization_passkeys_v1(org,'example.invalid');
 PERFORM assert_eq(jsonb_array_length(result->'accounts'),6,'same-tenant visible accounts including accounts without unit membership');
 PERFORM assert_eq(public.get_unit_passkeys_v1(owner_unit)->>'enabled','true',
   'organization administrator sees passkeys in their managed unit');
 PERFORM assert_eq(public.get_unit_passkeys_v1(reviewer_unit)->>'enabled','false',
   'organization administrator does not see passkeys in another unit');
 PERFORM assert_eq(public.manage_unit_passkey_assignment_v1(owner_unit,manager_only,true,'fixture',true)->>'outcome',
   'preview','organization administrator can preview a passkey assignment in their managed unit');
 PERFORM assert_true(NOT EXISTS(SELECT FROM public.unit_passkey_recoveries_v1(owner_unit)),
   'organization activation leaves unit recovery grants disabled');

 PERFORM assert_true(NOT has_function_privilege('anon','public.manage_manager_passkey_policy_v1(bigint,bigint,boolean,boolean)','execute')
   AND NOT has_function_privilege('service_role','public.manage_manager_passkey_policy_v1(bigint,bigint,boolean,boolean)','execute'),
   'only authenticated organization administrators can call policy management');
 BEGIN
   PERFORM public.manage_manager_passkey_policy_v1(org,reviewer_unit,true,true);
   RAISE EXCEPTION 'Unexpected access to another unit';
 EXCEPTION WHEN insufficient_privilege THEN NULL;
 END;
 BEGIN
   PERFORM public.manage_manager_passkey_policy_v1(other_org,owner_unit,true,true);
   RAISE EXCEPTION 'Unit was accepted under a foreign organization';
 EXCEPTION WHEN insufficient_privilege THEN NULL;
 END;
 PERFORM pg_temp.passkey_admin_session(manager_only);
 BEGIN
   PERFORM public.manage_manager_passkey_policy_v1(org,owner_unit,true,false);
   RAISE EXCEPTION 'Unexpected access for a unit-only manager';
 EXCEPTION WHEN insufficient_privilege THEN NULL;
 END;
 PERFORM pg_temp.passkey_admin_session(owner_id,interval '1 hour');
 PERFORM assert_eq(public.manage_manager_passkey_policy_v1(org,owner_unit,true,true)->>'outcome',
   'proof_required','changing an administrator policy requires fresh account proof');
 PERFORM pg_temp.passkey_admin_session(owner_id);
 UPDATE public.account_mfa_channel_methods SET registration_pilot_user=owner_id
   WHERE client_id='organization-passkey-fixture' AND method='passkey';
 PERFORM assert_eq(public.manage_manager_passkey_policy_v1(org,owner_unit,true,true)->>'outcome',
   'passkey_enrollment_channel_unavailable','a pilot cannot enroll future managers automatically');
 UPDATE public.account_mfa_channel_methods SET registration_pilot_user=NULL
   WHERE client_id='organization-passkey-fixture' AND method='passkey';
 policy_preview:=public.manage_manager_passkey_policy_v1(org,owner_unit,true,true);
 PERFORM assert_true(policy_preview @> '{"outcome":"preview","affectedCount":2}'
   AND NOT EXISTS(SELECT FROM public.manager_passkey_policies WHERE organization=org),
   'preview shows all current managers without creating a policy');
 PERFORM assert_eq(public.manage_manager_passkey_policy_v1(org,owner_unit,true,false)->>'outcome',
   'saved','administrator can enable the policy on their unit');
 PERFORM assert_eq(public.get_unit_passkeys_v1(owner_unit)->>'managerPolicy','true','unit projection reflects the policy');
 PERFORM assert_true(EXISTS(SELECT FROM public.effective_passkey_assignments WHERE user_id=manager_only AND organization=org)
   AND NOT EXISTS(SELECT FROM public.effective_passkey_assignments WHERE user_id IN (reviewer1,admin_only,outsider)),
   'only managers of the selected unit gain an effective organization requirement');
 PERFORM assert_eq(public.get_account_assurance_v1(org),'allowed','sessions started before activation keep their current assurance');
 INSERT INTO public.unit_users(unit,"user") VALUES(reviewer_unit,manager_only);
 PERFORM pg_temp.passkey_admin_session(reviewer1);
 PERFORM assert_true(public.get_unit_passkeys_v1(reviewer_unit)->'members'->manager_only::text
   @> '{"required":false,"requiredElsewhere":true}', 'manager policy appears in the other unit');
 DELETE FROM public.unit_users WHERE unit=reviewer_unit AND "user"=manager_only;
 PERFORM pg_temp.passkey_admin_session(manager_only);
 UPDATE auth.sessions SET created_at=clock_timestamp() WHERE id=(auth.jwt()->>'session_id')::uuid;
 PERFORM assert_eq(public.get_account_assurance_v1(org),'passkey_enrollment_required',
   'new manager session has the same requirement across the organization');

 PERFORM pg_temp.passkey_admin_session(owner_id);
 INSERT INTO public.unit_users(unit,"user",is_manager) VALUES(owner_unit,member_id,true);
 PERFORM assert_true(EXISTS(SELECT FROM public.effective_passkey_assignments WHERE user_id=member_id AND organization=org),
   'appointing a new manager applies the unit policy immediately');
 UPDATE public.unit_users SET is_manager=false WHERE unit=owner_unit AND "user"=member_id;
 PERFORM assert_true(NOT EXISTS(SELECT FROM public.effective_passkey_assignments WHERE user_id=member_id AND organization=org),
   'demotion removes the inherited requirement');
 DELETE FROM public.unit_users WHERE unit=owner_unit AND "user"=member_id;

 PERFORM assert_eq(public.manage_manager_passkey_policy_v1(org,NULL,true,false)->>'outcome',
   'saved','organization policy covers administrators and managers in all units');
 PERFORM assert_eq(public.get_organization_passkeys_v1(org)->>'managerPolicy','true','organization projection reflects the policy');
 PERFORM assert_true(EXISTS(SELECT FROM public.effective_passkey_assignments WHERE user_id=admin_only AND organization=org)
   AND EXISTS(SELECT FROM public.effective_passkey_assignments WHERE user_id=reviewer1 AND organization=org)
   AND NOT EXISTS(SELECT FROM public.effective_passkey_assignments WHERE user_id=outsider),
   'organization scope includes application administrators and managers without crossing tenants');
 PERFORM assert_eq(public.manage_manager_passkey_policy_v1(org,NULL,false,false)->>'outcome',
   'saved','organization policy can be removed independently');
 PERFORM assert_true(EXISTS(SELECT FROM public.effective_passkey_assignments WHERE user_id=manager_only AND organization=org),
   'the unit policy survives removal of the organization policy');
 PERFORM assert_eq(public.manage_manager_passkey_policy_v1(org,owner_unit,false,false)->>'outcome',
   'saved','unit policy can be disabled again');
 PERFORM assert_eq((SELECT count(*) FROM public.manager_passkey_policy_audit WHERE organization=org),4::bigint,
   'only successful policy changes are logged');

 INSERT INTO public.unit_users(unit,"user",is_editor,is_editor_view) VALUES
   (owner_unit,reviewer1,true,false),(owner_unit,reviewer2,false,true);
 PERFORM assert_eq(public.manage_passkey_role_policy_v2(org,owner_unit,'manager',false)->>'outcome',
   'saved','manager-only configuration is available through the role editor');
 SELECT assigned_at INTO manager_since FROM public.manager_passkey_policies WHERE organization=org AND unit=owner_unit;
 PERFORM assert_eq(public.manage_passkey_role_policy_v2(org,owner_unit,'editor',false)->>'outcome',
   'saved','editors are added to the existing manager policy');
 PERFORM assert_true(EXISTS(SELECT FROM public.manager_passkey_assignments WHERE unit=owner_unit AND user_id=reviewer1)
   AND NOT EXISTS(SELECT FROM public.manager_passkey_assignments WHERE unit=owner_unit AND user_id=reviewer2)
   AND EXISTS(SELECT FROM public.manager_passkey_assignments WHERE unit=owner_unit AND user_id=owner_id AND assigned_at=manager_since),
   'editor scope includes managers without resetting their requirement');
 PERFORM assert_eq(public.manage_passkey_role_policy_v2(org,owner_unit,'reader',false)->>'outcome',
   'saved','reading scope includes editors and managers');
 PERFORM assert_eq(public.manage_manager_passkey_policy_v1(org,owner_unit,true,false)->>'outcome',
   'unchanged','legacy on saves preserve the wider policy');
 PERFORM assert_true(public.get_unit_passkeys_v1(owner_unit)->'members'->reviewer2::text
   @> '{"required":false,"requiredElsewhere":true,"requiredByUnitPolicy":true,"requiredByOrganization":false}',
   'unit grid identifies the reader requirement as inherited from the current unit policy');
 PERFORM assert_eq(public.manage_passkey_role_policy_v2(org,NULL,'reader',false)->>'outcome',
   'saved','application-wide policy can cover all unit roles');
 PERFORM assert_true(public.get_unit_passkeys_v1(owner_unit)->'members'->reviewer2::text
   @> '{"requiredByOrganization":true,"requiredByUnitPolicy":true}',
   'the unit grid reports organization-wide inheritance even with an active unit policy');
 PERFORM assert_eq(public.manage_passkey_role_policy_v2(org,owner_unit,'editor',false)->>'outcome',
   'saved','removing readers narrows only the selected scope');
 PERFORM assert_true(EXISTS(SELECT FROM public.effective_passkey_assignments WHERE organization=org AND user_id=reviewer2)
   AND NOT EXISTS(SELECT FROM public.manager_passkey_assignments WHERE unit=owner_unit AND user_id=reviewer2),
   'the organization-wide requirement still applies when the local checkbox is cleared');
 PERFORM public.manage_passkey_role_policy_v2(org,NULL,NULL,false);
 PERFORM public.manage_passkey_role_policy_v2(org,owner_unit,NULL,false);
 DELETE FROM public.unit_users WHERE unit=owner_unit AND "user" IN (reviewer1,reviewer2);

 PERFORM assert_true(public.get_unit_passkeys_v1(owner_unit)->'members'->manager_only::text
   @> '{"required":false,"requiredElsewhere":false}', 'account without a requirement is optional');

 INSERT INTO public.account_passkey_requirements(user_id) VALUES(manager_only);
 PERFORM assert_true(public.get_unit_passkeys_v1(owner_unit)->'members'->manager_only::text
   @> '{"required":false,"requiredElsewhere":true}', 'personal requirement applies without a unit setting');
 DELETE FROM public.account_passkey_requirements WHERE user_id=manager_only;

 INSERT INTO public.account_passkey_assignments(organization,user_id,assigned_at)
   VALUES(org,manager_only,statement_timestamp());
 PERFORM assert_true(public.get_unit_passkeys_v1(owner_unit)->'members'->manager_only::text
   @> '{"required":false,"requiredElsewhere":true}', 'organization requirement applies without a unit setting');
 INSERT INTO public.unit_passkey_assignments(unit,user_id,assigned_at)
   VALUES(owner_unit,manager_only,statement_timestamp());
 PERFORM assert_true(public.get_unit_passkeys_v1(owner_unit)->'members'->manager_only::text
   @> '{"required":true,"requiredElsewhere":true}', 'unit and organization requirements can coexist');
 PERFORM assert_eq(public.manage_unit_passkey_assignment_v1(owner_unit,manager_only,false,'',false)->>'outcome',
   'saved','administrator can remove the local requirement');
 PERFORM assert_true(public.get_unit_passkeys_v1(owner_unit)->'members'->manager_only::text
   @> '{"required":false,"requiredElsewhere":true}', 'removing the local requirement keeps the organization requirement visible');
 DELETE FROM public.account_passkey_assignments WHERE organization=org AND user_id=manager_only;

 INSERT INTO public.unit_users(unit,"user") VALUES(reviewer_unit,manager_only);
 INSERT INTO public.unit_passkey_assignments(unit,user_id,assigned_at)
   VALUES(reviewer_unit,manager_only,statement_timestamp());
 PERFORM assert_true(public.get_unit_passkeys_v1(owner_unit)->'members'->manager_only::text
   @> '{"required":false,"requiredElsewhere":true}', 'another unit requirement applies to sign-in for this unit');
 DELETE FROM public.unit_users WHERE unit=reviewer_unit AND "user"=manager_only;

 INSERT INTO public.unit_passkey_assignments(unit,user_id,assigned_at)
   VALUES(owner_unit,manager_only,statement_timestamp());
 PERFORM assert_true(public.get_unit_passkeys_v1(owner_unit)->'members'->manager_only::text
   @> '{"required":true,"requiredElsewhere":false}', 'local-only requirement is not also counted as external');
 DELETE FROM public.unit_passkey_assignments WHERE unit=owner_unit AND user_id=manager_only;
 PERFORM assert_true(NOT (result->'accounts' @> jsonb_build_array(jsonb_build_object('id',outsider)))
   AND NOT (result->'accounts' @> jsonb_build_array(jsonb_build_object('id',hidden_id))),'foreign and hidden accounts are absent');
 INSERT INTO public.unit_users(unit,"user",is_manager) VALUES(owner_unit,hidden_id,true);
 PERFORM pg_temp.passkey_admin_session(hidden_id);
 PERFORM assert_true(public.get_organization_passkeys_v1(org,'example.invalid')->>'enabled'='true'
   AND public.get_unit_passkeys_v1(owner_unit)->>'managerPolicy'='false',
   'a hidden administrator can manage passkeys with the same scoped role');
 PERFORM assert_true(public.get_unit_passkeys_v1(owner_unit)->'members'->hidden_id::text IS NULL
   AND public.get_unit_passkeys_v1(reviewer_unit)->>'enabled'='false',
   'a hidden administrator stays absent from the grid and cannot access an unmanaged unit');
 PERFORM assert_true(public.manage_manager_passkey_policy_v1(org,owner_unit,true,true)
   @> '{"outcome":"preview","affectedCount":2}',
   'a hidden administrator can preview the unit policy and is excluded from its visible count');
 PERFORM assert_true(public.manage_passkey_role_policy_v2(org,NULL,'manager',true)
   @> '{"outcome":"preview","affectedCount":5}',
   'the application preview excludes hidden administrators and counts each visible account once');
 SELECT encrypted_password INTO hidden_password_hash FROM auth.users WHERE id=hidden_id;
 UPDATE auth.users SET encrypted_password='' WHERE id=hidden_id;
 PERFORM assert_true(public.manage_passkey_role_policy_v2(org,owner_unit,'manager',true)
   @> '{"outcome":"passkey_initial_proof_unavailable","blockedCount":0}',
   'a hidden administrator still blocks activation when unable to enroll without appearing in the blocked count');
 UPDATE auth.users SET encrypted_password=hidden_password_hash WHERE id=hidden_id;
 PERFORM assert_true(public.manage_passkey_role_policy_v2(org,owner_unit,'manager',false)
   @> '{"outcome":"saved","affectedCount":2}', 'saving returns the visible count');
 PERFORM assert_true(EXISTS (
     SELECT FROM public.manager_passkey_assignments WHERE unit=owner_unit AND user_id=hidden_id
   ), 'the rule still applies to the hidden administrator');
 PERFORM assert_eq(public.manage_passkey_role_policy_v2(org,owner_unit,NULL,false)->>'outcome',
   'saved','the same administrator can remove the scoped policy');
 PERFORM assert_eq((SELECT outcome FROM public.manage_account_passkey_assignment_v1(org,ARRAY[member_id],true,NULL,true)),
   'would_assign','a hidden administrator can preview the individual requirement');
 PERFORM assert_true(public.organization_passkey_reviewer_eligible_internal(org,hidden_id) IS FALSE,
   'assignment controls do not independently confer recovery reviewer eligibility');
 DELETE FROM public.unit_users WHERE unit=owner_unit AND "user"=hidden_id;
 PERFORM pg_temp.passkey_admin_session(owner_id);
 PERFORM assert_eq((SELECT outcome FROM public.manage_account_passkey_assignment_v1(org,ARRAY[member_id],true,'fixture',true)),
 'would_assign','administrator previews an organization requirement');
 PERFORM assert_eq((SELECT outcome FROM public.manage_account_passkey_assignment_v1(org,ARRAY[member_id],true,NULL,false)),
 'assigned','administrator assigns member without a unit');
 PERFORM assert_true(public.get_organization_passkeys_v1(org)->'accounts' @>
   jsonb_build_array(jsonb_build_object('id',member_id,'required',true)),'assignment is displayed from the server');
 PERFORM assert_eq((SELECT outcome FROM public.manage_account_passkey_assignment_v1(org,ARRAY[member_id],false,'fixture',false)),
 'removed','administrator may remove the assignment');
 PERFORM assert_eq((SELECT outcome FROM public.manage_account_passkey_assignment_v1(org,ARRAY[outsider],true,'fixture',false)),
 'account_not_in_organization','assignment denies a foreign target');

 PERFORM pg_temp.passkey_admin_session(admin_only);
 PERFORM assert_eq(public.get_organization_passkeys_v1(org,'example.invalid')->>'visible','false',
   'an organization administrator without a manager role cannot open account management');
 BEGIN
   PERFORM public.manage_account_passkey_assignment_v1(org,ARRAY[member_id],true,'fixture',false);
   RAISE EXCEPTION 'organization administrator without a manager role changed an assignment';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;

 PERFORM pg_temp.passkey_admin_session(manager_only);
 PERFORM assert_eq(public.get_unit_passkeys_v1(owner_unit)->>'enabled','false',
   'a unit manager without organization administration does not see the column');
 BEGIN
   PERFORM public.manage_unit_passkey_assignment_v1(owner_unit,owner_id,true,'fixture',false);
   RAISE EXCEPTION 'a unit manager without organization administration changed an assignment';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
   PERFORM public.get_organization_passkeys_v1(org,'example.invalid');
   RAISE EXCEPTION 'unit manager without organization administration accessed directory';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;

 PERFORM pg_temp.passkey_admin_session(member_id);
 BEGIN
   PERFORM public.get_organization_passkeys_v1(org,'example.invalid');
   RAISE EXCEPTION 'member accessed organization directory';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
   PERFORM public.manage_account_passkey_assignment_v1(org,ARRAY[reviewer1],true,'fixture',false);
   RAISE EXCEPTION 'member changed an organization assignment';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;

 PERFORM pg_temp.passkey_admin_session(outsider);
 BEGIN
   PERFORM public.get_organization_passkeys_v1(org,'example.invalid');
   RAISE EXCEPTION 'foreign administrator accessed organization directory';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;

 PERFORM pg_temp.passkey_admin_session(owner_id,interval '10 minutes');
 BEGIN
   PERFORM public.set_organization_passkey_reviewer_v1(org,reviewer1,true);
   RAISE EXCEPTION 'stale proof allowed organization-level grant';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;

 PERFORM pg_temp.passkey_admin_session(owner_id);
 BEGIN
   PERFORM public.set_organization_passkey_reviewer_v1(org,outsider,true);
   RAISE EXCEPTION 'foreign reviewer was granted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
   PERFORM public.set_organization_passkey_reviewer_v1(org,admin_only,true);
   RAISE EXCEPTION 'administrator without a manager role became a reviewer';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 PERFORM public.set_organization_passkey_reviewer_v1(org,reviewer1,true);
 PERFORM public.set_organization_passkey_reviewer_v1(org,reviewer2,true);
 PERFORM assert_eq((SELECT count(*) FROM public.local_passkey_reviewers_internal(org,owner_id)
   WHERE unit IS NULL),2::bigint,'separate organization reviewers are eligible without a common unit');

 INSERT INTO auth.webauthn_credentials(user_id,credential_id,public_key) VALUES
  (owner_id,'\x01','\x01'),(member_id,'\x02','\x02');
 INSERT INTO public.passkey_recovery_challenges(hash, target, organization, recipient)
   VALUES ('fixture-recent-passkey-request', member_id, org, 'member@example.invalid');
 PERFORM set_config('request.jwt.claims','{"role":"service_role"}',true);
 PERFORM assert_true(public.request_access_passkey_recovery_v1(org,'member@example.invalid') IS TRUE,
   'a member with a lost key stays on key recovery when throttled');
 PERFORM pg_temp.passkey_admin_session(owner_id);
 INSERT INTO public.passkey_recovery_requests(id,organization,target,recipient,confirmed_at) VALUES
  (request1,org,owner_id,'owner@example.invalid',clock_timestamp()),
  (request2,org,member_id,'member@example.invalid',NULL),
  (self_request,org,reviewer1,'reviewer1@example.invalid',clock_timestamp());
 BEGIN
   PERFORM public.approve_passkey_recovery_v1(request2);
   RAISE EXCEPTION 'organization edit permission gave recovery authority';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;

 PERFORM pg_temp.passkey_admin_session(outsider);
 BEGIN
   PERFORM public.approve_passkey_recovery_v1(request1);
   RAISE EXCEPTION 'a foreign administrator approved recovery';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;

 PERFORM pg_temp.passkey_admin_session(reviewer1);
 PERFORM assert_true(public.get_organization_passkeys_v1(org)->'accounts' @>
   jsonb_build_array(jsonb_build_object('id',owner_id,'request_id',request1,'can_review',true)),
   'the assigned organization reviewer sees a confirmed request without a unit');
 BEGIN
   PERFORM public.approve_passkey_recovery_v1(self_request);
   RAISE EXCEPTION 'a reviewer approved their own recovery';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
   PERFORM public.approve_passkey_recovery_v1(request2);
   RAISE EXCEPTION 'an unconfirmed recovery request was approved';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 PERFORM public.approve_passkey_recovery_v1(request1);
 PERFORM assert_true(EXISTS(SELECT FROM public.passkey_recovery_audit WHERE request_id=request1
   AND actor=reviewer1 AND event='organization_approved'),'one explicitly granted reviewer can approve an administrator');
 PERFORM pg_temp.passkey_admin_session(reviewer2);
 UPDATE public.passkey_recovery_requests SET confirmed_at=clock_timestamp() WHERE id=request2;
 PERFORM public.approve_passkey_recovery_v1(request2);
 PERFORM assert_true(EXISTS(SELECT FROM public.passkey_recovery_audit WHERE request_id=request2
   AND actor=reviewer2 AND event='organization_approved'),'a second reviewer can approve independently');
 PERFORM assert_true(NOT EXISTS(SELECT FROM auth.webauthn_credentials WHERE user_id IN (owner_id,member_id)),
 'approved recovery revokes lost credentials');
 PERFORM assert_true(NOT EXISTS(SELECT FROM auth.sessions WHERE user_id=owner_id),
   'approved recovery revokes the administrator’s existing sessions');
 PERFORM assert_true(EXISTS(SELECT FROM public.account_mfa_recovery_holds
   WHERE user_id=owner_id AND replacement_expires_at>statement_timestamp()),
   'approval issued the restricted replacement link');
 PERFORM public.set_organization_passkey_reviewer_v1(org,reviewer1,false);
 PERFORM assert_true(NOT EXISTS(SELECT FROM public.local_passkey_reviewers_internal(org,owner_id)
   WHERE reviewer=reviewer1 AND unit IS NULL),'organization grant is revoked immediately');
END $$;
