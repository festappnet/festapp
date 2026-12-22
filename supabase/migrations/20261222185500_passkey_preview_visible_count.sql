-- Count visible accounts in passkey policy previews and results.

-- SOURCE: user_permissions/manager_passkey_policies.sql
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
