import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { join, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright';

const ROOT = new URL('../../apps/webmail/dist/', import.meta.url);
const dist = resolve(fileURLToPath(ROOT));
const user = { id: '2b929d59-785a-40c8-88ae-5ae63084fc1f', aud: 'authenticated', role: 'authenticated', email: '8+tester@example.org' };
const token = ['eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9', Buffer.from(JSON.stringify({ sub: user.id, exp: Math.floor(Date.now() / 1000) + 3600 })).toString('base64url'), 'c2lnbmF0dXJl'].join('.');
const mailbox = (id, name, address) => ({ id, name, address, organization: 8, sendAs: [address], aliases: [], folders: [], labels: [], notify: true, signature: '', manage: true, rules: [], vacation: '' });
const first = mailbox('fb10b929-3fe0-440d-a4b3-e556c6f3e650', 'Registrace', 'registrace@example.org');
const second = mailbox('146bf891-cc32-467b-a6f3-746c9d70e395', 'Přednášky', 'prednasky@example.org');
const memberId = '874f53c6-6040-48bf-bb2c-d830c1863a08';
let assignedUser = { userId: memberId, name: 'Jana Nováková', email: 'jana@example.org', revision: 'v1', mailboxes: [] };
const drafts = new Map();
const uploads = [];
const sends = [];
let unexpectedCredentials = false;

function json(response, value, status = 200) { response.writeHead(status, { 'content-type': 'application/json' }); response.end(JSON.stringify(value)); }
async function body(request) { return Buffer.concat(await Array.fromAsync(request)).toString(); }
const server = createServer(async (request, response) => {
  try {
    const url = new URL(request.url, 'http://127.0.0.1');
    const pathname = url.pathname;
    if (pathname === '/mail-api/config') return json(response, { url: `http://127.0.0.1:${server.address().port}`, anonKey: 'fixture', organizations: [{ id: 8, name: 'Velehrad' }] });
    if (pathname === '/auth/v1/token') {
      unexpectedCredentials = JSON.parse(await body(request)).email !== user.email;
      return json(response, { access_token: token, refresh_token: 'fixture-refresh', token_type: 'bearer', expires_in: 3600, user });
    }
    if (pathname === '/rest/v1/rpc/get_account_assurance_v1') return json(response, 'allowed');
    if (pathname.startsWith('/mail-api/files/') && request.method === 'POST') {
      const contents = Buffer.concat(await Array.fromAsync(request));
      const attachment = { id: '6171b929-3fe0-440d-a4b3-e556c6f3e650', name: url.searchParams.get('name'), size: contents.length, type: 'image/png', cid: 'smoke@festapp.net' };
      uploads.push({ attachment, target: pathname.split('/').at(-1) });
      return json(response, attachment, 201);
    }
    if (pathname === '/rest/v1/rpc/webmail') {
      const { p_action: action, p_data: data } = JSON.parse(await body(request));
      if (action === 'context') return json(response, { organizations: [{ id: 8, name: 'Velehrad', enabled: true, receive: true, admin: true }], mailboxes: [first, second] });
      if (action === 'admin') return json(response, { domains: [], mailboxes: [first, second].map((item) => ({ ...item, members: [] })) });
      if (action === 'organization_users') return json(response, [assignedUser]);
      if (action === 'user_mailboxes') {
        if (data.userId !== memberId || data.organization !== 8 || data.expectedRevision !== assignedUser.revision) return json(response, { error: 'wrong_scope_or_revision' }, 409);
        assignedUser = { ...assignedUser, revision: `${assignedUser.revision}-next`,
          mailboxes: data.grants.map(({ mailboxId, ...grant }) => ({ ...[first, second].find((item) => item.id === mailboxId), ...grant })) };
        return json(response, assignedUser);
      }
      if (action === 'list') return json(response, data.folder === 'drafts' ? [...drafts.values()].filter((item) => item.mailboxId === data.mailboxId && item.folder === 'drafts') : []);
      if (action === 'get') return json(response, drafts.get(data.id));
      if (action === 'save') {
        const existing = drafts.get(data.id);
        if (existing && data.revision !== existing.revision) return json(response, { conflict: true, current: existing });
        const draft = { ...data, revision: data.revision + 1 };
        drafts.set(data.id, draft);
        return json(response, draft);
      }
      if (action === 'send') {
        const draft = drafts.get(data.id);
        if (!draft || draft.mailboxId !== data.mailboxId || draft.revision !== data.revision) return json(response, { error: 'invalid_draft' }, 409);
        sends.push(draft);
        drafts.set(data.id, { ...draft, folder: 'outbox' });
        return json(response, draft);
      }
      return json(response, { error: action }, 400);
    }
    const asset = resolve(dist, '.' + pathname);
    if (asset !== dist && !asset.startsWith(dist + sep)) return json(response, {}, 404);
    const path = pathname === '/' ? join(dist, 'index.html') : asset;
    const ext = path.split('.').at(-1);
    const types = { js: 'text/javascript', css: 'text/css', html: 'text/html', png: 'image/png' };
    const content = await readFile(path).catch(() => undefined);
    if (!content) return json(response, {}, 404);
    response.writeHead(200, { 'content-type': types[ext] || 'application/octet-stream' });
    response.end(content);
  } catch { json(response, { error: 'fixture_error' }, 500); }
});
await new Promise((ready) => server.listen(0, '127.0.0.1', ready));
let browser;
try {
  browser = await chromium.launch({ args: ['--mute-audio'] });
  for (const viewport of [{ width: 1366, height: 900 }, { width: 390, height: 844 }]) {
    assignedUser = { ...assignedUser, mailboxes: [] };
    const page = await browser.newPage({ viewport, colorScheme: 'light', isMobile: viewport.width < 500, hasTouch: viewport.width < 500 });
    const failures = [];
    page.on('pageerror', (error) => failures.push(error.message));
    await page.goto(`http://127.0.0.1:${server.address().port}`);
    await page.getByRole('combobox', { name: 'Jazyk', exact: true }).selectOption('en');
    await page.getByRole('heading', { name: 'Sign in', exact: true }).waitFor();
    assert.equal(await page.locator('html').getAttribute('lang'), 'en');
    await page.reload();
    await page.getByRole('heading', { name: 'Sign in', exact: true }).waitFor();
    await page.getByRole('combobox', { name: 'Language', exact: true }).selectOption('cs');
    await page.getByRole('heading', { name: 'Přihlášení', exact: true }).waitFor();
    await page.getByLabel('E-mail').fill('tester@example.org');
    await page.getByLabel('Heslo').fill('fixture-password');
    await page.getByRole('button', { name: 'Přihlásit se' }).click();
    const switcher = page.getByRole('combobox', { name: 'Schránka', exact: true });
    try { await switcher.selectOption(second.id, { timeout: 8000 }); } catch (reason) {
      throw new Error('Mailbox switcher did not render: ' + (await page.locator('body').innerText()).slice(0, 900) + ' ' + failures.join(', '), { cause: reason });
    }
    if (viewport.width < 500) await page.getByRole('button', { name: 'Složky' }).click();
    await page.getByRole('button', { name: 'Napsat zprávu' }).click();
    assert.equal(await page.getByLabel('Od', { exact: true }).inputValue(), second.address);
    await page.getByLabel('Komu', { exact: true }).fill('recipient@example.org');
    await page.getByLabel('Předmět', { exact: true }).fill('Program na Velehradě');
    await page.getByLabel('Text zprávy').fill('Dobrý den, posílám podklady.');
    await page.locator('input[accept^="image/png"]').setInputFiles({ name: 'detail.png', mimeType: 'image/png', buffer: Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB', 'base64') });
    await page.getByText('detail.png', { exact: true }).waitFor();
    await page.getByText('Uloženo', { exact: true }).waitFor();
    await page.getByRole('button', { name: 'Zavřít' }).click();
    await switcher.selectOption(first.id);
    await switcher.selectOption(second.id);
    if (viewport.width < 500) await page.getByRole('button', { name: 'Složky' }).click();
    await page.getByRole('button', { name: 'Koncepty' }).click();
    await page.getByRole('button', { name: /Program na Velehradě/ }).click();
    assert.equal(await page.getByLabel('Předmět', { exact: true }).inputValue(), 'Program na Velehradě');
    await page.getByRole('button', { name: 'Odeslat', exact: true }).click();
    await page.getByRole('heading', { name: 'Nová zpráva' }).waitFor({ state: 'hidden' });
    assert.equal(sends.at(-1).from, second.address);
    assert.match(sends.at(-1).html, /cid:smoke@festapp.net/);
    assert.equal(uploads.at(-1).target, second.id);
    if (viewport.width < 500) await page.getByRole('button', { name: 'Složky' }).click();
    await page.getByRole('button', { name: 'Správa pošty' }).click();
    const row = page.getByRole('row').filter({ hasText: 'Jana Nováková' });
    await row.getByRole('button', { name: 'Upravit schránky uživatele Jana Nováková' }).click();
    await page.getByRole('group', { name: /Registrace/ }).getByLabel('Číst schránku').check();
    const assigned = page.getByRole('group', { name: /Přednášky/ });
    await assigned.getByLabel('Číst schránku').check();
    await assigned.getByLabel(`Odesílat jako ${second.address}`).check();
    await page.getByRole('button', { name: 'Uložit oprávnění' }).click();
    await row.getByText(second.address, { exact: true }).waitFor();
    assert.deepEqual(assignedUser.mailboxes.map((item) => item.id), [first.id, second.id]);
    assert.deepEqual(assignedUser.mailboxes[1].sendAs, [second.address]);
    assert.deepEqual(failures, []);
    await page.close();
  }
  assert.equal(unexpectedCredentials, false);
  console.log('Expo webmail: desktop and mobile mailbox switching, draft recovery, sending, organization grants and persisted Czech/English locale passed.');
} finally {
  await browser?.close();
  await new Promise((done) => server.close(done));
}
