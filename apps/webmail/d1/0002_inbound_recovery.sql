-- UTC milliseconds. Arm the event watchdog only after validating the R2 rule.
ALTER TABLE inbound_control ADD COLUMN scan_progress_at INTEGER;
ALTER TABLE inbound_control ADD COLUMN scan_completed_at INTEGER;
ALTER TABLE inbound_control ADD COLUMN events_enabled_at INTEGER;
ALTER TABLE inbound_deliveries ADD COLUMN event_seen_at INTEGER;
CREATE INDEX inbound_events_missing ON inbound_deliveries (accepted_at) WHERE event_seen_at IS NULL;
