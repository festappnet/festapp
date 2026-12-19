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
    IF NOT EXISTS (SELECT FROM auth.webauthn_credentials c WHERE c.user_id = v_user
        AND public.passkey_credential_is_active_internal(v_user, c.id))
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
REVOKE ALL ON FUNCTION public.set_account_passkey_required_v1(boolean,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.set_account_passkey_required_v1(boolean,uuid) TO authenticated;
