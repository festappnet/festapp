import assert from 'node:assert/strict';
import { test } from 'node:test';
import { addresses, namespacedEmail, replyDraft, type Mailbox, type Message } from './api';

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
