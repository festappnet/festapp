ALTER TABLE public.account_passkey_sign_in_attempts
  ADD COLUMN IF NOT EXISTS credential_id uuid;

ALTER TABLE public.account_mfa_registration_handoffs
  ADD COLUMN IF NOT EXISTS replaces_passkeys boolean NOT NULL DEFAULT false;

-- The provider commits a verified credential before returning its receipt.
-- During that interval the broker admits only the previous credentials.
CREATE TABLE IF NOT EXISTS public.account_passkey_replacement_fences (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  active_credentials uuid[] NOT NULL
);
ALTER TABLE public.account_passkey_replacement_fences ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.account_passkey_replacement_fences FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.passkey_credential_is_active_internal(p_user uuid, p_credential uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = public, extensions AS $$
  SELECT EXISTS (
    SELECT FROM auth.webauthn_credentials c
    LEFT JOIN public.account_passkey_replacement_fences fence ON fence.user_id = c.user_id
    WHERE c.user_id = p_user AND c.id = p_credential
      AND (fence.user_id IS NULL OR c.id = ANY(fence.active_credentials))
  );
$$;

-- The first required enrollment starts with password verification. Legacy
-- Gmail-only records can contain the shared placeholder instead of a password.
CREATE OR REPLACE FUNCTION public.has_usable_account_password_internal(p_user uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = public, extensions AS $$
  SELECT EXISTS (
    SELECT FROM auth.users u WHERE u.id = p_user AND u.email_confirmed_at IS NOT NULL AND u.email IS NOT NULL
      AND nullif(u.encrypted_password, '') IS NOT NULL
      AND NOT CASE WHEN left(u.encrypted_password, 7) = '$2a$06$'
        THEN u.encrypted_password = extensions.crypt('1', u.encrypted_password)
        ELSE false END
  );
$$;

CREATE OR REPLACE FUNCTION public.has_fresh_primary_passkey_internal(
  p_user uuid, p_session uuid, p_organization bigint
)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = public, extensions AS $$
  SELECT EXISTS (
    SELECT FROM auth.sessions s
    JOIN public.account_passkey_primary_proofs proof ON proof.session_id = s.id
    JOIN auth.mfa_amr_claims amr ON amr.session_id = s.id AND amr.authentication_method = 'passkey'
    WHERE s.id = p_session AND s.user_id = p_user AND proof.organization = p_organization
      AND s.oauth_client_id IS NULL
      AND (s.not_after IS NULL OR s.not_after > statement_timestamp())
      AND amr.updated_at BETWEEN statement_timestamp() - interval '300 seconds' AND statement_timestamp()
  );
$$;

CREATE OR REPLACE FUNCTION public.issue_passkey_replacement_handoff_v1(
  p_user uuid, p_session uuid, p_client_id text, p_organization bigint,
  p_origin text, p_redirect_uri text, p_method text, p_code_hash text, p_challenge text
)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
BEGIN
  PERFORM public.require_service_role();
  PERFORM 1 FROM public.user_info WHERE id = p_user AND organization = p_organization FOR UPDATE;
  IF NOT FOUND OR p_method IS DISTINCT FROM 'passkey'
    OR NOT public.has_fresh_primary_passkey_internal(p_user, p_session, p_organization)
    OR EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id = p_user)
    OR NOT EXISTS (
      SELECT FROM auth.webauthn_credentials c
      WHERE c.user_id = p_user AND public.passkey_credential_is_active_internal(p_user, c.id)
    ) THEN
    RETURN false;
  END IF;

  -- An abandoned prompt can be reopened before expiry. An in-flight provider
  -- verification keeps its reservation and may still finish.
  UPDATE public.account_mfa_registration_handoffs
  SET expires_at = clock_timestamp()
  WHERE session_id = p_session AND method = 'passkey' AND replaces_passkeys AND NOT verifying;

  IF NOT public.issue_mfa_registration_handoff_v1(
    p_user, p_session, p_client_id, p_organization, p_origin, p_redirect_uri,
    p_method, p_code_hash, p_challenge
  ) THEN RETURN false; END IF;

  UPDATE public.account_mfa_registration_handoffs
  SET replaces_passkeys = true
  WHERE session_id = p_session AND method = 'passkey' AND code_hash = p_code_hash;
  RETURN FOUND;
END $$;

REVOKE ALL ON FUNCTION
  public.passkey_credential_is_active_internal(uuid,uuid),
  public.has_fresh_primary_passkey_internal(uuid,uuid,bigint),
  public.has_usable_account_password_internal(uuid),
  public.issue_passkey_replacement_handoff_v1(uuid,uuid,text,bigint,text,text,text,text,text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION
  public.issue_passkey_replacement_handoff_v1(uuid,uuid,text,bigint,text,text,text,text,text)
  TO service_role;
