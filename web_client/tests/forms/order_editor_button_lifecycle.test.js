import test from 'node:test';
import assert from 'node:assert/strict';
import { register } from 'node:module';
import { JSDOM } from 'jsdom';

register('../css_loader.mjs', import.meta.url);

for (const role of ['occasion editor', 'unit editor', 'visitor']) {
 for (const closed of [false, true]) {
  test(`${role} (${closed ? "closed" : "open"}): form hides the site header and preserves editor access`, async (t) => {
    const dom = new JSDOM('<div id="app" style="display:none"><div id="universal-header" class="header-hidden">Account</div></div><div id="form-page-container"></div>', {
      url: 'https://example.test/form/test',
    });
    global.window = dom.window;
    global.document = dom.window.document;
    global.HTMLElement = dom.window.HTMLElement;
    global.CustomEvent = dom.window.CustomEvent;
    window.scrollTo = () => {};
    t.after(() => dom.window.close());

    const [{ FormPage }, { DbForms }, { FormNetwork }, { RouterService },
      { RightsService }, { FormAvailabilityService }] = await Promise.all([
      import('../../src/components/forms/form_page.js'),
      import('../../src/components/forms/db_forms.js'),
      import('../../src/components/forms/form_network.js'),
      import('../../src/services/router_service.js'),
      import('../../src/services/rights_service.js'),
      import('../../src/components/forms/form_availability_service.js'),
    ]);
    const model = { communicationTone: 'formal', visibleFields: [] };
    const oldContext = RightsService._context;
    t.after(() => { RightsService._context = oldContext; });
    RightsService._context = {
      occasion: { link: 'event' },
      occasion_user: { is_editor_order_view: role === 'occasion editor' },
      unit_user: { is_editor_view: role === 'unit editor' },
      capabilities: { 'orders.read': role !== 'visitor' },
    };
    t.mock.method(DbForms, 'getFormByLink', async () => model);
    t.mock.method(RightsService, 'updateAppData', async () => true);
    t.mock.method(FormAvailabilityService, 'getStatus', () => ({}));
    t.mock.method(FormAvailabilityService, 'renderStatus', () => closed);
    t.mock.method(FormNetwork, 'submitOrder', async () => ({ success: true, data: { code: 200 } }));
    t.mock.method(RouterService, 'pushOverlayState', () => {});
    const navigate = t.mock.method(RouterService, 'navigateToFlutterRoute', async () => {});

    const page = new FormPage('form-page-container');
    t.mock.method(page, 'applyTheme', () => {});
    t.mock.method(page, 'renderForm', () => {
      page.host.innerHTML = '<form></form>';
      page.currentSession = { payload: { form: 'test' } };
    });
    await page.init('test');
    const header = document.getElementById('universal-header');
    assert.equal(header.parentElement, document.getElementById('app'), 'public forms must keep site branding inside the hidden catalogue');
    assert.equal(header.classList.contains('header-hidden'), false);
    const editor = role !== 'visitor';
    assert.equal(!!document.querySelector('.fab-edit'), editor);

    if (closed) { page.cleanup(); return; }
    page.submitOrder(page.host.querySelector('form'), model);
    await new Promise(resolve => setImmediate(resolve));
    const overlay = document.querySelector('.fullscreen-result-overlay');
    assert.ok(overlay, 'order confirmation must be visible');
    const button = document.querySelector('.fab-edit');
    assert.equal(!!button, editor, 'edit access must survive a successful order');
    if (editor) {
      assert.ok(Number(button.style.zIndex) > Number(overlay.style.zIndex),
        'edit button must remain above the confirmation');
      button.click();
      assert.equal(navigate.mock.calls[0].arguments[0], '/event/reservations/forms/test/editor');
    }

    window.dispatchEvent(new window.PopStateEvent('popstate'));
    // Closing a successful result reloads server state and rechecks editor rights.
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(!!document.querySelector('.fab-edit'), editor,
      'edit access must survive closing the confirmation');
    assert.equal(document.querySelectorAll('.fab-edit').length, editor ? 1 : 0);
    page.cleanup();
    assert.equal(document.querySelector('.fab-edit'), null,
      'leaving the form must still remove the edit button');
  });
 }
}

test('edit opens the displayed seating plan, then returns to the form editor after closing', async t => {
  const dom = new JSDOM('<div id="form-page-container"></div>', {
    url: 'https://example.test/form/ball-tickets',
  });
  Object.assign(globalThis, { window: dom.window, document: dom.window.document,
    HTMLElement: dom.window.HTMLElement, CustomEvent: dom.window.CustomEvent });
  window.scrollTo = () => {};
  t.after(() => dom.window.close());
  await import('../helpers/venue_layout_kernel.js');
  const [{ FormPage }, { BlueprintSelector }, { DbForms }, { RightsService }, { RouterService }] =
    await Promise.all([
      import('../../src/components/forms/form_page.js'),
      import('../../src/components/blueprint/blueprint_selector.js'),
      import('../../src/components/forms/db_forms.js'),
      import('../../src/services/rights_service.js'),
      import('../../src/services/router_service.js'),
    ]);
  const oldContext = RightsService._context;
  RightsService._context = { occasion: { link: 'ball' }, capabilities: { 'orders.read': true } };
  t.after(() => { RightsService._context = oldContext; });
  const navigate = t.mock.method(RouterService, 'navigateToFlutterRoute', async () => {});
  const load = t.mock.method(DbForms, 'getBlueprint', async () => {
    throw new Error('Temporary failure loading the plan');
  });
  const selector = new BlueprintSelector();
  const page = new FormPage('form-page-container');
  t.after(() => { selector.close?.(); page.cleanup(); });
  page.renderEditButton('ball-tickets');
  const button = document.querySelector('.fab-edit');
  button.click();

  await selector.open({ formModel: { key: 'ball-tickets', blueprint: { id: 33 } } }, {
    data: { blueprintId: 87 },
  });
  assert.equal(load.mock.calls[0].arguments[2], 87);
  button.click();

  selector.close();
  assert.equal(window.location.hash, '#seat-selection', 'a retained hash alone is not an open picker');
  button.click();
  assert.deepEqual(navigate.mock.calls.map(call => call.arguments[0]), [
    '/ball/reservations/forms/ball-tickets/editor',
    '/ball/reservations/blueprint?blueprintId=87',
    '/ball/reservations/forms/ball-tickets/editor',
  ]);
});

test('countdown completion refetches the same link and leaving cancels its timer', async (t) => {
  const dom = new JSDOM('<div id="form-page-container"></div>', { url: 'https://example.test/form/test' });
  Object.assign(globalThis, { window: dom.window, document: dom.window.document,
    HTMLElement: dom.window.HTMLElement, CustomEvent: dom.window.CustomEvent });
  window.scrollTo = () => {};
  t.after(() => dom.window.close());
  const [{ FormPage }, { FormModel }, { DbForms }, { CountdownWidget }] = await Promise.all([
    import('../../src/components/forms/form_page.js'),
    import('../../src/components/forms/form_models.js'),
    import('../../src/components/forms/db_forms.js'),
    import('../../src/components/forms/widgets/countdown_widget.js'),
  ]);
  const fetch = t.mock.method(DbForms, 'getFormByLink', async () => new FormModel({
    link: 'test', is_open: true,
    data: { schedule: { start_time: '2099-01-01', enable_countdown: true } },
  }));
  const page = new FormPage('form-page-container');
  t.after(() => page.cleanup());
  t.mock.method(page, 'applyTheme', () => {});
  await page.init('test');
  assert.ok(page.host.querySelector('.countdown-widget'));
  assert.notEqual(CountdownWidget.timer, null);
  await page.init('test');
  assert.equal(fetch.mock.calls.length, 1, 'normal same-link navigation preserves the current view');
  await page.init('test', { forceReload: true });
  assert.equal(fetch.mock.calls.length, 2, 'opening must request current authoritative availability');
  page.clear();
  assert.equal(CountdownWidget.timer, null);
});

test('sale opening while startup waits discards early closed state and renders a fresh open form', async t => {
  t.mock.timers.enable({apis: ['Date'], now: Date.parse('2030-01-01T11:59:59Z')});
  const dom = new JSDOM('<div id="form-page-container"></div>', {url: 'https://example.test/form/test?embed=1'});
  Object.assign(globalThis, {window: dom.window, document: dom.window.document,
    HTMLElement: dom.window.HTMLElement, CustomEvent: dom.window.CustomEvent});
  window.scrollTo = () => {};
  t.after(() => dom.window.close());
  const [{FormPage}, {FormModel}, {DbForms}, {FormAvailabilityService},
    {earlyFormLoad}, {SupabaseService}] = await Promise.all([
    import('../../src/components/forms/form_page.js'),
    import('../../src/components/forms/form_models.js'),
    import('../../src/components/forms/db_forms.js'),
    import('../../src/components/forms/form_availability_service.js'),
    import('../../src/startup/early_form_load.js'),
    import('../../src/services/supabase_service.js'),
  ]);
  const original = {backend: SupabaseService._backend, entry: earlyFormLoad.entry, started: earlyFormLoad.started};
  t.after(() => {
    SupabaseService._backend = original.backend;
    earlyFormLoad.entry = original.entry;
    earlyFormLoad.started = original.started;
  });
  SupabaseService._backend = {isCanonical: true};
  earlyFormLoad.started = false;
  const client = {auth: {getSession: async () => ({data: {session: null}})}};
  t.mock.method(SupabaseService, 'getClient', () => client);
  const stale = new FormModel({link: 'test', is_open: true, registrationMode: 'closed',
    data: {schedule: {start_time: '2030-01-01T12:00:00Z'}}});
  earlyFormLoad.start({win: window, service: SupabaseService, load: async () => stale});
  await earlyFormLoad.entry.promise;
  assert.equal(FormAvailabilityService.getStatus(stale).status, 'BEFORE_START');
  t.mock.timers.tick(2000);
  const fresh = new FormModel({link: 'test', is_open: true, registrationMode: 'regular', data: stale.data});
  const fetch = t.mock.method(DbForms, 'getFormByLink', async () => fresh);
  const page = new FormPage('form-page-container');
  t.after(() => page.cleanup());
  t.mock.method(page, 'applyTheme', () => {});
  const render = t.mock.method(page, 'renderForm', () => {});
  await page.init('test');
  assert.equal(fetch.mock.calls.length, 1, 'stale early state must use the existing RPC fallback');
  assert.equal(render.mock.calls[0].arguments[0], fresh);
  assert.equal(FormAvailabilityService.getStatus(fresh).status, 'OPEN');
});
