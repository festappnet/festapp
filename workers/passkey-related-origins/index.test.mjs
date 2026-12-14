import assert from 'node:assert/strict';
import test from 'node:test';
import worker from './index.mjs';

const origin = 'https://auth.example';
const path = '/.well-known/webauthn';
const env = {
  RELYING_PARTY_ID: 'auth.example',
  ASSOCIATION_ORIGIN: 'https://auth-example.pages.dev',
  RELATED_ORIGINS: JSON.stringify(['https://first.example', 'https://second.example']),
};

test('serves the exact allowlist on the relying party discovery URL', async () => {
  const response = await worker.fetch(new Request(origin + path), env);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('content-type'), 'application/json');
  assert.deepEqual(await response.json(), { origins: JSON.parse(env.RELATED_ORIGINS) });
});

test('rejects requests on other domains, paths and methods', async () => {
  assert.equal((await worker.fetch(new Request('https://other.example' + path), env)).status, 404);
  assert.equal((await worker.fetch(new Request(origin + '/login'), env)).status, 404);
  assert.equal((await worker.fetch(new Request(origin + path, { method: 'POST' }), env)).status, 405);
});

test('rejects malformed or inexact configured origins', async () => {
  for (const RELATED_ORIGINS of ['{', '[]', '["http://example.test"]', '["https://example.test/path"]', '["https://*.example.test"]']) {
    assert.equal((await worker.fetch(new Request(origin + path), { ...env, RELATED_ORIGINS })).status, 503);
  }
});


test('adds a credential association while preserving existing App Links', async (t) => {
  const existing = [{ relation: ['delegate_permission/common.handle_all_urls'], target: { namespace: 'android_app' } }];
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(url.href, env.ASSOCIATION_ORIGIN + '/.well-known/assetlinks.json');
    assert.equal(options.redirect, 'error');
    return Response.json(existing);
  });
  const fingerprint = Array(32).fill('AB').join(':');
  const assetUrl = origin + '/.well-known/assetlinks.json';
  const response = await worker.fetch(new Request(assetUrl), {
    ...env,
    ANDROID_PASSKEY_PACKAGE: 'test.app',
    ANDROID_PASSKEY_CERT_SHA256: fingerprint,
  });
  assert.deepEqual(await response.json(), [...existing, {
    relation: ['delegate_permission/common.get_login_creds'],
    target: { namespace: 'android_app', package_name: 'test.app', sha256_cert_fingerprints: [fingerprint] },
  }]);
  const invalid = await worker.fetch(new Request(assetUrl), { ...env, ANDROID_PASSKEY_PACKAGE: 'test.app' });
  assert.equal(invalid.status, 503);
});


test('adds an Apple passkey association without changing existing credentials or app links', async (t) => {
  const existing = { applinks: { details: [] }, webcredentials: { apps: ['ABCDEFGHIJ.example.other'] } };
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(url.href, env.ASSOCIATION_ORIGIN + '/.well-known/apple-app-site-association');
    assert.equal(options.redirect, 'error');
    return Response.json(existing);
  });
  const appId = 'ABCDEFGHIJ.example.ios';
  const associationUrl = origin + '/.well-known/apple-app-site-association';
  const response = await worker.fetch(new Request(associationUrl), { ...env, IOS_PASSKEY_APP_ID: appId });
  assert.deepEqual(await response.json(), {
    ...existing, webcredentials: { apps: [...existing.webcredentials.apps, appId] },
  });
  const invalid = await worker.fetch(new Request(associationUrl), { ...env, IOS_PASSKEY_APP_ID: '*' });
  assert.equal(invalid.status, 503);
});
