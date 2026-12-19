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
     AND EXISTS (
       SELECT FROM public.unit_users membership
       JOIN public.units unit ON unit.id=membership.unit AND unit.organization=p_organization
       WHERE membership."user"=p_user AND membership.is_manager AND NOT public.is_demo_unit(unit.id)
     )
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

-- SOURCE: user_permissions/account_passkey_recovery.sql
CREATE OR REPLACE FUNCTION public.passkey_recovery_origin_v1(p_organization bigint)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT c.origin FROM public.external_login_clients c
 JOIN public.account_mfa_channel_methods m ON m.client_id=c.client_id AND m.method='passkey'
 JOIN public.organizations o ON o.id=c.organization
 WHERE c.organization=p_organization AND public.managed_passkey_recovery_enabled_internal(p_organization)
 AND c.provisioned AND c.platform='web' AND c.origin=rtrim(o.data->>'DEFAULT_URL','/')
 AND c.origin LIKE 'https://%' AND c.redirect_uri=c.origin||'/google-auth'
 AND m.offer_enabled AND m.registration_enabled AND m.sign_in_enabled LIMIT 1;
$$;
CREATE OR REPLACE FUNCTION public.send_passkey_recovery_internal(
  p_org bigint,p_user uuid,p_address text,p_case uuid DEFAULT NULL
) RETURNS text LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 v_origin text := public.get_passkey_enrollment_origin_internal(p_org,p_user);
 v_code text := translate(rtrim(encode(gen_random_bytes(32),'base64'),'='),'+/','-_');
 v_hash text := encode(digest(v_code,'sha256'),'hex');
 v_message jsonb;
BEGIN
 IF v_origin IS NULL OR public.managed_passkey_recovery_enabled_internal(p_org) IS NOT TRUE
    OR p_address IS DISTINCT FROM public.get_user_delivery_email(p_user) OR p_address IS NULL THEN
   RAISE EXCEPTION 'invalid_recovery_scope';
 END IF;
 IF p_case IS NULL THEN
   INSERT INTO public.passkey_recovery_challenges(hash,organization,target,recipient)
     VALUES(v_hash,p_org,p_user,p_address);
 ELSE
   -- Invalidate any previous receipt, including an abandoned provider attempt.
   IF EXISTS (SELECT FROM public.account_mfa_registration_handoffs
      WHERE recovery_case_id=p_case AND verifying AND expires_at>clock_timestamp()) THEN
     RAISE EXCEPTION 'registration_in_progress';
   END IF;
   DELETE FROM public.account_mfa_registration_handoffs WHERE recovery_case_id=p_case;
   UPDATE public.passkey_recovery_requests SET registration_session=NULL WHERE case_id=p_case AND completed_at IS NULL;
   UPDATE public.account_mfa_recovery_holds SET replacement_code_hash=v_hash,
     replacement_expires_at=clock_timestamp()+interval '15 minutes', replacement_session_id=NULL
     WHERE case_id=p_case AND user_id=p_user AND sessions_revoked_at IS NOT NULL;
   IF NOT FOUND THEN RAISE EXCEPTION 'invalid_recovery_scope'; END IF;
 END IF;
 v_message := public.enqueue_email('custom',jsonb_build_object('organization',p_org),p_address,
    jsonb_build_object('lang',(SELECT data->>'DEFAULT_LANGUAGE' FROM public.organizations WHERE id=p_org),
      'link',v_origin||'/login#'||CASE WHEN p_case IS NULL THEN 'confirm-key=' ELSE 'replace-key=' END||v_code),
    'passkey-recovery:'||v_hash,CASE WHEN p_case IS NULL THEN 'PASSKEY_RECOVERY_CONFIRM' ELSE 'PASSKEY_RECOVERY_REPLACE' END,now(),clock_timestamp()+interval '15 minutes');
 UPDATE public.email_messages SET tracking_policy='disabled' WHERE message_id=(v_message->>'message_id')::uuid;
 IF NOT FOUND THEN RAISE EXCEPTION 'recovery_notice_unavailable'; END IF;
 RETURN v_hash;
END $$;
CREATE OR REPLACE FUNCTION public.request_passkey_recovery_v1(p_organization bigint,p_email text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_user uuid; v_address text;
BEGIN
 IF public.managed_passkey_recovery_enabled_internal(p_organization) IS NOT TRUE OR length(p_email)>320 THEN RETURN; END IF;
 SELECT u.id,public.get_user_delivery_email(u.id) INTO v_user,v_address
 FROM auth.users u JOIN public.user_info i ON i.id=u.id AND i.organization=p_organization
 WHERE lower(u.email)=p_organization::text||'+'||lower(btrim(p_email))
   AND u.deleted_at IS NULL AND NOT u.is_anonymous AND (u.banned_until IS NULL OR u.banned_until<=now())
 FOR UPDATE OF i;
 IF v_address IS NULL OR NOT (EXISTS (SELECT FROM auth.webauthn_credentials WHERE user_id=v_user)
    OR EXISTS (SELECT FROM public.passkey_recovery_requests WHERE target=v_user AND approved_at IS NOT NULL
      AND superseded_at IS NULL AND completed_at IS NULL)) OR EXISTS (
      SELECT FROM public.passkey_recovery_challenges WHERE target=v_user AND sent_at>now()-interval '1 minute'
    ) OR (SELECT count(*) FROM public.passkey_recovery_challenges WHERE target=v_user
      AND sent_at>now()-interval '1 hour')>=5 THEN RETURN; END IF;
 PERFORM public.send_passkey_recovery_internal(p_organization,v_user,v_address);
EXCEPTION WHEN OTHERS THEN
 -- No account, disabled channel, throttling and queue failure have one public response.
 RETURN;
END $$;
CREATE OR REPLACE FUNCTION public.confirm_passkey_recovery_v1(p_organization bigint,p_token text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE c public.passkey_recovery_challenges%rowtype; r public.passkey_recovery_requests%rowtype;
BEGIN
 IF public.managed_passkey_recovery_enabled_internal(p_organization) IS NOT TRUE OR length(p_token)<>43 THEN RETURN false; END IF;
 SELECT * INTO c FROM public.passkey_recovery_challenges WHERE hash=encode(digest(p_token,'sha256'),'hex')
  AND organization=p_organization AND request_id IS NULL;
 IF NOT FOUND THEN RETURN false; END IF;
 PERFORM 1 FROM public.user_info WHERE id=c.target AND organization=p_organization FOR UPDATE;
 IF NOT FOUND OR c.recipient IS DISTINCT FROM public.get_user_delivery_email(c.target)
    OR EXISTS (SELECT FROM public.passkey_recovery_requests q WHERE q.target=c.target AND q.completed_at>=c.sent_at)
 THEN RETURN false; END IF;
 SELECT * INTO r FROM public.passkey_recovery_requests WHERE target=c.target
   AND superseded_at IS NULL AND completed_at IS NULL FOR UPDATE;
 IF r.id IS NULL OR r.recipient<>c.recipient OR
    coalesce(r.approved_at,r.confirmed_at)<clock_timestamp()-interval '24 hours' THEN
   IF NOT EXISTS (SELECT FROM auth.webauthn_credentials WHERE user_id=c.target)
      AND r.case_id IS NULL THEN RETURN false; END IF;
   UPDATE public.passkey_recovery_requests SET superseded_at=clock_timestamp() WHERE id=r.id;
   INSERT INTO public.passkey_recovery_requests(organization,target,recipient,requested_at,confirmed_at,case_id)
     VALUES(p_organization,c.target,c.recipient,c.sent_at,clock_timestamp(),r.case_id) RETURNING * INTO r;
 END IF;
 UPDATE public.passkey_recovery_challenges SET request_id=r.id
   WHERE hash=c.hash AND request_id IS NULL AND sent_at>clock_timestamp()-interval '15 minutes';
 IF NOT FOUND THEN RAISE EXCEPTION 'invalid_recovery_confirmation'; END IF;
 IF r.approved_at IS NOT NULL THEN
   PERFORM public.send_passkey_recovery_internal(p_organization,c.target,c.recipient,r.case_id);
 END IF;
 INSERT INTO public.passkey_recovery_audit(organization,target,request_id,event)
   VALUES(p_organization,c.target,r.id,CASE WHEN r.approved_at IS NULL THEN 'confirmed' ELSE 'reissued' END);
 RETURN true;
EXCEPTION WHEN raise_exception THEN RETURN false;
END $$;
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
 AND public.unit_passkeys_enabled_internal(p_org)
 AND NOT EXISTS (SELECT FROM public.organization_users o WHERE o.organization=p_org AND o."user"=p_user AND o.is_hidden)
 AND public.unit_users_read_rule(m.is_manager,m.is_editor,m.is_editor_view)
 AND public.is_passkey_reviewer_admin_internal(p_org,g.reviewer,m.is_manager)
 AND NOT EXISTS (SELECT FROM public.account_mfa_recovery_holds h WHERE h.user_id=g.reviewer)
 UNION ALL
 SELECT g.reviewer,NULL::bigint FROM public.organization_passkey_recovery_reviewers g
 WHERE g.organization=p_org AND g.reviewer<>p_user
 AND public.organization_passkeys_enabled_internal(p_org)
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
 IF p_unit IS NULL THEN
   PERFORM 1 FROM public.unit_users membership JOIN public.units unit ON unit.id=membership.unit
   WHERE unit.organization=r.organization AND membership."user"=v_actor
   ORDER BY membership.unit FOR SHARE OF membership,unit;
 END IF;
 SELECT * INTO r FROM public.passkey_recovery_requests WHERE id=p_request FOR UPDATE;
 IF r.confirmed_at IS NULL OR r.confirmed_at<=clock_timestamp()-interval '24 hours'
   OR r.approved_at IS NOT NULL OR r.superseded_at IS NOT NULL OR r.completed_at IS NOT NULL
   OR public.managed_passkey_recovery_enabled_internal(r.organization) IS NOT TRUE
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
CREATE OR REPLACE FUNCTION public.advance_recovery_passkey_internal(
 h public.account_mfa_registration_handoffs,p_operation text,p_challenge uuid,p_credential uuid
) RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE r public.passkey_recovery_requests%rowtype;
BEGIN
 SELECT q.* INTO r FROM public.passkey_recovery_requests q
 JOIN public.account_mfa_recovery_holds l ON l.case_id=q.case_id AND l.user_id=q.target
 WHERE q.case_id=h.recovery_case_id AND q.target=h.user_id AND q.organization=h.organization
   AND q.registration_session=h.session_id AND l.replacement_session_id=h.session_id
   AND l.replacement_expires_at>clock_timestamp()
   AND q.approved_at>clock_timestamp()-interval '24 hours' AND q.completed_at IS NULL AND q.superseded_at IS NULL
   AND q.recipient=public.get_user_delivery_email(q.target) FOR UPDATE OF q,l;
 IF NOT FOUND OR public.managed_passkey_recovery_enabled_internal(h.organization) IS NOT TRUE
    OR h.origin IS DISTINCT FROM public.get_passkey_enrollment_origin_internal(h.organization,h.user_id)
    OR public.resolve_mfa_channel_policy_v1(h.client_id,h.organization,h.origin,h.redirect_uri)
      ->'methods'->'passkey' @> jsonb_build_object('registration',true,'registrationRevision',h.registration_revision)
      IS DISTINCT FROM true THEN RETURN false; END IF;
 CASE p_operation
   WHEN 'options' THEN
     IF h.enrollment_started_at IS NOT NULL THEN RETURN false; END IF;
     UPDATE public.account_mfa_registration_handoffs SET enrollment_started_at=clock_timestamp() WHERE id=h.id;
   WHEN 'bind' THEN
     IF p_challenge IS NULL OR h.enrollment_started_at IS NULL OR h.provider_challenge_id IS NOT NULL THEN RETURN false; END IF;
     UPDATE public.account_mfa_registration_handoffs SET provider_challenge_id=p_challenge WHERE id=h.id;
   WHEN 'verify' THEN
     IF p_challenge IS NULL OR h.provider_challenge_id IS DISTINCT FROM p_challenge OR h.verifying THEN RETURN false; END IF;
     UPDATE public.account_mfa_registration_handoffs SET verifying=true,
       expires_at=greatest(expires_at,clock_timestamp()+interval '30 seconds') WHERE id=h.id;
   WHEN 'finish' THEN
     IF p_challenge IS NULL OR h.provider_challenge_id IS DISTINCT FROM p_challenge OR NOT h.verifying
       OR NOT EXISTS (SELECT FROM auth.webauthn_credentials WHERE id=p_credential AND user_id=h.user_id)
     THEN RETURN false; END IF;
     DELETE FROM auth.webauthn_credentials WHERE user_id=h.user_id AND id<>p_credential;
     DELETE FROM public.account_passkey_replacement_fences WHERE user_id=h.user_id;
     UPDATE public.account_mfa_registration_handoffs SET verified_at=clock_timestamp(),verifying=false WHERE id=h.id;
     PERFORM public.queue_account_security_enrollment_notice_v1(h.id,h.user_id,h.organization);
     IF NOT public.revoke_account_mfa_recovery_sessions_v1(r.case_id) THEN RAISE insufficient_privilege; END IF;
     INSERT INTO public.account_passkey_recovery_pending_login VALUES(h.user_id) ON CONFLICT DO NOTHING;
     UPDATE public.passkey_recovery_requests SET completed_at=clock_timestamp() WHERE id=r.id;
     INSERT INTO public.passkey_recovery_audit(organization,target,request_id,event)
       VALUES(r.organization,r.target,r.id,'registered');
     DELETE FROM public.account_mfa_recovery_holds WHERE case_id=r.case_id;
   ELSE RETURN false;
 END CASE;
 RETURN true;
END $$;
CREATE OR REPLACE FUNCTION public.reserve_passkey_recovery_v1(
 p_organization bigint,p_origin text,p_hash text,p_next_hash text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE r public.passkey_recovery_requests%rowtype; owner_id uuid:=gen_random_uuid(); address text;
BEGIN
 PERFORM public.require_service_role();
 SELECT q.* INTO r FROM public.account_mfa_recovery_holds h
 JOIN public.passkey_recovery_requests q ON q.case_id=h.case_id AND q.target=h.user_id
 WHERE h.replacement_code_hash=p_hash AND h.replacement_expires_at>clock_timestamp()
 AND h.organization=p_organization AND q.organization=p_organization AND h.replacement_session_id IS NULL
 AND q.superseded_at IS NULL AND q.completed_at IS NULL AND q.approved_at>clock_timestamp()-interval '24 hours'
 AND public.managed_passkey_recovery_enabled_internal(p_organization)
 AND public.get_passkey_enrollment_origin_internal(p_organization,q.target)=p_origin
 AND public.get_user_delivery_email(q.target)=q.recipient FOR UPDATE OF q,h;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT a.email INTO address FROM auth.users a JOIN public.user_info i ON i.id=a.id
 WHERE a.id=r.target AND i.organization=p_organization AND a.deleted_at IS NULL AND NOT a.is_anonymous
 AND (a.banned_until IS NULL OR a.banned_until<=clock_timestamp())
 AND a.email=public.format_auth_email(p_organization,i.email_readonly);
 IF NOT FOUND THEN RETURN NULL; END IF;
 INSERT INTO public.existing_user_session_leases(user_id,owner,expires_at)
 VALUES(r.target,owner_id,clock_timestamp()+interval '120 seconds')
 ON CONFLICT(user_id) DO UPDATE SET owner=excluded.owner,expires_at=excluded.expires_at
 WHERE existing_user_session_leases.expires_at<=clock_timestamp();
 IF NOT FOUND THEN RETURN NULL; END IF;
 UPDATE public.account_mfa_recovery_holds SET replacement_code_hash=p_next_hash WHERE case_id=r.case_id;
 RETURN jsonb_build_object('owner',owner_id,'userId',r.target,'email',address);
END $$;
CREATE OR REPLACE FUNCTION public.bind_passkey_recovery_v1(p_owner uuid,p_hash text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_session uuid:=(auth.jwt()->>'session_id')::uuid;
BEGIN
 IF public.get_account_assurance_v1() IS DISTINCT FROM 'account_recovery' THEN RETURN false; END IF;
 UPDATE public.passkey_recovery_requests r SET registration_session=v_session
 FROM public.account_mfa_recovery_holds h,public.existing_user_session_leases l,auth.sessions s
 WHERE r.target=auth.uid() AND h.user_id=r.target AND h.case_id=r.case_id AND h.replacement_code_hash=p_hash
 AND h.replacement_expires_at>clock_timestamp() AND r.superseded_at IS NULL AND r.completed_at IS NULL
 AND l.user_id=r.target AND l.owner=p_owner AND l.expires_at>clock_timestamp()
 AND s.id=v_session AND s.user_id=r.target AND s.created_at>=h.sessions_revoked_at AND s.aal::text='aal1'
 AND s.oauth_client_id IS NULL AND public.managed_passkey_recovery_enabled_internal(r.organization);
 IF NOT FOUND THEN RETURN false; END IF;
 DELETE FROM public.existing_user_session_leases WHERE user_id=auth.uid() AND owner=p_owner;
 RETURN true;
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
    OR coalesce(length(btrim(p_reason)), 0) NOT BETWEEN 1 AND 1000 THEN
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
      VALUES (v_user, p_organization, auth.uid(), p_assign, btrim(p_reason), v_changed_at);
    END IF;
    RETURN NEXT;
  END LOOP;
END $$;

-- SOURCE: user_permissions/account_mfa_recovery.sql
CREATE OR REPLACE FUNCTION public.get_mfa_recovery_registration_actor_v1(p_organization bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_jwt jsonb := auth.jwt();
  v_hold public.account_mfa_recovery_holds%rowtype;
  v_session auth.sessions%rowtype;
BEGIN
  IF public.get_account_assurance_v1(p_organization) IS DISTINCT FROM 'account_recovery' THEN
    RETURN NULL;
  END IF;
  SELECT * INTO v_hold FROM public.account_mfa_recovery_holds WHERE user_id = auth.uid();
  SELECT * INTO v_session FROM auth.sessions WHERE id = (v_jwt->>'session_id')::uuid;
  IF v_jwt->>'aal' IS DISTINCT FROM v_session.aal::text THEN RETURN NULL; END IF;
  IF EXISTS (SELECT FROM public.passkey_recovery_requests r
      WHERE r.case_id=v_hold.case_id AND r.registration_session=v_session.id
        AND r.target=v_session.user_id AND r.organization=v_hold.organization
        AND r.recipient=public.get_user_delivery_email(r.target)
        AND r.approved_at>statement_timestamp()-interval '24 hours'
        AND r.superseded_at IS NULL AND r.completed_at IS NULL
        AND public.managed_passkey_recovery_enabled_internal(r.organization)
        AND v_hold.replacement_expires_at>statement_timestamp()
        AND (v_hold.replacement_session_id IS NULL OR v_hold.replacement_session_id=v_session.id)) THEN
    -- The approved link is scoped to one held session. For accounts with
    -- MFA, the same session must also prove a currently verified factor.
    IF EXISTS (SELECT FROM auth.mfa_factors WHERE user_id=auth.uid() AND status='verified'
        AND factor_type IN ('totp','webauthn','phone')) THEN
      IF v_session.aal::text='aal1' THEN
        RETURN jsonb_build_object('decision','mfa_required','passkeyRecovery',true);
      END IF;
      IF v_session.aal::text IS DISTINCT FROM 'aal2' OR NOT EXISTS (
        SELECT FROM auth.mfa_factors f JOIN auth.mfa_amr_claims m ON m.session_id=v_session.id
        WHERE f.user_id=auth.uid() AND f.id=v_session.factor_id AND f.status='verified'
          AND f.factor_type IN ('totp','webauthn')
          AND m.authentication_method=CASE WHEN f.factor_type='totp' THEN 'totp' ELSE 'mfa/webauthn' END
          AND v_jwt->'amr' @> jsonb_build_array(jsonb_build_object('method',m.authentication_method))
          AND m.updated_at BETWEEN v_hold.sessions_revoked_at AND statement_timestamp()
      ) THEN RETURN NULL; END IF;
    ELSIF v_session.aal::text IS DISTINCT FROM 'aal1' THEN RETURN NULL;
    END IF;
    RETURN jsonb_build_object('decision','allowed','userId',auth.uid(),'sessionId',v_session.id,
      'organization',v_hold.organization,'passkeyRecovery',true);
  END IF;
  IF EXISTS (SELECT FROM public.passkey_recovery_requests WHERE case_id=v_hold.case_id) THEN RETURN NULL; END IF;
  IF v_hold.case_id IS NULL OR v_hold.sessions_revoked_at IS NULL
    OR v_hold.replacement_expires_at IS NULL OR v_hold.replacement_expires_at <= statement_timestamp()
    OR v_session.aal::text IS DISTINCT FROM 'aal1' OR v_session.created_at < v_hold.sessions_revoked_at
    OR (v_hold.replacement_session_id IS NOT NULL AND v_hold.replacement_session_id <> v_session.id)
    OR NOT EXISTS (
      SELECT FROM auth.mfa_amr_claims amr WHERE amr.session_id = v_session.id
        AND amr.authentication_method = 'password'
        AND amr.updated_at >= v_hold.sessions_revoked_at
        AND amr.updated_at >= statement_timestamp() - interval '5 minutes'
    ) OR v_jwt->'amr' @> '[{"method":"password"}]'::jsonb IS DISTINCT FROM true THEN
    RETURN NULL;
  END IF;
  RETURN jsonb_build_object('decision', 'allowed', 'userId', auth.uid(), 'sessionId', v_session.id);
END $$;

-- SOURCE: user_permissions/account_mfa_registration_handoff.sql
CREATE OR REPLACE FUNCTION public.issue_mfa_registration_handoff_v1(
  p_user uuid, p_session uuid, p_client_id text, p_organization bigint,
  p_origin text, p_redirect_uri text, p_method text, p_code_hash text, p_challenge text, p_recovery_hash text DEFAULT NULL
)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE v_policy jsonb; v_id uuid; v_recovery uuid; v_enrollment boolean := false;
BEGIN
  PERFORM public.require_service_role();
  IF p_method IS NULL OR p_method NOT IN ('totp', 'webauthn', 'passkey') THEN
    RETURN false;
  END IF;
  IF p_recovery_hash IS NOT NULL THEN
    SELECT case_id INTO v_recovery FROM public.account_mfa_recovery_holds
    WHERE user_id = p_user AND organization = p_organization
      AND sessions_revoked_at IS NOT NULL AND replacement_session_id IS NULL
      AND replacement_code_hash = p_recovery_hash AND replacement_expires_at > clock_timestamp()
    FOR UPDATE;
    IF v_recovery IS NULL THEN RETURN false; END IF;
    IF p_method = 'passkey' THEN
      IF public.managed_passkey_recovery_enabled_internal(p_organization) IS NOT TRUE
        OR p_origin IS DISTINCT FROM public.get_passkey_enrollment_origin_internal(p_organization,p_user)
        OR NOT EXISTS (SELECT FROM public.passkey_recovery_requests r
          WHERE r.case_id=v_recovery AND r.registration_session=p_session AND r.target=p_user AND r.organization=p_organization
            AND r.superseded_at IS NULL AND r.completed_at IS NULL
            AND r.approved_at>clock_timestamp()-interval '24 hours'
            AND r.recipient=public.get_user_delivery_email(p_user))
      THEN RETURN false; END IF;
    ELSIF EXISTS (SELECT FROM public.passkey_recovery_requests WHERE case_id=v_recovery) THEN
      RETURN false;
    END IF;
  ELSIF EXISTS (SELECT FROM public.account_mfa_recovery_holds WHERE user_id = p_user) THEN
    RETURN false;
  END IF;
  IF p_method = 'passkey' AND v_recovery IS NULL THEN
    PERFORM 1 FROM public.user_info WHERE id = p_user AND organization = p_organization FOR UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;
    SELECT EXISTS (
      SELECT FROM public.effective_passkey_assignments a
      JOIN auth.sessions s ON s.id = p_session AND s.user_id = a.user_id
      WHERE a.user_id = p_user AND a.organization = p_organization
        AND (s.created_at IS NULL OR s.created_at >= a.assigned_at)
    ) INTO v_enrollment;
    IF v_enrollment AND NOT EXISTS (
      SELECT FROM auth.webauthn_credentials c WHERE c.user_id = p_user
        AND public.passkey_credential_is_active_internal(p_user, c.id)
    ) THEN
      IF EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = p_user)
        OR NOT EXISTS (
          SELECT FROM auth.mfa_amr_claims live WHERE live.session_id = p_session
            AND live.authentication_method = 'password'
            AND live.updated_at BETWEEN clock_timestamp() - interval '300 seconds' AND clock_timestamp()
        ) THEN
        RETURN false;
      END IF;
    ELSE
      v_enrollment := false;
    END IF;
  END IF;
  v_policy := public.resolve_mfa_channel_policy_v1(p_client_id, p_organization, p_origin, p_redirect_uri);
  IF v_policy->'methods'->p_method->'registration' IS DISTINCT FROM 'true'::jsonb
    OR (v_recovery IS NULL AND NOT public.mfa_registration_actor_matches_v1(v_policy->'methods'->p_method, p_user))
    OR NOT EXISTS (
      SELECT FROM auth.sessions session
      JOIN public.user_info profile ON profile.id = session.user_id
      WHERE session.id = p_session AND session.user_id = p_user
        AND profile.organization = p_organization
        AND (session.not_after IS NULL OR session.not_after > clock_timestamp())
    ) THEN
    RETURN false;
  END IF;
  INSERT INTO public.account_mfa_registration_handoffs (
    user_id, session_id, client_id, organization, origin, redirect_uri,
    method, code_hash, registration_revision, challenge, expires_at, recovery_case_id, required_passkey_enrollment
  ) VALUES (
    p_user, p_session, p_client_id, p_organization, p_origin, p_redirect_uri,
    p_method, p_code_hash, (v_policy->'methods'->p_method->>'registrationRevision')::bigint,
    p_challenge, clock_timestamp() + interval '90 seconds', v_recovery, v_enrollment
  )
  ON CONFLICT (session_id, method) DO UPDATE SET
    id = gen_random_uuid(),
    client_id = excluded.client_id,
    organization = excluded.organization,
    origin = excluded.origin,
    redirect_uri = excluded.redirect_uri,
    code_hash = excluded.code_hash,
    registration_revision = excluded.registration_revision,
    challenge = excluded.challenge,
    expires_at = excluded.expires_at,
    claimed_at = NULL,
    enrollment_started_at = NULL,
    factor_id = NULL,
    provider_challenge_id = NULL,
    recovery_case_id = excluded.recovery_case_id,
    required_passkey_enrollment = excluded.required_passkey_enrollment,
    replaces_passkeys = false,
    verifying = false,
    verified_at = NULL
  WHERE account_mfa_registration_handoffs.expires_at <= clock_timestamp()
    OR (excluded.required_passkey_enrollment AND account_mfa_registration_handoffs.required_passkey_enrollment
      AND NOT account_mfa_registration_handoffs.verifying)
  RETURNING id INTO v_id;
  IF v_id IS NOT NULL AND v_recovery IS NOT NULL THEN
    UPDATE public.account_mfa_recovery_holds SET replacement_code_hash = NULL, replacement_session_id = p_session
    WHERE case_id = v_recovery;
  END IF;
  RETURN v_id IS NOT NULL;
END $$;
