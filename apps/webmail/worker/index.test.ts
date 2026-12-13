import assert from 'node:assert/strict';
import { test } from 'node:test';
import worker from './index';

const box = 'aaaa0000-0000-0000-0000-000000000001';
const item = 'aaaa0000-0000-0000-0000-000000000002';
const example = 'From: sender@example.com\r\nTo: hello@example.org\r\nMessage-ID: <first@example.com>\r\nSubject: Ahoj\r\n\r\nText';

test('SMTP only succeeds after the original is durable and inbound is recorded', async (t) => {
  const steps: string[] = [];
  let reject = false;
  const email = () => ({ from: 'sender@example.com', to: 'hello@example.org', raw: new Response(example).body,
    rawSize: example.length, setReject: () => { reject = true; } }) as unknown as ForwardableEmailMessage;
  const env = { SUPABASE_URL: 'https://backend.example.org', WEBMAIL_TRANSPORT_TOKEN: 'test-secret',
    MAIL: { async put(key: string) { assert.match(key, new RegExp(`^mail/${box}/incoming/[0-9a-f]{64}/[a-f0-9-]{36}/original.eml$`)); steps.push('r2'); } } } as unknown as Parameters<typeof worker.email>[1];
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
  assert.equal(reject, true);
  request.mock.mockImplementation(async () => Response.json({}, { status: 503 }));
  reject = false;
  await assert.rejects(worker.email(email(), env));
  assert.equal(reject, false);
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
