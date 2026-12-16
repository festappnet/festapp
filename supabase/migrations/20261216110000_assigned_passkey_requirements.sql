-- Require a passkey on new sessions of explicitly selected accounts.

-- SOURCE: user_permissions/account_passkey_assignments.sql
-- Assignment applies to new Auth sessions and has its own lifecycle.
CREATE TABLE public.account_passkey_assignments (
  user_id uuid NOT NULL REFERENCES public.user_info(id) ON DELETE CASCADE,
  organization bigint NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  assigned_at timestamptz NOT NULL,
  PRIMARY KEY (user_id, organization)
);

CREATE TABLE public.account_passkey_assignment_audit (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id uuid NOT NULL,
  organization bigint NOT NULL,
  actor_id uuid NOT NULL,
  assigned boolean NOT NULL,
  reason text NOT NULL,
  changed_at timestamptz NOT NULL
);

ALTER TABLE public.account_mfa_registration_handoffs
  ADD COLUMN required_passkey_enrollment boolean NOT NULL DEFAULT false;

ALTER TABLE public.account_passkey_assignments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_passkey_assignment_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.account_passkey_assignments, public.account_passkey_assignment_audit
  FROM PUBLIC, anon, authenticated, service_role;

-- The web login is the enrollment route for sign-in-only clients. Use one
-- channel that supports the entire enrollment and sign-in round trip.
CREATE OR REPLACE FUNCTION public.get_passkey_enrollment_origin_internal(p_organization bigint, p_user uuid)
RETURNS text LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
  SELECT c.origin
  FROM public.external_login_clients c
  JOIN public.account_mfa_channel_methods m ON m.client_id = c.client_id AND m.method = 'passkey'
  JOIN public.organizations o ON o.id = c.organization
  WHERE c.organization = p_organization AND c.provisioned AND c.platform = 'web'
    AND c.origin = rtrim(o.data->>'DEFAULT_URL', '/') AND c.origin LIKE 'https://%'
    AND c.redirect_uri = c.origin || '/google-auth'
    AND m.offer_enabled AND m.registration_enabled AND m.sign_in_enabled
    AND (m.registration_pilot_user IS NULL OR m.registration_pilot_user = p_user
      OR p_user = ANY(m.additional_passkey_pilot_users))
  ORDER BY c.client_id LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_passkey_enrollment_origin_internal(bigint,uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.manage_account_passkey_assignment_v1(
  p_organization bigint, p_users uuid[], p_assign boolean, p_reason text, p_preview boolean DEFAULT true
)
RETURNS TABLE(user_id uuid, outcome text, assigned_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_user uuid;
  v_assigned_at timestamptz;
  v_changed_at timestamptz;
  v_email text;
BEGIN
  IF public.get_account_assurance_v1(p_organization, true) IS DISTINCT FROM 'allowed'
    OR NOT public.can_manage_organization_settings(p_organization) THEN
    RAISE insufficient_privilege USING MESSAGE = 'passkey_assignment_forbidden';
  END IF;
  IF p_organization IS NULL OR p_assign IS NULL OR p_preview IS NULL
    OR coalesce(cardinality(p_users), 0) NOT BETWEEN 1 AND 100
    OR array_position(p_users, NULL) IS NOT NULL
    OR coalesce(length(btrim(p_reason)), 0) NOT BETWEEN 1 AND 1000 THEN
    RAISE invalid_parameter_value USING MESSAGE = 'invalid_passkey_assignment';
  END IF;

  FOR v_user IN SELECT DISTINCT candidate FROM unnest(p_users) AS candidate ORDER BY candidate LOOP
    user_id := v_user;
    assigned_at := NULL;
    SELECT profile.email_readonly INTO v_email FROM public.user_info profile
    WHERE profile.id = v_user AND profile.organization = p_organization FOR UPDATE;
    IF NOT FOUND THEN
      outcome := 'account_not_in_organization';
      RETURN NEXT;
      CONTINUE;
    END IF;
    SELECT a.assigned_at INTO v_assigned_at FROM public.account_passkey_assignments a
    WHERE a.user_id = v_user AND a.organization = p_organization;
    assigned_at := v_assigned_at;
    IF p_assign AND v_assigned_at IS NOT NULL THEN
      outcome := 'already_assigned';
    ELSIF NOT p_assign AND v_assigned_at IS NULL THEN
      outcome := 'not_assigned';
    ELSIF p_assign AND NOT EXISTS (
      SELECT FROM auth.users u WHERE u.id = v_user AND u.deleted_at IS NULL AND NOT u.is_anonymous
        AND (u.banned_until IS NULL OR u.banned_until <= clock_timestamp())
        AND u.email = p_organization::text || '+' || lower(btrim(v_email))
    ) THEN
      outcome := 'invalid_auth_identity';
    ELSIF p_assign AND EXISTS (SELECT FROM public.account_mfa_factor_removals r WHERE r.user_id = v_user) THEN
      outcome := 'factor_change_pending';
    ELSIF p_assign AND public.get_passkey_enrollment_origin_internal(p_organization, v_user) IS NULL THEN
      outcome := 'passkey_enrollment_channel_unavailable';
    ELSIF EXISTS (
      SELECT FROM public.account_mfa_registration_handoffs h
      WHERE h.user_id = v_user AND h.method = 'passkey' AND h.verifying AND h.expires_at > clock_timestamp()
    ) THEN
      outcome := 'passkey_registration_pending';
    ELSIF p_preview THEN
      outcome := CASE WHEN p_assign THEN 'would_assign' ELSE 'would_remove' END;
    ELSE
      v_changed_at := clock_timestamp();
      IF p_assign THEN
        INSERT INTO public.account_passkey_assignments VALUES (v_user, p_organization, v_changed_at);
        assigned_at := v_changed_at;
        outcome := 'assigned';
      ELSE
        DELETE FROM public.account_passkey_assignments a
        WHERE a.user_id = v_user AND a.organization = p_organization;
        assigned_at := NULL;
        outcome := 'removed';
      END IF;
      INSERT INTO public.account_passkey_assignment_audit (user_id, organization, actor_id, assigned, reason, changed_at)
      VALUES (v_user, p_organization, auth.uid(), p_assign, btrim(p_reason), v_changed_at);
    END IF;
    RETURN NEXT;
  END LOOP;
END $$;

REVOKE ALL ON FUNCTION public.manage_account_passkey_assignment_v1(bigint,uuid[],boolean,text,boolean)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.manage_account_passkey_assignment_v1(bigint,uuid[],boolean,text,boolean) TO authenticated;

-- SOURCE: user_permissions/session_assurance.sql
CREATE OR REPLACE FUNCTION public.get_account_assurance_v1(
  p_organization bigint DEFAULT NULL,
  p_account_security boolean DEFAULT false
)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_jwt jsonb := auth.jwt();
  v_session record;
  v_aal text := v_jwt->>'aal';
  v_now timestamptz := statement_timestamp();
  v_epoch bigint := floor(extract(epoch FROM v_now));
  v_amr jsonb := v_jwt->'amr';
  v_method text;
  v_proof_at bigint;
  v_brokered_passkey boolean := false;
  v_passkey_required boolean;
  v_enrollment_required boolean := false;
BEGIN
  IF p_account_security IS NULL
    OR v_jwt->>'role' IS DISTINCT FROM 'authenticated'
    OR v_jwt->'is_anonymous' = 'true'::jsonb
    OR coalesce(v_jwt->>'sub','') !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
    OR coalesce(v_jwt->>'session_id','') !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
    OR coalesce(v_jwt->>'exp','') !~ '^[0-9]{1,12}$'
    OR v_aal IS NULL OR v_aal NOT IN ('aal1','aal2') THEN
    RETURN 'invalid_session';
  END IF;
  IF (v_jwt->>'exp')::bigint <= v_epoch THEN
    RETURN 'invalid_session';
  END IF;

  SELECT s.*, ui.organization AS account_organization,
    voluntary.user_id IS NOT NULL AS voluntary_passkey, assignment.assigned_at
  INTO v_session
  FROM auth.sessions s
  JOIN auth.users u ON u.id = s.user_id
  JOIN public.user_info ui ON ui.id = s.user_id
  LEFT JOIN public.account_passkey_requirements voluntary ON voluntary.user_id = ui.id
  LEFT JOIN public.account_passkey_assignments assignment
    ON assignment.user_id = ui.id AND assignment.organization = ui.organization
  WHERE s.id = (v_jwt->>'session_id')::uuid
    AND s.user_id = (v_jwt->>'sub')::uuid
    AND (p_organization IS NULL OR ui.organization = p_organization)
    AND u.deleted_at IS NULL AND NOT u.is_anonymous AND (u.banned_until IS NULL OR u.banned_until <= v_now)
    AND (s.not_after IS NULL OR s.not_after > v_now);
  IF NOT FOUND THEN
    RETURN 'invalid_session';
  END IF;
  IF EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id = v_session.user_id) THEN
    RETURN 'factor_change_pending';
  END IF;
  IF EXISTS (SELECT FROM public.account_mfa_recovery_holds h WHERE h.user_id = v_session.user_id) THEN
    RETURN 'account_recovery';
  END IF;

  v_passkey_required := v_session.voluntary_passkey;
  IF NOT v_passkey_required AND v_session.assigned_at IS NOT NULL
    AND (v_session.created_at IS NULL OR v_session.created_at >= v_session.assigned_at) THEN
    v_passkey_required := EXISTS (
      SELECT FROM auth.webauthn_credentials WHERE user_id = v_session.user_id
    );
    v_enrollment_required := NOT v_passkey_required;
  END IF;
  IF (v_passkey_required OR v_aal = 'aal1' OR p_account_security)
    AND v_amr @> '[{"method":"passkey"}]'::jsonb THEN
    SELECT EXISTS (
      SELECT FROM public.account_passkey_primary_proofs proof
      WHERE proof.session_id = v_session.id AND proof.organization = v_session.account_organization
    ) INTO v_brokered_passkey;
  END IF;

  -- The broker checks signed WebAuthn user verification and completes a bound
  -- exchange before recording this proof. GoTrue still labels this session AAL1.
  IF v_brokered_passkey AND (v_passkey_required OR v_aal = 'aal1')
    AND v_session.aal::text = v_aal AND v_session.oauth_client_id IS NULL THEN
    v_method := 'passkey';
  ELSIF v_passkey_required THEN
    RETURN 'passkey_required';
  ELSIF NOT EXISTS (
    SELECT FROM auth.mfa_factors f WHERE f.user_id = v_session.user_id
      AND f.status = 'verified' AND f.factor_type IN ('totp','phone','webauthn')
  ) THEN
    -- Also closes recovery-code AAL2 and signed AAL2 left over after removal.
    IF v_aal <> 'aal1' OR v_session.aal::text IS DISTINCT FROM 'aal1' THEN
      RETURN 'invalid_session';
    END IF;
    IF NOT p_account_security THEN
      RETURN CASE WHEN v_enrollment_required THEN 'passkey_enrollment_required' ELSE 'allowed' END;
    END IF;
    -- OTP also represents reset and internal session minting. The fallback
    -- for account security requires a recent password proof.
    v_method := 'password';
  ELSE
    IF v_aal <> 'aal2' OR v_session.aal::text IS DISTINCT FROM 'aal2' THEN
      RETURN 'mfa_required';
    END IF;
    SELECT CASE f.factor_type
      WHEN 'totp' THEN 'totp'
      WHEN 'phone' THEN 'mfa/phone'
      WHEN 'webauthn' THEN 'mfa/webauthn'
    END INTO v_method
    FROM auth.mfa_factors f
    WHERE f.id = v_session.factor_id AND f.user_id = v_session.user_id AND f.status = 'verified';
    IF v_method IS NULL THEN
      RETURN 'mfa_required';
    END IF;
  END IF;
  IF v_enrollment_required AND NOT p_account_security THEN
    RETURN 'passkey_enrollment_required';
  END IF;
  IF jsonb_typeof(v_amr) IS DISTINCT FROM 'array' THEN
    RETURN 'proof_required';
  END IF;

  SELECT max(least(
    CASE WHEN claim->>'timestamp' ~ '^[0-9]{1,12}$' THEN (claim->>'timestamp')::bigint END,
    floor(extract(epoch FROM live.updated_at))::bigint
  )) INTO v_proof_at
  FROM auth.mfa_amr_claims live
  CROSS JOIN jsonb_array_elements(v_amr) claim
  WHERE live.session_id = v_session.id
    AND live.authentication_method = v_method
    AND live.updated_at IS NOT NULL AND live.updated_at <= v_now
    AND claim->>'method' = v_method
    AND CASE WHEN claim->>'timestamp' ~ '^[0-9]{1,12}$'
      THEN (claim->>'timestamp')::bigint BETWEEN 1 AND v_epoch END;
  IF v_proof_at IS NULL THEN
    RETURN CASE WHEN v_passkey_required THEN 'passkey_required' ELSE 'proof_required' END;
  END IF;
  IF p_account_security AND (v_epoch - v_proof_at > 300 OR v_session.oauth_client_id IS NOT NULL) THEN
    RETURN 'proof_required';
  END IF;
  -- A delegating issuer uses an OTP session with a second factor. The OTP
  -- alone cannot distinguish delegation, Google, QR or email recovery.
  -- Require an explicit identifiable primary method until a broker can write
  -- the session-purpose record for these flows.
  IF p_account_security AND NOT EXISTS (
    SELECT FROM jsonb_array_elements(v_amr) claim
    JOIN auth.mfa_amr_claims live ON live.session_id = v_session.id
      AND live.authentication_method = claim->>'method'
    WHERE claim->>'method' = 'password' OR (claim->>'method' = 'passkey' AND v_brokered_passkey)
  ) THEN
    RETURN 'proof_required';
  END IF;
  RETURN CASE WHEN v_enrollment_required THEN 'passkey_enrollment_required' ELSE 'allowed' END;
END $$;
CREATE OR REPLACE FUNCTION public.get_passkey_registration_actor_v1(p_organization bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_decision text := public.get_account_assurance_v1(p_organization, true);
  v_now timestamptz := statement_timestamp();
  v_epoch bigint := floor(extract(epoch FROM v_now));
  v_password_at bigint;
BEGIN
  IF v_decision = 'passkey_enrollment_required' THEN
    -- The account-security check has already validated this session and its
    -- existing MFA, including freshness. Enrollment also needs fresh password
    -- evidence from both the signed JWT and the matching live Auth record.
    SELECT max(least(
      CASE WHEN claim->>'timestamp' ~ '^[0-9]{1,12}$' THEN (claim->>'timestamp')::bigint END,
      floor(extract(epoch FROM live.updated_at))::bigint
    )) INTO v_password_at
    FROM auth.mfa_amr_claims live
    CROSS JOIN jsonb_array_elements(auth.jwt()->'amr') claim
    WHERE live.session_id = (auth.jwt()->>'session_id')::uuid AND live.authentication_method = 'password'
      AND live.updated_at IS NOT NULL AND live.updated_at <= v_now AND claim->>'method' = 'password'
      AND CASE WHEN claim->>'timestamp' ~ '^[0-9]{1,12}$'
        THEN (claim->>'timestamp')::bigint BETWEEN 1 AND v_epoch END;
    IF v_epoch - v_password_at BETWEEN 0 AND 300 THEN
      v_decision := 'allowed';
    ELSE
      v_decision := 'proof_required';
    END IF;
  END IF;
  IF v_decision <> 'allowed' THEN
    RETURN jsonb_build_object('decision', v_decision);
  END IF;
  RETURN jsonb_build_object('decision', 'allowed', 'userId', auth.uid(), 'sessionId', auth.jwt()->>'session_id',
    'organization', (SELECT organization FROM public.user_info WHERE id = auth.uid()));
END $$;
CREATE OR REPLACE FUNCTION public.enforce_account_assurance_request_v1()
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, extensions AS $$
DECLARE
  v_decision text;
  v_headers jsonb;
BEGIN
  IF current_user <> 'authenticated' THEN
    RETURN;
  END IF;
  IF current_setting('request.path',true) IN (
    '/rpc/get_account_assurance_v1', '/rpc/can_use_existing_mfa_factor_v1',
    '/rpc/get_passkey_sign_in_actor_v1', '/rpc/get_passkey_registration_actor_v1', '/rpc/get_mfa_recovery_registration_actor_v1'
  ) THEN
    v_headers := nullif(current_setting('request.headers',true),'')::jsonb;
    IF coalesce(v_headers->>'content-profile','public') = 'public'
      AND coalesce(v_headers->>'accept-profile','public') = 'public' THEN
      RETURN;
    END IF;
  END IF;
  v_decision := public.get_account_assurance_v1();
  IF v_decision IS DISTINCT FROM 'allowed' THEN
    RAISE insufficient_privilege USING MESSAGE = v_decision;
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.get_passkey_registration_actor_v1(bigint)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_passkey_registration_actor_v1(bigint) TO authenticated;

-- SOURCE: user_permissions/account_mfa_registration_handoff.sql
CREATE OR REPLACE FUNCTION public.issue_mfa_registration_handoff_v1(
  p_user uuid, p_session uuid, p_client_id text, p_organization bigint,
  p_origin text, p_redirect_uri text, p_method text, p_code_hash text, p_challenge text, p_recovery_hash text DEFAULT NULL
)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE v_policy jsonb; v_id uuid; v_recovery uuid; v_enrollment boolean := false;
BEGIN
  PERFORM public.require_service_role();
  IF p_method IS NULL OR p_method NOT IN ('totp', 'webauthn', 'passkey') THEN
    RETURN false;
  END IF;
  IF p_recovery_hash IS NOT NULL THEN
    IF p_method NOT IN ('totp', 'webauthn') THEN RETURN false; END IF;
    SELECT case_id INTO v_recovery FROM public.account_mfa_recovery_holds
    WHERE user_id = p_user AND organization = p_organization
      AND sessions_revoked_at IS NOT NULL AND replacement_session_id IS NULL
      AND replacement_code_hash = p_recovery_hash AND replacement_expires_at > clock_timestamp()
    FOR UPDATE;
    IF v_recovery IS NULL THEN RETURN false; END IF;
  ELSIF EXISTS (SELECT FROM public.account_mfa_recovery_holds WHERE user_id = p_user) THEN
    RETURN false;
  END IF;
  IF p_method = 'passkey' THEN
    PERFORM 1 FROM public.user_info WHERE id = p_user AND organization = p_organization FOR UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;
    SELECT EXISTS (
      SELECT FROM public.account_passkey_assignments a
      JOIN auth.sessions s ON s.id = p_session AND s.user_id = a.user_id
      WHERE a.user_id = p_user AND a.organization = p_organization
        AND (s.created_at IS NULL OR s.created_at >= a.assigned_at)
    ) INTO v_enrollment;
    IF v_enrollment AND NOT EXISTS (
      SELECT FROM auth.webauthn_credentials WHERE user_id = p_user
    ) THEN
      IF EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = p_user)
        OR NOT EXISTS (
          SELECT FROM auth.mfa_amr_claims live WHERE live.session_id = p_session
            AND live.authentication_method = 'password'
            AND live.updated_at BETWEEN clock_timestamp() - interval '300 seconds' AND clock_timestamp()
        ) THEN
        RETURN false;
      END IF;
    ELSE
      v_enrollment := false;
    END IF;
  END IF;
  v_policy := public.resolve_mfa_channel_policy_v1(p_client_id, p_organization, p_origin, p_redirect_uri);
  IF v_policy->'methods'->p_method->'registration' IS DISTINCT FROM 'true'::jsonb
    OR (v_recovery IS NULL AND NOT public.mfa_registration_actor_matches_v1(v_policy->'methods'->p_method, p_user))
    OR NOT EXISTS (
      SELECT FROM auth.sessions session
      JOIN public.user_info profile ON profile.id = session.user_id
      WHERE session.id = p_session AND session.user_id = p_user
        AND profile.organization = p_organization
        AND (session.not_after IS NULL OR session.not_after > clock_timestamp())
    ) THEN
    RETURN false;
  END IF;
  INSERT INTO public.account_mfa_registration_handoffs (
    user_id, session_id, client_id, organization, origin, redirect_uri,
    method, code_hash, registration_revision, challenge, expires_at, recovery_case_id, required_passkey_enrollment
  ) VALUES (
    p_user, p_session, p_client_id, p_organization, p_origin, p_redirect_uri,
    p_method, p_code_hash, (v_policy->'methods'->p_method->>'registrationRevision')::bigint,
    p_challenge, clock_timestamp() + interval '90 seconds', v_recovery, v_enrollment
  )
  ON CONFLICT (session_id, method) DO UPDATE SET
    id = gen_random_uuid(),
    client_id = excluded.client_id,
    organization = excluded.organization,
    origin = excluded.origin,
    redirect_uri = excluded.redirect_uri,
    code_hash = excluded.code_hash,
    registration_revision = excluded.registration_revision,
    challenge = excluded.challenge,
    expires_at = excluded.expires_at,
    claimed_at = NULL,
    enrollment_started_at = NULL,
    factor_id = NULL,
    provider_challenge_id = NULL,
    recovery_case_id = excluded.recovery_case_id,
    required_passkey_enrollment = excluded.required_passkey_enrollment,
    verifying = false,
    verified_at = NULL
  WHERE account_mfa_registration_handoffs.expires_at <= clock_timestamp()
    OR (excluded.required_passkey_enrollment AND account_mfa_registration_handoffs.required_passkey_enrollment
      AND NOT account_mfa_registration_handoffs.verifying)
  RETURNING id INTO v_id;
  IF v_id IS NOT NULL AND v_recovery IS NOT NULL THEN
    UPDATE public.account_mfa_recovery_holds SET replacement_code_hash = NULL, replacement_session_id = p_session
    WHERE case_id = v_recovery;
  END IF;
  RETURN v_id IS NOT NULL;
END $$;

-- SOURCE: user_permissions/account_mfa_factor_removal.sql
CREATE OR REPLACE FUNCTION public.begin_account_passkey_removal_v1(
  p_user uuid, p_session uuid, p_credential uuid, p_password_proven boolean
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_profile public.user_info%rowtype;
  v_id uuid;
  v_recipient text;
BEGIN
  PERFORM public.require_service_role();
  SELECT * INTO v_profile FROM public.user_info WHERE id = p_user FOR UPDATE;
  IF NOT FOUND OR EXISTS (SELECT FROM public.account_mfa_recovery_holds WHERE user_id = p_user)
    OR NOT EXISTS (SELECT FROM auth.webauthn_credentials WHERE id = p_credential AND user_id = p_user)
    OR NOT EXISTS (SELECT FROM auth.sessions WHERE id = p_session AND user_id = p_user
      AND (not_after IS NULL OR not_after > clock_timestamp())) THEN
    RETURN jsonb_build_object('state', 'refused');
  END IF;
  IF EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id = p_user) THEN
    RETURN jsonb_build_object('state', 'busy');
  END IF;
  IF NOT EXISTS (SELECT FROM auth.webauthn_credentials WHERE user_id = p_user AND id <> p_credential) THEN
    IF EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = p_user)
      OR EXISTS (SELECT FROM public.account_passkey_assignments
        WHERE user_id = p_user AND organization = v_profile.organization) THEN
      RETURN jsonb_build_object('state', 'last_passkey_required');
    END IF;
    IF p_password_proven IS DISTINCT FROM true OR NOT EXISTS (
      SELECT FROM auth.mfa_amr_claims WHERE session_id = p_session AND authentication_method = 'password'
        AND updated_at >= clock_timestamp() - interval '5 minutes'
    ) THEN RETURN jsonb_build_object('state', 'password_required'); END IF;
  END IF;

  v_recipient := public.get_user_delivery_email(p_user);
  IF v_recipient IS NULL THEN RETURN jsonb_build_object('state', 'refused'); END IF;
  INSERT INTO public.account_mfa_factor_removals
    (user_id, factor_id, credential_kind, organization, last_factor, recipient, affected_sessions)
  VALUES (p_user, p_credential, 'passkey', v_profile.organization, false, v_recipient, '{}')
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('state', 'reserved', 'id', v_id, 'revokesSession', true);
END $$;

-- SOURCE: user_permissions/account_passkey_registration.sql
-- GoTrue owns challenge creation, consumption and credential storage. The
-- broker ties those operations to the signed actor and one registered channel.
CREATE OR REPLACE FUNCTION public.advance_passkey_registration_v1(
  p_receipt uuid, p_user uuid, p_session uuid, p_origin text,
  p_operation text, p_challenge uuid DEFAULT NULL, p_credential uuid DEFAULT NULL
)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE handoff public.account_mfa_registration_handoffs%rowtype;
BEGIN
  PERFORM public.require_service_role();
  PERFORM 1 FROM public.user_info WHERE id = p_user FOR UPDATE;
  IF NOT FOUND THEN RETURN false; END IF;
  SELECT * INTO handoff FROM public.account_mfa_registration_handoffs
  WHERE id = p_receipt AND user_id = p_user AND session_id = p_session
    AND origin = p_origin AND method = 'passkey' AND claimed_at IS NOT NULL
    AND expires_at > clock_timestamp() AND verified_at IS NULL
  FOR UPDATE;
  IF NOT FOUND OR EXISTS (SELECT FROM public.account_mfa_recovery_holds WHERE user_id = p_user) THEN
    RETURN false;
  END IF;
  IF p_operation IN ('options', 'bind', 'verify')
    AND public.resolve_mfa_channel_policy_v1(handoff.client_id, handoff.organization, handoff.origin, handoff.redirect_uri)
          ->'methods'->'passkey' @> jsonb_build_object(
            'registration', true, 'registrationRevision', handoff.registration_revision) IS DISTINCT FROM true THEN
    RETURN false;
  END IF;

  IF handoff.required_passkey_enrollment AND p_operation IN ('options', 'bind', 'verify') AND (
    EXISTS (SELECT FROM auth.webauthn_credentials WHERE user_id = p_user)
    OR EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = p_user)
    OR EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id = p_user)
    OR NOT EXISTS (
      SELECT FROM public.account_passkey_assignments a
      JOIN public.user_info profile ON profile.id = a.user_id AND profile.organization = a.organization
      JOIN auth.sessions s ON s.id = p_session AND s.user_id = a.user_id
      JOIN auth.mfa_amr_claims live ON live.session_id = s.id AND live.authentication_method = 'password'
      WHERE a.user_id = p_user AND a.organization = handoff.organization
        AND (s.created_at IS NULL OR s.created_at >= a.assigned_at)
        AND (s.not_after IS NULL OR s.not_after > clock_timestamp())
        AND s.oauth_client_id IS NULL
        AND live.updated_at BETWEEN clock_timestamp() - interval '300 seconds' AND clock_timestamp()
    )
  ) THEN
    RETURN false;
  END IF;

  CASE p_operation
    WHEN 'options' THEN
      IF handoff.enrollment_started_at IS NOT NULL THEN RETURN false; END IF;
      UPDATE public.account_mfa_registration_handoffs SET enrollment_started_at = clock_timestamp()
      WHERE id = handoff.id;
    WHEN 'bind' THEN
      IF p_challenge IS NULL OR handoff.enrollment_started_at IS NULL
        OR handoff.provider_challenge_id IS NOT NULL THEN RETURN false; END IF;
      UPDATE public.account_mfa_registration_handoffs SET provider_challenge_id = p_challenge
      WHERE id = handoff.id;
    WHEN 'verify' THEN
      IF p_challenge IS NULL OR handoff.provider_challenge_id IS DISTINCT FROM p_challenge
        OR handoff.verifying OR EXISTS (
          SELECT FROM public.account_mfa_registration_handoffs other
          WHERE other.user_id = p_user AND other.method = 'passkey' AND other.verifying
            AND other.expires_at > clock_timestamp()
            AND (handoff.required_passkey_enrollment OR other.required_passkey_enrollment)
        ) THEN RETURN false; END IF;
      -- Keep the reservation live throughout the bounded provider verification.
      UPDATE public.account_mfa_registration_handoffs
      SET verifying = true, expires_at = greatest(expires_at, clock_timestamp() + interval '30 seconds')
      WHERE id = handoff.id;
    WHEN 'reject' THEN
      IF NOT handoff.required_passkey_enrollment OR p_challenge IS NULL OR handoff.provider_challenge_id IS DISTINCT FROM p_challenge
        OR NOT handoff.verifying THEN RETURN false; END IF;
      UPDATE public.account_mfa_registration_handoffs
      SET verifying = false, expires_at = clock_timestamp() WHERE id = handoff.id;
    WHEN 'finish' THEN
      IF p_challenge IS NULL OR handoff.provider_challenge_id IS DISTINCT FROM p_challenge
        OR NOT handoff.verifying OR NOT EXISTS (
          SELECT FROM auth.webauthn_credentials WHERE id = p_credential AND user_id = p_user
        ) THEN RETURN false; END IF;
      UPDATE public.account_mfa_registration_handoffs SET verifying = false, verified_at = clock_timestamp()
      WHERE id = handoff.id;
      PERFORM public.queue_account_security_enrollment_notice_v1(handoff.id, p_user, handoff.organization);
    ELSE
      RETURN false;
  END CASE;
  RETURN true;
END $$;

REVOKE ALL ON FUNCTION public.advance_passkey_registration_v1(uuid,uuid,uuid,text,text,uuid,uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.advance_passkey_registration_v1(uuid,uuid,uuid,text,text,uuid,uuid) TO service_role;

-- SOURCE: users/existing_user_session.sql
CREATE OR REPLACE FUNCTION public.resolve_existing_user_session_v1(p_user uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_profile public.user_info%rowtype; v_auth auth.users%rowtype;
  v_voluntary boolean; v_assigned boolean;
BEGIN
  PERFORM public.require_service_role();
  SELECT * INTO v_profile FROM public.user_info WHERE id=p_user;
  SELECT * INTO v_auth FROM auth.users WHERE id=p_user;
  IF v_profile.id IS NULL OR v_auth.id IS NULL OR v_auth.deleted_at IS NOT NULL
    OR v_auth.banned_until > clock_timestamp()
    OR EXISTS (SELECT FROM public.account_mfa_recovery_holds h WHERE h.user_id = p_user)
    OR EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id = p_user)
    OR v_auth.email IS DISTINCT FROM public.format_auth_email(v_profile.organization,v_profile.email_readonly) THEN
    RETURN NULL;
  END IF;
  v_voluntary := EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = p_user);
  v_assigned := EXISTS (SELECT FROM public.account_passkey_assignments
    WHERE user_id = p_user AND organization = v_profile.organization);
  RETURN jsonb_build_object('userId', v_auth.id, 'authEmail', v_auth.email,
    'organization', v_profile.organization,
    'requiresMfa', EXISTS (SELECT FROM auth.mfa_factors WHERE user_id = p_user AND status = 'verified'),
    'requiresPasskey', v_voluntary OR v_assigned,
    'requiresPasskeyEnrollment', v_assigned AND NOT v_voluntary
      AND NOT EXISTS (SELECT FROM auth.webauthn_credentials WHERE user_id = p_user));
END $$;
