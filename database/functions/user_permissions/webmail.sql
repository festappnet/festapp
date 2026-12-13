-- Internal operation predicates also serve queued work after a user's session ends.
CREATE OR REPLACE FUNCTION public.webmail_organization_member_internal(p_organization bigint,p_actor uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS (SELECT 1 FROM public.user_info u JOIN auth.users a ON a.id=u.id
  WHERE u.id=p_actor AND a.deleted_at IS NULL AND NOT a.is_anonymous
   AND (a.banned_until IS NULL OR a.banned_until<=statement_timestamp())
   AND (u.organization=p_organization OR EXISTS(SELECT 1 FROM public.organization_users m
    WHERE m.organization=p_organization AND m."user"=p_actor)));
$$;
REVOKE ALL ON FUNCTION public.webmail_organization_member_internal(bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.can_read_webmail(p_mailbox uuid,p_actor uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS (SELECT 1 FROM mail.webmail_members m JOIN mail.webmail_boxes b ON b.id=m.mailbox
  JOIN mail.webmail_settings s ON s.organization=b.organization
  WHERE public.webmail_organization_member_internal(b.organization,m.actor) AND m.mailbox=p_mailbox AND m.actor=p_actor AND s.enabled);
$$;
CREATE OR REPLACE FUNCTION public.can_send_webmail(p_mailbox uuid,p_actor uuid,p_address text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.can_read_webmail(p_mailbox,p_actor) AND EXISTS (
  SELECT 1 FROM mail.webmail_members m JOIN mail.webmail_addresses a ON a.mailbox=m.mailbox
  JOIN mail.webmail_domains d ON d.domain=a.domain
  WHERE m.mailbox=p_mailbox AND m.actor=p_actor AND d.send AND a.address=ANY(m.send_as)
   AND (p_address IS NULL OR a.address=p_address));
$$;
CREATE OR REPLACE FUNCTION public.can_manage_webmail(p_mailbox uuid,p_actor uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.can_read_webmail(p_mailbox,p_actor) AND EXISTS (
  SELECT 1 FROM mail.webmail_members WHERE mailbox=p_mailbox AND actor=p_actor AND manage);
$$;
REVOKE ALL ON FUNCTION public.can_read_webmail(uuid,uuid),public.can_send_webmail(uuid,uuid,text),
 public.can_manage_webmail(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
