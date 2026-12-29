import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { createHmac, randomBytes } from 'node:crypto';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { setTimeout as delay } from 'node:timers/promises';
import pg from 'pg';
import { assertDisposableDatabase, assertLocalDatabaseUrl } from '../database/disposable_database.js';

const images = {
  auth: 'supabase/gotrue:v2.197.0@sha256:1736a63078f5922b198c4cbe50f80ab9a2d3b54fe8b7b6cfb2e9dc5dbbc12c6b',
  rest: 'postgrest/postgrest:v14.18@sha256:c7cd7e265a85b05248abf53f4473fcec7e327c282d0bd0cf60f1551996d09fcf',
};

function docker(args) {
  return execFileSync('docker', args, { stdio: ['ignore', 'pipe', 'pipe'], encoding: 'utf8' }).trim();
}

function token(role, secret) {
  const encode = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');
  const payload = encode({ alg: 'HS256', typ: 'JWT' }) + '.' +
    encode({ role, iss: 'supabase', exp: Math.floor(Date.now() / 1000) + 3600 });
  return payload + '.' + createHmac('sha256', secret).update(payload).digest('base64url');
}

export async function assertNewsletterWorkspace(db, databaseUrl) {
  assertLocalDatabaseUrl(databaseUrl);
  await assertDisposableDatabase(db);
  const marker = (await db.query('SELECT project, current_database() name FROM festapp_test_support.disposable_environment')).rows[0];
  const { FESTAPP_LOCAL_DB_PROJECT_ID: project, FESTAPP_DB_RUN_ID: run } = process.env;
  assert.match(project ?? '', /^festapp-[a-z0-9-]+$/);
  assert.match(run ?? '', /^[0-9a-f]{32}$/);
  assert.deepEqual(marker, { project, name: 'festapp_run_' + run });
  assert.equal((await db.query('SHOW cron.launch_active_jobs')).rows[0]['cron.launch_active_jobs'], 'off');
  return marker;
}

export async function startNewsletterServices(db, databaseUrl, origin) {
  const { project, name } = await assertNewsletterWorkspace(db, databaseUrl);
  const secret = randomBytes(32).toString('hex');
  const anonKey = token('anon', secret);
  const serviceKey = token('service_role', secret);
  const inspect = JSON.parse(docker(['inspect', 'supabase_db_' + project]))[0];
  const [[network, endpoint]] = Object.entries(inspect.NetworkSettings.Networks);
  assert.match(endpoint.IPAddress, /^\d+\.\d+\.\d+\.\d+$/);
  const privateDir = await mkdtemp(join(tmpdir(), 'festapp-newsletter-'));
  const secrets = [secret];
  const services = [];
  const logins = [];
  let edge;
  const adminUrl = process.env.FESTAPP_TEST_ADMIN_DATABASE_URL;
  assertLocalDatabaseUrl(adminUrl);
  assert.equal(new URL(adminUrl).pathname, '/' + name);
  const admin = new pg.Client({ connectionString: adminUrl });
  await admin.connect();
  async function stop() {
    try {
      if (edge?.pid && edge.exitCode === null && edge.signalCode === null) {
        const exited = once(edge, 'exit');
        edge.kill();
        await exited;
      }
    } finally {
      try {
        if (services.length) docker(['rm', '-f', ...services]);
      } finally {
        try {
          for (const login of logins) await admin.query('DROP ROLE ' + login);
        } finally {
          await admin.end();
          await rm(privateDir, { recursive: true, force: true });
        }
      }
    }
  }

  const dsn = async (role) => {
    const login = 'newsletter_' + role + '_' + name.slice(-12);
    const password = randomBytes(24).toString('hex');
    secrets.push(password);
    await admin.query(`CREATE ROLE ${login} LOGIN NOINHERIT PASSWORD '${password}'`);
    logins.push(login);
    await admin.query(`GRANT ${role} TO ${login}`);
    const url = new URL(databaseUrl);
    url.hostname = endpoint.IPAddress;
    url.port = '5432';
    url.username = login;
    url.password = password;
    const options = '-c role=' + role + (role === 'supabase_auth_admin' ? ' -c search_path=auth' : '');
    url.pathname = '/' + name;
    // libpq uses percent-encoded spaces in connection URI options.
    return url.href + '&options=' + encodeURIComponent(options);
  };
  async function start(kind, port, settings, health) {
    const path = join(privateDir, kind + '.env');
    await writeFile(path, Object.entries(settings).map(([key, value]) => key + '=' + value).join('\n') + '\n', { mode: 0o600 });
    const id = docker(['run', '-d', '--label', 'net.festapp.newsletter-run=' + name, '--network', network,
      '--publish', '127.0.0.1::' + port, '--env-file', path, images[kind]]);
    services.push(id);
    const binding = docker(['port', id, port + '/tcp']);
    assert.match(binding, /^127\.0\.0\.1:\d+$/);
    const base = 'http://' + binding;
    for (let attempt = 0; attempt < 100; attempt++) {
      if (await fetch(base + health, { signal: AbortSignal.timeout(1000) }).then(response => response.ok, () => false)) return base;
      if (docker(['inspect', '--format', '{{.State.Running}}', id]) !== 'true') break;
      await delay(200);
    }
    const output = spawnSync('docker', ['logs', id], { encoding: 'utf8' });
    const logs = secrets.reduce((value, credential) => value.replaceAll(credential, '[redacted]'), output.stdout + output.stderr)
      .split('\n').filter(line => !line.includes('PGRST002') && !line.includes('GET /')).slice(-10).join('\n');
    throw new Error(kind + ' did not become ready: ' + logs);
  }

  try {
    const auth = await start('auth', 9999, {
      API_EXTERNAL_URL: origin,
      GOTRUE_API_HOST: '0.0.0.0', GOTRUE_API_PORT: '9999',
      GOTRUE_DB_DRIVER: 'postgres', GOTRUE_DB_DATABASE_URL: await dsn('supabase_auth_admin'),
      GOTRUE_DB_NAMESPACE: 'auth',
      GOTRUE_SITE_URL: origin, GOTRUE_DISABLE_SIGNUP: 'true', GOTRUE_EXTERNAL_EMAIL_ENABLED: 'true',
      GOTRUE_JWT_SECRET: secret, GOTRUE_JWT_ADMIN_ROLES: 'service_role',
      GOTRUE_JWT_AUD: 'authenticated', GOTRUE_JWT_DEFAULT_GROUP_NAME: 'authenticated',
    }, '/health');
    const rest = await start('rest', 3000, {
      PGRST_DB_URI: await dsn('authenticator'), PGRST_DB_SCHEMAS: 'public',
      PGRST_DB_ANON_ROLE: 'anon', PGRST_DB_EXTRA_SEARCH_PATH: 'public,extensions', PGRST_JWT_SECRET: secret,
    }, '/');
    const entry = new URL('../../../automation/email-delivery/newsletter-edge-fixture.ts', import.meta.url);
    edge = spawn('deno', ['run', '--frozen', '--lock=supabase/functions/deno.lock', '--allow-env',
      '--allow-net=127.0.0.1', '--allow-read=supabase/functions', fileURLToPath(entry)], {
      stdio: ['ignore', 'pipe', 'inherit'],
      env: {
        PATH: process.env.PATH, HOME: process.env.HOME, DENO_DIR: process.env.DENO_DIR,
        SUPABASE_URL: origin, SUPABASE_ANON_KEY: anonKey, SUPABASE_SERVICE_ROLE_KEY: serviceKey,
        EMAIL_PAYLOAD_KEY: Buffer.from('b'.repeat(32)).toString('base64'),
        DEFAULT_EMAIL: 'sender@example.invalid',
        NEWSLETTER_UNSUBSCRIBE_URL: 'https://example.invalid/newsletter-unsubscribe',
      },
    });
    const lines = createInterface({ input: edge.stdout, crlfDelay: Infinity });
    let port;
    const startup = new AbortController();
    try {
      [port] = await Promise.race([
        once(lines, 'line', { signal: AbortSignal.any([startup.signal, AbortSignal.timeout(40_000)]) }),
        once(edge, 'exit', { signal: startup.signal }).then(([code]) => {
          throw new Error('Newsletter Edge exited before readiness (' + code + ')');
        }),
      ]);
      assert.match(port, /^\d+$/);
    } finally {
      startup.abort();
      lines.close();
    }
    return { auth, rest, edge: 'http://127.0.0.1:' + port, anonKey, serviceKey, stop };
  } catch (error) {
    await stop();
    throw error;
  }
}
