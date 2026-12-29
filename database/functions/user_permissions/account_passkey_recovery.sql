-- Only confirmed email requests can become recovery holds. The original
-- operator workflow has no row in this ledger and keeps its approval policy.
CREATE TABLE public.passkey_recovery_grants (
  organization bigint NOT NULL REFERENCES public.organizations ON DELETE CASCADE,
  reviewer uuid NOT NULL REFERENCES auth.users ON DELETE CASCADE,
  PRIMARY KEY (organization, reviewer)
);
-- Provisioned by the database operator only, independently of local grants.
CREATE TABLE public.passkey_recovery_operators (
  organization bigint NOT NULL REFERENCES public.organizations ON DELETE CASCADE,
  reviewer uuid NOT NULL REFERENCES auth.users ON DELETE CASCADE,
  PRIMARY KEY (organization, reviewer)
);
CREATE TABLE public.passkey_recovery_audit (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization bigint NOT NULL, target uuid NOT NULL, actor uuid, request_id uuid,
  event text NOT NULL, happened_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE public.passkey_recovery_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization bigint NOT NULL, target uuid NOT NULL REFERENCES auth.users ON DELETE CASCADE,
  recipient text NOT NULL, requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  confirmed_at timestamptz, approved_at timestamptz, reviewer uuid,
  case_id uuid, completed_at timestamptz, superseded_at timestamptz
);
CREATE UNIQUE INDEX passkey_recovery_active ON public.passkey_recovery_requests(target)
  WHERE completed_at IS NULL AND superseded_at IS NULL AND confirmed_at IS NOT NULL;
CREATE TABLE public.passkey_recovery_challenges (
  hash text PRIMARY KEY, target uuid NOT NULL REFERENCES auth.users ON DELETE CASCADE,
  organization bigint NOT NULL, recipient text NOT NULL, sent_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  request_id uuid REFERENCES public.passkey_recovery_requests
);
CREATE INDEX passkey_recovery_rate ON public.passkey_recovery_challenges(target,sent_at);
CREATE TABLE public.account_passkey_recovery_pending_login (
  user_id uuid PRIMARY KEY REFERENCES auth.users ON DELETE CASCADE
);
ALTER TABLE public.passkey_recovery_grants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.passkey_recovery_operators ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.passkey_recovery_audit ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.passkey_recovery_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.passkey_recovery_challenges ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_passkey_recovery_pending_login ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.passkey_recovery_grants,public.passkey_recovery_operators,public.passkey_recovery_audit,
  public.passkey_recovery_requests,public.passkey_recovery_challenges,public.account_passkey_recovery_pending_login
  FROM PUBLIC,anon,authenticated,service_role;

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

-- True claims the passkey path even when throttled or delivery fails. Only an
-- ineligible account can proceed to password recovery.
CREATE OR REPLACE FUNCTION public.request_passkey_recovery_internal(p_organization bigint,p_email text)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE v_user uuid; v_address text; v_eligible boolean;
BEGIN
 IF public.managed_passkey_recovery_enabled_internal(p_organization) IS NOT TRUE OR length(p_email)>320 THEN RETURN false; END IF;
 SELECT u.id,public.get_user_delivery_email(u.id) INTO v_user,v_address
 FROM auth.users u JOIN public.user_info i ON i.id=u.id AND i.organization=p_organization
 WHERE lower(u.email)=p_organization::text||'+'||lower(btrim(p_email))
   AND u.deleted_at IS NULL AND NOT u.is_anonymous AND (u.banned_until IS NULL OR u.banned_until<=now())
 FOR UPDATE OF i;
 v_eligible := EXISTS (SELECT FROM auth.webauthn_credentials WHERE user_id=v_user)
    OR EXISTS (SELECT FROM public.passkey_recovery_requests WHERE target=v_user AND approved_at IS NOT NULL
      AND superseded_at IS NULL AND completed_at IS NULL);
 IF NOT v_eligible THEN RETURN false; END IF;
 IF v_address IS NULL OR EXISTS (
      SELECT FROM public.passkey_recovery_challenges WHERE target=v_user AND sent_at>now()-interval '1 minute'
    ) OR (SELECT count(*) FROM public.passkey_recovery_challenges WHERE target=v_user
      AND sent_at>now()-interval '1 hour')>=5 THEN RETURN true; END IF;
 PERFORM public.send_passkey_recovery_internal(p_organization,v_user,v_address);
 RETURN true;
EXCEPTION WHEN OTHERS THEN
 -- A processing error must never switch methods or change the public response.
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.request_passkey_recovery_internal(bigint,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.request_passkey_recovery_v1(p_organization bigint,p_email text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.request_passkey_recovery_internal(p_organization,p_email);
END $$;

CREATE OR REPLACE FUNCTION public.request_access_passkey_recovery_v1(p_organization bigint,p_email text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN public.request_passkey_recovery_internal(p_organization,p_email);
END $$;
REVOKE ALL ON FUNCTION public.request_access_passkey_recovery_v1(bigint,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.request_access_passkey_recovery_v1(bigint,text) TO service_role;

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

CREATE OR REPLACE FUNCTION public.is_passkey_reviewer_admin_internal(
 p_org bigint,p_user uuid,p_unit_manager boolean
) RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT p_unit_manager IS TRUE OR EXISTS (
   SELECT FROM public.organization_users o
   WHERE o.organization=p_org AND o."user"=p_user AND o.is_admin
 );
$$;
REVOKE ALL ON FUNCTION public.is_passkey_reviewer_admin_internal(bigint,uuid,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- Unit grants require a common readable unit. An explicit organization grant
-- requires a live organization administrator and has no unit dependency.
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

CREATE OR REPLACE FUNCTION public.set_passkey_reviewer_v1(p_unit bigint,p_user uuid,p_grant boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_org bigint;
BEGIN
 SELECT organization INTO v_org FROM public.units WHERE id=p_unit FOR SHARE;
 PERFORM pg_advisory_xact_lock(hashtextextended('passkey-review:'||v_org,0));
 PERFORM 1 FROM public.unit_users WHERE unit=p_unit AND "user" IN (auth.uid(),p_user) FOR SHARE;
 PERFORM 1 FROM public.organization_users WHERE organization=v_org AND "user"=auth.uid() FOR SHARE;
 IF public.unit_passkeys_enabled_internal(v_org) IS NOT TRUE OR auth.uid()=p_user OR p_grant IS NULL
 OR public.get_account_assurance_v1(v_org,true) IS DISTINCT FROM 'allowed'
 OR public.can_manage_organization_settings(v_org) IS NOT TRUE OR public.can_read_unit_users(p_unit) IS NOT TRUE
 OR NOT EXISTS (SELECT FROM public.unit_users m JOIN public.user_info i ON i.id=m."user"
   WHERE m.unit=p_unit AND i.organization=v_org AND i.id=p_user
     AND (NOT p_grant OR public.is_passkey_reviewer_admin_internal(v_org,p_user,m.is_manager)))
 OR EXISTS (SELECT FROM public.organization_users o WHERE o.organization=v_org AND o."user"=p_user AND o.is_hidden)
 THEN RAISE insufficient_privilege; END IF;
 IF p_grant THEN
   INSERT INTO public.passkey_recovery_grants VALUES(v_org,p_user) ON CONFLICT DO NOTHING;
 ELSE
   DELETE FROM public.passkey_recovery_grants WHERE organization=v_org AND reviewer=p_user;
 END IF;
 IF FOUND THEN
   INSERT INTO public.passkey_recovery_audit(organization,target,actor,event)
    VALUES(v_org,p_user,auth.uid(),CASE WHEN p_grant THEN 'grant' ELSE 'revoke' END);
 END IF;
END $$;

CREATE OR REPLACE FUNCTION public.unit_passkey_recoveries_v1(p_unit bigint)
RETURNS TABLE(user_id uuid,can_grant boolean,granted boolean,can_review boolean,
 request_id uuid,requested_at timestamptz,approved_at timestamptz,link_expires_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_org bigint; v_grant boolean;
BEGIN
 SELECT organization INTO v_org FROM public.units WHERE id=p_unit;
 IF public.unit_passkeys_enabled_internal(v_org) IS NOT TRUE OR public.can_read_unit_users(p_unit) IS NOT TRUE
    OR public.get_account_assurance_v1(v_org) IS DISTINCT FROM 'allowed' THEN RETURN; END IF;
 v_grant:=public.can_manage_organization_settings(v_org) IS TRUE;
 RETURN QUERY
 SELECT i.id,v_grant AND (g.reviewer IS NOT NULL OR
   public.is_passkey_reviewer_admin_internal(v_org,i.id,m.is_manager)),
   v_grant AND g.reviewer IS NOT NULL,a.reviewer IS NOT NULL,
 r.id,r.requested_at,r.approved_at,h.replacement_expires_at
 FROM public.unit_users m JOIN public.user_info i ON i.id=m."user" AND i.organization=v_org
 LEFT JOIN public.passkey_recovery_grants g ON g.organization=v_org AND g.reviewer=i.id
 LEFT JOIN LATERAL public.local_passkey_reviewers_internal(v_org,i.id) a ON a.reviewer=auth.uid() AND a.unit=p_unit
 LEFT JOIN public.passkey_recovery_requests r ON a.reviewer IS NOT NULL AND r.target=i.id AND r.organization=v_org
  AND r.confirmed_at IS NOT NULL AND r.completed_at IS NULL AND r.superseded_at IS NULL
  AND (r.approved_at IS NOT NULL OR r.confirmed_at>now()-interval '24 hours')
 LEFT JOIN public.account_mfa_recovery_holds h ON h.case_id=r.case_id
 WHERE m.unit=p_unit AND i.id<>auth.uid() AND (v_grant OR a.reviewer IS NOT NULL)
   AND NOT EXISTS (SELECT FROM public.organization_users o WHERE o.organization=v_org AND o."user"=i.id AND o.is_hidden);
END $$;

-- Operators obtain the request ID through verified support. A client cannot
-- nominate an operator or assert local unavailability.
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

-- The enclosing service-only broker already locked the user and validated
-- the live, claimed, unexpired receipt, its session, method and origin.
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

REVOKE ALL ON FUNCTION public.send_passkey_recovery_internal(bigint,uuid,text,uuid),
 public.advance_recovery_passkey_internal(public.account_mfa_registration_handoffs,text,uuid,uuid),
 public.local_passkey_reviewers_internal(bigint,uuid),public.passkey_recovery_origin_v1(bigint),
 public.request_passkey_recovery_v1(bigint,text),public.confirm_passkey_recovery_v1(bigint,text),
 public.set_passkey_reviewer_v1(bigint,uuid,boolean),public.unit_passkey_recoveries_v1(bigint),
 public.approve_passkey_recovery_v1(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.passkey_recovery_origin_v1(bigint),
 public.request_passkey_recovery_v1(bigint,text),public.confirm_passkey_recovery_v1(bigint,text)
 TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.set_passkey_reviewer_v1(bigint,uuid,boolean),
 public.unit_passkey_recoveries_v1(bigint),public.approve_passkey_recovery_v1(uuid,bigint) TO authenticated;

-- Serialize with all other internal generate_link callers. Replace the mailed
-- token atomically with a separate random registration code before minting.
ALTER TABLE public.passkey_recovery_requests ADD COLUMN registration_session uuid;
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
REVOKE ALL ON FUNCTION public.reserve_passkey_recovery_v1(bigint,text,text,text),
 public.bind_passkey_recovery_v1(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.reserve_passkey_recovery_v1(bigint,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.bind_passkey_recovery_v1(uuid,text) TO authenticated;
