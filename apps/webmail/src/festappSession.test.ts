import test from 'node:test';
import assert from 'node:assert/strict';
import { initialLoginPlatform, mailAccountPlatform, recoveryUrl } from './festappSession';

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

test('platform defaults use configured link IDs, exact referrer origins and the shared host default', () => {
  const shared = 'https://mail.festapp.net';
  const organizations = [
    { id: 8, name: 'Absolventský Velehrad', appOrigin: 'https://app.absolventskyvelehrad.cz', mailOrigin: 'https://mail.absolventskyvelehrad.cz' },
    { id: 3, name: 'vstupenky.online', appOrigin: 'https://vstupenky.online', mailOrigin: shared },
  ];
  const velehrad = 'https://app.absolventskyvelehrad.cz/profil';
  assert.equal(initialLoginPlatform(organizations, 3, velehrad, shared), 3);
  assert.equal(initialLoginPlatform(organizations, 99, velehrad, shared), 8);
  assert.equal(initialLoginPlatform(organizations, undefined, 'https://app.absolventskyvelehrad.cz.example.org/', shared), 3);
  assert.equal(initialLoginPlatform(organizations, undefined, '', shared), 3);
  assert.equal(initialLoginPlatform([], 3, velehrad, shared), undefined);
});

test('a signed-in shared Mail account resolves only to the platform in its Auth identity', () => {
  const festapp = { id: 1, name: 'Festapp' };
  const festival = { id: 8, name: 'Festival' };
  const legacy = { id: 12, name: 'Legacy', prefixEmail: false };
  const organizations = [festival, legacy, festapp];

  assert.equal(mailAccountPlatform(organizations, undefined, '1+person@example.test'), festapp);
  assert.equal(mailAccountPlatform(organizations, undefined, '8+person@example.test'), festival);
  assert.equal(mailAccountPlatform(organizations, undefined, '31+person@example.test'), undefined);
  assert.equal(mailAccountPlatform(organizations, undefined, 'person@example.test'), legacy);
  assert.equal(mailAccountPlatform([...organizations, { ...legacy, id: 13 }], undefined, 'person@example.test'), undefined);
  assert.equal(mailAccountPlatform(organizations, undefined, undefined), undefined);
});
