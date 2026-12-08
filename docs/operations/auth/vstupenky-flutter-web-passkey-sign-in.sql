-- Enable sign-in on the existing Flutter Web channel for the current web pilot.
-- Run on the verified canonical database before the vstupenky.online release.
BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
DECLARE
  v_web constant text := '3:web:https://vstupenky.online';
  v_flutter constant text := '3:flutter-web:https://vstupenky.online';
  v_pilot uuid;
  v_channel_count integer;
  v_flutter_policy public.account_mfa_channel_methods%ROWTYPE;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.organizations
    WHERE id = 3 AND data->>'APP_NAME' = 'vstupenky.online'
      AND data->>'DEFAULT_URL' = 'https://vstupenky.online'
  ) THEN
    RAISE EXCEPTION 'vstupenky.online organization mismatch';
  END IF;

  -- Lock both channel rows before validating and changing their method policy.
  PERFORM 1 FROM public.external_login_clients
  WHERE organization = 3 AND provisioned
    AND origin = 'https://vstupenky.online'
    AND ((client_id = v_web AND platform = 'web'
          AND redirect_uri = 'https://vstupenky.online/google-auth')
      OR (client_id = v_flutter AND platform = 'flutter-web'
          AND redirect_uri = 'https://vstupenky.online/app/google-auth'))
  ORDER BY client_id FOR UPDATE;
  GET DIAGNOSTICS v_channel_count = ROW_COUNT;
  IF v_channel_count <> 2 THEN
    RAISE EXCEPTION 'vstupenky.online passkey channel mismatch';
  END IF;

  SELECT registration_pilot_user INTO v_pilot
  FROM public.account_mfa_channel_methods
  WHERE client_id = v_web AND method = 'passkey' AND offer_enabled AND sign_in_enabled
  FOR UPDATE;
  IF v_pilot IS NULL THEN
    RAISE EXCEPTION 'Expected an enabled, account-scoped web passkey pilot';
  END IF;

  SELECT * INTO v_flutter_policy
  FROM public.account_mfa_channel_methods
  WHERE client_id = v_flutter AND method = 'passkey'
  FOR UPDATE;
  IF v_flutter_policy.registration_pilot_user IS DISTINCT FROM v_pilot
    AND (v_flutter_policy.registration_pilot_user IS NOT NULL
      OR v_flutter_policy.registration_enabled OR v_flutter_policy.sign_in_enabled) THEN
    RAISE EXCEPTION 'Flutter Web already has a different passkey policy';
  END IF;

  PERFORM public.set_passkey_pilot_user_v1(v_flutter, v_pilot);
  PERFORM public.set_mfa_channel_method_v1(
    v_flutter, 'passkey', true, coalesce(v_flutter_policy.registration_enabled, false), true
  );
END $$;

COMMIT;
