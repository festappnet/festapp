import test from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import { FormSession } from '../../src/components/forms/form_session.js';
import { FormModel } from '../../src/components/forms/form_models.js';
import { FormValidator } from '../../src/components/forms/form_validator.js';
import { buildContribution, contributionAmount } from '../../src/components/forms/contribution.js';
import { DiscountCode } from '../../src/components/forms/discount_code.js';

function setup(t, required = false) {
    const dom = new JSDOM('<form></form>');
    t.after(() => dom.window.close());
    global.document = dom.window.document;
    global.window = dom.window;
    global.FormData = dom.window.FormData;
    global.Event = dom.window.Event;
    dom.window.HTMLElement.prototype.scrollIntoView = () => {};

    const field = { id: 1, title: 'Support the festival', type: 'contribution', isRequired: required };
    const session = new FormSession({ visibleFields: [field], relatedFields: [field] });
    session.maxTickets = 2;

    const form = document.querySelector('form');
    form.append(buildContribution(field, session));
    form.addEventListener('input', event => session.handleInput(event, form));
    const input = form.querySelector('input[name="1"]');
    const enter = value => {
        input.value = value;
        input.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
    };
    return { session, form, input, enter };
}

test('optional contribution adds one amount, stays outside the discount, and can be cleared', t => {
    const { session, form, input, enter } = setup(t);
    assert.deepEqual(session.payload.fields, []);
    assert.equal(form.querySelector('[data-rate]'), null);
    session.addTicket({ fields: [{ price: 200, currency_code: 'CZK' }] });
    const firstSuggestion = form.querySelector('[data-rate="10"]');
    assert.equal(firstSuggestion.dataset.amount, '20');
    firstSuggestion.click();
    assert.equal(firstSuggestion.getAttribute('aria-pressed'), 'true');
    assert.deepEqual(session.payload.fields, [{ 1: 20 }]);
    session.addTicket({ fields: [{ price: 100, currency_code: 'CZK' }] });
    const updatedSuggestion = form.querySelector('[data-rate="10"]');
    assert.equal(updatedSuggestion.dataset.amount, '30');
    assert.equal(updatedSuggestion.getAttribute('aria-pressed'), 'false');
    assert.deepEqual(session.payload.fields, [{ 1: 20 }]);
    updatedSuggestion.click();
    assert.deepEqual(session.payload.fields, [{ 1: 30 }]);
    const rate = form.querySelector('input[type="range"]');
    assert.equal(rate.step, '1');
    assert.equal(rate.max, '25');
    rate.value = '7';
    rate.dispatchEvent(new window.Event('input', { bubbles: true }));
    assert.equal(input.value, '21');
    enter('30,25');
    assert.equal(input.checkValidity(), false);
    assert.deepEqual(session.payload.fields, []);
    enter('31');
    assert.equal(session.state.totalPrice, 331);
    assert.equal(session.state.totalItems, 2);
    const discount = new DiscountCode(session);
    discount.quote = { net: 250 };
    discount.selection = JSON.stringify(session.payload.ticket);
    assert.equal(discount.priceData(session.state).totalPrice, 281);
    form.querySelector('[data-amount="0"]').click();
    assert.deepEqual(session.payload.fields, []);
    assert.equal(discount.priceData(session.state).totalPrice, 250);
    enter('30');
    session.setCurrency('EUR');
    assert.equal(input.value, '');
    assert.equal(form.querySelector('[data-rate]'), null);
    session.addTicket({ fields: [{ price: 49.99, currency_code: 'EUR' }] });
    assert.equal(form.querySelector('[data-rate="15"]').dataset.amount, '7.5');
    enter('3,50');
    assert.equal(input.checkValidity(), true);
    assert.deepEqual(session.payload.fields, [{ 1: 3.5 }]);
});

test('required contribution accepts only valid positive amounts', t => {
    const { session, form, input, enter } = setup(t, true);
    for (const invalid of ['', '0', '-1', '1e2', '1.234', '12,50', '1000000.01']) {
        enter(invalid);
        assert.equal(input.checkValidity(), false, invalid);
        assert.equal(FormValidator.validateAndShowErrors(form, session.formModel, session), false, invalid);
    }
    enter('1');
    assert.equal(FormValidator.validateAndShowErrors(form, session.formModel, session), true);
    assert.deepEqual(session.payload.fields, [{ 1: 1 }]);
    assert.equal(contributionAmount('1000000.00'), 1000000);
});

test('waitlist registration removes the amount field, while offered checkout retains it', () => {
    const fields = [{ id: 1, type: 'contribution', is_required: true }];
    assert.deepEqual(new FormModel({ registrationMode: 'waitlist', fields }).displayFields, []);
    assert.equal(new FormModel({ registrationMode: 'regular', fields }).visibleFields[0].type, 'contribution');
});

test('purchase measurement preserves a contribution without changing product quantity', async () => {
    const { analyticsPayload } = await import('../../src/components/forms/form_measurement_contract.js');
    const { purchase } = await import('../support/measurement_fixture.js');
    const contribution = { item_id: 'contribution_1', item_name: 'Support the festival', price: 30.25, quantity: 1 };
    const ecommerce = { ...purchase.ecommerce, items: [...purchase.ecommerce.items, contribution] };
    const result = analyticsPayload({ ...purchase, ecommerce });
    assert.equal(result.ecommerce.value, 230.25);
    assert.deepEqual(result.ecommerce.items.at(-1), contribution);
});

test('CZK percentage suggestions round half korunas up', t => {
    const { session, form } = setup(t);
    session.addTicket({ fields: [{ price: 450, currency_code: 'CZK' }] });
    assert.deepEqual([...form.querySelectorAll('[data-rate]')].map(button => Number(button.dataset.amount)), [23, 45, 68]);
});
