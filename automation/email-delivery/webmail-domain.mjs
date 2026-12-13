import { execFileSync } from 'node:child_process';
import { resolveMx } from 'node:dns/promises';

const [mode, domain, zoneId] = process.argv.slice(2);
if (!['--check', '--configure-routing'].includes(mode) || !domain ||
    !/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]{2,63}$/.test(domain) ||
    !/^[a-f0-9]{32}$/.test(zoneId ?? '')) {
  console.error('Usage: node automation/email-delivery/webmail-domain.mjs --check|--configure-routing DOMAIN CLOUDFLARE_ZONE_ID');
  process.exit(2);
}
const token = process.env.CLOUDFLARE_API_TOKEN;
const worker = 'festapp-webmail';
if (!token) throw new Error('A zone-scoped Cloudflare API token is required.');

async function cloudflare(path, data) {
  const response = await fetch(`https://api.cloudflare.com/client/v4/zones/${zoneId}${path}`, {
    method: data ? 'PUT' : 'GET', redirect: 'error', signal: AbortSignal.timeout(15000),
    headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' },
    body: data ? JSON.stringify(data) : undefined,
  });
  const payload = await response.json();
  if (!response.ok || !payload.success) throw new Error(`Cloudflare request failed (${response.status}).`);
  return payload.result;
}

const zone = await cloudflare('');
if (zone.name !== domain || zone.status !== 'active') throw new Error('Select the active Cloudflare zone for the exact mail domain.');
const entries = await resolveMx(domain).catch((error) => {
  if (['ENODATA', 'ENOTFOUND'].includes(error.code)) return [];
  throw error;
});
const mxCloudflare = entries.length > 0 && entries.every(({ exchange }) => /(?:^|\.)mx\.cloudflare\.net\.?$/i.test(exchange));
const catchAllPath = '/email/routing/rules/catch_all';
let route = mxCloudflare ? await cloudflare(catchAllPath) : null;
let routingVerified = Boolean(mxCloudflare && route?.enabled && route.actions?.length === 1 &&
  route.actions[0].type === 'worker' && route.actions[0].value?.[0] === worker);

if (mode === '--configure-routing' && !routingVerified) {
  // Google Workspace and other existing MX configurations stay intact.
  if (!mxCloudflare) throw new Error('The active MX still belongs to another provider or Email Routing has not been enabled for this domain.');
  if (route?.enabled) throw new Error('An existing enabled catch-all must be preserved until its destinations are migrated.');
  route = await cloudflare(catchAllPath, { name: 'Festapp Pošta', enabled: true,
    matchers: [{ type: 'all' }], actions: [{ type: 'worker', value: [worker] }] });
  routingVerified = Boolean(route.enabled && route.actions?.length === 1 && route.actions[0].type === 'worker' && route.actions[0].value?.[0] === worker);
  if (!routingVerified) throw new Error('The Worker route was not confirmed.');
}

let sesIdentityVerified = false;
try {
  const aws = (args) => JSON.parse(execFileSync('aws', [...args, '--region', 'eu-central-1', '--output', 'json'], { stdio: ['ignore', 'pipe', 'ignore'], timeout: 15000, encoding: 'utf8' }));
  const account = aws(['sts', 'get-caller-identity']);
  if (account.Account !== '274371802740') throw new Error('Wrong SES account.');
  const identity = aws(['sesv2', 'get-email-identity', '--email-identity', domain]);
  sesIdentityVerified = identity.VerifiedForSendingStatus === true && identity.DkimAttributes?.Status === 'SUCCESS' && identity.DkimAttributes.SigningEnabled === true;
} catch { console.warn('SES identity remains unconfirmed. Verify AWS access and the domain identity.'); }

console.log(JSON.stringify({ domain, routingVerified, sesIdentityVerified, existingMx: entries.map(({ exchange }) => exchange) }));
