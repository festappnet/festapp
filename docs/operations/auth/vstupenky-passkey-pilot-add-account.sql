-- Apply only after the pilot-members migration and compatible Auth ingress.
-- Invoke with psql -v passkey_pilot_user=<independently verified account UUID>.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '5s';
SELECT set_config('festapp.passkey_pilot_user', :'passkey_pilot_user', true) IS NOT NULL AS input_set;

DO $$
DECLARE
  v_user uuid := current_setting('festapp.passkey_pilot_user')::uuid;
  v_web constant text := '3:web:https://vstupenky.online';
  v_flutter constant text := '3:flutter-web:https://vstupenky.online';
  v_primary uuid;
BEGIN
  IF NOT EXISTS (
    SELECT FROM public.organizations
    WHERE id = 3 AND data->>'APP_NAME' = 'vstupenky.online'
      AND data->>'DEFAULT_URL' = 'https://vstupenky.online'
  ) OR NOT EXISTS (
    SELECT FROM public.organization_users r
    JOIN public.user_info p ON p.id = r."user" AND p.organization = r.organization
    JOIN auth.users u ON u.id = p.id AND u.deleted_at IS NULL AND NOT u.is_anonymous
    WHERE r.organization = 3 AND r.is_admin AND p.id = v_user
  ) THEN
    RAISE EXCEPTION 'Invalid vstupenky.online pilot account';
  END IF;

  -- Lock both channel policies before checking and adding any membership.
  PERFORM FROM public.account_mfa_channel_methods
  WHERE client_id IN (v_web, v_flutter) AND method = 'passkey'
  ORDER BY client_id FOR UPDATE;
  SELECT registration_pilot_user INTO v_primary
  FROM public.account_mfa_channel_methods WHERE client_id = v_web AND method = 'passkey';

  IF v_primary IS NULL OR v_primary = v_user OR 2 <> (
    SELECT count(*) FROM public.external_login_clients c
    JOIN public.account_mfa_channel_methods m USING (client_id)
    WHERE c.organization = 3 AND c.provisioned AND c.origin = 'https://vstupenky.online'
      AND ((c.client_id = v_web AND c.platform = 'web' AND m.registration_enabled
            AND c.redirect_uri = 'https://vstupenky.online/google-auth')
        OR (c.client_id = v_flutter AND c.platform = 'flutter-web' AND NOT m.registration_enabled
            AND c.redirect_uri = 'https://vstupenky.online/app/google-auth'))
      AND m.method = 'passkey' AND m.offer_enabled AND m.sign_in_enabled
      AND m.registration_pilot_user = v_primary
      AND m.additional_passkey_pilot_users <@ ARRAY[v_user]
  ) THEN
    RAISE EXCEPTION 'Unexpected vstupenky.online passkey channel policy';
  END IF;

  PERFORM public.set_additional_passkey_pilot_users_v1(v_web, ARRAY[v_user]);
  PERFORM public.set_additional_passkey_pilot_users_v1(v_flutter, ARRAY[v_user]);
END $$;

COMMIT;
