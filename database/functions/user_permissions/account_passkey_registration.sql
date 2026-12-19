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
  IF NOT FOUND THEN RETURN false; END IF;
  IF handoff.recovery_case_id IS NOT NULL THEN
    RETURN public.advance_recovery_passkey_internal(handoff, p_operation, p_challenge, p_credential);
  END IF;
  IF EXISTS (SELECT FROM public.account_mfa_recovery_holds WHERE user_id = p_user) THEN
    RETURN false;
  END IF;
  IF p_operation IN ('options', 'bind', 'verify') AND (
    EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id = p_user)
    OR handoff.replaces_passkeys IS DISTINCT FROM EXISTS (
      SELECT FROM auth.webauthn_credentials c
      WHERE c.user_id = p_user AND public.passkey_credential_is_active_internal(p_user, c.id)
    )
    OR (handoff.replaces_passkeys AND NOT public.has_fresh_primary_passkey_internal(
      p_user, p_session, handoff.organization
    ))
  ) THEN RETURN false; END IF;
  IF p_operation IN ('options', 'bind', 'verify')
    AND public.resolve_mfa_channel_policy_v1(handoff.client_id, handoff.organization, handoff.origin, handoff.redirect_uri)
          ->'methods'->'passkey' @> jsonb_build_object(
            'registration', true, 'registrationRevision', handoff.registration_revision) IS DISTINCT FROM true THEN
    RETURN false;
  END IF;

  IF handoff.required_passkey_enrollment AND p_operation IN ('options', 'bind', 'verify') AND (
    EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = p_user)
    OR NOT EXISTS (
      SELECT FROM public.effective_passkey_assignments a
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
        ) THEN RETURN false; END IF;
      INSERT INTO public.account_passkey_replacement_fences (user_id, active_credentials)
      SELECT p_user, ARRAY(SELECT c.id FROM auth.webauthn_credentials c WHERE c.user_id = p_user)
      ON CONFLICT (user_id) DO NOTHING;
      DELETE FROM auth.webauthn_credentials c
      WHERE c.user_id = p_user AND NOT public.passkey_credential_is_active_internal(p_user, c.id);
      -- Keep the reservation live throughout the bounded provider verification.
      UPDATE public.account_mfa_registration_handoffs
      SET verifying = true, expires_at = greatest(expires_at, clock_timestamp() + interval '30 seconds')
      WHERE id = handoff.id;
    WHEN 'reject' THEN
      IF p_challenge IS NULL OR handoff.provider_challenge_id IS DISTINCT FROM p_challenge
        OR NOT handoff.verifying THEN RETURN false; END IF;
      UPDATE public.account_mfa_registration_handoffs
      SET verifying = false, expires_at = clock_timestamp() WHERE id = handoff.id;
    WHEN 'finish' THEN
      IF p_challenge IS NULL OR handoff.provider_challenge_id IS DISTINCT FROM p_challenge
        OR NOT handoff.verifying OR EXISTS (
          SELECT FROM public.account_mfa_factor_removals WHERE user_id = p_user
        ) OR NOT EXISTS (
          SELECT FROM auth.webauthn_credentials c WHERE c.id = p_credential AND c.user_id = p_user
            AND NOT public.passkey_credential_is_active_internal(p_user, c.id)
        ) THEN RETURN false; END IF;
      UPDATE public.account_passkey_replacement_fences SET active_credentials = ARRAY[p_credential]
      WHERE user_id = p_user;
      IF NOT FOUND THEN RETURN false; END IF;
      DELETE FROM auth.webauthn_credentials WHERE user_id = p_user AND id <> p_credential;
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
