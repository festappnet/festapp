-- Enable Google for the existing Flutter web client and the dedicated Webmail client.
BEGIN;
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.external_login_clients IN SHARE ROW EXCLUSIVE MODE;

DO $$
DECLARE
  app_origin constant text := 'https://app.absolventskyvelehrad.cz';
  mail_origin constant text := 'https://mail.absolventskyvelehrad.cz';
  mail_client constant text := '8:web:' || mail_origin;
BEGIN
  IF current_database() <> 'festapp_rehearsal_20260909220601'
    OR NOT EXISTS (
      SELECT 1 FROM public.organizations
      WHERE id = 8 AND data->>'APP_NAME' = 'Absolventský Velehrad'
        AND data->>'DEFAULT_URL' = app_origin
    ) THEN
    RAISE EXCEPTION 'Velehrad authentication target mismatch';
  END IF;

  UPDATE public.external_login_clients SET enabled = true
    WHERE client_id = '8:flutter-web:' || app_origin
      AND organization = 8 AND platform = 'flutter-web' AND provisioned
      AND origin = app_origin AND redirect_uri = app_origin || '/app/google-auth';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Existing Velehrad Flutter web client not found';
  END IF;

  INSERT INTO public.external_login_clients
    (client_id, organization, platform, origin, redirect_uri, provisioned, enabled)
  VALUES (mail_client, 8, 'web', mail_origin, mail_origin || '/google-auth', true, true)
  ON CONFLICT (client_id) DO NOTHING;

  UPDATE public.external_login_clients SET provisioned = true, enabled = true
    WHERE client_id = mail_client AND organization = 8 AND platform = 'web'
      AND origin = mail_origin AND redirect_uri = mail_origin || '/google-auth';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Existing Velehrad Webmail client does not match the reviewed origin';
  END IF;
END $$;

COMMIT;
