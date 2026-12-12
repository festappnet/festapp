-- Apply only after the reviewed relying-party origin change and isolated
-- registration/sign-in qualification for both web origins.
BEGIN;
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.external_login_clients, public.account_mfa_channel_methods IN SHARE ROW EXCLUSIVE MODE;

DO $$
DECLARE
  target record;
  client text;
  channel record;
BEGIN
  FOR target IN
    SELECT * FROM (VALUES
      (7, 'Hvězda Mořská', 'https://hvezdamorska.festapp.net'),
      (8, 'Absolventský Velehrad', 'https://app.absolventskyvelehrad.cz')
    ) AS targets(organization, name, origin)
    ORDER BY organization
  LOOP
    IF NOT EXISTS (
      SELECT FROM public.organizations
      WHERE id = target.organization AND data->>'APP_NAME' = target.name
        AND data->>'DEFAULT_URL' = target.origin
    ) THEN
      RAISE EXCEPTION 'Passkey organization mismatch for %', target.name;
    END IF;

    FOR channel IN
      SELECT * FROM (VALUES
        ('web', '/google-auth'), ('flutter-web', '/app/google-auth')
      ) AS channels(platform, callback)
    LOOP
      client := target.organization || ':' || channel.platform || ':' || target.origin;
      INSERT INTO public.external_login_clients
        (client_id, organization, platform, origin, redirect_uri, provisioned, enabled)
      VALUES (client, target.organization, channel.platform, target.origin,
        target.origin || channel.callback, true, false)
      ON CONFLICT (client_id) DO NOTHING;

      IF NOT EXISTS (
        SELECT FROM public.external_login_clients
        WHERE client_id = client AND organization = target.organization
          AND platform = channel.platform AND origin = target.origin
          AND redirect_uri = target.origin || channel.callback
      ) THEN
        RAISE EXCEPTION 'Passkey client mismatch for % (%)', target.name, channel.platform;
      END IF;

      IF EXISTS (
        SELECT FROM public.external_login_clients c
        JOIN public.account_mfa_channel_methods m USING (client_id)
        WHERE c.client_id = client AND NOT c.provisioned AND m.method <> 'passkey'
          AND (m.offer_enabled OR m.registration_enabled OR m.sign_in_enabled)
      ) THEN
        RAISE EXCEPTION 'Review inactive channel methods for % (%)', target.name, channel.platform;
      END IF;

      IF EXISTS (
        SELECT FROM public.account_mfa_channel_methods
        WHERE client_id = client AND method = 'passkey'
          AND (registration_pilot_user IS NOT NULL OR cardinality(additional_passkey_pilot_users) > 0)
      ) THEN
        RAISE EXCEPTION 'Review existing passkey pilot for % (%)', target.name, channel.platform;
      END IF;

      UPDATE public.external_login_clients SET provisioned = true
      WHERE client_id = client AND NOT provisioned;
      PERFORM public.set_mfa_channel_method_v1(client, 'passkey', true, true, true);
    END LOOP;
  END LOOP;
END $$;

COMMIT;
