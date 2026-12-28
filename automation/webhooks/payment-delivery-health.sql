-- Read with the approved database operator connection. Reports counts and
-- elapsed time only, including receipts the dispatcher has not leased yet.
WITH observed AS (
 SELECT statement_timestamp() AS checked_at
), routes AS (
 SELECT e.created_at,s.state,s.owner,s.expires_at,observed.checked_at
 FROM observed
 CROSS JOIN public.integration_webhook_events e
 CROSS JOIN LATERAL unnest(e.pending_recipients) recipient(id)
 JOIN public.integration_webhook_subscriptions s ON coalesce(s.route_key,s.id)=recipient.id
 WHERE e.event_type='net.festapp.order.payment_received.v1' AND e.body IS NOT NULL AND e.pending_recipients IS NOT NULL AND s.state<>'deleted'
), summary AS (
 SELECT count(*) FILTER(WHERE state='active' AND (owner='occasion' OR expires_at>checked_at)
          AND created_at>checked_at-interval '7 days') AS eligible_routes,
        min(created_at) FILTER(WHERE state='active' AND (owner='occasion' OR expires_at>checked_at)
          AND created_at>checked_at-interval '7 days') AS oldest_eligible_at,
        count(*) FILTER(WHERE state<>'active' AND (owner='occasion' OR expires_at>checked_at)
          AND created_at>checked_at-interval '7 days') AS inactive_routes,
        count(*) FILTER(WHERE created_at<=checked_at-interval '7 days') AS routes_awaiting_expiry_cleanup
 FROM routes
)
SELECT eligible_routes,extract(epoch FROM checked_at-oldest_eligible_at)::bigint AS oldest_eligible_receipt_seconds,
 inactive_routes,routes_awaiting_expiry_cleanup,
 (SELECT count(*) FROM public.integration_webhook_deliveries d
  JOIN public.integration_webhook_events e ON e.id=d.event
  WHERE e.event_type='net.festapp.order.payment_received.v1' AND d.error_category='expired' AND d.attempts=0 AND d.created_at>checked_at-interval '24 hours')
  AS expired_without_attempt_last_24h
FROM summary CROSS JOIN observed;
