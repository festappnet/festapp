-- Enable Google on the existing Velehrad web login used by the mail handoff.
BEGIN;
DO $$
BEGIN
  IF current_database() <> 'festapp_rehearsal_20260909220601'
    OR NOT EXISTS (
      SELECT 1 FROM public.organizations
      WHERE id = 8 AND data->>'APP_NAME' = 'Absolventský Velehrad'
        AND data->>'DEFAULT_URL' = 'https://app.absolventskyvelehrad.cz'
    ) THEN
    RAISE EXCEPTION 'Velehrad Google activation target mismatch';
  END IF;

  UPDATE public.external_login_clients SET enabled = true
    WHERE client_id = '8:web:https://app.absolventskyvelehrad.cz'
      AND organization = 8 AND platform = 'web' AND provisioned
      AND origin = 'https://app.absolventskyvelehrad.cz'
      AND redirect_uri = 'https://app.absolventskyvelehrad.cz/google-auth';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Existing Velehrad web client not found';
  END IF;
END $$;
COMMIT;
