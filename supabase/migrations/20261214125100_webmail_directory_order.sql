-- Rank organization mailbox holders before pagination and return the filtered user count.

-- SOURCE: webmail/user_access.sql
CREATE OR REPLACE FUNCTION public.webmail_organization_users_internal(
 p_organization bigint,p_query text,p_limit integer,p_offset integer,p_actor uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH candidates AS (
  SELECT u.id,btrim(concat_ws(' ',u.name,u.surname)) AS name,lower(btrim(u.email_readonly)) AS email
  FROM public.user_info u JOIN auth.users a ON a.id=u.id
  WHERE (p_actor IS NULL OR u.id=p_actor)
   AND (u.organization=p_organization OR EXISTS(SELECT 1 FROM public.organization_users ou
    WHERE ou.organization=p_organization AND ou."user"=u.id))
   AND public.webmail_organization_member_internal(p_organization,u.id)
   AND u.email_readonly IS NOT NULL AND a.email=u.organization::text||'+'||lower(btrim(u.email_readonly))
 ), page AS MATERIALIZED (
  SELECT *,count(*) OVER () AS total,EXISTS(
   SELECT 1 FROM mail.webmail_members m JOIN mail.webmail_boxes b ON b.id=m.mailbox
   WHERE m.actor=candidates.id AND b.organization=p_organization
  ) AS assigned FROM candidates
  WHERE nullif(btrim(p_query),'') IS NULL OR
   strpos(public.f_unaccent(name||' '||email||' '||id::text),public.f_unaccent(btrim(p_query)))>0
  ORDER BY assigned DESC,lower(name),email,id LIMIT greatest(1,least(coalesce(p_limit,50),100)) OFFSET greatest(0,p_offset)
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('userId',p.id,'total',p.total,'name',p.name,'email',p.email,
    'mailboxes',access.grants,'revision',encode(extensions.digest(
      jsonb_build_array(p_organization,p.id,access.grants)::text,'sha256'),'hex'))
    ORDER BY p.assigned DESC,lower(p.name),p.email,p.id),'[]')
 FROM page p CROSS JOIN LATERAL (
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',b.id,'name',b.name,'address',a.address,
    'manage',m.manage,'sendAs',ARRAY(SELECT addr FROM unnest(m.send_as) addr ORDER BY addr))
    ORDER BY b.name,b.id),'[]') AS grants
  FROM mail.webmail_members m JOIN mail.webmail_boxes b ON b.id=m.mailbox
  JOIN mail.webmail_addresses a ON a.mailbox=b.id AND a.is_primary
  WHERE m.actor=p.id AND b.organization=p_organization
 ) access;
$$;
