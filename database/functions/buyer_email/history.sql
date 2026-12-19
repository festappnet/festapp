ALTER TABLE public.buyer_email_batches ADD COLUMN sent_snapshot jsonb;

-- Only called with a scoped batch, or by queue maintenance before it scrubs the payload.
CREATE OR REPLACE FUNCTION public.buyer_email_sent_snapshot_internal(b public.buyer_email_batches)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('content',m.prepared,'bannerUrl',b.render_context->>'bannerUrl')
 FROM public.email_messages m
 WHERE m.buyer_email_batch_id=b.id AND m.message_kind='buyer_notice'
  AND m.organization=b.organization AND m.unit=b.unit_id AND m.occasion=b.occasion
  AND m.prepared IS NOT NULL AND m.accepted_at IS NOT NULL
 ORDER BY m.accepted_at,m.message_id LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.buyer_email_sent_snapshot_internal(public.buyer_email_batches) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.buyer_email_detail_internal(b public.buyer_email_batches)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.buyer_email_summary_internal(b)||jsonb_build_object(
  'snapshot',CASE WHEN b.expires_at>=now()-interval '30 days'
   THEN coalesce(b.sent_snapshot,public.buyer_email_sent_snapshot_internal(b)) END,
  'recipients',CASE WHEN b.expires_at>=now()-interval '30 days' THEN (
   SELECT coalesce(jsonb_agg(jsonb_build_object(
    'address',m.recipient,'state',delivery.state,
    'stateAt',coalesce(public.email_reporting_state_at_internal(m,delivery.state),provider_event.at)
   ) ORDER BY lower(m.recipient),m.message_id),'[]')
   FROM public.email_messages m
   CROSS JOIN LATERAL (SELECT public.email_reporting_state(m) state) delivery
   LEFT JOIN LATERAL (
    SELECT max(e.provider_time) at FROM public.email_delivery_events e
    WHERE e.message_id=m.message_id AND e.event_type=delivery.state
   ) provider_event ON delivery.state IN ('delay','reject','rendering_failure')
   WHERE m.buyer_email_batch_id=b.id AND m.message_kind='buyer_notice'
    AND m.organization=b.organization AND m.unit=b.unit_id AND m.occasion=b.occasion
    AND m.recipient IS NOT NULL
  ) ELSE '[]'::jsonb END);
$$;
REVOKE ALL ON FUNCTION public.buyer_email_detail_internal(public.buyer_email_batches) FROM PUBLIC,anon,authenticated,service_role;
