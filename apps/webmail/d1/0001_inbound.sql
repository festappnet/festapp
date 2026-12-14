CREATE TABLE inbound_route_versions (
  version INTEGER PRIMARY KEY CHECK (version > 0),
  domain TEXT NOT NULL CHECK (domain = lower(domain) AND instr(domain, '@') = 0),
  route_count INTEGER NOT NULL CHECK (route_count > 0),
  UNIQUE (domain, version)
);

CREATE TABLE inbound_routes (
  version INTEGER NOT NULL,
  domain TEXT NOT NULL,
  recipient TEXT NOT NULL CHECK (
    recipient = lower(recipient) AND instr(recipient, '@') > 1 AND substr(recipient, instr(recipient, '@') + 1) = domain
  ),
  mailbox_id TEXT NOT NULL,
  PRIMARY KEY (version, recipient),
  FOREIGN KEY (domain, version) REFERENCES inbound_route_versions(domain, version)
);

CREATE TABLE inbound_route_domains (
  domain TEXT PRIMARY KEY NOT NULL,
  active_version INTEGER NOT NULL,
  FOREIGN KEY (domain, active_version) REFERENCES inbound_route_versions(domain, version)
);

CREATE TABLE inbound_control (
  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
  delivery_paused INTEGER NOT NULL DEFAULT 0 CHECK (delivery_paused IN (0,1)),
  scan_after TEXT NOT NULL DEFAULT ''
);
INSERT INTO inbound_control (singleton) VALUES (1);

CREATE TABLE inbound_paused_addresses (recipient TEXT PRIMARY KEY);

CREATE TABLE inbound_deliveries (
  id TEXT PRIMARY KEY,
  mailbox_id TEXT NOT NULL,
  raw_hash TEXT NOT NULL,
  route_version INTEGER NOT NULL,
  accepted_at INTEGER NOT NULL,
  state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending','blocked','delivered')),
  next_at INTEGER NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  lease_token TEXT,
  lease_until INTEGER NOT NULL DEFAULT 0,
  last_error TEXT,
  delivered_at INTEGER,
  item_id TEXT,
  recovery_silent INTEGER NOT NULL DEFAULT 0 CHECK (recovery_silent IN (0,1))
);
CREATE INDEX inbound_ready ON inbound_deliveries (state, next_at, accepted_at, id);
CREATE INDEX inbound_received ON inbound_deliveries (accepted_at, id);
CREATE INDEX inbound_delivered ON inbound_deliveries (delivered_at, id) WHERE state = 'delivered';
