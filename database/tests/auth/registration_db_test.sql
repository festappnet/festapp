
DO $$
DECLARE
    v_org_id bigint := 1;
    v_test_run_id text := floor(random()*1000000)::text;
    v_email text := 'test.db.reg.' || v_test_run_id || '@example.com';
    v_password text := 'password123';
    v_payload_flat jsonb := '{"name": "Jan", "surname": "Novak", "lang": "cs", "firstName": "Ignored"}';
    v_payload_nested jsonb := '{"data": {"firstName": "Jan", "lastName": "Novak"}, "email": "ignored@example.com"}';
    v_user_id uuid;
    v_result_json jsonb;
    v_user_name text;
    v_user_surname text;
    v_email_delivery text;
    v_units_before bigint;
BEGIN
    -- 0. Enable Registration for Org 1 (Required for WS function)
    UPDATE organizations 
    SET data = COALESCE(data, '{}') || '{"IS_REGISTRATION_ENABLED":true,"IS_UNIT_CREATION_ENABLED":true}'
    WHERE id = v_org_id;

    SELECT count(*) INTO v_units_before FROM public.units WHERE organization = v_org_id;

    -- 1. Test FLAT payload (Correct Format)
    -- Insert user using the specialized registration function
    v_result_json := create_user_from_registration(v_org_id, v_email, v_password, v_payload_flat);
    
    -- Extract ID from JSON result: {"code": 200, "id": "..."}
    IF (v_result_json->>'code')::int != 200 THEN
        RAISE EXCEPTION 'Registration failed: %', v_result_json;
    END IF;
    
    v_user_id := (v_result_json->>'id')::uuid;
    
    -- Verify user_info
    SELECT name, surname INTO v_user_name, v_user_surname
    FROM public.user_info
    WHERE id = v_user_id;
    
    PERFORM assert_not_null(v_user_name, 'Name should not be null');
    PERFORM assert_eq(v_user_name, 'Jan', 'Name should be extracted from flat payload');
    PERFORM assert_eq(v_user_surname, 'Novak', 'Surname should be extracted from flat payload');
    SELECT email_delivery INTO v_email_delivery
      FROM public.user_info WHERE id = v_user_id;
    PERFORM assert_true(v_email_delivery IS NULL,
        'ordinary registration does not need a delivery override');
    PERFORM assert_eq(public.get_user_delivery_email(v_user_id), lower(v_email),
        'ordinary registration delivers to the canonical account email');

    PERFORM assert_true(NOT EXISTS(SELECT FROM public.unit_users WHERE "user" = v_user_id),
        'registration creates no Unit membership even with self-service enabled');

    -- 2. Test NESTED payload (Incorrect Format - Regression Test)
    v_email := 'test.db.reg.nested.' || v_test_run_id || '@example.com';
    v_result_json := create_user_from_registration(v_org_id, v_email, v_password, v_payload_nested);
    v_user_id := (v_result_json->>'id')::uuid;
    
    SELECT name, surname INTO v_user_name, v_user_surname
    FROM public.user_info
    WHERE id = v_user_id;

    -- The current implementation uses COALESCE(..., ''), so it returns empty string if key is missing
    PERFORM assert_eq(v_user_name, '', 'Name should be empty for nested payload (confirming extraction logic ignores nested data)');
    PERFORM assert_eq(v_user_surname, '', 'Surname should be empty for nested payload');


    -- The email workflow still passes a localized title. It cannot grant organizer access.
    v_email := 'test.db.reg.en.' || v_test_run_id || '@example.com';
    v_result_json := create_user_from_registration(v_org_id, v_email, v_password, v_payload_flat, 'My events');
    PERFORM assert_eq((v_result_json->>'code')::int, 200, 'legacy registration argument is accepted');
    v_user_id := (v_result_json->>'id')::uuid;
    PERFORM assert_true(NOT EXISTS(SELECT FROM public.unit_users WHERE "user" = v_user_id),
        'a legacy unit title does not create organizer membership');

    PERFORM assert_eq((SELECT count(*) FROM public.units WHERE organization = v_org_id),
        v_units_before, 'registration creates no organizer Unit');

    UPDATE public.organizations
    SET data = data || '{"IS_REGISTRATION_UNIT_CREATION_ENABLED":true,"IS_UNIT_CREATION_ENABLED":false}'
    WHERE id = v_org_id;
    v_email := 'test.db.reg.manual-disabled.' || v_test_run_id || '@example.com';
    v_result_json := public.create_user_from_registration(v_org_id, v_email, v_password, v_payload_flat);
    PERFORM assert_eq((v_result_json->>'code')::int, 200, 'registration works with Unit creation disabled');
    PERFORM assert_eq((SELECT count(*) FROM public.units WHERE organization = v_org_id),
        v_units_before, 'opt-in cannot bypass the Unit creation setting');

    UPDATE public.organizations SET data = data || '{"IS_UNIT_CREATION_ENABLED":true}' WHERE id = v_org_id;
    v_email := 'test.db.reg.opted-in.' || v_test_run_id || '@example.com';
    v_result_json := public.create_user_from_registration(v_org_id, v_email, v_password, v_payload_flat, 'My events');
    PERFORM assert_eq((v_result_json->>'code')::int, 200, 'opted-in registration succeeds');
    v_user_id := (v_result_json->>'id')::uuid;
    PERFORM assert_true(EXISTS(
        SELECT FROM public.unit_users m JOIN public.units u ON u.id = m.unit
        WHERE m."user" = v_user_id AND m.is_manager AND m.is_editor AND m.is_editor_view
          AND u.organization = v_org_id AND u.title = 'My events' AND u.data->>'reply_to' = v_email
    ), 'opted-in registration provisions the localized organizer Unit in its organization');
    v_result_json := public.create_user_from_registration(v_org_id, v_email, v_password, v_payload_flat, 'My events');
    PERFORM assert_eq((v_result_json->>'code')::int, 409, 'a repeated registration preserves the existing account');
    PERFORM assert_eq((SELECT count(*) FROM public.units WHERE organization = v_org_id),
        v_units_before + 1, 'a repeated registration creates no second Unit');

    RAISE NOTICE 'Registration DB Logic Verified';
    
EXCEPTION WHEN OTHERS THEN
    -- If assert fails, it raises exception using assert_fail
    RAISE;
END;
$$ LANGUAGE plpgsql;
