-- Only the owner may inspect their proof options. Enrollment and mutations
-- independently enforce channel policy and the live account assurance check.
CREATE OR REPLACE FUNCTION public.get_my_account_security_v1(p_organization bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_user uuid := auth.uid();
BEGIN
  IF p_organization IS NULL OR public.get_account_assurance_v1(p_organization)
      IS DISTINCT FROM 'allowed' THEN
    RAISE insufficient_privilege USING MESSAGE = 'invalid_session';
  END IF;
  RETURN (
    SELECT jsonb_build_object(
      'hasPasskey', EXISTS (SELECT FROM auth.webauthn_credentials c WHERE c.user_id = v_user
        AND public.passkey_credential_is_active_internal(v_user, c.id)),
      'activePasskeyIds', ARRAY(
        SELECT c.id FROM auth.webauthn_credentials c WHERE c.user_id = v_user
          AND public.passkey_credential_is_active_internal(v_user, c.id)
      ),
      'canVerifyFactors', EXISTS (
        SELECT FROM auth.mfa_amr_claims live
        JOIN LATERAL jsonb_array_elements(auth.jwt()->'amr') claim
          ON claim->>'method' = live.authentication_method
        WHERE live.session_id = (auth.jwt()->>'session_id')::uuid
          AND (live.authentication_method = 'password' OR (
            live.authentication_method = 'passkey' AND EXISTS (
              SELECT FROM public.account_passkey_primary_proofs proof
              WHERE proof.session_id = live.session_id AND proof.organization = p_organization
            )
          ))
      ),
      'passkeyRequired', EXISTS (
        SELECT FROM public.account_passkey_requirements WHERE user_id = v_user
      ) OR EXISTS (
        SELECT FROM public.effective_passkey_assignments a
        JOIN auth.sessions s ON s.user_id = a.user_id
        WHERE a.user_id = v_user AND a.organization = p_organization
          AND s.id = (auth.jwt()->>'session_id')::uuid
          AND (s.created_at IS NULL OR s.created_at >= a.assigned_at)
      ),
      'hasPassword', public.has_usable_account_password_internal(v_user)
    ) FROM auth.users u WHERE u.id = v_user
  );
END $$;
REVOKE ALL ON FUNCTION public.get_my_account_security_v1(bigint) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_my_account_security_v1(bigint) TO authenticated;
