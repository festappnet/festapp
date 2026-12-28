-- Event-owned webhook audit and worker identity storage, outside webhook table locks.
SET LOCAL lock_timeout='2s';

-- SOURCE: integration_webhooks/event_webhook_storage.sql
CREATE TABLE IF NOT EXISTS public.integration_webhook_audit (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), occasion bigint NOT NULL REFERENCES public.occasions(id) ON DELETE CASCADE,
 subscription uuid NOT NULL, actor uuid REFERENCES auth.users(id) ON DELETE SET NULL,
 actor_reference text,
 action text NOT NULL CHECK(action IN ('created','paused','resumed','secret_rotated','tested','deleted','disabled_by_receiver')),
 command uuid, detail jsonb NOT NULL DEFAULT '{}', at timestamptz NOT NULL DEFAULT clock_timestamp(),
 UNIQUE(occasion,command)
);
CREATE INDEX IF NOT EXISTS integration_webhook_audit_activity ON public.integration_webhook_audit(occasion,subscription,at DESC,id);
CREATE INDEX IF NOT EXISTS integration_webhook_audit_test_budget ON public.integration_webhook_audit(occasion,at DESC)
 WHERE action='tested';
CREATE TABLE IF NOT EXISTS public.event_webhook_worker_keys (
 key_id uuid PRIMARY KEY DEFAULT gen_random_uuid(), key_hash text NOT NULL UNIQUE CHECK(key_hash ~ '^[a-f0-9]{64}$'),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(), last_seen_at timestamptz, revoked_at timestamptz
);
ALTER TABLE public.integration_webhook_audit ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.event_webhook_worker_keys ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.integration_webhook_audit,public.event_webhook_worker_keys FROM PUBLIC,anon,authenticated,service_role;
