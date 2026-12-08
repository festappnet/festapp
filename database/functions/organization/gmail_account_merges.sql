CREATE TABLE IF NOT EXISTS public.organization_gmail_account_merges (
  organization bigint NOT NULL,
  retired_user uuid PRIMARY KEY,
  retained_user uuid NOT NULL,
  retired_email text NOT NULL,
  retained_email text NOT NULL,
  actor uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (retired_user <> retained_user)
);
ALTER TABLE public.organization_gmail_account_merges ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.organization_gmail_account_merges FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.find_organization_gmail_accounts_v1(p_organization bigint, p_email text)
RETURNS TABLE (
  retained_user uuid, retained_email text, retired_users uuid[], retired_emails text[], can_merge boolean
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_key text := public.sign_in_email_dot_key_internal(p_email);
BEGIN
  IF public.can_manage_organization_settings(p_organization) IS NOT TRUE
     OR public.get_account_assurance_v1() IS DISTINCT FROM 'allowed' THEN
    RAISE insufficient_privilege;
  END IF;
  IF split_part(v_key, '@', 2) IS DISTINCT FROM 'gmail.com' THEN RETURN; END IF;

  RETURN QUERY
  WITH profiles AS (
    SELECT p.id, lower(btrim(p.email_readonly)) AS email, a.created_at,
      a.email = public.format_auth_email(p_organization, p.email_readonly)
        AND a.deleted_at IS NULL AND NOT a.is_anonymous AS matching_auth,
      a.email_confirmed_at IS NOT NULL AND nullif(a.encrypted_password, '') IS NOT NULL
        AND (a.banned_until IS NULL OR a.banned_until <= now())
        AND NOT CASE WHEN left(a.encrypted_password, 7) = '$2a$06$'
          THEN a.encrypted_password = extensions.crypt('1', a.encrypted_password)
          ELSE false END AS password_ready
    FROM public.user_info p
    LEFT JOIN auth.users a ON a.id = p.id
    WHERE p.organization = p_organization
      AND p.email_readonly IS NOT NULL
      AND public.sign_in_email_dot_key_internal(p.email_readonly) = v_key
  ), matches AS (
    SELECT array_agg(id ORDER BY created_at DESC NULLS LAST, id) AS ids,
      array_agg(email ORDER BY created_at DESC NULLS LAST, id) AS emails,
      array_agg(created_at ORDER BY created_at DESC NULLS LAST, id) AS dates,
      array_agg(password_ready ORDER BY created_at DESC NULLS LAST, id) AS password_ready,
      bool_and(matching_auth IS TRUE) AND count(DISTINCT email) = count(*) AS consistent
    FROM profiles
    HAVING count(*) > 0
  )
  SELECT m.ids[1], m.emails[1], m.ids[2:], m.emails[2:],
    coalesce(
      m.dates[1] > m.dates[2] AND m.consistent AND m.password_ready[1]
      AND auth.uid() <> ALL(m.ids[2:])
      AND (public.lookup_sign_in_email_internal(p_organization, m.emails[1])->>'ruleEnabled')::boolean
      AND NOT EXISTS (SELECT FROM public.account_mfa_recovery_holds h WHERE h.user_id = ANY(m.ids))
      AND NOT EXISTS (SELECT FROM public.account_mfa_factor_removals r WHERE r.user_id = ANY(m.ids))
      AND NOT EXISTS (
        SELECT FROM auth.users other
        WHERE strpos(other.email, '+') > 0
          AND split_part(other.email, '+', 1) = p_organization::text
          AND public.sign_in_email_dot_key_internal(substr(other.email, strpos(other.email, '+') + 1)) = v_key
          AND other.id <> ALL(m.ids)
      ), false)
  FROM matches m;
END $$;
REVOKE ALL ON FUNCTION public.find_organization_gmail_accounts_v1(bigint,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.find_organization_gmail_accounts_v1(bigint,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.merge_organization_gmail_accounts_v1(
  p_organization bigint, p_retained_user uuid, p_retired_users uuid[]
)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_group record;
  v_email text;
  v_locale text;
  v_notice jsonb;
BEGIN
  IF public.can_manage_organization_settings(p_organization) IS NOT TRUE
     OR public.get_account_assurance_v1() IS DISTINCT FROM 'allowed' THEN
    RAISE insufficient_privilege;
  END IF;

  IF NOT coalesce(cardinality(p_retired_users) > 0 AND p_retained_user <> ALL(p_retired_users), false) THEN
    RAISE EXCEPTION 'gmail_merge_group_unavailable';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('user-sign-in-email:' || p_organization::text, 0));
  IF (
    SELECT count(*) FROM public.organization_gmail_account_merges m
    WHERE m.organization = p_organization AND m.retained_user = p_retained_user
      AND m.retired_user = ANY(p_retired_users)
  ) = cardinality(p_retired_users) THEN
    RETURN;
  END IF;

  PERFORM p.id FROM public.user_info p
  WHERE p.organization = p_organization AND (p.id = p_retained_user OR p.id = ANY(p_retired_users))
  ORDER BY p.id FOR UPDATE;

  PERFORM a.id FROM auth.users a JOIN public.user_info p ON p.id = a.id
  WHERE p.organization = p_organization AND (a.id = p_retained_user OR a.id = ANY(p_retired_users))
  ORDER BY a.id FOR UPDATE OF a;

  SELECT p.email_readonly INTO v_email FROM public.user_info p
  WHERE p.organization = p_organization AND p.id = p_retained_user;
  SELECT * INTO v_group FROM public.find_organization_gmail_accounts_v1(p_organization, v_email);
  IF NOT FOUND OR NOT v_group.can_merge OR v_group.retained_user IS DISTINCT FROM p_retained_user
     OR cardinality(v_group.retired_users) <> cardinality(p_retired_users)
     OR NOT v_group.retired_users @> p_retired_users
     OR NOT p_retired_users @> v_group.retired_users THEN
    RAISE EXCEPTION 'gmail_merge_group_unavailable';
  END IF;

  -- Retain the old profiles and their historical references while retiring
  -- their sign-in addresses and credentials. Memberships stay on their UUIDs.
  UPDATE public.user_info SET email_readonly = NULL WHERE id = ANY(p_retired_users);
  UPDATE auth.users
  SET email = NULL, phone = NULL, encrypted_password = NULL,
      confirmation_token = '', recovery_token = '', email_change = '',
      email_change_token_new = '', email_change_token_current = '',
      phone_change = '', phone_change_token = '', reauthentication_token = '',
      banned_until = 'infinity', updated_at = now()
  WHERE id = ANY(p_retired_users);
  DELETE FROM auth.one_time_tokens WHERE user_id = ANY(p_retired_users);
  DELETE FROM public.sign_in_codes WHERE user_id = ANY(p_retired_users);
  DELETE FROM public.user_reset_token WHERE "user" = ANY(p_retired_users);
  DELETE FROM public.existing_user_session_leases WHERE user_id = ANY(p_retired_users);
  DELETE FROM public.external_login_identities WHERE organization = p_organization AND user_id = ANY(p_retired_users);
  DELETE FROM auth.identities WHERE user_id = ANY(p_retired_users);
  UPDATE auth.refresh_tokens SET revoked = true WHERE user_id = ANY(p_retired_users::text[]);
  DELETE FROM auth.sessions WHERE user_id = ANY(p_retired_users);

  IF EXISTS (
    SELECT FROM unnest(v_group.retired_emails::text[]) AS alias(email)
    CROSS JOIN LATERAL public.lookup_sign_in_email_internal(p_organization, alias.email) AS match(value)
    WHERE match.value->>'status' IS DISTINCT FROM 'alias'
      OR (match.value->>'userId')::uuid IS DISTINCT FROM p_retained_user
  ) THEN
    RAISE EXCEPTION 'gmail_merge_group_unavailable';
  END IF;

  INSERT INTO public.organization_gmail_account_merges
    (organization, retired_user, retained_user, retired_email, retained_email, actor)
  SELECT p_organization, retired.id, p_retained_user, retired.email, v_group.retained_email, auth.uid()
  FROM unnest(v_group.retired_users::uuid[], v_group.retired_emails::text[]) AS retired(id, email);

  PERFORM public.consolidate_gmail_merge_memberships_internal_v1(p_organization, retired.id, p_retained_user)
  FROM unnest(p_retired_users) AS retired(id);

  SELECT o.data->>'DEFAULT_LANGUAGE' INTO v_locale FROM public.organizations o WHERE o.id = p_organization;
  v_notice := public.enqueue_email(
    'custom', jsonb_build_object('organization', p_organization), v_group.retained_email,
    jsonb_build_object('lang', coalesce(v_locale, 'cs')),
    'gmail-account-merge:' || encode(extensions.digest(v_group.retired_users::text, 'sha256'), 'hex'),
    'GMAIL_ACCOUNT_MERGED'
  );
  UPDATE public.email_messages SET tracking_policy = 'disabled'
  WHERE message_id = (v_notice->>'message_id')::uuid;
END $$;
REVOKE ALL ON FUNCTION public.merge_organization_gmail_accounts_v1(bigint,uuid,uuid[]) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.merge_organization_gmail_accounts_v1(bigint,uuid,uuid[]) TO authenticated;
