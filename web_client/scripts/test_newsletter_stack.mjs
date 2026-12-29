import assert from 'node:assert/strict';
import { randomBytes, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { readFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';
import pg from 'pg';
import { chromium } from 'playwright';
import { assertLocalDatabaseUrl } from '../tests/database/disposable_database.js';
import { assertNewsletterWorkspace, startNewsletterServices } from '../tests/newsletter/local-services.mjs';
import { campaignSink } from '../../automation/email-delivery/campaign-rehearsal.mjs';

const databaseUrl = process.env.DATABASE_URL;
assertLocalDatabaseUrl(databaseUrl);
const db = new pg.Client({ connectionString: databaseUrl });
const dist = fileURLToPath(new URL('../../apps/webmail/dist', import.meta.url));
const html = await readFile(resolve(dist, 'index.html'));
const assetHeaders = await readFile(resolve(dist, '_headers'), 'utf8');
const policy = assetHeaders.match(/^\s*Content-Security-Policy:[ 	]*(.+)$/mi)?.[1];
assert.ok(policy, 'the built Mail app must provide its production content security policy');
const photos = new Map();
const recipients = ['alena@example.invalid', 'barbora@example.invalid', 'cyril@example.invalid'];

const types = { js: 'text/javascript', css: 'text/css', jpg: 'image/jpeg', png: 'image/png', svg: 'image/svg+xml' };
let origin;
let backend;
let organization;
let browser;
let stage = 'starting local services';
const server = createServer(async (req, res) => {
  try {
    const path = new URL(req.url, origin).pathname;
    if (path === '/mail-api/config') {
      res.setHeader('content-type', 'application/json');
      return res.end(JSON.stringify({ url: origin, anonKey: backend.anonKey, organizations: [{
        id: organization, name: 'Klub absolventů', mailOrigin: origin, newsletterOnly: true,
      }] }));
    }
    const proxy = [
      ['/auth/v1', backend?.auth], ['/rest/v1', backend?.rest], ['/functions/v1', backend?.edge],
    ].find(([prefix]) => path.startsWith(prefix + '/'));
    if (proxy) {
      const [prefix, target] = proxy;
      const headers = { ...req.headers };
      delete headers.host;
      delete headers.connection;
      delete headers['content-length'];
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      const response = await fetch(target + req.url.slice(prefix.length), {
        method: req.method, headers, redirect: 'manual', signal: AbortSignal.timeout(15_000),
        body: ['GET', 'HEAD'].includes(req.method) ? undefined : Buffer.concat(chunks),
      });
      const result = Object.fromEntries(response.headers);
      for (const header of ['content-length', 'content-encoding', 'transfer-encoding', 'connection']) delete result[header];
      res.writeHead(response.status, result);
      return res.end(Buffer.from(await response.arrayBuffer()));
    }
    if (path === '/') {
      res.setHeader('content-type', 'text/html');
      res.setHeader('content-security-policy', policy);
      return res.end(html);
    }
    const asset = resolve(dist, '.' + path);
    if (!asset.startsWith(dist + sep)) return res.writeHead(404).end();
    const data = await readFile(asset).catch(() => undefined);
    if (!data) return res.writeHead(404).end();
    res.setHeader('content-type', types[asset.split('.').at(-1)] ?? 'application/octet-stream');
    return res.end(data);
  } catch {
    return res.writeHead(502).end();
  }
});

async function sqlValue(sql, params = []) {
  return (await db.query(sql, params)).rows[0].value;
}

async function post(path, body, bearer = backend.serviceKey) {
  return fetch(origin + path, { method: 'POST', headers: {
    authorization: 'Bearer ' + bearer, apikey: backend.anonKey, 'content-type': 'application/json',
  }, body: JSON.stringify(body), signal: AbortSignal.timeout(15_000) });
}

async function rpc(name, args = {}, bearer) {
  const response = await post('/rest/v1/rpc/' + name, args, bearer);
  assert.ok(response.ok, name + ': HTTP ' + response.status + ' ' + (response.ok ? '' : (await response.json()).code));
  return response.status === 204 ? undefined : response.json();
}

async function createUser(org, email) {
  const password = randomBytes(24).toString('base64url');
  const response = await post('/auth/v1/admin/users', { email: org + '+' + email, password, email_confirm: true });
  assert.equal(response.status, 200);
  const { id } = await response.json();
  await db.query(`INSERT INTO public.user_info(id,organization,email_readonly) VALUES($1,$2,$3)
    ON CONFLICT(id) DO UPDATE SET organization=excluded.organization,email_readonly=excluded.email_readonly`, [id, org, email]);
  return { id, email, password };
}

async function openAs(user, url = origin) {
  const context = await browser.newContext({ colorScheme: 'light', locale: 'cs-CZ' });
  await context.route('**/*', async (route) => {
    const request = route.request();
    const target = request.url();
    if (target.startsWith(origin + '/')) return route.continue();
    if (target === 'https://image-api.festapp.net/upload' && request.method() === 'OPTIONS') {
      return route.fulfill({ status: 204, headers: { 'Access-Control-Allow-Origin': origin,
        'Access-Control-Allow-Methods': 'POST', 'Access-Control-Allow-Headers': 'authorization' } });
    }
    if (target === 'https://image-api.festapp.net/upload' && request.method() === 'POST') {
      const headers = await request.allHeaders();
      const bearer = headers.authorization?.replace(/^Bearer /, '');
      const input = new Request(target, { method: 'POST', headers, body: request.postDataBuffer() });
      const data = await input.formData();
      const unitId = Number(data.get('unitId'));
      const uploadProject = data.get('projectId');
      const file = data.get('file');
      assert.ok(bearer && file instanceof File);
      assert.equal(uploadProject, 'a');
      assert.equal(await rpc('get_image_project_access_v1', { p_project: uploadProject, p_occasion: null, p_unit: unitId }, bearer), true);
      const photo = 'https://a.img.festapp.net/images/newsletter-e2e/' + randomUUID() + '.jpg';
      await rpc('add_image_record', { p_link: photo, p_occasion_id: null, p_unit_id: unitId }, bearer);
      photos.set(photo, Buffer.from(await file.arrayBuffer()));
      return route.fulfill({ json: { url: photo }, headers: { 'Access-Control-Allow-Origin': origin } });
    }
    if (photos.has(target)) return route.fulfill({ body: photos.get(target), contentType: 'image/jpeg' });
    return route.abort();
  });
  const page = await context.newPage();
  page.setDefaultTimeout(10_000);
  await page.goto(url);
  const login = page.getByRole('dialog', { name: 'Přihlášení' });
  await login.getByLabel('E-mail').fill(user.email);
  await login.getByLabel('Heslo').fill(user.password);
  const token = page.waitForResponse(response => response.url().includes('/auth/v1/token?grant_type=password'));
  await login.getByRole('button', { name: 'Přihlásit se' }).click();
  const response = await token;
  assert.equal(response.status(), 200);
  await login.waitFor({ state: 'detached' });
  return { page, context, accessToken: (await response.json()).access_token };
}

async function seed() {
  const org = await sqlValue("INSERT INTO public.organizations(title,data) VALUES('Klub absolventů','{\"DEFAULT_LANGUAGE\":\"cs\"}') RETURNING id::int value");
  const otherOrg = await sqlValue("INSERT INTO public.organizations(title) VALUES('Jiný pořadatel') RETURNING id::int value");
  const unit = await sqlValue("INSERT INTO public.units(title,organization) VALUES('Klub absolventů',$1) RETURNING id::int value", [org]);
  const unitOther = await sqlValue("INSERT INTO public.units(title,organization) VALUES('Jiný pořadatel',$1) RETURNING id::int value", [otherOrg]);
  await db.query("INSERT INTO public.image_project_imports(organization,project) VALUES($1,'a')", [org]);
  for (const [id, unitId] of [[org, unit], [otherOrg, unitOther]]) {
    await db.query(`INSERT INTO public.unit_legal_profiles(unit_id,revision,status,contact_email,reviewed_organization_id,reviewed_at)
      VALUES($1,1,'verified','organizer@example.invalid',$2,now())`, [unitId, id]);
    await db.query(`INSERT INTO public.newsletter_delivery_activation(organization,default_from,max_recipients,max_daily,mail_workspace_only)
      VALUES($1,'sender@example.invalid',10,1,true)`, [id]);
  }
  const manager = await createUser(org, 'spravce@example.invalid');
  const reader = await createUser(org, 'ctenar@example.invalid');
  const outsider = await createUser(otherOrg, 'cizi@example.invalid');
  await db.query('INSERT INTO public.unit_users(unit,"user",is_manager,is_editor) VALUES($1,$2,true,true),($1,$3,false,true),($4,$5,true,true)',
    [unit, manager.id, reader.id, unitOther, outsider.id]);
  return { org, unit, unitOther, manager, reader, outsider };
}

async function deliver(remaining, type) {
  await db.query('UPDATE public.email_capacity SET next_send_at=now()');
  const row = await rpc('claim_email');
  assert.equal(row.message_kind, 'newsletter');
  const recipient = row.recipient;
  assert.ok(remaining.delete(recipient), 'unexpected or repeated recipient');
  const context = await rpc('get_newsletter_render_context', { p_message: row.message_id, p_token: row.lease_token });
  const snapshot = campaignSink({ action: 'prepare', row, context });
  await rpc('prepare_email', { p_message: row.message_id, p_token: row.lease_token,
    p_prepared: snapshot.prepared, p_post_action: snapshot.postAction });
  const attempt = { p_attempt: row.attempt_id, p_token: row.lease_token };
  const spacing = await sqlValue(`SELECT greatest(0,ceil(extract(epoch FROM
    (max(a.began_at)+interval '1 second'-clock_timestamp()))*1000))::int value
    FROM public.email_attempts a JOIN public.email_messages m USING(message_id) WHERE m.message_kind='newsletter'`);
  if (spacing > 0) await delay(spacing);
  const begin = await rpc('begin_email_send', attempt);
  assert.equal(begin.disposition, 'send');
  const { captured, providerId } = campaignSink({ action: 'send', prepared: begin.message.prepared });
  assert.deepEqual(captured.Destination.ToAddresses, [recipient]);
  assert.ok(captured.Content.Simple.Body.Html.Data.includes([...photos.keys()][0]));
  assert.match(captured.Content.Simple.Body.Text.Data, /Jak vzniká město/);
  const unsubscribe = captured.Content.Simple.Headers.find(header => header.Name === 'List-Unsubscribe');
  assert.ok(unsubscribe);
  await rpc('finish_email_attempt', { ...attempt, p_outcome: 'accepted', p_provider_id: providerId });
  const feedback = { key: randomUUID(), provider_id: providerId, attempt_id: row.attempt_id, recipient, type,
    hard_bounce: type === 'bounce', time: new Date().toISOString() };
  await rpc('record_email_events', { p_events: [feedback, feedback] });
  await rpc('reconcile_email_events');
  const token = new URL(unsubscribe.Value.slice(1, -1)).searchParams.get('token');
  assert.match(token, /^[a-f0-9]{64}$/);
  return { recipient, token };
}

async function releaseNextBatch(campaignId, exhaustedCampaignId = campaignId) {
  await db.query("UPDATE public.newsletter_runs SET expires_at=now()-interval '25 hours' WHERE campaign_id=$1", [exhaustedCampaignId]);
  await db.query("UPDATE public.newsletter_campaigns SET next_batch_at='-infinity' WHERE id=$1", [campaignId]);
  await rpc('recover_scheduled_emails');
}

await db.connect();
try {
  await assertNewsletterWorkspace(db, databaseUrl);
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  origin = 'http://127.0.0.1:' + server.address().port;
  backend = await startNewsletterServices(db, databaseUrl, origin);

  stage = 'seeding organizers and real Auth users';
  const { org, unit, unitOther, manager, reader, outsider } = await seed();
  organization = org;
  browser = await chromium.launch({ args: ['--mute-audio'] });

  stage = 'checking organizer and Edge authorization';
  const read = await openAs(reader, origin + '/?view=newsletters&organization=' + org + '&unit=' + unit);
  await read.page.getByText('V této organizaci nemáte přístup k newsletterovým kampaním.').waitFor();
  const list = (accessToken, unitId) => post('/functions/v1/newsletter', { action: 'list', unitId, workspace: 'mail' }, accessToken);
  assert.equal((await list(read.accessToken, unit)).status, 403);
  await read.context.close();
  organization = (await db.query('SELECT organization::int value FROM public.units WHERE id=$1', [unitOther])).rows[0].value;
  const foreign = await openAs(outsider);
  await foreign.page.getByRole('heading', { name: 'Historie rozesílek' }).waitFor();
  await foreign.page.goto(origin + '/?view=newsletters&organization=' + org + '&unit=' + unit);
  await foreign.page.getByText('V této organizaci nemáte přístup k newsletterovým kampaním.').waitFor();
  assert.equal((await list(foreign.accessToken, unit)).status, 403);
  const foreignToken = foreign.accessToken;
  await foreign.context.close();
  organization = org;
  const { page, accessToken } = await openAs(manager);
  const button = name => page.getByRole('button', { name, exact: true });
  await page.getByRole('heading', { name: 'Historie rozesílek' }).waitFor();
  await page.getByLabel('Účet', { exact: true }).click();
  const account = page.locator('.account-panel');
  await account.getByText(manager.email, { exact: true }).waitFor();
  assert.equal(await account.getByRole('link', { name: 'Otevřít Poštu' }).count(), 0);
  await page.keyboard.press('Escape');

  stage = 'importing consented subscribers through Mail';
  await button('Odběratelé').click();
  await button('Přidat odběratele').click();
  const importForm = page.locator('form').filter({ has: page.getByLabel('Načíst CSV nebo TSV') });
  const csv = ['email,first_name,last_name,consented_at,consent_source',
    ...recipients.map((email, index) => [email, ['Alena', 'Barbora', 'Cyril'][index], 'Novák', '2025-01-01', 'Klub absolventů'].join(','))].join('\n');
  await importForm.getByLabel('Načíst CSV nebo TSV').setInputFiles({
    name: 'odberatele.csv', mimeType: 'text/csv', buffer: Buffer.from(csv),
  });
  await importForm.getByRole('checkbox').check();
  await importForm.getByRole('button', { name: 'Přidat odběratele' }).click();
  await button(recipients[2]).waitFor();

  stage = 'authoring, uploading, saving and reloading the draft';
  await button('Nový newsletter').click();
  await button('Pozvánka na přednášku').click();
  const editor = page.getByRole('textbox', { name: 'Text zprávy', exact: true });
  const frame = page.locator('.newsletter-preview iframe').contentFrame();
  await editor.getByRole('heading', { name: 'Jak vzniká město' }).waitFor();
  const alt = 'Abstraktní kompozice v terakotové a krémové';
  const inlinePhoto = editor.getByRole('img', { name: alt });
  const previewPhoto = frame.getByRole('img', { name: alt });
  await inlinePhoto.evaluate(image => image.decode());
  await previewPhoto.evaluate(image => image.decode());
  assert.equal(photos.size, 1);
  await page.locator('.newsletter-delivery-settings summary').click();
  await page.getByRole('checkbox', { name: /Externí odběratelé/ }).check();
  await page.getByLabel('Předmět', { exact: true }).fill('Letní zprávy klubu');
  const saving = page.waitForResponse(response => response.url().endsWith('/newsletter') &&
    response.request().postDataJSON().action === 'save');
  await button('Uložit koncept').click();
  const savedResponse = await saving;
  assert.ok(savedResponse.ok(), 'save HTTP ' + savedResponse.status());
  const saved = await savedResponse.json();
  await page.waitForURL(url => !url.hash.includes('new=1'));
  await page.reload();
  await page.getByLabel('Předmět', { exact: true }).waitFor();
  assert.equal(await page.getByLabel('Předmět', { exact: true }).inputValue(), 'Letní zprávy klubu');
  await inlinePhoto.evaluate(image => image.decode());
  await previewPhoto.evaluate(image => image.decode());

  stage = 'approving two recipients for a one-message daily quota';
  await db.query(`UPDATE public.email_capacity SET paused=false,worker_url=NULL,quota_at=now(),max_rate=10,daily_quota=1000,
    provider_sent_24h=0,shared_account=false,next_send_at=now(),circuit_until=NULL,probe_until=NULL,provider_outage_streak=0`);
  await button('Zkontrolovat příjemce').click();
  await page.getByText('Příjemci nad okamžitou kapacitu zůstanou ve frontě.', { exact: false }).waitFor();
  await page.getByRole('checkbox', { name: new RegExp(recipients[2]) }).uncheck();
  await button('Odeslat').click();
  const confirmation = page.waitForResponse(response => response.url().endsWith('/newsletter') &&
    response.request().postDataJSON().action === 'confirm');
  await button('Potvrdit odeslání').click();
  const confirmed = await confirmation;
  assert.ok(confirmed.ok(), 'confirm HTTP ' + confirmed.status());
  const approval = confirmed.request().postDataJSON();
  const replay = await post('/functions/v1/newsletter', approval, accessToken);
  assert.equal(replay.status, 200);
  assert.equal((await replay.json()).counts.waiting, 1);
  assert.equal(await sqlValue('SELECT count(*)::int value FROM public.newsletter_recipients WHERE campaign_id=$1', [saved.id]), 2);
  assert.equal(await sqlValue('SELECT count(*)::int value FROM public.newsletter_recipients WHERE campaign_id=$1 AND message_id IS NOT NULL', [saved.id]), 1);

  stage = 'advancing the real queue and displaying results';
  const remaining = new Set(recipients.slice(0, 2));
  const delivered = await deliver(remaining, 'delivery');
  await releaseNextBatch(saved.id);
  const bounced = await deliver(remaining, 'bounce');
  assert.equal(remaining.size, 0);
  assert.equal(await rpc('claim_email'), null);
  const denied = await post('/functions/v1/newsletter', { action: 'deliveryPage', workspace: 'mail', unitId: unit, campaignId: saved.id }, foreignToken);
  assert.equal(denied.status, 403);
  await button('Historie rozesílek').click();
  await page.getByRole('table', { name: 'Historie rozesílek' }).getByRole('button', { name: 'Letní zprávy klubu' }).click();
  const report = page.getByRole('table', { name: 'Přehled doručení' });
  await report.getByRole('row').filter({ hasText: delivered.recipient }).getByText('Doručeno', { exact: true }).waitFor();
  await page.getByRole('combobox', { name: 'Stav doručení' }).click();
  await page.getByRole('listbox', { name: 'Stav doručení' }).getByRole('option', { name: 'Nedoručeno', exact: true }).click();
  await report.getByRole('row').filter({ hasText: bounced.recipient }).waitFor();
  assert.equal(await report.getByRole('button', { name: recipients[2] }).count(), 0);
  await report.getByRole('button', { name: bounced.recipient }).click();
  const detail = page.getByRole('dialog', { name: bounced.recipient });
  await detail.getByRole('heading', { name: 'Pokusy o odeslání' }).waitFor();
  await page.keyboard.press('Escape');
  await detail.waitFor({ state: 'detached' });

  stage = 'withdrawing consent from a deferred campaign and stopping its remaining send';
  await button('Nový newsletter').click();
  await button('Přehled akcí').click();
  await editor.getByRole('heading', { name: 'Co nás čeká' }).waitFor();
  await page.locator('.newsletter-delivery-settings summary').click();
  await page.getByRole('checkbox', { name: /Externí odběratelé/ }).check();
  await page.getByLabel('Předmět', { exact: true }).fill('Příští setkání');
  await button('Zkontrolovat příjemce').click();
  await page.getByRole('checkbox', { name: new RegExp(recipients[2]) }).waitFor();
  const bouncedChoice = page.getByRole('checkbox', { name: new RegExp(bounced.recipient) });
  if (await bouncedChoice.isVisible()) await bouncedChoice.uncheck();
  await page.getByRole('checkbox', { name: new RegExp(delivered.recipient) }).waitFor();
  await button('Odeslat').click();
  const nextConfirmation = page.waitForResponse(response => response.url().endsWith('/newsletter') &&
    response.request().postDataJSON().action === 'confirm');
  await button('Potvrdit odeslání').click();
  const nextResponse = await nextConfirmation;
  assert.equal(nextResponse.status(), 200);
  const deferred = await nextResponse.json();
  assert.equal(deferred.counts.waiting, 2);
  const withdrawalResult = await fetch(origin + '/functions/v1/newsletter-unsubscribe?token=' + delivered.token, {
    method: 'POST', headers: { 'content-type': 'application/x-www-form-urlencoded' }, body: 'List-Unsubscribe=One-Click',
  });
  assert.equal(withdrawalResult.status, 200);
  // Admit both candidates in the next window regardless of recipient UUID order.
  await db.query('UPDATE public.newsletter_delivery_activation SET max_daily=2 WHERE organization=$1', [org]);
  await releaseNextBatch(deferred.id, saved.id);
  assert.equal(await sqlValue('SELECT count(*)::int value FROM public.newsletter_recipients WHERE campaign_id=$1 AND skipped_at IS NOT NULL',
    [deferred.id]), 1);
  assert.equal(await sqlValue('SELECT count(*)::int value FROM public.newsletter_recipients WHERE campaign_id=$1 AND message_id IS NOT NULL',
    [deferred.id]), 1);
  await button('Zastavit kampaň').click();
  await page.getByRole('dialog', { name: 'Zastavit kampaň?' }).getByRole('button', { name: 'Zastavit kampaň' }).click();
  await page.getByText('Zastaveno', { exact: true }).waitFor();
  await rpc('recover_scheduled_emails');
  assert.deepEqual(await rpc('claim_email'), { skipped: true });
  assert.equal(await rpc('claim_email'), null);
  const stopped = await sqlValue(`SELECT m.workflow_state value FROM public.newsletter_recipients r
    JOIN public.email_messages m USING(message_id) WHERE r.campaign_id=$1`, [deferred.id]);
  assert.equal(stopped, 'cancelled');
  await button('Odběratelé').click();
  await button(recipients[2]).waitFor();
  assert.equal(await button(delivered.recipient).count(), 0);
  console.log('PASS Newsletter browser → Auth/REST/Edge → queue/renderer → delivery, bounce, one-click withdrawal and stop');
} catch (error) {
  console.error('Newsletter stack failed during ' + stage);
  throw error;
} finally {
  try {
    await browser?.close();
  } finally {
    try {
      await new Promise(resolve => server.close(resolve));
      await backend?.stop();
    } finally {
      await db.end();
    }
  }
}
