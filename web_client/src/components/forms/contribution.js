import { LocalizationService } from '../../services/localization_service.js';
import { formatPrice } from '../../utils/formatters.js';
import { html, renderRichHtml } from '../../utils/html.js';
import { FormStrings } from './form_strings.js';

const contributionIcon = html`<svg width="20" height="20" aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round">
    <path d="M12 21 3.8 12.7C-1 7.6 5.7.2 11 5.2l1 1 1-1C18.3.2 25 7.6 20.2 12.7Z"/>
</svg>`;

export function contributionSummaryHtml(title, amount) {
    return html`<dl class="order-contribution">
        <dt>${contributionIcon}<span>${title?.trim() || FormStrings.contribution}</span></dt>
        <dd>${amount}</dd>
    </dl>`;
}

export function contributionAmount(value, currency) {
    const text = String(value ?? '').trim();
    if (!/^[0-9]+(?:[.,][0-9]{1,2})?$/.test(text)) return null;
    const amount = Number(text.replace(',', '.'));
    if (currency === 'CZK' && !Number.isInteger(amount)) return null;
    return amount <= 1_000_000 ? amount : null;
}

const defaultSettings = {
    presentation: 'both',
    basis: 'percent',
    presets: [5, 10, 15],
    max: 20,
    step: 1,
    allowCustom: true,
};

export function contributionSettingsForCurrency(settings, currency) {
    if (!settings?.currencyProfiles) return settings ?? defaultSettings;
    if (Object.hasOwn(settings.currencyProfiles, currency)) return settings.currencyProfiles[currency];
    const smallUnits = ['EUR', 'GBP', 'USD'].includes(currency);
    return {
        ...defaultSettings,
        basis: 'fixed',
        presets: smallUnits ? [5, 10, 15] : [50, 100, 150],
        max: smallUnits ? 20 : 200,
        step: smallUnits ? 1 : 10,
    };
}

function levelAmount(level, percentBased, subtotalMinor, currency) {
    if (!level) return 0;
    if (!percentBased) return level;
    if (subtotalMinor <= 0) return 0;
    return currency === 'CZK'
        ? Math.max(1, Math.round(subtotalMinor * level / 10_000))
        : Math.round(subtotalMinor * level / 100) / 100;
}

export function defaultContributionAmount(settings, subtotal, currency) {
    settings = contributionSettingsForCurrency(settings, currency);
    const level = settings?.defaultLevel;
    if (!Number.isInteger(level) || level <= 0) return 0;
    const onPreset = settings.presentation !== 'slider' && settings.presets?.includes(level);
    const onSlider = settings.presentation !== 'presets' && level <= settings.max && level % settings.step === 0;
    if (!onPreset && !onSlider) return 0;
    const amount = levelAmount(level, settings.basis === 'percent', Math.round(subtotal * 100), currency);
    return amount > 0 && amount <= 1_000_000 ? amount : 0;
}

export function buildContribution(field, session, onInteraction) {
    let settings = contributionSettingsForCurrency(field.data?.contribution, session.state.currency);
    let percentBased = settings.basis === 'percent';
    const container = document.createElement('div');
    container.className = 'form-field-container contribution-field';
    const id = `form-input-${field.id}`;
    container.setAttribute('role', 'group');
    container.setAttribute('aria-labelledby', id);
    container.innerHTML = html`
        <div class="form-field-label" id="${id}">${field.title}${field.isRequired ? html`<span class="required-star">*</span>` : ''}</div>
        <div class="contribution-controls">
            ${field.description ? html`<div class="form-field-description">${renderRichHtml(field.description)}</div>` : ''}
            <p class="form-field-description contribution-unavailable" tabindex="-1" hidden>${FormStrings.contributionUnavailable}</p>
            <div class="contribution-summary">
                <output for="${id}-rate ${id}-amount" aria-label="${FormStrings.contributionAmount}"></output>
                <span class="contribution-basis" title="${FormStrings.contributionBasis}"></span>
            </div>
            <div class="contribution-custom" id="${id}-custom" hidden>
                <label for="${id}-amount">${FormStrings.contributionAmount}</label>
                <div class="contribution-input">
                    <input id="${id}-amount" name="${field.id}" class="form-control"
                           type="${settings.allowCustom ? 'text' : 'hidden'}" inputmode="decimal" autocomplete="off"
                           aria-describedby="${id}-currency">
                    <span id="${id}-currency" class="contribution-currency"></span>
                </div>
            </div>
            <div class="contribution-rate" hidden>
                <input id="${id}-rate" type="range" min="0" value="0"
                    aria-label="${percentBased ? FormStrings.contributionPercent : FormStrings.contributionFixedAmount}">
                <div class="contribution-ticks" aria-hidden="true"></div>
                <div class="contribution-bounds" aria-hidden="true"></div>
            </div>
            <div class="contribution-options" role="group" aria-label="${FormStrings.contributionPresets}"></div>
            <p class="contribution-impact" role="status" hidden></p>
            <div class="contribution-actions">
                <button type="button" class="contribution-edit" aria-controls="${id}-custom" aria-expanded="false" hidden>${FormStrings.contributionCustom}</button>
                ${field.isRequired ? '' : html`<button type="button" class="contribution-skip" data-amount="0">${FormStrings.contributionSkip}</button>`}
            </div>
        </div>
        <div class="form-field-error" style="display:none"></div>
    `;
    const input = container.querySelector('.contribution-input input');
    const unavailable = container.querySelector('.contribution-unavailable');
    const basis = container.querySelector('.contribution-basis');
    const currencyLabel = container.querySelector('.contribution-currency');
    const choices = container.querySelector('.contribution-options');
    const custom = container.querySelector('.contribution-custom');
    const edit = container.querySelector('.contribution-edit');
    const skip = container.querySelector('.contribution-skip');
    const summary = container.querySelector('.contribution-summary');
    const impact = container.querySelector('.contribution-impact');
    const adjustment = container.querySelector('.contribution-rate');
    const slider = adjustment.querySelector('input');
    const ticks = adjustment.querySelector('.contribution-ticks');
    const bounds = adjustment.querySelector('.contribution-bounds');
    const result = summary.querySelector('output');
    let editing = false;
    session.registerContributionDefault(field);
    input.value = field.value ?? '';
    slider.step = String(settings.step);
    const percent = new Intl.NumberFormat(LocalizationService.currentLocale, {style: 'percent'});
    let currency;
    let subtotal;
    let chosenLevel = 0;
    let offered = [];
    const amountFor = rate => levelAmount(rate, percentBased, subtotal, currency);
    const money = amount => formatPrice(amount, currency, 2, LocalizationService.currentLocale);
    const rateText = rate => percentBased
        ? `${percent.format(rate / 100)} · ${money(amountFor(rate))}`
        : money(amountFor(rate));
    const nearestStep = amount => {
        const projected = percentBased ? amount * 10_000 / subtotal : amount;
        return Math.min(Number(slider.max), Math.round(projected / settings.step) * settings.step);
    };
    const setAmount = (amount, rate = 0) => {
        editing = false;
        chosenLevel = rate;
        slider.value = String(rate);
        input.value = amount === 0 ? '' : String(amount);
        if (document.activeElement === input) input.blur();
        input.dispatchEvent(new Event('input', { bubbles: true }));
    };
    const validate = () => {
        const parsed = contributionAmount(input.value);
        const amount = contributionAmount(input.value, currency);
        const fractionalCzk = currency === 'CZK' && parsed != null && !Number.isInteger(parsed);
        const invalid = input.value.trim() && (amount == null || (field.isRequired && amount === 0));
        input.setCustomValidity(fractionalCzk ? FormStrings.contributionWholeCzk : invalid ? FormStrings.contributionInvalid : '');
        // The entered amount stays authoritative when the basket changes.
        let rate = Number(slider.value);
        if (invalid || adjustment.hidden) rate = 0;
        else if (amountFor(rate) !== (amount ?? 0)) {
            rate = nearestStep(amount ?? 0);
        }
        slider.value = String(rate);
        const progress = rate / (Number(slider.max) || 1);
        adjustment.style.setProperty('--contribution-progress', progress);
        for (const tick of ticks.children) {
            tick.classList.toggle('filled', Number(tick.style.getPropertyValue('--contribution-position')) <= progress);
        }
        const label = amount && amountFor(rate) !== amount
            ? money(amount)
            : rateText(rate);
        slider.setAttribute('aria-valuetext', label);
        const exactChoice = chosenLevel > 0 && amountFor(chosenLevel) === amount;
        const active = !invalid && amount > 0
            ? offered.find(option => option.amount === amount && (!exactChoice || option.rate === chosenLevel))
            : null;
        const impactLevel = !invalid && amount > 0 && settings.impact
            ? settings.presets.findLast(level => {
                const threshold = amountFor(level);
                return Object.hasOwn(settings.impact, level) && threshold > 0 && threshold <= amount;
            })
            : undefined;
        const note = impactLevel === undefined ? '' : settings.impact[impactLevel];
        if (impact.textContent !== note) impact.textContent = note;
        impact.hidden = !note;
        for (const button of choices.children) {
            button.setAttribute('aria-pressed', String(Number(button.dataset.rate) === active?.rate));
        }
        const hasChoices = !adjustment.hidden || offered.length > 0;
        const showInput = settings.allowCustom && (editing || !hasChoices || !!invalid);
        summary.hidden = showInput || !hasChoices;
        container.classList.toggle('has-contribution', !invalid && amount > 0);
        custom.hidden = !showInput;
        input.required = Boolean(field.isRequired && showInput);
        result.hidden = showInput;
        result.value = invalid ? '' : money(amount ?? 0);
        const exactRate = chosenLevel && amountFor(chosenLevel) === amount ? chosenLevel
            : active?.rate ?? (amountFor(rate) === amount ? rate : 0);
        basis.hidden = showInput || !percentBased || (!exactRate && (!!amount || !subtotal));
        basis.textContent = basis.hidden ? '' : FormStrings.contributionRateOf(percent.format(exactRate / 100), money(subtotal / 100));
        edit.hidden = !settings.allowCustom || !hasChoices;
        edit.setAttribute('aria-expanded', String(showInput));
        edit.textContent = showInput ? FormStrings.contributionDone : FormStrings.contributionCustom;
        const focusTarget = showInput ? input : !adjustment.hidden ? slider : choices.firstElementChild ?? unavailable;
        container.querySelector('[data-validation-focus]')?.removeAttribute('data-validation-focus');
        focusTarget.setAttribute('data-validation-focus', '');
        if (skip) {
            skip.hidden = !hasChoices && !settings.allowCustom;
            skip.setAttribute('aria-pressed', String(!invalid && !amount));
        }
    };
    const buttonFor = ({rate, amount}) => {
        const button = document.createElement('button');
        button.type = 'button';
        button.className = 'contribution-option';
        button.dataset.amount = String(amount);
        button.dataset.rate = String(rate);
        button.setAttribute('aria-label', rateText(rate));
        button.textContent = percentBased ? percent.format(rate / 100) : money(amount);
        if (percentBased) {
            const price = document.createElement('span');
            price.textContent = money(amount);
            button.append(price);
        }
        button.addEventListener('click', () => {
            onInteraction?.();
            setAmount(amount, rate);
        });
        return button;
    };
    const syncAutomaticAmount = () => {
        if (!session.usesContributionDefault(field.id)) return false;
        input.value = session.state.fields.get(String(field.id)) ?? '';
        chosenLevel = input.value ? settings.defaultLevel : 0;
        slider.value = String(chosenLevel);
        return true;
    };
    const updatePresets = () => {
        const {currency: nextCurrency, totalPrice, contribution = 0} = session.state;
        const nextSubtotal = Math.round((totalPrice - contribution) * 100);
        if (nextCurrency === currency && nextSubtotal === subtotal) {
            if (syncAutomaticAmount()) validate();
            return;
        }

        const currencyChanged = currency != null && currency !== nextCurrency;
        currency = nextCurrency;
        subtotal = nextSubtotal;
        settings = contributionSettingsForCurrency(field.data?.contribution, currency);
        percentBased = settings.basis === 'percent';
        const showPresets = settings.presentation !== 'slider';
        const showSlider = settings.presentation !== 'presets';
        const showSliderPoints = showSlider && (settings.showSliderPoints ?? settings.presentation === 'both');
        input.type = settings.allowCustom ? 'text' : 'hidden';
        slider.step = String(settings.step);
        slider.setAttribute('aria-label', percentBased ? FormStrings.contributionPercent : FormStrings.contributionFixedAmount);
        currencyLabel.textContent = currency;
        input.inputMode = currency === 'CZK' ? 'numeric' : 'decimal';
        let maxRate = showSlider && (!percentBased || subtotal > 0) ? settings.max : 0;
        while (maxRate > 0 && amountFor(maxRate) > 1_000_000) maxRate -= settings.step;
        if (amountFor(maxRate) === 0) maxRate = 0;
        adjustment.hidden = maxRate === 0;
        slider.max = String(maxRate);
        if (adjustment.hidden) slider.value = '0';
        offered = [];
        for (const rate of showPresets || showSliderPoints ? settings.presets : []) {
            const amount = amountFor(rate);
            const onTrack = showSliderPoints && rate <= maxRate && rate % settings.step === 0;
            if ((!showPresets && !onTrack) || amount <= 0 || amount > 1_000_000) continue;
            if (!onTrack && offered.at(-1)?.amount === amount) continue;
            offered.push({rate, amount, onTrack});
        }
        unavailable.hidden = !percentBased || settings.allowCustom || offered.length > 0 || maxRate > 0;
        const points = offered.filter(option => option.onTrack && option.rate < maxRate).map(option => option.rate);
        // Complete short, evenly spaced scales without adding a preset or
        // changing which amounts can be chosen (e.g. 20% on a saved 0-25% scale).
        const interval = points[0];
        const regular = percentBased && points.length >= 2 && maxRate % interval === 0
            && maxRate / interval <= 5 && points.every((rate, index) => rate === (index + 1) * interval);
        if (regular) {
            for (let rate = points.at(-1) + interval; rate < maxRate; rate += interval) points.push(rate);
        }
        const marks = maxRate > 0 ? [0, ...points, maxRate] : [];
        ticks.replaceChildren(...marks.map(rate => {
            const tick = document.createElement('span');
            tick.style.setProperty('--contribution-position', rate / maxRate);
            return tick;
        }));
        bounds.classList.toggle('contribution-percent', percentBased);
        bounds.replaceChildren(...(regular ? marks : [0, maxRate]).map(rate => {
            const label = document.createElement('span');
            label.textContent = percentBased ? percent.format(rate / 100) : money(rate);
            return label;
        }));
        choices.replaceChildren(...offered.map(buttonFor));
        choices.hidden = offered.length === 0;

        const automatic = syncAutomaticAmount();
        const amount = contributionAmount(input.value, currency);
        const permitted = amount == null || amount === 0 || offered.some(option => option.amount === amount)
            || (maxRate > 0 && (percentBased
                ? Array.from({length: maxRate / settings.step}, (_, i) => (i + 1) * settings.step)
                    .some(rate => amountFor(rate) === amount)
                : amount <= maxRate && amount % settings.step === 0));
        if (!automatic && (currencyChanged || (!settings.allowCustom && !permitted)) && input.value !== '') setAmount(0);
        validate();
    };
    const finishEditing = () => {
        if (!input.reportValidity()) return;
        editing = false;
        validate();
        edit.focus({preventScroll: true});
    };
    const startEditing = () => {
        editing = true;
        validate();
        input.focus();
        input.select();
    };
    edit.addEventListener('click', () => {
        if (custom.hidden) startEditing();
        else finishEditing();
    });
    input.addEventListener('keydown', event => {
        if (event.key === 'Enter' && !edit.hidden) {
            event.preventDefault();
            finishEditing();
        }
    });
    skip?.addEventListener('click', () => {
        onInteraction?.();
        setAmount(0);
    });
    // At the end of a page, removing an impact note can otherwise scroll
    // the thumb away from the pointer midway through a drag.
    const retainHeight = () => {
        container.style.setProperty('--contribution-start-height', `${container.getBoundingClientRect().height}px`);
    };
    slider.addEventListener('pointerdown', retainHeight);
    slider.addEventListener('focus', retainHeight);
    slider.addEventListener('input', () => setAmount(amountFor(Number(slider.value)), Number(slider.value)));
    // Native change commits a drag or keyboard step. Passing through the
    // maximum during a drag must not redirect focus or move the thumb.
    slider.addEventListener('change', () => {
        if (settings.allowCustom && !adjustment.hidden && slider.valueAsNumber === Number(slider.max)) {
            startEditing();
        }
    });
    input.addEventListener('input', () => {
        if (document.activeElement === input) {
            editing = true;
            chosenLevel = 0;
        }
        validate();
    });
    session.addEventListener('state-changed', updatePresets);
    updatePresets();
    return container;
}
