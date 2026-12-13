import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { gmailLabels, gmailState, readMbox } from '../scripts/mbox';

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
