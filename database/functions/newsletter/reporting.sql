CREATE OR REPLACE FUNCTION public.newsletter_recipient_state_internal(
 c public.newsletter_campaigns,r public.newsletter_recipients,m public.email_messages
) RETURNS text LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT CASE WHEN r.message_id IS NOT NULL THEN coalesce(public.email_reporting_state(m),'unavailable')
  WHEN r.skipped_at IS NOT NULL THEN 'skipped' WHEN c.state='stopped' THEN 'cancelled'
  ELSE 'waiting' END;
$$;
REVOKE ALL ON FUNCTION public.newsletter_recipient_state_internal(public.newsletter_campaigns,public.newsletter_recipients,public.email_messages)
 FROM PUBLIC,anon,authenticated,service_role;

-- Called only after newsletter_command checks the actor and campaign scope.
CREATE OR REPLACE FUNCTION public.newsletter_delivery_page_internal(
 c public.newsletter_campaigns,p_identity jsonb,p_input jsonb
) RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE v_after uuid:=(p_input->>'afterId')::uuid;
 v_limit integer:=coalesce((p_input->>'limit')::int,50);
 v_search text:=lower(btrim(coalesce(p_input->>'search','')));
 v_state text:=nullif(p_input->>'state','');
 v_result jsonb;
BEGIN
 IF v_limit NOT BETWEEN 1 AND 100 OR length(v_search)>254 OR length(v_state)>40 THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
 END IF;
 IF c.state='draft' THEN RETURN jsonb_build_object('rows','[]'::jsonb,'next',NULL); END IF;
 WITH matching AS MATERIALIZED (
  SELECT r.id,m.message_id,'newsletter'::text message_kind,recipient.address recipient,
   r.order_id,ord.order_symbol,
   coalesce(provider_event.at,m.complained_at,m.bounced_at,m.clicked_at,m.opened_at,m.delivered_at,m.accepted_at,r.skipped_at,m.created_at,c.queued_at) created_at,
   CASE delivery.state
    WHEN 'skipped' THEN r.skipped_at
    WHEN 'reject' THEN provider_event.at
    WHEN 'rendering_failure' THEN provider_event.at
    WHEN 'delay' THEN provider_event.at
    ELSE public.email_reporting_state_at_internal(m,delivery.state)
   END state_at,
   m.accepted_at,m.delivered_at,m.opened_at,m.clicked_at,m.bounced_at,m.complained_at,
   coalesce(m.tracking_policy,'disabled') tracking_policy,delivery.state
  FROM public.newsletter_recipients r
  LEFT JOIN public.email_messages m ON m.message_id=r.message_id
   AND m.message_kind='newsletter' AND m.organization=c.organization AND m.occasion IS NOT DISTINCT FROM c.occasion AND m.unit=c.unit_id
  LEFT JOIN eshop.orders ord ON ord.id=r.order_id AND ord.form=ANY(c.form_ids)
   AND EXISTS(SELECT FROM public.occasions source WHERE source.id=ord.occasion
    AND source.unit=c.unit_id AND source.organization=c.organization)
  LEFT JOIN LATERAL (
   SELECT contact.email FROM public.newsletter_frozen_contact_internal(c,p_identity,r.order_id,r.external_id) contact
   WHERE r.message_id IS NULL AND r.skipped_at IS NULL AND p_identity IS NOT NULL
    AND contact.email_digest=r.email_digest
   LIMIT 1
  ) frozen ON true
  CROSS JOIN LATERAL (SELECT coalesce(m.recipient,frozen.email) address) recipient
  CROSS JOIN LATERAL (SELECT public.newsletter_recipient_state_internal(c,r,m) state) delivery
  LEFT JOIN LATERAL (
   SELECT max(e.provider_time) at FROM public.email_delivery_events e
   WHERE e.message_id=m.message_id AND e.event_type=delivery.state
  ) provider_event ON true
  WHERE r.campaign_id=c.id AND NOT r.test AND (v_after IS NULL OR r.id>v_after)
   AND (v_state IS NULL OR delivery.state=v_state OR (v_state='open' AND m.opened_at IS NOT NULL)
    OR (v_state='click' AND m.clicked_at IS NOT NULL)
    OR (v_state='confirmed' AND m.delivered_at IS NOT NULL))
   AND (v_search='' OR position(v_search in lower(recipient.address))>0)
  ORDER BY r.id LIMIT (v_limit+1)
 ), page AS (SELECT * FROM matching ORDER BY id LIMIT v_limit)
 SELECT jsonb_build_object('rows',coalesce(jsonb_agg(page ORDER BY id),'[]'::jsonb),
  'next',CASE WHEN (SELECT count(*) FROM matching)>v_limit THEN (SELECT id FROM page ORDER BY id DESC LIMIT 1) END)
 INTO v_result FROM page;
 RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION public.newsletter_delivery_page_internal(public.newsletter_campaigns,jsonb,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_delivery_detail_internal(c public.newsletter_campaigns,p_recipient uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE r public.newsletter_recipients; m public.email_messages;
BEGIN
 SELECT * INTO r FROM public.newsletter_recipients WHERE id=p_recipient AND campaign_id=c.id AND NOT test;
 IF NOT FOUND OR c.state='draft' THEN RAISE SQLSTATE 'PT404' USING MESSAGE='newsletter_recipient_missing'; END IF;
 SELECT * INTO m FROM public.email_messages WHERE message_id=r.message_id AND message_kind='newsletter'
  AND organization=c.organization AND occasion IS NOT DISTINCT FROM c.occasion AND unit=c.unit_id;
 IF m.message_id IS NOT NULL THEN RETURN public.email_delivery_detail_internal(m); END IF;
 RETURN jsonb_build_object('message',jsonb_build_object('state',public.newsletter_recipient_state_internal(c,r,m),
  'tracking_policy','disabled'),'attempts','[]'::jsonb,'events','[]'::jsonb);
END $$;
REVOKE ALL ON FUNCTION public.newsletter_delivery_detail_internal(public.newsletter_campaigns,uuid)
 FROM PUBLIC,anon,authenticated,service_role;
