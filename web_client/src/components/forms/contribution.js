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
        <div class="form-field-label" id="${id}">
            ${field.title}${field.isRequired ? html`<span class="required-star"> *</span>` : ''}
        </div>
        ${field.description ? html`<div class="form-field-description">${renderRichHtml(field.description)}</div>` : ''}
        <p class="form-field-description contribution-basis" hidden>${FormStrings.contributionBasis}</p>
        <div class="contribution-options" role="group" aria-labelledby="${id}"></div>
        <label class="contribution-amount-label" for="${id}-amount">${FormStrings.contributionAmount}</label>
        <div class="contribution-input">
            <input id="${id}-amount" name="${field.id}" class="form-control" type="text"
                   inputmode="decimal" autocomplete="off" aria-describedby="${id}-currency ${id}-hint"
                   ${field.isRequired ? 'required' : ''}>
            <span id="${id}-currency" class="contribution-currency"></span>
        </div>
        <p id="${id}-hint" class="form-field-description">${field.isRequired ? FormStrings.contributionRequired : FormStrings.contributionOptional}</p>
        <div class="form-field-error" style="display:none"></div>
    `;
    const input = container.querySelector('input');
    const basis = container.querySelector('.contribution-basis');
    const currencyLabel = container.querySelector('.contribution-currency');
    const choices = container.querySelector('.contribution-options');
    input.value = field.value ?? '';
    const rates = [5, 10, 15];
    const percent = new Intl.NumberFormat(LocalizationService.currentLocale, {style: 'percent'});
    let currency;
    let subtotal;
    const setAmount = amount => {
        input.value = amount === 0 ? '' : String(amount);
        input.dispatchEvent(new Event('input', { bubbles: true }));
    };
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
    const buttonFor = (rate, amount) => {
        const button = document.createElement('button');
        button.type = 'button';
        button.className = 'contribution-option';
        button.dataset.amount = String(amount);
        if (rate === 0) {
            button.textContent = FormStrings.contributionSkip;
        } else {
            button.dataset.rate = String(rate);
            button.innerHTML = html`
                <strong>${percent.format(rate / 100)}</strong>
                <span>${formatPrice(amount, currency, 2, LocalizationService.currentLocale)}</span>
            `;
        }
        button.addEventListener('click', () => {
            onInteraction?.();
            setAmount(amount);
        });
        return button;
    };
    const updatePresets = () => {
        const {currency: nextCurrency, totalPrice, contribution = 0} = session.state;
        const nextSubtotal = Math.round((totalPrice - contribution) * 100);
        if (nextCurrency === currency && nextSubtotal === subtotal) return;

        const currencyChanged = currency != null && currency !== nextCurrency;
        currency = nextCurrency;
        subtotal = nextSubtotal;
        currencyLabel.textContent = currency;
        const suggestions = [];
        for (const rate of rates) {
            const amount = Math.round(subtotal * rate / 100) / 100;
            if (amount > 0 && amount <= 1_000_000 && amount !== suggestions.at(-1)?.amount) {
                suggestions.push({rate, amount});
            }
        }
        basis.hidden = suggestions.length === 0;
        const buttons = suggestions.map(({rate, amount}) => buttonFor(rate, amount));
        if (!field.isRequired) buttons.push(buttonFor(0, 0));
        choices.replaceChildren(...buttons);

        if (currencyChanged && input.value !== '') setAmount(0);
        validate();
    };
    input.addEventListener('input', validate);
    session.addEventListener('state-changed', updatePresets);
    updatePresets();
    return container;
}
