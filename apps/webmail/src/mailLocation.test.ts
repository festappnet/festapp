import assert from 'node:assert/strict';
import test from 'node:test';
import { ALL_MAIL_FOLDER, mailboxOpeningFolder, readMailLocation, resolveMailLocation, saveMailLocation } from './mailLocation';

const mailboxes = [{ id: 'events', folders: [] }, { id: 'info', folders: ['Volunteers'] }];
const standardFolders = ['inbox', 'sent'];
const initial = { mailboxId: '', folder: 'inbox' };
const saved = { mailboxId: 'info', folder: 'Volunteers' };

test('restores a saved mailbox and folder after a regular open', () => {
  assert.deepEqual(resolveMailLocation(mailboxes, standardFolders, initial, saved), saved);
});

test('keeps the active or explicitly linked mailbox ahead of the saved choice', () => {
  const linked = { mailboxId: 'events', folder: 'inbox' };
  const active = { mailboxId: 'events', folder: 'sent' };
  assert.deepEqual(resolveMailLocation(mailboxes, standardFolders, linked, saved), linked);
  assert.deepEqual(resolveMailLocation(mailboxes, standardFolders, active, saved), active);
});

test('falls back when access to a saved mailbox is gone or its folder has been removed', () => {
  assert.deepEqual(resolveMailLocation(mailboxes.slice(0, 1), standardFolders, initial, saved),
    { mailboxId: 'events', folder: 'inbox' });
  assert.deepEqual(resolveMailLocation(mailboxes, standardFolders, initial, { ...saved, folder: 'Removed' }),
    { mailboxId: 'info', folder: 'inbox' });
  assert.deepEqual(resolveMailLocation([], standardFolders, initial, saved), initial);
});

test('opens imported history by default without overriding a deliberately selected Inbox', () => {
  const withHistory = [{ id: 'info', folders: ['Volunteers'], hasImportedHistory: true }];
  const folders = [...standardFolders, ALL_MAIL_FOLDER];
  const landing = { mailboxId: 'info', folder: ALL_MAIL_FOLDER };
  const oldInbox = { mailboxId: 'info', folder: 'inbox' };
  const chosenInbox = { ...oldInbox, explicitFolder: true };

  assert.equal(mailboxOpeningFolder(withHistory[0]), ALL_MAIL_FOLDER);
  assert.deepEqual(resolveMailLocation(withHistory, folders, initial, null), landing);
  assert.deepEqual(resolveMailLocation(withHistory, folders, { ...oldInbox, folder: '' }, null), landing);
  assert.deepEqual(resolveMailLocation(withHistory, folders, initial, oldInbox), landing);
  assert.deepEqual(resolveMailLocation(withHistory, folders, initial, chosenInbox), chosenInbox);
  assert.deepEqual(resolveMailLocation(withHistory, folders, initial, saved), saved);
  assert.deepEqual(resolveMailLocation(withHistory, folders, initial, null, true), oldInbox);
  assert.deepEqual(resolveMailLocation(withHistory, folders, initial, oldInbox, true), oldInbox);
});

test('remembers the location separately for each user and organization', (t) => {
  const values = new Map<string, string>();
  const previousStorage = Object.getOwnPropertyDescriptor(globalThis, 'localStorage');
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: {
      getItem: (key: string) => values.get(key) ?? null,
      setItem: (key: string, value: string) => { values.set(key, value); },
    },
  });
  t.after(() => {
    if (previousStorage) Object.defineProperty(globalThis, 'localStorage', previousStorage);
    else Reflect.deleteProperty(globalThis, 'localStorage');
  });

  saveMailLocation('user', 8, saved);
  assert.deepEqual(readMailLocation('user', 8), saved);
  assert.equal(readMailLocation('other-user', 8), null);
  assert.equal(readMailLocation('user', 3), null);
});
