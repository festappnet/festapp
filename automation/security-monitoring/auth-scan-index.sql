-- Run separately outside a transaction on the explicitly approved source.
CREATE INDEX CONCURRENTLY IF NOT EXISTS security_monitoring_auth_scan
 ON auth.audit_log_entries(created_at,id)
 WHERE payload->>'action' IN ('login','factor_in_progress','factor_unenrolled');
