import { LocalizationService } from '../../services/localization_service.js';
import { stripePaymentConnector } from './connectors/stripe.js';
import { renderPaymentDetails } from './payment_details.js';
import { transferAmount, transferFacts, transferMethods, transferNode as node, transferState, transferText as text } from './ticket_transfer_details.js';

export async function ticketTransferCall(client, action, token) {
    const { data, error } = await client.functions.invoke('ticket-transfer', {
        body: {action, token},
        timeout: 20000,
    });
    if (error || !data || (data.code != null && ![200, 202].includes(data.code))) {
        let status = data?.code ?? error?.context?.status;
        try {
            if (error?.context?.json) status = (await error.context.json()).code ?? status;
        } catch { /* Missing response body still has its HTTP status. */ }
        throw Object.assign(new Error('TICKET_TRANSFER_UNAVAILABLE'), {status});
    }
    return data;
}

function downloadPdf(win, base64) {
    if (typeof base64 !== 'string' || !base64.startsWith('JVBERi0')) throw new Error('TICKET_TRANSFER_INVALID_PDF');
    const pdf = Uint8Array.from(win.atob(base64), char => char.charCodeAt(0));
    const url = win.URL.createObjectURL(new win.Blob([pdf], {type: 'application/pdf'}));
    const anchor = node(win.document.body, 'a', '', {href: url, download: `${text('ticketFilename')}.pdf`});
    anchor.click();
    anchor.remove();
    win.setTimeout(() => win.URL.revokeObjectURL(url), 1000);
}

function checkoutLink(work, win, token, value) {
    let href;
    try { href = stripePaymentConnector.validateCheckoutUrl(value); }
    catch { return false; }
    const link = node(work, 'a', text('payCard'), {href, rel: 'noreferrer'});
    link.addEventListener('click', () => {
        try {
            win.sessionStorage.setItem(`festapp:ticket-transfer:${win.location.pathname.replace(/\/$/, '')}`, token);
        } catch { /* The original invitation still works if storage is unavailable. */ }
    });
    return true;
}

function walletLink(work, win, token, origin) {
    if (typeof origin !== 'string') return;
    let base;
    try { base = new URL(origin); }
    catch { return; }
    if (base.origin !== win.location.origin || base.username || base.password ||
        (base.protocol !== 'https:' && !['127.0.0.1', 'localhost'].includes(base.hostname))) return;
    const url = new URL('/wallet', base.origin);
    url.searchParams.set('lang', LocalizationService.currentLocale);
    url.hash = token;
    node(work, 'a', text('wallet'), {href: url.href, target: '_blank', rel: 'noopener noreferrer'});
}

export function mountTicketTransferRecipient(host, client, token, win = globalThis.window) {
    const section = node(host, 'main', '', {class: 'order-overview ticket-transfer-recipient'});
    node(section, 'h1', text('recipientTitle'));
    const status = node(section, 'p', '', {role: 'status'});
    const alert = node(section, 'p', '', {role: 'alert'});
    const work = node(section, 'div');
    if (!/^[a-f0-9]{64}$/.test(token || '')) {
        alert.textContent = text('openEmail');
        return Promise.resolve();
    }

    let pending = false;
    function control(label, action) {
        const button = node(work, 'button', text(label), {type: 'button'});
        button.addEventListener('click', () => { void run(action, button); });
        return button;
    }

    function render(data) {
        const state = transferState(data.status);
        if (!state || !transferMethods([data.method]).length) throw new Error('TICKET_TRANSFER_INVALID_STATUS');
        work.replaceChildren();
        status.textContent = data.status === 'completed' ? text('recipientCompleted') : state;
        const entries = [
            ['event', data.eventTitle], ['ticket', data.ticketLabel],
            ['method', text(data.method)],
        ];
        if (data.method !== 'free') {
            const amount = transferAmount(data.gross, data.currency);
            if (amount === null) throw new Error('TICKET_TRANSFER_INVALID_AMOUNT');
            entries.push(['buyerPays', amount]);
        }
        transferFacts(work, entries.filter(([, value]) => typeof value === 'string' && value));
        if (data.status === 'offered') {
            node(work, 'p', text(data.method === 'free' ? 'acceptFreeHint' : 'acceptPaidHint'));
            return control(data.method === 'free' ? 'acceptFree' : 'acceptPaid', 'accept');
        }
        if (data.status === 'completed') {
            const download = control('download', 'download');
            walletLink(work, win, token, data.walletOrigin);
            return download;
        }
        if (data.status !== 'awaiting_payment') return null;
        node(work, 'p', text('paymentPendingHint'));
        if (data.method === 'bank' && data.bankInstructions?.iban) {
            const payment = data.bankInstructions;
            const creditorReference = payment.creditorReference ||
                (/^RF[A-Z0-9]+$/.test(payment.reference) ? payment.reference : null);
            renderPaymentDetails(node(work, 'section'), {
                amount: data.gross,
                currency_code: data.currency,
                account_number: payment.iban,
                reference_kind: creditorReference ? 'RF' : 'VS',
                reference: creditorReference || payment.variableSymbol || payment.reference,
                payload: payment.payload,
            }, {occasionTitle: data.eventTitle, expanded: true});
        }
        if (data.method === 'stripe') {
            if (!data.checkoutUrl || !checkoutLink(work, win, token, data.checkoutUrl)) {
                control('prepareCheckout', 'accept');
            }
            node(work, 'p', text('cardReturnHint'));
        }
        return control('refresh', 'status');
    }

    async function run(action, button = null) {
        if (pending) return;
        pending = true;
        if (button) button.disabled = true;
        alert.textContent = '';
        status.textContent = text('loading');
        try {
            const data = await ticketTransferCall(client, action, token);
            if (action === 'download') {
                downloadPdf(win, data.pdf);
                status.textContent = text('recipientCompleted');
            } else {
                const next = render(data);
                if (button) (next ?? status).focus();
            }
        } catch (error) {
            status.textContent = '';
            alert.textContent = text([403, 404, 410].includes(error.status) ? 'openEmail' : 'failed');
            if (!button && !work.querySelector('button') && ![403, 404, 410].includes(error.status)) control('refresh', 'status');
        } finally {
            pending = false;
            if (button) button.disabled = false;
        }
    }

    status.tabIndex = -1;
    return run('status');
}
