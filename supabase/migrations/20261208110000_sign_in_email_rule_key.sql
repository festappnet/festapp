-- SOURCE: users/sign_in_email_policy.sql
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
