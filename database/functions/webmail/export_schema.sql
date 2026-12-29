ALTER TABLE public.account_passkey_primary_proofs ADD COLUMN code_challenge text;

-- The export generation is assigned by the mailbox manager role. A demotion and promotion rotate it.
ALTER TABLE mail.webmail_members ADD COLUMN export_grant uuid;

CREATE TABLE mail.webmail_exports (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization bigint NOT NULL,
 mailbox uuid NOT NULL,
 actor uuid NOT NULL,
 grant_id uuid NOT NULL,
 request_id uuid NOT NULL UNIQUE,
 scope jsonb NOT NULL,
 total int NOT NULL,
 state text NOT NULL DEFAULT 'queued' CHECK (state IN ('queued','running','ready','partial','failed','expired')),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 expires_at timestamptz NOT NULL DEFAULT (clock_timestamp()+interval '1 hour'),
 next_attempt_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 attempt int NOT NULL DEFAULT 0,
 lease uuid,
 lease_until timestamptz,
 object_key text,
 counts jsonb,
 failure text
);
CREATE INDEX webmail_exports_actor ON mail.webmail_exports(mailbox,actor,created_at DESC);
CREATE UNIQUE INDEX webmail_exports_active
 ON mail.webmail_exports(mailbox,actor) WHERE state IN ('queued','running');
CREATE INDEX webmail_exports_work ON mail.webmail_exports(next_attempt_at) WHERE state IN ('queued','running');
CREATE INDEX webmail_exports_expiry ON mail.webmail_exports(expires_at) WHERE state<>'expired';

CREATE TABLE mail.webmail_export_items (
 export_id uuid NOT NULL REFERENCES mail.webmail_exports(id) ON DELETE CASCADE,
 folder text NOT NULL,
 item uuid NOT NULL,
 revision int NOT NULL,
 message_at timestamptz NOT NULL,
 labels text[] NOT NULL,
 bcc_from text,
 written boolean NOT NULL DEFAULT false,
 PRIMARY KEY(export_id,folder,item)
);
CREATE TABLE mail.webmail_export_proofs (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization bigint NOT NULL,
 mailbox uuid NOT NULL,
 actor uuid NOT NULL,
 session_id uuid NOT NULL,
 grant_id uuid NOT NULL,
 scope jsonb NOT NULL,
 export_id uuid,
 requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 expires_at timestamptz NOT NULL DEFAULT (clock_timestamp()+interval '5 minutes'),
 verified_until timestamptz,
 passkey_challenge text UNIQUE,
 totp_challenge uuid UNIQUE,
 totp_bound_at timestamptz,
 proof_session uuid,
 proof_method text,
 proof_at timestamptz,
 used_at timestamptz,
 UNIQUE(proof_session,proof_method,proof_at)
);
CREATE INDEX webmail_export_proofs_access ON mail.webmail_export_proofs(export_id,session_id,verified_until);
CREATE INDEX webmail_export_proofs_expiry ON mail.webmail_export_proofs(expires_at);
CREATE TABLE mail.webmail_export_objects (
 object_key text PRIMARY KEY,
 upload_id text,
 delete_after timestamptz NOT NULL
);
CREATE INDEX webmail_export_objects_gc ON mail.webmail_export_objects(delete_after);

ALTER TABLE mail.webmail_exports ENABLE ROW LEVEL SECURITY;
ALTER TABLE mail.webmail_export_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE mail.webmail_export_proofs ENABLE ROW LEVEL SECURITY;
ALTER TABLE mail.webmail_export_objects ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_exports,mail.webmail_export_items,mail.webmail_export_proofs,
 mail.webmail_export_objects FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_export_grant_internal(p_org bigint,p_box uuid,p_actor uuid)
RETURNS uuid LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT m.export_grant FROM mail.webmail_members m JOIN mail.webmail_boxes b ON b.id=m.mailbox
 WHERE b.organization=p_org AND m.mailbox=p_box AND m.actor=p_actor
 AND public.can_manage_webmail(p_box,p_actor);
$$;
REVOKE ALL ON FUNCTION public.webmail_export_grant_internal(bigint,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Folder settings can remove a name while messages still occupy that folder.
-- All Mail can still reach those messages, so keep them visible in export scope.
CREATE OR REPLACE FUNCTION public.webmail_export_folders_internal(b mail.webmail_boxes)
RETURNS text[] LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT ARRAY(
  SELECT f FROM unnest(ARRAY['inbox','sent','archive','spam','trash']||b.folders) f
  WHERE f NOT IN ('outbox','drafts','starred')
  UNION
  SELECT DISTINCT i.folder FROM mail.webmail_items i WHERE i.mailbox=b.id AND i.deleted_at IS NULL
   AND i.kind IN ('received','outgoing') AND i.folder NOT IN ('outbox','drafts','starred')
  ORDER BY 1);
$$;
REVOKE ALL ON FUNCTION public.webmail_export_folders_internal(mail.webmail_boxes) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_export_scope_internal(b mail.webmail_boxes,p_scope jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE folders text[]; allowed text[]; first_day date; last_day date;
BEGIN
 allowed:=public.webmail_export_folders_internal(b);
 IF jsonb_typeof(p_scope) IS DISTINCT FROM 'object' OR (p_scope-'folders'-'from'-'to')<>'{}'::jsonb
  OR (p_scope ? 'folders' AND jsonb_typeof(p_scope->'folders') IS DISTINCT FROM 'array')
  OR (p_scope->>'from' IS NOT NULL AND p_scope->>'from' !~ '^\d{4}-\d{2}-\d{2}$')
  OR (p_scope->>'to' IS NOT NULL AND p_scope->>'to' !~ '^\d{4}-\d{2}-\d{2}$')
 THEN RAISE invalid_parameter_value USING MESSAGE='webmail_export_scope'; END IF;
 first_day:=(p_scope->>'from')::date;
 last_day:=(p_scope->>'to')::date;
 folders:=CASE WHEN p_scope ? 'folders' THEN ARRAY(SELECT DISTINCT value FROM jsonb_array_elements_text(p_scope->'folders') ORDER BY value)
  ELSE ARRAY(SELECT DISTINCT f FROM unnest(allowed) f
    WHERE f NOT IN ('trash','spam','outbox','drafts') ORDER BY f) END;
 IF first_day>last_day OR cardinality(folders) NOT BETWEEN 1 AND 1000 OR array_position(folders,NULL) IS NOT NULL
  OR EXISTS(SELECT FROM unnest(folders) f WHERE f NOT IN (SELECT unnest(allowed)) OR f IN ('outbox','drafts'))
 THEN RAISE invalid_parameter_value USING MESSAGE='webmail_export_scope'; END IF;
 RETURN jsonb_build_object('folders',folders,'from',first_day,'to',last_day);
END $$;
REVOKE ALL ON FUNCTION public.webmail_export_scope_internal(mail.webmail_boxes,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- Stored folders own archive placement. Sent status is the existing delivery
-- projection. changed_at is the original arrival/import date or submission date;
-- moving a message does not change it.
CREATE OR REPLACE FUNCTION public.webmail_export_selection_internal(p_box uuid,p_actor uuid,p_scope jsonb)
RETURNS TABLE(folder text,item uuid,revision int,message_at timestamptz,labels text[],bcc_from text,estimated_bytes bigint)
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT CASE WHEN i.folder='outbox' THEN 'sent' ELSE i.folder END,i.id,i.revision,i.changed_at,
  ARRAY(SELECT DISTINCT label FROM unnest(i.labels||ARRAY(
    SELECT value FROM jsonb_array_elements_text(coalesce(i.content->'gmailLabels','[]')))) label ORDER BY label),
  CASE WHEN (i.kind='received' OR i.folder IN ('sent','outbox')) AND jsonb_array_length(coalesce(i.content->'bcc','[]'))>0
   AND public.webmail_sent_copy_internal(i) THEN lower(i.content->>'from') END,
  CASE WHEN i.kind='received' THEN i.incoming_bytes ELSE i.body_bytes*2+coalesce(
   (SELECT sum((a->>'size')::bigint*2) FROM jsonb_array_elements(i.content->'attachments') a),0) END + 2048
 FROM mail.webmail_items i
 WHERE i.mailbox=p_box AND i.deleted_at IS NULL AND i.purged_at IS NULL
  AND i.kind IN ('received','outgoing') AND i.folder<>'drafts'
  AND (p_scope->'folders') ? (CASE WHEN i.folder='outbox' THEN 'sent' ELSE i.folder END)
  AND (p_scope->>'from' IS NULL OR i.changed_at>=((p_scope->>'from')::date::timestamp AT TIME ZONE 'UTC'))
  AND (p_scope->>'to' IS NULL OR i.changed_at<(((p_scope->>'to')::date+1)::timestamp AT TIME ZONE 'UTC'))
  AND (i.kind='received' OR EXISTS (
   SELECT FROM public.webmail_delivery_internal(i.mailbox,i.id,i.revision,i.send_at,'outbox') d WHERE d.folder='sent'))
 ORDER BY i.id LIMIT 20001;
$$;
REVOKE ALL ON FUNCTION public.webmail_export_selection_internal(uuid,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_export_status_internal(j mail.webmail_exports)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',j.id,'scope',j.scope,'total',j.total,'createdAt',j.created_at,'expiresAt',j.expires_at,
  'state',CASE WHEN j.expires_at<=clock_timestamp() THEN 'expired' ELSE j.state END,'counts',j.counts,'failure',j.failure);
$$;
REVOKE ALL ON FUNCTION public.webmail_export_status_internal(mail.webmail_exports) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_export_content_valid_internal(j mail.webmail_exports)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT NOT EXISTS (
  SELECT FROM mail.webmail_export_items r
  LEFT JOIN mail.webmail_items i ON (i.mailbox,i.id,i.revision)=(j.mailbox,r.item,r.revision)
   AND i.deleted_at IS NULL AND i.purged_at IS NULL
  WHERE r.export_id=j.id AND r.written AND
   (i.id IS NULL
    OR (i.kind='received' AND j.state IN ('ready','partial') AND j.counts->'originalHeadersChecked' IS DISTINCT FROM 'true'::jsonb)
    OR (r.bcc_from IS NOT NULL AND NOT public.webmail_sent_copy_internal(i))));
$$;
REVOKE ALL ON FUNCTION public.webmail_export_content_valid_internal(mail.webmail_exports) FROM PUBLIC,anon,authenticated,service_role;
