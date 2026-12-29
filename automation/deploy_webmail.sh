#!/bin/bash
# Build and publish the shared mail Worker only from an enabled tenant source.
set -euo pipefail

MODE="${1:---check-config}"
case "$MODE" in
  --check-config|--build|--deploy) ;;
  *) printf 'Usage: %s [--check-config|--build|--deploy]\n' "$0" >&2; exit 2 ;;
esac
cd "$(dirname "$0")/.."
unset WEBMAIL_ENABLED WEBMAIL_ORIGIN WEBMAIL_BRAND_NAME WEBMAIL_TIME_ZONE
source automation/lib/web_project_environment.sh
load_web_project_environment automation/project.conf
case "${WEBMAIL_ENABLED:-false}" in
  false) printf 'Webmail is disabled for this branch.\n'; exit 0 ;;
  true) ;;
  *) printf 'WEBMAIL_ENABLED must be true or false.\n' >&2; exit 1 ;;
esac
if [[ ! "${WEBMAIL_ORIGIN:-}" =~ ^https://[a-z0-9]+([.-][a-z0-9]+)*\.[a-z0-9]+$ ]]; then
  printf 'WEBMAIL_ORIGIN must be the exact HTTPS origin of the tenant mailbox.\n' >&2
  exit 1
fi
node --input-type=module <<'JS'
import { readFileSync } from 'node:fs';
const tenantOrigin = new URL(process.env.WEBMAIL_ORIGIN);
const config = JSON.parse(readFileSync('apps/webmail/wrangler.jsonc', 'utf8'));
if (!config.routes.some(route => route.custom_domain === true && route.pattern === tenantOrigin.hostname)) {
  console.error('The configured Webmail origin needs an exact Worker custom domain.');
  process.exit(1);
}
const domains = (config.vars.WEBMAIL_DURABLE_INBOUND_DOMAINS ?? '').split(',').map(domain => domain.trim()).filter(Boolean);
const dnsName = /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]{2,63}$/;
if (new Set(domains).size !== domains.length || !domains.every(domain => dnsName.test(domain))) {
  console.error('Use unique exact lowercase inbound email domains.');
  process.exit(1);
}
const allowlist = (config.vars.WEBMAIL_SPAM_ALLOWLIST_DOMAINS ?? '').split(',').map(domain => domain.trim()).filter(Boolean);
if (new Set(allowlist).size !== allowlist.length || !allowlist.every(domain => dnsName.test(domain))) {
  console.error('Use unique exact lowercase sender domains in the Webmail spam allowlist.');
  process.exit(1);
}
const structuredLinks = (config.vars.WEBMAIL_SPAM_LINK_EVIDENCE_DOMAINS ?? '').split(',').map(domain => domain.trim()).filter(Boolean);
if (new Set(structuredLinks).size !== structuredLinks.length || !structuredLinks.every(domain => dnsName.test(domain))) {
  console.error('Use unique exact lowercase recipient domains for structured spam link evidence.');
  process.exit(1);
}
if (domains.length) {
  const producer = config.queues?.producers?.find(queue => queue.binding === 'INBOUND_SIGNAL');
  const raw = config.r2_buckets?.find(bucket => bucket.binding === 'INBOUND_RAW');
  const mail = config.r2_buckets?.find(bucket => bucket.binding === 'MAIL');
  if (!raw?.bucket_name || !mail?.bucket_name || raw.bucket_name === mail.bucket_name ||
      !config.d1_databases?.some(database => database.binding === 'INBOUND_DB' && database.database_id) ||
      raw.bucket_name !== config.vars.WEBMAIL_INBOUND_RAW_BUCKET ||
      producer?.queue !== 'festapp-webmail-inbound' || !config.queues?.consumers?.some(queue => queue.queue === producer.queue) ||
      !config.queues?.consumers?.some(queue => queue.queue === 'festapp-webmail-inbound-recovery') ||
      !config.triggers?.crons?.includes('* * * * *') || !config.triggers?.crons?.includes('7,27,47 * * * *')) {
    console.error('Durable inbound email needs its private R2 bucket, D1, delivery and recovery queues and both scheduled jobs.');
    process.exit(1);
  }
}
JS
if [[ "$MODE" == --check-config ]]; then
  printf 'Webmail is enabled for this branch.\n'
  exit 0
fi

BRANCH="$(git branch --show-current)"
if [[ "$BRANCH" != "prod/${BACKEND_ACTIVATION_TENANT_ID:-}" || "${BACKEND_ACTIVATION_PHASE:-}" != canonical ||
      ! "${BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID:-}" =~ ^[1-9][0-9]*$ ]]; then
  printf 'An activated tenant branch matching the configured organization is required.\n' >&2
  exit 1
fi

# The server-side organization flag is independent of the compile-time branch
# flag. Confirm it through the scoped organization administrator session first.
if node --input-type=module <<'JS'
import { readFileSync, statSync } from 'node:fs';
import { resolveWebmailPlatform } from './automation/email-delivery/webmail-platform.mjs';

const {
  BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL: api,
  BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY: key,
  BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID: id,
  FESTAPP_WEBMAIL_ADMIN_JWT: token,
  FESTAPP_WEBMAIL_SECRETS_FILE: settings,
  WEBMAIL_ORIGIN: mailOrigin,
  WEB_LINK: appOrigin,
} = process.env;
if (api !== 'https://api.festapp.net' || !key || !token) {
  console.error('Canonical API and an organization administrator session are required.');
  process.exit(1);
}
async function rpc(name, payload) {
  const response = await fetch(new URL('/rest/v1/rpc/' + name, api), {
    method: 'POST', redirect: 'error', signal: AbortSignal.timeout(15000),
    headers: { apikey: key, authorization: `Bearer ${token}`, 'content-type': 'application/json' },
    body: JSON.stringify(payload),
  });
  if (!response.ok) throw new Error('Unable to verify Mail or newsletter access.');
  return response.json();
}
try {
  const { organizations } = await rpc('webmail', { p_action: 'context', p_data: {} });
  const state = organizations.find((row) => row.id === Number(id) && row.admin === true);
  if (!state) throw new Error('Mail settings are outside this administrator session.');
  const scope = settings && !(statSync(settings).mode & 0o077)
    ? resolveWebmailPlatform(JSON.parse(JSON.parse(readFileSync(settings, 'utf8')).LOGIN_ORGANIZATIONS),
      { id: Number(id), mailOrigin, appOrigin })
    : undefined;
  if (settings && !scope) throw new Error('Mail settings do not match the selected platform.');
  if (scope?.newsletterOnly === true) {
    const { units } = await rpc('get_operator_access_v1', { p_organization: Number(id) });
    let allowed = false;
    for (const { id: unitId } of units) {
      if (await rpc('can_open_unit_newsletters', { p_unit: unitId }) === true) { allowed = true; break; }
    }
    if (!allowed) throw new Error('The deployment session cannot open newsletters for this organization.');
  } else if (state.enabled !== true) {
    console.log('Webmail is disabled for this organization.');
    process.exit(3);
  }
} catch (error) {
  console.error(error instanceof SyntaxError ? 'Unable to read protected Mail organization settings.' : error.message);
  process.exit(1);
}
JS
then
  :
else
  status=$?
  if [[ "$status" == 3 ]]; then exit 0; fi
  exit "$status"
fi
unset FESTAPP_WEBMAIL_ADMIN_JWT

python3 automation/ci/release_gate.py
pnpm --dir apps/webmail install --frozen-lockfile
pnpm --dir apps/webmail run build
pnpm --dir apps/webmail run worker:check
if [[ "$MODE" == --deploy ]]; then
  settings_dir="$(mktemp -d)"
  settings="$settings_dir/worker-secrets.json"
  trap 'rm -f "$settings"; rmdir "$settings_dir"' EXIT
  node automation/email-delivery/webmail-palette.mjs "${FESTAPP_WEBMAIL_SECRETS_FILE:-}" "$settings"
  python3 automation/ci/release_gate.py
  pnpm --dir apps/webmail exec wrangler deploy --keep-vars --secrets-file "$settings"
fi
