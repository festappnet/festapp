import assert from 'node:assert/strict';
import { test } from 'node:test';
import { authentication } from './delivery';
import worker from './index';

const box = 'aaaa0000-0000-0000-0000-000000000001';
const item = 'aaaa0000-0000-0000-0000-000000000002';
const recipient = 'alias@example.org';
const trace = 'Received: from host by cloudflare-email.net\r\n for <Alias@Example.org>; date';
const result = 'Authentication-Results: mx.cloudflare.net; dmarc=pass (p=reject) header.from=Example.com;\r\n' +
  ' spf=none smtp.helo=helo.example.com; spf=pass smtp.mailfrom=bounce@mailer.example.com; dkim=pass header.d=example.com';
const expected = { spf: { status: 'pass', domain: 'mailer.example.com' }, dmarc: { status: 'pass', domain: 'example.com' },
  dkim: { status: 'pass', domain: 'example.com' } };
function raw(...lines: string[]) {
  return new TextEncoder().encode([...lines, 'To: other@example.org', '', 'private message'].join('\r\n')).buffer;
}

test('only the first receiving result counts, preserving folded headers and separating HELO from MAIL FROM', () => {
  assert.deepEqual(authentication(raw(trace, result), recipient), expected);
  const none = 'Authentication-Results: mx.cloudflare.net; dmarc=none header.from=example.com; spf=pass smtp.helo=host';
  assert.deepEqual(authentication(raw(trace, none, result), recipient), { dmarc: { status: 'none' } });
  assert.deepEqual(authentication(raw(trace, 'Authentication-Results: untrusted.example; spf=fail', result), recipient), {});
  assert.deepEqual(authentication(raw(trace, result), 'other@example.org'), {});
  assert.deepEqual(authentication(raw('Received: by elsewhere', trace, result), recipient), {});
  assert.deepEqual(authentication(raw(trace, result).slice(0, -22), recipient), {});
  assert.deepEqual(authentication(raw(trace, '', result), recipient), {});
});

test('comments and quoted ARC properties preserve the other Cloudflare results', () => {
  const withArc = result.replace('(p=reject)', '(DMARC policy (reject); checked)')
    + '; arc=pass smtp.remote-ip="2001:db8::1"';
  assert.deepEqual(authentication(raw(trace, withArc), recipient), expected);
  assert.deepEqual(authentication(raw(trace, withArc.slice(0, -1)), recipient), {});
});

test('delivery uses exact original authorization, reads only a prefix and rejects an identical archive without provenance', async t => {
  let reads = 0;
  let stamped = false;
  const key = `mail/${box}/incoming/${'a'.repeat(64)}/${item}/original.eml`;
  const env = { SUPABASE_URL: 'https://backend.example.org', SUPABASE_ANON_KEY: 'test',
    MAIL: { async get(path: string, options: R2GetOptions) {
      reads++;
      assert.equal(path, key);
      assert.deepEqual(options.range, { offset: 0, length: 65536 });
      return { customMetadata: stamped ? { smtpRecipient: recipient } : undefined,
        arrayBuffer: async () => raw(trace, result) };
    } } } as unknown as Parameters<typeof worker.fetch>[1];
  let allowed = false;
  t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    assert.equal(url.pathname, '/rest/v1/rpc/webmail');
    assert.equal(new Headers(init.headers).get('authorization'), 'Bearer session');
    assert.deepEqual(JSON.parse(String(init.body)), {
      p_action: 'attachment_scope', p_data: { mailboxId: box, messageId: item, raw: true },
    });
    return Response.json({ ok: allowed, key });
  });
  const read = (authenticated = true) => worker.fetch(new Request(`https://mail.example.org/mail-api/files/${box}/${item}/delivery`,
    { headers: authenticated ? { authorization: 'Bearer session' } : {} }) as Parameters<typeof worker.fetch>[0], env);
  assert.equal((await read(false)).status, 401);
  assert.equal((await read()).status, 404);
  assert.equal(reads, 0);
  allowed = true;
  assert.deepEqual(await (await read()).json(), {});
  stamped = true;
  const response = await read();
  assert.equal(response.headers.get('cache-control'), 'no-store');
  assert.deepEqual(await response.json(), { recipient, ...expected });
});
