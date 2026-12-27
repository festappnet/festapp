-- Derived from profiles and receipts. Updating a profile's tenant moves its
-- candidate with it. GoTrue and its session writes have no dependency on this table.
CREATE TABLE IF NOT EXISTS public.first_login_notification_candidates (
  user_id uuid PRIMARY KEY,
  organization bigint NOT NULL,
  FOREIGN KEY(user_id,organization) REFERENCES public.user_info(id,organization)
    ON UPDATE CASCADE ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS first_login_candidates_organization_idx
  ON public.first_login_notification_candidates(organization,user_id);
ALTER TABLE public.first_login_notification_candidates ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.first_login_notification_candidates FROM PUBLIC,anon,authenticated,service_role;

INSERT INTO public.first_login_notification_candidates(user_id,organization)
SELECT ui.id,ui.organization FROM public.user_info ui
WHERE NOT EXISTS(SELECT 1 FROM public.first_login_notifications n WHERE n.user_id=ui.id)
ON CONFLICT(user_id) DO NOTHING;

-- SOURCE: users/first_login_notifications.sql
CREATE OR REPLACE FUNCTION public.note_first_login_candidate_internal(p_user uuid)
RETURNS void LANGUAGE sql SECURITY INVOKER SET search_path=public,extensions AS $$
  INSERT INTO public.first_login_notification_candidates(user_id,organization)
  SELECT ui.id,ui.organization FROM public.user_info ui WHERE ui.id=p_user
    AND NOT EXISTS(SELECT 1 FROM public.first_login_notifications n WHERE n.user_id=ui.id)
  ON CONFLICT(user_id) DO NOTHING;
$$;
CREATE OR REPLACE FUNCTION public.configure_first_login_notifications_v1(p_organization bigint,p_recipient text,p_enabled boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
  PERFORM public.require_service_role();
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('festapp-first-login-notifications',0));
  -- Never send a historical flood when enabling a tenant. Existing users with no
  -- successful login remain eligible for their first real login after activation.
  IF NOT EXISTS(SELECT 1 FROM public.first_login_notification_settings WHERE organization=p_organization) THEN
    INSERT INTO public.first_login_notifications(user_id,organization,baseline)
    SELECT ui.id,ui.organization,true FROM public.user_info ui JOIN auth.users au ON au.id=ui.id
    WHERE ui.organization=p_organization AND au.last_sign_in_at IS NOT NULL ON CONFLICT(user_id) DO NOTHING;
    DELETE FROM public.first_login_notification_candidates c USING public.first_login_notifications n
    WHERE c.organization=p_organization AND n.user_id=c.user_id;
  END IF;
  INSERT INTO public.first_login_notification_settings(organization,recipient,enabled)
  VALUES(p_organization,lower(btrim(p_recipient)),p_enabled)
  ON CONFLICT(organization) DO UPDATE SET recipient=excluded.recipient,enabled=excluded.enabled;
END $$;
CREATE OR REPLACE FUNCTION public.enqueue_first_login_notifications_v1()
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE r record;due_organization bigint;v_message jsonb;v_count integer:=0;
BEGIN
  PERFORM public.require_service_role();
  IF NOT pg_catalog.pg_try_advisory_xact_lock(pg_catalog.hashtextextended('festapp-first-login-notifications',0)) THEN RETURN 0; END IF;
  -- Reconcile on the first poll of each UTC quarter-hour. This covers an
  -- import or an in-flight writer during deployment that missed registration.
  -- last_poll_at advances in the same transaction, including on an empty poll.
  FOR due_organization IN
    SELECT organization FROM public.first_login_notification_settings
    WHERE enabled AND (last_poll_at IS NULL OR last_poll_at <
      date_bin(interval '15 minutes',now(),'2000-01-01 00:00+00'::timestamptz))
  LOOP
    INSERT INTO public.first_login_notification_candidates(user_id,organization)
    SELECT ui.id,ui.organization FROM public.user_info ui WHERE ui.organization=due_organization
      AND NOT EXISTS(SELECT 1 FROM public.first_login_notifications n WHERE n.user_id=ui.id)
      AND NOT EXISTS(SELECT 1 FROM public.first_login_notification_candidates c WHERE c.user_id=ui.id)
    FOR KEY SHARE OF ui
    ON CONFLICT(user_id) DO NOTHING;
  END LOOP;

  FOR r IN
    SELECT ui.id,ui.organization,ui.email_readonly,concat_ws(' ',ui.name,ui.surname) name,
      au.last_sign_in_at,settings.recipient,org.data->>'APP_NAME' app_name
    FROM public.first_login_notification_settings settings
    JOIN public.first_login_notification_candidates c ON c.organization=settings.organization
    JOIN public.user_info ui ON ui.id=c.user_id AND ui.organization=c.organization
    JOIN auth.users au ON au.id=c.user_id
    JOIN public.organizations org ON org.id=c.organization
    WHERE settings.enabled AND au.last_sign_in_at>=settings.activated_at
      AND NOT EXISTS(SELECT 1 FROM public.first_login_notifications n WHERE n.user_id=c.user_id)
      -- GoTrue sets last_sign_in_at for both password and Google-issued sessions.
      -- Require a live session and, for MFA accounts, successful second factor.
      AND EXISTS(SELECT 1 FROM auth.sessions s WHERE s.user_id=ui.id AND (s.not_after IS NULL OR s.not_after>now())
        AND (s.aal::text='aal2' OR NOT EXISTS(SELECT 1 FROM auth.mfa_factors f WHERE f.user_id=ui.id AND f.status::text='verified')))
    ORDER BY au.last_sign_in_at,ui.id LIMIT 100
  LOOP
    v_message:=public.enqueue_email('custom',jsonb_build_object('organization',r.organization),r.recipient,
      jsonb_build_object('app_name',r.app_name,'name',r.name,'email',r.email_readonly,'signed_in_at',r.last_sign_in_at),
      'first-login:'||r.id::text,'NEW_USER_FIRST_LOGIN',now(),now()+interval '30 days');
    UPDATE public.email_messages SET tracking_policy='disabled' WHERE message_id=(v_message->>'message_id')::uuid;
    INSERT INTO public.first_login_notifications(user_id,organization,message_id)
    VALUES(r.id,r.organization,(v_message->>'message_id')::uuid);
    DELETE FROM public.first_login_notification_candidates WHERE user_id=r.id;
    v_count:=v_count+1;
  END LOOP;
  UPDATE public.first_login_notification_settings SET last_poll_at=now() WHERE enabled;
  RETURN v_count;
END $$;
REVOKE ALL ON FUNCTION public.note_first_login_candidate_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: users/create_user_in_organization_with_data_pure.sql
CREATE OR REPLACE FUNCTION public.create_user_in_organization_with_data_pure(
    org bigint,
    email text,
    email_delivery text,
    password text,
    data jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
    usr uuid;
    encrypted_pw text;
    user_meta_data jsonb := '{}';
    _key   text;
    _value text;
    trimmed_data jsonb := '{}';
    original_email text;
    normalized_delivery_email text;
BEGIN
    original_email := lower(trim(email));
    normalized_delivery_email := COALESCE(
        NULLIF(lower(trim(email_delivery)), ''), original_email
    );

    IF original_email IS NULL OR original_email = ''
       OR normalized_delivery_email IS NULL OR normalized_delivery_email = ''
       OR position('@' IN original_email) <= 1
       OR position('@' IN normalized_delivery_email) <= 1 THEN
        RAISE EXCEPTION 'INVALID_USER_EMAIL';
    END IF;

    -- Add organization prefix to the email for auth tables
    email := public.format_auth_email(org, original_email);

    -- All application writers serialize identity creation per organization.
    PERFORM pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended('user-sign-in-email:' || org::text, 0)
    );

    IF public.lookup_sign_in_email_internal(org, original_email)->>'status' <> 'absent' THEN
        RAISE EXCEPTION 'SIGN_IN_EMAIL_ALREADY_EXISTS';
    END IF;

    -- Trim all values in the data JSONB object and build a new trimmed_data JSONB object
    FOR _key, _value IN
        SELECT key, value FROM jsonb_each_text(data)
    LOOP
        IF _value IS NOT NULL THEN
            trimmed_data := jsonb_set(trimmed_data, array[_key], to_jsonb(trim(_value)), true);
        ELSE
            trimmed_data := jsonb_set(trimmed_data, array[_key], 'null'::jsonb, true);
        END IF;
    END LOOP;

    usr := gen_random_uuid();
    encrypted_pw := crypt(password, gen_salt('bf'));

    -- Insert into auth.users with the email prefixed with organization
    INSERT INTO auth.users
      (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at, recovery_sent_at, last_sign_in_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at, confirmation_token, email_change, email_change_token_new, recovery_token)
    VALUES
      ('00000000-0000-0000-0000-000000000000', usr, 'authenticated', 'authenticated', email, encrypted_pw, now(), NULL, NULL,
      '{"provider":"email","providers":["email"]}', user_meta_data, now(), now(), '', '', '', '');

    -- Insert into auth.identities with the email prefixed with organization
    INSERT INTO auth.identities (id, provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
    VALUES
      (gen_random_uuid(), usr, usr, format('{"sub":"%s","email":"%s"}', usr::text, email)::jsonb, 'email', NULL, now(), now());

    -- The account email is canonical; store only a distinct delivery override.
    INSERT INTO user_info (
      id, email_readonly, email_delivery, name, surname, sex, phone, birth_date, data,
      organization
    )
    VALUES (
      usr,
      original_email,
      NULLIF(normalized_delivery_email, original_email),
      COALESCE(trimmed_data->>'name', ''),
      COALESCE(trimmed_data->>'surname', ''),
      COALESCE(trimmed_data->>'sex', ''),
      trimmed_data->>'phone',
      NULLIF(trimmed_data->>'birthDate', '')::date,
      trimmed_data,
      org
    );

    PERFORM public.note_first_login_candidate_internal(usr);
    RETURN usr;
END;
$$;

-- SOURCE: users/create_companion_in_organization_internal_v1.sql
CREATE OR REPLACE FUNCTION public.create_companion_in_organization_internal_v1(org bigint, oc bigint, usr uuid, c_name text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE new_companion uuid:=gen_random_uuid(); user_email text;
  companion_email text; v_policy jsonb;
BEGIN
  v_policy:=public.get_companion_feature_policy_v1(oc);
  IF auth.uid() IS NULL OR auth.uid()<>usr
    OR NOT EXISTS (SELECT 1 FROM public.occasion_users ou
      WHERE ou.occasion=oc AND ou."user"=usr)
    OR NOT COALESCE((v_policy->>'is_enabled')::boolean,false)
    OR NOT COALESCE((v_policy->>'allow_user_create')::boolean,true) THEN
    RETURN jsonb_build_object('code',403);
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(
    'companion-member:'||oc::text||':'||usr::text,0));
  IF (SELECT count(*) FROM public.user_companions uc
      WHERE uc.occasion=oc AND uc."user"=usr)
      >= (v_policy->>'max_companions')::integer THEN
    RETURN jsonb_build_object('code',403);
  END IF;
  SELECT ui.email_readonly INTO user_email FROM public.user_info ui WHERE ui.id=usr;
  companion_email:=user_email||'+'||btrim(c_name);
  INSERT INTO auth.users(instance_id,id,aud,role,email,encrypted_password,
    email_confirmed_at,raw_app_meta_data,created_at,updated_at,
    confirmation_token,email_change,email_change_token_new,recovery_token)
  VALUES('00000000-0000-0000-0000-000000000000',new_companion,
    'authenticated','authenticated',format('%s+%s',org,companion_email),'',now(),
    '{"provider":"email","providers":["email"]}',now(),now(),'','','','');
  INSERT INTO auth.identities(id,provider_id,user_id,identity_data,provider,
    created_at,updated_at)
  VALUES(gen_random_uuid(),new_companion,new_companion,
    jsonb_build_object('sub',new_companion,'email',format('%s+%s',org,companion_email)),
    'email',now(),now());
  INSERT INTO public.user_info(id,email_readonly,name,organization)
    VALUES(new_companion,companion_email,btrim(c_name),org);
  PERFORM public.note_first_login_candidate_internal(new_companion);
  PERFORM public.add_user_to_occasion_internal_v1(oc,new_companion);
  -- The target membership now exists; serialize and recheck the complete graph.
  PERFORM public.check_companion_relation_invariants_v1(oc,usr,new_companion);
  INSERT INTO public.user_companions(occasion,"user",companion,origin,created_by)
    VALUES(oc,usr,new_companion,'self_created',usr);
  RETURN jsonb_build_object('code',200);
END $function$
;
REVOKE ALL ON FUNCTION public.create_companion_in_organization_internal_v1(org bigint, oc bigint, usr uuid, c_name text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.create_companion_in_organization_internal_v1(bigint,bigint,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.create_companion_in_organization_internal_v1(bigint,bigint,uuid,text) TO service_role;

-- SOURCE: users/import_occasion_users_from_csv.sql
CREATE OR REPLACE FUNCTION public.import_occasion_users_from_csv_apply_v1(
    p_occasion_id bigint,
    p_rows jsonb,
    p_delete_user_ids jsonb DEFAULT '[]'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_unit_id bigint;
    v_organization_id bigint;
    v_row jsonb;
    v_data_patch jsonb;
    v_services_patch jsonb;
    v_group_assignments jsonb := '[]'::jsonb;
    v_user_id uuid;
    v_email text;
    v_delivery_email text;
    v_existing_email text;
    v_has_delivery_email boolean;
    v_response jsonb;
    v_is_occasion_member boolean;
    v_created integer := 0;
    v_updated integer := 0;
    v_deleted integer := 0;
    v_global_before jsonb;
    v_identity jsonb;
BEGIN
    SELECT o.unit, u.organization
      INTO v_unit_id, v_organization_id
      FROM public.occasions o
      JOIN public.units u ON u.id = o.unit
     WHERE o.id = p_occasion_id;

    IF v_unit_id IS NULL THEN
        RAISE EXCEPTION 'OCCASION_NOT_FOUND';
    END IF;

    IF NOT public.get_can_manage_occasion_users(p_occasion_id) THEN
        RAISE EXCEPTION 'NOT_AUTHORIZED';
    END IF;

    IF COALESCE(jsonb_typeof(p_rows), 'null') <> 'array'
       OR COALESCE(jsonb_typeof(p_delete_user_ids), 'null') <> 'array' THEN
        RAISE EXCEPTION 'INVALID_IMPORT_PAYLOAD';
    END IF;
    IF jsonb_array_length(p_rows) > 10000
       OR jsonb_array_length(p_delete_user_ids) > 10000 THEN
        RAISE EXCEPTION 'IMPORT_PAYLOAD_TOO_LARGE';
    END IF;

    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_rows) item
         WHERE jsonb_typeof(item) <> 'object'
            OR jsonb_typeof(item->'data') <> 'object'
    ) THEN
        RAISE EXCEPTION 'INVALID_IMPORT_ROW';
    END IF;
    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_rows) item
         WHERE NULLIF(btrim(item->'data'->>'email'), '') IS NULL
    ) THEN
        RAISE EXCEPTION 'EMAIL_REQUIRED';
    END IF;
    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_rows) item
         WHERE length(btrim(item->'data'->>'email')) > 254
            OR lower(btrim(item->'data'->>'email'))
               !~ '^[^[:space:]@]+@[^[:space:]@]+$'
            OR (
                item ? 'email_delivery'
                AND (
                    NULLIF(btrim(item->>'email_delivery'), '') IS NULL
                    OR length(btrim(item->>'email_delivery')) > 254
                    OR lower(btrim(item->>'email_delivery'))
                       !~ '^[^[:space:]@]+@[^[:space:]@]+$'
                )
            )
    ) THEN
        RAISE EXCEPTION 'INVALID_EMAIL';
    END IF;
    IF EXISTS (
        SELECT 1
          FROM jsonb_array_elements(p_rows) item
         GROUP BY lower(btrim(item->'data'->>'email'))
        HAVING count(*) > 1
    ) THEN
        RAISE EXCEPTION 'DUPLICATE_ACCOUNT_EMAIL';
    END IF;
    IF EXISTS (
        SELECT 1
          FROM jsonb_array_elements(p_rows) item
         WHERE NULLIF(item->>'user_id', '') IS NOT NULL
         GROUP BY item->>'user_id'
        HAVING count(*) > 1
    ) THEN
        RAISE EXCEPTION 'DUPLICATE_USER_ID';
    END IF;
    IF EXISTS (
        SELECT 1
          FROM jsonb_array_elements(p_rows) item
          JOIN jsonb_array_elements_text(p_delete_user_ids) deleted(id)
            ON deleted.id = item->>'user_id'
    ) THEN
        RAISE EXCEPTION 'CONFLICTING_IMPORT_OPERATION';
    END IF;

    -- Serialize all CSV imports for one occasion. The group RPC uses the same
    -- lock, which is transaction-reentrant for this session.
    PERFORM pg_catalog.pg_advisory_xact_lock(p_occasion_id);
    PERFORM pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            'user-sign-in-email:' || v_organization_id::text, 0
        )
    );

    FOR v_row IN SELECT value FROM jsonb_array_elements(p_rows)
    LOOP
        IF COALESCE(jsonb_typeof(v_row), 'null') <> 'object'
           OR COALESCE(jsonb_typeof(v_row->'data'), 'null') <> 'object' THEN
            RAISE EXCEPTION 'INVALID_IMPORT_ROW';
        END IF;

        v_data_patch := v_row->'data';
        v_email := lower(btrim(v_data_patch->>'email'));
        v_has_delivery_email := v_row ? 'email_delivery';
        v_delivery_email := lower(btrim(COALESCE(
            v_row->>'email_delivery', v_data_patch->>'email'
        )));
        IF v_email IS NULL OR v_email = '' THEN
            RAISE EXCEPTION 'EMAIL_REQUIRED';
        END IF;
        IF v_delivery_email IS NULL OR v_delivery_email = '' THEN
            RAISE EXCEPTION 'DELIVERY_EMAIL_REQUIRED';
        END IF;

        v_user_id := NULLIF(v_row->>'user_id', '')::uuid;
        v_is_occasion_member := false;

        IF v_user_id IS NULL THEN
            IF v_row->'expect_new' = 'true'::jsonb AND
               public.lookup_sign_in_email_internal(v_organization_id,v_email)->>'status' <> 'absent' THEN
                RAISE EXCEPTION 'ACCOUNT_EMAIL_ALREADY_EXISTS';
            END IF;
            IF v_row->'expect_new' IS DISTINCT FROM 'true'::jsonb THEN
                -- Resolve against the occasion first. This makes a retry or a
                -- stale client safe: add_user_to_occasion must never replace an
                -- existing occasion row with profile data.
                SELECT ou."user"
                  INTO v_user_id
                  FROM public.occasion_users ou
                  JOIN public.user_info ui ON ui.id = ou."user"
                 WHERE ou.occasion = p_occasion_id
                   AND lower(btrim(COALESCE(ui.email_readonly,
                                            ou.data->>'email'))) = v_email
                 ORDER BY ou.created_at
                 LIMIT 1;

                v_is_occasion_member := v_user_id IS NOT NULL;

                IF v_user_id IS NULL THEN
                    v_identity := public.lookup_sign_in_email_internal(v_organization_id,v_email);
                    v_user_id := CASE v_identity->>'status'
                        WHEN 'exact' THEN (v_identity->>'userId')::uuid
                        WHEN 'reserved' THEN (v_identity->>'reservedAuthId')::uuid
                    END;
                    IF v_user_id IS NULL AND v_identity->>'status' <> 'absent' THEN
                        RAISE EXCEPTION 'ACCOUNT_EMAIL_ALREADY_EXISTS';
                    END IF;
                END IF;

            END IF;

            IF v_user_id IS NULL THEN
                v_user_id := public.create_user_in_organization_with_data_pure(
                    v_organization_id,
                    v_email,
                    NULLIF(v_delivery_email, v_email),
                    encode(gen_random_bytes(16), 'hex'),
                    v_data_patch
                );
            ELSIF NOT EXISTS (
                SELECT 1 FROM public.user_info ui WHERE ui.id = v_user_id
            ) THEN
                INSERT INTO public.user_info (
                    id, organization, email_readonly, email_delivery, data,
                    name, surname, sex
                ) VALUES (
                    v_user_id,
                    v_organization_id,
                    v_email,
                    v_delivery_email,
                    v_data_patch,
                    v_data_patch->>'name',
                    v_data_patch->>'surname',
                    v_data_patch->>'sex'
                );
                PERFORM public.note_first_login_candidate_internal(v_user_id);
            END IF;

            IF v_is_occasion_member THEN
                v_updated := v_updated + 1;
            ELSE
                v_response := public.add_user_to_occasion_internal_v1(p_occasion_id, v_user_id);
                IF COALESCE((v_response->>'code')::integer, 500) <> 200 THEN
                    RAISE EXCEPTION 'ADD_USER_TO_OCCASION_FAILED: %',
                        COALESCE(v_response->>'message',
                                 'code ' || (v_response->>'code'));
                END IF;
                v_created := v_created + 1;
            END IF;
        ELSE
            SELECT lower(btrim(COALESCE(ui.email_readonly, ou.data->>'email')))
              INTO v_existing_email
              FROM public.occasion_users ou
              JOIN public.user_info ui ON ui.id = ou."user"
             WHERE ou.occasion = p_occasion_id
               AND ou."user" = v_user_id;

            IF NOT FOUND THEN
                RAISE EXCEPTION 'USER_NOT_ON_OCCASION';
            END IF;
            IF v_existing_email IS DISTINCT FROM v_email THEN
                RAISE EXCEPTION 'USER_EMAIL_MISMATCH';
            END IF;
            v_updated := v_updated + 1;
        END IF;

        SELECT to_jsonb(ui) INTO v_global_before FROM public.user_info ui WHERE id=v_user_id FOR UPDATE;
        UPDATE public.user_info ui
           SET data = COALESCE(ui.data, '{}'::jsonb)
                      || public.get_user_profile_data_patch(v_data_patch),
               email_delivery = CASE
                   WHEN v_has_delivery_email
                       THEN NULLIF(v_delivery_email, v_email)
                   ELSE ui.email_delivery
               END,
               name = CASE WHEN v_data_patch ? 'name'
                           THEN v_data_patch->>'name' ELSE ui.name END,
               surname = CASE WHEN v_data_patch ? 'surname'
                              THEN v_data_patch->>'surname' ELSE ui.surname END,
               sex = CASE WHEN v_data_patch ? 'sex'
                          THEN v_data_patch->>'sex' ELSE ui.sex END,
               phone = CASE WHEN v_data_patch ? 'phone'
                            THEN v_data_patch->>'phone' ELSE ui.phone END,
               birth_date = CASE WHEN v_data_patch ? 'birthDate'
                                 THEN NULLIF(v_data_patch->>'birthDate', '')::date
                                 ELSE ui.birth_date END
         WHERE ui.id = v_user_id;

        PERFORM public.publish_user_profile_change_internal_v1(v_user_id,p_occasion_id,v_global_before);

        IF v_row ? 'services' THEN
            IF COALESCE(jsonb_typeof(v_row->'services'), 'null') <> 'object' THEN
                RAISE EXCEPTION 'INVALID_SERVICES_PATCH';
            END IF;
            v_services_patch := v_row->'services';
        ELSE
            v_services_patch := NULL;
        END IF;

        UPDATE public.occasion_users ou
           SET data = COALESCE(ou.data, '{}'::jsonb) || v_data_patch,
               services = CASE
                   WHEN v_services_patch IS NULL THEN ou.services
                   ELSE COALESCE(ou.services, '{}'::jsonb) || v_services_patch
               END
         WHERE ou.occasion = p_occasion_id
           AND ou."user" = v_user_id;

        IF v_row ? 'group_title' THEN
            v_group_assignments := v_group_assignments || jsonb_build_array(
                jsonb_build_object(
                    'user_id', v_user_id,
                    'group_title', v_row->>'group_title'
                )
            );
        END IF;
    END LOOP;

    FOR v_user_id IN
        SELECT value::uuid FROM jsonb_array_elements_text(p_delete_user_ids)
    LOOP
        IF NOT EXISTS (
            SELECT 1 FROM public.occasion_users ou
             WHERE ou.occasion = p_occasion_id AND ou."user" = v_user_id
        ) THEN
            RAISE EXCEPTION 'DELETE_USER_NOT_ON_OCCASION';
        END IF;
        PERFORM public.remove_occasion_user_domain_internal_v1(p_occasion_id,v_user_id);
        v_deleted := v_deleted + 1;
    END LOOP;

    IF jsonb_array_length(v_group_assignments) > 0 THEN
        PERFORM public.import_user_group_assignments_internal_v1(
            p_occasion_id,
            v_group_assignments
        );
    END IF;

    RETURN jsonb_build_object(
        'code', 200,
        'created', v_created,
        'updated', v_updated,
        'deleted', v_deleted,
        'groups', jsonb_array_length(v_group_assignments)
    );
END;
$$;

-- SOURCE: users/update_user.sql
CREATE OR REPLACE FUNCTION public.update_user_internal_v1(
  input_data jsonb
) RETURNS jsonb
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_user uuid;
  v_occasion bigint;
  v_unit_input bigint;
  v_is_manager boolean;
  v_is_editor boolean;
  v_data jsonb;
  v_email text;
  v_password text;
  v_org bigint;
  v_unit bigint;
  new_user uuid;
  existing_user_id uuid;
  v_global_before jsonb;
  v_create_response jsonb;
    v_identity jsonb;
BEGIN
  -- Extract main fields from the input_data jsonb object
  v_user := (input_data->>'user')::uuid;
  v_occasion := (input_data->>'occasion')::bigint;
  v_unit_input := (input_data->>'unit')::bigint;
  v_is_manager := COALESCE((input_data->>'is_manager')::boolean, false);
  v_is_editor := COALESCE((input_data->>'is_editor')::boolean, false);

  -- Ensure 'data' field is a valid jsonb
  v_data := CASE
        WHEN input_data->>'data' IS NULL OR input_data->>'data' = ''
        THEN '{}'::jsonb
        ELSE input_data->'data'
       END;

  -- Determine the unit
  IF v_occasion IS NOT NULL THEN
    SELECT unit INTO v_unit FROM public.occasions WHERE id = v_occasion;
    IF v_unit IS NULL THEN
     RETURN jsonb_build_object('code', 404, 'message', 'Occasion not found');
    END IF;
  ELSIF v_unit_input IS NOT NULL THEN
    v_unit := v_unit_input;
    IF NOT EXISTS (SELECT 1 FROM public.units WHERE id = v_unit) THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Unit not found');
    END IF;
  ELSE
    RETURN jsonb_build_object('code', 400, 'message', 'Either an occasion or a unit must be provided');
  END IF;

  -- Get the organization
  SELECT organization INTO v_org FROM public.units WHERE id = v_unit;
  IF v_org IS NULL THEN
    RETURN jsonb_build_object('code', 404, 'message', 'Organization not found for the specified unit');
  END IF;

  -- Authorization check
  IF v_occasion IS NOT NULL THEN
    IF NOT public.can_manage_occasion_participants(v_occasion) THEN
     RETURN jsonb_build_object('code', 403, 'message', 'Unauthorized: Cannot manage participants for this occasion');
    END IF;
  ELSE
    IF NOT public.can_manage_unit_users(v_unit) THEN
        RETURN jsonb_build_object('code', 403, 'message', 'Unauthorized: Caller is not a manager for this unit');
    END IF;
  END IF;

  -- Logic for finding or creating user
  IF v_user IS NULL THEN
    v_email := lower(btrim(input_data->'data'->>'email'));

    IF v_email IS NULL OR v_email = '' THEN
      RETURN jsonb_build_object('code', 400, 'message', 'Email is required to find or create a user.');
    END IF;

    -- Share the identity allocator lock; profile identity is authoritative.
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('user-sign-in-email:' || v_org::text, 0));
    v_identity := public.lookup_sign_in_email_internal(v_org,v_email);
    existing_user_id := CASE v_identity->>'status'
      WHEN 'exact' THEN (v_identity->>'userId')::uuid
      WHEN 'reserved' THEN (v_identity->>'reservedAuthId')::uuid
    END;
    IF existing_user_id IS NULL AND v_identity->>'status' <> 'absent' THEN
      RETURN jsonb_build_object('code',409,'message','wrong_identity');
    END IF;

    IF existing_user_id IS NOT NULL THEN
      IF EXISTS(SELECT 1 FROM public.user_info WHERE id=existing_user_id AND organization IS DISTINCT FROM v_org) THEN
        RETURN jsonb_build_object('code',403,'message','User is outside the unit organization'); END IF;
      -- Create profile if missing
      IF NOT EXISTS (SELECT 1 FROM public.user_info WHERE id = existing_user_id) THEN
        INSERT INTO public.user_info (
          id, organization, email_readonly, data, name, surname, sex, phone,
          birth_date
        )
        VALUES (
            existing_user_id,
            v_org,
            v_email,
            v_data,
            v_data->>'name',
            v_data->>'surname',
            v_data->>'sex',
            v_data->>'phone',
            NULLIF(v_data->>'birthDate', '')::date
        );
        PERFORM public.note_first_login_candidate_internal(existing_user_id);
      END IF;

      RETURN jsonb_build_object('code', 200, 'message', 'User found', 'user', existing_user_id::text);

    ELSE
      -- User does not exist, create new one
      v_password := encode(gen_random_bytes(16), 'hex');

      -- 1. Capture the JSONB response
      v_create_response := create_user_in_organization_with_data_ws(v_org, v_email, v_password, v_data);

      -- 2. Check if creation was successful (code 200)
      IF (v_create_response->>'code')::int != 200 THEN
          RETURN v_create_response; -- Return the error from the creation function
      END IF;

      -- 3. Extract the UUID string and cast it to UUID type
      new_user := (v_create_response->>'id')::uuid;

      RETURN jsonb_build_object(
       'code', 201,
       'message', 'User created successfully',
       'user', new_user::text
      );
    END IF;
  END IF;

  -- Global profile is the parent of its occasion projections.
  SELECT to_jsonb(ui) INTO v_global_before FROM public.user_info ui WHERE id=v_user AND organization=v_org FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('code',403,'message','User is outside the unit organization'); END IF;
  -- Update existing user logic
  UPDATE public.user_info
  SET
    data = COALESCE(user_info.data, '{}'::jsonb)
           || public.get_user_profile_data_patch(v_data),
    name = COALESCE(v_data->>'name', user_info.name),
    surname = COALESCE(v_data->>'surname', user_info.surname),
    sex = COALESCE(v_data->>'sex', user_info.sex),
    phone = CASE
      WHEN v_data ? 'phone' THEN v_data->>'phone'
      ELSE user_info.phone
    END,
    birth_date = CASE
      WHEN v_data ? 'birthDate'
        THEN NULLIF(v_data->>'birthDate', '')::date
      ELSE user_info.birth_date
    END
  WHERE id = v_user;

  PERFORM public.publish_user_profile_change_internal_v1(v_user,v_occasion,v_global_before);
  RETURN jsonb_build_object(
   'code', 200,
   'message', 'User details updated successfully',
   'user', v_user
  );

EXCEPTION WHEN OTHERS THEN
  IF SQLERRM = 'INVALID_USER_EMAIL' THEN
    RETURN jsonb_build_object('code', 400, 'message', SQLERRM);
  END IF;
  RETURN jsonb_build_object('code', 500, 'message', SQLERRM);
END;
$$ LANGUAGE plpgsql;

-- Unit account management remains a distinct legacy scope; occasion creation uses its command.
CREATE OR REPLACE FUNCTION public.update_user(input_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 IF input_data->>'occasion' IS NOT NULL THEN RETURN jsonb_build_object('code',426,'message','Upgrade required: create_occasion_user_client_sync_v1'); END IF;
 RETURN public.update_user_internal_v1(input_data);
END $$;
REVOKE ALL ON FUNCTION public.update_user_internal_v1(jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.update_user(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.update_user(jsonb) TO authenticated;
-- The obsolete three-argument occasion-profile overload is retired in contraction.sql.
