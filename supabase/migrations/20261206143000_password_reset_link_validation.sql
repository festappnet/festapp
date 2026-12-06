-- Add tenant-aware, read-only password reset link validation.
SET LOCAL ROLE postgres;
CREATE INDEX IF NOT EXISTS user_reset_token_token_idx ON public.user_reset_token(token);

-- SOURCE: users/set_user_password_token.sql
-- Both the read-only check and the consuming write use the same token policy.
CREATE OR REPLACE FUNCTION public.password_reset_target_internal_v1(p_token uuid, p_organization bigint)
RETURNS uuid
LANGUAGE sql STABLE
SET search_path = public, extensions
AS $$
  SELECT t."user"
  FROM public.user_reset_token t
  JOIN public.user_info u ON u.id = t."user"
  WHERE t.token = p_token
    AND t.created_at >= statement_timestamp() - interval '30 minutes'
    AND (p_organization IS NULL OR u.organization = p_organization)
$$;

REVOKE ALL ON FUNCTION public.password_reset_target_internal_v1(uuid,bigint) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.check_password_reset_token_v1(p_token uuid, p_organization bigint)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, extensions
AS $$
  SELECT p_organization IS NOT NULL
    AND public.password_reset_target_internal_v1(p_token, p_organization) IS NOT NULL
$$;

REVOKE ALL ON FUNCTION public.check_password_reset_token_v1(uuid,bigint) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.check_password_reset_token_v1(uuid,bigint) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.complete_password_reset_internal_v1(token uuid, password text, p_organization bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
  declare
  v_user_id uuid;
  email text;
  encrypted_pw text;
BEGIN
    IF password IS NULL OR length(password)<8 THEN RETURN json_build_object('code',400); END IF;

    DELETE FROM public.user_reset_token urt
    WHERE urt.token = $1
      AND urt."user" = public.password_reset_target_internal_v1($1, p_organization)
    RETURNING urt."user" INTO v_user_id;
    IF v_user_id IS NULL THEN
        RETURN json_build_object('code', 403);
    END IF;


    encrypted_pw := crypt(password, gen_salt('bf'));

    UPDATE auth.users
    SET encrypted_password = encrypted_pw
    WHERE auth.users.id = v_user_id;
    IF NOT FOUND THEN RETURN json_build_object('code',404); END IF;

    UPDATE auth.refresh_tokens SET revoked=true WHERE auth.refresh_tokens.user_id=v_user_id::text;
    DELETE FROM auth.sessions WHERE auth.sessions.user_id=v_user_id;

    SELECT email_readonly INTO email FROM user_info WHERE user_info.id = v_user_id;
    IF email is NULL THEN
        RETURN json_build_object('code', 404);
    END IF;

    RETURN json_build_object('code', 200, 'email', email);
END;
$$;

REVOKE ALL ON FUNCTION public.complete_password_reset_internal_v1(uuid,text,bigint) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.set_user_password_token(token uuid, password text, p_organization bigint)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER
SET search_path = public, extensions
AS $$
  SELECT CASE WHEN p_organization IS NULL THEN jsonb_build_object('code', 403)
    ELSE public.complete_password_reset_internal_v1(token, password, p_organization) END
$$;

REVOKE ALL ON FUNCTION public.set_user_password_token(uuid,text,bigint) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.set_user_password_token(uuid,text,bigint) TO anon, authenticated, service_role;

-- Compatibility for clients released before the tenant-aware recovery flow.
CREATE OR REPLACE FUNCTION public.set_user_password_token(token uuid, password text)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER
SET search_path = public, extensions
AS $$
  SELECT public.complete_password_reset_internal_v1(token, password, NULL::bigint)
$$;

REVOKE ALL ON FUNCTION public.set_user_password_token(uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.set_user_password_token(uuid,text) TO anon, authenticated, service_role;
