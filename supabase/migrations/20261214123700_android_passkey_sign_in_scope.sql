-- SOURCE: user_permissions/account_passkey_sign_in.sql
CREATE OR REPLACE FUNCTION public.reserve_passkey_sign_in_v1(p_id uuid, p_origin text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE v_scope jsonb;
BEGIN
  PERFORM public.require_service_role();
  UPDATE public.account_passkey_sign_in_attempts a
  SET verifying = true
  FROM public.external_login_clients c
  WHERE c.client_id = a.client_id AND a.challenge_id = p_id AND a.origin = p_origin AND NOT a.verifying
    AND a.expires_at > clock_timestamp()
    AND public.resolve_mfa_channel_policy_v1(a.client_id, a.organization, a.origin, a.redirect_uri)
          ->'methods'->'passkey' @> jsonb_build_object('signIn', true, 'signInRevision', a.sign_in_revision)
  RETURNING jsonb_build_object('organization', a.organization, 'redirectUri', a.redirect_uri,
    'clientId', a.client_id, 'platform', c.platform) INTO v_scope;
  RETURN v_scope;
END $$;
