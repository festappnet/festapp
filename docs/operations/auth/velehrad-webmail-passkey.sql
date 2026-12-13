-- Publish the reviewed WebAuthn discovery document and Auth configuration first.
BEGIN;
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.external_login_clients, public.account_mfa_channel_methods IN SHARE ROW EXCLUSIVE MODE;

DO $$
DECLARE
  mail_origin constant text := 'https://mail.absolventskyvelehrad.cz';
  mail_client constant text := '8:web:' || mail_origin;
BEGIN
  IF current_database() <> 'festapp_rehearsal_20260909220601'
    OR NOT EXISTS (
      SELECT 1 FROM public.organizations
      WHERE id = 8 AND data->>'APP_NAME' = 'Absolventský Velehrad'
        AND data->>'DEFAULT_URL' = 'https://app.absolventskyvelehrad.cz'
    ) THEN
    RAISE EXCEPTION 'Velehrad authentication target mismatch';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.external_login_clients
    WHERE client_id = mail_client AND organization = 8 AND platform = 'web' AND provisioned
      AND origin = mail_origin AND redirect_uri = mail_origin || '/google-auth'
  ) THEN
    RAISE EXCEPTION 'The reviewed Velehrad Webmail client must be provisioned first';
  END IF;

  PERFORM public.set_mfa_channel_method_v1(mail_client, 'passkey', true, false, true);
END $$;

COMMIT;
