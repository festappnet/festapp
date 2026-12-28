CREATE OR REPLACE FUNCTION public.abuse_recipient_key_v1(p_recipient text) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT encode(extensions.hmac(lower(btrim(p_recipient)),encode(secret,'hex'),'sha256'),'hex')
 FROM public.abuse_identity_key WHERE singleton;
$$;
REVOKE ALL ON FUNCTION public.abuse_recipient_key_v1(text) FROM PUBLIC,anon,authenticated,service_role;

-- Shared classification also adopts pending pre-cutover intents without recharging them.
CREATE OR REPLACE FUNCTION public.email_admission_class_v1(m public.email_messages) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; pi eshop.payment_info; commitment boolean:=false;
BEGIN
 IF m.message_kind='admin_notification_digest' AND m.organization IS NULL AND m.recipient_user IS NOT NULL
  AND EXISTS(SELECT 1 FROM public.notification_center_email_dispatches d WHERE d.id=m.notification_dispatch_id AND d.recipient=m.recipient_user) THEN RETURN 'notification'; END IF;

 -- Sender verification confirmations use transactional capacity only while
 -- their organizer, contact and exact verified sender still match.
 IF m.message_kind='custom' AND m.code='ORGANIZER_SENDER_VERIFIED'
  AND public.email_intent_valid(m) THEN RETURN 'transactional'; END IF;

 IF m.message_kind IN ('order_tickets','order_payment_notice','order_storno') AND m.order_id IS NOT NULL THEN
  SELECT * INTO o FROM eshop.orders WHERE id=m.order_id;
  commitment:=((m.message_kind IN ('order_tickets','order_payment_notice') AND o.state IN ('paid','sent')) OR (m.message_kind='order_storno' AND o.state='storno')) AND o.occasion=m.occasion AND o.email_payment_version=m.source_version
   AND m.recipient IS NOT DISTINCT FROM o.data->>'email'
   AND m.dedupe_key=o.id||':'||o.email_payment_version||':'||coalesce(m.recipient,'')||CASE WHEN m.message_kind='order_storno' THEN ':storno' ELSE ':false' END
   AND NOT m.data ? 'requested_by';
 END IF;
 IF commitment THEN RETURN 'commitment'; END IF;
 -- A delivery orchestration marker is only issued by the private checkout and reminder producers.
 -- Bind it to the current order recipient, kind, and generation before assigning capacity.
 IF m.order_id IS NOT NULL AND m.data ? 'systemOrderDelivery'
    AND NOT m.data ?| ARRAY['requested_by','manual','recipient'] THEN
  SELECT * INTO o FROM eshop.orders WHERE id=m.order_id AND occasion=m.occasion;
  IF FOUND AND m.recipient IS NOT NULL AND m.recipient=o.data->>'email' THEN
   IF m.message_kind='order_confirmation' AND m.data->>'systemOrderDelivery'='checkout'
      AND m.data ? 'command_id' AND m.dedupe_key=public.order_email_automatic_key_internal(o.id,o.email_payment_version,m.recipient)
      AND m.source_version=o.email_payment_version AND o.state IN ('ordered','paid','preparing_payment')
   THEN RETURN 'transactional'; END IF;
   IF m.message_kind='order_reminder' AND m.data->>'systemOrderDelivery'='payment_reminder' THEN
    SELECT * INTO pi FROM eshop.payment_info WHERE id=o.payment_info;
    IF FOUND AND pi.payment_method='bank' AND m.source_version=pi.email_reminder_version
       AND m.dedupe_key=o.id||':'||pi.email_reminder_version||':'||m.recipient||':'||coalesce(m.data->>'is_deposit_reminder','false')
    THEN RETURN 'transactional'; END IF;
   END IF;
  END IF;
 END IF;
 RETURN CASE WHEN m.message_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue') THEN 'auth' ELSE 'ordinary' END;
END $$;
REVOKE ALL ON FUNCTION public.email_admission_class_v1(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

-- Queue-size and producer limits are charged at enqueue. Only verified
-- automatic reminders may defer the transactional rate charge.
CREATE OR REPLACE FUNCTION public.admit_transactional_email_rate_internal(
  p_message public.email_messages, p_nonblocking boolean
)
RETURNS timestamptz LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE policy jsonb; scopes jsonb; growth bigint; detail text; retry_seconds integer;
BEGIN
 policy:=public.abuse_effective_rules_v1('email.transactional',p_message.unit,p_message.organization);
 scopes:=jsonb_build_object('unit',p_message.unit,'organization',p_message.organization,'global','all',
  'actor',p_message.producer_actor,'recipient',public.abuse_recipient_key_v1(coalesce(p_message.recipient,
    (SELECT email_readonly FROM public.user_info WHERE id=p_message.recipient_user))));
 IF p_message.unit IS NULL THEN
  policy:=jsonb_set(policy,'{rules}',(SELECT jsonb_agg(value)
    FROM jsonb_array_elements(policy->'rules') WHERE value->>'scope_kind'<>'unit'));
 ELSE
  SELECT verified_orders INTO growth FROM public.abuse_unit_evidence
  WHERE unit=p_message.unit AND measured_at>statement_timestamp()-interval '15 minutes';
 END IF;
 -- The worker holds message and capacity locks, so it must never wait for
 -- a producer that may need a different message row in the same batch.
 IF p_nonblocking AND NOT public.lock_abuse_budget_v1(policy,scopes,false) THEN
  RETURN statement_timestamp()+interval '5 seconds';
 END IF;
 BEGIN
  PERFORM public.abuse_charge_v1(policy,scopes,jsonb_build_object('growth',coalesce(growth,0)));
 EXCEPTION WHEN SQLSTATE 'PT429' THEN
  GET STACKED DIAGNOSTICS detail=PG_EXCEPTION_DETAIL;
  retry_seconds:=(detail::jsonb->>'retryAfterSeconds')::integer;
  IF p_message.message_kind<>'order_reminder' OR p_message.data->'deferReminderAdmission' IS DISTINCT FROM 'true'::jsonb
    OR retry_seconds IS NULL OR (detail::jsonb->>'needsPolicyChange')::boolean IS NOT FALSE THEN RAISE; END IF;
  RETURN statement_timestamp()+make_interval(secs=>retry_seconds);
 END;
 RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public.admit_transactional_email_rate_internal(public.email_messages,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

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
REVOKE ALL ON FUNCTION public.admit_email_intent_v1(bigint,boolean) FROM PUBLIC,anon,authenticated,service_role;

-- Separate committed preparation budget limits rendering before final enqueue.
CREATE OR REPLACE FUNCTION public.admit_email_preparation_v1(p_organization bigint,p_occasion bigint,p_unit bigint,p_recipient text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF NOT EXISTS(SELECT 1 FROM public.organizations WHERE id=p_organization)
 OR (p_unit IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.units WHERE id=p_unit AND organization=p_organization))
 OR (p_occasion IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.occasions WHERE id=p_occasion AND organization=p_organization AND (p_unit IS NULL OR unit=p_unit)))
 OR p_recipient IS NULL OR length(p_recipient)>320 THEN RAISE invalid_parameter_value USING MESSAGE='email_preparation_scope'; END IF;
 RETURN public.abuse_charge_v1(public.abuse_effective_rules_v1('email.prepare',p_unit,p_organization),
  jsonb_build_object('organization',p_organization,'recipient',public.abuse_recipient_key_v1(p_recipient)), '{}',true);
END $$;
REVOKE ALL ON FUNCTION public.admit_email_preparation_v1(bigint,bigint,bigint,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.admit_email_preparation_v1(bigint,bigint,bigint,text) TO service_role;

CREATE OR REPLACE FUNCTION public.admit_order_creation_v1(p_occasion bigint) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE occ public.occasions; policy jsonb; scopes jsonb; costs jsonb; r jsonb;
BEGIN
 SELECT * INTO STRICT occ FROM public.occasions WHERE id=p_occasion;
 policy:=public.abuse_effective_rules_v1('order.creation',occ.unit,occ.organization);
 scopes:=jsonb_build_object('unit',occ.unit,'organization',occ.organization);
 FOR r IN SELECT value FROM jsonb_array_elements(policy->'rules') ORDER BY value->>'rule_key' LOOP
  PERFORM pg_advisory_xact_lock(hashtextextended('abuse:'||(r->>'rule_key')||':'||(scopes->>(r->>'scope_kind')),0));
 END LOOP;
 SELECT jsonb_build_object('order.outstanding.unit',count(*) FILTER(WHERE oc.unit=occ.unit)+1,
  'order.outstanding.organization',count(*)+1) INTO costs
 FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion
 WHERE oc.organization=occ.organization AND o.state IN ('ordered','created','expired','waitlisted','paid');
 PERFORM public.abuse_charge_v1(policy,scopes,costs);
END $$;
REVOKE ALL ON FUNCTION public.admit_order_creation_v1(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Periodic local maintenance, not a query per mail/request. The source is
-- positive signed-bank evidence, distinct orders, and a capped sample/count.
CREATE OR REPLACE FUNCTION public.refresh_abuse_unit_evidence_v1() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE u record; previous public.abuse_unit_evidence; cap bigint; n integer;
 due_units bigint[]:='{}'; sample_units bigint[]:='{}'; capped_units bigint[]:='{}';
BEGIN
 PERFORM public.require_service_role();
 SELECT hard_cap/greatest(growth_increment,1)+1 INTO cap FROM public.abuse_policy_rules WHERE rule_key='email.ordinary.unit.day';
 IF cap IS NULL THEN RAISE configuration_limit_exceeded USING MESSAGE='abuse_policy_missing'; END IF;
 FOR u IN
  SELECT candidate.id FROM (
   (SELECT units.id,NULL::timestamptz AS measured_at FROM public.units
    WHERE NOT EXISTS(SELECT 1 FROM public.abuse_unit_evidence e WHERE e.unit=units.id)
    ORDER BY units.id LIMIT 20)
   UNION ALL
   (SELECT e.unit,e.measured_at FROM public.abuse_unit_evidence e
    WHERE e.measured_at<statement_timestamp()-interval '5 minutes'
    ORDER BY e.measured_at,e.unit LIMIT 20)
  ) candidate
  ORDER BY candidate.measured_at NULLS FIRST,candidate.id LIMIT 20
 LOOP
  IF NOT pg_try_advisory_xact_lock(hashtextextended('abuse-growth:'||u.id,0)) THEN CONTINUE; END IF;
  SELECT * INTO previous FROM public.abuse_unit_evidence WHERE unit=u.id;
  IF previous.measured_at>=statement_timestamp()-interval '5 minutes' THEN CONTINUE; END IF;
  due_units:=array_append(due_units,u.id);
  IF previous.verified_orders>=cap THEN
   capped_units:=array_append(capped_units,u.id);
  ELSE
   sample_units:=array_append(sample_units,u.id);
  END IF;
 END LOOP;
 IF cardinality(due_units)=0 THEN RETURN 0; END IF;
 -- Reuse the bounded candidate scan for smaller units. For units at the cap
 -- (including previously capped units), stream proof per order and stop at
 -- the cap. A previous count only chooses a plan, never the refreshed value.
 WITH paid AS MATERIALIZED (
  SELECT b.unit,o.* FROM unnest(sample_units) AS b(unit)
  CROSS JOIN LATERAL (
   SELECT ord.id,ord.payment_info,ord.currency_code,ord.price
   FROM public.occasions occ JOIN eshop.orders ord ON ord.occasion=occ.id
   WHERE occ.unit=b.unit AND ord.state IN ('paid','sent') AND ord.price>0 LIMIT cap
  ) o
 ), large AS MATERIALIZED (
  SELECT unit FROM unnest(capped_units) AS b(unit)
  UNION ALL
  SELECT unit FROM paid GROUP BY unit HAVING count(*)=cap
 ), verified_orders AS (
  SELECT o.unit,o.id FROM paid o
  JOIN eshop.transactions t ON t.payment_info=o.payment_info AND t.currency=o.currency_code
  WHERE NOT EXISTS(SELECT 1 FROM large l WHERE l.unit=o.unit)
    AND EXISTS(SELECT 1 FROM eshop.bank_transaction_identities i WHERE i.transaction_id=t.id)
  GROUP BY o.unit,o.id,o.price HAVING sum(t.amount)>=o.price
 ), totals AS (
  SELECT unit,count(*) AS verified FROM verified_orders GROUP BY unit
  UNION ALL
  SELECT l.unit,(SELECT count(*) FROM (
   SELECT ord.id FROM eshop.orders ord JOIN public.occasions occ ON occ.id=ord.occasion
   WHERE occ.unit=l.unit AND ord.state IN ('paid','sent') AND ord.price>0
    AND (SELECT coalesce(sum(t.amount),0) FROM eshop.transactions t
     WHERE t.payment_info=ord.payment_info AND t.currency=ord.currency_code
      AND EXISTS(SELECT 1 FROM eshop.bank_transaction_identities i WHERE i.transaction_id=t.id))>=ord.price
   LIMIT cap
  ) proof) FROM large l
 )
 INSERT INTO public.abuse_unit_evidence(unit,verified_orders,measured_at)
 SELECT unit,coalesce(verified,0),statement_timestamp()
 FROM unnest(due_units) AS batch(unit) LEFT JOIN totals USING(unit)
 ON CONFLICT(unit) DO UPDATE SET verified_orders=excluded.verified_orders,measured_at=excluded.measured_at;
 GET DIAGNOSTICS n=ROW_COUNT;
 RETURN n;
END $$;
REVOKE ALL ON FUNCTION public.refresh_abuse_unit_evidence_v1() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_abuse_unit_evidence_v1() TO service_role;
