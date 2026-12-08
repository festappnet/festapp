DO $$
DECLARE
    org bigint := 978801;
    other_org bigint := 978802;
    base_user uuid;
    plus_user uuid;
    collision_user uuid;
    orphan uuid := gen_random_uuid();
    match jsonb;
    email_role text;
BEGIN
    PERFORM set_config('request.jwt.claim.role','service_role',true);
    INSERT INTO public.organizations(id,title,data)
        VALUES (org,'Alias fixture','{"IS_REGISTRATION_ENABLED":true}'),(other_org,'Other fixture','{}');
    base_user := public.create_user_in_organization_with_data_pure(org,'a.li.as@gmail.com','654321','{}');
    plus_user := public.create_user_in_organization_with_data_pure(org,'alias+1@gmail.com','different-password','{}');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'alias@gmail.com')->>'status','absent','missing rule');
    INSERT INTO public.sign_in_email_domain_rules(organization,domain,rule) VALUES(org,'gmail.com','ignore_local_dots');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'alias@gmail.com')->>'status','absent','default disabled');
    UPDATE public.sign_in_email_domain_rules SET enabled=true WHERE organization=org;
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,' A.Li.As@GMAIL.COM ')->>'status','exact','existing exact');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'alias@gmail.com')->>'userId',base_user::text,'undotted identity');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'a.lias@gmail.com')->>'userId',base_user::text,'different dots');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'alias+1@gmail.com')->>'userId',plus_user::text,'plus account');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'a.lias+1@gmail.com')->>'status','absent','plus remains exact');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(other_org,'a.lias@gmail.com')->>'status','absent','other tenant');
    FOREACH email_role IN ARRAY ARRAY['a..lias@gmail.com','.alias@gmail.com','alias.@gmail.com',
      'a。lias@gmail.com','a_lias@gmail.com','a%lias@gmail.com','alias@gmail.com.',
      'alias@gmail.com.example','alias@x.gmail.com','alias@googlemail.com','a@lias@gmail.com'] LOOP
        PERFORM assert_eq(public.lookup_sign_in_email_internal(org,email_role)->>'status','absent','malformed or unsupported domain');
    END LOOP;
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'a.li.as@gmail.com+Name.Dot')->>'status','absent','synthetic companion');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'u.ser@gmail.com',ARRAY['user@gmail.com'])->>'status','reserved','same preview batch');
    PERFORM assert_eq(public.resolve_password_sign_in_alias_v1(org,'alias@gmail.com')->>'userId',base_user::text,'password subject');
    PERFORM assert_eq(public.resolve_password_sign_in_alias_v1(org,'a.li.as@gmail.com')::text,NULL::text,'pass exact grant through');
    match := public.resolve_password_reset_account_v1(org,'alias@gmail.com');
    PERFORM assert_eq(match->>'userId',base_user::text,'reset user');
    PERFORM assert_eq(match->>'quotaEmail','a.li.as@gmail.com','existing reset limit key');
    PERFORM assert_eq(public.resolve_password_reset_account_v1(org,'m.is.sing@gmail.com')->>'quotaEmail','missing@gmail.com','absent reset shares key');
    PERFORM assert_eq(public.google_auth_resolve_account_v1(org,'alias@gmail.com')->>'userId',base_user::text,'Google proof subject');
    UPDATE auth.users SET encrypted_password=extensions.crypt('1',extensions.gen_salt('bf')) WHERE id=base_user;
    PERFORM assert_true(public.resolve_password_sign_in_alias_v1(org,'alias@gmail.com') IS NULL,'legacy shared password cannot be used with an alias');
    PERFORM assert_true(public.google_auth_resolve_account_v1(org,'alias@gmail.com') IS NULL,'Google alias proof cannot use a shared password');
    PERFORM assert_eq(public.google_auth_resolve_account_v1(org,'a.li.as@gmail.com')->>'userId',base_user::text,'legacy exact proof remains available');
    PERFORM assert_eq(public.resolve_password_reset_account_v1(org,'alias@gmail.com')->>'userId',base_user::text,'reset still resolves the legacy account');
    UPDATE auth.users SET encrypted_password=extensions.crypt('replacement-password',extensions.gen_salt('bf')) WHERE id=base_user;
    PERFORM assert_eq(public.resolve_password_sign_in_alias_v1(org,'alias@gmail.com')->>'userId',base_user::text,'changing the shared password restores alias login');
    PERFORM assert_true(public.consume_sign_in_code_v1('alias@gmail.com',org,'654321') IS NULL,'a password is not a stored invitation code');
    PERFORM public.store_sign_in_code_v1(base_user,'123456',now()+interval '5 minutes');
    PERFORM assert_true(public.consume_sign_in_code_v1('alias@gmail.com',org,'111111') IS NULL,'wrong code');
    PERFORM assert_eq(public.consume_sign_in_code_v1('a.li.as@gmail.com',org,'123456')->>'userId',base_user::text,'exact and alias use one code');
    PERFORM assert_true(public.consume_sign_in_code_v1('alias@gmail.com',org,'123456') IS NULL,'alias does not replay code');
    PERFORM assert_eq(public.create_user_from_registration(org,'alias@gmail.com','other','{}')->>'code','409','public alias conflict');
    match := public.enqueue_account_email('register','{"password":"fixture-password","data":{}}',
        jsonb_build_object('organization',org),'alias@gmail.com','{"v":"1"}',repeat('a',64),
        'register:alias-fixture','SIGN_IN_CODE',now()+interval '10 minutes');
    PERFORM assert_eq(match#>>'{domain,code}','409','alias conflict uses existing HTTP response contract');
    PERFORM assert_true(NOT match ? 'message_id','collision has no registration mail intent');
    PERFORM assert_eq(public.allocate_user_sign_in_email(org,'alias@gmail.com'),'alias+2@gmail.com','import allocates next available plus account');

    INSERT INTO auth.users(id,email) VALUES(orphan,public.format_auth_email(org,'alias@gmail.com'));
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'alias@gmail.com')->>'status','reserved','exact Auth orphan takes precedence');
    PERFORM assert_true(public.lookup_sign_in_email_internal(org,'alias@gmail.com')->>'reservedAuthId' IS NULL,'orphan cannot claim another alias');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'al.ias@gmail.com')->>'status','ambiguous','orphan is counted before eligibility');
    DELETE FROM auth.users WHERE id=orphan;

    UPDATE public.sign_in_email_domain_rules SET enabled=false WHERE organization=org;
    collision_user := public.create_user_in_organization_with_data_pure(org,'alias@gmail.com','different','{}');
    UPDATE public.sign_in_email_domain_rules SET enabled=true WHERE organization=org;
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'alias@gmail.com')->>'userId',collision_user::text,'old exact collision works');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'a.li.as@gmail.com')->>'userId',base_user::text,'old dotted login works');
    UPDATE auth.users SET banned_until=now()+interval '1 hour' WHERE id=collision_user;
    PERFORM assert_eq(public.lookup_sign_in_email_internal(org,'al.ias@gmail.com')->>'status','ambiguous','banned row still counts');
    PERFORM assert_true(public.resolve_password_reset_account_v1(org,'alias@gmail.com')->>'userId' IS NULL,'banned exact account cannot fall through');

    -- Domain defaults cover both organizations with no override and future tenants.
    UPDATE public.sign_in_email_rule_domains SET enabled_by_default=true WHERE domain='gmail.com';
    PERFORM public.create_user_in_organization_with_data_pure(other_org,'ne.wtenant@gmail.com','fixture-password','{}');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(other_org,'newtenant@gmail.com')->>'status','alias','global default');
    INSERT INTO public.sign_in_email_domain_rules(organization,domain,rule,enabled)
        VALUES(other_org,'gmail.com','ignore_local_dots',false);
    PERFORM assert_eq(public.lookup_sign_in_email_internal(other_org,'newtenant@gmail.com')->>'status','absent','organization override disables default');
    INSERT INTO public.organizations(id,title,data) VALUES(978803,'Future tenant fixture','{}');
    PERFORM public.create_user_in_organization_with_data_pure(978803,'fu.ture@gmail.com','fixture-password','{}');
    PERFORM assert_eq(public.lookup_sign_in_email_internal(978803,'future@gmail.com')->>'status','alias','new organization inherits the default');
    FOREACH email_role IN ARRAY ARRAY['anon','authenticated'] LOOP
        PERFORM assert_true(NOT has_function_privilege(email_role,'public.lookup_sign_in_email_internal(bigint,text,text[])','execute'),'private resolver');
        PERFORM assert_true(NOT has_function_privilege(email_role,'public.resolve_password_sign_in_alias_v1(bigint,text)','execute'),'private password lookup');
        PERFORM assert_true(NOT has_function_privilege(email_role,'public.resolve_password_reset_account_v1(bigint,text)','execute'),'private reset lookup');
        PERFORM assert_true(NOT has_table_privilege(email_role,'public.sign_in_email_domain_rules','select,insert,update'),'private domain configuration');
    END LOOP;
END $$;
