import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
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
    await writeFile(join(tmp, 'first.eml'), original);
    await writeFile(join(tmp, 'second.eml'), original);
    const calls = join(tmp, 'requests.txt');
    const mock = join(tmp, 'mock.mjs');
    await writeFile(mock, `
      import { appendFileSync } from 'node:fs';
      const receipts = new Map();
      globalThis.fetch = async (url, request) => {
        const action = url.pathname.split('/').at(-1);
        appendFileSync(${JSON.stringify(calls)}, action + '\\n');
        if (action === 'target') {
          const { recipient } = JSON.parse(request.body);
          return Response.json(recipient === 'first@example.org' || process.env.TEST_SECOND_MAILBOX === 'yes'
            ? { mailboxId: '01234567-89ab-4cde-8f01-23456789abcd' }
            : null);
        }
        if (action === 'receipts') {
          return Response.json(JSON.parse(request.body).sourceKeys.map((key) => receipts.get(key)).filter(Boolean));
        }
        if (action === 'file') return Response.json({});
        if (action === 'record') {
          const { sourceKey, rawSha256 } = JSON.parse(request.body);
          const receipt = { sourceKey, rawSha256, id: 'stored' };
          receipts.set(sourceKey, receipt);
          return Response.json(receipt);
        }
        return Response.json({}, { status: 400 });
      };
    `);
    const manifest = join(tmp, 'manifest.json');
    const apply = (hasSecondMailbox = false) => spawnSync(process.execPath, [
      '--import', 'tsx', '--import', pathToFileURL(mock).href, importer, manifest, '--apply',
    ], {
      env: { ...process.env, WEBMAIL_IMPORT_URL: 'https://test.example.org', WEBMAIL_IMPORT_TOKEN: 'synthetic', TEST_SECOND_MAILBOX: hasSecondMailbox ? 'yes' : 'no' },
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
    const valid = apply(true);
    assert.equal(valid.status, 0, valid.stderr);
    assert.deepEqual(valid.stdout.trim().split('\n').map((line) => {
      const { imported, verified } = JSON.parse(line);
      return [imported, verified];
    }), [[1, 1], [1, 1]]);
    assert.deepEqual((await readFile(calls, 'utf8')).trim().split('\n'),
      ['target', 'receipts', 'target', 'receipts', 'file', 'record', 'receipts', 'file', 'record', 'receipts']);
  } finally { await rm(tmp, { recursive: true, force: true }); }
});
