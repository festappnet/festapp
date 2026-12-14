-- The application data schema is private; only audited public RPCs expose mail.
-- The shared public.email_messages queue remains the sole outbound transport.
CREATE SCHEMA mail;
REVOKE USAGE,CREATE ON SCHEMA mail FROM PUBLIC,anon,authenticated,service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA mail REVOKE ALL ON TABLES FROM PUBLIC,anon,authenticated,service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA mail REVOKE ALL ON SEQUENCES FROM PUBLIC,anon,authenticated,service_role;

-- Private by default. Only the RPCs below expose data to clients or the transport.
CREATE TABLE mail.webmail_settings (
 organization bigint PRIMARY KEY REFERENCES public.organizations(id) ON DELETE CASCADE,
 trash_retention_days integer NOT NULL DEFAULT 30 CHECK(trash_retention_days BETWEEN 1 AND 3650),
 mailbox_quota_bytes bigint NOT NULL DEFAULT 1073741824 CHECK(mailbox_quota_bytes BETWEEN 1048576 AND 1099511627776),
 enabled boolean NOT NULL DEFAULT false, receive boolean NOT NULL DEFAULT false,
 mobile_ios boolean NOT NULL DEFAULT false, mobile_android boolean NOT NULL DEFAULT false
);
CREATE TABLE mail.webmail_domains (
 domain text PRIMARY KEY CHECK (length(domain)<=253 AND domain ~ '^[a-z0-9][a-z0-9-]*(\.[a-z0-9][a-z0-9-]*)+$'),
 organization bigint NOT NULL REFERENCES mail.webmail_settings ON DELETE CASCADE,
 receive boolean NOT NULL DEFAULT false, send boolean NOT NULL DEFAULT false,
 UNIQUE (organization,domain)
);
CREATE TABLE mail.webmail_boxes (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization bigint NOT NULL REFERENCES mail.webmail_settings ON DELETE CASCADE,
 name text NOT NULL CHECK (length(name) BETWEEN 1 AND 160),
 used_bytes bigint NOT NULL DEFAULT 0 CHECK(used_bytes>=0),
 folders text[] NOT NULL DEFAULT '{}', labels text[] NOT NULL DEFAULT '{}',
 rules jsonb NOT NULL DEFAULT '[]', vacation text NOT NULL DEFAULT '', vacation_actor uuid,
 UNIQUE (organization,id)
);
CREATE TABLE mail.webmail_addresses (
 address text PRIMARY KEY CHECK (length(address)<=254 AND address ~ '^[a-z0-9._%+-]+@[a-z0-9.-]+$'),
 domain text GENERATED ALWAYS AS (split_part(address,'@',2)) STORED,
 organization bigint NOT NULL, mailbox uuid NOT NULL, is_primary boolean NOT NULL,
 FOREIGN KEY(organization,domain) REFERENCES mail.webmail_domains(organization,domain),
 FOREIGN KEY(organization,mailbox) REFERENCES mail.webmail_boxes(organization,id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX webmail_primary ON mail.webmail_addresses(mailbox) WHERE is_primary;
CREATE INDEX webmail_aliases ON mail.webmail_addresses(mailbox);
CREATE TABLE mail.webmail_members (
 mailbox uuid NOT NULL REFERENCES mail.webmail_boxes ON DELETE CASCADE,
 actor uuid NOT NULL REFERENCES public.user_info(id) ON DELETE CASCADE,
 manage boolean NOT NULL DEFAULT false, send_as text[] NOT NULL DEFAULT '{}',
 notify boolean NOT NULL DEFAULT true, extended_preview boolean NOT NULL DEFAULT false,
 signature text NOT NULL DEFAULT '',
 PRIMARY KEY(mailbox,actor)
);
CREATE INDEX webmail_access ON mail.webmail_members(actor);
CREATE TABLE mail.webmail_uploads (
 mailbox uuid NOT NULL REFERENCES mail.webmail_boxes ON DELETE CASCADE,
 id uuid NOT NULL, actor uuid NOT NULL, metadata jsonb NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY(mailbox,id)
);
CREATE TABLE mail.webmail_items (
 mailbox uuid NOT NULL REFERENCES mail.webmail_boxes ON DELETE CASCADE,
 id uuid NOT NULL, thread_id uuid NOT NULL, author uuid, changed_at timestamptz NOT NULL DEFAULT now(),
 folder text NOT NULL CHECK(length(folder) BETWEEN 1 AND 120), labels text[] NOT NULL DEFAULT '{}',
 kind text NOT NULL CHECK (kind IN ('received','draft','outgoing')),
 revision integer NOT NULL DEFAULT 1, content jsonb NOT NULL, deleted_at timestamptz,
 trashed_at timestamptz, purged_at timestamptz, incoming_bytes bigint NOT NULL DEFAULT 0 CHECK(incoming_bytes>=0),
 body_bytes bigint GENERATED ALWAYS AS (octet_length(content::text)) STORED,
 digest text, raw_key text, internet_id text, send_at timestamptz, reply_to_id uuid,
 from_name text CHECK (length(from_name) BETWEEN 1 AND 160),
 PRIMARY KEY(mailbox,id), UNIQUE(mailbox,digest)
);
CREATE INDEX webmail_thread ON mail.webmail_items(mailbox,thread_id,changed_at);
CREATE INDEX webmail_list ON mail.webmail_items(mailbox,changed_at DESC,id);
CREATE UNIQUE INDEX webmail_raw_object ON mail.webmail_items(raw_key) WHERE raw_key IS NOT NULL;
CREATE INDEX webmail_rfc_id ON mail.webmail_items(mailbox,internet_id);
CREATE TABLE mail.webmail_flags (
 mailbox uuid NOT NULL, item uuid NOT NULL, actor uuid NOT NULL REFERENCES public.user_info(id) ON DELETE CASCADE,
 seen boolean NOT NULL, starred boolean NOT NULL, PRIMARY KEY(mailbox,item,actor),
 FOREIGN KEY(mailbox,item) REFERENCES mail.webmail_items ON DELETE CASCADE
);
CREATE TABLE mail.webmail_deliveries (
 mailbox uuid NOT NULL, item uuid NOT NULL, revision integer NOT NULL, recipient text NOT NULL,
 queue_id uuid NOT NULL UNIQUE, PRIMARY KEY(mailbox,item,revision,recipient),
 FOREIGN KEY(mailbox,item) REFERENCES mail.webmail_items ON DELETE CASCADE
);
CREATE TABLE mail.webmail_audit (
 occurred_at timestamptz NOT NULL DEFAULT now(), organization bigint NOT NULL,
 actor uuid, action text NOT NULL, mailbox uuid, target text
);
ALTER TABLE mail.webmail_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_settings FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_domains ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_domains FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_boxes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_boxes FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_addresses ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_addresses FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_members ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_members FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_uploads ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_uploads FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_items FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_flags ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_flags FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_deliveries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_deliveries FROM PUBLIC,anon,authenticated,service_role;
ALTER TABLE mail.webmail_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_audit FROM PUBLIC,anon,authenticated,service_role;

-- R2 objects are detached transactionally. A failed deletion remains retryable.
CREATE TABLE mail.webmail_purge_jobs (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), object_key text NOT NULL UNIQUE,
 available_at timestamptz NOT NULL DEFAULT now(), attempts int NOT NULL DEFAULT 0
);
ALTER TABLE mail.webmail_purge_jobs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_purge_jobs FROM PUBLIC,anon,authenticated,service_role;
CREATE INDEX webmail_purge_due ON mail.webmail_purge_jobs(available_at,id);
CREATE INDEX webmail_trash ON mail.webmail_items(mailbox,trashed_at)
 WHERE folder='trash' AND purged_at IS NULL;
CREATE INDEX webmail_upload_age ON mail.webmail_uploads(mailbox,created_at);
CREATE INDEX webmail_attachment_refs ON mail.webmail_items USING gin ((content->'attachments') jsonb_path_ops)
 WHERE kind<>'received' AND purged_at IS NULL;
