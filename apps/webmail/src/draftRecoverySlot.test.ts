import assert from 'node:assert/strict';
import test from 'node:test';
import { openDraftRecoverySlot } from './draftRecoverySlot';

test('one editor cannot remove or overwrite another editor’s newer recovery', () => {
  let current: string | null = null;
  const storage = {
    getItem: () => current,
    setItem: (_key: string, value: string) => { current = value; },
    removeItem: () => { current = null; },
  };
  const first = openDraftRecoverySlot('draft', storage);
  assert.equal(first.write('older'), true);
  const second = openDraftRecoverySlot('draft', storage);
  assert.equal(second.initial, 'older');
  assert.equal(second.write('newer'), true);
  assert.equal(first.clear(), false);
  assert.equal(first.write('stale'), false);
  assert.equal(current, 'newer');
  assert.equal(second.clear(), true);
  assert.equal(current, null);
});
