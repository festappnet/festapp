CREATE OR REPLACE FUNCTION public.get_email_occasion_context(p_occasion bigint) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN (SELECT jsonb_build_object('organization',organization,'unit',unit) FROM public.occasions WHERE id=p_occasion);
END $$;
REVOKE ALL ON FUNCTION public.get_email_occasion_context(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_email_occasion_context(bigint) TO service_role;

CREATE OR REPLACE FUNCTION public.email_reporting_state(m public.email_messages) RETURNS text LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT CASE WHEN m.complained_at IS NOT NULL THEN 'complaint' WHEN m.bounced_at IS NOT NULL THEN 'bounce'
 WHEN m.last_error='post_action_failed' THEN 'post_action_failed' WHEN m.provider_failure IN ('reject','rendering_failure') THEN m.provider_failure
 WHEN m.workflow_state IN ('unknown','dead','suppressed','retry_wait') THEN m.workflow_state
 WHEN m.clicked_at IS NOT NULL THEN 'click' WHEN m.opened_at IS NOT NULL THEN 'open' WHEN m.delivered_at IS NOT NULL THEN 'delivery'
 WHEN m.provider_failure='delay' THEN 'delay' ELSE m.workflow_state END;
$$;
REVOKE ALL ON FUNCTION public.email_reporting_state(public.email_messages) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.email_reporting_state(public.email_messages) TO service_role;

CREATE OR REPLACE FUNCTION public.email_reporting_state_at_internal(m public.email_messages,p_state text)
RETURNS timestamptz LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT CASE p_state WHEN 'accepted' THEN m.accepted_at WHEN 'delivery' THEN m.delivered_at
  WHEN 'open' THEN m.opened_at WHEN 'click' THEN m.clicked_at
  WHEN 'bounce' THEN m.bounced_at WHEN 'complaint' THEN m.complained_at END;
$$;
REVOKE ALL ON FUNCTION public.email_reporting_state_at_internal(public.email_messages,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.email_reporting_state_at_internal(public.email_messages,text) TO service_role;

-- Current issues are explicit provenance chains, independent of historical counts.
-- This invoker helper is only reachable through authorized reporting functions.
-- Batched provenance chains retain order and message-kind boundaries. Events
-- are aggregated once, including failures needed to judge superseding delivery.
CREATE OR REPLACE FUNCTION public.order_email_current_issues_bulk(p_orders bigint[])
RETURNS TABLE(order_id bigint,issues jsonb)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 RETURN QUERY

 WITH RECURSIVE selected_orders AS MATERIALIZED (
  SELECT o.* FROM eshop.orders o WHERE o.id=ANY(p_orders) AND o.state<>'storno'
 ), scoped_messages AS MATERIALIZED (
  SELECT m.* FROM public.email_messages m JOIN selected_orders o ON o.id=m.order_id AND o.occasion=m.occasion
  JOIN public.occasions oc ON oc.id=o.occasion AND oc.organization=m.organization
 ), event_times AS MATERIALIZED (
  SELECT e.message_id,max(e.provider_time) FILTER(WHERE e.event_type='bounce') bounce,
   max(e.provider_time) FILTER(WHERE e.event_type='delivery') delivery,
   max(e.provider_time) FILTER(WHERE e.event_type IN ('bounce','complaint','reject','rendering_failure')) failure
  FROM public.email_delivery_events e JOIN scoped_messages m ON m.message_id=e.message_id GROUP BY e.message_id
 ), messages AS MATERIALIZED (
  SELECT m.*,public.is_customer_change_email_internal(m::public.email_messages) customer_change,
  CASE WHEN public.is_customer_change_email_internal(m::public.email_messages)
   THEN public.email_delivery_projection_internal(m::public.email_messages) END projection,
  CASE WHEN m.complained_at IS NULL AND m.last_error IS DISTINCT FROM 'post_action_failed'
   AND coalesce(m.provider_failure,'') NOT IN ('reject','rendering_failure')
   AND greatest(m.bounced_at,events.bounce) IS NOT NULL
   AND greatest(m.delivered_at,events.delivery)>greatest(m.bounced_at,events.bounce)
   THEN 'delivery' ELSE public.email_reporting_state(m::public.email_messages) END rs,events.failure FROM scoped_messages m
  LEFT JOIN event_times events ON events.message_id=m.message_id),
 -- Unrepaired messages are their own leaves. Follow actual repair links
 -- only, carrying the root identity and the current leaf's reporting fields.
 -- Choose the deepest branch before filtering by its accumulated issue flag.
 nodes AS MATERIALIZED (
  SELECT m.order_id,m.message_id,CASE WHEN m.customer_change
    THEN 'customer_order_change' ELSE m.message_kind END message_kind,
   m.projection,
   m.data->>'repair_source_message_id' parent_id,
   m.recipient,m.rs,m.last_error,m.workflow_state,m.delivered_at,m.source_version,m.data->>'repair_payment_fingerprint' fingerprint,m.created_at,m.bounced_at,m.complained_at,m.failure,
   (m.customer_change AND
    (m.rs='expired' OR m.last_error IN ('recipient_deferred','capacity_deferred')))
    OR m.rs IN ('bounce','complaint','reject','rendering_failure','dead','suppressed','unknown','retry_wait','delay','blocked','sending','post_action_failed')
    OR (m.message_kind IN ('order_confirmation','order_tickets') AND m.workflow_state IN ('pending','preparing') AND m.target_time<=now()) problem,
   bool_or(m.data->>'repair_source_message_id' IS NOT NULL) OVER (PARTITION BY m.order_id,m.message_kind) has_repairs
  FROM messages m
 ), repairs AS MATERIALIZED (
  SELECT n.* FROM nodes n WHERE n.parent_id IS NOT NULL
 ), chain AS (
  SELECT n.order_id,n.message_id root,n.message_id leaf,ARRAY[n.message_id] path,n.message_kind,n.recipient original_recipient,n.problem,
   n.recipient,n.rs,n.last_error,n.workflow_state,n.delivered_at,n.source_version,n.fingerprint,n.created_at,n.bounced_at,n.complained_at,n.failure,n.projection
  FROM nodes n WHERE (n.problem OR n.has_repairs) AND (n.parent_id IS NULL OR NOT EXISTS(
   SELECT 1 FROM nodes parent WHERE parent.message_id::text=n.parent_id AND parent.message_kind=n.message_kind AND parent.order_id=n.order_id))
  UNION ALL
  SELECT c.order_id,c.root,m.message_id,c.path||m.message_id,c.message_kind,c.original_recipient,c.problem OR m.problem,
   m.recipient,m.rs,m.last_error,m.workflow_state,m.delivered_at,m.source_version,m.fingerprint,m.created_at,m.bounced_at,m.complained_at,m.failure,m.projection
  FROM chain c JOIN repairs m ON m.parent_id=c.leaf::text AND m.message_kind=c.message_kind AND m.order_id=c.order_id
  WHERE NOT m.message_id=ANY(c.path)),
 delivered_tickets AS MATERIALIZED (
  SELECT m.order_id,m.recipient,m.source_version,m.data->>'repair_payment_fingerprint' fingerprint,m.delivered_at FROM messages m
  WHERE m.message_kind='order_tickets' AND m.rs IN ('delivery','open','click') AND m.delivered_at IS NOT NULL
 ),
 leaves AS (SELECT DISTINCT ON (c.order_id,c.root) * FROM chain c ORDER BY c.order_id,c.root,cardinality(c.path) DESC,c.leaf),
 issues AS (
  SELECT c.order_id,c.root source_message_id,c.leaf message_id,c.message_kind kind,c.original_recipient,
   c.recipient,c.rs state,c.projection delivery,
   coalesce(c.last_error,CASE WHEN c.workflow_state IN ('pending','preparing','blocked') THEN
    (SELECT CASE WHEN paused THEN 'queue_paused' WHEN daily_quota<=provider_sent_24h THEN 'queue_limit' END FROM public.email_capacity) END) reason,
   (SELECT reason FROM public.email_suppressions WHERE recipient=lower(c.recipient)) suppression_reason,
   CASE WHEN o.state='storno' THEN 'cancelled'
    WHEN c.rs IN ('delivery','open','click') AND c.delivered_at IS NOT NULL
     AND (c.recipient IS DISTINCT FROM o.data->>'email' OR c.source_version IS DISTINCT FROM o.email_payment_version
      OR (c.fingerprint IS NOT NULL AND c.fingerprint IS DISTINCT FROM public.order_email_payment_fingerprint(o.id))) THEN 'stale_delivery'
    WHEN c.leaf<>c.root AND c.rs IN ('pending','preparing','accepted','open','click','sending','blocked') THEN 'waiting_repair'
    ELSE c.rs END resolution,
   (c.message_kind<>public.order_checkout_email_kind_internal(o.id)) obsolete
  FROM leaves c
  JOIN eshop.orders o ON o.id=c.order_id
  WHERE c.problem
   -- Current ticket delivery resolves an obsolete confirmation or a ticket
   -- recipient failure on a previous address, including an independent resend.
   AND NOT (o.state IN ('paid','sent')
    AND (c.message_kind='order_confirmation'
     OR (c.message_kind='order_tickets'
      AND lower(btrim(c.recipient))<>lower(btrim(o.data->>'email'))
      AND (c.rs='bounce' OR (c.rs='suppressed' AND EXISTS(
       SELECT 1 FROM public.email_suppressions s WHERE s.recipient=lower(c.recipient) AND s.reason='hard_bounce')))))
    AND EXISTS(SELECT 1 FROM delivered_tickets tickets WHERE tickets.order_id=c.order_id
     AND tickets.recipient=o.data->>'email' AND tickets.source_version=o.email_payment_version
     AND (tickets.fingerprint IS NULL
      OR tickets.fingerprint=public.order_email_payment_fingerprint(o.id))
     AND tickets.delivered_at>greatest(c.created_at,c.bounced_at,c.complained_at,
      c.failure)))
   AND NOT (c.delivered_at IS NOT NULL AND c.rs IN ('delivery','open','click')
    AND c.recipient=o.data->>'email' AND c.source_version=o.email_payment_version
    AND (c.fingerprint IS NULL OR c.fingerprint=public.order_email_payment_fingerprint(o.id))))
 SELECT o.id::bigint,coalesce(jsonb_agg((to_jsonb(i)-'order_id'-'delivery')||
  CASE WHEN i.delivery IS NOT NULL THEN jsonb_build_object('delivery',i.delivery) ELSE '{}'::jsonb END
  ORDER BY i.source_message_id)
  FILTER(WHERE i.source_message_id IS NOT NULL),'[]'::jsonb)
 FROM eshop.orders o LEFT JOIN issues i ON i.order_id=o.id WHERE o.id=ANY(p_orders) GROUP BY o.id;

END;
$$;
REVOKE ALL ON FUNCTION public.order_email_current_issues_bulk(bigint[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.order_email_current_issues_bulk(bigint[]) TO service_role;

CREATE OR REPLACE FUNCTION public.order_email_current_issues(p_order bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 RETURN coalesce((SELECT b.issues FROM public.order_email_current_issues_bulk(ARRAY[p_order]) b),'[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION public.order_email_current_issues(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.order_email_current_issues(bigint) TO service_role;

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
  WHERE m.order_id=ANY(p_orders) AND m.occasion=p_occasion AND (m.workflow_state NOT IN ('cancelled','expired') OR
   (m.workflow_state='expired' AND public.is_customer_change_email_internal(m)))
 ), current_issues AS MATERIALIZED (
  SELECT b.order_id,b.issues FROM public.order_email_current_issues_bulk(p_orders) b
 ), ranked AS MATERIALIZED (
  SELECT m.*,i.issues,CASE WHEN m.reporting_state IN ('complaint','bounce','reject','rendering_failure','unknown','dead','suppressed','retry_wait','post_action_failed','expired')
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
REVOKE ALL ON FUNCTION public.get_order_email_summaries(bigint,bigint[]) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_order_email_summaries(bigint,bigint[]) TO authenticated,service_role;
CREATE OR REPLACE FUNCTION public.get_order_email_summary(p_order bigint) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_occ bigint; v_org bigint; result jsonb;
BEGIN
 SELECT o.occasion,oc.organization INTO v_occ,v_org FROM eshop.orders o
 JOIN public.occasions oc ON oc.id=o.occasion WHERE o.id=p_order;
 IF v_occ IS NULL THEN RAISE EXCEPTION 'order_not_found'; END IF;
 result:=public.get_order_email_summaries(v_occ,ARRAY[p_order])->p_order::text;
 IF public.email_report_allowed(v_org,v_occ) IS DISTINCT FROM true THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN result||jsonb_build_object('unenqueued_changes',(
  SELECT coalesce(jsonb_agg(to_jsonb(d) ORDER BY created_at DESC),'[]') FROM (
   SELECT operation,created_at,reason,retry_at FROM eshop.customer_order_change_delivery_results
   WHERE order_id=p_order AND occasion=v_occ AND organization=v_org AND message_id IS NULL
    AND created_at>statement_timestamp()-interval '30 days' AND reason NOT IN ('processing','queued')
   ORDER BY created_at DESC,command_id LIMIT 10
  ) d));
END $$;
REVOKE ALL ON FUNCTION public.get_order_email_summary(bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_order_email_summary(bigint) TO authenticated,service_role;

CREATE OR REPLACE FUNCTION public.email_report_allowed(p_org bigint,p_occasion bigint,p_user uuid DEFAULT NULL) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT coalesce(public.get_is_admin_on_organization(p_org),false) OR
 (p_occasion IS NOT NULL AND EXISTS(SELECT 1 FROM public.occasions WHERE id=p_occasion AND organization=p_org)
 AND coalesce(public.can_read_orders(p_occasion),false)
 AND (p_user IS NULL OR EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=p_occasion AND "user"=p_user)));
$$;
REVOKE ALL ON FUNCTION public.email_report_allowed(bigint,bigint,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.email_report_allowed(bigint,bigint,uuid) TO authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_email_delivery_page(p_occasion bigint,p_before bigint DEFAULT NULL,p_limit integer DEFAULT 30,p_order bigint DEFAULT NULL,p_kind text DEFAULT NULL,p_state text DEFAULT NULL,p_organization bigint DEFAULT NULL,p_user uuid DEFAULT NULL,p_since timestamptz DEFAULT NULL,p_orders_only boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_result jsonb;v_org bigint;
BEGIN
 v_org:=coalesce(p_organization,(SELECT organization FROM public.occasions WHERE id=p_occasion));
 IF NOT coalesce(public.email_report_allowed(v_org,p_occasion,p_user),false) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'invalid_page_limit'; END IF;
 IF p_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND occasion=p_occasion) THEN RAISE EXCEPTION 'email_scope_mismatch'; END IF;
 SELECT coalesce(jsonb_agg(x ORDER BY id DESC),'[]') INTO v_result FROM (
 SELECT id,message_id,message_kind,public.email_delivery_projection_internal(m) delivery,
 public.is_customer_change_email_internal(m) customer_change,recipient,order_id,(SELECT o.order_symbol FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion WHERE o.id=m.order_id AND oc.organization=m.organization AND o.occasion=m.occasion) order_symbol,created_at,accepted_at,delivered_at,bounced_at,complained_at,opened_at,clicked_at,
 public.email_reporting_state(m) state,tracking_policy,post_action_state,last_error FROM public.email_messages m
 WHERE organization=v_org AND message_kind NOT IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter','webmail') AND (p_occasion IS NULL OR occasion=p_occasion OR (p_user IS NOT NULL AND occasion IS NULL))
 AND (NOT public.is_customer_change_email_internal(m) OR EXISTS (
  SELECT 1 FROM eshop.orders o WHERE o.id=m.order_id AND o.occasion=m.occasion AND public.can_read_orders(o.occasion)
 ) OR (m.order_id IS NULL AND public.can_read_orders(m.occasion)))
 AND (p_user IS NULL OR recipient_user=p_user) AND (p_since IS NULL OR created_at>=p_since) AND (p_before IS NULL OR id<p_before) AND (p_order IS NULL OR order_id=p_order)
 AND (m.message_kind NOT IN ('sale_opening_confirmation','sale_opening_opened') OR public.can_read_sale_opening_subscribers(m.occasion))
 AND (NOT coalesce(p_orders_only,false) OR order_id IS NOT NULL)
 AND (p_kind IS NULL OR message_kind=p_kind) AND (p_state IS NULL OR public.email_reporting_state(m)=p_state)
 ORDER BY id DESC LIMIT p_limit) x;
 RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION public.get_email_delivery_page(bigint,bigint,integer,bigint,text,text,bigint,uuid,timestamptz,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_email_delivery_page(bigint,bigint,integer,bigint,text,text,bigint,uuid,timestamptz,boolean) TO authenticated,service_role;

CREATE OR REPLACE FUNCTION public.email_delivery_detail_internal(m public.email_messages) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('message',jsonb_build_object('id',m.message_id,'kind',m.message_kind,'recipient',m.recipient,'created_at',m.created_at,'state',public.email_reporting_state(m),'tracking_policy',m.tracking_policy,'opened_at',m.opened_at,'clicked_at',m.clicked_at,'post_action',m.post_action_state,'last_error',m.last_error,'delivery',public.email_delivery_projection_internal(m),'provider_id',m.provider_message_id,'requested_by',m.data->>'requested_by'),
 'attempts',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',attempt_id,'state',state,'at',
  CASE state WHEN 'preparing' THEN created_at WHEN 'sending' THEN began_at ELSE finished_at END,
  'error',error_code,'provider_id',provider_message_id) ORDER BY created_at),'[]') FROM public.email_attempts WHERE message_id=m.message_id),
 'events',(SELECT coalesce(jsonb_agg(jsonb_build_object('type',event_type,'at',provider_time) ORDER BY provider_time),'[]') FROM (SELECT event_type,provider_time FROM public.email_delivery_events WHERE message_id=m.message_id ORDER BY provider_time DESC LIMIT 100) e));
$$;
REVOKE ALL ON FUNCTION public.email_delivery_detail_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_email_delivery_detail(p_message uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE m public.email_messages;
BEGIN
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter','webmail') THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF m.message_id IS NULL THEN RAISE EXCEPTION 'email_detail_not_available'; END IF;
 IF NOT (CASE WHEN m.message_kind IN ('sale_opening_confirmation','sale_opening_opened') THEN public.can_read_sale_opening_subscribers(m.occasion) ELSE coalesce(public.email_report_allowed(m.organization,m.occasion),false) END) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF public.is_customer_change_email_internal(m) AND (
  public.can_read_orders(m.occasion) IS DISTINCT FROM true OR (m.order_id IS NOT NULL AND NOT EXISTS (
   SELECT 1 FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion
   WHERE o.id=m.order_id AND o.occasion=m.occasion AND oc.organization=m.organization
  ))) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN public.email_delivery_detail_internal(m);
END $$;
REVOKE ALL ON FUNCTION public.get_email_delivery_detail(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_email_delivery_detail(uuid) TO authenticated,service_role;

CREATE OR REPLACE FUNCTION public.create_email_confirmation_receipt(p_command uuid,p_order bigint,p_hash text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_message uuid;
BEGIN
 PERFORM public.require_service_role();
 -- The checkout confirmation still proves that this command owns the order.
 -- For free orders that issue tickets immediately, observe the replacement email.
 SELECT coalesce(tickets.message_id,confirmation.message_id) INTO v_message
 FROM public.email_messages confirmation
 JOIN eshop.orders o ON o.id=confirmation.order_id
 LEFT JOIN public.email_messages tickets ON confirmation.message_kind='order_confirmation' AND o.price=0
   AND public.order_checkout_email_kind_internal(o.id)='order_tickets'
   AND tickets.organization=confirmation.organization
   AND tickets.occasion=confirmation.occasion
   AND tickets.order_id=o.id AND tickets.message_kind='order_tickets'
   AND tickets.recipient=confirmation.recipient AND tickets.source_version=confirmation.source_version
   AND tickets.dedupe_key=public.order_email_automatic_key_internal(o.id,confirmation.source_version,o.data->>'email')
 WHERE (confirmation.message_kind='order_confirmation'
   OR (confirmation.message_kind='waitlist_confirmation' AND confirmation.dedupe_key=p_command::text||':'||p_order::text))
   AND confirmation.data->>'command_id'=p_command::text AND confirmation.order_id=p_order
 ORDER BY confirmation.id
 LIMIT 1;
 IF v_message IS NULL THEN RETURN false; END IF;
 INSERT INTO public.email_confirmation_receipts(token_hash,message_id,expires_at) VALUES(p_hash,v_message,now()+interval '15 minutes');
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.create_email_confirmation_receipt(uuid,bigint,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.create_email_confirmation_receipt(uuid,bigint,text) TO service_role;

CREATE OR REPLACE FUNCTION public.get_email_confirmation_status(p_hash text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_message uuid; m public.email_messages;
BEGIN
 PERFORM public.require_service_role();
 UPDATE public.email_confirmation_receipts SET reads=reads+1 WHERE token_hash=p_hash AND expires_at>now() AND reads<15 RETURNING message_id INTO v_message;
 IF v_message IS NULL THEN RETURN 'unavailable'; END IF;
 SELECT * INTO m FROM public.email_messages WHERE message_id=v_message;
 RETURN CASE WHEN EXISTS(SELECT 1 FROM public.email_delivery_events e WHERE e.message_id=m.message_id AND e.invalid_recipient AND e.recipient=lower(m.recipient)) THEN 'invalid_email'
 WHEN m.bounced_at IS NOT NULL OR m.complained_at IS NOT NULL OR m.provider_failure IN ('reject','rendering_failure') THEN 'failed'
 WHEN m.delivered_at IS NOT NULL THEN 'delivered' WHEN m.workflow_state='accepted' THEN 'accepted'
 WHEN m.workflow_state='pending' AND m.last_error='recipient_deferred' THEN 'deferred'
 WHEN m.workflow_state IN ('unknown','dead','suppressed','expired','cancelled','retry_wait') THEN m.workflow_state ELSE 'queued' END;
END $$;
REVOKE ALL ON FUNCTION public.get_email_confirmation_status(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_email_confirmation_status(text) TO service_role;
CREATE OR REPLACE FUNCTION public.get_auth_email_context(p_user uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN (SELECT jsonb_build_object('organization',organization,'recipient',public.get_user_delivery_email(id)) FROM public.user_info WHERE id=p_user);
END $$;
REVOKE ALL ON FUNCTION public.get_auth_email_context(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_auth_email_context(uuid) TO service_role;
CREATE OR REPLACE FUNCTION public.get_email_delivery_overview(p_occasion bigint,p_organization bigint DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_org bigint;
BEGIN
 v_org:=coalesce(p_organization,(SELECT organization FROM public.occasions WHERE id=p_occasion));
 IF NOT coalesce(public.email_report_allowed(v_org,p_occasion),false) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN (SELECT jsonb_build_object('messages',count(*),'accepted',count(*) FILTER(WHERE accepted_at IS NOT NULL),
 'delivered',count(*) FILTER(WHERE delivered_at IS NOT NULL),'bounced',count(*) FILTER(WHERE bounced_at IS NOT NULL),
 'complained',count(*) FILTER(WHERE complained_at IS NOT NULL),'opened_messages',count(*) FILTER(WHERE opened_at IS NOT NULL),
 'clicked_messages',count(*) FILTER(WHERE clicked_at IS NOT NULL),'tracking_coverage',count(*) FILTER(WHERE tracking_policy<>'disabled'),
 'unknown',count(*) FILTER(WHERE workflow_state='unknown'),'dead',count(*) FILTER(WHERE workflow_state='dead'),
 'feedback_overdue',count(*) FILTER(WHERE accepted_at BETWEEN now()-interval '1 day' AND now()-interval '30 minutes' AND NOT EXISTS(SELECT 1 FROM public.email_delivery_events e WHERE e.message_id=email_messages.message_id))) FROM public.email_messages WHERE organization=v_org AND message_kind NOT IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter') AND (p_occasion IS NULL OR occasion=p_occasion));
END $$;
REVOKE ALL ON FUNCTION public.get_email_delivery_overview(bigint,bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_email_delivery_overview(bigint,bigint) TO authenticated,service_role;
