-- Apply only after the reviewed relying-party origin change and isolated
-- registration/sign-in qualification for both Flutter web origins.
BEGIN;
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.external_login_clients, public.account_mfa_channel_methods IN SHARE ROW EXCLUSIVE MODE;

DO $$
DECLARE
  target record;
  client text;
BEGIN
  FOR target IN
    SELECT * FROM (VALUES
      (7, 'Hvězda Mořská', 'https://hvezdamorska.festapp.net'),
      (8, 'Absolventský Velehrad', 'https://app.absolventskyvelehrad.cz')
    ) AS targets(organization, name, origin)
    ORDER BY organization
  LOOP
    client := target.organization || ':flutter-web:' || target.origin;
    IF NOT EXISTS (
      SELECT FROM public.organizations
      WHERE id = target.organization AND data->>'APP_NAME' = target.name
        AND data->>'DEFAULT_URL' = target.origin
    ) THEN
      RAISE EXCEPTION 'Passkey organization mismatch for %', target.name;
    END IF;

    PERFORM 1 FROM public.external_login_clients
    WHERE client_id = client AND organization = target.organization
      AND platform = 'flutter-web' AND origin = target.origin
      AND redirect_uri = target.origin || '/app/google-auth' AND provisioned;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Passkey client mismatch for %', target.name;
    END IF;

    IF EXISTS (
      SELECT FROM public.account_mfa_channel_methods
      WHERE client_id = client AND method = 'passkey'
        AND (registration_pilot_user IS NOT NULL OR cardinality(additional_passkey_pilot_users) > 0)
    ) THEN
      RAISE EXCEPTION 'Review existing passkey pilot for % before enabling all accounts', target.name;
    END IF;
    PERFORM public.set_mfa_channel_method_v1(client, 'passkey', true, true, true);
  END LOOP;
END $$;

COMMIT;
