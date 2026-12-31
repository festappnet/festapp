import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { createHash } from 'node:crypto';
import { mkdir, readFile } from 'node:fs/promises';
import { join, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright';

async function pickOption(combobox, name) {
  await combobox.click();
  await combobox.locator('..').getByRole('option', { name, exact: true }).click();
}

const scenario = process.argv[2] ?? 'all';
if (!['all', 'desktop-and-origins', 'mobile', 'aliases'].includes(scenario) || process.argv.length > 3) {
  throw new Error('Expected webmail browser scenario: all, desktop-and-origins, mobile, or aliases');
}
const desktopViewport = { width: 1366, height: 900 };
const mobileViewport = { width: 390, height: 844 };
const viewports = ['all', 'aliases'].includes(scenario)
  ? [desktopViewport, mobileViewport]
  : [scenario === 'mobile' ? mobileViewport : desktopViewport];

const ROOT = new URL('../../apps/webmail/dist/', import.meta.url);
const dist = resolve(fileURLToPath(ROOT));
const user = { id: '2b929d59-785a-40c8-88ae-5ae63084fc1f', aud: 'authenticated', role: 'authenticated', email: '8+tester@example.org' };
const sessionId = crypto.randomUUID();
const makeToken = (aal, id = sessionId) => ['eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9', Buffer.from(JSON.stringify({ sub: user.id, session_id: id, aal, exp: Math.floor(Date.now() / 1000) + 3600 })).toString('base64url'), 'c2lnbmF0dXJl'].join('.');
const token = makeToken('aal1');
const verifiedToken = makeToken('aal2');
const factor = { id: crypto.randomUUID(), factor_type: 'totp', status: 'verified' };
const challengeId = crypto.randomUUID();
const writes = [];
const mailbox = (id, name, address) => ({ id, name, address, organization: 8, extendedPreview: false, unreadDigest: true, sendAs: [address], aliases: [], folders: [], labels: [], notify: true, signature: '', manage: true, rules: [], vacation: '', absence: null });
const first = mailbox('fb10b929-3fe0-440d-a4b3-e556c6f3e650', 'Registrace', 'registrace@example.org');
const second = { ...mailbox('146bf891-cc32-467b-a6f3-746c9d70e395', 'Přednášky', 'prednasky@example.org'), labels: ['Program'] };
const otherOrganization = { id: 3, name: 'Festival', enabled: true, receive: true, admin: true };
const otherMailbox = { ...mailbox('68a7a5fe-e07d-4c97-a351-e833a7b68220', 'Pořadatelé', 'poradatele@example.org'), organization: otherOrganization.id };
const memberId = '874f53c6-6040-48bf-bb2c-d830c1863a08';
let assignedUser = { userId: memberId, name: 'Jana Nováková', email: 'jana@example.org', revision: 'v1', mailboxes: [] };
const ownUser = { userId: user.id, name: 'Petr Dvořák', email: 'petr@example.org', revision: 'self-1', mailboxes: [] };
function makePdf() {
  const contents = (text) => {
    const body = [
      '1 0 0 1 0 320 cm',
      '0.91 0.96 0.96 rg 0 118 360 62 re f',
      '0.12 0.32 0.36 rg',
      `BT /F1 22 Tf 24 141 Td (${text}) Tj ET`,
      '0.24 0.33 0.37 rg',
      'BT /F1 12 Tf 24 95 Td (9:00  Registrace) Tj 0 -19 Td (10:00  Zahajeni programu) Tj 0 -19 Td (12:00  Prestavka) Tj ET',
    ].join('\n') + '\n';
    return `<< /Length ${body.length} >>\nstream\n${body}endstream`;
  };
  const page = (stream) => `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 360 500] /Resources << /Font << /F1 7 0 R >> >> /Contents ${stream} 0 R >>`;
  const objects = ['<< /Type /Catalog /Pages 2 0 R >>', '<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>',
    page(4), contents('Program a registrace'), page(6), contents('Program pro hosty'), '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>'];
  let document = '%PDF-1.4\n';
  const offsets = objects.map((object, index) => {
    const offset = document.length;
    document += `${index + 1} 0 obj\n${object}\nendobj\n`;
    return offset;
  });
  return Buffer.from(`${document}xref\n0 8\n0000000000 65535 f \n${offsets.map((offset) => String(offset).padStart(10, '0') + ' 00000 n \n').join('')}trailer\n<< /Size 8 /Root 1 0 R >>\nstartxref\n${document.length}\n%%EOF\n`);
}
const previewFiles = [
  { id: '8171b929-3fe0-440d-a4b3-e556c6f3e650', name: 'program.pdf', bytes: makePdf() },
  { id: '8171b929-3fe0-440d-a4b3-e556c6f3e651', name: 'poznámka.txt', bytes: Buffer.from('Registrace začíná v devět.\n<script>window.fixturePreviewScript = true</script>') },
  { id: '8171b929-3fe0-440d-a4b3-e556c6f3e652', name: 'pozvánka.html', bytes: Buffer.from('<script>window.fixturePreviewScript = true</script>') },
  { id: '8171b929-3fe0-440d-a4b3-e556c6f3e653', name: 'plánek sálu.jpg', bytes: await readFile(new URL('../../web/organizers-media/layout-scout.jpg', import.meta.url)) },
];
const incoming = { id: '9171b929-3fe0-440d-a4b3-e556c6f3e650', mailboxId: second.id, threadId: 'aa71b929-3fe0-440d-a4b3-e556c6f3e650', folder: 'inbox', status: 'received', from: 'jana@example.org', fromName: 'Jana z programu', replyTo: ['program@example.org'], to: [second.address], cc: ['koordinace@example.org'], bcc: [], subject: 'Podklady k programu', html: '<p><strong>Důležité informace</strong></p>', text: 'Důležité informace', attachments: previewFiles.map(({ id, name, bytes }) => ({ id, name, size: bytes.length, type: 'application/octet-stream' })), date: '2026-12-13T10:00:00Z', labels: ['Dovezené'], read: true, revision: 1 };
const otherSearchResult = { ...incoming, mailboxId: first.id, threadId: undefined, to: [first.address], cc: [],
  subject: 'Program registrací', fromName: undefined, attachments: [], labels: [], html: '<p>Seznam hostů je připravený.</p>',
  text: 'Seznam hostů je připravený.' };
const liveReply = { ...incoming, id: '9171b929-3fe0-440d-a4b3-e556c6f3e651', subject: 'Doplnění k programu',
  html: '<p>Doplněné informace.</p>', text: 'Doplněné informace.', attachments: [], date: '2026-12-13T10:01:00Z', read: false };
const discardedReply = { ...liveReply, id: '9171b929-3fe8-440d-a4b3-e556c6f3e659',
  from: second.address, fromName: undefined, author: ownUser.name, folder: 'trash',
  status: 'draft', replyToId: incoming.id, subject: 'Zahozený koncept odpovědi' };
let newMail = [];
let pendingSearch;
let pendingFolderReads;
let pendingMessageRead;
let openedMail = incoming;
let loseNextDiscard = false;
let denyNextDiscard = false;
let unavailableDraftRead = '';
let copyBarrier;
let threadBarrier;
let submittedReplies = [];
let readingFixture;
let refuseOlderPage = false;

function readingProjection(data) {
  const members = readingFixture.filter((row) => row.threadId === data.threadId).sort((a, b) => a.date.localeCompare(b.date) || a.id.localeCompare(b.id));
  const withAttachments = members.filter((row) => row.attachments.length);
  if (data.attachmentsOnly) {
    const start = data.cursor ? withAttachments.findIndex((row) => row.id === data.cursor.id) + 1 : 0;
    const rows = withAttachments.slice(start, start + 25)
      .map(({ id, mailboxId, from, fromName, date, attachments }) => ({ id, mailboxId, from, fromName, date, attachments }));
    return { rows, next: start + 25 < withAttachments.length ? { id: rows.at(-1).id, date: rows.at(-1).date } : null };
  }
  const target = data.anchorId ? members.find((row) => row.id === data.anchorId)
    : !data.latest && !data.cursor ? members.filter((row) => !row.read).at(-1) ?? members.at(-1) : null;
  const anchor = target ? members.indexOf(target) : members.findIndex((row) => row.id === data.cursor?.id);
  const end = data.direction === 'newer' ? Math.min(members.length, anchor + 26)
    : data.cursor ? anchor : target ? anchor + 1 : members.length;
  const start = data.direction === 'newer' ? anchor + 1 : Math.max(0, end - 25);
  const cursor = ({ date, id }) => ({ date, id });
  return { rows: members.slice(start, end).map(({ html, text, attachments, ...row }) => ({ ...row, preview: text })),
    hasAttachments: withAttachments.length > 0, total: members.length, targetId: target?.id, latestId: members.at(-1)?.id,
    older: start > 0 ? cursor(members[start]) : null, newer: end < members.length ? cursor(members[end - 1]) : null };
}

function projectReplyStatus(mail) {
  const reply = submittedReplies.find((item) => item.replyToId === mail.id && item.status === 'sent');
  return reply ? { ...mail, replied: true } : mail;
}
let contextMailboxes = [first, second];
let organizationAdmin = true;
let deliveryDetails;
const fixtureAlias = 'hoste@example.org';
let exportFixture;
const exportId = crypto.randomUUID();
let unreadOverride;
function unreadSnapshot() {
  return contextMailboxes.map((box) => ({
    mailboxId: box.id, count: unreadOverride?.[box.id] ?? (box.id === first.id ? 145
      : newMail.filter((item) => !item.read).length + Number(openedMail.folder === 'inbox' && !openedMail.read)),
  }));
}

const drafts = new Map();
async function measureContrast(page, samples) {
  return page.evaluate((samples) => {
    const canvas = document.createElement('canvas');
    canvas.width = canvas.height = 1;
    const context = canvas.getContext('2d');
    const luminance = (color) => {
      context.fillStyle = color;
      context.fillRect(0, 0, 1, 1);
      const linear = Array.from(context.getImageData(0, 0, 1, 1).data).slice(0, 3).map((value) => {
        const channel = value / 255;
        return channel <= .04045 ? channel / 12.92 : ((channel + .055) / 1.055) ** 2.4;
      });
      return linear[0] * .2126 + linear[1] * .7152 + linear[2] * .0722;
    };
    const ratio = (foreground, background) => {
      const [dark, light] = [luminance(foreground), luminance(background)].sort((a, b) => a - b);
      return (light + .05) / (dark + .05);
    };
    return Object.fromEntries(samples.map(([key, text, surface = text, property = 'color']) =>
      [key, ratio(getComputedStyle(document.querySelector(text))[property],
        getComputedStyle(document.querySelector(surface)).backgroundColor)]));
  }, samples);
}

async function assertInboxRow(page) {
  const row = page.locator('.message-row').first();
  await row.waitFor();
  const mobile = page.viewportSize().width < 700;
  const sender = row.locator(mobile ? '.mobile-correspondent > span' : '.message-sender > span');
  assert.equal(await sender.textContent(), 'Jana z programu, Já, Tým programu');
  assert.ok((await sender.getAttribute('title')).includes('<jana@example.org>'));
  const time = row.locator('time:visible');
  assert.equal(await time.getAttribute('datetime'), incoming.date);
  const title = await time.getAttribute('title');
  assert.ok(title.includes(':') && title.length > (await time.innerText()).length);
  assert.equal(await time.getAttribute('aria-label'), title);
  const subject = await row.locator('strong').boundingBox();
  const preview = await row.locator('.message-preview').boundingBox();
  const box = await row.boundingBox();
  if (mobile) {
    assert.ok(subject.y < preview.y && box.height >= 86);
    assert.ok((await row.locator('.message-select').boundingBox()).width >= 44);
    assert.ok((await row.locator('.star').boundingBox()).width >= 44);
    return;
  }
  assert.ok(box.height >= 39 && box.height <= 42, `Desktop row height ${box.height}`);
  assert.ok(Math.abs(subject.y - preview.y) <= 1 && preview.x > subject.x);
  assert.ok((await row.locator('.message-open').boundingBox()).width > box.width * .6);
  assert.ok((await row.locator('.message-sender').boundingBox()).width <= 220);
  assert.ok((await row.locator('.message-date').boundingBox()).width <= 90);
  assert.equal(await row.locator('.message-preview').evaluate((node) => getComputedStyle(node).fontSize), '14px');
  const subjects = ['.message-sender', '.message-preview', '.message-date', '.message-open strong'];
  const initialUnread = await row.evaluate((node) => node.classList.contains('unread'));
  const backgrounds = [];
  try {
    for (const unread of [false, true]) {
      await row.evaluate((node, unread) => node.classList.toggle('unread', unread), unread);
      backgrounds.push(await row.evaluate((node) => getComputedStyle(node).backgroundColor));
      const surface = unread ? '.message-row' : '.panel:has(.message-list)';
      const contrast = await measureContrast(page, subjects.map((selector) => [selector, '.message-row ' + selector, surface]));
      for (const [part, ratio] of Object.entries(contrast)) assert.ok(ratio >= 4.5, `${part} contrast: ${ratio}`);
      assert.equal(await row.locator('strong').evaluate((node) => getComputedStyle(node).fontWeight), unread ? '700' : '400');
    }
    assert.notEqual(backgrounds[0], backgrounds[1]);
  } finally {
    await row.evaluate((node, unread) => node.classList.toggle('unread', unread), initialUnread);
  }
  const selection = row.getByRole('checkbox');
  await selection.check();
  assert.ok(await row.evaluate((node) => node.classList.contains('selected')));
  await selection.uncheck();
  await page.keyboard.press('Tab');
  await page.keyboard.press('Tab');
  assert.ok(await row.locator('.message-open').evaluate((node) => node.matches(':focus-visible') && getComputedStyle(node).outlineStyle !== 'none'));
}

const screenshotDir = process.env.WEBMAIL_SCREENSHOT_DIR;
const guideLogo = process.env.WEBMAIL_GUIDE_LOGO ? await readFile(process.env.WEBMAIL_GUIDE_LOGO) : null;
if (screenshotDir) await mkdir(screenshotDir, { recursive: true });
const uploads = [];
const sends = [];
let rejectNextSend = false;
let unexpectedCredentials = false;
let dedicatedOrigin = false;
const mobileAccess = { mobileIos: true, mobileAndroid: true };
let assuranceOrganization;
let deniedPassword = false;
let requiresMfa = false;
let googleChallenge;
const googleAttempt = crypto.randomUUID();
const googleCode = 'a'.repeat(43);
const googleContinuation = 'b'.repeat(43);
const passkeyCode = 'c'.repeat(43);
const tenantPalette = { primary: '#2c677b', accent: '#e0b73b', tint: '#ba5d3f', focus: '#2a77a0', background: '#e3e2d3' };
const editionCutoff = '2026-08-31T22:00:00Z';
const festappSource = createServer((_request, response) => {
  response.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
  response.end('<!doctype html><meta charset="utf-8"><button data-mail>Pošta</button>');
});

const loopback = (listener) => `http://127.0.0.1:${listener.address().port}`;

async function assertReaderFooter(page, { disabled = false } = {}) {
  const footer = page.locator('.thread-actions');
  await footer.waitFor();
  const geometry = await footer.evaluate((bar) => {
    const bottom = document.querySelector('.compose-dock .tray-item')
      ? document.querySelector('.compose-dock').getBoundingClientRect().top : window.innerHeight;
    const rect = bar.getBoundingClientRect();
    const workspace = document.querySelector('.workspace').getBoundingClientRect();
    const first = bar.querySelector('[data-action="reply"]').getBoundingClientRect();
    const last = bar.querySelector('[data-action="forward"]').getBoundingClientRect();
    return { gap: bottom - rect.bottom, overlap: workspace.bottom - rect.top, visible: workspace.height,
      sameRow: Math.abs(first.top - last.top) <= 1, occupied: (last.right - first.left) / rect.width };
  });
  assert.ok(Math.abs(geometry.gap) <= 1 && geometry.overlap <= 1 && geometry.visible > 0, JSON.stringify(geometry));
  assert.ok(geometry.sameRow, JSON.stringify(geometry));
  if (page.viewportSize().width <= 700) assert.ok(geometry.occupied > .9, 'mobile actions fill the footer');
  if (page.viewportSize().width >= 1200) assert.ok(geometry.occupied < .6, 'desktop actions stay compact');
  for (const name of ['Odpovědět', 'Přeposlat']) {
    const action = footer.getByRole('button', { name, exact: true });
    assert.equal(await action.isDisabled(), disabled);
    assert.ok(await action.locator('span').isVisible());
    assert.ok(await action.evaluate((button) => {
      const rect = button.getBoundingClientRect();
      return rect.width >= 110 && rect.height >= 48 && rect.left >= 0 && rect.right <= window.innerWidth &&
        button.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2));
    }), name);
  }
}

async function assertFullWindow(page, composer) {
  await composer.waitFor();
  const viewport = await page.evaluate(() => ({ x: 0, y: 0, width: window.innerWidth, height: window.innerHeight }));
  assert.deepEqual(await composer.boundingBox(), viewport);
  const form = await composer.locator('.draft-window:not(.minimized) form.composer').boundingBox();
  assert.ok(form && form.x === 0 && form.y === 0 && form.width === viewport.width);
  if (viewport.width <= 700) {
    const actions = await composer.locator('.draft-window:not(.minimized) .compose-footer-row').boundingBox();
    assert.ok(actions && actions.y < 48 && actions.x + actions.width <= viewport.width);
    assert.ok(await composer.evaluate((dialog) => dialog.scrollWidth <= dialog.clientWidth));
  } else {
    const footer = await composer.locator('.draft-window:not(.minimized) .compose-footer').boundingBox();
    assert.ok(footer && footer.y + footer.height === form.height);
  }
  if (!await composer.locator('.draft-window.minimized').count()) assert.equal(form.height, viewport.height);
}


function json(response, value, status = 200) { response.writeHead(status, { 'content-type': 'application/json' }); response.end(JSON.stringify(value)); }
async function body(request) { return Buffer.concat(await Array.fromAsync(request)).toString(); }
const server = createServer(async (request, response) => {
  try {
    const url = new URL(request.url, 'http://127.0.0.1');
    const pathname = url.pathname;
    if (pathname === '/mail-api/image-frame') {
      response.writeHead(200, {
        'content-type': 'text/html',
        'content-security-policy': "default-src 'none'; img-src data: https:; style-src 'unsafe-inline'; sandbox allow-same-origin",
        'referrer-policy': 'no-referrer',
      });
      return response.end('<!doctype html><html><head></head><body></body></html>');
    }
    if (pathname === '/mail-api/brand-logo' && guideLogo) {
      response.writeHead(200, { 'content-type': 'image/svg+xml' });
      return response.end(guideLogo);
    }
    if (pathname === '/mail-api/config') return json(response, { url: loopback(server), anonKey: 'fixture', organizations: [{ id: 8, name: dedicatedOrigin ? 'Absolventský Velehrad' : 'Velehrad', appOrigin: loopback(festappSource), timeZone: 'Europe/Prague', ...(dedicatedOrigin ? { mailOrigin: loopback(server), palette: tenantPalette, brandName: 'AV pošta' } : {}) }] });
    if (pathname === '/mail-api/app-version') return json(response, { version: '0.20.732+1336' });
    if (pathname === '/functions/v1/google-auth-start') {
      if (request.method === 'GET') {
        if (url.searchParams.get('attempt') !== googleAttempt) return json(response, {}, 400);
        response.writeHead(303, { location: `/google-auth?google_attempt=${googleAttempt}&google_code=${googleCode}` });
        return response.end();
      }
      const data = JSON.parse(await body(request));
      if (!dedicatedOrigin || data.organization !== 8 || data.clientId !== `8:web:${loopback(server)}`) return json(response, {}, 403);
      if (data.operation === 'capability') return json(response, { enabled: true });
      googleChallenge = data.challenge;
      return json(response, { attempt: googleAttempt, url: `${loopback(server)}/functions/v1/google-auth-start?attempt=${googleAttempt}` });
    }
    if (pathname === '/functions/v1/google-auth-complete') {
      const data = JSON.parse(await body(request));
      if (data.organization !== 8 || data.clientId !== `8:web:${loopback(server)}` ||
          data.attempt !== googleAttempt || createHash('sha256').update(data.verifier).digest('base64url') !== googleChallenge) {
        return json(response, {}, 403);
      }
      if (data.operation === 'claim' && data.code === googleCode) {
        return json(response, { status: 'needs_account_proof', continuation: googleContinuation, email: 'tester@example.org' });
      }
      if (data.operation === 'prove_existing' && data.continuation === googleContinuation &&
          data.email === 'tester@example.org' && data.password === 'example-password') {
        return json(response, { status: 'authenticated', organization: 8, userId: user.id,
          session: { access_token: token, refresh_token: 'fixture-google-refresh' } });
      }
      return json(response, { error: 'account_proof_failed' }, 400);
    }
    if ((dedicatedOrigin || exportFixture) && pathname === '/auth/v1/festapp/mfa/channel') {
      if (url.searchParams.get('client_id') !== `8:web:${loopback(server)}` ||
          url.searchParams.get('organization') !== '8' ||
          url.searchParams.get('redirect_uri') !== `${loopback(server)}/google-auth`) return json(response, {}, 403);
      return json(response, { methods: { passkey: { offer: true, signIn: true } } });
    }
    if (exportFixture && pathname === '/auth/v1/festapp/passkey/manage/list') {
      assert.ok([token, verifiedToken].includes(request.headers.authorization?.replace('Bearer ', '')));
      exportFixture.listedPasskeys = true;
      return json(response, []);
    }
    if (dedicatedOrigin && pathname === '/auth/v1/festapp/passkey/sign-in/options') {
      const data = JSON.parse(await body(request));
      if (data.organization !== 8 || data.clientId !== `8:web:${loopback(server)}` ||
          data.redirectUri !== `${loopback(server)}/google-auth`) return json(response, {}, 403);
      googleChallenge = data.codeChallenge;
      return json(response, { challenge_id: challengeId, options: { challenge: passkeyCode } });
    }
    if (dedicatedOrigin && pathname === '/auth/v1/festapp/passkey/sign-in/verify') {
      const data = JSON.parse(await body(request));
      if (data.challengeId !== challengeId || data.credential?.id !== 'fixture-key') return json(response, {}, 403);
      return json(response, { callback: `${loopback(server)}/google-auth?passkey_code=${passkeyCode}` });
    }
    if (dedicatedOrigin && pathname === '/auth/v1/festapp/passkey/sign-in/exchange') {
      const data = JSON.parse(await body(request));
      if (data.organization !== 8 || data.clientId !== `8:web:${loopback(server)}` || data.code !== passkeyCode ||
          createHash('sha256').update(data.codeVerifier).digest('base64url') !== googleChallenge) return json(response, {}, 403);
      return json(response, { organization: 8, userId: user.id,
        session: { access_token: token, refresh_token: 'fixture-passkey-refresh' } });
    }
    if (pathname === '/auth/v1/token') {
      const credentials = JSON.parse(await body(request));
      unexpectedCredentials ||= credentials.email !== user.email;
      if (deniedPassword && credentials.password === 'wrong-example-password') {
        return json(response, { code: 'invalid_credentials', message: 'Invalid login credentials' }, 400);
      }
      return json(response, { access_token: token, refresh_token: 'fixture-refresh', token_type: 'bearer', expires_in: 3600, user });
    }
    if (pathname === '/auth/v1/user') {
      if (![token, verifiedToken].some((value) => request.headers.authorization === `Bearer ${value}`)) {
        return json(response, { error: 'invalid' }, 401);
      }
      return json(response, requiresMfa || (exportFixture && !exportFixture.noTotp) ? { ...user, factors: [factor] } : user);
    }
    if ((requiresMfa || exportFixture) && pathname === `/auth/v1/factors/${factor.id}/challenge`) {
      return json(response, { id: challengeId, type: 'totp', expires_at: Math.floor(Date.now() / 1000) + 60 });
    }
    if ((requiresMfa || exportFixture) && pathname === `/auth/v1/factors/${factor.id}/verify`) {
      const { challenge_id, code } = JSON.parse(await body(request));
      if (challenge_id !== challengeId || code !== '123456') return json(response, { message: 'Invalid code' }, 400);
      return json(response, { access_token: verifiedToken, refresh_token: 'fixture-mfa-refresh', token_type: 'bearer', expires_in: 3600, user });
    }
    if (pathname === '/rest/v1/rpc/get_account_assurance_v1') {
      assuranceOrganization = JSON.parse(await body(request)).p_organization;
      return json(response, requiresMfa && request.headers.authorization !== `Bearer ${verifiedToken}` ? 'mfa_required' : 'allowed');
    }
    if (pathname.startsWith('/mail-api/files/') && request.method === 'GET') {
      const attachmentId = pathname.split('/').at(-1);
      if (attachmentId === 'delivery') {
        if (deliveryDetails === undefined) return json(response, {}, 404);
        return json(response, deliveryDetails);
      }
      const upload = uploads.find((item) => item.attachment.id === attachmentId);
      const rawMessage = attachmentId === 'original' && pathname.split('/').at(-2) === incoming.id
        ? Buffer.from('Subject: Podklady k programu\r\n\r\nZkušební původní zpráva.') : undefined;
      const contents = upload?.contents ?? previewFiles.find(({ id }) => id === attachmentId)?.bytes ?? rawMessage;
      if (!contents) return json(response, { error: 'missing_attachment' }, 404);
      response.writeHead(200, { 'content-type': upload?.attachment.type ?? (rawMessage ? 'message/rfc822' : 'application/octet-stream'), 'content-length': String(contents.length) });
      return response.end(contents);
    }
    if (pathname.startsWith('/mail-api/files/') && request.method === 'POST') {
      const contents = Buffer.concat(await Array.fromAsync(request));
      const inline = url.searchParams.get('inline') === '1';
      const id = crypto.randomUUID();
      const attachment = { id, name: url.searchParams.get('name'), size: contents.length, type: inline ? 'image/png' : 'application/pdf', ...(inline ? { cid: `${id}@festapp.net` } : {}) };
      uploads.push({ attachment, contents, target: pathname.split('/').at(-1) });
      return json(response, attachment, 201);
    }
    if (pathname === '/rest/v1/rpc/webmail_export') {
      const { p_action: action, p_data: data } = JSON.parse(await body(request));
      const mailboxId = data.mailboxId ?? exportFixture?.pending?.mailboxId;
      const manager = contextMailboxes.some((item) => item.id === mailboxId && item.manage);
      if (action === 'available') return json(response, manager);
      if (!manager) return json(response, { message: 'webmail_export_denied' }, 403);
      if (action === 'folders') return json(response, ['inbox', 'sent', 'archive', 'spam', 'trash']);
      if (!exportFixture) return json(response, [], action === 'list' ? 200 : 403);
      if (action === 'cancel_proof') return json(response, { ok: true });
      if (action === 'list') return json(response, exportFixture.job ? [exportFixture.job] : []);
      if (action === 'begin_create' || action === 'begin_download') {
        exportFixture.pending = { challenge: crypto.randomUUID(), scope: data.scope ?? exportFixture.job.scope, kind: action, mailboxId };
        return json(response, { ...exportFixture.pending, total: 3, expiresAt: new Date(Date.now() + 300_000).toISOString(),
          accountOrganization: 8, accountId: user.id });
      }
      const pending = exportFixture.pending;
      if (action === 'bind_totp' && data.challenge === pending?.challenge && data.factorChallenge === challengeId) {
        pending.bound = true;
        return json(response, { ok: true });
      }
      if (action === 'verify' && data.challenge === pending?.challenge && pending.bound &&
          request.headers.authorization === `Bearer ${verifiedToken}`) {
        pending.verified = true;
        return json(response, { ok: true });
      }
      if (action === 'create' && pending?.verified && data.challenge === pending.challenge) {
        exportFixture.job = { id: exportId, state: 'queued', total: 3, scope: pending.scope,
          createdAt: new Date().toISOString(), expiresAt: new Date(Date.now() + 86_400_000).toISOString() };
        return json(response, exportFixture.job);
      }
      return json(response, { code: '42501', message: 'webmail_export_proof_required' }, 403);
    }
    if (pathname === '/mail-api/exports/' + exportId) {
      if (!exportFixture?.pending?.verified || exportFixture.pending.kind !== 'begin_download' ||
          request.headers.authorization !== `Bearer ${verifiedToken}` || url.searchParams.get('mailbox') !== second.id)
        return json(response, {}, 403);
      response.writeHead(200, { 'content-type': 'application/zip', 'cache-control': 'no-store' });
      return response.end(Buffer.from('504b0506000000000000000000000000000000000000', 'hex'));
    }
    if (pathname === '/rest/v1/rpc/webmail') {
      const { p_action: action, p_data: data } = JSON.parse(await body(request));
      if (action === 'context') return json(response, { profile: { name: ownUser.name, email: ownUser.email },
        organizations: [{ id: 8, name: 'Velehrad', enabled: true, receive: true, admin: organizationAdmin, digestAgeHours: 48, digestIntervalHours: 24, historyCutoff: editionCutoff, ...mobileAccess }, otherOrganization],
        mailboxes: [...contextMailboxes, otherMailbox].map((item) => item.manage
          ? { ...item, sendAs: [...new Set([...item.sendAs, ...item.aliases])] }
          : item) });
      if (action === 'recipient_suggestions') {
        if (data.mailboxId === first.id) return json(response, []);
        assert.equal(data.mailboxId, second.id);
        const suggestions = [{ name: 'Jana Nováková', email: 'jana@example.org', source: 'participant',
          organizationAdmin: true, units: [{ title: 'Program', role: 'manager' }] },
          { email: 'eva@example.org', source: 'history' }, { email: 'karel@example.org', source: 'history' }];
        const fold = (text) => text.toLowerCase().normalize('NFD').replace(/\p{M}/gu, '');
        return json(response, suggestions.filter((contact) => fold(data.query).split(/\s+/).every(
          (token) => fold(`${contact.name || ''} ${contact.email}`).includes(token),
        )));
      }
      if (['settings', 'configure', 'mailbox', 'alias_add', 'alias_remove'].includes(action)) {
        writes.push({ action, data });
        if (action === 'alias_add' || action === 'alias_remove') {
          contextMailboxes = contextMailboxes.map((item) => item.id === data.mailboxId ? {
            ...item, aliases: action === 'alias_add' ? [...item.aliases, data.address] : item.aliases.filter((email) => email !== data.address),
            sendAs: action === 'alias_remove' ? item.sendAs.filter((email) => email !== data.address) : item.sendAs,
          } : item);
        }
        if (action === 'settings' && (Object.hasOwn(data, 'preferredSender') || Object.hasOwn(data, 'replySenderMode'))) {
          contextMailboxes = contextMailboxes.map((item) => item.id === data.mailboxId ? {
            ...item, preferredSender: data.preferredSender ?? item.preferredSender,
            effectiveSender: data.preferredSender ?? item.effectiveSender,
            replySenderMode: data.replySenderMode ?? item.replySenderMode,
          } : item);
        }
        if (action === 'settings' && Object.hasOwn(data, 'absence')) {
          contextMailboxes = contextMailboxes.map((item) => item.id === data.mailboxId ?
            { ...item, absence: data.absence, vacation: data.vacation ?? item.vacation, absenceReplyAvailable: true } : item);
          return json(response, contextMailboxes.find((item) => item.id === data.mailboxId));
        }
        if (action === 'settings' && Object.hasOwn(data, 'signatureHtml')) {
          contextMailboxes = contextMailboxes.map((item) => item.id === data.mailboxId ?
            { ...item, signature: data.signature, signatureHtml: data.signatureHtml } : item);
        }
        return json(response, { ok: true });
      }
      if (action === 'admin') return json(response, { domains: [{ domain: 'example.org', receive: true, send: true }],
        mailboxes: contextMailboxes.map((item) => ({ ...item,
          addresses: [item.address, ...item.aliases].map((address, index) => ({ address, primary: index === 0, receive: true, send: true })),
          members: assignedUser.mailboxes.filter((box) => box.id === item.id) })) });
      if (action === 'organization_users' || action === 'mail_admin_directory') {
        assert.equal(data.organization, 8);
        const people = [{ ...assignedUser, organizationAdmin: true }, { ...ownUser, organizationAdmin: true },
          ...Array.from({ length: 103 }, (_, index) => ({
            userId: `test-${index}`, name: `Tomáš Nový ${index + 1}`, email: `tomas${index + 1}@example.org`,
            mailboxes: [], organizationAdmin: true,
          })),
          { userId: 'unassigned-participant', name: 'Dana Účastníková', email: 'dana@example.org', mailboxes: [], organizationAdmin: false },
        ];
        if (action === 'organization_users') assert.ok(data.query, 'unrestricted directory must only serve individual lookups');
        const directory = people.filter((row) =>
          (action !== 'mail_admin_directory' || row.organizationAdmin || row.mailboxes.length > 0) &&
          (!data.query || row.userId === data.query || row.email === data.query));
        const offset = data.offset ?? 0;
        return json(response, directory.slice(offset, offset + Math.min(data.limit, 100)).map((row) => ({ ...row, total: directory.length })));
      }
      if (action === 'user_mailboxes') {
        if (data.userId !== memberId || data.organization !== 8) return json(response, { error: 'wrong_scope' }, 409);
        if (data.expectedRevision !== assignedUser.revision) return json(response, { message: 'webmail_revision_conflict' }, 409);
        assignedUser = { ...assignedUser, revision: `${assignedUser.revision}-next`,
          mailboxes: data.grants.map(({ mailboxId, ...grant }) => ({ ...[first, second].find((item) => item.id === mailboxId), ...grant })) };
        return json(response, assignedUser);
      }
      if (action === 'search_mailboxes') {
        if (pendingSearch) await pendingSearch.promise;
        assert.equal(data.organization, 8);
        const visibleDrafts = [...drafts.values()].filter((row) => row.folder === 'drafts');
        const candidates = (readingFixture ?? [openedMail, otherSearchResult, ...visibleDrafts]).filter((row) =>
          row.subject.toLowerCase().includes(data.query.toLowerCase()) &&
          (!data.mailboxId || row.mailboxId === data.mailboxId) &&
          contextMailboxes.some((item) => item.id === row.mailboxId));
        const pageRows = candidates.slice(data.offset, data.offset + data.limit);
        return json(response, data.includeTotal ? { rows: pageRows, total: candidates.length } : pageRows);
      }
      if (action === 'unread_counts') {
        return json(response, { inboxUnread: unreadSnapshot() });
      }
      if (action === 'list' || action === 'list_snapshot') {
        if (readingFixture && data.mailboxId === second.id) {
          const rows = readingFixture.filter((item) => item.folder === data.folder).sort((a, b) => b.date.localeCompare(a.date));
          const seen = new Set();
          const visible = rows.filter((row) => {
            if (!data.conversations) return true;
            if (seen.has(row.threadId)) return false;
            seen.add(row.threadId);
            return true;
          }).map((row) => data.conversations ? { ...row, threadSize: readingFixture.filter((item) => item.threadId === row.threadId).length,
            conversationRead: rows.filter((item) => item.threadId === row.threadId).every((item) => item.read) } : row);
          const offset = data.offset ?? 0;
          return json(response, { rows: visible.slice(offset, offset + data.limit), total: visible.length, inboxUnread: unreadSnapshot() });
        }

        if (data.mailboxId === second.id) await pendingFolderReads?.get(data.folder)?.promise;
        const rows = ['drafts', 'trash'].includes(data.folder)
          ? [...drafts.values()].filter((item) => item.mailboxId === data.mailboxId && item.folder === data.folder)
          : [];
        if (data.mailboxId === second.id && openedMail.folder === data.folder) rows.push(data.folder === 'inbox' ? {
          ...projectReplyStatus(openedMail), threadParticipants: [
            { from: second.address, sentByViewer: true },
            { from: 'program@example.org', fromName: 'Tým programu' },
            { from: 'hoste@example.org', fromName: 'Hosté' },
          ],
        } : openedMail);
        if (data.mailboxId === second.id && data.folder === 'inbox') rows.push(...newMail);
        const inboxUnread = unreadSnapshot();
        const offset = data.offset ?? 0;
        const pageRows = rows.slice(offset, offset + (data.limit ?? 200));
        return json(response, action === 'list' ? pageRows : { rows: pageRows, total: rows.length, inboxUnread });
      }
      if (action === 'thread' && readingFixture && data.mailboxId === second.id && data.page) {
        if (data.direction === 'older' && refuseOlderPage) {
          refuseOlderPage = false;
          return json(response, { message: 'Temporary read failure' }, 503);
        }
        return json(response, readingProjection(data));
      }
      if (action === 'thread' && data.mailboxId === second.id && data.threadId === incoming.threadId) {
        if (threadBarrier) await threadBarrier;
        return json(response, [projectReplyStatus(openedMail), discardedReply,
          ...newMail.filter((mail) => mail.threadId === data.threadId), ...submittedReplies]);
      }
      if (action === 'get') {
        const fixture = readingFixture?.find((row) => row.mailboxId === data.mailboxId && row.id === data.id);
        if (fixture) return json(response, { ...fixture,
          threadSize: readingFixture.filter((row) => row.threadId === fixture.threadId).length });

        if (data.id === incoming.id) await pendingMessageRead?.promise;
        if (data.id === unavailableDraftRead) return json(response, { message: 'Temporary read failure' }, 503);
        const item = data.id === otherSearchResult.id && data.mailboxId === first.id ? otherSearchResult
          : data.id === incoming.id && data.mailboxId === second.id ? openedMail
          : newMail.find(({ id }) => id === data.id) ?? drafts.get(data.id);
        return item?.mailboxId === data.mailboxId ? json(response, item)
          : json(response, { code: 'P0002', message: 'query returned no rows' }, 404);
      }
      if (action === 'discard_draft') {
        if (denyNextDiscard) {
          denyNextDiscard = false;
          return json(response, { code: 'P0001', message: 'webmail_access_denied' }, 400);
        }
        const draft = drafts.get(data.id);
        if (!draft || draft.mailboxId !== data.mailboxId) return json(response, { conflict: true, current: null });
        if (draft.folder === 'trash' && draft.revision === data.revision + 1) return json(response, { ok: true });
        if (draft.folder !== 'drafts' || draft.revision !== data.revision) return json(response, { conflict: true, current: draft });
        drafts.set(data.id, { ...draft, folder: 'trash', revision: draft.revision + 1 });
        if (loseNextDiscard) { loseNextDiscard = false; return json(response, { error: 'lost_reply' }, 503); }
        return json(response, { ok: true });
      }
      if (action === 'update') {
        for (const id of data.ids) {
          if (id === incoming.id && data.mailboxId === second.id) {
            const changes = ['read', 'starred', 'folder', 'labels']
              .filter((key) => key in data).map((key) => [key, data[key]]);
            openedMail = { ...openedMail, ...Object.fromEntries(changes) };
            if (typeof data.read === 'boolean') openedMail.readByViewer = data.read;
          }
          const draft = drafts.get(id);
          if (draft && draft.mailboxId === data.mailboxId && draft.folder === 'trash' && data.folder === 'inbox') {
            drafts.set(id, { ...draft, folder: 'drafts', revision: draft.revision + 1 });
          }
          if (typeof data.read === 'boolean') {
            newMail = newMail.map((item) => item.id === id ? { ...item, read: data.read } : item);
            if (readingFixture) readingFixture = readingFixture.map((item) => item.id === id ? { ...item, read: data.read } : item);
          }
        }
        return json(response, { ok: true });
      }
      if (action === 'save') {
        const existing = drafts.get(data.id);
        if (existing && data.revision !== existing.revision) return json(response, { conflict: true, current: existing });
        if (!existing && copyBarrier) await copyBarrier;
        const draft = { ...data, status: 'draft', revision: data.revision + 1 };
        drafts.set(data.id, draft);
        return json(response, draft);
      }
      if (action === 'send') {
        if (rejectNextSend) {
          rejectNextSend = false;
          return json(response, { error: 'fixture_send_failed' }, 500);
        }
        const draft = drafts.get(data.id);
        if (!draft || draft.mailboxId !== data.mailboxId || draft.revision !== data.revision) return json(response, { error: 'invalid_draft' }, 409);
        const date = new Date().toISOString();
        sends.push({ ...draft, date, sentByViewer: true, sendAt: data.sendAt });
        const queued = { ...draft, date, author: ownUser.name, sentByViewer: true, folder: 'outbox', status: data.sendAt ? 'scheduled' : 'queued' };
        drafts.set(data.id, queued);
        return json(response, queued);
      }
      return json(response, { error: action }, 400);
    }
    const asset = resolve(dist, '.' + pathname);
    if (asset !== dist && !asset.startsWith(dist + sep)) return json(response, {}, 404);
    const indexPage = pathname === '/' || pathname === '/google-auth';
    const path = indexPage ? join(dist, 'index.html') : pathname === '/favicon.ico' ? join(dist, 'mail-icon.svg') : asset;
    const ext = path.split('.').at(-1);
    const types = { js: 'text/javascript', mjs: 'text/javascript', css: 'text/css', html: 'text/html', png: 'image/png', svg: 'image/svg+xml' };
    const content = await readFile(path).catch(() => undefined);
    if (!content) return json(response, {}, 404);
    response.writeHead(200, { 'content-type': types[ext] || 'application/octet-stream' });
    response.end(content);
  } catch { json(response, { error: 'fixture_error' }, 500); }
});
await new Promise((ready) => server.listen(0, '127.0.0.1', ready));
await new Promise((ready) => festappSource.listen(0, '127.0.0.1', ready));
let browser;
try {
  browser = await chromium.launch({ args: ['--mute-audio'] });
  for (const viewport of viewports) {
    assignedUser = { ...assignedUser, mailboxes: [] };
    newMail = [];
    const page = await browser.newPage({ viewport, colorScheme: 'light', timezoneId: 'America/New_York', isMobile: viewport.width < 500, hasTouch: viewport.width < 500 });
    await page.clock.install();
    const failures = [];
    page.on('pageerror', (error) => failures.push(error.message));
    await page.goto(`http://127.0.0.1:${server.address().port}`);
    try {
      await pickOption(page.getByRole('combobox', { name: 'Jazyk', exact: true }), 'English');
    } catch (error) {
      throw new Error(`The initial mail login did not render: ${failures.join('; ') || 'no browser exception'}`, { cause: error });
    }
    await page.getByRole('heading', { name: 'Sign in', exact: true }).waitFor();
    assert.equal(await page.locator('html').getAttribute('lang'), 'en');
    await page.reload();
    await page.getByRole('heading', { name: 'Sign in', exact: true }).waitFor();
    await pickOption(page.getByRole('combobox', { name: 'Language', exact: true }), 'Čeština');
    await page.getByRole('heading', { name: 'Přihlášení', exact: true }).waitFor();
    await page.getByLabel('E-mail').fill('tester@example.org');
    await page.getByLabel('Heslo').fill('fixture-password');
    await page.getByRole('dialog').getByRole('button', { name: 'Přihlásit se', exact: true }).click();
    const switcher = page.getByRole('button', { name: 'Schránka', exact: true });
    const selectedMailbox = page.locator('.mailbox-current');
    const chooseMailbox = async (target) => {
      await switcher.click({ timeout: 8000 });
      await page.getByRole('menuitemradio', { name: new RegExp(target.name) }).click();
    };
    await selectedMailbox.getByText('99+', { exact: true }).waitFor();
    assert.equal(await page.getByRole('combobox', { name: 'Organizace', exact: true }).count(), 0);
    if (scenario === 'desktop-and-origins') {
      const wrongOrganization = loopback(server) + '/?organization=3&mailbox=' + otherMailbox.id +
        '#mail/3/' + otherMailbox.id + '/inbox';
      await page.goto(wrongOrganization);
      await selectedMailbox.getByText(first.address, { exact: true }).waitFor();
      assert.equal(assuranceOrganization, first.organization);
    }
    if (viewport === desktopViewport && scenario !== 'aliases') await assertNewsletters(browser, page);
    if (scenario !== 'aliases') {
      const readingPage = await browser.newPage({ viewport, colorScheme: 'light', isMobile: viewport.width < 500,
        hasTouch: viewport.width < 500, storageState: await page.context().storageState() });
      try {
        await readingPage.clock.install();
        await assertThreadReading(readingPage, viewport.width >= 700);
      } finally {
        readingFixture = undefined;
        await readingPage.context().close();
      }
    }
    await switcher.press('ArrowDown');
    const firstOption = page.getByRole('menuitemradio', { name: /Registrace/ });
    assert.equal(await firstOption.getAttribute('aria-checked'), 'true');
    assert.equal(await page.getByRole('menuitemradio', { name: /Pořadatelé/ }).count(), 0);
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-prepinac-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`) });
    await firstOption.press('End');
    const secondOption = page.getByRole('menuitemradio', { name: /Přednášky/ });
    assert.equal(await secondOption.evaluate((element) => element === document.activeElement), true);
    await secondOption.press('Escape');
    assert.equal(await switcher.evaluate((element) => element === document.activeElement), true);
    try { await chooseMailbox(second); } catch (reason) {
      throw new Error('Mailbox switcher did not render: ' + (await page.locator('body').innerText()).slice(0, 900) + ' ' + failures.join(', '), { cause: reason });
    }
    if (scenario === 'aliases') {
      await assertAliases(page, viewport === desktopViewport);
      assert.deepEqual(failures, []);
      await page.close();
      continue;
    }
    await assertInboxRow(page);
    await page.waitForURL((url) => url.hash === `#mail/8/${second.id}/inbox`);
    const absenceDesktop = viewport.width >= 700;
    if (!absenceDesktop) await page.getByRole('button', { name: 'Složky', exact: true }).click();
    await page.getByRole('button', { name: 'Nastavení schránky', exact: true }).click();
    const absenceSettings = page.locator('.mailbox-settings');
    const showInbox = async () => {
      if (!absenceDesktop) await page.getByRole('button', { name: 'Složky', exact: true }).click();
      await page.getByRole('button', { name: 'Doručené', exact: true }).click();
    };
    const editAbsence = page.getByRole('button', { name: 'Upravit nepřítomnost', exact: true });
    const enableAbsence = absenceSettings.getByLabel('Zapnout nepřítomnost', { exact: true });
    const replyText = 'Děkujeme za zprávu. Ozveme se po návratu.';
    const saveAbsence = async () => {
      await absenceSettings.getByRole('button', { name: 'Uložit nastavení' }).click();
      await absenceSettings.getByText(/Nastavení je uložené/).waitFor();
    };
    await absenceSettings.getByRole('button', { name: 'Nepřítomnost', exact: true }).click();
    await enableAbsence.check();
    await absenceSettings.getByLabel('Začátek', { exact: true }).fill('2099-01-15T09:00');
    await absenceSettings.getByLabel('Konec', { exact: true }).fill('2099-01-18T16:00');
    await absenceSettings.getByLabel('Během nepřítomnosti odesílat automatickou odpověď').check();
    await absenceSettings.getByLabel('Text odpovědi', { exact: true }).fill(replyText);
    assert.ok(await absenceSettings.evaluate((node) => node.scrollWidth <= node.clientWidth + 1), 'out-of-office settings overflow');
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-nepritomnost-${absenceDesktop ? 'desktop' : 'mobil'}.png`) });
    await saveAbsence();
    assert.deepEqual(writes.at(-1).data, {
      mailboxId: second.id, vacation: replyText,
      absence: { enabled: true, startsAt: '2099-01-15T14:00:00.000Z', endsAt: '2099-01-18T21:00:00.000Z', autoReply: true },
    });
    await showInbox();
    const absenceBanner = page.locator('.absence-banner');
    await absenceBanner.getByText(/Plánovaná nepřítomnost/).waitFor();
    await absenceBanner.getByText(/automatick.*odpověd/i).waitFor();
    await editAbsence.click();
    await absenceSettings.getByLabel('Začátek', { exact: true }).fill('');
    await absenceSettings.getByLabel('Konec', { exact: true }).fill('');
    await saveAbsence();
    await showInbox();
    await absenceBanner.getByText('Nepřítomnost je aktivní', { exact: true }).waitFor();
    await absenceBanner.getByText('Automatické odpovědi jsou zapnuté.', { exact: true }).waitFor();
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-nepritomnost-schranky-${absenceDesktop ? 'desktop' : 'mobil'}.png`) });
    await editAbsence.click();
    await enableAbsence.uncheck();
    await saveAbsence();
    assert.equal(writes.at(-1).data.absence.enabled, false);
    assert.equal(contextMailboxes.find((item) => item.id === second.id).vacation, replyText);
    await showInbox();
    await absenceBanner.waitFor({ state: 'hidden' });
    if (!absenceDesktop) {
      exportFixture = {};
      try {
        const openExport = async () => {
          if (!await page.getByRole('button', { name: 'Export zpráv', exact: true }).count()) {
            await page.getByRole('button', { name: 'Složky', exact: true }).click();
            await page.getByRole('button', { name: 'Nastavení schránky', exact: true }).click();
          }
          await page.getByRole('button', { name: 'Export zpráv', exact: true }).press('Enter');
          await page.getByRole('heading', { name: 'Export zpráv', exact: true }).waitFor();
        };
        await openExport();
        const section = page.locator('.mail-export');
        assert.equal(await section.getByRole('checkbox', { name: 'Spam', exact: true }).isChecked(), false);
        await section.getByRole('checkbox', { name: 'Spam', exact: true }).check();
        assert.equal(await section.getByRole('radio', { name: 'Celé období' }).isChecked(), true);
        assert.equal(await section.getByLabel('Datum od').count(), 0);
        const review = section.getByRole('button', { name: 'Zkontrolovat rozsah exportu' });
        const title = section.getByRole('heading', { name: 'Potvrďte svou identitu' });
        const cancel = section.getByRole('button', { name: 'Zrušit', exact: true });
        const allDates = section.getByRole('radio', { name: 'Celé období' });
        await allDates.press('ArrowRight');
        assert.equal(await section.getByRole('radio', { name: 'Posledních 7 dní' }).isChecked(), true);
        exportFixture.noTotp = true;
        await review.press('Enter');
        await title.waitFor();
        await section.getByText('Před exportem si v nastavení zabezpečení účtu Festapp', { exact: false }).waitFor();
        assert.equal(await section.getByRole('button', { name: /^Ověřit přístupovým/ }).count(), 0);
        assert.equal(await section.getByLabel('Kód z ověřovací aplikace').count(), 0);
        const accountLink = section.getByRole('link', { name: 'Otevřít zabezpečení účtu v nové kartě' });
        assert.equal(await accountLink.getAttribute('href'), loopback(festappSource) + '/settings/connections');
        assert.equal(await accountLink.getAttribute('target'), '_blank');
        const originalChallenge = exportFixture.pending.challenge;
        exportFixture.noTotp = false;
        await section.getByRole('button', { name: 'Znovu zkontrolovat metody ověření' }).press('Enter');
        assert.equal(exportFixture.pending.challenge, originalChallenge);
        await title.waitFor();
        await section.getByLabel('Kód z ověřovací aplikace', { exact: true }).waitFor();
        assert.equal(exportFixture.listedPasskeys, true);
        assert.equal(await section.getByRole('button', { name: /^Ověřit přístupovým/ }).count(), 0);
        const { from, to } = exportFixture.pending.scope;
        assert.equal(Date.parse(to) - Date.parse(from), 6 * 86400_000);
        assert.equal(await title.evaluate(node => node === document.activeElement), true);
        assert.equal(await title.evaluate(node => node.offsetWidth < node.parentElement.clientWidth), true,
          'the confirmation heading focus outline should stay near the heading');
        await cancel.press('Enter');
        await section.getByRole('radio', { name: 'Vlastní období' }).check();
        assert.equal(await review.isDisabled(), true);
        await section.getByLabel('Datum od').fill('2026-12-01');
        await review.press('Enter');
        await title.waitFor();
        await cancel.press('Enter');
        assert.equal(await section.getByLabel('Datum od').inputValue(), '2026-12-01');
        assert.equal(await section.getByRole('checkbox', { name: 'Spam', exact: true }).isChecked(), true);
        await review.press('Enter');
        await section.getByLabel('Kód z ověřovací aplikace', { exact: true }).fill('123456');
        await section.getByRole('button', { name: 'Ověřit', exact: true }).press('Enter');
        await section.getByText('Připravuje se', { exact: true }).waitFor();
        assert.equal(exportFixture.job.scope.from, '2026-12-01');
        exportFixture.job.state = 'partial';
        exportFixture.job.counts = { original: 1, reconstructed: 1, skipped: 1, missingAttachments: 0 };
        await page.addInitScript(() => { Object.defineProperty(window, 'showSaveFilePicker', { value: undefined }); });
        await page.reload();
        await page.getByRole('button', { name: 'Složky', exact: true }).waitFor();
        await openExport();
        await section.getByText('Částečný výsledek', { exact: true }).waitFor();
        await section.getByRole('button', { name: 'Připravit stažení' }).press('Enter');
        await section.getByLabel('Kód z ověřovací aplikace', { exact: true }).fill('123456');
        await section.getByRole('button', { name: 'Ověřit', exact: true }).press('Enter');
        const downloaded = page.waitForEvent('download');
        await section.getByRole('button', { name: 'Stáhnout ZIP' }).press('Enter');
        assert.equal((await downloaded).suggestedFilename(), 'festapp-mail.zip');
        assert.ok(await section.evaluate(node => node.scrollWidth <= node.clientWidth + 1));
        await showInbox();
        console.log('Mailbox export selection, confirmation and reload passed (mobile fixture)');
      } finally { exportFixture = undefined; }
    }
    contextMailboxes = [first, second];
    console.log(`Out-of-office settings and banner passed (${absenceDesktop ? 'desktop' : 'mobile'})`);
    if (viewport.width >= 700) {
      const sent = page.getByRole('button', { name: 'Odeslané', exact: true });
      const inbox = page.getByRole('button', { name: 'Doručené', exact: true });
      const releaseSent = Promise.withResolvers();
      const releaseInbox = Promise.withResolvers();
      const releaseReader = Promise.withResolvers();
      pendingFolderReads = new Map([['sent', releaseSent], ['inbox', releaseInbox]]);
      pendingMessageRead = releaseReader;
      try {
        await sent.click();
        const folderSkeleton = page.locator('.mail-skeleton-list');
        await folderSkeleton.waitFor();
        assert.equal(await page.locator('.message-row').count(), 0);
        releaseSent.resolve();
        await page.getByText('V Odeslaných této schránky nejsou uložené žádné zprávy.', { exact: true }).waitFor();

        const refreshedInbox = page.waitForResponse((response) =>
          response.url().endsWith('/rpc/webmail') && response.request().postDataJSON()?.p_data?.folder === 'inbox');
        await inbox.click();
        const message = page.getByRole('button', { name: /Podklady k programu/ });
        await message.waitFor({ timeout: 3000 });
        assert.equal(await folderSkeleton.count(), 0);
        releaseInbox.resolve();
        await refreshedInbox;

        await message.click();
        const readerSkeleton = page.locator('.mail-skeleton-reader');
        await readerSkeleton.waitFor();
        await page.getByRole('button', { name: 'Zpět na zprávy', exact: true }).click();
        await message.waitFor();
        assert.equal(await message.evaluate((element) => element === document.activeElement), true);
      } finally {
        releaseSent.resolve();
        releaseInbox.resolve();
        releaseReader.resolve();
        pendingFolderReads = undefined;
        pendingMessageRead = undefined;
      }
    }
    const favicon = page.locator('head link[rel~="icon"]');
    const badgedIcon = favicon.and(page.locator('[data-mail-unread]'));
    await page.locator('head link[data-mail-unread="99+"]').waitFor({ state: 'attached' });
    assert.equal(await favicon.count(), 1);
    assert.equal(await favicon.getAttribute('type'), 'image/png');
    assert.match(await favicon.getAttribute('href'), /^data:image\/png;/u);
    if (viewport.width >= 700) {
      const backgroundReads = [];
      const trackMailReads = (request) => {
        if (request.url().endsWith('/rpc/webmail')) backgroundReads.push(request.postDataJSON()?.p_action);
      };
      const otherUnread = page.locator('.mailbox-other-unread');
      unreadOverride = { [first.id]: 3, [second.id]: 0 };
      await page.evaluate(() => {
        Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'hidden' });
        document.dispatchEvent(new Event('visibilitychange'));
      });
      page.on('request', trackMailReads);
      try {
        await page.clock.runFor(61_000);
        await page.locator('head link[data-mail-unread="3"]').waitFor({ state: 'attached' });
        await otherUnread.waitFor();
        assert.match(await switcher.getAttribute('title'), /Nepřečtené zprávy v dalších schránkách/u);
        assert.equal(await page.locator('.mailbox-current .unread-count').count(), 0);
        assert.ok(backgroundReads.includes('unread_counts'));
        assert.ok(!backgroundReads.includes('list_snapshot'), 'background tabs should request counts only');
        unreadOverride = { [first.id]: 0, [second.id]: 3 };
        await page.clock.runFor(61_000);
        await otherUnread.waitFor({ state: 'detached' });
        assert.equal(await page.locator('.mailbox-current .unread-count').innerText(), '3');
        unreadOverride = { [first.id]: 0, [second.id]: 0 };
        await page.clock.runFor(61_000);
        await badgedIcon.waitFor({ state: 'detached' });
        await otherUnread.waitFor({ state: 'detached' });
        assert.equal(await favicon.count(), 1);
        assert.doesNotMatch(await favicon.getAttribute('href'), /^data:image\/png;/u);
      } finally {
        page.off('request', trackMailReads);
        unreadOverride = undefined;
        await page.evaluate(() => {
          delete document.visibilityState;
          document.dispatchEvent(new Event('visibilitychange'));
        });
      }
    }
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-dorucene-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`), fullPage: true });
    const searchScope = page.getByRole('combobox', { name: 'Rozsah hledání', exact: true });
    const searchForm = page.getByRole('search');
    assert.equal(await searchForm.getByRole('button', { name: 'Hledat', exact: true })
      .locator('svg[aria-hidden="true"]').count(), 1);
    assert.equal(await searchForm.locator('.search-scope svg[aria-hidden="true"]:visible').count(), viewport.width >= 701 ? 2 : 1);
    pendingSearch = Promise.withResolvers();
    await searchForm.getByRole('searchbox').fill('program');
    assert.equal(await searchScope.locator('.mail-select-value').textContent(), 'Všechny schránky');
    await searchForm.getByRole('button', { name: 'Hledat', exact: true }).click();
    await page.getByRole('heading', { name: 'Výsledky hledání', exact: true }).waitFor();
    const skeleton = page.locator('.search-loading');
    try {
      await skeleton.waitFor();
      assert.equal(await skeleton.textContent(), 'Hledám zprávy…');
    } finally {
      pendingSearch.resolve();
      pendingSearch = undefined;
    }
    await skeleton.waitFor({ state: 'hidden' });
    const searchCount = page.locator('.pagination').getByText(/^1 - [1-9]\d* z [1-9]\d*$/);
    await searchCount.waitFor();
    assert.equal(await page.locator('.message-list th.message-sender').textContent(), 'Od');
    const matchingMessages = await page.locator('.message-row').count();
    assert.equal(await searchCount.textContent(), `1 - ${matchingMessages} z ${matchingMessages}`);
    const crossResult = page.getByRole('button', { name: /Program registrací/ });
    const firstResultMailbox = crossResult.locator('.result-mailbox');
    await firstResultMailbox.waitFor();
    assert.equal(await firstResultMailbox.textContent(), first.address);
    const sameMailboxResult = page.locator(`[data-mailbox-id="${second.id}"][data-message-id="${incoming.id}"]`);
    assert.equal(await sameMailboxResult.locator('.result-mailbox').textContent(), second.address);
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-hledani-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`) });
    await searchScope.press('ArrowDown');
    await searchScope.press('End');
    await searchScope.press('Enter');
    await crossResult.waitFor({ state: 'hidden' });
    await sameMailboxResult.waitFor();
    await pickOption(searchScope, 'Všechny schránky');
    const openedOther = page.waitForRequest((request) => request.url().endsWith('/rpc/webmail') &&
      request.postDataJSON()?.p_action === 'get' && request.postDataJSON()?.p_data.mailboxId === first.id);
    await crossResult.click();
    assert.equal((await openedOther).postDataJSON().p_data.id, otherSearchResult.id);
    await page.getByRole('heading', { name: 'Program registrací', exact: true }).waitFor();
    assert.equal(await page.locator('.thread .reader-chrome > .result-mailbox').textContent(), first.address);
    if (viewport.width > 700) await selectedMailbox.getByText(second.address, { exact: true }).waitFor();
    await page.waitForURL((url) => url.hash === `#mail/8/${first.id}/inbox?message=${otherSearchResult.id}`);
    if (viewport.width > 700) {
      await page.goBack();
      await crossResult.waitFor();
      assert.equal(await searchForm.getByRole('searchbox').inputValue(), 'program');
      await page.goForward();
      await page.getByRole('heading', { name: 'Program registrací', exact: true }).waitFor();
      assert.equal(await page.locator('.thread .reader-chrome > .result-mailbox').textContent(), first.address);
    }
    await page.getByRole('button', { name: 'Zpět na zprávy', exact: true }).click();
    await selectedMailbox.getByText(second.address, { exact: true }).waitFor();
    await crossResult.waitFor();
    assert.equal(await crossResult.evaluate((element) => element === document.activeElement), true);
    await page.locator('.topbar .brand-home').press('Enter');
    await page.getByRole('heading', { name: 'Doručené', exact: true }).waitFor();
    assert.equal(await searchForm.getByRole('searchbox').inputValue(), '');
    await selectedMailbox.getByText(second.address, { exact: true }).waitFor();
    assert.equal(await skeleton.count(), 0);
    const filterBar = page.getByRole('group', { name: 'Filtry', exact: true });
    const filteredList = page.waitForRequest((request) => request.url().endsWith('/rpc/webmail') &&
      request.postDataJSON()?.p_action === 'list_snapshot' && request.postDataJSON()?.p_data.unread === true);
    await filterBar.getByRole('button', { name: 'Nepřečtené', exact: true }).click();
    await filteredList;
    const periodToggle = filterBar.locator('button[aria-haspopup="dialog"]');
    const period = filterBar.getByRole('dialog', { name: 'Období' });
    const dateRequests = [];
    const recordPeriod = (request) => {
      if (!request.url().endsWith('/rpc/webmail')) return;
      const { p_action, p_data } = request.postDataJSON();
      if (p_action === 'list_snapshot' && (p_data.after || p_data.before)) dateRequests.push(p_data);
    };
    page.on('request', recordPeriod);
    await periodToggle.click();
    await period.getByRole('button', { name: 'Posledních 7 dní' }).click();
    const from = period.getByLabel('Od data');
    const through = period.getByLabel('Do data');
    assert.equal(Date.parse(await through.inputValue()) - Date.parse(await from.inputValue()), 6 * 86_400_000);
    await page.keyboard.press('Escape');
    assert.equal(await periodToggle.evaluate((button) => button === document.activeElement), true);
    await periodToggle.click();
    assert.equal(await from.inputValue(), '');
    await through.fill('2026-12-13');
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-filtry-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`), fullPage: true });
    assert.equal(dateRequests.length, 0);
    const dateList = page.waitForRequest((request) => request.url().endsWith('/rpc/webmail') &&
      request.postDataJSON()?.p_action === 'list_snapshot' && request.postDataJSON()?.p_data.before);
    await period.getByRole('button', { name: 'Použít' }).click();
    assert.equal((await dateList).postDataJSON().p_data.before, await page.evaluate(() => new Date('2026-12-14T00:00:00').toISOString()));
    await periodToggle.click();
    await period.getByRole('button', { name: 'Dnes', exact: true }).click();
    await page.getByRole('heading', { name: 'Doručené', exact: true }).click();
    await period.waitFor({ state: 'hidden' });
    await periodToggle.click();
    assert.equal(await through.inputValue(), '2026-12-13');
    await period.getByRole('button', { name: 'Vymazat období' }).click();
    assert.equal(await periodToggle.innerText(), 'Období');
    assert.equal(await filterBar.getByRole('button', { name: 'Nepřečtené', exact: true }).getAttribute('aria-pressed'), 'true');
    page.off('request', recordPeriod);
    await filterBar.getByRole('button', { name: 'Vymazat filtry' }).click();
    assert.equal(await filterBar.getByRole('button', { name: 'Nepřečtené', exact: true }).getAttribute('aria-pressed'), 'false');
    assert.equal(await page.getByRole('button', { name: 'Veškerá pošta', exact: true }).count(), 0);
    assert.equal(await page.getByRole('button', { name: 'Minulé ročníky', exact: true }).count(), 0);
    await periodToggle.click();
    const previousEdition = page.waitForRequest((request) => request.url().endsWith('/rpc/webmail') &&
      request.postDataJSON()?.p_action === 'list_snapshot' && request.postDataJSON()?.p_data.before === editionCutoff);
    await period.getByRole('button', { name: 'Minulé ročníky', exact: true }).click();
    assert.equal((await previousEdition).postDataJSON().p_data.folder, 'inbox');
    assert.equal(await periodToggle.innerText(), 'Minulé ročníky');
    await periodToggle.click();
    const currentEdition = page.waitForRequest((request) => request.url().endsWith('/rpc/webmail') &&
      request.postDataJSON()?.p_action === 'list_snapshot' && request.postDataJSON()?.p_data.after === editionCutoff);
    await period.getByRole('button', { name: 'Aktuální ročník', exact: true }).click();
    assert.equal((await currentEdition).postDataJSON().p_data.folder, 'inbox');
    await filterBar.getByRole('button', { name: 'Vymazat filtry' }).click();

    newMail = Array.from({ length: 105 }, (_, index) => ({
      ...incoming, id: crypto.randomUUID(), threadId: undefined, attachments: [], cc: [],
      status: 'imported', archivedSource: true,
      subject: `Přípravy programu ${index + 1}`, html: '<p>Poznámky k programu velehradu.</p>'.repeat(65), text: 'Poznámky k programu velehradu.\n'.repeat(65),
    }));
    newMail[29].html = `<style>
      html, body { height: 100% !important }
      @media (max-height: 3500px) { .program { min-height: 4000px !important } }
      </style>
      <div class="program" style="min-height: calc(100dvh + 900px)">${newMail[29].html}</div>`;
    Object.assign(newMail[0], {
      text: '\r\n\u00a0\u200b',
      html: '<div style="display: none !important">Skryté záhlaví</div><p>&nbsp;</p><script>Skrytý skript</script>' +
        '<p><strong>Změna sálu</strong><br>Přednáška od 14&nbsp;hodin.</p>' +
        '<table><tr><td>Vstup</td><td>zdarma</td></tr></table><span hidden>Skrytá poznámka</span>',
    });
    Object.assign(newMail[1], { text: '\n'.repeat(140) + 'Sraz v hale.\r\n\r\nRegistrace je u vstupu od &#269;ty&#345; hodin.&nbsp;A&amp;B &amp;lt; <tým>' });
    await page.clock.runFor(16_000);
    const messagePages = page.locator('.pagination');
    await messagePages.getByText('1 - 50 z 106', { exact: true }).waitFor();
    await messagePages.getByRole('button', { name: 'Další', exact: true }).click();
    await messagePages.getByText('51 - 100 z 106', { exact: true }).waitFor();
    await messagePages.getByRole('button', { name: 'Další', exact: true }).click();
    await messagePages.getByText('101 - 106 z 106', { exact: true }).waitFor();
    assert.equal(await messagePages.getByRole('button', { name: 'Další', exact: true }).isEnabled(), false);
    await messagePages.getByRole('button', { name: 'Předchozí', exact: true }).click();
    await messagePages.getByText('51 - 100 z 106', { exact: true }).waitFor();
    await messagePages.getByRole('button', { name: 'Předchozí', exact: true }).click();
    await messagePages.getByText('1 - 50 z 106', { exact: true }).waitFor();
    for (const [subject, expected] of [
      ['Přípravy programu 1', 'Změna sálu Přednáška od 14 hodin. Vstup zdarma'],
      ['Přípravy programu 2', 'Sraz v hale. Registrace je u vstupu od čtyř hodin. A&B &lt; <tým>'],
    ]) {
      const message = page.locator('.message-open').filter({ has: page.getByText(subject, { exact: true }) });
      await message.waitFor();
      assert.equal(await message.locator('.message-preview > span:first-child').textContent(), expected);
    }
    const workspace = page.locator('.workspace');
    const header = page.locator('.topbar');
    const rail = page.locator('.rail');
    const desktop = viewport.width >= 700;
    const headerBefore = await header.boundingBox();
    const railBefore = desktop ? await rail.boundingBox() : null;
    const listTarget = page.getByRole('button', { name: /Přípravy programu 30(?:\s|$)/ });
    await listTarget.scrollIntoViewIfNeeded();
    const offsetBefore = await workspace.evaluate((element) => element.scrollTop);
    assert.ok(offsetBefore > 0, 'long mailbox must scroll within the workspace');
    assert.equal(await page.evaluate(() => window.scrollY), 0);
    assert.ok(await page.evaluate(() => {
      const root = document.scrollingElement;
      return root.scrollHeight <= root.clientHeight + 1;
    }), 'only the workspace should scroll on the right');
    assert.equal((await header.boundingBox()).y, headerBefore.y, 'top navigation moved with the message list');
    if (desktop) assert.equal((await rail.boundingBox()).y, railBefore.y, 'folders moved with the message list');
    const listToolbar = await page.locator('.bulk').boundingBox();
    assert.ok(listToolbar.y >= (await workspace.boundingBox()).y - 1, 'list actions scrolled away');
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-seznam-scroll-${desktop ? 'desktop' : 'mobil'}.png`) });
    if (!desktop) {
      const row = listTarget.locator('xpath=ancestor::tr');
      const avatar = row.locator('.message-select');
      const star = row.locator('.star');
      assert.ok((await avatar.boundingBox()).x < (await listTarget.boundingBox()).x);
      assert.ok((await star.boundingBox()).x > (await listTarget.boundingBox()).x);
      await avatar.click();
      assert.equal(await row.getByRole('checkbox').isChecked(), true);
      await avatar.click();
      assert.equal(await row.getByRole('checkbox').isChecked(), false);
      const floating = await page.getByRole('button', { name: 'Napsat zprávu' }).boundingBox();
      assert.ok(floating && floating.y > viewport.height - 100 && floating.y + floating.height <= viewport.height);
    }
    await listTarget.click();
    await page.getByRole('heading', { name: 'Přípravy programu 30', exact: true }).waitFor();
    assert.equal(await page.getByRole('button', { name: 'Odpovědět všem', exact: true }).count(), 0);
    assert.equal(await workspace.evaluate((element) => element.scrollTop), 0, 'reader did not start at the top');
    await page.waitForFunction(() => {
      const area = document.querySelector('.workspace');
      return area.scrollHeight > area.clientHeight + 20;
    });
    await page.waitForFunction(() => document.querySelector('.mail-body').clientHeight > 160);
    const scrollHeights = await workspace.evaluate(async (pane) => {
      const heights = new Set();
      for (let frame = 0; frame < 12; frame++) {
        await new Promise(resolve => requestAnimationFrame(resolve));
        pane.scrollTop += 30;
        heights.add(pane.scrollHeight);
      }
      return [...heights];
    });
    assert.equal(scrollHeights.length, 1, `Reader layout kept changing while scrolling: ${scrollHeights.join(', ')}`);
    assert.ok(await page.locator('.mail-body').evaluate(frame =>
      frame.clientHeight >= frame.contentDocument.querySelector('.program').getBoundingClientRect().bottom),
    'the complete message must fit inside the reader frame');
    await assertReaderFooter(page);
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-dlouha-zprava-${desktop ? 'desktop' : 'mobil'}.png`) });
    await workspace.evaluate((element) => { element.scrollTop = element.scrollHeight / 2; });
    await assertReaderFooter(page);
    await workspace.evaluate((element) => { element.scrollTop = element.scrollHeight; });
    await assertReaderFooter(page);
    assert.ok(await workspace.evaluate((element) => element.scrollTop > 0));
    const returnToMessages = page.getByRole('button', { name: 'Zpět na zprávy' });
    assert.ok((await returnToMessages.boundingBox()).y >= (await workspace.boundingBox()).y - 1, 'reader actions scrolled away');
    await returnToMessages.click();
    await listTarget.waitFor();
    assert.ok(Math.abs(await workspace.evaluate((element) => element.scrollTop) - offsetBefore) <= 2,
      'return from a message did not restore the list scroll position');
    assert.equal(await listTarget.evaluate((element) => element === document.activeElement), true);
    newMail = [];
    await page.clock.runFor(16_000);
    await listTarget.waitFor({ state: 'detached' });

    await page.getByRole('button', { name: /Podklady k programu/ }).click();
    await page.getByRole('heading', { name: 'Podklady k programu', exact: true }).waitFor();
    assert.equal(await page.locator('table.message-list').count(), 0);
    const readerToolbar = page.locator('.thread-heading');
    const readerBack = readerToolbar.getByRole('button', { name: 'Zpět na zprávy', exact: true });
    const archive = readerToolbar.getByRole('button', { name: 'Archivovat', exact: true });
    const trash = readerToolbar.getByRole('button', { name: 'Do koše', exact: true });
    const message = page.locator('.thread-mail').first();
    const star = message.getByRole('button', { name: 'Přidat hvězdičku', exact: true });
    const more = readerToolbar.getByRole('button', { name: 'Další akce', exact: true });
    for (const action of [readerBack, archive, trash, star, more]) {
      const area = await action.boundingBox();
      assert.ok(area && area.width >= 44 && area.height >= 44, 'reader action must have a 44px touch target');
      assert.equal(await action.locator('svg[aria-hidden="true"]').count(), 1);
    }
    assert.equal(await message.locator('.reader-sender strong').textContent(), 'Jana z programu');
    assert.equal(await page.locator(`[data-message-id="${discardedReply.id}"]`).count(), 0);
    assert.equal(await page.getByText('Odeslal/a Petr Dvořák', { exact: true }).count(), 0);
    const details = message.getByRole('button', { name: 'Podrobnosti zprávy', exact: true });
    assert.equal(await details.getAttribute('aria-expanded'), 'false');
    await details.click();
    assert.equal(await details.getAttribute('aria-expanded'), 'true');
    await message.getByText('koordinace@example.org', { exact: true }).waitFor();
    await message.getByText('program@example.org', { exact: true }).waitFor();
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-detail-hlavicka-${desktop ? 'desktop' : 'mobil'}.png`) });
    await details.click();
    assert.equal(await details.getAttribute('aria-expanded'), 'false');
    await more.click();
    await readerToolbar.getByText('Přesunout do spamu', { exact: true }).waitFor();
    assert.equal(await more.getAttribute('aria-expanded'), 'true');
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-detail-akce-${desktop ? 'desktop' : 'mobil'}.png`) });
    await more.press('Escape');
    assert.equal(await more.getAttribute('aria-expanded'), 'false');
    assert.equal(await more.evaluate((element) => element === document.activeElement), true);
    const messageLabels = readerToolbar.getByRole('combobox', { name: 'Štítky zprávy', exact: true });
    const appliedLabels = page.locator('.reader-labels');
    await more.click();
    await pickOption(messageLabels, 'Program');
    await appliedLabels.getByText('Program', { exact: true }).waitFor();
    assert.deepEqual(openedMail.labels, ['Dovezené', 'Program']);
    await more.click();
    await pickOption(messageLabels, 'Program');
    await appliedLabels.getByText('Program', { exact: true }).waitFor({ state: 'hidden' });
    assert.deepEqual(openedMail.labels, ['Dovezené']);
    await star.click();
    const unstar = message.getByRole('button', { name: 'Odebrat hvězdičku', exact: true });
    await unstar.waitFor();
    assert.equal(openedMail.starred, true);
    await unstar.click();
    await star.waitFor();
    assert.equal(openedMail.starred, false);
    await readerToolbar.getByRole('button', { name: 'Označit jako nepřečtené', exact: true }).click();
    const unreadOriginal = page.locator('tr.unread').filter({ hasText: 'Podklady k programu' });
    await unreadOriginal.waitFor();
    assert.equal(openedMail.read, false);
    assert.equal(await unreadOriginal.locator('strong').evaluate((node) => getComputedStyle(node).fontWeight), '700');
    await unreadOriginal.getByRole('button', { name: /Podklady k programu/ }).click();
    await page.getByRole('heading', { name: 'Podklady k programu', exact: true }).waitFor();
    if (desktop) {
      await more.click();
      await readerToolbar.getByRole('button', { name: 'Přesunout do spamu', exact: true }).click();
      await page.getByRole('heading', { name: 'Doručené', exact: true }).waitFor();
      assert.equal(openedMail.folder, 'spam');
      await page.getByRole('button', { name: 'Spam', exact: true }).click();
      await page.getByRole('button', { name: /Podklady k programu/ }).click();
      await readerToolbar.getByRole('button', { name: 'Přesunout do doručených', exact: true }).click();
      await page.getByRole('heading', { name: 'Spam', exact: true }).waitFor();
      assert.equal(openedMail.folder, 'inbox');
      await page.getByRole('button', { name: 'Doručené', exact: true }).click();
      await page.getByRole('button', { name: /Podklady k programu/ }).click();
      await page.getByRole('heading', { name: 'Podklady k programu', exact: true }).waitFor();
    }
    const replyBar = page.locator('.thread-actions');
    await assertReaderFooter(page);
    assert.deepEqual(await replyBar.getByRole('button').allTextContents(), ['Odpovědět', 'Odpovědět všem', 'Přeposlat']);
    const messageMore = message.getByRole('button', { name: 'Další akce', exact: true });
    assert.equal(await message.getByRole('button', { name: 'Odpovědět všem', exact: true }).count(), 0);
    await messageMore.click();
    assert.equal(await message.getByRole('button', { name: 'Odpovědět všem', exact: true }).count(), 1);
    const original = page.waitForEvent('download');
    await message.getByRole('button', { name: 'Stáhnout originál', exact: true }).click();
    assert.equal((await original).suggestedFilename(), `${incoming.id}.eml`);
    const pdfCard = page.getByRole('button', { name: /^program\.pdf/ });
    const imageCard = page.getByRole('button', { name: /^plánek sálu\.jpg/ });
    await pdfCard.scrollIntoViewIfNeeded();
    await pdfCard.locator('.attachment-thumbnail-page').waitFor();
    await imageCard.scrollIntoViewIfNeeded();
    await imageCard.locator('img').waitFor();
    await page.waitForFunction(() => Array.from(document.querySelectorAll('.message-attachments img')).filter((image) => image.naturalWidth > 0).length === 2);
    assert.equal(await page.getByRole('button', { name: /^pozvánka\.html/ }).locator('img').count(), 0);
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-zprava-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`), fullPage: true });
    const download = page.waitForEvent('download');
    await page.getByRole('button', { name: 'Stáhnout program.pdf', exact: true }).click();
    assert.equal((await download).suggestedFilename(), 'program.pdf');
    assert.equal(await page.getByRole('dialog', { name: 'program.pdf' }).count(), 0);
    await pdfCard.click();
    const pdfDialog = page.getByRole('dialog', { name: 'program.pdf' });
    await pdfDialog.getByRole('img', { name: 'Strana 1 z 2' }).waitFor();
    await page.waitForFunction(() => {
      const canvas = document.querySelector('.pdf-preview canvas');
      return canvas?.getContext('2d').getImageData(0, 0, 1, 1).data[3] > 0;
    });
    const pdfScroll = pdfDialog.getByRole('region', { name: 'Náhled PDF' });
    const closePreview = pdfDialog.getByRole('button', { name: 'Zavřít' });
    const closeTop = (await closePreview.boundingBox()).y;
    if (viewport.width < 500) {
      await pdfScroll.hover();
      await page.mouse.wheel(0, 900);
    } else {
      await pdfScroll.focus();
      await page.keyboard.press('End');
    }
    await page.waitForFunction(() => document.querySelector('.pdf-dialog .attachment-preview-body').scrollTop > 0);
    await pdfDialog.getByRole('img', { name: 'Strana 2 z 2' }).waitFor();
    await page.waitForFunction(() => {
      const canvas = document.querySelector('[data-pdf-page="2"] canvas');
      return canvas?.getContext('2d').getImageData(0, 0, 1, 1).data[3] > 0;
    });
    assert.equal((await closePreview.boundingBox()).y, closeTop);
    assert.equal(await pdfDialog.getByRole('button', { name: 'Další', exact: true }).count(), 0);
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-pdf-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`) });
    assert.ok(await pdfDialog.getByRole('button', { name: 'Předchozí příloha' }).isDisabled());
    await page.keyboard.press('ArrowLeft');
    assert.ok(await pdfDialog.isVisible());
    await page.keyboard.press('ArrowRight');
    const textDialog = page.getByRole('dialog', { name: 'poznámka.txt' });
    await textDialog.getByText('Registrace začíná v devět.', { exact: false }).waitFor();
    assert.equal(await page.evaluate(() => window.fixturePreviewScript), undefined);
    await textDialog.getByRole('button', { name: 'Další příloha' }).click();
    const unsafeDialog = page.getByRole('dialog', { name: 'pozvánka.html' });
    await unsafeDialog.getByText('Tento formát v prohlížeči otevřít nejde.', { exact: false }).waitFor();
    assert.equal(await page.evaluate(() => window.fixturePreviewScript), undefined);
    const activeDownload = page.waitForEvent('download');
    await unsafeDialog.getByRole('button', { name: 'Stáhnout', exact: true }).click();
    assert.equal((await activeDownload).suggestedFilename(), 'pozvánka.html');
    await page.keyboard.press('ArrowRight');
    const imageDialog = page.getByRole('dialog', { name: 'plánek sálu.jpg' });
    await imageDialog.getByRole('img', { name: 'plánek sálu.jpg' }).waitFor();
    assert.ok(await imageDialog.getByRole('button', { name: 'Další příloha' }).isDisabled());
    await page.keyboard.press('ArrowRight');
    assert.ok(await imageDialog.isVisible());
    await imageDialog.getByRole('button', { name: 'Předchozí příloha' }).click();
    await unsafeDialog.waitFor();
    await page.keyboard.press('Escape');
    await unsafeDialog.waitFor({ state: 'hidden' });
    assert.ok(await pdfCard.evaluate((element) => element === document.activeElement));
    await imageCard.click();
    await page.waitForFunction(() => document.querySelector('.attachment-preview-body img')?.naturalWidth > 384);
    const imageArea = imageDialog.locator('.image-area');
    const actualSize = imageDialog.getByRole('button', { name: '100 %', exact: true });
    await actualSize.waitFor();
    const fits = () => imageArea.evaluate((area) => area.scrollWidth <= area.clientWidth && area.scrollHeight <= area.clientHeight);
    assert.ok(await fits());
    await actualSize.press('Enter');
    const fitImage = imageDialog.getByRole('button', { name: 'Přizpůsobit' });
    await fitImage.waitFor();
    assert.equal(await fits(), false);
    assert.ok(await imageDialog.getByRole('img').evaluate((image) =>
      image.clientWidth === image.naturalWidth && image.clientHeight === image.naturalHeight));
    await fitImage.click();
    await actualSize.waitFor();
    assert.ok(await fits());
    if (desktop) {
      const { x, y, height } = await imageDialog.boundingBox();
      const middle = y + height / 2;
      await page.mouse.move(x + 10, middle);
      await page.mouse.down();
      await page.mouse.move(x / 2, middle);
      await page.mouse.up();
      assert.equal(await imageDialog.isVisible(), true);
      await page.mouse.click(x / 2, middle);
      await imageDialog.waitFor({ state: 'hidden' });
      assert.equal(await imageCard.evaluate((element) => element === document.activeElement), true);
    } else {
      await imageDialog.getByRole('button', { name: 'Zavřít' }).click();
    }
    const backToMessages = page.getByRole('button', { name: 'Zpět na zprávy' });
    assert.equal(await backToMessages.locator('svg[aria-hidden="true"]').count(), 1);
    await backToMessages.click();
    await page.locator('table.message-list').waitFor();
    const nextMail = { ...liveReply, id: '9171b929-3fe0-440d-a4b3-e556c6f3e652',
      subject: 'Rozpis směn', threadId: 'aa71b929-3fe0-440d-a4b3-e556c6f3e652' };
    newMail = [nextMail];
    await page.clock.runFor(16_000);
    const arrivingRow = page.getByRole('row').filter({ hasText: 'Rozpis směn' });
    await arrivingRow.waitFor();
    assert.match(await arrivingRow.getAttribute('class'), /unread/u);
    await selectedMailbox.getByText('1', { exact: true }).waitFor();
    await page.getByRole('button', { name: /Podklady k programu/ }).click();
    await page.getByRole('heading', { name: 'Podklady k programu', exact: true }).waitFor();
    newMail = [liveReply];
    await page.clock.runFor(16_000);
    await page.locator('.thread-mail').nth(1).waitFor();
    const received = page.locator('.thread-mail iframe').last().contentFrame().getByText('Doplněné informace.', { exact: true });
    assert.equal(await received.count(), 0);
    await page.locator('.thread-mail').nth(1).locator('.thread-summary').press('Enter');
    await received.waitFor();
    await page.getByRole('button', { name: 'Zpět na zprávy' }).click();
    await arrivingRow.waitFor({ state: 'hidden' });
    assert.equal(newMail[0].read, true);
    openedMail = { ...openedMail, read: true, readByViewer: false };
    const markConversationRead = page.waitForResponse((response) => {
      if (!response.ok() || !response.url().endsWith('/rpc/webmail')) return false;
      const request = response.request().postDataJSON();
      return request?.p_action === 'update' && request.p_data?.read === true;
    });
    await page.getByRole('button', { name: /Podklady k programu/ }).click();
    const readConversation = (await markConversationRead).request().postDataJSON().p_data;
    assert.equal(readConversation.mailboxId, second.id);
    assert.deepEqual(readConversation.ids, [incoming.id]);
    assert.equal(openedMail.readByViewer, true);
    assert.equal(newMail[0].read, true);
    await page.getByRole('button', { name: 'Zpět na zprávy' }).click();
    await page.context().setOffline(true);
    await page.waitForFunction(() => !navigator.onLine);
    newMail = [nextMail];
    const reconnect = page.waitForResponse((response) => {
      if (!response.ok() || !response.url().endsWith('/rpc/webmail')) return false;
      const request = response.request().postDataJSON();
      return request?.p_action === 'list_snapshot' && request.p_data?.mailboxId === second.id
        && request.p_data?.folder === 'inbox';
    });
    await page.context().setOffline(false);
    await reconnect;
    await arrivingRow.waitFor({ timeout: 3000 });
    newMail = [];
    const originalForward = openedMail;
    const inlineOriginal = { ...incoming.attachments.at(-1), type: 'image/jpeg', cid: 'mapa%40sal@example.org' };
    openedMail = { ...openedMail, text: '', bcc: ['private@example.org'],
      attachments: [...incoming.attachments.slice(0, -1), inlineOriginal], html: '<!-- poznámka šablony -->' +
      '<table cellspacing="0"><tr><td style="padding: 8px"><strong>Důležité informace</strong></td></tr></table>' +
      '<img src="https://images.example.org/forwarded-banner.png" alt="Pozvánka pořadatele">' +
      '<img src="cid:mapa%2540sal%40example.org" alt="Mapa sálu">' };
    await page.getByRole('button', { name: /Podklady k programu/ }).click();
    await pdfCard.scrollIntoViewIfNeeded();
    await pdfCard.locator('.attachment-thumbnail-page').waitFor();
    const releaseFile = Promise.withResolvers();
    const fetchStarted = Promise.withResolvers();
    const forwardFile = `**/mail-api/files/**/${incoming.attachments[0].id}`;
    await page.route(forwardFile, async (route) => {
      fetchStarted.resolve();
      await releaseFile.promise;
      await route.continue();
    }, { times: 1 });
    const forwardSaved = page.waitForResponse((response) => response.url().endsWith('/rpc/webmail') &&
      response.request().postDataJSON()?.p_action === 'save');
    await replyBar.getByRole('button', { name: 'Přeposlat' }).click();
    await fetchStarted.promise;
    if (!desktop) await backToMessages.click();
    await chooseMailbox(first);
    releaseFile.resolve();
    const forwarded = await (await forwardSaved).json();
    assert.match(forwarded.text, /Důležité informace/);
    assert.match(forwarded.text, /Od: Jana z programu <jana@example\.org>\nDatum: .+\nPředmět: Podklady k programu\nKomu: prednasky@example\.org\nKopie: koordinace@example\.org/);
    assert.match(forwarded.text, /Pozvánka pořadatele Mapa sálu/);
    assert.match(forwarded.html, /<table cellspacing="0">[\s\S]*forwarded-banner\.png/);
    const inlineCopy = forwarded.attachments.find((file) => file.name === inlineOriginal.name);
    assert.ok(inlineCopy?.cid);
    assert.ok(forwarded.html.includes(`src="cid:${inlineCopy.cid}"`));
    assert.doesNotMatch(forwarded.text + forwarded.html, /private@example\.org/);
    assert.doesNotMatch(forwarded.html, /poznámka šablony/);
    openedMail = originalForward;
    await page.getByText('Tady zatím žádné zprávy nejsou.').waitFor();
    assert.equal(await page.getByRole('button', { name: /Podklady k programu/ }).count(), 0);
    await chooseMailbox(second);
    await page.locator('table.message-list').getByRole('button', { name: /Podklady k programu/ }).click();
    await replyBar.getByRole('button', { name: 'Přeposlat' }).click();
    await page.locator('.composer').getByText('program.pdf', { exact: true }).waitFor();
    await page.getByLabel('Text zprávy').locator('strong').getByText('Důležité informace').waitFor();
    await page.getByRole('button', { name: 'Zavřít' }).click();

    await replyBar.getByRole('button', { name: 'Odpovědět všem', exact: true }).click();
    const inlineEditor = page.locator('.draft-window.inline .tiptap');
    await inlineEditor.waitFor();
    const reply = page.locator('.composer');
    if (!desktop) {
      await assertFullWindow(page, page.getByRole('dialog'));
      assert.equal(await reply.getByLabel('Předmět', { exact: true }).inputValue(), 'Re: Podklady k programu');
    } else {
      const widths = await page.locator('.thread-reply .composer').evaluate((form) => ({
        actual: form.getBoundingClientRect().width,
        available: form.closest('.thread-reply').firstElementChild.getBoundingClientRect().width,
        cap: 60 * parseFloat(getComputedStyle(document.documentElement).fontSize),
      }));
      assert.ok(Math.abs(widths.actual - Math.min(widths.available, widths.cap)) < 1, JSON.stringify(widths));
      assert.equal(await page.getByRole('dialog').count(), 0);
      const replyAddresses = reply.getByRole('button', { name: /Komu.*program@example\.org/ });
      assert.equal(await replyAddresses.getAttribute('aria-expanded'), 'false');
      assert.equal(await replyBar.isVisible(), false);
      assert.equal(await reply.getByLabel('Předmět', { exact: true }).isVisible(), false);
    }
    await page.waitForFunction(() => document.activeElement?.getAttribute('aria-label') === 'Text zprávy');
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-odpoved-kompaktni-${desktop ? 'desktop' : 'mobil'}.png`) });
    if (desktop) {
      const replyAddresses = reply.getByRole('button', { name: /Komu.*program@example\.org/ });
      await replyAddresses.click();
      assert.equal(await replyAddresses.getAttribute('aria-expanded'), 'true');
      assert.equal(await reply.getByLabel('Předmět', { exact: true }).inputValue(), 'Re: Podklady k programu');
      await replyAddresses.click();
      assert.equal(await reply.getByLabel('Předmět', { exact: true }).isVisible(), false);
    }
    await page.evaluate(() => new Promise((resolve) => setTimeout(resolve, 750)));
    assert.equal([...drafts.values()].some((item) => item.replyToId === incoming.id && item.folder === 'drafts'), false);
    const replyEditor = reply.getByLabel('Text zprávy');
    const quote = reply.locator('details.reply-quote');
    await quote.locator('summary').waitFor();
    assert.equal(await quote.getAttribute('open'), null);
    assert.doesNotMatch(await replyEditor.textContent(), /Důležité informace/);
    await quote.locator('summary').click();
    await quote.locator('iframe').contentFrame().locator('strong').getByText('Důležité informace').waitFor();
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-odpoved-${desktop ? 'desktop' : 'mobil'}.png`) });
    await replyEditor.fill('Děkuji za podklady k programu.');
    await reply.getByText('Uloženo', { exact: true }).waitFor();
    const savedReply = [...drafts.values()].find((item) => item.subject === 'Re: Podklady k programu' && item.folder === 'drafts');
    const editorNode = await inlineEditor.elementHandle();
    if (desktop) await backToMessages.click();
    else await replyEditor.press('Escape');
    await page.locator('.compose-dock .draft-window.minimized').waitFor();
    if (desktop) await page.locator('table.message-list').getByRole('button', { name: /Podklady k programu/ }).click();
    else {
      await page.setViewportSize({ width: 320, height: 540 });
      await assertReaderFooter(page);
      if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'webmail-zprava-s-konceptem-mobil.png') });
      await replyBar.getByRole('button', { name: 'Odpovědět všem', exact: true }).click();
    }
    await inlineEditor.waitFor();
    assert.ok(await inlineEditor.evaluate((node, before) => node === before, editorNode));
    if (!desktop) await page.setViewportSize({ width: 900, height: 844 });
    await page.locator('.thread .draft-window.inline .tiptap').waitFor();
    await page.locator('.mail-meta').getByRole('button', { name: 'Další akce', exact: true }).click();
    await page.locator('.mail-meta').getByRole('button', { name: 'Odpovědět všem', exact: true }).click();
    assert.equal(await page.locator('.composer').count(), 1);
    await reply.getByRole('button', { name: 'Otevřít v okně', exact: true }).press('Enter');
    const poppedOut = page.locator('.compose-dock .draft-window.docked .tiptap');
    await poppedOut.waitFor();
    assert.ok(await poppedOut.evaluate((node, before) => node === before && node === document.activeElement, editorNode));
    assert.equal(await poppedOut.textContent(), 'Děkuji za podklady k programu.');
    assert.equal(await page.locator('.composer').count(), 1);
    if (!desktop) await page.setViewportSize(viewport);
    assert.equal(savedReply.replyToId, incoming.id);
    assert.equal(savedReply.threadId, incoming.threadId);
    assert.deepEqual(savedReply.to, ['program@example.org']);
    assert.deepEqual(savedReply.cc, ['koordinace@example.org']);
    assert.deepEqual(savedReply.bcc, []);
    assert.match(savedReply.html, /<blockquote[^>]*type="cite"[\s\S]*<strong>Důležité informace<\/strong>/u);
    assert.match(savedReply.text, /Děkuji za podklady k programu\.[\s\S]*> Důležité informace/u);
    await reply.getByRole('button', { name: 'Zavřít', exact: true }).click();

    if (!desktop) {
      await backToMessages.click();
      await page.getByRole('button', { name: 'Složky' }).click();
    }
    await page.getByRole('button', { name: 'Koncepty', exact: true }).click();
    await page.getByRole('button', { name: /Re: Podklady k programu/ }).click();
    await quote.locator('summary').waitFor();
    assert.equal(await quote.getAttribute('open'), null);
    assert.match(await replyEditor.textContent(), /Děkuji za podklady k programu/);
    assert.doesNotMatch(await replyEditor.textContent(), /Důležité informace/);
    await reply.getByRole('button', { name: 'Odeslat', exact: true }).click();
    await reply.waitFor({ state: 'hidden' });
    assert.equal(sends.at(-1).html, savedReply.html);
    assert.equal(sends.at(-1).text, savedReply.text);
    assert.equal(sends.at(-1).replyToId, incoming.id);

    if (!desktop) await page.getByRole('button', { name: 'Složky' }).click();
    await page.getByRole('button', { name: 'Doručené', exact: true }).click();
    await page.getByRole('button', { name: /Podklady k programu/ }).click();
    await page.locator('.mail-meta').getByRole('button', { name: 'Odpovědět', exact: true }).click();
    await inlineEditor.waitFor();
    await reply.getByRole('button', { name: 'Formátování zprávy' }).click();
    const replyHtmlToggle = reply.getByRole('group', { name: 'Formátování zprávy' })
      .getByRole('button', { name: 'Upravit HTML zprávy', exact: true });
    await replyHtmlToggle.click();
    const replySource = reply.getByRole('textbox', { name: 'HTML zprávy', exact: true });
    assert.doesNotMatch(await replySource.inputValue(), /Důležité informace/);
    await quote.locator('summary').click();
    await quote.getByRole('button', { name: 'Odstranit citaci', exact: true }).click();
    await quote.waitFor({ state: 'hidden' });
    await replyHtmlToggle.click();
    await replyEditor.fill('Děkuji, potvrzeno.');
    await reply.getByText('Uloženo', { exact: true }).waitFor();
    const unquoted = [...drafts.values()].find((item) => item.subject === 'Re: Podklady k programu' && item.folder === 'drafts');
    assert.deepEqual(unquoted.cc, []);
    assert.doesNotMatch(unquoted.html, /Důležité informace/);
    assert.doesNotMatch(unquoted.text, /Důležité informace/);
    await reply.getByRole('button', { name: 'Zahodit koncept', exact: true }).click();
    await reply.getByRole('group', { name: /Zahodit koncept/ })
      .getByRole('button', { name: 'Zahodit koncept', exact: true }).click();
    await reply.waitFor({ state: 'hidden' });

    // The accepted reply must be visible even with the next thread read blocked.
    await replyBar.getByRole('button', { name: 'Odpovědět', exact: true }).click();
    await inlineEditor.fill('V sobotu se uvidíme.');
    const releaseThread = Promise.withResolvers();
    threadBarrier = releaseThread.promise;
    try {
      await reply.getByRole('button', { name: 'Odeslat', exact: true }).click();
      await reply.waitFor({ state: 'hidden' });
      const submitted = page.locator('.thread-mail').last();
      await submitted.getByText('Odesílá se', { exact: true }).waitFor({ timeout: 3000 });
      assert.equal(await submitted.getByRole('button', { name: 'Vrátit do konceptů' }).count(), 0);
      assert.equal(await submitted.locator('.reader-sender strong').textContent(), 'Já');
      assert.equal(await submitted.locator('.own-message-mark').getAttribute('aria-label'), 'Moje zpráva');
      assert.equal(await submitted.locator('.message-author').count(), 0);
      assert.equal(await page.getByText('Odpovězeno', { exact: true }).count(), 0);
      await submitted.locator('iframe').contentFrame().getByText('V sobotu se uvidíme.', { exact: true }).waitFor();
      assert.equal(await page.locator('.thread-mail').count(), 2);
      submittedReplies = [{ ...sends.at(-1), author: ownUser.name, folder: 'sent', status: 'sent', read: true }];
      drafts.set(submittedReplies[0].id, submittedReplies[0]);
    } finally {
      threadBarrier = undefined;
      releaseThread.resolve();
    }
    await page.locator('.thread-mail').last().getByText('Přijato službou SES', { exact: true }).waitFor();
    await page.locator('.thread-mail').last().getByText('Odeslal/a Petr Dvořák', { exact: true }).waitFor();
    assert.equal(await page.locator('.thread-mail').count(), 2);
    await page.locator('.thread-mail').first().getByText('Odpovězeno', { exact: true }).waitFor();
    assert.equal(await page.locator('.thread-mail').last().getByText('Odpovězeno', { exact: true }).count(), 0);

    const refreshedInbox = page.waitForRequest((request) => {
      if (!request.url().endsWith('/rpc/webmail')) return false;
      const body = request.postDataJSON();
      return body?.p_action === 'list_snapshot' && body.p_data?.folder === 'inbox' && body.p_data?.conversations === true;
    });
    await backToMessages.click();
    await refreshedInbox;
    const answeredRow = page.getByRole('button', { name: /Podklady k programu.*Odpovězeno/ });
    await answeredRow.waitFor();
    if (desktop) await answeredRow.click();
    submittedReplies = [];

    const activeEditor = page.locator('.draft-window.docked:visible');
    await page.getByRole('button', { name: 'Napsat zprávu' }).click();
    await activeEditor.getByLabel('Předmět').fill('Poznámky k programu');
    await activeEditor.getByLabel('Text zprávy').fill('Podklady pro sobotní setkání.');
    if (viewport.width >= 500) {
      assert.equal(await page.locator('main.workspace').getAttribute('inert'), null);
      assert.equal(await activeEditor.getByRole('button', { name: /Přesunout koncept/ }).count(), 0);
      await activeEditor.getByRole('heading', { name: 'Poznámky k programu' }).waitFor();
      const expand = activeEditor.getByRole('button', { name: 'Zvětšit koncept Poznámky k programu' });
      assert.ok((await expand.boundingBox()).width <= 44);
      assert.equal(await expand.locator('svg').count(), 1);
      await expand.click();
      const enlarged = page.getByRole('dialog', { name: 'Poznámky k programu' });
      await assertFullWindow(page, enlarged);
      const desktopEditor = await enlarged.getByLabel('Text zprávy').boundingBox();
      assert.ok(desktopEditor && desktopEditor.height > 300);
      if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'webmail-koncept-fullscreen-desktop.png') });
      await enlarged.getByRole('button', { name: 'Sbalit koncept' }).click();
      await page.getByRole('button', { name: 'Otevřít koncept Poznámky k programu' }).click();
      await assertFullWindow(page, enlarged);
      await enlarged.getByRole('button', { name: 'Zmenšit koncept Poznámky k programu' }).click();
      await activeEditor.waitFor();
    } else {
      const mobileEditor = page.getByRole('dialog', { name: 'Poznámky k programu' });
      await assertFullWindow(page, mobileEditor);
      assert.notEqual(await page.locator('main.workspace').getAttribute('inert'), null);
      assert.equal(await mobileEditor.getByRole('button', { name: 'Zvětšit koncept' }).count(), 0);
      await page.setViewportSize({ width: 320, height: 640 });
      await mobileEditor.getByRole('button', { name: 'Sbalit koncept' }).click();
      const compactTab = page.getByRole('button', { name: 'Otevřít koncept Poznámky k programu' });
      assert.ok((await compactTab.boundingBox()).width > 200);
      await compactTab.click();
      await assertFullWindow(page, mobileEditor);
      await page.setViewportSize(viewport);
    }
    await activeEditor.getByText('Uloženo', { exact: true }).waitFor();
    await activeEditor.getByRole('button', { name: 'Sbalit koncept' }).click();
    const firstDraft = page.locator('.draft-window.minimized').filter({ hasText: 'Poznámky k programu' });
    await firstDraft.waitFor();
    if (viewport.width < 500) await page.getByRole('button', { name: 'Složky' }).click();
    await page.getByRole('button', { name: 'Napsat zprávu' }).click();
    await activeEditor.getByLabel('Předmět').fill('Doplnění k registraci');
    await activeEditor.getByLabel('Text zprávy').fill('Dobrý den, registrace bude otevřená od devíti hodin.');
    if (viewport.width >= 500) await activeEditor.getByRole('button', { name: 'Zvětšit koncept Doplnění k registraci' }).click();
    const secondDialog = page.getByRole('dialog', { name: 'Doplnění k registraci' });
    await assertFullWindow(page, secondDialog);
    const openFirstDraft = firstDraft.getByRole('button', { name: 'Otevřít koncept Poznámky k programu' });
    await openFirstDraft.waitFor();
    const updatedSecondText = 'Dobrý den, registrace bude otevřená od devíti hodin. Těšíme se na vás.';
    await secondDialog.locator('.draft-window:not(.minimized)').getByText('Uloženo', { exact: true }).waitFor();
    await secondDialog.locator('.draft-window:not(.minimized)').getByLabel('Text zprávy').fill(updatedSecondText);
    unavailableDraftRead = [...drafts.values()].filter((item) => item.subject === 'Poznámky k programu').at(-1)?.id;
    assert.ok(unavailableDraftRead);
    await page.reload();
    await selectedMailbox.getByText(second.address, { exact: true }).waitFor();
    await assertFullWindow(page, secondDialog);
    assert.equal(await openFirstDraft.isVisible(), false);
    unavailableDraftRead = '';
    await page.evaluate(() => window.dispatchEvent(new Event('online')));
    await openFirstDraft.waitFor();
    assert.equal(await secondDialog.locator('.draft-window:not(.minimized)').getByLabel('Text zprávy').textContent(), updatedSecondText);
    assert.equal(await page.locator('.draft-window:visible').count(), 2);
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-obnoveny-rozepsany-koncept-${desktop ? 'desktop' : 'mobil'}.png`) });
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-koncept-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`) });
    await openFirstDraft.click();
    assert.equal(await activeEditor.getByLabel('Předmět').inputValue(), 'Poznámky k programu');
    await activeEditor.getByLabel('Text zprávy').focus();
    const openSecondDraft = page.getByRole('button', { name: 'Otevřít koncept Doplnění k registraci' });
    await openSecondDraft.click();
    await assertFullWindow(page, secondDialog);
    const secondEditor = secondDialog.locator('.draft-window:not(.minimized)');
    assert.equal(await secondEditor.getByLabel('Text zprávy').textContent(), updatedSecondText);
    await secondEditor.getByRole('button', { name: 'Sbalit koncept' }).click();
    assert.equal(await page.locator('.draft-window.minimized:visible').count(), 2);
    const savedSecondId = [...drafts.values()].filter((item) => item.subject === 'Doplnění k registraci').at(-1)?.id;
    assert.ok(savedSecondId);
    await searchForm.getByRole('searchbox').fill('Doplnění k registraci');
    await searchForm.getByRole('button', { name: 'Hledat', exact: true }).click();
    const existingDraft = page.locator(`[data-message-id="${savedSecondId}"]`);
    await existingDraft.getByText('Rozepsaná zpráva', { exact: true }).waitFor();
    await existingDraft.click();
    assert.equal(await page.locator('.draft-window:visible').count(), 2);
    await assertFullWindow(page, secondDialog);
    await secondEditor.getByRole('button', { name: 'Zavřít' }).click();
    await searchForm.getByRole('button', { name: 'Zrušit hledání', exact: true }).click();
    await firstDraft.getByRole('button', { name: 'Otevřít koncept Poznámky k programu' }).press('Enter');
    assert.equal(await activeEditor.getByLabel('Předmět').inputValue(), 'Poznámky k programu');
    assert.equal(await activeEditor.getByLabel('Text zprávy').textContent(), 'Podklady pro sobotní setkání.');
    await page.waitForFunction(() => document.activeElement?.getAttribute('aria-label') === 'Text zprávy');
    await activeEditor.getByRole('button', { name: 'Sbalit koncept' }).click();
    if (viewport.width < 500) await page.getByRole('button', { name: 'Složky' }).click();
    await page.getByRole('button', { name: 'Napsat zprávu' }).click();
    if (viewport.width >= 500) await activeEditor.getByRole('button', { name: /Zvětšit koncept/ }).click();
    const currentDialog = page.getByRole('dialog');
    await currentDialog.getByRole('button', { name: 'Zavřít koncept Poznámky k programu' }).click();
    await firstDraft.waitFor({ state: 'hidden' });
    await page.waitForFunction(() => document.activeElement?.matches('.draft-window:not(.minimized) .compose-heading h2'));
    if (viewport.width >= 500) await currentDialog.getByRole('button', { name: /Zmenšit koncept/ }).click();
    await activeEditor.locator('.sender-address').getByText(second.address, { exact: true }).waitFor();
    assert.equal(await activeEditor.getByRole('combobox', { name: 'Od', exact: true }).count(), 0);
    await activeEditor.getByRole('button', { name: 'Zahodit koncept', exact: true }).click();
    await activeEditor.waitFor({ state: 'hidden' });
    if (viewport.width < 500) await page.getByRole('button', { name: 'Složky' }).click();
    await page.getByRole('button', { name: 'Napsat zprávu' }).click();
    const throwaway = 'Ověření zahození ' + viewport.width;
    await activeEditor.getByLabel('Předmět').fill(throwaway);
    const discard = activeEditor.getByRole('button', { name: 'Zahodit koncept', exact: true });
    const confirmation = activeEditor.getByRole('group', { name: 'Zahodit koncept „' + throwaway + '“?' });
    await discard.click();
    await confirmation.getByText(/Tento koncept není uložený/).waitFor();
    await page.evaluate(() => window.dispatchEvent(new Event('online')));
    assert.equal([...drafts.values()].some(({ subject }) => subject === throwaway), false);
    const cancelDiscard = confirmation.getByRole('button', { name: 'Zrušit', exact: true });
    assert.equal(await cancelDiscard.evaluate((element) => element === document.activeElement), true);
    await cancelDiscard.click();
    assert.equal(await activeEditor.getByLabel('Předmět').inputValue(), throwaway);
    await activeEditor.getByText('Uloženo', { exact: true }).waitFor();
    // A concurrent edit forces a snapshot copy before replacing local content.
    const originalDraft = [...drafts.values()].find((item) => item.subject === throwaway);
    drafts.set(originalDraft.id, { ...originalDraft, revision: originalDraft.revision + 1 });
    const copySubject = 'Místní verze ' + viewport.width;
    await activeEditor.getByLabel('Předmět').fill(copySubject);
    const useServer = activeEditor.getByRole('button', { name: 'Načíst serverovou verzi' });
    await useServer.waitFor();
    const releaseCopy = Promise.withResolvers();
    copyBarrier = releaseCopy.promise;
    try {
      const copying = page.waitForRequest((request) => request.url().endsWith('/rest/v1/rpc/webmail') &&
        request.postDataJSON()?.p_action === 'save' && request.postDataJSON()?.p_data?.subject === copySubject);
      await useServer.click();
      await copying;
      await activeEditor.locator('.tiptap[contenteditable="false"]').waitFor();
      assert.equal(await activeEditor.getByLabel('Předmět').isDisabled(), true);
      assert.equal(await activeEditor.locator('input[type="file"]').first().isDisabled(), true);
      assert.equal(await useServer.isDisabled(), true);
    } finally {
      releaseCopy.resolve();
      copyBarrier = undefined;
    }
    await useServer.waitFor({ state: 'hidden' });
    await activeEditor.locator('.tiptap[contenteditable="true"]').waitFor();
    assert.equal(await activeEditor.getByLabel('Předmět').inputValue(), throwaway);
    assert.equal([...drafts.values()].filter((item) => item.subject === copySubject).length, 1);
    await discard.click();
    await confirmation.getByText('Zahodit koncept?', { exact: true }).waitFor();
    await confirmation.getByText(/obnovit z Koše/).waitFor();
    assert.equal(await activeEditor.locator('.compose-footer-row').isVisible(), false);
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-zahozeni-konceptu-${desktop ? 'desktop' : 'mobil'}.png`) });
    denyNextDiscard = true;
    await confirmation.getByRole('button', { name: 'Zahodit koncept', exact: true }).click();
    await activeEditor.getByText(/K této operaci nemáte oprávnění/).waitFor();
    assert.equal(await activeEditor.getByLabel('Předmět').isEnabled(), true);
    await discard.click();
    loseNextDiscard = true;
    await confirmation.getByRole('button', { name: 'Zahodit koncept', exact: true }).click();
    await activeEditor.getByRole('button', { name: 'Ověřit zahození' }).click();
    await activeEditor.waitFor({ state: 'hidden' });
    const trashed = [...drafts.values()].filter((item) => item.subject === throwaway);
    assert.equal(trashed.length, 1);
    assert.equal(trashed[0].folder, 'trash');
    if (viewport.width < 500) await page.getByRole('button', { name: 'Složky' }).click();
    await page.getByRole('button', { name: 'Koš', exact: true }).click();
    await page.getByRole('button', { name: new RegExp(throwaway) }).click();
    const restoreDraft = page.getByRole('button', { name: 'Obnovit do konceptů' });
    await restoreDraft.waitFor();
    assert.equal(await replyBar.getByRole('button').count(), 0);
    await restoreDraft.click();
    await page.waitForFunction(() => !document.querySelector('.panel.thread'));
    assert.equal(drafts.get(trashed[0].id)?.folder, 'drafts');
    if (viewport.width < 500) await page.getByRole('button', { name: 'Složky' }).click();
    await page.getByRole('button', { name: 'Napsat zprávu' }).click();
    const to = page.getByRole('combobox', { name: 'Komu', exact: true });
    await to.fill('novak jana');
    await page.getByRole('option', { name: /Jana Nováková.*Účastníci/ }).waitFor();
    await page.getByRole('option', { name: /Jana Nováková/ }).getByText('Administrátor aplikace', { exact: true }).waitFor();
    await page.getByRole('option', { name: /Jana Nováková/ }).getByText('Program · Správce organizace', { exact: true }).waitFor();
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-adresati-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`) });
    await to.press('ArrowDown');
    await to.press('Enter');
    assert.equal(await to.inputValue(), '');
    await activeEditor.getByRole('button', { name: 'Odebrat jana@example.org' }).waitFor();
    assert.equal(await activeEditor.getByText('Administrátor aplikace', { exact: true }).count(), 0);
    await to.evaluate((field) => {
      const clipboardData = new DataTransfer();
      clipboardData.setData('text/plain', 'Petr Dvořák <petr@example.org>; kontrola@example.org');
      field.dispatchEvent(new ClipboardEvent('paste', { clipboardData, bubbles: true, cancelable: true }));
    });
    await activeEditor.getByRole('button', { name: 'Odebrat petr@example.org' }).waitFor();
    const removable = activeEditor.getByRole('button', { name: 'Odebrat kontrola@example.org' });
    await removable.waitFor();
    await to.press('Backspace');
    assert.equal(await removable.evaluate((element) => element === document.activeElement), true);
    await removable.press('Delete');
    await removable.waitFor({ state: 'hidden' });
    await page.getByRole('button', { name: 'Přidat kopii' }).click();
    const cc = page.getByRole('combobox', { name: 'Kopie', exact: true });
    await cc.fill('ev');
    await page.getByRole('option', { name: /eva@example.org.*Historie pošty/ }).click();
    const bcc = page.getByRole('combobox', { name: 'Skrytá kopie', exact: true });
    await bcc.fill('kar');
    await page.getByRole('option', { name: /karel@example.org/ }).click();
    await to.fill('karel@example.org');
    await to.press('Enter');
    await activeEditor.getByText('Tato adresa už je mezi adresáty.').waitFor();
    assert.equal(await activeEditor.getByRole('button', { name: 'Odebrat karel@example.org' }).count(), 1);
    await activeEditor.getByRole('button', { name: 'Vymazat rozepsaného adresáta v poli Komu' }).click();
    const sendsBefore = sends.length;
    await to.fill('Rozepsané hledání');
    await activeEditor.getByRole('button', { name: 'Odeslat', exact: true }).click();
    await activeEditor.getByText('Vyberte kontakt nebo zadejte platnou e-mailovou adresu.').waitFor();
    assert.equal(sends.length, sendsBefore);
    await activeEditor.getByRole('button', { name: 'Zavřít', exact: true }).click();
    assert.equal(await to.inputValue(), 'Rozepsané hledání');
    await activeEditor.getByRole('button', { name: 'Vymazat rozepsaného adresáta v poli Komu' }).click();
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-stitky-adresatu-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`) });
    await page.getByLabel('Předmět', { exact: true }).fill('Program na Velehradě');
    const body = page.getByLabel('Text zprávy');
    const introduction = 'Dobrý den, posílám podklady k programu.';
    await body.fill(introduction);
    await body.press('ControlOrMeta+a');
    const formatting = activeEditor.getByRole('button', { name: 'Formátování zprávy' });
    const bold = activeEditor.getByRole('button', { name: 'Tučně' });
    assert.equal(await bold.isVisible(), false);
    await formatting.click();
    await bold.click();
    const preview = await page.evaluate(() => {
      const canvas = document.createElement('canvas');
      canvas.width = 284;
      canvas.height = 68;
      const ctx = canvas.getContext('2d');
      ctx.fillStyle = '#eaf2fe';
      ctx.fillRect(0, 0, canvas.width, canvas.height);
      ctx.fillStyle = '#143661';
      ctx.font = 'bold 16px system-ui';
      ctx.fillText('Setkání absolventů', 14, 28);
      ctx.font = '14px system-ui';
      ctx.fillText('Sobota, 14.00 · Hlavní sál', 14, 50);
      return canvas.toDataURL('image/png').split(',')[1];
    });
    const addImage = activeEditor.getByRole('button', { name: '+ Obrázek', exact: true });
    await addImage.click();
    const imageDrop = activeEditor.locator('.rich-text-image-drop');
    await imageDrop.getByText('Přetáhněte sem obrázky').waitFor();
    await imageDrop.evaluate((element, base64) => {
      const bytes = Uint8Array.from(atob(base64), char => char.charCodeAt(0));
      const dataTransfer = new DataTransfer();
      dataTransfer.items.add(new File([bytes], 'detail.png', { type: 'image/png' }));
      element.dispatchEvent(new DragEvent('dragover', { bubbles: true, cancelable: true, dataTransfer }));
    }, preview);
    await activeEditor.locator('.rich-text-image-drop[data-drag-active="true"]').waitFor();
    await imageDrop.evaluate((element, base64) => {
      const bytes = Uint8Array.from(atob(base64), char => char.charCodeAt(0));
      const dataTransfer = new DataTransfer();
      dataTransfer.items.add(new File([bytes], 'detail.png', { type: 'image/png' }));
      element.dispatchEvent(new DragEvent('drop', { bubbles: true, cancelable: true, dataTransfer }));
    }, preview);
    await imageDrop.waitFor({ state: 'hidden' });
    await body.locator('strong').getByText(introduction).waitFor();
    await body.locator('img[src^="data:image/png"]').waitFor();
    await page.getByText('Uloženo', { exact: true }).waitFor();
    await page.getByLabel('Předmět', { exact: true }).click();
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`), fullPage: true });
    const htmlToggle = activeEditor.getByRole('group', { name: 'Formátování zprávy' })
      .getByRole('button', { name: 'Upravit HTML zprávy', exact: true });
    const htmlEditor = activeEditor.getByRole('textbox', { name: 'HTML zprávy', exact: true });
    if (!desktop) {
      await page.setViewportSize({ width: 320, height: 760 });
      assert.ok(await activeEditor.evaluate((window) => {
        const { left, right } = window.getBoundingClientRect();
        return Array.from(window.querySelectorAll('.compose-controls button, .compose-footer-row button, .toolbar button')).every((button) => {
          const box = button.getBoundingClientRect();
          return !box.width || (box.left >= left - 1 && box.right <= right + 1);
        });
      }));
    }
    await htmlToggle.click();
    assert.ok((await htmlEditor.inputValue()).includes(`cid:${uploads.at(-1).attachment.cid}`));
    await htmlEditor.fill(`${await htmlEditor.inputValue()}<p>Pozvánka pro účastníky.</p>`);
    await htmlToggle.click();
    await body.getByText('Pozvánka pro účastníky.', { exact: true }).waitFor();
    await body.locator('img[src^="data:image/png"]').waitFor();
    await page.getByRole('button', { name: 'Zavřít' }).click();
    await chooseMailbox(first);
    await chooseMailbox(second);
    if (viewport.width < 500) await page.getByRole('button', { name: 'Složky' }).click();
    await page.getByRole('button', { name: 'Koncepty' }).click();
    const releasePreview = Promise.withResolvers();
    const imageFile = `**/mail-api/files/**/${uploads.at(-1).attachment.id}?inline=1`;
    await page.route(imageFile, async (route) => {
      await releasePreview.promise;
      await route.continue();
    }, { times: 1 });
    const imageReadStarted = page.waitForRequest(imageFile);
    await page.getByRole('button', { name: /Program na Velehradě/ }).click();
    assert.equal(await page.getByLabel('Předmět', { exact: true }).inputValue(), 'Program na Velehradě');
    await imageReadStarted;
    await body.press('ControlOrMeta+Home');
    await page.keyboard.type('Aktualizace: ');
    releasePreview.resolve();
    await body.locator('img[src^="data:image/png"]').waitFor();
    const originalCid = uploads.at(-1).attachment.cid;
    await formatting.click();
    await htmlToggle.click();
    await htmlEditor.fill(`${await htmlEditor.inputValue()}
      <div>Program dne<p>Podrobnosti</p></div>
      <span style="display: none">Nezobrazovat</span>
      <table>
        <tr><th colspan="2" style="text-align: left; unknown-property: example">Program</th></tr>
        <tr>
          <th>Začátek</th>
          <td rowspan="2" style="color: #124578; position: fixed">14.00</td>
        </tr>
        <tr><th>Setkání</th></tr>
      </table><img src="https://example.org/nepripojeno.png" alt="Nepřipojený obrázek">`);
    await htmlEditor.evaluate(textarea => textarea.setSelectionRange(textarea.value.length, textarea.value.length));
    await addImage.click();
    const inlineChooser = page.waitForEvent('filechooser');
    await imageDrop.getByRole('button', { name: 'Vybrat obrázky' }).click();
    await (await inlineChooser).setFiles({ name: 'mapa.png', mimeType: 'image/png', buffer: Buffer.from(preview, 'base64') });
    await activeEditor.getByRole('button', { name: 'Odebrat mapa.png', exact: true }).waitFor();
    assert.ok((await htmlEditor.inputValue()).includes(`cid:${uploads.at(-1).attachment.cid}`));
    await htmlToggle.click();
    assert.equal(await htmlEditor.isVisible(), true);
    await activeEditor.getByRole('status').filter({ hasText: /obsahuje formátování/ }).waitFor();
    await page.getByRole('button', { name: 'Zavřít' }).click();
    await activeEditor.waitFor({ state: 'hidden' });
    await page.getByRole('button', { name: /Program na Velehradě/ }).click();
    await htmlEditor.waitFor();
    const savedSource = await htmlEditor.inputValue();
    assert.match(savedSource, /<table>.*Začátek.*14\.00.*<\/table>/s);
    assert.match(savedSource, /colspan="2".*rowspan="2"/s);
    assert.doesNotMatch(savedSource, /position: fixed|unknown-property/);
    assert.match(savedSource, /src="https:\/\/example\.org\/nepripojeno\.png"/);
    await page.getByRole('button', { name: 'Odeslat', exact: true }).click();
    await activeEditor.waitFor({ state: 'hidden' });
    assert.equal(sends.at(-1).from, second.address);
    assert.equal(sends.at(-1).sendAt, undefined);
    assert.deepEqual(sends.at(-1).to, ['jana@example.org', 'petr@example.org']);
    assert.deepEqual(sends.at(-1).cc, ['eva@example.org']);
    assert.deepEqual(sends.at(-1).bcc, ['karel@example.org']);
    assert.match(sends.at(-1).html, /<strong>/);
    assert.match(sends.at(-1).html, /Aktualizace/);
    assert.match(sends.at(-1).html, /color: rgb\(18, 69, 120\)/);
    assert.match(sends.at(-1).html, /src="https:\/\/example\.org\/nepripojeno\.png"/);
    assert.match(sends.at(-1).text, /Začátek\t14\.00/);
    assert.match(sends.at(-1).text, /Program dne\nPodrobnosti/);
    assert.doesNotMatch(sends.at(-1).text, /Nezobrazovat/);
    assert.ok(sends.at(-1).html.includes(`cid:${originalCid}`));
    assert.ok(sends.at(-1).html.includes(`cid:${uploads.at(-1).attachment.cid}`));
    assert.equal(uploads.at(-1).target, second.id);
    if (!desktop) await page.setViewportSize(viewport);
    if (viewport.width < 500) await page.getByRole('button', { name: 'Složky' }).click();
    await page.getByRole('button', { name: 'Napsat zprávu' }).click();
    const scheduleToggle = activeEditor.getByRole('button', { name: 'Odeslat později' });
    const schedulePanel = activeEditor.getByRole('group', { name: 'Odeslat později', exact: true });
    const afternoon = schedulePanel.getByRole('button', { name: /^Zítra odpoledne/ });
    const scheduleDate = schedulePanel.getByLabel('Datum odeslání', { exact: true });
    const scheduleClock = schedulePanel.getByLabel('Čas odeslání', { exact: true });
    const confirmSchedule = schedulePanel.getByRole('button', { name: 'Naplánovat odeslání' });
    const sendsBeforeRecipient = sends.length;
    await scheduleToggle.click();
    await afternoon.click();
    await schedulePanel.getByRole('button', { name: 'Vybrat vlastní termín' }).click();
    await scheduleClock.fill('1430');
    await schedulePanel.getByRole('button', { name: 'Doplnit příjemce' }).click();
    assert.equal(await schedulePanel.isVisible(), false);
    await page.waitForFunction(() => document.activeElement?.labels?.[0]?.textContent === 'Komu');
    const reviewSchedule = activeEditor.getByRole('button', { name: 'Naplánovat', exact: true });
    assert.match(await activeEditor.locator('.compose-schedule-summary time').innerText(), /14:30/);
    assert.equal(sends.length, sendsBeforeRecipient);
    await page.getByRole('button', { name: 'Přidat kopii' }).click();
    await page.waitForFunction(() => document.activeElement?.labels?.[0]?.textContent === 'Kopie');
    await page.getByLabel('Skrytá kopie', { exact: true }).fill('karel@example.org');
    await reviewSchedule.click();
    assert.equal(await scheduleClock.inputValue(), '14:30');
    assert.equal(await confirmSchedule.isEnabled(), true);
    assert.equal(sends.length, sendsBeforeRecipient);
    await scheduleClock.press('Escape');

    await page.getByLabel('Předmět', { exact: true }).fill('Potvrzení účasti');
    await body.evaluate((element, base64) => {
      const bytes = Uint8Array.from(atob(base64), (char) => char.charCodeAt(0));
      const clipboardData = new DataTransfer();
      clipboardData.items.add(new File([bytes], 'pozvanka.png', { type: 'image/png' }));
      element.dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData }));
    }, preview);
    await body.getByAltText('pozvanka.png').waitFor();
    const attachmentPicker = page.waitForEvent('filechooser');
    await activeEditor.getByRole('button', { name: 'Přiložit soubory' }).click();
    await (await attachmentPicker).setFiles([]);
    await body.evaluate((element, base64) => {
      const bytes = Uint8Array.from(atob(base64), (char) => char.charCodeAt(0));
      const dataTransfer = new DataTransfer();
      dataTransfer.items.add(new File(['%PDF-fixture'], 'harmonogram.pdf', { type: 'application/pdf' }));
      dataTransfer.items.add(new File([bytes], 'program.png'));
      element.dispatchEvent(new DragEvent('drop', { bubbles: true, cancelable: true, dataTransfer }));
    }, preview);
    await page.getByText('harmonogram.pdf', { exact: true }).waitFor();
    await body.getByAltText('program.png').waitFor();
    await activeEditor.getByLabel('Předmět', { exact: true }).evaluate((element, base64) => {
      const bytes = Uint8Array.from(atob(base64), (char) => char.charCodeAt(0));
      const dataTransfer = new DataTransfer();
      dataTransfer.items.add(new File([bytes], 'mapa.png', { type: 'image/png' }));
      element.dispatchEvent(new DragEvent('drop', { bubbles: true, cancelable: true, dataTransfer }));
    }, preview);
    await page.getByText('mapa.png', { exact: true }).waitFor();
    assert.equal(await body.getByAltText('mapa.png').count(), 0);
    await scheduleToggle.click();
    await schedulePanel.getByRole('button', { name: /^Za hodinu/ }).waitFor();
    await schedulePanel.getByRole('button', { name: /^Zítra ráno/ }).waitFor();
    assert.equal(await activeEditor.getByRole('button', { name: 'Odeslat', exact: true }).isEnabled(), false);
    assert.equal(await confirmSchedule.isEnabled(), false);
    const sendsBeforeSchedule = sends.length;
    await afternoon.click();
    assert.equal(await afternoon.getAttribute('aria-pressed'), 'true');
    assert.equal(sends.length, sendsBeforeSchedule);
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-terminy-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`) });
    await afternoon.press('Escape');
    assert.equal(await schedulePanel.isVisible(), false);
    assert.equal(await scheduleToggle.evaluate((element) => element === document.activeElement), true);
    await scheduleToggle.click();
    await afternoon.click();
    const formatWasOpen = await formatting.getAttribute('aria-expanded') === 'true';
    await formatting.click();
    await schedulePanel.waitFor({ state: 'hidden' });
    assert.equal(await formatting.getAttribute('aria-expanded'), String(!formatWasOpen));
    assert.equal(sends.length, sendsBeforeSchedule);
    await formatting.click();
    await scheduleToggle.click();
    assert.equal(await afternoon.getAttribute('aria-pressed'), 'false');
    await afternoon.click();
    await schedulePanel.getByRole('button', { name: 'Vybrat vlastní termín' }).click();
    const calendar = schedulePanel.getByRole('group', { name: 'Kalendář odeslání' });
    await calendar.waitFor();
    assert.equal(await scheduleClock.inputValue(), '13:00');
    await calendar.getByRole('button', { name: 'Další měsíc' }).click();
    const firstDay = calendar.getByRole('radio').first();
    await firstDay.focus();
    await firstDay.press('Space');
    assert.equal(await firstDay.isChecked(), true);
    await scheduleDate.fill('2030-01-15');
    await schedulePanel.getByRole('group', { name: 'Nabízené časy' }).getByRole('button', { name: '8:00', exact: true }).click();
    assert.equal(await scheduleClock.inputValue(), '08:00');
    await scheduleClock.fill('2460');
    assert.equal(await confirmSchedule.isEnabled(), false);
    await scheduleClock.fill('1030');
    await scheduleClock.press('Tab');
    assert.equal(await scheduleClock.inputValue(), '10:30');
    const expectedSendTime = '2030-01-15T09:30:00.000Z';
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-planovani-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`) });
    await confirmSchedule.click();
    await activeEditor.waitFor({ state: 'hidden' });
    const sendConfirmation = page.locator('.mail-send-confirmation[role=status]');
    await sendConfirmation.getByText('Odeslání zprávy bylo naplánováno.').waitFor();
    assert.equal(sends.at(-1).sendAt, expectedSendTime);
    assert.deepEqual(sends.at(-1).to, []);
    assert.deepEqual(sends.at(-1).bcc, ['karel@example.org']);
    const scheduledMail = sends.at(-1);
    assert.deepEqual(scheduledMail.attachments.map(({ name, cid }) => [name, Boolean(cid)]),
      [['pozvanka.png', true], ['harmonogram.pdf', false], ['program.png', true], ['mapa.png', false]]);
    for (const file of scheduledMail.attachments.filter(({ cid }) => cid)) {
      assert.ok(scheduledMail.html.includes(`cid:${file.cid}`));
    }
    if (viewport.width < 500) await page.getByRole('button', { name: 'Složky' }).click();
    const settingsShot = async (label) => {
      const section = page.locator('.settings');
      assert.ok(await section.evaluate((node) => node.scrollWidth <= node.clientWidth + 1), label);
      if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-${label}-${desktop ? 'desktop' : 'mobil'}.png`) });
    };
    await page.getByRole('button', { name: 'Nastavení schránky', exact: true }).click();
    const personal = page.locator('.mailbox-settings');
    const signatureEditor = personal.getByRole('textbox', { name: 'Podpis', exact: true });
    await signatureEditor.fill('Jana');
    await signatureEditor.press('ControlOrMeta+a');
    await personal.getByRole('button', { name: 'Tučně', exact: true }).click();
    await personal.locator('input[accept^="image/png"]').setInputFiles({
      name: 'detail.png', mimeType: 'image/png', buffer: Buffer.from(preview, 'base64'),
    });
    await signatureEditor.locator('img').waitFor();
    await personal.getByRole('button', { name: 'Náhled podpisu' }).click();
    const signaturePreviewRegion = personal.getByRole('region', { name: 'Náhled podpisu' });
    const signaturePreview = signaturePreviewRegion.locator('iframe').contentFrame();
    await signaturePreview.locator('img[src^="data:image/png"]').waitFor();
    await signaturePreview.locator('strong').getByText('Jana').waitFor();
    await personal.getByLabel('Delší úryvek').check();
    await settingsShot('moje-nastaveni');
    await personal.getByRole('button', { name: 'Pro všechny' }).click();
    await personal.getByText('V jiné části máte neuložené změny.').waitFor();
    await personal.getByLabel('Vlastní složky').fill('Hosté');
    await personal.getByRole('button', { name: 'Uložit nastavení' }).click();
    await personal.getByText(/Nastavení je uložené/).waitFor();
    assert.deepEqual(writes.at(-1).data.folders, ['Hosté']);
    assert.ok(!('signature' in writes.at(-1).data));
    await personal.getByRole('button', { name: 'Moje nastavení' }).click();
    await personal.getByRole('button', { name: 'Uložit nastavení' }).click();
    await personal.getByText(/Nastavení je uložené/).waitFor();
    assert.equal(writes.at(-1).data.signature, 'Jana');
    assert.match(writes.at(-1).data.signatureHtml, /<strong>Jana<\/strong>/);
    assert.match(writes.at(-1).data.signatureHtml, /data:image\/png;base64,/);
    assert.equal(writes.at(-1).data.extendedPreview, true);
    assert.ok(!('folders' in writes.at(-1).data));
    if (!desktop) await page.getByRole('button', { name: 'Složky', exact: true }).click();
    await page.getByRole('button', { name: 'Napsat zprávu' }).click();
    assert.equal(await body.locator('strong').getByText('Jana', { exact: true }).count(), 1);
    await body.locator('img[src^="data:image/png"]').waitFor();
    await body.press('ControlOrMeta+Home');
    await page.keyboard.type('Dobrý den,');
    await to.fill('jana@example.org');
    await to.press('Enter');
    await activeEditor.getByLabel('Předmět').fill('Potvrzení programu');
    await formatting.click();
    await htmlToggle.click();
    assert.match(await htmlEditor.inputValue(), /src="data:image\/png/);
    rejectNextSend = true;
    await activeEditor.getByRole('button', { name: 'Odeslat', exact: true }).click();
    await activeEditor.getByRole('alert').filter({ hasText: 'Operaci se nepodařilo dokončit.' }).waitFor();
    const sentToast = sendConfirmation.getByText('Zpráva byla odeslána.', { exact: true });
    assert.equal(await sentToast.count(), 0);
    const queuedRead = page.waitForResponse(response => {
      if (!response.url().endsWith('/rpc/webmail') || response.request().method() !== 'POST') return false;
      const body = response.request().postDataJSON();
      return body.p_action === 'get' && body.p_data.id === sends.at(-1)?.id && sends.at(-1)?.subject === 'Potvrzení programu';
    });
    await activeEditor.getByRole('button', { name: 'Odeslat', exact: true }).click();
    await activeEditor.waitFor({ state: 'hidden' });
    const signed = sends.at(-1);
    const pendingToast = sendConfirmation.getByText('Odesílá se…', { exact: true });
    await pendingToast.waitFor();
    const toastNode = await pendingToast.elementHandle();
    assert.equal((await (await queuedRead).json()).status, 'queued');
    assert.equal(await sentToast.count(), 0);
    drafts.set(signed.id, { ...drafts.get(signed.id), folder: 'sent', status: 'sent' });
    await sentToast.waitFor();
    assert.ok(await sentToast.evaluate((node, before) => node === before, toastNode));
    assert.match(signed.html, /Dobrý den,[\s\S]*<strong>Jana<\/strong>[\s\S]*src="cid:/);
    assert.doesNotMatch(signed.html, /data:image/);
    assert.equal(signed.attachments.length, 1);
    assert.ok(signed.html.includes(`cid:${signed.attachments[0].cid}`));
    assert.match(signed.text, /Dobrý den,[\s\S]*Jana/);
    drafts.delete(signed.id);

    const formattedSignature = '<table style="border-collapse:collapse"><tr><td style="padding:8px">' +
      '<strong>Jana z programu</strong></td><td><table><tr><td><a href="mailto:jana@example.org">' +
      'Napište Janě</a></td></tr></table></td></tr></table>';
    const pasteSignature = (editor) => editor.evaluate((element, html) => {
      const clipboardData = new DataTransfer();
      clipboardData.setData('text/html', html);
      element.dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData }));
    }, formattedSignature);
    await page.getByRole('button', { name: 'Napsat zprávu' }).click();
    await body.fill('Dobrý den. Děkuji za odpověď.');
    await body.evaluate((element) => {
      const text = element.querySelector('p').firstChild;
      getSelection().collapse(text, 'Dobrý den. '.length);
    });
    await pasteSignature(body);
    await htmlEditor.waitFor();
    assert.match(await htmlEditor.inputValue(), /Dobrý den\.[\s\S]*<table[\s\S]*Jana z programu[\s\S]*<\/table>[\s\S]*Děkuji za odpověď/);
    const composePreview = activeEditor.getByRole('region', { name: 'Náhled zprávy' })
      .locator('iframe').contentFrame();
    await composePreview.locator('table table').getByRole('link', { name: 'Napište Janě' }).waitFor();
    await activeEditor.getByRole('button', { name: 'Zahodit koncept', exact: true }).click();
    await activeEditor.getByRole('group', { name: /Zahodit koncept/ })
      .getByRole('button', { name: 'Zahodit koncept', exact: true }).click();
    await activeEditor.waitFor({ state: 'hidden' });

    if (!desktop) await page.getByRole('button', { name: 'Složky', exact: true }).click();
    await page.getByRole('button', { name: 'Nastavení schránky', exact: true }).click();
    await signatureEditor.press('ControlOrMeta+a');
    await pasteSignature(signatureEditor);
    const signatureSource = personal.getByRole('textbox', { name: 'HTML podpisu', exact: true });
    await signatureSource.waitFor();
    await signaturePreview.locator('table table').getByRole('link', { name: 'Napište Janě' }).waitFor();
    const loadedSignatureImages = [];
    await page.route('https://images.example.org/signature-*', async (route) => {
      const request = route.request();
      loadedSignatureImages.push({ url: request.url(), frame: new URL(request.frame().url()).pathname, referer: request.headers().referer });
      await route.fulfill({ contentType: 'image/png', body: Buffer.from(preview, 'base64') });
    });
    const bannerUrl = 'https://images.example.org/signature-banner.png';
    const iconUrl = 'https://images.example.org/signature-icon.png';
    await signatureSource.fill(formattedSignature.replace('<strong>Jana z programu</strong>',
      `<!-- interní popis šablony --><strong>Jana Nováková</strong><br>` +
      `<img src="data:image/png;base64,${preview}" alt="Značka pořadatele" width="48">` +
      `<!--[if mso]><img src="https://images.example.org/signature-mso.png" alt="Varianta pro Outlook"><![endif]-->` +
      `<!--[if !mso]><!--><img src="${bannerUrl}" alt="Novoroční přání" width="440"><!--<![endif]-->` +
      `<img src="${iconUrl}" alt="Odkaz na program">`));
    await signaturePreview.getByText('Jana Nováková', { exact: true }).waitFor();
    await signaturePreview.getByAltText('Značka pořadatele').waitFor();
    const signatureShowImages = signaturePreviewRegion.getByRole('button', { name: 'Zobrazit obrázky', exact: true });
    await signatureShowImages.waitFor();
    assert.deepEqual(loadedSignatureImages, []);
    assert.equal(await signaturePreview.getByText('interní popis šablony').count(), 0);
    await signatureShowImages.click();
    await signaturePreview.getByAltText('Novoroční přání').evaluate((image) => image.decode());
    await signaturePreview.getByAltText('Odkaz na program').evaluate((image) => image.decode());
    assert.deepEqual(loadedSignatureImages.sort((left, right) => left.url.localeCompare(right.url)), [bannerUrl, iconUrl]
      .map((url) => ({ url, frame: '/mail-api/image-frame', referer: undefined })));
    await personal.getByRole('button', { name: 'Uložit nastavení' }).click();
    await personal.getByText(/Nastavení je uložené/).waitFor();
    assert.match(writes.at(-1).data.signatureHtml, /padding:\s*8px/);
    assert.match(writes.at(-1).data.signatureHtml, /mailto:jana@example\.org/);
    assert.ok(writes.at(-1).data.signatureHtml.includes(bannerUrl));
    assert.ok(writes.at(-1).data.signatureHtml.includes(iconUrl));
    assert.doesNotMatch(writes.at(-1).data.signatureHtml, /interní popis šablony|signature-mso\.png/);
    if (!desktop) await page.getByRole('button', { name: 'Složky', exact: true }).click();
    await page.getByRole('button', { name: 'Napsat zprávu' }).click();
    assert.match(await htmlEditor.inputValue(), /<table[\s\S]*Jana Nováková[\s\S]*<table/);
    await composePreview.getByAltText('Značka pořadatele').waitFor();
    assert.equal(await composePreview.getByAltText('Novoroční přání').count(), 0);
    await to.fill('jana@example.org');
    await to.press('Enter');
    await activeEditor.getByLabel('Předmět').fill('Kontakty na pořadatele');
    await activeEditor.getByRole('button', { name: 'Odeslat', exact: true }).click();
    await activeEditor.waitFor({ state: 'hidden' });
    const signedWithTable = sends.at(-1);
    assert.equal(signedWithTable.subject, 'Kontakty na pořadatele');
    assert.match(signedWithTable.html, /<table[\s\S]*padding:\s*8px[\s\S]*<table[\s\S]*mailto:jana@example\.org/);
    assert.match(signedWithTable.text, /Jana Nováková[\s\S]*Napište Janě/);
    assert.match(signedWithTable.text, /Novoroční přání Odkaz na program[\s\S]*Napište Janě \(jana@example\.org\)/);
    assert.ok(signedWithTable.html.includes(bannerUrl));
    assert.ok(signedWithTable.html.includes(iconUrl));
    assert.match(signedWithTable.html, /<img[^>]*signature-banner\.png[^>]*width="440"/);
    assert.equal(signedWithTable.attachments.length, 1);
    assert.ok(signedWithTable.html.includes(`cid:${signedWithTable.attachments[0].cid}`));
    await pendingToast.waitFor();
    drafts.set(signedWithTable.id, { ...drafts.get(signedWithTable.id), folder: 'sent', status: 'sent' });
    await sentToast.waitFor();
    drafts.delete(signedWithTable.id);
    contextMailboxes = [first, second];

    if (!desktop) await page.getByRole('button', { name: 'Složky', exact: true }).click();
    await page.getByRole('button', { name: 'Správa pošty' }).click();
    const admin = page.locator('.admin-settings');
    await admin.getByRole('button', { name: 'Upravit schránku Registrace' }).waitFor();
    await settingsShot('schranky');
    await admin.getByRole('searchbox').fill('prednasky');
    assert.equal(await admin.locator('.settings-list li').count(), 1);
    await admin.getByRole('button', { name: 'Upravit schránku Přednášky' }).click();
    await admin.getByLabel('Název', { exact: true }).fill('Program a přednášky');
    const writesBeforeSwitch = writes.length;
    await admin.getByRole('button', { name: 'Přístupy', exact: true }).click();
    await admin.getByText('Žádný účet s přístupem.').waitFor();
    await admin.getByRole('button', { name: 'Schránky', exact: true }).click();
    assert.equal(await admin.getByLabel('Název', { exact: true }).inputValue(), 'Program a přednášky');
    assert.equal(writes.length, writesBeforeSwitch);
    await admin.getByRole('button', { name: 'Uložit schránku' }).click();
    await admin.getByRole('button', { name: 'Přidělit přístup' }).waitFor();
    assert.deepEqual(writes.at(-1).data.aliases, []);
    assert.equal(writes.at(-1).data.id, second.id);
    await admin.getByRole('button', { name: 'Přidělit přístup' }).click();
    await admin.getByRole('button', { name: 'Správci organizace', pressed: true }).waitFor();
    await admin.getByRole('button', { name: 'S přístupem', exact: true }).click();
    await admin.getByRole('button', { name: 'Schránky', exact: true }).click();
    await admin.getByRole('button', { name: 'Založit schránku' }).click();
    await admin.getByLabel('Název', { exact: true }).fill('Hosté');
    await admin.getByLabel('Adresa', { exact: true }).fill('hoste@example.org');
    await admin.getByRole('button', { name: 'Založit schránku' }).click();
    await admin.getByRole('button', { name: 'Přidělit přístup' }).waitFor();
    assert.equal(writes.at(-1).data.id, undefined);
    assert.equal(writes.at(-1).data.name, 'Hosté');
    const inheritedAlias = 'programovy-tym@example.org';
    contextMailboxes = contextMailboxes.map((item) => item.id === second.id ? { ...item, aliases: [inheritedAlias] } : item);
    await admin.getByRole('button', { name: 'Provoz pošty' }).click();
    await admin.getByLabel('Nejkratší odstup').fill('36');
    await admin.getByRole('button', { name: 'Uložit intervaly' }).click();
    await admin.getByText('Nastavení je uložené.').waitFor();
    assert.equal(writes.at(-1).data.digestIntervalHours, 36);
    await settingsShot('provoz');
    await admin.getByRole('button', { name: 'Přístupy', exact: true }).click();
    await admin.getByText('Žádný účet s přístupem.').waitFor();
    assert.equal(await admin.getByRole('row').count(), 0);
    await admin.getByRole('button', { name: 'Správci organizace' }).click();
    const row = page.getByRole('row').filter({ hasText: 'Jana Nováková' });
    await row.waitFor();
    if (screenshotDir) await page.screenshot({ path: join(screenshotDir, `webmail-sprava-${viewport.width < 500 ? 'mobil' : 'desktop'}.png`), fullPage: true });
    const directory = page.locator('.user-mailboxes');
    await directory.getByText('Uživatelé 1-30 z 105').waitFor();
    assert.equal(await directory.locator('tbody tr').count(), 30);
    let listReads = 0;
    const watchDirectory = (request) => {
      if (request.url().endsWith('/rpc/webmail') && ['mail_admin_directory', 'organization_users'].includes(request.postDataJSON()?.p_action)) listReads++;
    };
    page.on('request', watchDirectory);
    try {
      await directory.getByRole('button', { name: 'Další', exact: true }).first().click();
      await directory.getByText('Uživatelé 31-60 z 105').waitFor();
      const finder = directory.getByRole('searchbox');
      await finder.fill('n');
      await page.clock.runFor(300);
      await directory.getByText('Uživatelé 1-30 z 105').waitFor();
      await finder.fill('novy tomas 103');
      assert.equal(await directory.getByText('Tomáš Nový 103', { exact: true }).count(), 0);
      await page.clock.runFor(300);
      await directory.getByText('Uživatelé 1-1 z 1').waitFor();
      await directory.getByText('Tomáš Nový 103', { exact: true }).waitFor();
      await finder.fill('ucastnikova');
      await page.clock.runFor(300);
      await directory.getByText('Žádný uživatel neodpovídá hledání.').waitFor();
      await finder.fill(assignedUser.email);
      await page.clock.runFor(300);
      await directory.getByText('Uživatelé 1-1 z 1').waitFor();
      await directory.getByText(assignedUser.name, { exact: true }).waitFor();
      await directory.getByRole('button', { name: 'Zrušit hledání' }).click();
      await directory.getByText('Uživatelé 1-30 z 105').waitFor();
      assert.equal(listReads, 0, 'local directory search or pagination reloaded users');
    } finally { page.off('request', watchDirectory); }
    await directory.getByText('Další možnosti', { exact: true }).click();
    await page.getByRole('button', { name: 'Přidat všechny schránky sobě' }).click();
    const selfEditor = page.locator('.grant-editor');
    await selfEditor.getByRole('heading', { name: /Petr Dvořák/ }).waitFor();
    assert.equal(await selfEditor.getByLabel('Přístup ke zprávám').count(), 2);
    assert.deepEqual(await selfEditor.getByLabel('Přístup ke zprávám').evaluateAll((controls) => controls.map((control) => control.checked)), [true, true]);
    await selfEditor.getByRole('button', { name: 'Zrušit', exact: true }).click();
    await row.getByRole('button', { name: 'Upravit schránky uživatele Jana Nováková' }).click();
    await page.getByRole('button', { name: 'Přidat všechny současné schránky' }).click();
    // A concurrent edit must not be overwritten. Reload the exact account before retrying.
    assignedUser = { ...assignedUser, revision: assignedUser.revision + '-concurrent' };
    await page.getByRole('button', { name: 'Uložit oprávnění' }).click();
    await selfEditor.getByRole('alert').filter({ hasText: 'Oprávnění mezitím' }).waitFor();
    assert.equal(assignedUser.mailboxes.length, 0);
    await selfEditor.getByRole('button', { name: 'Načíst aktuální stav' }).click();
    await selfEditor.getByRole('button', { name: 'Přidat všechny současné schránky' }).click();
    await settingsShot('opravneni');
    const firstGrant = page.getByRole('group', { name: /Registrace/ }).getByLabel('Přístup ke zprávám');
    const assigned = page.getByRole('group', { name: /Přednášky/ });
    assert.equal(await firstGrant.isChecked(), true);
    assert.equal(await assigned.getByLabel('Přístup ke zprávám').isChecked(), true);
    const manageGrant = assigned.getByLabel('Spravovat schránku', { exact: true });
    const inheritedSender = assigned.getByLabel(`Odesílat jako ${inheritedAlias}`, { exact: true });
    assert.equal(await inheritedSender.isChecked(), false);
    await manageGrant.check();
    assert.equal(await inheritedSender.isChecked(), true);
    assert.equal(await inheritedSender.isDisabled(), true);
    await manageGrant.uncheck();
    assert.equal(await inheritedSender.isChecked(), false);
    assert.equal(await inheritedSender.isDisabled(), false);
    await assigned.getByLabel(`Odesílat jako ${second.address}`).check();
    await firstGrant.uncheck();
    await page.getByRole('button', { name: 'Přidat všechny současné schránky' }).click();
    assert.equal(await assigned.getByLabel(`Odesílat jako ${second.address}`).isChecked(), true);
    await admin.getByRole('button', { name: 'Schránky', exact: true }).click();
    await admin.getByRole('button', { name: 'Upravit schránku Registrace' }).waitFor();
    await admin.getByRole('button', { name: 'Přístupy', exact: true }).click();
    assert.equal(await assigned.getByLabel(`Odesílat jako ${second.address}`).isChecked(), true);
    await page.getByRole('button', { name: 'Uložit oprávnění' }).click();
    await row.getByText(second.address, { exact: true }).waitFor();
    await row.getByText('Má přístup', { exact: true }).waitFor();
    await directory.getByRole('button', { name: 'S přístupem', exact: true }).click();
    await row.getByText('Zprávy · Odesílání', { exact: true }).waitFor();
    await settingsShot('pristupy');
    assert.equal(await directory.locator('tbody tr').count(), 1);
    assert.equal(await directory.getByText('Má přístup', { exact: true }).count(), 1);
    assert.deepEqual(new Set(assignedUser.mailboxes.map((item) => item.id)), new Set([first.id, second.id]));
    assert.deepEqual(assignedUser.mailboxes.find((item) => item.id === second.id).sendAs, [second.address]);
    assert.deepEqual(failures, []);
    await page.close();
  }
  if (scenario !== 'mobile' && scenario !== 'aliases') await assertWebmailOrigins(browser);
  assert.equal(unexpectedCredentials, false);
  console.log(`Expo webmail browser scenarios passed: ${scenario}.`);
} finally {
  await browser?.close();
  await Promise.all([server, festappSource].map((listener) => new Promise((done) => listener.close(done))));
}

async function assertAliases(page, desktop) {
  const folders = (name) => page.getByRole('button', { name, exact: true });
  const navigate = async (name) => {
    if (!desktop) await folders('Složky').click();
    await folders(name).click();
  };
  const editor = page.locator('.draft-window:visible');
  const from = () => editor.getByRole('combobox', { name: 'Od', exact: true });
  const exportUrl = `${loopback(server)}/#mail/8/${second.id}/inbox?view=settings&section=export`;
  const projected = () => contextMailboxes.find((item) => item.id === second.id);
  const replace = (fields) => { contextMailboxes = [first, { ...projected(), ...fields }]; };
  replace({ manage: false });
  await page.goto(exportUrl);
  await page.getByRole('heading', { name: 'Export zpráv', exact: true }).waitFor();
  await page.getByText('Zprávy mohou exportovat správci této schránky.', { exact: false }).waitFor();
  replace({ manage: true });
  await page.reload();
  await page.getByRole('button', { name: 'Zkontrolovat rozsah exportu', exact: true }).waitFor();
  const exportPanel = page.locator('.mail-export');
  assert.equal(await exportPanel.getByRole('radio').count(), 5);
  assert.ok(await exportPanel.evaluate(node => node.scrollWidth <= node.clientWidth + 1), 'export setup overflows');
  await navigate('Správa pošty');
  const admin = page.locator('.admin-settings');
  await admin.getByRole('button', { name: 'Upravit schránku Přednášky' }).click();
  await admin.getByText('Hlavní adresa', { exact: true }).waitFor();
  await admin.getByLabel('Část před @', { exact: true }).fill('hoste');
  await admin.getByText('Celá adresa ' + fixtureAlias, { exact: true }).waitFor();
  await admin.getByRole('button', { name: 'Přidat alias' }).click();
  const removeAlias = admin.getByRole('button', { name: 'Odebrat alias ' + fixtureAlias });
  await removeAlias.waitFor();
  assert.equal(writes.at(-1).action, 'alias_add');
  assert.deepEqual(contextMailboxes.find((item) => item.id === second.id).sendAs, [second.address]);
  assert.ok(await admin.evaluate((node) => node.scrollWidth <= node.clientWidth + 1), 'alias administration overflows');

  await navigate('Nastavení schránky');
  const settings = page.locator('.mailbox-settings');
  const defaultFrom = settings.getByRole('combobox', { name: 'Výchozí adresa odesílatele' });
  await defaultFrom.press('ArrowDown');
  await defaultFrom.locator('..').getByRole('option', { name: fixtureAlias, exact: true }).waitFor();
  await defaultFrom.press('Escape');
  assert.equal(await defaultFrom.getAttribute('aria-expanded'), 'false');

  const layout = await settings.locator('.mailbox-settings-scroll').evaluate((area) => {
    const footer = area.nextElementSibling;
    const before = footer.getBoundingClientRect().top;
    area.scrollTop = area.scrollHeight;
    const after = footer.getBoundingClientRect().top;
    const bottom = area.getBoundingClientRect().bottom;
    const scrollTop = area.scrollTop;
    area.scrollTop = 0;
    return { before, after, bottom, scrollTop };
  });
  assert.ok(layout.scrollTop > 0, 'long mailbox settings must scroll');
  assert.ok(Math.abs(layout.before - layout.after) <= 1, 'saving controls move when settings scroll');
  assert.ok(layout.bottom <= layout.after + 1, 'saving controls overlap the scroll area');

  // The SQL suite exercises granting rights via the real Access RPC.
  organizationAdmin = false;
  replace({ sendAs: [], manage: false, aliasLimit: 5, aliasDomains: null });
  await page.goto(`${loopback(server)}/#mail/8/${second.id}/inbox`);
  await page.reload();
  await navigate('Nastavení schránky');
  await settings.getByRole('heading', { name: 'Nastavení schránky' }).waitFor();
  assert.equal(await settings.getByRole('button', { name: 'Aliasy', exact: true }).count(), 0);
  const mailboxUrl = `${loopback(server)}/#mail/8/${second.id}/inbox`;
  await page.goto('about:blank');
  await page.goto(mailboxUrl + '?view=settings&section=aliases');
  await settings.getByText('Aliasy může spravovat správce schránky', { exact: false }).waitFor();
  assert.equal(await settings.getByRole('button', { name: 'Přidat alias', exact: true }).count(), 0);

  replace({ manage: true, aliasDomains: ['example.org'] });
  await page.reload();
  await settings.getByRole('button', { name: 'Přidat alias', exact: true }).waitFor();
  await settings.getByRole('button', { name: 'Moje nastavení', exact: true }).click();
  await settings.getByRole('button', { name: 'Spravovat aliasy', exact: true }).click();
  await page.waitForURL((url) => url.hash.endsWith('?view=settings&section=aliases'));
  await settings.getByText('Počet aliasů 1 z 5', { exact: true }).waitFor();
  await settings.getByLabel('Část před @', { exact: true }).fill('harmonogram');
  await settings.getByRole('button', { name: 'Přidat alias', exact: true }).click();
  await settings.getByText('harmonogram@example.org', { exact: true }).waitFor();
  assert.deepEqual(writes.at(-1), { action: 'alias_add', data: { mailboxId: second.id, address: 'harmonogram@example.org' } });
  assert.deepEqual(projected().sendAs, []);
  await settings.getByRole('button', { name: 'Moje nastavení', exact: true }).click();
  await defaultFrom.click();
  const senderOptions = defaultFrom.locator('..').getByRole('listbox');
  await senderOptions.getByRole('option', { name: 'harmonogram@example.org', exact: true }).waitFor();
  assert.equal(await senderOptions.getByRole('option', { name: second.address, exact: true }).count(), 0);
  await defaultFrom.press('Escape');
  await settings.getByRole('button', { name: 'Aliasy', exact: true }).click();
  assert.equal(await settings.getByRole('button', { name: 'Odebrat alias ' + second.address, exact: true }).count(), 0);
  const removeManaged = settings.getByRole('button', { name: 'Odebrat alias harmonogram@example.org', exact: true });
  await removeManaged.click();
  const confirmRemoval = settings.getByRole('dialog');
  await confirmRemoval.getByRole('button', { name: 'Zrušit', exact: true }).click();
  assert.equal(await removeManaged.count(), 1);
  await removeManaged.click();
  await confirmRemoval.getByRole('button', { name: 'Odebrat alias', exact: true }).click();
  await removeManaged.waitFor({ state: 'detached' });
  assert.deepEqual(writes.at(-1), { action: 'alias_remove', data: { mailboxId: second.id, address: 'harmonogram@example.org' } });

  organizationAdmin = true;
  replace({ sendAs: [second.address] });
  await page.goto(`${loopback(server)}/#mail/8/${second.id}/inbox`);
  await page.reload();
  await navigate('Nastavení schránky');
  const senderRadio = settings.getByRole('radio', { name: 'Použít adresu, na kterou zpráva přišla' });
  const senderLayout = await senderRadio.evaluate((radio) => {
    const label = radio.closest('label');
    const input = radio.getBoundingClientRect();
    const bounds = label.getBoundingClientRect();
    return { inputWidth: input.width, labelWidth: bounds.width, inputLeft: input.left, labelLeft: bounds.left };
  });
  assert.ok(senderLayout.inputWidth <= 24, `sender radio is too wide: ${senderLayout.inputWidth}px`);
  assert.ok(senderLayout.labelWidth - senderLayout.inputWidth >= 120, 'sender radio label has insufficient room');
  assert.ok(senderLayout.inputLeft >= senderLayout.labelLeft - 1, 'sender radio escapes its label');
  await pickOption(settings.getByRole('combobox', { name: 'Výchozí adresa odesílatele' }), fixtureAlias);
  await settings.getByRole('radio', { name: 'Použít adresu, na kterou zpráva přišla' }).check();
  await settings.getByRole('button', { name: 'Uložit nastavení' }).click();
  await settings.getByText('Nastavení je uložené.', { exact: true }).waitFor();
  assert.deepEqual(writes.at(-1).data, { mailboxId: second.id, preferredSender: fixtureAlias, replySenderMode: 'delivered' });

  await navigate('Napsat zprávu');
  assert.equal(await from().locator('.mail-select-value').textContent(), fixtureAlias);
  await pickOption(from(), second.address);
  assert.equal(projected().effectiveSender, fixtureAlias);
  await editor.getByLabel('Předmět').fill('Nabídka pro hosty');
  await editor.getByRole('button', { name: 'Zavřít', exact: true }).click();
  await editor.waitFor({ state: 'hidden' });

  const currentInbox = `${loopback(server)}/#mail/8/${second.id}/inbox`;
  const openIncoming = () => page.locator('.message-row').filter({ hasText: incoming.subject }).locator('.message-open').click();
  const reply = () => page.locator('.thread-mail').first().getByRole('button', { name: 'Odpovědět', exact: true }).click();
  // The verified blind-copy recipient is absent from the message's To/Cc headers.
  replace({ preferredSender: second.address, effectiveSender: second.address });
  deliveryDetails = { recipient: fixtureAlias };
  await page.goto(currentInbox);
  await page.reload();
  await openIncoming();
  await reply();
  assert.equal(await from().locator('.mail-select-value').textContent(), fixtureAlias);
  await editor.getByLabel('Text zprávy').fill('Připravíme další podklady.');
  await editor.getByText('Uloženo', { exact: true }).waitFor();
  const replyId = [...drafts.values()].find((item) => item.replyToId === incoming.id && item.from === fixtureAlias)?.id;
  assert.ok(replyId);

  replace({ manage: false, sendAs: [second.address], preferredSender: null, effectiveSender: second.address });
  await page.reload();
  await editor.getByText(/Pro původní adresu chybí oprávnění/).waitFor();
  assert.equal(await from().locator('.mail-select-value').textContent(), fixtureAlias);
  assert.equal(await editor.getByRole('button', { name: 'Odeslat', exact: true }).isDisabled(), true);
  assert.match(await editor.getByLabel('Text zprávy').textContent(), /Připravíme další podklady/);
  await pickOption(from(), second.address);
  assert.equal(await editor.getByRole('button', { name: 'Odeslat', exact: true }).isEnabled(), true);
  if (!desktop) await editor.getByRole('button', { name: 'Zavřít', exact: true }).click();
  else await editor.getByRole('button', { name: 'Odeslat', exact: true }).click();
  await editor.waitFor({ state: 'hidden' });

  replace({ sendAs: [second.address, fixtureAlias], effectiveSender: second.address });
  deliveryDetails = {};
  await page.goto(currentInbox);
  await page.reload();
  await openIncoming();
  await reply();
  assert.equal(await from().locator('.mail-select-value').textContent(), second.address);
  await pickOption(from(), fixtureAlias);
  assert.equal(await from().locator('.mail-select-value').textContent(), fixtureAlias);
  await editor.getByText('Uloženo', { exact: true }).waitFor();
  const persistedReply = [...drafts.values()].find((item) => item.id !== replyId && item.replyToId === incoming.id && item.from === fixtureAlias);
  assert.ok(persistedReply);

  replace({ sendAs: [], preferredSender: null, effectiveSender: null });
  await page.evaluate(() => window.dispatchEvent(new Event('online')));
  await editor.getByText('Pro tuto schránku nemáte k dispozici žádnou adresu pro odesílání.', { exact: true }).waitFor();
  if (desktop) await editor.getByRole('button', { name: 'Otevřít v okně', exact: true }).click();
  await editor.getByLabel('Předmět').fill('Nabídka uložená v zařízení');
  await editor.getByLabel('Text zprávy').fill('Nabídka zůstala v konceptu.');
  await editor.getByRole('button', { name: 'Zavřít', exact: true }).click();
  await editor.waitFor({ state: 'hidden' });
  await page.getByText(/Úpravy konceptu jsou uložené v tomto zařízení/).waitFor();
  await page.goto(`${loopback(server)}/#mail/8/${second.id}/drafts`);
  await page.locator(`.message-open[data-message-id="${persistedReply.id}"]`).click();
  assert.match(await editor.getByLabel('Text zprávy').textContent(), /Nabídka zůstala v konceptu/);

  contextMailboxes = [first, second];
  deliveryDetails = undefined;
  drafts.clear();
  openedMail = incoming;
  console.log(`Alias management, personal senders and draft recovery passed (${desktop ? 'desktop' : 'mobile'})`);
}

async function assertThreadReading(page, desktop) {
  const threadId = crypto.randomUUID();
  const subject = 'Příjezd v pátek';
  const create = (index, fromName, props = {}) => ({ ...incoming, threadId, id: crypto.randomUUID(),
    to: [second.address], fromName, from: 'produkce@example.org', subject, text: `Zpráva od ${fromName}.`, html: '', attachments: [], labels: [],
    read: true, date: new Date(Date.UTC(2026, 11, 22, 8, index)).toISOString(), ...props });
  const firstMessage = create(0, 'Anna Veselá', { attachments: [incoming.attachments[0]] });
  const secondMessage = create(204, 'Tomáš Beran', { read: false });
  const firstRecipient = 'produkcni-koordinace-pro-patecni-program@example.org';
  const secondRecipient = 'program@example.org';
  const copyRecipient = 'organizace@example.org';
  const thirdMessage = create(207, 'Klára Dvořáková', { read: false, direction: 'incoming',
    to: [firstRecipient, secondRecipient], cc: [copyRecipient, firstRecipient.toUpperCase()],
    html: '<p>Aktuální odpověď.</p><blockquote>Samostatný úryvek.</blockquote><blockquote type="cite">Předchozí odpověď.</blockquote>' });
  const scheduled = create(205, 'Produkce festivalu', { folder: 'outbox', status: 'scheduled', direction: 'outgoing', sentByViewer: true });
  const failed = create(206, 'Dobrovolníci', { folder: 'outbox', status: 'failed', direction: 'outgoing' });
  const unrelated = create(208, 'Pavel Novotný', { threadId: crypto.randomUUID(), read: false });
  const changedSubject = 'Jiný termín příjezdu a podrobnosti ke zvukové zkoušce, ubytování a pátečnímu programu';
  const changed = create(209, 'Jana Nováková', { threadId: crypto.randomUUID(), subject: changedSubject });
  readingFixture = [firstMessage, secondMessage, thirdMessage, scheduled, failed, unrelated, changed,
    ...Array.from({ length: 203 }, (_, index) => create(index + 1, 'Anna Veselá', { folder: 'archive' }))];
  if (!desktop) await page.setViewportSize({ width: 320, height: 760 });

  await page.goto(`${loopback(server)}/#mail/8/${second.id}/inbox`);
  const row = (id) => page.locator(`button.message-open[data-message-id="${id}"]`);
  const article = (id) => page.locator(`article.thread-mail[data-message-id="${id}"]`);
  const mode = (name) => page.getByRole('button', { name, exact: true });
  const back = mode('Zpět na zprávy');
  await row(thirdMessage.id).waitFor();
  assert.equal(await mode('Konverzace').count(), 0);
  await row(unrelated.id).waitFor();
  assert.equal(await row(thirdMessage.id).getByLabel('Počet zpráv: 208').count(), 1);
  assert.equal(await row(firstMessage.id).count(), 0);
  await row(changed.id).waitFor();
  const threadReviewDir = process.env.WEBMAIL_THREAD_REVIEW_DIR;
  const captureReading = async (moment) => {
    if (!threadReviewDir) return;
    await mkdir(threadReviewDir, { recursive: true });
    await page.screenshot({ path: join(threadReviewDir, `${desktop ? 'desktop' : 'mobile'}-${moment}.png`) });
  };
  await captureReading('inbox');
  await row(thirdMessage.id).press('Enter');
  const target = article(thirdMessage.id);
  await target.locator('.mail-body').waitFor();
  const chromeFits = await page.locator('.reader-chrome[data-grouped]').evaluate((chrome) => {
    const pane = chrome.closest('.workspace').getBoundingClientRect();
    const heading = chrome.querySelector('h1').getBoundingClientRect();
    return heading.height > 0 && heading.top >= pane.top && heading.bottom < pane.bottom;
  });
  assert.equal(chromeFits, true, 'the conversation subject must remain visible when opening a long thread');
  assert.equal(await target.locator('.thread-summary').getAttribute('aria-current'), 'true');
  assert.match(await target.locator('.thread-summary').getAttribute('aria-label'), /^Sbalit zprávu/);
  assert.match(await target.locator('.thread-summary').innerText(), /Klára Dvořáková/);
  assert.equal(await target.getByRole('img', { name: 'Přijatá zpráva' }).count(), 1);
  assert.equal(await target.locator('.own-message-mark').count(), 0);
  const ownMark = article(scheduled.id).locator('.own-message-mark');
  assert.ok(await ownMark.evaluate(mark => mark.getBoundingClientRect().width >= 20));
  assert.equal(await article(failed.id).locator('.own-message-mark').count(), 0);
  const details = target.getByRole('button', { name: 'Podrobnosti zprávy', exact: true });
  assert.match(await details.innerText(), /a 2 další/);
  assert.equal(await details.getByText(secondRecipient, { exact: true }).count(), 0);
  const summary = target.locator('.thread-summary');
  if (desktop) await summary.hover();
  for (const colorScheme of ['light', 'dark']) {
    await page.emulateMedia({ colorScheme });
    await page.waitForFunction(mode => getComputedStyle(document.documentElement).colorScheme === 'light dark'
      ? matchMedia(`(prefers-color-scheme: ${mode})`).matches
      : getComputedStyle(document.documentElement).colorScheme === mode, colorScheme);
    const layout = await target.evaluate((entry) => {
      const { left, right } = entry.getBoundingClientRect();
      const selector = (value) => entry.querySelector(value);
      const background = (value) => getComputedStyle(selector(value)).backgroundColor;
      const edge = (value, side) => selector(value).getBoundingClientRect()[side];
      return {
        header: background('.mail-meta'), body: background('.thread-content'), summary: background('.thread-summary'),
        aligned: Math.abs(edge('.reader-sender strong', 'left') - edge('.mail-body', 'left')) <= 1,
        fits: edge('.reader-context', 'right') <= right + 1 && edge('.thread-summary > svg', 'left') >= left - 1
          && edge('.reader-recipient-count', 'right') <= edge('.reader-recipients', 'right'),
      };
    });
    assert.equal(layout.header, layout.body, `${colorScheme}: header and body share the reading surface`);
    assert.equal(layout.summary, layout.body, `${colorScheme}: the summary remains flat on hover`);
    assert.ok(layout.aligned && layout.fits, `${colorScheme}: the header fits and aligns with the message`);
    const markContrast = await measureContrast(page, [['outline', '.own-message-mark', '.thread', 'borderTopColor']]);
    assert.ok(markContrast.outline >= 3, `${colorScheme}: the own-message outline stays distinguishable`);
  }
  await page.emulateMedia({ colorScheme: 'light' });
  await details.press('Enter');
  const messageDetails = target.locator('.reader-details').first();
  assert.ok((await messageDetails.innerText()).includes(secondRecipient));
  assert.ok((await messageDetails.innerText()).includes(copyRecipient));
  assert.equal(await target.locator('.mail-meta').evaluate(header => getComputedStyle(header).backgroundColor),
    await target.locator('.thread-content').evaluate(content => getComputedStyle(content).backgroundColor));
  assert.ok(await details.evaluate(button => button.matches(':focus-visible') && getComputedStyle(button).outlineStyle !== 'none'));
  await details.press('Escape');
  assert.ok(await messageDetails.isHidden());
  assert.ok(await details.evaluate(button => button === document.activeElement));
  const body = target.locator('.mail-body').contentFrame();
  await body.getByText('Samostatný úryvek.', { exact: true }).waitFor();
  assert.equal(await body.getByText('Předchozí odpověď.', { exact: true }).count(), 0);
  const showQuote = target.getByRole('button', { name: 'Zobrazit citovanou historii' });
  await showQuote.press('Enter');
  await body.getByText('Předchozí odpověď.', { exact: true }).waitFor();
  await target.getByRole('button', { name: 'Skrýt citovanou historii' }).press('Enter');
  await body.getByText('Předchozí odpověď.', { exact: true }).waitFor({ state: 'detached' });
  const conversationFiles = mode('Přílohy konverzace');
  await conversationFiles.click();
  const attachmentPanel = page.getByRole('region', { name: 'Přílohy konverzace', exact: true });
  await attachmentPanel.getByRole('heading', { name: /Anna Veselá/ }).waitFor();
  await attachmentPanel.getByRole('button', { name: /^program\.pdf/ }).waitFor();
  assert.equal(await article(firstMessage.id).count(), 0, 'attachment overview must not load older messages');
  await conversationFiles.click();
  await captureReading('conversation');
  assert.equal(await page.locator('iframe.mail-body').count(), 1);
  assert.equal(await article(secondMessage.id).getByText('Nepřečteno', { exact: true }).count(), 1);

  const scheduledSummary = article(scheduled.id).locator('.thread-summary');
  const collapsedOwnLeft = await ownMark.evaluate(mark => mark.getBoundingClientRect().left);
  await scheduledSummary.locator(':scope > svg').click();
  await article(scheduled.id).getByText('Naplánováno', { exact: true }).waitFor();
  const openOwnBox = await ownMark.boundingBox();
  const chevronBox = await scheduledSummary.locator(':scope > svg').boundingBox();
  assert.ok(openOwnBox && openOwnBox.width >= 20);
  assert.ok(Math.abs(openOwnBox.x - collapsedOwnLeft) <= 1, 'own-message marker stays on the same axis when expanded');
  assert.ok(chevronBox && Math.abs(chevronBox.y + chevronBox.height / 2 - openOwnBox.y - openOwnBox.height / 2) <= 2,
    'chevron and own-message marker share the sender line');
  await article(failed.id).locator('.thread-summary').press('Enter');
  await article(failed.id).locator('.message-delivery-status').waitFor();

  const older = mode('Načíst starší zprávy');
  refuseOlderPage = true;
  await older.press('Enter');
  await page.getByRole('alert').getByText('Zprávy se nepodařilo načíst. Zkuste to znovu.').waitFor();
  const olderResponse = page.waitForResponse((response) =>
    response.ok() && response.url().endsWith('/rpc/webmail') && response.request().postDataJSON().p_data?.direction === 'older');
  await older.press('Enter');
  await olderResponse;
  await page.waitForFunction(() => document.querySelectorAll('article.thread-mail').length === 50);
  assert.ok(await older.evaluate((button) => button === document.activeElement));
  assert.equal(await scheduledSummary.getAttribute('aria-expanded'), 'true');

  const newReply = create(210, 'Eliška Horáková', { read: false });
  readingFixture = [...readingFixture, newReply];
  await page.clock.runFor(16_000);
  const jump = page.getByRole('button', { name: /Přejít na novou zprávu/ });
  await jump.waitFor();
  assert.equal(await article(newReply.id).count(), 0);
  assert.equal(await target.locator('.thread-summary').getAttribute('aria-expanded'), 'true');
  await jump.press('Enter');
  await article(newReply.id).locator('.mail-body').waitFor();

  await mode('Zpět na zprávu').click();
  assert.equal(await page.locator('article.thread-mail').count(), 1);
  await article(newReply.id).locator('.mail-body').waitFor();
  await back.click();
  await row(newReply.id).waitFor();
  if (!desktop) await mode('Složky').click();
  await mode('Nastavení schránky').click();
  const readingMode = page.getByRole('combobox', { name: 'Zobrazení doručené pošty', exact: true });
  assert.equal(await readingMode.locator('.mail-select-value').textContent(), 'Konverzace');
  await pickOption(readingMode, 'Jednotlivé zprávy');
  if (!desktop) await mode('Složky').click();
  await page.locator('.rail').getByRole('button', { name: /^Doručené/ }).click();
  await row(newReply.id).waitFor();
  await row(firstMessage.id).waitFor();
  await row(firstMessage.id).press('Enter');
  await article(firstMessage.id).locator('.mail-body').waitFor();
  assert.equal(await page.locator('article.thread-mail').count(), 1);
  assert.equal(readingFixture.find((item) => item.id === secondMessage.id).read, false);
  await mode('Zobrazit konverzaci').click();
  await mode('Načíst novější zprávy').waitFor();
  assert.equal(await article(firstMessage.id).locator('iframe').count(), 1);
  await mode('Načíst novější zprávy').press('Enter');
  await page.waitForFunction(() => document.querySelectorAll('article.thread-mail').length === 26);
  await mode('Zpět na zprávu').click();
  await back.click();
  await row(firstMessage.id).waitFor();
  assert.ok(await row(firstMessage.id).evaluate((button) => button === document.activeElement));
  await page.reload();
  await row(firstMessage.id).waitFor();
  const deepLink = new URL(page.url());
  deepLink.hash = `mail/8/${second.id}/inbox?message=${firstMessage.id}`;
  await page.goto(deepLink.href);
  await article(firstMessage.id).locator('.mail-body').waitFor();
  assert.equal(await page.locator('article.thread-mail').count(), 1);
  await back.click();
  await row(changed.id).press('Enter');
  await page.getByRole('heading', { name: changedSubject }).waitFor();
  const longEnglishSubject = 'Rehearsal and transportation arrangements for Friday evening with the production and volunteer teams';
  await back.click();
  readingFixture = readingFixture.map((item) => item.id === changed.id ? { ...item, subject: longEnglishSubject } : item);
  if (!desktop) await page.setViewportSize({ width: 390, height: 844 });
  await page.clock.runFor(16_000);
  await row(changed.id).getByText(longEnglishSubject).waitFor();
  await row(changed.id).press('Enter');
  await page.getByRole('heading', { name: longEnglishSubject }).waitFor();
  await page.locator('html').evaluate((html) => { html.style.zoom = '125%'; });
  assert.equal(await page.locator('.workspace').evaluate((pane) => pane.scrollWidth <= pane.clientWidth + 1), true);
  await page.locator('html').evaluate((html) => { html.style.zoom = ''; });
  const sent = create(211, 'Produkce festivalu', { folder: 'sent', status: 'sent', to: [firstRecipient, secondRecipient], bcc: ['skryta-kopie@example.org'] });
  const draft = create(212, 'Produkce festivalu', { folder: 'drafts', status: 'draft', to: [firstRecipient] });
  const draftWithoutTo = create(213, 'Produkce festivalu', { folder: 'drafts', status: 'draft', to: [], cc: [copyRecipient] });
  readingFixture.push(sent, draft, draftWithoutTo);
  for (const [folder, messages] of [
    ['sent', [[sent, `${firstRecipient}, ${secondRecipient}`]]],
    ['drafts', [[draft, firstRecipient], [draftWithoutTo, 'Pole Komu je prázdné']]],
  ]) {
    await page.goto(`${loopback(server)}/#mail/8/${second.id}/${folder}`);
    for (const [message, recipients] of messages) {
      await row(message.id).waitFor();
      assert.equal(await page.locator('.message-list th.message-sender').textContent(), 'Komu');
      const messageRow = page.locator('.message-row').filter({ has: row(message.id) });
      const correspondent = messageRow.locator(desktop ? '.message-sender > span' : '.mobile-correspondent > span');
      assert.equal(await correspondent.isVisible(), true);
      assert.equal(await correspondent.getAttribute('title'), recipients);
    }
  }
  console.log(`Thread reading, exact target, 208 messages, retry and refresh passed (${desktop ? 'desktop' : '320/390 px'})`);
}

async function assertNewsletters(browser, signedIn) {
  const page = await browser.newPage({ viewport: desktopViewport, colorScheme: 'light', storageState: await signedIn.context().storageState() });
  page.setDefaultTimeout(8000);
  const calls = [];
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  let allowed = false;
  let campaign;
  let preview;
  let organizerRevision = 1;
  let testAvailability = { status: 'ready', limit: 3, remaining: 1, retryAt: null };
  let acceptedRequest;
  const queuedAt = '2026-06-02T08:30:00Z';
  const subscribers = [
    ['Alena', 'Dvořáková', 'alena.dvorakova'], ['Barbora', 'Jelínková', 'barbora.jelinkova'],
    ['David', 'Beneš', 'david.benes'], ['Eliška', 'Horáková', 'eliska.horakova'],
    ['Jakub', 'Novotný', 'jakub.novotny'], ['Jana', 'Svobodová', 'jana.svobodova'],
    ['Klára', 'Králová', 'klara.kralova'], ['Petr', 'Veselý', 'petr.vesely'],
  ].map(([firstName, lastName, address], index) => ({
    id: 'subscriber-' + index, email: address + '@example.org', firstName, lastName,
    source: index % 2 ? 'Přihláška na Velehradě' : 'Klub absolventů', consentedAt: '2026-05-18T14:00:00Z',
  }));
  const deliveries = subscribers.map(({ id, email }, index) => ({
    id, recipient: email, state: index === 1 ? 'bounce' : index === 4 ? 'accepted' : index === 6 ? 'open' : 'delivery',
    state_at: queuedAt, accepted_at: queuedAt, delivered_at: index === 1 || index === 4 ? null : queuedAt,
  }));
  const archive = [
    ['velehrad-jaro', 'Jarní zprávy z Velehradu', '2026-05-13T08:30:00Z', { delivery: 118, bounce: 2 }],
    ['velehrad-pozvanka', 'Pozvánka na absolventské setkání', '2026-04-23T09:00:00Z', { delivery: 112 }],
    ['velehrad-duben', 'Dubnový přehled Klubu absolventů', '2026-04-01T10:00:00Z', { delivery: 105, suppressed: 1 }],
  ].map(([id, title, queuedAt, counts]) => ({ id, title, queuedAt, counts, deliveredCount: counts.delivery, state: 'materialized' }));
  await page.route('**/rest/v1/rpc/get_operator_access_v1', route => route.fulfill({ json: {
    units: [{ id: 21, title: 'Velehrad' }, { id: 22, title: 'Hosté' }],
  } }));
  await page.route('**/rest/v1/rpc/can_open_unit_newsletters', route =>
    route.fulfill({ json: allowed && route.request().postDataJSON().p_unit === 21 }));
  // An imported organizer can upload to its own project, not the default one.
  await page.route('**/rest/v1/rpc/get_image_project_access_v1', (route) => {
    const { p_project, p_occasion, p_unit } = route.request().postDataJSON();
    return route.fulfill({ json: p_project === 'a' && p_occasion === null && p_unit === 21 });
  });
  const imageUrl = 'https://a.img.festapp.net/images/newsletter-browser-fixture.jpg';
  const templates = await Promise.all(['invitation-abstract', 'events-abstract'].map(async name => ({
    url: imageUrl.replace('fixture', name),
    bytes: await readFile(join(dist, 'newsletter', name + '.jpg')),
  })));
  const image = Buffer.concat([templates[0].bytes, Buffer.from('webmail-drop-fixture')]);
  const cors = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization,content-type',
    'Access-Control-Allow-Methods': 'POST,OPTIONS' };
  await page.route('https://image-api.festapp.net/upload', route => {
    if (route.request().method() === 'OPTIONS') return route.fulfill({ status: 204, headers: cors });
    const upload = route.request().postDataBuffer();
    if (!upload?.includes(Buffer.from('name="projectId"\r\n\r\na\r\n'))) {
      return route.fulfill({ status: 403, json: { error: { code: 'FORBIDDEN' } }, headers: cors });
    }
    const asset = upload.includes(image) ? undefined : templates.find(({ bytes }) => upload?.includes(bytes));
    return route.fulfill({ json: { url: asset?.url ?? imageUrl }, headers: cors });
  });
  for (const { url, bytes } of [...templates, { url: imageUrl, bytes: image }]) {
    await page.route(url, route => route.fulfill({ body: bytes, contentType: 'image/jpeg' }));
  }
  await page.route('**/functions/v1/newsletter', route => {
    const data = route.request().postDataJSON();
    calls.push(data);
    const reply = json => route.fulfill({ json });
    switch (data.action) {
      case 'list': return reply({ available: true, campaigns: campaign ? [campaign] : [],
        forms: [{ id: 45, title: 'Registrace', occasionTitle: 'Letní setkání' }], senders: [],
        preferredSenderId: null, defaultFrom: first.address, externalCount: 0, compositionKinds: [], compositionTargets: [] });
      case 'contacts': {
        const source = data.formId ? subscribers.slice(0, 3).map(({ id, email, consentedAt }) => ({ id, email, consentedAt })) : subscribers;
        const matching = source.filter(row => [row.email, row.firstName, row.lastName].join(' ').toLowerCase().includes(data.search.toLowerCase()));
        return reply({ contacts: matching, total: matching.length, organizerRevision: data.formId ? undefined : organizerRevision });
      }
      case 'exportContacts':
        assert.equal(data.organizerRevision, organizerRevision);
        return reply({ contacts: subscribers, asOf: queuedAt });
      case 'saveContacts': {
        assert.equal(data.organizerRevision, organizerRevision);
        for (const contact of data.contacts) {
          assert.equal(data.consentConfirmed, true);
          subscribers.push({ ...contact, id: 'import-' + contact.email });
        }
        for (const update of data.updates) {
          const contact = subscribers.find(({ id }) => id === update.contactId);
          assert.equal(contact.firstName, update.previousFirstName);
          assert.equal(contact.lastName, update.previousLastName);
          contact.firstName = update.firstName;
          contact.lastName = update.lastName;
        }
        for (const contactId of data.removals) {
          const index = subscribers.findIndex(({ id }) => id === contactId);
          assert.notEqual(index, -1);
          subscribers.splice(index, 1);
        }
        organizerRevision++;
        return reply({ saved: true });
      }
      case 'history': {
        const rows = [...(campaign?.queuedAt ? [campaign] : []), ...archive];
        return reply({ campaigns: rows.filter(row => !data.search || row.title.toLowerCase().includes(data.search.toLowerCase())), next: null });
      }
      case 'get': return reply(data.campaignId === campaign?.id ? campaign : archive.find(row => row.id === data.campaignId));
      case 'renderDraft': {
        const nodes = data.draft.document?.content ?? [];
        const html = nodes.map(row => {
          if (row.type === 'image') return '<img src="' + row.attrs.src + '" alt="' + row.attrs.alt + '" width="600">';
          if (row.type === 'horizontalRule') return '<hr>';
          const content = (row.content ?? []).map(item => item.marks?.some(mark => mark.type === 'bold') ?
            '<strong>' + item.text + '</strong>' : item.text).join('');
          return row.type === 'heading' ? '<h2>' + content + '</h2>' : '<p>' + content + '</p>';
        }).join('');
        preview = { html, text: data.draft.body, subject: data.draft.subject,
          from: first.address, replyTo: first.address, imageSources: nodes.filter(row => row.type === 'image').map(row => row.attrs.src) };
        return reply({ preview });
      }
      case 'save': {
        const revision = campaign?.id === data.campaignId ? campaign.revision : 0;
        assert.equal(data.revision, revision);
        campaign = { ...data, id: data.campaignId, revision: revision + 1, state: 'draft', counts: {}, canStop: false };
        return reply(campaign);
      }
      case 'deleteDraft':
        assert.equal(data.campaignId, campaign?.id);
        assert.equal(data.revision, campaign?.revision);
        assert.equal(campaign?.state, 'draft');
        campaign = undefined;
        return reply({ deleted: true });
      case 'preview':
        assert.equal(data.revision, campaign.revision);
        return reply({ preview, count: 2, maxRecipients: 0, testAvailable: testAvailability.status === 'ready', testAvailability,
          recipientList: ['ada@example.org', 'petr@example.org'], recipientNames: ['Ada', 'Petr'], previewKey: 'fixture-preview' });
      case 'test':
        assert.equal(testAvailability.status, 'ready');
        assert.equal(data.campaignId, campaign.id);
        assert.equal(data.revision, campaign.revision);
        testAvailability = { status: 'daily_limit', limit: 3, remaining: 0, retryAt: null };
        return reply({ testAvailability });
      case 'confirm':
        if (acceptedRequest) {
          assert.deepEqual(data, acceptedRequest);
          return reply(campaign);
        }
        acceptedRequest = data;
        campaign = { ...campaign, queuedAt, state: 'queued', canStop: true, deliveredCount: 6, counts: { delivery: 5, bounce: 1, accepted: 1, open: 1, waiting: 1 } };
        return route.abort('failed');
      case 'status': return reply({ ...campaign, testAvailability });
      case 'stop':
        assert.equal(data.campaignId, campaign?.id);
        campaign = { ...campaign, state: 'stopped', canStop: false };
        return reply(campaign);
      case 'deliveryPage': return reply({ rows: deliveries.filter(row =>
        (!data.state || row.state === data.state || (data.state === 'confirmed' && row.delivered_at)) && row.recipient.includes(data.search)), next: null });
      case 'deliveryDetail': {
        const row = deliveries.find(row => row.id === data.recipientId);
        return reply({ attempts: [{ id: 'attempt', state: 'accepted', at: queuedAt }],
          events: [{ type: 'send', at: queuedAt }, { type: row.state === 'bounce' ? 'bounce' : 'delivery', at: queuedAt }] });
      }
      default: return route.fulfill({ status: 400 });
    }
  });
  const start = loopback(server) + '/?organization=8';
  await page.route('**/mail-api/config', route => route.fulfill({ json: {
    url: loopback(server), anonKey: 'fixture', organizations: [{
      id: 8, name: 'Absolventský Velehrad', brandName: 'AV pošta', palette: tenantPalette,
      mailOrigin: loopback(server), appOrigin: loopback(festappSource), timeZone: 'Europe/Prague',
    }],
  } }));
  const unavailable = page.getByText('V této organizaci nemáte přístup k newsletterovým kampaním.');
  const deniedLink = loopback(server) + '/?view=newsletters&organization=8&unit=22';

  const mailboxAccessChecked = Promise.all([21, 22].map(unit => page.waitForResponse(response =>
    response.url().endsWith('/rpc/can_open_unit_newsletters') && response.request().postDataJSON().p_unit === unit)));
  await page.goto(start);
  await page.getByRole('button', { name: /Doručené/ }).first().waitFor();
  await Promise.all((await mailboxAccessChecked).map(response => response.finished()));
  assert.equal(await page.getByRole('link', { name: 'Newslettery' }).count(), 0);

  await page.goto(deniedLink);
  await unavailable.waitFor().catch(async error => {
    throw new Error('Newsletter access check failed: ' + (errors.join(', ') || (await page.locator('body').innerText()).slice(0, 160)), { cause: error });
  });
  assert.deepEqual(calls, []);
  allowed = true;
  await page.goto(deniedLink);
  await unavailable.waitFor();
  assert.deepEqual(calls, []);

  await page.goto(start);
  const account = page.getByLabel('Účet', { exact: true });
  const panel = page.locator('.account-panel');
  const brand = page.locator('.topbar .brand');
  await brand.getByText('AV pošta', { exact: true }).waitFor();
  if (guideLogo) await brand.locator('img').evaluate(image => image.decode());
  await account.click();
  await panel.getByText(ownUser.email, { exact: true }).waitFor();
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-av-posta-vzor.png') });
  await page.keyboard.press('Escape');
  await page.getByRole('link', { name: 'Newslettery' }).click();
  await page.getByRole('heading', { name: 'Newslettery', exact: true }).waitFor();
  await brand.getByText('AV pošta', { exact: true }).waitFor();
  if (guideLogo) await brand.locator('img').evaluate(image => image.decode());
  assert.equal(await page.title(), 'Festapp Newslettery');
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-hlavicka.png') });
  const mailLink = panel.getByRole('link', { name: 'Otevřít Poštu' });
  assert.equal(await mailLink.count(), 0);
  assert.equal(await page.getByRole('combobox', { name: 'Jazyk', exact: true }).count(), 0);
  await account.click();
  await panel.getByText(ownUser.name, { exact: true }).waitFor();
  await panel.getByText(ownUser.email, { exact: true }).waitFor();
  await panel.getByRole('group', { name: 'Vzhled pošty' }).waitFor();
  await panel.getByRole('button', { name: 'Odhlásit se' }).waitFor();
  const language = panel.getByRole('combobox', { name: 'Jazyk', exact: true });
  await pickOption(language, 'English');
  await page.getByRole('heading', { name: 'Newsletters', exact: true }).waitFor();
  await pickOption(panel.getByRole('combobox', { name: 'Language', exact: true }), 'Čeština');
  await mailLink.waitFor();
  assert.equal(new URL(await mailLink.getAttribute('href'), page.url()).href, start);
  await page.getByRole('button', { name: 'Jarní zprávy z Velehradu', exact: true }).waitFor();
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-ucet.png') });
  await page.setViewportSize({ width: 320, height: 760 });
  const accountPanel = await panel.boundingBox();
  assert.ok(accountPanel && accountPanel.x >= 0 && accountPanel.x + accountPanel.width <= 320);
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-ucet-mobil.png') });
  await page.setViewportSize(desktopViewport);
  await page.keyboard.press('Escape');
  await mailLink.waitFor({ state: 'hidden' });
  assert.equal(await account.evaluate(element => element === document.activeElement), true);
  const button = name => page.getByRole('button', { name, exact: true });
  const historyTitle = page.getByRole('heading', { name: 'Historie rozesílek', exact: true });
  const subscribersTitle = page.getByRole('heading', { name: 'Odběratelé', exact: true });
  await historyTitle.waitFor();
  await button('Odběratelé').click();
  await subscribersTitle.waitFor();
  await page.goBack();
  await historyTitle.waitFor();
  await page.goForward();
  await subscribersTitle.waitFor();
  await page.goBack();
  await historyTitle.waitFor();
  await button('Nový newsletter').click();
  const organizer = page.getByRole('combobox', { name: 'Pořadatel', exact: true });
  await organizer.click();
  const organizers = organizer.locator('..').getByRole('option');
  await organizers.first().waitFor();
  assert.deepEqual(await organizers.allTextContents(), ['Velehrad']);
  await organizer.press('Escape');
  const subject = page.getByLabel('Předmět', { exact: true });
  const discard = page.getByRole('dialog', { name: 'Zahodit neuložené změny newsletteru?' });
  const editorUrl = page.url();
  await subject.fill('Rozpracovaná pozvánka');
  await account.click();
  await mailLink.click();
  await discard.getByRole('button', { name: 'Zrušit' }).click();
  assert.equal(page.url(), editorUrl);
  assert.equal(await subject.inputValue(), 'Rozpracovaná pozvánka');
  await button('Historie rozesílek').click();
  if (screenshotDir) {
    await discard.waitFor();
    await discard.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
    await page.screenshot({ path: join(screenshotDir, 'newsletter-zahodit-zmeny.png') });
  }
  await discard.getByRole('button', { name: 'Zrušit' }).click();
  assert.equal(await subject.inputValue(), 'Rozpracovaná pozvánka');
  await page.goBack();
  await discard.waitFor();
  assert.equal(page.url(), editorUrl);
  await page.keyboard.press('Escape');
  await discard.waitFor({ state: 'detached' });
  assert.equal(await subject.inputValue(), 'Rozpracovaná pozvánka');
  await page.evaluate(() => history.back());
  await discard.getByRole('button', { name: 'Zahodit změny' }).click();
  await historyTitle.waitFor();
  await page.goForward();
  await subject.waitFor();
  assert.equal(await subject.inputValue(), '');
  const invitation = button('Pozvánka na přednášku');
  const digest = button('Přehled akcí');
  const templatesToggle = page.locator('.newsletter-template-choice:has(.newsletter-picker) > summary');
  await invitation.waitFor();
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-sablony.png') });
  await invitation.click();
  const editor = page.getByRole('textbox', { name: 'Text zprávy', exact: true });
  const emailPreview = page.locator('.newsletter-preview iframe').contentFrame();
  const invitationTitle = editor.getByRole('heading', { name: 'Jak vzniká město' });
  await invitationTitle.waitFor();
  const invitationPhoto = emailPreview.getByRole('img', { name: 'Abstraktní kompozice v terakotové a krémové' });
  await invitationPhoto.waitFor();
  await invitationPhoto.evaluate(image => image.decode());
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-pozvanka.png') });
  await templatesToggle.click();
  await digest.click();
  const replaceTemplate = page.getByRole('dialog', { name: 'Nahradit obsah newsletteru?' });
  await replaceTemplate.waitFor();
  assert.ok(await replaceTemplate.evaluate(dialog => {
    const { x, y, width, height } = dialog.getBoundingClientRect();
    return Math.abs(x + width / 2 - innerWidth / 2) < 2 && Math.abs(y + height / 2 - innerHeight / 2) < 2;
  }));
  assert.equal(await replaceTemplate.getByRole('button', { name: 'Zrušit' }).evaluate(button => button === document.activeElement), true);
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-zmena-sablony.png') });
  await page.keyboard.press('Escape');
  await replaceTemplate.waitFor({ state: 'hidden' });
  await invitationTitle.waitFor();
  await digest.click();
  await replaceTemplate.getByRole('button', { name: 'Použít šablonu' }).click();
  await editor.getByRole('heading', { name: 'Co nás čeká' }).waitFor();
  const digestPhoto = emailPreview.getByRole('img', { name: 'Abstraktní kompozice v olivové a krémové' });
  await digestPhoto.waitFor();
  await digestPhoto.evaluate(image => image.decode());
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-prehled-akci.png') });
  await templatesToggle.click();
  await invitation.click();
  await replaceTemplate.getByRole('button', { name: 'Použít šablonu' }).click();
  await invitationTitle.waitFor();
  await page.locator('.newsletter-delivery-settings summary').click();
  await page.getByRole('checkbox', { name: /Registrace/ }).check();
  await page.locator('.newsletter-delivery-settings summary').click();
  await page.getByLabel('Předmět', { exact: true }).fill('Letní program');
  await page.locator('.newsletter-editor-actions').getByRole('button', { name: 'Zavřít' }).click();
  await discard.getByRole('button', { name: 'Zrušit' }).click();
  assert.equal(await subject.inputValue(), 'Letní program');

  await page.getByRole('button', { name: /HTML/ }).click();
  const source = page.getByRole('textbox', { name: 'Upravit HTML zprávy' });
  assert.match(await source.inputValue(), /Jak vzniká město/);
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-html-editor.png') });
  await source.fill('<h2>Letní program</h2><p>Vítejte na Velehradě. <strong>Večerní koncert</strong> začíná v sobotu.</p>');
  await button('Použít').click();
  await editor.getByText('Večerní koncert').waitFor();
  assert.equal(await editor.locator('strong').innerText(), 'Večerní koncert');

  await button('+ Obrázek').click();
  const imageDrop = page.locator('.rich-text-image-drop');
  await imageDrop.getByRole('button', { name: 'Vybrat obrázky' }).waitFor();
  const pendingPhoto = page.waitForResponse(response => response.url().endsWith('/upload') && response.request().method() === 'POST');
  await imageDrop.evaluate((element, jpeg) => {
    const bytes = Uint8Array.from(atob(jpeg), char => char.charCodeAt(0));
    const drop = new DataTransfer();
    drop.items.add(new File([bytes], 'koncert.jpg', { type: 'image/jpeg' }));
    element.dispatchEvent(new DragEvent('drop', { bubbles: true, cancelable: true, dataTransfer: drop }));
  }, image.toString('base64'));
  await pendingPhoto;
  await editor.locator('img').waitFor();
  await editor.locator('img').click();
  await page.getByLabel('Alternativní text').fill('Klavír na pódiu');
  await page.locator('.newsletter-preview strong').filter({ hasText: 'Letní program' }).waitFor();
  await page.locator('.newsletter-preview iframe').contentFrame().getByRole('img', { name: 'Klavír na pódiu' }).waitFor();
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-vizualni-editor.png') });
  await page.setViewportSize(mobileViewport);
  await editor.getByRole('heading', { name: 'Letní program' }).waitFor();
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  await page.setViewportSize(desktopViewport);
  await button('Uložit koncept').click();
  await page.waitForURL(url => !url.hash.includes('new=1'));
  const savedDraftUrl = page.url();
  await page.reload();
  await subject.waitFor();
  assert.equal(page.url(), savedDraftUrl);
  assert.equal(await subject.inputValue(), 'Letní program');
  await editor.getByRole('img', { name: 'Klavír na pódiu' }).waitFor();
  await emailPreview.getByRole('img', { name: 'Klavír na pódiu' }).evaluate(image => image.decode());

  await button('Zkontrolovat příjemce').click();
  await page.getByText('Příjemci nad okamžitou kapacitu zůstanou ve frontě.', { exact: false }).waitFor();
  await button('Poslat si test').click();
  await page.getByRole('status').filter({ hasText: 'Testovací e-mail pro vaši ověřenou adresu byl zařazen do fronty.' }).waitFor();
  assert.equal(await button('Poslat si test').isDisabled(), true);
  await page.getByText('Vyčerpali jste limit testovacích e-mailů za 24 hodin.').waitFor();
  assert.equal(calls.filter(row => row.action === 'test').length, 1);
  assert.equal(calls.some(row => row.action === 'confirm'), false);
  assert.equal(campaign.state, 'draft');
  testAvailability = { status: 'ready', limit: 3, remaining: 1, retryAt: null };
  await button('Aktualizovat dostupnost testu').click();
  await page.getByText('Zbývá 1 z 3 testů', { exact: false }).waitFor();
  assert.equal(await button('Poslat si test').isEnabled(), true);

  const omittedRecipient = page.getByRole('checkbox', { name: /petr@example.org/ });
  const retainedRecipient = page.getByRole('checkbox', { name: /ada@example.org/ });
  await omittedRecipient.uncheck();
  await retainedRecipient.uncheck();
  assert.equal(await button('Odeslat').isDisabled(), true);
  await retainedRecipient.check();
  await page.goBack();
  await editor.getByRole('heading', { name: 'Letní program' }).waitFor();
  await page.goForward();
  assert.equal(await omittedRecipient.isChecked(), false);
  assert.deepEqual(campaign.formIds, [45]);
  assert.equal(campaign.draft.edition.style, 'feature');
  const authored = campaign.draft.document.content;
  assert.ok(authored.some(row => row.type === 'heading' && row.content[0].text === 'Letní program'));
  assert.ok(authored.some(row => row.type === 'image' && row.attrs.src === imageUrl && row.attrs.alt === 'Klavír na pódiu'));
  await button('Odeslat').click();
  await button('Potvrdit odeslání').waitFor();
  await page.goBack();
  await button('Odeslat').waitFor();
  await page.goForward();
  assert.equal(calls.some(row => row.action === 'confirm'), false);
  await button('Potvrdit odeslání').click();
  await page.getByRole('alert').waitFor();
  await button('Potvrdit odeslání').click();
  await page.getByText('Newsletter byl zařazen do fronty.').waitFor();
  assert.ok(calls.every(row => row.unitId === 21 && row.workspace === 'mail'));
  const confirmations = calls.filter(row => row.action === 'confirm');
  assert.equal(confirmations.length, 2);
  assert.deepEqual(confirmations[0], confirmations[1]);
  assert.equal(confirmations[0].previewKey, 'fixture-preview');
  assert.equal(confirmations[0].confirmedCount, 1);
  assert.equal(confirmations[0].excludedRecipientMask, '02');
  await page.getByRole('table', { name: 'Přehled doručení' }).waitFor();
  await page.goBack();
  const history = page.getByRole('table', { name: 'Historie rozesílek' });
  await history.getByRole('button', { name: 'Jarní zprávy z Velehradu' }).waitFor();
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-historie.png') });
  await page.getByLabel('Vyhledat kampaň').fill('Letní');
  await history.getByRole('button', { name: 'Jarní zprávy z Velehradu' }).waitFor({ state: 'detached' });
  await history.getByRole('button', { name: 'Letní program' }).click();
  const report = page.getByRole('table', { name: 'Přehled doručení' });
  await report.getByRole('button', { name: 'alena.dvorakova@example.org' }).waitFor();
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-doruceni.png') });
  await pickOption(page.getByRole('combobox', { name: 'Stav doručení' }), 'Doručeno');
  await report.getByRole('button', { name: 'klara.kralova@example.org' }).waitFor();
  assert.equal(await report.getByRole('row').count(), 7);
  await pickOption(page.getByRole('combobox', { name: 'Stav doručení' }), 'Nedoručeno');
  await report.getByRole('button', { name: 'barbora.jelinkova@example.org' }).click();
  const detail = page.getByRole('dialog', { name: 'barbora.jelinkova@example.org' });
  await detail.getByRole('heading', { name: 'Pokusy o odeslání' }).waitFor();
  assert.equal(await report.getByRole('row').count(), 2);
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-detail-doruceni.png') });
  await page.keyboard.press('Escape');
  await detail.waitFor({ state: 'detached' });
  await button('Zastavit kampaň').click();
  const stopDialog = page.getByRole('dialog', { name: 'Zastavit kampaň?' });
  await stopDialog.getByRole('button', { name: 'Zastavit kampaň' }).click();
  await page.getByText('Zastaveno', { exact: true }).waitFor();
  assert.equal(calls.filter(row => row.action === 'stop').length, 1);
  await button('Zpět na historii').click();
  assert.equal(await page.getByLabel('Vyhledat kampaň').inputValue(), 'Letní');
  await button('Odběratelé').click();
  const audience = page.getByRole('table', { name: 'Odběratelé' });
  await audience.getByText('Alena Dvořáková').waitFor();
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-odberatele.png') });
  await button('Přidat odběratele').click();
  const importForm = page.locator('form').filter({ has: page.getByLabel('Načíst CSV nebo TSV') });
  await importForm.getByLabel('Načíst CSV nebo TSV').setInputFiles({
    name: 'odberatele.csv', mimeType: 'text/csv',
    buffer: Buffer.from('email,first_name,last_name,consented_at,consent_source\ntereza@example.org,Tereza,Nová,2026-05-01,Setkání absolventů'),
  });
  const importButton = importForm.getByRole('button', { name: 'Přidat odběratele' });
  await importButton.click();
  assert.equal(calls.some(row => row.action === 'saveContacts'), false);
  await importForm.getByRole('checkbox').check();
  await importButton.click();
  await audience.getByText('Tereza Nová').waitFor();
  await audience.getByRole('button', { name: 'tereza@example.org' }).click();
  const imported = page.getByRole('dialog', { name: 'tereza@example.org' });
  await imported.getByText('Setkání absolventů').waitFor();
  await imported.getByRole('button', { name: 'Upravit jméno' }).click();
  await imported.getByLabel('Příjmení', { exact: true }).fill('Procházková');
  await imported.getByRole('button', { name: 'Uložit změny' }).click();
  await imported.getByText('Tereza Procházková').waitFor();
  await page.keyboard.press('Escape');
  await imported.waitFor({ state: 'detached' });
  const csvDownload = page.waitForEvent('download');
  await button('Exportovat CSV').click();
  const csv = await csvDownload;
  assert.equal(csv.suggestedFilename(), 'newsletter-contacts.csv');
  const csvContents = await readFile(await csv.path(), 'utf8');
  assert.match(csvContents, /"tereza@example\.org","Tereza","Procházková","2026-05-01T00:00:00\.000Z","Setkání absolventů"/);
  await page.getByLabel('Vyhledat odběratele').fill('barbora');
  await audience.getByText('Alena Dvořáková').waitFor({ state: 'detached' });
  await audience.getByRole('button', { name: 'barbora.jelinkova@example.org' }).click();
  const subscriber = page.getByRole('dialog', { name: 'barbora.jelinkova@example.org' });
  await subscriber.getByText('Přihláška na Velehradě').waitFor();
  await subscriber.getByRole('button', { name: 'Odhlásit odběratele' }).click();
  const unsubscribe = page.getByRole('dialog', { name: 'Odhlásit odběratele?' });
  await unsubscribe.getByText('Odhlásit adresu barbora.jelinkova@example.org z odběru newsletterů tohoto pořadatele?').waitFor();
  if (screenshotDir) await page.screenshot({ path: join(screenshotDir, 'newsletter-odhlasit-odberatele.png') });
  await page.keyboard.press('Escape');
  await unsubscribe.waitFor({ state: 'detached' });
  await subscriber.waitFor();
  assert.equal(calls.some(row => row.action === 'saveContacts' && row.removals.length > 0), false);
  await subscriber.getByRole('button', { name: 'Odhlásit odběratele' }).click();
  await unsubscribe.getByRole('button', { name: 'Odhlásit odběratele' }).click();
  await subscriber.waitFor({ state: 'detached' });
  await audience.getByRole('button', { name: 'barbora.jelinkova@example.org' }).waitFor({ state: 'detached' });
  assert.equal(calls.filter(row => row.action === 'saveContacts' && row.removals.length > 0).length, 1);
  await pickOption(page.getByRole('combobox', { name: 'Zdroj odběru' }), 'Letní setkání · Registrace');
  await audience.getByRole('button', { name: 'alena.dvorakova@example.org' }).click();
  const formSubscriber = page.getByRole('dialog', { name: 'alena.dvorakova@example.org' });
  await formSubscriber.getByText('Letní setkání · Registrace').waitFor();
  assert.equal(await formSubscriber.getByRole('button', { name: 'Upravit jméno' }).count(), 0);
  assert.ok(calls.some(row => row.action === 'contacts' && row.formId === 45));
  assert.ok(calls.every(row => row.unitId === 21 && row.workspace === 'mail'));
  await page.keyboard.press('Escape');
  await button('Nový newsletter').click();
  await invitation.click();
  await invitationTitle.waitFor();
  await page.getByLabel('Předmět', { exact: true }).fill('Koncept k odstranění');
  await page.locator('.newsletter-delivery-settings summary').click();
  await page.getByRole('checkbox', { name: /Registrace/ }).check();
  await button('Uložit koncept').click();
  await button('Smazat koncept').click();
  const deleteDialog = page.getByRole('dialog', { name: 'Smazat koncept newsletteru?' });
  await deleteDialog.getByRole('button', { name: 'Zrušit' }).click();
  assert.equal(calls.some(row => row.action === 'deleteDraft'), false);
  await button('Smazat koncept').click();
  await deleteDialog.getByRole('button', { name: 'Smazat koncept' }).click();
  await page.getByText('Koncept byl smazán.').waitFor();
  await historyTitle.waitFor();
  await button('Koncept k odstranění').waitFor({ state: 'detached' });
  assert.equal(calls.filter(row => row.action === 'deleteDraft').length, 1);
  await account.click();
  await mailLink.click();
  await page.waitForURL(start);
  await page.getByRole('link', { name: 'Newslettery' }).waitFor();
  await page.route('**/mail-api/config', route => route.fulfill({ json: {
    url: loopback(server), anonKey: 'fixture', organizations: [{
      id: 3, name: 'vstupenky.online', mailOrigin: loopback(server), appOrigin: loopback(festappSource), newsletterOnly: true,
    }],
  } }));
  const ticketsAccess = page.waitForRequest(request => request.url().endsWith('/get_operator_access_v1') &&
    request.postDataJSON().p_organization === 3);
  await page.goto(loopback(server));
  await ticketsAccess;
  await historyTitle.waitFor();
  await account.click();
  await panel.getByText(ownUser.email, { exact: true }).waitFor();
  assert.equal(await mailLink.count(), 0);
  assert.deepEqual(errors, []);
  await page.close();
}

async function assertWebmailOrigins(browser) {
  const shared = await browser.newPage({ colorScheme: 'light' });
  await shared.route('**/mail-api/config', route => route.fulfill({ json: {
    url: loopback(server), anonKey: 'fixture', shared: true, organizations: [
      { id: 8, name: 'Absolventský Velehrad', appOrigin: loopback(festappSource), mailOrigin: 'https://mail.absolventskyvelehrad.cz' },
      { id: 3, name: 'vstupenky.online', mailOrigin: loopback(server), brandName: 'Vstupenky Pošta', newsletterOnly: true },
    ],
  } }));
  await shared.goto(loopback(server));
  const sharedLogin = shared.getByRole('dialog', { name: 'Přihlášení' });
  await sharedLogin.getByText('Festapp Pošta', { exact: true }).waitFor();
  await sharedLogin.locator('.login-header img[src*="fstappicon"]').evaluate((icon) => icon.decode());
  const platform = sharedLogin.getByRole('combobox', { name: 'Platforma' });
  assert.equal(await platform.locator('.mail-select-value').evaluate((name) =>
    getComputedStyle(name).textDecorationLine), 'underline');
  assert.equal(await platform.innerText(), 'vstupenky.online');
  await shared.goto(loopback(server) + '/?organization=8');
  await platform.getByText('Absolventský Velehrad', { exact: true }).waitFor();
  await pickOption(platform, 'vstupenky.online');
  await shared.route('**/auth/v1/token?grant_type=password', route => route.fulfill({ status: 400, json: { message: 'Invalid credentials' } }));
  const passwordRequest = shared.waitForRequest(request => request.url().includes('/auth/v1/token?grant_type=password'));
  await sharedLogin.getByLabel('E-mail').fill('tester@example.org');
  await sharedLogin.getByLabel('Heslo').fill('example-password');
  await sharedLogin.getByRole('button', { name: 'Přihlásit se', exact: true }).click();
  assert.equal((await passwordRequest).postDataJSON().email, '3+tester@example.org');
  await shared.close();

  dedicatedOrigin = true;
  const direct = await browser.newPage({ viewport: { width: 390, height: 844 }, colorScheme: 'light', isMobile: true, hasTouch: true });
  await direct.goto(loopback(server));
  const login = direct.getByRole('dialog', { name: 'Přihlášení' });
  await login.waitFor();
  const recoveryLink = login.getByRole('link', { name: 'Obnovit přístup', exact: true });
  await recoveryLink.waitFor({ state: 'visible' });
  assert.equal(await login.getByRole('link').count(), 1);
  assert.equal(await recoveryLink.getAttribute('href'), loopback(festappSource) + '/login#recover-access');
  assert.equal(await recoveryLink.getAttribute('target'), '_blank');
  assert.deepEqual((await recoveryLink.getAttribute('rel')).split(/\s+/).sort(), ['noopener', 'noreferrer']);
  assert.equal(await direct.evaluate(() => getComputedStyle(document.documentElement).getPropertyValue('--mail-primary').trim()), tenantPalette.primary);
  if (screenshotDir) await direct.screenshot({ path: join(screenshotDir, 'webmail-velehrad-prihlaseni.png'), fullPage: true });
  assert.equal(await login.getByRole('combobox', { name: 'Platforma' }).count(), 0);
  assert.equal(await direct.evaluate(() => document.activeElement?.getAttribute('name')), 'email');
  await direct.keyboard.press('Escape');
  assert.equal(await login.isVisible(), true);
  assert.equal(await login.getByRole('button', { name: 'Zavřít' }).count(), 0);
  deniedPassword = true;
  requiresMfa = true;
  await login.getByLabel('E-mail').fill('tester@example.org');
  await login.getByLabel('Heslo').fill('wrong-example-password');
  await login.getByRole('button', { name: 'Přihlásit se', exact: true }).click();
  await login.getByRole('alert').waitFor();
  await login.getByLabel('Heslo').fill('example-password');
  await login.getByRole('button', { name: 'Přihlásit se', exact: true }).click();
  await direct.getByRole('heading', { name: 'Ověřte přihlášení' }).waitFor();
  assert.equal(await direct.getByRole('button', { name: 'Schránka', exact: true }).count(), 0);
  assert.equal(await direct.getByRole('link').count(), 0);
  await direct.getByLabel('Kód z ověřovací aplikace').fill('123456');
  await direct.getByRole('button', { name: 'Ověřit', exact: true }).click();
  await direct.getByRole('button', { name: 'Schránka', exact: true }).waitFor();
  assert.equal(new URL(direct.url()).origin, loopback(server));
  assert.equal(assuranceOrganization, 8);
  deniedPassword = false;
  requiresMfa = false;
  await direct.close();

  const newsletters = await browser.newPage({ colorScheme: 'light' });
  await newsletters.route('**/mail-api/config', route => route.fulfill({ json: {
    url: loopback(server), anonKey: 'fixture', organizations: [{
      id: 3, name: 'vstupenky.online', mailOrigin: loopback(server),
      appOrigin: loopback(festappSource), newsletterOnly: true,
    }],
  } }));
  await newsletters.route('**/rest/v1/rpc/passkey_recovery_origin_v1', route => {
    assert.equal(route.request().postDataJSON().p_organization, 3);
    return route.fulfill({ json: loopback(festappSource) });
  });
  await newsletters.goto(loopback(server));
  const newsletterRecovery = newsletters.getByRole('link', { name: 'Obnovit přístup', exact: true });
  assert.equal(await newsletterRecovery.getAttribute('href'), loopback(festappSource) + '/login#recover-key');
  await newsletters.close();

  const enrollment = await browser.newPage({ colorScheme: 'light' });
  let enrollmentChecks = 0;
  let protectedRequests = 0;
  await enrollment.route('**/rest/v1/rpc/get_account_assurance_v1', route => {
    enrollmentChecks++;
    assert.equal(route.request().postDataJSON().p_organization, 8);
    return route.fulfill({ json: 'passkey_enrollment_required' });
  });
  enrollment.on('request', request => {
    if (new URL(request.url()).pathname === '/rest/v1/rpc/webmail') protectedRequests++;
  });
  await enrollment.goto(loopback(server));
  await enrollment.getByLabel('E-mail').fill('tester@example.org');
  await enrollment.getByLabel('Heslo').fill('example-password');
  await enrollment.getByRole('button', { name: 'Přihlásit se', exact: true }).click();
  await enrollment.getByRole('heading', { name: 'Vytvořte si přístupový klíč.' }).waitFor();
  const destination = enrollment.getByRole('link', { name: 'Otevřít přihlašovací stránku' });
  assert.equal(await destination.getAttribute('href'), loopback(festappSource) + '/login');
  assert.equal(await destination.getAttribute('rel'), 'noopener noreferrer');
  assert.equal(await enrollment.getByRole('button', { name: 'Vytvořit přístupový klíč' }).count(), 0);
  assert.equal(enrollmentChecks, 1);
  assert.equal(protectedRequests, 0);
  await enrollment.getByRole('button', { name: 'Odhlásit se', exact: true }).click();
  await enrollment.getByRole('dialog', { name: 'Přihlášení' }).waitFor();
  await enrollment.close();

  // Password authentication must not open the mailbox when an existing key is required.
  for (const managed of [true, false]) {
    const required = await browser.newPage({ colorScheme: 'light' });
    await required.route('**/rest/v1/rpc/get_account_assurance_v1', route =>
      route.fulfill({ json: 'passkey_required' }));
    await required.route('**/rest/v1/rpc/passkey_recovery_origin_v1', route => {
      assert.equal(route.request().postDataJSON().p_organization, 8);
      return route.fulfill({ json: managed ? loopback(festappSource) : 'https://other.example.test' });
    });
    required.on('request', request => {
      if (new URL(request.url()).pathname === '/rest/v1/rpc/webmail') protectedRequests++;
    });
    await required.goto(loopback(server));
    await required.getByLabel('E-mail').fill('tester@example.org');
    await required.getByLabel('Heslo').fill('example-password');
    await required.getByRole('button', { name: 'Přihlásit se', exact: true }).click();
    await required.getByRole('heading', { name: 'Ověřte přihlášení přístupovým klíčem' }).waitFor();
    await required.getByRole('button', { name: 'Použít přístupový klíč' }).waitFor();
    if (managed) {
      const lostKey = required.getByRole('link', { name: 'Obnovit ztracený přístupový klíč' });
      assert.equal(await lostKey.getAttribute('href'), loopback(festappSource) + '/login#recover-key');
      assert.equal(await lostKey.getAttribute('rel'), 'noopener noreferrer');
    } else {
      await required.getByText('Pokud jste přístupový klíč ztratili, obraťte se na správce organizace.').waitFor();
    }
    assert.equal(await required.getByRole('link').count(), managed ? 1 : 0);
    assert.equal(protectedRequests, 0);
    await required.close();
  }

  const google = await browser.newPage({ colorScheme: 'light' });
  await google.goto(loopback(server));
  await google.getByRole('button', { name: 'Přihlásit se přes Google', exact: true }).click();
  await google.getByText('Ověřte svůj stávající účet e-mailem a heslem.').waitFor();
  assert.equal(new URL(google.url()).origin, loopback(server));
  assert.equal(new URL(google.url()).search, '');
  await google.getByLabel('Heslo').fill('example-password');
  await google.getByRole('button', { name: 'Ověřit', exact: true }).click();
  await google.getByRole('button', { name: 'Schránka', exact: true }).waitFor();
  assert.equal(new URL(google.url()).origin + new URL(google.url()).pathname + new URL(google.url()).search, loopback(server) + '/');
  await google.close();

  const previousMail = openedMail;
  const logo = 'https://images.example.test/logo.png';
  openedMail = { ...openedMail, labels: [], html: `<style>
    @media (prefers-color-scheme: dark) { .footer { color: #eee; background-color: #222 } }
    </style><body><table style="width: 1600px; min-width: 1600px"><tr><td>
    <img alt="Logo" src="${logo}" width="1500" height="300" style="min-width: 1500px; max-width: none !important">
    </td></tr></table><p style="color: #000; min-height: 1000px">Váš účet, vaše data</p>
    <table><tr><td class="footer" bgcolor="#f5f5f5">Ochrana dat</td></tr></table></body>` };
  const passkey = await browser.newPage({ colorScheme: 'light' });
  const imageRequests = [];
  const firstLogo = Promise.withResolvers();
  await passkey.route(logo, async (route) => {
    imageRequests.push(route.request().headers().referer);
    if (imageRequests.length === 1) await firstLogo.promise;
    return route.fulfill({ contentType: 'image/jpeg', body: previewFiles.at(-1).bytes });
  });
  const template = passkey.frameLocator('.mail-body');
  const templateColors = () => template.locator('.footer').evaluate((footer) => [
    getComputedStyle(footer.ownerDocument.documentElement).backgroundColor,
    getComputedStyle(footer.ownerDocument.querySelector('p')).color,
    getComputedStyle(footer).backgroundColor,
  ]);
  await passkey.addInitScript(() => {
    Object.defineProperty(navigator.credentials, 'get', {
      value: async (options) => options.publicKey?.userVerification === 'required'
        ? { toJSON: () => ({ id: 'fixture-key' }) } : null,
    });
  });
  const readerLink = `${loopback(server)}/#mail/8/${second.id}/inbox?message=${incoming.id}`;
  await passkey.goto(readerLink);
  await passkey.getByRole('button', { name: 'Použít přístupový klíč', exact: true }).click();
  await passkey.getByRole('button', { name: 'Schránka', exact: true }).waitFor();
  await passkey.getByRole('heading', { name: incoming.subject, exact: true }).waitFor();
  assert.equal(passkey.url(), readerLink);
  assert.deepEqual(await templateColors(), ['rgb(255, 255, 255)', 'rgb(0, 0, 0)', 'rgb(245, 245, 245)']);
  const account = passkey.getByLabel('Účet', { exact: true });
  await account.click();
  const appearance = passkey.getByRole('group', { name: 'Vzhled pošty', exact: true });
  assert.equal(await appearance.getByRole('radio', { name: 'Automaticky', exact: true }).isChecked(), true);
  await appearance.getByText('Tmavý', { exact: true }).click();
  await passkey.waitForFunction(() => getComputedStyle(document.documentElement).colorScheme === 'dark');
  await passkey.reload();
  await passkey.getByRole('heading', { name: incoming.subject, exact: true }).waitFor();
  await passkey.waitForFunction(() => getComputedStyle(document.documentElement).colorScheme === 'dark');
  assert.deepEqual(await templateColors(), ['rgb(255, 255, 255)', 'rgb(0, 0, 0)', 'rgb(34, 34, 34)']);
  assert.deepEqual(imageRequests, []);
  await passkey.getByRole('button', { name: 'Zobrazit obrázky', exact: true }).click();
  try {
    await passkey.waitForFunction(() => {
      const frame = document.querySelector('.mail-body');
      return frame?.contentDocument?.querySelector('.footer') && frame.clientHeight > 1000;
    });
    const overflow = await template.locator('html').evaluate((root) => getComputedStyle(root).overflowY);
    assert.equal(overflow, 'hidden', 'A loading image must not create a second vertical scrollbar');
  } finally { firstLogo.resolve(); }
  const readerLogo = template.locator('img[alt="Logo"]');
  await readerLogo.evaluate((img) => img.decode());
  await passkey.getByRole('button', { name: 'Podrobnosti zprávy', exact: true }).click();
  await passkey.locator('.reader-details').waitFor({ state: 'visible' });
  const readerFit = async () => ({
    ...await passkey.locator('.thread').evaluate((thread) => {
      const top = (selector) => thread.querySelector(selector).getBoundingClientRect().top;
      const bottom = (selector) => thread.querySelector(selector).getBoundingClientRect().bottom;
      return {
        afterToolbar: Math.round(top('#thread-heading') - bottom('.thread-heading')),
        afterSubject: Math.round(top('.mail-meta') - bottom('#thread-heading')),
        afterSender: Math.round(top('.reader-details') - Math.max(bottom('.reader-identity'), bottom('.reader-context'))),
      };
    }),
    ...await readerLogo.evaluate((img) => {
      const root = img.ownerDocument.documentElement;
      return {
        overflow: Math.max(0, root.scrollWidth - root.clientWidth),
        imageFits: img.getBoundingClientRect().right <= root.clientWidth + 1,
      };
    }),
  });
  const desktopFit = await readerFit();
  const originalViewport = passkey.viewportSize();
  await passkey.setViewportSize({ width: 390, height: 744 });
  const mobileFit = await readerFit();
  await passkey.setViewportSize(originalViewport);
  for (const [platform, result] of [['desktop', desktopFit], ['mobile', mobileFit]]) {
    assert.ok(result.afterToolbar <= 14 && result.afterSubject <= 14 && result.afterSender <= 8 && result.overflow <= 1 && result.imageFits,
      `${platform} reader should have a compact header and fit a wide template: ${JSON.stringify(result)}`);
  }
  await passkey.getByRole('button', { name: 'Podrobnosti zprávy', exact: true }).click();
  assert.deepEqual(imageRequests, [undefined]);
  // One-message consent expires on reload; an explicit preference survives it.
  const imagePrompt = passkey.getByRole('button', { name: 'Zobrazit obrázky', exact: true });
  const imageSetting = passkey.getByRole('combobox', { name: 'Načítání externích obrázků', exact: true });
  const openImageSettings = () => passkey.getByRole('button', { name: 'Nastavení schránky', exact: true }).click();
  await passkey.reload();
  await imagePrompt.waitFor();
  assert.deepEqual(imageRequests, [undefined]);
  await passkey.getByRole('button', { name: 'Vždy načítat', exact: true }).click();
  await template.locator('img[alt="Logo"]').evaluate((img) => img.decode());
  const requestsAfterAlways = imageRequests.length;
  await openImageSettings();
  assert.equal(await imageSetting.locator('.mail-select-value').textContent(), 'Vždy načítat');
  await passkey.waitForURL(/view=settings/);
  await passkey.reload();
  assert.equal(await imageSetting.locator('.mail-select-value').textContent(), 'Vždy načítat');
  await passkey.goto(readerLink);
  await template.locator('img[alt="Logo"]').evaluate((img) => img.decode());
  assert.ok(imageRequests.length > requestsAfterAlways, 'Always loads images in the next session');
  await openImageSettings();
  await pickOption(imageSetting, 'Nikdy nenačítat');
  const requestsBeforeNever = imageRequests.length;
  await passkey.goto(readerLink);
  await template.locator('.footer').waitFor();
  assert.equal(await template.locator('img').count(), 0);
  assert.equal(await imagePrompt.count(), 0);
  assert.equal(imageRequests.length, requestsBeforeNever, 'Never blocks images after navigation');
  await openImageSettings();
  assert.equal(await imageSetting.locator('.mail-select-value').textContent(), 'Nikdy nenačítat');
  await pickOption(imageSetting, 'Ptát se před načtením');
  await passkey.goto(readerLink);
  await imagePrompt.waitFor();
  await passkey.getByRole('button', { name: 'Nikdy nenačítat', exact: true }).click();
  await imagePrompt.waitFor({ state: 'hidden' });
  assert.equal(imageRequests.length, requestsBeforeNever, 'Never in the banner does not make a request');
  await openImageSettings();
  assert.equal(await imageSetting.locator('.mail-select-value').textContent(), 'Nikdy nenačítat');
  await passkey.goto(readerLink);
  await template.locator('.footer').waitFor();
  await account.click();
  assert.equal(await appearance.getByRole('radio', { name: 'Tmavý', exact: true }).isChecked(), true);
  await appearance.getByText('Světlý', { exact: true }).click();
  await passkey.waitForFunction(() => getComputedStyle(document.documentElement).colorScheme === 'light');
  await passkey.close();
  openedMail = previousMail;
  const source = await browser.newPage({ colorScheme: 'light' });
  await source.goto(loopback(festappSource));
  await source.evaluate(({ mail, accessToken }) => {
    let popup;
    document.querySelector('[data-mail]').addEventListener('click', () => { popup = window.open(`${mail}/?festapp=1&theme=dark`); });
    window.addEventListener('message', (event) => {
      if (event.origin !== mail || event.source !== popup || event.data.type !== 'festapp-mail:token-request') return;
      popup.postMessage({ type: 'festapp-mail:token', nonce: event.data.nonce,
        colorMode: document.documentElement.dataset.appTheme ?? 'dark',
        accessToken: document.querySelector('[data-logout]') ? undefined : accessToken }, mail);
    });
  }, { mail: loopback(server), accessToken: token });
  const popover = source.waitForEvent('popup');
  await source.getByRole('button', { name: 'Pošta' }).click();
  const mail = await popover;
  await mail.getByRole('button', { name: 'Schránka', exact: true }).waitFor();
  await mail.locator('.brand').filter({ hasText: 'AV pošta' }).waitFor();
  assert.equal(await mail.title(), 'AV pošta');
  assert.equal(await mail.evaluate(() => getComputedStyle(document.documentElement).getPropertyValue('--mail-accent').trim()), tenantPalette.accent);
  await mail.locator('html[data-mail-color-mode="auto"]').waitFor({ state: 'attached' });
  const linkedAppearance = mail.getByRole('group', { name: 'Vzhled pošty', exact: true });
  await mail.getByLabel('Účet', { exact: true }).click();
  await linkedAppearance.getByText('Tmavý', { exact: true }).click();
  await mail.getByLabel('Účet', { exact: true }).click();
  await mail.waitForFunction(() => getComputedStyle(document.documentElement).colorScheme === 'dark');
  await mail.getByRole('button', { name: 'Schránka', exact: true }).click();
  await mail.getByRole('menuitemradio', { name: /Přednášky/ }).click();
  await assertInboxRow(mail);
  await mail.getByRole('button', { name: /Podklady k programu/ }).click();
  const darkMessage = mail.frameLocator('.mail-body');
  await darkMessage.locator('meta[name="color-scheme"][content="dark"]').waitFor({ state: 'attached' });
  assert.equal(await darkMessage.locator('html').evaluate((root) => getComputedStyle(root).colorScheme), 'dark');
  await mail.waitForFunction(() => {
    const thread = document.querySelector('.thread');
    const body = thread?.querySelector('iframe.mail-body')?.contentDocument?.body;
    return body && getComputedStyle(body).color === getComputedStyle(thread).color;
  });
  const darkReaderContrast = await measureContrast(mail, [['heading', '#thread-heading', '.thread']]);
  assert.ok(darkReaderContrast.heading >= 4.5, 'Dark message heading contrast');
  if (screenshotDir) await mail.screenshot({ path: join(screenshotDir, 'webmail-velehrad-detail-dark.png') });
  await mail.getByRole('button', { name: 'Nastavení schránky', exact: true }).click();
  await mail.getByText('0.20.732+1336', { exact: true }).waitFor();
  await mail.getByRole('button', { name: 'Schránka', exact: true }).click();
  await mail.getByRole('menuitemradio', { name: /Registrace/ }).click();
  await source.evaluate(() => { document.documentElement.dataset.appTheme = 'light'; });
  await mail.reload();
  await mail.getByRole('button', { name: 'Schránka', exact: true }).waitFor();
  await mail.waitForFunction(() => getComputedStyle(document.documentElement).colorScheme === 'dark');
  await mail.getByLabel('Účet', { exact: true }).click();
  await linkedAppearance.getByText('Světlý', { exact: true }).click();
  await mail.getByLabel('Účet', { exact: true }).click();
  await mail.waitForFunction(() => getComputedStyle(document.documentElement).colorScheme === 'light');
  if (screenshotDir) {
    await mail.screenshot({ path: join(screenshotDir, 'webmail-velehrad-schranka.png'), fullPage: true });
    const mailSwitcher = mail.getByRole('button', { name: 'Schránka', exact: true });
    const originalViewport = mail.viewportSize();
    newMail = [
      ['Registrace', 'Rozpis služeb', 'Děkujeme za potvrzení sobotní služby.'],
      ['Petr Dvořák', 'Příjezd přednášejících', 'Na nádraží se potkáme v osm hodin.'],
      ['Tým programu', 'Změna sálu', 'Odpolední přednáška bude v hlavním sále.'],
      ['Eva Malá', 'Fotografie ze setkání', 'Posílám odkaz na společné album.'],
      ['Martin Novák', 'Páteční zkouška', 'Zvukovou techniku připravíme po obědě.'],
      ['Dobrovolníci', 'Jmenovky', 'Můžeme si je vyzvednout u vstupu?'],
    ].map(([from, subject, text], index) => ({
      ...incoming, id: crypto.randomUUID(), threadId: undefined, from, fromName: undefined, subject, text, html: '',
      attachments: [], labels: [], read: index > 1, starred: index === 1,
    }));
    await mailSwitcher.click();
    await mail.getByRole('menuitemradio', { name: /Přednášky/ }).click();
    await mail.getByRole('button', { name: /Rozpis služeb/ }).waitFor();
    await mail.screenshot({ path: join(screenshotDir, 'webmail-velehrad-seznam-desktop.png') });
    await mailSwitcher.click();
    await mail.getByRole('menuitemradio', { name: /Registrace/ }).waitFor();
    await mail.screenshot({ path: join(screenshotDir, 'webmail-velehrad-vyber-schranky.png') });
    await mail.keyboard.press('Escape');
    await mail.setViewportSize({ width: 390, height: 844 });
    await mail.screenshot({ path: join(screenshotDir, 'webmail-velehrad-seznam-mobil.png') });
    newMail = [];
    if (originalViewport) await mail.setViewportSize(originalViewport);
    await mail.getByRole('button', { name: /Podklady k programu/ }).click();
    await mail.getByRole('heading', { name: 'Podklady k programu', exact: true }).waitFor();
    await mail.getByRole('button', { name: 'Podrobnosti zprávy', exact: true }).click();
    await mail.screenshot({ path: join(screenshotDir, 'webmail-velehrad-detail-desktop.png') });
    await mail.getByRole('button', { name: 'Podrobnosti zprávy', exact: true }).click();
    await mail.setViewportSize({ width: 390, height: 844 });
    await mail.screenshot({ path: join(screenshotDir, 'webmail-velehrad-detail-mobil.png') });
    await mail.locator('.thread-actions').getByRole('button', { name: 'Odpovědět', exact: true }).click();
    const mobileReply = mail.getByRole('dialog');
    await mobileReply.locator('.tiptap').waitFor();
    await mail.screenshot({ path: join(screenshotDir, 'webmail-velehrad-odpoved-mobil.png') });
    await mobileReply.getByRole('button', { name: 'Zavřít', exact: true }).click();
    await mobileReply.waitFor({ state: 'hidden' });
    if (originalViewport) await mail.setViewportSize(originalViewport);
    await mail.getByRole('button', { name: 'Zpět na zprávy', exact: true }).click();
    await mailSwitcher.click();
    await mail.getByRole('menuitemradio', { name: /Registrace/ }).click();
  }
  await mail.getByRole('button', { name: 'Napsat zprávu' }).click();
  const composeWindow = mail.locator('.draft-window.docked:visible');
  await composeWindow.waitFor();
  const contrast = await measureContrast(mail, [
    ['heading', '.compose-heading'],
    ['field', '.draft-window .recipient-control', undefined, 'borderTopColor'],
    ['active', '.rail nav button[aria-current]', undefined, 'borderInlineStartColor'],
  ]);
  assert.ok(contrast.heading >= 4.5, `Draft title contrast: ${contrast.heading}`);
  assert.ok(contrast.field >= 3, `Recipient field outline contrast: ${contrast.field}`);
  assert.ok(contrast.active >= 3, `Active folder indicator contrast: ${contrast.active}`);
  if (screenshotDir) {
    const recipients = composeWindow.getByRole('combobox', { name: 'Komu', exact: true });
    await recipients.fill('jana@example.org; petr@example.org');
    await recipients.press('Enter');
    await composeWindow.getByLabel('Předmět').fill('Program Absolventského Velehradu');
    await composeWindow.getByLabel('Text zprávy').fill('Dobrý den, posílám podklady k sobotnímu programu.');
    await mail.screenshot({ path: join(screenshotDir, 'webmail-av-koncept-desktop.png') });
    await mail.setViewportSize({ width: 390, height: 844 });
    await mail.getByRole('dialog', { name: 'Program Absolventského Velehradu' }).waitFor();
    await mail.screenshot({ path: join(screenshotDir, 'webmail-av-koncept-mobil.png') });
  }
  await composeWindow.getByRole('button', { name: 'Zavřít' }).click();
  await composeWindow.waitFor({ state: 'hidden' });
  if (screenshotDir) await mail.setViewportSize({ width: 1280, height: 720 });
  assert.equal(await mail.getByLabel('Heslo').count(), 0);
  assert.equal(await mail.evaluate(() => Object.keys(localStorage).some((key) => key.endsWith('-auth-token'))), false);
  await mail.getByRole('button', { name: 'Správa pošty' }).click();
  await mail.locator('.admin-settings').getByRole('button', { name: 'Přístupy', exact: true }).click();
  const noticeRow = mail.getByRole('row').filter({ hasText: 'Jana Nováková' });
  await noticeRow.getByRole('button', { name: 'Náhled oznámení' }).click();
  const notice = mail.getByRole('region', { name: 'Náhled oznámení' });
  const preview = notice.locator('iframe').contentFrame();
  await preview.getByText('registrace@example.org', { exact: false }).waitFor();
  await preview.getByText('prednasky@example.org', { exact: false }).waitFor();
  const beforeNotices = sends.length;
  await notice.getByRole('button', { name: 'Poslat test mně', exact: true }).click();
  await notice.getByText('Jeden e-mail je zařazený k odeslání.').waitFor();
  assert.equal(sends.length, beforeNotices + 1);
  assert.deepEqual(sends.at(-1).to, [ownUser.email]);
  assert.match(sends.at(-1).subject, /^\[Test\]/u);
  const notifyMember = notice.getByRole('button', { name: 'Zařadit oznámení k odeslání', exact: true });
  const memberQueued = mail.waitForResponse((response) =>
    response.url().endsWith('/rpc/webmail') && response.request().postDataJSON()?.p_action === 'send');
  await notifyMember.click();
  await memberQueued;
  await mail.waitForFunction(() => Array.from(document.querySelectorAll('.mailbox-notice button'))
    .some((button) => button.textContent === 'Zařadit oznámení k odeslání' && button.disabled));
  assert.equal(sends.length, beforeNotices + 2);
  assert.deepEqual(sends.at(-1).to, [assignedUser.email]);
  assert.deepEqual(sends.at(-1).cc, []);
  assert.deepEqual(sends.at(-1).bcc, []);
  for (const address of [first.address, second.address]) {
    assert.equal(sends.at(-1).text.split(address).length, 2);
  }
  if (screenshotDir) await mail.screenshot({ path: join(screenshotDir, 'webmail-oznameni.png') });
  await notice.getByRole('button', { name: 'Zavřít', exact: true }).click();
  const recovery = `festapp-mail/recovery/${user.id}/${first.id}/fixture`;
  await mail.evaluate((key) => localStorage.setItem(key, 'offline draft'), recovery);
  await source.evaluate(() => document.body.setAttribute('data-logout', ''));
  await mail.getByText('Otevřete Poštu z přihlášeného Festappu nebo se přihlaste přímo.').waitFor();
  assert.equal(await mail.evaluate((key) => localStorage.getItem(key), recovery), 'offline draft');
  await source.evaluate(() => document.body.removeAttribute('data-logout'));
  contextMailboxes = [first];
  const signedOutPopup = source.waitForEvent('popup');
  await source.getByRole('button', { name: 'Pošta' }).click();
  const signedOutMail = await signedOutPopup;
  await signedOutMail.getByRole('group', { name: 'Schránka', exact: true }).getByText(first.address).waitFor();
  await signedOutMail.locator('html[data-mail-color-mode="light"]').waitFor({ state: 'attached' });
  assert.equal(await signedOutMail.getByRole('button', { name: 'Schránka', exact: true }).count(), 0);
  await signedOutMail.getByLabel('Účet', { exact: true }).click();
  await signedOutMail.getByText('Petr Dvořák', { exact: true }).waitFor();
  assert.equal(await signedOutMail.getByRole('link', { name: 'Otevřít Festapp' }).getAttribute('href'), loopback(festappSource));
  if (screenshotDir) await signedOutMail.screenshot({ path: join(screenshotDir, 'webmail-ucet.png') });
  await signedOutMail.getByRole('button', { name: 'Odhlásit se' }).click();
  await signedOutMail.reload();
  await signedOutMail.getByText('Otevřete Poštu z přihlášeného Festappu nebo se přihlaste přímo.').waitFor();
  const unexpectedSource = await browser.newPage({ colorScheme: 'light' });
  await unexpectedSource.goto(loopback(server));
  const unexpected = unexpectedSource.waitForEvent('popup');
  await unexpectedSource.evaluate((origin) => { window.open(`${origin}/?festapp=1`); }, loopback(server));
  const denied = await unexpected;
  await denied.getByText('Otevřete Poštu z přihlášeného Festappu nebo se přihlaste přímo.').waitFor();
  await unexpectedSource.close();
  await source.close();
  const messageUnavailable = 'Poštu nelze otevřít. Zkontrolujte připojení a přístup ke schránce.';
  const embedded = await browser.newPage({ viewport: { width: 390, height: 844 }, colorScheme: 'light', isMobile: true });
  await embedded.addInitScript(({ accessToken, nextToken }) => {
    window.nativeMailRequests = [];
    let identity = accessToken;
    let offlineImages = true;
    window.FestappMobileMail = { postMessage(raw) {
      const message = JSON.parse(raw);
      window.nativeMailRequests.push(message);
      if (message.type === 'offlineImages') {
        offlineImages = message.enabled;
        window.dispatchEvent(new CustomEvent('festapp-mail:offline-images', { detail: offlineImages }));
        return;
      }
      if (message.type !== 'token') return;
      const send = (detail) => window.dispatchEvent(new CustomEvent('festapp-mail:mobile-token', { detail }));
      send({ nonce: 'wrong', accessToken: nextToken });
      if (identity) send({ nonce: message.nonce, accessToken: identity, offlineImages, colorMode: 'light' });
    } };
    window.switchMailAccount = () => { identity = nextToken; };
  }, { accessToken: token, nextToken: makeToken('aal1', crypto.randomUUID()) });
  const embeddedUrl = (platform, organization = 8) =>
    `${loopback(server)}/?festapp=1&mobile=${platform}&organization=${organization}&theme=light`;
  contextMailboxes = [first, second];
  for (const platform of ['ios', 'android']) {
    await embedded.goto(embeddedUrl(platform));
    await embedded.getByRole('button', { name: 'Schránka', exact: true }).waitFor();
    assert.equal(await embedded.getByLabel('Heslo').count(), 0);
    assert.deepEqual(await embedded.evaluate(() => Object.keys(localStorage).filter((key) => /auth-token|festapp-webmail-location/.test(key))), []);
  }
  await embedded.getByLabel('Účet', { exact: true }).click();
  const mobileAppearance = embedded.getByRole('group', { name: 'Vzhled pošty', exact: true });
  assert.equal(await mobileAppearance.getByRole('radio', { name: 'Automaticky', exact: true }).isChecked(), true);
  await mobileAppearance.getByText('Tmavý', { exact: true }).click();
  await embedded.reload();
  await embedded.getByRole('button', { name: 'Schránka', exact: true }).waitFor();
  await embedded.locator('html[data-mail-color-mode="dark"]').waitFor({ state: 'attached' });
  await embedded.getByLabel('Účet', { exact: true }).click();
  await mobileAppearance.getByText('Světlý', { exact: true }).click();
  const offlineImageSetting = embedded.getByRole('checkbox', { name: 'Ukládat vložené obrázky pro čtení offline' });
  assert.equal(await offlineImageSetting.isChecked(), true);
  await offlineImageSetting.uncheck();
  assert.deepEqual(await embedded.evaluate(() => window.nativeMailRequests.find(({ type }) => type === 'offlineImages')),
    { type: 'offlineImages', enabled: false });
  await embedded.goto(embeddedUrl('ios') + `&mailbox=${second.id}&message=${incoming.id}`);
  const embeddedMessage = embedded.getByRole('heading', { name: incoming.subject, exact: true });
  await embeddedMessage.waitFor();
  const closeMail = embedded.locator('.login').getByRole('button', { name: 'Zavřít', exact: true });
  assert.equal(await closeMail.count(), 0);
  const assuranceRoute = '**/rest/v1/rpc/get_account_assurance_v1';
  const unavailableAssurance = (route) => route.fulfill({ status: 503, json: { message: 'Temporary outage' } });
  await embedded.route(assuranceRoute, unavailableAssurance);
  await embedded.evaluate(() => {
    window.mailRecoveryMarker = true;
    window.dispatchEvent(new Event('festapp-mail:mobile-resume'));
  });
  const reconnecting = embedded.getByText('Obnovujeme připojení k poště…', { exact: true });
  const interrupted = reconnecting.or(embedded.getByText(messageUnavailable, { exact: true }));
  await interrupted.waitFor();
  assert.equal(await interrupted.textContent(), 'Obnovujeme připojení k poště…');
  assert.equal(await embeddedMessage.isVisible(), false);
  await closeMail.click();
  assert.equal(await embedded.evaluate(() => window.nativeMailRequests.some(({ type }) => type === 'close')), true);
  await embedded.unroute(assuranceRoute, unavailableAssurance);
  await embedded.evaluate(() => window.dispatchEvent(new Event('online')));
  await embeddedMessage.waitFor();
  assert.equal(await embedded.evaluate(() => window.mailRecoveryMarker), true);
  assert.equal(await closeMail.count(), 0);
  assert.equal(await embedded.locator('.draft-window').count(), 0);
  await embedded.getByRole('button', { name: 'Zpět na zprávy', exact: true }).click();
  await embedded.locator('.message-row').filter({ hasText: incoming.subject }).waitFor();

  const notificationReply = `&mailbox=${second.id}&message=${incoming.id}&action=reply`;
  for (const platform of ['ios', 'android']) {
    await embedded.goto(embeddedUrl(platform) + notificationReply);
    const reply = embedded.getByRole('dialog');
    await assertFullWindow(embedded, reply);
    await reply.locator('.tiptap').waitFor();
    await reply.getByText('program@example.org', { exact: true }).waitFor();
    assert.equal(await reply.getByText('koordinace@example.org', { exact: true }).count(), 0);
    await reply.getByRole('button', { name: 'Sbalit koncept' }).click();
    await embedded.getByRole('heading', { name: incoming.subject, exact: true }).waitFor();
  }
  contextMailboxes = [first, { ...second, sendAs: [] }];
  await embedded.goto(embeddedUrl('ios') + notificationReply);
  await embedded.getByRole('heading', { name: incoming.subject, exact: true }).waitFor();
  assert.equal(await embedded.locator('.draft-window').count(), 0);

  await assertReaderFooter(embedded, { disabled: true });
  await embedded.getByText('Z této schránky nemáte oprávnění odesílat poštu.').waitFor();
  contextMailboxes = [first, { ...second, sendAs: [], transportDisabled: true }];
  await embedded.goto(embeddedUrl('android') + notificationReply);
  await assertReaderFooter(embedded, { disabled: true });
  await embedded.locator('.thread-actions').getByText('Tato schránka nepřijímá ani neodesílá poštu.').waitFor();
  contextMailboxes = [first];
  await embedded.goto(embeddedUrl('android') + notificationReply);
  await embedded.getByRole('group', { name: 'Schránka', exact: true }).getByText(first.address).waitFor();
  assert.equal(await embedded.getByRole('heading', { name: incoming.subject, exact: true }).count(), 0);
  const archive = {
    ...mailbox('a381109b-c46f-4811-bd03-cc60efc02bb3', 'Archiv týmu přednášek', 'prednasky@archiv.example.org'),
    sendAs: [], transportDisabled: true,
  };
  const serviceMailboxes = [
    { ...mailbox('549e74b4-1216-4130-98a5-11617d5b3045', 'Hlášení zneužití', 'abuse@example.org'), navigationGroup: 'service' },
    { ...mailbox('5b2ab254-4225-4750-83c9-dc89dac671ac', 'Postmaster', 'postmaster@example.org'), navigationGroup: 'service' },
    { ...mailbox('433ec88b-74e4-4f69-8430-c425e379f28b', 'Zkušební pošta', 'posta-test@example.org'), navigationGroup: 'service' },
  ];
  contextMailboxes = [archive, ...serviceMailboxes, second];
  await embedded.goto(embeddedUrl('android') + `&mailbox=${archive.id}`);
  const archiveCard = embedded.locator('.mailbox-current');
  const archiveName = archiveCard.getByText(archive.name, { exact: true });
  const archiveInfo = archiveCard.getByLabel('Příjem a odesílání pošty', { exact: true });
  await archiveInfo.waitFor();
  const placement = await archiveInfo.evaluate((element) => {
    const icon = element.getBoundingClientRect();
    const name = element.closest('.mailbox-name-with-info').querySelector('strong').getBoundingClientRect();
    const card = element.closest('.mailbox-current').getBoundingClientRect();
    return icon.left >= name.right && icon.left - name.right <= 8 && icon.right <= card.right && icon.bottom <= card.bottom;
  });
  assert.equal(placement, true, 'archive information belongs beside the name inside the mailbox switcher');
  await archiveInfo.click();
  await archiveCard.getByText('Tato schránka nepřijímá ani neodesílá poštu.').waitFor();
  assert.equal(await embedded.getByRole('menuitemradio').count(), 0);
  await archiveInfo.click();
  await archiveName.click();
  const serviceSection = embedded.getByRole('menuitem', { name: /Provozní schránky/ });
  const archiveSection = embedded.getByRole('menuitem', { name: /Archivní schránky/ });
  const activeMailboxOption = embedded.getByRole('menuitemradio', { name: /Přednášky prednasky@example.org/ });
  const disabledMailboxOption = embedded.getByRole('menuitemradio', { name: /Archiv týmu přednášek.*Příjem a odesílání vypnuté/ });
  assert.equal(await serviceSection.getAttribute('aria-expanded'), 'false');
  assert.equal(await archiveSection.getAttribute('aria-expanded'), 'false');
  assert.equal(await archiveSection.evaluate((element) => element === document.activeElement), true);
  assert.equal(await embedded.getByRole('menuitemradio').count(), 1);
  assert.equal(await embedded.getByRole('menuitemradio').first().getAttribute('data-mailbox'), second.id);
  await serviceSection.click();
  assert.equal(await embedded.getByRole('group', { name: 'Provozní schránky', exact: true }).getByRole('menuitemradio').count(), 3);
  assert.equal(await disabledMailboxOption.count(), 0);
  await serviceSection.click();
  const mailboxSearch = embedded.getByRole('searchbox', { name: 'Vyhledat schránku', exact: true });
  await mailboxSearch.fill('zkusebni posta');
  assert.equal(await embedded.getByRole('menuitemradio').count(), 1);
  await embedded.getByRole('menuitemradio', { name: /Zkušební pošta/ }).waitFor();
  await mailboxSearch.clear();
  await archiveSection.press('Enter');
  assert.equal(await embedded.getByRole('menuitemradio').last().getAttribute('data-mailbox'), archive.id);
  assert.equal(await disabledMailboxOption.isEnabled(), true);
  await disabledMailboxOption.press('Home');
  assert.equal(await activeMailboxOption.evaluate((element) => element === document.activeElement), true);
  await embedded.getByRole('menuitemradio', { name: /Přednášky prednasky@example.org/ }).click();
  assert.equal(await embedded.getByLabel('Příjem a odesílání pošty', { exact: true }).count(), 0);
  contextMailboxes = [first, second];
  await embedded.evaluate(() => window.switchMailAccount());
  await embedded.getByText(messageUnavailable).waitFor();
  assert.equal(await embedded.getByLabel('Heslo').count(), 0);
  mobileAccess.mobileAndroid = false;
  // The Android tab is already at this URL. A reload must create a new bridge
  // session so the check reflects the changed server-side permission.
  await embedded.reload();
  await embedded.getByText(messageUnavailable).waitFor();
  mobileAccess.mobileAndroid = true;
  contextMailboxes = [];
  await embedded.goto(embeddedUrl('ios'));
  await embedded.getByText(messageUnavailable).waitFor();
  contextMailboxes = [first, second];
  await embedded.goto(embeddedUrl('ios', 3));
  await embedded.getByText(messageUnavailable).waitFor();
  assert.equal(await embedded.evaluate(() => window.nativeMailRequests.length), 0);
  await embedded.close();
}
