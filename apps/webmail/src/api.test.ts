import assert from 'node:assert/strict';
import { test } from 'node:test';
import { addresses, namespacedEmail, replyDraft, replyRecipients, visibleBcc, type Mailbox, type Message } from './api';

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

test('reader only shows blind copies for sent mail from an authorized address', () => {
  const mailbox = { sendAs: ['team@local.org'] } as Mailbox;
  const message = { from: 'TEAM@local.org', folder: 'sent', status: 'imported', bcc: ['private@test.org'] } as Message;
  assert.deepEqual(visibleBcc(mailbox, message), message.bcc);
  assert.deepEqual(visibleBcc(mailbox, { ...message, folder: 'inbox' }), []);
  assert.deepEqual(visibleBcc(mailbox, { ...message, status: 'received' }), []);
  assert.deepEqual(visibleBcc(mailbox, { ...message, from: 'external@test.org' }), []);
  assert.deepEqual(visibleBcc({ ...mailbox, sendAs: [] }, message), []);
});
