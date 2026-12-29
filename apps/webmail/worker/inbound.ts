import { digest, MAX_MAIL_BYTES, UUID } from './mail';

export type InboundBindings = {
  INBOUND_DB?: D1Database;
  WEBMAIL_INBOUND_RAW_BUCKET?: string;
  INBOUND_RAW?: R2Bucket;
  INBOUND_SIGNAL?: Queue<string>;
};

export type Envelope = {
  id: string;
  sender: string;
  recipient: string;
  mailboxId: string;
  // The active snapshot observed at intake. A miss can be resolved by PostgreSQL.
  routeVersion: number;
  routeSource?: 'canonical';
  acceptedAt: number;
  rawHash: string;
  rawSize: number;
};

type Row = {
  id: string;
  mailbox_id: string;
  raw_hash: string;
  route_version: number;
  accepted_at: number;
  attempts: number;
  recovery_silent: number;
  item_id: string | null;
  state: 'pending' | 'blocked' | 'delivered';
};

export type Receipt = { id: string; mailboxId: string; deliveryId: string; rawHash: string };
export type InventoryReceipt = Receipt & {
  itemState: 'missing' | 'present' | 'deleted' | 'purged';
  rawKey: string | null;
  bytes: number | null;
  attachments: number;
  duplicate: boolean;
};
export type ReceiveResult = { id?: string | null; mailboxId?: string; quotaExceeded?: boolean; blocked?: string };

type Dependencies = {
  resolveRecipient(recipient: string): Promise<{ mailboxId: string } | null | undefined>;
  receipts(ids: string[]): Promise<Receipt[]>;
  deliver(envelope: Envelope, raw: ArrayBuffer, silent: boolean): Promise<ReceiveResult>;
  now?: () => number;
};

export const recoveryQueue = 'festapp-webmail-inbound-recovery';
const PREFIX = 'inbound/v1/';
const HASH = /^[a-f0-9]{64}$/;
const LEASE_MS = 180_000;
const PAGE = 25;
const BATCH = 6;
const MAX_BACKOFF = 120_000;

function recipientDomain(recipient: string) {
  const at = recipient.lastIndexOf('@');
  return at > 0 ? recipient.slice(at + 1).toLowerCase() : '';
}

export function matchesRecipientDomain(recipient: string, domains = '') {
  const domain = recipientDomain(recipient);
  return Boolean(domain) && domains.split(',').some(entry => entry.trim().toLowerCase() === domain);
}

function deliveryId(sender: string, recipient: string, rawHash: string) {
  return digest(JSON.stringify([1, sender, recipient, rawHash]));
}

function key(id: string) {
  return PREFIX + id + '.eml';
}

class Blocked extends Error {}

function hex(bytes: ArrayBuffer) {
  return Array.from(new Uint8Array(bytes), byte => byte.toString(16).padStart(2, '0')).join('');
}

function validEnvelopeAddress(value: unknown): value is string {
  return typeof value === 'string' && value.length <= 320 && !/[\x00-\x20\x7f]/.test(value);
}

async function verifiedEnvelope(object: R2Object): Promise<Envelope> {
  const serialized = object.customMetadata?.envelope;
  let envelope: Envelope;
  try {
    envelope = JSON.parse(serialized ?? 'null');
  } catch {
    throw new Blocked('invalid_original');
  }
  if (!envelope || !validEnvelopeAddress(envelope.sender) || !validEnvelopeAddress(envelope.recipient)
    || !recipientDomain(envelope.recipient) || envelope.recipient !== envelope.recipient.toLowerCase()
    || !UUID.test(envelope.mailboxId) || !Number.isSafeInteger(envelope.routeVersion) || envelope.routeVersion <= 0
    || !Number.isSafeInteger(envelope.acceptedAt) || envelope.acceptedAt <= 0
    || !HASH.test(envelope.id) || !HASH.test(envelope.rawHash) || key(envelope.id) !== object.key
    || envelope.rawSize !== object.size || object.size > MAX_MAIL_BYTES
    || !object.checksums.sha256 || hex(object.checksums.sha256) !== envelope.rawHash
    || await deliveryId(envelope.sender, envelope.recipient, envelope.rawHash) !== envelope.id) {
    throw new Blocked('invalid_original');
  }
  return envelope;
}

function matches(row: Row, envelope: Envelope) {
  return row.id === envelope.id && row.mailbox_id === envelope.mailboxId
    && row.raw_hash === envelope.rawHash && row.route_version === envelope.routeVersion
    && row.accepted_at === envelope.acceptedAt;
}

function matchesReceipt(row: Row, receipt: Receipt) {
  return receipt.deliveryId === row.id && receipt.mailboxId === row.mailbox_id
    && receipt.rawHash === row.raw_hash && UUID.test(receipt.id)
    && (row.item_id === null || row.item_id === receipt.id);
}

export function inbound(bindings: InboundBindings, deps: Dependencies) {
  const { INBOUND_DB: db, INBOUND_RAW: bucket, INBOUND_SIGNAL: queue } = bindings;
  if (!db || !bucket || !queue) throw new Error('inbound_bindings_unavailable');
  const now = deps.now ?? Date.now;

  async function write(sql: string, ...args: unknown[]) {
    const result = await db!.prepare(sql).bind(...args).run();
    if (!result.success) throw new Error('inbound_ledger_unavailable');
    return result.meta.changes;
  }

  async function record(envelope: Envelope) {
    const { id, mailboxId, rawHash, routeVersion, acceptedAt } = envelope;
    const inserted = await db!.prepare(`INSERT INTO inbound_deliveries
      (id, mailbox_id, raw_hash, route_version, accepted_at, next_at) VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO NOTHING RETURNING *`)
      .bind(id, mailboxId, rawHash, routeVersion, acceptedAt, acceptedAt).first<Row>();
    const row = inserted ?? await db!.prepare('SELECT * FROM inbound_deliveries WHERE id=?').bind(id).first<Row>();
    if (!row || !matches(row, envelope)) throw new Error('inbound_ledger_conflict');
  }

  async function receive(message: ForwardableEmailMessage) {
    if (message.rawSize > MAX_MAIL_BYTES) {
      message.setReject('Message size exceeds the mailbox limit');
      return;
    }
    const raw = await new Response(message.raw).arrayBuffer();
    if (raw.byteLength > MAX_MAIL_BYTES) {
      message.setReject('Message size exceeds the mailbox limit');
      return;
    }
    const sender = message.from;
    const recipient = message.to.toLowerCase();
    if (raw.byteLength !== message.rawSize || !validEnvelopeAddress(sender) || !validEnvelopeAddress(recipient)) {
      throw new Error('inbound_envelope_unavailable');
    }
    const rawHash = await digest(raw);
    const id = await deliveryId(sender, recipient, rawHash);
    const objectKey = key(id);
    // A prior R2 write pins the original destination even if a retry arrives
    // after an alias was moved, removed or paused.
    let object = await bucket!.head(objectKey);
    if (!object) {
      const route = await db!.prepare(`SELECT v.version AS version, r.mailbox_id,
        p.recipient IS NOT NULL AS paused,
        v.route_count=(SELECT count(*) FROM inbound_routes WHERE version=v.version) AS complete
        FROM inbound_route_domains d JOIN inbound_route_versions v ON v.version=d.active_version AND v.domain=d.domain
        LEFT JOIN inbound_routes r ON r.version=v.version AND r.recipient=?
        LEFT JOIN inbound_paused_addresses p ON p.recipient=?
        WHERE d.domain=?`).bind(recipient, recipient, recipientDomain(recipient))
        .first<{ version: number; mailbox_id: string | null; paused: number; complete: number }>();
      if (!route?.complete || !Number.isSafeInteger(route.version) || route.version <= 0) {
        throw new Error('inbound_routes_unavailable');
      }
      // A reachable registry is authoritative, including when a snapshot route was removed.
      // Undefined means the registry is unavailable. An outage can use a pinned snapshot
      // route, while a miss is retryable so an unverified address is not accepted.
      const current = route.paused ? null : await deps.resolveRecipient(recipient);
      if (current === undefined && !route.mailbox_id) throw new Error('inbound_routes_unavailable');
      const mailboxId = current === undefined ? route.mailbox_id : current?.mailboxId;
      if (!mailboxId) {
        // Check for a concurrent first acceptance under the previous version.
        object = await bucket!.head(objectKey);
        if (!object) {
          message.setReject('Unknown or unavailable mailbox');
          return;
        }
      } else {
        if (!UUID.test(mailboxId)) throw new Error('inbound_routes_unavailable');
        const envelope: Envelope = { id, sender, recipient, mailboxId,
          routeVersion: route.version, ...(current && current.mailboxId !== route.mailbox_id ? { routeSource: 'canonical' } : {}),
          acceptedAt: now(), rawHash, rawSize: raw.byteLength };
        object = await bucket!.put(objectKey, raw, {
          onlyIf: { etagDoesNotMatch: '*' }, sha256: rawHash,
          httpMetadata: { contentType: 'message/rfc822' },
          customMetadata: { envelope: JSON.stringify(envelope) },
        }) ?? await bucket!.head(objectKey);
      }
    }
    if (!object) throw new Error('inbound_original_unavailable');
    const envelope = await verifiedEnvelope(object);
    if (envelope.id !== id || envelope.rawHash !== rawHash || envelope.sender !== sender
      || envelope.recipient !== recipient || envelope.rawSize !== raw.byteLength) {
      throw new Error('inbound_original_conflict');
    }
    await record(envelope);
    try {
      await queue!.send(id);
    } catch {
      console.warn('webmail_inbound_signal_failed');
    }
  }

  async function consume(id: string) {
    if (!HASH.test(id)) return;
    const lease = crypto.randomUUID();
    const time = now();
    const row = await db!.prepare(`UPDATE inbound_deliveries SET lease_token=?, lease_until=?, attempts=attempts+1
      WHERE id=? AND state='pending' AND next_at<=? AND lease_until<=?
        AND EXISTS(SELECT 1 FROM inbound_control WHERE singleton=1 AND delivery_paused=0)
      RETURNING *`).bind(lease, time + LEASE_MS, id, time, time).first<Row>();
    if (!row) return;

    let result: ReceiveResult;
    try {
      // Check the database before touching objects. A lost HTTP response may
      // have committed, and the recipient might already have deleted the item.
      const [receipt] = await deps.receipts([id]);
      if (receipt) {
        if (!matchesReceipt(row, receipt)) throw new Blocked('receipt_conflict');
        result = receipt;
      } else {
        const object = await bucket!.get(key(id));
        if (!object) throw new Blocked('missing_original');
        const envelope = await verifiedEnvelope(object);
        if (!matches(row, envelope)) throw new Blocked('original_conflict');
        const raw = await object.arrayBuffer();
        if (raw.byteLength !== envelope.rawSize || await digest(raw) !== envelope.rawHash) {
          throw new Blocked('invalid_original');
        }
        result = await deps.deliver(envelope, raw, row.recovery_silent === 1);
      }
      if (result.blocked && ['route_changed', 'receipt_conflict', 'invalid_mime', 'invalid_payload', 'payload_too_large'].includes(result.blocked)) {
        throw new Blocked(result.blocked);
      }
      if (result.quotaExceeded && result.mailboxId === row.mailbox_id) throw new Blocked('quota');
      if (!result.id || !UUID.test(result.id) || result.mailboxId !== row.mailbox_id) throw new Blocked('invalid_receipt');
    } catch (error) {
      const blocked = error instanceof Blocked;
      const delay = Math.min(MAX_BACKOFF, 10_000 * 2 ** Math.min(row.attempts - 1, 4));
      await write(`UPDATE inbound_deliveries SET state=?, next_at=?, last_error=?, lease_token=NULL, lease_until=0
        WHERE id=? AND lease_token=?`, blocked ? 'blocked' : 'pending', now() + delay,
      blocked ? error.message : 'delivery_unavailable', id, lease);
      return;
    }
    await write(`UPDATE inbound_deliveries SET state='delivered', item_id=?, delivered_at=?,
      last_error=NULL, lease_token=NULL, lease_until=0 WHERE id=? AND lease_token=?`, result.id, now(), id, lease);
  }

  // R2 notifications are hints only. Never route or hydrate from event fields.
  async function objectCreated(value: unknown) {
    const event = value as { bucket?: unknown; object?: { key?: unknown }; action?: unknown } | null;
    if (!bindings.WEBMAIL_INBOUND_RAW_BUCKET) throw new Error('inbound_bucket_not_configured');
    if (event?.bucket !== bindings.WEBMAIL_INBOUND_RAW_BUCKET ||
      typeof event.action !== 'string' || !['PutObject', 'CopyObject', 'CompleteMultipartUpload'].includes(event.action)) return;
    const path = event.object?.key;
    if (typeof path !== 'string') return;
    const id = path.slice(PREFIX.length, -4);
    if (!HASH.test(id) || key(id) !== path) return;
    const row = await db!.prepare('SELECT * FROM inbound_deliveries WHERE id=?').bind(id).first<Row>();
    if (!row) {
      const object = await bucket!.head(path);
      if (!object) throw new Error('inbound_original_missing');
      const envelope = await verifiedEnvelope(object);
      if (envelope.id !== id) throw new Error('inbound_original_conflict');
      await record(envelope);
    }
    await write('UPDATE inbound_deliveries SET event_seen_at=? WHERE id=? AND event_seen_at IS NULL', now(), id);
    // consume checks the lease, pause flag, receipt and pinned envelope. This
    // also wakes an existing pending row whose normal queue signal was lost.
    if (!row || row.state === 'pending') await consume(id);
  }

  async function recover() {
    const scan = await db!.prepare('SELECT scan_after FROM inbound_control WHERE singleton=1').first<string>('scan_after');
    if (scan === null) throw new Error('inbound_scan_unavailable');
    const page = await bucket!.list({ prefix: PREFIX, startAfter: scan || undefined, limit: PAGE });
    for (const entry of page.objects) {
      const id = entry.key.slice(PREFIX.length, -'.eml'.length);
      if (!HASH.test(id) || entry.key !== key(id)) continue;
      if (await db!.prepare('SELECT 1 FROM inbound_deliveries WHERE id=?').bind(id).first()) continue;
      const object = await bucket!.head(entry.key);
      if (!object) continue;
      try {
        await record(await verifiedEnvelope(object));
      } catch (error) {
        if (!(error instanceof Blocked)) throw error;
        console.error('webmail_inbound_invalid_orphan', { id });
      }
    }
    const last = page.objects.at(-1)?.key;
    if (page.truncated && (!last || last <= scan)) throw new Error('inbound_scan_stalled');
    const next = page.truncated ? last! : '';
    await write(`UPDATE inbound_control SET scan_after=?, scan_progress_at=?,
      scan_completed_at=CASE WHEN ?='' THEN ? ELSE scan_completed_at END WHERE singleton=1 AND scan_after=?`,
      next, now(), next, now(), scan);
  }

  async function sweep() {
    const time = now();
    const rows = await db!.prepare(`SELECT id FROM (
        SELECT id, accepted_at, row_number() OVER (PARTITION BY mailbox_id ORDER BY accepted_at, id) AS position
        FROM inbound_deliveries WHERE state='pending' AND next_at<=? AND lease_until<=?
          AND EXISTS(SELECT 1 FROM inbound_control WHERE singleton=1 AND delivery_paused=0)
      ) ORDER BY position, accepted_at, id LIMIT ?`).bind(time, time, BATCH).all<{ id: string }>();
    for (const { id } of rows.results) await consume(id);
  }

  async function status() {
    const [summary, reasons, blocked, progress] = await db!.batch<Record<string, unknown>>([
      db!.prepare(`SELECT count(*) FILTER (WHERE state='pending') AS pending,
        min(accepted_at) FILTER (WHERE state='pending') AS oldest_pending_at,
        max(event_seen_at) AS last_event_at,
        max(event_seen_at-accepted_at) FILTER (WHERE event_seen_at>=?) AS max_event_lag_ms_24h,
        count(*) FILTER (WHERE state='blocked') AS blocked,
        max(delivered_at) AS last_delivered_at FROM inbound_deliveries`).bind(now() - 86_400_000),
      db!.prepare(`SELECT last_error AS reason, count(*) AS count FROM inbound_deliveries
        WHERE state<>'delivered' AND last_error IS NOT NULL GROUP BY last_error ORDER BY last_error`),
      db!.prepare(`SELECT id, mailbox_id, accepted_at, attempts, last_error FROM inbound_deliveries
        WHERE state='blocked' ORDER BY accepted_at, id LIMIT 50`),
      db!.prepare(`SELECT scan_progress_at,scan_completed_at,delivery_paused,events_enabled_at,
        (SELECT min(accepted_at) FROM inbound_deliveries WHERE event_seen_at IS NULL
          AND accepted_at>=events_enabled_at) AS oldest_unseen_at FROM inbound_control WHERE singleton=1`),
    ]);
    const oldest = summary.results[0].oldest_pending_at;
    return { ...summary.results[0], ...progress.results[0],
      oldest_pending_age_ms: typeof oldest === 'number' ? Math.max(0, now() - oldest) : null,
      reasons: reasons.results, blockedDeliveries: blocked.results };
  }

  async function retry(id: string) {
    return await write(`UPDATE inbound_deliveries SET state='pending', next_at=?, attempts=0, last_error=NULL
      WHERE id=? AND state='blocked'`, now(), id) === 1;
  }

  async function compare(from: number, to: number, after: string) {
    const rows = (await db!.prepare(`SELECT * FROM inbound_deliveries
      WHERE state='delivered' AND delivered_at>=? AND delivered_at<? AND id>?
      ORDER BY id LIMIT 50`).bind(from, to, after).all<Row>()).results;
    const receipts = rows.length ? await deps.receipts(rows.map(row => row.id)) : [];
    const byId = new Map(receipts.map(receipt => [receipt.deliveryId, receipt]));
    return {
      rows: rows.map(row => {
        const receipt = byId.get(row.id);
        return { id: row.id, mailboxId: row.mailbox_id, itemId: row.item_id,
          status: !receipt ? 'missing' : matchesReceipt(row, receipt) ? 'present' : 'conflict' };
      }),
      next: rows.length === 50 ? rows.at(-1)!.id : null,
    };
  }

  // One bounded, read-only page. Never return storage paths, headers or addresses.
  async function inventory(from: number, to: number, after: string, mail: R2Bucket,
    lookup: (ids: string[]) => Promise<InventoryReceipt[]>) {
    const rows = (await db!.prepare(`SELECT * FROM inbound_deliveries
      WHERE accepted_at>=? AND accepted_at<? AND id>? ORDER BY id LIMIT 10`)
      .bind(from, to, after).all<Row>()).results;
    const receipts = rows.length ? await lookup(rows.map(row => row.id)) : [];
    const byId = new Map(receipts.map(receipt => [receipt.deliveryId, receipt]));
    const results = [];
    for (const row of rows) {
      const original = await bucket!.head(key(row.id));
      let raw = 'missing';
      if (original) {
        try { raw = matches(row, await verifiedEnvelope(original)) ? 'present' : 'conflict'; }
        catch (error) {
          if (!(error instanceof Blocked)) throw error;
          raw = 'invalid';
        }
      }
      const receipt = byId.get(row.id);
      const status = !receipt ? 'missing' : matchesReceipt(row, receipt) ? 'present' : 'conflict';
      let derived = 'unverified';
      if (receipt && status === 'present' && receipt.rawKey) {
        const root = 'mail/' + row.mailbox_id + '/incoming/';
        if (receipt.rawKey.startsWith(root) &&
          /^[a-f0-9]{64}\/[a-f0-9-]{36}\/original\.eml$/.test(receipt.rawKey.slice(root.length))) {
          const prefix = receipt.rawKey.slice(0, -'original.eml'.length);
          const page = await mail.list({ prefix, limit: 1000 });
          const files = page.objects;
          const source = files.find(item => item.key === receipt.rawKey);
          if (page.truncated) derived = 'incomplete';
          else if (!source) derived = 'missing';
          else if (files.length !== receipt.attachments + 1 ||
            files.reduce((total, item) => total + item.size, 0) !== receipt.bytes ||
            (!receipt.duplicate && source.checksums.sha256 && hex(source.checksums.sha256) !== row.raw_hash)) {
            derived = 'conflict';
          } else derived = 'present';
        } else derived = 'conflict';
      }
      results.push({ id: row.id, state: row.state, raw, receipt: status,
        item: status === 'present' ? receipt?.itemState : undefined, derived });
    }
    return { rows: results, next: rows.length === 10 ? rows.at(-1)!.id : null };
  }

  return { receive, consume, objectCreated, recover, sweep, status, retry, compare, inventory };
}

// Older durable deliveries predate the recipient stamp on MAIL. The object UUID
// encodes the first 128 bits of the delivery ID. Use a primary-key range and
// require the committed item, mailbox and stored bytes to match the receipt.
export async function legacyRecipient(bindings: InboundBindings, mailboxId: string, messageId: string,
  objectId: string, original: R2Object) {
  const { INBOUND_DB: db, INBOUND_RAW: bucket } = bindings;
  if (!db || !bucket || !UUID.test(objectId) || !original.checksums.sha256) return;
  const prefix = objectId.replaceAll('-', '');
  const row = await db.prepare(`SELECT id, mailbox_id, raw_hash, route_version, accepted_at FROM inbound_deliveries
    WHERE id BETWEEN ? AND ? AND mailbox_id=? AND item_id=? AND state='delivered' AND raw_hash=?`)
    .bind(prefix.padEnd(64, '0'), prefix.padEnd(64, 'f'), mailboxId, messageId, hex(original.checksums.sha256)).first<Row>();
  if (!row) return;
  const object = await bucket.head(key(row.id));
  if (!object) return;
  const envelope = await verifiedEnvelope(object);
  if (matches(row, envelope)) return envelope.recipient;
}
