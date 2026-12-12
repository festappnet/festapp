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
