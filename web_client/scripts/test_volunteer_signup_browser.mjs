#!/usr/bin/env node
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { createServer } from 'vite';
import { createNativeBrowser } from './native_browser.mjs';

const root = path.resolve(import.meta.dirname, '..');
const entry = await readFile(path.join(root, 'index.html'), 'utf8');
const readInvitation = entry.match(/    \/\/ Keep a volunteer capability[^\n]*\n([\s\S]*?)    \/\/ Reusing an open tab/)[1];

const owner = await createNativeBrowser();
let server;
try {
    server = await createServer({
        root, configFile: false, logLevel: 'error', server: { host: '127.0.0.1', port: 0 },
        plugins: [{ name: 'volunteer-signup-fixture', configureServer(vite) {
            vite.middlewares.use(async (request, response, next) => {
                if (request.url === '/test-translations.json') {
                    response.setHeader('content-type', 'application/json');
                    response.end(await readFile(path.resolve(root, '../assets/translations/cs.json')));
                } else if (['/activities/podzimni_slavnosti', '/shifts/podzimni_slavnosti']
                    .includes(new URL(request.url, 'http://localhost').pathname)) {
                    response.setHeader('content-type', 'text/html');
                    response.end('<!doctype html><script>' + readInvitation + '</script><meta name="viewport" content="width=device-width, initial-scale=1"><div id="app"></div><div id="form-page-container"></div><script type="module" src="/tests/fixtures/volunteer_signup.js"></script>');
                } else next();
            });
        } }],
    });
    await server.listen();
    const origin = 'http://127.0.0.1:' + server.httpServer.address().port;
    owner.allow(origin);
    const context = await owner.context();
    const page = await context.newPage();
    await owner.setTopLevelColorScheme(page, 'light');
    await page.setViewportSize({ width: 320, height: 768 });
    const base = origin + '/activities/podzimni_slavnosti';
    const action = page.getByRole('button', { name: 'Přihlásit se na aktivitu' });
    const title = page.getByRole('heading', { name: 'Podzimní slavnosti' });
    const main = page.getByRole('main');
    const fitsViewport = () => page.evaluate(() => document.documentElement.scrollWidth <= innerWidth);

    await page.goto(base + '?state=loading');
    await page.waitForFunction(() => typeof window.completeVolunteerLoad === 'function');
    assert.equal(await page.getByText('Přihlašování je zavřené').count(), 0);
    await page.evaluate(() => window.completeVolunteerLoad());
    await title.waitFor();

    await page.goto(base + '?state=guest');
    await title.waitFor();
    assert.equal(await action.count(), 0);
    assert.equal(await page.getByRole('combobox').count(), 0);
    assert.equal(await page.getByText('Body: 0', { exact: true }).count(), 0);
    const pointsHelp = page.getByRole('article').getByRole('button', { name: 'Jak fungují body' });
    const explanation = page.getByRole('dialog', { name: 'Jak fungují body' });
    await pointsHelp.press('Enter');
    await explanation.getByText(/Lehká aktivita je za 1 bod, těžká za 2 body/).waitFor();
    await explanation.getByText(/4 body získáte za jednu těžkou a dvě lehké/).waitFor();
    const dialogBox = await explanation.boundingBox();
    assert.ok(dialogBox.x >= 0 && dialogBox.x + dialogBox.width <= 320);
    await page.keyboard.press('Escape');
    await explanation.waitFor({ state: 'hidden' });
    assert.equal(await pointsHelp.evaluate(button => button === document.activeElement), true);
    await pointsHelp.click();
    await explanation.getByRole('button', { name: 'Zavřít' }).click();
    await explanation.waitFor({ state: 'hidden' });
    const cardLogin = page.getByRole('article').getByRole('button', { name: 'Přihlásit se k účtu' });
    assert.ok((await cardLogin.boundingBox()).height >= 44);
    // Representative AV palette. The generated tenant stylesheet supplies these seeds in production.
    const palette = await cardLogin.evaluate(button => {
        const colors = () => {
            const style = getComputedStyle(button);
            return [style.backgroundColor, style.color].map(color => {
                const canvas = document.createElement('canvas');
                canvas.width = canvas.height = 1;
                const context = canvas.getContext('2d');
                context.fillStyle = color;
                context.fillRect(0, 0, 1, 1);
                return Array.from(context.getImageData(0, 0, 1, 1).data).slice(0, 3);
            });
        };
        const fallback = colors();
        document.documentElement.style.setProperty('--seed-3', '#BA5D3F');
        document.documentElement.style.setProperty('--seed-2', '#E0B73B');
        const light = colors();
        document.body.classList.add('dark-mode');
        const dark = colors();
        document.body.classList.remove('dark-mode');
        return { fallback, light, dark };
    });
    const luminance = rgb => rgb.map(value => value / 255)
        .map(value => value <= .04045 ? value / 12.92 : ((value + .055) / 1.055) ** 2.4)
        .reduce((sum, value, index) => sum + value * [.2126, .7152, .0722][index], 0);
    assert.notDeepEqual(palette.light[0], palette.fallback[0], 'Tenant primary color affects the action');
    assert.notDeepEqual(palette.dark[0], palette.light[0], 'Dark mode uses the tenant dark primary');
    for (const [background, foreground] of [palette.light, palette.dark]) {
        const [low, high] = [luminance(background), luminance(foreground)].sort((a, b) => a - b);
        assert.ok((high + .05) / (low + .05) >= 4.5, 'The action retains readable text contrast');
    }
    await cardLogin.click();
    await page.locator('login-modal').waitFor({ state: 'attached' });
    assert.equal(await fitsViewport(), true);

    await page.goto(base + '?state=ineligible');
    await title.waitFor();
    assert.equal(await action.count(), 0);
    await page.getByText('Přihlásit se může dobrovolník této akce.').first().waitFor();

    await page.goto(base + '?state=private');
    await main.getByText('Pro zobrazení aktivit otevřete osobní odkaz od organizátora nebo se přihlaste jako schválený dobrovolník.').waitFor();
    assert.equal(await action.count(), 0);

    await page.goto(base + '?state=closed');
    await page.getByText('Přihlašování je zavřené').first().waitFor();
    assert.equal(await action.count(), 0);

    await page.goto(base + '?state=error');
    await main.getByText('Načtení nebo aktualizace se nezdařila.').waitFor();
    await page.getByRole('button', { name: 'Zkusit znovu' }).waitFor();

    await page.goto(base + '?state=multiple');
    await title.waitFor();
    await page.getByRole('heading', { name: 'Příprava pódia' }).waitFor();
    await page.getByRole('heading', { name: 'Vítání účastníků na registračním místě' }).waitFor();
    const cleanup = page.getByRole('heading', { name: 'Závěrečný úklid' });
    await cleanup.waitFor();
    const stage = page.getByRole('article').filter({ hasText: 'Příprava pódia' });
    assert.match(await stage.innerText(), /10:00\s*[–-]\s*12:00/);
    const availability = page.getByRole('button', { name: /Jen .*voln/i });
    await availability.click();
    await cleanup.waitFor({ state: 'hidden' });
    await availability.click();
    await cleanup.waitFor();
    const day = page.getByRole('combobox', { name: 'Den' });
    const type = page.getByRole('combobox', { name: 'Typ aktivity' });
    await day.selectOption({ index: 2 });
    await cleanup.waitFor();
    await stage.waitFor({ state: 'hidden' });
    await type.selectOption({ label: 'Technika' });
    await page.getByText('Žádné aktivity').waitFor();
    await page.getByRole('button', { name: 'Zrušit filtry' }).click();
    await stage.waitFor();
    await cleanup.waitFor();
    assert.equal(await fitsViewport(), true);
    await page.setViewportSize({ width: 1280, height: 860 });
    assert.equal(await fitsViewport(), true);

    await page.setViewportSize({ width: 390, height: 844 });
    const timezone = await context.newCDPSession(page);
    await timezone.send('Emulation.setTimezoneOverride', { timezoneId: 'UTC' });
    await page.goto(origin + '/shifts/podzimni_slavnosti?preview=1');
    await title.waitFor();
    const summary = main.locator('.volunteer-signup-summary');
    assert.equal(await summary.innerText(), 'Veřejný náhled');
    assert.match(await main.getByRole('article').innerText(), /10:00\s*[–-]\s*12:00/);
    const eyebrow = main.getByText('Dobrovolnické aktivity', { exact: true });
    assert.equal(await eyebrow.evaluate(node => getComputedStyle(node, '::before').content), 'none');
    assert.equal(await page.getByRole('button', { name: 'Přihlásit se na aktivitu' }).count(), 0);
    await page.goto(origin + '/activities/podzimni_slavnosti');
    await page.getByRole('heading', { name: 'Podzimní slavnosti' }).waitFor();
    await action.focus();
    await action.press('Enter');
    await page.getByRole('button', { name: 'Zkusit znovu' }).click();
    await page.getByText('2 / 4 bodů').waitFor();
    const commandIds = await page.evaluate(() => window.commandIds);
    assert.equal(commandIds[0], commandIds[1]);
    await page.getByRole('button', { name: 'Moje aktivity' }).click();
    await page.getByRole('button', { name: 'Zrušit přihlášku' }).click();
    await page.getByText('0 / 4 bodů').waitFor();
    await page.getByText('Žádné aktivity').waitFor();
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);

    await page.goto(base + '?state=confirmed-read-error');
    await action.click();
    const retry = page.getByRole('button', { name: 'Zkusit znovu' });
    await retry.click();
    await main.getByText('Načtení nebo aktualizace se nezdařila.').waitFor();
    await retry.click();
    await page.getByText('2 / 4 bodů').waitFor();
    assert.equal(await page.evaluate(() => window.commandIds.length), 2);

    const token = 'ab'.repeat(32);
    await page.goto(origin + '/activities/podzimni_slavnosti?test=personal#invite=' + token);
    await page.getByRole('heading', { name: 'Podzimní slavnosti' }).waitFor();
    assert.equal(new URL(page.url()).hash, '');
    await main.getByText(/Osobní odkaz je jen pro vás/).waitFor();
    assert.equal(await page.getByRole('button', { name: 'Přihlásit se k účtu' }).count(), 0);
    await page.getByRole('button', { name: 'Přihlásit se na aktivitu' }).click();
    await page.getByRole('button', { name: 'Zkusit znovu' }).click();
    await page.getByText('2 / 4 bodů').waitFor();
    assert.equal(await page.evaluate(token => JSON.stringify(sessionStorage).includes(token), token), false);
    await page.goto(origin + '/activities/podzimni_slavnosti?test=invalid#invite=invalid');
    await main.getByText('Tento osobní odkaz už neplatí. Požádejte organizátora o nový.').waitFor();
    console.log('PASS volunteer signup guest and failure states, compact mobile layout, keyboard, exact retry, points, cancellation and personal link without login');
} finally {
    await server?.close();
    await owner.close();
}
