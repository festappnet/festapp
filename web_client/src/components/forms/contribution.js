import { LocalizationService } from '../../services/localization_service.js';
import { formatPrice } from '../../utils/formatters.js';
import { html, renderRichHtml } from '../../utils/html.js';
import { FormStrings } from './form_strings.js';

export function contributionAmount(value, currency) {
    const text = String(value ?? '').trim();
    if (!/^[0-9]+(?:[.,][0-9]{1,2})?$/.test(text)) return null;
    const amount = Number(text.replace(',', '.'));
    if (currency === 'CZK' && !Number.isInteger(amount)) return null;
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
        <details class="contribution-rate" hidden>
            <summary>${FormStrings.contributionAdjustPercent}</summary>
            <label for="${id}-rate">${FormStrings.contributionPercent}</label>
            <input id="${id}-rate" type="range" min="0" max="25" step="1" value="0">
            <output for="${id}-rate"></output>
        </details>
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
    const input = container.querySelector('.contribution-input input');
    const basis = container.querySelector('.contribution-basis');
    const currencyLabel = container.querySelector('.contribution-currency');
    const choices = container.querySelector('.contribution-options');
    const adjustment = container.querySelector('details');
    const slider = adjustment.querySelector('input');
    const result = adjustment.querySelector('output');
    input.value = field.value ?? '';
    const rates = [5, 10, 15];
    const percent = new Intl.NumberFormat(LocalizationService.currentLocale, {style: 'percent'});
    let currency;
    let subtotal;
    const amountFor = rate => {
        if (rate === 0) return 0;
        return currency === 'CZK'
            ? Math.max(1, Math.round(subtotal * rate / 10_000))
            : Math.round(subtotal * rate / 100) / 100;
    };
    const rateText = rate => `${percent.format(rate / 100)} · ${formatPrice(amountFor(rate), currency, 2, LocalizationService.currentLocale)}`;
    const setAmount = (amount, rate = 0) => {
        slider.value = String(rate);
        input.value = amount === 0 ? '' : String(amount);
        input.dispatchEvent(new Event('input', { bubbles: true }));
    };
    const validate = () => {
        const parsed = contributionAmount(input.value);
        const amount = contributionAmount(input.value, currency);
        const fractionalCzk = currency === 'CZK' && parsed != null && !Number.isInteger(parsed);
        const invalid = input.value.trim() && (amount == null || (field.isRequired && amount === 0));
        input.setCustomValidity(fractionalCzk ? FormStrings.contributionWholeCzk : invalid ? FormStrings.contributionInvalid : '');
        if (Number(slider.value) > 0 && amountFor(Number(slider.value)) !== amount) slider.value = '0';
        const label = rateText(Number(slider.value));
        result.value = label;
        slider.setAttribute('aria-valuetext', label);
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
            setAmount(amount, rate);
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
        input.inputMode = currency === 'CZK' ? 'numeric' : 'decimal';
        let maxRate = subtotal > 0 ? 25 : 0;
        while (maxRate > 0 && amountFor(maxRate) > 1_000_000) maxRate--;
        const suggestions = [];
        for (const rate of rates) {
            const amount = subtotal > 0 ? amountFor(rate) : 0;
            if (amount > 0 && amount <= 1_000_000 && amount !== suggestions.at(-1)?.amount) {
                suggestions.push({rate, amount});
            }
        }
        basis.hidden = adjustment.hidden = maxRate < 1;
        slider.max = String(maxRate);
        if (adjustment.hidden) slider.value = '0';
        const buttons = suggestions.map(({rate, amount}) => buttonFor(rate, amount));
        if (!field.isRequired) buttons.push(buttonFor(0, 0));
        choices.replaceChildren(...buttons);

        if (currencyChanged && input.value !== '') setAmount(0);
        validate();
    };
    slider.addEventListener('input', () => setAmount(amountFor(Number(slider.value)), Number(slider.value)));
    input.addEventListener('input', validate);
    session.addEventListener('state-changed', updatePresets);
    updatePresets();
    return container;
}
