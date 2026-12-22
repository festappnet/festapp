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
