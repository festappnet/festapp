CREATE OR REPLACE FUNCTION public.webmail_alias_limit_internal()
RETURNS integer LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT 5;
$$;
REVOKE ALL ON FUNCTION public.webmail_alias_limit_internal() FROM PUBLIC,anon,authenticated,service_role;

-- Both mailbox creation and alias addition use the same normalized registry.
CREATE OR REPLACE FUNCTION public.webmail_add_address_internal(
 p_organization bigint,p_mailbox uuid,p_address text,p_primary boolean,p_require_receive boolean)
RETURNS text LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE normalized text:=lower(btrim(p_address));
BEGIN
 IF normalized IS NULL OR length(normalized)>254 OR length(split_part(normalized,'@',1))>64
  OR normalized !~ '^[a-z0-9._%+-]+@[a-z0-9.-]+$' THEN
  RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_address';
 END IF;
 IF NOT EXISTS (SELECT 1 FROM mail.webmail_domains WHERE organization=p_organization
  AND domain=split_part(normalized,'@',2) AND (NOT p_require_receive OR receive)) THEN
  RAISE invalid_parameter_value USING MESSAGE='webmail_address_domain_unavailable';
 END IF;
 -- Callers hold the organization's address and membership write lock.
 IF NOT p_primary AND (SELECT count(*) FROM mail.webmail_addresses WHERE mailbox=p_mailbox AND NOT is_primary)
  >= public.webmail_alias_limit_internal() THEN
  RAISE invalid_parameter_value USING MESSAGE='webmail_alias_limit';
 END IF;
 INSERT INTO mail.webmail_addresses(address,mailbox,organization,is_primary)
 VALUES(normalized,p_mailbox,p_organization,p_primary) ON CONFLICT(address) DO NOTHING;
 IF NOT FOUND THEN RAISE unique_violation USING MESSAGE='webmail_address_taken'; END IF;
 RETURN normalized;
END $$;
REVOKE ALL ON FUNCTION public.webmail_add_address_internal(bigint,uuid,text,boolean,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- Derive the organization from the mailbox, then recheck access under the
-- same lock used by administrators changing addresses and member grants.
CREATE OR REPLACE FUNCTION public.webmail_mutate_alias_internal(
 p_action text,p_mailbox uuid,p_actor uuid,p_address text,p_organization bigint)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE org bigint; alias_address text;
BEGIN
 SELECT organization INTO org FROM mail.webmail_boxes WHERE id=p_mailbox;
 IF org IS NULL OR (p_organization IS NOT NULL AND p_organization<>org)
  OR NOT (public.can_manage_webmail(p_mailbox,p_actor) OR public.can_manage_organization_settings(org) IS TRUE) THEN
  RAISE insufficient_privilege USING MESSAGE='webmail_access_denied';
 END IF;
 PERFORM 1 FROM mail.webmail_settings WHERE organization=org FOR UPDATE;
 IF NOT (public.can_manage_webmail(p_mailbox,p_actor) OR public.can_manage_organization_settings(org) IS TRUE) THEN
  RAISE insufficient_privilege USING MESSAGE='webmail_access_denied';
 END IF;
 CASE p_action
 WHEN 'alias_add' THEN
  alias_address:=public.webmail_add_address_internal(org,p_mailbox,p_address,false,true);
 WHEN 'alias_remove' THEN
  alias_address:=lower(btrim(p_address));
  DELETE FROM mail.webmail_addresses
  WHERE organization=org AND mailbox=p_mailbox AND address=alias_address AND NOT is_primary;
  IF NOT FOUND THEN RAISE EXCEPTION 'webmail_alias_missing'; END IF;
  UPDATE mail.webmail_members SET send_as=array_remove(send_as,alias_address),
   preferred_sender=CASE WHEN preferred_sender=alias_address THEN NULL ELSE preferred_sender END
   WHERE mailbox=p_mailbox AND (alias_address=ANY(send_as) OR preferred_sender=alias_address);
  PERFORM public.webmail_fence_revoked_senders_internal(org,p_mailbox,NULL);
 ELSE RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_action';
 END CASE;
 INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target)
 VALUES(org,p_actor,p_action,p_mailbox,alias_address);
 RETURN '{"ok":true}';
END $$;
REVOKE ALL ON FUNCTION public.webmail_mutate_alias_internal(text,uuid,uuid,text,bigint)
 FROM PUBLIC,anon,authenticated,service_role;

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
  RETURN jsonb_build_object('aliasLimit',public.webmail_alias_limit_internal(),'domains',coalesce((SELECT jsonb_agg(jsonb_build_object(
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
REVOKE ALL ON FUNCTION public.webmail_admin_internal(text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
