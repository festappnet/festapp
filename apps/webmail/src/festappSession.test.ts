import test from 'node:test';
import assert from 'node:assert/strict';
import { recoveryUrl } from './festappSession';

test('webmail recovery opens the selected application without a passkey capability or mailbox address', () => {
  const av = { id: 8, name: 'AV', appOrigin: 'https://av.example.test', mailOrigin: 'https://mail.av.example.test' };
  const newsletters = {
    id: 3, name: 'Newslettery', appOrigin: 'https://tickets.example.test',
    mailOrigin: 'https://mail.example.test', newsletterOnly: true,
  };
  assert.equal(recoveryUrl(av), 'https://av.example.test/login#recover-access');
  assert.equal(recoveryUrl(newsletters), null);
  assert.equal(recoveryUrl({ ...av, mailOrigin: undefined }), null);
  assert.equal(recoveryUrl({ ...av, appOrigin: 'https://av.example.test/login' }), null);
  assert.equal(recoveryUrl({ ...av, appOrigin: undefined }), null);
  assert.equal(recoveryUrl(), null);
});
