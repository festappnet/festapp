-- SOURCE: notification_center/prepared_projection.sql
CREATE OR REPLACE FUNCTION public.notification_center_prepared_policy(e public.notification_center_events,p_anchor timestamptz,p_privacy jsonb)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT NOT EXISTS(SELECT 1 FROM public.notification_center_prepared_subjects(e) subject
  JOIN (SELECT 'u:'||(x->>'user') subject FROM jsonb_array_elements(p_privacy) x WHERE x->>'profile'='true'
   UNION SELECT 'e:'||(x->>'email') FROM jsonb_array_elements(p_privacy) x WHERE x->>'email' IS NOT NULL) hidden USING(subject))
 -- Payment receipts remain financial/email facts, not in-app notices.
 AND e.kind<>'order_payment_received'
 -- Canonical organizations Hvězda Mořská (7) and Absolventský Velehrad (8) suppress participant joins in the center.
 AND (e.kind<>'occasion_joined' OR e.organization NOT IN (7,8))
 AND public.notification_center_event_relevant_internal(e,p_anchor);
$$;

-- Recompute retained participant history and unread badges.
DO $$
BEGIN
 PERFORM public.notification_center_prepared_invalidate(e.id)
 FROM public.notification_center_events e
 WHERE e.organization IN (7,8) AND e.kind='occasion_joined';
END $$;
