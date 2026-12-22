ALTER TABLE public.manager_passkey_policies
 ADD COLUMN editor_assigned_at timestamptz,
 ADD COLUMN reader_assigned_at timestamptz,
 ADD CONSTRAINT manager_passkey_reader_includes_editor CHECK (reader_assigned_at IS NULL OR editor_assigned_at IS NOT NULL);

ALTER TABLE public.manager_passkey_policy_audit
 ADD COLUMN access_level text CHECK (access_level IN ('manager','editor','reader'));

CREATE OR REPLACE VIEW public.manager_passkey_assignments WITH (security_invoker = true) AS
SELECT subject.user_id,policy.organization,requirement.assigned_at,policy.unit
FROM public.manager_passkey_policies policy
CROSS JOIN LATERAL public.passkey_policy_unit_roles_internal(policy.organization,policy.unit) subject
CROSS JOIN LATERAL (VALUES (CASE subject.access_level WHEN 1 THEN policy.assigned_at
 WHEN 2 THEN policy.editor_assigned_at WHEN 3 THEN policy.reader_assigned_at END)) requirement(assigned_at)
WHERE requirement.assigned_at IS NOT NULL;
REVOKE ALL ON public.manager_passkey_assignments FROM PUBLIC, anon, authenticated, service_role;
