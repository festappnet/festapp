CREATE OR REPLACE FUNCTION public.get_newsletter_campaign_occasions(
  p_unit bigint, p_occasion bigint
)
RETURNS TABLE(id bigint, title text, start_time timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path=public,extensions AS $$
  SELECT o.id, o.title, o.start_time
  FROM public.occasions o
  WHERE auth.uid() IS NOT NULL
    AND (p_unit IS NOT NULL OR p_occasion IS NOT NULL)
    AND (p_unit IS NULL OR o.unit=p_unit)
    AND (p_occasion IS NULL OR o.id=p_occasion)
    AND public.newsletter_collection_enabled_internal(o.features)
    AND public.newsletter_authority_internal(auth.uid(),o.id)
  ORDER BY o.start_time DESC NULLS LAST,o.id DESC;
$$;
REVOKE ALL ON FUNCTION public.get_newsletter_campaign_occasions(bigint,bigint)
  FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_newsletter_campaign_occasions(bigint,bigint)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.can_open_unit_newsletters(p_unit bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT auth.uid() IS NOT NULL AND public.newsletter_unit_authority_internal(auth.uid(),p_unit)
  AND public.get_verified_unit_identity_internal(p_unit) IS NOT NULL
  AND EXISTS(SELECT FROM public.units u JOIN public.newsletter_delivery_activation a ON a.organization=u.organization
   WHERE u.id=p_unit);
$$;
REVOKE ALL ON FUNCTION public.can_open_unit_newsletters(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.can_open_unit_newsletters(bigint) TO authenticated;
