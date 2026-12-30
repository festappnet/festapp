import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { unzipSync } from 'fflate';
import { archiveFolders, writeExportArchive, type ExportRecord } from './exportArchive';
import { readMbox } from '../scripts/mbox';
import { prepareWebmailMime, webmailMimeBytes } from '../../../supabase/functions/_shared/webmailMime.ts';

const asyncValues = async function* <T>(values: Iterable<T>) { yield* values; };

test('exports original bytes, RFC threading headers, reconstructed MIME and a safe folder map', async () => {
  const original = Buffer.from('Message-ID: <a@example.org>\r\nIn-Reply-To: <p@example.org>\r\nReferences: <p@example.org>\r\n\r\nPříloha\nFrom sender\r\n'
    + '>'.repeat(400) + 'From another\nFromX\r\n>Fro');
  const file = Uint8Array.of(0, 9, 10, 128, 255);
  const prepared = await prepareWebmailMime({
    mailboxId: '00000000-0000-0000-0000-000000000001', from: 'sender@example.org', subject: 'Příloha',
    text: 'Zpráva', html: '<b>Zpráva</b>', to: ['reader@example.org'], cc: [], inReplyTo: 'a@example.org',
    attachments: [{ id: 'file', name: 'příloha.dat', type: 'application/octet-stream', size: file.length }],
  }, 'sender@example.org', async () => file);
  const reconstructed = webmailMimeBytes(prepared, 1_000_000);
  const folder = '../Pošta';
  const date = '2026-12-01T10:00:00Z';
  const records = ['1', '2', '3'].map(id => ({ id, date, revision: 1, folder, labels: ['Živé'] }));
  const files = archiveFolders([folder, 'Pošta']);
  const chunks: Uint8Array[] = [];
  const counts = await writeExportArchive(files, { folders: [folder, 'Pošta'] },
    selected => asyncValues(selected === folder ? records : []), async (record: ExportRecord) => {
      if (record.id === '1') return { kind: 'original', bytes: asyncValues([...original].map(byte => Uint8Array.of(byte))) };
      if (record.id === '2') return { kind: 'reconstructed', bytes: asyncValues([reconstructed]) };
      return { kind: 'unavailable', reason: 'message_unavailable' };
    }, async chunk => { chunks.push(chunk); });
  assert.deepEqual(counts, { selected: 3, original: 1, reconstructed: 1, skipped: 1, missingAttachments: 0 });
  assert(files.every(({ file }) => /^folders\/\d+-[a-z-]+\.mbox$/i.test(file)));
  const archive = Buffer.concat(chunks);
  const extracted = unzipSync(archive);
  const manifest = JSON.parse(Buffer.from(extracted['manifest.json']).toString());
  assert.equal(manifest.messages[0].sourceBytes, original.length);
  assert.equal(manifest.messages[1].source, 'reconstructed');
  assert.equal(manifest.messages[2].reason, 'message_unavailable');

  const dir = await mkdtemp(join(tmpdir(), 'festapp-mbox-'));
  try {
    const mailbox = join(dir, 'test.mbox');
    const zip = join(dir, 'export.zip');
    await writeFile(mailbox, extracted[files[0].file]);
    await writeFile(zip, archive);
    const parsed: Buffer[] = [];
    for await (const record of readMbox(mailbox)) parsed.push(record);
    assert.equal(parsed.length, 2);
    assert.deepEqual(parsed[0].subarray(0, original.length), original);
    assert.deepEqual(parsed[1].subarray(0, reconstructed.length), Buffer.from(reconstructed));
    execFileSync('python3', ['-c', `
import email.policy, mailbox, sys, zipfile
with zipfile.ZipFile(sys.argv[2]) as archive:
    assert archive.testzip() is None
messages = list(mailbox.mbox(sys.argv[1], factory=lambda stream: email.message_from_binary_file(stream, policy=email.policy.default), create=False))
assert len(messages) == 2
assert messages[0]['Message-ID'] == '<a@example.org>'
assert messages[0]['References'] == '<p@example.org>'
assert messages[1]['In-Reply-To'] == '<a@example.org>'
assert messages[1]['Subject'] == 'Příloha'
assert messages[1]['Bcc'] is None
assert list(messages[1].iter_attachments())[0].get_payload(decode=True) == bytes([0, 9, 10, 128, 255])
`, mailbox, zip]);
  } finally { await rm(dir, { recursive: true, force: true }); }
});

test('serializes plain and HTML alternatives with only the required MIME wrappers', async () => {
  for (const inline of [false, true]) for (const regular of [false, true]) {
    const prepared = await prepareWebmailMime({
      mailboxId: '00000000-0000-0000-0000-000000000001', from: 'sender@example.org', subject: 'Test',
      text: 'Hello\nWorld', html: '<p>Hello\r\nWorld</p>' + (inline ? '<img src="cid:logo@example.org">' : ''),
      to: ['reader@example.org'], cc: [],
      attachments: [
        ...(inline ? [{ id: 'logo', name: 'logo.png', type: 'image/png', size: 2, cid: 'logo@example.org' }] : []),
        ...(regular ? [{ id: 'doc', name: 'doc.txt', type: 'text/plain', size: 2 }] : []),
      ],
    }, 'reader@example.org', async () => Uint8Array.of(10, 11));
    const delivery = webmailMimeBytes(prepared, 1_000_000);
    assert.doesNotMatch(new TextDecoder().decode(delivery), /^Bcc:/im);
    const archive = webmailMimeBytes(prepared, 1_000_000, ['private@example.org']);
    execFileSync('python3', ['-c', `
import email.policy, sys
inline, regular = [v == 'true' for v in sys.argv[1:]]
msg = email.message_from_binary_file(sys.stdin.buffer, policy=email.policy.default)
assert not any(part.defects for part in msg.walk())
assert msg['Bcc'] == 'private@example.org'
if regular:
    assert msg.get_content_type() == 'multipart/mixed'
    msg, doc = msg.iter_parts()
    assert doc.get_content_disposition() == 'attachment' and doc.get_filename() == 'doc.txt'
    assert doc.get_payload(decode=True) == bytes([10, 11])
assert msg.get_content_type() == 'multipart/alternative'
plain, rich = msg.iter_parts()
assert plain.get_content_type() == 'text/plain' and plain.get_content() == 'Hello\\r\\nWorld'
if inline:
    assert rich.get_content_type() == 'multipart/related' and rich.get_param('type') == 'text/html'
    rich, logo = rich.iter_parts()
    assert logo.get_content_disposition() == 'inline' and logo['Content-ID'] == '<logo@example.org>'
    assert logo.get_payload(decode=True) == bytes([10, 11])
assert rich.get_content_type() == 'text/html'
assert rich.get_content() == '<p>Hello\\r\\nWorld</p>' + ('<img src="cid:logo@example.org">' if inline else '')
`, String(inline), String(regular)], { input: archive });
  }
});
