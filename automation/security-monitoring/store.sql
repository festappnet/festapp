-- Install in the dedicated collector database, never in the application DB.
-- The watchdog uses a separate database initialized with the same schema.
BEGIN;
CREATE SCHEMA security;
REVOKE ALL ON SCHEMA security FROM PUBLIC;

CREATE TABLE security.events (
 environment text NOT NULL,
 source text NOT NULL,
 id uuid NOT NULL,
 organization bigint NOT NULL,
 body jsonb NOT NULL,
 occurred_at timestamptz NOT NULL,
 received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 evaluated_at timestamptz,
 PRIMARY KEY (environment,source,id)
);
CREATE INDEX events_pending ON security.events(received_at) WHERE evaluated_at IS NULL;
CREATE INDEX events_scope_time ON security.events(environment,organization,occurred_at);
CREATE INDEX events_recent_receipts ON security.events(environment,organization,received_at);
CREATE INDEX events_retention ON security.events(received_at) WHERE evaluated_at IS NOT NULL;

CREATE TABLE security.pulses (
 environment text NOT NULL,
 source text NOT NULL,
 organization bigint NOT NULL,
 observed_at timestamptz NOT NULL,
 health jsonb NOT NULL,
 PRIMARY KEY (environment,source,organization)
);

CREATE TABLE security.incidents (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 environment text NOT NULL,
 organization bigint NOT NULL,
 rule text NOT NULL,
 rule_version integer NOT NULL,
 episode text NOT NULL,
 severity text NOT NULL CHECK (severity IN ('info','warning','critical')),
 reason text NOT NULL,
 observed_at timestamptz NOT NULL,
 opened_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 signal_from timestamptz NOT NULL,
 signal_through timestamptz NOT NULL,
 resolved_at timestamptz,
 acknowledged_at timestamptz,
 acknowledged_by text,
 UNIQUE(environment,organization,rule,rule_version,episode)
);
CREATE TABLE security.evidence (
 incident uuid NOT NULL REFERENCES security.incidents,
 environment text NOT NULL,
 source text NOT NULL,
 event uuid NOT NULL,
 PRIMARY KEY (incident,environment,source,event),
 FOREIGN KEY (environment,source,event) REFERENCES security.events
);

CREATE INDEX evidence_event ON security.evidence(environment,source,event);

CREATE TABLE security.delivery (
 incident uuid NOT NULL REFERENCES security.incidents,
 channel text NOT NULL CHECK (channel IN ('monitoring','critical','escalation')),
 submitted_at timestamptz,
 delivered_at timestamptz,
 receipt text,
 attempts integer NOT NULL DEFAULT 0,
 first_due_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 next_attempt timestamptz NOT NULL DEFAULT clock_timestamp(),
 lease uuid,
 lease_until timestamptz,
 PRIMARY KEY (incident,channel)
);
CREATE INDEX delivery_pending ON security.delivery(next_attempt) WHERE delivered_at IS NULL;

-- Registered and compared in one transaction. Replays always get a stable
-- acknowledgement. Changed bytes under the same identity get a conflict.
CREATE FUNCTION security.receive(p_env text,p_source text,p_org bigint,p_event jsonb)
RETURNS text LANGUAGE plpgsql SET search_path=pg_catalog,security AS $$
DECLARE stored security.events;
BEGIN
 INSERT INTO security.events(environment,source,id,organization,body,occurred_at)
 VALUES(p_env,p_source,(p_event->>'id')::uuid,p_org,p_event,(p_event->>'occurredAt')::timestamptz)
 ON CONFLICT DO NOTHING;
 SELECT * INTO STRICT stored FROM security.events
 WHERE (environment,source,id)=(p_env,p_source,(p_event->>'id')::uuid);
 IF stored.body<>p_event OR stored.organization<>p_org THEN RETURN 'conflict'; END IF;
 RETURN 'recorded';
END $$;

REVOKE ALL ON ALL TABLES IN SCHEMA security FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA security FROM PUBLIC;
COMMIT;
