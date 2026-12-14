-- Keep inbox membership independent of the edition date filter.

-- SOURCE: webmail/projections.sql
CREATE OR REPLACE FUNCTION public.webmail_inbox_item(p_cutoff timestamptz, i mail.webmail_items)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT i.folder='inbox' OR (p_cutoff IS NOT NULL AND i.folder='archive' AND i.kind='received'
   AND i.content->'archivedSource'='true' AND NOT i.workspace_folder_changed
   AND NOT coalesce(i.content->'gmailLabels' ? 'Google Skupiny: čeká na moderaci',false));
$$;
