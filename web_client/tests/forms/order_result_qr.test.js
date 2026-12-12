import test from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import { OrderResult } from '../../src/components/forms/order_result.js';
import { LocalizationService } from '../../src/services/localization_service.js';
import cs from '../../public/assets/translations/cs.json' with { type: 'json' };

const cases = [
  { format: 'SPD', payload: 'SPD*1.0*ACC:CZ6508000000192000145399*AM:490.00*CC:CZK*X-VS:123456789', reference_kind: 'VS', reference: '123456789', amount: 490, currency_code: 'CZK' },
  { format: 'EPC_SCT', payload: 'BCD\n002\n1\nSCT\n\nExample\nDE89370400440532013000\nEUR12.50\n\nRF18539007547034\n\n', reference_kind: 'RF', reference: 'RF18 5390 0754 7034', amount: 12.5, currency_code: 'EUR' },
];

test('payment copy preserves its size and restores its icon and tooltip after the last click', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const dom = new JSDOM('<div id="host"></div>', { url: 'http://localhost/' });
  global.document = dom.window.document;
  LocalizationService.translations = cs;
  const copied = [];
  const originalNavigator = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
  Object.defineProperty(globalThis, 'navigator', {
    configurable: true, value: { clipboard: { writeText: async value => copied.push(value) } },
  });
  try {
    const host = document.querySelector('#host');
    OrderResult.render(host, true, {
      payment_qr: { account_number: '2300409288/2010', reference: '2802', amount: 100, currency_code: 'CZK' },
    }, { communicationTone: 'formal', visibleFields: [] }, () => {});
    assert.ok(host.querySelector('.result-icon svg'));
    assert.equal(host.querySelector('.result-icon').textContent, '');
    const button = host.querySelectorAll('.result-copy')[1];
    const icon = button.querySelector('.result-copy-icon');
    const copyMarkup = icon.innerHTML;
    assert.ok(icon.querySelector('svg'));
    assert.equal(icon.textContent, '');
    const tooltip = button.querySelector('.result-copy-tooltip');
    const size = () => {
      const style = dom.window.getComputedStyle(button);
      return [style.width, style.height, style.flexBasis];
    };
    const initialSize = size();
    assert.deepEqual(initialSize, ['40px', '40px', '40px']);
    assert.equal(tooltip.textContent, 'Kopírovat');
    button.click();
    await Promise.resolve();
    assert.deepEqual(copied, ['2802']);
    const copiedMarkup = icon.innerHTML;
    assert.notEqual(copiedMarkup, copyMarkup);
    assert.ok(icon.querySelector('svg'));
    assert.equal(tooltip.textContent, 'Zkopírováno');
    assert.deepEqual(size(), initialSize);
    t.mock.timers.tick(1500);
    button.click();
    await Promise.resolve();
    t.mock.timers.tick(500);
    assert.equal(icon.innerHTML, copiedMarkup);
    t.mock.timers.tick(1500);
    assert.equal(button.querySelector('.result-copy-icon'), icon);
    assert.equal(icon.innerHTML, copyMarkup);
    assert.equal(tooltip.textContent, 'Kopírovat');
    assert.equal(button.classList.contains('is-copied'), false);
    assert.equal(button.getAttribute('aria-label'), 'Kopírovat: Variabilní symbol');
    assert.deepEqual(size(), initialSize);
  } finally {
    if (originalNavigator) Object.defineProperty(globalThis, 'navigator', originalNavigator);
    else delete globalThis.navigator;
    dom.window.close();
  }
});

for (const payment of cases) {
  test(`order result renders downloadable ${payment.format} QR from server payload`, async () => {
    const dom = new JSDOM('<div id="host"></div>', { url: 'http://localhost/' });
    global.document = dom.window.document;
    LocalizationService.translations = cs;
    const host = document.querySelector('#host');
    OrderResult.render(host, true, {
      payment_qr: { ...payment, account_number: payment.currency_code === 'EUR' ? 'DE89370400440532013000' : 'CZ6508000000192000145399' },
      ticketOrder: { order: { order_symbol: '0012345678', data: { email: 'zakaznik@example.cz' } } },
    },
      { occasionId: { title: 'Žďárský ples / 2026' }, title: 'Formulář', communicationTone: 'formal', visibleFields: [{ type: 'ticket' }] }, () => {});
    for (let attempt = 0; attempt < 30 && !host.querySelector('.result-payment-qr'); attempt++) {
      await new Promise(resolve => setTimeout(resolve, 20));
    }
    const image = host.querySelector('.result-payment-qr');
    assert.ok(image, 'QR image should be visible');
    assert.match(image.src, /^data:image\/png;base64,iVBOR/);
    assert.equal(host.querySelector('.result-download')?.href, image.src);
    assert.equal(host.querySelector('.result-download')?.download, 'zdarsky-ples-2026-objednavka-0012345678-qr.png');
    assert.equal(host.querySelector('.result-payment-more')?.open, false);
    assert.equal(host.querySelector('.result-payment-more summary')?.textContent, 'Zobrazit možnosti platby');
    host.querySelector('.result-payment-more').open = true;
    assert.equal(host.querySelector('.result-payment-more')?.open, true);
    assert.match(host.querySelector('.result-subtitle')?.textContent || '', /Platební údaje najdete níže/);
    assert.match(host.querySelector('.result-subtitle')?.textContent || '', /zakaznik@example.cz/);
    assert.match(host.querySelector('.result-subtitle')?.textContent || '', /právě odesíláme/i);
    assert.doesNotMatch(host.querySelector('.result-payment-card')?.textContent || '', /zakaznik@example.cz/);
    assert.equal(host.querySelector('.result-payment-total')?.textContent,
      payment.currency_code === 'EUR' ? '12,50 EUR' : '490 CZK');
    assert.ok(host.textContent.includes(payment.reference));
    assert.equal(host.querySelectorAll('.result-copy').length, 3);
    dom.window.close();
  });
}

test('checkout uses the supplied payment artwork for display and download', async () => {
  const dom = new JSDOM('<div id="host"></div>', { url: 'http://localhost/' });
  global.document = dom.window.document;
  LocalizationService.translations = cs;
  const host = document.querySelector('#host');
  const pngBase64 = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAAAAgABSK+kcQAAAABJRU5ErkJggg==';
  try {
    OrderResult.render(host, true, {
      payment_qr: { ...cases[0], png_base64: pngBase64 },
    }, { visibleFields: [] }, () => {});
    await Promise.resolve();
    const artwork = `data:image/png;base64,${pngBase64}`;
    assert.equal(host.querySelector('.result-payment-qr.is-artwork')?.src, artwork);
    assert.equal(host.querySelector('.result-download')?.href, artwork);
  } finally {
    dom.window.close();
  }
});

test('free or failed orders do not show a payment card', () => {
  const dom = new JSDOM('<div id="host"></div>', { url: 'http://localhost/' });
  global.document = dom.window.document;
  LocalizationService.translations = cs;
  const host = document.querySelector('#host');
  const model = { communicationTone: 'formal', visibleFields: [] };
  OrderResult.render(host, true, { code: 200, ticketOrder: { order: { data: { email: 'free@example.cz' } } } }, model, () => {});
  assert.equal(host.querySelector('.result-payment-card'), null);
  assert.match(host.querySelector('.result-subtitle')?.textContent || '', /free@example.cz/);
  assert.match(host.querySelector('.result-subtitle')?.textContent || '', /právě odesíláme/i);
  assert.doesNotMatch(host.querySelector('.result-subtitle')?.textContent || '', /platební údaje/);
  OrderResult.render(host, false, { code: 999, payment_qr: cases[0] }, model, () => {});
  assert.equal(host.querySelector('.result-payment-card'), null);
  dom.window.close();
});

test('confirmation prints the returned email as text', () => {
  const dom = new JSDOM('<div id="host"></div>', { url: 'http://localhost/' });
  global.document = dom.window.document;
  LocalizationService.translations = cs;
  const host = document.querySelector('#host');
  const email = 'user@example.cz<script>bad()</script>';
  OrderResult.render(host, true, { ticketOrder: { order: { data: { email } } } },
    { communicationTone: 'formal', visibleFields: [] }, () => {});
  assert.equal(host.querySelectorAll('script').length, 0);
  assert.ok(host.querySelector('.result-subtitle')?.textContent.includes(email));
  dom.window.close();
});

test('Czech informal confirmation uses tykání with the returned address', () => {
  const dom = new JSDOM('<div id="host"></div>', { url: 'http://localhost/' });
  global.document = dom.window.document;
  LocalizationService.translations = cs;
  const host = document.querySelector('#host');
  OrderResult.render(host, true, {
    payment_qr: { amount: 490, currency_code: 'CZK' },
    ticketOrder: { order: { data: { email: 'zakaznik@example.cz' } } },
  }, { communicationTone: 'informal', occasionFeatures: [{ code: 'ticket', is_enabled: true }], visibleFields: [{ type: 'ticket' }] }, () => {});
  assert.match(host.querySelector('.result-title')?.textContent || '', /^Tvá objednávka/);
  assert.match(host.querySelector('.result-subtitle')?.textContent || '', /Platební údaje najdeš níže/);
  dom.window.close();
});
