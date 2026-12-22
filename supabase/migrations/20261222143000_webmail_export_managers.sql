-- Assign mailbox export generations to mailbox managers.
LOCK TABLE mail.webmail_members IN SHARE ROW EXCLUSIVE MODE;
UPDATE mail.webmail_members
 SET export_grant=CASE WHEN manage THEN coalesce(export_grant,gen_random_uuid()) END
 WHERE (manage AND export_grant IS NULL) OR (NOT manage AND export_grant IS NOT NULL);
DROP FUNCTION public.can_manage_webmail_export_access(bigint,uuid);

-- SOURCE: webmail/export_schema.sql
CREATE OR REPLACE FUNCTION public.webmail_export_grant_internal(p_org bigint,p_box uuid,p_actor uuid)
RETURNS uuid LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT m.export_grant FROM mail.webmail_members m JOIN mail.webmail_boxes b ON b.id=m.mailbox
 WHERE b.organization=p_org AND m.mailbox=p_box AND m.actor=p_actor
 AND public.can_manage_webmail(p_box,p_actor);
$$;
REVOKE ALL ON FUNCTION public.webmail_export_grant_internal(bigint,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: webmail/export.sql
CREATE OR REPLACE FUNCTION public.webmail_export(p_action text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 who uuid:=auth.uid(); sid uuid; org bigint; box uuid; v_grant uuid;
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

-- SOURCE: webmail/manage.sql
CREATE OR REPLACE FUNCTION public.webmail_admin_internal(p_action text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE org bigint:=(p_data->>'organization')::bigint; box uuid:=(p_data->>'mailboxId')::uuid;
 actor_id uuid:=nullif(p_data->>'userId','')::uuid;
 login_email text:=lower(btrim(p_data->>'email')); matches uuid[];
 address_list text[]; alias_address text; result jsonb:='{"ok":true}';
BEGIN
 IF public.can_manage_organization_settings(org) IS NOT TRUE THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
 IF p_action='mail_admin_directory' THEN
  RETURN public.webmail_directory_internal(org,p_data->>'query',(p_data->>'limit')::integer,(p_data->>'offset')::integer,NULL,true);
 END IF;
 IF p_action='organization_users' THEN
  RETURN public.webmail_organization_users_internal(org,p_data->>'query',(p_data->>'limit')::integer,(p_data->>'offset')::integer);
 END IF;
 IF p_action='admin' AND p_data->'classificationSettings'='true' THEN
  RETURN (SELECT jsonb_build_object('enabled',coalesce(s.enabled,false),'spamEnabled',coalesce(s.spam_enabled,false),
   'budgetCents',coalesce(s.spam_budget_cents,100),'spentNanos',coalesce(m.spent_nanos,0),
   'reservedNanos',coalesce(m.reserved_nanos,0),'attempts',coalesce(m.attempts,0),
   'completed',coalesce(m.completed,0),'spam',coalesce(m.spam,0),
   'failures',coalesce(m.failures,0),'skipped',coalesce(m.skipped,0),
   'lastFailure',m.last_failure,'lastFailureAt',m.last_failure_at,
   'inputTokens',coalesce(m.input_tokens,0),'outputTokens',m.output_tokens,
   'avgLatencyMs',m.latency_sum_ms/nullif(m.latency_samples,0),
   'exhausted',coalesce(m.spent_nanos+m.reserved_nanos+24576*38>s.spam_budget_cents::bigint*10000000,false))
   FROM (SELECT org AS organization) x LEFT JOIN mail.webmail_settings s USING(organization)
   LEFT JOIN billing.webmail_ai_months m ON m.organization=x.organization
    AND m.period=date_trunc('month',statement_timestamp() AT TIME ZONE 'UTC')::date);
 END IF;
 IF p_action='admin' THEN
  RETURN jsonb_build_object('domains',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'domain',d.domain,'receive',d.receive,'send',d.send) ORDER BY d.domain)
   FROM mail.webmail_domains d WHERE d.organization=org),'[]'),
   'mailboxes',coalesce((SELECT jsonb_agg(jsonb_build_object('id',b.id,'name',b.name,
    'address',(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND is_primary),
    'addresses',coalesce((SELECT jsonb_agg(jsonb_build_object('address',a.address,'primary',a.is_primary,
     'receive',d.receive AND settings.receive,'send',d.send AND settings.enabled)
     ORDER BY a.is_primary DESC,a.address)
     FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(domain)
     JOIN mail.webmail_settings settings ON settings.organization=a.organization WHERE a.mailbox=b.id),'[]'),
    'aliases',ARRAY(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND NOT is_primary),
    'members',coalesce((SELECT jsonb_agg(jsonb_build_object('userId',m.actor,'manage',m.manage,
     'email',(SELECT u.email_readonly FROM public.user_info u JOIN auth.users a ON a.id=u.id
       WHERE u.id=m.actor AND u.organization=org AND a.deleted_at IS NULL
       AND lower(a.email)=org::text||'+'||lower(btrim(u.email_readonly))),
     'sendAs',m.send_as)) FROM mail.webmail_members m WHERE m.mailbox=b.id),'[]')) ORDER BY b.name)
    FROM mail.webmail_boxes b WHERE b.organization=org),'[]'));
 END IF;
 -- Serialize every address/grant writer and coordinate with member RPCs and the send permit.
 INSERT INTO mail.webmail_settings(organization) VALUES(org) ON CONFLICT DO NOTHING;
 PERFORM 1 FROM mail.webmail_settings WHERE organization=org FOR UPDATE;
 IF p_action='user_mailboxes' THEN
  IF public.can_manage_organization_settings(org) IS NOT TRUE THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
  RETURN public.webmail_set_user_mailboxes_internal(org,actor_id,p_data->'grants',p_data->>'expectedRevision');
 END IF;
 IF p_action='configure' THEN
  IF p_data ? 'signatureTemplate' AND (p_data->>'signatureTemplate' IS NULL
    OR p_data->>'signatureTemplate' NOT IN ('off','classic','portrait'))
  THEN RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_settings'; END IF;
  IF (p_data ? 'spamEnabled' AND jsonb_typeof(p_data->'spamEnabled')<>'boolean')
    OR (p_data ? 'spamBudgetCents' AND (jsonb_typeof(p_data->'spamBudgetCents')<>'number'
      OR p_data->>'spamBudgetCents' !~ '^[1-9][0-9]{0,4}$')) THEN RAISE EXCEPTION 'webmail_invalid_settings'; END IF;
  UPDATE mail.webmail_settings SET spam_enabled=coalesce((p_data->>'spamEnabled')::boolean,spam_enabled),
   spam_budget_cents=coalesce((p_data->>'spamBudgetCents')::integer,spam_budget_cents),enabled=coalesce((p_data->>'enabled')::boolean,enabled),
   signature_template=coalesce(p_data->>'signatureTemplate',signature_template),
   history_cutoff=CASE WHEN p_data ? 'historyCutoff' THEN (p_data->>'historyCutoff')::timestamptz ELSE history_cutoff END,
   receive=coalesce((p_data->>'receive')::boolean,receive),mobile_ios=coalesce((p_data->>'mobileIos')::boolean,mobile_ios),
   digest_age_hours=coalesce((p_data->>'digestAgeHours')::integer,digest_age_hours),
   digest_interval_hours=coalesce((p_data->>'digestIntervalHours')::integer,digest_interval_hours),
   trash_retention_days=coalesce((p_data->>'trashRetentionDays')::int,trash_retention_days),
   mailbox_quota_bytes=coalesce((p_data->>'mailboxQuotaBytes')::bigint,mailbox_quota_bytes),
   mobile_android=coalesce((p_data->>'mobileAndroid')::boolean,mobile_android) WHERE organization=org;
  IF p_data ?| ARRAY['digestAgeHours','digestIntervalHours'] THEN
   -- Re-evaluate the oldest pending receipt against the new thresholds on the next tick.
   UPDATE mail.webmail_digest_profiles SET due_at=statement_timestamp()
    WHERE organization=org AND due_at IS NOT NULL;
  END IF;
  IF (p_data->>'enabled')::boolean IS FALSE THEN
   -- Sending/unknown attempts must finish or reconcile under the normal SES fence.
   UPDATE public.email_attempts a SET state='cancelled',finished_at=clock_timestamp(),error_code='webmail_disabled'
    FROM public.email_messages q WHERE q.organization=org AND q.message_kind='webmail'
    AND q.message_id=a.message_id AND q.lease_token=a.lease_token AND q.workflow_state='preparing' AND a.state='preparing';
   UPDATE public.email_messages SET workflow_state='blocked',last_error='webmail_review_required',
    lease_token=NULL,lease_until=NULL WHERE organization=org AND message_kind='webmail'
    AND workflow_state IN ('pending','retry_wait','preparing');
  END IF;
 ELSIF p_action='domain' THEN
  -- Request only. A trusted operator enables each direction after DNS/SES verification.
  INSERT INTO mail.webmail_domains(domain,organization) VALUES(lower(btrim(p_data->>'domain')),org);
 ELSIF p_action='mailbox' THEN
  box:=(p_data->>'id')::uuid;
  IF box IS NULL THEN
   INSERT INTO mail.webmail_boxes(organization,name) VALUES(org,p_data->>'name') RETURNING id INTO box;
   PERFORM public.webmail_add_address_internal(org,box,p_data->>'address',true,false);
   FOR alias_address IN SELECT value FROM jsonb_array_elements_text(p_data->'aliases') LOOP
    PERFORM public.webmail_add_address_internal(org,box,alias_address,false,false);
   END LOOP;
  ELSE
   IF NOT EXISTS(SELECT 1 FROM mail.webmail_boxes WHERE id=box AND organization=org)
    THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
   IF lower(btrim(p_data->>'address')) IS DISTINCT FROM
      (SELECT address FROM mail.webmail_addresses WHERE mailbox=box AND is_primary)
    OR ARRAY(SELECT lower(btrim(value)) FROM jsonb_array_elements_text(p_data->'aliases') ORDER BY 1)
      IS DISTINCT FROM ARRAY(SELECT address FROM mail.webmail_addresses WHERE mailbox=box AND NOT is_primary ORDER BY address)
   THEN RAISE EXCEPTION 'webmail_revision_conflict'; END IF;
   UPDATE mail.webmail_boxes SET name=p_data->>'name' WHERE id=box;
  END IF;
  result:=jsonb_build_object('id',box);
 ELSIF p_action IN ('alias_add','alias_remove') THEN
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_boxes WHERE id=box AND organization=org)
   THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
  IF p_action='alias_add' THEN
   alias_address:=public.webmail_add_address_internal(org,box,p_data->>'address',false,true);
  ELSE
   alias_address:=lower(btrim(p_data->>'address'));
   DELETE FROM mail.webmail_addresses WHERE mailbox=box AND address=alias_address AND NOT is_primary;
   IF NOT FOUND THEN RAISE EXCEPTION 'webmail_alias_missing'; END IF;
   UPDATE mail.webmail_members SET send_as=array_remove(send_as,alias_address),
    preferred_sender=CASE WHEN preferred_sender=alias_address THEN NULL ELSE preferred_sender END
    WHERE mailbox=box AND (alias_address=ANY(send_as) OR preferred_sender=alias_address);
   PERFORM public.webmail_fence_revoked_senders_internal(org,box,NULL);
  END IF;
 ELSIF p_action='member' THEN
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_boxes WHERE id=box AND organization=org) THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
  -- Resolve only the tenant's exact sign-in identity. Delivery aliases and
  -- similarly spelled Gmail addresses do not identify a mailbox principal.
  IF p_data ? 'email' THEN
   IF coalesce(login_email,'') !~ '^[^@[:space:]]+@[^@[:space:]]+$'
      OR octet_length(org::text||'+'||login_email)>254 THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
   SELECT array_agg(u.id) INTO matches FROM public.user_info u
    WHERE u.organization=org AND lower(btrim(u.email_readonly))=login_email;
   IF coalesce(cardinality(matches),0)<>1 OR (actor_id IS NOT NULL AND actor_id<>matches[1]) OR
    NOT EXISTS(SELECT 1 FROM auth.users a WHERE a.id=matches[1] AND a.email=public.format_auth_email(org,login_email)
     AND a.deleted_at IS NULL AND NOT a.is_anonymous) THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
   actor_id:=matches[1];
  END IF;
  IF actor_id IS NULL THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
  result:=jsonb_build_object('ok',true,'userId',actor_id);
  IF (p_data->>'remove')::boolean THEN
   DELETE FROM mail.webmail_members WHERE actor=actor_id AND mailbox=box;
  ELSE
   address_list:=ARRAY(SELECT DISTINCT lower(value) FROM jsonb_array_elements_text(p_data->'sendAs'));
   IF NOT public.webmail_organization_member_internal(org,actor_id)
    OR EXISTS(SELECT unnest(address_list) EXCEPT SELECT address FROM mail.webmail_addresses WHERE mailbox=box)
   THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
   INSERT INTO mail.webmail_members(mailbox,actor,manage,send_as,export_grant)
    VALUES(box,actor_id,coalesce((p_data->>'manage')::boolean,false),address_list,
     CASE WHEN (p_data->>'manage')::boolean THEN gen_random_uuid() END)
    ON CONFLICT(mailbox,actor) DO UPDATE SET manage=excluded.manage,send_as=excluded.send_as,
     export_grant=CASE WHEN excluded.manage AND webmail_members.manage
      THEN coalesce(webmail_members.export_grant,excluded.export_grant) ELSE excluded.export_grant END,
     preferred_sender=CASE WHEN webmail_members.preferred_sender=ANY(excluded.send_as)
      THEN webmail_members.preferred_sender END;
  END IF;
  PERFORM public.webmail_fence_revoked_senders_internal(org,box,actor_id);
 ELSE RAISE EXCEPTION 'webmail_invalid_action'; END IF;
 INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(org,auth.uid(),p_action,box,
   CASE WHEN p_action='configure' THEN (p_data-'organization')::text ELSE coalesce(actor_id::text,p_data->>'domain',alias_address,p_data->>'address') END);
 RETURN result;
END $$;

-- SOURCE: webmail/user_access.sql
CREATE OR REPLACE FUNCTION public.webmail_set_user_mailboxes_internal(
 p_organization bigint,p_actor uuid,p_grants jsonb,p_expected_revision text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE prior jsonb; current_row jsonb; requested uuid[]; entry jsonb; box uuid; addresses text[]; manages_mailbox boolean;
BEGIN
 IF p_actor IS NULL OR jsonb_typeof(p_grants) IS DISTINCT FROM 'array'
  THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
 PERFORM 1 FROM public.user_info WHERE id=p_actor FOR SHARE;
 PERFORM 1 FROM public.organization_users WHERE organization=p_organization AND "user"=p_actor FOR SHARE;
 prior:=public.webmail_organization_users_internal(p_organization,NULL,1,0,p_actor)->0;
 IF prior IS NULL THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
 IF prior->>'revision' IS DISTINCT FROM p_expected_revision THEN RAISE EXCEPTION 'webmail_revision_conflict'; END IF;
 requested:=ARRAY(SELECT DISTINCT (value->>'mailboxId')::uuid FROM jsonb_array_elements(p_grants));
 IF cardinality(requested)<>jsonb_array_length(p_grants)
  OR (SELECT count(*) FROM mail.webmail_boxes WHERE organization=p_organization AND id=ANY(requested))<>cardinality(requested)
 THEN RAISE EXCEPTION 'webmail_invalid_grants'; END IF;
 FOR entry IN SELECT value FROM jsonb_array_elements(p_grants) LOOP
  box:=(entry->>'mailboxId')::uuid;
  IF jsonb_typeof(entry->'manage') IS DISTINCT FROM 'boolean' OR jsonb_typeof(entry->'sendAs') IS DISTINCT FROM 'array'
   THEN RAISE EXCEPTION 'webmail_invalid_grants'; END IF;
  addresses:=ARRAY(SELECT DISTINCT lower(btrim(value)) FROM jsonb_array_elements_text(entry->'sendAs') ORDER BY 1);
  IF EXISTS(SELECT unnest(addresses) EXCEPT SELECT address FROM mail.webmail_addresses WHERE mailbox=box AND organization=p_organization)
   THEN RAISE EXCEPTION 'webmail_invalid_grants'; END IF;
  manages_mailbox:=(entry->>'manage')::boolean;
  INSERT INTO mail.webmail_members AS m(mailbox,actor,manage,send_as,export_grant)
   VALUES(box,p_actor,manages_mailbox,addresses,CASE WHEN manages_mailbox THEN gen_random_uuid() END)
   ON CONFLICT(mailbox,actor) DO UPDATE SET manage=excluded.manage,send_as=excluded.send_as,
    export_grant=CASE WHEN excluded.manage AND m.manage THEN coalesce(m.export_grant,excluded.export_grant)
      ELSE excluded.export_grant END,
    preferred_sender=CASE WHEN m.preferred_sender=ANY(excluded.send_as) THEN m.preferred_sender END
    WHERE (m.manage,m.send_as) IS DISTINCT FROM (excluded.manage,excluded.send_as);
 END LOOP;
 DELETE FROM mail.webmail_members m USING mail.webmail_boxes b
  WHERE m.actor=p_actor AND b.id=m.mailbox AND b.organization=p_organization AND NOT m.mailbox=ANY(requested);
 PERFORM public.webmail_fence_revoked_senders_internal(p_organization,NULL,p_actor);
 current_row:=public.webmail_organization_users_internal(p_organization,NULL,1,0,p_actor)->0;
 IF current_row IS NULL THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
 INSERT INTO mail.webmail_audit(organization,actor,action,target)
 VALUES(p_organization,auth.uid(),'user_mailboxes',jsonb_build_object(
   'userId',p_actor,'before',prior->'mailboxes','after',current_row->'mailboxes')::text);
 RETURN current_row;
END $$;
