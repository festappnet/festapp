-- Show when a mailbox has no address with mail transport enabled.

-- SOURCE: webmail/projections.sql
CREATE OR REPLACE FUNCTION public.webmail_box_internal(b mail.webmail_boxes,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',b.id,'organization',b.organization,'name',b.name,'usedBytes',b.used_bytes,
  'address',(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND is_primary),
  'hasImportedHistory',EXISTS(SELECT 1 FROM mail.webmail_workspace_imports r WHERE r.mailbox=b.id),
  'aliases',ARRAY(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND NOT is_primary ORDER BY address),
  'transportDisabled',coalesce((SELECT bool_and(NOT d.receive AND NOT d.send)
   FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(domain) WHERE a.mailbox=b.id),false),
  'sendAs',ARRAY(SELECT address FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(domain)
   WHERE mailbox=b.id AND address=ANY(m.send_as) AND d.send ORDER BY is_primary DESC,address),
  'notify',m.notify,'signature',m.signature,'manage',m.manage,'labels',b.labels,'folders',b.folders,
  'rules',b.rules,'vacation',b.vacation)
 FROM mail.webmail_members m WHERE m.actor=p_actor AND m.mailbox=b.id AND public.can_read_webmail(b.id,p_actor);
$$;
