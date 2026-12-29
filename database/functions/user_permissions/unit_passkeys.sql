-- A membership ends on DELETE. A later invitation must not revive its policy.
CREATE TABLE public.unit_passkey_assignments (
  unit bigint NOT NULL,
  user_id uuid NOT NULL,
  assigned_at timestamptz NOT NULL,
  PRIMARY KEY (unit, user_id),
  FOREIGN KEY (unit, user_id) REFERENCES public.unit_users(unit, "user") ON DELETE CASCADE
);
CREATE INDEX unit_passkey_assignments_user ON public.unit_passkey_assignments(user_id);
ALTER TABLE public.unit_passkey_assignments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.unit_passkey_assignments FROM PUBLIC, anon, authenticated, service_role;
ALTER TABLE public.account_passkey_assignment_audit ADD COLUMN unit bigint;

CREATE OR REPLACE FUNCTION public.unit_passkeys_enabled_internal(p_organization bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
  SELECT EXISTS (SELECT FROM public.organizations
    WHERE id = p_organization AND data->'UNIT_PASSKEYS_ENABLED' = 'true'::jsonb);
$$;
REVOKE ALL ON FUNCTION public.unit_passkeys_enabled_internal(bigint) FROM PUBLIC, anon, authenticated, service_role;

-- Organization-wide activation exposes the unit column only to organization
-- administrators who manage this particular unit.
CREATE OR REPLACE FUNCTION public.can_access_unit_passkeys_internal(p_unit bigint,p_organization bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
  SELECT public.unit_passkeys_enabled_internal(p_organization) OR (
    public.organization_passkeys_enabled_internal(p_organization)
    AND public.can_manage_organization_settings(p_organization)
    AND public.organization_passkey_admin_eligible_internal(p_organization,auth.uid())
    AND public.can_manage_unit_users(p_unit)
    AND NOT public.is_demo_unit(p_unit)
  );
$$;
REVOKE ALL ON FUNCTION public.can_access_unit_passkeys_internal(bigint,bigint) FROM PUBLIC, anon, authenticated, service_role;

-- A unit manager cannot impose an organization-wide sign-in change on a
-- tenant administrator or staff in another unit outside their authority.
CREATE OR REPLACE FUNCTION public.can_assign_unit_passkey_internal(p_unit bigint, p_organization bigint, p_user uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
  SELECT public.can_manage_unit_users(p_unit) AND (
    public.can_manage_organization_settings(p_organization) OR (
      NOT EXISTS (SELECT FROM public.organization_users WHERE "user" = p_user AND is_admin)
      AND NOT EXISTS (SELECT FROM public.unit_users m WHERE m."user" = p_user AND m.unit <> p_unit
        AND public.unit_discovery_rule(m.is_editor, m.is_manager, m.is_editor_view)
        AND NOT public.can_manage_unit_users(m.unit))
      AND NOT EXISTS (SELECT FROM public.occasion_users m JOIN public.occasions o ON o.id = m.occasion
        WHERE m."user" = p_user AND o.unit IS DISTINCT FROM p_unit
          AND public.occasion_staff_navigation_rule(m.is_manager, m.is_editor, m.is_editor_view,
            m.is_editor_order, m.is_editor_order_view)
          AND public.can_manage_unit_users(o.unit) IS NOT TRUE)
    )
  );
$$;
REVOKE ALL ON FUNCTION public.can_assign_unit_passkey_internal(bigint,bigint,uuid) FROM PUBLIC, anon, authenticated, service_role;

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
  RETURN jsonb_build_object('enabled', true,
    'managerPolicy', CASE WHEN public.can_manage_manager_passkey_policy_internal(v_org,p_unit)
      THEN EXISTS (SELECT FROM public.manager_passkey_policies p WHERE p.organization=v_org AND p.unit=p_unit)
    END,
    'managerPolicyRole', CASE WHEN public.can_manage_manager_passkey_policy_internal(v_org,p_unit)
      THEN (SELECT CASE WHEN p.reader_assigned_at IS NOT NULL THEN 'reader'
                        WHEN p.editor_assigned_at IS NOT NULL THEN 'editor' ELSE 'manager' END
            FROM public.manager_passkey_policies p WHERE p.organization=v_org AND p.unit=p_unit)
    END,
    'members', coalesce((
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
      ) OR EXISTS (
        SELECT FROM public.manager_passkey_assignments policy
        WHERE policy.user_id = m."user" AND policy.organization = v_org
      ),
      'requiredByOrganization', EXISTS (
        SELECT FROM public.account_passkey_assignments org WHERE org.user_id=m."user" AND org.organization=v_org
      ) OR EXISTS (
        SELECT FROM public.manager_passkey_assignments policy
        WHERE policy.user_id=m."user" AND policy.organization=v_org AND policy.unit IS NULL
      ),
      'requiredByUnitPolicy', EXISTS (
        SELECT FROM public.manager_passkey_assignments policy
        WHERE policy.user_id=m."user" AND policy.organization=v_org AND policy.unit=p_unit
      ),
      'canManage', public.can_assign_unit_passkey_internal(p_unit,v_org,m."user"),
      'identity', concat_ws(' ', nullif(btrim(concat_ws(' ',i.name,i.surname)),''), '(' || i.email_readonly || ')')))
    FROM public.unit_users m JOIN public.user_info i ON i.id = m."user" AND i.organization = v_org
    LEFT JOIN public.unit_passkey_assignments a ON a.unit = m.unit AND a.user_id = m."user"
    WHERE m.unit = p_unit AND NOT EXISTS (SELECT FROM public.organization_users
      WHERE "user" = m."user" AND organization = v_org AND is_hidden)
  ), '{}'::jsonb));
END $$;
REVOKE ALL ON FUNCTION public.get_unit_passkeys_v1(bigint) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_unit_passkeys_v1(bigint) TO authenticated;

CREATE OR REPLACE FUNCTION public.manage_unit_passkey_assignment_v1(
  p_unit bigint, p_user uuid, p_assign boolean, p_reason text, p_preview boolean DEFAULT true
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_org bigint;
  v_email text;
  v_current boolean;
  v_error text;
  v_changed timestamptz;
BEGIN
  SELECT organization INTO v_org FROM public.units WHERE id = p_unit FOR SHARE;
  PERFORM FROM public.organization_users WHERE organization = v_org AND "user" = auth.uid() FOR SHARE;
  PERFORM FROM public.unit_users WHERE unit = p_unit AND "user" = auth.uid() FOR SHARE;
  IF public.can_manage_unit_users(p_unit) IS NOT TRUE
    OR public.can_access_unit_passkeys_internal(p_unit,v_org) IS NOT TRUE THEN
    RAISE insufficient_privilege USING MESSAGE = 'passkey_assignment_forbidden';
  END IF;
  SELECT i.email_readonly INTO v_email FROM public.user_info i
  JOIN public.unit_users m ON m."user" = i.id AND m.unit = p_unit
  WHERE i.id = p_user AND i.organization = v_org AND NOT EXISTS (
    SELECT FROM public.organization_users WHERE "user" = p_user AND organization = v_org AND is_hidden)
  FOR UPDATE OF i FOR SHARE OF m;
  IF NOT FOUND OR public.can_assign_unit_passkey_internal(p_unit,v_org,p_user) IS NOT TRUE THEN
    RAISE insufficient_privilege USING MESSAGE = 'passkey_assignment_forbidden';
  END IF;
  IF public.get_account_assurance_v1(v_org, true) IS DISTINCT FROM 'allowed' THEN
    RETURN jsonb_build_object('outcome','proof_required');
  END IF;
  IF p_assign IS NULL OR p_preview IS NULL OR length(coalesce(btrim(p_reason),'')) > 1000 THEN
    RAISE invalid_parameter_value USING MESSAGE = 'invalid_passkey_assignment';
  END IF;
  SELECT EXISTS (SELECT FROM public.unit_passkey_assignments
    WHERE unit = p_unit AND user_id = p_user) INTO v_current;
  IF v_current = p_assign THEN
    RETURN jsonb_build_object('outcome','unchanged', 'required',v_current);
  END IF;
  v_error := public.passkey_assignment_error_internal(v_org,p_user,v_email,p_assign);
  IF v_error IS NOT NULL THEN
    RETURN jsonb_build_object('outcome',v_error);
  END IF;
  IF p_assign AND NOT public.has_usable_account_password_internal(p_user)
    AND NOT EXISTS (
      SELECT FROM auth.webauthn_credentials c WHERE c.user_id = p_user
        AND public.passkey_credential_is_active_internal(p_user, c.id)
    ) THEN
    RETURN jsonb_build_object('outcome','passkey_initial_proof_unavailable');
  END IF;
  IF p_preview THEN
    RETURN jsonb_build_object('outcome','preview','required',v_current);
  END IF;
  v_changed := clock_timestamp();
  IF p_assign THEN
    INSERT INTO public.unit_passkey_assignments VALUES (p_unit,p_user,v_changed);
  ELSE
    DELETE FROM public.unit_passkey_assignments WHERE unit = p_unit AND user_id = p_user;
  END IF;
  INSERT INTO public.account_passkey_assignment_audit (unit,user_id,organization,actor_id,assigned,reason,changed_at)
    VALUES (p_unit,p_user,v_org,auth.uid(),p_assign,coalesce(btrim(p_reason),''),v_changed);
  RETURN jsonb_build_object('outcome','saved','required',p_assign);
END $$;
REVOKE ALL ON FUNCTION public.manage_unit_passkey_assignment_v1(bigint,uuid,boolean,text,boolean)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.manage_unit_passkey_assignment_v1(bigint,uuid,boolean,text,boolean) TO authenticated;
