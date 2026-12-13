-- Match Webmail recipients without diacritics and show only authorized directory roles.

-- SOURCE: webmail/recipient_suggestions.sql
CREATE OR REPLACE FUNCTION public.webmail_recipient_suggestions_internal(
 p_mailbox uuid,p_organization bigint,p_query text
) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH search AS MATERIALIZED (
  SELECT btrim(public.f_unaccent(p_query)) AS term,
   public.can_manage_organization_settings(p_organization) IS TRUE AS can_read_admin
 ), recent_items AS MATERIALIZED (
  SELECT i.id,i.revision,i.kind,i.changed_at,lower(btrim(i.content->>'from')) AS sender,
   coalesce(i.content->'to','[]'::jsonb)||coalesce(i.content->'cc','[]'::jsonb) AS recipients,
   i.content->'archivedSource'='true' AS imported,coalesce(i.content->'gmailLabels','[]'::jsonb) AS source_labels
  FROM mail.webmail_items i
  WHERE i.mailbox=p_mailbox AND i.deleted_at IS NULL
   AND i.kind IN ('received','outgoing') AND i.folder NOT IN ('trash','spam','drafts')
   AND NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements_text(coalesce(i.content->'gmailLabels','[]'::jsonb)) l(label)
    WHERE lower(btrim(l.label)) IN ('draft','drafts','koncept','koncepty')
   )
  ORDER BY i.changed_at DESC,i.id LIMIT 3000
 ), history AS (
  SELECT i.sender AS email,i.changed_at
  FROM recent_items i WHERE i.kind='received'
  UNION ALL
  SELECT lower(btrim(a.email)),i.changed_at
  FROM recent_items i
  CROSS JOIN LATERAL jsonb_array_elements_text(i.recipients) a(email)
  WHERE (i.kind='outgoing' AND EXISTS (
    SELECT 1 FROM mail.webmail_deliveries d JOIN public.email_messages q ON q.message_id=d.queue_id
    WHERE d.mailbox=p_mailbox AND d.item=i.id AND d.revision=i.revision
     AND d.recipient=lower(btrim(a.email)) AND q.workflow_state='accepted'
     AND q.bounced_at IS NULL AND q.complained_at IS NULL
   )) OR (i.kind='received' AND i.imported AND EXISTS (
    SELECT 1 FROM jsonb_array_elements_text(i.source_labels) l(label)
    WHERE lower(btrim(l.label)) IN ('sent','odeslané','odeslané zprávy')
   ))
 ), allowed_events AS MATERIALIZED (
  SELECT o.id FROM public.occasions o
  WHERE o.organization=p_organization AND public.can_read_participant_contacts(o.id) IS TRUE
 ), visible_participants AS (
  SELECT DISTINCT u.id AS user_id,lower(btrim(u.email_readonly)) AS email,
   nullif(btrim(concat_ws(' ',u.name,u.surname)),'') AS name,
   public.f_unaccent(btrim(u.surname)) AS surname_key
  FROM allowed_events o JOIN public.occasion_users ou ON ou.occasion=o.id
  JOIN public.user_info u ON u.id=ou."user"
  WHERE public.organization_member_visible_internal(p_organization,u.id)
 ), candidates AS (
  SELECT h.email,NULL::text AS name,h.changed_at,false AS participant,NULL::uuid AS user_id,
   public.f_unaccent(h.email)=q.term AS exact,starts_with(public.f_unaccent(h.email),q.term) AS prefix
  FROM history h CROSS JOIN search q WHERE length(q.term) BETWEEN 2 AND 80 AND strpos(public.f_unaccent(h.email),q.term)>0
  UNION ALL
  SELECT p.email,p.name,NULL::timestamptz,true,p.user_id,
   q.term IN (f.email_key,f.name_key,p.surname_key),
   starts_with(f.email_key,q.term) OR starts_with(f.name_key,q.term) OR starts_with(p.surname_key,q.term)
  FROM visible_participants p CROSS JOIN search q
  CROSS JOIN LATERAL (SELECT public.f_unaccent(p.email) AS email_key,public.f_unaccent(p.name) AS name_key) f
  WHERE length(q.term) BETWEEN 2 AND 80 AND NOT EXISTS (
   SELECT 1 FROM regexp_split_to_table(q.term,'[[:space:]]+') part(token)
   WHERE strpos(concat_ws(' ',f.name_key,f.email_key),part.token)=0
  )
 ), ranked AS (
  SELECT c.email,min(c.name) AS name,max(c.changed_at) AS recent,bool_or(c.participant) AS participant,
   bool_or(c.exact IS TRUE) AS exact,bool_or(c.prefix IS TRUE) AS prefix,
   array_agg(DISTINCT c.user_id) FILTER (WHERE c.user_id IS NOT NULL) AS identities
  FROM candidates c
  WHERE length(c.email)<=254 AND c.email ~ '^[^[:space:]@<>;,]+@[^[:space:]@<>;,]+[.][^[:space:]@<>;,]+$'
   AND NOT EXISTS (SELECT 1 FROM mail.webmail_addresses a WHERE a.mailbox=p_mailbox AND a.address=c.email)
  GROUP BY c.email
 ), top_results AS (
  SELECT r.*,CASE WHEN cardinality(r.identities)=1 AND NOT EXISTS (
   SELECT 1 FROM visible_participants p WHERE p.email=r.email AND p.user_id<>r.identities[1]
  ) THEN r.identities[1] END AS identity
  FROM ranked r ORDER BY exact DESC,prefix DESC,recent DESC NULLS LAST,email LIMIT 10
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('email',s.email,'name',s.name,
  'source',CASE WHEN s.participant THEN 'participant' ELSE 'history' END)
  || jsonb_strip_nulls(jsonb_build_object('organizationAdmin',CASE WHEN admin.is_admin THEN true END,'units',visible_units.memberships))
  ORDER BY s.exact DESC,s.prefix DESC,s.recent DESC NULLS LAST,s.email),'[]'::jsonb)
 FROM top_results s CROSS JOIN search q
 LEFT JOIN public.organization_users admin ON q.can_read_admin AND admin.organization=p_organization
  AND admin."user"=s.identity AND admin.is_hidden IS NOT TRUE AND admin.is_admin IS TRUE
 LEFT JOIN LATERAL (
  SELECT jsonb_agg(jsonb_build_object('title',v.title,'role',v.role) ORDER BY v.title,v.id) AS memberships
  FROM (
   SELECT u.id,u.title,CASE WHEN m.is_manager THEN 'manager' WHEN m.is_editor THEN 'editor'
    WHEN m.is_editor_view THEN 'viewer' ELSE 'member' END AS role
   FROM public.unit_users m JOIN public.units u ON u.id=m.unit
   WHERE m."user"=s.identity AND u.organization=p_organization AND nullif(btrim(u.title),'') IS NOT NULL
    AND public.can_read_unit_users(u.id) IS TRUE
   ORDER BY u.title,u.id LIMIT 6
  ) v
 ) visible_units ON true;
$$;
REVOKE ALL ON FUNCTION public.webmail_recipient_suggestions_internal(uuid,bigint,text) FROM PUBLIC,anon,authenticated,service_role;
