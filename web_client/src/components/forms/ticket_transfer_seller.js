import { transferAmount, transferFacts, transferMethods, transferNode as node, transferState, transferText as text } from './ticket_transfer_details.js';

function field(host, name, key, attributes) {
    const container = node(host, 'div', '', {class: 'customer-change-field'});
    const id = `transfer-${name}`;
    node(container, 'label', text(key), {for: id});
    return node(container, attributes.tag ?? 'input', '', {id, name, ...attributes.attrs});
}

export function appendTicketTransferForm(host, details, ticketLabel) {
    const methods = transferMethods(details.methods);
    node(host, 'h3', text('sellerAction'));
    const ticket = field(host, 'ticketId', 'ticket', {tag: 'select', attrs: {required: ''}});
    node(ticket, 'option', text('selectTicket'), {value: ''});
    for (const id of details.eligibleTicketIds) node(ticket, 'option', ticketLabel(id), {value: id});

    const choices = node(host, 'fieldset', '', {class: 'transfer-methods'});
    node(choices, 'legend', text('method'));
    const paidMethods = [];
    for (const method of methods) {
        const row = node(choices, 'div');
        const id = `transfer-method-${method}`;
        const input = node(row, 'input', '', {id, type: 'radio', name: 'method', value: method, required: ''});
        if (method !== 'free') paidMethods.push(input);
        node(row, 'label', text(method), {for: id});
    }

    const buyer = field(host, 'buyerEmail', 'buyerEmail', {attrs: {type: 'email', autocomplete: 'off', maxlength: 254, required: ''}});
    const paid = node(host, 'div', '', {class: 'transfer-paid-fields', hidden: ''});
    const amount = field(paid, 'amount', 'price', {attrs: {inputmode: 'decimal', pattern: '[0-9]{1,8}([.,][0-9]{1,2})?', maxlength: 11, 'aria-describedby': 'transfer-price-limit'}});
    const priceLimit = node(paid, 'p', '', {id: 'transfer-price-limit'});
    const name = field(paid, 'sellerName', 'sellerName', {attrs: {maxlength: 70, autocomplete: 'name'}});
    const iban = field(paid, 'sellerIban', 'sellerIban', {attrs: {maxlength: 42, autocomplete: 'off', spellcheck: 'false'}});
    const hint = node(paid, 'p');
    function validateAmount() {
        const limit = details.priceLimits?.[ticket.value];
        const formatted = limit && transferAmount(limit.maximum, limit.currency);
        const value = Number(amount.value.replace(',', '.'));
        priceLimit.textContent = formatted ? text('priceLimit', {maximum: formatted}) : '';
        amount.setCustomValidity(formatted && value > Number(limit.maximum) ? priceLimit.textContent : '');
    }

    function showMethod() {
        const canSell = Boolean(details.priceLimits?.[ticket.value]);
        for (const input of paidMethods) {
            input.disabled = !canSell;
            if (!canSell) input.checked = false;
        }
        const method = host.querySelector('input[name="method"]:checked')?.value;
        const needsPayment = method === 'bank' || method === 'stripe';
        paid.hidden = !needsPayment;
        for (const control of [amount, name, iban]) {
            control.required = needsPayment;
            control.disabled = !needsPayment;
        }
        hint.textContent = needsPayment ? text(method === 'stripe' ? 'stripeHint' : 'bankHint') : '';
        validateAmount();
    }
    choices.addEventListener('change', showMethod);
    ticket.addEventListener('change', showMethod);
    amount.addEventListener('input', validateAmount);
    showMethod();
    return () => {
        const method = host.querySelector('input[name="method"]:checked')?.value;
        const payload = {ticketId: Number(ticket.value), buyerEmail: buyer.value.trim(), method};
        if (method !== 'free') Object.assign(payload, {
            amount: amount.value.replace(',', '.'),
            sellerName: name.value.trim(),
            sellerIban: iban.value.trim(),
        });
        return payload;
    };
}

export function renderTransferConfirmation(host, payload, impact, ticketLabel) {
    if (impact.effect === 'transfer_withdraw' && payload.withdrawTransferId) {
        node(host, 'p', text('withdrawHint'));
        if (impact.ticketId) transferFacts(host, [['ticket', ticketLabel(impact.ticketId)]]);
        return true;
    }
    const methods = transferMethods([payload.method]);
    if (methods.length !== 1) return false;
    const entries = [
        ['ticket', ticketLabel(payload.ticketId)],
        ['buyerEmail', payload.buyerEmail],
        ['method', text(payload.method)],
    ];
    if (payload.method !== 'free') {
        for (const [label, value] of [['buyerPays', impact.gross], ['fee', impact.fee], ['sellerNet', impact.sellerNet]]) {
            const amount = transferAmount(value, impact.currency);
            if (amount === null) return false;
            entries.push([label, amount]);
        }
    }
    transferFacts(host, entries);
    node(host, 'p', text(payload.method === 'free' ? 'freeConfirmHint' : 'resaleConfirmHint'));
    return true;
}

export function renderTransferOffers(host, offers, ticketLabel, onWithdraw) {
    const display = (Array.isArray(offers) ? offers : []).filter(item => transferState(item?.status));
    if (!display.length) return;
    node(host, 'h3', text('offers'));
    const list = node(host, 'ul');
    for (const item of display) {
        const row = node(list, 'li');
        node(row, 'p', `${ticketLabel(item.ticketId)}: ${transferState(item.status)}`);
        if (item.canWithdraw === true && typeof item.id === 'string') {
            const button = node(row, 'button', text('withdrawOffer'), {type: 'button'});
            button.addEventListener('click', () => onWithdraw(item.id, button));
        }
    }
}
