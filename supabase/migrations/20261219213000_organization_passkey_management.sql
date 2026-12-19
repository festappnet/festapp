-- Add organization-wide passkey administration with explicit recovery reviewer grants.

-- SOURCE: user_permissions/organization_passkeys.sql
-- An existing unit reviewer grant must not acquire organization-wide reach.
CREATE TABLE public.organization_passkey_recovery_reviewers (
  organization bigint NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  reviewer uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  PRIMARY KEY (organization,reviewer)
);
ALTER TABLE public.organization_passkey_recovery_reviewers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.organization_passkey_recovery_reviewers FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.organization_passkey_reviewer_eligible_internal(p_organization bigint,p_user uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS (
   SELECT FROM public.organization_users m
   JOIN public.user_info i ON i.id=m."user" AND i.organization=m.organization
   JOIN auth.users a ON a.id=i.id
   WHERE m.organization=p_organization AND m."user"=p_user AND m.is_admin AND NOT m.is_hidden
     AND a.deleted_at IS NULL AND NOT a.is_anonymous
     AND (a.banned_until IS NULL OR a.banned_until<=statement_timestamp())
     AND a.email=public.format_auth_email(p_organization,i.email_readonly)
 );
$$;
REVOKE ALL ON FUNCTION public.organization_passkey_reviewer_eligible_internal(bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_organization_passkeys_v1(
 p_organization bigint,p_query text DEFAULT '',p_after uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_actor uuid:=auth.uid(); v_query text:=lower(btrim(coalesce(p_query,''))); v_result jsonb;
BEGIN
 IF public.can_manage_organization_settings(p_organization) IS NOT TRUE
    OR public.get_account_assurance_v1(p_organization) IS DISTINCT FROM 'allowed'
    OR public.organization_passkey_reviewer_eligible_internal(p_organization,v_actor) IS NOT TRUE
 THEN RAISE insufficient_privilege; END IF;
 IF public.unit_passkeys_enabled_internal(p_organization) IS NOT TRUE THEN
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
 SELECT jsonb_build_object('enabled',true,'accounts',coalesce(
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
 IF public.unit_passkeys_enabled_internal(p_organization) IS NOT TRUE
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

-- SOURCE: user_permissions/account_passkey_recovery.sql
CREATE OR REPLACE FUNCTION public.local_passkey_reviewers_internal(p_org bigint,p_user uuid)
RETURNS TABLE(reviewer uuid,unit bigint) LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT g.reviewer,u.id FROM public.passkey_recovery_grants g
 JOIN public.user_info i ON i.id=g.reviewer AND i.organization=g.organization
 JOIN auth.users a ON a.id=g.reviewer AND a.deleted_at IS NULL AND NOT a.is_anonymous
   AND (a.banned_until IS NULL OR a.banned_until<=statement_timestamp())
 JOIN public.unit_users m ON m."user"=g.reviewer
 JOIN public.units u ON u.id=m.unit AND u.organization=g.organization
 JOIN public.unit_users t ON t.unit=u.id AND t."user"=p_user
 WHERE g.organization=p_org AND g.reviewer<>p_user
 AND NOT EXISTS (SELECT FROM public.organization_users o WHERE o.organization=p_org AND o."user"=p_user AND o.is_hidden)
 AND public.unit_users_read_rule(m.is_manager,m.is_editor,m.is_editor_view)
 AND public.is_passkey_reviewer_admin_internal(p_org,g.reviewer,m.is_manager)
 AND NOT EXISTS (SELECT FROM public.account_mfa_recovery_holds h WHERE h.user_id=g.reviewer)
 UNION ALL
 SELECT g.reviewer,NULL::bigint FROM public.organization_passkey_recovery_reviewers g
 WHERE g.organization=p_org AND g.reviewer<>p_user
 AND public.organization_passkey_reviewer_eligible_internal(p_org,g.reviewer)
 AND EXISTS (SELECT FROM public.user_info i WHERE i.id=p_user AND i.organization=p_org)
 AND NOT EXISTS (SELECT FROM public.organization_users o WHERE o.organization=p_org AND o."user"=p_user AND o.is_hidden)
 AND NOT EXISTS (SELECT FROM public.account_mfa_recovery_holds h WHERE h.user_id=g.reviewer);
$$;
CREATE OR REPLACE FUNCTION public.approve_passkey_recovery_v1(p_request uuid,p_unit bigint DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE r public.passkey_recovery_requests%rowtype; v_actor uuid:=auth.uid(); v_org bigint; v_case uuid;
 v_organization_reviewer boolean:=false;
BEGIN
 SELECT * INTO r FROM public.passkey_recovery_requests WHERE id=p_request;
 IF NOT FOUND OR r.target=v_actor OR v_actor IS NULL THEN RAISE insufficient_privilege; END IF;
 SELECT organization INTO v_org FROM public.user_info WHERE id=v_actor;
 PERFORM pg_advisory_xact_lock(hashtextextended('passkey-review:'||r.organization,0));
 PERFORM 1 FROM public.user_info WHERE id=r.target AND organization=r.organization FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 PERFORM 1 FROM public.unit_users WHERE unit=p_unit AND "user" IN (v_actor,r.target) FOR SHARE;
 PERFORM 1 FROM public.organization_users WHERE organization=r.organization
   AND "user" IN (v_actor,r.target) ORDER BY "user" FOR SHARE;
 SELECT * INTO r FROM public.passkey_recovery_requests WHERE id=p_request FOR UPDATE;
 IF r.confirmed_at IS NULL OR r.confirmed_at<=clock_timestamp()-interval '24 hours'
   OR r.approved_at IS NOT NULL OR r.superseded_at IS NOT NULL OR r.completed_at IS NOT NULL
   OR public.unit_passkeys_enabled_internal(r.organization) IS NOT TRUE
   OR public.get_account_assurance_v1(v_org,true) IS DISTINCT FROM 'allowed'
   OR public.get_user_delivery_email(r.target) IS DISTINCT FROM r.recipient
   OR NOT EXISTS (SELECT FROM auth.users a JOIN public.user_info i ON i.id=a.id
      WHERE a.id=r.target AND a.deleted_at IS NULL AND NOT a.is_anonymous
        AND (a.banned_until IS NULL OR a.banned_until<=clock_timestamp())
        AND a.email=public.format_auth_email(r.organization,i.email_readonly))
   OR EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id=r.target)
   OR EXISTS (SELECT FROM public.account_mfa_registration_handoffs WHERE user_id=r.target
        AND verifying AND expires_at>clock_timestamp())
 THEN RAISE insufficient_privilege; END IF;
 IF p_unit IS NULL THEN
   v_organization_reviewer:=EXISTS (
     SELECT FROM public.local_passkey_reviewers_internal(r.organization,r.target)
     WHERE reviewer=v_actor AND unit IS NULL AND v_org=r.organization
   );
   IF NOT v_organization_reviewer THEN
     IF NOT EXISTS (SELECT FROM public.passkey_recovery_operators WHERE organization=r.organization AND reviewer=v_actor)
        OR EXISTS (SELECT FROM public.local_passkey_reviewers_internal(r.organization,r.target))
     THEN RAISE insufficient_privilege; END IF;
   END IF;
 ELSIF v_org IS DISTINCT FROM r.organization OR public.can_read_unit_users(p_unit) IS NOT TRUE
    OR NOT EXISTS (SELECT FROM public.local_passkey_reviewers_internal(r.organization,r.target)
      WHERE reviewer=v_actor AND unit=p_unit) THEN RAISE insufficient_privilege;
 END IF;
 v_case:=coalesce(r.case_id,r.id);
 IF r.case_id IS NULL THEN
   IF NOT EXISTS (SELECT FROM auth.webauthn_credentials WHERE user_id=r.target) THEN RAISE insufficient_privilege; END IF;
   PERFORM public.begin_account_mfa_recovery_v1(r.target,r.organization,v_case);
 ELSE
   DELETE FROM public.account_mfa_recovery_approvals WHERE case_id=v_case;
 END IF;
 UPDATE public.passkey_recovery_requests SET case_id=v_case,approved_at=clock_timestamp(),reviewer=v_actor WHERE id=r.id;
 IF NOT public.approve_account_mfa_recovery_v1(v_case,v_actor,r.id) THEN RAISE insufficient_privilege; END IF;
 IF NOT public.revoke_account_mfa_recovery_sessions_v1(v_case) THEN RAISE insufficient_privilege; END IF;
 DELETE FROM auth.webauthn_credentials WHERE user_id=r.target;
 PERFORM public.send_passkey_recovery_internal(r.organization,r.target,r.recipient,v_case);
 INSERT INTO public.passkey_recovery_audit(organization,target,actor,request_id,event)
   VALUES(r.organization,r.target,v_actor,r.id,
     CASE WHEN v_organization_reviewer THEN 'organization_approved'
          WHEN p_unit IS NULL THEN 'operator_approved' ELSE 'approved' END);
END $$;
