import test from 'node:test';
import assert from 'node:assert/strict';
import { recoveryUrl } from './festappSession';

test('webmail recovery opens the selected application without a passkey capability or mailbox address', () => {
  const tenants = [
    { id: 3, name: 'Other', appOrigin: 'https://other.example.test' },
    { id: 8, name: 'AV', appOrigin: 'https://av.example.test' },
    { id: 9, name: 'Invalid', appOrigin: 'https://av.example.test/login' },
    { id: 10, name: 'Missing' },
  ];
  assert.equal(recoveryUrl(tenants, 8), 'https://av.example.test/login#recover-access');
  for (const id of [9, 10, 11]) assert.equal(recoveryUrl(tenants, id), null);
});
