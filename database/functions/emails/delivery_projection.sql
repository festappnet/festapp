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
   -- During claim, only preempt short-lived links. Ordinary messages retain
   -- the single-row claim result, including a skipped expired reminder.
   AND CASE WHEN p_capacity_until IS NULL THEN
     expires_at<=statement_timestamp() OR (isfinite(target_time) AND target_time>=expires_at)
    ELSE workflow_state IN ('pending','retry_wait')
     AND expires_at<=greatest(statement_timestamp(),p_capacity_until)
     AND (message_kind='waitlist_offer' OR public.is_customer_change_email_internal(m)) END
  ORDER BY expires_at,id LIMIT p_limit FOR UPDATE SKIP LOCKED LOOP
  PERFORM public.expire_unsent_email_internal(expiring.id,
   greatest(CASE WHEN isfinite(expiring.target_time) THEN expiring.target_time END,
    CASE WHEN expiring.critical THEN p_capacity_until END),
   CASE WHEN expiring.critical AND p_capacity_until>=expiring.expires_at
    AND expiring.last_error IS DISTINCT FROM 'recipient_deferred' THEN 'capacity_deferred' ELSE expiring.last_error END);
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.expire_waiting_email_batch_internal(timestamptz,integer) FROM PUBLIC,anon,authenticated,service_role;
