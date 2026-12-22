-- Record scoped challenge attempts and project delivery from the existing email queue.

-- SOURCE: customer_order_changes/delivery_schema.sql
-- A bounded correlation record for authorized challenge requests.
CREATE TABLE eshop.customer_order_change_delivery_results (
 order_id bigint NOT NULL REFERENCES eshop.orders(id) ON DELETE CASCADE,
 parent_hash text NOT NULL,
 command_id uuid NOT NULL,
 proposal_hash text NOT NULL,
 organization bigint NOT NULL,
 occasion bigint NOT NULL,
 unit bigint,
 operation text NOT NULL CHECK (operation IN ('edit','cancel','withdraw','transfer')),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 reason text NOT NULL CHECK (reason IN ('processing','context','order_limit','shared_limit','email_recipient','email_service','preparation_failed','queued')),
 retry_at timestamptz,
 message_id uuid REFERENCES public.email_messages(message_id) ON DELETE SET NULL,
 PRIMARY KEY (order_id,parent_hash,command_id)
);
ALTER TABLE eshop.customer_order_change_delivery_results ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.customer_order_change_delivery_results FROM PUBLIC,anon,authenticated,service_role;
CREATE INDEX customer_change_delivery_cleanup ON eshop.customer_order_change_delivery_results(created_at);

INSERT INTO public.abuse_policy_rules
 (rule_key,budget_key,scope_kind,kind,window_seconds,bucket_seconds,base_limit,hard_cap)
VALUES
 ('email.customer_change.recipient.burst','email.customer_change','recipient','rolling',60,60,2,2),
 ('email.customer_change.recipient.day','email.customer_change','recipient','rolling',86400,3600,6,6),
 ('email.send.customer_change.recipient.burst','email.send.customer_change','recipient','rolling',60,60,2,2),
 ('email.send.customer_change.recipient.day','email.send.customer_change','recipient','rolling',86400,3600,6,6),
 ('customer_change.status.order','customer_change.status','recipient','rolling',60,60,30,30);

ALTER TABLE public.email_messages ADD COLUMN delivery_state_at timestamptz;

CREATE INDEX email_pending_expiry ON public.email_messages(expires_at,id)
 WHERE expires_at IS NOT NULL AND workflow_state IN ('pending','retry_wait','blocked','preparing');

-- SOURCE: customer_order_changes/delivery.sql
CREATE OR REPLACE FUNCTION public.is_customer_change_email_internal(m public.email_messages)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT m.message_kind='custom' AND m.code='CUSTOMER_ORDER_CHANGE' AND m.dedupe_key LIKE 'customer-change:%';
$$;
REVOKE ALL ON FUNCTION public.is_customer_change_email_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.is_customer_change_email_internal(public.email_messages) TO service_role;

CREATE OR REPLACE FUNCTION public.customer_change_email_valid_internal(m public.email_messages)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS (
  SELECT 1 FROM eshop.customer_order_change_capabilities cap
  JOIN eshop.customer_order_change_sources s ON s.capability_id=cap.id
  JOIN eshop.waitlist_capabilities parent ON parent.token_hash=cap.parent_hash AND parent.order_id=cap.order_id
  JOIN eshop.orders o ON o.id=cap.order_id AND o.form=cap.form_id
  JOIN public.forms f ON f.id=o.form AND f.occasion=o.occasion
  JOIN public.occasions oc ON oc.id=o.occasion
  JOIN eshop.customer_order_change_policies policy ON policy.form_id=f.id
  WHERE cap.id=CASE WHEN m.dedupe_key ~ '^customer-change:[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
   THEN split_part(m.dedupe_key,':',2)::uuid END
   AND (m.order_id IS NULL OR m.order_id=o.id)
   AND m.organization=oc.organization AND cap.organization_id=oc.organization
   AND m.occasion=oc.id AND m.unit IS NOT DISTINCT FROM oc.unit
   AND o.state NOT IN ('storno','expired','preparing_payment')
   AND m.recipient=public.normalize_order_email_contact(o.data->>'email')
   AND s.content_hash=m.data->>'content_hash' AND m.expires_at=cap.expires_at
   AND cap.expires_at>clock_timestamp() AND cap.revoked_at IS NULL AND cap.consumed_by IS NULL
   AND parent.expires_at>clock_timestamp() AND parent.revoked_at IS NULL AND parent.kind='order_view'
   AND parent.organization_id=oc.organization AND parent.form_id=f.id
   AND policy.revision=cap.policy_revision AND oc.customer_self_service_epoch=cap.feature_epoch
   AND CASE WHEN cap.operation='withdraw' THEN public.customer_order_feature_enabled_internal(f.id)
    ELSE public.customer_order_operation_enabled_internal(f.id,cap.operation) END
 );
$$;
REVOKE ALL ON FUNCTION public.customer_change_email_valid_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.customer_change_email_rules_internal(
 m public.email_messages,p_policy jsonb,p_budget text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE rules jsonb;
BEGIN
 IF NOT public.is_customer_change_email_internal(m) THEN RETURN p_policy; END IF;
 IF NOT public.customer_change_email_valid_internal(m) THEN
  RAISE invalid_parameter_value USING MESSAGE='customer_change_email_invalid';
 END IF;
 rules:=public.abuse_effective_rules_v1(p_budget,m.unit,m.organization)->'rules';
 IF coalesce(jsonb_array_length(rules),0)=0 THEN
  RAISE configuration_limit_exceeded USING MESSAGE='abuse_policy_missing';
 END IF;
 RETURN jsonb_set(p_policy,'{rules}',coalesce((
  SELECT jsonb_agg(r) FROM jsonb_array_elements(p_policy->'rules') r WHERE r->>'scope_kind'<>'recipient'
 ),'[]')||rules);
END $$;
REVOKE ALL ON FUNCTION public.customer_change_email_rules_internal(public.email_messages,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: emails/delivery_projection.sql
-- A single projection of provider evidence, scheduling and terminal reasons.
CREATE OR REPLACE FUNCTION public.email_delivery_projection_internal(m public.email_messages)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_strip_nulls(jsonb_build_object(
  'state',public.email_reporting_state(m),
  'phase',CASE WHEN m.delivered_at IS NOT NULL THEN 'delivered'
   WHEN m.accepted_at IS NOT NULL THEN 'provider'
   WHEN m.workflow_state IN ('sending','unknown') THEN 'handoff' ELSE 'queue' END,
  'reason',CASE WHEN m.workflow_state='expired' AND m.delivery_state_at IS NULL THEN 'link_expired'
   WHEN m.last_error IN ('recipient_deferred','capacity_deferred','recipient_expired','capacity_expired','link_expired',
    'intent_invalid','source_lock_deferred','preparation_failed','prepared_payload_invalid','lease_expired','throttled')
   THEN m.last_error
   WHEN m.provider_failure IN ('reject','rendering_failure','delay') THEN m.provider_failure END,
  'state_at',coalesce(public.email_reporting_state_at_internal(m,public.email_reporting_state(m)),
   greatest(m.delivery_state_at,(SELECT max(coalesce(a.finished_at,a.began_at,a.created_at)) FROM public.email_attempts a
    WHERE a.message_id=m.message_id)),m.created_at),
  'retry_at',CASE WHEN m.workflow_state IN ('pending','retry_wait') AND isfinite(m.target_time) THEN m.target_time END,
  'expires_at',m.expires_at,'accepted_at',m.accepted_at,'delivered_at',m.delivered_at));
$$;
REVOKE ALL ON FUNCTION public.email_delivery_projection_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.email_delivery_projection_internal(public.email_messages) TO service_role;

CREATE OR REPLACE FUNCTION public.customer_change_delivery_state_internal(m public.email_messages)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('code',200,'state',CASE
  WHEN public.email_reporting_state(m) IN ('bounce','complaint','reject','rendering_failure','suppressed','dead','cancelled') THEN 'failed'
  WHEN m.workflow_state IN ('sending','unknown') AND m.accepted_at IS NULL THEN 'unknown'
  WHEN m.delivered_at IS NOT NULL AND m.expires_at>statement_timestamp() THEN 'delivered'
  WHEN m.accepted_at IS NOT NULL AND m.expires_at>statement_timestamp() THEN 'accepted'
  WHEN m.accepted_at IS NOT NULL OR m.delivered_at IS NOT NULL THEN 'link_expired'
  WHEN m.workflow_state='expired' OR m.expires_at<=statement_timestamp() THEN 'expired'
  WHEN public.email_delivery_projection_internal(m)->>'reason' IN ('recipient_deferred','capacity_deferred','source_lock_deferred')
    OR m.workflow_state IN ('blocked','retry_wait') THEN 'deferred'
  ELSE 'queued' END);
$$;
REVOKE ALL ON FUNCTION public.customer_change_delivery_state_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

-- Called with the queue capacity fence held. It cannot change a started permit.
CREATE OR REPLACE FUNCTION public.expire_unsent_email_internal(p_message bigint,p_next timestamptz,p_reason text)
RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE m public.email_messages; terminal_reason text;
BEGIN
 terminal_reason:=CASE p_reason WHEN 'recipient_deferred' THEN 'recipient_expired'
  WHEN 'capacity_deferred' THEN 'capacity_expired' ELSE 'link_expired' END;
 UPDATE public.email_messages SET workflow_state='expired',last_error=terminal_reason,
  delivery_state_at=clock_timestamp(),lease_token=NULL,lease_until=NULL
 WHERE id=p_message AND workflow_state IN ('pending','retry_wait','blocked','preparing')
  AND expires_at IS NOT NULL AND (expires_at<=clock_timestamp() OR expires_at<=p_next)
 RETURNING * INTO m;
 IF NOT FOUND THEN RETURN false; END IF;
 UPDATE public.email_attempts SET state='cancelled',finished_at=clock_timestamp(),error_code=terminal_reason
 WHERE message_id=m.message_id AND state='preparing';
 PERFORM public.notification_center_email_internal(m.message_id);
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.expire_unsent_email_internal(bigint,timestamptz,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.expire_waiting_email_batch_internal(p_capacity_until timestamptz,p_limit integer)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE expiring record;
BEGIN
 FOR expiring IN SELECT id,target_time,last_error,expires_at,
   message_kind='waitlist_offer' OR public.is_customer_change_email_internal(m) critical
  FROM public.email_messages m
  WHERE expires_at IS NOT NULL AND workflow_state IN ('pending','retry_wait','blocked','preparing')
   AND (expires_at<=statement_timestamp() OR (p_capacity_until IS NULL AND isfinite(target_time) AND target_time>=expires_at)
    OR (workflow_state IN ('pending','retry_wait') AND p_capacity_until>=expires_at
     AND (message_kind='waitlist_offer' OR public.is_customer_change_email_internal(m))))
   AND (p_capacity_until IS NULL OR expires_at<=greatest(statement_timestamp(),p_capacity_until))
  ORDER BY expires_at,id LIMIT p_limit FOR UPDATE SKIP LOCKED LOOP
  PERFORM public.expire_unsent_email_internal(expiring.id,
   greatest(CASE WHEN isfinite(expiring.target_time) THEN expiring.target_time END,
    CASE WHEN expiring.critical THEN p_capacity_until END),
   CASE WHEN expiring.critical AND p_capacity_until>=expiring.expires_at
    AND expiring.last_error IS DISTINCT FROM 'recipient_deferred' THEN 'capacity_deferred' ELSE expiring.last_error END);
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.expire_waiting_email_batch_internal(timestamptz,integer) FROM PUBLIC,anon,authenticated,service_role;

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
  -- System producers without a Unit retain tenant and recipient bounds.
  policy:=jsonb_set(policy,'{rules}',(SELECT jsonb_agg(value) FROM jsonb_array_elements(policy->'rules') WHERE value->>'scope_kind'<>'unit'));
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
END $$;

-- SOURCE: abuse/ticket_resend.sql
CREATE OR REPLACE FUNCTION public.charge_email_send_recipient_internal_v1(m public.email_messages)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE resend_scopes jsonb; limit_detail text; policy jsonb;
BEGIN
 policy:=public.abuse_effective_rules_v1('email.send.'||m.admission_class,m.unit,m.organization);
 IF m.admission_class='ordinary' THEN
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

-- SOURCE: notification_center/email.sql
CREATE OR REPLACE FUNCTION public.notification_center_email_internal(p_message uuid,p_at timestamptz DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE m public.email_messages; a public.notification_center_organizations; old public.notification_center_source_state;
 projection jsonb; reason text; fact_at timestamptz; ev uuid; seen jsonb; key text:='email:'||p_message; due_at timestamptz;
BEGIN
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter','webmail') THEN RETURN; END IF;
 IF NOT FOUND THEN RETURN; END IF;
 PERFORM pg_advisory_xact_lock_shared(hashtextextended('notification-center-organization:'||m.organization,0));
 p_at:=coalesce(p_at,clock_timestamp());
 SELECT * INTO a FROM public.notification_center_organizations WHERE organization=m.organization FOR SHARE;
 IF NOT FOUND THEN RETURN; END IF;
 -- Cancellation retires recovery of the original order messages. Provider
 -- callbacks can arrive later; preserve their audit facts without re-alerting.
 -- A failed cancellation notice is a separate, still relevant incident.
 IF m.order_id IS NOT NULL AND m.message_kind<>'order_storno' AND EXISTS(
  SELECT 1 FROM eshop.orders o WHERE o.id=m.order_id AND o.occasion=m.occasion AND o.state='storno') THEN
  PERFORM public.notification_center_prepared_invalidate(ev.id) FROM public.notification_center_events ev WHERE ev.organization=m.organization AND ev.source_key=key AND ev.status<>'recovered';
  UPDATE public.notification_center_events SET status='recovered'
   WHERE organization=m.organization AND source_key=key AND kind='email_problem';
  RETURN;
 END IF;
 projection:=public.email_delivery_projection_internal(m);
 reason:=public.email_reporting_state(m);
 IF m.workflow_state='expired' AND m.delivery_state_at IS NOT NULL AND m.accepted_at IS NULL
  AND (m.message_kind='waitlist_offer' OR public.is_customer_change_email_internal(m)) THEN
  reason:=projection->>'reason';
 END IF;
 -- Alert on a failed attempt immediately. Ordinary waiting and brief rate
 -- limiting still use the grace period below.
 IF reason='rendering_failure' THEN
  reason:='provider_rendering_failed';
 ELSIF reason IN ('retry_wait','unknown','dead') AND nullif(m.last_error,'') IS NOT NULL
    AND m.last_error<>'throttled' AND (reason='unknown' OR m.expires_at IS NULL OR m.expires_at>p_at) THEN
  reason:=CASE
   WHEN m.last_error IN ('preparation_failed','prepared_payload_invalid') THEN 'preparation_failed'
   WHEN reason='unknown' THEN 'send_outcome_unknown'
   ELSE 'sending_failed'
  END;
 END IF;
 SELECT * INTO old FROM public.notification_center_source_state WHERE organization=m.organization AND source_key=key FOR UPDATE;
 due_at:=coalesce((old.state->>'dueAt')::timestamptz,m.target_time);
 IF reason IN ('unknown','retry_wait','pending','preparing','delay') THEN
  IF m.expires_at<=p_at OR m.workflow_state IN ('cancelled','expired') THEN reason:=NULL;
  ELSIF p_at<due_at+interval '30 minutes' AND NOT coalesce(((m.message_kind='waitlist_offer' OR public.is_customer_change_email_internal(m)) AND m.expires_at<=p_at+interval '5 minutes'),false) THEN reason:=NULL;
  ELSE reason:=CASE WHEN projection->>'reason' IN ('recipient_deferred','capacity_deferred')
    THEN projection->>'reason' ELSE 'delayed' END; END IF;
 END IF;
 IF reason='suppressed' AND EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(m.recipient) AND created_at<m.created_at) THEN reason:=NULL; END IF;
 IF reason NOT IN ('complaint','bounce','reject','provider_rendering_failed','preparation_failed','sending_failed',
   'send_outcome_unknown','dead','suppressed','delayed','post_action_failed','recipient_deferred','capacity_deferred','recipient_expired','capacity_expired','link_expired') THEN reason:=NULL; END IF;
 fact_at:=CASE reason WHEN 'complaint' THEN m.complained_at WHEN 'bounce' THEN m.bounced_at
 WHEN 'reject' THEN (SELECT min(provider_time) FROM public.email_delivery_events WHERE message_id=m.message_id AND event_type='reject')
 WHEN 'provider_rendering_failed' THEN (SELECT min(provider_time) FROM public.email_delivery_events WHERE message_id=m.message_id AND event_type='rendering_failure')
 WHEN 'recipient_expired' THEN m.delivery_state_at WHEN 'capacity_expired' THEN m.delivery_state_at
 WHEN 'link_expired' THEN m.delivery_state_at
 WHEN 'delayed' THEN least(p_at,due_at+interval '30 minutes') ELSE p_at END;
 seen:=coalesce(old.state->'seen','[]');
 IF reason IS NOT NULL AND coalesce(fact_at,p_at)>=a.initialized_at AND NOT seen ? reason THEN
  ev:=public.notification_center_publish_internal(m.organization,m.occasion,'email_problem',key,
    jsonb_build_object('messageId',m.message_id,'messageKind',m.message_kind,'reason',reason,'delivery',projection),NULL,coalesce(fact_at,p_at));
  IF ev IS NOT NULL AND old.state->>'eventId'=ev::text THEN
   PERFORM public.notification_center_prepared_invalidate((old.state->>'eventId')::uuid);
   UPDATE public.notification_center_events SET attention_revision=attention_revision+1,status='active',
    data=data||jsonb_build_object('reason',reason,'delivery',projection) WHERE id=(old.state->>'eventId')::uuid;
   PERFORM public.notification_center_capture_recipients_internal((old.state->>'eventId')::uuid,NULL);
  END IF;
  seen:=seen||jsonb_build_array(reason);
 ELSIF reason IS NULL AND old.state->>'eventId' IS NOT NULL
  AND (m.order_id IS NULL OR m.message_kind NOT IN ('order_confirmation','order_tickets'))
  AND public.email_reporting_state(m) IN ('delivery','open','click','accepted') THEN
  PERFORM public.notification_center_prepared_invalidate((old.state->>'eventId')::uuid);
  UPDATE public.notification_center_events SET status='recovered' WHERE id=(old.state->>'eventId')::uuid;
 END IF;
 INSERT INTO public.notification_center_source_state(organization,source_key,state)
 VALUES(m.organization,key,jsonb_build_object('reason',reason,'seen',seen,'dueAt',due_at,'eventId',coalesce(ev::text,old.state->>'eventId')))
 ON CONFLICT(organization,source_key) DO UPDATE SET state=excluded.state,observed_at=p_at;
 PERFORM public.notification_center_reconcile_order_email_internal(m.order_id);
END $$;

-- SOURCE: notification_center/maintenance.sql
CREATE OR REPLACE FUNCTION public.maintain_notification_center(p_limit integer DEFAULT 100) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE m record; maximum bigint; after_id bigint; processed integer:=0; projected integer; availability integer; purge_ids uuid[];
BEGIN
 PERFORM public.notification_center_require_service();
 INSERT INTO public.notification_center_maintenance(name) VALUES('email') ON CONFLICT DO NOTHING;
 SELECT cursor INTO after_id FROM public.notification_center_maintenance WHERE name='email' FOR UPDATE SKIP LOCKED;
 IF FOUND THEN
  FOR m IN SELECT em.id,em.message_id FROM public.email_messages em JOIN public.notification_center_organizations a ON a.organization=em.organization
   LEFT JOIN public.notification_center_source_state ns ON ns.organization=em.organization AND ns.source_key='email:'||em.message_id
   WHERE em.id>after_id AND em.workflow_state IN ('pending','preparing','sending','retry_wait','unknown')
   AND (coalesce((ns.state->>'dueAt')::timestamptz,em.target_time)<=clock_timestamp()-interval '30 minutes' OR ((em.message_kind='waitlist_offer' OR public.is_customer_change_email_internal(em)) AND em.expires_at<=clock_timestamp()+interval '5 minutes'))
   ORDER BY em.id LIMIT greatest(1,least(p_limit,500)) LOOP
   PERFORM public.notification_center_email_internal(m.message_id); maximum:=m.id; processed:=processed+1;
  END LOOP;
  UPDATE public.notification_center_maintenance SET cursor=coalesce(maximum,0) WHERE name='email';
 END IF;
 availability:=public.notification_center_evaluate_forms_internal(p_limit);
 projected:=public.project_notification_center(p_limit);
 -- Retain active incidents; cleanup is projection-only, never business/email history.
 DELETE FROM public.notification_center_deliveries WHERE (event_id,recipient,attention_revision) IN (
  SELECT d.event_id,d.recipient,d.attention_revision FROM public.notification_center_deliveries d JOIN public.notification_center_events e ON e.id=d.event_id
  WHERE d.delivered_at<clock_timestamp()-interval '90 days' AND (e.status='recovered' OR e.kind NOT IN ('email_problem','bank_problem','payment_problem','provider_problem','capacity_full','capacity_warning')) LIMIT greatest(1,least(p_limit,500)));
 SELECT array_agg(id) INTO purge_ids FROM (SELECT e.id FROM public.notification_center_events e
  WHERE e.occurred_at<clock_timestamp()-interval '90 days' AND (e.status='recovered' OR e.kind NOT IN ('email_problem','bank_problem','payment_problem','provider_problem','capacity_full','capacity_warning'))
  AND NOT EXISTS(SELECT 1 FROM public.notification_center_deliveries WHERE event_id=e.id) AND e.projected_revision=e.attention_revision
  LIMIT greatest(1,least(p_limit,500)) FOR UPDATE SKIP LOCKED) expired;
 -- Retract derived counts and dirty-source debt before recipients cascade away.
 -- A recovered long-running incident may still have an unprocessed repair.
 IF cardinality(purge_ids)>0 THEN
  PERFORM public.notification_center_prepared_delete_events(purge_ids);
  DELETE FROM public.notification_center_events WHERE id=ANY(purge_ids);
 END IF;
 RETURN jsonb_build_object('evaluated',processed,'projected',projected,'availabilityEvaluated',availability);
END $$;

-- SOURCE: emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.email_intent_valid(p_message public.email_messages) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_order eshop.orders; v_pi eshop.payment_info; v_occ public.occasions; v_form public.forms; v_feature jsonb; v_deposit jsonb; v_template_epoch bigint; template_audit jsonb; bank_enabled boolean;
BEGIN
 IF public.is_customer_change_email_internal(p_message) THEN
  RETURN public.customer_change_email_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='webmail_unread_digest' THEN
  PERFORM public.require_service_role();
  RETURN public.webmail_digest_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='webmail' THEN
  PERFORM public.require_service_role();
  RETURN public.webmail_intent_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='newsletter' THEN
  PERFORM public.require_service_role();
  RETURN public.newsletter_intent_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='buyer_notice' THEN
  PERFORM public.require_service_role();
  RETURN public.buyer_email_intent_valid_internal(p_message,clock_timestamp());
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='MEASUREMENT_APPROVAL_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM analytics.unit_measurement_request q JOIN public.units u ON u.id=q.unit
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE q.unit=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND q.revision=coalesce((p_message.data->>'request_revision')::integer,1)
    AND public.unit_measurement_approval_internal(u.id)->'approved'='false'::jsonb
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 -- Messages queued by older releases expire without notifying anyone.
 IF p_message.message_kind='custom' AND p_message.code='META_CAPI_APPROVAL_REQUEST' THEN
  RETURN false;
 END IF;
 IF p_message.message_kind='admin_notification_digest' THEN
  RETURN p_message.recipient IS NOT DISTINCT FROM public.get_user_delivery_email(p_message.recipient_user)
   AND coalesce(jsonb_array_length(public.notification_center_email_context_internal(p_message.notification_dispatch_id,p_message.recipient_user)->'items'),0)>0;
 END IF;

 PERFORM public.require_service_role();
 IF public.is_demo_occasion(p_message.occasion) THEN RETURN false; END IF;
 IF p_message.expires_at<=now() THEN RETURN false; END IF;
 IF p_message.message_kind='sign_in' AND EXISTS(SELECT 1 FROM public.occasion_users ou
   WHERE ou.occasion=p_message.occasion AND ou."user"=p_message.recipient_user AND (ou.is_editor OR ou.is_editor_view OR ou.is_manager)) THEN
  RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_INVITATION' THEN
  RETURN EXISTS(SELECT 1 FROM public.access_invitations i WHERE i.message_id=p_message.message_id
   AND i.accepted_at IS NULL AND public.access_invitation_valid_internal_v1(i)
   AND i.email=p_message.recipient AND i.occasion IS NOT DISTINCT FROM p_message.occasion AND i.unit=p_message.unit AND i.organization=p_message.organization);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_ACCESS_NOTICE' THEN
  RETURN public.can_manage_member_access_as_actor_internal_v1(p_message.producer_actor,
   CASE WHEN p_message.occasion IS NULL THEN 'unit' ELSE 'occasion' END,coalesce(p_message.occasion,p_message.unit))
   AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
   AND CASE WHEN p_message.occasion IS NULL THEN EXISTS(SELECT 1 FROM public.unit_users WHERE unit=p_message.unit AND "user"=p_message.recipient_user)
    ELSE EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=p_message.occasion AND "user"=p_message.recipient_user) END;
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND p.status='pending'
    AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_APPROVED' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organizations o ON o.id=u.organization
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND o.data->'UNIT_VERIFICATION_APPROVAL_EMAIL'='true'::jsonb
    AND p.status='verified' AND p.reviewed_organization_id=u.organization AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
    AND ((p.reviewed_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.organization_users ou
     WHERE ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin))
    OR (p.submitted_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.unit_users uu
     WHERE uu.unit=u.id AND uu."user"=p_message.recipient_user AND uu.is_manager))));
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORGANIZER_SENDER_VERIFIED' THEN
  RETURN EXISTS(SELECT 1 FROM public.organizer_email_senders s JOIN public.units u ON u.id=s.unit_id
   WHERE s.id::text=p_message.data->>'senderId' AND s.unit_id=p_message.unit
    AND u.organization=p_message.organization AND s.disabled_at IS NULL
    AND s.verified_at=(p_message.data->>'verifiedAt')::timestamptz AND s.address=p_message.data->>'address'
    AND public.normalize_order_email_contact(
     public.get_verified_unit_identity_internal(s.unit_id)->>'contactEmail')=p_message.recipient);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_confirmation' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_opened' THEN
  RETURN public.sale_opening_intent_valid_internal(p_message);
 END IF;
 IF p_message.order_id IS NULL THEN
  IF p_message.recipient_user IS NOT NULL AND p_message.message_kind<>'deletion_complete' THEN
   IF p_message.message_kind<>'gotrue' AND public.get_user_delivery_email(p_message.recipient_user) IS DISTINCT FROM p_message.recipient THEN RETURN false; END IF;
   IF p_message.data ? 'sign_in_code_version' AND NOT EXISTS(SELECT 1 FROM public.sign_in_codes WHERE user_id=p_message.recipient_user AND version::text=p_message.data->>'sign_in_code_version' AND expires_at>now() AND consumed_at IS NULL AND attempts<5) THEN RETURN false; END IF;
   IF p_message.data ? 'password_version' AND NOT EXISTS(SELECT 1 FROM auth.users WHERE id=p_message.recipient_user AND encode(extensions.digest(encrypted_password,'sha256'),'hex')=p_message.data->>'password_version') THEN RETURN false; END IF;
   IF p_message.data ? 'reset_hash' AND NOT EXISTS(SELECT 1 FROM public.user_reset_token WHERE "user"=p_message.recipient_user AND encode(extensions.digest(token::text,'sha256'),'hex')=p_message.data->>'reset_hash') THEN RETURN false; END IF;
  END IF;
  IF p_message.data ? 'deletion_request' AND NOT EXISTS(SELECT 1 FROM public.account_deletion_requests WHERE id=(p_message.data->>'deletion_request')::uuid AND status IN ('email_pending','email_sent') AND expires_at>now()) THEN RETURN false; END IF;
  IF p_message.data ? 'google_attempt' AND NOT EXISTS(SELECT 1 FROM public.external_login_attempts WHERE id=(p_message.data->>'google_attempt')::uuid AND mailbox_hash=p_message.data->>'mailbox_hash' AND expires_at>now() AND NOT mailbox_verified) THEN RETURN false; END IF;
  RETURN true;
 END IF;
 SELECT * INTO v_order FROM eshop.orders WHERE id=p_message.order_id;
 IF v_order.id IS NULL OR v_order.occasion<>p_message.occasion THEN RETURN false; END IF;
 IF p_message.data->>'repair_payment_fingerprint' IS NOT NULL AND p_message.data->>'repair_payment_fingerprint' IS DISTINCT FROM public.order_email_payment_fingerprint(v_order.id) THEN RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN
  RETURN v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.order_overview_sources s JOIN eshop.waitlist_capabilities c USING(token_hash)
   WHERE s.command_id=(p_message.data->>'order_overview_command')::uuid AND c.kind='order_view'
   AND c.order_id=v_order.id AND c.form_id=v_order.form AND c.organization_id=p_message.organization
   AND c.revoked_at IS NULL AND c.expires_at>now() AND s.expires_at=c.expires_at);
 END IF;
 IF p_message.message_kind='waitlist_confirmation' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='waitlist_offer' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.waitlist_offers w JOIN eshop.waitlist_offer_slots s ON s.offer_id=w.id
   WHERE w.id=(p_message.data->>'offer_id')::uuid AND w.order_id=v_order.id AND w.expires_at>clock_timestamp() AND s.outcome='pending');
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  v_template_epoch:=coalesce((SELECT e.revision FROM eshop.payment_template_epochs e WHERE e.occasion_id=v_order.occasion),0);
  bank_enabled:=coalesce(public.payment_method_policy_enabled_internal(v_occ.unit,'bank'),false);
  IF p_message.data ? 'paymentTemplateEpoch' THEN
   IF (p_message.data->>'paymentTemplateEpoch')::bigint IS DISTINCT FROM v_template_epoch THEN RETURN false; END IF;
  ELSIF p_message.prepared IS NOT NULL AND (NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method)) THEN
   -- An encrypted legacy snapshot has no attestation for the current template.
   -- Preserve it as audit; a new authorized preparation must replace the intent.
   RETURN false;
  END IF;
  IF NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method) THEN
   template_audit:=public.payment_template_audit_internal(v_order.occasion);
   IF template_audit->'compatible' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  END IF;
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice') THEN
  IF p_message.data#>>'{collectionAction,policyRevision}' IS NULL THEN RETURN false; END IF;
  IF public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}' THEN RETURN false; END IF;
 END IF;
 IF p_message.data#>'{collectionAction,allowed}'='true'::jsonb THEN
 IF (
  public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb OR
  public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}') THEN RETURN false; END IF;
 END IF;
 IF p_message.message_kind='order_storno' THEN
  IF EXISTS(SELECT 1 FROM eshop.order_deletion_fences WHERE order_id=v_order.id) THEN RETURN false; END IF;
  IF NOT p_message.data ? 'cancellationSettlement' THEN RETURN true; END IF;
  RETURN public.normalize_order_email_contact(v_order.data->>'email')=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.cancellation_cases c JOIN eshop.cancellation_revisions r ON r.case_id=c.id
   LEFT JOIN eshop.cancellation_payment_instructions i ON i.case_id=r.case_id AND i.revision=r.revision
   WHERE c.order_id=v_order.id AND c.id::text=p_message.data#>>'{cancellationSettlement,caseId}'
    AND r.revision::text=p_message.data#>>'{cancellationSettlement,revision}'
    AND r.revision=(SELECT max(newer.revision) FROM eshop.cancellation_revisions newer WHERE newer.case_id=c.id)
    AND coalesce(i.details,'null'::jsonb)=p_message.data#>'{cancellationSettlement,payment}'
    AND (r.confirmed_balance IS NULL OR (public.cancellation_case_balance_internal(c.id)->>'balance')::numeric=r.confirmed_balance)
  );
 END IF;
 IF v_order.state IN ('storno','expired','preparing_payment') THEN RETURN false; END IF;
 IF p_message.message_kind='order_tickets'
  AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x."order"=v_order.id AND public.ticket_transfer_completed_internal(x.ticket))
  AND NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.tickets t ON t.id=x.ticket
    WHERE x."order"=v_order.id AND t.state IN ('paid','sent','used') AND NOT public.ticket_transfer_completed_internal(t.id)) THEN
  RETURN false;
 END IF;
 IF p_message.message_kind IN ('order_payment_notice','order_tickets') THEN
  IF EXISTS(SELECT 1 FROM eshop.payment_info WHERE id=v_order.payment_info AND public.payment_method_is_online_internal(payment_method))
   AND public.provider_order_payment_projection_internal(v_order.id)->>'admissionState' IS DISTINCT FROM 'valid' THEN RETURN false; END IF;
  RETURN v_order.state IN ('paid','sent') AND v_order.email_payment_version=p_message.source_version
   AND (p_message.data->>'manual'='true' OR v_order.data->>'email'=p_message.recipient);
 END IF;
 IF p_message.message_kind='order_confirmation' THEN
  RETURN public.order_checkout_email_kind_internal(v_order.id)='order_confirmation'
   AND v_order.state IN ('ordered','paid') AND v_order.email_payment_version=p_message.source_version
   AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='order_reminder' THEN
  IF public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  IF v_pi.payment_method<>'bank' OR v_pi.data#>>'{payment_policy,mode}'='none' THEN RETURN false; END IF;
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_form FROM public.forms WHERE id=v_order.form;
  SELECT x INTO v_feature FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='form';
  SELECT x INTO v_deposit FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='deposit';
  IF p_message.target_time<now()-interval '7 days' OR p_message.source_version IS DISTINCT FROM v_pi.email_reminder_version
   OR coalesce((v_feature->>'is_enabled')::boolean,false)=false
   OR coalesce((v_form.data->>'is_reminder_enabled')::boolean,(v_feature->>'reminder_is_enabled')::boolean,true)=false THEN RETURN false; END IF;
  IF (p_message.data->>'is_deposit_reminder')::boolean IS TRUE THEN
   RETURN v_order.state IN ('paid','sent') AND v_pi.deposit_amount IS NOT NULL AND coalesce(v_pi.paid,0)-coalesce(v_pi.returned,0)+public.cancellation_participation_delta_internal(v_pi.id)<v_pi.amount
    AND (v_deposit->>'is_enabled')::boolean IS TRUE AND v_deposit->>'deposit_deadline' IS DISTINCT FROM 'on_site';
  END IF;
  RETURN v_order.state='ordered' AND v_pi.deadline IS NOT NULL AND coalesce((v_pi.data->>'current_version_reminded')::boolean,false)=false;
 END IF;
 RETURN true;
END $$;
CREATE OR REPLACE FUNCTION public.claim_email() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_row public.email_messages; v_cap public.email_capacity; v_attempt uuid; v_token uuid:=extensions.gen_random_uuid(); v_wait integer; v_retry_at timestamptz;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO v_cap FROM public.email_capacity FOR UPDATE;
 PERFORM public.recover_email_leases();
 UPDATE public.email_capacity SET heartbeat_at=now() WHERE singleton;
 PERFORM public.expire_waiting_email_batch_internal(greatest(v_cap.next_send_at,v_cap.circuit_until,v_cap.probe_until),20);
 IF v_cap.paused OR v_cap.quota_at IS NULL OR v_cap.quota_at<now()-interval '15 minutes' OR v_cap.circuit_until>now()
  OR (SELECT count(*) FROM public.email_messages WHERE workflow_state='preparing' AND lease_until>now())>=v_cap.max_preparing THEN RETURN NULL; END IF;
 SELECT (x->>'base_limit')::integer INTO v_wait FROM jsonb_array_elements(public.abuse_effective_rules_v1('email.dispatch',NULL,NULL)->'rules') x;
 IF v_wait IS NULL THEN RAISE configuration_limit_exceeded USING MESSAGE='abuse_policy_missing'; END IF;
 SELECT * INTO v_row FROM public.email_messages m
 WHERE workflow_state IN ('pending','retry_wait') AND target_time<=now()
 AND (m.prepared IS NOT NULL OR m.message_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue','order_confirmation')
  OR (SELECT count(*) FROM public.email_messages heavy WHERE heavy.workflow_state='preparing' AND heavy.lease_until>now() AND heavy.prepared IS NULL
   AND heavy.message_kind NOT IN ('registration','sign_in','reset_password','google_mailbox','gotrue','order_confirmation'))<greatest(1,v_cap.max_preparing-1))
 AND (m.message_kind NOT IN ('webmail','buyer_notice','newsletter') OR NOT EXISTS(
  SELECT 1 FROM public.email_messages bulk WHERE bulk.message_kind IN ('webmail','buyer_notice','newsletter')
   AND bulk.workflow_state='preparing' AND bulk.lease_until>now()))
 AND (public.is_customer_change_email_internal(m) OR NOT EXISTS(SELECT 1 FROM public.email_messages prior WHERE prior.order_id=m.order_id AND prior.message_kind='order_confirmation'
  AND m.message_kind<>'order_confirmation' AND prior.workflow_state NOT IN ('accepted','cancelled','expired')))
 ORDER BY CASE WHEN m.message_kind='webmail' THEN 85 WHEN m.message_kind='newsletter' THEN 95 WHEN m.message_kind='buyer_notice' THEN 90 WHEN m.message_kind='admin_notification_digest' THEN 80 WHEN m.created_at<=now()-make_interval(secs=>v_wait) THEN 0 ELSE priority END,
 (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.organization=m.organization AND served.last_claimed_at IS NOT NULL) NULLS FIRST,
 CASE WHEN m.unit IS NULL THEN (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.organization=m.organization AND served.unit IS NULL AND served.last_claimed_at IS NOT NULL)
 ELSE (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.unit=m.unit AND served.last_claimed_at IS NOT NULL) END NULLS FIRST,target_time,id FOR UPDATE SKIP LOCKED LIMIT 1;
 IF v_row.id IS NULL THEN RETURN NULL; END IF;
 IF public.expire_unsent_email_internal(v_row.id,v_row.target_time,v_row.last_error) THEN
  RETURN jsonb_build_object('skipped',true);
 END IF;
 IF NOT public.email_intent_valid(v_row) THEN
  UPDATE public.email_messages SET workflow_state=CASE WHEN expires_at<=now() THEN 'expired' ELSE 'cancelled' END,last_error=CASE WHEN v_row.message_kind='admin_notification_digest' AND v_row.recipient IS DISTINCT FROM public.get_user_delivery_email(v_row.recipient_user) THEN 'destination_changed' ELSE 'intent_invalid' END WHERE id=v_row.id;
  RETURN jsonb_build_object('skipped',true);
 END IF;
 IF v_row.admission_pending THEN
  IF v_row.message_kind<>'order_reminder' OR public.email_admission_class_v1(v_row) IS DISTINCT FROM 'transactional' THEN
   UPDATE public.email_messages SET workflow_state='cancelled',last_error='intent_invalid' WHERE id=v_row.id;
   RETURN jsonb_build_object('skipped',true);
  END IF;
  BEGIN
   v_retry_at:=public.admit_transactional_email_rate_internal(v_row,true);
  EXCEPTION WHEN SQLSTATE 'PT429' THEN
   UPDATE public.email_messages SET workflow_state='blocked',last_error='admission_policy_change_required' WHERE id=v_row.id;
   RETURN jsonb_build_object('skipped',true);
  END;
  IF v_retry_at IS NOT NULL THEN
   UPDATE public.email_messages SET target_time=least(expires_at,v_retry_at) WHERE id=v_row.id;
   RETURN jsonb_build_object('skipped',true);
  END IF;
 END IF;
 IF v_row.message_kind='admin_notification_digest' AND v_row.prepared IS NULL THEN
  PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.notification.prepare',NULL,NULL),
   jsonb_build_object('global','all','recipient',v_row.recipient_user::text));
 END IF;
 UPDATE public.email_messages SET workflow_state='preparing',admission_pending=false,
  last_claimed_at=now(),lease_token=v_token,lease_until=now()+interval '90 seconds' WHERE id=v_row.id RETURNING * INTO v_row;
 INSERT INTO public.email_attempts(message_id,lease_token,state) VALUES(v_row.message_id,v_token,'preparing') RETURNING attempt_id INTO v_attempt;
 RETURN to_jsonb(v_row)||jsonb_build_object('attempt_id',v_attempt);
END $$;
CREATE OR REPLACE FUNCTION public.begin_email_send(p_attempt uuid,p_token uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_attempt public.email_attempts; v_row public.email_messages; v_cap public.email_capacity; v_rate numeric; v_daily numeric; v_used numeric; v_detail text; v_retry integer; v_bulk_fenced boolean:=true;
BEGIN
 PERFORM public.require_service_role();
 PERFORM 1 FROM public.notification_center_email_profiles p JOIN public.email_messages m ON m.recipient_user=p.recipient
 JOIN public.email_attempts a ON a.message_id=m.message_id WHERE a.attempt_id=p_attempt AND m.message_kind='admin_notification_digest' FOR UPDATE OF p;

 -- Order the Webmail send permit against address and access changes before taking queue locks.
 PERFORM 1 FROM mail.webmail_settings s JOIN public.email_messages m ON m.organization=s.organization
 JOIN public.email_attempts a ON a.message_id=m.message_id
 WHERE a.attempt_id=p_attempt AND m.message_kind='webmail' FOR SHARE OF s;
 PERFORM public.payment_policy_fence_internal(m.organization) FROM public.email_messages m
 JOIN public.email_attempts a ON a.message_id=m.message_id WHERE a.attempt_id=p_attempt AND m.order_id IS NOT NULL;
 PERFORM 1 FROM public.forms f JOIN public.sale_opening_campaigns c ON c.form_id=f.id
  JOIN public.email_messages m ON m.data->>'campaign_id'=c.id::text
  JOIN public.email_attempts a ON a.message_id=m.message_id
  WHERE a.attempt_id=p_attempt AND m.message_kind IN ('sale_opening_opened') FOR UPDATE OF f;
 SELECT m.* INTO v_row FROM public.email_messages m JOIN public.email_attempts a ON a.message_id=m.message_id
  WHERE a.attempt_id=p_attempt AND a.lease_token=p_token AND a.state='preparing' AND m.message_kind IN ('buyer_notice','newsletter');
 IF FOUND THEN
  v_bulk_fenced:=CASE WHEN v_row.message_kind='newsletter' THEN public.try_lock_newsletter_intent_internal(v_row)
   ELSE public.try_lock_buyer_email_intent_internal(v_row) END;
 END IF;
 -- Serialize policy changes before capacity, then use the existing capacity -> order lock order.
 PERFORM public.lock_blueprint_scope_internal(ARRAY[m.occasion])
 FROM public.email_messages m JOIN public.email_attempts a ON a.message_id=m.message_id
 WHERE a.attempt_id=p_attempt AND a.lease_token=p_token AND a.state='preparing'
  AND m.order_id IS NOT NULL AND public.is_customer_change_email_internal(m);
 SELECT * INTO v_cap FROM public.email_capacity FOR UPDATE;
 SELECT * INTO v_attempt FROM public.email_attempts WHERE attempt_id=p_attempt;
 SELECT * INTO v_row FROM public.email_messages WHERE message_id=v_attempt.message_id;
 IF v_row.order_id IS NOT NULL THEN PERFORM 1 FROM eshop.orders WHERE id=v_row.order_id FOR UPDATE; END IF;
 SELECT * INTO v_attempt FROM public.email_attempts WHERE attempt_id=p_attempt FOR UPDATE;
 SELECT * INTO v_row FROM public.email_messages WHERE message_id=v_attempt.message_id FOR UPDATE;
 IF v_attempt.lease_token IS DISTINCT FROM p_token OR v_row.lease_token IS DISTINCT FROM p_token THEN RAISE EXCEPTION 'stale_email_attempt'; END IF;
 IF v_attempt.state<>'preparing' THEN RETURN jsonb_build_object('disposition','replay','state',v_attempt.state); END IF;
 IF v_row.workflow_state<>'preparing' OR v_row.lease_until<=now() OR v_row.prepared IS NULL THEN RAISE EXCEPTION 'stale_email_attempt'; END IF;
 IF public.expire_unsent_email_internal(v_row.id,v_row.target_time,v_row.last_error) THEN
  RETURN jsonb_build_object('disposition','cancelled');
 END IF;
 IF NOT v_bulk_fenced THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now()+interval '1 second',
   lease_token=NULL,lease_until=NULL,last_error='source_lock_deferred' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='source_lock_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 IF NOT public.email_intent_valid(v_row) OR EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(v_row.recipient)) THEN
  UPDATE public.email_messages SET last_error=CASE WHEN v_row.message_kind='admin_notification_digest' AND v_row.recipient IS DISTINCT FROM public.get_user_delivery_email(v_row.recipient_user) THEN 'destination_changed' ELSE 'intent_invalid' END,workflow_state=CASE WHEN EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(v_row.recipient)) THEN 'suppressed' ELSE 'cancelled' END WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now() WHERE attempt_id=p_attempt;
  PERFORM public.notification_center_email_internal(v_row.message_id);
  RETURN jsonb_build_object('disposition','cancelled');
 END IF;
 -- A partial acceptance can change a queued offer after its rendered snapshot
 -- was cached. Re-render within this same queue before granting a send permit.
 IF v_row.message_kind='waitlist_offer' AND
  (v_row.post_action->>'waitlist_pending_count')::bigint IS DISTINCT FROM
  (SELECT count(*) FROM eshop.waitlist_offer_slots
   WHERE offer_id=(v_row.data->>'offer_id')::uuid AND outcome='pending') THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now(),
   prepared=NULL,prepared_hash=NULL,prepared_at=NULL,
   post_action=post_action-'waitlist_pending_count',lease_token=NULL,lease_until=NULL,
   last_error='offer_snapshot_changed' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),
   error_code='offer_snapshot_changed' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 -- Only unstarted provider attempts can discard a stale Wallet snapshot.
 IF v_row.message_kind='order_tickets' AND v_row.post_action->>'wallet_fingerprint'
  IS DISTINCT FROM public.ticket_wallet_fingerprint(v_row.occasion) THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now(),prepared=NULL,prepared_hash=NULL,prepared_at=NULL,
   post_action=post_action-'wallet_fingerprint',lease_token=NULL,lease_until=NULL,last_error='wallet_snapshot_changed' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='wallet_snapshot_changed' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 BEGIN
 v_rate:=CASE WHEN v_cap.shared_account THEN least(v_cap.max_rate*0.8,v_cap.allocated_rate) ELSE v_cap.max_rate*0.8 END*v_cap.rate_factor;
 v_daily:=CASE WHEN v_cap.shared_account THEN least(v_cap.daily_quota,v_cap.allocated_daily) ELSE v_cap.daily_quota END*0.9;
 -- Count all local starts since snapshot plus provider's rolling usage; conservative during drift.
 SELECT count(*) INTO v_used FROM public.email_attempts WHERE began_at>now()-interval '24 hours' AND (began_at>v_cap.quota_at OR state IN ('sending','unknown')) AND state IN ('sending','accepted','unknown');
 IF v_cap.paused OR v_cap.quota_at IS NULL OR v_cap.quota_at<now()-interval '15 minutes' OR v_rate IS NULL OR v_rate<=0 OR v_daily IS NULL
 OR (v_cap.shared_account AND (v_cap.allocated_rate IS NULL OR v_cap.allocated_daily IS NULL)) OR v_cap.provider_sent_24h+v_used>=v_daily
 OR (v_row.message_kind IN ('webmail','buyer_notice','newsletter') AND (
     v_cap.provider_sent_24h+v_used>=public.buyer_email_daily_ceiling_internal(v_cap)
     OR EXISTS(SELECT 1 FROM public.email_messages m WHERE m.message_kind IN ('webmail','buyer_notice','newsletter')
       AND m.workflow_state='sending' AND m.lease_until>now())
     OR EXISTS(SELECT 1 FROM public.email_messages m WHERE m.admission_class IN ('auth','commitment','transactional')
       AND ((m.workflow_state IN ('pending','retry_wait') AND m.target_time<=now())
         OR (m.workflow_state='preparing' AND m.lease_until>now()))
       AND (m.expires_at IS NULL OR m.expires_at>now()))))
 OR (v_row.message_kind='newsletter' AND (EXISTS(
   SELECT 1 FROM public.email_attempts a JOIN public.email_messages m ON m.message_id=a.message_id
   WHERE a.began_at>clock_timestamp()-interval '1 second' AND m.message_kind='newsletter'
 ) OR EXISTS(
   SELECT 1 FROM public.email_messages m WHERE m.organization=v_row.organization AND m.message_kind='newsletter'
    AND m.complained_at>now()-interval '24 hours'
 )))
 OR v_cap.next_send_at>now() OR v_cap.circuit_until>now()
 OR (v_cap.provider_outage_streak>0 AND v_cap.probe_until>now())
 OR (SELECT count(*) FROM public.email_messages WHERE workflow_state='sending' AND lease_until>now())>=v_cap.max_sending THEN
  v_row.target_time:=greatest(now()+interval '1 second',v_cap.next_send_at,v_cap.circuit_until,v_cap.probe_until);
  IF public.expire_unsent_email_internal(v_row.id,v_row.target_time,'capacity_deferred') THEN
   RETURN jsonb_build_object('disposition','cancelled');
  END IF;
  UPDATE public.email_messages SET workflow_state='pending',target_time=v_row.target_time,
   lease_token=NULL,lease_until=NULL,last_error='capacity_deferred',delivery_state_at=clock_timestamp() WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='capacity_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 -- Recipient admission at enqueue does not protect against many future intents
 -- converging on one date. Meter the actual fenced send, with separate essential
 -- classes so ordinary bulk cannot consume Auth or accepted-order capacity.
 BEGIN
  PERFORM public.charge_email_send_recipient_internal_v1(v_row);
 EXCEPTION WHEN SQLSTATE 'PT429' THEN
  GET STACKED DIAGNOSTICS v_detail=PG_EXCEPTION_DETAIL;
  v_retry:=greatest(coalesce((v_detail::jsonb->>'retryAfterSeconds')::integer,60),1);
  v_row.target_time:=statement_timestamp()+make_interval(secs=>v_retry);
  IF public.expire_unsent_email_internal(v_row.id,v_row.target_time,'recipient_deferred') THEN
   RETURN jsonb_build_object('disposition','cancelled');
  END IF;
  UPDATE public.email_messages SET workflow_state='pending',target_time=v_row.target_time,
   lease_token=NULL,lease_until=NULL,last_error='recipient_deferred',delivery_state_at=clock_timestamp() WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='recipient_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END;
 UPDATE public.email_capacity SET next_send_at=clock_timestamp()+make_interval(secs=>(1/v_rate)::double precision),
 probe_until=CASE WHEN provider_outage_streak>0 THEN now()+interval '90 seconds' ELSE NULL END,
 probe_attempt=CASE WHEN provider_outage_streak>0 THEN p_attempt ELSE NULL END WHERE singleton;
 IF v_row.message_kind='admin_notification_digest' THEN
  WITH context AS MATERIALIZED(SELECT public.notification_center_email_context_internal(v_row.notification_dispatch_id,v_row.recipient_user) value),
  decision AS MATERIALIZED(SELECT CASE
   WHEN value IS NULL OR jsonb_array_length(value->'items')=0 THEN 'cancelled'
   WHEN value->>'address' IS DISTINCT FROM v_row.recipient THEN 'destination_changed'
   WHEN value->>'fingerprint' IS DISTINCT FROM v_row.post_action->>'notification_fingerprint' THEN 'snapshot_changed'
   ELSE 'send' END action FROM context),
  attempt AS(UPDATE public.email_attempts SET state=CASE WHEN decision.action='send' THEN 'sending' ELSE 'cancelled' END,
   began_at=CASE WHEN decision.action='send' THEN now() END,
   error_code=CASE WHEN decision.action<>'send' THEN decision.action END FROM decision WHERE attempt_id=p_attempt)
  UPDATE public.email_messages SET workflow_state=CASE WHEN decision.action='send' THEN 'sending' WHEN decision.action='snapshot_changed' THEN 'pending' ELSE 'cancelled' END,
   prepared=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared END,
   prepared_hash=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared_hash END,
   prepared_at=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared_at END,
   post_action=CASE WHEN decision.action='snapshot_changed' THEN post_action-'notification_fingerprint' ELSE post_action END,
   attempt_count=attempt_count+(decision.action='send')::integer,
   last_error=CASE WHEN decision.action<>'send' THEN decision.action END,
   lease_token=CASE WHEN decision.action='send' THEN lease_token END,
   lease_until=CASE WHEN decision.action='send' THEN lease_until END
   FROM decision WHERE id=v_row.id RETURNING last_error INTO v_detail;
  IF v_detail IS NOT NULL THEN
   RAISE SQLSTATE 'PN001' USING MESSAGE=v_detail;
  END IF;
 ELSE
  UPDATE public.email_attempts SET state='sending',began_at=now() WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state='sending',attempt_count=attempt_count+1,
   tracking_policy=CASE WHEN v_row.message_kind<>'newsletter' THEN tracking_policy
    WHEN v_row.post_action->>'tracking_policy' IN ('open','engagement')
     AND public.newsletter_activity_allowed_internal(v_row) THEN v_row.post_action->>'tracking_policy'
    ELSE 'disabled' END
   WHERE id=v_row.id RETURNING tracking_policy INTO v_row.tracking_policy;
 END IF;
 RETURN jsonb_build_object('disposition','send','message',to_jsonb(v_row));
 EXCEPTION WHEN SQLSTATE 'PN001' THEN
  -- Metering, capacity reservation and final state changes roll back together.
  GET STACKED DIAGNOSTICS v_detail=MESSAGE_TEXT;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code=v_detail WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state=CASE WHEN v_detail='snapshot_changed' THEN 'pending' ELSE 'cancelled' END,
   target_time=now(),prepared=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared END,
   prepared_hash=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared_hash END,
   prepared_at=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared_at END,
   post_action=post_action-'notification_fingerprint',lease_token=NULL,lease_until=NULL,last_error=v_detail WHERE id=v_row.id;
  RETURN jsonb_build_object('disposition',CASE WHEN v_detail='snapshot_changed' THEN 'deferred' ELSE 'cancelled' END);
 END;

END $$;
CREATE OR REPLACE FUNCTION public.enqueue_prepared_email(p_kind text,p_context jsonb,p_recipient text,p_sealed jsonb,p_dedupe text,p_content_hash text,p_code text,p_expires timestamptz DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_result jsonb; v_m public.email_messages;
BEGIN
 PERFORM public.require_service_role();
 -- Use stable digest as canonical data; nonce/ciphertext is not part of dedupe equality.
 v_result:=public.enqueue_email(p_kind,p_context,p_recipient,jsonb_build_object('content_hash',p_content_hash),p_dedupe,p_code,now(),p_expires,CASE WHEN p_kind='custom' AND p_code='CUSTOMER_ORDER_CHANGE'
  AND p_dedupe LIKE 'customer-change:%' THEN (p_context->>'order_id')::bigint END);
 UPDATE public.email_messages SET prepared=coalesce(prepared,p_sealed),prepared_hash=coalesce(prepared_hash,encode(extensions.digest(p_sealed::text,'sha256'),'hex')),prepared_at=coalesce(prepared_at,now())
 WHERE message_id=(v_result->>'message_id')::uuid AND workflow_state IN ('pending','blocked','preparing','retry_wait');
 PERFORM public.admit_email_intent_v1((SELECT id FROM public.email_messages WHERE message_id=(v_result->>'message_id')::uuid),true);
 RETURN v_result;
END $$;
CREATE OR REPLACE FUNCTION public.recover_email_delivery() RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 -- Admit a bounded batch before taking the global worker gate.
 PERFORM public.continue_newsletters_internal();
 BEGIN
  PERFORM public.enqueue_webmail_digests_internal(10);
 EXCEPTION WHEN OTHERS THEN
  -- Keep unrelated recovery available even if a tenant configuration fails.
  RAISE WARNING 'webmail_digest_recovery_failed %',SQLSTATE;
 END;
 PERFORM 1 FROM public.email_capacity FOR UPDATE;
 PERFORM public.recover_email_leases();
 PERFORM public.expire_waiting_email_batch_internal(NULL,500);
 DELETE FROM eshop.customer_order_change_delivery_results d WHERE d.ctid IN (
  SELECT x.ctid FROM eshop.customer_order_change_delivery_results x WHERE x.created_at<=now()-interval '30 days'
  ORDER BY x.created_at LIMIT 500 FOR UPDATE SKIP LOCKED);
 -- Erase sensitive body after terminal state/expiry; retain correlation and dedupe tombstones.
 UPDATE public.email_messages SET prepared=NULL,data=CASE WHEN message_kind='webmail_unread_digest'
  THEN jsonb_build_object('dispatch',data->'dispatch') ELSE data-'ciphertext' END
 WHERE message_kind IN ('webmail_unread_digest','registration','sign_in','reset_password','google_mailbox','gotrue','deletion_confirm','deletion_complete','sale_opening_opened','newsletter')
 AND (workflow_state IN ('accepted','dead','cancelled','suppressed','expired') OR expires_at<now()) AND prepared IS NOT NULL;
 UPDATE public.email_messages SET prepared=NULL,data=jsonb_build_object('command_id',data->'command_id')
  || CASE WHEN data->>'systemOrderDelivery'='checkout' THEN
      jsonb_build_object('systemOrderDelivery','checkout')
      || CASE WHEN data ? 'fakturoid_pending' THEN jsonb_build_object('fakturoid_pending',data->'fakturoid_pending')
              ELSE '{}'::jsonb END
     ELSE '{}'::jsonb END
 WHERE created_at<now()-interval '30 days' AND workflow_state IN ('accepted','dead','cancelled','suppressed','expired') AND prepared IS NOT NULL;
 PERFORM public.notification_center_prepared_invalidate(e.id) FROM public.email_messages m JOIN public.notification_center_events e
  ON e.organization=m.organization AND e.kind='email_problem' AND e.data->>'messageId'=m.message_id::text
  WHERE m.message_kind='sale_opening_opened' AND m.expires_at<now()-interval '30 days' AND m.workflow_state NOT IN ('sending','unknown') AND m.recipient IS NOT NULL;
 UPDATE public.email_messages SET recipient=NULL,prepared=NULL,data='{}'
 WHERE message_kind IN ('sale_opening_opened','newsletter') AND expires_at<now()-interval '30 days'
 AND workflow_state NOT IN ('sending','unknown');
 UPDATE public.newsletter_runs run SET content='{}',render_context='{}'
 WHERE run.expires_at<now()-interval '30 days'
   AND run.content<>'{}'::jsonb
   AND NOT EXISTS(SELECT FROM public.newsletter_campaigns c WHERE c.id=run.campaign_id
     AND c.confirm_id=run.id AND c.state='queued' AND c.next_batch_at IS NOT NULL)
   AND NOT EXISTS(SELECT 1 FROM public.newsletter_recipients r JOIN public.email_messages m ON m.message_id=r.message_id
     WHERE r.run_id=run.id AND m.workflow_state IN ('pending','retry_wait','blocked','preparing','sending','unknown'));
 PERFORM public.maintain_buyer_email_internal();
 DELETE FROM public.email_confirmation_receipts WHERE expires_at<now();
 DELETE FROM public.email_delivery_events WHERE received_at<now()-interval '90 days';
 PERFORM public.apply_email_post_actions();
 PERFORM public.reconcile_email_events();
 PERFORM public.wake_email_worker();
END $$;

-- SOURCE: emails/email_reporting.sql
CREATE OR REPLACE FUNCTION public.order_email_current_issues_bulk(p_orders bigint[])
RETURNS TABLE(order_id bigint,issues jsonb)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 RETURN QUERY

 WITH RECURSIVE selected_orders AS MATERIALIZED (
  SELECT o.* FROM eshop.orders o WHERE o.id=ANY(p_orders) AND o.state<>'storno'
 ), scoped_messages AS MATERIALIZED (
  SELECT m.* FROM public.email_messages m JOIN selected_orders o ON o.id=m.order_id AND o.occasion=m.occasion
  JOIN public.occasions oc ON oc.id=o.occasion AND oc.organization=m.organization
 ), event_times AS MATERIALIZED (
  SELECT e.message_id,max(e.provider_time) FILTER(WHERE e.event_type='bounce') bounce,
   max(e.provider_time) FILTER(WHERE e.event_type='delivery') delivery,
   max(e.provider_time) FILTER(WHERE e.event_type IN ('bounce','complaint','reject','rendering_failure')) failure
  FROM public.email_delivery_events e JOIN scoped_messages m ON m.message_id=e.message_id GROUP BY e.message_id
 ), messages AS MATERIALIZED (
  SELECT m.*,public.is_customer_change_email_internal(m::public.email_messages) customer_change,
  CASE WHEN public.is_customer_change_email_internal(m::public.email_messages)
   THEN public.email_delivery_projection_internal(m::public.email_messages) END projection,
  CASE WHEN m.complained_at IS NULL AND m.last_error IS DISTINCT FROM 'post_action_failed'
   AND coalesce(m.provider_failure,'') NOT IN ('reject','rendering_failure')
   AND greatest(m.bounced_at,events.bounce) IS NOT NULL
   AND greatest(m.delivered_at,events.delivery)>greatest(m.bounced_at,events.bounce)
   THEN 'delivery' ELSE public.email_reporting_state(m::public.email_messages) END rs,events.failure FROM scoped_messages m
  LEFT JOIN event_times events ON events.message_id=m.message_id),
 -- Unrepaired messages are their own leaves. Follow actual repair links
 -- only, carrying the root identity and the current leaf's reporting fields.
 -- Choose the deepest branch before filtering by its accumulated issue flag.
 nodes AS MATERIALIZED (
  SELECT m.order_id,m.message_id,CASE WHEN m.customer_change
    THEN 'customer_order_change' ELSE m.message_kind END message_kind,
   m.projection,
   m.data->>'repair_source_message_id' parent_id,
   m.recipient,m.rs,m.last_error,m.workflow_state,m.delivered_at,m.source_version,m.data->>'repair_payment_fingerprint' fingerprint,m.created_at,m.bounced_at,m.complained_at,m.failure,
   (m.customer_change AND
    (m.rs='expired' OR m.last_error IN ('recipient_deferred','capacity_deferred')))
    OR m.rs IN ('bounce','complaint','reject','rendering_failure','dead','suppressed','unknown','retry_wait','delay','blocked','sending','post_action_failed')
    OR (m.message_kind IN ('order_confirmation','order_tickets') AND m.workflow_state IN ('pending','preparing') AND m.target_time<=now()) problem,
   bool_or(m.data->>'repair_source_message_id' IS NOT NULL) OVER (PARTITION BY m.order_id,m.message_kind) has_repairs
  FROM messages m
 ), repairs AS MATERIALIZED (
  SELECT n.* FROM nodes n WHERE n.parent_id IS NOT NULL
 ), chain AS (
  SELECT n.order_id,n.message_id root,n.message_id leaf,ARRAY[n.message_id] path,n.message_kind,n.recipient original_recipient,n.problem,
   n.recipient,n.rs,n.last_error,n.workflow_state,n.delivered_at,n.source_version,n.fingerprint,n.created_at,n.bounced_at,n.complained_at,n.failure,n.projection
  FROM nodes n WHERE (n.problem OR n.has_repairs) AND (n.parent_id IS NULL OR NOT EXISTS(
   SELECT 1 FROM nodes parent WHERE parent.message_id::text=n.parent_id AND parent.message_kind=n.message_kind AND parent.order_id=n.order_id))
  UNION ALL
  SELECT c.order_id,c.root,m.message_id,c.path||m.message_id,c.message_kind,c.original_recipient,c.problem OR m.problem,
   m.recipient,m.rs,m.last_error,m.workflow_state,m.delivered_at,m.source_version,m.fingerprint,m.created_at,m.bounced_at,m.complained_at,m.failure,m.projection
  FROM chain c JOIN repairs m ON m.parent_id=c.leaf::text AND m.message_kind=c.message_kind AND m.order_id=c.order_id
  WHERE NOT m.message_id=ANY(c.path)),
 delivered_tickets AS MATERIALIZED (
  SELECT m.order_id,m.recipient,m.source_version,m.data->>'repair_payment_fingerprint' fingerprint,m.delivered_at FROM messages m
  WHERE m.message_kind='order_tickets' AND m.rs IN ('delivery','open','click') AND m.delivered_at IS NOT NULL
 ),
 leaves AS (SELECT DISTINCT ON (c.order_id,c.root) * FROM chain c ORDER BY c.order_id,c.root,cardinality(c.path) DESC,c.leaf),
 issues AS (
  SELECT c.order_id,c.root source_message_id,c.leaf message_id,c.message_kind kind,c.original_recipient,
   c.recipient,c.rs state,c.projection delivery,
   coalesce(c.last_error,CASE WHEN c.workflow_state IN ('pending','preparing','blocked') THEN
    (SELECT CASE WHEN paused THEN 'queue_paused' WHEN daily_quota<=provider_sent_24h THEN 'queue_limit' END FROM public.email_capacity) END) reason,
   (SELECT reason FROM public.email_suppressions WHERE recipient=lower(c.recipient)) suppression_reason,
   CASE WHEN o.state='storno' THEN 'cancelled'
    WHEN c.rs IN ('delivery','open','click') AND c.delivered_at IS NOT NULL
     AND (c.recipient IS DISTINCT FROM o.data->>'email' OR c.source_version IS DISTINCT FROM o.email_payment_version
      OR (c.fingerprint IS NOT NULL AND c.fingerprint IS DISTINCT FROM public.order_email_payment_fingerprint(o.id))) THEN 'stale_delivery'
    WHEN c.leaf<>c.root AND c.rs IN ('pending','preparing','accepted','open','click','sending','blocked') THEN 'waiting_repair'
    ELSE c.rs END resolution,
   (c.message_kind<>public.order_checkout_email_kind_internal(o.id)) obsolete
  FROM leaves c
  JOIN eshop.orders o ON o.id=c.order_id
  WHERE c.problem
   -- Current ticket delivery resolves an obsolete confirmation or a ticket
   -- recipient failure on a previous address, including an independent resend.
   AND NOT (o.state IN ('paid','sent')
    AND (c.message_kind='order_confirmation'
     OR (c.message_kind='order_tickets'
      AND lower(btrim(c.recipient))<>lower(btrim(o.data->>'email'))
      AND (c.rs='bounce' OR (c.rs='suppressed' AND EXISTS(
       SELECT 1 FROM public.email_suppressions s WHERE s.recipient=lower(c.recipient) AND s.reason='hard_bounce')))))
    AND EXISTS(SELECT 1 FROM delivered_tickets tickets WHERE tickets.order_id=c.order_id
     AND tickets.recipient=o.data->>'email' AND tickets.source_version=o.email_payment_version
     AND (tickets.fingerprint IS NULL
      OR tickets.fingerprint=public.order_email_payment_fingerprint(o.id))
     AND tickets.delivered_at>greatest(c.created_at,c.bounced_at,c.complained_at,
      c.failure)))
   AND NOT (c.delivered_at IS NOT NULL AND c.rs IN ('delivery','open','click')
    AND c.recipient=o.data->>'email' AND c.source_version=o.email_payment_version
    AND (c.fingerprint IS NULL OR c.fingerprint=public.order_email_payment_fingerprint(o.id))))
 SELECT o.id::bigint,coalesce(jsonb_agg((to_jsonb(i)-'order_id'-'delivery')||
  CASE WHEN i.delivery IS NOT NULL THEN jsonb_build_object('delivery',i.delivery) ELSE '{}'::jsonb END
  ORDER BY i.source_message_id)
  FILTER(WHERE i.source_message_id IS NOT NULL),'[]'::jsonb)
 FROM eshop.orders o LEFT JOIN issues i ON i.order_id=o.id WHERE o.id=ANY(p_orders) GROUP BY o.id;

END;
$$;
CREATE OR REPLACE FUNCTION public.get_order_email_summaries(p_occasion bigint,p_orders bigint[]) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_summary jsonb;
BEGIN
 IF NOT coalesce(public.can_read_orders(p_occasion),false) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF EXISTS(SELECT 1 FROM eshop.orders WHERE id=ANY(p_orders) AND occasion<>p_occasion) THEN RAISE EXCEPTION 'email_scope_mismatch'; END IF;
 WITH selected_orders AS MATERIALIZED (
  SELECT o.id FROM eshop.orders o WHERE o.id=ANY(p_orders) AND o.occasion=p_occasion
 ), messages AS MATERIALIZED (
  SELECT m.*,s.reporting_state,public.email_reporting_state_at_internal(m,s.reporting_state) state_at
  FROM public.email_messages m CROSS JOIN LATERAL (SELECT public.email_reporting_state(m) reporting_state) s
  WHERE m.order_id=ANY(p_orders) AND m.occasion=p_occasion AND (m.workflow_state NOT IN ('cancelled','expired') OR
   (m.workflow_state='expired' AND public.is_customer_change_email_internal(m)))
 ), current_issues AS MATERIALIZED (
  SELECT b.order_id,b.issues FROM public.order_email_current_issues_bulk(p_orders) b
 ), ranked AS MATERIALIZED (
  SELECT m.*,i.issues,CASE WHEN m.reporting_state IN ('complaint','bounce','reject','rendering_failure','unknown','dead','suppressed','retry_wait','post_action_failed','expired')
   AND EXISTS(SELECT 1 FROM jsonb_array_elements(i.issues) issue WHERE issue->>'message_id'=m.message_id::text) THEN 0
   WHEN m.workflow_state IN ('pending','preparing','sending','blocked') AND m.target_time<=now() THEN 1
   WHEN m.workflow_state='accepted' AND m.reporting_state NOT IN ('complaint','bounce','reject','rendering_failure') THEN 2 ELSE 3 END rank
  FROM messages m JOIN current_issues i USING(order_id)
 ), histories AS MATERIALIZED (
  SELECT n.order_id,count(*) FILTER(WHERE n.rank=0) attention_count,
   jsonb_agg(jsonb_build_object('kind',n.message_kind,'state',n.reporting_state,'at',n.state_at) ORDER BY n.created_at DESC) messages
  FROM ranked n GROUP BY n.order_id
 ), latest AS (
  SELECT DISTINCT ON (r.order_id) * FROM ranked r ORDER BY r.order_id,r.rank,r.created_at DESC,r.id DESC
 )
 SELECT coalesce(jsonb_object_agg(o.id,CASE WHEN r.order_id IS NULL
  THEN jsonb_build_object('state','unavailable','messages','[]'::jsonb,'current_issues',i.issues,'loaded_at',now())
  ELSE jsonb_build_object('state',r.reporting_state,'kind',r.message_kind,'recipient',r.recipient,'message_id',r.message_id,
   'at',r.state_at,'current_issues',i.issues,
   'scheduled_at',r.target_time,'attention_count',h.attention_count,'loaded_at',now(),'messages',h.messages) END),'{}')
 INTO v_summary FROM selected_orders o JOIN current_issues i ON i.order_id=o.id
 LEFT JOIN latest r ON r.order_id=o.id LEFT JOIN histories h ON h.order_id=o.id;
 RETURN v_summary;
END $$;
CREATE OR REPLACE FUNCTION public.get_order_email_summary(p_order bigint) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_occ bigint; v_org bigint; result jsonb;
BEGIN
 SELECT o.occasion,oc.organization INTO v_occ,v_org FROM eshop.orders o
 JOIN public.occasions oc ON oc.id=o.occasion WHERE o.id=p_order;
 IF v_occ IS NULL THEN RAISE EXCEPTION 'order_not_found'; END IF;
 result:=public.get_order_email_summaries(v_occ,ARRAY[p_order])->p_order::text;
 IF public.email_report_allowed(v_org,v_occ) IS DISTINCT FROM true THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN result||jsonb_build_object('unenqueued_changes',(
  SELECT coalesce(jsonb_agg(to_jsonb(d) ORDER BY created_at DESC),'[]') FROM (
   SELECT operation,created_at,reason,retry_at FROM eshop.customer_order_change_delivery_results
   WHERE order_id=p_order AND occasion=v_occ AND organization=v_org AND message_id IS NULL
    AND created_at>statement_timestamp()-interval '30 days' AND reason NOT IN ('processing','queued')
   ORDER BY created_at DESC,command_id LIMIT 10
  ) d));
END $$;
CREATE OR REPLACE FUNCTION public.get_email_delivery_page(p_occasion bigint,p_before bigint DEFAULT NULL,p_limit integer DEFAULT 30,p_order bigint DEFAULT NULL,p_kind text DEFAULT NULL,p_state text DEFAULT NULL,p_organization bigint DEFAULT NULL,p_user uuid DEFAULT NULL,p_since timestamptz DEFAULT NULL,p_orders_only boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_result jsonb;v_org bigint;
BEGIN
 v_org:=coalesce(p_organization,(SELECT organization FROM public.occasions WHERE id=p_occasion));
 IF NOT coalesce(public.email_report_allowed(v_org,p_occasion,p_user),false) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'invalid_page_limit'; END IF;
 IF p_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND occasion=p_occasion) THEN RAISE EXCEPTION 'email_scope_mismatch'; END IF;
 SELECT coalesce(jsonb_agg(x ORDER BY id DESC),'[]') INTO v_result FROM (
 SELECT id,message_id,message_kind,public.email_delivery_projection_internal(m) delivery,
 public.is_customer_change_email_internal(m) customer_change,recipient,order_id,(SELECT o.order_symbol FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion WHERE o.id=m.order_id AND oc.organization=m.organization AND o.occasion=m.occasion) order_symbol,created_at,accepted_at,delivered_at,bounced_at,complained_at,opened_at,clicked_at,
 public.email_reporting_state(m) state,tracking_policy,post_action_state,last_error FROM public.email_messages m
 WHERE organization=v_org AND message_kind NOT IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter') AND (p_occasion IS NULL OR occasion=p_occasion OR (p_user IS NOT NULL AND occasion IS NULL))
 AND (NOT public.is_customer_change_email_internal(m) OR EXISTS (
  SELECT 1 FROM eshop.orders o WHERE o.id=m.order_id AND o.occasion=m.occasion AND public.can_read_orders(o.occasion)
 ) OR (m.order_id IS NULL AND public.can_read_orders(m.occasion)))
 AND (p_user IS NULL OR recipient_user=p_user) AND (p_since IS NULL OR created_at>=p_since) AND (p_before IS NULL OR id<p_before) AND (p_order IS NULL OR order_id=p_order)
 AND (m.message_kind NOT IN ('sale_opening_confirmation','sale_opening_opened') OR public.can_read_sale_opening_subscribers(m.occasion))
 AND (NOT coalesce(p_orders_only,false) OR order_id IS NOT NULL)
 AND (p_kind IS NULL OR message_kind=p_kind) AND (p_state IS NULL OR public.email_reporting_state(m)=p_state)
 ORDER BY id DESC LIMIT p_limit) x;
 RETURN v_result;
END $$;
CREATE OR REPLACE FUNCTION public.email_delivery_detail_internal(m public.email_messages) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('message',jsonb_build_object('id',m.message_id,'kind',m.message_kind,'recipient',m.recipient,'created_at',m.created_at,'state',public.email_reporting_state(m),'tracking_policy',m.tracking_policy,'opened_at',m.opened_at,'clicked_at',m.clicked_at,'post_action',m.post_action_state,'last_error',m.last_error,'delivery',public.email_delivery_projection_internal(m),'provider_id',m.provider_message_id,'requested_by',m.data->>'requested_by'),
 'attempts',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',attempt_id,'state',state,'at',
  CASE state WHEN 'preparing' THEN created_at WHEN 'sending' THEN began_at ELSE finished_at END,
  'error',error_code,'provider_id',provider_message_id) ORDER BY created_at),'[]') FROM public.email_attempts WHERE message_id=m.message_id),
 'events',(SELECT coalesce(jsonb_agg(jsonb_build_object('type',event_type,'at',provider_time) ORDER BY provider_time),'[]') FROM (SELECT event_type,provider_time FROM public.email_delivery_events WHERE message_id=m.message_id ORDER BY provider_time DESC LIMIT 100) e));
$$;
CREATE OR REPLACE FUNCTION public.get_email_delivery_detail(p_message uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE m public.email_messages;
BEGIN
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter') THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF m.message_id IS NULL THEN RAISE EXCEPTION 'email_detail_not_available'; END IF;
 IF NOT (CASE WHEN m.message_kind IN ('sale_opening_confirmation','sale_opening_opened') THEN public.can_read_sale_opening_subscribers(m.occasion) ELSE coalesce(public.email_report_allowed(m.organization,m.occasion),false) END) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF public.is_customer_change_email_internal(m) AND (
  public.can_read_orders(m.occasion) IS DISTINCT FROM true OR (m.order_id IS NOT NULL AND NOT EXISTS (
   SELECT 1 FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion
   WHERE o.id=m.order_id AND o.occasion=m.occasion AND oc.organization=m.organization
  ))) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN public.email_delivery_detail_internal(m);
END $$;
REVOKE ALL ON FUNCTION public.email_reporting_state_at_internal(public.email_messages,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.email_reporting_state_at_internal(public.email_messages,text) TO service_role;

-- SOURCE: customer_order_changes/commands.sql
CREATE OR REPLACE FUNCTION public.customer_order_change_gateway(p_action text,p_token text,p_order bigint DEFAULT NULL,
 p_operation text DEFAULT NULL,p_payload jsonb DEFAULT '{}',p_command uuid DEFAULT NULL,p_fingerprint text DEFAULT NULL,
 p_delivery jsonb DEFAULT NULL,p_ip_hash text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE parent eshop.waitlist_capabilities; cap eshop.customer_order_change_capabilities;
 o eshop.orders; oc public.occasions; preview jsonb; limits eshop.customer_order_change_limits; receipt jsonb; result jsonb; users uuid[];
 delivery_result eshop.customer_order_change_delivery_results; message public.email_messages;
 order_retry_at timestamptz; network_limited boolean; limit_detail text; delivery_reason text;
BEGIN
 PERFORM public.require_client_sync_service_role_v1();
 IF p_action IS NULL OR p_action NOT IN ('challenge_context','challenge','challenge_failed','challenge_status','resolve','preview','command') THEN RAISE invalid_parameter_value; END IF;
 IF p_action IN ('challenge_context','challenge','challenge_failed','challenge_status') THEN
  BEGIN
   parent:=public.customer_change_read_scope_internal(p_token,p_order);
  EXCEPTION WHEN insufficient_privilege THEN
   IF p_action='challenge_status' THEN RETURN jsonb_build_object('code',200,'state','unavailable'); END IF;
   RAISE;
  END;
  IF p_action<>'challenge_status' THEN
   PERFORM public.lock_customer_order_change_internal(parent.order_id);
   parent:=public.customer_change_read_scope_internal(p_token,p_order);
  END IF;
  SELECT * INTO STRICT o FROM eshop.orders WHERE id=parent.order_id;
  SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
  IF p_action='challenge_status' THEN
   BEGIN
    PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('customer_change.status',oc.unit,oc.organization),
     jsonb_build_object('recipient',o.id::text));
   EXCEPTION WHEN SQLSTATE 'PT429' THEN
    RETURN jsonb_build_object('code',200,'state','unavailable');
   END;
  END IF;
  IF p_command IS NOT NULL THEN
   SELECT * INTO delivery_result FROM eshop.customer_order_change_delivery_results d
   WHERE d.order_id=o.id AND d.parent_hash=parent.token_hash AND d.command_id=p_command
    AND d.organization=oc.organization AND d.occasion=oc.id AND d.unit IS NOT DISTINCT FROM oc.unit
    AND d.created_at>statement_timestamp()-interval '30 days';
  END IF;
  IF p_action='challenge_status' THEN
   IF delivery_result.command_id IS NULL THEN RETURN jsonb_build_object('code',200,'state','unavailable'); END IF;
   IF delivery_result.message_id IS NOT NULL THEN
    SELECT * INTO message FROM public.email_messages m WHERE m.message_id=delivery_result.message_id
     AND m.organization=oc.organization AND m.occasion=oc.id AND m.order_id=o.id;
    IF FOUND THEN RETURN public.customer_change_delivery_state_internal(message); END IF;
   END IF;
   RETURN jsonb_strip_nulls(jsonb_build_object('code',200,
    'state',CASE delivery_result.reason WHEN 'processing' THEN CASE
     WHEN delivery_result.created_at>statement_timestamp()-interval '1 minute' THEN 'processing' ELSE 'unavailable' END
     WHEN 'queued' THEN 'unavailable' ELSE 'not_queued' END,
    'retryAt',CASE WHEN delivery_result.reason='order_limit' THEN delivery_result.retry_at END));
  END IF;
  IF delivery_result.command_id IS NOT NULL AND
    (delivery_result.reason<>'processing' OR delivery_result.operation IS DISTINCT FROM p_operation
     OR delivery_result.proposal_hash IS DISTINCT FROM encode(extensions.digest(p_payload::text,'sha256'),'hex')) THEN
   RETURN jsonb_build_object('code',202);
  END IF;
  IF p_action='challenge_failed' THEN
   UPDATE eshop.customer_order_change_delivery_results SET reason='preparation_failed'
   WHERE order_id=o.id AND parent_hash=parent.token_hash AND command_id=delivery_result.command_id;
   RETURN jsonb_build_object('code',202);
  END IF;
  IF p_command IS NOT NULL AND delivery_result.command_id IS NULL THEN
   IF p_operation IS NULL OR p_operation NOT IN ('edit','cancel','withdraw','transfer')
    OR (SELECT count(*) FROM (SELECT 1 FROM eshop.customer_order_change_delivery_results
     WHERE order_id=o.id LIMIT 40) d)>=40
    OR (SELECT count(*) FROM (SELECT 1 FROM eshop.customer_order_change_delivery_results
     WHERE order_id=o.id AND created_at>statement_timestamp()-interval '1 minute' LIMIT 4) d)>=4
   THEN RETURN jsonb_build_object('code',202); END IF;
   INSERT INTO eshop.customer_order_change_delivery_results
    (order_id,parent_hash,command_id,proposal_hash,organization,occasion,unit,operation,reason)
   VALUES(o.id,parent.token_hash,p_command,encode(extensions.digest(p_payload::text,'sha256'),'hex'),
    oc.organization,oc.id,oc.unit,p_operation,'processing')
   ON CONFLICT DO NOTHING RETURNING * INTO delivery_result;
   IF NOT FOUND THEN RETURN jsonb_build_object('code',202); END IF;
  END IF;
  BEGIN
   preview:=public.preview_customer_order_change_internal(o.id,p_operation,p_payload);
  EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN
   IF p_command IS NULL THEN RAISE; END IF;
   UPDATE eshop.customer_order_change_delivery_results SET reason='context'
   WHERE order_id=o.id AND parent_hash=parent.token_hash AND command_id=delivery_result.command_id;
   RETURN jsonb_build_object('code',202);
  END;
  IF p_action='challenge' THEN
   IF p_ip_hash IS NULL OR p_ip_hash!~'^[a-f0-9]{64}$' OR p_delivery->>'tokenHash' IS NULL OR p_delivery->>'tokenHash'!~'^[a-f0-9]{64}$'
    OR jsonb_typeof(p_delivery->'source') IS DISTINCT FROM 'object' OR jsonb_typeof(p_delivery->'email') IS DISTINCT FROM 'object'
    OR p_delivery->>'contentHash' IS NULL OR p_delivery->>'contentHash'!~'^[a-f0-9]{64}$' THEN RAISE invalid_parameter_value; END IF;
   IF p_delivery ? 'recipient' AND public.normalize_order_email_contact(p_delivery->>'recipient')
    IS DISTINCT FROM public.normalize_order_email_contact(o.data->>'email') THEN
    UPDATE eshop.customer_order_change_delivery_results SET reason='context'
    WHERE order_id=o.id AND parent_hash=parent.token_hash AND command_id=delivery_result.command_id;
    RETURN jsonb_build_object('code',202);
   END IF;
   PERFORM pg_advisory_xact_lock(hashtextextended('customer-change-order:'||o.id,0));
   PERFORM pg_advisory_xact_lock(hashtextextended('customer-change-ip:'||p_ip_hash,0));
   SELECT * INTO STRICT limits FROM eshop.customer_order_change_limits WHERE singleton;
   SELECT greatest(max(created_at)+make_interval(secs=>limits.minimum_seconds),
     CASE WHEN count(*)>=limits.hourly_limit THEN min(created_at)+interval '1 hour' END)
    INTO order_retry_at FROM eshop.customer_order_change_attempts
    WHERE order_id=o.id AND created_at>clock_timestamp()-interval '1 hour';
   SELECT coalesce(max(created_at)>clock_timestamp()-make_interval(secs=>limits.minimum_seconds),false)
     OR count(*)>=limits.hourly_limit INTO network_limited FROM eshop.customer_order_change_attempts
    WHERE ip_hash=p_ip_hash AND created_at>clock_timestamp()-interval '1 hour';
   IF network_limited OR order_retry_at>clock_timestamp() THEN
    UPDATE eshop.customer_order_change_delivery_results SET
     reason=CASE WHEN network_limited THEN 'shared_limit' ELSE 'order_limit' END,
     retry_at=CASE WHEN NOT network_limited THEN order_retry_at END
    WHERE order_id=o.id AND parent_hash=parent.token_hash AND command_id=delivery_result.command_id;
    RETURN jsonb_build_object('code',202);
   END IF;
   BEGIN
   INSERT INTO eshop.customer_order_change_attempts(order_id,ip_hash) VALUES(o.id,p_ip_hash);
   INSERT INTO eshop.customer_order_change_capabilities(token_hash,parent_hash,organization_id,form_id,order_id,operation,proposal_hash,
    policy_revision,feature_epoch,expires_at)
   VALUES(p_delivery->>'tokenHash',parent.token_hash,oc.organization,o.form,o.id,p_operation,
    encode(extensions.digest(p_payload::text,'sha256'),'hex'),(preview->>'policyRevision')::bigint,oc.customer_self_service_epoch,clock_timestamp()+interval '10 minutes') RETURNING * INTO cap;
   INSERT INTO eshop.customer_order_change_sources VALUES(cap.id,p_delivery->'source',p_delivery->>'contentHash');
   result:=public.enqueue_prepared_email('custom',jsonb_build_object('organization',oc.organization,'occasion',oc.id,'unit',oc.unit,
    'order_id',o.id,'tracking_policy','none'),
    o.data->>'email',p_delivery->'email','customer-change:'||cap.id,p_delivery->>'contentHash','CUSTOMER_ORDER_CHANGE',cap.expires_at);
   delivery_reason:='queued';
   EXCEPTION WHEN SQLSTATE 'PT429' THEN
    GET STACKED DIAGNOSTICS limit_detail=PG_EXCEPTION_DETAIL;
    delivery_reason:=CASE WHEN nullif(limit_detail,'')::jsonb->>'ruleKey' LIKE 'email.%.recipient.%'
      THEN 'email_recipient' ELSE 'email_service' END;
   END;
   UPDATE eshop.customer_order_change_delivery_results SET reason=delivery_reason,
    message_id=CASE WHEN delivery_reason='queued' THEN (result->>'message_id')::uuid END
   WHERE order_id=o.id AND parent_hash=parent.token_hash AND command_id=delivery_result.command_id;
   RETURN jsonb_build_object('code',202);
  END IF;
  RETURN jsonb_build_object('code',200,'orderId',o.id,'recipient',o.data->>'email','organization',oc.organization,'occasion',oc.id,'unit',oc.unit,
   'webLink',(SELECT data->>'DEFAULT_URL' FROM public.organizations WHERE id=oc.organization),
   'locale',coalesce((SELECT data->>'DEFAULT_LANGUAGE' FROM public.organizations WHERE id=oc.organization),'cs'),'preview',preview);
 END IF;
 -- A customer scope is always recovered from the stored credential, never orderId.
 cap:=public.authorize_customer_change_internal(p_token,p_command);
 IF p_order IS NOT NULL AND p_order<>cap.order_id THEN RAISE insufficient_privilege USING MESSAGE='INVALID_CAPABILITY'; END IF;
 IF p_action='resolve' THEN
  RETURN jsonb_build_object('code',200,'orderId',cap.order_id,'operation',cap.operation,
    'source',(SELECT sealed FROM eshop.customer_order_change_sources WHERE capability_id=cap.id),
    'transferDelivery',CASE WHEN cap.operation='transfer' THEN
      (SELECT jsonb_build_object('webLink',org.data->>'DEFAULT_URL','formLink',f.link,
       'locale',coalesce(org.data->>'DEFAULT_LANGUAGE','cs'),'eventTitle',occasion.title)
       FROM public.forms f JOIN public.occasions occasion ON occasion.id=f.occasion
       JOIN public.organizations org ON org.id=occasion.organization WHERE f.id=cap.form_id) END);
 END IF;
 PERFORM public.lock_customer_order_change_internal(cap.order_id);
 cap:=public.authorize_customer_change_internal(p_token,p_command);
 IF p_operation IS DISTINCT FROM cap.operation OR encode(extensions.digest(p_payload::text,'sha256'),'hex') IS DISTINCT FROM cap.proposal_hash THEN
  RAISE insufficient_privilege USING MESSAGE='INVALID_CAPABILITY'; END IF;
 IF p_action='preview' THEN
  preview:=public.preview_customer_order_change_internal(cap.order_id,cap.operation,p_payload);
  UPDATE eshop.customer_order_change_capabilities SET preview_hash=preview->>'fingerprint',preview_expires_at=(preview->>'expiresAt')::timestamptz WHERE id=cap.id;
  RETURN preview;
 END IF;
 IF p_command IS NULL THEN RAISE invalid_parameter_value; END IF;
 receipt:=public.begin_anonymous_client_mutation_v1(p_command,'orders.customer.'||cap.operation,
  (SELECT occasion FROM eshop.orders WHERE id=cap.order_id),cap.id,encode(extensions.digest(jsonb_build_object('capability',cap.id,'operation',cap.operation,'payload',p_payload,'fingerprint',p_fingerprint)::text,'sha256'),'hex'));
 IF receipt->>'disposition'='replay' THEN RETURN receipt->'response'; END IF;
 preview:=public.preview_customer_order_change_internal(cap.order_id,cap.operation,p_payload);
 IF p_fingerprint IS NULL OR cap.preview_expires_at IS NULL OR cap.preview_expires_at<=clock_timestamp() OR cap.preview_hash IS DISTINCT FROM p_fingerprint OR preview->>'fingerprint' IS DISTINCT FROM p_fingerprint THEN RAISE EXCEPTION 'CUSTOMER_CHANGE_CONFLICT' USING ERRCODE='40001'; END IF;
 PERFORM public.admit_order_mutation_scope_internal((SELECT occasion FROM eshop.orders WHERE id=cap.order_id),(SELECT count(*) FROM public.get_order_tickets_internal(cap.order_id)),'customer-order:'||cap.order_id);
 SELECT coalesce(array_agg("user"),'{}') INTO users FROM public.occasion_users WHERE occasion=(SELECT occasion FROM eshop.orders WHERE id=cap.order_id);
 IF cap.operation='transfer' THEN
  result:=public.create_ticket_transfer_internal(cap.order_id,p_payload,preview,p_command,p_delivery);
 ELSE
  result:=public.apply_customer_order_change_internal(cap.order_id,cap.operation,p_payload,preview,p_command);
 END IF;
 UPDATE eshop.customer_order_change_capabilities SET consumed_by=p_command,consumed_form_id=(SELECT form FROM eshop.orders WHERE id=cap.order_id) WHERE id=cap.id;
 RETURN public.complete_profile_inventory_membership_mutation_v1(p_command,(SELECT occasion FROM eshop.orders WHERE id=cap.order_id),
  'orders.customer.'||cap.operation,jsonb_build_array(jsonb_build_object('entityType','order','entityId',cap.order_id,'operation','update',
  'changedFields',jsonb_build_array(cap.operation))),users,result,'unknown');
END $$;

-- SOURCE: eshop_waitlist/commands.sql
CREATE OR REPLACE FUNCTION public.execute_waitlist_command_client_sync_v1(
 p_operation text,p_payload jsonb,p_command_id uuid,p_client_id uuid,p_actor uuid DEFAULT NULL,p_deliveries jsonb DEFAULT '[]')
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE fid bigint; occ bigint; oid bigint; offer uuid; mode text; c jsonb; result jsonb; claim jsonb;
 hash text; selected bigint[]; expected integer; changed integer; recipients jsonb; r jsonb; delivery jsonb;
 person jsonb; created_ticket bigint; slot_ids uuid[]; expiry timestamptz; f public.forms; people jsonb; n integer; before_users uuid[];
 previous_sub text; actor_kind text; o eshop.orders; entity_changes jsonb:='[]';
 limit_detail text; limit_rule text; retry_seconds integer;
BEGIN
 PERFORM public.require_client_sync_service_role_v1();
 IF p_operation NOT IN ('register','send','accept','decline','cancel','withdraw') OR p_command_id IS NULL OR p_client_id IS NULL
 OR jsonb_typeof(p_payload)<>'object' OR octet_length(p_payload::text)>4194304 THEN RAISE EXCEPTION 'Invalid waitlist command'; END IF;
 IF p_operation='register' THEN SELECT id INTO fid FROM public.forms WHERE key=(p_payload->>'form')::uuid;
 ELSIF p_operation='send' THEN fid:=(p_payload->>'formId')::bigint;
 ELSIF p_operation='withdraw' THEN oid:=(p_payload->>'orderId')::bigint; SELECT form INTO fid FROM eshop.orders WHERE id=oid;
 ELSE offer:=(p_payload->>'offerId')::uuid; SELECT order_id,form_id INTO oid,fid FROM eshop.waitlist_offers WHERE id=offer; END IF;
 SELECT * INTO f FROM public.forms WHERE id=fid; occ:=f.occasion;
 PERFORM public.check_occasion_writable(occ);
 IF occ IS NULL THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
 -- Match checkout and cancellation: scope precedes the form/order parents.
 IF p_operation='accept' THEN
  PERFORM public.payment_policy_fence_internal((SELECT organization FROM public.occasions WHERE id=occ));
 END IF;
 PERFORM public.lock_blueprint_scope_internal(ARRAY[occ]);
 IF p_operation IN ('send','cancel') AND NOT public.can_write_orders_as_actor_internal(p_actor,occ) THEN
  RAISE insufficient_privilege USING MESSAGE='Order editor required'; END IF;
 previous_sub:=current_setting('request.jwt.claim.sub',true);
 PERFORM set_config('request.jwt.claim.sub',coalesce(p_actor::text,''),true);
 hash:=encode(extensions.digest(jsonb_build_object('operation',p_operation,'payload',CASE WHEN p_payload ? 'orderDetails' THEN jsonb_set(p_payload,'{orderDetails}',public.strip_payment_sources_internal(p_payload->'orderDetails')) ELSE p_payload END,'actor',p_actor)::text,'sha256'),'hex');
 -- A failed preparation may still be recovering a committed send. A read-only
 -- pass must never claim a new command or enqueue without its sealed envelope.
 IF p_operation='send' AND p_deliveries IS NULL THEN
  SELECT CASE WHEN receipt.status='expired' THEN public.expired_client_mutation_response_v1(receipt) ELSE receipt.response END
  INTO result FROM public.client_mutation_receipts receipt WHERE receipt.command_id=p_command_id
   AND receipt.command_name='inventory.waitlist.send' AND receipt.occasion=occ AND receipt.actor_id=p_actor
   AND receipt.request_sha256=hash AND receipt.status IN ('completed','expired');
  PERFORM set_config('request.jwt.claim.sub',coalesce(previous_sub,''),true);
  IF result#>'{data,retryAfterSeconds}' IS NOT NULL THEN result:=result#-'{data,retryAfterSeconds}'; END IF;
  RETURN jsonb_set(result,'{mutation,replayed}','true');
 END IF;
 BEGIN
  IF p_actor IS NULL THEN claim:=public.begin_anonymous_client_mutation_v1(p_command_id,'inventory.waitlist.'||p_operation,occ,p_client_id,hash); actor_kind:='unknown';
  ELSE claim:=public.begin_client_mutation_v1(p_command_id,'inventory.waitlist.'||p_operation,occ,p_actor,hash); actor_kind:='user'; END IF;
 EXCEPTION WHEN invalid_parameter_value THEN
  PERFORM set_config('request.jwt.claim.sub',coalesce(previous_sub,''),true);
  RETURN jsonb_build_object('code',409,'errorCode','COMMAND_PAYLOAD_CONFLICT');
 END;
 IF claim->>'disposition'='replay' THEN
  result:=claim->'response';
  IF p_operation='send' THEN
   IF result#>'{data,retryAfterSeconds}' IS NOT NULL THEN result:=result#-'{data,retryAfterSeconds}'; END IF;
   result:=jsonb_set(result,'{mutation,replayed}','true');
  END IF;
  IF p_actor IS NULL AND p_operation IN ('register','accept') THEN
   result:=jsonb_set(result,'{data,analytics}',coalesce(public.form_purchase_datalayer_internal((result#>>'{data,order,id}')::bigint),public.form_conversion_datalayer_internal((result#>>'{data,order,id}')::bigint,CASE WHEN p_operation='register' THEN 'waitlist' ELSE 'free_registration' END),'null'::jsonb));
  END IF;
  PERFORM set_config('request.jwt.claim.sub',coalesce(previous_sub,''),true); RETURN public.project_local_payment_reference_order_internal(result); END IF;
 SELECT coalesce(array_agg("user"),'{}') INTO before_users FROM public.occasion_users WHERE occasion=occ;
 BEGIN
  PERFORM 1 FROM public.forms WHERE id=fid FOR UPDATE;
 IF p_operation IN ('accept','decline','cancel','withdraw') THEN
  PERFORM public.check_waitlist_scope_internal(oid,offer,p_payload->>'token',p_actor,p_operation); END IF;

  IF p_operation='register' THEN
   PERFORM public.check_customer_form_revision_internal(fid,'waitlist',p_payload);
  ELSIF p_operation='accept' AND (p_actor IS NULL OR p_payload->>'token' IS NOT NULL) THEN
   PERFORM public.check_customer_form_revision_internal(fid,'offer',p_payload->'orderDetails');
  END IF;
  PERFORM public.expire_waitlist_form_internal(fid);
  c:=public.get_form_capacity_snapshot_internal(fid);
  IF p_operation='register' THEN
   mode:=public.get_form_registration_mode_internal(fid);
   IF mode<>'waitlist' THEN RAISE EXCEPTION 'WAITLIST_NOT_AVAILABLE'; END IF;
   people:=public.normalize_form_ticket_answers_internal(fid,p_payload->'tickets');
   PERFORM public.validate_waitlist_answers_internal(fid,p_payload,people,true);
   IF nullif(p_payload->>'email','') IS NULL THEN RAISE EXCEPTION 'Email required'; END IF;
   IF EXISTS(SELECT 1 FROM jsonb_array_elements(people) p CROSS JOIN LATERAL jsonb_array_elements(coalesce(p->'fields','[]')) a WHERE a ? 'product_type') THEN
    RAISE EXCEPTION 'Waitlist does not accept products'; END IF;
   oid:=public.allocate_ticket_order_identity_internal(fid);
   UPDATE eshop.orders SET state='waitlisted',price=NULL,payment_info=NULL,data=p_payload-ARRAY['tickets','token','form_revision','client_capabilities'] WHERE id=oid;
   FOR person IN SELECT * FROM jsonb_array_elements(people) LOOP
    INSERT INTO eshop.tickets(occasion,state,ticket_symbol,data,waitlist_queue_at)
     VALUES(occ,'waitlisted',NULL,public.extract_ticket_answers_internal(fid,person),clock_timestamp()) RETURNING id INTO created_ticket;
    INSERT INTO eshop.order_product_ticket("order",ticket,product) VALUES(oid,created_ticket,NULL); END LOOP;
   result:=jsonb_build_object('code',200,'order',jsonb_build_object('id',oid,'order_symbol',(SELECT order_symbol FROM eshop.orders WHERE id=oid),'state','waitlisted','payment_info',NULL,'price',NULL),
    'waitlistSummary',public.get_waitlist_summary_internal(oid),'email',public.enqueue_waitlist_email_internal(oid,NULL,p_command_id,p_deliveries->0));
  ELSIF p_operation='send' THEN
   SELECT * INTO f FROM public.forms WHERE id=fid;
   IF NOT f.waitlist_enabled THEN RAISE EXCEPTION 'WAITLIST_NOT_AVAILABLE'; END IF;
   IF f.capacity_revision<>(p_payload->>'revision')::bigint THEN
    RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','OFFER_CHANGED','capacity',c)::text; END IF;
   expiry:=(p_payload->>'expiresAt')::timestamptz;
   IF expiry IS NULL OR expiry<=clock_timestamp() THEN RAISE EXCEPTION 'OFFER_EXPIRED'; END IF;
   recipients:=p_payload->'recipients';
   IF jsonb_typeof(recipients)<>'array' OR jsonb_array_length(recipients)<1 OR
    jsonb_array_length(recipients)<>(SELECT count(DISTINCT x->>'orderId') FROM jsonb_array_elements(recipients) x) THEN RAISE EXCEPTION 'Invalid recipients'; END IF;
   SELECT sum((x->>'count')::integer) INTO n FROM jsonb_array_elements(recipients) x;
   IF n>(c->>'offerablePlaces')::integer THEN RAISE EXCEPTION 'FORM_CAPACITY_EXCEEDED'; END IF;
   PERFORM 1 FROM eshop.orders WHERE id IN(SELECT (x->>'orderId')::bigint FROM jsonb_array_elements(recipients) x) ORDER BY id FOR UPDATE;
   result:=jsonb_build_object('code',200,'offers','[]'::jsonb);
   FOR r IN SELECT * FROM jsonb_array_elements(recipients) ORDER BY (value->>'orderId')::bigint LOOP
    oid:=(r->>'orderId')::bigint; n:=(r->>'count')::integer;
    IF n<1 OR NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=oid AND form=fid AND state='waitlisted') THEN RAISE EXCEPTION 'Invalid recipient scope'; END IF;
    SELECT array_agg(id) INTO selected FROM (SELECT p.id FROM eshop.tickets p WHERE p.state='waitlisted'
     AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=p.id AND x."order"=oid)
     AND NOT EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots s WHERE ticket_id=p.id AND outcome='pending')
     ORDER BY waitlist_queue_at,created_at,id LIMIT n FOR UPDATE) tickets;
    IF coalesce(cardinality(selected),0)<>n THEN RAISE EXCEPTION 'OFFER_CHANGED'; END IF;
    INSERT INTO eshop.waitlist_offers(order_id,form_id,created_by,expires_at,revision) VALUES(oid,fid,p_actor,expiry,f.capacity_revision) RETURNING id INTO offer;
    INSERT INTO eshop.waitlist_offer_slots(offer_id,ticket_id,form_id) SELECT offer,id,fid FROM unnest(selected) id;
    SELECT x INTO delivery FROM jsonb_array_elements(p_deliveries) x WHERE (x->>'orderId')::bigint=oid;
    result:=jsonb_set(result,'{offers}',result->'offers'||jsonb_build_array(jsonb_build_object('orderId',oid,'offerId',offer,'count',n,'expiresAt',expiry,
     'email',public.enqueue_waitlist_email_internal(oid,offer,p_command_id,delivery))));
    INSERT INTO eshop.orders_history("order",state,data) VALUES(oid,'waitlisted',jsonb_build_object('action','offer_sent','offerId',offer,'count',n,'expiresAt',expiry));
    entity_changes:=entity_changes||jsonb_build_array(jsonb_build_object('entityType','order','entityId',oid,'operation','update','safeLabel','Waitlist offer','changedFields',jsonb_build_array('waitlistSummary')));
   END LOOP;
  ELSIF p_operation='accept' THEN
   result:=public.accept_waitlist_offer_internal(p_payload,p_command_id,p_actor);
   entity_changes:=entity_changes||jsonb_build_array(jsonb_build_object('entityType','order','entityId',result#>>'{order,id}','operation','update','safeLabel','Accepted order','changedFields',jsonb_build_array('state','tickets','products','allocations')));
  ELSE
   PERFORM public.lock_order_capacity_scope_internal(ARRAY[oid]);
   IF (SELECT state FROM eshop.orders WHERE id=oid)<>'waitlisted' THEN RAISE EXCEPTION 'OFFER_SLOT_ALREADY_RESOLVED'; END IF;
   SELECT array_agg(x::bigint) INTO selected FROM jsonb_array_elements_text(p_payload->'ticketIds') x; n:=coalesce(cardinality(selected),0);
   IF n<1 OR n<>(SELECT count(DISTINCT x) FROM unnest(selected) x) THEN RAISE EXCEPTION 'Invalid persons'; END IF;
   IF n<>(SELECT count(*) FROM public.get_order_tickets_internal(oid) WHERE id=ANY(selected) AND state='waitlisted') THEN
    RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
   IF p_operation IN ('decline','cancel') AND n<>(SELECT count(*) FROM eshop.waitlist_offer_slots WHERE offer_id=offer AND outcome='pending' AND ticket_id=ANY(selected)) THEN
    RAISE EXCEPTION 'OFFER_SLOT_ALREADY_RESOLVED'; END IF;
   UPDATE eshop.waitlist_offer_slots SET outcome=CASE WHEN p_operation='decline' THEN 'declined' ELSE 'cancelled' END,updated_at=clock_timestamp()
    WHERE ticket_id=ANY(selected) AND outcome='pending' AND (p_operation='withdraw' OR offer_id=offer);
   UPDATE eshop.tickets SET state=CASE WHEN p_operation='withdraw' THEN 'storno' ELSE state END,
    waitlist_queue_at=clock_timestamp(),updated_at=clock_timestamp() WHERE id=ANY(selected);
   UPDATE eshop.waitlist_capabilities cap SET revoked_at=clock_timestamp() WHERE cap.order_id=oid AND kind='offer' AND NOT EXISTS
    (SELECT 1 FROM eshop.waitlist_offer_slots WHERE offer_id=cap.offer_id AND outcome='pending');
   result:=jsonb_build_object('code',200,'orderId',oid,'waitlistSummary',public.get_waitlist_summary_internal(oid));
  END IF;
  UPDATE public.forms SET capacity_revision=capacity_revision+1 WHERE id=fid;
  IF p_operation<>'send' THEN
   -- Acceptance owns its richer before/after snapshot at the same transaction
   -- boundary; avoid a second action-only row hiding that record in the detail.
   IF p_operation<>'accept' THEN
    INSERT INTO eshop.orders_history("order",state,data) VALUES(oid,(SELECT state FROM eshop.orders WHERE id=oid),
     jsonb_build_object('action','waitlist_'||p_operation,'commandId',p_command_id,
     'ticketIds',CASE WHEN p_operation='register' THEN
       (SELECT jsonb_agg(id ORDER BY created_at,id) FROM public.get_order_tickets_internal(oid))
       ELSE to_jsonb(selected) END,
     'tickets',public.snapshot_waitlist_tickets_internal(oid)));
   END IF;
   entity_changes:=entity_changes||jsonb_build_array(jsonb_build_object('entityType','order','entityId',oid,'operation','update','safeLabel','Waitlist order','changedFields',jsonb_build_array('waitlistSummary','tickets')));
  END IF;
  IF p_operation='register' THEN
   PERFORM public.notification_center_order_internal(oid,'waitlist_registered','created',p_actor);
  ELSIF p_operation='accept' THEN
   PERFORM public.notification_center_order_internal((result#>>'{order,id}')::bigint,'offer_accepted',offer::text||':'||p_command_id,p_actor,
    jsonb_build_object('offerId',offer,'count',jsonb_array_length(p_payload->'ticketIds')));
  ELSIF p_operation='withdraw' THEN
   PERFORM public.notification_center_order_internal(oid,'order_cancelled','withdraw:'||p_command_id,p_actor,jsonb_build_object('count',n));
  ELSIF p_operation='decline' THEN
   PERFORM public.notification_center_order_internal(oid,'offer_declined',offer::text||':'||p_command_id,p_actor,jsonb_build_object('offerId',offer,'count',n));
  END IF;
  PERFORM public.notification_center_form_capacity_internal(fid,p_actor);
  result:=result||jsonb_build_object('capacity',public.get_form_capacity_snapshot_internal(fid));
 EXCEPTION WHEN SQLSTATE 'PT429' THEN
  GET STACKED DIAGNOSTICS limit_detail=PG_EXCEPTION_DETAIL;
  limit_rule:=nullif(limit_detail,'')::jsonb->>'ruleKey';
  retry_seconds:=(nullif(limit_detail,'')::jsonb->>'retryAfterSeconds')::integer;
  result:=jsonb_strip_nulls(jsonb_build_object('code',429,'errorCode','ABUSE_LIMIT_EXCEEDED',
   'limitReason',CASE WHEN limit_rule LIKE 'email.%.recipient.%' THEN 'email_recipient'
    WHEN limit_rule LIKE 'email.%' THEN 'email_service' ELSE 'service' END,
   'orderId',CASE WHEN p_operation='send' AND limit_rule LIKE 'email.%.recipient.%' THEN oid END,
   'retryAfterSeconds',CASE WHEN retry_seconds BETWEEN 1 AND 604800 THEN retry_seconds END,
   'retryAt',CASE WHEN retry_seconds BETWEEN 1 AND 604800 THEN statement_timestamp()+make_interval(secs=>retry_seconds) END));
  result:=public.complete_client_mutation_outcome_v1(p_command_id,'rejected',429,result);
  PERFORM set_config('request.jwt.claim.sub',coalesce(previous_sub,''),true); RETURN result;
 WHEN OTHERS THEN
  result:=CASE WHEN left(SQLERRM,1)='{' THEN SQLERRM::jsonb
   WHEN p_operation='send' AND SQLERRM NOT IN ('OFFER_CHANGED','OFFER_EXPIRED','FORM_CAPACITY_EXCEEDED','WAITLIST_NOT_AVAILABLE')
    THEN jsonb_build_object('code',409,'errorCode','WAITLIST_COMMAND_FAILED')
   ELSE jsonb_build_object('code',409,'errorCode',SQLERRM,'message',SQLERRM) END;
  result:=public.complete_client_mutation_outcome_v1(p_command_id,'rejected',
   CASE WHEN (result->>'code')::integer BETWEEN 200 AND 599 THEN (result->>'code')::integer ELSE 409 END,result);
  PERFORM set_config('request.jwt.claim.sub',coalesce(previous_sub,''),true); RETURN result;
 END;
 entity_changes:=entity_changes||jsonb_build_array(jsonb_build_object('entityType','form','entityId',fid,'operation','update','safeLabel','Form capacity','changedFields',jsonb_build_array('capacity','registrationMode')));
 IF p_operation='accept' AND p_payload ? 'administrativeApproval' THEN
  result:=result||jsonb_build_object('adminQuote',p_payload#>'{administrativeApproval,quote}',
   'adminScope',p_payload#>'{administrativeApproval,scope}','paymentPreparationPolicy','leased_keep_pending'); END IF;
 result:=public.complete_profile_inventory_membership_mutation_v1(p_command_id,occ,'inventory.waitlist.'||p_operation,entity_changes,before_users,result,actor_kind);
 IF p_actor IS NULL AND p_operation IN ('register','accept') THEN
  -- Offer checkout has no Meta consent capture. Keep it in the browser-only cohort.
  PERFORM public.publish_form_measurement_event_internal(
   CASE WHEN p_operation='register' THEN 'waitlist_registered' ELSE 'waitlist_offer_accepted' END,
   (result#>>'{data,order,id}')::bigint);
  result:=jsonb_set(result,'{data,analytics}',coalesce(public.form_purchase_datalayer_internal((result#>>'{data,order,id}')::bigint),public.form_conversion_datalayer_internal((result#>>'{data,order,id}')::bigint,CASE WHEN p_operation='register' THEN 'waitlist' ELSE 'free_registration' END),'null'::jsonb));
 END IF;
 PERFORM set_config('request.jwt.claim.sub',coalesce(previous_sub,''),true);
 RETURN result;
END $$;

-- SOURCE: eshop_waitlist/email_preview.sql
-- An editor preview resolves the same inherited template/wrapper as delivery.
-- It never creates a capability, offer, intent, or reservation.
CREATE OR REPLACE FUNCTION public.get_waitlist_offer_email_preview(p_form_id bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path=public,extensions AS $$
DECLARE f public.forms; occ public.occasions; resolved jsonb; tone jsonb;
 v_key text; v_value text; html text; subject text; v_timezone text; instructions_html text;
BEGIN
 SELECT * INTO STRICT f FROM public.forms WHERE id=p_form_id;
 PERFORM public.check_is_editor_order_on_occasion(f.occasion);
 SELECT * INTO STRICT occ FROM public.occasions WHERE id=f.occasion;
 resolved:=public.get_email_template_and_wrapper('waitlist_offer',
  jsonb_build_object('organization',occ.organization,'occasion',occ.id,'unit',occ.unit));
 -- Match the trusted delivery context's existing occasion/unit/org fallback.
 v_timezone:=public.get_waitlist_form_timezone_internal(f.id);
 -- Older preview clients know order/count/date variables, but not the new
 -- semantic copy keys. Expand only trusted copy here; leave those old keys.
 tone:=public.get_waitlist_email_tone_substitutions_internal(f.id);
 html:=resolved#>>'{template,html}'; subject:=resolved#>>'{template,subject}';
 instructions_html:=html;
 FOR v_key,v_value IN SELECT key,value FROM jsonb_each_text(tone) LOOP
  v_value:=replace(replace(replace(replace(replace(v_value,'&','&amp;'),'<','&lt;'),'>','&gt;'),'"','&quot;'),chr(39),'&#39;');
  html:=replace(html,'{{'||v_key||'}}',v_value);
  IF v_key<>'waitlist_offer_instructions' THEN
   instructions_html:=replace(instructions_html,'{{'||v_key||'}}',v_value);
  END IF;
  subject:=replace(subject,'{{'||v_key||'}}',v_value);
 END LOOP;
 IF html IS NOT NULL THEN resolved:=jsonb_set(resolved,'{template,html}',to_jsonb(html)); END IF;
 IF subject IS NOT NULL THEN resolved:=jsonb_set(resolved,'{template,subject}',to_jsonb(subject)); END IF;
 RETURN resolved||jsonb_build_object('code',200,'occasionId',occ.id,'occasionTitle',occ.title,'formLink',f.link,
 'timeZone',v_timezone,'instructionsTemplateHtml',instructions_html,
 'communicationTone',public.get_effective_form_data(f.id)->>'communication_tone',
 'toneSubstitutions',tone);
END $$;
REVOKE ALL ON FUNCTION public.get_waitlist_offer_email_preview(bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_waitlist_offer_email_preview(bigint) TO authenticated;

-- SOURCE: customer_order_changes/delivery_adoption.sql
-- Only adopt an unambiguous active legacy message. Historical rows keep their
-- original facts and are never queued or announced by the upgrade.
UPDATE public.email_messages m SET order_id=c.order_id
FROM eshop.customer_order_change_capabilities c
WHERE m.order_id IS NULL AND m.message_kind='custom' AND m.code='CUSTOMER_ORDER_CHANGE'
 AND m.dedupe_key='customer-change:'||c.id AND m.workflow_state IN ('pending','retry_wait','blocked','preparing')
 AND public.customer_change_email_valid_internal(m);
