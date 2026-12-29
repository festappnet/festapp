-- The relay role must be a dedicated non-inheriting login scoped by session_user.
GRANT EXECUTE ON FUNCTION public.security_monitoring_claim(integer),
 public.security_monitoring_finish(uuid,uuid,text),public.security_monitoring_source_health(),
 public.security_monitoring_auth_claim(),public.security_monitoring_auth_finish(uuid)
 TO :"relay";
