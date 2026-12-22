-- Scope the directory before searching. A cross-organization membership
-- identifies a specific Auth UUID, never another profile with a similar email.
CREATE OR REPLACE FUNCTION public.webmail_directory_internal(
 p_organization bigint,p_query text,p_limit integer,p_offset integer,p_actor uuid,p_admin_directory boolean)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH admins AS (
  SELECT ou."user" AS id FROM public.organization_users ou
  WHERE ou.organization=p_organization AND ou.is_admin
 ), holders AS (
  SELECT DISTINCT m.actor AS id FROM mail.webmail_members m JOIN mail.webmail_boxes b ON b.id=m.mailbox
  WHERE b.organization=p_organization
 ), candidates AS (
  SELECT u.id,btrim(concat_ws(' ',u.name,u.surname)) AS name,lower(btrim(u.email_readonly)) AS email,
   u.id IN (SELECT id FROM admins) AS organization_admin,u.id IN (SELECT id FROM holders) AS assigned
  FROM public.user_info u JOIN auth.users a ON a.id=u.id
  WHERE (p_actor IS NULL OR u.id=p_actor)
   AND (NOT p_admin_directory OR u.id IN (SELECT id FROM admins UNION ALL SELECT id FROM holders))
   AND (u.organization=p_organization OR EXISTS(SELECT 1 FROM public.organization_users ou
    WHERE ou.organization=p_organization AND ou."user"=u.id))
   AND public.webmail_organization_member_internal(p_organization,u.id)
   AND u.email_readonly IS NOT NULL AND a.email=u.organization::text||'+'||lower(btrim(u.email_readonly))
 ), page AS MATERIALIZED (
  SELECT *,count(*) OVER () AS total FROM candidates
  WHERE nullif(btrim(p_query),'') IS NULL OR
   strpos(public.f_unaccent(name||' '||email||' '||id::text),public.f_unaccent(btrim(p_query)))>0
  ORDER BY assigned DESC,lower(name),email,id LIMIT greatest(1,least(coalesce(p_limit,50),100)) OFFSET greatest(0,p_offset)
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('userId',p.id,'total',p.total,'name',p.name,'email',p.email,
    'mailboxes',access.grants,'revision',encode(extensions.digest(
      jsonb_build_array(p_organization,p.id,access.grants)::text,'sha256'),'hex'))
    || CASE WHEN p_admin_directory THEN jsonb_build_object('organizationAdmin',p.organization_admin) ELSE '{}'::jsonb END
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

REVOKE ALL ON FUNCTION public.webmail_directory_internal(bigint,text,integer,integer,uuid,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- Preserve the existing unrestricted directory and revision lookup contract.
CREATE OR REPLACE FUNCTION public.webmail_organization_users_internal(
 p_organization bigint,p_query text,p_limit integer,p_offset integer,p_actor uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.webmail_directory_internal(p_organization,p_query,p_limit,p_offset,p_actor,false);
$$;

-- Caller holds the same organization settings lock as the single-member and
-- mailbox editors. Validate a complete replacement before changing any grants.
CREATE OR REPLACE FUNCTION public.webmail_set_user_mailboxes_internal(
 p_organization bigint,p_actor uuid,p_grants jsonb,p_expected_revision text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE prior jsonb; current_row jsonb; requested uuid[]; entry jsonb; box uuid; addresses text[]; manages_mailbox boolean;
BEGIN
 IF p_actor IS NULL OR jsonb_typeof(p_grants) IS DISTINCT FROM 'array'
  THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
 PERFORM 1 FROM public.user_info WHERE id=p_actor FOR SHARE;
 PERFORM 1 FROM public.organization_users WHERE organization=p_organization AND "user"=p_actor FOR SHARE;
 prior:=public.webmail_organization_users_internal(p_organization,NULL,1,0,p_actor)->0;
 IF prior IS NULL THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
 IF prior->>'revision' IS DISTINCT FROM p_expected_revision THEN RAISE EXCEPTION 'webmail_revision_conflict'; END IF;
 requested:=ARRAY(SELECT DISTINCT (value->>'mailboxId')::uuid FROM jsonb_array_elements(p_grants));
 IF cardinality(requested)<>jsonb_array_length(p_grants)
  OR (SELECT count(*) FROM mail.webmail_boxes WHERE organization=p_organization AND id=ANY(requested))<>cardinality(requested)
 THEN RAISE EXCEPTION 'webmail_invalid_grants'; END IF;
 FOR entry IN SELECT value FROM jsonb_array_elements(p_grants) LOOP
  box:=(entry->>'mailboxId')::uuid;
  IF jsonb_typeof(entry->'manage') IS DISTINCT FROM 'boolean' OR jsonb_typeof(entry->'sendAs') IS DISTINCT FROM 'array'
   THEN RAISE EXCEPTION 'webmail_invalid_grants'; END IF;
  addresses:=ARRAY(SELECT DISTINCT lower(btrim(value)) FROM jsonb_array_elements_text(entry->'sendAs') ORDER BY 1);
  IF EXISTS(SELECT unnest(addresses) EXCEPT SELECT address FROM mail.webmail_addresses WHERE mailbox=box AND organization=p_organization)
   THEN RAISE EXCEPTION 'webmail_invalid_grants'; END IF;
  manages_mailbox:=(entry->>'manage')::boolean;
  INSERT INTO mail.webmail_members AS m(mailbox,actor,manage,send_as,export_grant)
   VALUES(box,p_actor,manages_mailbox,addresses,CASE WHEN manages_mailbox THEN gen_random_uuid() END)
   ON CONFLICT(mailbox,actor) DO UPDATE SET manage=excluded.manage,send_as=excluded.send_as,
    export_grant=CASE WHEN excluded.manage AND m.manage THEN coalesce(m.export_grant,excluded.export_grant)
      ELSE excluded.export_grant END,
    preferred_sender=CASE WHEN m.preferred_sender=ANY(excluded.send_as) THEN m.preferred_sender END
    WHERE (m.manage,m.send_as) IS DISTINCT FROM (excluded.manage,excluded.send_as);
 END LOOP;
 DELETE FROM mail.webmail_members m USING mail.webmail_boxes b
  WHERE m.actor=p_actor AND b.id=m.mailbox AND b.organization=p_organization AND NOT m.mailbox=ANY(requested);
 PERFORM public.webmail_fence_revoked_senders_internal(p_organization,NULL,p_actor);
 current_row:=public.webmail_organization_users_internal(p_organization,NULL,1,0,p_actor)->0;
 IF current_row IS NULL THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
 INSERT INTO mail.webmail_audit(organization,actor,action,target)
 VALUES(p_organization,auth.uid(),'user_mailboxes',jsonb_build_object(
   'userId',p_actor,'before',prior->'mailboxes','after',current_row->'mailboxes')::text);
 RETURN current_row;
END $$;
REVOKE ALL ON FUNCTION public.webmail_organization_users_internal(bigint,text,integer,integer,uuid),
 public.webmail_set_user_mailboxes_internal(bigint,uuid,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;
