-- Extend passkey policy scopes with cumulative editor and reader requirements.

-- SOURCE: user_permissions/manager_passkey_policies.sql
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
CREATE OR REPLACE FUNCTION public.manager_passkey_subjects_internal(
 p_organization bigint, p_unit bigint
)
RETURNS TABLE(user_id uuid,email text)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
 SELECT r.user_id,r.email FROM public.passkey_policy_unit_roles_internal(p_organization,p_unit) r
 WHERE r.access_level=1;
$$;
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
  SELECT count(*) INTO v_count FROM public.passkey_policy_unit_roles_internal(p_organization,p_unit) s
    WHERE s.access_level <= v_level;
  IF p_access_level IS NOT NULL THEN
    -- A dynamic policy must also allow enrollment for managers appointed later.
    IF public.get_passkey_enrollment_origin_internal(p_organization,NULL) IS NULL THEN
      RETURN jsonb_build_object('outcome','passkey_enrollment_channel_unavailable');
    END IF;
    SELECT count(*) INTO v_blocked
    FROM public.passkey_policy_unit_roles_internal(p_organization,p_unit) s
    WHERE s.access_level <= v_level AND (public.passkey_assignment_error_internal(p_organization,s.user_id,s.email,true) IS NOT NULL
      OR (NOT public.has_usable_account_password_internal(s.user_id) AND NOT EXISTS (
        SELECT FROM auth.webauthn_credentials c WHERE c.user_id = s.user_id
          AND public.passkey_credential_is_active_internal(s.user_id,c.id)
      )));
    IF v_blocked > 0 THEN
      RETURN jsonb_build_object('outcome','passkey_initial_proof_unavailable','blockedCount',v_blocked);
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
REVOKE ALL ON FUNCTION public.passkey_policy_unit_roles_internal(bigint,bigint)
 FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.manage_passkey_role_policy_v2(bigint,bigint,text,boolean)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.manage_passkey_role_policy_v2(bigint,bigint,text,boolean) TO authenticated;

-- SOURCE: user_permissions/passkey_role_policy_storage.sql
ALTER TABLE public.manager_passkey_policies
 ADD COLUMN editor_assigned_at timestamptz,
 ADD COLUMN reader_assigned_at timestamptz,
 ADD CONSTRAINT manager_passkey_reader_includes_editor CHECK (reader_assigned_at IS NULL OR editor_assigned_at IS NOT NULL);

ALTER TABLE public.manager_passkey_policy_audit
 ADD COLUMN access_level text CHECK (access_level IN ('manager','editor','reader'));

CREATE OR REPLACE VIEW public.manager_passkey_assignments WITH (security_invoker = true) AS
SELECT subject.user_id,policy.organization,requirement.assigned_at,policy.unit
FROM public.manager_passkey_policies policy
CROSS JOIN LATERAL public.passkey_policy_unit_roles_internal(policy.organization,policy.unit) subject
CROSS JOIN LATERAL (VALUES (CASE subject.access_level WHEN 1 THEN policy.assigned_at
 WHEN 2 THEN policy.editor_assigned_at WHEN 3 THEN policy.reader_assigned_at END)) requirement(assigned_at)
WHERE requirement.assigned_at IS NOT NULL;
REVOKE ALL ON public.manager_passkey_assignments FROM PUBLIC, anon, authenticated, service_role;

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

-- SOURCE: user_permissions/organization_passkeys.sql
CREATE OR REPLACE FUNCTION public.get_organization_passkeys_v1(
 p_organization bigint,p_query text DEFAULT '',p_after uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_actor uuid:=auth.uid(); v_query text:=lower(btrim(coalesce(p_query,''))); v_result jsonb;
BEGIN
 IF public.can_manage_organization_settings(p_organization) IS NOT TRUE
    OR public.get_account_assurance_v1(p_organization) IS DISTINCT FROM 'allowed'
 THEN RAISE insufficient_privilege; END IF;
 IF public.organization_passkey_admin_eligible_internal(p_organization,v_actor) IS NOT TRUE THEN
   RETURN jsonb_build_object('visible',false,'enabled',false,'accounts','[]'::jsonb);
 END IF;
 IF public.organization_passkeys_enabled_internal(p_organization) IS NOT TRUE THEN
   RETURN jsonb_build_object('enabled',false,'accounts','[]'::jsonb);
 END IF;
 IF length(v_query)>200 THEN RAISE invalid_parameter_value; END IF;

 WITH accounts AS (
   SELECT i.id, nullif(btrim(concat_ws(' ',i.name,i.surname)),'') AS name, i.email_readonly AS email,
     a.assigned_at IS NOT NULL AS required, g.reviewer IS NOT NULL AS granted,
     inherited.user_id IS NOT NULL AS "requiredByPolicy",
     i.id<>v_actor AND public.organization_passkey_reviewer_eligible_internal(p_organization,v_actor)
       AND (g.reviewer IS NOT NULL
       OR public.organization_passkey_reviewer_eligible_internal(p_organization,i.id)) AS can_grant,
     r.id IS NOT NULL AS can_review, r.id AS request_id, r.requested_at, r.approved_at,
     h.replacement_expires_at AS link_expires_at
   FROM public.user_info i
   JOIN auth.users u ON u.id=i.id
   LEFT JOIN public.organization_users m ON m.organization=i.organization AND m."user"=i.id
   LEFT JOIN public.account_passkey_assignments a ON a.organization=i.organization AND a.user_id=i.id
   LEFT JOIN (SELECT DISTINCT user_id FROM public.manager_passkey_assignments
     WHERE organization=p_organization AND unit IS NULL) inherited ON inherited.user_id=i.id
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
     AND (CASE WHEN v_query='' THEN a.user_id IS NOT NULL OR inherited.user_id IS NOT NULL OR g.reviewer IS NOT NULL OR r.id IS NOT NULL
       ELSE position(v_query in lower(concat_ws(' ',i.name,i.surname,i.email_readonly)))>0 END)
   ORDER BY i.id LIMIT 51
 ), page AS (SELECT * FROM accounts ORDER BY id LIMIT 50)
 SELECT jsonb_build_object('enabled',true,
   'managerPolicy',EXISTS (SELECT FROM public.manager_passkey_policies p
     WHERE p.organization=p_organization AND p.unit IS NULL),
   'managerPolicyRole',(SELECT CASE WHEN p.reader_assigned_at IS NOT NULL THEN 'reader'
      WHEN p.editor_assigned_at IS NOT NULL THEN 'editor' ELSE 'manager' END
      FROM public.manager_passkey_policies p WHERE p.organization=p_organization AND p.unit IS NULL),
   'accounts',coalesce(
   (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM page p),'[]'::jsonb),
   'nextCursor',CASE WHEN (SELECT count(*) FROM accounts)>50 THEN (SELECT id FROM page ORDER BY id DESC LIMIT 1) END)
 INTO v_result;
 RETURN v_result;
END $$;
