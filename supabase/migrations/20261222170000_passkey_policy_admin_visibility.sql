-- Separate administrative passkey controls from recovery reviewer visibility.

-- SOURCE: user_permissions/organization_passkeys.sql
CREATE OR REPLACE FUNCTION public.organization_passkey_admin_eligible_internal(p_organization bigint,p_user uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS (
   SELECT FROM public.organization_users m
   JOIN public.user_info i ON i.id=m."user" AND i.organization=m.organization
   JOIN auth.users a ON a.id=i.id
   WHERE m.organization=p_organization AND m."user"=p_user AND m.is_admin
     AND a.deleted_at IS NULL AND NOT a.is_anonymous
     AND (a.banned_until IS NULL OR a.banned_until<=statement_timestamp())
     AND a.email=public.format_auth_email(p_organization,i.email_readonly)
     AND EXISTS (
       SELECT FROM public.unit_users membership
       JOIN public.units unit ON unit.id=membership.unit AND unit.organization=p_organization
       WHERE membership."user"=p_user AND membership.is_manager AND NOT public.is_demo_unit(unit.id)
     )
 );
$$;
CREATE OR REPLACE FUNCTION public.organization_passkey_reviewer_eligible_internal(p_organization bigint,p_user uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT public.organization_passkey_admin_eligible_internal(p_organization,p_user)
   AND EXISTS (SELECT FROM public.organization_users m
     WHERE m.organization=p_organization AND m."user"=p_user AND NOT m.is_hidden);
$$;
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
     i.id<>v_actor AND public.organization_passkey_reviewer_eligible_internal(p_organization,v_actor)
       AND (g.reviewer IS NOT NULL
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
REVOKE ALL ON FUNCTION public.organization_passkey_admin_eligible_internal(bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: user_permissions/unit_passkeys.sql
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
    IF public.organization_passkey_admin_eligible_internal(p_organization,auth.uid()) IS NOT TRUE THEN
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

-- SOURCE: user_permissions/manager_passkey_policies.sql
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
