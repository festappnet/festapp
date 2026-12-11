import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import os from 'node:os';
import test from 'node:test';

const root = path.resolve(import.meta.dirname, '../..');
const terraformDir = path.join(root, 'automation/hetzner-supabase/terraform');

function read(name) {
  return fs.readFileSync(path.join(terraformDir, name), 'utf8');
}

test('runtime updater rejects drift and preserves fencing across partial failures and resume', () => {
  const result = spawnSync('python3', [path.join(root, 'automation/tests/test_runtime_update.py')], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
});

test('Hetzner rehearsal module constrains Terraform, pins its provider and protects low-cost compute', () => {
  const versions = read('versions.tf');
  const variables = read('variables.tf');
  const server = read('server.tf');
  const pins = JSON.parse(fs.readFileSync(path.join(root, 'automation/hetzner-supabase/runtime/pins.json')));

  assert.match(versions, /required_version\s*=\s*"~> \d+\.\d+\.\d+"/);
  assert.match(versions, /version\s*=\s*"= \d+\.\d+\.\d+"/);
  assert.match(variables, /default\s*=\s*"cax11"/);
  assert.equal(pins.architecture, 'linux/arm64');
  assert.equal(pins.supabase.registryEvidence.platform, pins.architecture);
  assert.match(server, /delete_protection\s*=\s*true/);
  assert.match(server, /rebuild_protection\s*=\s*true/);
  assert.match(server, /backups\s*=\s*var\.enable_backups/);
  assert.match(variables, /variable "enable_backups"[\s\S]*default\s*=\s*false/);
});

test('Hetzner firewall never exposes PostgreSQL and restricts SSH to approved CIDRs', () => {
  const firewall = read('firewall.tf');
  assert.doesNotMatch(firewall, /port\s*=\s*"5432"/);
  assert.match(firewall, /port\s*=\s*"22"[\s\S]*source_ips\s*=\s*var\.admin_cidrs/);
  assert.match(firewall, /port\s*=\s*"80"/);
  assert.match(firewall, /port\s*=\s*"443"/);
});

test('Hetzner provisioning refuses an unrestricted SSH allowlist', () => {
  const variables = read('variables.tf');
  assert.match(variables, /admin_cidrs must contain explicit IPv4 or IPv6 CIDRs/);
  assert.match(variables, /0\.0\.0\.0\/0/);
  assert.match(variables, /::\/0/);
});

test('rehearsal runtime is immutable, loopback-only and non-destructive', () => {
  const runtime = path.join(root, 'automation/hetzner-supabase/runtime');
  const deploy = fs.readFileSync(path.join(runtime, 'deploy-rehearsal.sh'), 'utf8');
  const compose = fs.readFileSync(path.join(runtime, 'docker-compose.festapp.yml'), 'utf8');
  const caddy = fs.readFileSync(path.join(runtime, 'Caddyfile'), 'utf8');
  const databaseTarget = fs.readFileSync(path.join(runtime, 'docker-compose.database-target.yml'), 'utf8');
  const pins = JSON.parse(fs.readFileSync(path.join(root, 'automation/hetzner-supabase/runtime/pins.json')));
  assert.ok(deploy.includes(`readonly REVISION=${pins.supabase.commit}`));
  assert.match(deploy, /refusing to overwrite/);
  assert.doesNotMatch(deploy, /rm\s|down\s+-v|prune/);
  const gateway = compose.match(/^  api-gw:\n([\s\S]*?)(?=^  [\w-]+:)/m)?.[1];
  assert.ok(gateway);
  assert.match(gateway, /^    user: "65534:65534"$/m);
  assert.match(gateway, /^    read_only: true$/m);
  assert.match(gateway, /^    cap_drop:\n      - ALL$/m);
  assert.match(gateway, /^    security_opt:\n      - no-new-privileges:true$/m);
  assert.match(gateway, /^      - \/etc\/envoy:rw,noexec,nosuid,nodev,size=2m,uid=65534,gid=65534,mode=0755$/m);
  assert.match(gateway, /127\.0\.0\.1:8000:8000/);
  assert.match(gateway, /127\.0\.0\.1:8443:8443/);
  const functions = compose.match(/^  functions:\n([\s\S]*?)(?=^  [\w-]+:)/m)?.[1];
  const cacheInit = compose.match(/^  functions-cache-init:\n([\s\S]*?)(?=^  [\w-]+:)/m)?.[1];
  assert.match(functions, /^    user: "65534:65534"$/m);
  assert.match(functions, /^    read_only: true$/m);
  assert.match(functions, /^    cap_drop: \[ALL\]$/m);
  assert.match(functions, /^    security_opt: \[no-new-privileges:true\]$/m);
  assert.match(functions, /functions-cache-init:\n        condition: service_completed_successfully/);
  assert.match(functions, /\.\/volumes\/functions:\/home\/deno\/functions:ro,z/);
  assert.match(functions, /deno-cache-unprivileged:\/var\/cache\/deno/);
  assert.match(cacheInit, /^    network_mode: none$/m);
  assert.match(cacheInit, /^    cap_add: \[CHOWN\]$/m);
  assert.match(cacheInit, /^    cap_drop: \[ALL\]$/m);
  assert.doesNotMatch(cacheInit, /environment:|\.\/volumes\/functions/);
  assert.match(compose, /FESTAPP_SUPABASE_SITE_ADDRESSES/);
  assert.match(compose, /FESTAPP_SUPABASE_ADMIN_SITE/);
  assert.match(compose, /FESTAPP_SUPABASE_ADMIN_HOSTNAME/);
  assert.match(compose, /FESTAPP_SUPABASE_ADMIN_BASIC_AUTH/);
  assert.match(compose, /QR_RATE_SALT: \$\{QR_RATE_SALT:\?configure QR_RATE_SALT/);
  assert.doesNotMatch(compose, /SMTP_HOSTNAME:/);
  const emailCompose=fs.readFileSync(path.join(runtime,'docker-compose.email.yml'),'utf8');
  assert.match(emailCompose,/EMAIL_SES_ACCESS_KEY_ID:/);
  assert.doesNotMatch(compose,/EMAIL_SES_ACCESS_KEY_ID:/);
  assert.match(compose, /PROJECT_URL: http:\/\/api-gw:8000/);
  assert.doesNotMatch(compose, /5432:5432/);
  const images = [...compose.matchAll(/^\s+image:\s*(\S+)/gm)].map(match => match[1]);
  assert.ok(images.length > 0, 'runtime Compose must declare images');
  for (const image of images) {
    assert.match(image, /^[a-z0-9./_-]+:[A-Za-z0-9._-]+@sha256:[a-f0-9]{64}$/, image);
  }
  assert.match(compose, /admin-tunnel:[\s\S]*profiles:[\s\S]*admin-dashboard/);
  assert.match(compose, /admin-tunnel:[\s\S]*network_mode: host/);
  assert.match(compose, /admin-tunnel:[\s\S]*--token-file/);
  assert.match(compose, /admin-tunnel:[\s\S]*read_only: true/);
  assert.match(compose, /admin-tunnel:[\s\S]*user: "0:0"/);
  assert.match(compose, /admin-tunnel:[\s\S]*cap_drop:[\s\S]*- ALL/);
  assert.match(caddy, /http:\/\/\{\$FESTAPP_SUPABASE_ADMIN_HOSTNAME:supabase\.festapp\.net\}:8999[\s\S]*bind 127\.0\.0\.1/);
  assert.match(caddy, /request_header Authorization "Basic \{\$FESTAPP_SUPABASE_ADMIN_BASIC_AUTH\}"/);
  assert.match(compose, /studio:[\s\S]*studio-customization\/entrypoint\.sh/);
  assert.match(compose, /studio:[\s\S]*studio-customization\/logout\.js/);
  const studioLogout = fs.readFileSync(path.join(runtime, 'studio-customization/logout.js'), 'utf8');
  assert.match(studioLogout, /\/cdn-cgi\/access\/logout/);
  assert.match(studioLogout, /href.*\/account\/me/);
  const studioInstaller = fs.readFileSync(path.join(runtime, 'studio-customization/install-logout.mjs'), 'utf8');
  assert.match(studioInstaller, /Expected one pinned Studio document chunk/);
  for (const service of ['auth', 'rest', 'realtime', 'meta', 'functions', 'studio']) {
    assert.match(databaseTarget, new RegExp(`^  ${service}:`, 'm'));
  }
  assert.doesNotMatch(databaseTarget, /^  (storage|imgproxy):/m);
  assert.doesNotMatch(compose, /^  (storage|imgproxy):/m);
  assert.match(deploy, /prepare-asset-runtime\.py/);
  assert.match(deploy, /caddy\/Caddyfile/);
  assert.match(deploy, /switch-rehearsal-runtime-database\.sh/);
  assert.match(deploy, /activate-admin-dashboard\.sh/);
  const verifier = fs.readFileSync(path.join(runtime, 'verify-pins.mjs'), 'utf8');
  assert.match(verifier, /assert\.ok\(arm64, `\$\{name\} has no linux\/arm64 registry manifest`\)/);
  assert.doesNotMatch(verifier, /\?\? manifests\[0\]/);
});

test('Studio customization installs an idempotent same-origin Access logout control', (t) => {
  const runtime = path.join(root, 'automation/hetzner-supabase/runtime');
  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'festapp-studio-customization-'));
  t.after(() => fs.rmSync(tempDir, { recursive: true, force: true }));

  const chunksDir = path.join(tempDir, '.next/server/chunks/ssr');
  const pagesDir = path.join(tempDir, '.next/server/pages/project');
  fs.mkdirSync(chunksDir, { recursive: true });
  fs.mkdirSync(pagesDir, { recursive: true });
  const chunk = path.join(chunksDir, 'document.js');
  const page = path.join(pagesDir, 'default.html');
  fs.writeFileSync(
    chunk,
    'children:[(0,b.jsx)(c.Main,{}),(0,b.jsx)(c.NextScript,{})]',
  );
  fs.writeFileSync(page, '<!doctype html><html><body><main></main></body></html>');

  const installer = path.join(runtime, 'studio-customization/install-logout.mjs');
  const asset = path.join(runtime, 'studio-customization/logout.js');
  const env = {
    ...process.env,
    FESTAPP_STUDIO_ROOT: tempDir,
    FESTAPP_STUDIO_LOGOUT_ASSET: asset,
  };
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const installed = spawnSync('node', [installer], { encoding: 'utf8', env });
    assert.equal(installed.status, 0, installed.stderr);
  }

  assert.match(fs.readFileSync(chunk, 'utf8'), /src:"\/festapp-admin\/logout\.js"/);
  assert.equal(
    fs.readFileSync(page, 'utf8').match(/\/festapp-admin\/logout\.js/g)?.length,
    1,
  );
  assert.equal(
    fs.readFileSync(path.join(tempDir, 'public/festapp-admin/logout.js'), 'utf8'),
    fs.readFileSync(asset, 'utf8'),
  );
  fs.writeFileSync(chunk, 'children:[(0,d.jsx)(f.r,{}),(0,d.jsx)(e.Main,{}),(0,d.jsx)(e.NextScript,{})]');
  for (let attempt = 0; attempt < 2; attempt += 1) {
    const installed = spawnSync('node', [installer], { encoding: 'utf8', env });
    assert.equal(installed.status, 0, installed.stderr);
  }
  assert.equal(fs.readFileSync(chunk, 'utf8').match(/\/festapp-admin\/logout\.js/g)?.length, 1);
  assert.match(fs.readFileSync(chunk, 'utf8'), /\(0,d\.jsx\)\(f\.r,\{\}\)/);
});

test('rehearsal environment remains valid when sourced by a shell', () => {
  const runtime = path.join(root, 'automation/hetzner-supabase/runtime');
  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'festapp-rehearsal-env-'));
  fs.writeFileSync(
    path.join(tempDir, '.env'),
    'STUDIO_DEFAULT_ORGANIZATION=Default Organization\nSTUDIO_DEFAULT_PROJECT=Default Project\n',
  );

  const configured = spawnSync('python3', [path.join(runtime, 'configure-rehearsal-env.py')], {
    cwd: tempDir,
    encoding: 'utf8',
  });
  assert.equal(configured.status, 0, configured.stderr);
  const envText = fs.readFileSync(path.join(tempDir, '.env'), 'utf8');
  assert.match(envText, /STUDIO_DEFAULT_ORGANIZATION=Festapp/);
  assert.match(envText, /STUDIO_DEFAULT_PROJECT='Festapp Production'/);
  assert.match(envText, /^FESTAPP_RUNTIME_DATABASE=postgres$/m);
  assert.match(envText,
    /^FESTAPP_SUPABASE_SITE_ADDRESSES='rehearsal-api\.festapp\.net, api\.festapp\.net'$/m);
  assert.match(envText, /^FESTAPP_SUPABASE_ADMIN_SITE=http:\/\/127\.0\.0\.1:8999$/m);
  assert.match(envText, /https:\/\/csmostrava\.festapp\.net\/reset-password/);
  assert.match(envText, /https:\/\/hvezdamorska\.netlify\.app\/auth_bridge\.html/);
  assert.match(envText, /https:\/\/jubileum2025\.festapp\.net\/auth_bridge\.html/);
  assert.match(envText, /https:\/\/jubileum2025\.netlify\.app\/reset-password/);
  assert.match(envText, /https:\/\/clovekavira\.pages\.dev\/resetPassword/);
  assert.match(envText, /https:\/\/app\.festivalslunovrat\.cz\/auth_bridge/);
  const qrRateSalt = envText.match(/^QR_RATE_SALT=([^\n]+)$/m)?.[1];
  assert.ok(qrRateSalt && qrRateSalt.length >= 32);

  const configuredAgain = spawnSync('python3', [path.join(runtime, 'configure-rehearsal-env.py')], {
    cwd: tempDir,
    encoding: 'utf8',
  });
  assert.equal(configuredAgain.status, 0, configuredAgain.stderr);
  assert.equal(fs.readFileSync(path.join(tempDir, '.env'), 'utf8').match(/^QR_RATE_SALT=([^\n]+)$/m)?.[1],
    qrRateSalt);

  const sourced = spawnSync('bash', ['-c', 'set -a; source "$1"', 'bash', path.join(tempDir, '.env')], {
    encoding: 'utf8',
  });
  assert.equal(sourced.status, 0, sourced.stderr);

  const explicitTarget = spawnSync('python3', [path.join(runtime, 'configure-rehearsal-env.py')], {
    cwd: tempDir,
    encoding: 'utf8',
    env: { ...process.env, FESTAPP_RUNTIME_DATABASE: 'festapp_rehearsal_20260828234500' },
  });
  assert.equal(explicitTarget.status, 0, explicitTarget.stderr);
  assert.match(fs.readFileSync(path.join(tempDir, '.env'), 'utf8'),
    /^FESTAPP_RUNTIME_DATABASE=festapp_rehearsal_20260828234500$/m);

  const authConfigured = spawnSync('python3', [path.join(runtime, 'configure-rehearsal-env.py')], {
    cwd: tempDir,
    encoding: 'utf8',
    env: {
      ...process.env,
      FESTAPP_AUTH_SITE_URL: 'https://rehearsal-web.festapp.net',
      FESTAPP_AUTH_ADDITIONAL_ORIGINS:
        'https://csmostrava.festapp.net,https://hvezdamorska.festapp.net,https://clovekavira.festapp.net',
      FESTAPP_AUTH_REDIRECT_URLS:
        'https://rehearsal-web.festapp.net/auth_bridge,https://clovekavira.festapp.net/transfer',
    },
  });
  assert.equal(authConfigured.status, 0, authConfigured.stderr);
  const authEnv = fs.readFileSync(path.join(tempDir, '.env'), 'utf8');
  assert.match(authEnv, /^SITE_URL=https:\/\/rehearsal-web\.festapp\.net$/m);
  assert.match(authEnv,
    /^ADDITIONAL_REDIRECT_URLS=.*https:\/\/rehearsal-web\.festapp\.net\/reset-password.*https:\/\/clovekavira\.festapp\.net\/auth_bridge\.html.*https:\/\/clovekavira\.festapp\.net\/transfer$/m);
  assert.match(authEnv,
    /^FESTAPP_ALLOWED_WEB_ORIGINS=https:\/\/rehearsal-web\.festapp\.net,https:\/\/csmostrava\.festapp\.net,https:\/\/hvezdamorska\.festapp\.net,https:\/\/clovekavira\.festapp\.net$/m);

  const foreignRedirect = spawnSync('python3', [path.join(runtime, 'configure-rehearsal-env.py')], {
    cwd: tempDir,
    encoding: 'utf8',
    env: {
      ...process.env,
      FESTAPP_AUTH_SITE_URL: 'https://rehearsal-web.festapp.net',
      FESTAPP_AUTH_ADDITIONAL_ORIGINS: 'https://csmostrava.festapp.net',
      FESTAPP_AUTH_REDIRECT_URLS: 'https://attacker.example/callback',
    },
  });
  assert.notEqual(foreignRedirect.status, 0);

  const invalidTarget = spawnSync('python3', [path.join(runtime, 'configure-rehearsal-env.py')], {
    cwd: tempDir,
    encoding: 'utf8',
    env: { ...process.env, FESTAPP_RUNTIME_DATABASE: 'unsafe-db-name' },
  });
  assert.notEqual(invalidTarget.status, 0);
});
