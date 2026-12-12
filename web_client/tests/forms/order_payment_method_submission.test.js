import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { register } from 'node:module';
import { JSDOM } from 'jsdom';

register('../css_loader.mjs', import.meta.url);

const connectionId = '12345678-1234-4234-8234-123456789abc';
const bankAndStripe = () => ({
  configured: { bank: true, stripe: true }, available: ['stripe', 'bank'], bank: { available: true, configured: true },
  supportedSurfaces: ['web'], reservationSeconds: 1860, recipient: { connectionId, name: 'Verified organizer' },
});

// Drives the real preview and submission of FormPage and returns the payload sent to the network.
async function submitThroughPreview(t, {
  url = 'https://example.test/form/test', payments, totalPrice = 123, choose = null,
  newsletter = null, optIn = false,
}) {
  const dom = new JSDOM('<body><div id="form-page-container"><form></form></div></body>', { url });
  global.window = dom.window; global.document = dom.window.document;
  global.HTMLElement = dom.window.HTMLElement; global.CustomEvent = dom.window.CustomEvent;
  window.scrollTo = () => {};
  const [{ FormPage }, { FormNetwork }, { RouterService }, { LocalizationService }] = await Promise.all([
    import('../../src/components/forms/form_page.js'),
    import('../../src/components/forms/form_network.js'),
    import('../../src/services/router_service.js'),
    import('../../src/services/localization_service.js'),
  ]);
  LocalizationService.translations = JSON.parse(fs.readFileSync(new URL('../../../assets/translations/en.json', import.meta.url), 'utf8'));
  LocalizationService.currentLocale = 'en';
  const originals = [FormNetwork.submitOrder, RouterService.goBackProgrammatically, RouterService.pushOverlayState];
  t.after(() => {
    [FormNetwork.submitOrder, RouterService.goBackProgrammatically, RouterService.pushOverlayState] = originals;
    dom.window.close();
  });
  const submitted = [];
  FormNetwork.submitOrder = async payload => { submitted.push(JSON.parse(JSON.stringify(payload))); return { success: true, data: { code: 200 } }; };
  RouterService.goBackProgrammatically = () => setTimeout(() => window.dispatchEvent(new window.PopStateEvent('popstate')), 0);
  RouterService.pushOverlayState = () => {};
  const page = new FormPage('form-page-container');
  page.currentSession = {
    payload: { form: 'test', fields: [], ticket: [] }, state: { totalPrice, currency: 'CZK' },
    awaitPendingReservations: async () => {}, captureReservationCapability: () => null, completeReservation: () => {},
  };
  page.cleanup = () => {}; page.renderForm = () => {};
  const model = {
    visibleFields: [], relatedFields: [], communicationTone: 'formal', payments,
    data: { newsletter },
    organizationIdentity: { unitId: 7, revision: 3, legalName: 'Horizon Theatre' },
  };
  await page.handlePreview(document.querySelector('form'), model);
  await page._previewModulePromise;
  await new Promise(resolve => setTimeout(resolve, 0));
  const overlay = document.getElementById('order-preview-overlay');
  const radios = [...overlay.querySelectorAll('input[name=payment_method]')].map(radio => radio.value);
  if (choose) {
    const radio = overlay.querySelector(`input[name=payment_method][value=${choose}]`);
    radio.checked = true; radio.dispatchEvent(new window.Event('change'));
  }
  const optInBox = overlay.querySelector('#newsletter-opt-in');
  if (optInBox) {
    assert.equal(optInBox.checked, false);
    assert.equal(optInBox.required, false);
    assert.match(optInBox.labels[0].textContent, /Horizon Theatre/);
    if (optIn) optInBox.click();
  }
  overlay.querySelector('.btn-submit-order').click();
  await new Promise(resolve => setTimeout(resolve, 50));
  assert.equal(submitted.length, 1);
  return { payload: submitted[0], radios, offersNewsletter: !!optInBox };
}

test('bank chosen next to a ready card provider is submitted as bank', async t => {
  const { payload, radios } = await submitThroughPreview(t, { payments: bankAndStripe(), choose: 'bank' });
  assert.deepEqual(radios, ['stripe', 'bank']);
  assert.equal(payload.payment_method, 'bank');
  for (const key of ['expected_payment_amount_minor', 'expected_payment_currency', 'stripe_connection_id', 'payment_surface'])
    assert.equal(key in payload, false, `${key} belongs to hosted checkout only`);
});

test('the only method shown in an embed without a choice is still submitted', async t => {
  const { payload, radios } = await submitThroughPreview(t, { url: 'https://example.test/form/test?embed=1', payments: bankAndStripe() });
  assert.deepEqual(radios, [], 'the embed surface hides the card provider and offers no choice');
  assert.equal(payload.payment_method, 'bank');
});

test('cash-only checkout submits cash', async t => {
  const { payload } = await submitThroughPreview(t, {
    payments: { available: ['cash'], cashEnabled: true, cash: { available: true }, bank: { available: false }, providers: {} },
  });
  assert.equal(payload.payment_method, 'cash');
});

test('card checkout keeps its hosted quote', async t => {
  const { payload } = await submitThroughPreview(t, { payments: bankAndStripe() });
  assert.equal(payload.payment_method, 'stripe');
  assert.equal(payload.payment_type, 'full');
  assert.equal(payload.expected_payment_amount_minor, 12300);
  assert.equal(payload.expected_payment_currency, 'CZK');
  assert.equal(payload.stripe_connection_id, connectionId);
  assert.equal(payload.payment_surface, 'web');
});

test('a free order offers no method and submits none', async t => {
  const { payload, radios } = await submitThroughPreview(t, { payments: bankAndStripe(), totalPrice: 0 });
  assert.deepEqual(radios, []);
  assert.equal('payment_method' in payload, false);
});

const privacyUrl = 'https://horizon.example/privacy';

test('a checkout can be submitted without signing up for the newsletter', async t => {
  const { payload, offersNewsletter } = await submitThroughPreview(t, {
    payments: bankAndStripe(), totalPrice: 0,
    newsletter: { enabled: true, privacy_url: privacyUrl },
  });
  assert.equal(offersNewsletter, true);
  assert.equal('newsletterConsent' in payload, false);
});

test('newsletter opt-in submits the policy and organizer shown in checkout', async t => {
  const { payload, offersNewsletter } = await submitThroughPreview(t, {
    url: 'https://example.test/form/test?embed=1', payments: bankAndStripe(), totalPrice: 0,
    newsletter: { enabled: true, privacy_url: privacyUrl }, optIn: true,
  });
  assert.equal(offersNewsletter, true);
  assert.deepEqual(payload.newsletterConsent, {
    version: 1, unitId: 7, organizerRevision: 3, privacyUrl, locale: 'en',
  });
});
