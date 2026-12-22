-- Reuse the order reporting authority: successful repair chains and delivered
-- current tickets can resolve a different, older message's incident.
CREATE OR REPLACE FUNCTION public.notification_center_reconcile_order_email_internal(p_order bigint)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE issues jsonb; event_id uuid;
BEGIN
 IF p_order IS NULL THEN RETURN; END IF;
 issues:=public.order_email_current_issues(p_order);
 FOR event_id IN
  SELECT e.id FROM public.email_messages m
  JOIN eshop.orders o ON o.id=m.order_id AND o.occasion=m.occasion AND o.state<>'storno'
  JOIN public.occasions oc ON oc.id=o.occasion AND oc.organization=m.organization
  JOIN public.notification_center_events e ON e.organization=m.organization AND e.source_key='email:'||m.message_id
  WHERE m.order_id=p_order AND m.message_kind IN ('order_confirmation','order_tickets')
   AND e.kind='email_problem' AND e.status='active'
   AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(issues) issue
    WHERE issue->>'source_message_id'=m.message_id::text OR issue->>'message_id'=m.message_id::text)
 LOOP
  PERFORM public.notification_center_prepared_invalidate(event_id);
  UPDATE public.notification_center_events SET status='recovered' WHERE id=event_id;
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.notification_center_reconcile_order_email_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.notification_center_email_internal(p_message uuid,p_at timestamptz DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE m public.email_messages; a public.notification_center_organizations; old public.notification_center_source_state;
 projection jsonb; reason text; fact_at timestamptz; ev uuid; seen jsonb; key text:='email:'||p_message; due_at timestamptz;
BEGIN
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IN ('admin_notification_digest','webmail_unread_digest','buyer_notice','newsletter','webmail') THEN RETURN; END IF;
 IF NOT FOUND THEN RETURN; END IF;
 PERFORM pg_advisory_xact_lock_shared(hashtextextended('notification-center-organization:'||m.organization,0));
 p_at:=coalesce(p_at,clock_timestamp());
 SELECT * INTO a FROM public.notification_center_organizations WHERE organization=m.organization FOR SHARE;
 IF NOT FOUND THEN RETURN; END IF;
 -- Cancellation retires recovery of the original order messages. Provider
 -- callbacks can arrive later; preserve their audit facts without re-alerting.
 -- A failed cancellation notice is a separate, still relevant incident.
 IF m.order_id IS NOT NULL AND m.message_kind<>'order_storno' AND EXISTS(
  SELECT 1 FROM eshop.orders o WHERE o.id=m.order_id AND o.occasion=m.occasion AND o.state='storno') THEN
  PERFORM public.notification_center_prepared_invalidate(ev.id) FROM public.notification_center_events ev WHERE ev.organization=m.organization AND ev.source_key=key AND ev.status<>'recovered';
  UPDATE public.notification_center_events SET status='recovered'
   WHERE organization=m.organization AND source_key=key AND kind='email_problem';
  RETURN;
 END IF;
 projection:=public.email_delivery_projection_internal(m);
 reason:=public.email_reporting_state(m);
 IF m.workflow_state='expired' AND m.delivery_state_at IS NOT NULL AND m.accepted_at IS NULL
  AND (m.message_kind='waitlist_offer' OR public.is_customer_change_email_internal(m)) THEN
  reason:=projection->>'reason';
 END IF;
 -- Alert on a failed attempt immediately. Ordinary waiting and brief rate
 -- limiting still use the grace period below.
 IF reason='rendering_failure' THEN
  reason:='provider_rendering_failed';
 ELSIF reason IN ('retry_wait','unknown','dead') AND nullif(m.last_error,'') IS NOT NULL
    AND m.last_error<>'throttled' AND (reason='unknown' OR m.expires_at IS NULL OR m.expires_at>p_at) THEN
  reason:=CASE
   WHEN m.last_error IN ('preparation_failed','prepared_payload_invalid') THEN 'preparation_failed'
   WHEN reason='unknown' THEN 'send_outcome_unknown'
   ELSE 'sending_failed'
  END;
 END IF;
 SELECT * INTO old FROM public.notification_center_source_state WHERE organization=m.organization AND source_key=key FOR UPDATE;
 due_at:=coalesce((old.state->>'dueAt')::timestamptz,m.target_time);
 IF reason IN ('unknown','retry_wait','pending','preparing','delay') THEN
  IF m.expires_at<=p_at OR m.workflow_state IN ('cancelled','expired') THEN reason:=NULL;
  ELSIF p_at<due_at+interval '30 minutes' AND NOT coalesce(((m.message_kind='waitlist_offer' OR public.is_customer_change_email_internal(m)) AND m.expires_at<=p_at+interval '5 minutes'),false) THEN reason:=NULL;
  ELSE reason:=CASE WHEN projection->>'reason' IN ('recipient_deferred','capacity_deferred')
    THEN projection->>'reason' ELSE 'delayed' END; END IF;
 END IF;
 IF reason='suppressed' AND EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(m.recipient) AND created_at<m.created_at) THEN reason:=NULL; END IF;
 IF reason NOT IN ('complaint','bounce','reject','provider_rendering_failed','preparation_failed','sending_failed',
   'send_outcome_unknown','dead','suppressed','delayed','post_action_failed','recipient_deferred','capacity_deferred','recipient_expired','capacity_expired','link_expired') THEN reason:=NULL; END IF;
 fact_at:=CASE reason WHEN 'complaint' THEN m.complained_at WHEN 'bounce' THEN m.bounced_at
 WHEN 'reject' THEN (SELECT min(provider_time) FROM public.email_delivery_events WHERE message_id=m.message_id AND event_type='reject')
 WHEN 'provider_rendering_failed' THEN (SELECT min(provider_time) FROM public.email_delivery_events WHERE message_id=m.message_id AND event_type='rendering_failure')
 WHEN 'recipient_expired' THEN m.delivery_state_at WHEN 'capacity_expired' THEN m.delivery_state_at
 WHEN 'link_expired' THEN m.delivery_state_at
 WHEN 'delayed' THEN least(p_at,due_at+interval '30 minutes') ELSE p_at END;
 seen:=coalesce(old.state->'seen','[]');
 IF reason IS NOT NULL AND coalesce(fact_at,p_at)>=a.initialized_at AND NOT seen ? reason THEN
  ev:=public.notification_center_publish_internal(m.organization,m.occasion,'email_problem',key,
    jsonb_build_object('messageId',m.message_id,'messageKind',m.message_kind,'reason',reason,'delivery',projection),NULL,coalesce(fact_at,p_at));
  IF ev IS NOT NULL AND old.state->>'eventId'=ev::text THEN
   PERFORM public.notification_center_prepared_invalidate((old.state->>'eventId')::uuid);
   UPDATE public.notification_center_events SET attention_revision=attention_revision+1,status='active',
    data=data||jsonb_build_object('reason',reason,'delivery',projection) WHERE id=(old.state->>'eventId')::uuid;
   PERFORM public.notification_center_capture_recipients_internal((old.state->>'eventId')::uuid,NULL);
  END IF;
  seen:=seen||jsonb_build_array(reason);
 ELSIF reason IS NULL AND old.state->>'eventId' IS NOT NULL
  AND (m.order_id IS NULL OR m.message_kind NOT IN ('order_confirmation','order_tickets'))
  AND public.email_reporting_state(m) IN ('delivery','open','click','accepted') THEN
  PERFORM public.notification_center_prepared_invalidate((old.state->>'eventId')::uuid);
  UPDATE public.notification_center_events SET status='recovered' WHERE id=(old.state->>'eventId')::uuid;
 END IF;
 INSERT INTO public.notification_center_source_state(organization,source_key,state)
 VALUES(m.organization,key,jsonb_build_object('reason',reason,'seen',seen,'dueAt',due_at,'eventId',coalesce(ev::text,old.state->>'eventId')))
 ON CONFLICT(organization,source_key) DO UPDATE SET state=excluded.state,observed_at=p_at;
 PERFORM public.notification_center_reconcile_order_email_internal(m.order_id);
END $$;
REVOKE ALL ON FUNCTION public.notification_center_email_internal(uuid,timestamptz) FROM PUBLIC,anon,authenticated,service_role;
