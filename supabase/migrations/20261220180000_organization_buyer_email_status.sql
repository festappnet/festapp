-- Project buyer email activation onto the organization administration response.

-- SOURCE: organization/get_organization_admin.sql
CREATE OR REPLACE FUNCTION public.get_organization_admin(organization_id bigint)
RETURNS SETOF public.organizations
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
BEGIN
  -- Verify admin status
  IF public.can_manage_organization_settings(organization_id) THEN
    -- Return the organization record without server-only delivery secrets.
    RETURN QUERY
    SELECT o.id, o.created_at, o.updated_at,
      (coalesce(o.data, '{}'::jsonb) - 'ONESIGNAL_REST_API_KEY') || jsonb_build_object(
        'BUYER_EMAIL_ACTIVATED', EXISTS (
          SELECT 1 FROM public.buyer_email_activation a WHERE a.organization = o.id
        )
      ), o.title, o.phone_prefixes
    FROM public.organizations o
    WHERE o.id = organization_id;
  ELSE
    -- Raise distinct exception or return nothing
    RAISE EXCEPTION 'Access Denied: User is not an admin of this organization.';
  END IF;
END;
$$;
