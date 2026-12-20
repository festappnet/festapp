-- Project account passkey requirements outside the current unit onto the unit users grid.

-- SOURCE: user_permissions/unit_passkeys.sql
CREATE OR REPLACE FUNCTION public.get_unit_passkeys_v1(p_unit bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_org bigint;
BEGIN
  SELECT organization INTO v_org FROM public.units WHERE id = p_unit;
  IF public.can_read_unit_users(p_unit) IS NOT TRUE
    OR public.get_account_assurance_v1(v_org, false) IS DISTINCT FROM 'allowed'
    OR public.can_access_unit_passkeys_internal(p_unit,v_org) IS NOT TRUE THEN
    RETURN jsonb_build_object('enabled', false);
  END IF;
  RETURN jsonb_build_object('enabled', true, 'members', coalesce((
    SELECT jsonb_object_agg(m."user", jsonb_build_object(
      'required', a.assigned_at IS NOT NULL,
      'requiredElsewhere', EXISTS (
        SELECT FROM public.account_passkey_requirements personal WHERE personal.user_id = m."user"
      ) OR EXISTS (
        SELECT FROM public.account_passkey_assignments org
        WHERE org.user_id = m."user" AND org.organization = v_org
      ) OR EXISTS (
        SELECT FROM public.unit_passkey_assignments other
        JOIN public.units other_unit ON other_unit.id = other.unit AND other_unit.organization = v_org
        WHERE other.user_id = m."user" AND other.unit <> p_unit
      ),
      'canManage', public.can_assign_unit_passkey_internal(p_unit,v_org,m."user"),
      'identity', concat_ws(' ', nullif(btrim(concat_ws(' ',i.name,i.surname)),''), '(' || i.email_readonly || ')')))
    FROM public.unit_users m JOIN public.user_info i ON i.id = m."user" AND i.organization = v_org
    LEFT JOIN public.unit_passkey_assignments a ON a.unit = m.unit AND a.user_id = m."user"
    WHERE m.unit = p_unit AND NOT EXISTS (SELECT FROM public.organization_users
      WHERE "user" = m."user" AND organization = v_org AND is_hidden)
  ), '{}'::jsonb));
END $$;
