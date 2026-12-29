CREATE OR REPLACE FUNCTION public.list_organization_admins(p_organization bigint)
RETURNS TABLE (id uuid, name text, email text, is_hidden boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, extensions
AS $$
BEGIN
  IF public.can_manage_organization_settings(p_organization) IS NOT TRUE THEN
    RAISE insufficient_privilege USING MESSAGE = 'Organization administrator access required';
  END IF;

  RETURN QUERY
  SELECT member."user", nullif(btrim(concat_ws(' ', profile.name, profile.surname)), ''),
         profile.email_readonly, member.is_hidden
  FROM public.organization_users member
  JOIN public.user_info profile ON profile.id = member."user"
  WHERE member.organization = p_organization AND member.is_admin
  ORDER BY member.is_hidden, lower(profile.name), lower(profile.surname),
           lower(profile.email_readonly), member."user";
END;
$$;

REVOKE ALL ON FUNCTION public.list_organization_admins(bigint) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.list_organization_admins(bigint) TO authenticated;
