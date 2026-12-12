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
