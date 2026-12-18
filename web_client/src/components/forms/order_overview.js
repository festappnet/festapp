import { renderCustomerWaitlistStatus } from './waitlist_form.js';
import {currentPurchaseDenial} from './meta_purchase_consent.js';
import {createEmbedConsentSource} from './form_measurement_embed_consent.js';
import {isEmbed} from '../../services/embed_context.js';
import {SupabaseService} from '../../services/supabase_service.js';
import {FormMeasurementSession,hasBrowserSession} from './form_measurement_session.js';
import {FormMeasurementRuntime} from './form_measurement_runtime.js';
import {DbForms} from './db_forms.js';
import { CommonStrings } from '../shared/common_strings.js';
import { FormStrings } from './form_strings.js';
import {discountSummaryHtml} from './discount_summary.js';
import {contributionSummaryHtml} from './contribution.js';
import {renderCustomerOrderChanges} from './customer_order_changes.js';
import {isCardPaymentMethod, paymentConnectors} from './payment_connector_registry.js';
import { formatDisplayNumber, formatPrice } from '../../utils/formatters.js';
import { renderCardPaymentStatus, formatCardMoney } from './card_payment_status.js';
import { renderOverviewHeader, renderOverviewProducts, renderOverviewCustomer, renderOverviewAnswers, renderOverviewChanges } from './order_overview_details.js';
import { PublicOrderStrings } from './public_order_strings.js';
import { OrganizationIdentityFooter } from './organization_identity_footer.js';
import {paymentMethodText} from './payment_method_strings.js';
import { renderPaymentDetails } from './payment_details.js';
import { presentPayment } from '../../../../supabase/functions/_shared/paymentPresentation.ts';
import { resolveCommunicationTone } from '../../../../supabase/functions/_shared/communicationTone.ts';
import { LocalizationService } from '../../services/localization_service.js';
export const overviewText = (key, tone) => PublicOrderStrings.text(`OrderOverview.${key}`, tone);
export {parseOrderLocation, orderOverviewSearch} from './customer_order_location.js';
const line = (parent, tag, text) => {
    const node = document.createElement(tag); node.textContent = text; parent.appendChild(node); return node;
};
const date = value => value ? new Date(value).toLocaleString(LocalizationService.currentLocale, { dateStyle: 'medium', timeStyle: 'short' }) : overviewText('unknown');
const money = (value, currency) => value == null ? overviewText('unknown') : formatDisplayNumber(Number(value), LocalizationService.currentLocale, currency ? { style: 'currency', currency: currency.trim() } : {});
function section(host, title, className = '') {
    const element = line(host, 'section', ''); element.className = className;
    line(element, 'h2', title); return element;
}
function fact(list, label, value) {
    const row = line(list, 'div', ''); line(row, 'dt', label); line(row, 'dd', value);
}
function renderOrderState(host, order, includeReference = true, hasTickets = false, onRefresh = null, tone = 'formal') {
    const overviewText = key => PublicOrderStrings.text(`OrderOverview.${key}`, tone);
    const payment = order.payment;
    if (isCardPaymentMethod(payment?.method)) {
        const statusHost = line(host, 'section', '');
        if (includeReference) line(statusHost, 'p', `${overviewText('orderReference')} ${order.symbol}`);
        renderCardPaymentStatus(statusHost, { ...payment, currency: order.currency }, { onRefresh, hasTickets });
        return statusHost;
    }
    const state = order.state === 'storno' ? 'cancelled' : payment?.status || order.state;
    const complete = ['fully_paid', 'free'].includes(state);
    const overdue = payment?.instructionsAvailable && payment.overdue && !complete;
    const cancelled = state === 'cancelled';
    const row = line(host, 'div', '');
    row.className = `overview-state-row overview-state-${complete ? 'complete' : cancelled ? 'cancelled' : overdue ? 'overdue' : 'pending'}`;
    const icon = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    icon.setAttribute('viewBox', '0 0 24 24'); icon.setAttribute('aria-hidden', 'true');
    icon.classList.add('overview-state-icon');
    const shape = document.createElementNS(icon.namespaceURI, 'path');
    shape.setAttribute('d', complete ? 'M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20ZM10 17l-5-5 1.4-1.4L10 14.2l7.6-7.6L19 8Z' : cancelled ? 'M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20ZM7 6l5 5 5-5 1 1-5 5 5 5-1 1-5-5-5 5-1-1 5-5-5-5Z' : overdue ? 'M1 21h22L12 2ZM11 8h2v7h-2Zm0 9h2v2h-2Z' : 'M12 2a10 10 0 1 0 0 20 10 10 0 0 0 0-20ZM11 6h2v6l4 2-1 2-5-3Z');
    shape.setAttribute('fill-rule', 'evenodd'); icon.appendChild(shape); row.appendChild(icon);
    const text = line(row, 'div', '');
    if (includeReference) line(text, 'p', `${overviewText('orderReference')} ${order.symbol}`).className = 'overview-state-reference';
    line(text, 'p', overviewText(state));
    if (payment?.returned > 0) {
        line(text, 'p', `${overviewText('returned')}: ${money(payment.returned ?? 0, order.currency)}`).className = 'overview-refunded';
    }
    const admissions = (order.tickets || []).filter(ticket => ['used', 'unused'].includes(ticket.displayStatus));
    if (hasTickets && order.state !== 'storno' && admissions.length) {
        const used = admissions.filter(ticket => ticket.displayStatus === 'used').length;
        line(text, 'p', `${overviewText('usedTickets')}: ${used} / ${admissions.length}`).className = 'overview-usage';
    }
    if (payment?.instructionsAvailable && payment.dueAt && !complete && !cancelled) {
        line(text, 'p', `${overviewText(overdue ? 'overdue' : 'withinDeadline')} · ${overviewText('dueAt')}: ${date(payment.dueAt)}`).className = 'overview-state-deadline';
    }
    return text;
}
export function renderOrderOverview(host, data, onContinue, offerInPage = false, onDownload = null, onRefresh = null, onPaymentArtwork = null, supplementaryWaitlist = false) {
    const tone = resolveCommunicationTone(data.root.communicationTone);
    host._overviewTone = tone;
    const overviewText = key => PublicOrderStrings.text(`OrderOverview.${key}`, tone);
    host.replaceChildren(); host.classList.add('order-overview');
    const waiting = data.people.some(p => ['waiting', 'offered', 'offer_expired', 'offer_declined', 'offer_cancelled'].includes(p.effectiveLifecycle));
    const activeOffers = data.offers.filter(o => o.pendingPlaces > 0);
    const compactWaitlist = !supplementaryWaitlist && waiting && !data.orders.length;
    const waitlistDetails = supplementaryWaitlist || compactWaitlist;
    let waitlistStatus = null;
    if (compactWaitlist) {
        const people = data.people.map((person, index) => ({
            name: person.label || (data.people.length === 1 ? overviewText('registration') : `${overviewText('registration')} ${index + 1}`),
            lifecycle: person.effectiveLifecycle,
        }));
        waitlistStatus = renderCustomerWaitlistStatus(host, {
            title: data.root.title, symbol: data.root.symbol, people, offers: activeOffers, tone, canOpenOffer: Boolean(onContinue),
        });
        if (onContinue && activeOffers.length) {
            const button = line(waitlistStatus, 'button', overviewText('continue'));
            button.type = 'button';
            button.onclick = onContinue;
        }
    } else if (!supplementaryWaitlist) {
        renderOverviewHeader(host, overviewText('title'), data.root.symbol, data.root.title);
    }

    const organizer = document.createElement('div');
    organizer.className = 'overview-organizer';
    new OrganizationIdentityFooter(organizer).render(data.organizationIdentity, {
        organizerName: data.organizerName,
        showVerificationLabel: true,
    });
    if (!organizer.hidden) host.insertBefore(organizer, waitlistStatus);

    const paymentLinks = new Map();
    if (!waitlistDetails || data.orders.length) {
        const singleOrder = data.orders.length === 1 && (!waiting || waitlistDetails);
        const summary = section(host, singleOrder ? `${overviewText('currentOrderStatus')} ${data.orders[0].symbol}` : overviewText('currentStatus'), 'overview-status');
        if (!waitlistDetails && waiting) {
            line(summary, 'p', overviewText(activeOffers.length ? 'offerReady' : 'waitingExplanation'));
            if (!data.orders.length) line(summary, 'p', overviewText('not_required_yet'));
        }
        for (const order of data.orders) paymentLinks.set(order.id, renderOrderState(summary, order, !singleOrder, data.root.hasTickets, onRefresh, tone));
        if (!waitlistDetails && !waiting && !data.orders.length) line(summary, 'p', overviewText('withdrawn'));
        if (!waitlistDetails) {
            for (const offer of activeOffers) line(summary, 'p', `${overviewText('offeredPlaces')}: ${offer.pendingPlaces} · ${overviewText('validUntil')}: ${date(offer.expiresAt)}`);
            if (onContinue) {
                const button = line(summary, 'button', overviewText('continue'));
                button.type = 'button';
                button.onclick = onContinue;
            } else if (!offerInPage && activeOffers.length) line(summary, 'p', overviewText('offerEmail'));
        }
    }

    line(host, 'p', `${overviewText('updated')}: ${date(data.serverTime)}`).className = 'overview-updated';

    const itemLabel = overviewText(data.root.hasTickets ? 'ticket' : 'registration');
    const renderAdmissions = (card, people, order) => {
        const participants = line(card, 'ul', ''); participants.className = 'overview-people';
        for (const person of people) {
            const row = line(participants, 'li', '');
            const content = line(row, 'div', '');
            const header = line(content, 'div', ''); header.className = 'overview-admission-header';
            const symbol = data.root.hasTickets && person.symbol;
            const index = data.people.indexOf(person) + 1;
            line(header, 'h3', `${itemLabel}${symbol ? ` ${symbol}` : data.people.length > 1 ? ` ${index}` : ''}`);
            const ticket = order?.tickets?.find(ticket => ticket.id === person.id);
            const status = ticket?.displayStatus === 'cancelled' || (data.root.hasTickets && ['used', 'unused'].includes(ticket?.displayStatus)) ? ticket.displayStatus : null;
            const actions = line(header, 'div', ''); actions.className = 'overview-admission-actions';
            if (status) line(actions, 'span', overviewText(status)).className = 'overview-admission-status';
            else if (person.effectiveLifecycle !== 'admitted' && !ticket) line(actions, 'span', overviewText(person.effectiveLifecycle)).className = 'overview-admission-status';
            if (onDownload && data.root.hasTickets && ['paid', 'sent', 'used'].includes(order?.state) && ['used', 'unused'].includes(ticket?.displayStatus)) {
                const download = line(actions, 'button', '');
                download.type = 'button'; download.className = 'overview-ticket-download';
                download.setAttribute('aria-label', `${overviewText('downloadTicket')} · ${symbol || itemLabel}`);
                download.title = overviewText('downloadTicket');
                const icon = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
                icon.setAttribute('viewBox', '0 0 24 24'); icon.setAttribute('aria-hidden', 'true');
                const path = document.createElementNS(icon.namespaceURI, 'path');
                path.setAttribute('d', 'M11 3h2v10l3.5-3.5 1.4 1.4L12 16.8l-5.9-5.9 1.4-1.4L11 13V3ZM5 17v3h14v-3h2v5H3v-5Z');
                icon.appendChild(path); download.appendChild(icon);
                const label = line(download, 'span', 'PDF');
                download.onclick = async () => {
                    download.disabled = true; label.textContent = overviewText('downloadingTicket');
                    download.setAttribute('aria-busy', 'true');
                    content.querySelector('.overview-download-error')?.remove();
                    try { await onDownload(ticket.id, person.symbol || ticket.id); }
                    catch {
                        const error = line(content, 'p', overviewText('downloadFailed'));
                        error.className = 'overview-download-error'; error.setAttribute('role', 'alert');
                    } finally { download.disabled = false; label.textContent = 'PDF'; download.removeAttribute('aria-busy'); }
                };
            }
            if (person.label) line(content, 'p', person.label);
            renderOverviewAnswers(content, person.answers, `ticket:${person.id}`, { inline: !order && (waiting || waitlistDetails) });
            const items = (order?.items || []).filter(item => String(item.ticketId) === String(person.id));
            if (items.length) renderOverviewProducts(content, items, order.currency, order.discount ? (value, currency) => formatPrice(value, currency, 2, LocalizationService.currentLocale) : money, {originalPrices: Boolean(order.discount)});
        }
    };
    const pendingPeople = data.people.filter(person => !data.orders.some(order => String(order.id) === String(person.currentOrderId)));
    if (pendingPeople.length) {
        const isWaitlist = waiting || waitlistDetails;
        const pending = section(host, isWaitlist ? overviewText('submittedDetails') : `${overviewText('orderDetails')} ${data.root.symbol}`, 'order-overview-card');
        if (isWaitlist) renderOverviewCustomer(pending, data.root.answers, `root:${data.root.id}`, { inline: true });
        renderAdmissions(pending, pendingPeople);
    }
    for (const order of data.orders) {
        const card = section(host, `${overviewText('orderDetails')} ${order.symbol}`, 'order-overview-card');
        renderOverviewCustomer(card, order.answers, `order:${order.id}`);
        renderAdmissions(card, data.people.filter(person => String(person.currentOrderId) === String(order.id)), order);
        const contribution = order.contribution;
        let showTotal = !order.discount || contribution?.amount > 0;
        if (order.discount) {
            const historical = order.state === 'storno' || Math.round(Number(order.total) * 100) !== Math.round((Number(order.discount.net) + Number(contribution?.amount ?? 0)) * 100);
            const discountHost = line(card, 'div', '');
            if (historical) line(discountHost, 'p', LocalizationService.tr('DiscountCodes.originalSale'));
            const summary = line(discountHost, 'div', '');
            summary.innerHTML = discountSummaryHtml(order.discount);
            if (historical) showTotal = true;
        }
        if (contribution?.amount > 0) {
            card.insertAdjacentHTML('beforeend', contributionSummaryHtml(
                contribution.title, money(contribution.amount, contribution.currency)));
        }
        if (showTotal) {
            const total = line(card, 'dl', ''); total.className = 'overview-order-total';
            fact(total, overviewText('total'), (!order.discount && isCardPaymentMethod(order.payment?.method) ? formatCardMoney(order.total, order.currency) ?? overviewText('unknown') : money(order.total, order.currency)));
        }
        const payment = order.payment;
        if (!isCardPaymentMethod(payment?.method) && payment) {
            const cancelled = order.state === 'storno' || payment.status === 'cancelled';
            if ((!cancelled && payment.totalOutstanding > 0) || (cancelled && payment.received > 0)
                || payment.returned > 0 || payment.overpaid > 0 || payment.pending > 0) {
                const amounts = line(card, 'dl', ''); amounts.className = 'overview-amounts';
                fact(amounts, overviewText('received'), money(payment.received, order.currency));
                if (payment.net != null) fact(amounts, overviewText('net'), money(payment.net, order.currency));
                if (payment.pending > 0) fact(amounts, overviewText('pendingRefund'), money(payment.pending, order.currency));
                if (!cancelled) fact(amounts, overviewText('totalOutstanding'), money(payment.totalOutstanding, order.currency));
                for (const key of ['returned', 'overpaid']) if (payment[key] > 0) fact(amounts, overviewText(key), money(payment[key], order.currency));
            }
            if (!cancelled && payment.instructionsAvailable) {
                const instructions = line(card, 'dl', ''); instructions.className = 'overview-payment-details';
                let paymentTarget = instructions;
                if (payment.method==='cash') {
                    fact(instructions,paymentMethodText('payOnSite'),money(payment.dueNow,order.currency));
                    line(instructions,'p',payment.instructions?.cashInstructions || paymentMethodText('cashInstructionsDefault'));
                } else if (payment.qrPayment && payment.dueNow > 0) {
                    const paymentHost = line(card, 'div', '');
                    let presentation;
                    try { presentation = presentPayment(payment.qrPayment); } catch { /* Manual bank details remain available if QR data is invalid. */ }
                    renderPaymentDetails(paymentHost, {
                        ...payment.qrPayment,
                        payload: presentation?.qrPayload,
                        reference_kind: payment.referenceKind,
                        reference: presentation?.referenceDisplay || payment.reference,
                    }, {
                        occasionTitle: data.root.title,
                        orderSymbol: order.symbol,
                        loadArtwork: onPaymentArtwork && presentation
                            ? () => onPaymentArtwork(order.id, presentation.qrPayload)
                            : null,
                    });
                    paymentTarget = paymentHost.querySelector('details');
                    paymentHost.querySelector('details').dataset.overviewKey = `payment:${order.id}`;
                } else {
                    fact(instructions, overviewText('dueNow'), money(payment.dueNow, order.currency));
                    fact(instructions, overviewText('account'), payment.publicAccount);
                    fact(instructions, payment.referenceKind, payment.reference);
                }
                if (payment.dueNow > 0 && order.state !== 'storno' && !['fully_paid', 'free', 'cancelled'].includes(payment.status)) {
                    paymentTarget.id = `overview-payment-${order.id}`;
                    const link = line(paymentLinks.get(order.id), 'a', PublicOrderStrings.showPaymentOptions);
                    link.href = `#${paymentTarget.id}`;
                    link.className = 'overview-payment-link';
                    link.onclick = event => {
                        event.preventDefault();
                        if (paymentTarget.tagName === 'DETAILS') paymentTarget.open = true;
                        const focusTarget = paymentTarget.querySelector('summary') || paymentTarget;
                        if (focusTarget === paymentTarget) focusTarget.tabIndex = -1;
                        focusTarget.focus({ preventScroll: true });
                        paymentTarget.scrollIntoView({ block: 'start', behavior: window.matchMedia?.('(prefers-reduced-motion: reduce)').matches ? 'instant' : 'smooth' });
                    };
                }
                fact(instructions, overviewText('dueAt'), payment.dueAt ? date(payment.dueAt) : overviewText('onSite'));
                if (payment.overdue) line(card, 'p', overviewText('overdue'));
            }

        }

    }
    if (waitlistDetails && !data.timeline?.length) return;
    const history = section(host, overviewText('history'), 'overview-history-card');
    const timeline = line(history, 'ol', ''); timeline.className = 'overview-timeline';
    for (const event of data.timeline || []) {
        if (event.kind === 'registration_received') continue;
        const entry = line(timeline, 'li', '');
        line(entry, 'strong', overviewText(event.kind === 'order_sent' && !data.root.hasTickets ? 'confirmation_sent' : event.kind));
        const time = line(entry, 'time', date(event.at)); time.dateTime = event.at;
        if (event.amount != null) line(entry, 'p', money(event.amount, event.currency));
        if (event.paymentMethod === 'cash') line(entry, 'p', overviewText('cashPayment'));
        else if (event.paymentMethod === 'bank') {
            line(entry, 'p', `${overviewText('bankPayment')}${event.recipientAccount ? ` · ${overviewText('recipientAccount')}: ${event.recipientAccount}` : ''}`);
        }
        if (event.previousState && event.previousState !== event.state) line(entry, 'p', `${overviewText(event.previousState)} → ${overviewText(event.state)}`);
        if (event.previousTotal != null) line(entry, 'p', `${overviewText('previousTotal')}: ${money(event.previousTotal, event.currency)} → ${overviewText('newTotal')}: ${money(event.total, event.currency)}`);
        if (event.itemsChanged) renderOverviewChanges(entry, event, itemLabel, data.people, money, data.root.hasTickets);
        if (event.detailsChanged) line(entry, 'p', overviewText('detailsChanged'));
        if (event.symbol && event.symbol !== data.root.symbol) line(entry, 'small', `${overviewText('orderReference')} ${event.symbol}`);
    }
    if (waitlistDetails) return;
    const current = line(timeline, 'li', ''); current.className = 'overview-timeline-current';
    line(current, 'strong', overviewText('currentStatus'));
    if (waiting) line(current, 'p', overviewText(activeOffers.length ? 'offerReady' : 'waitingExplanation'));
    for (const order of data.orders) renderOrderState(current, order, data.orders.length > 1, data.root.hasTickets, null, tone);
    if (!waiting && !data.orders.length) line(current, 'p', overviewText('withdrawn'));
}

export function stopOrderOverview(host) {
    host._purchaseSession?.dispose(); host._purchaseRuntime?.destroy();
    delete host._purchaseSession; delete host._purchaseRuntime; delete host._purchaseScope;
    delete host._purchaseWithdrawal;
    delete host._customerChangeSession;
    delete host._customerChangeScope;
    delete host.dataset.customerEditing;
    host._overviewRefreshCleanup?.();
    host._overviewGeneration = (host._overviewGeneration || 0) + 1;
}

function scheduleOverviewRefresh(host, refresh) {
    const doc = host.ownerDocument, win = doc.defaultView;
    if (!win || !host.isConnected || !host.classList.contains('order-overview')) return;
    let timer;
    const surface = host.closest('.customer-waitlist-details') || host;
    const visible = () => host.isConnected && host.classList.contains('order-overview') && doc.visibilityState === 'visible' && surface.getClientRects().length > 0;
    const run = () => { if (visible()) return refresh(); cleanup(); };
    const changed = () => { win.clearTimeout(timer); if (visible()) void run(); };
    const cleanup = () => { win.clearTimeout(timer); doc.removeEventListener('visibilitychange', changed); };
    host._overviewRefreshCleanup = cleanup;
    doc.addEventListener('visibilitychange', changed);
    if (visible()) timer = win.setTimeout(run, 30000);
}

export async function loadOrderOverview(host, commands, scope, onContinue, offerInPage = false, background = false, options = {}) {
    const { supplementaryWaitlist = false, onData } = options;
    const changeScope = `${scope?.orderId ?? ''}:${scope?.token ?? ''}`;
    if (host._customerChangeScope && host._customerChangeScope !== changeScope) { delete host._customerChangeSession; delete host.dataset.customerEditing; }
    host._customerChangeScope = changeScope;
    host._overviewRefreshCleanup?.();
    const generation = (host._overviewGeneration || 0) + 1; host._overviewGeneration = generation;
    host.classList.add('order-overview');
    if (!background) {
        host._overviewSnapshot = null;
        host.replaceChildren(); host.setAttribute('aria-busy', 'true');
        const loading = line(host, 'div', '');
    loading.className = 'sp-loader';
    loading.setAttribute('role', 'status');
    loading.setAttribute('aria-label', overviewText('loading'));
    }
    let unavailable = false;
    try {
        const data = await commands.overview(scope);
        if (host._overviewGeneration !== generation) return;
        const orderClient = commands.clientFor?.(scope) ?? commands.client;
        onData?.(data);
        updateOverviewPurchases(host, data, scope, orderClient);
        const snapshot = JSON.stringify({ ...data, serverTime: null });
        // Keep expanded details and keyboard focus stable when nothing changed.
        // A focused control may be in use: defer replacing it until the next poll.
        if (snapshot !== host._overviewSnapshot && (!background || (!host.contains(host.ownerDocument.activeElement) && host.dataset.customerEditing !== 'true'))) {
            const opened = new Map([...host.querySelectorAll('details[data-overview-key]')].map(detail => [detail.dataset.overviewKey, detail.open]));
            renderOrderOverview(host, data,
                onContinue && data.offers.some(o => o.pendingPlaces > 0) ? onContinue : null, offerInPage,
                async (ticketId, symbol) => {
                    const encoded = await commands.downloadTicket(scope, ticketId);
                    const bytes = Uint8Array.from(atob(encoded), character => character.charCodeAt(0));
                    const url = URL.createObjectURL(new Blob([bytes], { type: 'application/pdf' }));
                    const link = document.createElement('a'); link.href = url;
                    link.download = `ticket_${String(symbol).replace(/[^a-zA-Z0-9_-]/g, '')}.pdf`;
                    document.body.appendChild(link); link.click(); link.remove();
                    setTimeout(() => URL.revokeObjectURL(url), 1000);
                }, () => loadOrderOverview(host, commands, scope, onContinue, offerInPage, false, options),
                commands.paymentQrArtwork ? (id, payload) => commands.paymentQrArtwork(scope, id, payload) : null, supplementaryWaitlist);
            renderCustomerOrderChanges(host, data, scope, orderClient, () => loadOrderOverview(host, commands, scope, onContinue, offerInPage, false, options));
            if (data.metaPurchaseConsent) {
                const button = host.ownerDocument.createElement('button');
                button.type = 'button';
                button.textContent = FormStrings.metaPurchaseConsentWithdraw;
                const status = host.ownerDocument.createElement('p');
                status.setAttribute('role', 'status');
                button.onclick = async () => {
                    button.disabled = true;
                    if (host._purchaseWithdrawal) host._purchaseWithdrawal.confirmed=true;
                    try {
                        const { data: withdrawn, error } = await orderClient.rpc('revoke_meta_purchase_consent', {
                            p_token: scope.token, p_order_id: scope.orderId,
                        });
                        if (error || withdrawn !== true) throw new Error('WITHDRAWAL_FAILED');
                        status.textContent = FormStrings.metaPurchaseConsentWithdrawn;
                        button.hidden = true;
                    } catch {
                        status.textContent = CommonStrings.error;
                        button.disabled = false;
                    }
                };
                host.append(button, status);
            }
            host.querySelectorAll('details[data-overview-key]').forEach(detail => { if (opened.has(detail.dataset.overviewKey)) detail.open = opened.get(detail.dataset.overviewKey); });
            host._overviewSnapshot = snapshot;
        }
        const timestamp = host.querySelector('.overview-updated');
        if (timestamp && snapshot === host._overviewSnapshot) timestamp.textContent = `${overviewText('updated')}: ${date(data.serverTime)}`;
        return data;
    } catch (error) {
        if (host._overviewGeneration !== generation) return;
        host._purchaseSession?.dispose(); host._purchaseRuntime?.destroy();
        delete host._purchaseSession; delete host._purchaseRuntime; delete host._purchaseScope;
        unavailable = error.message === 'OVERVIEW_UNAVAILABLE';
        host._overviewSnapshot = null;
        host.replaceChildren();
        if (unavailable) {
            line(host, 'h1', overviewText('unavailableTitle'));
            line(host, 'p', overviewText('unavailable', host._overviewTone)).setAttribute('role', 'alert');
            return;
        }
        line(host, 'p', overviewText('failed', host._overviewTone)).setAttribute('role', 'alert');
        const retry = line(host, 'button', LocalizationService.tr('Common.retry')); retry.type = 'button';
        retry.onclick = () => loadOrderOverview(host, commands, scope, onContinue, offerInPage, false, options);
    } finally {
        if (host._overviewGeneration === generation) {
            host.removeAttribute('aria-busy');
            if (!unavailable) scheduleOverviewRefresh(host, () => loadOrderOverview(host, commands, scope, onContinue, offerInPage, true, options));
        }
    }
}

// Only a current saved denial is a candidate. The server matches the captured
// site and source; only comparable CMP dates can prove an older refusal.
export function withdrawOverviewPurchaseConsent(host, choice) {
    const state=host._purchaseWithdrawal;
    if(!state)return;
    const denial=currentPurchaseDenial(choice);
    if(denial) {
        const key=JSON.stringify(denial);
        if(key!==state.checked && key!==state.pending?.key)state.pending={key,denial};
    }
    const pending=state.pending;
    if(!state.active || state.inflight || !state.revoke || !pending)return;
    state.inflight=true;
    Promise.resolve().then(()=>state.revoke(pending.denial)).then(withdrawn=>{
        state.checked=pending.key;
        if(state.pending===pending)state.pending=null;
        if(withdrawn)state.confirmed=true;
    }).catch(()=>{ /* Retry the same saved denial on the next overview poll. */ })
      .finally(()=>{state.inflight=false;});
}

// Only successful capability responses reach this adapter. The existing session
// rechecks current visitor policy and CMP consent; no direct dataLayer writes.
function updateOverviewPurchases(host, data, scope, client) {
    const withdrawalScope=JSON.stringify([scope.orderId,scope.token]);
    if(host._purchaseWithdrawal?.scope!==withdrawalScope)host._purchaseWithdrawal={scope:withdrawalScope};
    const withdrawal=host._purchaseWithdrawal;
    withdrawal.active=data.metaPurchaseConsent===true;
    withdrawal.revoke=client ? async denial=>{
        const {data: withdrawn, error}=await client.rpc('revoke_meta_purchase_consent', {
            p_token:scope.token,p_order_id:scope.orderId,p_denial:denial,
        });
        if(error)throw error;
        return withdrawn===true;
    } : null;
    const link=data.measurementFormLink;
    if(typeof link!=='string' || !/^[a-zA-Z0-9_-]+$/.test(link))return;
    const key=JSON.stringify([scope.orderId,scope.token,link]);
    if(host._purchaseScope!==key) {
        host._purchaseSession?.dispose(); host._purchaseRuntime?.destroy();
        const model={link,data:{},visibleFields:[]};
        const win=host.ownerDocument.defaultView;
        let framed=true;
        try {framed=win.self!==win.top;} catch { /* Restricted frames stay embedded. */ }
        const embedded=framed || isEmbed(win.location);
        const bridge=embedded ? host._overviewEmbedBridge : null;
        const runtime=host._purchaseRuntime=new FormMeasurementRuntime({win,model,embedded,campaign:()=>bridge?.measurementCampaign||{}});
        bridge?.setMeasurementRuntime(runtime);
        const transport=bridge || runtime;
        const publish=()=>{
            const session=host._purchaseSession;
            if(!session)return;
            for (const order of host._purchaseOrders||[]) {
                const send=session.captureConversion();
                if (order.analytics) send(order.analytics);
                if (order.metaAnalytics) send(order.metaAnalytics);
            }
        };
        let identity=hasBrowserSession(win)?'authenticated':'anonymous';
        host._purchaseSession=new FormMeasurementSession({win,model,transport,
            identitySource:{
                read:()=>identity,
                subscribe:notify=>{
                    const subscription=SupabaseService.getClient().auth?.onAuthStateChange?.((_event,value)=>{
                        const next=value?.user?.id||'anonymous';
                        if(identity!==next){identity=next;notify();}
                    })?.data?.subscription;
                    return ()=>subscription?.unsubscribe();
                }
            },
            authorizedOrderScope:{...scope},policySource:()=>DbForms.getMeasurementPolicy(link),
            consentSource:bridge ? createEmbedConsentSource({bridge}) : {connect:(_policy,notify)=>{
                // An unavailable host bridge must not open a standalone CMP.
                if (embedded) {notify(null);return ()=>{};}
                let disposed=false,cleanup;
                import('./form_measurement_cmp.js').then(({startMeasurementConsent})=>{
                    if(!disposed)cleanup=startMeasurementConsent({model,setConsent:notify,host,includePurchaseConsent:true});
                }).catch(()=>{if(!disposed)notify(null);});
                return ()=>{disposed=true;cleanup?.();};
            }},onConsent:choice=>withdrawOverviewPurchaseConsent(host,choice),
            allowMetaPurchase:()=>!withdrawal.confirmed && !withdrawal.pending && !withdrawal.inflight,onActive:publish});
        host._purchasePublish=publish; host._purchaseScope=key;
        host._purchaseSession.start();
    }
    host._purchaseOrders=data.orders;
    // Retry a failed withdrawal on the next poll while the server still reports consent.
    withdrawOverviewPurchaseConsent(host);
    if(host._purchaseSession?.state==='active')host._purchasePublish();
}
