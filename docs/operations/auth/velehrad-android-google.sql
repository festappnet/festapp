-- Apply only after the Velehrad Android rollout gates in google-sign-in.md.
BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
DECLARE
  app_origin constant text := 'https://app.absolventskyvelehrad.cz';
BEGIN
  IF current_database() <> 'festapp_rehearsal_20260909220601' THEN
    RAISE EXCEPTION 'Velehrad Google activation database mismatch';
  END IF;

  PERFORM 1 FROM public.organizations
    WHERE id = 8 AND data->>'APP_NAME' = 'Absolventský Velehrad'
      AND data->>'DEFAULT_URL' = app_origin
      AND data @> '{"IS_GOOGLE_LOGIN_ENABLED": true}'::jsonb
    FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Velehrad organization or Google policy mismatch';
  END IF;

  UPDATE public.external_login_clients
    SET enabled = true
    WHERE client_id = '8:android:' || app_origin
      AND organization = 8 AND platform = 'android' AND provisioned
      AND origin = app_origin AND redirect_uri = app_origin || '/app/google-auth';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Velehrad Android client registration mismatch';
  END IF;
END $$;

COMMIT;
