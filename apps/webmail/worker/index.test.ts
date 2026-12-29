import assert from 'node:assert/strict';
import { test } from 'node:test';
import worker from './index';

const box = 'aaaa0000-0000-0000-0000-000000000001';
const item = 'aaaa0000-0000-0000-0000-000000000002';
const example = 'From: sender@example.com\r\nTo: hello@example.org\r\nMessage-ID: <first@example.com>\r\nSubject: Ahoj\r\n\r\nText';

test('SMTP only succeeds after the original is durable and inbound is recorded', async (t) => {
  const steps: string[] = [];
  let rejection: string | undefined;
  const email = () => ({ from: 'sender@example.com', to: 'hello@example.org', raw: new Response(example).body,
    rawSize: example.length, setReject: (reason: string) => { rejection = reason; } }) as unknown as ForwardableEmailMessage;
  const env = { SUPABASE_URL: 'https://backend.example.org', WEBMAIL_TRANSPORT_TOKEN: 'test-secret',
    MAIL: { async put(key: string, _value: ArrayBuffer, options: R2PutOptions) {
      assert.deepEqual(options.customMetadata, { smtpRecipient: 'hello@example.org' });
      assert.match(key, new RegExp(`^mail/${box}/incoming/[0-9a-f]{64}/[a-f0-9-]{36}/original.eml$`)); steps.push('r2'); } } } as unknown as Parameters<typeof worker.email>[1];
  const request = t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    assert.equal(new Headers(init.headers).get('authorization'), 'Bearer test-secret');
    if (url.pathname.endsWith('resolve_recipient')) { steps.push('resolve'); return Response.json({ mailboxId: box }); }
    steps.push('record');
    const { p_data } = JSON.parse(String(init.body));
    assert.equal(p_data.recipient, 'hello@example.org');
    assert.equal(p_data.subject, 'Ahoj');
    return Response.json({ id: item, mailboxId: box });
  });
  await worker.email(email(), env);
  assert.deepEqual(steps, ['resolve', 'r2', 'record']);
  request.mock.mockImplementation(async () => Response.json(null));
  await worker.email(email(), env);
  assert.equal(rejection, 'Unknown or unavailable mailbox');
  assert.deepEqual(steps, ['resolve', 'r2', 'record'], 'unknown recipients never reach storage');
  request.mock.mockImplementation(async () => Response.json({}, { status: 503 }));
  rejection = undefined;
  await assert.rejects(worker.email(email(), env));
  assert.equal(rejection, undefined, 'an unavailable directory is a retryable failure');
});

test('public config does not leak service credentials and invalid storage auth fails closed', async () => {
  const env = { SUPABASE_URL: 'https://backend.example.org', SUPABASE_ANON_KEY: 'public', WEBMAIL_TRANSPORT_TOKEN: 'test-secret',
    WEBMAIL_STORAGE_TOKEN: 'storage-secret', LOGIN_ORGANIZATIONS: '[{"id":3,"name":"Tickets"}]' } as unknown as Parameters<typeof worker.fetch>[1];
  const config = await worker.fetch(new Request('https://mail.example.org/mail-api/config') as Parameters<typeof worker.fetch>[0], env);
  assert.equal(config.headers.get('cache-control'), 'no-store');
  assert.deepEqual(await config.json(), { url: 'https://backend.example.org', anonKey: 'public', organizations: [{ id: 3, name: 'Tickets' }] });
  const protectedFile = await worker.fetch(new Request(`https://mail.example.org/internal/files/${box}/${item}`, { headers: { authorization: 'Bearer invalid' } }) as Parameters<typeof worker.fetch>[0], env);
  assert.equal(protectedFile.status, 403);
});

test('dedicated mail origins identify one platform and the shared host lists every platform', async () => {
  const organizations = [
    { id: 8, name: 'Velehrad', mailOrigin: 'https://mail.example.org', appOrigin: 'https://app.example.org', timeZone: 'Europe/Prague' },
    { id: 3, name: 'Vstupenky', mailOrigin: 'https://mail.festapp.net', appOrigin: 'https://vstupenky.online', newsletterOnly: true },
  ];
  const env = { SUPABASE_URL: 'https://backend.example.org', SUPABASE_ANON_KEY: 'public',
    LOGIN_ORGANIZATIONS: JSON.stringify(organizations) } as Parameters<typeof worker.fetch>[1];
  for (const [origin, expected, shared] of [
    ['https://mail.example.org', [organizations[0]], undefined],
    ['https://mail.festapp.net', organizations, true],
    ['https://other.example.org', [], undefined],
  ] as const) {
    const config = await worker.fetch(new Request(`${origin}/mail-api/config`) as Parameters<typeof worker.fetch>[0], env);
    const data = await config.json() as { organizations: unknown[]; shared?: true };
    assert.deepEqual(data.organizations, expected);
    assert.equal(data.shared, shared);
  }
});

test('mail favicon uses its own app icon and falls back without following redirects', async (t) => {
  const env = {
    LOGIN_ORGANIZATIONS: JSON.stringify([
      { id: 8, mailOrigin: 'https://mail.example.org', appOrigin: 'https://app.example.org' },
      { id: 3, mailOrigin: 'https://mail.festapp.net', appOrigin: 'https://vstupenky.online' },
    ]),
    ASSETS: { async fetch(request: Request) {
      assert.equal(new URL(request.url).pathname, '/mail-icon.svg');
      return new Response('mail envelope', { headers: { 'content-type': 'image/svg+xml' } });
    } },
  } as unknown as Parameters<typeof worker.fetch>[1];
  const upstream = t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    assert.equal(url.href, 'https://app.example.org/android-chrome-192x192.png');
    assert.equal(init.redirect, 'manual');
    return new Response('tenant icon', { headers: { 'content-type': 'image/png' } });
  });
  const read = (host: string) => worker.fetch(new Request(`https://${host}/favicon.ico?tenant=other`) as Parameters<typeof worker.fetch>[0], env);
  const icon = await read('mail.example.org');
  assert.equal(icon.headers.get('content-type'), 'image/png');
  assert.equal(await icon.text(), 'tenant icon');
  assert.equal(await (await read('mail.festapp.net')).text(), 'mail envelope');
  assert.equal(upstream.mock.callCount(), 1);
  upstream.mock.mockImplementation(async () => Response.redirect('https://elsewhere.example.org/icon.png'));
  assert.equal(await (await read('mail.example.org')).text(), 'mail envelope');
});

test('settings use the configured tenant app version without following redirects', async (t) => {
  const env = { LOGIN_ORGANIZATIONS: JSON.stringify([
    { id: 8, mailOrigin: 'https://mail.example.org', appOrigin: 'https://app.example.org' },
    { id: 3, mailOrigin: 'https://mail.example.net', appOrigin: 'https://app.example.net' },
  ]) } as Parameters<typeof worker.fetch>[1];
  const upstream = t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    assert.equal(url.href, 'https://app.example.org/festapp-version.json');
    assert.equal(init.redirect, 'manual');
    return Response.json({ version: '0.20.732+1336', deployment: 'unneeded metadata' });
  });
  const read = (organization: number) => worker.fetch(new Request(`https://mail.example.org/mail-api/app-version?organization=${organization}`) as Parameters<typeof worker.fetch>[0], env);
  assert.equal((await read(3)).status, 404);
  assert.equal(upstream.mock.callCount(), 0);
  const version = await read(8);
  assert.equal(version.headers.get('cache-control'), 'no-store');
  assert.deepEqual(await version.json(), { version: '0.20.732+1336' });
  upstream.mock.mockImplementation(async () => Response.redirect('https://elsewhere.example.org/festapp-version.json'));
  assert.equal((await read(8)).status, 502);
  assert.equal(upstream.mock.callCount(), 2);
  upstream.mock.mockImplementation(async () => Response.json({ version: 'invalid' }));
  assert.equal((await read(8)).status, 502);
});

test('authenticated inline upload validates scope, records metadata and stores the original bytes', async (t) => {
  const image = Uint8Array.of(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a);
  let recorded: { id: string; cid: string } | undefined;
  const env = {
    SUPABASE_URL: 'https://backend.example.org', SUPABASE_ANON_KEY: 'public', WEBMAIL_TRANSPORT_TOKEN: 'service-secret',
    MAIL: { async put(key: string, value: ArrayBuffer) {
      assert.equal(key, `mail/${box}/uploads/${recorded?.id}`);
      assert.deepEqual(new Uint8Array(value), image);
    } },
  } as unknown as Parameters<typeof worker.fetch>[1];
  t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    const headers = new Headers(init.headers);
    assert.equal(init.redirect, 'manual');
    if (url.pathname === '/auth/v1/user') {
      assert.equal(headers.get('authorization'), 'Bearer session');
      return Response.json({ id: item });
    }
    if (url.pathname === '/rest/v1/rpc/webmail') {
      assert.equal(headers.get('authorization'), 'Bearer session');
      assert.deepEqual(JSON.parse(String(init.body)), {
        p_action: 'attachment_scope', p_data: { mailboxId: box, write: true, size: image.length },
      });
      return Response.json({ ok: true });
    }
    assert.equal(url.pathname, '/functions/v1/webmail-transport/webmail_register_upload');
    assert.equal(headers.get('authorization'), 'Bearer service-secret');
    const { p_data } = JSON.parse(String(init.body));
    assert.equal(p_data.mailboxId, box);
    assert.equal(p_data.userId, item);
    assert.equal(p_data.type, 'image/png');
    assert.equal(p_data.size, image.length);
    recorded = p_data;
    return Response.json({ ok: true });
  });
  const request = new Request(`https://mail.example.org/mail-api/files/${box}?name=detail.png&inline=1`, {
    method: 'POST', headers: { authorization: 'Bearer session', 'content-length': String(image.length) }, body: image,
  }) as Parameters<typeof worker.fetch>[0];
  const result = await worker.fetch(request, env);
  assert.equal(result.status, 201);
  assert.ok(recorded);
  assert.deepEqual(await result.json(), {
    id: recorded.id, name: 'detail.png', type: 'image/png', size: image.length, cid: recorded.cid,
  });
});

test('historical receipt requires the exact checksum of the stored original', async (t) => {
  const valid = 'ab'.repeat(32);
  const objectKey = `mail/${box}/incoming/${'d'.repeat(64)}/${item}/original.eml`;
  const metadata = { recipient: 'hello@example.org', mailboxId: box, digest: 'd'.repeat(64), rawSize: 12, rawKey: objectKey, rawSha256: valid, attachments: [] };
  const env = { SUPABASE_URL: 'https://backend.example.org', WORKSPACE_IMPORT_TOKEN: 'archive-secret', WEBMAIL_TRANSPORT_TOKEN: 'service-secret',
    WORKSPACE_IMPORT_ORGANIZATION: '8', MAIL: { async head() { return { size: 12, checksums: { sha256: new Uint8Array(32).fill(0xab).buffer } }; } } } as unknown as Parameters<typeof worker.fetch>[1];
  let called = 0;
  t.mock.method(globalThis, 'fetch', async (_url: URL, init: RequestInit) => {
    called++;
    assert.equal(JSON.parse(String(init.body)).p_data.organization, 8);
    return Response.json({ id: item });
  });
  const record = (data: object) => worker.fetch(new Request('https://mail.example.org/internal/workspace/record', {
    method: 'POST', headers: { authorization: 'Bearer archive-secret' }, body: JSON.stringify(data),
  }) as Parameters<typeof worker.fetch>[0], env);
  assert.equal((await record({ ...metadata, rawSha256: '00'.repeat(32) })).status, 409);
  assert.equal(called, 0);
  assert.equal((await record(metadata)).status, 200);
  assert.equal(called, 1);
});

test('Webmail serves only the logo of the configured application on a dedicated host', async (t) => {
  const env = {
    LOGIN_ORGANIZATIONS: JSON.stringify([
      { id: 8, mailOrigin: 'https://mail.example.org', appOrigin: 'https://app.example.org' },
      { id: 3, mailOrigin: 'https://mail.example.net', appOrigin: 'https://app.example.net' },
    ]),
  } as Parameters<typeof worker.fetch>[1];
  const svg = '<svg xmlns="http://www.w3.org/2000/svg"/>';
  const fetchLogo = t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    assert.equal(url.href, 'https://app.example.org/brand-logo-light.svg');
    assert.equal(init.redirect, 'manual');
    assert.equal(init.headers, undefined);
    return new Response(svg, { headers: { 'content-type': 'image/svg+xml; charset=utf-8' } });
  });
  const request = (host: string) => new Request(`https://${host}/mail-api/brand-logo?url=https://other.example.net`, {
    headers: { authorization: 'Bearer session' },
  }) as Parameters<typeof worker.fetch>[0];
  const logo = await worker.fetch(request('mail.example.org'), env);
  assert.equal(logo.headers.get('content-type'), 'image/svg+xml');
  assert.match(logo.headers.get('content-security-policy') ?? '', /sandbox/);
  assert.equal(await logo.text(), svg);
  assert.equal((await worker.fetch(request('unknown.example.org'), env)).status, 404);
  assert.equal(fetchLogo.mock.callCount(), 1);
  fetchLogo.mock.mockImplementation(async () => new Response('<!doctype html>', { headers: { 'content-type': 'text/html' } }));
  assert.equal((await worker.fetch(request('mail.example.org'), env)).status, 404);
});

test('opt-in image frame has no message data, scripts or other network access', async () => {
  const request = new Request('https://mail.example.org/mail-api/image-frame?message=secret');
  const frame = await worker.fetch(request as Parameters<typeof worker.fetch>[0], {} as Parameters<typeof worker.fetch>[1]);
  assert.equal(frame.status, 200);
  assert.equal(frame.headers.get('referrer-policy'), 'no-referrer');
  const policy = frame.headers.get('content-security-policy')!;
  assert.match(policy, /default-src 'none'; img-src data: https:;/);
  assert.match(policy, /frame-ancestors 'self'/);
  assert.doesNotMatch(policy, /allow-scripts|script-src|connect-src/);
  assert.equal(await frame.text(), '<!doctype html><html><head></head><body></body></html>');
});

test('inference needs an explicit reservation and never blocks normal mail', async (t) => {
  const steps: string[] = [];
  let state: unknown;
  let allowed: boolean | null = false;
  let aiAvailable = false;
  const env = {
    SUPABASE_URL: 'https://backend.example.org', WEBMAIL_TRANSPORT_TOKEN: 'test-secret',
    MAIL: { async put() {} },
    AI: { async run(_model: string, input: { state: unknown }) {
      state = input.state;
      steps.push('infer');
      if (!aiAvailable) throw Error('unavailable');
      return Response.json({ model: 'clef-flash', usage: { input_tokens: 200 }, answers: { mail: {
        type: 'choice', choice: 'suspicious', confidence: 0.6,
        probabilities: { keep: 0.2, suspicious: 0.6, spam: 0.2 },
      } } });
    } },
  } as unknown as Parameters<typeof worker.email>[1];
  t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    const data = JSON.parse(String(init.body));
    if (url.pathname.endsWith('resolve_recipient')) return Response.json({ mailboxId: box });
    if (url.pathname.endsWith('reserve_classification')) {
      assert.deepEqual(Object.keys(data).sort(), ['p_digest', 'p_mailbox', 'p_recipient']);
      assert.equal(data.p_mailbox, box);
      steps.push('reserve');
      return allowed === null ? new Response(null, { status: 503 }) : Response.json({ allowed });
    }
    const classification = data.p_data.classification;
    if (classification?.verdict === 'suspicious') {
      assert.equal(classification.outcome, 'keep');
      assert.equal(classification.tokens, 200);
      steps.push('suspicious');
    } else {
      steps.push(classification?.outcome ?? 'normal');
    }
    return Response.json({ id: item, mailboxId: box });
  });
  const phishing = example.replace('\r\n\r\nText',
    '\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<a href="https://login.example/private">Verify</a>');
  for (allowed of [false, null, true]) {
    await worker.email({ from: 'sender@example.com', to: 'hello@example.org', raw: new Response(phishing).body,
      rawSize: phishing.length } as unknown as ForwardableEmailMessage, env);
  }
  aiAvailable = true;
  await worker.email({ from: 'sender@example.com', to: 'hello@example.org', raw: new Response(phishing).body,
    rawSize: phishing.length } as unknown as ForwardableEmailMessage, env);
  assert.deepEqual(steps, ['reserve', 'normal', 'reserve', 'normal', 'reserve', 'infer', 'error', 'reserve', 'infer', 'suspicious']);
  assert.deepEqual(state, { subject: 'Ahoj', body: 'Verify', senderDomain: 'example.com',
    linkDomains: 'login.example', linkLabels: 'Verify → login.example' });
});

test('only an authenticated allowlisted From domain skips the reservation and model', async t => {
  const steps: string[] = [];
  const env = {
    SUPABASE_URL: 'https://backend.example.org', WEBMAIL_TRANSPORT_TOKEN: 'test-secret',
    WEBMAIL_SPAM_ALLOWLIST_DOMAINS: 'absolventskyvelehrad.cz,festapp.net',
    MAIL: { async put() {} },
    AI: { async run() { steps.push('infer'); throw Error('unavailable'); } },
  } as unknown as Parameters<typeof worker.email>[1];
  t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    if (url.pathname.endsWith('resolve_recipient')) return Response.json({ mailboxId: box });
    if (url.pathname.endsWith('reserve_classification')) {
      steps.push('reserve');
      return Response.json({ allowed: true });
    }
    const data = JSON.parse(String(init.body)).p_data;
    steps.push(data.spamAllowlisted === true ? 'allowlisted' : data.classification?.outcome ?? 'normal');
    return Response.json({ id: item, mailboxId: box });
  });
  const trace = 'Received: from host by cloudflare-email.net for <hello@example.org>; date\r\n';
  const pass = 'Authentication-Results: mx.cloudflare.net; dmarc=pass header.from=Festapp.net\r\n';
  const fail = 'Authentication-Results: mx.cloudflare.net; dmarc=fail header.from=festapp.net\r\n';
  const mismatched = 'Authentication-Results: mx.cloudflare.net; dmarc=pass header.from=other.example\r\n';
  for (const [prefix, from] of [[trace + pass, 'Festapp.net'], [trace + fail + pass, 'festapp.net'],
    [trace + mismatched, 'festapp.net'], [trace + pass, 'sub.festapp.net'],
    [pass, 'festapp.net'], [trace + pass, 'other.example']]) {
    const message = prefix + example.replace('sender@example.com', 'sender@' + from);
    await worker.email({ from: 'bounce@other.example', to: 'hello@example.org',
      raw: new Response(message).body, rawSize: message.length } as unknown as ForwardableEmailMessage, env);
  }
  assert.deepEqual(steps, ['allowlisted', ...Array.from({ length: 5 }, () => ['reserve', 'infer', 'error']).flat()]);
});

test('structured link evidence is limited to the configured recipient domain', async t => {
  const submitted: string[] = [];
  const env = {
    SUPABASE_URL: 'https://link-evidence.example.org', WEBMAIL_TRANSPORT_TOKEN: 'test-secret',
    WEBMAIL_SPAM_LINK_EVIDENCE_DOMAINS: 'example.org',
    MAIL: { async put() {} },
    AI: { async run(_model: string, input: unknown) {
      submitted.push(JSON.stringify(input));
      throw new Error('test model unavailable');
    } },
  } as unknown as Parameters<typeof worker.email>[1];
  t.mock.method(globalThis, 'fetch', async (url: URL) => {
    if (url.pathname.endsWith('resolve_recipient')) return Response.json({ mailboxId: box });
    if (url.pathname.endsWith('reserve_classification')) return Response.json({ allowed: true });
    return Response.json({ id: item, mailboxId: box });
  });
  const raw = example.replace('\r\n\r\nText', '\r\n\r\nhttps://portal.example/login?token=TEST_ONLY');
  for (const to of ['hello@example.org', 'hello@sub.example.org']) {
    const message = { from: 'sender@example.com', to, raw: new Response(raw).body, rawSize: raw.length };
    await worker.email(message as unknown as ForwardableEmailMessage, env);
  }
  assert.equal(submitted.length, 2);
  assert.match(submitted[0], /linkSignals/);
  assert.doesNotMatch(submitted[0], /TEST_ONLY/);
  assert.match(submitted[1], /TEST_ONLY/);
});

test('verified paid registration contact skips AI and reuses a positive mailbox cache entry', async t => {
  const decisions: Array<[string | undefined, string | null]> = [];
  const deliveries: boolean[] = [];
  const env = {
    SUPABASE_URL: 'https://participant-backend.example.org', WEBMAIL_TRANSPORT_TOKEN: 'test-secret',
    MAIL: { async put() {} },
    AI: { async run() { assert.fail('classification should not run'); } },
  } as unknown as Parameters<typeof worker.email>[1];
  t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    if (url.pathname.endsWith('resolve_recipient')) return Response.json({ mailboxId: box });
    const data = JSON.parse(String(init.body));
    if (url.pathname.endsWith('reserve_classification')) {
      decisions.push([data.p_authenticated_from, data.p_digest]);
      return Response.json({ allowed: false, paidParticipant: data.p_authenticated_from === 'sender@example.com' });
    }
    deliveries.push(data.p_data.spamAllowlisted === true);
    return Response.json({ id: item, mailboxId: box });
  });
  const trace = 'Received: from host by cloudflare-email.net for <hello@example.org>; date\r\n';
  for (const [index, result] of ['pass', 'pass', 'fail'].entries()) {
    const auth = `Authentication-Results: mx.cloudflare.net; dmarc=${result} header.from=example.com;\r\n`
      + ' arc=pass smtp.remote-ip="2001:db8::1"\r\n';
    const message = trace + auth + example.replace('first@example.com', `participant-${index}@example.com`);
    await worker.email({ from: 'sender@example.com', to: 'hello@example.org',
      raw: new Response(message).body, rawSize: message.length } as unknown as ForwardableEmailMessage, env);
  }
  assert.deepEqual(decisions.map(([sender]) => sender), ['sender@example.com', undefined]);
  assert.ok(decisions.every(([, digest]) => Boolean(digest)));
  assert.deepEqual(deliveries, [true, true, false]);
});

test('manual spam feedback bypasses AI for a matching authenticated message', async t => {
  const deliveries: Array<{ spamFingerprint?: string; reuseSpam?: boolean; classification?: { outcome: string } }> = [];
  let previous: string | undefined;
  let inferenceCalls = 0;
  const env = {
    SUPABASE_URL: 'https://feedback-backend.example.org', WEBMAIL_TRANSPORT_TOKEN: 'test-secret',
    MAIL: { async put() {} },
    AI: { async run() { inferenceCalls++; throw Error('unavailable'); } },
  } as unknown as Parameters<typeof worker.email>[1];
  t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    if (url.pathname.endsWith('resolve_recipient')) return Response.json({ mailboxId: box });
    const data = JSON.parse(String(init.body));
    if (url.pathname.endsWith('reserve_classification')) {
      if (previous && data.p_spam_fingerprint === previous) return Response.json({ allowed: false, reuseSpam: true });
      return Response.json({ allowed: true });
    }
    deliveries.push(data.p_data);
    return Response.json({ id: item, mailboxId: box });
  });
  async function send(recipient: string, url: string, auth: 'pass' | 'fail' = 'pass') {
    const headers = `Received: from host by cloudflare-email.net for <${recipient}>; date\r\n`
      + `Authentication-Results: mx.cloudflare.net; dmarc=${auth} header.from=example.com\r\n`;
    const message = headers + example.replace('hello@example.org', recipient)
      .replace('<first@example.com>', `<${recipient}>`)
      .replace('\r\n\r\nText', `\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<a href="${url}">Verify</a>`);
    await worker.email({ from: 'sender@example.com', to: recipient,
      raw: new Response(message).body, rawSize: message.length } as unknown as ForwardableEmailMessage, env);
  }
  await send('hello@example.org', 'https://example.com/first');
  previous = deliveries[0].spamFingerprint;
  assert.match(previous ?? '', /^[0-9a-f]{64}$/);
  await send('other@example.org', 'https://example.com/first');
  assert.equal(deliveries[1].spamFingerprint, previous);
  assert.equal(deliveries[1].reuseSpam, true);
  assert.equal(deliveries[1].classification, undefined);
  assert.equal(inferenceCalls, 1);
  await send('other@example.org', 'https://example.com/other');
  await send('other@example.org', 'https://example.com/first', 'fail');
  assert.notEqual(deliveries[2].spamFingerprint, previous);
  assert.equal(deliveries[3].spamFingerprint, undefined);
  assert.equal(inferenceCalls, 3);
});

test('archive route observes missing objects and stream completion without calling them client receipts', async (t) => {
  const events: unknown[] = [];
  const reports: Promise<unknown>[] = [];
  const context = { waitUntil: (promise: Promise<unknown>) => { reports.push(promise); } } as ExecutionContext;
  let object = false;
  const env = {
    SUPABASE_URL: 'https://backend.example.org', SUPABASE_ANON_KEY: 'public', WEBMAIL_TRANSPORT_TOKEN: 'test-secret',
    EXPORTS: { get: async () => object ? { size: 3, body: new Response('zip').body } : null },
  } as unknown as Parameters<typeof worker.fetch>[1];
  t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    if (url.pathname==='/rest/v1/rpc/webmail_export') return Response.json({ lease: box, downloadId: item });
    assert.equal(url.pathname, '/functions/v1/webmail-transport/webmail_export_worker');
    assert.equal(new Headers(init.headers).get('authorization'), 'Bearer test-secret');
    events.push(JSON.parse(String(init.body)));
    return Response.json({ recorded: true });
  });
  const request = () => new Request(`https://mail.example.org/mail-api/exports/${item}?mailbox=${box}&organization=3`, {
    headers: { authorization: 'Bearer fixture-user' },
  }) as Parameters<typeof worker.fetch>[0];
  assert.equal((await worker.fetch(request(),env,context)).status,404);
  object = true;
  const received = await worker.fetch(request(),env,context);
  assert.equal(await received.text(),"zip");
  await Promise.all(reports);
  assert.deepEqual(events,[
    { p_action:"download_result",p_data:{ downloadId:item,state:"object_missing",bytes:0 } },
    { p_action:"download_result",p_data:{ downloadId:item,state:"stream_complete",bytes:3 } },
  ]);
});
