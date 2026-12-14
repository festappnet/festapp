import assert from 'node:assert/strict';
import test from 'node:test';
import type { Message } from './api';
import { changeDraftMode, clearDraftWorkspace, mergeDraftWorkspace, openDraftWindow, readDraftWorkspace,
  saveDraftWorkspace, type DraftWindow } from './draftWindows';
import { readLastMailOrganization, saveMailLocation } from './mailLocation';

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
  assert.equal(readLastMailOrganization('operator'), 8);
  assert.equal(readLastMailOrganization('different'), null);
  const restored = readDraftWorkspace('operator');
  assert.equal(restored.owner, mailboxB);
  assert.deepEqual(restored.windows.map(({ id, mode, restoreMode }) => ({ id, mode, restoreMode })), [
    { id: first.id, mode: 'minimized', restoreMode: 'expanded' },
    { id: second.id, mode: 'docked', restoreMode: 'docked' },
    { id: other.id, mode: 'docked', restoreMode: 'docked' },
  ]);
  assert.doesNotMatch([...values.values()].join(), /Secret subject|Confidential body|someone@example\.org/u);
  assert.deepEqual(readDraftWorkspace('different'), { windows: [], owner: '' });
  clearDraftWorkspace('operator');
  assert.deepEqual(readDraftWorkspace('operator'), { windows: [], owner: '' });
  assert.equal(readLastMailOrganization('operator'), 8);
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
