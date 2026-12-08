-- Account aliases are opt-in. No organization is activated by this migration.

SET LOCAL lock_timeout = '3s';

-- SOURCE: users/sign_in_email_policy.sql
CREATE INDEX IF NOT EXISTS user_info_sign_in_email_dot_key_idx
    ON public.user_info (organization, public.sign_in_email_dot_key_internal(email_readonly))
    WHERE email_readonly IS NOT NULL;

-- GoTrue's existing unique index only covers non-SSO rows; reservations include both.
CREATE INDEX IF NOT EXISTS auth_users_sign_in_email_exact_idx ON auth.users (lower(email));

CREATE INDEX IF NOT EXISTS auth_users_sign_in_email_dot_key_idx
    ON auth.users (split_part(email, '+', 1),
        public.sign_in_email_dot_key_internal(substr(email, strpos(email, '+') + 1)))
    WHERE strpos(email, '+') > 0;

-- Identity selection deliberately precedes any check of login eligibility.
-- reservedAuthId is exposed only internally for an exact, unclaimed Auth row.
CREATE OR REPLACE FUNCTION public.lookup_sign_in_email_internal(p_organization bigint, p_email text, p_pending text[] DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = pg_catalog, public AS $$
DECLARE
    v_email text := lower(btrim(p_email));
    v_key text := public.sign_in_email_dot_key_internal(p_email);
    v_auth_email text;
    v_exact_profiles uuid[];
    v_exact_auth uuid[];
    v_candidates uuid[];
    v_user uuid;
    v_reserved uuid;
    v_stored_email text;
    v_status text := 'absent';
BEGIN
    IF p_organization IS NULL OR p_organization <= 0 OR v_email IS NULL
       OR strpos(v_email, '@') <= 1 OR octet_length(p_organization::text || '+' || v_email) > 254 THEN
        RETURN jsonb_build_object('status', 'invalid', 'quotaEmail', v_email);
    END IF;
    v_auth_email := public.format_auth_email(p_organization, v_email);
    IF NOT EXISTS (
        SELECT FROM public.sign_in_email_rule_domains d
        LEFT JOIN public.sign_in_email_domain_rules r
          ON r.organization = p_organization AND r.domain = d.domain
         AND r.rule = 'ignore_local_dots'
        WHERE d.domain = split_part(v_key, '@', 2)
          AND coalesce(r.enabled, d.enabled_by_default)
    ) THEN
        v_key := NULL;
    END IF;

    SELECT ARRAY(
        SELECT ui.id FROM public.user_info ui
         WHERE ui.organization = p_organization AND ui.email_readonly IS NOT NULL
           AND lower(btrim(ui.email_readonly)) = v_email LIMIT 2
    ) INTO v_exact_profiles;
    SELECT ARRAY(SELECT au.id FROM auth.users au WHERE lower(au.email) = v_auth_email LIMIT 2)
      INTO v_exact_auth;

    IF cardinality(v_exact_profiles) > 1 OR cardinality(v_exact_auth) > 1 THEN
        v_status := 'ambiguous';
    ELSIF v_exact_auth[1] IS NOT NULL AND v_exact_auth[1] IS DISTINCT FROM v_exact_profiles[1] THEN
        v_status := 'reserved';
        IF v_exact_profiles[1] IS NULL
           AND EXISTS (SELECT FROM auth.users WHERE id = v_exact_auth[1] AND email = v_auth_email)
           AND NOT EXISTS (
            SELECT FROM public.user_info WHERE id = v_exact_auth[1]
        ) THEN
            v_reserved := v_exact_auth[1];
        END IF;
    ELSIF v_exact_profiles[1] IS NOT NULL THEN
        v_status := 'exact';
        v_user := v_exact_profiles[1];
    END IF;

    -- Include Auth reservations without filtering deleted, banned or incomplete rows.
    IF v_key IS NOT NULL AND (v_status = 'absent' OR v_reserved IS NOT NULL) THEN
        SELECT ARRAY(
            SELECT candidate.id FROM (
                SELECT ui.id FROM public.user_info ui
                 WHERE ui.organization = p_organization AND ui.email_readonly IS NOT NULL
                   AND public.sign_in_email_dot_key_internal(ui.email_readonly) = v_key
                UNION
                SELECT au.id FROM auth.users au
                 WHERE strpos(au.email, '+') > 0 AND split_part(au.email, '+', 1) = p_organization::text
                   AND public.sign_in_email_dot_key_internal(substr(au.email, strpos(au.email, '+') + 1)) = v_key
            ) candidate LIMIT 2
        ) INTO v_candidates;
        IF v_reserved IS NOT NULL THEN
            IF cardinality(v_candidates) <> 1 THEN v_reserved := NULL; END IF;
        ELSIF cardinality(v_candidates) > 1 THEN
            v_status := 'ambiguous';
        ELSIF cardinality(v_candidates) = 1 THEN
            SELECT id INTO v_user FROM public.user_info
             WHERE id = v_candidates[1] AND organization = p_organization
               AND public.sign_in_email_dot_key_internal(email_readonly) = v_key;
            v_status := CASE WHEN v_user IS NULL THEN 'reserved' ELSE 'alias' END;
        END IF;
    END IF;

    IF v_status = 'absent' AND EXISTS (
        SELECT FROM unnest(p_pending) pending(email)
         WHERE pending.email = v_email OR (v_key IS NOT NULL AND
                public.sign_in_email_dot_key_internal(pending.email) = v_key)
    ) THEN
        v_status := 'reserved';
    END IF;
    SELECT email_readonly INTO v_stored_email FROM public.user_info WHERE id = v_user;
    RETURN jsonb_build_object(
        'status', v_status, 'userId', v_user, 'email', v_stored_email,
        'reservedAuthId', v_reserved, 'ruleEnabled', v_key IS NOT NULL, 'quotaEmail', coalesce(lower(btrim(v_stored_email)), v_key, v_email)
    );
END
$$;
REVOKE ALL ON FUNCTION public.lookup_sign_in_email_internal(bigint, text, text[]) FROM PUBLIC, anon, authenticated, service_role;

-- Legacy auto-import used the same known password for unrelated users.
-- An exact password login still uses GoTrue. A successful reset removes this
-- restriction without a new account flag or storing any submitted password.
CREATE OR REPLACE FUNCTION public.resolve_sign_in_password_target_internal(p_match jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog, public, extensions AS $$
DECLARE v_user uuid := (p_match->>'userId')::uuid;
BEGIN
    IF p_match->>'status' = 'alias' AND EXISTS (
        SELECT FROM auth.users WHERE id = v_user
          AND CASE WHEN left(encrypted_password, 7) = '$2a$06$'
            THEN encrypted_password = extensions.crypt('1', encrypted_password)
            ELSE false END
    ) THEN
        RETURN NULL;
    END IF;
    RETURN public.resolve_existing_user_session_v1(v_user);
END
$$;
REVOKE ALL ON FUNCTION public.resolve_sign_in_password_target_internal(jsonb) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.resolve_password_sign_in_alias_v1(p_organization bigint, p_email text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE v_match jsonb;
BEGIN
    PERFORM public.require_service_role();
    v_match := public.lookup_sign_in_email_internal(p_organization, p_email);
    IF v_match->>'status' = 'alias' THEN
        RETURN public.resolve_sign_in_password_target_internal(v_match);
    END IF;
    RETURN NULL;
END
$$;
REVOKE ALL ON FUNCTION public.resolve_password_sign_in_alias_v1(bigint, text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.resolve_password_sign_in_alias_v1(bigint, text) TO service_role;

CREATE OR REPLACE FUNCTION public.resolve_password_reset_account_v1(p_organization bigint, p_email text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE v_match jsonb; v_target jsonb;
BEGIN
    PERFORM public.require_service_role();
    v_match := public.lookup_sign_in_email_internal(p_organization, p_email);
    v_target := public.resolve_existing_user_session_v1((v_match->>'userId')::uuid);
    RETURN jsonb_build_object('userId', v_target->'userId', 'email', v_match->'email',
                              'quotaEmail', v_match->'quotaEmail');
END
$$;
REVOKE ALL ON FUNCTION public.resolve_password_reset_account_v1(bigint, text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.resolve_password_reset_account_v1(bigint, text) TO service_role;

-- SOURCE: users/allocate_user_sign_in_email.sql
CREATE OR REPLACE FUNCTION public.allocate_user_sign_in_email(
    p_organization bigint,
    p_delivery_email text,
    p_pending text[]
)
RETURNS text
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
    v_delivery_email text := lower(btrim(p_delivery_email));
    v_local_part text;
    v_domain_part text;
    v_candidate text;
    v_suffix integer := 0;
BEGIN
    IF v_delivery_email IS NULL OR v_delivery_email = ''
       OR position('@' IN v_delivery_email) <= 1 THEN
        RAISE EXCEPTION 'INVALID_DELIVERY_EMAIL';
    END IF;

    PERFORM pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            'user-sign-in-email:' || p_organization::text, 0
        )
    );

    v_local_part := split_part(v_delivery_email, '@', 1);
    v_domain_part := substring(v_delivery_email FROM position('@' IN v_delivery_email) + 1);

    LOOP
        v_candidate := CASE WHEN v_suffix = 0 THEN v_delivery_email
            ELSE v_local_part || '+' || v_suffix::text || '@' || v_domain_part END;
        EXIT WHEN public.lookup_sign_in_email_internal(p_organization, v_candidate,p_pending)->>'status' = 'absent';
        IF octet_length(p_organization::text || '+' || v_candidate) > 254 THEN
            RAISE EXCEPTION 'INVALID_USER_EMAIL';
        END IF;
        v_suffix := v_suffix + 1;
    END LOOP;

    RETURN v_candidate;
END;
$$;

REVOKE ALL ON FUNCTION public.allocate_user_sign_in_email(bigint,text,text[]) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.allocate_user_sign_in_email(p_organization bigint,p_delivery_email text)
RETURNS text LANGUAGE sql SET search_path = public, extensions AS $$
    SELECT public.allocate_user_sign_in_email(p_organization,p_delivery_email,'{}');
$$;

REVOKE ALL ON FUNCTION public.allocate_user_sign_in_email(bigint, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.allocate_user_sign_in_email(bigint, text) FROM anon;
REVOKE ALL ON FUNCTION public.allocate_user_sign_in_email(bigint, text) FROM authenticated;
REVOKE ALL ON FUNCTION public.allocate_user_sign_in_email(bigint, text) FROM service_role;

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

    RETURN usr;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_user_in_organization_with_data_pure(
    org bigint,
    email text,
    password text,
    data jsonb
)
RETURNS uuid
LANGUAGE sql
SET search_path = public, extensions
AS $$
    SELECT public.create_user_in_organization_with_data_pure(
        org, email, email, password, data
    );
$$;

-- SOURCE: users/create_user_from_registration.sql
CREATE OR REPLACE FUNCTION public.create_user_from_registration(
    org bigint,
    email text,
    password text,
    data jsonb,
    unit_title text DEFAULT 'Moje akce'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    is_registration_enabled BOOLEAN;
    new_user_id uuid;
    v_new_unit_id bigint;
BEGIN
    -- Retrieve IS_REGISTRATION_ENABLED value from organizations.data JSON
    SELECT (organizations.data->>'IS_REGISTRATION_ENABLED')::boolean
      INTO is_registration_enabled
    FROM organizations
    WHERE id = org;

    -- Public registration policy is independent of any caller's manager roles.
    IF is_registration_enabled IS DISTINCT FROM true THEN
        RETURN jsonb_build_object('code', 403, 'error', 'Registration is disabled for this organization');
    END IF;

    -- Call the PURE function to create the user
    BEGIN
        new_user_id := public.create_user_in_organization_with_data_pure(org, email, password, data);
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM <> 'SIGN_IN_EMAIL_ALREADY_EXISTS' THEN RAISE; END IF;
        RETURN jsonb_build_object('code', 409, 'email', lower(btrim(email)));
    END;

    PERFORM public.initialize_registration_unit_v1(new_user_id, org, email, unit_title);

    RETURN jsonb_build_object('code', 200, 'id', new_user_id);
END;
$$;

-- SOURCE: users/sign_in_codes.sql
CREATE OR REPLACE FUNCTION public.consume_sign_in_code_v1(p_email text,p_organization bigint,p_code text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_code public.sign_in_codes; v_user uuid; v_email text;
BEGIN
 PERFORM public.require_service_role();
 IF p_code IS NULL OR p_code !~ '^[0-9]{6}$' THEN RETURN NULL; END IF;
 v_user := (public.lookup_sign_in_email_internal(p_organization,p_email)->>'userId')::uuid;
 v_email := public.resolve_existing_user_session_v1(v_user)->>'authEmail';
 IF v_email IS NULL THEN RETURN NULL; END IF;
 SELECT * INTO v_code FROM public.sign_in_codes WHERE user_id=v_user FOR UPDATE;
 IF NOT FOUND OR v_code.expires_at<=now() OR v_code.consumed_at IS NOT NULL OR v_code.attempts>=5 THEN RETURN NULL; END IF;
 -- Return rather than raise: failed attempts must commit.
 UPDATE public.sign_in_codes SET attempts=attempts+1 WHERE user_id=v_user;
 IF extensions.crypt(p_code,v_code.code_hash) IS DISTINCT FROM v_code.code_hash THEN RETURN NULL; END IF;
 UPDATE public.sign_in_codes SET consumed_at=now() WHERE user_id=v_user;
 RETURN jsonb_build_object('userId',v_user,'authEmail',v_email);
END $$;

-- SOURCE: users/google_auth.sql
CREATE OR REPLACE FUNCTION public.google_auth_resolve_account_v1(p_organization bigint,p_raw_email text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_match jsonb; v_quota text;
BEGIN
  PERFORM public.require_service_role();
  v_match := public.lookup_sign_in_email_internal(p_organization,p_raw_email);
  v_quota := 'proof:' || p_organization::text || ':' || (v_match->>'quotaEmail');
  IF NOT public.consume_auth_abuse_v1('google.proof',encode(extensions.digest(v_quota,'sha256'),'hex')) THEN
    RAISE EXCEPTION 'rate_limited';
  END IF;
  RETURN public.resolve_sign_in_password_target_internal(v_match);
END $$;

CREATE OR REPLACE FUNCTION public.google_auth_transition_v1(p_operation text,p_attempt uuid,p_secret_hash text,p_payload jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE a public.external_login_attempts%rowtype; c public.external_login_clients%rowtype;
  v_user uuid; v_existing uuid; v_target jsonb; v_status text; v_signup boolean;
BEGIN
  PERFORM public.require_service_role();
  IF p_operation='start' THEN
    SELECT * INTO c FROM public.external_login_clients WHERE client_id=p_payload->>'clientId' AND enabled;
    IF c.client_id IS NULL OR c.organization IS DISTINCT FROM (p_payload->>'organization')::bigint
      OR c.origin IS DISTINCT FROM p_payload->>'origin' THEN RAISE EXCEPTION 'provider_unavailable'; END IF;
    INSERT INTO public.external_login_attempts(id,client_id,organization,intent,status,challenge,state_hash,nonce_hash,bootstrap_hash,verifier_encrypted)
    VALUES(p_attempt,c.client_id,c.organization,coalesce(p_payload->>'intent','login'),'created',p_payload->>'challenge',p_payload->>'stateHash',p_payload->>'nonceHash',p_secret_hash,p_payload->>'verifierEncrypted') RETURNING * INTO a;
    RETURN to_jsonb(a)||jsonb_build_object('redirectUri',c.redirect_uri,'origin',c.origin);
  END IF;
  SELECT * INTO a FROM public.external_login_attempts WHERE id=p_attempt FOR UPDATE;
  IF a.id IS NULL OR a.expires_at<=clock_timestamp() THEN RAISE EXCEPTION 'attempt_expired'; END IF;
  SELECT * INTO c FROM public.external_login_clients WHERE client_id=a.client_id AND enabled;
  IF c.client_id IS NULL THEN RAISE EXCEPTION 'provider_unavailable'; END IF;
  IF p_operation='bootstrap' THEN
    IF a.status<>'created' OR a.bootstrap_hash IS DISTINCT FROM p_secret_hash THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
    UPDATE public.external_login_attempts SET status='bootstrapped',bootstrap_hash=NULL,browser_hash=p_payload->>'browserHash' WHERE id=a.id RETURNING * INTO a;
  ELSIF p_operation='provider' THEN
    IF a.status<>'bootstrapped' OR a.state_hash IS DISTINCT FROM p_secret_hash
       OR a.browser_hash IS DISTINCT FROM p_payload->>'browserHash' THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
    IF p_payload->>'issuer' <> 'https://accounts.google.com' OR coalesce(p_payload->>'subject','')='' THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
    UPDATE public.external_login_attempts SET status='provider_verified',issuer=p_payload->>'issuer',subject=p_payload->>'subject',
      email=lower(btrim(p_payload->>'email')),proposed_name=p_payload->>'name',mailbox_verified=(p_payload->>'mailboxVerified')::boolean,
      handoff_hash=p_payload->>'handoffHash',handoff_expires_at=clock_timestamp()+interval '60 seconds',verifier_encrypted=NULL
    WHERE id=a.id RETURNING * INTO a;
  ELSIF p_operation='claim' THEN
    IF a.status<>'provider_verified' OR a.handoff_hash IS DISTINCT FROM p_secret_hash
      OR a.handoff_expires_at<=clock_timestamp() OR a.challenge IS DISTINCT FROM p_payload->>'challenge' THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
    SELECT user_id INTO v_user FROM public.external_login_identities WHERE organization=a.organization AND issuer=a.issuer AND subject=a.subject;
    IF v_user IS NOT NULL THEN
      IF public.resolve_existing_user_session_v1(v_user) IS NULL THEN RAISE EXCEPTION 'account_identity_inconsistent'; END IF;
      v_status := CASE WHEN a.intent='unlink' OR (public.resolve_existing_user_session_v1(v_user)->>'requiresMfa')::boolean IS TRUE THEN 'awaiting_account_proof' ELSE 'ready' END;
    ELSE
      IF a.intent='unlink' THEN RAISE EXCEPTION 'account_proof_failed'; END IF;
      SELECT (data->>'IS_REGISTRATION_ENABLED')::boolean IS TRUE INTO v_signup FROM public.organizations WHERE id=a.organization;
      IF public.lookup_sign_in_email_internal(a.organization,a.email)->>'status' <> 'absent' OR v_signup IS DISTINCT FROM true THEN v_status := 'awaiting_account_proof';
      ELSE v_status := 'awaiting_profile'; END IF;
    END IF;
    UPDATE public.external_login_attempts SET status=v_status,target_user=v_user,handoff_hash=NULL,continuation_hash=p_payload->>'continuationHash'
    WHERE id=a.id RETURNING * INTO a;
  ELSE
    IF a.continuation_hash IS DISTINCT FROM p_secret_hash OR a.challenge IS DISTINCT FROM p_payload->>'challenge' THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
    IF p_operation='mfa_begin' THEN
      IF a.status NOT IN ('awaiting_account_proof','awaiting_profile') THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      v_user := (p_payload->>'provenUser')::uuid;
      v_target := public.resolve_existing_user_session_v1(v_user);
      IF v_target IS NULL OR (v_target->>'organization')::bigint<>a.organization
        OR (a.target_user IS NOT NULL AND a.target_user<>v_user) THEN RAISE EXCEPTION 'account_proof_failed'; END IF;
      UPDATE public.external_login_attempts SET status='awaiting_mfa',mfa_user=v_user,
        mfa_session_encrypted=p_payload->>'sessionEncrypted',continuation_hash=p_payload->>'continuationHash' WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='mfa_proven' THEN
      IF a.status<>'awaiting_mfa' OR a.mfa_user IS DISTINCT FROM (p_payload->>'provenUser')::uuid THEN RAISE EXCEPTION 'account_proof_failed'; END IF;
      UPDATE public.external_login_attempts SET status='awaiting_account_proof',mfa_session_encrypted=NULL WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='mailbox_send' THEN
      IF a.status<>'awaiting_profile' OR a.mailbox_verified OR a.mailbox_hash IS NOT NULL THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      UPDATE public.external_login_attempts SET mailbox_hash=p_payload->>'mailboxHash' WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='mailbox_verify' THEN
      IF a.status<>'awaiting_profile' OR a.mailbox_tries>=5 THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      UPDATE public.external_login_attempts SET mailbox_tries=mailbox_tries+1,mailbox_verified=(mailbox_hash IS NOT NULL AND mailbox_hash=p_payload->>'mailboxHash'),
        continuation_hash=p_payload->>'continuationHash' WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='unlink' THEN
      IF a.intent<>'unlink' OR a.status<>'awaiting_account_proof' OR a.target_user IS DISTINCT FROM (p_payload->>'provenUser')::uuid
        OR public.resolve_existing_user_session_v1(a.target_user) IS NULL THEN RAISE EXCEPTION 'account_proof_failed'; END IF;
      DELETE FROM public.external_login_identities WHERE organization=a.organization AND user_id=a.target_user AND issuer=a.issuer AND subject=a.subject;
      IF NOT FOUND THEN RAISE EXCEPTION 'identity_already_linked'; END IF;
      DELETE FROM public.external_login_attempts WHERE id<>a.id AND organization=a.organization AND (target_user=a.target_user OR (issuer=a.issuer AND subject=a.subject));
      UPDATE public.external_login_attempts SET status='consumed',continuation_hash=NULL WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation IN ('link','register') THEN
      IF a.intent<>'login' THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      IF a.status NOT IN ('awaiting_account_proof','awaiting_profile') THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('user-sign-in-email:'||a.organization::text,0));
      IF p_operation='link' THEN
        v_user := (p_payload->>'provenUser')::uuid;
        v_target := public.resolve_existing_user_session_v1(v_user);
        IF v_target IS NULL OR (v_target->>'organization')::bigint<>a.organization OR (a.target_user IS NOT NULL AND a.target_user<>v_user) THEN RAISE EXCEPTION 'account_proof_failed'; END IF;
      ELSE
        SELECT (data->>'IS_REGISTRATION_ENABLED')::boolean IS TRUE INTO v_signup FROM public.organizations WHERE id=a.organization FOR SHARE;
        IF v_signup IS DISTINCT FROM true THEN RAISE EXCEPTION 'registration_disabled'; END IF;
        IF NOT a.mailbox_verified THEN RAISE EXCEPTION 'mailbox_proof_required'; END IF;
        IF public.lookup_sign_in_email_internal(a.organization,a.email)->>'status' <> 'absent' THEN
          UPDATE public.external_login_attempts SET status='awaiting_account_proof',continuation_hash=p_payload->>'continuationHash' WHERE id=a.id RETURNING * INTO a;
          RETURN to_jsonb(a)||jsonb_build_object('redirectUri',c.redirect_uri,'origin',c.origin);
        END IF;
        IF coalesce(p_payload#>>'{profile,name}','')='' OR coalesce(p_payload#>>'{profile,surname}','')=''
          OR p_payload->>'consent' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'profile_required'; END IF;
        v_user := public.create_user_in_organization_with_data_pure(a.organization,a.email,p_payload->>'password',p_payload->'profile');
        PERFORM public.initialize_registration_unit_v1(v_user,a.organization,a.email,coalesce(nullif(p_payload->>'unitTitle',''),'Moje akce'));
      END IF;
      SELECT user_id INTO v_existing FROM public.external_login_identities WHERE organization=a.organization AND issuer=a.issuer AND subject=a.subject;
      IF v_existing IS NOT NULL AND v_existing<>v_user THEN RAISE EXCEPTION 'identity_already_linked'; END IF;
      IF EXISTS(SELECT 1 FROM public.external_login_identities WHERE organization=a.organization AND user_id=v_user AND subject<>a.subject) THEN RAISE EXCEPTION 'identity_already_linked'; END IF;
      INSERT INTO public.external_login_identities(organization,user_id,issuer,subject) VALUES(a.organization,v_user,a.issuer,a.subject)
        ON CONFLICT(organization,provider,issuer,subject) DO NOTHING;
      UPDATE public.external_login_attempts SET status='ready',target_user=v_user,continuation_hash=p_payload->>'continuationHash' WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='issue' THEN
      IF a.status<>'ready' OR NOT EXISTS(SELECT 1 FROM public.external_login_identities WHERE organization=a.organization AND user_id=a.target_user AND issuer=a.issuer AND subject=a.subject)
        THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      UPDATE public.external_login_attempts SET status='issuing' WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='finish' THEN
      IF a.status<>'issuing' OR NOT EXISTS(SELECT 1 FROM public.external_login_identities WHERE organization=a.organization AND user_id=a.target_user AND issuer=a.issuer AND subject=a.subject)
        OR public.resolve_existing_user_session_v1(a.target_user) IS NULL THEN RAISE EXCEPTION 'account_identity_inconsistent'; END IF;
      UPDATE public.external_login_attempts SET status='consumed',continuation_hash=NULL,mailbox_hash=NULL,browser_hash=NULL WHERE id=a.id RETURNING * INTO a;
    ELSE RAISE EXCEPTION 'invalid_operation'; END IF;
  END IF;
  RETURN to_jsonb(a)||jsonb_build_object('redirectUri',c.redirect_uri,'origin',c.origin);
END $$;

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

-- SOURCE: groups/adjacent_group_lifecycle.sql
-- Adjacent lifecycle owners: only group lock/version seam corrections.
CREATE OR REPLACE FUNCTION public.import_profiles_client_sync_v1(p_occasion bigint, p_command_id uuid, p_rows jsonb, p_delete_user_ids jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO public, extensions
AS $function$
DECLARE v_actor uuid:=auth.uid(); v_begin jsonb; v_hash text; v_unit bigint;
  v_result jsonb; v_before_users uuid[]; v_after_users uuid[]; v_current_users uuid[];
  v_event_ids bigint[]; v_group_ids bigint[]; v_private_impacts jsonb;
  v_publishable boolean; v_actor_replacements jsonb:='[]'::jsonb; v_before_state jsonb; v_after_state jsonb; v_old_impacts jsonb;
BEGIN
  PERFORM public.lock_people_scope_internal_v1(p_occasion);
  SELECT o.unit,NOT o.is_hidden INTO v_unit,v_publishable
    FROM public.occasions o WHERE o.id=p_occasion;
  IF v_actor IS NULL OR NOT public.get_can_manage_occasion_users(p_occasion) THEN
    RAISE insufficient_privilege USING MESSAGE='profile import permission required'; END IF;
  IF p_rows IS NULL OR jsonb_typeof(p_rows)<>'array'
    OR p_delete_user_ids IS NULL OR jsonb_typeof(p_delete_user_ids)<>'array'
    OR jsonb_array_length(p_rows)>10000 OR jsonb_array_length(p_delete_user_ids)>10000
    OR octet_length(p_rows::text)+octet_length(p_delete_user_ids::text)>8388608 THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid profile import'; END IF;
  v_hash:=encode(extensions.digest(convert_to(jsonb_build_object('occasion',p_occasion,
    'rows',p_rows,'deleteUserIds',p_delete_user_ids)::text,'UTF8'),'sha256'),'hex');
  PERFORM 1 FROM public.user_info ui WHERE ui.id=ANY(ARRAY(
    SELECT (r->>'user_id')::uuid FROM jsonb_array_elements(p_rows) r
    WHERE nullif(r->>'user_id','') IS NOT NULL))
    OR lower(btrim(ui.email_readonly))=ANY(ARRAY(
      SELECT lower(btrim(r#>>'{data,email}')) FROM jsonb_array_elements(p_rows) r))
    ORDER BY ui.id FOR UPDATE;
  v_begin:=public.begin_client_mutation_v1(p_command_id,'profile.users.import',
    p_occasion,v_actor,v_hash);
  PERFORM public.lock_activity_aggregate_internal_v1(p_occasion);
  IF NOT public.get_can_manage_occasion_users(p_occasion) THEN RAISE insufficient_privilege USING MESSAGE='profile import permission required'; END IF;
  IF v_begin->>'disposition'='replay' THEN RETURN v_begin->'response'; END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(p_occasion);
  PERFORM 1 FROM public.user_group_info g WHERE g.occasion=p_occasion
    ORDER BY g.id FOR UPDATE;
  v_before_state:=public.profile_group_import_state_internal_v1(p_occasion);
  SELECT COALESCE(array_agg(ou."user"),'{}'::uuid[]) INTO v_before_users
    FROM public.occasion_users ou WHERE ou.occasion=p_occasion;
  SELECT COALESCE(array_agg(DISTINCT e.id),'{}'::bigint[]) INTO v_event_ids
    FROM public.events e LEFT JOIN public.event_users eu ON eu.event=e.id
    LEFT JOIN public.event_users_saved es ON es.event=e.id
    WHERE e.occasion=p_occasion AND (eu."user"=ANY(ARRAY(SELECT value::uuid
      FROM jsonb_array_elements_text(p_delete_user_ids))) OR
      es."user"=ANY(ARRAY(SELECT value::uuid
      FROM jsonb_array_elements_text(p_delete_user_ids))));
  SELECT COALESCE(array_agg(DISTINCT ug."group"),'{}'::bigint[]) INTO v_group_ids
    FROM public.user_groups ug JOIN public.user_group_info g ON g.id=ug."group"
    JOIN public.user_info ui ON ui.id=ug."user"
    WHERE g.occasion=p_occasion AND (ug."user"=ANY(ARRAY(SELECT value::uuid
      FROM jsonb_array_elements_text(p_delete_user_ids))) OR ug."user"=ANY(
      COALESCE((SELECT array_agg((row->>'user_id')::uuid)
        FROM jsonb_array_elements(p_rows) row
        WHERE NULLIF(row->>'user_id','') IS NOT NULL),'{}'::uuid[])) OR
      lower(btrim(ui.email_readonly))=ANY(COALESCE((SELECT array_agg(
        lower(btrim(row#>>'{data,email}'))) FROM jsonb_array_elements(p_rows) row),
        '{}'::text[])));
  v_old_impacts:=public.group_profile_impacts_internal_v1(p_occasion,ARRAY(
    SELECT DISTINCT id FROM (
      SELECT value::uuid id FROM jsonb_array_elements_text(p_delete_user_ids)
      UNION SELECT ug."user" FROM public.user_groups ug WHERE ug."group"=ANY(v_group_ids)
      UNION SELECT ou."user" FROM public.occasion_users ou JOIN public.user_info ui ON ui.id=ou."user" WHERE ou.occasion=p_occasion AND (ou."user"=ANY(ARRAY(SELECT (row->>'user_id')::uuid FROM jsonb_array_elements(p_rows) row WHERE NULLIF(row->>'user_id','') IS NOT NULL)) OR lower(btrim(ui.email_readonly))=ANY(ARRAY(SELECT lower(btrim(row#>>'{data,email}')) FROM jsonb_array_elements(p_rows) row)))
    ) impacted));
  BEGIN
    v_private_impacts:=public.remove_user_activity_internal_v1(p_occasion,ARRAY(SELECT value::uuid FROM jsonb_array_elements_text(p_delete_user_ids)));
    v_result:=public.import_occasion_users_from_csv_internal_v1(p_occasion,p_rows,p_delete_user_ids);
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'ACCOUNT_EMAIL_ALREADY_EXISTS' THEN RAISE; END IF;
    RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,
      jsonb_build_object('reasonCode','account_email_already_exists'));
  END;
  IF COALESCE((v_result->>'code')::integer,500)<>200 THEN
    RAISE data_exception USING MESSAGE=COALESCE(v_result->>'message','profile import failed');
  END IF;
  v_after_state:=public.profile_group_import_state_internal_v1(p_occasion);
  IF v_before_state=v_after_state THEN RETURN public.complete_client_mutation_outcome_v1(p_command_id,'unchanged',200,v_result); END IF;
  SELECT COALESCE(array_agg(ou."user"),'{}'::uuid[]) INTO v_after_users
    FROM public.occasion_users ou WHERE ou.occasion=p_occasion;
  SELECT COALESCE(array_agg(DISTINCT ou."user" ORDER BY ou."user"),'{}'::uuid[])
    INTO v_current_users FROM public.occasion_users ou
    JOIN public.user_info ui ON ui.id=ou."user"
    WHERE ou.occasion=p_occasion AND (ou."user"=ANY(COALESCE((SELECT array_agg(
      (row->>'user_id')::uuid) FROM jsonb_array_elements(p_rows) row
      WHERE NULLIF(row->>'user_id','') IS NOT NULL),'{}'::uuid[])) OR
      lower(btrim(COALESCE(ui.email_readonly,ou.data->>'email')))=ANY(COALESCE((
        SELECT array_agg(lower(btrim(row#>>'{data,email}')))
        FROM jsonb_array_elements(p_rows) row),'{}'::text[])) OR
      NOT ou."user"=ANY(v_before_users));
  SELECT ARRAY(SELECT DISTINCT id FROM unnest(v_group_ids||COALESCE((
    SELECT array_agg(DISTINCT ug."group") FROM public.user_groups ug
    JOIN public.user_group_info g ON g.id=ug."group"
    WHERE g.occasion=p_occasion AND ug."user"=ANY(v_current_users)),
    '{}'::bigint[])) id ORDER BY id) INTO v_group_ids;
  SELECT ARRAY(SELECT DISTINCT id FROM unnest(v_current_users||COALESCE((
    SELECT array_agg(DISTINCT ug."user") FROM public.user_groups ug
    WHERE ug."group"=ANY(v_group_ids)),'{}'::uuid[])) id
    JOIN public.occasion_users ou ON ou.occasion=p_occasion AND ou."user"=id
    ORDER BY id) INTO v_current_users;
  INSERT INTO public.client_aggregate_versions
    (aggregate_type,scope_type,scope_id,aggregate_id,version)
  SELECT 'occasion_user','occasion',p_occasion,id::text,1
    FROM unnest(v_current_users) id
  ON CONFLICT (aggregate_type,scope_type,scope_id,aggregate_id) DO UPDATE
    SET version=public.client_aggregate_versions.version+1,
      updated_at=clock_timestamp();
  INSERT INTO public.client_aggregate_versions
    (aggregate_type,scope_type,scope_id,aggregate_id,version)
  SELECT 'user_group','occasion',p_occasion,key,1 FROM jsonb_each(v_after_state->'groups') WHERE value IS DISTINCT FROM v_before_state->'groups'->key
  ON CONFLICT (aggregate_type,scope_type,scope_id,aggregate_id) DO UPDATE
    SET version=public.client_aggregate_versions.version+1,
      updated_at=clock_timestamp();
  DELETE FROM public.client_aggregate_versions v WHERE v.aggregate_type='occasion_user'
    AND v.scope_type='occasion' AND v.scope_id=p_occasion
    AND v.aggregate_id=ANY(ARRAY(SELECT value FROM jsonb_array_elements_text(
      p_delete_user_ids)));
  v_private_impacts:=v_private_impacts||v_old_impacts||public.group_profile_impacts_internal_v1(p_occasion,v_current_users);
  SELECT COALESCE(jsonb_agg(x ORDER BY x->>'component',x->>'userId'),'[]') INTO v_private_impacts FROM (SELECT DISTINCT value x FROM jsonb_array_elements(v_private_impacts) WHERE EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=p_occasion AND "user"=(value->>'userId')::uuid)) current_impacts;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(v_private_impacts) x WHERE x->>'component'='private_profile' AND x->>'userId'=v_actor::text) THEN v_actor_replacements:=jsonb_build_array(
    jsonb_build_object('component','private_profile','userId',v_actor,
      'payload',public.get_private_profile_payload_v1(p_occasion,v_actor))); END IF;
  RETURN public.complete_client_mutation_applied_v1(p_command_id,p_occasion,
    'profile.users.import','profile',jsonb_build_array(jsonb_build_object(
      'entityType','occasion_user','entityId',NULL,'operation','import',
      'safeLabel','Profile CSV import','changedFields',jsonb_build_array('profiles','services','groups'))),
    CASE WHEN cardinality(v_event_ids)>0 AND v_publishable
      THEN ARRAY['live_public'] ELSE '{}'::text[] END,
    v_private_impacts,CASE WHEN cardinality(v_event_ids)>0 AND v_publishable
      THEN COALESCE((SELECT jsonb_agg(jsonb_build_object(
        'component','live_public','entityId',id)) FROM unnest(v_event_ids) id),'[]'::jsonb)
      ELSE '[]'::jsonb END,v_result,'{}','[]','user',NULL,v_actor_replacements);
END; $function$
;

-- SOURCE: users/import_users_from_tickets.sql
CREATE OR REPLACE FUNCTION public.import_ticket_profiles_internal_v1(p_occasion_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE
    ticket_record RECORD;
    v_global_before jsonb;
    order_data JSONB;
    user_email TEXT;
    v_sign_in_email TEXT;
    user_name TEXT;
    user_surname TEXT;
    user_sex TEXT;
    user_data JSONB;
    v_user_id UUID;
    v_organization_id BIGINT;
    field_element JSONB;
    field_key TEXT;

    field_info RECORD;
    field_value TEXT;
    v_text1 TEXT;
    v_text2 TEXT;
    v_birthDate TEXT;

    v_occasion_user_row public.occasion_users%ROWTYPE;
    new_email TEXT;

    -- Arrays to store results
    inserted_users JSONB[] := ARRAY[]::JSONB[];
    updated_users JSONB[] := ARRAY[]::JSONB[];
    deleted_users JSONB[] := ARRAY[]::JSONB[];

    storno_record RECORD;
    deleted_user_info RECORD;
    update_report_info RECORD;
    v_identity jsonb;
BEGIN
    -- 1. Get the organization_id from the occasion
    SELECT organization INTO v_organization_id FROM public.occasions WHERE id = p_occasion_id;

    IF v_organization_id IS NULL THEN
        RAISE EXCEPTION 'Occasion with id % not found or has no organization.', p_occasion_id;
    END IF;

    -- 2. Handle Storno (Canceled) Tickets
    FOR storno_record IN
        SELECT ou."user", ou.ticket
        FROM public.occasion_users ou
        JOIN eshop.tickets t ON ou.ticket = t.id
        WHERE ou.occasion = p_occasion_id
          AND ou.ticket IS NOT NULL
          AND t.state = 'storno'
    LOOP
        SELECT ui.email_readonly, ui.name, ui.surname
        INTO deleted_user_info
        FROM public.user_info ui
        WHERE ui.id = storno_record."user";

        PERFORM public.remove_occasion_user_domain_internal_v1(p_occasion_id, storno_record."user");

        deleted_users := array_append(deleted_users,
            jsonb_build_object(
                'email', deleted_user_info.email_readonly,
                'name', deleted_user_info.name,
                'surname', deleted_user_info.surname,
                'ticket_id', storno_record.ticket
            )
        );
    END LOOP;

    -- 3. IMPORT & SYNC LOGIC
    FOR ticket_record IN
        SELECT DISTINCT ON (t.id)
            t.id as ticket_id,
            o.data as order_data,
            ou."user" as existing_occasion_user_id
        FROM eshop.tickets t
        JOIN eshop.order_product_ticket opt ON t.id = opt.ticket
        JOIN eshop.orders o ON opt."order" = o.id
        LEFT JOIN public.occasion_users ou ON t.id = ou.ticket
        WHERE t.occasion = p_occasion_id
          AND t.state IN ('ordered', 'sent', 'used', 'paid')
          AND NOT EXISTS(SELECT 1 FROM eshop.ticket_batch_items i WHERE i.ticket_id=t.id)
        ORDER BY t.id, o.id DESC
    LOOP
        order_data := ticket_record.order_data;
        user_email := lower(trim(order_data->>'email'));
        user_name := order_data->>'name';
        user_surname := order_data->>'surname';
        user_sex := NULL;

        v_text1 := NULL;
        v_text2 := NULL;
        v_birthDate := NULL;

        -- Extract Form Fields (Generic loop, checking specifically for known titles)
        IF jsonb_typeof(order_data->'fields') = 'array' THEN
            FOR field_element IN SELECT * FROM jsonb_array_elements(order_data->'fields')
            LOOP
                field_key := (SELECT * FROM jsonb_object_keys(field_element));
                field_value := field_element->>field_key;

                SELECT ff.type, ff.title
                INTO field_info
                FROM public.form_fields ff
                WHERE ff.id = field_key::bigint;

                -- Basic mappings
                IF field_info.type = 'sex' THEN
                    user_sex := field_value;
                END IF;

--                -- Custom mappings (removed IF ID=36 check to make it generic for the feature)
--                CASE field_info.title
--                    WHEN 'Typ účastníka' THEN
--                        v_text1 := field_value;
--                    WHEN 'Přípravný tým' THEN
--                        v_text2 := field_value;
--                    WHEN 'Datum narození' THEN
--                        v_birthDate := field_value;
--                    ELSE
--                        -- Do nothing
--                END CASE;
            END LOOP;
        END IF;

        -- ========================================================
        -- CASE A: EXISTING OCCASION USER -> UPDATE BY ID
        -- ========================================================
        IF ticket_record.existing_occasion_user_id IS NOT NULL THEN
            DECLARE
                current_ou_data JSONB;
                update_payload JSONB := '{}'::jsonb;
                target_uuid UUID := ticket_record.existing_occasion_user_id; -- STRICT ID DEPENDENCY
            BEGIN
                SELECT ui.email_readonly
                  INTO v_sign_in_email
                  FROM public.user_info ui
                 WHERE ui.id = target_uuid;

                -- Get current occasion data
                SELECT data INTO current_ou_data
                FROM public.occasion_users
                WHERE "user" = target_uuid AND occasion = p_occasion_id;

                -- Build payload comparing Order Data vs Current DB Data
                IF v_sign_in_email IS NOT NULL AND COALESCE(current_ou_data->>'email', 'NULL_FLAG') != v_sign_in_email THEN
                    update_payload := update_payload || jsonb_build_object('email', v_sign_in_email);
                END IF;
                IF user_name IS NOT NULL AND COALESCE(current_ou_data->>'name', 'NULL_FLAG') != user_name THEN
                    update_payload := update_payload || jsonb_build_object('name', user_name);
                END IF;
                IF user_surname IS NOT NULL AND COALESCE(current_ou_data->>'surname', 'NULL_FLAG') != user_surname THEN
                    update_payload := update_payload || jsonb_build_object('surname', user_surname);
                END IF;
                IF user_sex IS NOT NULL AND COALESCE(current_ou_data->>'sex', 'NULL_FLAG') != user_sex THEN
                    update_payload := update_payload || jsonb_build_object('sex', user_sex);
                END IF;
                -- Custom fields
--                IF v_text1 IS NOT NULL AND COALESCE(current_ou_data->>'text1', 'NULL_FLAG') != v_text1 THEN
--                    update_payload := update_payload || jsonb_build_object('text1', v_text1);
--                END IF;
--                IF v_text2 IS NOT NULL AND COALESCE(current_ou_data->>'text2', 'NULL_FLAG') != v_text2 THEN
--                    update_payload := update_payload || jsonb_build_object('text2', v_text2);
--                END IF;
--                IF v_birthDate IS NOT NULL AND COALESCE(current_ou_data->>'birthDate', 'NULL_FLAG') != v_birthDate THEN
--                    update_payload := update_payload || jsonb_build_object('birthDate', v_birthDate);
--                END IF;

                -- Perform Updates if needed
                IF update_payload != '{}'::jsonb THEN
                    -- 1. Update Occasion Specific Data
                    UPDATE public.occasion_users
                    SET data = data || update_payload
                    WHERE "user" = target_uuid
                      AND occasion = p_occasion_id;

                    -- 2. Update Global User Info (Sync core fields)

                    SELECT to_jsonb(ui) INTO v_global_before FROM public.user_info ui WHERE id=target_uuid FOR UPDATE;
UPDATE public.user_info
                    SET
                        name = COALESCE(update_payload->>'name', name),
                        surname = COALESCE(update_payload->>'surname', surname),
                        sex = COALESCE(update_payload->>'sex', sex)
                    WHERE id = target_uuid;
                    PERFORM public.publish_user_profile_change_internal_v1(target_uuid,p_occasion_id,v_global_before);

                    -- Logging
                    SELECT ui.email_readonly, ui.name, ui.surname
                    INTO update_report_info
                    FROM public.user_info ui
                    WHERE ui.id = target_uuid;

                    updated_users := array_append(updated_users,
                        jsonb_build_object(
                            'id', target_uuid, -- Return ID for safety
                            'email', update_report_info.email_readonly,
                            'name', update_report_info.name,
                            'surname', update_report_info.surname,
                            'reason', 'data_sync',
                            'changes', update_payload
                        )
                    );
                END IF;
            END;

        -- ========================================================
        -- CASE B: NO LINKED USER -> CREATE OR LINK (FALLBACK TO EMAIL)
        -- ========================================================
        ELSE
            -- 1. Check if user exists globally by email
            PERFORM pg_catalog.pg_advisory_xact_lock(
                pg_catalog.hashtextextended('user-sign-in-email:' || v_organization_id::text, 0)
            );
            v_identity := public.lookup_sign_in_email_internal(v_organization_id,user_email);
            v_user_id := CASE WHEN v_identity->>'status' = 'exact'
                THEN (v_identity->>'userId')::uuid END;

            IF v_user_id IS NOT NULL THEN
                -- USER EXISTS GLOBALLY
                SELECT * INTO v_occasion_user_row
                FROM public.occasion_users
                WHERE "user" = v_user_id AND occasion = p_occasion_id;

                IF v_occasion_user_row."user" IS NOT NULL AND v_occasion_user_row.ticket IS NOT NULL THEN
                    -- User exists on occasion AND has a ticket -> DUPLICATE EMAIL Conflict
                    -- Create new user with +suffix
                    new_email := public.allocate_user_sign_in_email(
                        v_organization_id, user_email
                    );

                    user_data := jsonb_build_object('name', user_name, 'surname', user_surname, 'email', new_email, 'sex', user_sex);
--                    IF v_text1 IS NOT NULL THEN user_data := user_data || jsonb_build_object('text1', v_text1); END IF;
--                    IF v_text2 IS NOT NULL THEN user_data := user_data || jsonb_build_object('text2', v_text2); END IF;
--                    IF v_birthDate IS NOT NULL THEN user_data := user_data || jsonb_build_object('birthDate', v_birthDate); END IF;

                    v_user_id := create_user_in_organization_with_data_pure(
                        v_organization_id, new_email, user_email,
                        gen_random_uuid()::text, user_data
                    );
                    PERFORM public.add_user_to_occasion_internal_v1(p_occasion_id, v_user_id);
                    UPDATE public.occasion_users SET ticket = ticket_record.ticket_id WHERE "user" = v_user_id AND occasion = p_occasion_id;

                    inserted_users := array_append(inserted_users, jsonb_build_object('id', v_user_id, 'email', new_email, 'name', user_name, 'surname', user_surname));
                ELSE
                    -- LINK EXISTING USER (User exists, but no ticket on this occasion)

                    user_data := jsonb_build_object('name', user_name, 'surname', user_surname, 'email', user_email, 'sex', user_sex);
--                    IF v_text1 IS NOT NULL THEN user_data := user_data || jsonb_build_object('text1', v_text1); END IF;
--                    IF v_text2 IS NOT NULL THEN user_data := user_data || jsonb_build_object('text2', v_text2); END IF;
--                    IF v_birthDate IS NOT NULL THEN user_data := user_data || jsonb_build_object('birthDate', v_birthDate); END IF;

                    -- Update Global Info

                    SELECT to_jsonb(ui) INTO v_global_before FROM public.user_info ui WHERE id=v_user_id FOR UPDATE;
UPDATE public.user_info
                    SET
                        name = user_name,
                        surname = user_surname,
                        sex = user_sex,
                        data = COALESCE(user_info.data, '{}'::jsonb) || user_data
                    WHERE id = v_user_id;
                    PERFORM public.publish_user_profile_change_internal_v1(v_user_id,p_occasion_id,v_global_before);

                    IF v_occasion_user_row."user" IS NULL THEN
                        -- Link to occasion
                        PERFORM public.add_user_to_occasion_internal_v1(p_occasion_id, v_user_id);
                    END IF;

                    -- Update Occasion Data & Ticket
                    UPDATE public.occasion_users
                    SET
                        data = COALESCE(occasion_users.data, '{}'::jsonb) || user_data,
                        ticket = ticket_record.ticket_id
                    WHERE "user" = v_user_id AND occasion = p_occasion_id;

                    updated_users := array_append(updated_users, jsonb_build_object('id', v_user_id, 'email', user_email, 'name', user_name, 'surname', user_surname, 'reason', 'initial_import_link'));
                END IF;
            ELSE
                -- NEW USER CREATION
                new_email := public.allocate_user_sign_in_email(v_organization_id, user_email);
                user_data := jsonb_build_object('name', user_name, 'surname', user_surname, 'email', new_email, 'sex', user_sex);
--                IF v_text1 IS NOT NULL THEN user_data := user_data || jsonb_build_object('text1', v_text1); END IF;
--                IF v_text2 IS NOT NULL THEN user_data := user_data || jsonb_build_object('text2', v_text2); END IF;
--                IF v_birthDate IS NOT NULL THEN user_data := user_data || jsonb_build_object('birthDate', v_birthDate); END IF;

                v_user_id := create_user_in_organization_with_data_pure(
                    v_organization_id, new_email, user_email,
                    gen_random_uuid()::text, user_data
                );
                PERFORM public.add_user_to_occasion_internal_v1(p_occasion_id, v_user_id);
                UPDATE public.occasion_users SET ticket = ticket_record.ticket_id WHERE "user" = v_user_id AND occasion = p_occasion_id;

                inserted_users := array_append(inserted_users, jsonb_build_object('id', v_user_id, 'email', new_email, 'name', user_name, 'surname', user_surname));
            END IF;
        END IF;
    END LOOP;

    RETURN jsonb_build_object(
        'inserted', to_jsonb(inserted_users),
        'updated', to_jsonb(updated_users),
        'deleted', to_jsonb(deleted_users)
    );
END;
$function$
;

-- SOURCE: people/access_management.sql
CREATE OR REPLACE FUNCTION public.member_access_preview_internal_v1(p_request jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE scope text:=p_request#>>'{scope,type}'; target_id bigint:=(p_request#>>'{scope,id}')::bigint;
 un bigint; org bigint; oc bigint; usr uuid:=(p_request->>'userId')::uuid; mail text; member jsonb; ver bigint:=0;
 op text:=p_request->>'operation'; communication text:=coalesce(p_request->>'communication','none');
 identity_match jsonb; title text; destination text; conf jsonb; draft public.occasion_setup_drafts; existing_invitation public.access_invitations; roles jsonb:=coalesce(p_request->'roles','{}');
BEGIN
 IF NOT (public.can_manage_member_access(scope,target_id) OR communication='invite_to_accept' AND
  public.can_offer_member_access_as_actor_internal_v1(auth.uid(),scope,target_id,roles)) THEN RAISE insufficient_privilege USING MESSAGE='scope_denied'; END IF;
 IF op IS NULL OR op NOT IN ('save_member','send_invitation','save_member_and_invite') OR communication NOT IN
 ('none','participant_credentials','notify_existing_access','invite_to_accept') OR op='save_member' AND communication<>'none'
 OR communication='invite_to_accept' AND op<>'send_invitation'
 OR op='send_invitation' AND (p_request ? 'changes' OR p_request ? 'expectedVersion') THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid_intent'; END IF;
 IF scope='occasion' THEN
  SELECT unit,organization,id,o.title,'/'||o.link||'/admin' INTO un,org,oc,title,destination FROM public.occasions o WHERE id=target_id;
 ELSE
  SELECT id,organization,u.title,'/unit/'||id||'/edit' INTO un,org,title,destination FROM public.units u WHERE id=target_id;
 END IF;
 IF usr IS NOT NULL THEN
  SELECT lower(btrim(ui.email_readonly)) INTO mail FROM public.user_info ui WHERE ui.id=usr AND (ui.organization=org
   OR scope='occasion' AND EXISTS(SELECT 1 FROM public.occasion_users m WHERE m.occasion=oc AND m."user"=ui.id)
   OR scope='unit' AND EXISTS(SELECT 1 FROM public.unit_users m WHERE m.unit=un AND m."user"=ui.id));
  IF mail IS NULL THEN RAISE insufficient_privilege USING MESSAGE='wrong_identity'; END IF;
  IF p_request ? 'email' AND lower(btrim(p_request->>'email')) IS DISTINCT FROM mail THEN
   RAISE invalid_parameter_value USING MESSAGE='wrong_identity'; END IF;
 ELSE
  mail:=lower(btrim(coalesce(p_request->>'email',p_request#>>'{changes,data,email}',p_request#>>'{changes,email}')));
  IF mail IS NULL OR length(mail)>254 OR mail !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid_email'; END IF;
  identity_match:=public.lookup_sign_in_email_internal(org,mail);
  IF identity_match->>'status' NOT IN ('exact','absent') THEN
   RAISE invalid_parameter_value USING MESSAGE='wrong_identity'; END IF;
  usr:=(identity_match->>'userId')::uuid;
 END IF;
 IF scope='unit' THEN SELECT to_jsonb(m) INTO member FROM public.unit_users m WHERE unit=un AND "user"=usr;
 ELSE SELECT to_jsonb(m) INTO member FROM public.occasion_users m WHERE occasion=oc AND "user"=usr; END IF;
 SELECT coalesce(v.version,0) INTO ver FROM (SELECT 1) seed LEFT JOIN public.client_aggregate_versions v
 ON v.aggregate_type=CASE WHEN scope='unit' THEN 'unit_user' ELSE 'occasion_user' END
 AND v.scope_type=scope AND v.scope_id=target_id AND v.aggregate_id=usr::text;
 IF communication='participant_credentials' AND (scope<>'occasion' OR
   usr IS NOT NULL AND (NOT public.get_can_reset_user_password(usr) OR coalesce((member->>'is_manager')::boolean,false)
    OR coalesce((member->>'is_editor')::boolean,false) OR coalesce((member->>'is_editor_view')::boolean,false))) THEN
  RAISE insufficient_privilege USING MESSAGE='credential_operation_denied'; END IF;
 IF communication='notify_existing_access' AND (member IS NULL AND op='send_invitation') THEN
  RAISE invalid_parameter_value USING MESSAGE='membership_required'; END IF;
 IF p_request ? 'sourceDraft' THEN
  SELECT * INTO draft FROM public.occasion_setup_drafts WHERE id=(p_request->>'sourceDraft')::uuid;
  IF NOT FOUND OR draft.unit<>un OR draft.organization<>org OR (draft.data->>'finalizedOccasion')::bigint IS DISTINCT FROM oc
   OR draft.data->'sendTeamInvitations' IS DISTINCT FROM 'true'::jsonb
   OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements_text(draft.data->'teamInviteEmails') e WHERE lower(btrim(e))=mail) THEN
   RAISE invalid_parameter_value USING MESSAGE='setup_invitation_not_confirmed'; END IF;
  IF roles IS DISTINCT FROM jsonb_build_object('is_editor',public.occasion_setup_invitation_role(draft.data->'teamInviteRoles',mail)='editor','is_editor_view',true) THEN
   RAISE serialization_failure USING MESSAGE='version_conflict'; END IF;
 END IF;
 IF communication='invite_to_accept' THEN
  PERFORM public.validate_access_roles_internal_v1(scope,roles);
  IF NOT EXISTS(SELECT 1 FROM jsonb_each(roles) r WHERE r.value='true') THEN
   RAISE invalid_parameter_value USING MESSAGE='roles_required'; END IF;
 END IF;
 IF op='send_invitation' AND communication='none' THEN RAISE invalid_parameter_value USING MESSAGE='communication_required'; END IF;
 IF communication='invite_to_accept' AND p_request ? 'sourceDraft' THEN
  SELECT * INTO existing_invitation FROM public.access_invitations i WHERE i.draft=(p_request->>'sourceDraft')::uuid AND i.email=mail ORDER BY i.created_at LIMIT 1;
  IF FOUND THEN
   IF existing_invitation.revoked_at IS NOT NULL THEN RAISE invalid_parameter_value USING MESSAGE='invitation_revoked'; END IF;
   IF existing_invitation.expires_at<=now() THEN RAISE invalid_parameter_value USING MESSAGE='invitation_expired'; END IF;
   IF existing_invitation.offered_roles IS DISTINCT FROM roles THEN RAISE serialization_failure USING MESSAGE='version_conflict'; END IF;
  END IF;
 ELSIF communication='invite_to_accept' AND NOT p_request ? 'predecessor' AND EXISTS
  (SELECT 1 FROM public.access_invitations WHERE unit=un AND occasion IS NOT DISTINCT FROM oc AND email=mail AND revoked_at IS NULL AND accepted_at IS NULL AND expires_at>now()) THEN
  NULL;
 END IF;
 -- Server-derived template facts bind preparation to both identity and intended edit.
 SELECT data INTO conf FROM public.organizations WHERE id=org;
 RETURN jsonb_build_object('actor',auth.uid(),'scope',p_request->'scope','unit',un,'occasion',oc,'organization',org,
  'userId',usr,'email',mail,'recipient',CASE WHEN communication='invite_to_accept' OR usr IS NULL THEN mail ELSE public.get_user_delivery_email(usr) END,
  'member',member,'profile',coalesce(member->'data','{}'::jsonb)||coalesce(p_request#>'{changes,data}','{}'::jsonb),'version',ver,'roles',CASE WHEN communication='invite_to_accept' THEN roles ELSE coalesce(member,'{}')||coalesce(p_request->'changes','{}') END,'changes',p_request->'changes','title',title,'destination',destination,
  'operation',op,'communication',communication,
  'pendingInvitation',communication='invite_to_accept' AND NOT p_request ? 'sourceDraft' AND NOT p_request ? 'predecessor' AND EXISTS(SELECT 1 FROM public.access_invitations i WHERE i.unit=un AND i.occasion IS NOT DISTINCT FROM oc AND i.email=mail AND i.revoked_at IS NULL AND i.accepted_at IS NULL AND i.expires_at>now()),
  'existingInvitation',CASE WHEN existing_invitation.id IS NULL THEN NULL ELSE jsonb_build_object('invitationId',existing_invitation.id,'messageId',existing_invitation.message_id) END,'organizationData',jsonb_build_object('DEFAULT_URL',conf->>'DEFAULT_URL',
   'APP_NAME',conf->>'APP_NAME','DEFAULT_LANGUAGE',coalesce(conf->>'DEFAULT_LANGUAGE','en'),'PLATFORMS',conf->'PLATFORMS'));
END $$;

CREATE OR REPLACE FUNCTION public.manage_member_access(p_command_id uuid,p_request jsonb,p_preparation uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE preview jsonb; checked jsonb; prep public.access_email_preparations; receipt public.client_mutation_receipts;
 result jsonb; changed jsonb; invitation public.access_invitations; queued jsonb; usr uuid; scope text:=p_request#>>'{scope,type}';
 target_id bigint:=(p_request#>>'{scope,id}')::bigint; un bigint; oc bigint; org bigint; hash text; action text:=p_request->>'operation';
 comm text:=coalesce(p_request->>'communication','none'); predecessor public.access_invitations;
BEGIN
 p_request:=public.normalize_member_access_request_internal_v1(p_request);
 preview:=public.member_access_preview_internal_v1(p_request);
 un:=(preview->>'unit')::bigint; oc:=(preview->>'occasion')::bigint; org:=(preview->>'organization')::bigint;
 PERFORM public.lock_member_access_internal_v1(un);
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('user-sign-in-email:'||org::text,0));
 preview:=public.member_access_preview_internal_v1(p_request);
 hash:=encode(extensions.digest(p_request::text,'sha256'),'hex');
 INSERT INTO public.client_mutation_receipts(command_id,command_name,unit,occasion,actor_id,request_sha256)
 VALUES(p_command_id,'people.access.manage',CASE WHEN scope='unit' THEN un END,oc,auth.uid(),hash) ON CONFLICT DO NOTHING;
 SELECT * INTO STRICT receipt FROM public.client_mutation_receipts WHERE command_id=p_command_id FOR UPDATE;
 IF receipt.actor_id IS DISTINCT FROM auth.uid() OR receipt.command_name<>'people.access.manage' OR receipt.request_sha256<>hash
  OR receipt.unit IS DISTINCT FROM (CASE WHEN scope='unit' THEN un END) OR receipt.occasion IS DISTINCT FROM oc THEN
  RAISE invalid_parameter_value USING MESSAGE='command_payload_conflict'; END IF;
 IF receipt.status='completed' THEN RETURN receipt.response; END IF;
 IF preview->>'pendingInvitation'='true' THEN RAISE invalid_parameter_value USING MESSAGE='invitation_pending'; END IF;
 IF preview->'existingInvitation' IS DISTINCT FROM 'null'::jsonb AND preview ? 'existingInvitation' THEN
  result:=jsonb_build_object('status','unchanged','code',200,'data',jsonb_build_object('userId',preview->'userId',
   'access',jsonb_build_object('invitationId',preview#>'{existingInvitation,invitationId}','offered',true),
   'communication',jsonb_build_object('messageId',preview#>'{existingInvitation,messageId}','state','queued')),
   'mutation',jsonb_build_object('commandId',p_command_id,'receiptId',p_command_id,'commitId',NULL,'replayed',false,'occurredAt',clock_timestamp()),
   'sync',jsonb_build_object('replacements','[]'::jsonb));
  RETURN public.finish_client_mutation_v1(p_command_id,result,NULL);
 END IF;
 IF comm<>'none' THEN
  SELECT * INTO prep FROM public.access_email_preparations WHERE id=p_preparation AND actor=auth.uid()
   AND command_id=p_command_id AND intent_hash=hash AND expires_at>now() FOR UPDATE;
  IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='preparation_deferred'; END IF;
  IF prep.preview_hash IS DISTINCT FROM encode(extensions.digest(preview::text,'sha256'),'hex') THEN
   RAISE serialization_failure USING MESSAGE='version_conflict'; END IF;
 END IF;
 usr:=(preview->>'userId')::uuid;
 IF action IN ('save_member','save_member_and_invite') THEN
  -- Preserve the specialized profile/role writers and their own authorization.
  IF preview->'member' IS DISTINCT FROM 'null'::jsonb AND usr IS NOT NULL AND p_request->>'userId' IS NULL THEN
   changed:=jsonb_build_object('status','unchanged','code',200,'data',jsonb_build_object('userId',usr,'version',preview->'version','reasonCode','already_member'),
    'mutation',jsonb_build_object('commandId',p_command_id,'receiptId',p_command_id,'commitId',NULL,'replayed',false,'occurredAt',clock_timestamp()),'sync',jsonb_build_object('replacements','[]'::jsonb));
  ELSIF scope='unit' THEN
   changed:=public.save_unit_member_internal_v1(un,(p_request->>'userId')::uuid,extensions.gen_random_uuid(),
    (p_request->>'expectedVersion')::bigint,coalesce(p_request->'changes','{}')||jsonb_build_object('kind',coalesce(p_request#>>'{changes,kind}','editor')));
  ELSIF p_request->>'userId' IS NULL THEN
   changed:=public.create_occasion_member_internal_v1(oc,extensions.gen_random_uuid(),
    coalesce(p_request->'changes','{}')||jsonb_build_object('occasion',oc));
  ELSE
   changed:=public.save_profile_internal_v1(oc,usr,extensions.gen_random_uuid(),(p_request->>'expectedVersion')::bigint,
    coalesce(p_request->'changes','{}')||jsonb_build_object('occasion',oc,'user',usr));
  END IF;
  IF (changed->>'code')::int<>200 THEN
   IF comm<>'none' THEN RAISE serialization_failure USING MESSAGE='version_conflict'; END IF;
   changed:=jsonb_set(changed,'{data}',(coalesce(changed->'data','{}'::jsonb)-'message')||jsonb_build_object('reasonCode',CASE (changed->>'code')::int WHEN 403 THEN 'scope_denied' WHEN 409 THEN 'version_conflict' ELSE 'invalid_intent' END));
   changed:=jsonb_set(changed,'{mutation,commandId}',to_jsonb(p_command_id));
   changed:=jsonb_set(changed,'{mutation,receiptId}',to_jsonb(p_command_id));
   RETURN public.finish_client_mutation_v1(p_command_id,changed,NULL);
  END IF;
  usr:=coalesce((changed#>>'{data,userId}')::uuid,usr);
 END IF;
 IF p_request ? 'predecessor' THEN
  SELECT * INTO predecessor FROM public.access_invitations WHERE id=(p_request->>'predecessor')::uuid FOR UPDATE;
  IF NOT FOUND OR predecessor.unit<>un OR predecessor.occasion IS DISTINCT FROM oc OR predecessor.email<>preview->>'email' THEN
   RAISE invalid_parameter_value USING MESSAGE='wrong_identity'; END IF;
  IF EXISTS(SELECT 1 FROM public.email_messages WHERE message_id=predecessor.message_id AND workflow_state IN ('pending','preparing','sending','retry_wait','unknown')) THEN
   RAISE invalid_parameter_value USING MESSAGE='dispatch_unresolved'; END IF;
  UPDATE public.access_invitations SET revoked_at=coalesce(revoked_at,now()) WHERE id=predecessor.id;
 END IF;
 IF comm='notify_existing_access' AND NOT (CASE WHEN scope='unit' THEN EXISTS(SELECT 1 FROM public.unit_users WHERE unit=un AND "user"=usr) ELSE EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=oc AND "user"=usr) END) THEN
  RAISE invalid_parameter_value USING MESSAGE='membership_required'; END IF;
 IF comm='invite_to_accept' THEN
  IF prep.token_hash IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='invalid_preparation'; END IF;
  INSERT INTO public.access_invitations(draft,scope_type,occasion,unit,organization,email,role,offered_roles,token_hash,created_by,predecessor,recipient_user)
  VALUES((p_request->>'sourceDraft')::uuid,scope,oc,un,org,preview->>'email',
   CASE WHEN (preview#>>'{roles,is_editor}')::boolean THEN 'editor' ELSE 'read_only' END,
   preview->'roles',prep.token_hash,auth.uid(),predecessor.id,usr) RETURNING * INTO invitation;
  queued:=public.enqueue_email('custom',jsonb_build_object('organization',org,'occasion',oc,'unit',un),preview->>'email',
   jsonb_build_object('invitation_id',invitation.id,'content_hash',prep.prepared->>'p_content_hash'),
   'access:'||p_command_id,'TEAM_INVITATION',now(),invitation.expires_at);
  UPDATE public.access_invitations SET message_id=(queued->>'message_id')::uuid WHERE id=invitation.id;
 ELSIF comm='participant_credentials' THEN
  queued:=public.reset_password_and_enqueue_email(usr,CASE WHEN prep.credential IS NULL THEN NULL ELSE extensions.pgp_sym_decrypt(prep.credential,(SELECT encode(secret,'hex') FROM public.access_preparation_key WHERE singleton)) END,oc,prep.prepared->'p_sealed',
   prep.prepared->>'p_content_hash','access:'||p_command_id,now()+interval '10 minutes');
 ELSIF comm='notify_existing_access' THEN
  IF usr IS NULL OR NOT EXISTS(SELECT 1 FROM public.user_info WHERE id=usr) THEN
   RAISE invalid_parameter_value USING MESSAGE='membership_required'; END IF;
  queued:=public.enqueue_email('custom',jsonb_build_object('organization',org,'occasion',oc,'unit',un,'recipient_user',usr),
   public.get_user_delivery_email(usr),jsonb_build_object('content_hash',prep.prepared->>'p_content_hash','access_scope',scope),
   'access:'||p_command_id,'TEAM_ACCESS_NOTICE',now(),now()+interval '14 days');
 END IF;
 IF queued IS NOT NULL AND comm<>'participant_credentials' THEN
  UPDATE public.email_messages SET prepared=prep.prepared->'p_sealed',prepared_hash=encode(extensions.digest((prep.prepared->'p_sealed')::text,'sha256'),'hex'),
   prepared_at=now(),tracking_policy='disabled' WHERE message_id=(queued->>'message_id')::uuid;
  PERFORM public.admit_email_intent_v1((SELECT id FROM public.email_messages WHERE message_id=(queued->>'message_id')::uuid),true);
 END IF;
 result:=coalesce(changed,jsonb_build_object('status','applied','code',200,'data','{}'::jsonb,'mutation',jsonb_build_object(
  'commandId',p_command_id,'receiptId',p_command_id,'commitId',NULL,'replayed',false,'occurredAt',clock_timestamp()),'sync',jsonb_build_object('replacements','[]'::jsonb)));
 result:=jsonb_set(result,'{mutation,commandId}',to_jsonb(p_command_id));
 result:=jsonb_set(result,'{mutation,receiptId}',to_jsonb(p_command_id));
 result:=jsonb_set(result,'{data}',coalesce(result->'data','{}')||jsonb_build_object('userId',usr,
  'membership',jsonb_build_object('userId',usr,'exists',CASE WHEN scope='unit' THEN EXISTS(SELECT 1 FROM public.unit_users WHERE unit=un AND "user"=usr) ELSE EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=oc AND "user"=usr) END),
  'access',jsonb_build_object('invitationId',invitation.id,'offered',comm='invite_to_accept'),
  'communication',jsonb_build_object('messageId',queued->'message_id','state',CASE WHEN queued IS NULL THEN 'not_requested' ELSE 'queued' END)));
 DELETE FROM public.access_email_preparations WHERE id=prep.id;
 RETURN public.finish_client_mutation_v1(p_command_id,result,(changed#>>'{mutation,commitId}')::uuid);
END $$;

-- SOURCE: people/access_invitations.sql
CREATE OR REPLACE FUNCTION public.get_access_invitation(p_token text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE invitation public.access_invitations; result jsonb; identity_match jsonb;
BEGIN
 IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' THEN RETURN NULL; END IF;
 SELECT * INTO invitation FROM public.access_invitations WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex');
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF invitation.revoked_at IS NOT NULL THEN RETURN jsonb_build_object('reasonCode','invitation_revoked'); END IF;
 IF invitation.expires_at<=now() THEN RETURN jsonb_build_object('reasonCode','invitation_expired'); END IF;
 IF NOT public.access_invitation_valid_internal_v1(invitation) THEN RETURN NULL; END IF;
 IF invitation.recipient_user IS NULL THEN
  identity_match:=public.lookup_sign_in_email_internal(invitation.organization,invitation.email);
  IF identity_match->>'status' NOT IN ('exact','absent') THEN
   RETURN jsonb_build_object('reasonCode','invitation_revoked'); END IF;
 END IF;
 SELECT jsonb_build_object('email',invitation.email,'title',coalesce(o.title,u.title),'unitTitle',u.title,'organization',invitation.organization,
  'scope',jsonb_build_object('type',invitation.scope_type,'id',coalesce(invitation.occasion,invitation.unit)),
  'link',CASE WHEN invitation.scope_type='unit' THEN invitation.unit::text ELSE o.link END,
  'destination',CASE WHEN invitation.scope_type='unit' THEN '/unit/'||invitation.unit||'/edit' ELSE '/'||o.link||'/admin' END,
  'roles',invitation.offered_roles,'role',invitation.role,'accepted',invitation.accepted_at IS NOT NULL,
  'existingAccount',invitation.recipient_user IS NOT NULL OR coalesce(identity_match->>'status'='exact',false))
 INTO result FROM public.units u LEFT JOIN public.occasions o ON o.id=invitation.occasion WHERE u.id=invitation.unit;
 RETURN result;
END $$;

CREATE OR REPLACE FUNCTION public.accept_access_invitation(p_token text,p_password text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE invitation public.access_invitations; recipient uuid; fresh boolean:=false; roles jsonb; un bigint;
 identity_match jsonb; before_row jsonb; ver bigint; commit_row public.client_commits; projection jsonb;
BEGIN
 IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' THEN RAISE invalid_parameter_value USING MESSAGE='invalid_invitation'; END IF;
 SELECT unit INTO un FROM public.access_invitations WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex');
 IF un IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='invalid_invitation'; END IF;
 PERFORM public.lock_member_access_internal_v1(un);
 SELECT * INTO STRICT invitation FROM public.access_invitations WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex');
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('user-sign-in-email:'||invitation.organization::text,0));
 IF invitation.recipient_user IS NOT NULL THEN
  SELECT id INTO recipient FROM public.user_info WHERE id=invitation.recipient_user;
  IF recipient IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='invitation_revoked'; END IF;
 ELSE
  identity_match:=public.lookup_sign_in_email_internal(invitation.organization,invitation.email);
  IF identity_match->>'status' NOT IN ('exact','absent') THEN
   RAISE invalid_parameter_value USING MESSAGE='invitation_revoked'; END IF;
  recipient:=(identity_match->>'userId')::uuid;
 END IF;
 -- Legacy order/reception teardown owns its membership row before invalidating
 -- offers. Take that same row before the invitation row to avoid an inverted
 -- lock order while retaining the canonical unit/identity locks for creation.
 IF recipient IS NOT NULL THEN
  IF invitation.scope_type='unit' THEN
   PERFORM 1 FROM public.unit_users WHERE unit=un AND "user"=recipient FOR UPDATE;
  ELSE
   PERFORM 1 FROM public.occasion_users WHERE occasion=invitation.occasion AND "user"=recipient FOR UPDATE;
  END IF;
 END IF;
 SELECT * INTO STRICT invitation FROM public.access_invitations WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex') FOR UPDATE;
 IF invitation.revoked_at IS NOT NULL THEN RAISE invalid_parameter_value USING MESSAGE='invitation_revoked'; END IF;
 IF invitation.expires_at<=now() THEN RAISE invalid_parameter_value USING MESSAGE='invitation_expired'; END IF;
 IF NOT public.access_invitation_valid_internal_v1(invitation) THEN RAISE insufficient_privilege USING MESSAGE='scope_denied'; END IF;
 -- Fence live inviter authorization against concurrent revocation.
 PERFORM 1 FROM public.unit_users WHERE unit=un AND "user"=invitation.created_by FOR SHARE;
 PERFORM 1 FROM public.organization_users WHERE organization=invitation.organization AND "user"=invitation.created_by FOR SHARE;
 IF invitation.occasion IS NOT NULL THEN PERFORM 1 FROM public.occasion_users WHERE occasion=invitation.occasion AND "user"=invitation.created_by FOR SHARE; END IF;
 IF NOT public.access_invitation_valid_internal_v1(invitation) THEN RAISE insufficient_privilege USING MESSAGE='scope_denied'; END IF;
 IF invitation.recipient_user IS NOT NULL THEN
  SELECT id INTO recipient FROM public.user_info WHERE id=invitation.recipient_user;
  IF recipient IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='invitation_revoked'; END IF;
 ELSE
  identity_match:=public.lookup_sign_in_email_internal(invitation.organization,invitation.email);
  IF identity_match->>'status' NOT IN ('exact','absent') THEN
   RAISE invalid_parameter_value USING MESSAGE='invitation_revoked'; END IF;
  recipient:=(identity_match->>'userId')::uuid;
 END IF;
 IF invitation.accepted_at IS NOT NULL THEN
  IF auth.uid() IS DISTINCT FROM invitation.accepted_by THEN RAISE insufficient_privilege USING MESSAGE='wrong_identity'; END IF;
  RETURN public.get_access_invitation(p_token)||jsonb_build_object('accepted',true,'newAccount',false);
 END IF;
 IF recipient IS NOT NULL THEN
  IF auth.uid() IS DISTINCT FROM recipient THEN RAISE insufficient_privilege USING MESSAGE='wrong_identity'; END IF;
 ELSE
  IF auth.uid() IS NOT NULL THEN RAISE insufficient_privilege USING MESSAGE='wrong_identity'; END IF;
  IF p_password IS NULL OR length(p_password)<8 OR octet_length(p_password)>1024 THEN RAISE invalid_parameter_value USING MESSAGE='invalid_password'; END IF;
  recipient:=public.create_user_in_organization_with_data_pure(invitation.organization,invitation.email,p_password,'{}');
  fresh:=true;
 END IF;
 roles:=invitation.offered_roles;
 PERFORM public.validate_access_roles_internal_v1(invitation.scope_type,roles);
 IF invitation.scope_type='unit' THEN
  SELECT to_jsonb(m) INTO before_row FROM public.unit_users m WHERE unit=un AND "user"=recipient FOR UPDATE;
  INSERT INTO public.unit_users(unit,"user",is_manager,is_editor,is_editor_view)
  VALUES(un,recipient,coalesce((roles->>'is_manager')::boolean,false),coalesce((roles->>'is_editor')::boolean,false),coalesce((roles->>'is_editor_view')::boolean,false))
  ON CONFLICT(unit,"user") DO UPDATE SET is_manager=coalesce(public.unit_users.is_manager,false) OR excluded.is_manager,
   is_editor=coalesce(public.unit_users.is_editor,false) OR excluded.is_editor,
   is_editor_view=coalesce(public.unit_users.is_editor_view,false) OR excluded.is_editor_view;
 ELSE
  SELECT to_jsonb(m) INTO before_row FROM public.occasion_users m WHERE occasion=invitation.occasion AND "user"=recipient FOR UPDATE;
  INSERT INTO public.occasion_users(occasion,"user",data) SELECT invitation.occasion,recipient,
   jsonb_build_object('name',ui.name,'surname',ui.surname,'email',ui.email_readonly) FROM public.user_info ui WHERE ui.id=recipient
  ON CONFLICT(occasion,"user") DO NOTHING;
  UPDATE public.occasion_users SET
   is_manager=coalesce(is_manager,false) OR coalesce((roles->>'is_manager')::boolean,false),
   is_editor=coalesce(is_editor,false) OR coalesce((roles->>'is_editor')::boolean,false),
   is_editor_view=coalesce(is_editor_view,false) OR coalesce((roles->>'is_editor_view')::boolean,false),
   is_editor_order=coalesce(is_editor_order,false) OR coalesce((roles->>'is_editor_order')::boolean,false),
   is_editor_order_view=coalesce(is_editor_order_view,false) OR coalesce((roles->>'is_editor_order_view')::boolean,false),
   is_receptionist=coalesce(is_receptionist,false) OR coalesce((roles->>'is_receptionist')::boolean,false),
   is_approver=coalesce(is_approver,false) OR coalesce((roles->>'is_approver')::boolean,false),
   is_cleaning_crew=coalesce(is_cleaning_crew,false) OR coalesce((roles->>'is_cleaning_crew')::boolean,false),
   is_cleaning_blocked=coalesce(is_cleaning_blocked,false) OR coalesce((roles->>'is_cleaning_blocked')::boolean,false)
  WHERE occasion=invitation.occasion AND "user"=recipient;
 END IF;
 UPDATE public.access_invitations SET recipient_user=recipient,accepted_by=recipient,accepted_at=clock_timestamp() WHERE id=invitation.id;
 INSERT INTO public.client_aggregate_versions(aggregate_type,scope_type,scope_id,aggregate_id,version)
 VALUES(CASE WHEN invitation.scope_type='unit' THEN 'unit_user' ELSE 'occasion_user' END,invitation.scope_type,
  coalesce(invitation.occasion,un),recipient::text,1)
 ON CONFLICT(aggregate_type,scope_type,scope_id,aggregate_id) DO UPDATE SET version=public.client_aggregate_versions.version+1,updated_at=clock_timestamp()
 RETURNING version INTO ver;
 IF invitation.scope_type='occasion' THEN
  PERFORM public.record_client_sync_commit_v1(invitation.occasion,'profile.team_invitation.accept','profile',
   jsonb_build_array(jsonb_build_object('entityType','occasion_user','entityId',recipient,'operation',CASE WHEN before_row IS NULL THEN 'insert' ELSE 'update' END,
   'safeLabel','Team invitation accepted','changedFields',jsonb_build_array('membership','rights'))),'{}'::text[],
   jsonb_build_array(jsonb_build_object('component','private_profile','userId',recipient)),'[]',
   CASE WHEN auth.uid() IS NULL THEN 'unknown' ELSE 'user' END,'Invited member accepted');
 ELSE
  INSERT INTO public.client_commits(unit,actor_id,actor_kind,source,change_class)
  VALUES(un,recipient,'user','profile.team_invitation.accept','profile') RETURNING * INTO commit_row;
  INSERT INTO public.client_commit_items(commit_id,item_index,entity_type,entity_id,operation,safe_label,changed_fields)
  VALUES(commit_row.commit_id,0,'unit_user',recipient::text,'update','Team invitation accepted',ARRAY['membership','rights']);
  PERFORM public.publish_unit_user_access_change_internal_v1(commit_row.commit_id,un,recipient);
  PERFORM public.fanout_unit_catalog_v1(commit_row.commit_id,un);
 END IF;
 RETURN public.get_access_invitation(p_token)||jsonb_build_object('accepted',true,'newAccount',fresh);
END $$;

-- SOURCE: users/reception_qr_login.sql
CREATE OR REPLACE FUNCTION public.create_reception_user_v1(p_occasion bigint,p_command_id uuid,p_profile jsonb,p_group_id bigint DEFAULT NULL,p_accommodation_code text DEFAULT NULL,p_confirm_same_name boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_actor uuid:=auth.uid(); v_org bigint; v_user uuid; v_hash text; v_existing public.reception_registrations%rowtype;
  v_name text:=btrim(p_profile->>'name'); v_surname text:=btrim(p_profile->>'surname'); v_email text:=lower(btrim(p_profile->>'email'));
  v_identity jsonb; v_sex text:=p_profile->>'sex'; v_matches jsonb; v_services jsonb:='{}'::jsonb; v_catalog jsonb;
BEGIN
  IF NOT public.get_can_use_reception(p_occasion) THEN RETURN jsonb_build_object('code',403,'message','reception_unavailable'); END IF;
  IF NOT public.reception_rate_limit_v1('create') THEN RETURN jsonb_build_object('code',429,'message','rate_limited'); END IF;
  IF p_profile IS NULL OR jsonb_typeof(p_profile)<>'object' OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_profile) k WHERE k NOT IN('name','surname','email','sex','phone','birthDate'))
  THEN RETURN jsonb_build_object('code',400,'message','invalid_profile_fields'); END IF;
  IF COALESCE(v_name,'')='' OR COALESCE(v_surname,'')='' OR COALESCE(v_email,'')='' OR position('@' IN v_email)<=1 OR v_sex NOT IN('male','female','unspecified')
  THEN RETURN jsonb_build_object('code',400,'message','required_profile_fields'); END IF;
  v_hash:=encode(digest(jsonb_build_object('profile',p_profile,'group',p_group_id,'accommodation',p_accommodation_code)::text,'sha256'),'hex');
  SELECT * INTO v_existing FROM public.reception_registrations WHERE occasion=p_occasion AND created_by=v_actor AND command_id=p_command_id;
  IF FOUND THEN
    IF v_existing.request_hash<>v_hash THEN RETURN jsonb_build_object('code',409,'message','command_conflict'); END IF;
    SELECT ui.email_readonly INTO v_email FROM public.user_info ui WHERE ui.id=v_existing."user";
    RETURN jsonb_build_object('code',200,'userId',v_existing."user",'email',v_email,'replayed',true);
  END IF;
  SELECT o.organization,COALESCE(o.services,'{}'::jsonb) INTO v_org,v_catalog FROM public.occasions o WHERE o.id=p_occasion FOR SHARE;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('reception-email:'||v_org::text||':'||v_email,0));
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('user-sign-in-email:'||v_org::text,0));
  v_identity:=public.lookup_sign_in_email_internal(v_org,v_email);
  IF v_identity->>'status' NOT IN ('exact','absent') THEN
    RETURN jsonb_build_object('code',409,'message','email_already_exists');
  END IF;
  v_user:=(v_identity->>'userId')::uuid;
  IF v_user IS NOT NULL THEN
    IF (public.can_manage_occasion_participants(p_occasion))
      AND EXISTS(SELECT 1 FROM public.occasion_users ou
        WHERE ou.occasion=p_occasion AND ou."user"=v_user) THEN
      RETURN jsonb_build_object('code',200,'userId',v_user,'email',v_email,
        'existing',true,'replayed',false);
    END IF;
    RETURN jsonb_build_object('code',409,'message','email_already_exists');
  END IF;
  SELECT COALESCE(jsonb_agg(candidate),'[]'::jsonb) INTO v_matches FROM (
    SELECT jsonb_build_object('name',ui.name,'surname',ui.surname,'sex',ui.sex,
      'birthYear',CASE WHEN ui.birth_date IS NULL THEN NULL ELSE extract(year FROM ui.birth_date)::int END,
      'email',CASE WHEN position('@' IN ui.email_readonly)>2 THEN left(ui.email_readonly,1)||'***@'||split_part(ui.email_readonly,'@',2) ELSE '***' END,
      'onOccasion',EXISTS(SELECT 1 FROM public.occasion_users ou WHERE ou.occasion=p_occasion AND ou."user"=ui.id)) candidate
    FROM public.user_info ui WHERE ui.organization=v_org AND public.f_unaccent(btrim(ui.name))=public.f_unaccent(v_name)
      AND public.f_unaccent(btrim(ui.surname))=public.f_unaccent(v_surname) ORDER BY ui.created_at NULLS LAST LIMIT 10) q;
  IF jsonb_array_length(v_matches)>0 AND NOT p_confirm_same_name THEN RETURN jsonb_build_object('code',409,'message','same_name_confirmation_required','candidates',v_matches); END IF;
  IF p_group_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.user_group_info g WHERE g.id=p_group_id AND g.occasion=p_occasion AND g.type IS NULL FOR SHARE)
  THEN RETURN jsonb_build_object('code',400,'message','invalid_group'); END IF;
  IF p_accommodation_code IS NOT NULL AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_catalog->'accommodation')='array' THEN v_catalog->'accommodation' ELSE '[]'::jsonb END) x WHERE x->>'code'=p_accommodation_code)
  THEN RETURN jsonb_build_object('code',400,'message','invalid_accommodation'); END IF;
  v_user:=public.create_user_in_organization_with_data_pure(v_org,v_email,v_email,encode(gen_random_bytes(32),'hex'),p_profile-'email');
  IF p_accommodation_code IS NOT NULL THEN v_services:=jsonb_build_object('accommodation',jsonb_build_object(p_accommodation_code,'paid')); END IF;
  PERFORM public.notification_center_prepared_invalidate_user(v_user,p_occasion);
  INSERT INTO public.occasion_users(occasion,"user",data,services) VALUES(p_occasion,v_user,p_profile,v_services);
  IF p_group_id IS NOT NULL THEN INSERT INTO public.user_groups("user","group",is_admin) VALUES(v_user,p_group_id,false); END IF;
  INSERT INTO public.reception_registrations(occasion,"user",created_by,command_id,request_hash) VALUES(p_occasion,v_user,v_actor,p_command_id,v_hash);
  RETURN jsonb_build_object('code',200,'userId',v_user,'email',v_email,'replayed',false);
EXCEPTION WHEN unique_violation THEN RETURN jsonb_build_object('code',409,'message','email_or_command_conflict');
END $$;

-- SOURCE: users/preview_csv_sign_in_emails.sql
-- Only occasion managers may request allocations, and the response contains
-- proposed new addresses in input order without disclosing any existing UUID.
CREATE OR REPLACE FUNCTION public.preview_csv_sign_in_emails_v1(p_occasion bigint, p_emails text[])
RETURNS text[] LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
    v_org bigint;
    v_email text;
    v_allocated text[] := '{}';
    v_input text[];
    v_index integer;
BEGIN
    IF NOT public.get_can_manage_occasion_users(p_occasion) THEN
        RAISE insufficient_privilege USING MESSAGE = 'NOT_AUTHORIZED';
    END IF;
    IF p_emails IS NULL OR cardinality(p_emails) > 10000 OR EXISTS (
        SELECT FROM unnest(p_emails) e WHERE e IS NULL OR length(e) > 254
          OR e !~ '^[^[:space:]@]+@[^[:space:]@]+$'
    ) THEN
        RAISE invalid_parameter_value USING MESSAGE = 'INVALID_EMAIL';
    END IF;
    SELECT o.organization INTO STRICT v_org FROM public.occasions o WHERE o.id = p_occasion;
    -- The allocator takes this same lock. Keep one coherent preview for the batch.
    PERFORM pg_advisory_xact_lock(hashtextextended('user-sign-in-email:' || v_org::text, 0));
    v_input := ARRAY(SELECT lower(btrim(e)) FROM unnest(p_emails) e);
    FOR v_index IN 1..cardinality(v_input) LOOP
        v_email := v_input[v_index];
        -- Exact requests for a later entry must keep priority over generated +N.
        IF public.lookup_sign_in_email_internal(v_org,v_email,v_allocated)->>'status' <> 'absent' THEN
            v_email := public.allocate_user_sign_in_email(v_org,v_email,
                v_allocated || ARRAY(SELECT e FROM unnest(v_input) e WHERE e <> v_email AND strpos(split_part(e,'@',1),'+') > 0));
        END IF;
        v_allocated := array_append(v_allocated,v_email);
    END LOOP;
    RETURN v_allocated;
END
$$;
REVOKE ALL ON FUNCTION public.preview_csv_sign_in_emails_v1(bigint,text[]) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.preview_csv_sign_in_emails_v1(bigint,text[]) TO authenticated;

-- SOURCE: users/process_occasion_auto_import.sql
CREATE OR REPLACE FUNCTION public.process_occasion_auto_import(p_occasion_id bigint)
RETURNS JSONB
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
    v_occasion_features JSONB;
    v_organization bigint;
    v_is_auto_import_enabled BOOLEAN := false;
    v_import_res JSONB;
    v_inserted_user JSONB;
    v_target_user_id UUID;
    v_processed_count INT := 0;
BEGIN
    -- 1. Check if feature is enabled for this occasion
    SELECT features, organization INTO v_occasion_features, v_organization
    FROM public.occasions
    WHERE id = p_occasion_id;

    -- Since features is an Array, we expand it using jsonb_array_elements
    -- and filter for the object where 'code' is 'import'.
    SELECT COALESCE((feature_obj->>'auto_import')::boolean, false)
    INTO v_is_auto_import_enabled
    FROM jsonb_array_elements(v_occasion_features) AS feature_obj
    WHERE feature_obj->>'code' = 'import'
    LIMIT 1;

    -- 2. If enabled, run import and password reset
    IF v_is_auto_import_enabled THEN

        -- Run the import
        v_import_res := public.import_users_from_tickets(p_occasion_id);

        -- Check if we have inserted users
        IF v_import_res ? 'inserted' THEN
            FOR v_inserted_user IN SELECT * FROM jsonb_array_elements(v_import_res->'inserted')
            LOOP
                -- Extract ID directly from the updated function's return object
                v_target_user_id := (v_inserted_user->>'id')::UUID;

                IF v_target_user_id IS NOT NULL THEN
                    -- Alias-enabled accounts keep the importer's random password.
                    IF public.lookup_sign_in_email_internal(
                        v_organization, v_inserted_user->>'email'
                    )->>'ruleEnabled' = 'true' THEN
                        v_processed_count := v_processed_count + 1;
                        CONTINUE;
                    END IF;

                    -- Preserve the existing dedicated sign-in flow for other accounts.
                    UPDATE auth.users
                    SET encrypted_password = crypt('1', gen_salt('bf'))
                    WHERE id = v_target_user_id;

                    v_processed_count := v_processed_count + 1;
                END IF;
            END LOOP;
        END IF;

        -- Return result for debugging/logging
        RETURN jsonb_build_object(
            'success', true,
            'processed_users', v_processed_count,
            'import_details', v_import_res
        );
    END IF;

    -- Return skipped if feature disabled
    RETURN jsonb_build_object('success', false, 'reason', 'feature_disabled');
END;
$$;