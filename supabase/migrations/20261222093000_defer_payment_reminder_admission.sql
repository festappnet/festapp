-- Defer automatically scheduled reminders when their transactional rate is temporarily exhausted.
ALTER TABLE public.email_messages ADD COLUMN admission_pending boolean NOT NULL DEFAULT false;

-- SOURCE: abuse/budgets.sql
CREATE OR REPLACE FUNCTION public.lock_abuse_budget_v1(p_policy jsonb,p_scopes jsonb,p_wait boolean)
RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE rule jsonb; scope_id text; lock_key bigint;
BEGIN
 FOR rule IN SELECT value FROM jsonb_array_elements(p_policy->'rules') ORDER BY value->>'rule_key' LOOP
  scope_id:=p_scopes->>(rule->>'scope_kind');
  IF scope_id IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='abuse_scope_missing'; END IF;
  IF rule->>'kind' IN ('bytes','duration','items') THEN CONTINUE; END IF;
  lock_key:=hashtextextended('abuse:'||(rule->>'rule_key')||':'||scope_id,0);
  IF p_wait THEN
   PERFORM pg_advisory_xact_lock(lock_key);
  ELSIF NOT pg_try_advisory_xact_lock(lock_key) THEN
   RETURN false;
  END IF;
 END LOOP;
 RETURN true;
END $$;
CREATE OR REPLACE FUNCTION public.abuse_charge_v1(p_policy jsonb,p_scopes jsonb,p_costs jsonb DEFAULT '{}',p_attempt boolean DEFAULT false)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE r jsonb; s text; n bigint; used bigint; lim bigint; bucket timestamptz;
 t timestamptz:=statement_timestamp(); allowed boolean:=true; cost bigint; failed_rule text;
 retry_seconds integer:=0; needs_change boolean:=false; release_at timestamptz;
BEGIN
 IF p_policy IS NULL OR jsonb_array_length(p_policy->'rules')=0 THEN
  RAISE configuration_limit_exceeded USING MESSAGE='abuse_policy_missing'; END IF;
 PERFORM public.lock_abuse_budget_v1(p_policy,p_scopes,true);
 -- Check every rule before changing any accepted-operation counter.
 FOR r IN SELECT value FROM jsonb_array_elements(p_policy->'rules') ORDER BY value->>'rule_key' LOOP
  s:=p_scopes->>(r->>'scope_kind');
  cost:=coalesce((p_costs->>(r->>'rule_key'))::bigint,1);
  IF cost<0 THEN RAISE invalid_parameter_value USING MESSAGE='negative abuse cost'; END IF;
  lim:=least((r->>'hard_cap')::bigint,(r->>'base_limit')::bigint+
   least(coalesce((p_costs->>'growth')::bigint,0),1000000000)*(r->>'growth_increment')::bigint);
  IF r->>'kind'='rolling' THEN
   bucket:=to_timestamp(floor(extract(epoch FROM t)/(r->>'bucket_seconds')::int)*(r->>'bucket_seconds')::int);
   SELECT coalesce(sum(amount),0) INTO used FROM public.abuse_budget_usage
    WHERE rule_key=r->>'rule_key' AND scope_id=s
     AND bucket_at>=bucket-make_interval(secs=>(r->>'window_seconds')::int);
  ELSIF r->>'kind'='cumulative' THEN
   bucket:='epoch'::timestamptz;
   SELECT coalesce(sum(amount),0) INTO used FROM public.abuse_budget_usage WHERE rule_key=r->>'rule_key' AND scope_id=s;
  ELSE used:=0; END IF;
  IF used+cost>lim THEN
   allowed:=false; failed_rule:=coalesce(failed_rule,r->>'rule_key');
   IF NOT p_attempt AND r->>'kind'='rolling' AND cost<=lim THEN
    SELECT q.bucket_at INTO release_at FROM (
     SELECT bucket_at,sum(amount) OVER(ORDER BY bucket_at) AS released FROM public.abuse_budget_usage
     WHERE rule_key=r->>'rule_key' AND scope_id=s AND bucket_at>=bucket-make_interval(secs=>(r->>'window_seconds')::int)
    ) q WHERE q.released>=used+cost-lim ORDER BY q.bucket_at LIMIT 1;
    retry_seconds:=greatest(retry_seconds,ceil(extract(epoch FROM release_at+make_interval(secs=>(r->>'window_seconds')::int+(r->>'bucket_seconds')::int)-t))::integer);
   ELSIF r->>'kind'='cumulative' OR (cost>lim AND r->>'kind' IN ('bytes','items','duration')) THEN needs_change:=true;
   ELSE retry_seconds:=greatest(retry_seconds,60); END IF;
  END IF;
 END LOOP;
 IF NOT allowed AND NOT p_attempt THEN RAISE SQLSTATE 'PT429' USING MESSAGE='abuse_limit_exceeded',DETAIL=jsonb_build_object('retryAfterSeconds',CASE WHEN needs_change THEN NULL ELSE greatest(retry_seconds,1) END,'needsPolicyChange',needs_change,'policyRevision',p_policy->'revision','ruleKey',failed_rule)::text,HINT='Capacity is limited. Retry later or request a reviewed policy increase.'; END IF;
 FOR r IN SELECT value FROM jsonb_array_elements(p_policy->'rules') ORDER BY value->>'rule_key' LOOP
  IF r->>'kind' NOT IN ('rolling','cumulative') THEN CONTINUE; END IF;
  s:=p_scopes->>(r->>'scope_kind'); cost:=coalesce((p_costs->>(r->>'rule_key'))::bigint,1);
  IF cost=0 THEN CONTINUE; END IF;
  bucket:=CASE WHEN r->>'kind'='cumulative' THEN 'epoch'::timestamptz ELSE to_timestamp(floor(extract(epoch FROM t)/(r->>'bucket_seconds')::int)*(r->>'bucket_seconds')::int) END;
  INSERT INTO public.abuse_budget_usage VALUES(r->>'rule_key',s,bucket,cost,
   CASE WHEN r->>'kind'='cumulative' THEN 'infinity'::timestamptz ELSE bucket+make_interval(secs=>(r->>'window_seconds')::int+(r->>'bucket_seconds')::int) END)
  ON CONFLICT(rule_key,scope_id,bucket_at) DO UPDATE SET amount=least(1000000000001,public.abuse_budget_usage.amount+excluded.amount);
 END LOOP;
 RETURN allowed;
END $$;
REVOKE ALL ON FUNCTION public.lock_abuse_budget_v1(jsonb,jsonb,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: abuse/email.sql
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
REVOKE ALL ON FUNCTION public.admit_transactional_email_rate_internal(public.email_messages,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.claim_email() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_row public.email_messages; v_cap public.email_capacity; v_attempt uuid; v_token uuid:=extensions.gen_random_uuid(); v_wait integer; v_retry_at timestamptz;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO v_cap FROM public.email_capacity FOR UPDATE;
 PERFORM public.recover_email_leases();
 UPDATE public.email_capacity SET heartbeat_at=now() WHERE singleton;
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
 AND NOT EXISTS(SELECT 1 FROM public.email_messages prior WHERE prior.order_id=m.order_id AND prior.message_kind='order_confirmation'
  AND m.message_kind<>'order_confirmation' AND prior.workflow_state NOT IN ('accepted','cancelled','expired'))
 ORDER BY CASE WHEN m.message_kind='webmail' THEN 85 WHEN m.message_kind='newsletter' THEN 95 WHEN m.message_kind='buyer_notice' THEN 90 WHEN m.message_kind='admin_notification_digest' THEN 80 WHEN m.created_at<=now()-make_interval(secs=>v_wait) THEN 0 ELSE priority END,
 (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.organization=m.organization AND served.last_claimed_at IS NOT NULL) NULLS FIRST,
 CASE WHEN m.unit IS NULL THEN (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.organization=m.organization AND served.unit IS NULL AND served.last_claimed_at IS NOT NULL)
 ELSE (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.unit=m.unit AND served.last_claimed_at IS NOT NULL) END NULLS FIRST,target_time,id FOR UPDATE SKIP LOCKED LIMIT 1;
 IF v_row.id IS NULL THEN RETURN NULL; END IF;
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

-- SOURCE: emails/queue_payment_reminders.sql
-- A missing lead time means reminders are disabled. The deposit deadline
-- only exists for balance reminders that can be scheduled before the event.
CREATE OR REPLACE FUNCTION public.payment_reminder_schedule_internal(
  p_features jsonb, p_start_time timestamptz, p_form_data jsonb
)
RETURNS TABLE(lead_seconds bigint, deposit_deadline timestamptz)
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
  WITH features AS (
    SELECT jsonb_path_query_first(p_features,'$[*] ? (@.code == "form")') AS form,
      jsonb_path_query_first(p_features,'$[*] ? (@.code == "deposit")') AS deposit
  ), settings AS (
    SELECT CASE WHEN (form->>'is_enabled')::boolean IS TRUE
      AND coalesce((p_form_data->>'is_reminder_enabled')::boolean,
        (form->>'reminder_is_enabled')::boolean,true)
      THEN coalesce((p_form_data->>'reminder_interval_seconds')::bigint,
        (form->>'reminder_interval_seconds')::bigint,86400)
      END AS lead_seconds,
      deposit
    FROM features
  )
  SELECT lead_seconds,
    CASE WHEN lead_seconds IS NOT NULL AND (deposit->>'is_enabled')::boolean IS TRUE
      AND deposit->>'deposit_deadline' IS DISTINCT FROM 'on_site'
      THEN p_start_time - make_interval(days=>(deposit->>'deposit_deadline_days')::integer)
    END
  FROM settings;
$$;

REVOKE ALL ON FUNCTION public.payment_reminder_schedule_internal(jsonb,timestamptz,jsonb)
  FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.form_payment_reminder_lead_internal(p_form_id bigint)
RETURNS bigint LANGUAGE sql STABLE SET search_path=public,extensions AS $$
  SELECT CASE WHEN schedule.lead_seconds IS NOT NULL AND public.payment_provider_call_internal(
      'bank','form_availability',jsonb_build_object('formId',f.id))->'available'='true'::jsonb
    THEN schedule.lead_seconds END
  FROM public.forms f
  JOIN public.occasions occ ON occ.id=f.occasion
  CROSS JOIN LATERAL public.payment_reminder_schedule_internal(occ.features,occ.start_time,f.data) schedule
  WHERE f.id=p_form_id;
$$;

REVOKE ALL ON FUNCTION public.form_payment_reminder_lead_internal(bigint)
  FROM PUBLIC,anon,authenticated,service_role;

-- NULL means an explicit occasion-wide refresh. An empty array changes
-- nothing. The version and any shared orders belong to the payment.
CREATE OR REPLACE FUNCTION public.queue_payment_reminders_for_payments_internal(
  p_occasion_id bigint, p_payment_ids bigint[], p_defer_admission boolean
)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE
  v_payment_ids bigint[];
BEGIN
  IF public.is_demo_occasion(p_occasion_id) OR cardinality(p_payment_ids)=0 THEN RETURN; END IF;

  SELECT array_agg(DISTINCT o.payment_info) INTO v_payment_ids
  FROM eshop.orders o
  WHERE o.occasion=p_occasion_id AND o.payment_info IS NOT NULL
    AND (p_payment_ids IS NULL OR o.payment_info=ANY(p_payment_ids));

  UPDATE public.email_messages SET workflow_state='cancelled',last_error='reminder_superseded',lease_token=NULL,lease_until=NULL
  WHERE ((p_payment_ids IS NULL AND occasion=p_occasion_id)
    OR order_id IN (SELECT id FROM eshop.orders WHERE payment_info=ANY(v_payment_ids)))
    AND message_kind='order_reminder' AND workflow_state IN ('pending','retry_wait','blocked','preparing');

  UPDATE eshop.payment_info SET email_reminder_version=email_reminder_version+1
  WHERE id=ANY(v_payment_ids);

  PERFORM public.enqueue_order_email('TICKET_ORDER_REMINDER',
    jsonb_build_object('systemOrderDelivery','payment_reminder','order_id',o.id)
      || CASE WHEN p_defer_admission THEN '{"deferReminderAdmission":true}'::jsonb ELSE '{}'::jsonb END
      || CASE WHEN reminder.is_deposit THEN '{"is_deposit_reminder":true}'::jsonb ELSE '{}'::jsonb END,
    occ.organization,o.occasion,occ.unit,
    reminder.deadline - make_interval(secs=>schedule.lead_seconds))
  FROM eshop.payment_info pi
  JOIN eshop.orders o ON o.payment_info=pi.id
  JOIN public.occasions occ ON o.occasion=occ.id
  LEFT JOIN public.forms f ON f.id=o.form
  CROSS JOIN LATERAL public.payment_reminder_schedule_internal(occ.features,occ.start_time,f.data) schedule
  CROSS JOIN LATERAL (VALUES
    (false, CASE WHEN o.state='ordered' AND (pi.data->>'current_version_reminded')::boolean IS NOT TRUE
      THEN pi.deadline END),
    -- Schedule the balance reminder before payment of the deposit as well.
    (true, CASE WHEN schedule.deposit_deadline IS NOT NULL AND o.state IN ('ordered','paid')
        AND pi.deposit_amount IS NOT NULL
        AND coalesce(pi.paid,0)-coalesce(pi.returned,0)+public.cancellation_participation_delta_internal(pi.id)<pi.amount
      THEN schedule.deposit_deadline END)
  ) AS reminder(is_deposit,deadline)
  WHERE pi.id=ANY(v_payment_ids) AND schedule.lead_seconds IS NOT NULL AND reminder.deadline IS NOT NULL
    AND pi.payment_method='bank' AND public.payment_collection_action_internal(o.id)->'allowed'='true'::jsonb
    AND pi.data#>>'{payment_policy,mode}' IS DISTINCT FROM 'none'
  ORDER BY reminder.is_deposit,o.id;
END;
$$;

REVOKE ALL ON FUNCTION public.queue_payment_reminders_for_payments_internal(bigint,bigint[],boolean)
  FROM PUBLIC,anon,authenticated,service_role;

-- Order and configuration edits can commit while transactional admission waits.
CREATE OR REPLACE FUNCTION public.queue_payment_reminders_for_payments_internal(
  p_occasion_id bigint, p_payment_ids bigint[]
)
RETURNS void LANGUAGE sql SET search_path=public,extensions AS $$
 SELECT public.queue_payment_reminders_for_payments_internal(p_occasion_id,p_payment_ids,true);
$$;

REVOKE ALL ON FUNCTION public.queue_payment_reminders_for_payments_internal(bigint,bigint[])
  FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.queue_payment_reminders_internal(p_occasion_id BIGINT, p_payment_info_id BIGINT)
RETURNS void LANGUAGE sql SET search_path=public,extensions AS $$
 SELECT public.queue_payment_reminders_for_payments_internal(p_occasion_id,
   CASE WHEN p_payment_info_id IS NOT NULL THEN ARRAY[p_payment_info_id] END);
$$;

REVOKE ALL ON FUNCTION public.queue_payment_reminders_internal(bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Preserve the published occasion-wide scheduling boundary and interval argument.
CREATE OR REPLACE FUNCTION public.queue_payment_reminders(p_occasion_id BIGINT,p_seconds_before_deadline BIGINT)
RETURNS void LANGUAGE sql SET search_path=public,extensions AS $$
 SELECT public.queue_payment_reminders_internal(p_occasion_id,NULL);
$$;

-- SOURCE: eshop/finalize_ticket_order.sql
CREATE OR REPLACE FUNCTION public.finalize_ticket_order_internal_v1(p_target_order bigint,input_data JSONB,p_offer boolean DEFAULT false)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, extensions
AS $$
<<checkout>>
DECLARE
    result JSONB;
    admission_detail text;
    selected_payment_options jsonb;
    order_id BIGINT;
    assigned_order_symbol TEXT;
    assigned_order_sequence BIGINT;
    allocation_attempt INTEGER;
    ticket_data JSONB;
    spot_data RECORD;
    spot_id BIGINT;
    spot_product RECORD;
    now TIMESTAMPTZ := NOW();
    calculated_price NUMERIC(10,2) := 0;
    spot_secret UUID;
    product_id BIGINT;
    ordered_count BIGINT;
    used_spots JSONB := '[]'::JSONB;
    occasion_id BIGINT;
    organization_id BIGINT;
    unit_id BIGINT;
    occasion_title TEXT;
    occasion_features JSONB;
    account_number TEXT;
    account_number_human_readable TEXT;
    creditor_name TEXT;
    generated_creditor_reference TEXT;
    ticket_details JSONB := '[]'::JSONB;
    product_data RECORD;
    ticket_id BIGINT;
    order_product_ticket_id BIGINT;
    v_ticket_symbol TEXT;
    ticket_products JSONB := '[]'::JSONB;
    payment_info_id BIGINT;
    generated_variable_symbol BIGINT;
    bank_account_id BIGINT;
    form_key UUID;
    deadline TIMESTAMPTZ;
    form_deadline_duration BIGINT;
    form_data JSONB;
    currency_code TEXT;
    first_currency_code TEXT := NULL;
    field_item JSONB;
    products_array BIGINT[] := '{}';
    form_id BIGINT;
    form_blueprint BIGINT;
    selected_spots BIGINT[];
    field_type TEXT;
    key_val RECORD;
    order_data JSONB;
    order_note TEXT;
    ticket_note TEXT;
    v_room_sex text;
    reply_to TEXT;
    is_open_val BOOLEAN;
    is_editor BOOLEAN;
    v_product_deposit NUMERIC;
    v_total_deposit NUMERIC := 0;
    v_payment_method text;
    v_payment_instructions jsonb;
    v_provider_payment jsonb;
    v_payment_policy jsonb;
    v_discount jsonb;
    v_contribution jsonb;
    v_contribution_subtotal numeric;
BEGIN
    PERFORM public.lock_blueprint_scope_internal(ARRAY[(SELECT occasion FROM public.forms WHERE key=(input_data->>'form')::uuid)]);
    PERFORM public.check_occasion_writable((SELECT occasion FROM public.forms WHERE key=(input_data->>'form')::uuid));
    -- Wrap the entirelogic in a subtransaction block
    BEGIN
        PERFORM public.check_blueprint_selection_units_internal(ARRAY(SELECT (t->>'spot')::bigint FROM jsonb_array_elements(coalesce(input_data->'ticket','[]')) t WHERE t->>'spot' IS NOT NULL));
        -- Validate input_data and extract form key and email
        IF input_data IS NULL OR input_data->'form' IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1001, 'message', 'Missing form key in input data')::TEXT;
        END IF;

        IF input_data ?| ARRAY['order_symbol','orderSymbol','order_sequence','orderSequence']
            OR COALESCE(input_data->'data', '{}'::jsonb) ?| ARRAY['order_symbol','orderSymbol','order_sequence','orderSequence'] THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1001, 'message', 'Order symbol is server assigned')::TEXT;
        END IF;

        IF jsonb_typeof(input_data->'ticket') = 'array' AND
            jsonb_array_length(input_data->'ticket') > public.ticket_order_limit() THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1023,
                'message', 'Maximum number of tickets per order exceeded',
                'limit', public.ticket_order_limit())::TEXT;
        END IF;

        form_key := (input_data->>'form')::UUID;
        PERFORM public.payment_policy_fence_internal(oc.organization) FROM public.forms f
          JOIN public.occasions oc ON oc.id=f.occasion WHERE f.key=form_key;
        SELECT id, occasion, bank_account, deadline_duration_seconds, data, is_open, blueprint
        INTO form_id, occasion_id, bank_account_id, form_deadline_duration, form_data, is_open_val, form_blueprint
        FROM public.forms
        WHERE key = form_key FOR UPDATE;

        now:=clock_timestamp();
        IF occasion_id IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1003, 'message', 'Form is not linked to any occasion')::TEXT;
        END IF;


        -- The order payload captures the effective tone for its confirmation email.
        form_data := public.get_effective_form_data(form_id);

        is_editor := public.can_write_orders(occasion_id);

        -- Fetch organization, unit, and occasion title from the occasion
        SELECT organization, unit, title, features
        INTO organization_id, unit_id, occasion_title, occasion_features
        FROM public.occasions
        WHERE id = occasion_id;

        IF organization_id IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1005, 'message', 'No organization found for the occasion')::TEXT;
        END IF;

        IF unit_id IS NULL THEN RAISE EXCEPTION 'PAYMENT_POLICY_SCOPE_MISMATCH'; END IF;
        PERFORM public.resolve_payment_method_policy_internal(organization_id,unit_id);

        -- Never accept a buyer-supplied pricing snapshot.
        input_data:=input_data-'contribution';
        v_contribution:=public.form_contribution_internal(form_id,input_data->'fields');
        IF input_data ? 'fields' THEN
            DECLARE
                valid_fields JSONB := '[]'::JSONB;
                elem JSONB;
                field_key TEXT;
            BEGIN
                FOR elem IN SELECT * FROM jsonb_array_elements(input_data->'fields')
                LOOP
                    field_key := (SELECT key FROM jsonb_object_keys(elem) AS key);

                    IF field_key IS NULL THEN
                        CONTINUE;
                    END IF;

                    -- Validate the field against the form_fields table
                    SELECT ff.type INTO field_type
                    FROM public.form_fields ff
                    WHERE ff.id = field_key::BIGINT AND ff.form = form_id AND ff.is_hidden = false;

                    IF FOUND THEN
                        valid_fields := valid_fields || elem;

                        IF field_type IN ('email', 'name', 'surname', 'phone', 'note') THEN
                            input_data := jsonb_set(input_data, ARRAY[field_type], elem->field_key, true);
                        END IF;
                    END IF;
                END LOOP;

                input_data := jsonb_set(input_data, '{fields}', valid_fields);
            END;
        END IF;

        IF input_data->>'email' IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1002, 'message', 'Missing email in input data')::TEXT;
        END IF;

        input_data:=jsonb_set(input_data,'{ticket}',public.normalize_form_ticket_answers_internal(form_id,input_data->'ticket'));

        SELECT id,order_symbol,order_sequence INTO order_id,assigned_order_symbol,assigned_order_sequence
        FROM eshop.orders WHERE id=p_target_order AND form=form_id FOR UPDATE;
        IF order_id IS NULL OR EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE "order"=order_id AND (NOT p_offer OR product IS NOT NULL)) THEN
          RAISE EXCEPTION 'Invalid finalization target'; END IF;
        IF NOT p_offer AND (SELECT participant_capacity IS NOT NULL FROM public.forms WHERE id=form_id)
           AND jsonb_array_length(input_data->'ticket') >
           (public.get_form_capacity_snapshot_internal(form_id)->>'remainingPublic')::bigint THEN
          RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','FORM_CAPACITY_EXCEEDED',
            'capacity',public.get_form_capacity_snapshot_internal(form_id))::text; END IF;
        PERFORM public.lock_ticket_order_products_internal(order_id,input_data);
        SELECT coalesce(array_agg((t->>'spot')::bigint),'{}') INTO selected_spots
        FROM jsonb_array_elements(input_data->'ticket') t WHERE t->>'spot' IS NOT NULL;
        IF cardinality(selected_spots)<>(SELECT count(DISTINCT id) FROM unnest(selected_spots) id) THEN
          RAISE EXCEPTION '%',jsonb_build_object('code',1007,'message','Duplicate spot')::text; END IF;
        -- Admission locks product/inventory parents before any seat row. The
        -- occasion scope is acquired by every caller before form/order parents.
        PERFORM 1 FROM eshop.spots WHERE id=ANY(selected_spots) ORDER BY id FOR UPDATE;
        now:=clock_timestamp();
        IF NOT is_editor AND NOT p_offer THEN
            IF is_open_val IS NOT TRUE THEN
                 RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1021, 'message', 'Form is closed')::TEXT;
            END IF;

            -- Check for start_time and end_time constraints only if not editor
            IF COALESCE(form_data->'schedule'->>'start_time', form_data->>'start_time') IS NOT NULL THEN
                IF now < (COALESCE(form_data->'schedule'->>'start_time', form_data->>'start_time'))::TIMESTAMPTZ THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1019, 'message', 'Form is not yet open')::TEXT;
                END IF;
            END IF;

            IF COALESCE(form_data->'schedule'->>'end_time', form_data->>'end_time') IS NOT NULL THEN
                IF now > (COALESCE(form_data->'schedule'->>'end_time', form_data->>'end_time'))::TIMESTAMPTZ THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1020, 'message', 'Form is closed')::TEXT;
                END IF;
            END IF;
        END IF;

        UPDATE eshop.orders SET state='ordered' WHERE id=order_id;

        PERFORM public.validate_waitlist_answers_internal(form_id,input_data,input_data->'ticket',false);
        -- Identity is explicit: offers reuse the waiting ticket; checkout creates it.
        FOR ticket_data IN SELECT * FROM jsonb_array_elements(input_data->'ticket') LOOP
            SELECT value->>'note' INTO ticket_note FROM jsonb_array_elements(coalesce(ticket_data->'fields','[]'))
              WHERE value ? 'note' LIMIT 1;
            v_ticket_symbol := generate_ticket_symbol(organization_id, occasion_id);
            IF p_offer THEN
              ticket_id:=(ticket_data->>'ticketId')::bigint;
              UPDATE eshop.tickets t SET state='ordered',ticket_symbol=v_ticket_symbol,
                note=ticket_note,data=public.extract_ticket_answers_internal(form_id,ticket_data),updated_at=now
              WHERE t.id=ticket_id AND t.state='waitlisted' AND t.ticket_symbol IS NULL
                AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=t.id AND x."order"=order_id AND x.product IS NULL)
                AND EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots x WHERE x.ticket_id=t.id AND x.outcome='accepted');
              IF NOT FOUND THEN RAISE EXCEPTION 'Invalid waiting ticket finalization'; END IF;
              DELETE FROM eshop.order_product_ticket WHERE "order"=order_id AND ticket=ticket_id AND product IS NULL;
            ELSE
              IF ticket_data ? 'ticketId' THEN RAISE EXCEPTION 'Ticket identity is server assigned'; END IF;
              INSERT INTO eshop.tickets (state,occasion,ticket_symbol,note,data,created_at,updated_at)
              VALUES('ordered',occasion_id,v_ticket_symbol,ticket_note,public.extract_ticket_answers_internal(form_id,ticket_data),now,now) RETURNING id INTO ticket_id;
            END IF;
            result:=public.materialize_ticket_products_internal_v1(order_id,form_id,ticket_id,ticket_data,(input_data->>'secret')::uuid);
            IF EXISTS (
                SELECT 1 FROM eshop.order_product_ticket opt
                JOIN eshop.product_inventory_contexts pic ON pic.product = opt.product
                JOIN public.inventory_contexts c ON c.id = pic.inventory_context
                WHERE opt.ticket = ticket_id AND opt."order" = order_id
                  AND pic.quantity > 0 AND public.room_rules_apply_to_pool_internal(c.inventory_pool)
            ) THEN
                v_room_sex := public.room_ticket_answer_internal(form_id, ticket_data);
                IF v_room_sex IS NULL THEN
                    RAISE object_not_in_prerequisite_state USING MESSAGE = jsonb_build_object(
                        'code', 1017, 'errorCode', 'ROOM_SEX_REQUIRED')::text;
                END IF;
                INSERT INTO eshop.ticket_room_preferences(ticket, sex) VALUES (ticket_id, v_room_sex)
                ON CONFLICT (ticket) DO UPDATE SET sex = excluded.sex;
            END IF;
            -- An application can have no catalog items. Keep its person linked
            -- to the order for capacity, cancellation and order history.
            IF v_contribution IS NOT NULL AND result->'products'='[]'::jsonb THEN
              INSERT INTO eshop.order_product_ticket("order",ticket,product) VALUES(order_id,ticket_id,NULL);
            END IF;
            IF first_currency_code IS NULL THEN first_currency_code:=result->>'currency_code';
            ELSIF first_currency_code IS DISTINCT FROM result->>'currency_code'
              AND (v_contribution IS NULL OR result->>'currency_code' IS NOT NULL) THEN
              RAISE EXCEPTION '%',jsonb_build_object('code',1014,'message','Products in the order must have the same currency',
                'expected_currency',first_currency_code,'actual_currency',result->>'currency_code')::text;
            END IF;
            calculated_price:=calculated_price+(result->>'price')::numeric;
            v_total_deposit:=v_total_deposit+(result->>'deposit')::numeric;
            IF result->>'spot' IS NOT NULL THEN used_spots:=used_spots||jsonb_build_array((result->>'spot')::bigint); END IF;
            ticket_details:=ticket_details||jsonb_build_object('id',ticket_id,'ticket_symbol',v_ticket_symbol,
              'note',ticket_note,'products',result->'products');
        END LOOP;

        v_contribution_subtotal:=calculated_price;
        IF input_data ? 'discount' THEN
          v_discount:=public.apply_order_discount_internal(order_id,input_data,ticket_details);
          calculated_price:=(v_discount->>'price')::numeric;
          v_total_deposit:=(v_discount#>>'{discount,deposit}')::numeric;
          ticket_details:=v_discount->'tickets';
        END IF;

        IF v_contribution IS NOT NULL THEN
          first_currency_code:=coalesce(first_currency_code,'CZK');
          IF first_currency_code='CZK' AND mod((v_contribution->>'amount')::numeric,1)<>0 THEN
            RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','CONTRIBUTION_WHOLE_CZK',
              'fieldId',v_contribution->'fieldId','message','CZK contributions must be whole korunas')::text;
          END IF;
          PERFORM public.validate_contribution_selection_internal(v_contribution,v_contribution_subtotal,first_currency_code);
          v_contribution:=v_contribution||jsonb_build_object('currency',first_currency_code);
          calculated_price:=calculated_price+(v_contribution->>'amount')::numeric;
          input_data:=input_data||jsonb_build_object('contribution',v_contribution);
        END IF;

        -- Persist the same canonical placement snapshot in the order and its creation history.
        ticket_details := public.order_tickets_with_seating_internal(order_id, ticket_details);
        order_data := public.strip_payment_sources_internal(input_data) - ARRAY['ticket','discount','discount_command_id','form_revision'] || JSONB_BUILD_OBJECT('tickets', ticket_details);

        IF v_discount IS NOT NULL THEN order_data:=order_data||jsonb_build_object('discount',v_discount->'discount'); END IF;

        v_payment_method:=input_data->>'payment_method';
        IF v_payment_method IS NULL THEN
          IF calculated_price=0 THEN
            -- Released no-money registration rows retain their bank-shaped storage
            -- identity only. No bank service, account, reference or action is issued.
            v_payment_method:=CASE WHEN form_data#>'{payments,cashEnabled}'='true'::jsonb THEN 'cash' ELSE 'bank' END;
          ELSE
            selected_payment_options:=public.form_payment_availability_internal(form_id)->'available';
            IF jsonb_array_length(selected_payment_options)<>1 THEN RAISE EXCEPTION 'PAYMENT_METHOD_REQUIRED'; END IF;
            v_payment_method:=selected_payment_options->>0;
          END IF;
        END IF;
        IF NOT public.payment_method_registered_internal(v_payment_method) THEN RAISE EXCEPTION 'PAYMENT_METHOD_INVALID'; END IF;
        -- Selection exclusivity applies to free orders too; repricing must retain
        -- a method that the form actually offered. Online readiness and recipient
        -- changes remain owned by the provider's locked initialization below.
        IF coalesce(form_data#>'{payments,cashEnabled}'='true'::jsonb,false)
             IS DISTINCT FROM (v_payment_method='cash') THEN
          RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
        v_payment_policy:=public.resolve_form_payment_policy_internal(form_id,v_payment_method);
        PERFORM public.check_payment_client_capabilities_internal(v_payment_policy,v_payment_method,input_data->'client_capabilities');
        IF calculated_price>0 AND NOT public.payment_method_is_online_internal(v_payment_method)
          AND NOT (public.form_payment_availability_internal(form_id)->'available' ? v_payment_method) THEN
          RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
        IF v_payment_method='cash' THEN v_total_deposit:=0; END IF;
        IF calculated_price=0 THEN
          IF public.payment_method_is_online_internal(v_payment_method) THEN
            IF public.payment_provider_connection_internal(form_data->'payments',v_payment_method) IS NULL THEN RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
            -- A selected hosted method still needs no provider identity for a
            -- no-money registration. Reuse the bounded released storage shape.
            v_payment_method:='bank';
          END IF;
          bank_account_id:=NULL;
          INSERT INTO eshop.payment_info(amount,currency_code,created_at,payment_method) VALUES(0,first_currency_code,now,v_payment_method) RETURNING id INTO payment_info_id;
        ELSE
          v_provider_payment:=public.payment_provider_call_internal(v_payment_method,'initialize_payment',jsonb_build_object(
            'formId',form_id,'input',input_data,'amount',calculated_price,'currency',first_currency_code,'deposit',v_total_deposit,'createdAt',now));
          payment_info_id:=(v_provider_payment->>'paymentInfoId')::bigint;
          IF payment_info_id IS NULL OR NOT EXISTS(SELECT 1 FROM eshop.payment_info provider_payment
            WHERE provider_payment.id=payment_info_id AND provider_payment.payment_method=v_payment_method
              AND provider_payment.amount=calculated_price AND provider_payment.currency_code=first_currency_code) THEN
            RAISE EXCEPTION 'PAYMENT_PROVIDER_PREPARATION_INVALID'; END IF;
          bank_account_id:=NULL;
        END IF;

        -- The locked connector first validates its original recipient identity,
        -- preserving the released stale-recipient rejection. Full configuration
        -- validation still runs before the order/attempt commits; failure rolls
        -- back the local preparation and never dispatches a remote request.
        PERFORM public.validate_form_payment_configuration_internal(form_id);

        UPDATE eshop.payment_info SET data=coalesce(data,'{}')||jsonb_build_object('no_money_registration',calculated_price=0,'payment_policy',v_payment_policy-'durationSeconds') WHERE id=payment_info_id;
        PERFORM public.notification_center_prepared_invalidate_order(order_id);
        -- persist all of the non‐state fields
        UPDATE eshop.orders
        SET
          price         = calculated_price,
          currency_code = first_currency_code,
          payment_info  = payment_info_id,
          data          = order_data,
          updated_at    = now
        WHERE id = order_id;

        v_payment_instructions:=public.ensure_order_payment_instructions_internal(order_id);
        bank_account_id:=(v_payment_instructions->>'bank_account')::bigint;
        generated_variable_symbol:=(v_payment_instructions->>'variable_symbol')::bigint;
        generated_creditor_reference:=v_payment_instructions->>'creditor_reference';
        account_number:=v_payment_instructions->>'account_number';
        account_number_human_readable:=v_payment_instructions->>'account_number_human_readable';
        creditor_name:=v_payment_instructions->>'creditor_name';

        -- Apply inventory allocations. This will raise an overbooking error if spots are unavailable.
        PERFORM apply_allocations(order_id);

        -- Always mark as 'ordered' initially to satisfy state requirements
        IF calculated_price = 0 THEN
          PERFORM update_order_and_tickets_to_paid(order_id);
        ELSE
          UPDATE eshop.orders
          SET state      = 'ordered'
          WHERE id = order_id;

          IF public.payment_method_is_online_internal(v_payment_method) THEN
              v_provider_payment:=public.payment_provider_call_internal(v_payment_method,'create_attempt',jsonb_build_object('orderId',order_id));
              deadline:=(v_provider_payment->>'expiresAt')::timestamptz;
              IF deadline IS NULL THEN RAISE EXCEPTION 'PAYMENT_PROVIDER_DEADLINE_INVALID'; END IF;
          ELSIF v_payment_policy->>'mode'='custom' THEN
              deadline:=now+make_interval(secs=>(v_payment_policy->>'durationSeconds')::bigint);
              UPDATE eshop.payment_info SET deadline=checkout.deadline WHERE id=payment_info_id;
              -- New checkout keeps reminder admission inside its atomic capacity check.
              PERFORM public.queue_payment_reminders_for_payments_internal(occasion_id,ARRAY[payment_info_id],false);
          END IF;
        END IF;

        -- Check via Unified Helper if order is already paid (e.g. price is 0)
        PERFORM public.recalculate_order_payment_status(order_id);

        -- Queue deposit reminder if deposit exists and deadline is days-based (not "on site")
        IF v_total_deposit > 0 AND v_total_deposit < calculated_price
           AND input_data->>'payment_type' IS DISTINCT FROM 'full' AND v_payment_policy->>'mode'<>'none' THEN
            DECLARE
                v_occ_start_time TIMESTAMPTZ;
                v_deposit_deadline_days INT;
                v_deposit_deadline TEXT;
                v_deposit_deadline_ts TIMESTAMPTZ;
                v_deposit_feature JSONB;
            BEGIN
                -- Read occasion start_time
                SELECT start_time INTO v_occ_start_time
                FROM public.occasions WHERE id = occasion_id;

                -- Get deposit feature config from features JSONB
                SELECT elem INTO v_deposit_feature
                FROM jsonb_array_elements(occasion_features) elem
                WHERE elem->>'code' = 'deposit';

                v_deposit_deadline_days := (v_deposit_feature->>'deposit_deadline_days')::int;
                v_deposit_deadline := v_deposit_feature->>'deposit_deadline';

                -- Store deposit deadline on payment_info and queue reminder
                IF v_deposit_deadline IS DISTINCT FROM 'on_site' AND v_deposit_deadline_days IS NOT NULL THEN
                    v_deposit_deadline_ts := v_occ_start_time - make_interval(days => v_deposit_deadline_days);

                    -- Store the calculated deposit deadline on the payment_info record
                    UPDATE eshop.payment_info
                    SET deposit_deadline = v_deposit_deadline_ts
                    WHERE id = payment_info_id;

                    -- One queue boundary resolves form and occasion reminder settings.
                    PERFORM public.queue_payment_reminders_for_payments_internal(occasion_id,ARRAY[payment_info_id],false);
                END IF;
                -- Note: if deposit_deadline = 'on_site', deposit_deadline stays NULL → means "Na místě"
            END;
        END IF;

        -- Log the order to orders_history with details
        INSERT INTO eshop.orders_history (created_at, data, "order", state, price, currency_code)
        VALUES (
            now,
            JSONB_BUILD_OBJECT('input_data', jsonb_set(input_data-ARRAY['discount','discount_command_id'],'{ticket}',public.without_product_customization_internal(input_data->'ticket')), 'discount',v_discount->'discount', 'tickets', ticket_details,'payment_policy',v_payment_policy-'durationSeconds'),
            order_id,
            'ordered',
            calculated_price,
            first_currency_code
        );

        PERFORM public.capture_cancellation_contract_internal(order_id,now);

        UPDATE public.forms SET capacity_revision=capacity_revision+1 WHERE id=form_id;
        -- Get the reply-to email for the order
        reply_to := get_reply_to_email_for_order(order_id);

        -- Check features and auto-import users if enabled
        PERFORM public.process_occasion_auto_import(occasion_id);

        -- Prepare the success response JSON
        result := JSONB_BUILD_OBJECT(
            'code', 200,
            'payment',public.customer_order_payment_internal(order_id),
            'order', JSONB_BUILD_OBJECT(
                'id', order_id,
                'order_symbol', assigned_order_symbol,
                'data', order_data,
                'form', JSONB_BUILD_OBJECT(
                    'id', form_id,
                    'data', form_data
                ),
                'payment_info', JSONB_BUILD_OBJECT(
                    'id', payment_info_id,
                    'payment_method',v_payment_method,
                    'data',jsonb_build_object('payment_policy',v_payment_policy-'durationSeconds'),
                    'variable_symbol', generated_variable_symbol,
                    'creditor_reference', generated_creditor_reference,
                    'creditor_name', creditor_name,
                    'amount', calculated_price,
                    'deposit_amount', (SELECT deposit_amount FROM eshop.payment_info WHERE id = payment_info_id),
                    'deposit_deadline', (SELECT deposit_deadline FROM eshop.payment_info WHERE id = payment_info_id),
                    'deadline', deadline,
                    'account_number', account_number,
                    'account_number_human_readable', account_number_human_readable,
                    'currency_code', first_currency_code
                ),
                'occasion', JSONB_BUILD_OBJECT(
                    'id', occasion_id,
                    'organization', organization_id,
                    'unit', unit_id,
                    'title', occasion_title,
                    'features', occasion_features,
                    'data', (SELECT data FROM public.occasions WHERE id = occasion_id)
                ),
                'reply_to', reply_to
            )
        );

        IF v_discount IS NOT NULL THEN result:=result||jsonb_build_object('paymentPreparationPolicy','leased_keep_pending'); END IF;

    EXCEPTION WHEN SQLSTATE 'PT429' THEN
        -- Keep admission failures recognizable through checkout and waitlist
        -- receipts. This block has already rolled back payment and seat writes.
        GET STACKED DIAGNOSTICS admission_detail = PG_EXCEPTION_DETAIL;
        RAISE LOG 'checkout_admission_limited %', jsonb_build_object(
            'ruleKey',admission_detail::jsonb->'ruleKey',
            'retryAfterSeconds',admission_detail::jsonb->'retryAfterSeconds');
        result := jsonb_build_object('code',429,'errorCode','ABUSE_LIMIT_EXCEEDED',
            'message','Capacity is temporarily limited. Try again later.',
            'retryAfterSeconds',admission_detail::jsonb->'retryAfterSeconds',
            'needsPolicyChange',admission_detail::jsonb->'needsPolicyChange');
    WHEN OTHERS THEN
        IF SQLERRM='DISCOUNT_INVALID' THEN RETURN jsonb_build_object('code',400,'errorCode','DISCOUNT_INVALID'); END IF;
        -- In case of any error, the inner block is rolled back and we capture the error message.
        result := CASE
            WHEN SQLERRM = 'STRIPE_RECIPIENT_CHANGED' THEN
                JSONB_BUILD_OBJECT('code',409,'errorCode','STRIPE_RECIPIENT_CHANGED',
                    'message','The payment recipient changed. Review the current form.')
            WHEN left(SQLERRM, 1) = '{' THEN SQLERRM::JSONB
            ELSE JSONB_BUILD_OBJECT('code', 1013, 'message', SQLERRM)
        END;
    END;

    PERFORM public.notification_center_order_capacity_internal(order_id);
    RETURN result;
END;
$$;
