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
