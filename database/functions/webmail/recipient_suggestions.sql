CREATE OR REPLACE FUNCTION public.webmail_recipient_suggestions_internal(
 p_mailbox uuid,p_organization bigint,p_query text
) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH recent_items AS MATERIALIZED (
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
 ), participants AS (
  SELECT DISTINCT lower(btrim(u.email_readonly)) AS email,
   nullif(btrim(concat_ws(' ',u.name,u.surname)),'') AS name
  FROM allowed_events o JOIN public.occasion_users ou ON ou.occasion=o.id
  JOIN public.user_info u ON u.id=ou."user"
  WHERE public.organization_member_visible_internal(p_organization,u.id)
   AND (strpos(lower(u.email_readonly),p_query)>0 OR strpos(lower(concat_ws(' ',u.name,u.surname)),p_query)>0)
 ), candidates AS (
  SELECT h.email,NULL::text AS name,h.changed_at,false AS participant FROM history h
  WHERE strpos(h.email,p_query)>0
  UNION ALL
  SELECT p.email,p.name,NULL::timestamptz,true FROM participants p
 ), ranked AS (
  SELECT c.email,min(c.name) AS name,max(c.changed_at) AS recent,bool_or(c.participant) AS participant
  FROM candidates c
  WHERE length(c.email)<=254 AND c.email ~ '^[^[:space:]@<>;,]+@[^[:space:]@<>;,]+[.][^[:space:]@<>;,]+$'
   AND NOT EXISTS (SELECT 1 FROM mail.webmail_addresses a WHERE a.mailbox=p_mailbox AND a.address=c.email)
  GROUP BY c.email
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('email',s.email,'name',s.name,
  'source',CASE WHEN s.participant THEN 'participant' ELSE 'history' END)
  ORDER BY s.prefix DESC,s.recent DESC NULLS LAST,s.email),'[]'::jsonb)
 FROM (SELECT r.*,starts_with(r.email,p_query) OR starts_with(lower(coalesce(r.name,'')),p_query) AS prefix
  FROM ranked r ORDER BY prefix DESC,recent DESC NULLS LAST,email LIMIT 10) s;
$$;
REVOKE ALL ON FUNCTION public.webmail_recipient_suggestions_internal(uuid,bigint,text) FROM PUBLIC,anon,authenticated,service_role;
