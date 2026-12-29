-- An existing unit reviewer grant must not acquire organization-wide reach.
CREATE TABLE public.organization_passkey_recovery_reviewers (
  organization bigint NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  reviewer uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  PRIMARY KEY (organization,reviewer)
);
ALTER TABLE public.organization_passkey_recovery_reviewers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.organization_passkey_recovery_reviewers FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.organization_passkeys_enabled_internal(p_organization bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS (SELECT FROM public.organizations
   WHERE id=p_organization AND data->'ORGANIZATION_PASSKEYS_ENABLED'='true'::jsonb);
$$;
REVOKE ALL ON FUNCTION public.organization_passkeys_enabled_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.managed_passkey_recovery_enabled_internal(p_organization bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT public.organization_passkeys_enabled_internal(p_organization)
     OR public.unit_passkeys_enabled_internal(p_organization);
$$;
REVOKE ALL ON FUNCTION public.managed_passkey_recovery_enabled_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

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
REVOKE ALL ON FUNCTION public.organization_passkey_admin_eligible_internal(bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.organization_passkey_reviewer_eligible_internal(p_organization bigint,p_user uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT public.organization_passkey_admin_eligible_internal(p_organization,p_user)
   AND EXISTS (SELECT FROM public.organization_users m
     WHERE m.organization=p_organization AND m."user"=p_user AND NOT m.is_hidden);
$$;
REVOKE ALL ON FUNCTION public.organization_passkey_reviewer_eligible_internal(bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;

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
REVOKE ALL ON FUNCTION public.get_organization_passkeys_v1(bigint,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_organization_passkeys_v1(bigint,text,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.set_organization_passkey_reviewer_v1(
 p_organization bigint,p_user uuid,p_grant boolean
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_actor uuid:=auth.uid();
BEGIN
 IF p_organization IS NULL OR v_actor IS NULL OR p_user IS NULL OR p_user=v_actor OR p_grant IS NULL
 THEN RAISE insufficient_privilege; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('passkey-review:'||p_organization,0));
 PERFORM 1 FROM public.organization_users
   WHERE organization=p_organization AND "user" IN (v_actor,p_user) ORDER BY "user" FOR SHARE;
 PERFORM 1 FROM public.unit_users membership JOIN public.units unit ON unit.id=membership.unit
   WHERE unit.organization=p_organization AND membership."user" IN (v_actor,p_user)
   ORDER BY membership."user",membership.unit FOR SHARE OF membership,unit;
 IF public.organization_passkeys_enabled_internal(p_organization) IS NOT TRUE
    OR public.get_account_assurance_v1(p_organization,true) IS DISTINCT FROM 'allowed'
    OR public.can_manage_organization_settings(p_organization) IS NOT TRUE
    OR public.organization_passkey_reviewer_eligible_internal(p_organization,v_actor) IS NOT TRUE
    OR (p_grant AND public.organization_passkey_reviewer_eligible_internal(p_organization,p_user) IS NOT TRUE)
 THEN RAISE insufficient_privilege; END IF;
 IF p_grant THEN
   INSERT INTO public.organization_passkey_recovery_reviewers VALUES(p_organization,p_user) ON CONFLICT DO NOTHING;
 ELSE
   DELETE FROM public.organization_passkey_recovery_reviewers WHERE organization=p_organization AND reviewer=p_user;
 END IF;
 IF FOUND THEN
   INSERT INTO public.passkey_recovery_audit(organization,target,actor,event)
   VALUES(p_organization,p_user,v_actor,CASE WHEN p_grant THEN 'grant_organization' ELSE 'revoke_organization' END);
 END IF;
END $$;
REVOKE ALL ON FUNCTION public.set_organization_passkey_reviewer_v1(bigint,uuid,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.set_organization_passkey_reviewer_v1(bigint,uuid,boolean) TO authenticated;
