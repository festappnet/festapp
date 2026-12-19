-- Show unit passkey controls to eligible organization administrators on their managed units.

-- SOURCE: user_permissions/unit_passkeys.sql
CREATE OR REPLACE FUNCTION public.can_access_unit_passkeys_internal(p_unit bigint,p_organization bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
  SELECT public.unit_passkeys_enabled_internal(p_organization) OR (
    public.organization_passkeys_enabled_internal(p_organization)
    AND public.can_manage_organization_settings(p_organization)
    AND public.organization_passkey_reviewer_eligible_internal(p_organization,auth.uid())
    AND public.can_manage_unit_users(p_unit)
    AND NOT public.is_demo_unit(p_unit)
  );
$$;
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
      'canManage', public.can_assign_unit_passkey_internal(p_unit,v_org,m."user"),
      'identity', concat_ws(' ', nullif(btrim(concat_ws(' ',i.name,i.surname)),''), '(' || i.email_readonly || ')')))
    FROM public.unit_users m JOIN public.user_info i ON i.id = m."user" AND i.organization = v_org
    LEFT JOIN public.unit_passkey_assignments a ON a.unit = m.unit AND a.user_id = m."user"
    WHERE m.unit = p_unit AND NOT EXISTS (SELECT FROM public.organization_users
      WHERE "user" = m."user" AND organization = v_org AND is_hidden)
  ), '{}'::jsonb));
END $$;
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
  IF p_assign IS NULL OR p_preview IS NULL OR (NOT p_preview AND
    (coalesce(length(btrim(p_reason)),0) NOT BETWEEN 1 AND 1000 OR p_reason !~ '[^[:space:]]')) THEN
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
    VALUES (p_unit,p_user,v_org,auth.uid(),p_assign,btrim(p_reason),v_changed);
  RETURN jsonb_build_object('outcome','saved','required',p_assign);
END $$;
REVOKE ALL ON FUNCTION public.can_access_unit_passkeys_internal(bigint,bigint) FROM PUBLIC, anon, authenticated, service_role;
