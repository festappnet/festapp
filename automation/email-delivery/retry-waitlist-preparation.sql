-- Operator recovery for one previously unsubmitted offer after its repair is live.
-- Invoke with psql -X -v ON_ERROR_STOP=1 and the four scoped numeric IDs below.
BEGIN;
SELECT set_config('festapp.retry_waitlist_message', :'message_id', true) AS retry_message,
       set_config('festapp.retry_waitlist_org', :'organization_id', true) AS retry_org,
       set_config('festapp.retry_waitlist_occasion', :'occasion_id', true) AS retry_occasion,
       set_config('festapp.retry_waitlist_order', :'order_id', true) AS retry_order
\gset
DO $recovery$
DECLARE
    message public.email_messages;
BEGIN
    SELECT m.* INTO message
    FROM public.email_messages m
    WHERE m.id = current_setting('festapp.retry_waitlist_message')::bigint
      AND m.organization = current_setting('festapp.retry_waitlist_org')::bigint
      AND m.occasion = current_setting('festapp.retry_waitlist_occasion')::bigint
      AND m.order_id = current_setting('festapp.retry_waitlist_order')::bigint
    FOR UPDATE;

    IF NOT FOUND
       OR message.message_kind <> 'waitlist_offer'
       OR message.workflow_state <> 'dead'
       OR message.last_error IS DISTINCT FROM 'preparation_failed'
       OR message.lease_until IS NOT NULL
       OR message.provider_message_id IS NOT NULL
       OR message.accepted_at IS NOT NULL
       OR message.delivered_at IS NOT NULL
       OR message.prepared IS NOT NULL
       OR message.expires_at IS NULL
       OR message.expires_at <= clock_timestamp()
       OR jsonb_typeof(message.data->'waitlistEnvelope') IS DISTINCT FROM 'object'
       OR public.email_intent_valid(message) IS DISTINCT FROM true
       OR message.attempt_count < 1
       OR message.attempt_count <> (
           SELECT count(*) FROM public.email_attempts a WHERE a.message_id = message.message_id
       )
       OR EXISTS (
           SELECT 1 FROM public.email_attempts a
           WHERE a.message_id = message.message_id
             AND (a.state <> 'not_accepted'
                  OR a.error_code IS DISTINCT FROM 'preparation_failed'
                  OR a.began_at IS NOT NULL
                  OR a.provider_message_id IS NOT NULL)
       )
       OR EXISTS (
           SELECT 1 FROM public.email_delivery_events e WHERE e.message_id = message.message_id
       ) THEN
        RAISE EXCEPTION 'waitlist_offer_preparation_retry_ineligible';
    END IF;

    -- Keep attempt_count and prior attempts. Another preparation failure stays terminal.
    UPDATE public.email_messages
    SET workflow_state = 'retry_wait', target_time = clock_timestamp(), lease_token = NULL
    WHERE id = message.id;
    RAISE NOTICE 'Rearmed waitlist offer queue row %', message.id;
END
$recovery$;
SELECT public.wake_email_worker();
COMMIT;
