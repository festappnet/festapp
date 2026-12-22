-- Allow mailbox managers to add aliases within a shared per-mailbox limit.

-- SOURCE: webmail/manage.sql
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
CREATE OR REPLACE FUNCTION public.webmail_add_alias_internal(
 p_mailbox uuid,p_actor uuid,p_address text,p_organization bigint)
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
 alias_address:=public.webmail_add_address_internal(org,p_mailbox,p_address,false,true);
 INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target)
 VALUES(org,p_actor,'alias_add',p_mailbox,alias_address);
 RETURN '{"ok":true}';
END $$;
REVOKE ALL ON FUNCTION public.webmail_add_alias_internal(uuid,uuid,text,bigint)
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
 ELSIF p_action='alias_remove' THEN
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_boxes WHERE id=box AND organization=org)
   THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
  alias_address:=lower(btrim(p_data->>'address'));
  DELETE FROM mail.webmail_addresses WHERE mailbox=box AND address=alias_address AND NOT is_primary;
  IF NOT FOUND THEN RAISE EXCEPTION 'webmail_alias_missing'; END IF;
  UPDATE mail.webmail_members SET send_as=array_remove(send_as,alias_address),
   preferred_sender=CASE WHEN preferred_sender=alias_address THEN NULL ELSE preferred_sender END
   WHERE mailbox=box AND (alias_address=ANY(send_as) OR preferred_sender=alias_address);
  PERFORM public.webmail_fence_revoked_senders_internal(org,box,NULL);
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
   INSERT INTO mail.webmail_members(mailbox,actor,manage,send_as)
    VALUES(box,actor_id,coalesce((p_data->>'manage')::boolean,false),address_list)
    ON CONFLICT(mailbox,actor) DO UPDATE SET manage=excluded.manage,send_as=excluded.send_as,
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

-- SOURCE: webmail/projections.sql
CREATE OR REPLACE FUNCTION public.webmail_box_internal(b mail.webmail_boxes,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',b.id,'organization',b.organization,'name',b.name,'usedBytes',b.used_bytes,
  'address',primary_address.address,
  'hasImportedHistory',EXISTS(SELECT 1 FROM mail.webmail_workspace_imports r WHERE r.mailbox=b.id),
  'aliases',ARRAY(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND NOT is_primary ORDER BY address),
  'aliasLimit',public.webmail_alias_limit_internal(),
  'aliasDomains',CASE WHEN m.manage THEN ARRAY(SELECT d.domain FROM mail.webmail_domains d
   WHERE d.organization=b.organization AND d.receive ORDER BY d.domain) END,
  'transportDisabled',transport.disabled,
  'navigationGroup',coalesce(navigation.navigation_group,CASE WHEN transport.disabled THEN 'archive' ELSE 'main' END),
  'sendAs',senders.addresses,
  'preferredSender',m.preferred_sender,'replySenderMode',m.reply_sender_mode,
  'effectiveSender',CASE WHEN m.preferred_sender=ANY(senders.addresses)
   THEN m.preferred_sender ELSE senders.addresses[1] END,
  'unreadDigest',(SELECT coalesce(p.enabled,true) FROM mail.webmail_digest_config c
    LEFT JOIN mail.webmail_digest_profiles p ON p.organization=c.organization AND p.actor=p_actor
    WHERE c.organization=b.organization AND c.started_at<=statement_timestamp()),
  'notify',m.notify,'extendedPreview',m.extended_preview,'signature',m.signature,
  'signatureUseTemplate',m.signature_use_template,'signatureHtml',m.signature_html,'signaturePhoto',m.signature_photo,'signatureTemplate',settings.signature_template,
  'signatureProfile',CASE WHEN u.id IS NOT NULL AND settings.signature_template<>'off' THEN
   jsonb_build_object('name',nullif(btrim(concat_ws(' ',u.name,u.surname)),''),'organization',org.title) END,
  'manage',m.manage,'labels',b.labels,'folders',b.folders,
  'rules',b.rules,'vacation',b.vacation,
  'absence',CASE WHEN b.absence_enabled IS NOT NULL THEN
   jsonb_build_object('enabled',b.absence_enabled,'startsAt',b.absence_starts_at,
    'endsAt',b.absence_ends_at,'autoReply',b.absence_auto_reply) END,
  'absenceReplyAvailable',settings.receive AND transport.can_receive AND primary_address.address IS NOT NULL
   AND public.can_send_webmail(b.id,b.vacation_actor,primary_address.address))
 FROM mail.webmail_members m
 JOIN mail.webmail_settings settings ON settings.organization=b.organization
 JOIN public.organizations org ON org.id=b.organization
 LEFT JOIN public.user_info u ON u.id=p_actor AND u.organization=b.organization
 LEFT JOIN mail.webmail_addresses primary_address
  ON primary_address.mailbox=b.id AND primary_address.is_primary
 LEFT JOIN mail.webmail_mailbox_navigation navigation
  ON navigation.organization=b.organization AND navigation.address=primary_address.address
 CROSS JOIN LATERAL (
  SELECT coalesce(bool_and(NOT d.receive AND NOT d.send),false) AS disabled,
   coalesce(bool_or(d.receive),false) AS can_receive
  FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(domain) WHERE a.mailbox=b.id
 ) transport
 CROSS JOIN LATERAL (
  SELECT ARRAY(SELECT a.address FROM public.webmail_send_addresses_internal(b.id,p_actor) a
   ORDER BY a.is_primary DESC,a.address) AS addresses
 ) senders
 WHERE m.actor=p_actor AND m.mailbox=b.id AND public.can_read_webmail(b.id,p_actor);
$$;

-- SOURCE: webmail/rpc.sql
CREATE OR REPLACE FUNCTION public.webmail(p_action text,p_data jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 who uuid:=auth.uid(); box uuid:=(p_data->>'mailboxId')::uuid; b mail.webmail_boxes;
 item_id uuid; i mail.webmail_items; result jsonb; attachment jsonb; files jsonb; payload jsonb;
 expected integer; reply_id uuid; thread uuid; ids uuid[]; new_folder text:=p_data->>'folder';
 group_inbox boolean:=coalesce(p_action='list_snapshot' AND new_folder='inbox' AND p_data->'conversations'='true'
  AND p_data->'allMail' IS DISTINCT FROM 'true' AND p_data->'olderMail' IS DISTINCT FROM 'true',false);
 file_id uuid; assurance text; contact_query text; history_boundary timestamptz;
 absence jsonb; absence_start timestamptz; absence_end timestamptz;
BEGIN
 IF p_action IS NULL OR who IS NULL OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR octet_length(p_data::text)>2400000
 THEN RAISE EXCEPTION 'webmail_invalid_request'; END IF;
 assurance:=public.get_account_assurance_v1();
 IF assurance IS DISTINCT FROM 'allowed' OR auth.jwt()->>'sub' IS DISTINCT FROM who::text
 THEN RAISE insufficient_privilege USING MESSAGE=coalesce(nullif(assurance,'allowed'),'invalid_session'); END IF;
 IF p_action='context' THEN
  RETURN jsonb_build_object('profile',(SELECT jsonb_build_object('name',nullif(btrim(concat_ws(' ',u.name,u.surname)),''),
   'email',u.email_readonly) FROM public.user_info u WHERE u.id=who),
   'organizations',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'id',o.id,'name',o.title,'admin',public.can_manage_organization_settings(o.id),
   'enabled',coalesce(s.enabled,false),'receive',coalesce(s.receive,false),
   'signatureTemplate',coalesce(s.signature_template,'off'),
   'trashRetentionDays',coalesce(s.trash_retention_days,30),'mailboxQuotaBytes',coalesce(s.mailbox_quota_bytes,1073741824),
   'digestAgeHours',CASE WHEN c.started_at<=statement_timestamp() THEN s.digest_age_hours END,
   'digestIntervalHours',CASE WHEN c.started_at<=statement_timestamp() THEN s.digest_interval_hours END,
   'historyCutoff',s.history_cutoff,'mobileIos',coalesce(s.mobile_ios,false),'mobileAndroid',coalesce(s.mobile_android,false)) ORDER BY o.id)
   FROM public.organizations o LEFT JOIN mail.webmail_settings s ON s.organization=o.id
   LEFT JOIN mail.webmail_digest_config c ON c.organization=o.id
   WHERE public.can_manage_organization_settings(o.id) OR EXISTS(SELECT 1 FROM mail.webmail_boxes x
    WHERE x.organization=o.id AND public.can_read_webmail(x.id,who))),'[]'),
   'mailboxes',coalesce((SELECT jsonb_agg(public.webmail_box_internal(x,who) ORDER BY x.name,x.id)
    FROM mail.webmail_boxes x JOIN mail.webmail_members m ON m.mailbox=x.id AND m.actor=who
    WHERE public.can_read_webmail(x.id,who)),'[]'));
 END IF;
 IF p_action='read_push_items' THEN
  IF jsonb_typeof(p_data->'items') IS DISTINCT FROM 'array' OR octet_length(p_data::text)>8192 THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_request';
  END IF;
  IF jsonb_array_length(p_data->'items')>64 THEN
   RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_request';
  END IF;
  WITH requested AS (
   SELECT DISTINCT mailbox,message FROM jsonb_to_recordset(p_data->'items') AS x(mailbox uuid,message uuid)
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object('mailbox',push_item.mailbox,'message',push_item.id)),'[]'::jsonb) INTO result
  FROM requested x
  JOIN mail.webmail_boxes mb ON mb.id=x.mailbox AND mb.organization=(p_data->>'organization')::bigint
  JOIN mail.webmail_items push_item ON push_item.mailbox=mb.id AND push_item.id=x.message AND push_item.kind='received' AND push_item.deleted_at IS NULL
  LEFT JOIN mail.webmail_flags f ON f.mailbox=push_item.mailbox AND f.item=push_item.id AND f.actor=who
  WHERE public.can_read_webmail(mb.id,who)
   AND coalesce(f.read_by_actor,(push_item.content->>'initialRead')::boolean,false);
  RETURN result;
 END IF;
 IF p_action='search_mailboxes' THEN
  RETURN public.webmail_search_mailboxes_internal((p_data->>'organization')::bigint,who,p_data);
 END IF;
 IF p_action='alias_add' THEN
  RETURN public.webmail_add_alias_internal(box,who,p_data->>'address',(p_data->>'organization')::bigint);
 END IF;
 IF p_action IN ('admin','configure','domain','mailbox','alias_remove','member','organization_users','mail_admin_directory','user_mailboxes') THEN
  RETURN public.webmail_admin_internal(p_action,p_data);
 END IF;
 IF NOT public.can_read_webmail(box,who) THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
 IF p_action='sender_profile' THEN
  -- A shared mailbox confers no participant rights. Resolve only the stored
  -- From address, and check ambiguity before projecting any event roles.
  IF p_data-ARRAY['mailboxId','messageId']<>'{}'::jsonb THEN RAISE EXCEPTION 'webmail_invalid_request'; END IF;
  SELECT lower(btrim(x.content->>'from')),mb.organization INTO contact_query,b.organization
   FROM mail.webmail_items x JOIN mail.webmail_boxes mb ON mb.id=x.mailbox
   WHERE x.mailbox=box AND x.id=(p_data->>'messageId')::uuid AND x.deleted_at IS NULL
    AND x.kind='received' AND x.folder NOT IN ('sent','drafts')
    AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(x.content->'gmailLabels') l(label)
     WHERE lower(btrim(l.label)) IN ('draft','drafts','koncept','koncepty','sent','odeslané','odeslané zprávy'));
  IF nullif(contact_query,'') IS NULL THEN RETURN 'null'::jsonb; END IF;
  WITH matches AS MATERIALIZED (
   SELECT u.id, nullif(btrim(concat_ws(' ',u.name,u.surname)),'') AS name,
    o.id AS occasion,o.title,ou.data->>'is_volunteer'='true' AS volunteer
   FROM public.user_info u JOIN public.occasion_users ou ON ou."user"=u.id
   JOIN public.occasions o ON o.id=ou.occasion AND o.organization=b.organization
   WHERE lower(btrim(u.email_readonly))=contact_query
    AND public.can_read_participant_contacts(o.id) IS TRUE
    AND public.organization_member_visible_internal(b.organization,u.id)
  )
  SELECT jsonb_build_object('name',min(p.name),'events',jsonb_agg(jsonb_build_object(
   'title',p.title,'role',CASE WHEN p.volunteer THEN 'volunteer' ELSE 'participant' END)
   ORDER BY p.title,p.occasion)) INTO result
  FROM matches p WHERE public.can_manage_occasion_participants(p.occasion) IS TRUE
   AND (SELECT count(DISTINCT id) FROM matches)=1
  HAVING count(*)>0;
  RETURN coalesce(result,'null'::jsonb);
 END IF;
 IF p_action='recipient_suggestions' THEN
  SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box;
  IF NOT public.can_send_webmail(box,who,NULL) THEN RAISE insufficient_privilege USING MESSAGE='webmail_send_denied'; END IF;
  contact_query:=lower(btrim(p_data->>'query'));
  IF contact_query IS NULL OR length(contact_query) NOT BETWEEN 2 AND 80 THEN RETURN '[]'::jsonb; END IF;
  RETURN public.webmail_recipient_suggestions_internal(box,b.organization,contact_query);
 END IF;
 -- Serialize authorization changes with writes, including toggling an organization off.
 IF p_action NOT IN ('list','list_snapshot','unread_counts','get','thread','attachment_scope') THEN
  PERFORM 1 FROM mail.webmail_settings s JOIN mail.webmail_boxes x ON x.organization=s.organization
   WHERE x.id=box FOR SHARE OF s;
  IF p_action='settings' THEN
   PERFORM 1 FROM mail.webmail_members WHERE mailbox=box AND actor=who FOR UPDATE;
  ELSE
   PERFORM 1 FROM mail.webmail_members WHERE mailbox=box AND actor=who FOR SHARE;
  END IF;
  IF NOT public.can_read_webmail(box,who) THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
 END IF;
 SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box;
 IF p_action IN ('list','list_snapshot','unread_counts','thread') THEN
  SELECT s.history_cutoff INTO history_boundary FROM mail.webmail_settings s WHERE s.organization=b.organization;
  IF p_action='unread_counts' THEN
   RETURN jsonb_build_object('inboxUnread',public.webmail_unread_counts_internal(b.organization,who,history_boundary));
  END IF;
  IF p_action='thread' AND p_data->'page'='true' THEN
   SELECT public.webmail_thread_page_internal(box,(p_data->>'threadId')::uuid,who,p_data)
    INTO result WHERE public.can_read_webmail(box,who);
   IF NOT FOUND THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
   RETURN result;
  END IF;
  -- Keep the page and exact total on one snapshot with the same predicates.
  -- Inline matches so the indexed page can stop early. Only projected page rows
  -- need message content beyond the fields used for filtering.
  WITH matches AS NOT MATERIALIZED (
   SELECT x.id,x.thread_id,x.changed_at,
    coalesce(x.seen,(x.content->>'initialRead')::boolean,x.kind<>'received') AS seen
   FROM mail.webmail_items x
   CROSS JOIN LATERAL (SELECT CASE WHEN x.folder='outbox' THEN
     (SELECT d.folder FROM public.webmail_delivery_internal(x.mailbox,x.id,x.revision,x.send_at,x.folder) d)
    ELSE x.folder END AS folder) visible
   WHERE x.mailbox=box AND x.deleted_at IS NULL AND (p_action<>'thread' OR x.thread_id=(p_data->>'threadId')::uuid)
    AND (p_action='thread' OR
     CASE
     WHEN p_data->'allMail'='true' OR p_data->'olderMail'='true' THEN
      (p_data->'olderMail' IS DISTINCT FROM 'true'::jsonb OR x.changed_at<history_boundary)
      AND x.folder NOT IN ('trash','spam','drafts')
      AND (x.folder<>'outbox' OR visible.folder='sent')
     -- System workflows use their own queue. Vacation replies are mailbox
     -- items and remain in their threads, but are not personal Sent mail.
     WHEN new_folder='sent' THEN x.content->'automatic' IS DISTINCT FROM 'true'::jsonb
      AND visible.folder='sent'
     WHEN new_folder='inbox' THEN x.folder IN ('inbox','archive') AND public.webmail_inbox_item(history_boundary,x)
     ELSE new_folder IS NULL OR visible.folder=new_folder END)
    AND (nullif(p_data->>'query','') IS NULL OR strpos(lower((x.content-ARRAY['html','spamVerdict'])::text),lower(p_data->>'query'))>0)
    AND (p_data->>'after' IS NULL OR x.changed_at>=(p_data->>'after')::timestamptz)
    AND (p_data->>'before' IS NULL OR x.changed_at<(p_data->>'before')::timestamptz)
    AND (NOT coalesce((p_data->>'unread')::boolean,false) OR NOT coalesce(x.seen,(x.content->>'initialRead')::boolean,x.kind<>'received'))
    AND (NOT coalesce((p_data->>'hasAttachments')::boolean,false) OR jsonb_array_length(x.content->'attachments')>0)
  ), inbox_threads AS (
   SELECT DISTINCT ON (thread_id) id,thread_id,changed_at,
    bool_and(seen) OVER (PARTITION BY thread_id) AS seen
   FROM matches WHERE group_inbox ORDER BY thread_id,changed_at DESC,id
  ), message_page AS (
   SELECT id,changed_at AS activity_at,NULL::boolean AS conversation_read
   FROM matches WHERE NOT group_inbox ORDER BY changed_at DESC,id
   LIMIT greatest(1,least(coalesce((p_data->>'limit')::int,200),500))
    OFFSET greatest(0,(p_data->>'offset')::int)
  ), conversation_page AS (
   SELECT id,changed_at AS activity_at,seen AS conversation_read
   FROM inbox_threads ORDER BY changed_at DESC,id
   LIMIT greatest(1,least(coalesce((p_data->>'limit')::int,200),500))
    OFFSET greatest(0,(p_data->>'offset')::int)
  ), page AS MATERIALIZED (
   SELECT x.id,x.thread_id,p.activity_at,public.webmail_item_internal(x,who)||
    CASE WHEN group_inbox THEN jsonb_build_object('conversationRead',p.conversation_read,'threadSize',(
      SELECT count(*) FROM mail.webmail_items member
      WHERE member.mailbox=box AND member.thread_id=x.thread_id AND member.deleted_at IS NULL AND member.kind<>'draft'
     ),'conversationSuspicious',EXISTS(
      SELECT 1 FROM mail.webmail_items warned
      WHERE warned.mailbox=box AND warned.thread_id=x.thread_id AND warned.deleted_at IS NULL
       AND warned.folder IN ('inbox','archive') AND public.webmail_inbox_item(history_boundary,warned)
       AND warned.content->>'spamVerdict'='suspicious'))
     ELSE '{}'::jsonb END AS item
   FROM (SELECT * FROM message_page UNION ALL SELECT * FROM conversation_page) p JOIN mail.webmail_items x ON x.mailbox=box AND x.id=p.id
  ), participants AS MATERIALIZED (
   SELECT t.thread_id,public.webmail_thread_participants_internal(box,t.thread_id,who) AS summary
   FROM (SELECT DISTINCT thread_id FROM page WHERE p_action<>'thread' AND new_folder='inbox' AND p_data->'conversations' IS DISTINCT FROM 'false') t
  ), messages AS (
   SELECT coalesce(jsonb_agg(v.item||coalesce(p.summary,'{}'::jsonb) ORDER BY
    CASE WHEN p_action='thread' THEN v.activity_at END ASC,
    v.activity_at DESC,v.id),'[]') AS items
   FROM page v LEFT JOIN participants p USING(thread_id)
  )
  SELECT CASE WHEN p_action<>'list_snapshot' THEN messages.items ELSE
   jsonb_build_object('rows',messages.items,'total',CASE WHEN group_inbox THEN (SELECT count(*) FROM inbox_threads) ELSE (SELECT count(*) FROM matches) END,'inboxUnread',public.webmail_unread_counts_internal(b.organization,who,history_boundary)
   ) END INTO result FROM messages
  WHERE public.can_read_webmail(box,who);
  IF NOT FOUND THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
  RETURN result;
 ELSIF p_action IN ('empty_trash','delete_trash_selection') THEN
  IF NOT public.can_manage_webmail(box,who) THEN RAISE EXCEPTION 'webmail_manage_denied'; END IF;
  IF p_action='delete_trash_selection' THEN
   IF p_data-ARRAY['mailboxId','ids']<>'{}'::jsonb OR jsonb_typeof(p_data->'ids') IS DISTINCT FROM 'array'
    THEN RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_update'; END IF;
   IF jsonb_array_length(p_data->'ids') NOT BETWEEN 1 AND 500
    THEN RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_update'; END IF;
   ids:=ARRAY(SELECT DISTINCT value::uuid FROM jsonb_array_elements_text(p_data->'ids'));
   PERFORM 1 FROM mail.webmail_items WHERE mailbox=box AND folder='trash' AND id=ANY(ids) ORDER BY id FOR UPDATE;
   GET DIAGNOSTICS expected=ROW_COUNT;
   IF expected<>cardinality(ids) THEN RAISE invalid_parameter_value USING MESSAGE='webmail_trash_changed'; END IF;
  END IF;
  UPDATE mail.webmail_items SET deleted_at=clock_timestamp()
  WHERE mailbox=box AND folder='trash' AND deleted_at IS NULL AND (p_action='empty_trash' OR id=ANY(ids));
  GET DIAGNOSTICS expected=ROW_COUNT;
  IF expected>0 OR p_action='empty_trash' THEN
   INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(b.organization,who,p_action,box,expected::text);
  END IF;
  RETURN jsonb_build_object('ok',true,'count',expected);
 ELSIF p_action='settings' THEN
  IF (p_data ? 'preferredSender' AND (
    jsonb_typeof(p_data->'preferredSender') NOT IN ('string','null')
    OR (p_data->>'preferredSender' IS NOT NULL AND NOT public.can_send_webmail(box,who,p_data->>'preferredSender'))))
   OR (p_data ? 'replySenderMode' AND coalesce(p_data->>'replySenderMode','') NOT IN ('default','delivered'))
  THEN RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_sender_settings'; END IF;
  IF p_data ?| ARRAY['folders','labels','vacation','rules','absence'] THEN
   IF NOT public.can_manage_webmail(box,who) THEN RAISE EXCEPTION 'webmail_manage_denied'; END IF;
   IF EXISTS(SELECT 1 FROM jsonb_array_elements_text(p_data->'folders') WHERE value IN
     ('inbox','archive','trash','spam','sent','drafts','outbox','starred')) OR jsonb_array_length(p_data->'rules')>100 OR length(p_data->>'vacation')>16000 OR
    EXISTS(SELECT 1 FROM jsonb_array_elements_text(coalesce(p_data->'folders','[]')||coalesce(p_data->'labels','[]'))
      WHERE value IS NULL OR length(value) NOT BETWEEN 1 AND 120) THEN RAISE EXCEPTION 'webmail_invalid_settings'; END IF;
   IF p_data ? 'absence' THEN
    absence:=p_data->'absence';
    IF jsonb_typeof(absence) IS DISTINCT FROM 'object' THEN
     RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_settings';
    END IF;
    IF absence-ARRAY['enabled','startsAt','endsAt','autoReply']<>'{}'::jsonb
     OR jsonb_typeof(absence->'enabled') IS DISTINCT FROM 'boolean'
     OR jsonb_typeof(absence->'autoReply') IS DISTINCT FROM 'boolean'
     OR NOT (absence ?& ARRAY['startsAt','endsAt'])
     OR EXISTS(SELECT 1 FROM jsonb_each(absence) field
      WHERE field.key IN ('startsAt','endsAt') AND field.value<>'null'::jsonb
       AND (jsonb_typeof(field.value)<>'string' OR field.value#>>'{}' !~
        '^[0-9]{4}-[0-9]{2}-[0-9]{2}T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]([.][0-9]{1,6})?(Z|[+-][0-9]{2}:[0-9]{2})$'))
    THEN RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_settings'; END IF;
    BEGIN
     absence_start:=(absence->>'startsAt')::timestamptz;
     absence_end:=(absence->>'endsAt')::timestamptz;
    EXCEPTION WHEN invalid_datetime_format OR datetime_field_overflow OR invalid_time_zone_displacement_value THEN
     RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_settings';
    END;
   END IF;
   UPDATE mail.webmail_boxes SET
    folders=CASE WHEN p_data ? 'folders' THEN ARRAY(SELECT jsonb_array_elements_text(p_data->'folders')) ELSE folders END,
    labels=CASE WHEN p_data ? 'labels' THEN ARRAY(SELECT jsonb_array_elements_text(p_data->'labels')) ELSE labels END,
    rules=coalesce(p_data->'rules',rules),vacation=coalesce(p_data->>'vacation',vacation),
    absence_enabled=CASE WHEN absence IS NOT NULL THEN (absence->>'enabled')::boolean ELSE absence_enabled END,
    absence_starts_at=CASE WHEN absence IS NOT NULL THEN absence_start ELSE absence_starts_at END,
    absence_ends_at=CASE WHEN absence IS NOT NULL THEN absence_end ELSE absence_ends_at END,
    absence_auto_reply=CASE WHEN absence IS NOT NULL THEN (absence->>'autoReply')::boolean
     WHEN p_data->>'vacation' !~ '[^[:space:]]' THEN false ELSE absence_auto_reply END,
    vacation_actor=CASE WHEN p_data ? 'vacation' OR absence @> '{"enabled":true,"autoReply":true}'
     THEN who ELSE vacation_actor END WHERE id=box RETURNING * INTO b;
   INSERT INTO mail.webmail_audit(organization,actor,action,mailbox) VALUES(b.organization,who,'settings',box);
  END IF;
  IF p_data ? 'unreadDigest' THEN
   IF jsonb_typeof(p_data->'unreadDigest') IS DISTINCT FROM 'boolean' OR NOT EXISTS(
    SELECT 1 FROM mail.webmail_digest_config WHERE organization=b.organization AND started_at<=statement_timestamp())
    THEN RAISE EXCEPTION 'webmail_invalid_settings'; END IF;
   INSERT INTO mail.webmail_digest_profiles AS p(organization,actor,enabled,since_at)
   VALUES(b.organization,who,(p_data->>'unreadDigest')::boolean,clock_timestamp())
   ON CONFLICT(organization,actor) DO UPDATE SET enabled=excluded.enabled,since_at=excluded.since_at,due_at=NULL
    WHERE p.enabled IS DISTINCT FROM excluded.enabled;
  END IF;
  IF (p_data ? 'signatureUseTemplate' AND jsonb_typeof(p_data->'signatureUseTemplate')<>'boolean')
    OR (p_data ? 'signatureHtml' AND
    (jsonb_typeof(p_data->'signatureHtml') NOT IN ('string','null') OR octet_length(p_data->>'signatureHtml')>300000))
    OR (p_data ? 'signaturePhoto' AND
      (jsonb_typeof(p_data->'signaturePhoto') NOT IN ('string','null') OR octet_length(p_data->>'signaturePhoto')>262180
        OR p_data->>'signaturePhoto' !~ '^data:image/(png|jpeg|gif);base64,[A-Za-z0-9+/]+={0,2}$'))
  THEN RAISE invalid_parameter_value USING MESSAGE='webmail_invalid_settings'; END IF;
  UPDATE mail.webmail_members SET
   preferred_sender=CASE WHEN p_data ? 'preferredSender' THEN p_data->>'preferredSender' ELSE preferred_sender END,
   reply_sender_mode=coalesce(p_data->>'replySenderMode',reply_sender_mode),
   notify=coalesce((p_data->>'notify')::boolean,notify),
   extended_preview=coalesce((p_data->>'extendedPreview')::boolean,extended_preview),
   signature=coalesce(p_data->>'signature',signature),
   signature_html=CASE WHEN p_data ? 'signatureHtml' THEN p_data->>'signatureHtml'
    WHEN p_data->>'signature' IS NOT NULL AND p_data->>'signature' IS DISTINCT FROM signature THEN NULL
    ELSE signature_html END,
   signature_use_template=CASE WHEN p_data ? 'signatureUseTemplate' THEN (p_data->>'signatureUseTemplate')::boolean
    WHEN p_data->>'signature' IS NOT NULL AND p_data->>'signature' IS DISTINCT FROM signature THEN false
    ELSE signature_use_template END,
   signature_photo=CASE WHEN p_data ? 'signaturePhoto' THEN p_data->>'signaturePhoto' ELSE signature_photo END
   WHERE mailbox=box AND actor=who;
  RETURN public.webmail_box_internal(b,who);
 ELSIF p_action='attachment_scope' THEN
  IF (p_data->>'write')::boolean THEN
   IF NOT public.can_send_webmail(box,who,NULL) THEN RAISE EXCEPTION 'webmail_send_denied'; END IF;
   IF NOT public.webmail_space_internal(box,coalesce((p_data->>'size')::bigint,0)) THEN RAISE EXCEPTION 'webmail_quota_exceeded'; END IF;
   RETURN '{"ok":true}';
  END IF;
  SELECT * INTO STRICT i FROM mail.webmail_items WHERE mailbox=box AND id=(p_data->>'messageId')::uuid AND deleted_at IS NULL;
  IF (p_data->>'raw')::boolean THEN
   IF i.kind<>'received' OR i.raw_key IS NULL THEN RAISE EXCEPTION 'webmail_original_missing'; END IF;
   RETURN jsonb_build_object('ok',true,'key',i.raw_key,'name',i.id||'.eml','type','message/rfc822',
    'size',i.incoming_bytes-coalesce((SELECT sum((value->>'size')::bigint) FROM jsonb_array_elements(i.content->'attachments')),0));
  END IF;
  file_id:=(p_data->>'attachmentId')::uuid;
  SELECT value INTO STRICT attachment FROM jsonb_array_elements(i.content->'attachments') WHERE value->>'id'=file_id::text;
  RETURN attachment||jsonb_build_object('ok',true,'key',
   CASE WHEN i.kind='received' THEN left(i.raw_key,-length('original.eml'))||'attachments/' ELSE 'mail/'||box||'/uploads/' END||file_id);
 ELSIF p_action='update' THEN
  ids:=ARRAY(SELECT DISTINCT value::uuid FROM jsonb_array_elements_text(p_data->'ids'));
  IF cardinality(ids) NOT BETWEEN 1 AND 500 OR (new_folder IS NOT NULL AND
    NOT new_folder=ANY(b.folders||ARRAY['inbox','archive','trash','spam','sent','drafts']))
   THEN RAISE EXCEPTION 'webmail_invalid_update'; END IF;
  PERFORM 1 FROM mail.webmail_items WHERE mailbox=box AND id=ANY(ids) AND deleted_at IS NULL ORDER BY id FOR UPDATE;
  GET DIAGNOSTICS expected=ROW_COUNT;
  IF expected<>cardinality(ids) THEN RAISE EXCEPTION 'webmail_missing_item'; END IF;
  IF p_data->>'read' IS NOT NULL THEN
   UPDATE mail.webmail_items SET seen=(p_data->>'read')::boolean
    WHERE mailbox=box AND id=ANY(ids) AND seen IS DISTINCT FROM (p_data->>'read')::boolean;
   INSERT INTO mail.webmail_flags AS flags(mailbox,item,actor,read_by_actor,starred)
    SELECT box,id,who,(p_data->>'read')::boolean,coalesce((content->>'initialStarred')::boolean,false)
    FROM mail.webmail_items WHERE mailbox=box AND id=ANY(ids) AND kind='received'
    ON CONFLICT(mailbox,item,actor) DO UPDATE SET read_by_actor=excluded.read_by_actor
    WHERE flags.read_by_actor IS DISTINCT FROM excluded.read_by_actor;
  END IF;
  IF p_data->>'starred' IS NOT NULL THEN
   INSERT INTO mail.webmail_flags(mailbox,item,actor,starred)
    SELECT box,id,who,(p_data->>'starred')::boolean
    FROM mail.webmail_items WHERE mailbox=box AND id=ANY(ids)
    ON CONFLICT(mailbox,item,actor) DO UPDATE SET starred=excluded.starred;
  END IF;
  IF p_data ?| ARRAY['folder','labels'] THEN
   IF new_folder IS NOT NULL AND EXISTS (SELECT 1 FROM mail.webmail_items x WHERE x.mailbox=box AND x.id=ANY(ids)
     AND ((x.kind='draft' AND (x.author<>who OR (new_folder NOT IN ('drafts','trash') AND NOT (x.folder='trash' AND new_folder='inbox'))))
       OR (x.kind<>'draft' AND new_folder='drafts') OR (x.kind<>'outgoing' AND new_folder='sent')
       OR (x.kind='outgoing' AND public.webmail_item_internal(x,who)->>'folder'='outbox')))
   THEN RAISE EXCEPTION 'webmail_invalid_move'; END IF;
   IF new_folder='inbox' OR (new_folder='spam' AND EXISTS(
    SELECT 1 FROM mail.webmail_settings s WHERE s.organization=b.organization AND s.spam_enabled
   )) THEN
    INSERT INTO mail.webmail_spam_feedback(organization,fingerprint,spam,expires_at)
    SELECT DISTINCT b.organization,x.spam_fingerprint,new_folder='spam',now()+interval '30 days'
    FROM mail.webmail_items x WHERE x.mailbox=box AND x.id=ANY(ids) AND x.kind='received'
     AND x.spam_fingerprint IS NOT NULL AND ((new_folder='spam' AND x.folder<>'spam')
      OR (new_folder='inbox' AND x.folder='spam'))
    ORDER BY x.spam_fingerprint
    ON CONFLICT(organization,fingerprint) DO UPDATE SET spam=excluded.spam,expires_at=excluded.expires_at;
   END IF;
   UPDATE mail.webmail_items SET folder=CASE WHEN kind='draft' AND new_folder='inbox' THEN 'drafts' ELSE coalesce(new_folder,folder) END,
    trashed_at=CASE WHEN new_folder IS NULL THEN trashed_at WHEN new_folder='trash' THEN coalesce(trashed_at,clock_timestamp()) END,
    spammed_at=CASE WHEN new_folder IS NULL OR (new_folder='spam' AND folder='spam') THEN spammed_at
     WHEN new_folder='spam' THEN clock_timestamp() END,
    revision=revision+CASE WHEN kind='draft' AND new_folder IS NOT NULL THEN 1 ELSE 0 END,
    workspace_folder_changed=workspace_folder_changed OR (new_folder IS NOT NULL AND
     coalesce(content->'archivedSource'='true',false)),
    labels=CASE WHEN p_data ? 'labels' THEN ARRAY(SELECT jsonb_array_elements_text(p_data->'labels')) ELSE labels END
    WHERE mailbox=box AND id=ANY(ids);
  END IF;
  RETURN '{"ok":true}';
 END IF;
 item_id:=(p_data->>'id')::uuid;
 IF p_action='get' THEN
  SELECT * INTO STRICT i FROM mail.webmail_items WHERE mailbox=box AND id=item_id AND deleted_at IS NULL;
  RETURN public.webmail_item_internal(i,who) || CASE WHEN p_data->'includeThreadSize'='true' THEN
   jsonb_build_object('threadSize',(SELECT count(*) FROM mail.webmail_items x
    WHERE x.mailbox=box AND x.thread_id=i.thread_id AND x.deleted_at IS NULL AND (x.kind<>'draft' OR x.id=i.id)))
   ELSE '{}'::jsonb END;
 END IF;
 IF p_action NOT IN ('save','send','cancel','discard_draft') OR item_id IS NULL THEN RAISE EXCEPTION 'webmail_invalid_action'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(box::text||item_id,0));
 SELECT * INTO i FROM mail.webmail_items WHERE mailbox=box AND id=item_id FOR UPDATE;
 IF p_action='discard_draft' THEN
  expected:=(p_data->>'revision')::int;
  IF i.id IS NULL OR i.deleted_at IS NOT NULL THEN RETURN jsonb_build_object('conflict',true,'current',NULL); END IF;
  IF i.author IS DISTINCT FROM who THEN RAISE EXCEPTION 'webmail_access_denied'; END IF;
  -- Retry a lost response without extending retention or repeating the move.
  IF i.kind='draft' AND i.folder='trash' AND expected>0 AND i.revision-1=expected
   THEN RETURN '{"ok":true}'; END IF;
  IF i.kind<>'draft' OR i.folder<>'drafts' OR expected IS DISTINCT FROM i.revision OR expected<1 THEN
   RETURN jsonb_build_object('conflict',true,'current',public.webmail_item_internal(i,who));
  END IF;
  UPDATE mail.webmail_items SET folder='trash',trashed_at=clock_timestamp(),revision=revision+1
   WHERE mailbox=box AND id=item_id;
  RETURN '{"ok":true}';
 END IF;
 IF i.deleted_at IS NOT NULL THEN RAISE EXCEPTION 'webmail_missing_item'; END IF;
 expected:=(p_data->>'revision')::int;
 IF p_action='save' THEN
  IF NOT public.can_send_webmail(box,who,p_data->>'from') OR p_data->>'from' IS NULL THEN RAISE EXCEPTION 'webmail_send_denied'; END IF;
  IF expected IS DISTINCT FROM coalesce(i.revision,0) OR i.author<>who OR i.kind<>'draft' OR i.folder='trash' THEN
   RETURN jsonb_build_object('conflict',true,'current',CASE WHEN i.id IS NOT NULL THEN public.webmail_item_internal(i,who) END);
  END IF;
  reply_id:=(p_data->>'replyToId')::uuid;
  IF reply_id IS NOT NULL THEN
   SELECT thread_id INTO STRICT thread FROM mail.webmail_items WHERE mailbox=box AND id=reply_id AND kind<>'draft' AND deleted_at IS NULL;
  END IF;
  PERFORM 1 FROM mail.webmail_boxes WHERE id=box FOR UPDATE;
  SELECT coalesce(jsonb_agg(u.metadata ORDER BY ord),'[]') INTO files
   FROM jsonb_array_elements(p_data->'attachments') WITH ORDINALITY t(file,ord)
   JOIN mail.webmail_uploads u ON u.mailbox=box AND u.id=(file->>'id')::uuid AND u.actor=who;
  IF jsonb_array_length(files)<>coalesce(jsonb_array_length(p_data->'attachments'),0)
   OR jsonb_array_length(files)>50 OR (SELECT sum((value->>'size')::bigint) FROM jsonb_array_elements(files))>7340032
   THEN RAISE EXCEPTION 'webmail_invalid_attachments'; END IF;
  payload:=jsonb_build_object('from',p_data->>'from','to',coalesce(p_data->'to','[]'),'cc',coalesce(p_data->'cc','[]'),
   'bcc',coalesce(p_data->'bcc','[]'),'subject',coalesce(p_data->>'subject',''),'text',coalesce(p_data->>'text',''),
   'html',coalesce(p_data->>'html',''),'attachments',files);
  IF EXISTS(SELECT 1 FROM unnest(ARRAY['to','cc','bcc']) k WHERE jsonb_typeof(payload->k)<>'array')
  THEN RAISE EXCEPTION 'webmail_invalid_message'; END IF;
  IF NOT public.webmail_space_internal(box,octet_length(payload::text)-coalesce(i.body_bytes,0))
  THEN RAISE EXCEPTION 'webmail_quota_exceeded'; END IF;
  UPDATE mail.webmail_boxes SET used_bytes=used_bytes+octet_length(payload::text)-coalesce(i.body_bytes,0) WHERE id=box;
  INSERT INTO mail.webmail_items AS existing_item(mailbox,id,thread_id,author,kind,folder,content,reply_to_id)
   VALUES(box,item_id,coalesce(thread,item_id),who,'draft','drafts',payload,reply_id)
   ON CONFLICT(mailbox,id) DO UPDATE SET content=excluded.content,revision=existing_item.revision+1,
    changed_at=clock_timestamp(),thread_id=excluded.thread_id,reply_to_id=excluded.reply_to_id
    RETURNING * INTO i;
 ELSIF i.author IS DISTINCT FROM who OR i.id IS NULL THEN RAISE EXCEPTION 'webmail_missing_item';
 ELSIF p_action='send' THEN
  IF i.revision IS DISTINCT FROM expected OR i.folder='trash' THEN RAISE EXCEPTION 'webmail_revision_conflict'; END IF;
  IF NOT public.can_send_webmail(box,who,i.content->>'from') THEN RAISE EXCEPTION 'webmail_send_denied'; END IF;
  IF i.kind='draft' THEN
   PERFORM public.webmail_submit_internal(i,coalesce((p_data->>'sendAt')::timestamptz,now()));
   SELECT * INTO STRICT i FROM mail.webmail_items WHERE mailbox=box AND id=item_id;
  END IF;
 ELSE
  IF expected IS NOT NULL AND i.revision<>expected THEN RAISE EXCEPTION 'webmail_revision_conflict'; END IF;
  IF i.kind<>'outgoing' THEN RAISE EXCEPTION 'webmail_not_queued'; END IF;
  SELECT count(*) INTO expected FROM mail.webmail_deliveries WHERE mailbox=box AND item=item_id AND revision=i.revision;
  UPDATE public.email_messages q SET workflow_state='cancelled',last_error='webmail_cancelled'
   FROM mail.webmail_deliveries d WHERE d.mailbox=box AND d.item=item_id AND d.revision=i.revision
   AND q.message_id=d.queue_id AND (q.workflow_state IN ('pending','blocked','retry_wait')
    OR (d.sender_revoked AND q.workflow_state='cancelled' AND q.last_error='intent_invalid' AND q.attempt_count=0));
  IF NOT FOUND OR expected<>(SELECT count(*) FROM mail.webmail_deliveries d JOIN public.email_messages q ON q.message_id=d.queue_id
   WHERE d.mailbox=box AND d.item=item_id AND d.revision=i.revision AND q.last_error='webmail_cancelled')
  THEN RAISE EXCEPTION 'webmail_already_claimed'; END IF;
  UPDATE mail.webmail_items SET kind='draft',folder='drafts',revision=revision+1,send_at=NULL,changed_at=clock_timestamp()
   WHERE mailbox=box AND id=item_id RETURNING * INTO i;
  INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(b.organization,who,'cancel',box,item_id::text);
 END IF;
 RETURN public.webmail_item_internal(i,who);
END $$;
REVOKE ALL ON FUNCTION public.webmail(text,jsonb) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.webmail(text,jsonb) TO authenticated;
