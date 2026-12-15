-- Allow explicit mailbox navigation groups independently of mail transport.

-- SOURCE: webmail/mailbox_navigation.sql
CREATE TABLE mail.webmail_mailbox_navigation (
 organization bigint NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
 address text NOT NULL CHECK (length(address)<=254 AND address ~ '^[a-z0-9._%+-]+@[a-z0-9.-]+$'),
 navigation_group text NOT NULL CHECK (navigation_group IN ('main','service','archive')),
 PRIMARY KEY (organization,address)
);

ALTER TABLE mail.webmail_mailbox_navigation ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_mailbox_navigation FROM PUBLIC, anon, authenticated, service_role;

-- Store the category independently of the mailbox so it follows the primary
-- address if the mailbox is created again later.
INSERT INTO mail.webmail_mailbox_navigation(organization,address,navigation_group)
SELECT o.id, a.address, 'service'
FROM public.organizations o CROSS JOIN (VALUES
 ('abuse@absolventskyvelehrad.cz'),
 ('postmaster@absolventskyvelehrad.cz'),
 ('posta-test@absolventskyvelehrad.cz')
) a(address)
WHERE o.id=8;

-- SOURCE: webmail/projections.sql
CREATE OR REPLACE FUNCTION public.webmail_box_internal(b mail.webmail_boxes,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',b.id,'organization',b.organization,'name',b.name,'usedBytes',b.used_bytes,
  'address',primary_address.address,
  'hasImportedHistory',EXISTS(SELECT 1 FROM mail.webmail_workspace_imports r WHERE r.mailbox=b.id),
  'aliases',ARRAY(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND NOT is_primary ORDER BY address),
  'transportDisabled',transport.disabled,
  'navigationGroup',coalesce(navigation.navigation_group,CASE WHEN transport.disabled THEN 'archive' ELSE 'main' END),
  'sendAs',ARRAY(SELECT address FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(domain)
   WHERE mailbox=b.id AND address=ANY(m.send_as) AND d.send ORDER BY is_primary DESC,address),
  'unreadDigest',(SELECT coalesce(p.enabled,true) FROM mail.webmail_digest_config c
    LEFT JOIN mail.webmail_digest_profiles p ON p.organization=c.organization AND p.actor=p_actor
    WHERE c.organization=b.organization AND c.started_at<=statement_timestamp()),
  'notify',m.notify,'extendedPreview',m.extended_preview,'signature',m.signature,
  'manage',m.manage,'labels',b.labels,'folders',b.folders,
  'rules',b.rules,'vacation',b.vacation)
 FROM mail.webmail_members m
 LEFT JOIN mail.webmail_addresses primary_address
  ON primary_address.mailbox=b.id AND primary_address.is_primary
 LEFT JOIN mail.webmail_mailbox_navigation navigation
  ON navigation.organization=b.organization AND navigation.address=primary_address.address
 CROSS JOIN LATERAL (
  SELECT coalesce(bool_and(NOT d.receive AND NOT d.send),false) AS disabled
  FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(domain) WHERE a.mailbox=b.id
 ) transport
 WHERE m.actor=p_actor AND m.mailbox=b.id AND public.can_read_webmail(b.id,p_actor);
$$;
