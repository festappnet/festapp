CREATE TABLE IF NOT EXISTS public.sign_in_email_rule_domains (
    domain text PRIMARY KEY CHECK (domain ~ '^[a-z0-9]+([.-][a-z0-9]+)*$'),
    enabled_by_default boolean NOT NULL DEFAULT false
);
ALTER TABLE public.sign_in_email_rule_domains ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.sign_in_email_rule_domains FROM PUBLIC, anon, authenticated, service_role;
INSERT INTO public.sign_in_email_rule_domains(domain) VALUES ('gmail.com') ON CONFLICT DO NOTHING;

CREATE TABLE IF NOT EXISTS public.sign_in_email_domain_rules (
    organization bigint NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
    domain text NOT NULL REFERENCES public.sign_in_email_rule_domains(domain),
    rule text NOT NULL CHECK (rule = 'ignore_local_dots'),
    enabled boolean NOT NULL DEFAULT false,
    PRIMARY KEY (organization, domain)
);
ALTER TABLE public.sign_in_email_domain_rules ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.sign_in_email_domain_rules FROM PUBLIC, anon, authenticated, service_role;

-- Domain authorization is evaluated by the resolver, independently of the index.
CREATE OR REPLACE FUNCTION public.sign_in_email_dot_key_internal(p_email text)
RETURNS text LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog AS $$
    SELECT CASE WHEN lower(btrim(p_email) COLLATE "C") ~
        '^[a-z0-9]+([.][a-z0-9]+)*@[a-z0-9]+([.-][a-z0-9]+)*$'
      THEN replace(split_part(lower(btrim(p_email) COLLATE "C"), '@', 1), '.', '') ||
        '@' || split_part(lower(btrim(p_email) COLLATE "C"), '@', 2)
    END
$$;
REVOKE ALL ON FUNCTION public.sign_in_email_dot_key_internal(text) FROM PUBLIC, anon, authenticated, service_role;
-- ANALYZE evaluates Auth's index expression as the owning provider role.
GRANT EXECUTE ON FUNCTION public.sign_in_email_dot_key_internal(text) TO supabase_auth_admin;

CREATE INDEX IF NOT EXISTS user_info_sign_in_email_dot_key_idx
    ON public.user_info (organization, public.sign_in_email_dot_key_internal(email_readonly))
    WHERE email_readonly IS NOT NULL;

-- GoTrue's existing unique index only covers non-SSO rows; reservations include both.
CREATE INDEX IF NOT EXISTS auth_users_sign_in_email_exact_idx ON auth.users (lower(email));

CREATE INDEX IF NOT EXISTS auth_users_sign_in_email_dot_key_idx
    ON auth.users (split_part(email, '+', 1),
        public.sign_in_email_dot_key_internal(substr(email, strpos(email, '+') + 1)))
    WHERE strpos(email, '+') > 0;

-- Identity selection deliberately precedes any check of login eligibility.
-- reservedAuthId is exposed only internally for an exact, unclaimed Auth row.
CREATE OR REPLACE FUNCTION public.lookup_sign_in_email_internal(p_organization bigint, p_email text, p_pending text[] DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = pg_catalog, public AS $$
DECLARE
    v_email text := lower(btrim(p_email));
    v_key text := public.sign_in_email_dot_key_internal(p_email);
    v_auth_email text;
    v_exact_profiles uuid[];
    v_exact_auth uuid[];
    v_candidates uuid[];
    v_user uuid;
    v_reserved uuid;
    v_stored_email text;
    v_status text := 'absent';
BEGIN
    IF p_organization IS NULL OR p_organization <= 0 OR v_email IS NULL
       OR strpos(v_email, '@') <= 1 OR octet_length(p_organization::text || '+' || v_email) > 254 THEN
        RETURN jsonb_build_object('status', 'invalid', 'quotaEmail', v_email);
    END IF;
    v_auth_email := public.format_auth_email(p_organization, v_email);
    IF NOT EXISTS (
        SELECT FROM public.sign_in_email_rule_domains d
        LEFT JOIN public.sign_in_email_domain_rules r
          ON r.organization = p_organization AND r.domain = d.domain
         AND r.rule = 'ignore_local_dots'
        WHERE d.domain = split_part(v_key, '@', 2)
          AND coalesce(r.enabled, d.enabled_by_default)
    ) THEN
        v_key := NULL;
    END IF;

    SELECT ARRAY(
        SELECT ui.id FROM public.user_info ui
         WHERE ui.organization = p_organization AND ui.email_readonly IS NOT NULL
           AND lower(btrim(ui.email_readonly)) = v_email LIMIT 2
    ) INTO v_exact_profiles;
    SELECT ARRAY(SELECT au.id FROM auth.users au WHERE lower(au.email) = v_auth_email LIMIT 2)
      INTO v_exact_auth;

    IF cardinality(v_exact_profiles) > 1 OR cardinality(v_exact_auth) > 1 THEN
        v_status := 'ambiguous';
    ELSIF v_exact_auth[1] IS NOT NULL AND v_exact_auth[1] IS DISTINCT FROM v_exact_profiles[1] THEN
        v_status := 'reserved';
        IF v_exact_profiles[1] IS NULL
           AND EXISTS (SELECT FROM auth.users WHERE id = v_exact_auth[1] AND email = v_auth_email)
           AND NOT EXISTS (
            SELECT FROM public.user_info WHERE id = v_exact_auth[1]
        ) THEN
            v_reserved := v_exact_auth[1];
        END IF;
    ELSIF v_exact_profiles[1] IS NOT NULL THEN
        v_status := 'exact';
        v_user := v_exact_profiles[1];
    END IF;

    -- Include Auth reservations without filtering deleted, banned or incomplete rows.
    IF v_key IS NOT NULL AND (v_status = 'absent' OR v_reserved IS NOT NULL) THEN
        SELECT ARRAY(
            SELECT candidate.id FROM (
                SELECT ui.id FROM public.user_info ui
                 WHERE ui.organization = p_organization AND ui.email_readonly IS NOT NULL
                   AND public.sign_in_email_dot_key_internal(ui.email_readonly) = v_key
                UNION
                SELECT au.id FROM auth.users au
                 WHERE strpos(au.email, '+') > 0 AND split_part(au.email, '+', 1) = p_organization::text
                   AND public.sign_in_email_dot_key_internal(substr(au.email, strpos(au.email, '+') + 1)) = v_key
            ) candidate LIMIT 2
        ) INTO v_candidates;
        IF v_reserved IS NOT NULL THEN
            IF cardinality(v_candidates) <> 1 THEN v_reserved := NULL; END IF;
        ELSIF cardinality(v_candidates) > 1 THEN
            v_status := 'ambiguous';
        ELSIF cardinality(v_candidates) = 1 THEN
            SELECT id INTO v_user FROM public.user_info
             WHERE id = v_candidates[1] AND organization = p_organization
               AND public.sign_in_email_dot_key_internal(email_readonly) = v_key;
            v_status := CASE WHEN v_user IS NULL THEN 'reserved' ELSE 'alias' END;
        END IF;
    END IF;

    IF v_status = 'absent' AND EXISTS (
        SELECT FROM unnest(p_pending) pending(email)
         WHERE pending.email = v_email OR (v_key IS NOT NULL AND
                public.sign_in_email_dot_key_internal(pending.email) = v_key)
    ) THEN
        v_status := 'reserved';
    END IF;
    SELECT email_readonly INTO v_stored_email FROM public.user_info WHERE id = v_user;
    RETURN jsonb_build_object(
        'status', v_status, 'userId', v_user, 'email', v_stored_email,
        'reservedAuthId', v_reserved, 'ruleEnabled', v_key IS NOT NULL, 'quotaEmail', coalesce(lower(btrim(v_stored_email)), v_key, v_email)
    );
END
$$;
REVOKE ALL ON FUNCTION public.lookup_sign_in_email_internal(bigint, text, text[]) FROM PUBLIC, anon, authenticated, service_role;

-- Legacy auto-import used the same known password for unrelated users.
-- An exact password login still uses GoTrue. A successful reset removes this
-- restriction without a new account flag or storing any submitted password.
CREATE OR REPLACE FUNCTION public.resolve_sign_in_password_target_internal(p_match jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog, public, extensions AS $$
DECLARE v_user uuid := (p_match->>'userId')::uuid;
BEGIN
    IF p_match->>'status' = 'alias' AND EXISTS (
        SELECT FROM auth.users WHERE id = v_user
          AND CASE WHEN left(encrypted_password, 7) = '$2a$06$'
            THEN encrypted_password = extensions.crypt('1', encrypted_password)
            ELSE false END
    ) THEN
        RETURN NULL;
    END IF;
    RETURN public.resolve_existing_user_session_v1(v_user);
END
$$;
REVOKE ALL ON FUNCTION public.resolve_sign_in_password_target_internal(jsonb) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.resolve_password_sign_in_alias_v1(p_organization bigint, p_email text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE v_match jsonb;
BEGIN
    PERFORM public.require_service_role();
    v_match := public.lookup_sign_in_email_internal(p_organization, p_email);
    IF v_match->>'status' = 'alias' THEN
        RETURN public.resolve_sign_in_password_target_internal(v_match);
    END IF;
    RETURN NULL;
END
$$;
REVOKE ALL ON FUNCTION public.resolve_password_sign_in_alias_v1(bigint, text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.resolve_password_sign_in_alias_v1(bigint, text) TO service_role;

CREATE OR REPLACE FUNCTION public.resolve_password_reset_account_v1(p_organization bigint, p_email text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE v_match jsonb; v_target jsonb;
BEGIN
    PERFORM public.require_service_role();
    v_match := public.lookup_sign_in_email_internal(p_organization, p_email);
    v_target := public.resolve_existing_user_session_v1((v_match->>'userId')::uuid);
    RETURN jsonb_build_object('userId', v_target->'userId', 'email', v_match->'email',
                              'quotaEmail', v_match->'quotaEmail');
END
$$;
REVOKE ALL ON FUNCTION public.resolve_password_reset_account_v1(bigint, text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.resolve_password_reset_account_v1(bigint, text) TO service_role;
