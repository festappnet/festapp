import assert from 'node:assert/strict';
import test from 'node:test';
import type { Message } from './api';
import { changeDraftMode, clearDraftWorkspace, draftKey, draftPlacement, insertSubmittedReply, mergeDraftWorkspace, openDraftWindow, readDraftWorkspace,
  saveDraftWorkspace, type DraftWindow } from './draftWindows';
import { readMailLocation, saveMailLocation } from './mailLocation';

const mailboxA = '12345678-1000-4000-8000-0123456789ab';
const mailboxB = '12345678-2000-4000-8000-0123456789ab';
const message = (mailboxId: string, order: number): Message => ({
  mailboxId, id: `12345678-3000-4000-8000-01234567890${order}`,
  folder: 'drafts', revision: 1, subject: 'Secret subject', text: 'Confidential body', html: '<p>Confidential body</p>',
  from: 'sender@example.org', to: ['someone@example.org'], cc: [], bcc: [], labels: [], attachments: [],
  read: true, starred: false,
});

test('stores window identity and mode without copying message content, scoped to the signed-in user', (t) => {
  const values = new Map<string, string>();
  const prior = Object.getOwnPropertyDescriptor(globalThis, 'localStorage');
  Object.defineProperty(globalThis, 'localStorage', { configurable: true, value: {
    getItem: (key: string) => values.get(key) ?? null,
    setItem: (key: string, input: string) => values.set(key, input),
    removeItem: (key: string) => values.delete(key),
  } });
  t.after(() => prior ? Object.defineProperty(globalThis, 'localStorage', prior) : Reflect.deleteProperty(globalThis, 'localStorage'));

  const first = message(mailboxA, 1);
  const second = message(mailboxA, 2);
  const other = message(mailboxB, 3);
  const open = openDraftWindow([], first);
  const expanded = changeDraftMode(open, `${mailboxA}/${first.id}`, 'expanded');
  const more = openDraftWindow(openDraftWindow(expanded, second), other);
  saveDraftWorkspace('operator', more, mailboxB);
  saveMailLocation('operator', 8, { mailboxId: mailboxB, folder: 'sent' });
  assert.deepEqual(readMailLocation('operator', 8), { mailboxId: mailboxB, folder: 'sent' });
  assert.equal(readMailLocation('different', 8), null);
  const restored = readDraftWorkspace('operator');
  assert.equal(restored.owner, mailboxB);
  assert.deepEqual(restored.windows.map(({ id, mode, restoreMode }) => ({ id, mode, restoreMode })), [
    { id: first.id, mode: 'minimized', restoreMode: 'expanded' },
    { id: second.id, mode: 'docked', restoreMode: 'docked' },
    { id: other.id, mode: 'docked', restoreMode: 'docked' },
  ]);
  assert.doesNotMatch([...values.values()].join(), /Secret subject|Confidential body|someone@example\.org/u);
  assert.deepEqual(readDraftWorkspace('different'), { windows: [], owner: '' });
  const reply = { ...second, replyToId: first.id };
  saveDraftWorkspace('operator', openDraftWindow([], reply, 'all'), mailboxA);
  const reopened = readDraftWorkspace('operator').windows[0];
  assert.equal(reopened.replyAction, 'all');
  assert.equal(reopened.mode, 'inline');
  assert.equal(reopened.restoreMode, 'inline');
  saveDraftWorkspace('operator', openDraftWindow([], first), mailboxA, [
    { ...reopened, id: first.id, mode: 'minimized' },
    reopened,
  ]);
  assert.deepEqual(readDraftWorkspace('operator').windows.map(({ id, mode }) => ({ id, mode })), [
    { id: first.id, mode: 'docked' }, { id: reopened.id, mode: 'inline' },
  ]);
  clearDraftWorkspace('operator');
  assert.deepEqual(readDraftWorkspace('operator'), { windows: [], owner: '' });
  assert.deepEqual(readMailLocation('operator', 8), { mailboxId: mailboxB, folder: 'sent' });
});

test('reuses the existing draft window and preserves actions during asynchronous restoration', () => {
  const first = message(mailboxA, 1);
  const second = message(mailboxA, 2);
  const other = message(mailboxB, 3);
  const open = openDraftWindow([], first);
  const recovered: DraftWindow[] = [
    { initial: first, mode: 'expanded', restoreMode: 'expanded' },
    { initial: second, mode: 'expanded', restoreMode: 'expanded' },
    { initial: other, mode: 'docked', restoreMode: 'docked' },
  ];
  const merged = mergeDraftWorkspace(open, recovered);
  assert.deepEqual(merged.map(({ mode }) => mode), ['docked', 'minimized', 'docked']);
  const resumed = openDraftWindow(merged, second);
  assert.equal(resumed.length, 3);
  assert.deepEqual(resumed.map(({ mode }) => mode), ['minimized', 'expanded', 'docked']);
});

test('inline replies follow their source message and pop out without replacing the draft', () => {
  const source = message(mailboxA, 1);
  const reply = { ...message(mailboxA, 2), replyToId: source.id, revision: 0 };
  const existing = message(mailboxA, 3);
  const drafts = openDraftWindow(openDraftWindow([], existing), reply, 'all');
  assert.equal(drafts[0].mode, 'minimized');
  assert.deepEqual(draftPlacement(drafts[1], [source]), { mode: 'inline', restoreMode: 'inline' });
  for (const other of [[], [existing], [{ ...source, mailboxId: mailboxB }]]) {
    assert.deepEqual(draftPlacement(drafts[1], other), { mode: 'minimized', restoreMode: 'docked' });
  }
  const key = draftKey(reply);
  const minimized = changeDraftMode(drafts, key, 'minimized');
  assert.deepEqual(draftPlacement(minimized[1], [source]), { mode: 'minimized', restoreMode: 'inline' });
  const popped = changeDraftMode(drafts, key, 'docked');
  assert.equal(popped.length, 2);
  assert.equal(popped[1].initial, reply);
  assert.deepEqual(draftPlacement(popped[1], []), { mode: 'docked', restoreMode: 'docked' });
  assert.equal(openDraftWindow(minimized, reply)[1].mode, 'docked');
});

test('submitted reply replaces a hidden draft only in its thread and preserves newer delivery evidence', () => {
  const parent = { ...message(mailboxA, 1), folder: 'inbox', threadId: 'conversation' };
  const draft = { ...message(mailboxA, 2), status: 'draft', threadId: parent.threadId, replyToId: parent.id };
  const queued = { ...draft, folder: 'outbox', status: 'queued' };
  assert.deepEqual(insertSubmittedReply([parent], queued), [parent, queued]);
  assert.deepEqual(insertSubmittedReply([draft, parent], queued), [parent, queued]);
  const delivered = [{ ...queued, folder: 'sent', status: 'delivered' }, parent];
  assert.equal(insertSubmittedReply(delivered, queued), delivered);
  for (const other of [[], [{ ...parent, mailboxId: mailboxB }], [{ ...parent, threadId: 'other' }], [{ ...parent, id: 'other' }]]) {
    assert.equal(insertSubmittedReply(other, queued), other);
  }
});
