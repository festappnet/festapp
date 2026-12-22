-- Preserve ordinary claim results while expiring short-lived links before a blocked provider permit.

-- SOURCE: emails/delivery_projection.sql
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
