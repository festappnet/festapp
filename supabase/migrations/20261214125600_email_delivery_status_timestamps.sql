-- Show timestamps from the event that produced the displayed email status.

-- SOURCE: emails/email_reporting.sql
CREATE OR REPLACE FUNCTION public.email_reporting_state_at_internal(m public.email_messages,p_state text)
RETURNS timestamptz LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT CASE p_state WHEN 'accepted' THEN m.accepted_at WHEN 'delivery' THEN m.delivered_at
  WHEN 'open' THEN m.opened_at WHEN 'click' THEN m.clicked_at
  WHEN 'bounce' THEN m.bounced_at WHEN 'complaint' THEN m.complained_at END;
$$;
CREATE OR REPLACE FUNCTION public.get_order_email_summaries(p_occasion bigint,p_orders bigint[]) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_summary jsonb;
BEGIN
 IF NOT coalesce(public.can_read_orders(p_occasion),false) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF EXISTS(SELECT 1 FROM eshop.orders WHERE id=ANY(p_orders) AND occasion<>p_occasion) THEN RAISE EXCEPTION 'email_scope_mismatch'; END IF;
 WITH selected_orders AS MATERIALIZED (
  SELECT o.id FROM eshop.orders o WHERE o.id=ANY(p_orders) AND o.occasion=p_occasion
 ), messages AS MATERIALIZED (
  SELECT m.*,s.reporting_state,public.email_reporting_state_at_internal(m,s.reporting_state) state_at
  FROM public.email_messages m CROSS JOIN LATERAL (SELECT public.email_reporting_state(m) reporting_state) s
  WHERE m.order_id=ANY(p_orders) AND m.occasion=p_occasion AND m.workflow_state NOT IN ('cancelled','expired')
 ), current_issues AS MATERIALIZED (
  SELECT b.order_id,b.issues FROM public.order_email_current_issues_bulk(p_orders) b
 ), ranked AS MATERIALIZED (
  SELECT m.*,i.issues,CASE WHEN m.reporting_state IN ('complaint','bounce','reject','rendering_failure','unknown','dead','suppressed','retry_wait','post_action_failed')
   AND EXISTS(SELECT 1 FROM jsonb_array_elements(i.issues) issue WHERE issue->>'message_id'=m.message_id::text) THEN 0
   WHEN m.workflow_state IN ('pending','preparing','sending','blocked') AND m.target_time<=now() THEN 1
   WHEN m.workflow_state='accepted' AND m.reporting_state NOT IN ('complaint','bounce','reject','rendering_failure') THEN 2 ELSE 3 END rank
  FROM messages m JOIN current_issues i USING(order_id)
 ), histories AS MATERIALIZED (
  SELECT n.order_id,count(*) FILTER(WHERE n.rank=0) attention_count,
   jsonb_agg(jsonb_build_object('kind',n.message_kind,'state',n.reporting_state,'at',n.state_at) ORDER BY n.created_at DESC) messages
  FROM ranked n GROUP BY n.order_id
 ), latest AS (
  SELECT DISTINCT ON (r.order_id) * FROM ranked r ORDER BY r.order_id,r.rank,r.created_at DESC,r.id DESC
 )
 SELECT coalesce(jsonb_object_agg(o.id,CASE WHEN r.order_id IS NULL
  THEN jsonb_build_object('state','unavailable','messages','[]'::jsonb,'current_issues',i.issues,'loaded_at',now())
  ELSE jsonb_build_object('state',r.reporting_state,'kind',r.message_kind,'recipient',r.recipient,'message_id',r.message_id,
   'at',r.state_at,'current_issues',i.issues,
   'scheduled_at',r.target_time,'attention_count',h.attention_count,'loaded_at',now(),'messages',h.messages) END),'{}')
 INTO v_summary FROM selected_orders o JOIN current_issues i ON i.order_id=o.id
 LEFT JOIN latest r ON r.order_id=o.id LEFT JOIN histories h ON h.order_id=o.id;
 RETURN v_summary;
END $$;
CREATE OR REPLACE FUNCTION public.email_delivery_detail_internal(m public.email_messages) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('message',jsonb_build_object('id',m.message_id,'kind',m.message_kind,'recipient',m.recipient,'created_at',m.created_at,'state',public.email_reporting_state(m),'tracking_policy',m.tracking_policy,'opened_at',m.opened_at,'clicked_at',m.clicked_at,'post_action',m.post_action_state,'last_error',m.last_error,'provider_id',m.provider_message_id,'requested_by',m.data->>'requested_by'),
 'attempts',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',attempt_id,'state',state,'at',
  CASE state WHEN 'preparing' THEN created_at WHEN 'sending' THEN began_at ELSE finished_at END,
  'error',error_code,'provider_id',provider_message_id) ORDER BY created_at),'[]') FROM public.email_attempts WHERE message_id=m.message_id),
 'events',(SELECT coalesce(jsonb_agg(jsonb_build_object('type',event_type,'at',provider_time) ORDER BY provider_time),'[]') FROM (SELECT event_type,provider_time FROM public.email_delivery_events WHERE message_id=m.message_id ORDER BY provider_time DESC LIMIT 100) e));
$$;
REVOKE ALL ON FUNCTION public.email_reporting_state_at_internal(public.email_messages,text) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: newsletter/reporting.sql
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
    OR (v_state='click' AND m.clicked_at IS NOT NULL))
   AND (v_search='' OR position(v_search in lower(recipient.address))>0)
  ORDER BY r.id LIMIT (v_limit+1)
 ), page AS (SELECT * FROM matching ORDER BY id LIMIT v_limit)
 SELECT jsonb_build_object('rows',coalesce(jsonb_agg(page ORDER BY id),'[]'::jsonb),
  'next',CASE WHEN (SELECT count(*) FROM matching)>v_limit THEN (SELECT id FROM page ORDER BY id DESC LIMIT 1) END)
 INTO v_result FROM page;
 RETURN v_result;
END $$;
