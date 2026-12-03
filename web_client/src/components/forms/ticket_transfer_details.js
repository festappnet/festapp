import { LocalizationService } from '../../services/localization_service.js';

export const transferText = (key, args) => LocalizationService.tr(`TicketTransfer.${key}`, args);

export function transferNode(host, tag, content = '', attributes = {}) {
    const element = host.ownerDocument.createElement(tag);
    element.textContent = content;
    for (const [key, value] of Object.entries(attributes)) element.setAttribute(key, value);
    host.append(element);
    return element;
}

export function transferAmount(value, currency) {
    if (typeof value !== 'string' || !/^\d{1,8}(?:\.\d{1,2})?$/.test(value) || !/^[A-Z]{3}$/.test(currency)) return null;
    return new Intl.NumberFormat(LocalizationService.currentLocale, {style: 'currency', currency}).format(Number(value));
}

const methods = ['free', 'bank', 'stripe'];
const states = ['offered', 'awaiting_payment', 'completed', 'expired', 'cancelled', 'needs_review'];
export const transferMethods = list => methods.filter(method => Array.isArray(list) && list.includes(method));
export const transferState = state => states.includes(state) ? transferText(state) : null;

export function transferFacts(host, entries) {
    const list = transferNode(host, 'dl', '', {class: 'overview-facts'});
    for (const [key, value] of entries) {
        const row = transferNode(list, 'div');
        transferNode(row, 'dt', transferText(key));
        transferNode(row, 'dd', value);
    }
    return list;
}
