-- Scope direct Android Google proofs to operator-provisioned clients.
SET LOCAL lock_timeout='2s';

-- SOURCE: users/google_auth_android_native.sql
ALTER TABLE public.external_login_clients
  ADD COLUMN native_google_android_client_id text
    CONSTRAINT external_login_client_native_google_android
    CHECK (
      native_google_android_client_id IS NULL
      OR (
        platform = 'android'
        AND native_google_android_client_id ~ '^[0-9]+-[A-Za-z0-9_-]+[.]apps[.]googleusercontent[.]com$'
      )
    );
