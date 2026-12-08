-- Opt-in account policy requiring a verified Festapp passkey sign-in.

-- SOURCE: user_permissions/account_passkey_required.sql
-- A missing row keeps passkey sign-in optional for existing accounts.
CREATE TABLE IF NOT EXISTS public.account_passkey_requirements (
  user_id uuid PRIMARY KEY REFERENCES public.user_info(id) ON DELETE CASCADE
);
ALTER TABLE public.account_passkey_requirements ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.account_passkey_requirements FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_account_passkey_required_v1()
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
BEGIN
  IF public.get_account_assurance_v1() IS DISTINCT FROM 'allowed' THEN
    RAISE insufficient_privilege USING MESSAGE = 'passkey_proof_required';
  END IF;
  RETURN EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = auth.uid());
END $$;
REVOKE ALL ON FUNCTION public.get_account_passkey_required_v1() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_account_passkey_required_v1() TO authenticated;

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
          AND (m.registration_pilot_user IS NULL OR m.registration_pilot_user = v_user)
      ) THEN
      RAISE insufficient_privilege USING MESSAGE = 'passkey_sign_in_unavailable';
    END IF;
    INSERT INTO public.account_passkey_requirements (user_id) VALUES (v_user) ON CONFLICT DO NOTHING;
  ELSE
    DELETE FROM public.account_passkey_requirements WHERE user_id = v_user;
  END IF;
  RETURN p_required;
END $$;
REVOKE ALL ON FUNCTION public.set_account_passkey_required_v1(boolean,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.set_account_passkey_required_v1(boolean,uuid) TO authenticated;

-- SOURCE: user_permissions/session_assurance.sql
CREATE OR REPLACE FUNCTION public.get_account_assurance_v1(
  p_organization bigint DEFAULT NULL,
  p_account_security boolean DEFAULT false
)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_jwt jsonb := auth.jwt();
  v_session auth.sessions%rowtype;
  v_aal text := v_jwt->>'aal';
  v_now timestamptz := statement_timestamp();
  v_epoch bigint := floor(extract(epoch FROM v_now));
  v_amr jsonb := v_jwt->'amr';
  v_method text;
  v_proof_at bigint;
  v_brokered_passkey boolean := false;
  v_passkey_required boolean;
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

  SELECT s.* INTO v_session
  FROM auth.sessions s
  JOIN auth.users u ON u.id = s.user_id
  JOIN public.user_info ui ON ui.id = s.user_id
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

  v_passkey_required := EXISTS (
    SELECT FROM public.account_passkey_requirements WHERE user_id = v_session.user_id
  );
  IF (v_passkey_required OR v_aal = 'aal1' OR p_account_security)
    AND v_amr @> '[{"method":"passkey"}]'::jsonb THEN
    SELECT EXISTS (
      SELECT FROM public.account_passkey_primary_proofs proof
      JOIN public.user_info profile ON profile.id = v_session.user_id AND profile.organization = proof.organization
      WHERE proof.session_id = v_session.id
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
      RETURN 'allowed';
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
  RETURN 'allowed';
END $$;

-- SOURCE: user_permissions/account_passkey_sign_in.sql
CREATE OR REPLACE FUNCTION public.get_passkey_sign_in_actor_v1(p_organization bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = public, extensions AS $$
DECLARE v_decision text;
BEGIN
  v_decision := public.get_account_assurance_v1(p_organization);
  IF p_organization IS NULL OR v_decision NOT IN ('allowed', 'mfa_required', 'passkey_required')
    OR auth.jwt()->>'aal' IS DISTINCT FROM 'aal1'
    OR auth.jwt()->'amr' @> '[{"method":"passkey"}]'::jsonb IS DISTINCT FROM true THEN
    RETURN NULL;
  END IF;
  RETURN jsonb_build_object('sessionId', auth.jwt()->>'session_id', 'userId', auth.uid(),
    'requiresMfa', v_decision = 'mfa_required');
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
    IF EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = p_user) THEN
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

-- SOURCE: user_permissions/account_mfa_recovery.sql
CREATE OR REPLACE FUNCTION public.complete_account_mfa_recovery_v1(
  p_case uuid, p_external_revocation_evidence uuid
)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, extensions AS $$
DECLARE
  v_hold public.account_mfa_recovery_holds%rowtype;
  v_method text;
  v_approvals jsonb;
BEGIN
  IF p_external_revocation_evidence IS NULL THEN RETURN false; END IF;
  SELECT * INTO v_hold FROM public.account_mfa_recovery_holds
  WHERE case_id = p_case AND sessions_revoked_at IS NOT NULL FOR UPDATE;
  IF NOT FOUND THEN
    RETURN EXISTS (
      SELECT FROM public.account_mfa_recovery_completions
      WHERE case_id = p_case AND external_revocation_evidence = p_external_revocation_evidence
    );
  END IF;

  SELECT handoff.method INTO v_method
  FROM public.account_mfa_registration_handoffs handoff
  JOIN auth.mfa_factors factor
    ON factor.id = handoff.factor_id AND factor.user_id = handoff.user_id
    AND factor.factor_type::text = handoff.method AND factor.status = 'verified'
  JOIN auth.sessions session
    ON session.id = handoff.session_id AND session.user_id = handoff.user_id
    AND session.factor_id = factor.id AND session.aal::text = 'aal2'
  JOIN public.user_info profile
    ON profile.id = handoff.user_id AND profile.organization = handoff.organization
  WHERE handoff.recovery_case_id = p_case AND handoff.user_id = v_hold.user_id
    AND handoff.organization = v_hold.organization AND handoff.session_id = v_hold.replacement_session_id
    AND handoff.verified_at >= v_hold.sessions_revoked_at
    AND factor.created_at >= v_hold.sessions_revoked_at
    AND (session.not_after IS NULL OR session.not_after > statement_timestamp())
  FOR SHARE OF factor;
  IF NOT FOUND THEN RETURN false; END IF;

  SELECT jsonb_agg(jsonb_build_object('reviewer', reviewer, 'evidenceId', evidence_id) ORDER BY reviewer)
  INTO v_approvals FROM public.account_mfa_recovery_approvals WHERE case_id = p_case;
  IF NOT public.revoke_account_mfa_recovery_sessions_v1(p_case) THEN RETURN false; END IF;
  INSERT INTO public.account_mfa_recovery_completions
    (case_id, organization, notice_id, method, approvals, external_revocation_evidence)
  VALUES (p_case, v_hold.organization, v_hold.notice_id, v_method, v_approvals, p_external_revocation_evidence);
  -- Only a completed recovery with a verified replacement factor may clear
  -- the requirement when the operator has already removed all lost passkeys.
  DELETE FROM public.account_passkey_requirements
  WHERE user_id = v_hold.user_id
    AND NOT EXISTS (SELECT FROM auth.webauthn_credentials WHERE user_id = v_hold.user_id);
  DELETE FROM public.account_mfa_recovery_holds WHERE case_id = p_case;
  RETURN true;
END $$;

-- SOURCE: users/existing_user_session.sql
CREATE OR REPLACE FUNCTION public.resolve_existing_user_session_v1(p_user uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_profile public.user_info%rowtype; v_auth auth.users%rowtype;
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
  RETURN jsonb_build_object('userId', v_auth.id, 'authEmail', v_auth.email,
    'organization', v_profile.organization,
    'requiresMfa', EXISTS (SELECT FROM auth.mfa_factors WHERE user_id = p_user AND status = 'verified'),
    'requiresPasskey', EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = p_user));
END $$;
