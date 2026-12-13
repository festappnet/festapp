import { execFileSync } from 'node:child_process';
import { resolveMx } from 'node:dns/promises';

const worker = 'festapp-webmail';
const domainPattern = /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]{2,63}$/;
const zoneIdPattern = /^[a-f0-9]{32}$/;

async function mxFor(domain, resolve = resolveMx) {
  return resolve(domain).catch((error) => {
    if (['ENODATA', 'ENOTFOUND'].includes(error.code)) return [];
    throw error;
  });
}

function isCloudflareMx(entries) {
  return entries.length > 0 &&
    entries.every(({ exchange }) => /(?:^|\.)mx\.cloudflare\.net\.?$/i.test(exchange));
}

function routesToWebmail(rule) {
  return rule?.actions?.length === 1 && rule.actions[0].type === 'worker' &&
    rule.actions[0].value?.length === 1 && rule.actions[0].value[0] === worker;
}

function isLiteralPilot(rule, address, ruleId) {
  return rule?.id === ruleId && routesToWebmail(rule) && rule.matchers?.length === 1 &&
    rule.matchers[0].type === 'literal' && rule.matchers[0].field === 'to' &&
    rule.matchers[0].value === address;
}

export async function checkAddressRoute({ address, domain, ruleId, enable }, cloudflare, resolve = resolveMx) {
  const recipientDomain = address?.split('@')[1];
  if (!/^[a-z0-9._%+-]{1,64}@[a-z0-9.-]+$/.test(address) || !domainPattern.test(recipientDomain ?? '') ||
      (recipientDomain !== domain && !recipientDomain.endsWith('.' + domain)) || !zoneIdPattern.test(ruleId ?? '')) {
    throw new Error('Provide an exact recipient in the selected zone and its staged rule ID.');
  }

  const path = `/email/routing/rules/${ruleId}`;
  const [settings, initialRule, entries] = await Promise.all([
    cloudflare('/email/routing'), cloudflare(path), mxFor(recipientDomain, resolve),
  ]);
  let rule = initialRule;
  if (!isLiteralPilot(rule, address, ruleId)) throw new Error('The saved rule does not match this recipient and Worker.');

  const recipientSettings = recipientDomain === domain
    ? settings
    : settings.subdomains?.find((subdomain) => subdomain.name === recipientDomain);
  const routingEnabled = settings.enabled === true && recipientSettings?.enabled === true;
  const smtpConfigured = routingEnabled && ['ready', 'unlocked'].includes(recipientSettings.status) && isCloudflareMx(entries);
  if (enable && !smtpConfigured) throw new Error('The recipient domain requires ready Cloudflare Email Routing and Cloudflare-only MX.');
  if (enable && rule.enabled !== true) {
    if (rule.source === 'wrangler') throw new Error('Enable this Wrangler-managed rule through its owning configuration.');
    await cloudflare(path, { name: rule.name, matchers: rule.matchers, actions: rule.actions,
      priority: rule.priority, enabled: true });
    rule = await cloudflare(path);
    if (!isLiteralPilot(rule, address, ruleId) || rule.enabled !== true) {
      throw new Error('Cloudflare did not confirm the enabled literal Worker rule.');
    }
  }
  return { domain, address, ruleId, routingEnabled,
    ruleEnabled: rule.enabled === true, routingVerified: smtpConfigured && rule.enabled === true,
    existingMx: entries.map(({ exchange }) => exchange) };
}

async function main() {
  const [mode, domain, zoneId, address, ruleId, extra] = process.argv.slice(2);
  const addressMode = ['--check-address', '--enable-address'].includes(mode);
  if ((!addressMode && !['--check', '--configure-routing'].includes(mode)) || !domainPattern.test(domain ?? '') ||
      !zoneIdPattern.test(zoneId ?? '') || (addressMode ? (!address || !ruleId || extra !== undefined) : address !== undefined)) {
    console.error('Usage: node automation/email-delivery/webmail-domain.mjs --check|--configure-routing DOMAIN CLOUDFLARE_ZONE_ID');
    console.error('       node automation/email-delivery/webmail-domain.mjs --check-address|--enable-address DOMAIN CLOUDFLARE_ZONE_ID ADDRESS ROUTING_RULE_ID');
    process.exitCode = 2;
    return;
  }
  const token = process.env.CLOUDFLARE_API_TOKEN;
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
  if (addressMode) {
    console.log(JSON.stringify(await checkAddressRoute({ domain, address, ruleId, enable: mode === '--enable-address' }, cloudflare)));
    return;
  }
  const entries = await mxFor(domain);
  const mxCloudflare = isCloudflareMx(entries);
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
}

if (import.meta.main) await main();
