DO $$
DECLARE
  org bigint;
  other_org bigint;
  admin_id uuid;
  admin_session uuid := gen_random_uuid();
  older_id uuid;
  newer_id uuid;
  middle_id uuid;
  other_id uuid;
  plus_id uuid;
  newer_factor uuid := gen_random_uuid();
  older_session uuid := gen_random_uuid();
  newer_session uuid := gen_random_uuid();
  newer_hash text;
  claims jsonb;
  candidate record;
BEGIN
  INSERT INTO public.organizations(title, data)
    VALUES ('Gmail account merge fixture', '{"DEFAULT_LANGUAGE":"cs"}') RETURNING id INTO org;
  INSERT INTO public.organizations(title) VALUES ('Other Gmail merge organization') RETURNING id INTO other_org;
  INSERT INTO public.sign_in_email_domain_rules(organization, domain, rule, enabled)
    VALUES(org, 'gmail.com', 'ignore_local_dots', false);
  admin_id := public.create_user_in_organization_with_data_pure(org, 'admin@example.org', 'admin-fixture-password', '{}');
  older_id := public.create_user_in_organization_with_data_pure(org, 'merge.dotted@gmail.com', 'older-fixture-password', '{}');
  middle_id := public.create_user_in_organization_with_data_pure(org, 'm.ergedotted@gmail.com', 'middle-fixture-password', '{}');
  newer_id := public.create_user_in_organization_with_data_pure(org, 'mergedotted@gmail.com', 'newer-fixture-password', '{}');
  plus_id := public.create_user_in_organization_with_data_pure(org, 'mergedotted+1@gmail.com', 'plus-fixture-password', '{}');
  other_id := public.create_user_in_organization_with_data_pure(other_org, 'me.rgedotted@gmail.com', 'other-fixture-password', '{}');
  UPDATE auth.users SET created_at = now() - interval '1 day' WHERE id = older_id;
  UPDATE auth.users SET created_at = now() - interval '12 hours' WHERE id = middle_id;
  SELECT encrypted_password INTO newer_hash FROM auth.users WHERE id = newer_id;
  INSERT INTO public.organization_users ("user", organization, is_admin)
    VALUES (admin_id, org, true), (older_id, org, true), (newer_id, org, false);
  INSERT INTO auth.sessions(id, user_id, aal) VALUES
    (admin_session, admin_id, 'aal1'), (older_session, older_id, 'aal1'), (newer_session, newer_id, 'aal1');
  UPDATE public.sign_in_email_domain_rules SET enabled = true WHERE organization = org;
  UPDATE public.email_capacity SET paused = true;

  claims := jsonb_build_object('role', 'authenticated',
    'aal', 'aal1', 'exp', floor(extract(epoch FROM now() + interval '1 hour')));
  PERFORM set_config('request.jwt.claims', (claims || jsonb_build_object('sub', newer_id, 'session_id', newer_session))::text, true);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.merge_organization_gmail_accounts_v1(org, newer_id, ARRAY[older_id, middle_id]);
    RAISE EXCEPTION 'a regular member merged organization accounts';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RESET ROLE;

  INSERT INTO auth.mfa_factors (id, user_id, factor_type, status, created_at, updated_at)
    VALUES (newer_factor, newer_id, 'totp', 'verified', now(), now());

  PERFORM set_config('request.jwt.claims', (claims || jsonb_build_object('sub', admin_id, 'session_id', admin_session))::text, true);
  SET LOCAL ROLE authenticated;
  SELECT * INTO candidate FROM public.find_organization_gmail_accounts_v1(org, '  MERGEDOT.TED@gmail.com ');
  PERFORM assert_true(candidate.can_merge, 'eligible Gmail group');
  PERFORM assert_eq(candidate.retained_user::text, newer_id::text, 'newest account identified');
  PERFORM assert_true(candidate.retired_users = ARRAY[middle_id, older_id], 'all dotted variants found');
  PERFORM assert_eq((SELECT count(*) FROM public.find_organization_gmail_accounts_v1(org, 'mergedotted+1@gmail.com')),
    0::bigint, 'plus addresses are not included');
  BEGIN
    PERFORM public.merge_organization_gmail_accounts_v1(org, newer_id, ARRAY[older_id]);
    RAISE EXCEPTION 'a stale partial selection was merged';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'gmail_merge_group_unavailable' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM public.merge_organization_gmail_accounts_v1(org, newer_id, ARRAY[other_id, middle_id]);
    RAISE EXCEPTION 'an account from another organization was merged';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'gmail_merge_group_unavailable' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM public.merge_organization_gmail_accounts_v1(org, older_id, ARRAY[newer_id, middle_id]);
    RAISE EXCEPTION 'the newer account was retired';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'gmail_merge_group_unavailable' THEN RAISE; END IF;
  END;
  PERFORM public.merge_organization_gmail_accounts_v1(org, newer_id, ARRAY[older_id, middle_id]);
  PERFORM public.merge_organization_gmail_accounts_v1(org, newer_id, ARRAY[older_id, middle_id]);
  SELECT * INTO candidate FROM public.find_organization_gmail_accounts_v1(org, 'merge.dotted@gmail.com');
  PERFORM assert_true(NOT candidate.can_merge AND cardinality(candidate.retired_users) = 0, 'group is no longer actionable');
  RESET ROLE;

  PERFORM assert_eq(public.lookup_sign_in_email_internal(org, 'merge.dotted@gmail.com')->>'userId', newer_id::text, 'older variant resolves to newer account');
  PERFORM assert_eq(public.lookup_sign_in_email_internal(org, 'm.ergedotted@gmail.com')->>'userId', newer_id::text, 'third variant resolves to newer account');
  PERFORM assert_eq(public.lookup_sign_in_email_internal(org, 'mergedotted@gmail.com')->>'userId', newer_id::text, 'newer variant keeps newer account');
  PERFORM assert_eq(public.lookup_sign_in_email_internal(other_org, 'me.rgedotted@gmail.com')->>'userId', other_id::text, 'other tenant unchanged');
  PERFORM assert_eq(public.lookup_sign_in_email_internal(org, 'mergedotted+1@gmail.com')->>'userId', plus_id::text, 'plus address unchanged');
  PERFORM set_config('request.jwt.claims', '{"role":"service_role"}', true);
  PERFORM assert_eq(public.resolve_password_sign_in_alias_v1(org, 'merge.dotted@gmail.com')->>'requiresMfa', 'true', 'the retired alias still requires the retained account MFA');
  PERFORM assert_true((SELECT encrypted_password = newer_hash FROM auth.users WHERE id = newer_id), 'newer credential was preserved');
  PERFORM assert_true((SELECT NOT is_admin FROM public.organization_users WHERE "user" = newer_id AND organization = org), 'newer account did not inherit old privileges');
  PERFORM assert_true((SELECT email IS NULL AND encrypted_password IS NULL AND banned_until = 'infinity' FROM auth.users WHERE id = older_id), 'outdated login was retired');
  PERFORM assert_eq((SELECT count(*) FROM auth.sessions WHERE id = older_session), 0::bigint, 'older session revoked');
  PERFORM assert_eq((SELECT count(*) FROM auth.sessions WHERE id = newer_session), 1::bigint, 'newer session retained');
  PERFORM assert_eq((SELECT count(*) FROM public.email_messages WHERE organization = org AND code = 'GMAIL_ACCOUNT_MERGED'
    AND recipient = 'mergedotted@gmail.com' AND tracking_policy = 'disabled'), 1::bigint, 'one notification for the shared mailbox');
END $$;
