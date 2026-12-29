import assert from 'node:assert/strict';
import test from 'node:test';
import { unzipSync } from 'fflate';
import worker from './index';
import { buildExport, exportKey, sweepExports } from './exportJob';
import { originalWithoutBcc } from './original';

const mailbox = 'aaaa0000-0000-0000-0000-000000000001';
const id = 'aaaa0000-0000-0000-0000-000000000002';
const lease = 'aaaa0000-0000-0000-0000-000000000003';
const rawKey = `mail/${mailbox}/incoming/${'b'.repeat(64)}/${id}/original.eml`;
const zipKey = exportKey(id, lease);

test('original inspection preserves bytes and refuses blind recipient headers across chunks', async () => {
  const stream = (chunks: string[]) => new ReadableStream<Uint8Array>({
    start(controller) {
      for (const chunk of chunks) controller.enqueue(new TextEncoder().encode(chunk));
      controller.close();
    },
  });
  const clean = ['From: sender@example.org\r\n', 'Subject: Ahoj\r\n\r', '\nBcc: appears in the body'];
  const original = await originalWithoutBcc(stream(clean));
  assert.ok(original);
  assert.equal(await new Response(original).text(), clean.join(''));
  assert.equal(await originalWithoutBcc(stream(['From: sender@example.org\r\nResent-B', 'cc: hidden@example.org\r\n\r\nText'])), undefined);
  assert.equal(await originalWithoutBcc(stream(['Subject: ' + 'a'.repeat(128 * 1024), '\r\n\r\nText'])), undefined);
});

test('queue writes a readable archive through multipart storage and cleans up only ledger keys', async () => {
  const calls: string[] = [];
  const parts: Buffer[] = [];
  const raw = 'Message-ID: <receipt@example.org>\r\n\r\nProgram.';
  const mail = { async get(key: string) {
    assert.equal(key, rawKey);
    return { body: new Response(raw).body, size: raw.length };
  } } as unknown as R2Bucket;
  const objects = {
    async createMultipartUpload(key: string) {
      assert.equal(key, zipKey);
      return {
        uploadId: 'private-test-upload',
        async uploadPart(partNumber: number, bytes: Uint8Array) {
          parts.push(Buffer.from(bytes));
          return { partNumber, etag: 'part' };
        },
        async complete() { return { key, size: Buffer.concat(parts).length }; },
        async abort() { calls.push('abort'); },
      };
    },
    resumeMultipartUpload(key: string, uploadId: string) {
      assert.equal(key, zipKey);
      assert.equal(uploadId, 'private-test-upload');
      return { async abort() { calls.push('cleanup-upload'); } };
    },
    async delete(key: string) { assert.equal(key, zipKey); calls.push('delete-object'); },
  } as unknown as R2Bucket;

  const fake = async <T>(action: string, args: object) => {
    calls.push(action);
    const results: Record<string, unknown> = {
      claim: { id, lease, mailboxId: mailbox, scope: { folders: ['inbox'] }, total: 1 },
      multipart: { ok: true },
      page: [{ id, revision: 1, date: '2026-12-01T10:00:00Z', labels: [], folder: 'inbox', source: { rawKey } }],
      finish: { stored: true },
      sweep: { queued: [id], delete: [{ key: zipKey, uploadId: 'private-test-upload' }] },
      deleted: { ok: true },
    };
    if (action === 'finish') assert.deepEqual(args, { id, lease,
      counts: { selected: 1, original: 1, reconstructed: 0, skipped: 0, missingAttachments: 0, originalHeadersChecked: true } });
    return results[action] as T;
  };

  await buildExport(id, mail, objects, fake);
  const zipped = unzipSync(Buffer.concat(parts));
  assert.match(Buffer.from(zipped['folders/1-inbox.mbox']).toString(), /Message-ID: <receipt@example.org>/);
  assert.equal(JSON.parse(Buffer.from(zipped['manifest.json']).toString()).counts.original, 1);
  assert.deepEqual(calls, ['claim', 'multipart', 'page', 'finish']);
  const queue = { async sendBatch(messages: { body: string }[]) {
    assert.deepEqual(messages, [{ body: id }]);
    calls.push('send');
  } } as unknown as Queue<string>;
  await sweepExports(objects, queue, fake);
  assert.deepEqual(calls.slice(-5), ['sweep', 'send', 'cleanup-upload', 'delete-object', 'deleted']);
});

test('direct download validates mailbox, job and bearer through PostgreSQL before opening private R2', async (t) => {
  let opened = 0;
  let valid = true;
  const contents = 'zip bytes';
  const env = {
    SUPABASE_URL: 'https://backend.example.org',
    SUPABASE_ANON_KEY: 'public',
    EXPORTS: { async get(key: string) {
      assert.equal(key, zipKey);
      opened++;
      return { body: new Response(contents).body, size: contents.length };
    } },
  } as unknown as Parameters<typeof worker.fetch>[1];
  const backend = t.mock.method(globalThis, 'fetch', async (url: URL, init: RequestInit) => {
    assert.equal(url.pathname, '/rest/v1/rpc/webmail_export');
    assert.deepEqual(JSON.parse(String(init.body)), {
      p_action: 'authorize', p_data: { mailboxId: mailbox, organization: 8, exportId: id },
    });
    const bearer = new Headers(init.headers).get('authorization');
    return valid && bearer === 'Bearer original-session' ? Response.json({ lease }) : Response.json({}, { status: 403 });
  });
  const request = (token?: string) => worker.fetch(new Request(
    `https://mail.example.org/mail-api/exports/${id}?mailbox=${mailbox}&organization=8`,
    { headers: token ? { authorization: `Bearer ${token}` } : {} },
  ) as Parameters<typeof worker.fetch>[0], env);
  assert.equal((await request()).status, 401);
  assert.equal(backend.mock.callCount(), 0);
  assert.equal((await request('changed-session')).status, 403);
  assert.equal(opened, 0);
  const response = await request('original-session');
  assert.equal(await response.text(), contents);
  assert.equal(response.headers.get('cache-control'), 'private, no-store');
  assert.match(response.headers.get('content-disposition') ?? '', /attachment.*festapp-mail.zip/);
  valid = false;
  assert.equal((await request('original-session')).status, 403);
  assert.equal(opened, 1);
  assert.equal(backend.mock.callCount(), 3);
});
