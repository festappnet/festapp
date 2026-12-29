import { productBuyerText } from './product_customization.js';
import { LocalizationService } from '../../services/localization_service.js';
import {isCardPaymentMethod, paymentConnectors} from './payment_connector_registry.js';
import { FormStrings } from './form_strings.js';
import { FeatureService } from '../features/feature_service.js';
import { overviewText } from './order_overview.js';
import { WaitlistStrings } from './waitlist_strings.js';
import { CommonStrings } from '../shared/common_strings.js';
import { observeOrderDelivery } from './order_delivery_status.js';
import { OrdersStrings } from '../eshop/orders_strings.js';
import { PublicOrderStrings } from './public_order_strings.js';
import { renderPaymentDetails } from './payment_details.js';
import { renderCardPaymentStatus } from './card_payment_status.js';
import { paymentMethodText } from './payment_method_strings.js';
import { orderIcon } from './order_icons.js';

export class OrderResult {
    static render(container, success, resultData, formModel, onClose, paymentActions = {}) {
        container._orderDeliveryObserver?.stop();
        if (formModel.demoSimulation) resultData = {};
        if (success && isCardPaymentMethod(resultData?.payment?.method)) {
            container.replaceChildren();
            const statusHost = document.createElement('section');
            const symbol = document.createElement('p');
            symbol.textContent = resultData?.ticketOrder?.order?.order_symbol || '';
            container.append(symbol, statusHost);
            const handoff = resultData.payment_access?.kind === 'handoff';
            // Embedded receipt never consumes or upgrades the one-use capability.
            renderCardPaymentStatus(statusHost, resultData.payment, { ...(handoff ? {} : paymentActions), hasTickets: FeatureService.usesTicketTerminology(formModel.occasionFeatures) });
            if (handoff) {
                const access = resultData.payment_access;
                try {
                    const url = new URL(access.url);
                    if (typeof access.token === 'string' && /^[a-f0-9]{64}$/.test(access.token) && url.protocol === 'https:' &&
                        url.origin === window.location.origin && !url.username && !url.password &&
                        !url.search && url.pathname.endsWith(paymentConnectors.get(resultData.payment.method).payPath) && url.hash === `#handoff=${access.token}`) {
                        const link = document.createElement('a');
                        link.href = url.toString();
                        link.target = '_blank';
                        link.rel = 'noopener noreferrer';
                        link.className = 'btn btn-primary card-payment-handoff';
                        link.textContent = paymentMethodText('continueInNewTab');
                        container.append(link);
                    }
                } catch { /* An invalid handoff never becomes a payment action. */ }
            }
            const close = document.createElement('button');
            close.type = 'button';
            close.className = 'btn btn-outline-secondary card-payment-close';
            close.textContent = resultData.overviewAvailable ? overviewText('title') : PublicOrderStrings.backToForm;
            close.onclick = () => { container._orderDeliveryObserver?.stop(); onClose?.(); };
            container.append(close);
            // This receipt observes the order confirmation, not ticket delivery.
            // Card delivery state comes from the canonical payment projection.
            return;
        }
        // Prepare Data
        const isWaitlist = formModel.registrationMode === 'waitlist';
        const tone = formModel.communicationTone; 
        const hasTickets = FeatureService.usesTicketTerminology(formModel.occasionFeatures);
        
        let title = PublicOrderStrings.orderFailed;
        let subtitle;
        let icon = success ? 'check_circle' : 'error';
        let colorClass = success ? 'success-color' : 'error-color';

        if (success && formModel.demoSimulation) {
            title = FormStrings.demoComplete;
            subtitle = FormStrings.demoResult;
        } else if (success) {
            title = isWaitlist ? WaitlistStrings.text('registered', tone) : PublicOrderStrings.successTitle(tone, hasTickets);
            const email = resultData?.ticketOrder?.order?.data?.email;
            subtitle = isWaitlist ? `${WaitlistStrings.text('waitingStatus', tone)} ${WaitlistStrings.text('resultNextStep', tone)}` : PublicOrderStrings.confirmationInfo(tone, Boolean(resultData?.payment_qr), typeof email === 'string' ? email.trim() : '');
        } else if (resultData?.code === 429 && resultData.errorCode === 'ABUSE_LIMIT_EXCEEDED') {
            title = PublicOrderStrings.text(hasTickets && !isWaitlist ? 'PublicOrder.capacityOrderTitle' : 'PublicOrder.capacityRegistrationTitle', tone);
            const reason = resultData.limitReason === 'email_recipient' ? 'emailRecipientLimit'
                : resultData.limitReason === 'email_service' ? 'emailServiceLimit' : 'serviceLimit';
            subtitle = PublicOrderStrings.text(`PublicOrder.${reason}`, tone);
            const retry = resultData.retryAfterSeconds;
            if (Number.isSafeInteger(retry) && retry > 0 && retry <= 604800) {
                const when = new Intl.RelativeTimeFormat(LocalizationService.currentLocale || 'en', {numeric:'always'})
                    .format(Math.max(1, Math.ceil(retry / 60)), 'minute');
                subtitle += ' ' + PublicOrderStrings.text('PublicOrder.capacityRetry', tone).replace('{when}', when);
            } else subtitle += ' ' + PublicOrderStrings.text('PublicOrder.capacityRetryLater', tone);
            icon = 'info';
            colorClass = 'error-color';
        } else if (resultData?.errorCode === 'CONTRIBUTION_REQUIRED') {
            subtitle = FormStrings.contributionRequired;
        } else if (resultData?.errorCode === 'CONTRIBUTION_NOT_OFFERED') {
            subtitle = FormStrings.contributionRestricted;
        } else if (resultData?.errorCode === 'CONTRIBUTION_WHOLE_CZK') {
            subtitle = FormStrings.contributionWholeCzk;
        } else if (resultData?.errorCode === 'INVALID_CONTRIBUTION') {
            subtitle = FormStrings.contributionInvalid;
        } else if (resultData?.errorCode === 'ORDER_OUTCOME_UNKNOWN') {
            title = PublicOrderStrings.text('PublicOrder.outcomeUnknownTitle', tone);
            subtitle = PublicOrderStrings.text('PublicOrder.outcomeUnknownHint', tone);
            icon = 'info';
            colorClass = 'error-color';
        } else if (resultData?.errorCode === 'PRODUCT_BUYER_FIELDS_CLIENT_UPDATE_REQUIRED') {
            subtitle = productBuyerText('clientUpdate');
        } else if (resultData?.errorCode === 'PRODUCT_BUYER_ANSWER_REQUIRED') {
            subtitle = productBuyerText('answerRequired');
        } else if (['PRODUCT_BUYER_ANSWER_INVALID', 'PRODUCT_BUYER_CUSTOMIZATION_INVALID',
            'PRODUCT_QUANTITY_INVALID', 'ORDER_PRODUCT_QUANTITY_LIMIT'].includes(resultData?.errorCode)) {
            subtitle = productBuyerText('answerInvalid');
        } else if (resultData?.errorCode === 'STRIPE_RECIPIENT_CHANGED') {
            title=paymentMethodText('reason_recipient_changed');subtitle=CommonStrings.refresh;icon='error';colorClass='error-color';
        } else if (['ORDER_RECOVERY_REQUIRED','PAYMENT_RECOVERY_REQUIRED','PAYMENT_RECOVERY_PRINCIPAL_CHANGED'].includes(resultData?.errorCode)) {
            title=LocalizationService.tr('DiscountCodes.recoveryUnavailable');subtitle='';icon='error';colorClass='error-color';
        } else if (['DISCOUNT_QUOTE_CHANGED','DISCOUNT_INVALID'].includes(resultData?.errorCode)) {
            title=LocalizationService.tr('DiscountCodes.changed');subtitle=LocalizationService.tr('DiscountCodes.invalid');icon='error';colorClass='error-color';
        } else if (resultData?.errorCode === 'STRIPE_PRICE_CHANGED') {
            title=paymentMethodText('priceChanged');subtitle=paymentMethodText('reviewPrices');icon='error';colorClass='error-color';
        } else if (resultData && resultData.code === 1017) { // Product Unavailable
            const prodTitle = (resultData.product && resultData.product.title) || "";
            title = PublicOrderStrings.productUnavailable(prodTitle);
            subtitle = PublicOrderStrings.chooseDifferentVariant(tone);
            icon = 'error';
            colorClass = 'error-color';
        } else {
            // Generic Error
            const code = (resultData && resultData.code) || 0;
            title = PublicOrderStrings.orderFailed;
            subtitle = ['reservation_state_unknown', 'reservation_expired', 'reservation_changed', 'CHECKOUT_CONTEXT_EXPIRED'].includes(resultData?.errorCode)
                ? PublicOrderStrings.text(`PublicOrder.${resultData.errorCode}`, tone)
                : resultData?.errorCode ? WaitlistStrings.text(resultData.errorCode, tone) : PublicOrderStrings.orderError(code);
            icon = 'error';
            colorClass = 'error-color';
        }

        if (success && isWaitlist && ['declined', 'withdrawn', 'cancelled', 'expired', 'accepted'].includes(resultData?.waitlistOutcome)) {
            title = WaitlistStrings.text(`${resultData.waitlistOutcome}Title`, tone);
            subtitle = WaitlistStrings.text(`${resultData.waitlistOutcome}Explanation`, tone);
            if (resultData.waitlistOutcome === 'expired' || resultData.waitlistOutcome === 'cancelled') icon = 'info';
        }

        // Render HTML
        container.innerHTML = `
            <div class="result-container">
                <div class="result-icon-wrapper ${colorClass}">
                    <span class="result-icon" aria-hidden="true">${orderIcon(icon)}</span>
                </div>
                <p class="result-occasion-title"></p>
                <h2 class="result-title ${colorClass}"></h2>
                <p class="result-subtitle" aria-live="polite"></p>
                <p class="result-order-symbol"></p>
                <div class="result-payment-details"></div>
                
                <div class="result-actions">
                    <button class="btn btn-outline-secondary btn-back-to-form">
                        ${success && resultData?.overviewAvailable ? overviewText('title') : PublicOrderStrings.backToForm}
                    </button>
                </div>
            </div>
            <style>
                .result-container {
                    display: flex;
                    flex-direction: column;
                    align-items: center;
                    justify-content: center;
                    padding: 20px 16px;
                    text-align: center;
                    animation: fadeIn 0.5s ease-out;
                    width: 100%;
                    max-width: 600px;
                    margin: 0 auto; /* Center in parent if block */
                    box-sizing: border-box;
                    font-family: var(--font-family-base, inherit);
                }
                .result-icon-wrapper {
                    width: 52px;
                    height: 52px;
                    border-radius: 50%;
                    display: flex;
                    align-items: center;
                    justify-content: center;
                    margin-bottom: 12px;
                    animation: scaleIn 0.5s cubic-bezier(0.175, 0.885, 0.32, 1.275);
                }
                .success-color {
                    color: var(--dark-green, #2e7d32); /* ThemeConfig.darkGreen */
                }
                .result-icon-wrapper.success-color {
                    background-color: var(--dark-green, #2e7d32);
                    color: white;
                }
                .error-color {
                    color: var(--red-color, #d32f2f);
                }
                .result-icon-wrapper.error-color {
                    background-color: var(--red-color, #d32f2f);
                    color: white;
                }
                .result-icon {
                    display: block;
                    width: 30px;
                    height: 30px;
                }
                .result-title {
                    font-size: 1.4rem;
                    font-weight: bold;
                    margin-bottom: 20px;
                }
                .result-subtitle {
                    font-size: 1rem;
                    color: var(--text-color);
                    margin-bottom: 18px;
                    max-width: 400px;
                    line-height: 1.5;
                    overflow-wrap: anywhere;
                }
                .result-actions button {
                    /* Match Flutter OutlinedButton style roughly */
                    border: 1px solid var(--divider-color, #ccc);
                    background: transparent;
                    color: var(--primary-color);
                    padding: 12px 32px;
                    border-radius: 8px;
                    font-weight: bold;
                    text-transform: uppercase;
                    cursor: pointer;
                    transition: all 0.2s;
                }
                .result-actions button:hover {
                    background-color: rgba(0,0,0,0.05);
                }
                
                @keyframes scaleIn {
                    from { transform: scale(0); opacity: 0; }
                    to { transform: scale(1); opacity: 1; }
                }
            </style>
        `;

        container.querySelector('.result-occasion-title').textContent = formModel.occasionTitle || '';
        container.querySelector('.result-title').textContent = title;
        container.querySelector('.result-subtitle').textContent = subtitle + (success && resultData?.conversion === 'split' ? ` ${WaitlistStrings.remaining}: ${resultData.waitlistSummary?.pendingPlaces ?? 0}.` : '');
        const orderSymbol = success ? resultData?.ticketOrder?.order?.order_symbol : null;
        if (typeof orderSymbol === 'string') {
            container.querySelector('.result-order-symbol').textContent = `${isWaitlist ? WaitlistStrings.text('registrationSymbol') : OrdersStrings.gridOrderSymbol}: ${orderSymbol}`;
        }

        const paymentQr = success && !isWaitlist ? resultData?.payment_qr : null;
        const paymentHost = container.querySelector('.result-payment-details');
        const cashInfo = resultData?.ticketOrder?.order?.payment_info;
        if (success && cashInfo?.payment_method === 'cash' && Number(cashInfo.amount)>0) {
            container.querySelector('.result-title').textContent = paymentMethodText('reservationConfirmed');
            const label=document.createElement('p');label.textContent=paymentMethodText('payOnSite')+': '+cashInfo.amount+' '+cashInfo.currency_code;
            const instructions=document.createElement('p');instructions.textContent=cashInfo.data?.payment_policy?.cashInstructions || paymentMethodText('cashInstructionsDefault');
            paymentHost?.append(label,instructions);
        }
        if (paymentHost && paymentQr) {
            renderPaymentDetails(paymentHost, paymentQr, { occasionTitle: formModel.occasionId?.title || formModel.title, orderSymbol });
        }

        if (success && resultData?.delivery_receipt) {
            const wrapper = container.querySelector('.result-icon-wrapper');
            const heading = container.querySelector('.result-title');
            const description = container.querySelector('.result-subtitle');
            container._orderDeliveryObserver = observeOrderDelivery(resultData.delivery_receipt, state => {
                if (!container.isConnected) { container._orderDeliveryObserver?.stop(); return; }
                const confirmed = ['accepted', 'delivered'].includes(state);
                wrapper.classList.toggle('success-color', confirmed);
                heading.classList.toggle('success-color', confirmed);
                wrapper.querySelector('.result-icon').innerHTML = orderIcon(confirmed ? 'check_circle' : 'info');
                if (state === 'deferred') {
                    description.textContent = PublicOrderStrings.text('PublicOrder.confirmationDeferred', tone);
                } else if (isWaitlist) {
                    description.textContent = confirmed ? subtitle : PublicOrderStrings.text('PublicOrder.confirmationUnverified', tone);
                } else {
                    const email = resultData?.ticketOrder?.order?.data?.email;
                    description.textContent = PublicOrderStrings.confirmationInfo(tone, Boolean(resultData?.payment_qr), typeof email === 'string' ? email.trim() : '', state);
                }
            }, {alive: () => container.isConnected});
        }

        if (!success && paymentActions.onRetry) {
            const retry = document.createElement('button'); retry.type='button'; retry.className='btn btn-primary';
            retry.textContent=LocalizationService.tr('DiscountCodes.retry');
            retry.onclick=()=> {retry.disabled=true;paymentActions.onRetry();};
            container.querySelector('.result-actions')?.prepend(retry);
        }
        // Attach Event
        const backBtn = container.querySelector('.btn-back-to-form');
        if (backBtn) {
            backBtn.onclick = () => {
                container._orderDeliveryObserver?.stop();
                if (onClose) onClose();
            };
        }
    }
}
