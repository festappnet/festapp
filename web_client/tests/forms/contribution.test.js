import test from 'node:test';
import assert from 'node:assert/strict';
import { JSDOM } from 'jsdom';
import { FormSession } from '../../src/components/forms/form_session.js';
import { FormModel } from '../../src/components/forms/form_models.js';
import { FormValidator } from '../../src/components/forms/form_validator.js';
import { buildContribution, contributionAmount } from '../../src/components/forms/contribution.js';
import { DiscountCode } from '../../src/components/forms/discount_code.js';

function setup(t, required = false, settings) {
    const dom = new JSDOM('<form></form>');
    t.after(() => dom.window.close());
    global.document = dom.window.document;
    global.window = dom.window;
    global.FormData = dom.window.FormData;
    global.Event = dom.window.Event;
    dom.window.HTMLElement.prototype.scrollIntoView = () => {};

    const field = { id: 1, title: 'Support the festival', type: 'contribution', isRequired: required, data: { contribution: settings } };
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
    const rate = form.querySelector('input[type="range"]');
    const output = form.querySelector('.contribution-summary output');
    assert.equal(rate.closest('details, [hidden]'), null);
    assert.equal(rate.value, '0');
    assert.equal(input.value, '');
    assert.deepEqual(session.payload.fields, []);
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
    assert.equal(rate.value, '7');
    assert.match(output.value, /20/);
    assert.doesNotMatch(output.value, /%/);
    updatedSuggestion.click();
    assert.deepEqual(session.payload.fields, [{ 1: 30 }]);
    assert.equal(rate.value, '10');
    assert.equal(rate.step, '1');
    assert.equal(rate.max, '20');
    assert.deepEqual([...form.querySelectorAll('.contribution-ticks span')].map(tick =>
        Number(tick.style.getPropertyValue('--contribution-position'))), [0, .25, .5, .75, 1]);
    assert.deepEqual([...form.querySelectorAll('.contribution-bounds span')].map(label =>
        Number(label.textContent.match(/\d+/)[0])), [0, 5, 10, 15, 20]);
    rate.value = '7';
    rate.dispatchEvent(new window.Event('input', { bubbles: true }));
    assert.equal(input.value, '21');
    assert.match(output.value, /21/);
    assert.match(rate.getAttribute('aria-valuetext'), /7.*%.*21/);
    assert.match(form.querySelector('.contribution-basis').textContent, /7.*%.*300/);
    form.querySelector('.contribution-edit').click();
    assert.equal(document.activeElement, input);
    enter('30,25');
    assert.equal(input.checkValidity(), false);
    assert.deepEqual(session.payload.fields, []);
    assert.equal(output.value, '');
    enter('31');
    assert.match(output.value, /31/);
    assert.doesNotMatch(output.value, /%/);
    assert.equal(session.state.totalPrice, 331);
    assert.equal(session.state.totalItems, 2);
    const discount = new DiscountCode(session);
    discount.quote = { net: 250 };
    discount.selection = JSON.stringify(session.payload.ticket);
    assert.equal(discount.priceData(session.state).totalPrice, 281);
    form.querySelector('[data-amount="0"]').click();
    assert.deepEqual(session.payload.fields, []);
    assert.equal(discount.priceData(session.state).totalPrice, 250);
    assert.equal(rate.value, '0');
    assert.match(output.value, /0/);
    assert.equal(input.closest('.contribution-custom').hidden, true);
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
    assert.deepEqual([...form.querySelectorAll('.contribution-option[data-rate]')].map(button => Number(button.dataset.amount)), [23, 45, 68]);
});

test('a configured percentage starts at the selected level and stays editable', t => {
    const { session, form, input } = setup(t, false, {
        presentation: 'both', basis: 'percent', allowCustom: true,
        presets: [5, 10, 15], max: 20, step: 1, defaultLevel: 10,
    });
    session.initialize(form);
    assert.equal(input.value, '');
    assert.deepEqual(session.payload.fields, []);
    session.addTicket({ fields: [{ price: 455, currency_code: 'CZK' }] });
    assert.equal(input.value, '46');
    assert.equal(form.querySelector('input[type="range"]').value, '10');
    assert.equal(session.state.totalPrice, 501);
    assert.equal(form.querySelector('[data-rate="10"]').getAttribute('aria-pressed'), 'true');
    session.addTicket({ fields: [{ price: 40, currency_code: 'CZK' }] });
    assert.equal(input.value, '50');
    assert.deepEqual(session.payload.fields, [{ 1: 50 }]);

    form.querySelector('[data-amount="0"]').click();
    assert.equal(input.value, '');
    assert.deepEqual(session.payload.fields, []);
    session.removeTicket(1);
    assert.equal(input.value, '');
    assert.equal(session.state.totalPrice, 455);
    const restored = new FormSession(session.formModel);
    restored.restoreDraft(session);
    const restoredForm = document.createElement('form');
    restoredForm.append(buildContribution(session.formModel.visibleFields[0], restored));
    restored.initialize(restoredForm);
    assert.equal(restoredForm.querySelector('input[name="1"]').value, '');
    assert.deepEqual(restored.payload.fields, []);
});

test('a fixed default is available before ticket selection and can be overridden', t => {
    const { session, form, input } = setup(t, false, {
        presentation: 'both', basis: 'fixed', allowCustom: false,
        presets: [80, 150, 220], max: 300, step: 10, defaultLevel: 150,
    });
    session.initialize(form);
    assert.equal(input.value, '150');
    assert.equal(form.querySelector('input[type="range"]').value, '150');
    assert.deepEqual(session.payload.fields, [{ 1: 150 }]);
    form.querySelector('[data-rate="80"]').click();
    session.addTicket({ fields: [{ price: 450, currency_code: 'CZK' }] });
    assert.equal(input.value, '80');
    assert.equal(session.state.totalPrice, 530);
});

test('switching order currency loads its fixed presets, range and default', t => {
    const czk = {
        presentation: 'both', basis: 'fixed', allowCustom: false,
        presets: [50, 100, 150], max: 200, step: 10, defaultLevel: 100,
    };
    const eur = {
        ...czk, presets: [3, 6, 12], max: 16, step: 1, defaultLevel: 6,
    };
    const { session, form, input } = setup(t, false, {
        ...czk, currencyProfiles: { CZK: czk, EUR: eur },
    });
    const presets = () => [...form.querySelectorAll('[data-rate]')].map(button => Number(button.dataset.amount));
    session.initialize(form);
    assert.deepEqual(presets(), [50, 100, 150]);
    assert.equal(input.value, '100');
    session.setCurrency('EUR');
    assert.deepEqual(presets(), [3, 6, 12]);
    assert.equal(form.querySelector('input[type="range"]').max, '16');
    assert.equal(input.value, '6');
    session.addTicket({ fields: [{ price: 25, currency_code: 'EUR' }] });
    assert.equal(session.state.totalPrice, 31);

    form.querySelector('[data-rate="12"]').click();
    assert.deepEqual(session.payload.fields, [{ 1: 12 }]);
    session.setCurrency('CZK');
    assert.deepEqual(presets(), [50, 100, 150]);
    assert.equal(input.value, '');
    assert.deepEqual(session.payload.fields, []);
});

test('fixed level-only field offers configured amounts without custom input or slider', t => {
    const { session, form, input } = setup(t, true, {
        presentation: 'presets', basis: 'fixed', allowCustom: false,
        presets: [25, 50, 100], max: 100, step: 10,
    });
    assert.equal(form.querySelector('.contribution-rate').hidden, true);
    assert.equal(input.type, 'hidden');
    assert.equal(FormValidator.validateAndShowErrors(form, session.formModel, session), false);
    form.querySelector('[data-amount="50"]').click();
    assert.equal(FormValidator.validateAndShowErrors(form, session.formModel, session), true);
    assert.deepEqual(session.payload.fields, [{ 1: 50 }]);
});

test('configured percentage slider clears a selection no longer offered after a cart change', t => {
    const { session, form, input } = setup(t, false, {
        presentation: 'slider', basis: 'percent', allowCustom: false,
        presets: [5, 10, 15], max: 40, step: 5,
    });
    const slider = form.querySelector('input[type="range"]');
    assert.equal(form.querySelector('.contribution-unavailable').hidden, false);
    assert.equal(form.querySelector('[data-rate]'), null);
    session.addTicket({ fields: [{ price: 450, currency_code: 'CZK' }] });
    assert.equal(slider.step, '5');
    assert.equal(slider.max, '40');
    slider.value = slider.max;
    slider.dispatchEvent(new window.Event('input', { bubbles: true }));
    slider.dispatchEvent(new window.Event('change', { bubbles: true }));
    assert.equal(input.closest('.contribution-custom').hidden, true);
    assert.equal(input.value, '180');
    slider.value = '10';
    slider.dispatchEvent(new window.Event('input', { bubbles: true }));
    assert.equal(input.value, '45');
    session.addTicket({ fields: [{ price: 550, currency_code: 'CZK' }] });
    assert.equal(input.value, '');
    assert.deepEqual(session.payload.fields, []);
});

test('contribution notes follow the selected amount across slider steps and custom amounts', async t => {
    const { session, form, input, enter } = setup(t, false, {
        presentation: 'slider', basis: 'percent', allowCustom: true,
        presets: [5, 10, 15], max: 25, step: 1, showSliderPoints: true,
        impact: {
            10: 'Pomůžete uhradit <pronájem sálu>.',
            15: 'Pomůžete také s vybavením.',
        },
    });
    session.addTicket({ fields: [{ price: 450, currency_code: 'CZK' }] });
    const slider = form.querySelector('input[type="range"]');
    assert.deepEqual([...form.querySelectorAll('[data-rate]')].map(button => button.dataset.rate), ['5', '10', '15']);
    assert.equal(slider.max, '25');
    const point = form.querySelector('.contribution-options [data-rate="10"]');
    assert.deepEqual([...form.querySelectorAll('.contribution-ticks span')].map(tick =>
        tick.style.getPropertyValue('--contribution-position')), ['0', '0.2', '0.4', '0.6', '0.8', '1']);
    assert.equal(form.querySelector('.contribution-rate button'), null);
    assert.deepEqual([...form.querySelectorAll('.contribution-bounds span')].map(label =>
        Number(label.textContent.match(/\d+/)[0])), [0, 5, 10, 15, 20, 25]);
    const note = form.querySelector('.contribution-impact');
    assert.equal(note.hidden, true);
    point.click();
    assert.equal(slider.value, '10');
    assert.equal(input.value, '45');
    assert.equal(point.getAttribute('aria-pressed'), 'true');
    assert.equal(note.hidden, false);
    assert.equal(note.textContent, 'Pomůžete uhradit <pronájem sálu>.');
    assert.equal(note.childElementCount, 0);
    slider.value = '11';
    slider.dispatchEvent(new window.Event('input', { bubbles: true }));
    assert.equal(input.value, '50');
    assert.equal(note.textContent, 'Pomůžete uhradit <pronájem sálu>.');
    assert.equal(point.getAttribute('aria-pressed'), 'false');
    slider.value = '15';
    slider.dispatchEvent(new window.Event('input', { bubbles: true }));
    assert.equal(note.textContent, 'Pomůžete také s vybavením.');

    form.querySelector('.contribution-edit').click();
    enter('44');
    assert.equal(note.hidden, true);
    enter('45');
    assert.equal(note.textContent, 'Pomůžete uhradit <pronájem sálu>.');
    enter('67');
    assert.equal(note.textContent, 'Pomůžete uhradit <pronájem sálu>.');
    enter('68');
    assert.equal(note.textContent, 'Pomůžete také s vybavením.');
    enter('250');
    assert.equal(note.textContent, 'Pomůžete také s vybavením.');
    enter('44,50');
    assert.equal(note.hidden, true);
    enter('0');
    assert.equal(note.hidden, true);
    await session.removeTicket(0, true);
    session.addTicket({ fields: [{ price: 5, currency_code: 'CZK' }] });
    const marks = form.querySelectorAll('.contribution-options button');
    assert.equal(marks.length, 3);
    slider.value = '9';
    slider.dispatchEvent(new window.Event('input', { bubbles: true }));
    assert.equal(input.value, '1');
    assert.equal(slider.value, '9');
    assert.equal(note.textContent, 'Pomůžete také s vybavením.');
    assert.equal(form.querySelector('.contribution-options [aria-pressed="true"]'), null);
});

test('slider notes use the current currency profile even when preset marks are hidden', t => {
    const czk = {
        presentation: 'slider', basis: 'fixed', allowCustom: true,
        presets: [50, 100, 150], max: 200, step: 10, showSliderPoints: false,
        impact: { 100: 'Podpora sálu' },
    };
    const eur = {
        ...czk, presets: [5, 10, 15], max: 20, step: 1,
        impact: { 10: 'Podpora vybavenia' },
    };
    const { session, form, enter } = setup(t, false, {
        ...czk, currencyProfiles: { CZK: czk, EUR: eur },
    });
    const slider = form.querySelector('input[type="range"]');
    const note = form.querySelector('.contribution-impact');
    assert.equal(form.querySelector('[data-rate]'), null);
    slider.value = '120';
    slider.dispatchEvent(new window.Event('input', { bubbles: true }));
    assert.equal(note.textContent, 'Podpora sálu');

    session.setCurrency('EUR');
    assert.equal(note.hidden, true);
    form.querySelector('.contribution-edit').click();
    enter('9.99');
    assert.equal(note.hidden, true);
    enter('10');
    assert.equal(note.textContent, 'Podpora vybavenia');
});

test('both mode keeps off-step or out-of-range levels selectable as separate buttons', t => {
    const { form, input } = setup(t, false, {
        presentation: 'both', basis: 'fixed', allowCustom: false,
        presets: [25, 70, 200], max: 150, step: 25, showSliderPoints: true,
        impact: { 70: 'Pomůžete s materiálem.' },
    });
    assert.deepEqual([...form.querySelectorAll('[data-rate]')].map(button => button.dataset.rate), ['25', '70', '200']);
    const ticks = form.querySelectorAll('.contribution-ticks span');
    assert.equal(ticks.length, 3);
    assert.equal(Number(ticks[1].style.getPropertyValue('--contribution-position')), 25 / 150);
    form.querySelector('[data-rate="70"]').click();
    assert.equal(input.value, '70');
    assert.equal(form.querySelector('.contribution-impact').textContent, 'Pomůžete s materiálem.');
});

test('required contribution focuses visible choices and keeps manual editing stable', t => {
    const { session, form, input, enter } = setup(t, true);
    session.addTicket({ fields: [{ price: 450, currency_code: 'CZK' }] });
    const slider = form.querySelector('input[type="range"]');
    const edit = form.querySelector('.contribution-edit');
    const custom = input.closest('.contribution-custom');
    assert.equal(input.required, false);
    assert.equal(custom.hidden, true);
    assert.equal(FormValidator.validateAndShowErrors(form, session.formModel, session), false);
    assert.equal(document.activeElement, slider);
    edit.click();
    assert.equal(document.activeElement, input);
    assert.equal(input.required, true);
    enter('43,5');
    edit.click();
    assert.equal(custom.hidden, false);
    enter('43');
    assert.equal(session.state.totalPrice, 493);
    input.dispatchEvent(new window.KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
    assert.equal(document.activeElement, edit);
    assert.equal(custom.hidden, true);
    assert.match(form.querySelector('output').value, /43/);
    edit.click();
    assert.equal(input.value, '43');
    slider.value = '10';
    slider.dispatchEvent(new window.Event('input', { bubbles: true }));
    assert.equal(custom.hidden, true);
    assert.equal(session.state.totalPrice, 495);
});

test('only committing a customizable slider maximum opens and selects the amount', t => {
    const { session, form, input, enter } = setup(t, true);
    session.addTicket({ fields: [{ price: 450, currency_code: 'CZK' }] });
    const slider = form.querySelector('input[type="range"]');
    const custom = input.closest('.contribution-custom');
    const move = value => {
        slider.value = String(value);
        slider.dispatchEvent(new window.Event('input', { bubbles: true }));
    };
    const commit = () => slider.dispatchEvent(new window.Event('change', { bubbles: true }));
    move(20);
    assert.equal(input.value, '90');
    assert.equal(custom.hidden, true);
    move(19);
    commit();
    assert.equal(custom.hidden, true);
    move(20);
    commit();
    assert.equal(custom.hidden, false);
    assert.equal(input.required, true);
    assert.equal(document.activeElement, input);
    assert.deepEqual([input.selectionStart, input.selectionEnd], [0, 2]);
    enter('120');
    form.querySelector('.contribution-edit').click();
    assert.equal(session.state.totalPrice, 570);
    assert.equal(custom.hidden, true);
    move(10);
    move(20);
    commit();
    assert.equal(document.activeElement, input);
    assert.equal(input.value, '90');
});

test('a fixed preset at the maximum stays a preset until the slider is committed', t => {
    const { form, input } = setup(t, false, {
        presentation: 'both', basis: 'fixed', allowCustom: true,
        presets: [25, 50], max: 50, step: 5, showSliderPoints: true,
    });
    const slider = form.querySelector('input[type="range"]');
    const custom = input.closest('.contribution-custom');
    form.querySelector('[data-rate="50"]').click();
    assert.equal(input.value, '50');
    assert.equal(custom.hidden, true);
    form.querySelector('[data-rate="25"]').click();
    slider.value = '50';
    slider.dispatchEvent(new window.Event('input', { bubbles: true }));
    slider.dispatchEvent(new window.Event('change', { bubbles: true }));
    assert.equal(input.value, '50');
    assert.equal(document.activeElement, input);
    form.querySelector('.contribution-skip').click();
    assert.equal(input.value, '');
    assert.equal(custom.hidden, true);
});
