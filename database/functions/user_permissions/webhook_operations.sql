CREATE OR REPLACE FUNCTION public.can_manage_webhooks(p_occasion bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.can_read_orders(p_occasion) AND public.can_write_orders(p_occasion);
$$;
REVOKE ALL ON FUNCTION public.can_manage_webhooks(bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.can_manage_webhooks(bigint) TO authenticated;

CREATE OR REPLACE FUNCTION public.can_manage_event_webhooks(p_occasion bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_manage_rule(auth.uid() IS NOT NULL,public.is_demo_occasion(p_occasion),
  EXISTS(SELECT 1 FROM public.occasions o JOIN public.user_info u ON u.organization=o.organization AND u.id=auth.uid() WHERE o.id=p_occasion),
  public.can_manage_webhooks(p_occasion),public.can_edit_occasion(p_occasion));
$$;
REVOKE ALL ON FUNCTION public.can_manage_event_webhooks(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.can_manage_event_webhooks(bigint) TO authenticated;
