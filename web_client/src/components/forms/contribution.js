import { LocalizationService } from '../../services/localization_service.js';
import { formatPrice } from '../../utils/formatters.js';
import { html, renderRichHtml } from '../../utils/html.js';
import { FormStrings } from './form_strings.js';

export function contributionAmount(value) {
    const text = String(value ?? '').trim();
    if (!/^[0-9]+(?:[.,][0-9]{1,2})?$/.test(text)) return null;
    const amount = Number(text.replace(',', '.'));
    return amount <= 1_000_000 ? amount : null;
}

export function buildContribution(field, session, onInteraction) {
    const container = document.createElement('div');
    container.className = 'form-field-container contribution-field';
    const id = `form-input-${field.id}`;
    container.innerHTML = html`
        <label class="form-field-label" for="${id}">
            ${field.title}${field.isRequired ? html`<span class="required-star"> *</span>` : ''}
        </label>
        ${field.description ? html`<div class="form-field-description">${renderRichHtml(field.description)}</div>` : ''}
        <p id="${id}-hint" class="form-field-description"></p>
        <div class="contribution-options"></div>
        <input id="${id}" name="${field.id}" class="form-control" type="text"
               inputmode="decimal" autocomplete="off" aria-describedby="${id}-hint"
               ${field.isRequired ? 'required' : ''}>
        <div class="form-field-error" style="display:none"></div>
    `;
    const input = container.querySelector('input');
    const hint = container.querySelector('p');
    const choices = container.querySelector('.contribution-options');
    input.value = field.value ?? '';
    let currency;
    const validate = () => {
        const amount = contributionAmount(input.value);
        const invalid = input.value.trim() && (amount == null || (field.isRequired && amount === 0));
        input.setCustomValidity(invalid ? FormStrings.contributionInvalid : '');
        for (const button of choices.children) {
            button.setAttribute('aria-pressed', String(
                Number(button.dataset.amount) === amount ||
                (button.dataset.amount === '0' && !input.value.trim())
            ));
        }
    };
    const updateCurrency = () => {
        const next = session.state.currency;
        if (next === currency) return;
        const changed = currency != null && input.value !== '';
        currency = next;
        hint.textContent = `${field.isRequired ? FormStrings.contributionRequired : FormStrings.contributionOptional} (${currency})`;
        const amounts = currency === 'CZK' ? [20, 30, 50] : [];
        if (!field.isRequired) amounts.push(0);
        choices.replaceChildren(...amounts.map(amount => {
            const button = document.createElement('button');
            button.type = 'button';
            button.className = 'contribution-option';
            button.dataset.amount = String(amount);
            button.textContent = amount === 0
                ? FormStrings.contributionSkip
                : formatPrice(amount, currency, 0, LocalizationService.currentLocale);
            button.addEventListener('click', () => {
                onInteraction?.();
                input.value = amount === 0 ? '' : String(amount);
                input.dispatchEvent(new Event('input', { bubbles: true }));
            });
            return button;
        }));
        if (changed) {
            input.value = '';
            input.dispatchEvent(new Event('input', { bubbles: true }));
        }
        validate();
    };
    input.addEventListener('input', validate);
    session.addEventListener('state-changed', updateCurrency);
    updateCurrency();
    return container;
}
