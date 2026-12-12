import { publishEmbedPrice, revealEmbedStep } from '../../../services/embed_bridge.js';
import { isEmbed } from '../../../services/embed_context.js';
import { ColorUtils } from '../../../utils/color_utils.js';
import { formatPrice } from '../../../utils/formatters.js';
import { LocalizationService } from '../../../services/localization_service.js';
import { formPaymentOptions } from '../form_payment_options.js';
import { FormHelper } from '../form_helper.js';

export class PriceWidget {
    constructor(formSession, container) {
        this.session = formSession;
        this.container = container;
        this.element = null;
        this.isVisible = false;
        
        // Bind for listener
        this._onStateChange = this._onStateChange.bind(this);
        
        // Subscribe
        this.session.addEventListener('state-changed', this._onStateChange);
    }

    _onStateChange(e) {
        const state = e.detail;
        this.render(state);
    }

    render(state = null) {
        const original = state || this.session.currentState;
        const { totalPrice, totalItems, currency, metaSurchargeSums, contribution } = this.session.discountCode?.priceData(original) ?? original;

        // Logic matched from FormPage._renderFloatingPriceWidget
        const formModel = this.session.formModel;
        const isBlueprint = !!formModel.blueprint;

        // Condition:
        // Unified Logic: Show if EITHER price > 0 OR items > 0
        // This supports free products (items > 0, price = 0)
        let shouldHide = false;
        
        if (totalPrice <= 0 && totalItems <= 0) {
            shouldHide = true;
        }

        if (shouldHide) {
             this._removeElement();
             publishEmbedPrice(null);
             this.updateSubmitButton(false);
             return;
        }

        this.updateSubmitButton(true);

        const locale = LocalizationService.currentLocale;
        const formattedPrice = formatPrice(totalPrice, currency, (contribution || this.session.discountCode?.valid || formPaymentOptions(formModel.payments).cardConfigured) ? 2 : 0, locale);
        // Visual-only surcharges are not added to the order total.
        const metaLines = FormHelper.formatMetaSurchargeSumLines(metaSurchargeSums, locale);

        if (!this.element) {
            this.element = document.createElement('div');
            this.element.id = 'floating-price-widget';
            this.element.className = 'floating-price-widget';
            if (formModel.pages?.length) this.element.dataset.paged = '';
            
            // Attach to BODY to break out of any stacking contexts (transforms) in the app
            document.body.appendChild(this.element);

            // Apply Styling
            // We use the CSS variable as the source of truth because ThemeService might have 
            // adjusted it (e.g. for Dark Mode contrast)
            const primaryColor = 'var(--primary-color)';
            
            // Resolve CSS variable if needed
            const resolvedColor = this._resolveColor(primaryColor);
            const textColor = ColorUtils.isLight(resolvedColor) ? 'black' : 'white';

            this.element.style.cssText = `
                position: fixed; /* Always fixed as requested */
                top: 16px;
                right: 16px;
                z-index: 2005; /* Above Blueprint Modal */

                background-color: ${primaryColor};
                color: ${textColor};
                padding: 12px 16px;
                border-radius: 8px;
                box-shadow: 0 4px 6px rgba(0,0,0,0.3);
                display: flex;
                flex-direction: column;
                align-items: flex-end;
                font-family: var(--font-family-base);
                font-weight: 600 !important;
                font-size: 1.1rem;
                animation: fadeIn 0.3s ease-out;
                cursor: pointer;
            `;

            if ((isEmbed() || formModel.pages?.length) && window.ResizeObserver) {
                this._priceResizeObserver = new window.ResizeObserver(() => {
                    if (this._priceResizeFrame) return;
                    // Write layout outside ResizeObserver delivery to avoid a
                    // resize feedback cycle with the iframe's height observer.
                    this._priceResizeFrame = window.requestAnimationFrame(() => {
                        this._priceResizeFrame = null;
                        const height = Math.ceil(this.element?.getBoundingClientRect().height || 0);
                        const style = document.documentElement.style;
                        if (height > 0 && style.getPropertyValue('--embed-price-height') !== `${height}px`) {
                            style.setProperty('--embed-price-height', `${height}px`);
                        }
                    });
                });
                this._priceResizeObserver.observe(this.element);
            }
            

            // Use flexbox on container? No, container has form content.
            // Let's use absolute positioning relative to a sticky wrapper?
            // Actually, simplest 'Floating' behavior in flow:
            // position: sticky; top: 16px; left: 100%; transform: translateX(-100%); ?
            // No.
            
            // Let's try explicit sticky behavior.

            
            // Note: If container has padding, sticky respects it.
            // form-page-container usually has padding.
            
            this.element.onclick = () => {
                const submitBtn = document.querySelector('#dynamic-form button[type="submit"]');
                if (submitBtn) {
                    if (isEmbed()) revealEmbedStep(submitBtn, {block: 'nearest'});
                    else submitBtn.scrollIntoView({ behavior: 'smooth' });
                }
            };
        }

        const metaHtml = metaLines.length > 0
            ? `<div style="font-size: 0.9rem; font-weight: 700; margin-top: 4px;">
                 ${metaLines.map(l => `<div>${l}</div>`).join('')}
               </div>`
            : '';

        this.element.innerHTML = `
            <div class="floating-price-summary">
                <span>${totalItems}×</span>
                <i class="material-icons" aria-hidden="true">local_activity</i>
                <span>${formattedPrice}</span>
            </div>
            ${metaHtml}
        `;
        publishEmbedPrice({count:totalItems,total:formattedPrice,lines:metaLines});
    }

    updateSubmitButton(isEnabled) {
        if (this.session.formModel.pages?.length) return;
        // We need to find the submit button. Ideally the session knows the form, or we search?
        // FormSession doesn't store DOM. We search by ID as 'dynamic-form' is standard.
        // Use container if available to avoid global search
        const context = this.container || document;
        const form = context.querySelector('#dynamic-form') || document.getElementById('dynamic-form');
        
        if (!form) return;
        
        const submitBtn = form.querySelector('button[type="submit"]');
        const hasTicketField = this.session.formModel.visibleFields.some(f => f.type === 'ticket');
        
        if (hasTicketField && submitBtn) {
            if (isEnabled) {
                submitBtn.disabled = false;
                submitBtn.classList.remove('disabled');
                submitBtn.style.opacity = '1';
                submitBtn.style.cursor = 'pointer';
            } else {
                submitBtn.disabled = true;
                submitBtn.classList.add('disabled');
                submitBtn.style.opacity = '0.5';
                submitBtn.style.cursor = 'not-allowed';
            }
        }
    }

    destroy() {
        publishEmbedPrice(null);
        this.session.removeEventListener('state-changed', this._onStateChange);
        this._removeElement();
    }

    _removeElement() {
        if (this._priceResizeFrame) {
            window.cancelAnimationFrame(this._priceResizeFrame);
            this._priceResizeFrame = null;
        }
        if (this._priceResizeObserver) {
            this._priceResizeObserver.disconnect();
            this._priceResizeObserver = null;
            document.documentElement.style.removeProperty('--embed-price-height');
        }
        this.element?.remove();
        this.element = null;
    }

    _resolveColor(colorString) {
        if (!colorString) return null;
        if (colorString.startsWith('var(--')) {
            try {
                const varName = colorString.match(/var\(([^)]+)\)/)[1];
                // We resolve against document.body as ThemeService sets overrides there
                const resolved = getComputedStyle(document.body).getPropertyValue(varName).trim();
                return resolved || colorString; 
            } catch (e) {
                return colorString;
            }
        }
        return colorString;
    }
}
