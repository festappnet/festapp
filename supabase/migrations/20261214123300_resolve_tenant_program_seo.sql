-- Both SEO entry points project metadata from the identity they resolved.
CREATE OR REPLACE FUNCTION public.occasion_seo_metadata_internal(
    p_occasion_id bigint, p_form public.forms
) RETURNS json LANGUAGE sql STABLE
SET search_path = public, extensions AS $$
    SELECT json_build_object(
        'title', o.title, 'description', o.description,
        'form_title', p_form.title, 'form_description', p_form.header,
        'form_link', p_form.link, 'occasion_link', o.link,
        'start_time', o.start_time, 'end_time', o.end_time,
        'image', o.data->>'image', 'org_title', org.title, 'unit_title', u.title
    )
    FROM public.occasions o
    JOIN public.organizations org ON org.id = o.organization
    LEFT JOIN public.units u ON u.id = o.unit
    WHERE o.id = p_occasion_id;
$$;
REVOKE ALL ON FUNCTION public.occasion_seo_metadata_internal(bigint,public.forms) FROM PUBLIC,anon,authenticated,service_role;

-- Public metadata only. Route kind keeps form and occasion namespaces distinct.
-- Existing one-argument callers retain their form-first resolution contract.
CREATE OR REPLACE FUNCTION public.get_occasion_seo_data(p_link_slug text, p_route_type text)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE v_occasion_id bigint; v_form public.forms%ROWTYPE;
BEGIN
    IF p_route_type NOT IN ('form', 'event') OR p_route_type IS NULL THEN
        RAISE invalid_parameter_value USING MESSAGE = 'Invalid public SEO route';
    END IF;
    IF p_route_type = 'form' THEN
        SELECT * INTO v_form FROM public.forms
        WHERE id = public.resolve_form_link_internal(p_link_slug);
        v_occasion_id := v_form.occasion;
    ELSE
        v_occasion_id := public.resolve_occasion_link_internal(p_link_slug);
    END IF;
    RETURN public.occasion_seo_metadata_internal(v_occasion_id, v_form);
END $$;
REVOKE ALL ON FUNCTION public.get_occasion_seo_data(text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_occasion_seo_data(text,text) TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_occasion_seo_data(p_link_slug text)
RETURNS json LANGUAGE sql SECURITY DEFINER
SET search_path = public, extensions AS $$
    SELECT coalesce(public.get_occasion_seo_data(p_link_slug, 'form'), public.get_occasion_seo_data(p_link_slug, 'event'));
$$;
REVOKE ALL ON FUNCTION public.get_occasion_seo_data(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_occasion_seo_data(text) TO anon, authenticated, service_role;

-- Host-scoped public projection. Keeps the saved-slug resolver and metadata
-- owner above; a foreign object is never rebranded with this host's origin.
CREATE OR REPLACE FUNCTION public.get_occasion_seo_data(
  p_link_slug text, p_route_type text, p_organization_id bigint
) RETURNS json LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE v_id bigint; v_owner bigint; v_source text; v_form public.forms%ROWTYPE;
BEGIN
  IF p_route_type = 'form' THEN
    SELECT * INTO v_form FROM public.forms WHERE id=public.resolve_form_link_internal(p_link_slug);
    v_id:=v_form.occasion;
  ELSIF p_route_type = 'event' THEN
    v_id:=public.resolve_occasion_link_internal(p_link_slug,p_organization_id);
  ELSE
    RAISE invalid_parameter_value USING MESSAGE='Invalid public SEO route';
  END IF;
  SELECT o.organization,c.source_name INTO v_owner,v_source
  FROM public.occasions o LEFT JOIN public.external_occasions_cache c ON c.link=o.link WHERE o.id=v_id;
  IF p_organization_id IS NULL OR v_owner IS NULL OR
     NOT public.catalog_includes_occasion_internal(p_organization_id,v_owner,v_source) THEN RETURN NULL; END IF;
  RETURN public.occasion_seo_metadata_internal(v_id,v_form);
END $$;
REVOKE ALL ON FUNCTION public.get_occasion_seo_data(text,text,bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_occasion_seo_data(text,text,bigint) TO anon,authenticated,service_role;
