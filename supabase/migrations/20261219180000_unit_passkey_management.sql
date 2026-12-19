-- Add unit-managed passkey requirements and approved account recovery. Tenant administration defaults off.

-- SOURCE: user_permissions/account_passkey_replacement.sql
ALTER TABLE public.account_passkey_sign_in_attempts
  ADD COLUMN IF NOT EXISTS credential_id uuid;

ALTER TABLE public.account_mfa_registration_handoffs
  ADD COLUMN IF NOT EXISTS replaces_passkeys boolean NOT NULL DEFAULT false;

-- The provider commits a verified credential before returning its receipt.
-- During that interval the broker admits only the previous credentials.
CREATE TABLE IF NOT EXISTS public.account_passkey_replacement_fences (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  active_credentials uuid[] NOT NULL
);
ALTER TABLE public.account_passkey_replacement_fences ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.account_passkey_replacement_fences FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.passkey_credential_is_active_internal(p_user uuid, p_credential uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = public, extensions AS $$
  SELECT EXISTS (
    SELECT FROM auth.webauthn_credentials c
    LEFT JOIN public.account_passkey_replacement_fences fence ON fence.user_id = c.user_id
    WHERE c.user_id = p_user AND c.id = p_credential
      AND (fence.user_id IS NULL OR c.id = ANY(fence.active_credentials))
  );
$$;

-- The first required enrollment starts with password verification. Legacy
-- Gmail-only records can contain the shared placeholder instead of a password.
CREATE OR REPLACE FUNCTION public.has_usable_account_password_internal(p_user uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = public, extensions AS $$
  SELECT EXISTS (
    SELECT FROM auth.users u WHERE u.id = p_user AND u.email_confirmed_at IS NOT NULL AND u.email IS NOT NULL
      AND nullif(u.encrypted_password, '') IS NOT NULL
      AND NOT CASE WHEN left(u.encrypted_password, 7) = '$2a$06$'
        THEN u.encrypted_password = extensions.crypt('1', u.encrypted_password)
        ELSE false END
  );
$$;

CREATE OR REPLACE FUNCTION public.has_fresh_primary_passkey_internal(
  p_user uuid, p_session uuid, p_organization bigint
)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = public, extensions AS $$
  SELECT EXISTS (
    SELECT FROM auth.sessions s
    JOIN public.account_passkey_primary_proofs proof ON proof.session_id = s.id
    JOIN auth.mfa_amr_claims amr ON amr.session_id = s.id AND amr.authentication_method = 'passkey'
    WHERE s.id = p_session AND s.user_id = p_user AND proof.organization = p_organization
      AND s.oauth_client_id IS NULL
      AND (s.not_after IS NULL OR s.not_after > statement_timestamp())
      AND amr.updated_at BETWEEN statement_timestamp() - interval '300 seconds' AND statement_timestamp()
  );
$$;

CREATE OR REPLACE FUNCTION public.issue_passkey_replacement_handoff_v1(
  p_user uuid, p_session uuid, p_client_id text, p_organization bigint,
  p_origin text, p_redirect_uri text, p_method text, p_code_hash text, p_challenge text
)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
BEGIN
  PERFORM public.require_service_role();
  PERFORM 1 FROM public.user_info WHERE id = p_user AND organization = p_organization FOR UPDATE;
  IF NOT FOUND OR p_method IS DISTINCT FROM 'passkey'
    OR NOT public.has_fresh_primary_passkey_internal(p_user, p_session, p_organization)
    OR EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id = p_user)
    OR NOT EXISTS (
      SELECT FROM auth.webauthn_credentials c
      WHERE c.user_id = p_user AND public.passkey_credential_is_active_internal(p_user, c.id)
    ) THEN
    RETURN false;
  END IF;

  -- An abandoned prompt can be reopened before expiry. An in-flight provider
  -- verification keeps its reservation and may still finish.
  UPDATE public.account_mfa_registration_handoffs
  SET expires_at = clock_timestamp()
  WHERE session_id = p_session AND method = 'passkey' AND replaces_passkeys AND NOT verifying;

  IF NOT public.issue_mfa_registration_handoff_v1(
    p_user, p_session, p_client_id, p_organization, p_origin, p_redirect_uri,
    p_method, p_code_hash, p_challenge
  ) THEN RETURN false; END IF;

  UPDATE public.account_mfa_registration_handoffs
  SET replaces_passkeys = true
  WHERE session_id = p_session AND method = 'passkey' AND code_hash = p_code_hash;
  RETURN FOUND;
END $$;

REVOKE ALL ON FUNCTION
  public.passkey_credential_is_active_internal(uuid,uuid),
  public.has_fresh_primary_passkey_internal(uuid,uuid,bigint),
  public.has_usable_account_password_internal(uuid),
  public.issue_passkey_replacement_handoff_v1(uuid,uuid,text,bigint,text,text,text,text,text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION
  public.issue_passkey_replacement_handoff_v1(uuid,uuid,text,bigint,text,text,text,text,text)
  TO service_role;

-- SOURCE: user_permissions/account_passkey_assignments.sql
CREATE OR REPLACE FUNCTION public.passkey_assignment_error_internal(
  p_organization bigint, v_user uuid, v_email text, p_assign boolean
)
RETURNS text LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, extensions AS $$
BEGIN
    IF p_assign AND NOT EXISTS (
      SELECT FROM auth.users u WHERE u.id = v_user AND u.deleted_at IS NULL AND NOT u.is_anonymous
        AND (u.banned_until IS NULL OR u.banned_until <= clock_timestamp())
        AND u.email = p_organization::text || '+' || lower(btrim(v_email))
    ) THEN
      RETURN 'invalid_auth_identity';
    ELSIF p_assign AND EXISTS (SELECT FROM public.account_mfa_factor_removals r WHERE r.user_id = v_user) THEN
      RETURN 'factor_change_pending';
    ELSIF p_assign AND public.get_passkey_enrollment_origin_internal(p_organization, v_user) IS NULL THEN
      RETURN 'passkey_enrollment_channel_unavailable';
    ELSIF EXISTS (
      SELECT FROM public.account_mfa_registration_handoffs h
      WHERE h.user_id = v_user AND h.method = 'passkey' AND h.verifying AND h.expires_at > clock_timestamp()
    ) THEN
      RETURN 'passkey_registration_pending';
    END IF;
    RETURN NULL;
END $$;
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
    WHERE profile.id = v_user AND profile.organization = p_organization FOR UPDATE;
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
REVOKE ALL ON FUNCTION public.passkey_assignment_error_internal(bigint,uuid,text,boolean)
  FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: user_permissions/unit_passkeys.sql
-- A membership ends on DELETE. A later invitation must not revive its policy.
CREATE TABLE public.unit_passkey_assignments (
  unit bigint NOT NULL,
  user_id uuid NOT NULL,
  assigned_at timestamptz NOT NULL,
  PRIMARY KEY (unit, user_id),
  FOREIGN KEY (unit, user_id) REFERENCES public.unit_users(unit, "user") ON DELETE CASCADE
);
CREATE INDEX unit_passkey_assignments_user ON public.unit_passkey_assignments(user_id);
ALTER TABLE public.unit_passkey_assignments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.unit_passkey_assignments FROM PUBLIC, anon, authenticated, service_role;
ALTER TABLE public.account_passkey_assignment_audit ADD COLUMN unit bigint;

-- The rollout switch controls administration only. Hiding controls must never
-- weaken an already applied sign-in requirement.
CREATE VIEW public.effective_passkey_assignments WITH (security_invoker = true) AS
SELECT user_id, organization, min(assigned_at) AS assigned_at
FROM (
  SELECT user_id, organization, assigned_at FROM public.account_passkey_assignments
  UNION ALL
  SELECT a.user_id, u.organization, a.assigned_at
  FROM public.unit_passkey_assignments a JOIN public.units u ON u.id = a.unit
) sources GROUP BY user_id, organization;
REVOKE ALL ON public.effective_passkey_assignments FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.unit_passkeys_enabled_internal(p_organization bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
  SELECT EXISTS (SELECT FROM public.organizations
    WHERE id = p_organization AND data->'UNIT_PASSKEYS_ENABLED' = 'true'::jsonb);
$$;
REVOKE ALL ON FUNCTION public.unit_passkeys_enabled_internal(bigint) FROM PUBLIC, anon, authenticated, service_role;

-- A unit manager cannot impose an organization-wide sign-in change on a
-- tenant administrator or staff in another unit outside their authority.
CREATE OR REPLACE FUNCTION public.can_assign_unit_passkey_internal(p_unit bigint, p_organization bigint, p_user uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
  SELECT public.can_manage_unit_users(p_unit) AND (
    public.can_manage_organization_settings(p_organization) OR (
      NOT EXISTS (SELECT FROM public.organization_users WHERE "user" = p_user AND is_admin)
      AND NOT EXISTS (SELECT FROM public.unit_users m WHERE m."user" = p_user AND m.unit <> p_unit
        AND public.unit_discovery_rule(m.is_editor, m.is_manager, m.is_editor_view)
        AND NOT public.can_manage_unit_users(m.unit))
      AND NOT EXISTS (SELECT FROM public.occasion_users m JOIN public.occasions o ON o.id = m.occasion
        WHERE m."user" = p_user AND o.unit IS DISTINCT FROM p_unit
          AND public.occasion_staff_navigation_rule(m.is_manager, m.is_editor, m.is_editor_view,
            m.is_editor_order, m.is_editor_order_view)
          AND public.can_manage_unit_users(o.unit) IS NOT TRUE)
    )
  );
$$;
REVOKE ALL ON FUNCTION public.can_assign_unit_passkey_internal(bigint,bigint,uuid) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_unit_passkeys_v1(p_unit bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_org bigint;
BEGIN
  SELECT organization INTO v_org FROM public.units WHERE id = p_unit;
  IF public.can_read_unit_users(p_unit) IS NOT TRUE
    OR public.get_account_assurance_v1(v_org, false) IS DISTINCT FROM 'allowed'
    OR NOT public.unit_passkeys_enabled_internal(v_org) THEN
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
REVOKE ALL ON FUNCTION public.get_unit_passkeys_v1(bigint) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_unit_passkeys_v1(bigint) TO authenticated;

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
  IF public.can_manage_unit_users(p_unit) IS NOT TRUE OR NOT public.unit_passkeys_enabled_internal(v_org) THEN
    RAISE insufficient_privilege USING MESSAGE = 'passkey_assignment_forbidden';
  END IF;
  PERFORM FROM public.unit_users WHERE unit = p_unit AND "user" = auth.uid() FOR SHARE;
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
REVOKE ALL ON FUNCTION public.manage_unit_passkey_assignment_v1(bigint,uuid,boolean,text,boolean)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.manage_unit_passkey_assignment_v1(bigint,uuid,boolean,text,boolean) TO authenticated;

-- SOURCE: user_permissions/account_passkey_recovery.sql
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
 WHERE c.organization=p_organization AND public.unit_passkeys_enabled_internal(p_organization)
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
 IF v_origin IS NULL OR public.unit_passkeys_enabled_internal(p_org) IS NOT TRUE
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
 IF public.unit_passkeys_enabled_internal(p_organization) IS NOT TRUE OR length(p_email)>320 THEN RETURN; END IF;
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
 IF public.unit_passkeys_enabled_internal(p_organization) IS NOT TRUE OR length(p_token)<>43 THEN RETURN false; END IF;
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

-- Local authority is explicitly organization-wide. A common readable unit
-- and a live administrative role are required independently of the grant.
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
BEGIN
 SELECT * INTO r FROM public.passkey_recovery_requests WHERE id=p_request;
 IF NOT FOUND OR r.target=v_actor OR v_actor IS NULL THEN RAISE insufficient_privilege; END IF;
 SELECT organization INTO v_org FROM public.user_info WHERE id=v_actor;
 PERFORM pg_advisory_xact_lock(hashtextextended('passkey-review:'||r.organization,0));
 PERFORM 1 FROM public.user_info WHERE id=r.target AND organization=r.organization FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 PERFORM 1 FROM public.unit_users WHERE unit=p_unit AND "user" IN (v_actor,r.target) FOR SHARE;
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
   IF NOT EXISTS (SELECT FROM public.passkey_recovery_operators WHERE organization=r.organization AND reviewer=v_actor)
      OR EXISTS (SELECT FROM public.local_passkey_reviewers_internal(r.organization,r.target))
   THEN RAISE insufficient_privilege; END IF;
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
   VALUES(r.organization,r.target,v_actor,r.id,CASE WHEN p_unit IS NULL THEN 'operator_approved' ELSE 'approved' END);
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
 IF NOT FOUND OR public.unit_passkeys_enabled_internal(h.organization) IS NOT TRUE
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
 AND public.unit_passkeys_enabled_internal(p_organization)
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
 AND s.oauth_client_id IS NULL AND public.unit_passkeys_enabled_internal(r.organization);
 IF NOT FOUND THEN RETURN false; END IF;
 DELETE FROM public.existing_user_session_leases WHERE user_id=auth.uid() AND owner=p_owner;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.reserve_passkey_recovery_v1(bigint,text,text,text),
 public.bind_passkey_recovery_v1(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.reserve_passkey_recovery_v1(bigint,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.bind_passkey_recovery_v1(uuid,text) TO authenticated;

-- SOURCE: user_permissions/account_mfa_recovery.sql
CREATE OR REPLACE FUNCTION public.revoke_account_mfa_recovery_sessions_v1(p_case uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, extensions AS $$
DECLARE
  v_hold public.account_mfa_recovery_holds%rowtype;
  v_required integer;

BEGIN
  SELECT * INTO v_hold FROM public.account_mfa_recovery_holds
  WHERE case_id = p_case AND notice_id IS NOT NULL FOR UPDATE;
  IF NOT FOUND THEN RETURN false; END IF;
  v_required := CASE WHEN EXISTS (
    SELECT FROM public.passkey_recovery_requests r
    JOIN public.account_mfa_recovery_approvals a ON a.case_id=r.case_id
      AND a.reviewer=r.reviewer AND a.evidence_id=r.id
    WHERE r.case_id=p_case AND r.target=v_hold.user_id AND r.approved_at IS NOT NULL
      AND r.superseded_at IS NULL AND r.completed_at IS NULL
  ) THEN 1 WHEN v_hold.dual_approval OR public.account_recovery_needs_two_approvals_v1(v_hold.user_id)
    THEN 2 ELSE 1 END;
  IF (SELECT count(*) FROM public.account_mfa_recovery_approvals WHERE case_id = p_case) < v_required THEN
    RETURN false;
  END IF;
  UPDATE auth.refresh_tokens SET revoked = true WHERE user_id = v_hold.user_id::text AND NOT revoked;
  DELETE FROM auth.sessions WHERE user_id = v_hold.user_id;
  UPDATE public.scanner_sessions SET revoked_at = clock_timestamp()
  WHERE actor_user_id = v_hold.user_id AND revoked_at IS NULL;
  UPDATE public.account_mfa_recovery_holds SET sessions_revoked_at = clock_timestamp()
  WHERE case_id = p_case;
  RETURN true;
END $$;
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
        AND public.unit_passkeys_enabled_internal(r.organization)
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

-- SOURCE: user_permissions/session_assurance.sql
CREATE OR REPLACE FUNCTION public.get_account_assurance_v1(
  p_organization bigint DEFAULT NULL,
  p_account_security boolean DEFAULT false
)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_jwt jsonb := auth.jwt();
  v_session record;
  v_aal text := v_jwt->>'aal';
  v_now timestamptz := statement_timestamp();
  v_epoch bigint := floor(extract(epoch FROM v_now));
  v_amr jsonb := v_jwt->'amr';
  v_method text;
  v_proof_at bigint;
  v_brokered_passkey boolean := false;
  v_passkey_required boolean;
  v_enrollment_required boolean := false;
BEGIN
  IF p_account_security IS NULL
    OR v_jwt->>'role' IS DISTINCT FROM 'authenticated'
    OR v_jwt->'is_anonymous' = 'true'::jsonb
    OR coalesce(v_jwt->>'sub','') !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
    OR coalesce(v_jwt->>'session_id','') !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
    OR coalesce(v_jwt->>'exp','') !~ '^[0-9]{1,12}$'
    OR v_aal IS NULL OR v_aal NOT IN ('aal1','aal2') THEN
    RETURN 'invalid_session';
  END IF;
  IF (v_jwt->>'exp')::bigint <= v_epoch THEN
    RETURN 'invalid_session';
  END IF;

  SELECT s.*, ui.organization AS account_organization,
    voluntary.user_id IS NOT NULL AS voluntary_passkey, assignment.assigned_at
  INTO v_session
  FROM auth.sessions s
  JOIN auth.users u ON u.id = s.user_id
  JOIN public.user_info ui ON ui.id = s.user_id
  LEFT JOIN public.account_passkey_requirements voluntary ON voluntary.user_id = ui.id
  LEFT JOIN public.effective_passkey_assignments assignment
    ON assignment.user_id = ui.id AND assignment.organization = ui.organization
  WHERE s.id = (v_jwt->>'session_id')::uuid
    AND s.user_id = (v_jwt->>'sub')::uuid
    AND (p_organization IS NULL OR ui.organization = p_organization)
    AND u.deleted_at IS NULL AND NOT u.is_anonymous AND (u.banned_until IS NULL OR u.banned_until <= v_now)
    AND (s.not_after IS NULL OR s.not_after > v_now);
  IF NOT FOUND THEN
    RETURN 'invalid_session';
  END IF;
  IF EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id = v_session.user_id) THEN
    RETURN 'factor_change_pending';
  END IF;
  IF EXISTS (SELECT FROM public.account_mfa_recovery_holds h WHERE h.user_id = v_session.user_id) THEN
    RETURN 'account_recovery';
  END IF;

  v_passkey_required := v_session.voluntary_passkey OR EXISTS (
    SELECT FROM public.account_passkey_recovery_pending_login WHERE user_id=v_session.user_id
  );
  IF NOT v_passkey_required AND v_session.assigned_at IS NOT NULL
    AND (v_session.created_at IS NULL OR v_session.created_at >= v_session.assigned_at) THEN
    v_passkey_required := EXISTS (
      SELECT FROM auth.webauthn_credentials WHERE user_id = v_session.user_id
        AND public.passkey_credential_is_active_internal(user_id,id)
    );
    v_enrollment_required := NOT v_passkey_required;
  END IF;
  IF (v_passkey_required OR v_aal = 'aal1' OR p_account_security)
    AND v_amr @> '[{"method":"passkey"}]'::jsonb THEN
    SELECT EXISTS (
      SELECT FROM public.account_passkey_primary_proofs proof
      WHERE proof.session_id = v_session.id AND proof.organization = v_session.account_organization
    ) INTO v_brokered_passkey;
  END IF;

  -- The broker checks signed WebAuthn user verification and completes a bound
  -- exchange before recording this proof. GoTrue still labels this session AAL1.
  IF v_brokered_passkey AND (v_passkey_required OR v_aal = 'aal1')
    AND v_session.aal::text = v_aal AND v_session.oauth_client_id IS NULL THEN
    v_method := 'passkey';
  ELSIF v_passkey_required THEN
    RETURN 'passkey_required';
  ELSIF NOT EXISTS (
    SELECT FROM auth.mfa_factors f WHERE f.user_id = v_session.user_id
      AND f.status = 'verified' AND f.factor_type IN ('totp','phone','webauthn')
  ) THEN
    -- Also closes recovery-code AAL2 and signed AAL2 left over after removal.
    IF v_aal <> 'aal1' OR v_session.aal::text IS DISTINCT FROM 'aal1' THEN
      RETURN 'invalid_session';
    END IF;
    IF NOT p_account_security THEN
      RETURN CASE WHEN v_enrollment_required THEN 'passkey_enrollment_required' ELSE 'allowed' END;
    END IF;
    -- OTP also represents reset and internal session minting. The fallback
    -- for account security requires a recent password proof.
    v_method := 'password';
  ELSE
    IF v_aal <> 'aal2' OR v_session.aal::text IS DISTINCT FROM 'aal2' THEN
      RETURN 'mfa_required';
    END IF;
    SELECT CASE f.factor_type
      WHEN 'totp' THEN 'totp'
      WHEN 'phone' THEN 'mfa/phone'
      WHEN 'webauthn' THEN 'mfa/webauthn'
    END INTO v_method
    FROM auth.mfa_factors f
    WHERE f.id = v_session.factor_id AND f.user_id = v_session.user_id AND f.status = 'verified';
    IF v_method IS NULL THEN
      RETURN 'mfa_required';
    END IF;
  END IF;
  IF v_enrollment_required AND NOT p_account_security THEN
    RETURN 'passkey_enrollment_required';
  END IF;
  IF jsonb_typeof(v_amr) IS DISTINCT FROM 'array' THEN
    RETURN 'proof_required';
  END IF;

  SELECT max(least(
    CASE WHEN claim->>'timestamp' ~ '^[0-9]{1,12}$' THEN (claim->>'timestamp')::bigint END,
    floor(extract(epoch FROM live.updated_at))::bigint
  )) INTO v_proof_at
  FROM auth.mfa_amr_claims live
  CROSS JOIN jsonb_array_elements(v_amr) claim
  WHERE live.session_id = v_session.id
    AND live.authentication_method = v_method
    AND live.updated_at IS NOT NULL AND live.updated_at <= v_now
    AND claim->>'method' = v_method
    AND CASE WHEN claim->>'timestamp' ~ '^[0-9]{1,12}$'
      THEN (claim->>'timestamp')::bigint BETWEEN 1 AND v_epoch END;
  IF v_proof_at IS NULL THEN
    RETURN CASE WHEN v_passkey_required THEN 'passkey_required' ELSE 'proof_required' END;
  END IF;
  IF p_account_security AND (v_epoch - v_proof_at > 300 OR v_session.oauth_client_id IS NOT NULL) THEN
    RETURN 'proof_required';
  END IF;
  -- A delegating issuer uses an OTP session with a second factor. The OTP
  -- alone cannot distinguish delegation, Google, QR or email recovery.
  -- Require an explicit identifiable primary method until a broker can write
  -- the session-purpose record for these flows.
  IF p_account_security AND NOT EXISTS (
    SELECT FROM jsonb_array_elements(v_amr) claim
    JOIN auth.mfa_amr_claims live ON live.session_id = v_session.id
      AND live.authentication_method = claim->>'method'
    WHERE claim->>'method' = 'password' OR (claim->>'method' = 'passkey' AND v_brokered_passkey)
  ) THEN
    RETURN 'proof_required';
  END IF;
  RETURN CASE WHEN v_enrollment_required THEN 'passkey_enrollment_required' ELSE 'allowed' END;
END $$;
CREATE OR REPLACE FUNCTION public.enforce_account_assurance_request_v1()
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, extensions AS $$
DECLARE
  v_decision text;
  v_headers jsonb;
BEGIN
  IF current_user <> 'authenticated' THEN
    RETURN;
  END IF;
  IF current_setting('request.path',true) IN (
    '/rpc/get_account_assurance_v1', '/rpc/can_use_existing_mfa_factor_v1',
    '/rpc/get_passkey_sign_in_actor_v1', '/rpc/get_passkey_registration_actor_v1', '/rpc/get_mfa_recovery_registration_actor_v1',
    '/rpc/bind_passkey_recovery_v1'
  ) THEN
    v_headers := nullif(current_setting('request.headers',true),'')::jsonb;
    IF coalesce(v_headers->>'content-profile','public') = 'public'
      AND coalesce(v_headers->>'accept-profile','public') = 'public' THEN
      RETURN;
    END IF;
  END IF;
  v_decision := public.get_account_assurance_v1();
  IF v_decision IS DISTINCT FROM 'allowed' THEN
    RAISE insufficient_privilege USING MESSAGE = v_decision;
  END IF;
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
      IF public.unit_passkeys_enabled_internal(p_organization) IS NOT TRUE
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

-- SOURCE: user_permissions/account_passkey_registration.sql
CREATE OR REPLACE FUNCTION public.advance_passkey_registration_v1(
  p_receipt uuid, p_user uuid, p_session uuid, p_origin text,
  p_operation text, p_challenge uuid DEFAULT NULL, p_credential uuid DEFAULT NULL
)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE handoff public.account_mfa_registration_handoffs%rowtype;
BEGIN
  PERFORM public.require_service_role();
  PERFORM 1 FROM public.user_info WHERE id = p_user FOR UPDATE;
  IF NOT FOUND THEN RETURN false; END IF;
  SELECT * INTO handoff FROM public.account_mfa_registration_handoffs
  WHERE id = p_receipt AND user_id = p_user AND session_id = p_session
    AND origin = p_origin AND method = 'passkey' AND claimed_at IS NOT NULL
    AND expires_at > clock_timestamp() AND verified_at IS NULL
  FOR UPDATE;
  IF NOT FOUND THEN RETURN false; END IF;
  IF handoff.recovery_case_id IS NOT NULL THEN
    RETURN public.advance_recovery_passkey_internal(handoff, p_operation, p_challenge, p_credential);
  END IF;
  IF EXISTS (SELECT FROM public.account_mfa_recovery_holds WHERE user_id = p_user) THEN
    RETURN false;
  END IF;
  IF p_operation IN ('options', 'bind', 'verify') AND (
    EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id = p_user)
    OR handoff.replaces_passkeys IS DISTINCT FROM EXISTS (
      SELECT FROM auth.webauthn_credentials c
      WHERE c.user_id = p_user AND public.passkey_credential_is_active_internal(p_user, c.id)
    )
    OR (handoff.replaces_passkeys AND NOT public.has_fresh_primary_passkey_internal(
      p_user, p_session, handoff.organization
    ))
  ) THEN RETURN false; END IF;
  IF p_operation IN ('options', 'bind', 'verify')
    AND public.resolve_mfa_channel_policy_v1(handoff.client_id, handoff.organization, handoff.origin, handoff.redirect_uri)
          ->'methods'->'passkey' @> jsonb_build_object(
            'registration', true, 'registrationRevision', handoff.registration_revision) IS DISTINCT FROM true THEN
    RETURN false;
  END IF;

  IF handoff.required_passkey_enrollment AND p_operation IN ('options', 'bind', 'verify') AND (
    EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = p_user)
    OR NOT EXISTS (
      SELECT FROM public.effective_passkey_assignments a
      JOIN public.user_info profile ON profile.id = a.user_id AND profile.organization = a.organization
      JOIN auth.sessions s ON s.id = p_session AND s.user_id = a.user_id
      JOIN auth.mfa_amr_claims live ON live.session_id = s.id AND live.authentication_method = 'password'
      WHERE a.user_id = p_user AND a.organization = handoff.organization
        AND (s.created_at IS NULL OR s.created_at >= a.assigned_at)
        AND (s.not_after IS NULL OR s.not_after > clock_timestamp())
        AND s.oauth_client_id IS NULL
        AND live.updated_at BETWEEN clock_timestamp() - interval '300 seconds' AND clock_timestamp()
    )
  ) THEN
    RETURN false;
  END IF;

  CASE p_operation
    WHEN 'options' THEN
      IF handoff.enrollment_started_at IS NOT NULL THEN RETURN false; END IF;
      UPDATE public.account_mfa_registration_handoffs SET enrollment_started_at = clock_timestamp()
      WHERE id = handoff.id;
    WHEN 'bind' THEN
      IF p_challenge IS NULL OR handoff.enrollment_started_at IS NULL
        OR handoff.provider_challenge_id IS NOT NULL THEN RETURN false; END IF;
      UPDATE public.account_mfa_registration_handoffs SET provider_challenge_id = p_challenge
      WHERE id = handoff.id;
    WHEN 'verify' THEN
      IF p_challenge IS NULL OR handoff.provider_challenge_id IS DISTINCT FROM p_challenge
        OR handoff.verifying OR EXISTS (
          SELECT FROM public.account_mfa_registration_handoffs other
          WHERE other.user_id = p_user AND other.method = 'passkey' AND other.verifying
            AND other.expires_at > clock_timestamp()
        ) THEN RETURN false; END IF;
      INSERT INTO public.account_passkey_replacement_fences (user_id, active_credentials)
      SELECT p_user, ARRAY(SELECT c.id FROM auth.webauthn_credentials c WHERE c.user_id = p_user)
      ON CONFLICT (user_id) DO NOTHING;
      DELETE FROM auth.webauthn_credentials c
      WHERE c.user_id = p_user AND NOT public.passkey_credential_is_active_internal(p_user, c.id);
      -- Keep the reservation live throughout the bounded provider verification.
      UPDATE public.account_mfa_registration_handoffs
      SET verifying = true, expires_at = greatest(expires_at, clock_timestamp() + interval '30 seconds')
      WHERE id = handoff.id;
    WHEN 'reject' THEN
      IF p_challenge IS NULL OR handoff.provider_challenge_id IS DISTINCT FROM p_challenge
        OR NOT handoff.verifying THEN RETURN false; END IF;
      UPDATE public.account_mfa_registration_handoffs
      SET verifying = false, expires_at = clock_timestamp() WHERE id = handoff.id;
    WHEN 'finish' THEN
      IF p_challenge IS NULL OR handoff.provider_challenge_id IS DISTINCT FROM p_challenge
        OR NOT handoff.verifying OR EXISTS (
          SELECT FROM public.account_mfa_factor_removals WHERE user_id = p_user
        ) OR NOT EXISTS (
          SELECT FROM auth.webauthn_credentials c WHERE c.id = p_credential AND c.user_id = p_user
            AND NOT public.passkey_credential_is_active_internal(p_user, c.id)
        ) THEN RETURN false; END IF;
      UPDATE public.account_passkey_replacement_fences SET active_credentials = ARRAY[p_credential]
      WHERE user_id = p_user;
      IF NOT FOUND THEN RETURN false; END IF;
      DELETE FROM auth.webauthn_credentials WHERE user_id = p_user AND id <> p_credential;
      UPDATE public.account_mfa_registration_handoffs SET verifying = false, verified_at = clock_timestamp()
      WHERE id = handoff.id;
      PERFORM public.queue_account_security_enrollment_notice_v1(handoff.id, p_user, handoff.organization);
    ELSE
      RETURN false;
  END CASE;
  RETURN true;
END $$;

-- SOURCE: user_permissions/account_passkey_sign_in.sql
CREATE OR REPLACE FUNCTION public.complete_passkey_sign_in_v2(
  p_id uuid, p_origin text, p_user uuid, p_session uuid, p_code_hash text, p_sealed_session text,
  p_credential_hex text
)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE v_credential uuid;
BEGIN
  PERFORM public.require_service_role();
  IF length(p_credential_hex) > 2048 OR coalesce(p_credential_hex, '') !~ '^([0-9a-f]{2})+$' THEN
    RETURN false;
  END IF;
  PERFORM 1 FROM public.user_info WHERE id = p_user FOR UPDATE;
  IF NOT FOUND THEN RETURN false; END IF;
  SELECT id INTO v_credential FROM auth.webauthn_credentials
  WHERE user_id = p_user AND credential_id = decode(p_credential_hex, 'hex');
  IF v_credential IS NULL OR NOT public.passkey_credential_is_active_internal(p_user, v_credential)
    OR NOT public.complete_passkey_sign_in_v1(p_id, p_origin, p_user, p_session, p_code_hash, p_sealed_session)
  THEN RETURN false; END IF;
  UPDATE public.account_passkey_sign_in_attempts SET credential_id = v_credential WHERE challenge_id = p_id;
  RETURN FOUND;
END $$;
CREATE OR REPLACE FUNCTION public.exchange_passkey_sign_in_v1(
  p_client_id text, p_organization bigint, p_origin text, p_code_hash text, p_code_challenge text
)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE v_sealed text; v_session uuid;
BEGIN
  PERFORM public.require_service_role();
  DELETE FROM public.account_passkey_sign_in_attempts a
  USING auth.sessions s, public.user_info ui
  WHERE a.client_id = p_client_id AND a.organization = p_organization AND a.origin = p_origin
    AND a.code_hash = p_code_hash AND a.code_challenge = p_code_challenge
    AND a.expires_at > clock_timestamp() AND a.session_id = s.id
    AND s.user_id = ui.id AND ui.organization = a.organization
    AND s.aal::text = 'aal1' AND s.oauth_client_id IS NULL
    AND (s.not_after IS NULL OR s.not_after > clock_timestamp())
    AND EXISTS (
      SELECT FROM auth.mfa_amr_claims amr WHERE amr.session_id = s.id
        AND amr.authentication_method = 'passkey'
    )
    AND CASE WHEN a.credential_id IS NOT NULL THEN
      public.passkey_credential_is_active_internal(s.user_id, a.credential_id)
    ELSE NOT EXISTS (
      SELECT FROM public.account_passkey_replacement_fences fence WHERE fence.user_id = s.user_id
    ) END
    AND NOT EXISTS (SELECT FROM public.account_mfa_recovery_holds h WHERE h.user_id = s.user_id)
    AND public.resolve_mfa_channel_policy_v1(a.client_id, a.organization, a.origin, a.redirect_uri)
          ->'methods'->'passkey' @> jsonb_build_object('signIn', true, 'signInRevision', a.sign_in_revision)
  RETURNING a.sealed_session, s.id INTO v_sealed, v_session;
  IF v_session IS NOT NULL THEN
    INSERT INTO public.account_passkey_primary_proofs(session_id, organization) VALUES (v_session, p_organization);
    DELETE FROM public.account_passkey_recovery_pending_login
      WHERE user_id=(SELECT user_id FROM auth.sessions WHERE id=v_session);
  END IF;
  RETURN v_sealed;
END $$;
REVOKE ALL ON FUNCTION public.complete_passkey_sign_in_v2(uuid,text,uuid,uuid,text,text,text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.complete_passkey_sign_in_v2(uuid,text,uuid,uuid,text,text,text)
  TO service_role;

-- SOURCE: user_permissions/account_mfa_factor_removal.sql
CREATE OR REPLACE FUNCTION public.begin_account_passkey_removal_v1(
  p_user uuid, p_session uuid, p_credential uuid, p_password_proven boolean
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  v_profile public.user_info%rowtype;
  v_id uuid;
  v_recipient text;
BEGIN
  PERFORM public.require_service_role();
  SELECT * INTO v_profile FROM public.user_info WHERE id = p_user FOR UPDATE;
  IF NOT FOUND OR EXISTS (SELECT FROM public.account_mfa_recovery_holds WHERE user_id = p_user)
    OR NOT EXISTS (SELECT 1 WHERE public.passkey_credential_is_active_internal(p_user, p_credential))
    OR NOT EXISTS (SELECT FROM auth.sessions WHERE id = p_session AND user_id = p_user
      AND (not_after IS NULL OR not_after > clock_timestamp())) THEN
    RETURN jsonb_build_object('state', 'refused');
  END IF;
  IF EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id = p_user)
    OR EXISTS (SELECT FROM public.account_mfa_registration_handoffs h WHERE h.user_id = p_user
      AND h.method = 'passkey' AND h.verifying AND h.expires_at > clock_timestamp()) THEN
    RETURN jsonb_build_object('state', 'busy');
  END IF;
  IF NOT EXISTS (SELECT FROM auth.webauthn_credentials c WHERE c.user_id = p_user AND c.id <> p_credential
    AND public.passkey_credential_is_active_internal(p_user, c.id)) THEN
    IF EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = p_user)
      OR EXISTS (SELECT FROM public.effective_passkey_assignments
        WHERE user_id = p_user AND organization = v_profile.organization) THEN
      RETURN jsonb_build_object('state', 'last_passkey_required');
    END IF;
    IF p_password_proven IS DISTINCT FROM true OR NOT EXISTS (
      SELECT FROM auth.mfa_amr_claims WHERE session_id = p_session AND authentication_method = 'password'
        AND updated_at >= clock_timestamp() - interval '5 minutes'
    ) THEN RETURN jsonb_build_object('state', 'password_required'); END IF;
  END IF;

  v_recipient := public.get_user_delivery_email(p_user);
  IF v_recipient IS NULL THEN RETURN jsonb_build_object('state', 'refused'); END IF;
  INSERT INTO public.account_mfa_factor_removals
    (user_id, factor_id, credential_kind, organization, last_factor, recipient, affected_sessions)
  VALUES (p_user, p_credential, 'passkey', v_profile.organization, false, v_recipient, '{}')
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('state', 'reserved', 'id', v_id, 'revokesSession', true);
END $$;

-- SOURCE: user_permissions/account_passkey_required.sql
CREATE OR REPLACE FUNCTION public.set_account_passkey_required_v1(p_required boolean, p_user uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_user uuid := auth.uid();
  v_organization bigint;
BEGIN
  IF v_user IS NULL OR v_user IS DISTINCT FROM p_user OR p_required IS NULL THEN
    RAISE insufficient_privilege USING MESSAGE = 'passkey_proof_required';
  END IF;
  -- Share the per-account lock with passkey removal, then recheck the session.
  SELECT organization INTO v_organization FROM public.user_info WHERE id = v_user FOR UPDATE;
  IF v_organization IS NULL
    OR public.get_account_assurance_v1(v_organization, true) IS DISTINCT FROM 'allowed'
    OR auth.jwt()->>'aal' IS DISTINCT FROM 'aal1'
    OR NOT EXISTS (
      SELECT FROM public.account_passkey_primary_proofs
      WHERE session_id = (auth.jwt()->>'session_id')::uuid AND organization = v_organization
    ) THEN
    RAISE insufficient_privilege USING MESSAGE = 'passkey_proof_required';
  END IF;

  IF p_required THEN
    IF NOT EXISTS (SELECT FROM auth.webauthn_credentials c WHERE c.user_id = v_user
        AND public.passkey_credential_is_active_internal(v_user, c.id))
      OR NOT EXISTS (
        SELECT FROM public.external_login_clients c
        JOIN public.account_mfa_channel_methods m ON m.client_id = c.client_id AND m.method = 'passkey'
        WHERE c.organization = v_organization AND c.provisioned AND m.offer_enabled AND m.sign_in_enabled
          AND (m.registration_pilot_user IS NULL OR m.registration_pilot_user = v_user
            OR v_user = ANY(m.additional_passkey_pilot_users))
      ) THEN
      RAISE insufficient_privilege USING MESSAGE = 'passkey_sign_in_unavailable';
    END IF;
    INSERT INTO public.account_passkey_requirements (user_id) VALUES (v_user) ON CONFLICT DO NOTHING;
  ELSE
    DELETE FROM public.account_passkey_requirements WHERE user_id = v_user;
  END IF;
  RETURN p_required;
END $$;

-- SOURCE: users/existing_user_session.sql
CREATE OR REPLACE FUNCTION public.resolve_existing_user_session_v1(p_user uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_profile public.user_info%rowtype; v_auth auth.users%rowtype;
  v_voluntary boolean; v_assigned boolean;
BEGIN
  PERFORM public.require_service_role();
  SELECT * INTO v_profile FROM public.user_info WHERE id=p_user;
  SELECT * INTO v_auth FROM auth.users WHERE id=p_user;
  IF v_profile.id IS NULL OR v_auth.id IS NULL OR v_auth.deleted_at IS NOT NULL
    OR v_auth.banned_until > clock_timestamp()
    OR EXISTS (SELECT FROM public.account_mfa_recovery_holds h WHERE h.user_id = p_user)
    OR EXISTS (SELECT FROM public.account_mfa_factor_removals WHERE user_id = p_user)
    OR v_auth.email IS DISTINCT FROM public.format_auth_email(v_profile.organization,v_profile.email_readonly) THEN
    RETURN NULL;
  END IF;
  v_voluntary := EXISTS (SELECT FROM public.account_passkey_requirements WHERE user_id = p_user);
  v_assigned := EXISTS (SELECT FROM public.effective_passkey_assignments
    WHERE user_id = p_user AND organization = v_profile.organization);
  RETURN jsonb_build_object('userId', v_auth.id, 'authEmail', v_auth.email,
    'organization', v_profile.organization,
    'requiresMfa', EXISTS (SELECT FROM auth.mfa_factors WHERE user_id = p_user AND status = 'verified'),
    'requiresPasskey', v_voluntary OR v_assigned,
    'requiresPasskeyEnrollment', v_assigned AND NOT v_voluntary
      AND NOT EXISTS (SELECT FROM auth.webauthn_credentials WHERE user_id = p_user));
END $$;

-- SOURCE: user_permissions/public_auth_operation_policy.sql
CREATE OR REPLACE FUNCTION public.can_use_existing_mfa_factor_v1(p_factor uuid)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE v_decision text := public.get_account_assurance_v1();
BEGIN
  IF v_decision='account_recovery' THEN
    RETURN public.get_mfa_recovery_registration_actor_v1(NULL)
        @> '{"decision":"mfa_required","passkeyRecovery":true}'::jsonb IS TRUE
      AND EXISTS (SELECT FROM auth.mfa_factors
        WHERE id=p_factor AND user_id=auth.uid() AND status='verified'
          AND factor_type IN ('totp','webauthn'));
  END IF;
  IF v_decision IS NULL OR v_decision NOT IN ('allowed', 'mfa_required', 'proof_required') THEN
    RETURN false;
  END IF;
  RETURN EXISTS (
    SELECT FROM auth.mfa_factors
    WHERE id = p_factor AND user_id = auth.uid() AND status = 'verified'
      AND factor_type IN ('totp', 'phone', 'webauthn')
  );
END $$;

-- SOURCE: user_permissions/my_account_security.sql
-- Only the owner may inspect their proof options. Enrollment and mutations
-- independently enforce channel policy and the live account assurance check.
CREATE OR REPLACE FUNCTION public.get_my_account_security_v1(p_organization bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_user uuid := auth.uid();
BEGIN
  IF p_organization IS NULL OR public.get_account_assurance_v1(p_organization)
      IS DISTINCT FROM 'allowed' THEN
    RAISE insufficient_privilege USING MESSAGE = 'invalid_session';
  END IF;
  RETURN (
    SELECT jsonb_build_object(
      'hasPasskey', EXISTS (SELECT FROM auth.webauthn_credentials c WHERE c.user_id = v_user
        AND public.passkey_credential_is_active_internal(v_user, c.id)),
      'activePasskeyIds', ARRAY(
        SELECT c.id FROM auth.webauthn_credentials c WHERE c.user_id = v_user
          AND public.passkey_credential_is_active_internal(v_user, c.id)
      ),
      'canVerifyFactors', EXISTS (
        SELECT FROM auth.mfa_amr_claims live
        JOIN LATERAL jsonb_array_elements(auth.jwt()->'amr') claim
          ON claim->>'method' = live.authentication_method
        WHERE live.session_id = (auth.jwt()->>'session_id')::uuid
          AND (live.authentication_method = 'password' OR (
            live.authentication_method = 'passkey' AND EXISTS (
              SELECT FROM public.account_passkey_primary_proofs proof
              WHERE proof.session_id = live.session_id AND proof.organization = p_organization
            )
          ))
      ),
      'passkeyRequired', EXISTS (
        SELECT FROM public.account_passkey_requirements WHERE user_id = v_user
      ) OR EXISTS (
        SELECT FROM public.effective_passkey_assignments a
        JOIN auth.sessions s ON s.user_id = a.user_id
        WHERE a.user_id = v_user AND a.organization = p_organization
          AND s.id = (auth.jwt()->>'session_id')::uuid
          AND (s.created_at IS NULL OR s.created_at >= a.assigned_at)
      ),
      'hasPassword', public.has_usable_account_password_internal(v_user)
    ) FROM auth.users u WHERE u.id = v_user
  );
END $$;
REVOKE ALL ON FUNCTION public.get_my_account_security_v1(bigint) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_my_account_security_v1(bigint) TO authenticated;
