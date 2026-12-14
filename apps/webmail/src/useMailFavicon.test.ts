import assert from 'node:assert/strict';
import { test } from 'node:test';
import { unreadBadge } from './useMailFavicon';

test('tab badge sums only accessible mailboxes of the active organization and clears when unavailable', () => {
  const mailboxes = [{ id: 'a' }, { id: 'b' }];
  const counts = new Map([['a', 1], ['b', 8], ['revoked-or-other-tenant', 400]]);
  assert.equal(unreadBadge(mailboxes, counts), '9');
  assert.equal(unreadBadge(mailboxes.slice(1), counts), '8');
  assert.equal(unreadBadge([], counts), '');
  assert.equal(unreadBadge(mailboxes), '');
  assert.equal(unreadBadge(mailboxes, new Map([['a', 0]])), '');
  counts.set('b', 98);
  assert.equal(unreadBadge(mailboxes, counts), '99');
  counts.set('b', 99);
  assert.equal(unreadBadge(mailboxes, counts), '99+');
});
