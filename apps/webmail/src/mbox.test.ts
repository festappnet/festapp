import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { gmailLabels, gmailState, readArchiveMessages, readMbox } from '../scripts/mbox';

test('export preserves mail bytes, mbox escaping, and Gmail label state', async () => {
  const tmp = await mkdtemp(join(tmpdir(), 'festapp-mbox-'));
  try {
    const mbox = join(tmp, 'mail.mbox');
    const headers = 'Subject: Archiv\nX-Gmail-Labels: Inbox,Unread,"event, old"\n\n';
    const binary = Buffer.from([0xe9, 0x81, 10]);
    const envelope = 'From archive@example.org Sun Dec 13 10:00:00 +0000 2026\n';
    const ctimeEnvelope = 'From archive@example.org Sun Dec 13 10:15:00 2026\n';
    await writeFile(mbox, Buffer.concat([Buffer.from(envelope + headers + '>From is literal\n'), binary,
      Buffer.from(ctimeEnvelope + 'Subject: Druhá\n\nZpráva')]));
    const entries = await Array.fromAsync(readMbox(mbox));
    assert.equal(entries.length, 2);
    assert.deepEqual(entries[0], Buffer.concat([Buffer.from(headers + 'From is literal\n'), binary]));
    assert.match(entries[1].toString(), /Zpráva/);
    const labels = gmailLabels('Inbox,Unread,"event, old"');
    assert.deepEqual(labels, ['Inbox', 'Unread', 'event, old']);
    assert.deepEqual(gmailState(labels), { folder: 'inbox', read: false, starred: false });
    assert.deepEqual(gmailState(['Sent', 'Starred']), { folder: 'sent', read: true, starred: true });
  } finally { await rm(tmp, { recursive: true, force: true }); }
});

test('imports standalone originals together with MBOX while preserving exact MIME', async () => {
  const tmp = await mkdtemp(join(tmpdir(), 'festapp-export-'));
  try {
    const archived = Buffer.from('Subject: Doručená zpráva\n\nText\n');
    const original = Buffer.concat([Buffer.from(
      'Subject: Archivní příloha\r\nMIME-Version: 1.0\r\nContent-Type: application/octet-stream\r\n\r\n'),
      Buffer.from([0xe9, 0x81, 13, 10])]);
    await writeFile(join(tmp, 'messages.mbox'), Buffer.concat([
      Buffer.from('From archive@example.org Sun Dec 13 10:00:00 +0000 2026\n'), archived]));
    await writeFile(join(tmp, 'original.eml'), original);
    assert.deepEqual(await Array.fromAsync(readArchiveMessages(tmp, { mbox: ['messages.mbox'], eml: ['original.eml'] })),
      [archived, original]);
    assert.deepEqual(await Array.fromAsync(readArchiveMessages(tmp, { eml: ['original.eml'] })), [original]);
    await writeFile(join(tmp, 'empty.eml'), '');
    await assert.rejects(Array.fromAsync(readArchiveMessages(tmp, { eml: ['empty.eml'] })), /Empty EML/);
  } finally { await rm(tmp, { recursive: true, force: true }); }
});
