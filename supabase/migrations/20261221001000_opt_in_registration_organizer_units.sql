-- Provision organizer units during public registration only for opted-in organizations.

-- SOURCE: users/provision_registration_organizer_unit_v1.sql
CREATE OR REPLACE FUNCTION public.provision_registration_organizer_unit_v1(
    p_user uuid, p_organization bigint, p_email text, p_title text
)
RETURNS void
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
    v_unit bigint;
BEGIN
    IF NOT EXISTS (
        SELECT FROM public.organizations
        WHERE id = p_organization
          AND data->'IS_REGISTRATION_UNIT_CREATION_ENABLED' = 'true'::jsonb
          AND data->>'IS_UNIT_CREATION_ENABLED' = 'true'
    ) THEN
        RETURN;
    END IF;

    PERFORM public.admit_unit_creation_v1(p_user, p_organization);

    INSERT INTO public.units (title, organization, data)
    VALUES (
        coalesce(nullif(btrim(p_title), ''), 'Moje akce'),
        p_organization,
        jsonb_build_object('reply_to', lower(btrim(p_email)), 'timezone', 'Europe/Prague')
    )
    RETURNING id INTO v_unit;

    INSERT INTO public.unit_users (unit, "user", is_manager, is_editor, is_editor_view)
    VALUES (v_unit, p_user, true, true, true);
END;
$$;

REVOKE ALL ON FUNCTION public.provision_registration_organizer_unit_v1(uuid,bigint,text,text)
    FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: users/create_user_from_registration.sql
CREATE OR REPLACE FUNCTION public.create_user_from_registration(
    org bigint,
    email text,
    password text,
    data jsonb,
    unit_title text DEFAULT 'Moje akce'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    is_registration_enabled BOOLEAN;
    new_user_id uuid;
BEGIN
    -- Retrieve IS_REGISTRATION_ENABLED value from organizations.data JSON
    SELECT (organizations.data->>'IS_REGISTRATION_ENABLED')::boolean
      INTO is_registration_enabled
    FROM organizations
    WHERE id = org;

    -- Public registration policy is independent of any caller's manager roles.
    IF is_registration_enabled IS DISTINCT FROM true THEN
        RETURN jsonb_build_object('code', 403, 'error', 'Registration is disabled for this organization');
    END IF;

    -- Call the PURE function to create the user
    BEGIN
        new_user_id := public.create_user_in_organization_with_data_pure(org, email, password, data);
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM <> 'SIGN_IN_EMAIL_ALREADY_EXISTS' THEN RAISE; END IF;
        RETURN jsonb_build_object('code', 409, 'email', lower(btrim(email)));
    END;

    PERFORM public.provision_registration_organizer_unit_v1(new_user_id, org, email, unit_title);
    RETURN jsonb_build_object('code', 200, 'id', new_user_id);
END;
$$;

REVOKE ALL ON FUNCTION public.create_user_from_registration(bigint,text,text,jsonb,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.create_user_from_registration(bigint,text,text,jsonb,text) TO service_role;

-- SOURCE: users/google_auth.sql
CREATE OR REPLACE FUNCTION public.google_auth_transition_v1(p_operation text,p_attempt uuid,p_secret_hash text,p_payload jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE a public.external_login_attempts%rowtype; c public.external_login_clients%rowtype;
  v_user uuid; v_existing uuid; v_target jsonb; v_status text; v_signup boolean;
BEGIN
  PERFORM public.require_service_role();
  IF p_operation='start' THEN
    SELECT * INTO c FROM public.external_login_clients WHERE client_id=p_payload->>'clientId' AND enabled;
    IF c.client_id IS NULL OR c.organization IS DISTINCT FROM (p_payload->>'organization')::bigint
      OR c.origin IS DISTINCT FROM p_payload->>'origin' THEN RAISE EXCEPTION 'provider_unavailable'; END IF;
    INSERT INTO public.external_login_attempts(id,client_id,organization,intent,status,challenge,state_hash,nonce_hash,bootstrap_hash,verifier_encrypted)
    VALUES(p_attempt,c.client_id,c.organization,coalesce(p_payload->>'intent','login'),'created',p_payload->>'challenge',p_payload->>'stateHash',p_payload->>'nonceHash',p_secret_hash,p_payload->>'verifierEncrypted') RETURNING * INTO a;
    RETURN to_jsonb(a)||jsonb_build_object('redirectUri',c.redirect_uri,'origin',c.origin);
  END IF;
  SELECT * INTO a FROM public.external_login_attempts WHERE id=p_attempt FOR UPDATE;
  IF a.id IS NULL OR a.expires_at<=clock_timestamp() THEN RAISE EXCEPTION 'attempt_expired'; END IF;
  SELECT * INTO c FROM public.external_login_clients WHERE client_id=a.client_id AND enabled;
  IF c.client_id IS NULL THEN RAISE EXCEPTION 'provider_unavailable'; END IF;
  IF p_operation='bootstrap' THEN
    IF a.status<>'created' OR a.bootstrap_hash IS DISTINCT FROM p_secret_hash THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
    UPDATE public.external_login_attempts SET status='bootstrapped',bootstrap_hash=NULL,browser_hash=p_payload->>'browserHash' WHERE id=a.id RETURNING * INTO a;
  ELSIF p_operation='provider' THEN
    IF a.status<>'bootstrapped' OR a.state_hash IS DISTINCT FROM p_secret_hash
       OR a.browser_hash IS DISTINCT FROM p_payload->>'browserHash' THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
    IF p_payload->>'issuer' <> 'https://accounts.google.com' OR coalesce(p_payload->>'subject','')='' THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
    UPDATE public.external_login_attempts SET status='provider_verified',issuer=p_payload->>'issuer',subject=p_payload->>'subject',
      email=lower(btrim(p_payload->>'email')),proposed_name=p_payload->>'name',mailbox_verified=(p_payload->>'mailboxVerified')::boolean,
      handoff_hash=p_payload->>'handoffHash',handoff_expires_at=clock_timestamp()+interval '60 seconds',verifier_encrypted=NULL
    WHERE id=a.id RETURNING * INTO a;
  ELSIF p_operation='claim' THEN
    IF a.status<>'provider_verified' OR a.handoff_hash IS DISTINCT FROM p_secret_hash
      OR a.handoff_expires_at<=clock_timestamp() OR a.challenge IS DISTINCT FROM p_payload->>'challenge' THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
    SELECT user_id INTO v_user FROM public.external_login_identities WHERE organization=a.organization AND issuer=a.issuer AND subject=a.subject;
    IF v_user IS NOT NULL THEN
      IF public.resolve_existing_user_session_v1(v_user) IS NULL THEN RAISE EXCEPTION 'account_identity_inconsistent'; END IF;
      v_status := CASE WHEN a.intent='unlink' OR (public.resolve_existing_user_session_v1(v_user)->>'requiresMfa')::boolean IS TRUE THEN 'awaiting_account_proof' ELSE 'ready' END;
    ELSE
      IF a.intent='unlink' THEN RAISE EXCEPTION 'account_proof_failed'; END IF;
      SELECT (data->>'IS_REGISTRATION_ENABLED')::boolean IS TRUE INTO v_signup FROM public.organizations WHERE id=a.organization;
      IF public.lookup_sign_in_email_internal(a.organization,a.email)->>'status' <> 'absent' OR v_signup IS DISTINCT FROM true THEN v_status := 'awaiting_account_proof';
      ELSE v_status := 'awaiting_profile'; END IF;
    END IF;
    UPDATE public.external_login_attempts SET status=v_status,target_user=v_user,handoff_hash=NULL,continuation_hash=p_payload->>'continuationHash'
    WHERE id=a.id RETURNING * INTO a;
  ELSE
    IF a.continuation_hash IS DISTINCT FROM p_secret_hash OR a.challenge IS DISTINCT FROM p_payload->>'challenge' THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
    IF p_operation='mfa_begin' THEN
      IF a.status NOT IN ('awaiting_account_proof','awaiting_profile') THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      v_user := (p_payload->>'provenUser')::uuid;
      v_target := public.resolve_existing_user_session_v1(v_user);
      IF v_target IS NULL OR (v_target->>'organization')::bigint<>a.organization
        OR (a.target_user IS NOT NULL AND a.target_user<>v_user) THEN RAISE EXCEPTION 'account_proof_failed'; END IF;
      UPDATE public.external_login_attempts SET status='awaiting_mfa',mfa_user=v_user,
        mfa_session_encrypted=p_payload->>'sessionEncrypted',continuation_hash=p_payload->>'continuationHash' WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='mfa_proven' THEN
      IF a.status<>'awaiting_mfa' OR a.mfa_user IS DISTINCT FROM (p_payload->>'provenUser')::uuid THEN RAISE EXCEPTION 'account_proof_failed'; END IF;
      UPDATE public.external_login_attempts SET status='awaiting_account_proof',mfa_session_encrypted=NULL WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='mailbox_send' THEN
      IF a.status<>'awaiting_profile' OR a.mailbox_verified OR a.mailbox_hash IS NOT NULL THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      UPDATE public.external_login_attempts SET mailbox_hash=p_payload->>'mailboxHash' WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='mailbox_verify' THEN
      IF a.status<>'awaiting_profile' OR a.mailbox_tries>=5 THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      UPDATE public.external_login_attempts SET mailbox_tries=mailbox_tries+1,mailbox_verified=(mailbox_hash IS NOT NULL AND mailbox_hash=p_payload->>'mailboxHash'),
        continuation_hash=p_payload->>'continuationHash' WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='unlink' THEN
      IF a.intent<>'unlink' OR a.status<>'awaiting_account_proof' OR a.target_user IS DISTINCT FROM (p_payload->>'provenUser')::uuid
        OR public.resolve_existing_user_session_v1(a.target_user) IS NULL THEN RAISE EXCEPTION 'account_proof_failed'; END IF;
      DELETE FROM public.external_login_identities WHERE organization=a.organization AND user_id=a.target_user AND issuer=a.issuer AND subject=a.subject;
      IF NOT FOUND THEN RAISE EXCEPTION 'identity_already_linked'; END IF;
      DELETE FROM public.external_login_attempts WHERE id<>a.id AND organization=a.organization AND (target_user=a.target_user OR (issuer=a.issuer AND subject=a.subject));
      UPDATE public.external_login_attempts SET status='consumed',continuation_hash=NULL WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation IN ('link','register') THEN
      IF a.intent<>'login' THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      IF a.status NOT IN ('awaiting_account_proof','awaiting_profile') THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('user-sign-in-email:'||a.organization::text,0));
      IF p_operation='link' THEN
        v_user := (p_payload->>'provenUser')::uuid;
        v_target := public.resolve_existing_user_session_v1(v_user);
        IF v_target IS NULL OR (v_target->>'organization')::bigint<>a.organization OR (a.target_user IS NOT NULL AND a.target_user<>v_user) THEN RAISE EXCEPTION 'account_proof_failed'; END IF;
      ELSE
        SELECT (data->>'IS_REGISTRATION_ENABLED')::boolean IS TRUE INTO v_signup FROM public.organizations WHERE id=a.organization FOR SHARE;
        IF v_signup IS DISTINCT FROM true THEN RAISE EXCEPTION 'registration_disabled'; END IF;
        IF NOT a.mailbox_verified THEN RAISE EXCEPTION 'mailbox_proof_required'; END IF;
        IF public.lookup_sign_in_email_internal(a.organization,a.email)->>'status' <> 'absent' THEN
          UPDATE public.external_login_attempts SET status='awaiting_account_proof',continuation_hash=p_payload->>'continuationHash' WHERE id=a.id RETURNING * INTO a;
          RETURN to_jsonb(a)||jsonb_build_object('redirectUri',c.redirect_uri,'origin',c.origin);
        END IF;
        IF coalesce(p_payload#>>'{profile,name}','')='' OR coalesce(p_payload#>>'{profile,surname}','')=''
          OR p_payload->>'consent' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'profile_required'; END IF;
        v_user := public.create_user_in_organization_with_data_pure(a.organization,a.email,p_payload->>'password',p_payload->'profile');
        PERFORM public.provision_registration_organizer_unit_v1(v_user,a.organization,a.email,p_payload->>'unitTitle');
      END IF;
      SELECT user_id INTO v_existing FROM public.external_login_identities WHERE organization=a.organization AND issuer=a.issuer AND subject=a.subject;
      IF v_existing IS NOT NULL AND v_existing<>v_user THEN RAISE EXCEPTION 'identity_already_linked'; END IF;
      IF EXISTS(SELECT 1 FROM public.external_login_identities WHERE organization=a.organization AND user_id=v_user AND subject<>a.subject) THEN RAISE EXCEPTION 'identity_already_linked'; END IF;
      INSERT INTO public.external_login_identities(organization,user_id,issuer,subject) VALUES(a.organization,v_user,a.issuer,a.subject)
        ON CONFLICT(organization,provider,issuer,subject) DO NOTHING;
      UPDATE public.external_login_attempts SET status='ready',target_user=v_user,continuation_hash=p_payload->>'continuationHash' WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='issue' THEN
      IF a.status<>'ready' OR NOT EXISTS(SELECT 1 FROM public.external_login_identities WHERE organization=a.organization AND user_id=a.target_user AND issuer=a.issuer AND subject=a.subject)
        THEN RAISE EXCEPTION 'invalid_provider_proof'; END IF;
      UPDATE public.external_login_attempts SET status='issuing' WHERE id=a.id RETURNING * INTO a;
    ELSIF p_operation='finish' THEN
      IF a.status<>'issuing' OR NOT EXISTS(SELECT 1 FROM public.external_login_identities WHERE organization=a.organization AND user_id=a.target_user AND issuer=a.issuer AND subject=a.subject)
        OR public.resolve_existing_user_session_v1(a.target_user) IS NULL THEN RAISE EXCEPTION 'account_identity_inconsistent'; END IF;
      UPDATE public.external_login_attempts SET status='consumed',continuation_hash=NULL,mailbox_hash=NULL,browser_hash=NULL WHERE id=a.id RETURNING * INTO a;
    ELSE RAISE EXCEPTION 'invalid_operation'; END IF;
  END IF;
  RETURN to_jsonb(a)||jsonb_build_object('redirectUri',c.redirect_uri,'origin',c.origin);
END $$;
