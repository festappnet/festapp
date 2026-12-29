CREATE TABLE public.manager_passkey_policies (
  organization bigint NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  unit bigint REFERENCES public.units(id) ON DELETE CASCADE,
  assigned_at timestamptz NOT NULL,
  UNIQUE NULLS NOT DISTINCT (organization, unit)
);

CREATE TABLE public.manager_passkey_policy_audit (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization bigint NOT NULL,
  unit bigint,
  actor_id uuid NOT NULL,
  assigned boolean NOT NULL,
  changed_at timestamptz NOT NULL
);

ALTER TABLE public.manager_passkey_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.manager_passkey_policy_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.manager_passkey_policies, public.manager_passkey_policy_audit
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.passkey_policy_unit_roles_internal(
 p_organization bigint, p_unit bigint
)
RETURNS TABLE(user_id uuid,email text,access_level integer)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
 SELECT i.id,i.email_readonly,min(roles.access_level)
 FROM (
   SELECT r."user",1 AS access_level FROM public.organization_users r
   WHERE p_unit IS NULL AND r.organization=p_organization AND r.is_admin
   UNION ALL
   SELECT r."user",CASE WHEN r.is_manager THEN 1 WHEN r.is_editor THEN 2 ELSE 3 END
   FROM public.unit_users r JOIN public.units u ON u.id=r.unit
   WHERE u.organization=p_organization AND (p_unit IS NULL OR r.unit=p_unit)
     AND (r.is_manager OR r.is_editor OR r.is_editor_view) AND NOT public.is_demo_unit(u.id)
 ) roles
 JOIN public.user_info i ON i.id=roles."user" AND i.organization=p_organization
 JOIN auth.users a ON a.id=i.id
 WHERE a.deleted_at IS NULL AND NOT a.is_anonymous
   AND (a.banned_until IS NULL OR a.banned_until<=statement_timestamp())
 GROUP BY i.id,i.email_readonly;
$$;
REVOKE ALL ON FUNCTION public.passkey_policy_unit_roles_internal(bigint,bigint)
 FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.manager_passkey_subjects_internal(
 p_organization bigint, p_unit bigint
)
RETURNS TABLE(user_id uuid,email text)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
 SELECT r.user_id,r.email FROM public.passkey_policy_unit_roles_internal(p_organization,p_unit) r
 WHERE r.access_level=1;
$$;
REVOKE ALL ON FUNCTION public.manager_passkey_subjects_internal(bigint,bigint)
 FROM PUBLIC, anon, authenticated, service_role;

-- Administrative visibility flags do not change the effective account requirement.
CREATE OR REPLACE VIEW public.effective_passkey_assignments WITH (security_invoker = true) AS
SELECT user_id, organization, min(assigned_at) AS assigned_at
FROM (
  SELECT user_id, organization, assigned_at FROM public.account_passkey_assignments
  UNION ALL
  SELECT a.user_id, u.organization, a.assigned_at
  FROM public.unit_passkey_assignments a JOIN public.units u ON u.id = a.unit
  UNION ALL
  SELECT user_id, organization, assigned_at FROM public.manager_passkey_assignments
) sources GROUP BY user_id, organization;
REVOKE ALL ON public.effective_passkey_assignments FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.can_manage_manager_passkey_policy_internal(
  p_organization bigint, p_unit bigint
)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
  SELECT public.can_manage_organization_settings(p_organization)
    AND public.organization_passkey_admin_eligible_internal(p_organization,auth.uid())
    AND CASE WHEN p_unit IS NULL THEN public.organization_passkeys_enabled_internal(p_organization)
      ELSE EXISTS (
        SELECT FROM public.units u
        WHERE u.id = p_unit AND u.organization = p_organization AND NOT public.is_demo_unit(u.id)
          AND public.can_manage_unit_users(u.id)
          AND public.can_access_unit_passkeys_internal(u.id,p_organization)
      ) END;
$$;
REVOKE ALL ON FUNCTION public.can_manage_manager_passkey_policy_internal(bigint,bigint)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.manage_passkey_role_policy_v2(
  p_organization bigint, p_unit bigint, p_access_level text, p_preview boolean DEFAULT true
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_current text;
  v_level integer;
  v_count integer;
  v_blocked integer;
  v_visible_blocked integer;
  v_now timestamptz;
BEGIN
  IF p_preview IS NULL OR (p_access_level IS NOT NULL AND p_access_level NOT IN ('manager','editor','reader')) THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid_passkey_assignment';
  END IF;
  IF public.can_manage_manager_passkey_policy_internal(p_organization,p_unit) IS NOT TRUE THEN
    RAISE insufficient_privilege USING MESSAGE='passkey_assignment_forbidden';
  END IF;
  IF public.get_account_assurance_v1(p_organization,true) IS DISTINCT FROM 'allowed' THEN
    RETURN jsonb_build_object('outcome','proof_required');
  END IF;

  -- Serialize state changes at tenant scope and fence revocation of the acting administrator.
  IF NOT p_preview THEN
    PERFORM 1 FROM public.organizations WHERE id = p_organization FOR NO KEY UPDATE;
    PERFORM 1 FROM public.organization_users WHERE organization = p_organization AND "user" = v_actor FOR SHARE;
    PERFORM 1 FROM public.unit_users r JOIN public.units u ON u.id = r.unit
      WHERE u.organization = p_organization AND r."user" = v_actor
      ORDER BY r.unit FOR SHARE OF r,u;
    IF public.can_manage_manager_passkey_policy_internal(p_organization,p_unit) IS NOT TRUE
      OR public.get_account_assurance_v1(p_organization,true) IS DISTINCT FROM 'allowed' THEN
      RAISE insufficient_privilege USING MESSAGE='passkey_assignment_forbidden';
    END IF;
  END IF;

  SELECT CASE WHEN p.reader_assigned_at IS NOT NULL THEN 'reader'
              WHEN p.editor_assigned_at IS NOT NULL THEN 'editor' ELSE 'manager' END
    INTO v_current FROM public.manager_passkey_policies p
    WHERE p.organization = p_organization AND p.unit IS NOT DISTINCT FROM p_unit;
  IF v_current IS NOT DISTINCT FROM p_access_level THEN
    RETURN jsonb_build_object('outcome','unchanged');
  END IF;

  v_level := CASE coalesce(p_access_level,v_current)
    WHEN 'manager' THEN 1 WHEN 'editor' THEN 2 ELSE 3 END;
  -- Keep the displayed count consistent with the user list.
  SELECT count(*) INTO v_count FROM public.passkey_policy_unit_roles_internal(p_organization,p_unit) s
    WHERE s.access_level <= v_level AND NOT EXISTS (
      SELECT 1 FROM public.organization_users r
      WHERE r.organization=p_organization AND r."user"=s.user_id AND r.is_hidden
    );
  IF p_access_level IS NOT NULL THEN
    -- A dynamic policy must also allow enrollment for managers appointed later.
    IF public.get_passkey_enrollment_origin_internal(p_organization,NULL) IS NULL THEN
      RETURN jsonb_build_object('outcome','passkey_enrollment_channel_unavailable');
    END IF;
    SELECT count(*), count(*) FILTER (WHERE NOT EXISTS (
      SELECT 1 FROM public.organization_users r
      WHERE r.organization=p_organization AND r."user"=s.user_id AND r.is_hidden
    )) INTO v_blocked,v_visible_blocked
    FROM public.passkey_policy_unit_roles_internal(p_organization,p_unit) s
    WHERE s.access_level <= v_level AND (public.passkey_assignment_error_internal(p_organization,s.user_id,s.email,true) IS NOT NULL
      OR (NOT public.has_usable_account_password_internal(s.user_id) AND NOT EXISTS (
        SELECT FROM auth.webauthn_credentials c WHERE c.user_id = s.user_id
          AND public.passkey_credential_is_active_internal(s.user_id,c.id)
      )));
    IF v_blocked > 0 THEN
      RETURN jsonb_build_object('outcome','passkey_initial_proof_unavailable','blockedCount',v_visible_blocked);
    END IF;
  END IF;
  IF p_preview THEN
    RETURN jsonb_build_object('outcome','preview','affectedCount',v_count);
  END IF;

  v_now := clock_timestamp();
  IF p_access_level IS NOT NULL THEN
    INSERT INTO public.manager_passkey_policies AS policy(organization,unit,assigned_at,editor_assigned_at,reader_assigned_at)
    VALUES (p_organization,p_unit,v_now,CASE WHEN v_level>=2 THEN v_now END,CASE WHEN v_level=3 THEN v_now END)
    ON CONFLICT (organization,unit) DO UPDATE SET
      editor_assigned_at=CASE WHEN v_level>=2 THEN coalesce(policy.editor_assigned_at,v_now) END,
      reader_assigned_at=CASE WHEN v_level=3 THEN coalesce(policy.reader_assigned_at,v_now) END;
  ELSE
    DELETE FROM public.manager_passkey_policies p
      WHERE p.organization = p_organization AND p.unit IS NOT DISTINCT FROM p_unit;
  END IF;
  INSERT INTO public.manager_passkey_policy_audit (organization,unit,actor_id,assigned,access_level,changed_at)
    VALUES (p_organization,p_unit,v_actor,p_access_level IS NOT NULL,p_access_level,v_now);
  RETURN jsonb_build_object('outcome','saved','affectedCount',v_count);
END $$;
REVOKE ALL ON FUNCTION public.manage_passkey_role_policy_v2(bigint,bigint,text,boolean)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.manage_passkey_role_policy_v2(bigint,bigint,text,boolean) TO authenticated;

-- Older clients can still toggle the manager policy without narrowing an active rule.
CREATE OR REPLACE FUNCTION public.manage_manager_passkey_policy_v1(
  p_organization bigint, p_unit bigint, p_assign boolean, p_preview boolean DEFAULT true
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
BEGIN
 IF p_assign IS NULL OR p_preview IS NULL THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid_passkey_assignment';
 END IF;
 IF public.can_manage_manager_passkey_policy_internal(p_organization,p_unit) IS NOT TRUE THEN
   RAISE insufficient_privilege USING MESSAGE='passkey_assignment_forbidden';
 END IF;
 IF public.get_account_assurance_v1(p_organization,true) IS DISTINCT FROM 'allowed' THEN
   RETURN jsonb_build_object('outcome','proof_required');
 END IF;
 IF p_assign THEN
   PERFORM 1 FROM public.organizations WHERE id=p_organization FOR NO KEY UPDATE;
   IF EXISTS (SELECT FROM public.manager_passkey_policies p
     WHERE p.organization=p_organization AND p.unit IS NOT DISTINCT FROM p_unit) THEN
     RETURN jsonb_build_object('outcome','unchanged');
   END IF;
 END IF;
 RETURN public.manage_passkey_role_policy_v2(p_organization,p_unit,
   CASE WHEN p_assign THEN 'manager' END,p_preview);
END $$;
REVOKE ALL ON FUNCTION public.manage_manager_passkey_policy_v1(bigint,bigint,boolean,boolean)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.manage_manager_passkey_policy_v1(bigint,bigint,boolean,boolean) TO authenticated;
