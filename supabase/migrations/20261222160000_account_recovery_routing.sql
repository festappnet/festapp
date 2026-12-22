-- Route access recovery for accounts without a passkey through password setup.

-- SOURCE: user_permissions/account_passkey_recovery.sql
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
REVOKE ALL ON FUNCTION public.request_passkey_recovery_internal(bigint,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.request_access_passkey_recovery_v1(bigint,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.request_access_passkey_recovery_v1(bigint,text) TO service_role;
