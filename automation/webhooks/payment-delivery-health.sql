-- Read with the approved database operator connection. Reports counts and
-- elapsed time only, including receipts the dispatcher has not leased yet.
WITH observed AS (
 SELECT statement_timestamp() AS checked_at
), routes AS (
 SELECT e.event_type,e.created_at,s.state,s.owner,s.expires_at,observed.checked_at,
  CASE WHEN s.owner='occasion' AND e.event_type='net.festapp.order.created.v1' THEN e.occasion_body
       ELSE e.body END AS body
 FROM observed
 CROSS JOIN public.integration_webhook_events e
 CROSS JOIN LATERAL unnest(e.pending_recipients) recipient(id)
 JOIN public.integration_webhook_subscriptions s ON coalesce(s.route_key,s.id)=recipient.id
  AND s.organization=e.organization AND s.occasion=e.occasion AND (s.form IS NULL OR e.form=s.form)
  AND e.event_type=ANY(s.event_types)
 WHERE e.body IS NOT NULL AND e.pending_recipients IS NOT NULL AND s.state<>'deleted'
), summary AS (
 SELECT event_type,
        count(*) FILTER(WHERE body<>'' AND state='active' AND (owner='occasion' OR expires_at>checked_at)
          AND created_at>checked_at-interval '7 days') AS eligible_routes,
        min(created_at) FILTER(WHERE body<>'' AND state='active' AND (owner='occasion' OR expires_at>checked_at)
          AND created_at>checked_at-interval '7 days') AS oldest_eligible_at,
        count(*) FILTER(WHERE state<>'active' AND (owner='occasion' OR expires_at>checked_at)) AS inactive_routes,
        count(*) FILTER(WHERE created_at<=checked_at-interval '7 days') AS routes_awaiting_expiry_cleanup
 FROM routes GROUP BY event_type
), outcomes AS (
 SELECT e.event_type,
        count(*) FILTER(WHERE d.error_category='expired') AS expired,
        count(*) FILTER(WHERE d.error_category='payload_too_large') AS oversized
 FROM observed CROSS JOIN public.integration_webhook_deliveries d
 JOIN public.integration_webhook_events e ON e.id=d.event
 WHERE d.attempts=0 AND d.error_category IN ('expired','payload_too_large') AND d.created_at>checked_at-interval '24 hours'
 GROUP BY e.event_type
)
SELECT coalesce(p.eligible_routes,0) AS eligible_routes,
 extract(epoch FROM checked_at-p.oldest_eligible_at)::bigint AS oldest_eligible_receipt_seconds,
 coalesce(p.inactive_routes,0) AS inactive_routes,
 coalesce(p.routes_awaiting_expiry_cleanup,0) AS routes_awaiting_expiry_cleanup,
 coalesce(p_out.expired,0) AS expired_without_attempt_last_24h,
 coalesce(o.eligible_routes,0) AS order_created_eligible_routes,
 extract(epoch FROM checked_at-o.oldest_eligible_at)::bigint AS order_created_oldest_eligible_receipt_seconds,
 coalesce(o.inactive_routes,0) AS order_created_inactive_routes,
 coalesce(o.routes_awaiting_expiry_cleanup,0) AS order_created_routes_awaiting_expiry_cleanup,
 coalesce(o_out.expired,0) AS order_created_expired_without_attempt_last_24h,
 coalesce(o_out.oversized,0) AS order_created_payload_too_large_last_24h
FROM observed
LEFT JOIN summary p ON p.event_type='net.festapp.order.payment_received.v1'
LEFT JOIN outcomes p_out ON p_out.event_type='net.festapp.order.payment_received.v1'
LEFT JOIN summary o ON o.event_type='net.festapp.order.created.v1'
LEFT JOIN outcomes o_out ON o_out.event_type='net.festapp.order.created.v1';
