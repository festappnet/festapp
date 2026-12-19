import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { JSDOM } from 'jsdom';

const dom = new JSDOM('', {url: 'https://forms.example/'});
Object.assign(globalThis, {
    window: dom.window, document: dom.window.document, Event: dom.window.Event,
    FormData: dom.window.FormData,
});
after(() => dom.window.close());
const {DateFieldBuilder} = await import('../../src/components/forms/fields/date_field_builder.js');
const {prefillOfferFields} = await import('../../src/components/forms/waitlist_form.js');
const {FormValidator} = await import('../../src/components/forms/form_validator.js');
const {FormDataReader} = await import('../../src/components/forms/form_data_reader.js');
const {LocalizationService} = await import('../../src/services/localization_service.js');

function mount(locale, fieldOptions = {}, formOptions = {}) {
    LocalizationService.currentLocale = locale;
    LocalizationService.translations = JSON.parse(readFileSync(new URL(
        `../../../assets/translations/${locale}.json`, import.meta.url,
    ), 'utf8'));
    const field = {id: 5, type: 'birth_date', ...fieldOptions};
    const model = {visibleFields: [field], relatedFields: [field], ...formOptions};
    const form = document.createElement('form');
    const group = DateFieldBuilder.create(field, model);
    group.scrollIntoView = () => {};
    form.appendChild(group);
    document.body.replaceChildren(form);
    const canonical = form.elements.namedItem('5');
    const set = text => {
        canonical.validationControl.value = text;
        canonical.validationControl.dispatchEvent(new Event('input', {bubbles: true}));
    };
    const payload = () => FormDataReader.getPayload(form, model);
    const session = {
        setValidationErrors(errors) { FormValidator.renderErrors(form, errors); },
        get payload() { return payload(); },
    };
    return {form, group, canonical, set, payload, validate: () => FormValidator.validateAndShowErrors(form, model, session)};
}

test('optional dates accept empty values, reject partial and impossible dates, and submit one ISO value', () => {
    const {canonical, set, payload, validate} = mount('en');
    assert.equal(validate(), true);
    assert.deepEqual(payload().fields, []);
    for (const invalid of ['02/29', '02/29/1900', '12/31/9999']) {
        set(invalid);
        assert.equal(validate(), false);
        assert.equal(document.activeElement, canonical.validationControl);
    }
    for (const valid of ['2/29/2000', '2. 29. 2000', '2000-02-29']) {
        set(valid);
        assert.equal(validate(), true);
        assert.deepEqual(payload().fields, [{'5': '2000-02-29'}]);
    }
});

test('a saved timestamp keeps its calendar date and age limits warn or block as configured', () => {
    const options = {isRequired: true, value: '2010-03-01T00:00:00.000+14:00'};
    const event = {start: new Date(2026, 1, 28)};
    const warning = mount('cs', {...options, data: {min_year: 16}}, event);
    const warningCopy = LocalizationService.tr('PersonFields.ageOutsideRecommendedRange', {minAge: 16, maxAge: 0});
    assert.equal(warning.group.querySelector('[role=status]').textContent, warningCopy);
    warning.set('1. 3. 2010');
    assert.equal(warning.canonical.value, '2010-03-01');
    assert.equal(warning.validate(), true);
    assert.deepEqual(warning.payload().fields, [{'5': '2010-03-01'}]);

    const hard = mount('cs', {...options, data: {min_year: 16, is_hard: true}}, event);
    assert.equal(hard.validate(), false);
    hard.canonical.setStoredDate('2010-02-28');
    assert.equal(hard.validate(), true);
    assert.deepEqual(hard.payload().fields, [{'5': '2010-02-28'}]);
});

test('accepting a waitlist offer prefills both buyer and attendee dates without an input event', () => {
    const {form, canonical} = mount('cs');
    const attendee = DateFieldBuilder.create({id: '20_0_6', type: 'birth_date'}, {});
    form.appendChild(attendee);
    let inputs = 0;
    form.addEventListener('input', () => inputs++);
    prefillOfferFields(form, {
        state: {
            fields: new Map([['5', '1990-08-21T00:00:00.000']]),
            tickets: [{fields: [{_subFieldId: 6, birth_date: '2000-02-29'}]}],
        },
        _getTicketFieldDef: () => ({id: 20}),
        _getTicketSubDef: () => ({id: 6, type: 'birth_date'}),
    });

    assert.equal(canonical.value, '1990-08-21');
    const attendeeDate = form.elements.namedItem('20_0_6');
    assert.equal(attendeeDate.value, '2000-02-29');
    assert.equal(attendeeDate.validationControl.value, new Intl.DateTimeFormat('cs', {timeZone: 'UTC'}).format(new Date('2000-02-29')));
    assert.equal(inputs, 0);
});
