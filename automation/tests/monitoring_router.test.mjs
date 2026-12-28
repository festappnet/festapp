import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { stripTypeScriptTypes } from 'node:module';
import { createContext, runInContext } from 'node:vm';
const patch = new URL('../hetzner-supabase/runtime/patch-function-monitoring.py', import.meta.url).pathname;
test('router patch is idempotent and rejects dispatch drift before writing', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'festapp-monitoring-router-'));
  const file = path.join(dir, 'index.ts');
  try {
    fs.writeFileSync(file, 'return await worker.fetch(req)\n');
    assert.equal(spawnSync('python3', [patch, file]).status, 0);
    const source = fs.readFileSync(file, 'utf8');
    assert.match(source, /monitorEdgeRequest\(service_name/);
    assert.equal(spawnSync('python3', [patch, file]).status, 0);
    assert.equal(fs.readFileSync(file, 'utf8'), source);
    const oldDispatch = 'return handleWorkerResponse(await monitorEdgeRequest(service_name, userReq, '
      + '(request) => worker.fetch(request), envVarsObj, (work) => EdgeRuntime.waitUntil(work))) '
      + '/* festapp-monitoring-v1 */';
    fs.writeFileSync(file, `${oldDispatch}\nreturn await callWorker(req)\n`);
    assert.equal(spawnSync('python3', [patch, file]).status, 0);
    const migrated = fs.readFileSync(file, 'utf8');
    assert.match(migrated, /return handleWorkerResponse\(await worker.fetch\(userReq\)\)/);
    assert.match(migrated, /monitorEdgeRequest\(service_name, req, callWorker,/);
    assert.equal(spawnSync('python3', [patch, file]).status, 0);
    assert.equal(fs.readFileSync(file, 'utf8'), migrated);
    fs.writeFileSync(file, 'return worker.request(req)');
    assert.notEqual(spawnSync('python3', [patch, file]).status, 0);
    assert.equal(fs.readFileSync(file, 'utf8'), 'return worker.request(req)');
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

const router = new URL('../hetzner-supabase/runtime/functions-main/index.ts', import.meta.url);
const monitoring = new URL('../../supabase/functions/_shared/monitoring.ts', import.meta.url);

async function runRouter(workerStatuses) {
  class WorkerAlreadyRetired extends Error {}
  const observations = [];
  const background = [];
  const bodies = [];
  let handle;
  let attempts = 0;
  const context = createContext({
    Request, Response, Headers, URL,
    console: { log() {}, error() {}, warn() {} },
    addEventListener() {},
    startMemoryPressureLoop() {},
    startRuntimeResourceMetrics() {},
    emailWorkerEnvironment: () => [],
    Deno: {
      env: { get: () => undefined, toObject: () => ({ FESTAPP_MONITORING_TOKEN: 'fixture' }) },
      stat: async () => ({ isDirectory: true }),
      errors: { WorkerAlreadyRetired, InvalidWorkerCreation: class extends Error {},
        WorkerRequestCancelled: class extends Error {}, WorkerRequestIdleTimeout: class extends Error {},
        InvalidWorkerResponse: class extends Error {} },
      serve: (_options, handler) => { handle = handler; },
    },
    EdgeRuntime: {
      applySupabaseTag() {},
      waitUntil: (work) => background.push(work),
      userWorkers: { create: async () => ({
        async fetch(request) {
          const status = workerStatuses[attempts++];
          if (status === 'retired') throw new WorkerAlreadyRetired();
          bodies.push(await request.text());
          return new Response('fixture', { status });
        },
      }) },
    },
    createMonitoring: () => ({
      reportError: (_error, event) => observations.push(event.context.http_status),
      close: async () => ({ status: 'flushed' }),
    }),
  });
  for (const file of [monitoring, router]) {
    const source = fs.readFileSync(file, 'utf8')
      .replace(/^import .*$/gm, '')
      .replace(/^export /gm, '')
      .replace(/enum RequestErrors \{([^}]+)\}/, (_match, members) =>
        `const RequestErrors = {${members.replaceAll(' = ', ': ')}}`);
    runInContext(stripTypeScriptTypes(source), context);
  }
  const response = await handle(new Request('https://fixture.invalid/webmail-transport/webmail_export_worker', {
    method: 'POST', body: 'fixture payload',
  }));
  await Promise.all(background);
  return { status: response.status, attempts, observations, bodies };
}

test('retirement followed by a successful retry does not report an incident', async () => {
  assert.deepEqual(await runRouter(['retired', 200]), {
    status: 200, attempts: 2, observations: [], bodies: ['fixture payload'],
  });
});

test('retry exhaustion reports the terminal HTTP error once', async () => {
  assert.deepEqual(await runRouter(Array(4).fill('retired')), {
    status: 500, attempts: 4, observations: [500], bodies: [],
  });
});

test('a function failure after a retirement reports only the returned status', async () => {
  assert.deepEqual(await runRouter(['retired', 503]), {
    status: 503, attempts: 2, observations: [503], bodies: ['fixture payload'],
  });
});
