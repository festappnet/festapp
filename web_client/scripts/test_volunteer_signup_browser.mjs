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
    await page.setViewportSize({ width: 390, height: 844 });
    await page.goto(origin + '/shifts/podzimni_slavnosti?preview=1');
    await page.getByRole('heading', { name: 'Podzimní slavnosti' }).waitFor();
    assert.equal(await page.getByRole('button', { name: 'Přihlásit se na aktivitu' }).count(), 0);
    await page.goto(origin + '/activities/podzimni_slavnosti');
    await page.getByRole('heading', { name: 'Podzimní slavnosti' }).waitFor();
    await page.getByRole('button', { name: 'Přihlásit se na aktivitu' }).click();
    await page.getByRole('button', { name: 'Zkusit znovu' }).click();
    await page.getByText('2 / 4 bodů').waitFor();
    const commandIds = await page.evaluate(() => window.commandIds);
    assert.equal(commandIds[0], commandIds[1]);
    await page.getByRole('button', { name: 'Moje aktivity' }).click();
    await page.getByRole('button', { name: 'Zrušit přihlášku' }).click();
    await page.getByText('0 / 4 bodů').waitFor();
    await page.getByText('Žádné aktivity').waitFor();
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
    const token = 'ab'.repeat(32);
    await page.goto(origin + '/activities/podzimni_slavnosti?test=personal#invite=' + token);
    await page.getByRole('heading', { name: 'Podzimní slavnosti' }).waitFor();
    assert.equal(new URL(page.url()).hash, '');
    assert.equal(await page.getByRole('button', { name: 'Přihlásit se k účtu' }).count(), 0);
    await page.getByRole('button', { name: 'Přihlásit se na aktivitu' }).click();
    await page.getByRole('button', { name: 'Zkusit znovu' }).click();
    await page.getByText('2 / 4 bodů').waitFor();
    assert.equal(await page.evaluate(token => JSON.stringify(sessionStorage).includes(token), token), false);
    await page.goto(origin + '/activities/podzimni_slavnosti?test=invalid#invite=invalid');
    await page.getByText('Tento osobní odkaz už neplatí. Požádejte organizátora o nový.').waitFor();
    console.log('PASS volunteer signup route, precise retry, points, cancellation and mobile layout and personal link without login');
} finally {
    await server?.close();
    await owner.close();
}
