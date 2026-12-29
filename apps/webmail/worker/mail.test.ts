import assert from 'node:assert/strict';
import { test } from 'node:test';
import { mayAutoReply, parseInbound, senderDisplayName, tidyFilename } from './mail';

const body = [
  'Authentication-Results: mx.cloudflare.net; dkim=pass; dmarc=pass header.from=example.net',
  'From: Alice <alice@example.net>', 'To: podpora@example.org', 'Cc: bill@example.org',
  'Bcc: hidden@example.org', 'Subject: =?UTF-8?B?xb1sw7p0w70ga8WvxYg=?=',
  'Message-ID: <msg@example.net>', 'References: <first@example.net> <second@example.net>',
  'In-Reply-To: <second@example.net>', 'Date: Sun, 13 Dec 2026 10:00:00 +0100',
  'MIME-Version: 1.0', 'Content-Type: multipart/related; boundary=example', '',
  '--example', 'Content-Type: text/html; charset=UTF-8', '', '<p>Ahoj</p><img src="cid:item@example.net">',
  '--example', 'Content-Type: image/png; name=sample.png', 'Content-ID: <item@example.net>',
  'Content-Transfer-Encoding: base64', '', 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB', '--example--', '',
].join('\r\n');

function bytes(value: string) { return new TextEncoder().encode(value).buffer as ArrayBuffer; }

test('parses Czech MIME, envelope routing, references and CID without retaining Bcc', async () => {
  const mail = await parseInbound(bytes(body), 'alice@example.net', 'alias@example.org');
  assert.equal(mail.fromName, 'Alice');
  assert.equal(mail.subject, 'Žlútý kůň');
  assert.deepEqual(mail.bcc, []);
  assert.deepEqual(mail.cc, ['bill@example.org']);
  assert.equal(mail.recipient, 'alias@example.org');
  assert.equal(mail.inReplyTo, '<second@example.net>');
  assert.deepEqual(mail.references, ['<first@example.net>', '<second@example.net>']);
  assert.equal(mail.attachments[0].cid, 'item@example.net');
  assert.equal(mail.attachments[0].type, 'image/png');
  assert.equal(mail.autoReplyAllowed, true);
  assert.equal(mail.digestEligible, true);
});

test('preserves the decoded bytes of a calendar attachment', async () => {
  const raw = [
    'From: alice@example.net', 'To: archive@example.org', 'MIME-Version: 1.0',
    'Content-Type: multipart/mixed; boundary=example', '',
    '--example', 'Content-Type: text/plain', '', 'Ahoj',
    '--example', 'Content-Type: text/calendar; charset=UTF-8; method=REQUEST',
    'Content-Disposition: attachment; filename=invite.ics', '',
    'BEGIN:VCALENDAR', 'VERSION:2.0', 'END:VCALENDAR', '--example--', '',
  ].join('\r\n');
  const mail = await parseInbound(bytes(raw), 'alice@example.net', 'archive@example.org');
  const [event] = mail.attachments;
  assert.equal(event.name, 'invite.ics');
  assert.equal(new TextDecoder().decode(event.content), 'BEGIN:VCALENDAR\nVERSION:2.0\nEND:VCALENDAR\n');
});

test('decodes display names without changing retry identity or accepting controls', async () => {
  const parse = (from: string) => parseInbound(bytes(body.replace('Alice <alice@example.net>', from)), 'alice@example.net', 'a@example.org');
  const named = await parse('=?UTF-8?B?xb1sw7p0w70ga8WvxYg=?= <alice@example.net>');
  const bare = await parse('alice@example.net');
  assert.equal(named.fromName, 'Žlútý kůň');
  assert.equal(named.from, bare.from);
  assert.equal(bare.fromName, undefined);
  assert.equal(named.digest, bare.digest);
  assert.equal(senderDisplayName('  Alice\t\r\n\u202e  Novak\u0000'), 'Alice Novak');
  assert.equal(senderDisplayName('\u0000\u202e '), undefined);
  assert.equal(senderDisplayName('🙂'.repeat(165)), '🙂'.repeat(160));
});

test('deduplicates equivalent SMTP retries per mailbox without trusting Message-ID by itself', async () => {
  const sender = 'alice@example.net';
  const initial = await parseInbound(bytes(body), sender, 'podpora@example.org');
  const retried = await parseInbound(bytes('Received: retry trace\r\n' + body), sender, 'alias@example.org');
  const changed = await parseInbound(bytes(body.replace('Ahoj', 'Nazdar')), sender, 'podpora@example.org');
  assert.equal(initial.digest, retried.digest);
  assert.notEqual(initial.digest, changed.digest);
});

test('long messages use full decoded bodies and keep the bounded reader projection', async () => {
  const raw = 'From: alice@example.net\r\nMessage-ID: <long@example.net>\r\n' +
    'Content-Type: text/plain; charset=UTF-8\r\n\r\n' + ('x'.repeat(800) + '\r\n').repeat(760);
  const parse = (input: string, recipient = 'podpora@example.org') =>
    parseInbound(bytes(input), 'alice@example.net', recipient);
  const [first, retry, different] = await Promise.all([
    parse(raw + 'První'), parse('Received: retry trace\r\n' + raw + 'První', 'alias@example.org'), parse(raw + 'Druhá'),
  ]);
  assert.equal(first.text.length, 600_000);
  assert.equal(first.text, different.text);
  assert.equal(first.legacyDigest, different.legacyDigest);
  assert.notEqual(first.digest, different.digest);
  assert.equal(first.digest, retry.digest);
});

test('auto replies require the first trusted aligned result and skip automated mail', () => {
  const auth = { key: 'authentication-results', value: 'mx.cloudflare.net; dmarc=pass header.from=example.net' };
  const sender = 'alice@example.net';
  assert.equal(mayAutoReply([auth], sender, sender), true);
  assert.equal(mayAutoReply([{ ...auth, value: 'mx.cloudflare.net; dmarc=fail' }, auth], sender, sender), false);
  assert.equal(mayAutoReply([{ ...auth, value: 'fraud.example; dmarc=pass' }, auth], sender, sender), false);
  assert.equal(mayAutoReply([auth, { key: 'auto-submitted', value: 'auto-replied' }], sender, sender), false);
  assert.equal(mayAutoReply([auth, { key: 'list-id', value: 'list.example' }], sender, sender), false);
  assert.equal(mayAutoReply([auth], '', sender), false);
  assert.equal(mayAutoReply([auth], sender, 'other@example.net'), false);
  assert.equal(tidyFilename('folder/á\r\n.pdf'), 'folder_á__.pdf');
});

test('only one unambiguous In-Reply-To without References is a reply ancestry fallback', async () => {
  const parse = (headers: string) => parseInbound(bytes(headers + '\r\n\r\nText'), 'a@example.net', 'b@example.net');
  const one = 'In-Reply-To: <second@example.net>';
  assert.equal((await parse(one)).singleParent, true);
  assert.equal((await parse(one + '\r\nReferences: <first@example.net>')).singleParent, false);
  assert.equal((await parse(one + '\r\n' + one)).singleParent, false);
  const multiple = await parse(one + ' <third@example.net>');
  assert.equal(multiple.inReplyTo, undefined);
  assert.equal((await parse(one + '\r\n' + one)).inReplyTo, undefined);
  assert.equal(multiple.singleParent, false);
});

test('digest ignores auto-responses, mailing lists, spam and null reverse paths', async () => {
  for (const header of ['Auto-Submitted: auto-generated', 'List-Id: team', 'Precedence: bulk', 'X-Spam-Flag: YES']) {
    assert.equal((await parseInbound(bytes(header + '\r\n' + body), 'alice@example.net', 'a@example.org')).digestEligible, false);
  }
  assert.equal((await parseInbound(bytes(body), '', 'a@example.org')).digestEligible, false);
});

test('parallel subjects, several senders and SES references travel as distinct identity fields', async () => {
  const receive = (name: string, subject: string, id: string, ancestry = '') =>
    parseInbound(bytes(`From: ${name} <${name.toLowerCase()}@example.net>\r\nSubject: ${subject}\r\nMessage-ID: <${id}@example.net>\r\n${ancestry}\r\nPřijedeme v pátek.`),
      `${name.toLowerCase()}@example.net`, 'alias@example.org');
  const first = await receive('Anna', 'Příjezd v pátek', 'first');
  const other = await receive('Pavel', 'Příjezd v pátek', 'parallel');
  const ancestry = 'In-Reply-To: <ses-reply@email.amazonses.com>\r\nReferences: <first@example.net>\r\n <ses-reply@email.amazonses.com>\r\n';
  const reply = await receive('Tomáš', 'Re: Příjezd v pátek', 'reply', ancestry);
  const changed = await receive('Klára', 'Jiný termín příjezdu', 'changed', ancestry);
  assert.equal(first.subject, other.subject);
  assert.notEqual(first.messageId, other.messageId);
  assert.equal(first.inReplyTo, undefined);
  assert.equal(other.inReplyTo, undefined);
  assert.equal(reply.inReplyTo, '<ses-reply@email.amazonses.com>');
  assert.deepEqual(reply.references, ['<first@example.net>', '<ses-reply@email.amazonses.com>']);
  assert.deepEqual(changed.references, reply.references);
  assert.notEqual(changed.subject, reply.subject);
  assert.notEqual(changed.from, reply.from);
});
