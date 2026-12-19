import { LocalizationService } from '../../services/localization_service.js';

export const productBuyerCapability = 'product_buyer_fields_v1';
export const productCustomizationKey = (fieldId, productId) => `${fieldId ?? ''}:${productId}`;
export const productBuyerText = key => LocalizationService.tr(`ProductBuyerFields.${key}`);

export function productCustomizationPayload(product, state) {
    if (!product || !state) return {};
    const quantity = Math.min(product.max_per_participant ?? 1, state.quantity ?? 1);
    const answers = Object.fromEntries((product.buyer_fields ?? []).flatMap(field => {
        const value = state.answers?.[field.id];
        if (field.type === 'select_many') {
            const selected = field.options.filter(option => Array.isArray(value) && value.includes(option.id));
            return selected.length ? [[field.id, selected.map(option => option.id)]] : [];
        }
        const answer = typeof value === 'string' ? value.trim() : '';
        if (!answer || (field.type === 'select' && !field.options.some(option => option.id === answer))) return [];
        return [[field.id, answer]];
    }));
    return {
        ...(quantity > 1 ? {quantity} : {}),
        ...(Object.keys(answers).length ? {customization: answers} : {})
    };
}

export function productAnswerRows(product, answers = {}) {
    return (product?.buyer_fields ?? []).flatMap(field => {
        const answer = answers[field.id];
        const label = field.type === 'select_many' && Array.isArray(answer)
            ? field.options.filter(option => answer.includes(option.id)).map(option => option.label).join(', ')
            : typeof answer === 'string'
                ? field.type === 'text' ? answer : field.options.find(option => option.id === answer)?.label
                : '';
        return label ? [{label: field.label, value: label}] : [];
    });
}

const groups = new WeakMap();

export function addProductCustomization(host, {product, fieldId, ticketId, index, input, onInteraction}) {
    const fields = product?.buyer_fields ?? [];
    const maximum = product?.max_per_participant ?? 1;
    if (!fields.length && maximum <= 1) return;
    const key = productCustomizationKey(fieldId, product.id);
    const group = document.createElement('fieldset');
    group.dataset.productCustomization = '';
    group.className = 'product-customization';
    const legend = document.createElement('legend');
    legend.className = 'visually-hidden';
    legend.textContent = product.title;
    group.append(legend);

    const nameFor = name => `product-${ticketId}-${index}-${key}-${name}`;
    const configure = (control, name, required) => {
        control.name = nameFor(name);
        control.dataset.ticketId = ticketId;
        control.dataset.index = index;
        control.dataset.productCustomizationKey = key;
        control.dataset.productBuyerField = name;
        if (required) control.dataset.required = 'true';
    };
    const addRequiredMark = label => {
        const star = document.createElement('span');
        star.className = 'required-star';
        star.textContent = ' *';
        star.setAttribute('aria-hidden', 'true');
        label.append(star);
    };
    const addError = row => {
        const error = document.createElement('div');
        error.className = 'form-field-error';
        error.style.display = 'none';
        row.append(error);
        group.append(row);
    };
    const addControl = (name, label, control, required, hint) => {
        const row = document.createElement('div');
        row.className = 'form-field-container product-customization-field';
        configure(control, name, required);
        control.id = control.name;
        control.className = 'form-control';
        control.required = required;
        const text = document.createElement('label');
        text.className = 'form-field-label';
        text.htmlFor = control.id;
        text.textContent = label;
        if (required) addRequiredMark(text);
        row.append(text, control);
        if (hint) {
            const description = document.createElement('p');
            description.className = 'form-field-hint';
            description.id = `${control.id}-hint`;
            description.textContent = hint;
            control.setAttribute('aria-describedby', description.id);
            row.append(description);
        }
        addError(row);
    };

    for (const field of fields) {
        const name = `answer-${field.id}`;
        if (field.type === 'select_many') {
            const row = document.createElement('fieldset');
            row.className = 'form-field-container product-customization-field';
            row.dataset.productMultiple = '';
            const title = document.createElement('legend');
            title.className = 'form-field-label';
            title.textContent = field.label;
            if (field.required) addRequiredMark(title);
            row.append(title);
            const options = document.createElement('div');
            options.className = 'checkbox-options';
            for (const [optionIndex, option] of field.options.entries()) {
                const checkbox = document.createElement('input');
                checkbox.type = 'checkbox';
                checkbox.className = 'form-check-input';
                checkbox.value = option.id;
                configure(checkbox, name, field.required);
                checkbox.id = `${checkbox.name}:choice:${optionIndex}`;
                const choice = document.createElement('label');
                choice.className = 'form-check-label';
                choice.htmlFor = checkbox.id;
                choice.textContent = option.label;
                const line = document.createElement('div');
                line.className = 'form-check';
                line.append(checkbox, choice);
                options.append(line);
            }
            row.append(options);
            addError(row);
            continue;
        }
        const control = document.createElement(field.type === 'select' ? 'select' : 'textarea');
        if (field.type === 'select') {
            control.add(new Option(productBuyerText('choose'), ''));
            for (const option of field.options) control.add(new Option(option.label, option.id));
        } else {
            control.rows = 2;
            control.addEventListener('input', () => {
                const characters = Array.from(control.value);
                if (characters.length > 500) control.value = characters.slice(0, 500).join('');
            });
        }
        addControl(name, field.label, control, field.required);
    }
    let quantityButtons;
    if (maximum > 1) {
        const quantity = document.createElement('select');
        for (let value = 1; value <= maximum; value++) quantity.add(new Option(String(value), String(value)));
        const hint = fields.length ? productBuyerText('quantityAnswersHint') : undefined;
        addControl('quantity', productBuyerText('quantity'), quantity, false, hint);
        const stepper = document.createElement('div');
        stepper.className = 'product-quantity-stepper';
        quantity.before(stepper);
        const stepButton = (symbol, label, step) => {
            const button = document.createElement('button');
            button.type = 'button';
            button.textContent = symbol;
            button.setAttribute('aria-label', productBuyerText(label));
            button.addEventListener('click', event => {
                const next = quantity.selectedIndex + step;
                if (quantity.matches(':disabled') || next < 0 || next >= quantity.options.length) return;
                if (event.isTrusted) onInteraction?.();
                quantity.selectedIndex = next;
                quantity.dispatchEvent(new Event('input', {bubbles: true}));
                if (button.disabled) quantity.focus();
            });
            return button;
        };
        quantityButtons = {
            minus: stepButton('−', 'removeUnit', -1),
            plus: stepButton('+', 'addUnit', 1)
        };
        stepper.append(quantityButtons.minus, quantity, quantityButtons.plus);
    }

    groups.set(group, {key, input, product, quantityButtons});
    host.append(group);
    syncProductCustomization(host);
}

export function syncProductCustomization(host, ticket, index) {
    for (const group of host.querySelectorAll('[data-product-customization]')) {
        const {key, input, product, quantityButtons} = groups.get(group);
        const selected = !input || (input.checked && !input.disabled);
        group.hidden = group.disabled = !selected;
        const state = ticket?.productCustomizations?.[key];
        for (const control of group.querySelectorAll('[data-product-buyer-field]')) {
            if (index !== undefined) control.dataset.index = index;
            const name = control.dataset.productBuyerField;
            const answer = state?.answers?.[name.slice('answer-'.length)];
            if (control.type === 'checkbox') {
                control.checked = Array.isArray(answer) && answer.includes(control.value);
                continue;
            }
            const value = name === 'quantity'
                ? String(Math.min(product.max_per_participant ?? 1, state?.quantity ?? 1))
                : typeof answer === 'string' ? answer : '';
            if (control.value !== value) control.value = value;
            if (name === 'quantity') {
                quantityButtons.minus.disabled = control.selectedIndex <= 0;
                quantityButtons.plus.disabled = control.selectedIndex >= control.options.length - 1;
            }
        }
    }
}
