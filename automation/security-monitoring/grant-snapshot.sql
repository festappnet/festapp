-- Read-only operations capture. Run only on a verified, approved database and
-- organization with permission monitoring already enabled. Store the result in
-- the protected investigation store, with the time and the operator identity.
BEGIN READ ONLY;
WITH scope AS (
 SELECT organization FROM security_monitoring.source_scope
 WHERE organization=:'organization'::bigint AND permissions
), grants AS (
 SELECT 'organization' AS kind, u.organization AS id, u."user" AS actor, ARRAY['is_admin'] AS roles
 FROM public.organization_users u JOIN scope s ON s.organization=u.organization WHERE u.is_admin
 UNION ALL
 SELECT 'unit',m.unit,m."user",public.security_monitoring_roles_internal(to_jsonb(m))
 FROM public.unit_users m JOIN public.units u ON u.id=m.unit JOIN scope s ON s.organization=u.organization
 UNION ALL
 SELECT 'occasion',m.occasion,m."user",public.security_monitoring_roles_internal(to_jsonb(m))
 FROM public.occasion_users m JOIN public.occasions o ON o.id=m.occasion JOIN scope s ON s.organization=o.organization
), bounded AS (
 SELECT kind,id::text,actor,roles FROM grants WHERE cardinality(roles)>0
 ORDER BY kind,id,actor LIMIT 10001
)
SELECT jsonb_build_object('organization',s.organization::text,'observedAt',clock_timestamp(),
 'complete',count(b.actor)<=10000,
 'grants',CASE WHEN count(b.actor)<=10000 THEN coalesce(jsonb_agg(to_jsonb(b) ORDER BY b.kind,b.id,b.actor)
   FILTER (WHERE b.actor IS NOT NULL),'[]') ELSE '[]' END)
FROM scope s LEFT JOIN bounded b ON true GROUP BY s.organization;
COMMIT;
