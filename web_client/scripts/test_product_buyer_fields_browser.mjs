import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {createServer} from 'vite';
import pg from 'pg';
import {createNativeBrowser} from './native_browser.mjs';
import {assertDisposableDatabase, assertLocalDatabaseUrl} from '../tests/database/disposable_database.js';
import {createTestWorkspace} from '../tests/database/runtime_workspace.js';

const lease = await createTestWorkspace();
assertLocalDatabaseUrl(lease.databaseUrl);
const db = new pg.Client({connectionString: lease.databaseUrl});
let owner, context, server, submission;

try {
    await db.connect();
    await assertDisposableDatabase(db);
    await db.query("SET festapp.email_wake='scheduled'; SET statement_timeout='20s'");
    await db.query(await readFile(new URL('../../database/tests/helpers/assertions.sql', import.meta.url), 'utf8'));
    await db.query(await readFile(new URL('../../database/tests/eshop/fixtures/product_buyer_fields.sql', import.meta.url), 'utf8'));
    const value = async (sql, args) => (await db.query(sql, args)).rows[0].value;
    const fixture = await value('SELECT pg_temp.gift_catalog() AS value');
    await db.query("INSERT INTO public.form_fields(form,type,data) VALUES($1,'ticket','{\"max_tickets\":3}')", [fixture.form]);
    await db.query("UPDATE public.form_fields SET data=jsonb_build_object('default_value',$2::text) WHERE form=$1 AND id=$3",
        [fixture.form, fixture.admission, fixture.admissionField]);
    await db.query("SELECT set_config('request.jwt.claim.role','service_role',false)");
    await db.query("UPDATE eshop.products SET buyer_fields=buyer_fields || jsonb_build_array($2::jsonb) WHERE id=$1", [
        fixture.products[1],
        {id:'extras', type:'select_many', label:'Doplňky', required:true,
            options:[{id:'tag',label:'Visačka'},{id:'ribbon',label:'Stuha'}]},
    ]);
    const emailId = await value(
        "INSERT INTO public.form_fields(form,type,is_required) VALUES($1,'email',true) RETURNING id AS value",
        [fixture.form],
    );
    const capabilities = ['cash_reservations','no_payment_deadline','form_pages_v1','product_buyer_fields_v1','contribution_v1', 'contribution_settings_v1'];
    const bundle = await value('SELECT public.get_form_by_link($1::jsonb) AS value', [{
        form_link: fixture.slug, client_capabilities: capabilities,
    }]);
    assert.equal(bundle.code, 200);
    const checkout = async payload => value('SELECT public.create_ticket_order_client_sync_v1($1,$2,$3) AS value', [
        {...payload, email:'buyer@example.invalid', client_capabilities:capabilities, form_revision:bundle.data.form_revision},
        randomUUID(), randomUUID(),
    ]);

    owner = await createNativeBrowser();
    server = await createServer({
        root: new URL('../', import.meta.url).pathname, configFile: false, logLevel: 'error',
        server: {host: '127.0.0.1', port: 0},
        plugins: [{name: 'gift-checkout-fixture', configureServer(vite) {
            vite.middlewares.use(async (request, response, next) => {
                if (request.url === '/__gift_checkout') {
                    response.setHeader('content-type', 'application/json');
                    let body = '';
                    for await (const chunk of request) body += chunk;
                    await db.query('BEGIN');
                    try {
                        await db.query("SET LOCAL ROLE anon; SELECT set_config('request.jwt.claim.role','anon',true), set_config('request.jwt.claim.sub','',true)");
                        const args = JSON.parse(body);
                        const result = await value('SELECT public.create_ticket_order_client_sync_v1($1,$2,$3) AS value', [
                            args.orderDetails, args.commandId, args.clientId,
                        ]);
                        await db.query('COMMIT');
                        submission = {args, result};
                        const data = result.data.code === 200
                            ? {code: 200, ticketOrder: result.data} : result.data;
                        response.end(JSON.stringify({data, error: null}));
                    } catch (error) {
                        await db.query('ROLLBACK');
                        response.end(JSON.stringify({data: null, error: {message: error.message}}));
                    }
                    return;
                }
                if (request.url !== '/form/test') return next();
                response.setHeader('content-type', 'text/html; charset=utf-8');
                response.end('<!doctype html><html lang="cs"><body><main></main><script type="module" src="/tests/fixtures/form_measurement/interaction_host.js"></script></body></html>');
            });
        }}],
    });
    await server.listen();
    const origin = `http://127.0.0.1:${server.httpServer.address().port}`;
    owner.allow(origin);
    context = await owner.context();
    const page = await context.newPage();
    await owner.setTopLevelColorScheme(page, 'light');
    const openForm = async data => {
        await page.goto(`${origin}/form/test`);
        await page.waitForFunction('window.fixtureReady');
        await page.evaluate(bundle => window.openGiftForm(bundle), data);
        await page.locator(`input[name="${emailId}"]`).fill('buyer@example.org');
    };
    const [candle, shirt, bag, badge, mug] = fixture.products;
    const incompatibleBundle = structuredClone(bundle.data);
    const giftField = incompatibleBundle.fields.find(field => field.id === fixture.giftField);
    const shirtDefinition = giftField.product_type_data.products.find(product => product.id === shirt);
    shirtDefinition.buyer_fields.find(field => field.id === 'extras').required = false;
    await openForm(incompatibleBundle);
    await page.locator(`input[value="${shirt}"]`).check();
    await page.getByLabel('Velikost').selectOption('m');
    await page.locator('.btn-submit').click();
    await page.locator('.btn-submit-order').click();
    await page.locator('.result-title.error-color').waitFor();
    assert.equal(submission.result.data.errorCode, 'PRODUCT_BUYER_ANSWER_REQUIRED');

    await openForm(bundle.data);
    const first = page.locator('.ticket-item').first();
    for (const id of fixture.products) assert.equal(await first.locator(`input[value="${id}"]`).count(), 1);
    await first.locator(`input[value="${fixture.admission}"]`).check();
    await first.locator(`input[value="${shirt}"]`).check();
    await first.getByLabel('Velikost').selectOption('m');
    await first.getByRole('button', {name:'Přidat kus'}).click();
    await first.getByText('Při nákupu více kusů platí odpovědi pro všechny kusy.').filter({visible:true}).waitFor();
    await first.getByRole('checkbox', {name:'Stuha'}).check();
    await first.getByRole('checkbox', {name:'Visačka'}).check();
    await first.getByLabel('Věnování').filter({visible:true}).fill('Pro Annu <3');
    await page.locator('.btn-add-ticket').click();
    const second = page.locator('.ticket-item').nth(1);
    await second.locator(`input[value="${fixture.admission}"]`).check();
    await second.locator(`input[value="${candle}"]`).check();
    await second.getByLabel('Věnování').filter({visible:true}).fill('Pro Alexe');

    assert.equal(await page.evaluate(() => window.giftPage.currentSession.state.totalPrice), 570);
    const firstPayload = await page.evaluate(() => window.giftPayload());
    const shirtIndex = firstPayload.ticket[0].fields.findIndex(field => String(field.product_type) === String(shirt));
    for (const [extras, errorCode] of [
        [[], 'PRODUCT_BUYER_ANSWER_REQUIRED'],
        [['tag','tag'], 'PRODUCT_BUYER_ANSWER_INVALID'],
        [['unlisted'], 'PRODUCT_BUYER_ANSWER_INVALID'],
    ]) {
        const invalid = structuredClone(firstPayload);
        invalid.ticket[0].fields[shirtIndex].customization.extras = extras;
        const rejection = await checkout(invalid);
        assert.equal(rejection.data.errorCode, errorCode);
    }
    await page.locator('.btn-submit').click();
    await page.locator('.btn-close-preview').click();
    assert.equal(await first.getByLabel('Velikost').inputValue(), 'm');
    await page.locator('.btn-submit').click();
    await page.locator('.btn-submit-order').click();
    await page.locator('.result-title.success-color').waitFor();
    assert.ok(submission.args.commandId);
    assert.ok(submission.args.clientId);
    assert.ok(submission.args.orderDetails.client_capabilities.includes('product_buyer_fields_v1'));
    assert.equal(submission.args.orderDetails.form_revision, bundle.data.form_revision);
    assert.deepEqual(submission.args.orderDetails.ticket[0].fields[shirtIndex].customization,
        {size:'m', note:'Pro Annu <3', extras:['tag','ribbon']});
    const sale = submission.result;
    assert.equal(sale.code, 200, JSON.stringify(sale));
    const orderId = sale.data.order.id;
    const data = await value('SELECT data AS value FROM eshop.orders WHERE id=$1', [orderId]);
    const shirts = data.tickets.flatMap(ticket => ticket.products.filter(item => item.id === shirt));
    assert.equal(shirts.length, 2);
    assert.notEqual(shirts[0].order_product_ticket_id, shirts[1].order_product_ticket_id);
    assert.deepEqual(shirts.map(item => item.buyer_answers.find(answer => answer.id === 'size')?.value), ['m','m']);

    assert.deepEqual(shirts.map(item => item.buyer_answers.find(answer => answer.id === 'extras')?.optionLabels),
        [['Visačka','Stuha'],['Visačka','Stuha']]);

    const refreshedBundle = await value('SELECT public.get_form_by_link($1::jsonb) AS value', [{
        form_link: fixture.slug, client_capabilities: capabilities,
    }]);
    assert.equal(refreshedBundle.code, 200);
    await openForm(refreshedBundle.data);
    const remainingGifts = [bag, badge, mug];
    for (const [index, gift] of remainingGifts.entries()) {
        if (index > 0) await page.locator('.btn-add-ticket').click();
        const person = page.locator('.ticket-item').nth(index);
        await person.locator(`input[value="${fixture.admission}"]`).check();
        await person.locator(`input[value="${gift}"]`).check();
        if (gift !== badge) await person.getByLabel('Barva').filter({visible:true}).selectOption('blue');
        if (gift === mug) await person.getByLabel('Věnování').filter({visible:true}).fill('Pro Báru');
    }
    await page.locator('.btn-submit').click();
    await page.locator('.btn-submit-order').click();
    await page.locator('.result-title.success-color').waitFor();
    const other = submission.result;
    assert.equal(other.code, 200, JSON.stringify(other));
    assert.equal(Number(await value('SELECT price AS value FROM eshop.orders WHERE id=$1', [other.data.order.id])), 300);

    await db.query("SELECT set_config('request.jwt.claim.sub',$1,false)", [fixture.actor]);
    const admin = await value('SELECT public.get_order_admin_detail($1,$2) AS value', [orderId,fixture.occasion]);
    assert.equal(admin.code, 200);
    const correction = await value('SELECT public.update_order_product_buyer_answers_client_sync_v1($1,$2,$3,$4,$5,$6) AS value', [
        orderId, data.tickets[0].id, shirts[0].order_product_ticket_id, admin.data.orderRevision,
        {size:'l', note:'Upraveno po nákupu', extras:['ribbon']}, randomUUID(),
    ]);
    assert.equal(correction.code, 200, JSON.stringify(correction));
    const versions = await value("SELECT jsonb_agg(data ORDER BY id) AS value FROM eshop.orders_history WHERE \"order\"=$1", [orderId]);
    const shirtSize = snapshot => snapshot.tickets[0].products
        .filter(item => item.id === shirt).map(item => item.buyer_answers.find(answer => answer.id === 'size').value);
    assert.deepEqual(shirtSize(versions[0]), ['m','m']);
    assert.deepEqual(shirtSize(versions.at(-1)), ['l','m']);
    assert.deepEqual(versions.at(-1).tickets[0].products.filter(item => item.id === shirt)
        .map(item => item.buyer_answers.find(answer => answer.id === 'extras').value), [['ribbon'],['tag','ribbon']]);
    assert.equal(Number(await value('SELECT price AS value FROM eshop.orders WHERE id=$1', [orderId])), 570);
    const contributionId = await value("INSERT INTO public.form_fields(form,type,title,is_required,is_ticket_field) VALUES($1,'contribution','Podpora',false,false) RETURNING id AS value", [fixture.form]);
    const contributionBundle = async () => {
        const result = await value('SELECT public.get_form_by_link($1::jsonb) AS value', [{form_link:fixture.slug,client_capabilities:capabilities}]);
        assert.equal(result.code, 200);
        return result.data;
    };
    await openForm(await contributionBundle());
    await page.locator(`input[value="${fixture.admission}"]`).check();
    await page.getByLabel('Barva').filter({visible:true}).selectOption('blue');
    const contribution = page.locator(`input[name="${contributionId}"]`);
    const basePrice = await page.evaluate(() => window.giftPage.currentSession.state.totalPrice);
    assert.equal(await page.locator('.contribution-option[data-rate="10"]').count(), 1);
    const tenPercent = page.locator('.contribution-option[data-rate="10"]');
    const suggestedAmount = Math.round(basePrice * .1);
    assert.equal(Number(await tenPercent.getAttribute('data-amount')), suggestedAmount);
    await tenPercent.click();
    assert.equal(Number(await contribution.inputValue()), suggestedAmount);
    assert.equal(await page.evaluate(() => window.giftPage.currentSession.state.totalPrice), basePrice + suggestedAmount);
    const rate = page.locator('.contribution-rate input');
    assert.equal(await rate.isVisible(), true);
    assert.equal(await rate.inputValue(), '10');
    await rate.press('ArrowRight');
    const fineAmount = Math.round(basePrice * .11);
    assert.equal(Number(await contribution.inputValue()), fineAmount);
    assert.equal(await contribution.isVisible(), false);
    await rate.press('End');
    const maximumAmount = String(Math.round(basePrice * .2));
    assert.equal(await contribution.inputValue(), maximumAmount);
    assert.equal(await contribution.evaluate(el =>
        document.activeElement === el && el.selectionStart === 0 && el.selectionEnd === el.value.length), true);
    await contribution.press('Enter');
    assert.equal(await contribution.isVisible(), false);
    await page.locator('.contribution-edit').click();
    assert.equal(await contribution.evaluate(el => document.activeElement === el), true);
    await contribution.fill('42,50');
    assert.equal(await contribution.evaluate(el => el.checkValidity()), false);
    await contribution.fill('43');
    assert.equal(await page.evaluate(() => window.giftPage.currentSession.state.totalPrice), basePrice + 43);
    await page.locator('.btn-submit').click();
    await page.locator('#order-preview-overlay').getByText(/Podpora/).waitFor();
    assert.match(await page.locator('#order-preview-overlay').innerText(), /43/);
    await page.locator('.btn-close-preview').click();
    await page.locator('.contribution-skip').click();
    assert.equal(await contribution.inputValue(), '');
    assert.equal(await page.evaluate(() => window.giftPage.currentSession.state.totalPrice), basePrice);
    await db.query('UPDATE public.form_fields SET is_required=true WHERE id=$1', [contributionId]);
    await openForm(await contributionBundle());
    await page.locator(`input[value="${fixture.admission}"]`).check();
    await page.getByLabel('Barva').filter({visible:true}).selectOption('blue');
    const requiredContribution = page.locator(`input[name="${contributionId}"]`);
    assert.equal(await requiredContribution.isVisible(), false);
    await page.locator('.btn-submit').click();
    assert.equal(await page.locator('#order-preview-overlay').isVisible(), false);
    assert.equal(await rate.evaluate(el => document.activeElement === el), true);
    await page.locator('.contribution-edit').click();
    assert.equal(await requiredContribution.evaluate(el => el.checkValidity()), false);
    await requiredContribution.fill('0');
    assert.equal(await requiredContribution.evaluate(el => el.checkValidity()), false);
    await requiredContribution.fill('12,50');
    assert.equal(await requiredContribution.evaluate(el => el.checkValidity()), false);
    await requiredContribution.fill('13');
    assert.equal(await requiredContribution.evaluate(el => el.checkValidity()), true);
    await page.locator('.btn-submit').click();
    assert.match(await page.locator('#order-preview-overlay').innerText(), /13/);
    await page.locator('.btn-submit-order').click();
    await page.locator('.result-title.success-color').waitFor();
    assert.equal(submission.result.code, 200, JSON.stringify(submission.result));
    assert.equal(Number(await value('SELECT price AS value FROM eshop.orders WHERE id=$1', [submission.result.data.order.id])), basePrice + 13);
    await db.query('UPDATE public.form_fields SET data=$2 WHERE id=$1', [
        contributionId,
        {contribution:{presentation:'presets',basis:'fixed',allowCustom:false,presets:[20,40],max:100,step:10,impact:{40:"Pomůžete s přípravou akce."}}},
    ]);
    await openForm(await contributionBundle());
    await page.locator(`input[value="${fixture.admission}"]`).check();
    await page.getByLabel('Barva').filter({visible:true}).selectOption('blue');
    assert.equal(await page.locator('.contribution-rate input').isVisible(), false);
    assert.equal(await contribution.isVisible(), false);
    await page.locator('.btn-submit').click();
    assert.equal(await page.locator('#order-preview-overlay').isVisible(), false);
    await page.locator('.contribution-option[data-amount="40"]').click();
    assert.equal(await page.locator('.contribution-impact').innerText(), 'Pomůžete s přípravou akce.');
    await page.locator('.btn-submit').click();
    const contributionLine = page.locator('#order-preview-overlay .order-contribution');
    assert.equal(await contributionLine.locator('dt').innerText(), 'Podpora');
    assert.match(await contributionLine.locator('dd').innerText(), /^40\s+Kč$/);
    await page.locator('.btn-submit-order').click();
    await page.locator('.result-title.success-color').waitFor();
    assert.equal(Number(await value('SELECT price AS value FROM eshop.orders WHERE id=$1', [submission.result.data.order.id])), basePrice + 40);
    console.log('PASS: Form UI to disposable DB, buyer fields and contribution checkout');
} finally {
    await context?.close();
    await owner?.close();
    await server?.close();
    await db.end();
    await lease.release();
}
