-- Add private, reauthenticated mailbox exports.

-- SOURCE: webmail/export_schema.sql
ALTER TABLE public.account_passkey_primary_proofs ADD COLUMN code_challenge text;

-- An explicit grant has a generation. Revocation and regrant never revive an archive.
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
 AND public.can_read_webmail(p_box,p_actor);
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
  CASE WHEN i.kind='outgoing' AND i.folder IN ('sent','outbox') AND jsonb_array_length(coalesce(i.content->'bcc','[]'))>0
   AND public.can_send_webmail(p_box,p_actor,i.content->>'from') THEN i.content->>'from' END,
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
   (i.id IS NULL OR (r.bcc_from IS NOT NULL AND NOT public.can_send_webmail(j.mailbox,j.actor,r.bcc_from))));
$$;
REVOKE ALL ON FUNCTION public.webmail_export_content_valid_internal(mail.webmail_exports) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: webmail/export.sql
-- Proof time comes from both signed GoTrue AMR and the corresponding live row.
-- Account-security assurance checks the factor, account policy and brokered
-- WebAuthn UV proof. A password-only assurance decision is insufficient here.
CREATE OR REPLACE FUNCTION public.webmail_export_proof_internal(p mail.webmail_export_proofs)
RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE
 v_session uuid:=(auth.jwt()->>'session_id')::uuid; account_org bigint; method text; proved_at timestamptz;
BEGIN
 IF p.actor IS DISTINCT FROM auth.uid() OR p.verified_until IS NOT NULL OR p.expires_at<=clock_timestamp()
  OR p.grant_id IS DISTINCT FROM public.webmail_export_grant_internal(p.organization,p.mailbox,p.actor)
  OR NOT EXISTS(SELECT FROM auth.sessions s WHERE s.id=p.session_id AND s.user_id=p.actor
    AND (s.not_after IS NULL OR s.not_after>clock_timestamp()))
 THEN RETURN false; END IF;
 SELECT organization INTO account_org FROM public.user_info WHERE id=p.actor;
 IF public.get_account_assurance_v1(account_org,true) IS DISTINCT FROM 'allowed' THEN RETURN false; END IF;
 SELECT a.authentication_method,a.updated_at INTO method,proved_at
 FROM auth.mfa_amr_claims a JOIN auth.sessions s ON s.id=a.session_id
 JOIN LATERAL jsonb_array_elements(auth.jwt()->'amr') claim ON claim->>'method'=a.authentication_method
 WHERE a.session_id=v_session AND a.updated_at>p.requested_at AND a.updated_at<=clock_timestamp()
  AND CASE WHEN claim->>'timestamp' ~ '^\d{1,12}$' THEN (claim->>'timestamp')::bigint END
    BETWEEN floor(extract(epoch FROM p.requested_at)) AND floor(extract(epoch FROM clock_timestamp()))
  AND ((a.authentication_method='passkey' AND s.created_at>p.requested_at AND EXISTS (
   SELECT FROM public.account_passkey_primary_proofs proof WHERE proof.session_id=s.id AND proof.organization=account_org
    AND proof.code_challenge=p.passkey_challenge))
   OR (a.authentication_method='totp' AND s.id=p.session_id AND s.aal::text='aal2' AND EXISTS (
    SELECT FROM auth.mfa_factors f JOIN auth.mfa_challenges c ON c.factor_id=f.id
    WHERE f.id=s.factor_id AND f.user_id=p.actor AND f.status='verified' AND f.factor_type='totp'
     AND c.id=p.totp_challenge AND c.verified_at>p.totp_bound_at AND a.updated_at>p.totp_bound_at
     AND abs(extract(epoch FROM c.verified_at-a.updated_at))<5)))
 ORDER BY a.updated_at DESC LIMIT 1;
 IF NOT FOUND THEN RETURN false; END IF;
 UPDATE mail.webmail_export_proofs SET proof_session=v_session,proof_method=method,proof_at=proved_at,
  verified_until=least(proved_at+interval '5 minutes',clock_timestamp()+interval '5 minutes')
 WHERE id=p.id;
 RETURN true;
EXCEPTION WHEN unique_violation THEN RETURN false;
END $$;
REVOKE ALL ON FUNCTION public.webmail_export_proof_internal(mail.webmail_export_proofs) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.can_manage_webmail_export_access(p_org bigint,p_box uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.can_manage_organization_settings(p_org) AND EXISTS(
  SELECT FROM mail.webmail_boxes WHERE id=p_box AND organization=p_org);
$$;
REVOKE ALL ON FUNCTION public.can_manage_webmail_export_access(bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_export(p_action text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 who uuid:=auth.uid(); sid uuid; org bigint; box uuid; v_grant uuid; candidate uuid;
 b mail.webmail_boxes; p mail.webmail_export_proofs; j mail.webmail_exports;
 scope jsonb; v_total int; size_bytes bigint; metadata_bytes bigint; result jsonb;
BEGIN
 IF public.get_account_assurance_v1() IS DISTINCT FROM 'allowed' THEN
  RAISE insufficient_privilege USING MESSAGE='webmail_export_denied';
 END IF;
 sid:=(auth.jwt()->>'session_id')::uuid;
 IF p_action='cancel_proof' THEN
  UPDATE mail.webmail_export_proofs SET expires_at=least(expires_at,clock_timestamp()),verified_until=NULL
   WHERE id=(p_data->>'challenge')::uuid AND actor=who AND session_id=sid AND used_at IS NULL;
  RETURN '{"ok":true}';
 END IF;
 IF p_action IN ('bind_passkey','bind_totp') THEN
  SELECT * INTO p FROM mail.webmail_export_proofs WHERE id=(p_data->>'challenge')::uuid AND actor=who AND session_id=sid FOR UPDATE;
  IF NOT FOUND OR p.expires_at<=clock_timestamp() OR p.verified_until IS NOT NULL
   OR p.grant_id IS DISTINCT FROM public.webmail_export_grant_internal(p.organization,p.mailbox,who)
  THEN RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required'; END IF;
  IF p_action='bind_passkey' AND coalesce(p_data->>'codeChallenge','') ~ '^[A-Za-z0-9_-]{43}$' THEN
   UPDATE mail.webmail_export_proofs SET passkey_challenge=p_data->>'codeChallenge' WHERE id=p.id;
  ELSIF p_action='bind_totp' AND EXISTS(
   SELECT FROM auth.mfa_challenges c JOIN auth.mfa_factors f ON c.factor_id=f.id
    WHERE c.id=(p_data->>'factorChallenge')::uuid AND c.verified_at IS NULL AND c.created_at>=p.requested_at
     AND f.user_id=who AND f.status='verified' AND f.factor_type='totp')
  THEN
   UPDATE mail.webmail_export_proofs SET totp_challenge=(p_data->>'factorChallenge')::uuid,totp_bound_at=clock_timestamp() WHERE id=p.id;
  ELSE
   RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required';
  END IF;
  RETURN '{"ok":true}';
 END IF;
 IF p_action='verify' THEN
  SELECT * INTO p FROM mail.webmail_export_proofs WHERE id=(p_data->>'challenge')::uuid AND actor=who FOR UPDATE;
  IF NOT FOUND OR NOT public.webmail_export_proof_internal(p) THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required';
  END IF;
  RETURN '{"ok":true}';
 END IF;

 org:=(p_data->>'organization')::bigint;
 box:=(p_data->>'mailboxId')::uuid;
 IF p_action IN ('access_list','access_set') THEN
  IF public.can_manage_webmail_export_access(org,box) IS DISTINCT FROM true THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_denied';
  END IF;
  IF p_action='access_list' THEN
   RETURN coalesce((SELECT jsonb_agg(actor) FROM mail.webmail_members m WHERE m.mailbox=box AND m.export_grant IS NOT NULL),'[]');
  END IF;
  candidate:=(p_data->>'userId')::uuid;
  IF candidate IS NULL OR candidate=who OR jsonb_typeof(p_data->'allowed') IS DISTINCT FROM 'boolean' THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_denied';
  END IF;
  UPDATE mail.webmail_members m SET export_grant=CASE WHEN (p_data->>'allowed')::boolean
    THEN coalesce(m.export_grant,gen_random_uuid()) END
   WHERE m.mailbox=box AND m.actor=candidate;
  IF NOT FOUND THEN RAISE insufficient_privilege USING MESSAGE='webmail_export_denied'; END IF;
  INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target)
   VALUES(org,who,'export_access',box,jsonb_build_object('member',candidate,'allowed',p_data->'allowed')::text);
  RETURN '{"ok":true}';
 END IF;

 v_grant:=public.webmail_export_grant_internal(org,box,who);
 IF p_action='available' THEN RETURN to_jsonb(v_grant IS NOT NULL); END IF;
 IF v_grant IS NULL THEN RAISE insufficient_privilege USING MESSAGE='webmail_export_denied'; END IF;
 IF p_action='folders' THEN
  SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box AND organization=org;
  RETURN to_jsonb(public.webmail_export_folders_internal(b));
 END IF;
 IF p_action='list' THEN
  RETURN coalesce((SELECT jsonb_agg(public.webmail_export_status_internal(x) ORDER BY x.created_at DESC) FROM (
   SELECT * FROM mail.webmail_exports e WHERE e.organization=org AND e.mailbox=box AND e.actor=who
    AND e.grant_id=v_grant ORDER BY created_at DESC LIMIT 10) x),'[]');
 END IF;
 IF p_action IN ('begin_download','authorize','cancel') THEN
  SELECT * INTO j FROM mail.webmail_exports e WHERE e.id=(p_data->>'exportId')::uuid
   AND (e.organization,e.mailbox,e.actor,e.grant_id)=(org,box,who,v_grant);
  IF NOT FOUND THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_denied';
  END IF;
  IF p_action='cancel' THEN
   IF j.state='expired' THEN RETURN '{"ok":true}'; END IF;
   UPDATE mail.webmail_exports SET state='expired',expires_at=clock_timestamp(),lease_until=NULL
    WHERE id=j.id;
   UPDATE mail.webmail_export_objects SET delete_after=clock_timestamp()+CASE WHEN j.state='running' THEN interval '20 minutes' ELSE interval '0' END WHERE object_key=j.object_key;
   DELETE FROM mail.webmail_export_items WHERE export_id=j.id;
   RETURN '{"ok":true}';
  END IF;
  IF j.expires_at<=clock_timestamp() OR j.state NOT IN ('ready','partial') OR j.object_key IS NULL OR NOT public.webmail_export_content_valid_internal(j) THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_denied';
  END IF;
  IF EXISTS(SELECT FROM mail.webmail_export_proofs v WHERE v.export_id=j.id AND v.session_id=sid
   AND v.actor=who AND v.organization=org AND v.mailbox=box AND v.grant_id=v_grant
   AND v.scope=j.scope AND v.verified_until>clock_timestamp()) THEN
   IF p_action='begin_download' THEN RETURN '{"verified":true}'; END IF;
   INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target)
    VALUES(org,who,'export_download',box,jsonb_build_object('export',j.id,'scope',j.scope,'counts',j.counts)::text);
   RETURN jsonb_build_object('lease',j.lease);
  END IF;
  IF p_action='authorize' THEN RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required'; END IF;
  scope:=j.scope;
  v_total:=j.total;
 ELSIF p_action='begin_create' THEN
  SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box AND organization=org;
  scope:=public.webmail_export_scope_internal(b,p_data->'scope');
  SELECT count(*),coalesce(sum(s.estimated_bytes),0),coalesce(sum(octet_length(to_jsonb(s.labels)::text)),0) INTO v_total,size_bytes,metadata_bytes
  FROM public.webmail_export_selection_internal(box,who,scope) s;
  IF v_total>20000 OR size_bytes>1800000000 OR metadata_bytes>8000000 THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_export_too_large';
  END IF;
 ELSIF p_action='create' THEN
  SELECT * INTO p FROM mail.webmail_export_proofs v WHERE v.id=(p_data->>'challenge')::uuid
   AND (v.organization,v.mailbox,v.actor,v.session_id,v.grant_id)=(org,box,who,sid,v_grant) FOR UPDATE;
  IF NOT FOUND OR p.verified_until IS NULL OR p.verified_until<=clock_timestamp() THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required';
  END IF;
  IF p.used_at IS NOT NULL THEN
   SELECT * INTO j FROM mail.webmail_exports WHERE request_id=p.id;
   IF FOUND THEN RETURN public.webmail_export_status_internal(j); END IF;
   RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required';
  END IF;
  IF p.export_id IS NOT NULL THEN RAISE insufficient_privilege USING MESSAGE='webmail_export_proof_required'; END IF;

  -- Serialize against membership edits and duplicate active jobs for this actor.
  PERFORM 1 FROM mail.webmail_members m WHERE m.mailbox=box AND m.actor=who AND m.export_grant=v_grant FOR UPDATE;
  IF NOT FOUND OR v_grant IS DISTINCT FROM public.webmail_export_grant_internal(org,box,who) THEN
   RAISE insufficient_privilege USING MESSAGE='webmail_export_denied';
  END IF;
  UPDATE mail.webmail_exports e SET state='expired',expires_at=clock_timestamp()
    WHERE (e.mailbox,e.actor)=(box,who) AND e.state IN ('queued','running')
     AND (e.expires_at<=clock_timestamp() OR e.grant_id<>v_grant);
  IF EXISTS(SELECT FROM mail.webmail_exports e WHERE (e.mailbox,e.actor)=(box,who) AND e.state IN ('queued','running')) THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_export_active';
  END IF;
  IF (SELECT count(*) FROM mail.webmail_exports e WHERE (e.mailbox,e.actor)=(box,who)
      AND e.state IN ('ready','partial') AND e.expires_at>clock_timestamp())>=3 THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_export_active';
  END IF;

  INSERT INTO mail.webmail_exports(organization,mailbox,actor,grant_id,request_id,scope,total)
   VALUES(org,box,who,v_grant,p.id,p.scope,0) RETURNING * INTO j;
  WITH selected AS MATERIALIZED (SELECT * FROM public.webmail_export_selection_internal(box,who,p.scope)),
   snapshot AS (INSERT INTO mail.webmail_export_items(export_id,folder,item,revision,message_at,labels,bcc_from)
    SELECT j.id,s.folder,s.item,s.revision,s.message_at,s.labels,s.bcc_from FROM selected s)
   SELECT count(*),coalesce(sum(estimated_bytes),0),coalesce(sum(octet_length(to_jsonb(labels)::text)),0) INTO v_total,size_bytes,metadata_bytes FROM selected;
  IF v_total>20000 OR size_bytes>1800000000 OR metadata_bytes>8000000 THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_export_too_large';
  END IF;
  UPDATE mail.webmail_exports SET total=v_total WHERE id=j.id RETURNING * INTO j;
  UPDATE mail.webmail_export_proofs SET used_at=clock_timestamp(),export_id=j.id WHERE id=p.id;
  INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target)
   VALUES(org,who,'export_create',box,jsonb_build_object('export',j.id,'scope',j.scope,'total',j.total)::text);
  RETURN public.webmail_export_status_internal(j);
 ELSE
  RAISE invalid_parameter_value USING MESSAGE='webmail_export_action';
 END IF;
 -- Bound outstanding challenges and the cost of speculative previews.
 PERFORM pg_advisory_xact_lock(hashtextextended('webmail-export-challenge:'||who,0));
 IF (SELECT count(*) FROM mail.webmail_export_proofs v WHERE v.actor=who AND v.expires_at>clock_timestamp())>=20 THEN
  RAISE invalid_parameter_value USING MESSAGE='webmail_export_active';
 END IF;
 INSERT INTO mail.webmail_export_proofs(organization,mailbox,actor,session_id,grant_id,scope,export_id)
  VALUES(org,box,who,sid,v_grant,scope,j.id) RETURNING * INTO p;
 SELECT jsonb_build_object('challenge',p.id,'scope',p.scope,'total',v_total,'expiresAt',p.expires_at,
  'accountOrganization',u.organization,'accountId',who) INTO result FROM public.user_info u WHERE u.id=who;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.webmail_export(text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.webmail_export(text,jsonb) TO authenticated;

-- SOURCE: user_permissions/account_passkey_sign_in.sql
CREATE OR REPLACE FUNCTION public.exchange_passkey_sign_in_v1(
  p_client_id text, p_organization bigint, p_origin text, p_code_hash text, p_code_challenge text
)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE v_sealed text; v_session uuid; v_challenge text;
BEGIN
  PERFORM public.require_service_role();
  DELETE FROM public.account_passkey_sign_in_attempts a
  USING auth.sessions s, public.user_info ui
  WHERE a.client_id = p_client_id AND a.organization = p_organization AND a.origin = p_origin
    AND a.code_hash = p_code_hash AND a.code_challenge = p_code_challenge
    AND a.expires_at > clock_timestamp() AND a.session_id = s.id
    AND s.user_id = ui.id AND ui.organization = a.organization
    AND s.aal::text = 'aal1' AND s.oauth_client_id IS NULL
    AND (s.not_after IS NULL OR s.not_after > clock_timestamp())
    AND EXISTS (
      SELECT FROM auth.mfa_amr_claims amr WHERE amr.session_id = s.id
        AND amr.authentication_method = 'passkey'
    )
    AND CASE WHEN a.credential_id IS NOT NULL THEN
      public.passkey_credential_is_active_internal(s.user_id, a.credential_id)
    ELSE NOT EXISTS (
      SELECT FROM public.account_passkey_replacement_fences fence WHERE fence.user_id = s.user_id
    ) END
    AND NOT EXISTS (SELECT FROM public.account_mfa_recovery_holds h WHERE h.user_id = s.user_id)
    AND public.resolve_mfa_channel_policy_v1(a.client_id, a.organization, a.origin, a.redirect_uri)
          ->'methods'->'passkey' @> jsonb_build_object('signIn', true, 'signInRevision', a.sign_in_revision)
  RETURNING a.sealed_session, s.id, a.code_challenge INTO v_sealed, v_session, v_challenge;
  IF v_session IS NOT NULL THEN
    INSERT INTO public.account_passkey_primary_proofs(session_id, organization, code_challenge)
      VALUES (v_session, p_organization, v_challenge);
    DELETE FROM public.account_passkey_recovery_pending_login
      WHERE user_id=(SELECT user_id FROM auth.sessions WHERE id=v_session);
  END IF;
  RETURN v_sealed;
END $$;

-- SOURCE: webmail/export_worker.sql
CREATE OR REPLACE FUNCTION public.webmail_export_worker(p_action text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 j mail.webmail_exports; tid uuid; token uuid; object_path text; batch jsonb;
 failed_reason text; v_counts jsonb; complete_state text; deadline timestamptz;
BEGIN
 PERFORM public.require_service_role();
 IF p_action='sweep' THEN
  -- Use SKIP LOCKED so routine expiry never blocks creation or completion.
  WITH expired AS (
   SELECT id FROM mail.webmail_exports e
   WHERE e.state<>'expired' AND (e.expires_at<=clock_timestamp()
    OR e.grant_id IS DISTINCT FROM public.webmail_export_grant_internal(e.organization,e.mailbox,e.actor)
    OR (e.state IN ('ready','partial') AND NOT public.webmail_export_content_valid_internal(e)))
   ORDER BY e.expires_at LIMIT 50 FOR UPDATE SKIP LOCKED
  ), updated AS (
   UPDATE mail.webmail_exports e SET state='expired',expires_at=least(e.expires_at,clock_timestamp()),lease_until=NULL
   FROM expired WHERE e.id=expired.id RETURNING e.id,e.object_key,e.state AS current_state
  ), items AS (
   DELETE FROM mail.webmail_export_items r USING updated u WHERE r.export_id=u.id
  )
  UPDATE mail.webmail_export_objects o SET delete_after=least(o.delete_after,clock_timestamp()+
    CASE WHEN o.upload_id IS NOT NULL THEN interval '20 minutes' ELSE interval '0' END)
   FROM updated u WHERE o.object_key=u.object_key;
  DELETE FROM mail.webmail_export_proofs WHERE id IN (
   SELECT id FROM mail.webmail_export_proofs v
   WHERE greatest(v.expires_at,v.verified_until)<=clock_timestamp() LIMIT 500);
  DELETE FROM mail.webmail_exports WHERE id IN (
   SELECT id FROM mail.webmail_exports e
   WHERE e.expires_at<clock_timestamp()-interval '7 days' LIMIT 100);
  RETURN jsonb_build_object('queued',coalesce((
    SELECT jsonb_agg(q.id) FROM (SELECT e.id FROM mail.webmail_exports e
     WHERE e.expires_at>clock_timestamp() AND (e.state='queued' OR (e.state='running' AND e.lease_until<=clock_timestamp()))
     AND e.next_attempt_at<=clock_timestamp() ORDER BY e.next_attempt_at LIMIT 8) q),'[]'),
   'delete',coalesce((SELECT jsonb_agg(jsonb_build_object('key',q.object_key,'uploadId',q.upload_id)) FROM (
    SELECT object_key,upload_id FROM mail.webmail_export_objects WHERE delete_after<=clock_timestamp() ORDER BY delete_after LIMIT 50) q),'[]'));
 ELSIF p_action='deleted' THEN
  DELETE FROM mail.webmail_export_objects WHERE object_key=p_data->>'key' AND delete_after<=clock_timestamp();
  RETURN '{"ok":true}';
 END IF;

 tid:=(p_data->>'id')::uuid;
 token:=(p_data->>'lease')::uuid;
 SELECT * INTO j FROM mail.webmail_exports e WHERE e.id=tid FOR UPDATE;
 IF NOT FOUND OR j.expires_at<=clock_timestamp() OR
   j.grant_id IS DISTINCT FROM public.webmail_export_grant_internal(j.organization,j.mailbox,j.actor)
 THEN RETURN NULL; END IF;
 IF p_action='claim' THEN
  IF j.next_attempt_at>clock_timestamp() OR NOT (j.state='queued' OR (j.state='running' AND j.lease_until<=clock_timestamp()))
   THEN RETURN NULL; END IF;
  IF j.attempt>=3 THEN
   UPDATE mail.webmail_exports SET state='failed',failure='processing',lease_until=NULL WHERE id=tid;
   DELETE FROM mail.webmail_export_items WHERE export_id=tid;
   RETURN NULL;
  END IF;
  token:=gen_random_uuid();
  object_path:='mail-exports/v1/'||j.id||'/'||token||'.zip';
  -- Leave enough time for a queue consumer to exit before its failed attempt
  -- becomes eligible for object cleanup. The lifecycle also aborts multipart uploads.
  IF j.object_key IS NOT NULL THEN
   UPDATE mail.webmail_export_objects SET delete_after=least(delete_after,clock_timestamp()+interval '20 minutes')
    WHERE object_key=j.object_key;
  END IF;
  INSERT INTO mail.webmail_export_objects(object_key,delete_after) VALUES(object_path,j.expires_at+interval '20 minutes');
  UPDATE mail.webmail_export_items SET written=false WHERE export_id=tid AND written;
  UPDATE mail.webmail_exports SET state='running',lease=token,lease_until=clock_timestamp()+interval '16 minutes',
   attempt=attempt+1,object_key=object_path WHERE id=tid;
  RETURN jsonb_build_object('id',tid,'lease',token,'mailboxId',j.mailbox,'scope',j.scope,'total',j.total);
 END IF;

 IF j.state<>'running' OR j.lease IS DISTINCT FROM token OR j.lease_until<=clock_timestamp() THEN RETURN NULL; END IF;
 IF p_action='multipart' THEN
  IF length(p_data->>'uploadId') NOT BETWEEN 1 AND 2048 THEN RETURN NULL; END IF;
  UPDATE mail.webmail_export_objects SET upload_id=p_data->>'uploadId' WHERE object_key=j.object_key;
  RETURN '{"ok":true}';
 ELSIF p_action='page' THEN
  IF NOT (j.scope->'folders') ? (p_data->>'folder') THEN RETURN NULL; END IF;
  WITH page AS MATERIALIZED (
   SELECT * FROM mail.webmail_export_items r WHERE r.export_id=tid AND r.folder=p_data->>'folder'
    AND ((p_data->>'after') IS NULL OR r.item>(p_data->>'after')::uuid) ORDER BY r.item LIMIT 12
  ), sources AS MATERIALIZED (
   SELECT r.item,r.revision,r.folder,r.message_at,r.labels,i.id AS available,
    CASE WHEN i.kind='received' THEN jsonb_build_object('rawKey',i.raw_key)
     WHEN i.kind='outgoing' THEN jsonb_build_object('context',
      (i.content-'bcc'-'rfcReferences')||jsonb_build_object('mailboxId',j.mailbox,
       'inReplyTo',parent.internet_id,'references',coalesce(parent.content->'rfcReferences','[]'::jsonb)),
      'bcc',CASE WHEN r.bcc_from IS NOT NULL THEN i.content->'bcc' END)
    END AS source
   FROM page r LEFT JOIN mail.webmail_items i ON (i.mailbox,i.id,i.revision)=(j.mailbox,r.item,r.revision)
    AND i.deleted_at IS NULL AND i.purged_at IS NULL
    AND (r.bcc_from IS NULL OR public.can_send_webmail(j.mailbox,j.actor,r.bcc_from))
   LEFT JOIN mail.webmail_items parent ON parent.mailbox=j.mailbox AND parent.id=i.reply_to_id AND parent.deleted_at IS NULL
  ), recorded AS (
   UPDATE mail.webmail_export_items r SET written=(s.available IS NOT NULL)
   FROM sources s WHERE (r.export_id,r.item,r.folder)=(tid,s.item,s.folder)
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',s.item,'revision',s.revision,'folder',s.folder,
   'date',s.message_at,'labels',s.labels,'source',s.source) ORDER BY s.item),'[]') INTO batch FROM sources s;
  RETURN batch;
 ELSIF p_action IN ('finish','fail') THEN
  IF p_action='finish' THEN
   v_counts:=p_data->'counts';
   IF (v_counts->>'selected')::int IS DISTINCT FROM j.total OR
    coalesce((v_counts->>'original')::int+(v_counts->>'reconstructed')::int+(v_counts->>'skipped')::int,-1)<>j.total
    THEN RAISE invalid_parameter_value USING MESSAGE='webmail_export_counts'; END IF;
   IF public.webmail_export_content_valid_internal(j) THEN
    deadline:=clock_timestamp()+interval '24 hours';
    complete_state:=CASE WHEN (v_counts->>'skipped')::int+(v_counts->>'missingAttachments')::int>0 THEN 'partial' ELSE 'ready' END;
    UPDATE mail.webmail_exports SET state=complete_state,expires_at=deadline,lease_until=NULL,
     counts=v_counts WHERE id=tid;
    UPDATE mail.webmail_export_objects SET delete_after=deadline,upload_id=NULL WHERE object_key=j.object_key;
    INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target)
     VALUES(j.organization,j.actor,'export_complete',j.mailbox,jsonb_build_object('export',j.id,'scope',j.scope,'counts',v_counts)::text);
    RETURN '{"stored":true}';
   END IF;
  END IF;
  failed_reason:=CASE WHEN p_data->>'reason'='too_large' THEN 'too_large' ELSE 'processing' END;
  UPDATE mail.webmail_export_objects SET delete_after=clock_timestamp() WHERE object_key=j.object_key;
  UPDATE mail.webmail_exports SET state=CASE WHEN attempt>=3 OR failed_reason='too_large' THEN 'failed' ELSE 'queued' END,
   failure=failed_reason,lease_until=NULL,object_key=NULL,next_attempt_at=clock_timestamp()+make_interval(mins=>attempt)
   WHERE id=tid RETURNING * INTO j;
  IF j.state='failed' THEN DELETE FROM mail.webmail_export_items WHERE export_id=tid; END IF;
  RETURN '{"stored":false}';
 END IF;
 RAISE invalid_parameter_value USING MESSAGE='webmail_export_action';
END $$;
REVOKE ALL ON FUNCTION public.webmail_export_worker(text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.webmail_export_worker(text,jsonb) TO service_role;
