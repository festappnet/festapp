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
