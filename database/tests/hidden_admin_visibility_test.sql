
DO $$
DECLARE
    v_org_id bigint;
    v_unit_id bigint;
    v_acc_id bigint;
    v_test_user uuid;
    v_is_admin boolean;
    v_count int;
BEGIN
    RAISE NOTICE 'Starting Hidden Admin Test...';

    -- 1. Setup
    SELECT id INTO v_test_user FROM public.user_info LIMIT 1;
    IF v_test_user IS NULL THEN
        RAISE EXCEPTION 'No users found';
    END IF;

    PERFORM set_config('request.jwt.claim.sub', v_test_user::text, true);

    INSERT INTO public.organizations (title) VALUES ('Test Hidden Org') RETURNING id INTO v_org_id;
    
    -- MAKE USER HIDDEN ADMIN
    INSERT INTO public.organization_users (organization, "user", is_admin, is_hidden) 
    VALUES (v_org_id, v_test_user, true, true);
    
    INSERT INTO public.units (title, organization) VALUES ('Test Unit', v_org_id) RETURNING id INTO v_unit_id;
    INSERT INTO public.unit_users (unit, "user", is_manager) VALUES (v_unit_id, v_test_user, true);

    INSERT INTO eshop.organization_payment_method_policies (organization_id, method, enabled)
    VALUES (v_org_id, 'bank', true);

    -- 2. Create Bank Account
    SELECT public.update_bank_account(NULL::bigint, '888777666/2010', 'Hidden Admin Acc', 'FIO', ARRAY['CZK'], NULL, v_unit_id) INTO v_acc_id;

    -- 3. Verify Persistence (Should exist in table)
    SELECT is_admin INTO v_is_admin FROM eshop.bank_account_users WHERE bank_account = v_acc_id AND "user" = v_test_user;
    IF v_is_admin IS NOT TRUE THEN
        RAISE EXCEPTION 'User IS NOT in table or not admin!';
    END IF;
    RAISE NOTICE 'User is correctly persisted in DB as admin.';

    -- 4. Verify Visibility via RPC (The one used by UI)
    -- We need to check if the user is returned by get_bank_account_users
    
    -- NOTE: In test environment, the 'get_bank_account_users' might depend on organization_users table availability.
    -- The test transaction creates the organization_user record.
    
    SELECT count(*) INTO v_count FROM public.get_bank_account_users(v_acc_id, v_unit_id) WHERE user_id = v_test_user;
    
    IF v_count = 0 THEN
        RAISE NOTICE 'SUCCESS: User is HIDDEN from RPC output as requested.';
    ELSE
        RAISE EXCEPTION 'User IS visible in RPC output! This violates the hidden requirement.';
    END IF;

END;
$$ LANGUAGE plpgsql;

DO $$
DECLARE
    tenant bigint;
    other_tenant bigint;
    organizer_unit bigint;
    actors uuid[] := ARRAY[gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), gen_random_uuid()];
    entries jsonb;
BEGIN
    INSERT INTO public.organizations (title) VALUES ('Admin directory') RETURNING id INTO tenant;
    INSERT INTO public.organizations (title) VALUES ('Other directory') RETURNING id INTO other_tenant;
    INSERT INTO auth.users (id, email)
    SELECT id, id::text || '@directory.test' FROM unnest(actors) AS id;
    INSERT INTO public.user_info (id, organization, email_readonly)
    SELECT id, tenant, id::text || '@directory.test' FROM unnest(actors) AS id;
    INSERT INTO public.units (title, organization) VALUES ('Organizers', tenant) RETURNING id INTO organizer_unit;
    INSERT INTO public.unit_users (unit, "user", is_manager) VALUES (organizer_unit, actors[3], true);
    INSERT INTO public.organization_users (organization, "user", is_admin, is_hidden) VALUES
        (tenant, actors[1], true, false),
        (tenant, actors[2], true, true),
        (tenant, actors[4], false, true),
        (other_tenant, actors[3], true, true);

    IF has_function_privilege('anon', 'public.list_organization_admins(bigint)', 'EXECUTE') THEN
        RAISE EXCEPTION 'Anonymous callers must not be able to execute the directory';
    END IF;

    PERFORM set_config('request.jwt.claim.sub', actors[1]::text, true);
    SET LOCAL ROLE authenticated;
    SELECT jsonb_agg(jsonb_build_object('id', id, 'hidden', is_hidden))
    INTO entries FROM public.list_organization_admins(tenant);
    IF entries IS DISTINCT FROM jsonb_build_array(
        jsonb_build_object('id', actors[1], 'hidden', false),
        jsonb_build_object('id', actors[2], 'hidden', true)
    ) THEN
        RAISE EXCEPTION 'The directory must contain only same-tenant administrators with their visibility';
    END IF;

    BEGIN
        PERFORM public.list_organization_admins(other_tenant);
        RAISE EXCEPTION 'An administrator read the directory of another tenant';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;

    PERFORM set_config('request.jwt.claim.sub', actors[3]::text, true);
    BEGIN
        PERFORM public.list_organization_admins(tenant);
        RAISE EXCEPTION 'A unit manager read the platform directory';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;

    PERFORM set_config('request.jwt.claim.sub', actors[2]::text, true);
    IF (SELECT count(*) FROM public.list_organization_admins(tenant)) <> 2 THEN
        RAISE EXCEPTION 'A hidden administrator must retain directory access';
    END IF;
    RESET ROLE;
END;
$$;
