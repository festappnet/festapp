import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { DatabaseSync, type SQLInputValue } from 'node:sqlite';
import { test, type TestContext } from 'node:test';
import worker from './index';
import { legacyRecipient, recoveryQueue } from './inbound';
import { digest } from './mail';
import { webmailTransport } from '../../../supabase/functions/webmail-transport/handler';

const boxA = '00000000-0000-4000-8000-000000000001';
const boxB = '00000000-0000-4000-8000-000000000002';
const firstDomain = 'absolventskyvelehrad.cz';
const secondDomain = 'receive.example.invalid';
const otherAddress = 'fixture@' + secondDomain;
const alias = 'fixture-alias@absolventskyvelehrad.cz';
const addressA = 'fixture-a@absolventskyvelehrad.cz';
const addressB = 'fixture-b@absolventskyvelehrad.cz';
const secret = 'fixture-token-'.repeat(4);
const cron = { cron: '* * * * *' } as ScheduledController;
const windowStart = 1_800_000_000_000;
const attachment = Buffer.from('synthetic attachment\x00\xff', 'latin1');

type Env = Parameters<typeof worker.email>[1];
type Stored = { key: string; size: number; bytes: ArrayBuffer; customMetadata?: Record<string, string>; checksums: { sha256?: ArrayBuffer } };

function bucket() {
  const objects = new Map<string, Stored>();
  const r2 = {
    offline: false,
    objects,
    async put(key: string, value: ArrayBuffer, options: R2PutOptions) {
      if (r2.offline) throw new Error('test R2 outage');
      const hash = await digest(value);
      assert.equal(options.sha256, hash);
      if (options.onlyIf && objects.has(key)) return null;
      const sha256 = Uint8Array.from(Buffer.from(hash, 'hex')).buffer;
      const object = { key, size: value.byteLength, bytes: value.slice(0), customMetadata: options.customMetadata, checksums: { sha256 } };
      objects.set(key, object);
      return object;
    },
    async head(key: string) {
      if (r2.offline) throw new Error('test R2 outage');
      return objects.get(key) ?? null;
    },
    async get(key: string) {
      const object = await r2.head(key);
      return object && { ...object, async arrayBuffer() { return object.bytes.slice(0); } };
    },
    async list({ prefix, startAfter, limit }: { prefix: string; startAfter?: string; limit: number }) {
      if (r2.offline) throw new Error('test R2 outage');
      const keys = [...objects.keys()].filter(key => key.startsWith(prefix) && key > (startAfter ?? '')).sort();
      return { truncated: keys.length > limit, objects: keys.slice(0, limit).map(key => objects.get(key)) };
    },
  };
  return r2;
}

function source(subject: string, withId = true) {
  return [
    'From: Fixture <sender@example.invalid>', `To: ${addressA}, ${addressB}`,
    ...(withId ? ['Message-ID: <same-id@example.invalid>'] : []),
    `Subject: ${subject}`, 'MIME-Version: 1.0', 'Content-Type: multipart/mixed; boundary="fixture"', '',
    '--fixture', 'Content-Type: text/plain', '', subject, '--fixture',
    'Content-Type: application/octet-stream', 'Content-Disposition: attachment; filename="fixture.bin"',
    'Content-Transfer-Encoding: base64', '', attachment.toString('base64'), '--fixture--', '',
  ].join('\r\n');
}

function harness(t: TestContext) {
  let time = windowStart;
  t.mock.method(Date, 'now', () => time);
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  for (const migration of ['0001_inbound', '0002_inbound_recovery']) {
    db.exec(readFileSync(new URL(`../d1/${migration}.sql`, import.meta.url), 'utf8'));
  }
  db.exec(`INSERT INTO inbound_route_versions VALUES(1,'${firstDomain}',3);
      INSERT INTO inbound_routes VALUES(1,'${firstDomain}','${alias}','${boxA}'),
        (1,'${firstDomain}','${addressA}','${boxA}'),(1,'${firstDomain}','${addressB}','${boxB}');
      INSERT INTO inbound_route_domains VALUES('${firstDomain}',1);`);
  const raw = bucket();
  const mail = bucket();
  const signals: string[] = [];
  const fail = { ledger: false, signal: false };
  function prepare(sql: string) {
    return { bind(...args: SQLInputValue[]) {
      const query = () => {
        if (fail.ledger && sql.startsWith('INSERT INTO inbound_deliveries')) throw new Error('test D1 outage');
        return db.prepare(sql);
      };
      return {
        async first(column?: string) {
          const row = query().get(...args);
          return column ? row?.[column] ?? null : row ?? null;
        },
        async run() { return { success: true, meta: { changes: query().run(...args).changes } }; },
        async all() { return { results: query().all(...args) }; },
      };
    } };
  }
  const env = {
    SUPABASE_URL: 'https://backend.example.invalid',
    WEBMAIL_TRANSPORT_TOKEN: secret,
    WEBMAIL_INBOUND_RAW_BUCKET: 'test-raw',
    WEBMAIL_INBOUND_OPERATIONS_TOKEN: secret,
    WEBMAIL_DURABLE_INBOUND_DOMAINS: `${firstDomain}, ${secondDomain.toUpperCase()}`, MAIL: mail, INBOUND_RAW: raw,
    INBOUND_DB: {
      prepare: (sql: string) => ({ ...prepare(sql).bind(), ...prepare(sql) }),
      batch: (queries: { all(): unknown }[]) => Promise.all(queries.map(query => query.all())),
    },
    INBOUND_SIGNAL: { async send(id: string) {
      if (fail.signal) throw new Error('test queue signal loss');
      signals.push(id);
    } },
  } as unknown as Env;
  function receive(email: string, recipient: string) {
    const bytes = new TextEncoder().encode(email);
    const reject = t.mock.fn();
    const message = {
      from: 'sender@example.invalid', to: recipient, rawSize: bytes.byteLength,
      raw: new Response(bytes).body, setReject: reject,
    } as unknown as ForwardableEmailMessage;
    return worker.email(message, env).then(() => reject.mock.calls[0]?.arguments[0]);
  }
  async function queue(id: unknown, name = 'festapp-webmail-inbound') {
    const ack = t.mock.fn();
    await worker.queue({ queue: name, messages: [{ body: id, ack }] } as unknown as MessageBatch<unknown>, env);
    assert.equal(ack.mock.callCount(), 1);
  }
  function ops(path: string, method = 'GET', token = secret) {
    const request = new Request(`https://mail.example.invalid/internal/inbound/${path}`, {
      method, headers: { authorization: `Bearer ${token}` },
    });
    return worker.fetch(request as Parameters<typeof worker.fetch>[0], env);
  }
  return { env, db, raw, mail, signals, fail, receive, queue, ops, advance(ms: number) { time += ms; },
    tick: () => worker.scheduled(cron, env) };
}

test('receipt of mail waits for verified R2 and D1, while route publishing fails closed', async t => {
  const h = harness(t);
  const fetch = t.mock.method(globalThis, 'fetch', (url: URL, init: RequestInit) => {
    assert.ok(url.pathname.endsWith('/webmail_resolve_recipient'));
    const { p_recipient } = JSON.parse(String(init.body));
    return Response.json(p_recipient === addressA ? { mailboxId: boxA } : null);
  });
  assert.equal(await h.receive(source('unknown'), 'unknown@absolventskyvelehrad.cz'), 'Unknown or unavailable mailbox');
  assert.equal(fetch.mock.callCount(), 1);
  assert.equal(await h.receive(source('removed snapshot alias'), alias), 'Unknown or unavailable mailbox');
  assert.equal(h.raw.objects.size, 0);
  fetch.mock.mockImplementationOnce(async () => new Response(null, { status: 503 }));
  await assert.rejects(h.receive(source('unknown during outage'), 'unknown@absolventskyvelehrad.cz'), /temporarily_unavailable/);
  assert.equal(h.raw.objects.size, 0);
  h.db.exec(`INSERT INTO inbound_paused_addresses VALUES('${alias}');`);
  assert.equal(await h.receive(source('paused'), alias), 'Unknown or unavailable mailbox');
  assert.equal(fetch.mock.callCount(), 3);
  h.db.exec('UPDATE inbound_route_versions SET route_count=4;');
  await assert.rejects(h.receive(source('incomplete'), addressA), /temporarily_unavailable/);
  h.db.exec('UPDATE inbound_route_versions SET route_count=3;');

  h.raw.offline = true;
  await assert.rejects(h.receive(source('R2 failure'), addressA), /temporarily_unavailable/);
  assert.equal(h.signals.length, 0);
  h.raw.offline = false;
  h.fail.ledger = true;
  const orphan = source('D1 failure');
  await assert.rejects(h.receive(orphan, addressA), /temporarily_unavailable/);
  assert.equal(h.raw.objects.size, 1);
  assert.equal(h.signals.length, 0);
  h.fail.ledger = false;

  // Orphan recovery works even when no sender retries and no signal exists.
  fetch.mock.mockImplementation(async () => new Response(null, { status: 503 }));
  await h.tick();
  assert.equal(h.db.prepare('SELECT mailbox_id FROM inbound_deliveries').get()?.mailbox_id, boxA);
  h.db.exec(`UPDATE inbound_routes SET mailbox_id='${boxB}' WHERE recipient='${addressA}';`);
  await Promise.all([h.receive(orphan, addressA), h.receive(orphan, addressA.toUpperCase())]);
  assert.equal(h.raw.objects.size, 1);
  assert.equal(h.db.prepare('SELECT mailbox_id FROM inbound_deliveries').get()?.mailbox_id, boxA);
  assert.deepEqual(h.signals, [h.signals[0], h.signals[0]]);
  assert.equal((await h.ops('status', 'GET', 'bad-token')).status, 403);
});

test('configured domains require their own complete route snapshot and preserve unconfigured ingress', async t => {
  const h = harness(t);
  const backend = t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    assert.ok(url.pathname.endsWith('/webmail_resolve_recipient'));
    const { p_recipient } = JSON.parse(String(init.body));
    const mailboxId = p_recipient === otherAddress ? boxB : p_recipient === addressA ? boxA : undefined;
    return Response.json(mailboxId ? { mailboxId } : null);
  });
  const email = source('separate route version');
  await assert.rejects(h.receive(email, otherAddress), /temporarily_unavailable/);
  assert.equal(backend.mock.callCount(), 0);
  assert.equal(await h.receive(email, 'fixture@not-' + firstDomain), 'Unknown or unavailable mailbox');
  assert.equal(backend.mock.callCount(), 1);
  h.db.exec(`INSERT INTO inbound_route_versions VALUES(2,'${secondDomain}',1);
    INSERT INTO inbound_routes VALUES(2,'${secondDomain}','${otherAddress}','${boxB}');
    INSERT INTO inbound_route_domains VALUES('${secondDomain}',2);`);
  await Promise.all([h.receive(email, addressA), h.receive(email, otherAddress)]);
  const rows = h.db.prepare('SELECT mailbox_id,route_version FROM inbound_deliveries ORDER BY route_version').all();
  assert.deepEqual(rows.map(row => [row.mailbox_id, row.route_version]), [[boxA, 1], [boxB, 2]]);
});

test('R2 repairs a missing D1 write independently of history and observes retries and pauses', async t => {
  const h = harness(t);
  let commits = 0;
  t.mock.method(globalThis, 'fetch', async (url: URL) => {
    if (url.pathname.endsWith('/webmail_resolve_recipient')) return Response.json({ mailboxId: boxA });
    if (url.pathname.endsWith('/webmail_inbound_receipts')) return Response.json([]);
    assert.ok(url.pathname.endsWith('/webmail_receive'));
    commits++;
    return Response.json({ id: boxB, mailboxId: boxA });
  });
  const email = source('event before ledger');
  h.fail.ledger = true;
  await assert.rejects(h.receive(email, addressA), /temporarily_unavailable/);
  const [key, object] = [...h.raw.objects][0];
  const event = { action: 'PutObject', bucket: 'test-raw', object: { key }, mailboxId: boxB };
  await assert.rejects(h.queue(event, recoveryQueue), /webmail_inbound_event_failed/);
  h.fail.ledger = false;
  for (const wrong of [{ bucket: 'wrong' }, { action: 'DeleteObject' }, { object: { key: key + '.bak' } }]) {
    await h.queue({ ...event, ...wrong }, recoveryQueue);
  }
  assert.equal(h.db.prepare('SELECT count(*) AS n FROM inbound_deliveries').get()?.n, 0);
  h.raw.objects.delete(key);
  await assert.rejects(h.queue(event, recoveryQueue), /webmail_inbound_event_failed/);
  h.raw.objects.set(key, { ...object, customMetadata: {} });
  await assert.rejects(h.queue(event, recoveryQueue), /webmail_inbound_event_failed/);
  h.raw.objects.set(key, object);
  for (let i = 0; i < 36_000; i++) h.raw.objects.set('inbound/v1/' + i.toString(16).padStart(64, '0') + '.eml', object);
  const list = t.mock.method(h.raw, 'list');
  h.db.exec('UPDATE inbound_control SET delivery_paused=1');
  h.advance(45_000);
  await Promise.all([h.queue(event, recoveryQueue), h.queue(event, recoveryQueue)]);
  assert.equal(list.mock.callCount(), 0);
  assert.equal(commits, 0);
  assert.equal(h.db.prepare('SELECT mailbox_id FROM inbound_deliveries').get()?.mailbox_id, boxA);
  h.db.exec('UPDATE inbound_control SET delivery_paused=0');
  await Promise.all([h.queue(event, recoveryQueue), h.receive(email, addressA)]);
  h.advance(240_000);
  await h.queue(event, recoveryQueue);
  assert.equal(commits, 1);
  const state = await (await h.ops('status')).json() as Record<string, unknown>;
  assert.equal(state.max_event_lag_ms_24h, 45_000);
  assert.equal(state.pending, 0);
  assert.equal(state.blocked, 0);
  assert.ok(!JSON.stringify(state).includes(addressA));
});

test('missing ordinary signal, failed backend, blocked input and scan progress remain distinguishable', async t => {
  const h = harness(t);
  let available = false;
  t.mock.method(console, 'warn', () => {});
  t.mock.method(globalThis, 'fetch', async (url: URL) => {
    if (url.pathname.endsWith('/webmail_resolve_recipient')) return Response.json({ mailboxId: boxA });
    if (!available) return new Response(null, { status: 503 });
    if (url.pathname.endsWith('/webmail_inbound_receipts')) return Response.json([]);
    return new Response(null, { status: 422 });
  });
  h.fail.signal = true;
  await h.receive(source('lost signal'), addressA);
  assert.deepEqual(h.signals, []);
  const key = [...h.raw.objects.keys()][0];
  await h.queue({ bucket: 'test-raw', action: 'PutObject', object: { key } }, recoveryQueue);
  h.advance(15_000);
  const read = async () => await (await h.ops('status')).json() as Record<string, unknown>;
  const state = await read();
  assert.equal(state.oldest_pending_age_ms, 15_000);
  assert.deepEqual(state.reasons, [{ reason: 'delivery_unavailable', count: 1 }]);
  available = true;
  await h.tick();
  const next = await read();
  assert.equal(next.scan_progress_at, Date.now());
  assert.equal(next.scan_completed_at, Date.now());
  assert.equal(next.blocked, 1);
  assert.deepEqual(next.reasons, [{ reason: 'invalid_payload', count: 1 }]);
  h.raw.offline = true;
  h.advance(300_000);
  await assert.rejects(h.tick(), /webmail_scheduled_scan_failed/);
  assert.equal((await read()).scan_progress_at, next.scan_progress_at);
});

const dbUrl = process.env.FESTAPP_INBOUND_TEST_DB === '1' ? process.env.DATABASE_URL : undefined;

function postgres() {
  assert.ok(dbUrl && process.env.FESTAPP_DB_RUN_ID, 'Run inside a disposable Festapp DB lease');
  const target = new URL(dbUrl);
  assert.ok(target.hostname === '127.0.0.1' && target.pathname === '/festapp_run_' + process.env.FESTAPP_DB_RUN_ID);
  return (sql: string, input = '') => new Promise<unknown>((resolve, reject) => {
    const proc = spawn('psql', ['-XAtq', '-v', 'ON_ERROR_STOP=1', '-v', `input=${input}`], {
      env: { ...process.env, PGHOST: target.hostname, PGPORT: target.port, PGUSER: target.username,
        PGPASSWORD: decodeURIComponent(target.password), PGDATABASE: target.pathname.slice(1) },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    let stdout = '';
    let stderr = '';
    proc.stdout.on('data', data => { stdout += data; });
    proc.stderr.on('data', data => { stderr += data; });
    proc.on('error', reject);
    proc.on('close', code => {
      if (code !== 0) reject(new Error(stderr));
      else resolve(stdout.trim() ? JSON.parse(stdout.trim().split('\n').at(-1)!) : null);
    });
    proc.stdin.end(`SET statement_timeout='10s';\nSET request.jwt.claim.role = 'service_role';\n${sql}\n`);
  });
}

test('SMTP to real PostgreSQL survives outage, lost commit response, and parallel consumers', { skip: !dbUrl }, async t => {
  const h = harness(t);
  const psql = postgres();
  await psql(`
    UPDATE public.notification_runtime SET endpoint=NULL WHERE singleton;
    INSERT INTO public.organizations(title) VALUES('Synthetic inbound test') RETURNING id AS org \\gset
    INSERT INTO mail.webmail_settings(organization,enabled,receive,mobile_ios,mailbox_quota_bytes)
      VALUES(:org,true,true,true,1048576);
    INSERT INTO mail.webmail_domains(domain,organization,receive) VALUES('absolventskyvelehrad.cz',:org,true);
    INSERT INTO mail.webmail_boxes(id,organization,name,used_bytes)
      VALUES('${boxA}',:org,'Fixture A',0),('${boxB}',:org,'Fixture B',1048576);
    INSERT INTO mail.webmail_addresses(address,organization,mailbox,is_primary)
      VALUES('${addressA}',:org,'${boxA}',true),('${alias}',:org,'${boxA}',false),('${addressB}',:org,'${boxB}',true);
    INSERT INTO auth.users(id,email) VALUES('${boxA}',public.format_auth_email(:org,'observer@example.invalid'));
    INSERT INTO public.user_info(id,organization,email_readonly) VALUES('${boxA}',:org,'observer@example.invalid');
    INSERT INTO mail.webmail_members(mailbox,actor) VALUES('${boxA}','${boxA}'),('${boxB}','${boxA}');
    INSERT INTO mail.webmail_push_settings(organization,app_id,api_key) VALUES(:org,gen_random_uuid(),'fixture');`);

  let offline = true;
  let loseCommit = true;
  const sent: Record<string, unknown>[] = [];
  const receiveSql = "SELECT public.webmail_receive(:'input'::jsonb);";
  t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    return webmailTransport(new Request(url, init), {
      token: secret,
      async invoke(name, args) {
        if (offline) throw new Error('test PostgreSQL outage');
        if (name === 'webmail_resolve_recipient') {
          return psql("SELECT public.webmail_resolve_recipient(:'input');", String(args.p_recipient));
        }
        if (name === 'webmail_inbound_inventory') {
          return psql("SELECT public.webmail_inbound_inventory(ARRAY(SELECT jsonb_array_elements_text(:'input'::jsonb)));", JSON.stringify(args.p_ids));
        }
        if (name === 'webmail_inbound_receipts') {
          return psql("SELECT public.webmail_inbound_receipts(ARRAY(SELECT jsonb_array_elements_text(:'input'::jsonb)));", JSON.stringify(args.p_ids));
        }
        assert.equal(name, 'webmail_receive');
        const data = args.p_data as Record<string, unknown>;
        sent.push(data);
        const result = await psql(receiveSql, JSON.stringify(data));
        if (loseCommit && data.subject === 'first' && data.mailboxId === boxA) {
          loseCommit = false;
          throw new Error('test lost response after commit');
        }
        return result;
      },
    });
  });
  t.mock.method(console, 'warn', () => {});
  const first = source('first');
  assert.equal(await h.receive(first, addressA), undefined);
  const [firstId] = h.signals;
  await Promise.all([h.queue(firstId), h.queue(firstId)]);
  assert.equal(h.db.prepare('SELECT attempts FROM inbound_deliveries WHERE id=?').get(firstId)?.attempts, 1);
  h.fail.signal = true;
  await Promise.all([h.receive(first, addressA), h.receive(first, addressA), h.receive(first, addressB),
    h.receive(source('different bytes, same Message-ID'), addressA), h.receive(source('without ID', false), alias)]);
  // New candidates have no queue signal and the earlier one already expired.
  h.signals.length = 0;
  await h.tick();
  assert.equal(await psql("SELECT count(*) FROM mail.webmail_items WHERE mailbox IN ('"+boxA+"','"+boxB+"');"), 0);
  h.advance(10_000);
  offline = false;
  await h.tick();
  type Status = { pending: number; blocked: number; reasons: { reason: string }[];
    blockedDeliveries: { id: string; mailbox_id: string }[] };
  const readStatus = async () => await (await h.ops('status')).json() as Status;
  let status = await readStatus();
  assert.deepEqual([status.pending, status.blocked], [1, 1]);
  assert.deepEqual(status.reasons.map((row: { reason: string }) => row.reason), ['delivery_unavailable', 'quota']);
  const full = status.blockedDeliveries[0].id;
  assert.equal(status.blockedDeliveries[0].mailbox_id, boxB);

  const firstPayload = sent.find(data => data.subject === 'first' && data.mailboxId === boxA)!;
  // Competing PostgreSQL transactions use the same delivery ID but a new logical
  // message. Roll it back first to prove item, receipt, and notification vanish.
  const independent = { ...firstPayload, subject: 'concurrent', digest: '5'.repeat(64), rawHash: '4'.repeat(64),
    deliveryId: '6'.repeat(64), rawKey: `mail/${boxA}/incoming/${'5'.repeat(64)}/${boxA}/original.eml`, attachments: [] };
  const transaction = `BEGIN; ${receiveSql} ROLLBACK;`;
  assert.ok(await psql(transaction, JSON.stringify(independent)));
  assert.equal(await psql("SELECT count(*) FROM mail.webmail_inbound_receipts WHERE delivery_id=repeat('6',64);"), 0);
  const commits = await Promise.all([1, 2, 3].map(() => psql(receiveSql, JSON.stringify(independent))));
  assert.deepEqual(commits, [commits[0], commits[0], commits[0]]);
  assert.equal((await psql(receiveSql, JSON.stringify({ ...independent, rawHash: '7'.repeat(64) })) as { blocked: string }).blocked, 'receipt_conflict');
  assert.deepEqual(await psql(receiveSql, JSON.stringify({ ...independent, mailboxId: boxB })), { blocked: 'receipt_conflict' });

  await psql(`UPDATE mail.webmail_boxes SET used_bytes=0 WHERE id='${boxB}';`);
  assert.equal((await h.ops(`retry/${full}`, 'POST')).status, 202);
  h.advance(120_000);
  await h.tick();
  status = await readStatus();
  assert.deepEqual([status.pending, status.blocked], [0, 0]);
  assert.equal(sent.filter(data => data.subject === 'first' && data.mailboxId === boxA).length, 1);
  const items = await psql(`SELECT jsonb_agg(jsonb_build_object('mailbox',mailbox,'subject',content->>'subject',
    'rawKey',raw_key,'attachment',content#>>'{attachments,0,id}'))
    FROM mail.webmail_items WHERE mailbox IN ('${boxA}','${boxB}') AND content->>'subject'<>'concurrent';`) as
    { mailbox: string; subject: string; rawKey: string; attachment: string }[];
  assert.deepEqual(items.map(i => [i.mailbox, i.subject].join(':')).sort(),
    [[boxA, 'first'], [boxB, 'first'], [boxA, 'different bytes, same Message-ID'], [boxA, 'without ID']].map(i => i.join(':')).sort());
  for (const item of items) {
    assert.equal(Buffer.from(h.mail.objects.get(item.rawKey)!.bytes).toString(), source(item.subject, item.subject !== 'without ID'));
    assert.deepEqual(Buffer.from(h.mail.objects.get(item.rawKey.replace('original.eml', 'attachments/' + item.attachment))!.bytes), attachment);
  }
  assert.equal(await psql(`SELECT count(*) FROM public.log_notifications WHERE data->>'mailbox' IN ('${boxA}','${boxB}');`), 5);

  const inventory = await (await h.ops(`inventory?from=${windowStart}&to=${Date.now() + 1}`)).json() as {
    rows: { state: string; receipt: string; raw: string; derived: string }[];
  };
  assert.equal(inventory.rows.length, 4);
  for (const entry of inventory.rows) {
    assert.deepEqual([entry.state, entry.receipt, entry.raw, entry.derived], ['delivered', 'present', 'present', 'present']);
  }
  assert.ok(!JSON.stringify(inventory).includes('mail/'));
  const compare = async () => await (await h.ops(`compare?from=${windowStart}&to=${Date.now() + 1}`)).json() as { rows: { id: string; status: string }[] };
  assert.deepEqual((await compare()).rows.map((row: { status: string }) => row.status), Array(4).fill('present'));
  await psql(`DELETE FROM mail.webmail_inbound_receipts WHERE delivery_id='${firstId}';`);
  assert.equal((await compare()).rows.find(row => row.id === firstId)?.status, 'missing');
  assert.equal(h.db.prepare('SELECT state FROM inbound_deliveries WHERE id=?').get(firstId)?.state, 'delivered');

  // Recover one reviewed item while retaining its previously sent notification.
  const firstItem = items.find(item => item.subject === 'first' && item.mailbox === boxA)!;
  await psql("DELETE FROM mail.webmail_items WHERE raw_key=:'input';", firstItem.rawKey);
  h.db.prepare(`UPDATE inbound_deliveries SET state='pending', recovery_silent=1, next_at=?,
    item_id=NULL, delivered_at=NULL WHERE id=?`).run(Date.now(), firstId);
  await h.tick();
  assert.equal(h.db.prepare('SELECT state FROM inbound_deliveries WHERE id=?').get(firstId)?.state, 'delivered');
  assert.equal(await psql(`SELECT count(*) FROM public.log_notifications WHERE data->>'mailbox' IN ('${boxA}','${boxB}');`), 5);

  // A new transport envelope with only a mutable hop header still deduplicates
  // against the existing item. Reassigning an alias cannot change its destination.
  h.fail.signal = false;
  await h.receive('Received: by relay.example.invalid\r\n' + first, addressA);
  await h.queue(h.signals.at(-1)!);
  assert.equal(await psql(`SELECT count(*) FROM mail.webmail_items WHERE mailbox='${boxA}' AND content->>'subject'='first';`), 1);
  await h.receive(source('moved alias'), alias);
  const oldAliasId = h.signals.at(-1)!;
  await psql(`UPDATE mail.webmail_addresses SET mailbox='${boxB}' WHERE address='${alias}';`);
  await h.queue(oldAliasId);
  assert.equal(h.db.prepare('SELECT last_error FROM inbound_deliveries WHERE id=?').get(oldAliasId)?.last_error, 'route_changed');
  assert.equal(await psql("SELECT count(*) FROM mail.webmail_items WHERE content->>'subject'='moved alias';"), 0);

  await h.receive(source('corrupted raw object'), addressA);
  const corrupted = h.signals.at(-1)!;
  const object = h.raw.objects.get(`inbound/v1/${corrupted}.eml`)!;
  new Uint8Array(object.bytes)[0] ^= 1;
  await h.queue(corrupted);
  assert.equal(h.db.prepare('SELECT last_error FROM inbound_deliveries WHERE id=?').get(corrupted)?.last_error, 'invalid_original');

  const replyAlias = 'finance-fixture@' + firstDomain;
  await psql(`SELECT to_jsonb(public.webmail_add_address_internal(organization,id,:'input',false,true))
    FROM mail.webmail_boxes WHERE id='${boxA}';`, replyAlias);
  const blindReply = source('Reply to the finance alias', false);
  assert.equal(await h.receive(blindReply, replyAlias), undefined);
  const replyDeliveryId = h.signals.at(-1)!;
  const aliasEnvelope = JSON.parse(h.raw.objects.get(`inbound/v1/${replyDeliveryId}.eml`)!.customMetadata!.envelope);
  assert.equal(aliasEnvelope.routeSource, 'canonical');
  assert.equal(aliasEnvelope.routeVersion, 1);
  await h.queue(replyDeliveryId);
  assert.equal(h.db.prepare('SELECT state FROM inbound_deliveries WHERE id=?').get(replyDeliveryId)?.state, 'delivered');
  const snapshot = await psql(`SELECT jsonb_agg(jsonb_build_object('address',a.address,'mailbox',a.mailbox))
    FROM mail.webmail_addresses a JOIN mail.webmail_domains d USING(organization,domain)
    JOIN mail.webmail_settings s USING(organization) WHERE a.domain=:'input' AND d.receive AND s.receive;`,
  firstDomain) as { address: string; mailbox: string }[];
  h.db.exec('BEGIN');
  h.db.prepare('INSERT INTO inbound_route_versions VALUES(2,?,?)').run(firstDomain, snapshot.length);
  const addRoute = h.db.prepare('INSERT INTO inbound_routes VALUES(2,?,?,?)');
  for (const route of snapshot) addRoute.run(firstDomain, route.address, route.mailbox);
  h.db.prepare('UPDATE inbound_route_domains SET active_version=2 WHERE domain=?').run(firstDomain);
  h.db.exec('COMMIT');
  assert.equal(await h.receive(blindReply, replyAlias), undefined);
  assert.equal(h.signals.at(-1), replyDeliveryId);
  await h.queue(replyDeliveryId);
  assert.equal(await psql(`SELECT count(*) FROM mail.webmail_items WHERE mailbox='${boxA}'
    AND content->>'subject'='Reply to the finance alias' AND NOT (content->'to' ? :'input');`, replyAlias), 1);
  assert.equal(sent.at(-1)?.recipient, replyAlias);

  const subject = 'Příjezd v pátek';
  const conversation = [
    { id: 'root', author: 'anna', subject, to: addressA },
    { id: 'parallel', author: 'pavel', subject, to: addressA },
    { id: 'reply', author: 'tomas', subject: `Re: ${subject}`, parent: 'root', references: ['parallel'], to: replyAlias },
    { id: 'next', author: 'klara', subject: `Re: ${subject}`, parent: 'missing', references: ['root', 'reply'], to: addressA },
    { id: 'changed', author: 'klara', subject: 'Jiný termín příjezdu', parent: 'reply', to: addressA },
  ];
  const internetId = (id: string) => `<threading-${id}@example.invalid>`;
  for (const mail of conversation) {
    const headers = [`From: ${mail.author}@example.invalid`, `To: ${mail.to}`, `Subject: ${mail.subject}`,
      `Message-ID: ${internetId(mail.id)}`];
    if (mail.parent) headers.push(`In-Reply-To: ${internetId(mail.parent)}`);
    if (mail.references) headers.push(`References: ${mail.references.map(internetId).join(' ')}`);
    assert.equal(await h.receive([...headers, '', 'Přijedeme včas.'].join('\r\n'), mail.to), undefined);
    await h.queue(h.signals.at(-1)!);
  }
  const stored = await psql(`SELECT jsonb_object_agg(split_part(internet_id,'@',1),
    jsonb_build_object('id',id,'thread',thread_id,'parent',reply_to_id)) FROM mail.webmail_items
    WHERE mailbox='${boxA}' AND internet_id LIKE 'threading-%@example.invalid';`) as
    Record<string, { id: string; thread: string; parent: string | null }>;
  const root = stored['threading-root'];
  const parallel = stored['threading-parallel'];
  const reply = stored['threading-reply'];
  const next = stored['threading-next'];
  const changed = stored['threading-changed'];
  assert.equal(root.thread, root.id);
  assert.equal(parallel.thread, parallel.id);
  assert.equal(reply.thread, root.id);
  assert.equal(reply.parent, root.id);
  assert.equal(next.thread, root.id);
  assert.equal(next.parent, reply.id);
  assert.equal(changed.thread, changed.id);
  assert.equal(changed.parent, null);

  await psql("DELETE FROM mail.webmail_addresses WHERE address=:'input';", replyAlias);
  assert.equal(await h.receive(source('new mail to the removed alias'), replyAlias), 'Unknown or unavailable mailbox');
  assert.equal(await h.receive(blindReply, replyAlias), undefined);
  assert.equal(h.signals.at(-1), replyDeliveryId);
});

test('parallel spam checks cannot overspend or charge a retry twice', { skip: !dbUrl }, async () => {
  const psql = postgres();
  const box = 'bbbb0000-0000-0000-0000-000000000008';
  await psql(`
    INSERT INTO public.organizations(title) VALUES('AI budget test') RETURNING id AS org \\gset
    INSERT INTO mail.webmail_settings(organization,enabled,receive,spam_enabled,spam_budget_cents)
      VALUES(:org,true,true,true,1);
    INSERT INTO mail.webmail_domains(domain,organization,receive) VALUES('budget.invalid',:org,true);
    INSERT INTO mail.webmail_boxes(id,organization,name) VALUES('${box}',:org,'Test');
    INSERT INTO mail.webmail_addresses(address,organization,mailbox,is_primary)
      VALUES('mail@budget.invalid',:org,'${box}',true);`);
  const reserve = (n: number) => psql(`SELECT public.webmail_reserve_classification(
    '${box}','mail@budget.invalid',lpad('${n}',64,'0'))->'allowed';`);
  const retries = await Promise.all([reserve(1), reserve(1), reserve(1)]);
  assert.equal(retries.filter(Boolean).length, 1);
  const claims = await Promise.all(Array.from({ length: 12 }, (_, i) => reserve(i + 2)));
  assert.equal(claims.filter(Boolean).length, 9);
  assert.equal(await psql(`SELECT reserved_nanos FROM billing.webmail_ai_months
    WHERE organization=(SELECT organization FROM mail.webmail_boxes WHERE id='${box}');`), 10 * 24576 * 38);
});

test('legacy SMTP recipient requires a matching durable delivery, exact mailbox, message and checksum', async t => {
  const h = harness(t);
  await h.receive(source('envelope'), alias.toUpperCase());
  const id = h.signals[0];
  const object = [...h.raw.objects.values()][0] as unknown as R2Object;
  const uuid = id.slice(0, 32).replace(/(.{8})(.{4})(.{4})(.{4})(.{12})/, '$1-$2-$3-$4-$5');
  const read = (mailbox = boxA, item = boxB) => legacyRecipient(h.env, mailbox, item, uuid, object);
  assert.equal(await read(), undefined);
  h.db.prepare("UPDATE inbound_deliveries SET state='delivered',item_id=? WHERE id=?").run(boxB, id);
  assert.equal(await read(), alias);
  assert.equal(await read(boxB), undefined);
  assert.equal(await read(boxA, boxA), undefined);
  assert.equal(await legacyRecipient(h.env, boxA, boxB, uuid, { ...object, checksums: { sha256: new ArrayBuffer(32) } } as R2Object), undefined);
});
