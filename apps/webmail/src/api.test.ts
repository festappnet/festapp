import assert from 'node:assert/strict';
import { test } from 'node:test';
import { replyContent, splitReply } from './markup';
import { signatureImage, SIGNATURE_IMAGE_BYTES } from './signature';
import { m } from './paraglide/messages.js';
import { setLocale } from './paraglide/runtime.js';
import { addresses, blankDraft, importedDraft, namespacedEmail, replyDelivery, replyDraft, replyRecipients, visibleBcc, MailApi, type Mailbox, type Message } from './api';

test('login reuses the canonical organization-prefixed address', () => {
  const tenant = { id: 3, name: 'Tickets' };
  assert.equal(namespacedEmail(' User@Example.org ', tenant), '3+user@example.org');
  assert.equal(namespacedEmail('3+user@example.org', tenant), '3+user@example.org');
  assert.deepEqual(addresses('a@example.org; b@example.org, a@example.org'), ['a@example.org', 'b@example.org']);
});

test('reply all uses Reply-To and never reuses the source Bcc or own aliases', () => {
  const mailbox = { id: 'm', address: 'team@local.org', aliases: ['help@local.org'], sendAs: ['team@local.org'], signature: '' } as Mailbox;
  const input = { id: 'original', subject: 'Vstupenky', text: 'Dotaz', from: 'external@test.org', replyTo: ['support@test.org'],
    to: ['TEAM@local.org', 'customer@test.org'], cc: ['help@local.org', 'cc@test.org'], bcc: ['secret@test.org'], threadId: 'original' } as Message;
  assert.deepEqual(replyRecipients(mailbox, { ...input, to: ['TEAM@local.org'], cc: ['help@local.org', 'SUPPORT@test.org'] }),
    { to: ['support@test.org'], cc: [] });
  assert.deepEqual(replyRecipients(mailbox, { ...input, from: mailbox.address, cc: [] }),
    { to: ['customer@test.org'], cc: [] });
  const draft = replyDraft(mailbox, input, 'all');
  assert.deepEqual(draft.to, ['support@test.org']);
  assert.deepEqual(draft.cc, ['customer@test.org', 'cc@test.org']);
  assert.deepEqual(draft.bcc, []);
  assert.equal(draft.replyToId, 'original');
  const forwarding = replyDraft(mailbox, input, 'forward');
  assert.equal(forwarding.replyToId, undefined);
  assert.deepEqual(forwarding.to, []);
  const sent = replyDraft(mailbox, { ...input, from: 'TEAM@local.org', to: ['customer@test.org', 'CUSTOMER@test.org'] }, 'all');
  assert.deepEqual(sent.to, ['customer@test.org']);
  assert.deepEqual(sent.cc, ['cc@test.org']);
  assert.deepEqual(sent.bcc, []);
});

test('reader shows the blind copies returned for a shared Sent message', () => {
  const message = { from: 'external@test.org', folder: 'sent', status: 'imported', bcc: ['private@test.org'] } as Message;
  assert.deepEqual(visibleBcc(message), message.bcc);
  assert.deepEqual(visibleBcc({ ...message, folder: 'inbox' }), []);
  assert.deepEqual(visibleBcc({ ...message, status: 'received' }), []);
});

test('new mail and replies insert the organization signature above the quote', () => {
  const mailbox: Mailbox = {
    id: 'm', organization: 1, name: 'Program', address: 'program@example.org', aliases: [], sendAs: ['program@example.org'],
    folders: [], labels: [], notify: true, manage: false, vacation: '', rules: [],
    signature: '', signatureTemplate: 'portrait', signatureProfile: { name: 'Jana & Petr', organization: 'Velehrad' },
  };
  const fresh = blankDraft(mailbox);
  assert.match(fresh.html, /^<p><\/p><h3><em>Jana &amp; Petr<\/em><\/h3>/);
  assert.equal(fresh.text, 'Jana & Petr\nVelehrad\nprogram@example.org');

  const source: Message = { ...fresh, id: 'source', from: 'host@example.org', subject: 'Program', text: 'Original', html: '' };
  const reply = replyDraft(mailbox, source, 'reply');
  assert.match(reply.html, /<h3><em>Jana &amp; Petr<\/em><\/h3>[\s\S]*<blockquote type="cite">[\s\S]*Original/);
  assert.equal(reply.html.match(/Jana &amp; Petr/g)?.length, 1);
  assert.match(reply.text, /^Jana & Petr[\s\S]*\n\n> [\s\S]*Original/);

  const legacy = blankDraft({ ...mailbox, signature: 'My signature\nSecond line' });
  assert.equal(legacy.html, '<p></p><p>My signature<br>Second line</p>');
  assert.equal(legacy.text, 'My signature\nSecond line');
  assert.equal(blankDraft({ ...mailbox, signature: legacy.text, signatureUseTemplate: true }).text, fresh.text);
  assert.equal(blankDraft({ ...mailbox, signatureHtml: '' }).html, '');
});

test('rich signatures stay above the quote when a reply draft is reopened', () => {
  const mailbox = { id: 'm', address: 'team@example.org', sendAs: ['team@example.org'] } as Mailbox;
  const signature = {
    text: 'Jana Nováková\tKontakt',
    html: '<table><tbody><tr><td style="padding: 8px;">Jana Nováková</td>' +
      '<td><table><tbody><tr><td><a href="mailto:jana@example.org">Kontakt</a></td></tr></tbody></table></td></tr></tbody></table>',
  };
  const draft = blankDraft(mailbox, signature);
  const reply = replyContent(signature, 'Původní zpráva', { text: 'Dotaz', html: '' });
  const reopened = splitReply({ ...reply, replyToId: 'original' });
  assert.equal(draft.html, '<p></p>' + signature.html);
  assert.deepEqual(reopened.body, { html: draft.html, text: signature.text });
  assert.match(reopened.quote!.html, /^<blockquote type="cite">.*Dotaz/);
  assert.doesNotMatch(reopened.quote!.html, /Jana/);
});

test('signature images accept only matching local raster data within the size limit', () => {
  const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=', 'base64');
  const data = (bytes: Buffer) => 'data:image/png;base64,' + bytes.toString('base64');
  assert.equal(signatureImage(data(png))?.type, 'image/png');
  assert.equal(signatureImage(data(png).replace('image/png', 'image/jpeg')), null);
  assert.equal(signatureImage('https://example.org/logo.png'), null);
  assert.equal(signatureImage(data(Buffer.concat([png, Buffer.alloc(SIGNATURE_IMAGE_BYTES)]))), null);
});

test('uses the personal default and only an authorized, verified envelope for a reply', () => {
  const primary = 'team@example.org';
  const alias = 'finance@example.org';
  const mailbox = { id: 'm', address: primary, aliases: [alias], sendAs: [primary, alias],
    effectiveSender: alias, replySenderMode: 'delivered', signature: '' } as Mailbox;
  const incoming = { ...blankDraft(mailbox), status: 'received', from: 'sender@example.net', to: [alias] };
  assert.equal(blankDraft(mailbox).from, alias);
  assert.equal(importedDraft(mailbox, { ...incoming, from: 'old@example.org' }).from, alias);
  assert.equal(replyDraft(mailbox, incoming, 'forward', { recipient: primary }).from, alias);
  assert.equal(replyDraft(mailbox, incoming, 'all', { recipient: primary }).from, primary);
  assert.equal(replyDraft(mailbox, incoming, 'reply').from, alias);
  assert.equal(replyDraft(mailbox, { ...incoming, mailboxId: 'other' }, 'reply', { recipient: primary }).from, alias);
  assert.equal(replyDraft(mailbox, { ...incoming, status: 'imported' }, 'reply').from, alias);
  assert.equal(replyDraft({ ...mailbox, sendAs: [alias] }, incoming, 'reply', { recipient: primary }).from, alias);
  assert.equal(replyDraft({ ...mailbox, effectiveSender: primary }, incoming, 'reply').from, primary);
  assert.equal(blankDraft({ ...mailbox, effectiveSender: null, sendAs: [alias, primary] }).from, primary);
});

test('bounds delivery discovery and ignores a late result even when the lookup ignores abort', async () => {
  let signal: AbortSignal | undefined;
  let finish: (value: { recipient: string }) => void = () => {};
  const delivery = await replyDelivery({ delivery(box, id, request) {
    assert.equal(box, 'mailbox');
    assert.equal(id, 'message');
    signal = request;
    return new Promise((resolve) => { finish = resolve; });
  } }, 'mailbox', 'message', 10);
  assert.equal(delivery, undefined);
  assert.equal(signal?.aborted, true);
  finish({ recipient: 'alias@example.org' });
  assert.equal(await replyDelivery({ delivery: async () => { throw Error('unavailable'); } }, 'mailbox', 'message'), undefined);
});

test('sending reports a recipient limit with a localized retry time', async () => {
  const error = {
    code: 'PT429', message: 'abuse_limit_exceeded',
    details: JSON.stringify({ ruleKey: 'email.webmail.recipient.burst', retryAfterSeconds: 72 }),
  };
  const client = { rpc: async () => ({ error }) } as unknown as ConstructorParameters<typeof MailApi>[0];
  const api = new MailApi(client);
  setLocale('cs', { reload: false });
  await assert.rejects(api.call('send'), (reason: Error) => {
    assert.ok(reason.message.startsWith(m.mailSendRecipientLimit()));
    assert.match(reason.message, /Zkuste to znovu od .*\d{1,2}:\d{2}/);
    return true;
  });
  setLocale('en', { reload: false });
  error.details = '';
  error.message = 'webmail_hourly_limit';
  await assert.rejects(api.call('send'), {
    message: m.mailSendRetryLater({ reason: m.mailSendMailboxLimit() }),
  });
});
