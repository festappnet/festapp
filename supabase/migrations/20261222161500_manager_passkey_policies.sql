-- Add dynamic administrator passkey policies at organization and unit scope.

-- SOURCE: user_permissions/manager_passkey_policies.sql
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

CREATE OR REPLACE FUNCTION public.manager_passkey_subjects_internal(
  p_organization bigint, p_unit bigint
)
RETURNS TABLE(user_id uuid, email text)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
  SELECT i.id, i.email_readonly
  FROM (
    SELECT r."user" FROM public.organization_users r
    WHERE p_unit IS NULL AND r.organization = p_organization AND r.is_admin
    UNION
    SELECT r."user" FROM public.unit_users r JOIN public.units u ON u.id = r.unit
    WHERE u.organization = p_organization AND (p_unit IS NULL OR r.unit = p_unit)
      AND r.is_manager AND NOT public.is_demo_unit(u.id)
  ) roles
  JOIN public.user_info i ON i.id = roles."user" AND i.organization = p_organization
  JOIN auth.users a ON a.id = i.id
  WHERE a.deleted_at IS NULL AND NOT a.is_anonymous
    AND (a.banned_until IS NULL OR a.banned_until <= statement_timestamp());
$$;
REVOKE ALL ON FUNCTION public.manager_passkey_subjects_internal(bigint,bigint)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE VIEW public.manager_passkey_assignments WITH (security_invoker = true) AS
SELECT subject.user_id, policy.organization, policy.assigned_at
FROM public.manager_passkey_policies policy
CROSS JOIN LATERAL public.manager_passkey_subjects_internal(policy.organization, policy.unit) subject;
REVOKE ALL ON public.manager_passkey_assignments FROM PUBLIC, anon, authenticated, service_role;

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
    AND public.organization_passkey_reviewer_eligible_internal(p_organization,auth.uid())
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

CREATE OR REPLACE FUNCTION public.manage_manager_passkey_policy_v1(
  p_organization bigint, p_unit bigint, p_assign boolean, p_preview boolean DEFAULT true
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_active boolean;
  v_count integer;
  v_blocked integer;
  v_now timestamptz;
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

  SELECT EXISTS (SELECT FROM public.manager_passkey_policies p
    WHERE p.organization = p_organization AND p.unit IS NOT DISTINCT FROM p_unit) INTO v_active;
  IF v_active = p_assign THEN RETURN jsonb_build_object('outcome','unchanged'); END IF;

  SELECT count(*) INTO v_count FROM public.manager_passkey_subjects_internal(p_organization,p_unit);
  IF p_assign THEN
    -- A dynamic policy must also allow enrollment for managers appointed later.
    IF public.get_passkey_enrollment_origin_internal(p_organization,NULL) IS NULL THEN
      RETURN jsonb_build_object('outcome','passkey_enrollment_channel_unavailable');
    END IF;
    SELECT count(*) INTO v_blocked
    FROM public.manager_passkey_subjects_internal(p_organization,p_unit) s
    WHERE public.passkey_assignment_error_internal(p_organization,s.user_id,s.email,true) IS NOT NULL
      OR (NOT public.has_usable_account_password_internal(s.user_id) AND NOT EXISTS (
        SELECT FROM auth.webauthn_credentials c WHERE c.user_id = s.user_id
          AND public.passkey_credential_is_active_internal(s.user_id,c.id)
      ));
    IF v_blocked > 0 THEN
      RETURN jsonb_build_object('outcome','passkey_initial_proof_unavailable','blockedCount',v_blocked);
    END IF;
  END IF;
  IF p_preview THEN
    RETURN jsonb_build_object('outcome','preview','affectedCount',v_count);
  END IF;

  v_now := clock_timestamp();
  IF p_assign THEN
    INSERT INTO public.manager_passkey_policies (organization,unit,assigned_at)
      VALUES (p_organization,p_unit,v_now);
  ELSE
    DELETE FROM public.manager_passkey_policies p
      WHERE p.organization = p_organization AND p.unit IS NOT DISTINCT FROM p_unit;
  END IF;
  INSERT INTO public.manager_passkey_policy_audit (organization,unit,actor_id,assigned,changed_at)
    VALUES (p_organization,p_unit,v_actor,p_assign,v_now);
  RETURN jsonb_build_object('outcome','saved','affectedCount',v_count);
END $$;
REVOKE ALL ON FUNCTION public.manage_manager_passkey_policy_v1(bigint,bigint,boolean,boolean)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.manage_manager_passkey_policy_v1(bigint,bigint,boolean,boolean) TO authenticated;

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
  RETURN jsonb_build_object('enabled', true,
    'managerPolicy', CASE WHEN public.can_manage_manager_passkey_policy_internal(v_org,p_unit)
      THEN EXISTS (SELECT FROM public.manager_passkey_policies p WHERE p.organization=v_org AND p.unit=p_unit)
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

-- SOURCE: user_permissions/organization_passkeys.sql
CREATE OR REPLACE FUNCTION public.get_organization_passkeys_v1(
 p_organization bigint,p_query text DEFAULT '',p_after uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_actor uuid:=auth.uid(); v_query text:=lower(btrim(coalesce(p_query,''))); v_result jsonb;
BEGIN
 IF public.can_manage_organization_settings(p_organization) IS NOT TRUE
    OR public.get_account_assurance_v1(p_organization) IS DISTINCT FROM 'allowed'
 THEN RAISE insufficient_privilege; END IF;
 IF public.organization_passkey_reviewer_eligible_internal(p_organization,v_actor) IS NOT TRUE THEN
   RETURN jsonb_build_object('visible',false,'enabled',false,'accounts','[]'::jsonb);
 END IF;
 IF public.organization_passkeys_enabled_internal(p_organization) IS NOT TRUE THEN
   RETURN jsonb_build_object('enabled',false,'accounts','[]'::jsonb);
 END IF;
 IF length(v_query)>200 THEN RAISE invalid_parameter_value; END IF;

 WITH accounts AS (
   SELECT i.id, nullif(btrim(concat_ws(' ',i.name,i.surname)),'') AS name, i.email_readonly AS email,
     a.assigned_at IS NOT NULL AS required, g.reviewer IS NOT NULL AS granted,
     i.id<>v_actor AND (g.reviewer IS NOT NULL
       OR public.organization_passkey_reviewer_eligible_internal(p_organization,i.id)) AS can_grant,
     r.id IS NOT NULL AS can_review, r.id AS request_id, r.requested_at, r.approved_at,
     h.replacement_expires_at AS link_expires_at
   FROM public.user_info i
   JOIN auth.users u ON u.id=i.id
   LEFT JOIN public.organization_users m ON m.organization=i.organization AND m."user"=i.id
   LEFT JOIN public.account_passkey_assignments a ON a.organization=i.organization AND a.user_id=i.id
   LEFT JOIN public.organization_passkey_recovery_reviewers g ON g.organization=i.organization AND g.reviewer=i.id
   LEFT JOIN LATERAL (
     SELECT q.id,q.requested_at,q.approved_at,q.case_id FROM public.passkey_recovery_requests q
     WHERE q.organization=p_organization AND q.target=i.id AND q.completed_at IS NULL
       AND q.superseded_at IS NULL AND q.confirmed_at IS NOT NULL
       AND (q.approved_at IS NOT NULL OR q.confirmed_at>statement_timestamp()-interval '24 hours')
       AND EXISTS (SELECT FROM public.local_passkey_reviewers_internal(p_organization,i.id) l
           WHERE l.reviewer=v_actor AND l.unit IS NULL)
     ORDER BY q.confirmed_at DESC,q.id LIMIT 1
   ) r ON true
   LEFT JOIN public.account_mfa_recovery_holds h ON h.case_id=r.case_id
   WHERE i.organization=p_organization AND NOT coalesce(m.is_hidden,false)
     AND u.deleted_at IS NULL AND NOT u.is_anonymous
     AND (a.user_id IS NOT NULL OR u.email=public.format_auth_email(p_organization,i.email_readonly))
     AND (p_after IS NULL OR i.id>p_after)
     AND (CASE WHEN v_query='' THEN a.user_id IS NOT NULL OR g.reviewer IS NOT NULL OR r.id IS NOT NULL
       ELSE position(v_query in lower(concat_ws(' ',i.name,i.surname,i.email_readonly)))>0 END)
   ORDER BY i.id LIMIT 51
 ), page AS (SELECT * FROM accounts ORDER BY id LIMIT 50)
 SELECT jsonb_build_object('enabled',true,
   'managerPolicy',EXISTS (SELECT FROM public.manager_passkey_policies p
     WHERE p.organization=p_organization AND p.unit IS NULL),
   'accounts',coalesce(
   (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM page p),'[]'::jsonb),
   'nextCursor',CASE WHEN (SELECT count(*) FROM accounts)>50 THEN (SELECT id FROM page ORDER BY id DESC LIMIT 1) END)
 INTO v_result;
 RETURN v_result;
END $$;

-- SOURCE: user_permissions/account_passkey_assignments.sql
CREATE OR REPLACE FUNCTION public.manage_account_passkey_assignment_v1(
  p_organization bigint, p_users uuid[], p_assign boolean, p_reason text, p_preview boolean DEFAULT true
)
RETURNS TABLE(user_id uuid, outcome text, assigned_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_user uuid;
  v_assigned_at timestamptz;
  v_changed_at timestamptz;
  v_email text;
  v_error text;
BEGIN
  IF public.get_account_assurance_v1(p_organization, true) IS DISTINCT FROM 'allowed'
    OR NOT public.can_manage_organization_settings(p_organization) THEN
    RAISE insufficient_privilege USING MESSAGE = 'passkey_assignment_forbidden';
  END IF;
  IF public.organization_passkeys_enabled_internal(p_organization) THEN
    PERFORM 1 FROM public.organization_users
    WHERE organization=p_organization AND "user"=auth.uid() FOR SHARE;
    PERFORM 1 FROM public.unit_users membership JOIN public.units unit ON unit.id=membership.unit
    WHERE unit.organization=p_organization AND membership."user"=auth.uid()
    ORDER BY membership.unit FOR SHARE OF membership,unit;
    IF public.organization_passkey_reviewer_eligible_internal(p_organization,auth.uid()) IS NOT TRUE THEN
      RAISE insufficient_privilege USING MESSAGE = 'passkey_assignment_forbidden';
    END IF;
  END IF;
  IF p_organization IS NULL OR p_assign IS NULL OR p_preview IS NULL
    OR coalesce(cardinality(p_users), 0) NOT BETWEEN 1 AND 100
    OR array_position(p_users, NULL) IS NOT NULL
    OR length(coalesce(btrim(p_reason),'')) > 1000 THEN
    RAISE invalid_parameter_value USING MESSAGE = 'invalid_passkey_assignment';
  END IF;

  FOR v_user IN SELECT DISTINCT candidate FROM unnest(p_users) AS candidate ORDER BY candidate LOOP
    user_id := v_user;
    assigned_at := NULL;
    SELECT profile.email_readonly INTO v_email FROM public.user_info profile
    WHERE profile.id = v_user AND profile.organization = p_organization
      AND (NOT public.organization_passkeys_enabled_internal(p_organization) OR NOT EXISTS (
        SELECT FROM public.organization_users membership
        WHERE membership.organization=p_organization AND membership."user"=v_user AND membership.is_hidden
      ))
    FOR UPDATE;
    IF NOT FOUND THEN
      outcome := 'account_not_in_organization';
      RETURN NEXT;
      CONTINUE;
    END IF;
    SELECT a.assigned_at INTO v_assigned_at FROM public.account_passkey_assignments a
    WHERE a.user_id = v_user AND a.organization = p_organization;
    assigned_at := v_assigned_at;
    v_error := public.passkey_assignment_error_internal(p_organization,v_user,v_email,p_assign);
    IF p_assign AND v_assigned_at IS NOT NULL THEN
      outcome := 'already_assigned';
    ELSIF NOT p_assign AND v_assigned_at IS NULL THEN
      outcome := 'not_assigned';
    ELSIF v_error IS NOT NULL THEN
      outcome := v_error;
    ELSIF p_preview THEN
      outcome := CASE WHEN p_assign THEN 'would_assign' ELSE 'would_remove' END;
    ELSE
      v_changed_at := clock_timestamp();
      IF p_assign THEN
        INSERT INTO public.account_passkey_assignments VALUES (v_user, p_organization, v_changed_at);
        assigned_at := v_changed_at;
        outcome := 'assigned';
      ELSE
        DELETE FROM public.account_passkey_assignments a
        WHERE a.user_id = v_user AND a.organization = p_organization;
        assigned_at := NULL;
        outcome := 'removed';
      END IF;
      INSERT INTO public.account_passkey_assignment_audit (user_id, organization, actor_id, assigned, reason, changed_at)
      VALUES (v_user, p_organization, auth.uid(), p_assign, coalesce(btrim(p_reason),''), v_changed_at);
    END IF;
    RETURN NEXT;
  END LOOP;
END $$;
