-- `runtime` and `retention` are dedicated pre-provisioned roles. Run as owner
-- in the collector or watchdog DB. Do not grant roles to the source relay.
GRANT USAGE ON SCHEMA security TO :"runtime", :"retention";
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA security TO :"runtime";
REVOKE EXECUTE ON FUNCTION security.expire_events() FROM :"runtime";
GRANT EXECUTE ON FUNCTION security.expire_events() TO :"retention";
GRANT SELECT, INSERT ON security.events TO :"runtime";
GRANT UPDATE (evaluated_at) ON security.events TO :"runtime";
GRANT SELECT, INSERT, UPDATE ON security.pulses,security.delivery,security.watch_state TO :"runtime";
GRANT SELECT, INSERT ON security.evidence,security.incidents TO :"runtime";
GRANT UPDATE (resolved_at,acknowledged_at,acknowledged_by,signal_from,signal_through) ON security.incidents TO :"runtime";
GRANT SELECT ON security.policies,security.approved_grants TO :"runtime";
