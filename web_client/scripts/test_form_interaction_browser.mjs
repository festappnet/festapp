#!/usr/bin/env node
import {timed} from './test_timings.mjs';
import assert from 'node:assert/strict';
import path from 'node:path';
import {createServer} from 'vite';
import {createNativeBrowser} from './native_browser.mjs';

const root=path.resolve(import.meta.dirname,'..');
const owner=await createNativeBrowser();let context,page,server;
try {
    server = await createServer({root, configFile:false, logLevel:'error', server:{host:'127.0.0.1', port:0}, plugins:[{name:'interaction-fixture', configureServer(s) { s.middlewares.use((req,res,next) => {
        if (req.url === '/multipage-embed-host') {
            res.setHeader('content-type', 'text/html; charset=utf-8');
            res.end('<!doctype html><html lang="en"><body><iframe title="Registration" src="/form/test?embed=1" width="720" height="540"></iframe></body></html>');
            return;
        }
        if (req.url.split('?')[0] !== '/form/test') return next();
        res.setHeader('content-type', 'text/html; charset=utf-8');
        res.end('<!doctype html><html lang="en"><body><main id="form-page-container"></main><script type="module" src="/tests/fixtures/form_measurement/interaction_host.js"></script></body></html>');
    }); }}]});
    await timed('browser.server-start', () => server.listen(), {suite: 'form_interaction_browser'});
    const origin=`http://127.0.0.1:${server.httpServer.address().port}`;owner.allow(origin);context=await owner.context();page=await context.newPage();await owner.setTopLevelColorScheme(page,'light');
    await page.goto(`${origin}/form/test`);await page.waitForFunction('window.fixtureReady');
    const run=code=>page.evaluate(code);
    const count = () => run("window.sent.filter(x => x.interaction === 'first').length");
    const reset = async options => { await run(`window.resetFixture(${JSON.stringify(options || {})})`); assert.equal(await count(), 0, 'render/restoration must be silent'); };
    await reset({restored:true});
    await run("document.querySelector('input[type=email]').dispatchEvent(new Event('input',{bubbles:true}))");
    assert.equal(await count(), 0, 'synthetic input must be silent');
    await page.locator('input[type=email]').first().click(); await page.keyboard.press('Tab');
    assert.equal(await count(), 0, 'empty email blur must be silent');
    await page.locator('input[type=email]').first().fill('a@example.test');
    assert.equal(await count(), 1, 'trusted typing starts form');
    await page.locator('input[type=email]').first().fill('b@example.test');
    assert.equal(await count(), 1, 'the first interaction is recorded once');
    await reset(); await page.locator('.btn-add-ticket').first().click();
    assert.equal(await count(), 1, 'adding a ticket starts form');
    await reset({restored:true}); await page.locator('.btn-remove-ticket').first().click();
    assert.equal(await count(), 1, 'removing a ticket starts form');
    await reset(); await page.locator('.btn-clear-selection').first().click();
    assert.equal(await count(), 1, 'clearing a default radio selection starts form');
    await reset();
    await run("document.querySelector('input[name=\"5\"]').setStoredDate('2000-01-15')");
    assert.equal(await count(), 0, 'restoring a date is silent');
    const birthDate = page.locator('[data-birth-date-control]');
    await birthDate.fill('16/1/2000');
    assert.equal(await count(), 1, 'typing a birth date starts form');
    await reset();
    await page.locator('.birth-date-calendar-button').click();
    await page.locator('.flatpickr-calendar.open .today').click();
    assert.equal(await count(), 1, 'choosing a calendar date starts form');
    await reset({consent:false}); await page.locator('input[type=email]').first().fill('before@example.test');
    assert.equal(await count(), 0, 'preconsent interaction is suppressed');
    await run('window.allowed = true'); assert.equal(await count(), 0, 'grant does not replay');
    await page.locator('input[type=email]').first().fill('after@example.test');
    assert.equal(await count(), 1, 'new interaction after grant starts form once');
    await run('window.resetRoomFixture()');
    assert.equal(await page.locator('input[value="32"]').isDisabled(), true, 'exhausted ordinary product is disabled');
    assert.equal(await page.locator('input[value="33"]').isDisabled(), false, 'ordinary product with remaining capacity is enabled');
    await page.locator('input[value="31"]').check();
    await page.waitForFunction("document.querySelector('[role=status]')?.textContent.length > 0");
    assert.equal(await run('window.roomCalls.length'), 0, 'missing sex is rejected before RPC');
    assert.equal(await page.locator('[role=status]').textContent(), await run("window.roomCapacityMessage('ROOM_SEX_REQUIRED')"));
    await page.locator('input[value="male"]').check();
    await page.waitForFunction("window.roomCalls.length === 1 && !document.querySelector('[role=status]').hidden && document.querySelector('[role=status]').textContent === window.roomCapacityMessage('ROOM_CAPACITY_EXCEEDED')");
    assert.equal(await run('window.roomCalls[0].name'), 'check_form_room_capacity');
    assert.deepEqual(await run('window.roomCalls[0].args.p_people'), [{sex:'male', products:['31']}]);
    await page.locator('input[value="female"]').check();
    await page.waitForFunction("window.roomCalls.length === 2 && document.querySelector('[role=status]').hidden");
    assert.deepEqual(await run('window.roomCalls[1].args.p_people'), [{sex:'female', products:['31']}]);
    assert.equal(await run('window.roomCheck.check(true)'), true, 'available female selection passes submission check');
    for (const query of ['', '?embed=1']) {
        await page.setViewportSize(query ? {width: 900, height: 850} : {width: 360, height: 720});
        await page.goto(query ? `${origin}/multipage-embed-host` : `${origin}/form/test`);
        const formWindow = query ? await (await page.locator('iframe').elementHandle()).contentFrame() : page;
        await formWindow.waitForFunction('window.fixtureReady');
        await formWindow.evaluate(() => {
            window.revealedSteps = [];
            window.addEventListener('festapp-embed-step', event => window.revealedSteps.push(event.detail.element.textContent));
            return window.openMultipage();
        });
        const step = index => formWindow.locator(`[data-form-step="${index}"]:visible`);
        const next = formWindow.locator('.btn-submit');
        await next.click();
        assert.equal(await step(0).locator('h2').textContent(), 'Contact');
        assert.equal(await step(0).locator('input').getAttribute('aria-invalid'), 'true');
        const email = `${'v'.repeat(60)}@${'d'.repeat(60)}.example.com`;
        await step(0).locator('input').fill(email);
        await step(0).evaluate(section => { section.style.paddingBlockEnd = '850px'; });
        await next.click();
        const visitHeading = step(1).locator('h2');
        const progress = step(1).locator('.form-step-progress');
        assert.equal(await visitHeading.textContent(), 'Visit');
        assert.equal(await visitHeading.evaluate(heading => heading === document.activeElement), true);
        if (!query) {
            const bounds = await progress.boundingBox();
            assert.ok(bounds.y >= 0 && bounds.y + bounds.height <= 720);
        }
        if (query) {
            const progressText = await progress.textContent();
            assert.ok(await formWindow.evaluate(text => window.revealedSteps.includes(text), progressText));
        }
        await step(1).locator('textarea, input').fill('Saturday');
        await step(1).locator('input').press('Enter');
        assert.equal(await step(2).locator('h2').textContent(), 'Message');
        await formWindow.locator('.form-step-back').click();
        assert.equal(await step(1).locator('textarea, input').inputValue(), 'Saturday');
        await formWindow.locator('.form-step-back').click();
        assert.equal(await step(0).locator('input').inputValue(), email);
        await next.click();
        await next.click();
        await step(2).locator('textarea, input').fill('Accessibility request');
        await next.click();
        const summary = formWindow.locator('#order-preview-overlay');
        await summary.waitFor({state: 'visible'});
        assert.equal(await summary.locator('.btn-back-to-form').textContent(), await formWindow.evaluate(() => window.pageCopies.backToAnswers));
        assert.equal(await summary.evaluate(overlay => overlay.contains(document.activeElement)), true);
        if (!query) {
            assert.equal(await formWindow.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
            const screenshotDir = process.env.FESTAPP_FORM_TEST_SCREENSHOT_DIR;
            if (screenshotDir) {
                await summary.evaluate(async overlay => {
                    await Promise.allSettled(overlay.getAnimations({subtree: true}).map(animation => animation.finished));
                });
                await page.screenshot({path: path.join(screenshotDir, 'forms-summary-narrow.png')});
            }
        }
        if (!query) {
            const emailValue = summary.locator('.preview-value').filter({hasText: email});
            assert.equal(await emailValue.evaluate(value => value.scrollWidth <= value.clientWidth), true);
        }
        for (const value of [email, 'Saturday', 'Accessibility request']) {
            assert.ok((await summary.textContent()).includes(value));
        }
        await summary.locator('.btn-back-to-form').click();
        await summary.waitFor({state: 'hidden'});
        assert.equal(await step(2).locator('textarea, input').inputValue(), 'Accessibility request');
    }
    for (const embed of [false, true]) {
        await page.setViewportSize(embed ? {width: 900, height: 850} : {width: 390, height: 844});
        await page.goto(`${origin}/${embed ? 'multipage-embed-host' : 'form/test'}`);
        const formWindow = embed ? await (await page.locator('iframe').elementHandle()).contentFrame() : page;
        await formWindow.waitForFunction('window.fixtureReady');
        await formWindow.evaluate(() => window.openWeekendRegistration());
        const activeStep = formWindow.locator('[data-form-step]:visible');
        const next = formWindow.locator('.btn-submit');
        const status = formWindow.locator('#dynamic-form [role="status"]:focus');
        const waitForRoom = () => status.filter({hasText: 'Pro zvolené účastníky už není volné ubytování.'}).waitFor();
        const goBack = () => formWindow.locator('.form-step-back').click();

        await activeStep.locator('input[name="101"]').fill('Jana Nováková');
        await activeStep.locator('input[type="email"]').fill('jana@example.com');
        const buyerDate = activeStep.getByRole('textbox', {name: 'Datum narození objednatele'});
        await next.click();
        assert.equal(await buyerDate.getAttribute('aria-invalid'), 'true');
        assert.equal(await buyerDate.evaluate(input => input === document.activeElement), true);
        await buyerDate.fill('31. 2. 2000');
        await next.click();
        assert.equal(await buyerDate.getAttribute('aria-invalid'), 'true');
        assert.equal(await activeStep.locator('h2').textContent(), 'Kontakt');
        await buyerDate.fill('29/2/2000');
        await next.click();
        await activeStep.getByRole('heading', {name: 'Účast a ubytování'}).waitFor();
        assert.equal(await activeStep.locator('input[value="32"]').isDisabled(), true);
        await activeStep.locator('input[value="male"]').check();
        await activeStep.locator('input[value="31"]').check();
        const attendeeDate = activeStep.getByRole('textbox', {name: 'Datum narození účastníka'});
        await attendeeDate.fill('3. 7. 2001');
        await next.click();
        await waitForRoom();
        assert.match(await status.textContent(), /kapacit|voln/i);
        assert.equal(await activeStep.locator('h2').textContent(), 'Účast a ubytování');

        await activeStep.locator('input[value="female"]').check();
        await activeStep.locator('input[value="41"]').check();
        await next.click();
        await activeStep.getByRole('heading', {name: 'Strava a příjezd'}).waitFor();
        const stepPrice = formWindow.locator('#floating-price-widget[data-paged]');
        assert.match(await stepPrice.textContent(), /570\s*Kč/);
        assert.equal(await stepPrice.evaluate(price => getComputedStyle(price).position), 'fixed');
        if (!embed) {
            await formWindow.waitForFunction(() => {
                const price = document.querySelector('#floating-price-widget').getBoundingClientRect();
                const heading = document.querySelector('[data-form-step]:not([hidden]) h2').getBoundingClientRect();
                return heading.top >= price.bottom;
            });
            await activeStep.evaluate(section => { section.style.paddingBlockEnd = '900px'; });
            await formWindow.evaluate(() => window.scrollTo(0, 360));
            await formWindow.waitForFunction(() => window.scrollY >= 300);
            const pinned = await stepPrice.boundingBox();
            assert.ok(Math.abs(pinned.y - 16) < 2);
            assert.ok(Math.abs(pinned.x + pinned.width - (390 - 16)) < 2);
            await formWindow.evaluate(() => window.scrollTo(0, 0));
        }
        const meal = activeStep.locator('input[name="301"][type="checkbox"]');
        await meal.nth(0).check();
        await meal.nth(1).check();
        const note = activeStep.locator('input[name="302"]');
        await note.fill('Dorazím v pátek po 19. hodině.');
        await goBack();
        assert.equal(await activeStep.locator('input[value="31"]').isChecked(), true);
        assert.equal(await activeStep.locator('input[value="41"]').isChecked(), true);
        await next.click();
        await activeStep.getByRole('heading', {name: 'Strava a příjezd'}).waitFor();
        assert.equal(await meal.nth(1).isChecked(), true);
        assert.equal(await note.inputValue(), 'Dorazím v pátek po 19. hodině.');

        await formWindow.evaluate(() => { window.lodgingStillAvailable = false; });
        await next.click();
        await waitForRoom();
        assert.equal(await activeStep.locator('h2').textContent(), 'Účast a ubytování');
        await activeStep.locator('input[value="33"]').check();
        await next.click();
        await activeStep.getByRole('heading', {name: 'Strava a příjezd'}).waitFor();
        await next.click();
        const summary = formWindow.locator('#order-preview-overlay');
        await summary.waitFor({state: 'visible'});
        const text = await summary.textContent();
        for (const value of ['Jana Nováková', 'Místo pro vlastní stan', 'Sobotní dílna',
            'Vegetariánská strava', 'Bez lepku', 'Dorazím v pátek po 19. hodině.']) {
            assert.ok(text.includes(value), `Summary contains ${value}`);
        }
        assert.match(await summary.locator('.preview-total-price').textContent(), /210\s*Kč/);
        assert.equal(await stepPrice.isVisible(), false, 'the summary owns the visible total');
        await summary.locator('.btn-back-to-form').click();
        await stepPrice.waitFor({state: 'visible'});
        assert.match(await stepPrice.textContent(), /210\s*Kč/);
        await next.click();
        await summary.waitFor({state: 'visible'});
        const calls = await formWindow.evaluate(() => window.roomCalls);
        assert.ok(calls.some(call => call.p_people.some(person => person.sex === 'female' && person.products.includes('31'))));
        assert.equal(await summary.locator('.btn-submit-order').isDisabled(), false);
        await summary.locator('.btn-submit-order').click();
        await formWindow.waitForFunction('window.weekendSubmissions.length === 1');
        const submission = await formWindow.evaluate(() => window.weekendSubmissions[0]);
        assert.equal(submission.form_revision, 'weekend-registration');
        assert.ok(submission.fields.some(field => field['103'] === '2000-02-29'));
        assert.ok(submission.ticket.some(ticket => ticket.fields.some(field => field.birth_date === '2001-07-03')));
        assert.equal(submission.payment_method, 'bank');
        assert.deepEqual(submission.ticket.flatMap(ticket => ticket.fields)
            .flatMap(field => field.product_type == null ? [] : String(field.product_type).split('|')).sort(), ['33', '41']);
    }
    console.log('PASS: public and embedded checkout validate and submit buyer and attendee birth dates');
    await page.setViewportSize({width: 1280, height: 800});
    await page.goto(`${origin}/form/test`);
    await page.waitForFunction('window.fixtureReady');
    await page.evaluate(() => window.openMultipage({offer: true}));
    const offerNext = page.locator('.btn-submit');
    assert.equal(await offerNext.textContent(), await run('window.pageCopies.next'));
    await page.locator('[data-form-step="0"] input[type="email"]').fill('visitor@example.com');
    await offerNext.click();
    await page.locator('[data-form-step="1"] input, [data-form-step="1"] textarea').fill('Saturday');
    const people = page.locator('.waitlist-people input[type="checkbox"]');
    await people.nth(0).uncheck();
    await people.nth(1).check();
    assert.equal(await page.locator('[data-form-step]:visible h2').textContent(), 'Visit');
    assert.equal(await page.locator('[data-form-step="1"] input, [data-form-step="1"] textarea').inputValue(), 'Saturday');
    assert.equal(await offerNext.textContent(), await run('window.pageCopies.next'));
    await offerNext.click();
    assert.equal(await offerNext.textContent(), await run('window.pageCopies.review'));
    assert.equal(await run('window.multipage.currentSession.state.tickets[0].ticketId'), 12);
    console.log('PASS: changing the selected offer participant preserves page, field answers and final action');
    console.log('PASS: three one-question steps, required validation, Enter, retained answers and existing summary in public and embed');
    await run('window.openProgramOffer()');
    const offerPhone = page.getByRole('textbox', {name: 'Telefon'});
    await page.waitForFunction(() => window.programOfferPage.currentSession.state.fields.has('1'));
    for (const prefix of ['421', '420']) {
        await offerPhone.fill(`${prefix} 777 123 456`);
        assert.equal(await offerPhone.inputValue(), `${prefix} 777 123 456`, `phone input before selecting +${prefix}`);
        await page.locator('.phone-badge-chip').filter({hasText: `+${prefix}`}).click();
        assert.equal(await offerPhone.inputValue(), `+${prefix} 777 123 456`);
    }
    const programOptions = page.locator('input[name="2_0_3"]');
    assert.equal(await programOptions.count(), 5);
    await page.getByRole('radio', {name: 'Nechci'}).check();
    await offerNext.click();
    await page.getByText('Pole nemůže být prázdné', {exact: true}).first().waitFor({state: 'visible'});
    for (const [position, index] of [1, 2, 3, 4, 0].entries()) {
        await programOptions.nth(index).check();
        assert.equal(await page.locator('input[name="2_0_3"]:checked').count(), position + 1);
    }
    for (const index of [1, 3, 4]) await programOptions.nth(index).uncheck();
    await page.getByRole('checkbox', {name: /Snídaně/}).check();
    await page.getByRole('checkbox', {name: /Večeře/}).check();
    assert.equal(await page.getByText('Pole nemůže být prázdné', {exact: true}).filter({visible: true}).count(), 0);
    await offerNext.click();
    const offerPreview = page.locator('#order-preview-overlay');
    await offerPreview.waitFor({state: 'visible'});
    assert.match(await offerPreview.innerText(), /Pouze program \(na celou dobu\)/);
    assert.match(await offerPreview.innerText(), /Pouze program - sobota/);
    assert.match(await offerPreview.locator('.preview-total-price').innerText(), /1\s?830\s*Kč/);
    await offerPreview.locator('.btn-close-preview').click();
    await offerPreview.waitFor({state: 'hidden'});
    assert.equal(await programOptions.nth(0).isChecked(), true);
    assert.equal(await programOptions.nth(2).isChecked(), true);
    await offerNext.click();
    await offerPreview.locator('.btn-submit-order').click();
    await page.locator('.fullscreen-result-overlay .result-title.success-color').waitFor({state: 'visible'});
    const [offerRequest] = await run('window.programOfferRequests');
    assert.equal(offerRequest.name, 'send-ticket-order');
    assert.deepEqual(offerRequest.body.waitlistAcceptance.ticketIds, [15]);
    const [offerTicket] = offerRequest.body.orderDetails.ticket;
    assert.equal(offerTicket.ticketId, 15);
    assert.deepEqual(offerTicket.fields.map(field => String(field.product_type)).sort(), ['21', '23', '31', '41', '42']);
    assert.ok(offerRequest.body.orderDetails.fields.some(field => field['1'] === '+420 777 123 456'));
    assert.equal(await run('window.programOfferRequests.length'), 1);
    console.log('PASS: Czech waitlist offer combines registration products and submits one participant with the selected products and phone');
    await page.goto(`${origin}/form/test`);
    await page.waitForFunction('window.fixtureReady');
    await run('window.openProgramOffer({optionalFood: true})');
    await page.waitForFunction(() => window.programOfferPage.currentSession.state.fields.has('1'));
    await page.getByRole('textbox', {name: 'Telefon'}).fill('420 777 123 456');
    await page.locator('.phone-badge-chip').filter({hasText: '+420'}).click();
    await page.getByRole('radio', {name: 'Nechci'}).check();
    await page.locator('.btn-submit').click();
    const programError = page.locator('#form-error-2_0_3');
    await programError.filter({hasText: 'Pole nemůže být prázdné'}).waitFor({state: 'visible'});
    await page.locator('input[name="2_0_3"]').nth(0).check();
    await programError.waitFor({state: 'hidden'});
    await page.getByRole('radio', {name: 'Nechci'}).check();
    assert.equal(await page.locator('input[name="2_0_3"]:checked').count(), 1);
    await page.locator('.btn-submit').click();
    const singlePreview = page.locator('#order-preview-overlay');
    await singlePreview.waitFor({state: 'visible'});
    assert.match(await singlePreview.innerText(), /Pouze program \(na celou dobu\)/);
    await singlePreview.locator('.btn-close-preview').click();
    await singlePreview.waitFor({state: 'hidden'});
    assert.equal(await page.locator('input[name="2_0_3"]:checked').count(), 1);
    await page.locator('.btn-submit').click();
    await singlePreview.locator('.btn-submit-order').click();
    await page.locator('.fullscreen-result-overlay .result-title.success-color').waitFor({state: 'visible'});
    const [singleRequest] = await run('window.programOfferRequests');
    assert.deepEqual(singleRequest.body.waitlistAcceptance.ticketIds, [15]);
    assert.deepEqual(singleRequest.body.orderDetails.ticket[0].fields.map(field => String(field.product_type)).sort(), ['21', '31']);
    console.log('PASS: Czech waitlist offer accepts a single program choice');
    await page.goto(`${origin}/form/test`);
    await page.waitForFunction('window.fixtureReady');
    await run('window.openGiftForm()');
    const firstGiftTicket = page.locator('.ticket-item').first();
    const firstShirt = firstGiftTicket.locator('input[value="32"]');
    await firstGiftTicket.locator('input[value="31"]').uncheck();
    await firstShirt.check();
    await firstGiftTicket.getByLabel('Size').selectOption('m');
    const quantity = firstGiftTicket.getByLabel('Quantity');
    const plus = firstGiftTicket.getByRole('button', {name: 'Add one unit'});
    const minus = firstGiftTicket.getByRole('button', {name: 'Remove one unit'});
    assert.equal(await minus.isDisabled(), true);
    await plus.click();
    await plus.click();
    assert.equal(await quantity.textContent(), '3');
    assert.equal(await plus.isDisabled(), true);
    await minus.click();
    assert.equal(await quantity.textContent(), '2');
    await firstGiftTicket.getByRole('group', {name: 'Festival T-shirt'}).getByLabel('Dedication').fill('For Anna <3');
    await page.locator('.btn-add-ticket').click();
    const secondGiftTicket = page.locator('.ticket-item').nth(1);
    await secondGiftTicket.locator('input[value="31"]').check();
    await secondGiftTicket.getByRole('group', {name: 'Candle'}).getByLabel('Dedication').fill('For Alex');
    const giftPayload = await run('window.giftPayload().ticket');
    assert.deepEqual(giftPayload.map(ticket => ticket.fields.map(field => ({
        product: String(field.product_type), quantity: field.quantity ?? 1, customization: field.customization,
    }))), [
        [{product: '32', quantity: 2, customization: {size: 'm', note: 'For Anna <3'}}],
        [{product: '31', quantity: 1, customization: {note: 'For Alex'}}],
    ]);
    assert.equal(await run('window.giftPage.currentSession.state.totalPrice'), 570);
    await firstShirt.uncheck();
    await firstShirt.check();
    assert.equal(await firstGiftTicket.getByRole('group', {name: 'Festival T-shirt'}).getByLabel('Dedication').inputValue(), '');
    assert.equal(await quantity.textContent(), '1');
    assert.equal(await firstGiftTicket.getByLabel('Size').inputValue(), '');
    assert.equal(await secondGiftTicket.getByRole('group', {name: 'Candle'}).getByLabel('Dedication').inputValue(), 'For Alex');
    console.log('PASS: five-gift UI, quantities, independent answers and removal');
    await page.goto(`${origin}/form/test`);
    await page.waitForFunction('window.fixtureReady');
    for (const {card, dark, width, described} of [
        {card: false, dark: false, width: 800, described: true},
        {card: false, dark: false, width: 320, described: false},
        {card: false, dark: true, width: 320, described: true},
        {card: true, dark: true, width: 800, described: false},
    ]) {
        await page.setViewportSize({width, height: 720});
        await owner.setTopLevelColorScheme(page, dark ? 'dark' : 'light');
        await page.evaluate(options => window.openContributionLayout(options), {card, dark, described});
        const contribution = page.getByRole('group', {name: 'Příspěvek na zázemí festivalu'});
        const geometry = await contribution.evaluate(field => {
            const label = field.querySelector('.form-field-label');
            const other = document.querySelector('.form-field-label[for="form-input-20"]');
            const rail = field.querySelector('.contribution-rate').getBoundingClientRect();
            const bounds = field.getBoundingClientRect();
            return {
                aligned: Math.abs(label.getBoundingClientRect().left - other.getBoundingClientRect().left) <= 1 &&
                    getComputedStyle(label).fontSize === getComputedStyle(other).fontSize,
                centered: Math.abs(rail.left + rail.right - bounds.left - bounds.right) <= 2 &&
                    rail.width <= bounds.width,
                fits: document.documentElement.scrollWidth <= innerWidth,
                contributionCard: Boolean(field.closest('.form-field-card')),
                addressCard: Boolean(document.querySelector('[for="form-input-19"]').closest('.form-field-card')),
            };
        });
        assert.deepEqual(geometry, {aligned: true, centered: true, fits: true, contributionCard: true, addressCard: card});
        await contribution.getByRole('button', {name: '100 Kč', exact: true}).click();
        assert.match(await contribution.locator('output').textContent(), /100/);
        assert.equal(await contribution.getByRole('slider').inputValue(), '100');
        if (!dark && process.env.FESTAPP_FORM_TEST_SCREENSHOT_DIR) {
            await page.locator('#form-page-container').screenshot({path: path.join(
                process.env.FESTAPP_FORM_TEST_SCREENSHOT_DIR,
                width === 320 ? 'Prispevek-web-mobil.png' : 'Prispevek-web-formular.png',
            )});
        }
    }
    console.log('PASS: contribution uses a card with and without a description and fits narrow forms in both themes');
    console.log('PASS: room feedback and ordinary product availability');
    console.log('PASS: trusted form interactions, silent initialization/blur/synthetic input, and consent boundary');
} finally {
    try { await owner.close(); } finally { await server?.close(); }
}
