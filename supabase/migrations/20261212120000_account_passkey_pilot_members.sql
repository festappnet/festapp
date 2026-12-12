-- Allow specific additional passkey pilot accounts on a provisioned channel.

-- SOURCE: user_permissions/account_passkey_pilot_members.sql
-- Keep the configured primary pilot compatible with the existing operator workflow.
ALTER TABLE public.account_mfa_channel_methods
  ADD COLUMN additional_passkey_pilot_users uuid[] NOT NULL DEFAULT '{}',
  ADD CONSTRAINT account_mfa_channel_additional_passkey_pilots_check CHECK (
    cardinality(additional_passkey_pilot_users) = 0
    OR (method = 'passkey' AND registration_pilot_user IS NOT NULL)
  );

-- Keep existing membership when an unrelated channel setting changes. Changing
-- the cohort invalidates outstanding registration and sign-in handoffs.
CREATE OR REPLACE FUNCTION public.set_additional_passkey_pilot_users_v1(p_client_id text, p_users uuid[])
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, extensions AS $$
DECLARE
  v_organization bigint;
  v_primary uuid;
  v_users uuid[];
BEGIN
  SELECT c.organization, m.registration_pilot_user INTO v_organization, v_primary
  FROM public.account_mfa_channel_methods m
  JOIN public.external_login_clients c USING (client_id)
  WHERE m.client_id = p_client_id AND m.method = 'passkey' AND c.provisioned
  FOR UPDATE OF m;
  IF NOT FOUND OR v_primary IS NULL OR p_users IS NULL OR EXISTS (
    SELECT FROM unnest(p_users) AS candidate(user_id)
    WHERE candidate.user_id IS DISTINCT FROM v_primary AND NOT EXISTS (
      SELECT FROM public.user_info u
      WHERE u.id = candidate.user_id AND u.organization = v_organization
    )
  ) THEN
    RAISE EXCEPTION 'invalid_passkey_pilot_account';
  END IF;

  SELECT ARRAY(SELECT DISTINCT user_id FROM unnest(p_users) AS candidate(user_id)
    WHERE user_id <> v_primary ORDER BY user_id) INTO v_users;
  UPDATE public.account_mfa_channel_methods
  SET additional_passkey_pilot_users = v_users,
      registration_revision = registration_revision + 1,
      sign_in_revision = sign_in_revision + 1
  WHERE client_id = p_client_id AND method = 'passkey'
    AND additional_passkey_pilot_users IS DISTINCT FROM v_users;
END $$;

REVOKE ALL ON FUNCTION public.set_additional_passkey_pilot_users_v1(text,uuid[])
  FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: user_permissions/account_mfa_channel_policy.sql
CREATE OR REPLACE FUNCTION public.resolve_mfa_channel_policy_v1(
  p_client_id text,
  p_organization bigint,
  p_origin text,
  p_redirect_uri text
)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE v_policy jsonb;
BEGIN
  PERFORM public.require_service_role();
  SELECT jsonb_build_object(
    'clientId', client.client_id,
    'organization', client.organization,
    'platform', client.platform,
    'origin', client.origin,
    'redirectUri', client.redirect_uri,
    'methods', (
      SELECT jsonb_object_agg(method.key, jsonb_build_object(
        'offer', coalesce(policy.offer_enabled, false),
        'registration', coalesce(policy.registration_enabled, false),
        'registrationPilotUser', policy.registration_pilot_user,
        'additionalPasskeyPilotUsers', to_jsonb(policy.additional_passkey_pilot_users),
        'signIn', coalesce(policy.sign_in_enabled, false),
        'registrationRevision', coalesce(policy.registration_revision, 0),
        'signInRevision', coalesce(policy.sign_in_revision, 0)))
      FROM (VALUES ('totp'), ('webauthn'), ('passkey')) method(key)
      LEFT JOIN public.account_mfa_channel_methods policy
        ON policy.client_id = client.client_id AND policy.method = method.key
    )
  ) INTO v_policy
  FROM public.external_login_clients client
  WHERE client.provisioned AND client.client_id = p_client_id
    AND client.organization = p_organization
    AND client.origin = p_origin AND client.redirect_uri = p_redirect_uri;
  RETURN v_policy;
END $$;
CREATE OR REPLACE FUNCTION public.mfa_registration_actor_matches_v1(p_method jsonb, p_user uuid)
RETURNS boolean LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path = public, extensions AS $$
  SELECT p_method->>'registrationPilotUser' IS NULL
    OR p_method->>'registrationPilotUser' = p_user::text
    OR coalesce((p_method->'additionalPasskeyPilotUsers') ? p_user::text, false);
$$;

-- SOURCE: user_permissions/account_passkey_pilot.sql
CREATE OR REPLACE FUNCTION public.enforce_passkey_pilot_session_v1()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, extensions AS $$
BEGIN
  IF NOT EXISTS (
    SELECT FROM public.account_mfa_channel_methods m
    JOIN auth.sessions s ON s.id = NEW.session_id
    WHERE m.client_id = NEW.client_id AND m.method = 'passkey'
      AND m.sign_in_enabled AND m.sign_in_revision = NEW.sign_in_revision
      AND (m.registration_pilot_user IS NULL OR m.registration_pilot_user = s.user_id
        OR s.user_id = ANY(m.additional_passkey_pilot_users))
  ) THEN RETURN NULL; END IF;
  RETURN NEW;
END $$;

-- SOURCE: user_permissions/account_passkey_required.sql
CREATE OR REPLACE FUNCTION public.set_account_passkey_required_v1(p_required boolean, p_user uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_user uuid := auth.uid();
  v_organization bigint;
BEGIN
  IF v_user IS NULL OR v_user IS DISTINCT FROM p_user OR p_required IS NULL THEN
    RAISE insufficient_privilege USING MESSAGE = 'passkey_proof_required';
  END IF;
  -- Share the per-account lock with passkey removal, then recheck the session.
  SELECT organization INTO v_organization FROM public.user_info WHERE id = v_user FOR UPDATE;
  IF v_organization IS NULL
    OR public.get_account_assurance_v1(v_organization, true) IS DISTINCT FROM 'allowed'
    OR auth.jwt()->>'aal' IS DISTINCT FROM 'aal1'
    OR NOT EXISTS (
      SELECT FROM public.account_passkey_primary_proofs
      WHERE session_id = (auth.jwt()->>'session_id')::uuid AND organization = v_organization
    ) THEN
    RAISE insufficient_privilege USING MESSAGE = 'passkey_proof_required';
  END IF;

  IF p_required THEN
    IF NOT EXISTS (SELECT FROM auth.webauthn_credentials WHERE user_id = v_user)
      OR NOT EXISTS (
        SELECT FROM public.external_login_clients c
        JOIN public.account_mfa_channel_methods m ON m.client_id = c.client_id AND m.method = 'passkey'
        WHERE c.organization = v_organization AND c.provisioned AND m.offer_enabled AND m.sign_in_enabled
          AND (m.registration_pilot_user IS NULL OR m.registration_pilot_user = v_user
            OR v_user = ANY(m.additional_passkey_pilot_users))
      ) THEN
      RAISE insufficient_privilege USING MESSAGE = 'passkey_sign_in_unavailable';
    END IF;
    INSERT INTO public.account_passkey_requirements (user_id) VALUES (v_user) ON CONFLICT DO NOTHING;
  ELSE
    DELETE FROM public.account_passkey_requirements WHERE user_id = v_user;
  END IF;
  RETURN p_required;
END $$;
