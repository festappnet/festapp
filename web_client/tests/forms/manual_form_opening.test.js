import assert from 'node:assert/strict';
import { register } from 'node:module';
import test from 'node:test';
import { JSDOM } from 'jsdom';

register('../css_loader.mjs', import.meta.url);

test('a manually closed public page displays fields on reopening without a second fetch', async t => {
    const dom = new JSDOM('<main id="checkout"></main>', {
        url: 'https://example.test/form/test',
        pretendToBeVisual: true,
    });
    for (const name of ['window', 'document', 'HTMLElement', 'EventTarget', 'Event', 'CustomEvent']) {
        globalThis[name] = dom.window[name];
    }
    window.scrollTo = () => {};
    window.matchMedia = () => ({ matches: false, addEventListener() {} });
    let visible = true;
    Object.defineProperty(document, 'visibilityState', { get: () => visible ? 'visible' : 'hidden' });
    let timerId = 0;
    const timers = new Map();
    t.mock.method(window, 'setTimeout', (callback, delay) => {
        timers.set(++timerId, { callback, delay });
        return timerId;
    });
    t.mock.method(window, 'clearTimeout', id => timers.delete(id));
    async function tick(minimum, maximum) {
        assert.equal(timers.size, 1);
        const [id, {callback, delay}] = timers.entries().next().value;
        assert.ok(delay >= minimum && delay <= maximum, `Unexpected delay: ${delay}`);
        timers.delete(id);
        await callback();
    }

    const [{ FormPage }, { RightsService }, { SupabaseService }] = await Promise.all([
        import('../../src/components/forms/form_page.js'),
        import('../../src/services/rights_service.js'),
        import('../../src/services/supabase_service.js'),
    ]);
    t.mock.method(RightsService, 'updateAppData', async () => {});
    t.mock.method(RightsService, 'canSeeReservations', () => false);
    let response = { code: 400, data: { is_open: false, header_off: 'Waiting for the organizer' } };
    let requests = 0;
    t.mock.method(SupabaseService, 'publicCheckoutRpc', async name => {
        if (name !== 'get_form_by_link') return { data: null, error: null };
        requests += 1;
        if (response instanceof Error) throw response;
        return { data: response, error: null };
    });
    const page = new FormPage('checkout');
    page.startMeasurement = () => {};
    t.after(() => {
        page.clear();
        dom.window.close();
    });

    await page.init('test');
    assert.match(page.host.textContent, /Waiting for the organizer/);
    assert.equal(page.host.querySelector('input'), null);
    response = new Error('Temporary outage');
    await tick(15_000, 25_000);
    assert.match(page.host.textContent, /Waiting for the organizer/);
    assert.ok([...timers.values()][0].delay >= 30_000);

    visible = false;
    document.dispatchEvent(new Event('visibilitychange'));
    assert.equal(timers.size, 0);
    visible = true;
    document.dispatchEvent(new Event('visibilitychange'));
    response = {
        code: 200,
        data: {
            link: 'test', is_open: true, registrationMode: 'regular',
            fields: [{ id: 1, title: 'E-mail', type: 'email', is_required: true }],
        },
    };
    await tick(30_000, 50_000);
    assert.equal(requests, 3);
    assert.equal(page.host.querySelector('input[type=email]').required, true);
    assert.equal(timers.size, 0);

    // A client-version error shares the closed UI, but cannot open on a retry.
    response = { code: 400, errorCode: 'FORM_PAGES_CLIENT_UPDATE_REQUIRED', data: { is_open: false } };
    await page.init('test', { forceReload: true });
    assert.ok(page.host.querySelector('.not-available-widget'));
    assert.equal(timers.size, 0);

    response = { code: 400, data: { is_open: false } };
    await page.init('test', { forceReload: true });
    response = { code: 404 };
    await tick(15_000, 25_000);
    assert.equal(page.host.querySelector('.not-available-widget'), null);
    assert.equal(timers.size, 0);
});

test('leaving a closed form discards a pending opening check', async () => {
    const { watchManualFormOpening } = await import('../../src/components/forms/manual_form_opening.js');
    const dom = new JSDOM('', { pretendToBeVisual: true });
    let callback;
    dom.window.setTimeout = next => { callback = next; return 1; };
    let resolveRead;
    const stop = watchManualFormOpening({
        read: () => new Promise(resolve => { resolveRead = resolve; }),
        onChanged: () => assert.fail('obsolete check must not update a new page'),
        doc: dom.window.document, win: dom.window,
    });
    const check = callback();
    stop();
    resolveRead({ isOpen: true });
    await check;
    dom.window.close();
});
