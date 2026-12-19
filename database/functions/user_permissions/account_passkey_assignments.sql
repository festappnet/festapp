-- Assignment applies to new Auth sessions and has its own lifecycle.
CREATE TABLE public.account_passkey_assignments (
  user_id uuid NOT NULL REFERENCES public.user_info(id) ON DELETE CASCADE,
  organization bigint NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  assigned_at timestamptz NOT NULL,
  PRIMARY KEY (user_id, organization)
);

CREATE TABLE public.account_passkey_assignment_audit (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id uuid NOT NULL,
  organization bigint NOT NULL,
  actor_id uuid NOT NULL,
  assigned boolean NOT NULL,
  reason text NOT NULL,
  changed_at timestamptz NOT NULL
);

ALTER TABLE public.account_mfa_registration_handoffs
  ADD COLUMN required_passkey_enrollment boolean NOT NULL DEFAULT false;

ALTER TABLE public.account_passkey_assignments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_passkey_assignment_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.account_passkey_assignments, public.account_passkey_assignment_audit
  FROM PUBLIC, anon, authenticated, service_role;

-- The web login is the enrollment route for sign-in-only clients. Use one
-- channel that supports the entire enrollment and sign-in round trip.
CREATE OR REPLACE FUNCTION public.get_passkey_enrollment_origin_internal(p_organization bigint, p_user uuid)
RETURNS text LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
  SELECT c.origin
  FROM public.external_login_clients c
  JOIN public.account_mfa_channel_methods m ON m.client_id = c.client_id AND m.method = 'passkey'
  JOIN public.organizations o ON o.id = c.organization
  WHERE c.organization = p_organization AND c.provisioned AND c.platform = 'web'
    AND c.origin = rtrim(o.data->>'DEFAULT_URL', '/') AND c.origin LIKE 'https://%'
    AND c.redirect_uri = c.origin || '/google-auth'
    AND m.offer_enabled AND m.registration_enabled AND m.sign_in_enabled
    AND (m.registration_pilot_user IS NULL OR m.registration_pilot_user = p_user
      OR p_user = ANY(m.additional_passkey_pilot_users))
  ORDER BY c.client_id LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_passkey_enrollment_origin_internal(bigint,uuid)
  FROM PUBLIC, anon, authenticated, service_role;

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
REVOKE ALL ON FUNCTION public.passkey_assignment_error_internal(bigint,uuid,text,boolean)
  FROM PUBLIC, anon, authenticated, service_role;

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

REVOKE ALL ON FUNCTION public.manage_account_passkey_assignment_v1(bigint,uuid[],boolean,text,boolean)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.manage_account_passkey_assignment_v1(bigint,uuid[],boolean,text,boolean) TO authenticated;
