import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { test } from 'node:test';

const importer = fileURLToPath(new URL('../scripts/import-workspace.ts', import.meta.url));

test('Workspace apply checks all archive counts and destinations before writing', async () => {
  const tmp = await mkdtemp(join(tmpdir(), 'festapp-import-preflight-'));
  try {
    const original = 'From: canary@example.org\r\nSubject: Archiv\r\n\r\nPuvodni zprava\r\n';
    const sourceHash = createHash('sha256').update(original).digest('hex');
    await writeFile(join(tmp, 'first.eml'), original);
    await writeFile(join(tmp, 'second.eml'), original);
    const calls = join(tmp, 'requests.txt');
    const objectKeys = join(tmp, 'object-keys.txt');
    const uploaded = join(tmp, 'uploaded.eml');
    const recorded = join(tmp, 'record.json');
    const mock = join(tmp, 'mock.mjs');
    await writeFile(mock, `
      import { appendFileSync, writeFileSync } from 'node:fs';
      const receipts = new Map();
      globalThis.fetch = async (url, request) => {
        const action = url.pathname.split('/').at(-1);
        appendFileSync(${JSON.stringify(calls)}, action + '\\n');
        const firstMailbox = '01234567-89ab-4cde-8f01-23456789abcd';
        const secondMailbox = 'fedcba98-7654-4cde-8f01-23456789abcd';
        if (action === 'target') {
          const { recipient } = JSON.parse(request.body);
          return Response.json(recipient === 'first@example.org' ? { mailboxId: firstMailbox }
            : process.env.TEST_SECOND_MAILBOX === 'yes' ? { mailboxId: secondMailbox } : null);
        }
        if (action === 'receipts') {
          const { recipient, sourceKeys } = JSON.parse(request.body);
          if (recipient === 'second@example.org' && process.env.TEST_WRONG_RECEIPT === 'yes') {
            return Response.json([{ sourceKey: sourceKeys[0], rawSha256: '${sourceHash}', mailboxId: firstMailbox }]);
          }
          return Response.json(sourceKeys.map((key) => receipts.get(key)).filter(Boolean));
        }
        if (action === 'file') {
          const key = url.searchParams.get('key');
          appendFileSync(${JSON.stringify(objectKeys)}, key + '\\n');
          if (key.endsWith('/original.eml')) writeFileSync(${JSON.stringify(uploaded)}, request.body);
          return Response.json({});
        }
        if (action === 'record') {
          if (process.env.TEST_REJECT_RECORD === 'yes') return Response.json({}, { status: 409 });
          writeFileSync(${JSON.stringify(recorded)}, request.body);
          const { sourceKey, rawSha256, mailboxId } = JSON.parse(request.body);
          const receipt = { sourceKey, rawSha256, mailboxId, id: 'stored' };
          receipts.set(sourceKey, receipt);
          return Response.json(receipt);
        }
        return Response.json({}, { status: 400 });
      };
    `);
    const manifest = join(tmp, 'manifest.json');
    const apply = (hasSecondMailbox = false, wrongReceipt = false, rejectRecord = false) => spawnSync(process.execPath, [
      '--import', 'tsx', '--import', pathToFileURL(mock).href, importer, manifest, '--apply',
    ], {
      env: {
        ...process.env, WEBMAIL_IMPORT_URL: 'https://test.example.org', WEBMAIL_IMPORT_TOKEN: 'synthetic',
        TEST_SECOND_MAILBOX: hasSecondMailbox ? 'yes' : 'no', TEST_WRONG_RECEIPT: wrongReceipt ? 'yes' : 'no',
        TEST_REJECT_RECORD: rejectRecord ? 'yes' : 'no',
      },
      encoding: 'utf8',
      timeout: 5000,
    });
    const writeManifest = (expectedCount: number) => writeFile(manifest, JSON.stringify({
      workspaceDomain: 'example.org',
      mailboxes: [
        { source: 'first@example.org', recipient: 'first@example.org', eml: ['first.eml'], expectedCount: 1 },
        { source: 'second@example.org', recipient: 'second@example.org', eml: ['second.eml'], expectedCount },
      ],
    }));

    await writeFile(calls, '');
    await writeManifest(2);
    const incomplete = apply();
    assert.equal(incomplete.status, 1, incomplete.stderr);
    assert.match(incomplete.stderr, /Neshoda počtu zpráv ve schránce 2/);
    assert.equal(await readFile(calls, 'utf8'), '');

    await writeManifest(1);
    const missingDestination = apply();
    assert.equal(missingDestination.status, 1, missingDestination.stderr);
    assert.match(missingDestination.stderr, /Cíl schránky 2 nebyl nalezen/);
    assert.deepEqual((await readFile(calls, 'utf8')).trim().split('\n'), ['target', 'receipts', 'target']);

    await writeFile(calls, '');
    const movedDestination = apply(true, true);
    assert.equal(movedDestination.status, 1, movedDestination.stderr);
    assert.match(movedDestination.stderr, /Neshoda s dřívějším importem schránky 2/);
    assert.deepEqual((await readFile(calls, 'utf8')).trim().split('\n'), ['target', 'receipts', 'target', 'receipts']);

    await writeFile(calls, '');
    const valid = apply(true);
    assert.equal(valid.status, 0, valid.stderr);
    assert.deepEqual(valid.stdout.trim().split('\n').map((line) => {
      const { imported, verified } = JSON.parse(line);
      return [imported, verified];
    }), [[1, 1], [1, 1]]);
    assert.deepEqual((await readFile(calls, 'utf8')).trim().split('\n'),
      ['target', 'receipts', 'target', 'receipts', 'file', 'record', 'receipts', 'file', 'record', 'receipts']);
    const lastRecord = JSON.parse(await readFile(recorded, 'utf8'));
    assert.deepEqual(lastRecord.gmailLabels, []);
    assert.equal(lastRecord.sourceAccount, createHash('sha256').update('second@example.org').digest('hex'));

    const writeEmlDelta = (sha256: string) => writeFile(manifest, JSON.stringify({
      workspaceDomain: 'example.org',
      mailboxes: [{ source: 'first@example.org', recipient: 'first@example.org', eml: ['first.eml'], expectedCount: 1,
        emlLabelsBySha256: { [sha256]: ['Inbox', 'Unread', 'Starred', 'Účet'] } }],
    }));
    await writeFile(calls, '');
    await writeEmlDelta('a'.repeat(64));
    const unmatched = apply();
    assert.equal(unmatched.status, 1, unmatched.stderr);
    assert.match(unmatched.stderr, /nemají odpovídající EML/);
    assert.equal(await readFile(calls, 'utf8'), '');

    await writeEmlDelta(sourceHash);
    const emlDelta = apply();
    assert.equal(emlDelta.status, 0, emlDelta.stderr);
    const deltaRecord = JSON.parse(await readFile(recorded, 'utf8'));
    assert.deepEqual([deltaRecord.folder, deltaRecord.read, deltaRecord.starred], ['inbox', false, true]);
    assert.deepEqual(deltaRecord.gmailLabels, ['Inbox', 'Unread', 'Starred', 'Účet']);
    assert.equal(deltaRecord.rawSha256, sourceHash);
    assert.equal(await readFile(uploaded, 'utf8'), original);

    const label = 'Google Skupiny: čeká na moderaci';
    const pending = 'X-GM-THRID: 81234567890\r\n' + original;
    await writeFile(join(tmp, 'pending.mbox'), 'From archive@example.org Sun Dec 13 10:00:00 +0000 2026\n' + pending);
    const writePending = (archiveLabels: unknown) => writeFile(manifest, JSON.stringify({
      workspaceDomain: 'example.org',
      mailboxes: [{ source: 'first@example.org', recipient: 'first@example.org', mbox: ['pending.mbox'], archiveLabels }],
    }));
    await writeFile(calls, '');
    for (const invalid of [[label + '\nHidden'], ['Sent'], [42], label]) {
      await writePending(invalid);
      const rejected = apply();
      assert.equal(rejected.status, 1, rejected.stderr);
      assert.match(rejected.stderr, /Neplatné doplňkové štítky/);
    }
    assert.equal(await readFile(calls, 'utf8'), '');
    await writePending([label, label]);
    const annotated = apply();
    assert.equal(annotated.status, 0, annotated.stderr);
    const record = JSON.parse(await readFile(recorded, 'utf8'));
    const hash = createHash('sha256').update(pending).digest('hex');
    assert.deepEqual(await readFile(uploaded), Buffer.from(pending));
    assert.equal(record.rawSha256, hash);
    assert.equal(record.sourceKey, createHash('sha256').update('first@example.org\n' + hash).digest('hex'));
    assert.equal(record.sourceThread, '81234567890');
    assert.equal(record.sourceAccount, createHash('sha256').update('first@example.org').digest('hex'));
    assert.deepEqual(record.gmailLabels, [label]);
    assert.deepEqual([record.folder, record.read, record.starred], ['archive', true, false]);
    await writeFile(join(tmp, 'pending.mbox'), 'From archive@example.org Sun Dec 13 10:00:00 +0000 2026\n'
      + 'X-Gmail-Labels: Inbox,Unread,Starred,Program\r\n' + pending);
    const labeled = apply();
    assert.equal(labeled.status, 0, labeled.stderr);
    const merged = JSON.parse(await readFile(recorded, 'utf8'));
    assert.deepEqual(merged.gmailLabels, ['Inbox', 'Unread', 'Starred', 'Program', label]);
    assert.deepEqual([merged.folder, merged.read, merged.starred], ['inbox', false, true]);

    const larkOriginal = [
      'From: canary@example.org', 'Subject: Archiv', 'X-Gmail-Labels: Sent,Spam', 'X-GM-THRID: 81234567890',
      'MIME-Version: 1.0', 'Content-Type: multipart/mixed; boundary=example', '',
      '--example', 'Content-Type: text/plain', '', 'Puvodni zprava',
      '--example', 'Content-Type: application/octet-stream', 'Content-Disposition: attachment; filename=proof.txt',
      '', 'Synthetic attachment', '--example--', '',
    ].join('\r\n');
    const larkHash = createHash('sha256').update(larkOriginal).digest('hex');
    await writeFile(join(tmp, 'lark.mbox'), 'From archive@example.org Sun, 13 Dec 2026 10:00:00 +0000 (UTC)\n' + larkOriginal);
    const larkMetadata = { sourceId: 'original-123', folder: 'inbox', sentCopy: false, spam: false,
      date: '2026-12-13T10:00:00Z', labels: ['Lark/Program'] };
    const writeLark = (metadata: unknown) => writeFile(manifest, JSON.stringify({
      workspaceDomain: 'example.org',
      mailboxes: [{ source: 'first@example.org', recipient: 'first@example.org', mbox: ['lark.mbox'],
        larkMessagesBySha256: { [larkHash]: metadata }, expectedCount: 1 }],
    }));
    await writeFile(calls, '');
    for (const invalid of [{ ...larkMetadata, spam: true }, { ...larkMetadata, folder: 'spam' },
      { ...larkMetadata, date: undefined }]) {
      await writeLark(invalid);
      const rejected = apply();
      assert.equal(rejected.status, 1, rejected.stderr);
    }
    assert.equal(await readFile(calls, 'utf8'), '');
    await writeLark(larkMetadata);
    await writeFile(objectKeys, '');
    const interrupted = apply(false, false, true);
    assert.equal(interrupted.status, 1, interrupted.stderr);
    assert.match(interrupted.stderr, /record, HTTP 409/);
    const partialKeys = (await readFile(objectKeys, 'utf8')).trim().split('\n');
    assert.equal(partialKeys.length, 2);
    await writeFile(objectKeys, '');
    const lark = apply();
    assert.equal(lark.status, 0, lark.stderr);
    assert.deepEqual((await readFile(objectKeys, 'utf8')).trim().split('\n'), partialKeys);
    const larkRecord = JSON.parse(await readFile(recorded, 'utf8'));
    assert.equal(larkRecord.archiveProvider, 'lark');
    assert.equal(larkRecord.archiveSentCopy, false);
    assert.deepEqual(larkRecord.archiveLabels, ['Lark/Program']);
    assert.deepEqual(larkRecord.gmailLabels, []);
    assert.deepEqual([larkRecord.folder, larkRecord.date, larkRecord.sourceThread],
      ['inbox', '2026-12-13T10:00:00.000Z', undefined]);
    assert.equal(larkRecord.rawSha256, larkHash);
    assert.deepEqual(await readFile(uploaded), Buffer.from(larkOriginal));
  } finally { await rm(tmp, { recursive: true, force: true }); }
});
