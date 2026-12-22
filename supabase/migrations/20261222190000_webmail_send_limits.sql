-- Expand authorized webmail correspondence and return retry timing for the mailbox limit.

-- SOURCE: abuse/webmail_rules.sql
-- Correspondence has its own recipient budget at enqueue and at actual dispatch.
INSERT INTO public.abuse_policy_rules(rule_key,budget_key,scope_kind,kind,window_seconds,bucket_seconds,base_limit,hard_cap) VALUES
 ('email.webmail.recipient.burst','email.webmail','recipient','rolling',60,60,30,60),
 ('email.webmail.recipient.day','email.webmail','recipient','rolling',86400,3600,200,400),
 ('email.send.webmail.recipient.burst','email.send.webmail','recipient','rolling',60,60,30,60),
 ('email.send.webmail.recipient.day','email.send.webmail','recipient','rolling',86400,3600,200,400);

-- SOURCE: abuse/policy.sql
CREATE OR REPLACE FUNCTION public.abuse_effective_rules_v1(p_budget text,p_unit bigint,p_org bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('revision',v.revision,'rules',coalesce(jsonb_agg(to_jsonb(r)||jsonb_build_object(
 'base_limit',coalesce(u.base_limit,o.base_limit,r.base_limit)) ORDER BY r.rule_key),'[]'::jsonb))
 FROM public.abuse_policy_revision v CROSS JOIN public.abuse_policy_rules r
 LEFT JOIN public.abuse_policy_overrides o ON o.rule_key=r.rule_key AND o.target_kind='organization'
  AND o.target_id=p_org AND r.scope_kind IN ('unit','organization') AND o.expires_at>statement_timestamp()
 LEFT JOIN public.abuse_policy_overrides u ON u.rule_key=r.rule_key AND u.target_kind='unit'
  AND u.target_id=p_unit AND r.scope_kind='unit' AND u.expires_at>statement_timestamp()
 WHERE r.budget_key=p_budget GROUP BY v.revision
 HAVING count(*)=CASE p_budget WHEN 'occasion.creation' THEN 8 WHEN 'occasion.copy' THEN 2 WHEN 'occasion.draft' THEN 7
  WHEN 'unit.creation' THEN 3 WHEN 'email.ordinary' THEN 4 WHEN 'email.auth' THEN 4
  WHEN 'email.backlog' THEN 4 WHEN 'email.auth.backlog' THEN 1 WHEN 'email.payload' THEN 1
  WHEN 'email.prepare' THEN 2 WHEN 'email.actor' THEN 1 WHEN 'email.dispatch' THEN 1 WHEN 'ticket.document' THEN 4 WHEN 'ticket.preview' THEN 4 WHEN 'bank.operation' THEN 3 WHEN 'stripe.connect' THEN 3 WHEN 'stripe.checkout' THEN 3 WHEN 'barion.checkout' THEN 3 WHEN 'gopay.checkout' THEN 3 WHEN 'order.creation' THEN 4 WHEN 'qr.global' THEN 1 WHEN 'qr.proof' THEN 1 WHEN 'qr.payload' THEN 1 WHEN 'spot.hold' THEN 3 WHEN 'image.upload' THEN 5 WHEN 'image.fetch' THEN 5 WHEN 'sync.snapshot' THEN 2 WHEN 'sync.work' THEN 1 WHEN 'hold.duration' THEN 1 WHEN 'auth.reset.source' THEN 2 WHEN 'organization.creation' THEN 1 WHEN 'auth.reset.account' THEN 1
  WHEN 'auth.google.source' THEN 1 WHEN 'auth.google.client' THEN 1 WHEN 'auth.google.global' THEN 1 WHEN 'auth.google.attempt' THEN 1 WHEN 'auth.google.proof' THEN 1
  WHEN 'scan.operation' THEN 2 WHEN 'scan.invalid.global' THEN 1 WHEN 'scan.invalid.source' THEN 1 WHEN 'scan.password' THEN 2 WHEN 'scan.export' THEN 2
  WHEN 'reception.create' THEN 1 WHEN 'reception.issue' THEN 1 WHEN 'reception.revoke' THEN 1 WHEN 'reception.cancel' THEN 1
  WHEN 'discount.quote' THEN 2 WHEN 'order.mutation' THEN 4 WHEN 'batch-create' THEN 1 WHEN 'batch-document' THEN 2
  WHEN 'push.delivery' THEN 10
  WHEN 'cleaning.report' THEN 3
  WHEN 'push.dispatch' THEN 2
  WHEN 'image.records' THEN 9 WHEN 'auth.password' THEN 2 WHEN 'document.output' THEN 4 WHEN 'image.storage' THEN 3 WHEN 'monitor.thresholds' THEN 6 WHEN 'auth.password.change' THEN 3
  WHEN 'email.notification' THEN 3 WHEN 'email.notification.backlog' THEN 4 WHEN 'email.notification.prepare' THEN 2 WHEN 'email.send.notification' THEN 3
  WHEN 'email.transactional' THEN 4 WHEN 'email.send.transactional' THEN 2
  WHEN 'email.webmail' THEN 2 WHEN 'email.send.webmail' THEN 2
  WHEN 'email.customer_change' THEN 2 WHEN 'email.send.customer_change' THEN 2
  WHEN 'customer_change.status' THEN 1
  WHEN 'email.ticket_resend' THEN 4 WHEN 'email.send.ticket_resend' THEN 4
  WHEN 'email.send.ordinary' THEN 2 WHEN 'email.send.auth' THEN 2 WHEN 'email.send.commitment' THEN 2
  WHEN 'buyer_email.preview' THEN 2 WHEN 'buyer_email.test' THEN 3 WHEN 'buyer_email.notice' THEN 4
  ELSE -1 END;
$$;

-- SOURCE: abuse/email.sql
CREATE OR REPLACE FUNCTION public.admit_email_intent_v1(p_message bigint,p_recheck boolean DEFAULT false) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE m public.email_messages; policy jsonb; scopes jsonb; costs jsonb; r jsonb;
 admission_group text; is_auth boolean; unit_count bigint; org_count bigint; unit_bytes bigint; org_bytes bigint; growth bigint:=0; policies jsonb; resend_scopes jsonb; limit_detail text; retry_at timestamptz;
BEGIN
 SELECT * INTO STRICT m FROM public.email_messages WHERE id=p_message;
 admission_group:=public.email_admission_class_v1(m);

 IF admission_group='notification' THEN
  scopes:=jsonb_build_object('global','all','recipient',m.recipient_user::text);
  PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.payload',NULL,NULL),scopes,
   jsonb_build_object('email.payload.bytes',octet_length(m.data::text)+coalesce(octet_length(m.prepared::text),0)));
  policy:=public.abuse_effective_rules_v1('email.notification.backlog',NULL,NULL);
  FOR r IN SELECT value FROM jsonb_array_elements(policy->'rules') ORDER BY value->>'rule_key' LOOP
   PERFORM pg_advisory_xact_lock(hashtextextended('abuse:'||(r->>'rule_key')||':'||(scopes->>(r->>'scope_kind')),0));
  END LOOP;
  SELECT count(*) FILTER(WHERE recipient_user=m.recipient_user),count(*),
   coalesce(sum(octet_length(data::text)+coalesce(octet_length(prepared::text),0)) FILTER(WHERE recipient_user=m.recipient_user),0),
   coalesce(sum(octet_length(data::text)+coalesce(octet_length(prepared::text),0)),0)
  INTO unit_count,org_count,unit_bytes,org_bytes FROM public.email_messages
  WHERE message_kind='admin_notification_digest' AND workflow_state IN ('pending','blocked','preparing','sending','retry_wait','unknown');
  PERFORM public.abuse_charge_v1(policy,scopes,jsonb_build_object(
   'email.notification.backlog.recipient',unit_count,'email.notification.backlog.global',org_count,
   'email.notification.backlog.recipient.bytes',unit_bytes,'email.notification.backlog.global.bytes',org_bytes));
  IF NOT p_recheck THEN
   PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.notification',NULL,NULL),scopes);

  END IF;
  UPDATE public.email_messages SET admission_class='notification',priority=80 WHERE id=m.id;
  RETURN;
 END IF;
 policies:=public.abuse_policy_bundle_v1(ARRAY['email.payload','email.actor','email.backlog','email.auth.backlog','email.auth','email.ordinary'],m.unit,m.organization);
 IF m.unit IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.units WHERE id=m.unit AND organization=m.organization) THEN
  RAISE invalid_parameter_value USING MESSAGE='email_scope_mismatch'; END IF;
 scopes:=jsonb_build_object('unit',m.unit,'organization',m.organization,'global','all',
  'actor',m.producer_actor,'recipient',public.abuse_recipient_key_v1(coalesce(m.recipient,(SELECT email_readonly FROM public.user_info WHERE id=m.recipient_user))));
 PERFORM public.abuse_charge_v1(policies->'email.payload',scopes,
  jsonb_build_object('email.payload.bytes',octet_length(m.data::text)+coalesce(octet_length(m.prepared::text),0)));
 -- Neither caller priority nor request data can claim the reserved class.
 IF admission_group='commitment' THEN
  UPDATE public.email_messages SET admission_class='commitment',priority=5 WHERE id=m.id;
  RETURN;
 END IF;
 IF NOT p_recheck THEN
  resend_scopes:=public.ticket_resend_scopes_internal_v1(m);
  IF resend_scopes IS NOT NULL THEN scopes:=scopes||jsonb_build_object('actor',resend_scopes->'actor'); END IF;
  IF scopes->>'actor' IS NOT NULL THEN PERFORM public.abuse_charge_v1(policies->'email.actor',scopes); END IF;
 END IF;
 is_auth:=admission_group='auth';
 UPDATE public.email_messages SET admission_class=admission_group,
  priority=CASE WHEN admission_group='transactional' THEN least(priority,10) ELSE priority END WHERE id=m.id;
 policy:=policies->(CASE WHEN is_auth THEN 'email.auth.backlog' ELSE 'email.backlog' END);
 -- Null Unit auth has an explicit tenant/global class, never a synthetic Unit.
 IF m.unit IS NULL THEN policy:=jsonb_set(policy,'{rules}',(SELECT jsonb_agg(value) FROM jsonb_array_elements(policy->'rules') WHERE value->>'scope_kind'<>'unit')); END IF;
 FOR r IN SELECT value FROM jsonb_array_elements(policy->'rules') ORDER BY value->>'rule_key' LOOP
  IF r->>'kind' IN ('bytes','duration') THEN CONTINUE; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('abuse:'||(r->>'rule_key')||':'||(scopes->>(r->>'scope_kind')),0));
 END LOOP;
 -- Pending partial indexes exclude delivery history. Include blocked/future/unknown.
 SELECT count(*) FILTER(WHERE unit=m.unit),count(*),
  coalesce(sum(octet_length(data::text)+coalesce(octet_length(prepared::text),0)) FILTER(WHERE unit=m.unit),0),
  coalesce(sum(octet_length(data::text)+coalesce(octet_length(prepared::text),0)),0)
 INTO unit_count,org_count,unit_bytes,org_bytes FROM public.email_messages
 WHERE organization=m.organization AND admission_class=admission_group AND workflow_state IN ('pending','blocked','preparing','sending','retry_wait','unknown');
 costs:=jsonb_build_object('email.auth.backlog.organization',org_count,'email.backlog.unit',unit_count,'email.backlog.organization',org_count,
  'email.backlog.unit.bytes',unit_bytes,'email.backlog.organization.bytes',org_bytes);
 PERFORM public.abuse_charge_v1(policy,scopes,costs);
 IF p_recheck THEN RETURN; END IF;
 IF admission_group='transactional' THEN
  retry_at:=public.admit_transactional_email_rate_internal(m,false);
  IF retry_at IS NOT NULL THEN
   UPDATE public.email_messages SET admission_pending=true,target_time=greatest(target_time,retry_at)
   WHERE id=m.id;
  END IF;
  RETURN;
 END IF;
 policy:=policies->('email.'||admission_group);
 IF admission_group='ordinary' THEN
  policy:=public.customer_change_email_rules_internal(m,policy,'email.customer_change');
 END IF;
 IF NOT is_auth AND m.unit IS NULL THEN
  -- System producers without a Unit retain the organization budget.
  policy:=jsonb_set(policy,'{rules}',(SELECT jsonb_agg(value) FROM jsonb_array_elements(policy->'rules') WHERE value->>'scope_kind'<>'unit'));
 END IF;
 IF m.message_kind='webmail' THEN
  -- Keep the shared organization budget and meter correspondence separately
  -- from automated and bulk email to the same recipient.
  policy:=jsonb_set(policy,'{rules}',(SELECT jsonb_agg(value) FROM jsonb_array_elements(policy->'rules') WHERE value->>'scope_kind'<>'recipient'));
 END IF;
 IF NOT is_auth AND m.unit IS NOT NULL THEN
  SELECT coalesce(verified_orders,0) INTO growth FROM public.abuse_unit_evidence
   WHERE unit=m.unit AND measured_at>statement_timestamp()-interval '15 minutes';
  growth:=coalesce(growth,0);
 END IF;
 BEGIN
  PERFORM public.abuse_charge_v1(policy,scopes,jsonb_build_object('growth',growth));
 EXCEPTION WHEN SQLSTATE 'PT429' THEN
  GET STACKED DIAGNOSTICS limit_detail = PG_EXCEPTION_DETAIL;
  IF resend_scopes IS NULL OR coalesce(limit_detail::jsonb->>'ruleKey','') NOT IN
   ('email.ordinary.recipient.burst','email.ordinary.recipient.day') THEN RAISE; END IF;
  -- An exhausted recipient budget can use the reserve. Tenant and Unit limits still apply.
  policy:=jsonb_set(policy,'{rules}',(SELECT jsonb_agg(value) FROM jsonb_array_elements(policy->'rules') WHERE value->>'scope_kind'<>'recipient'));
  PERFORM public.abuse_charge_v1(policy,scopes,jsonb_build_object('growth',growth));
  PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.ticket_resend',m.unit,m.organization),resend_scopes);
 END;
 IF m.message_kind='webmail' THEN
  PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.webmail',m.unit,m.organization),scopes);
 END IF;
END $$;

-- SOURCE: abuse/ticket_resend.sql
CREATE OR REPLACE FUNCTION public.charge_email_send_recipient_internal_v1(m public.email_messages)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE resend_scopes jsonb; limit_detail text; policy jsonb;
BEGIN
 policy:=public.abuse_effective_rules_v1(
  CASE WHEN m.message_kind='webmail' THEN 'email.send.webmail' ELSE 'email.send.'||m.admission_class END,
  m.unit,m.organization);
 IF m.admission_class='ordinary' AND m.message_kind<>'webmail' THEN
  policy:=public.customer_change_email_rules_internal(m,policy,'email.send.customer_change');
 END IF;
 PERFORM public.abuse_charge_v1(policy,
  jsonb_build_object('recipient',CASE WHEN m.admission_class='notification' THEN m.recipient_user::text ELSE public.abuse_recipient_key_v1(m.recipient) END,'global','all'));
EXCEPTION WHEN SQLSTATE 'PT429' THEN
 GET STACKED DIAGNOSTICS limit_detail = PG_EXCEPTION_DETAIL;
 IF m.admission_class IS DISTINCT FROM 'ordinary' OR coalesce(limit_detail::jsonb->>'ruleKey','') NOT IN
  ('email.send.ordinary.recipient.burst','email.send.ordinary.recipient.day') THEN RAISE; END IF;
 resend_scopes:=public.ticket_resend_scopes_internal_v1(m);
 IF resend_scopes IS NULL THEN RAISE; END IF;
 PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.send.ticket_resend',m.unit,m.organization),resend_scopes);
END $$;

-- SOURCE: webmail/delivery.sql
CREATE OR REPLACE FUNCTION public.webmail_submit_internal(i mail.webmail_items,p_when timestamptz)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE org bigint; destinations text[]; dest text; receipt jsonb;
 mailbox_hourly_limit constant integer:=1000; retry_at timestamptz;
 submitted_at timestamptz:=statement_timestamp();
BEGIN
 SELECT organization INTO STRICT org FROM mail.webmail_boxes WHERE id=i.mailbox FOR UPDATE;
 IF i.kind<>'draft' OR i.content->>'from' IS NULL OR NOT public.can_send_webmail(i.mailbox,i.author,i.content->>'from')
 THEN RAISE EXCEPTION 'webmail_send_denied'; END IF;
 SELECT array_agg(DISTINCT lower(btrim(value)) ORDER BY lower(btrim(value))) INTO destinations FROM jsonb_array_elements_text(
  (i.content->'to')||(i.content->'cc')||(i.content->'bcc'));
 IF coalesce(cardinality(destinations),0) NOT BETWEEN 1 AND 50 OR
  jsonb_array_length(i.content->'to')+jsonb_array_length(i.content->'cc')+jsonb_array_length(i.content->'bcc')>50 OR EXISTS (
  SELECT 1 FROM unnest(destinations) a WHERE a IS NULL OR length(a)>254 OR a !~ '^[a-z0-9._%+!-]+@[a-z0-9.-]+\.[a-z0-9-]+$')
  OR i.content->>'subject' ~ '[[:cntrl:]]' OR length(i.content->>'subject')>400
  OR NOT isfinite(p_when) THEN RAISE EXCEPTION 'webmail_invalid_message'; END IF;
 -- The mailbox lock serializes submissions. Find when the whole batch fits.
 SELECT q.created_at+interval '1 hour' INTO retry_at
 FROM mail.webmail_deliveries d JOIN public.email_messages q ON q.message_id=d.queue_id
 WHERE d.mailbox=i.mailbox AND q.created_at>submitted_at-interval '1 hour'
 ORDER BY q.created_at DESC
 OFFSET (mailbox_hourly_limit-cardinality(destinations)) LIMIT 1;
 IF FOUND THEN
  RAISE SQLSTATE 'PT429' USING MESSAGE='webmail_hourly_limit',
   DETAIL=jsonb_build_object('retryAfterSeconds',greatest(1,ceil(extract(epoch FROM retry_at-submitted_at))::integer))::text;
 END IF;
 UPDATE mail.webmail_items SET kind='outgoing',folder='outbox',send_at=p_when,changed_at=clock_timestamp()
 WHERE mailbox=i.mailbox AND id=i.id;
 FOREACH dest IN ARRAY destinations LOOP
  receipt:=public.enqueue_email('webmail',jsonb_build_object('organization',org,'actor_id',i.author),dest,
   jsonb_build_object('item',i.id,'mailbox',i.mailbox),concat_ws(':',i.mailbox,i.id,i.revision,dest),
   'WEBMAIL',p_when);
  INSERT INTO mail.webmail_deliveries VALUES(i.mailbox,i.id,i.revision,dest,(receipt->>'message_id')::uuid);
 END LOOP;
 INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(org,i.author,'send',i.mailbox,i.id::text);
END $$;
