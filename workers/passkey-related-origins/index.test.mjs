import assert from 'node:assert/strict';
import test from 'node:test';
import worker from './index.mjs';

const origin = 'https://auth.example';
const path = '/.well-known/webauthn';
const env = {
  RELYING_PARTY_ID: 'auth.example',
  RELATED_ORIGINS: JSON.stringify(['https://first.example', 'https://second.example']),
};

test('serves the exact allowlist on the relying party discovery URL', async () => {
  const response = worker.fetch(new Request(origin + path), env);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('content-type'), 'application/json');
  assert.deepEqual(await response.json(), { origins: JSON.parse(env.RELATED_ORIGINS) });
});

test('rejects requests on other domains, paths and methods', () => {
  assert.equal(worker.fetch(new Request('https://other.example' + path), env).status, 404);
  assert.equal(worker.fetch(new Request(origin + '/login'), env).status, 404);
  assert.equal(worker.fetch(new Request(origin + path, { method: 'POST' }), env).status, 405);
});

test('rejects malformed or inexact configured origins', () => {
  for (const RELATED_ORIGINS of ['{', '[]', '["http://example.test"]', '["https://example.test/path"]', '["https://*.example.test"]']) {
    assert.equal(worker.fetch(new Request(origin + path), { ...env, RELATED_ORIGINS }).status, 503);
  }
});
