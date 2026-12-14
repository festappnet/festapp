import {metaBrowserMatching, purchaseConsentSnapshot, PurchaseConsentOrders, samePurchaseDecision} from './meta_purchase_consent.js';
import {collectLinkedMetaMatching} from './form_consent_link.js';
import { DiscountCode } from './discount_code.js';
import {createEmbedConsentSource} from './form_measurement_embed_consent.js';
import { consumeSaleOpeningLocation, renderSaleOpening } from './sale_opening_notifications.js';
import { earlyFormLoad } from '../../startup/early_form_load.js';
import { FormDataLayer } from './form_datalayer.js';
import { publicFormLocation } from '../../utils/public_form_location.js';
import {FormMeasurementSession, hasBrowserSession} from './form_measurement_session.js';
import { FormMeasurementRuntime } from './form_measurement_runtime.js';
import {paymentConnectors} from './payment_connector_registry.js';
import {goPayStorefrontUrl} from './connectors/gopay.js';
import { isEmbed } from '../../services/embed_context.js';
import { EmbedBridge, revealEmbedStep } from '../../services/embed_bridge.js';
import { SupabaseService } from '../../services/supabase_service.js';
import { OrganizationIdentityFooter } from './organization_identity_footer.js';
import { parseOrderLocation, orderOverviewSearch, loadOrderOverview, stopOrderOverview, overviewText } from './order_overview.js';
import { WaitlistCommands, parseWaitlistLocation, waitlistRegistrationPayload } from './waitlist_commands.js';
import { prepareOfferSession, renderWaitlistControls, prefillOfferFields, ticketLabel, renderCustomerWaitlistStatus, appendWaitlistDetails } from './waitlist_form.js';
import { WaitlistStrings as WaitlistStrings } from './waitlist_strings.js';
import { FormModel } from './form_models.js';

import './form_component.css';
import './order_preview.css';
import { Component } from '../base/component.js';
import { CommonStrings } from '../shared/common_strings.js';
import { FormStrings } from './form_strings.js';
import { FormHelper } from './form_helper.js';
import { FormFieldBuilder } from './fields/form_field_builder.js';
import { TicketFieldBuilder } from './fields/ticket_field_builder.js';
import { DbForms } from './db_forms.js';

import { DbOrders } from '../eshop/db_orders.js';
import { RouterService } from '../../services/router_service.js';
import { RightsService } from '../../services/rights_service.js';
import { ColorUtils } from '../../utils/color_utils.js';
import { SeoService } from '../../services/seo_service.js';
// ... (content generated later)
import { ThemeService } from '../../services/theme_service.js';
import { FeatureService } from '../features/feature_service.js';
import { FormAvailabilityService } from './form_availability_service.js';
// Widgets moved to Service
import { CountdownWidget } from './widgets/countdown_widget.js';
// import { NotAvailableWidget } from './widgets/not_available_widget.js';
import { FormRenderer } from './form_renderer.js';
import { FormDataReader } from './form_data_reader.js';
import { productBuyerCapability } from './product_customization.js';
import { FormSession } from './form_session.js';
import { RoomCapacityCheck } from './room_capacity.js';
import { PriceWidget } from './widgets/price_widget.js';
import { CurrencySelectorWidget } from './widgets/currency_selector_widget.js';
import { FormValidator } from './form_validator.js';
import { FormNetwork } from './form_network.js';
import { OrderResult } from './order_result.js';
import { paymentMethodText } from './payment_method_strings.js';
import { BlueprintLayoutAdapter } from '../blueprint/blueprint_layout_adapter.js';
import { CardPaymentController } from './card_payment_controller.js';
import { watchManualFormOpening } from './manual_form_opening.js';

const META_CHECKOUT_MATCHING_TIMEOUT_MS = 1500;

export class FormPage extends Component {
    // Keep internal session static for now if needed across hot-reloads, or instance?
    // Instance is cleaner, but need to be careful with Router callbacks.
    // Let's go fully instance.
    constructor(hostId) {
        super(hostId);
        this.pageHost = this.host;
        this.currentPriceWidget = null;
        this.currentSession = null;
        this.currentLink = null;
        this.onBack = null;
        this._previewModulePromise = null;
    }

    disposeMeasurement() {
        this.measurementSession?.dispose(); this.measurementSession=null;
        this.measurementRefreshPending = null; this.measurementPendingModel = null;
        this.measurementRuntime?.destroy(); this.measurementRuntime = null;
        this.analytics?.dispose();
        this.analytics = null;
    }

    clear() {
        this.disposeMeasurement();
        ThemeService.clearFormTheme();
        this.embedBridge?.destroy();
        this.embedBridge = null;
        window.removeEventListener('festapp-embed-step', this.embedStep);
        this.embedStep = null;
        this.loadGeneration = (this.loadGeneration || 0) + 1;
        this.cleanup();
        this.pageHost?.replaceChildren();
    }

    cleanup({ preserveEditButton = false } = {}) {
        this.stopWatchingOpening?.();
        this.stopWatchingOpening = null;
        this.analytics?.cancelPending();
        CountdownWidget.stop();
        this.identityFooter?.clear();
        if (this.host) {
            stopOrderOverview(this.host);
            this.host.querySelectorAll('.order-overview').forEach(stopOrderOverview);
        }
        if (this.currentPriceWidget) {
            this.currentPriceWidget.destroy();
            this.currentPriceWidget = null;
        }
        this.currentSession = null;
        this._previewModulePromise = null;
        // Also remove legacy widget just in case
        const widget = document.getElementById('floating-price-widget');
        if (widget) widget.remove();

        // Remove FAB if exists
        if (this._fabBtn && !preserveEditButton) {
            this._fabBtn.remove();
            this._fabBtn = null;
        }

        // Explicitly destroy Ticket Fields to remove listeners
        if (this.host) {
             const ticketFields = this.host.querySelectorAll('.ticket-field');
             ticketFields.forEach(field => {
                 if (typeof field.destroy === 'function') {
                     field.destroy();
                 }
             });
        }

        // Base cleanup
        super.clear();
    }
    // Timer removed (handled by widgets)
    // static currentLink = null; // Now instance property
    // static onBack = null; // Callback for back navigation // Now instance property

    async init(link, options = {}) {
        // Reset Ticket Counter to ensure deterministic IDs (0, 1, 2...)
        // This prevents IDs from growing indefinitely and helps debugging.
        TicketFieldBuilder.reset();

        // Prevent re-init if same link (e.g. hash change/back from preview)
        // Hardened Check: If container has content, we assume it's valid.
        // NOTE: this.host is managed by base Component
        if (!options.forceReload && link != null && this.currentLink === link && this.host && this.host.innerHTML.trim() !== '') {
            return;
        }
        // Check for existing instance to prevent duplicates or state leaks
        if (options.onBack) this.onBack = options.onBack;

        this.setOverviewLayout(false);
        const loadGeneration = this.loadGeneration = (this.loadGeneration || 0) + 1;
        this.cleanup(); // Clean previous content
        window.scrollTo(0, 0);

        // Only internal success navigation may retain the live consent owner.
        // Never reuse it for another link or for an ordinary reload/retry.
        const preserveMeasurement = options.preserveMeasurement === true && link != null &&
            publicFormLocation(window.location, {entry: true, link}) &&
            this.currentLink === link && this.measurementSession?.model.link === link &&
            !this.measurementSession.disposed;
        if (preserveMeasurement) {
            // Rebuild the catalog and cart observation from the fresh form.
            this.analytics?.dispose();
            this.analytics = null;
            this.measurementRefreshPending = this.measurementSession.restartContext();
        } else {
            this.disposeMeasurement();
        }
        this.analyticsEntryAllowed = publicFormLocation(window.location, {entry: true});
        this.currentLink = link;
        this.embedBridge?.setInheritStyle(false);
        this.saleOpeningScope ||= consumeSaleOpeningLocation(window.location, window.history);
        if (isEmbed() && !this.embedBridge) {
            this.embedBridge = new EmbedBridge(); this.embedBridge.start();
            this.embedStep = event => this.embedBridge.scrollTo(event.detail.element, {block: event.detail.block});
            window.addEventListener('festapp-embed-step', this.embedStep);
        }

        // Configuration
        this.onBack = this.onBack || (() => window.history.back()); // Default fallback

        // Standard cleanup logic
        // Widgets handle their own timers now (CountdownWidget)
        // FormPage.cleanup(); // Clean up any previous widget instances - Moved above



        // Ensure Host
        if (!this.host) {
             console.error("FormPage: No host element!");
             this.disposeMeasurement();
             return;
        }

        // Keep visible content while an embedded browser waits for the RPC.
        this.pageHost.replaceChildren();
        this.host = document.createElement('div');
        const footer = document.createElement('div'); footer.className = 'organization-identity-slot';
        this.pageHost.append(this.host, footer);
        this.identityFooter = new OrganizationIdentityFooter(footer);
        this.renderLoading();
        document.getElementById("public-seo-summary")?.remove();
        // Containment for fixed children (Embedding Support)
        this.pageHost.style.transform = 'translate(0)';
        this.pageHost.style.display = 'block';
        this.host.style.display = 'block';

        // Hide the main application container to prevent layout shifts
        const app = document.getElementById('app');
        if (app) app.style.display = 'none';

        try {
            // 3. Fetch Data
            const personalParams = new URLSearchParams(window.location.search);
            if (isEmbed() && personalParams.get('admin') === '1') throw new Error('INVALID_CAPABILITY');
            if (window.location.pathname !== '/order' &&
                (['order_id', 'offer_id', 'token', 'waitlist'].some(key => personalParams.has(key)) ||
                 /^#(?:order|waitlist)\?/.test(window.location.hash))) throw new Error('INVALID_CAPABILITY');
            this.waitlistScope = parseWaitlistLocation(window.location);
            this.waitlistCommands ||= new WaitlistCommands();
            const viewScope = parseOrderLocation(window.location);
            if (window.location.pathname === '/order' && !viewScope && !this.waitlistScope) throw new Error('INVALID_CAPABILITY');
            if (viewScope) {
                this.disposeMeasurement();
                this.setOverviewLayout(true);
                this.overviewScope = viewScope;
                this.host.replaceChildren();
                const identityFooter = this.identityFooter;
                this.host._overviewEmbedBridge=this.embedBridge || null;
                const overview = await loadOrderOverview(this.host, this.waitlistCommands, viewScope,
                    this.continuationScope ? () => this.continueOverviewOffer() : null, false, false, value => { if (loadGeneration === this.loadGeneration) identityFooter.render(value); });
                if (loadGeneration !== this.loadGeneration) return;
                this.currentLink = overview?.root?.formLink || link;
                return;
            }
            this.overviewScope = null;
            let formModel;
            if (this.waitlistScope) {
                this.disposeMeasurement();
                let referrer = document.querySelector('meta[name="referrer"]');
                if (!referrer) { referrer = document.createElement('meta'); referrer.name = 'referrer'; document.head.appendChild(referrer); }
                referrer.content = 'no-referrer';
                const bundle = await this.waitlistCommands.read(this.waitlistScope);
                if (loadGeneration !== this.loadGeneration) return;
                this.waitlistBundle = bundle;
                this.identityFooter.render(bundle.form?.organizationIdentity || bundle.organizationIdentity);
                link = bundle.form?.link || bundle.formLink || link;
                this.currentLink = link;
                if (!this.waitlistScope.offerId || !bundle.pendingCount) {
                    if (this.renderWaitlistManagement(bundle)) void this.attachOverview();
                    return;
                }
                formModel = new FormModel(bundle.form);
                formModel.offerBundle = bundle;
            } else {
                const early = earlyFormLoad.consume(link, {win: window, service: SupabaseService,
                    disabled: options.forceReload || Boolean(this.saleOpeningScope)});
                formModel = options.refreshedForm !== undefined
                    ? options.refreshedForm
                    : await early ?? await DbForms.getFormByLink(link);
            }
            if (loadGeneration !== this.loadGeneration) return;

            if (!formModel) {
                this.disposeMeasurement();
                this.renderError(FormStrings.formNotFound);
                return;
            }

            if (!isEmbed() && !this.waitlistScope && !this.saleOpeningScope) {
                const storefront = goPayStorefrontUrl(formModel.payments, window.location);
                if (storefront) {
                    window.location.replace(storefront);
                    return;
                }
            }
            RouterService.canonicalizePublicLink('form', link, formModel.link);
            link = formModel.link || link;
            this.currentLink = link;
            if (this.measurementSession && this.measurementSession.model.link !== link) this.disposeMeasurement();
            this.identityFooter.render(formModel.organizationIdentity);
            // 4. Apply Theme
            this.applyTheme(formModel);

            // 5. Update SEO
            if (!this.waitlistScope) SeoService.updateMetaTags(formModel, window.location.href);


            // Editors need access even when sales are closed or not yet open.
            if (!isEmbed()) RightsService.updateAppData({ formLink: link }).then(() => {
                if (loadGeneration !== this.loadGeneration) return;
                if (RightsService.canSeeReservations()) this.renderEditButton(link);
            });

            // --- Availability Check Logic ---
            // Refactored to Service
            const statusResult = FormAvailabilityService.getStatus(formModel);

            // Check URL params/Rules for preview
            const urlParams = new URLSearchParams(window.location.search);
            const isPreviewParam = !isEmbed() && urlParams.get('preview') === 'true';
            if (isPreviewParam) await RightsService.updateAppData({ formLink: link });
            const canPreview = RightsService.canSeeReservations();
            if (loadGeneration !== this.loadGeneration) return;
            const showPreview = canPreview && isPreviewParam;
            if (showPreview) this.disposeMeasurement();

            if (this.saleOpeningScope) {
                this.disposeMeasurement();
                this.host.replaceChildren();
                renderSaleOpening(this.host, formModel, {scope: this.saleOpeningScope});
                const back = document.createElement('a'); back.href = `/form/${encodeURIComponent(formModel.link || link)}`;
                back.textContent = formModel.title || link; this.host.append(back); return;
            }
            let statusMeasurementStarted = false;
            const handled = FormAvailabilityService.renderStatus(this.host, formModel, statusResult, {
                showPreview,
                onSaleOpening: () => {
                    statusMeasurementStarted = true;
                    this.disposeMeasurement();
                    return this.startMeasurement(formModel, showPreview, 'sale_opening');
                },
                onReload: () => this.init(link, { forceReload: true })
            });

            if (handled) {
                if (!statusMeasurementStarted) this.disposeMeasurement();
                if (!isPreviewParam && !this.waitlistScope && formModel.manuallyClosed) {
                    this.stopWatchingOpening = watchManualFormOpening({
                        read: () => DbForms.getFormByLink(link),
                        onChanged: refreshedForm => {
                            if (loadGeneration === this.loadGeneration) {
                                void this.init(link, { forceReload: true, refreshedForm });
                            }
                        },
                    });
                }
                return;
            }

            // 5. Render Form
            this.renderForm(formModel, showPreview);


        } catch (e) {
            if (loadGeneration !== this.loadGeneration) return;
            this.disposeMeasurement();
            this.identityFooter?.clear();
            // Capability failures must never log request or transport details.
            this.currentLink = null; // A retry must not hit the same-link guard.
            this.renderError(e.message === 'INVALID_CAPABILITY' ? WaitlistStrings.invalid : FormStrings.loadFailed, () => this.init(link));
        }
    }

    setOverviewLayout(enabled) {
        this.pageHost.classList.toggle('order-overview-page', enabled);
        if (!enabled) this.host.classList.remove('order-overview');
        const header = document.getElementById('universal-header');
        const app = document.getElementById('app');
        if (!header || !app) return;
        header.classList.remove('header-hidden');
        // Ordinary forms own their branding. Account navigation is shown only
        // on the catalogue and the order overview.
        if (enabled) this.pageHost.before(header);
        else app.prepend(header);
    }

    async attachOverview() {
        const scope = this.waitlistScope;
        // Admin offer previews already use the authenticated offer bundle.
        // They have no customer capability and must not mint one just to render.
        if (!scope?.token) return;
        const bundle = this.waitlistBundle;
        const tone = bundle?.form ? new FormModel(bundle.form).communicationTone : bundle?.communicationTone;
        const panel = this.host.querySelector(':scope > .customer-waitlist-panel');
        // Only the offer form has its own primary content above the overview.
        const details = panel ? null : appendWaitlistDetails(this.host, tone, bundle?.orderSymbol);
        if (details) details.open = Boolean(bundle?.waitlistSummary?.counts?.admitted);
        let panelState;
        const onData = panel ? data => {
            if (panel.contains(document.activeElement) || panel.querySelector('details[open]')) return;
            const lifecycles = new Map(data.people.map(person => [person.id, person.effectiveLifecycle]));
            const tickets = bundle.tickets.map(person => ({ ...person, lifecycle: lifecycles.get(person.id) ?? person.lifecycle }));
            const offers = data.offers.filter(offer => offer.pendingPlaces > 0);
            const state = JSON.stringify([tickets.map(person => person.lifecycle), offers]);
            if (state === panelState) return;
            panelState = state;
            this.waitlistBundle = { ...bundle, tickets };
            this.renderWaitlistRegistration(panel, this.waitlistBundle, offers, tone);
        } : undefined;
        const section = document.createElement('section');
        section.className = 'order-overview';
        (details || this.host).appendChild(section);
        const load = async () => {
            section.replaceChildren();
            try {
                const url = await this.waitlistCommands.overviewAccess(scope);
                const viewScope = parseOrderLocation(new URL(url));
                if (!section.isConnected) return;
                this.overviewScope = viewScope;
                section._overviewEmbedBridge=this.embedBridge || null;
                await loadOrderOverview(section, this.waitlistCommands, viewScope, null, true, false, undefined, { supplementaryWaitlist: true, onData });
            } catch (failure) {
                if (!section.isConnected) return;
                if (failure?.message === 'OVERVIEW_UNAVAILABLE') {
                    if (!details || bundle?.orderSymbol) section.remove();
                    else details.remove();
                    return;
                }
                const error = document.createElement('p'); error.textContent = overviewText('failed'); error.setAttribute('role', 'alert');
                const retry = document.createElement('button'); retry.type = 'button'; retry.textContent = CommonStrings.refresh; retry.onclick = load;
                section.replaceChildren(error, retry);
            }
        };
        await load();
    }

    async continueOverviewOffer() {
        const scope = this.continuationScope;
        const generation = this.loadGeneration;
        if (!scope) return;
        try {
            const bundle = await this.waitlistCommands.read(scope);
            if (generation !== this.loadGeneration || scope !== this.continuationScope ||
                !bundle.form || !bundle.pendingCount) return;
            this.waitlistScope = scope;
            const model = new FormModel(bundle.form); model.offerBundle = bundle;
            this.renderForm(model, false);
        } catch { /* The overview remains available if the offer ended. */ }
    }

    async refreshOffer(model, definitionChanged = false) {
        const previous = this.currentSession;
        const scope = this.waitlistScope;
        if (!previous || previous.formModel !== model || !scope) return false;
        try {
            const bundle = await this.waitlistCommands.read(scope);
            if (this.currentSession !== previous || this.waitlistScope !== scope) return false;
            if (!bundle.form || !bundle.pendingCount) {
                this.renderWaitlistManagement(bundle);
                return true;
            }
            const updated = new FormModel(bundle.form); updated.offerBundle = bundle;
            updated.offerDraft = { fields: [...previous.state.fields], tickets: previous.state.tickets };
            updated.selectedTicketIds = model.selectedTicketIds.filter(id => bundle.tickets.some(p => p.id === id && !['admitted', 'withdrawn', 'cancelled'].includes(p.lifecycle))).slice(0, bundle.pendingCount);
            this.renderForm(updated, false, {previous, spots: []});
            if (definitionChanged) this.showDefinitionChange();
            return true;
        } catch { /* Keep the editable draft on a network failure. */ }
    }

    showDefinitionChange() {
        const message = document.createElement('p');
        message.setAttribute('role', 'alert');
        message.textContent = FormStrings.definitionChanged;
        this.host.prepend(message);
    }

    async refreshCapacityChoice(model, reason = 'FORM_CAPACITY_EXCEEDED') {
        const current = this.currentSession;
        const link = this.currentLink;
        const definitionChanged = reason === 'FORM_DEFINITION_CHANGED';
        const priceChanged = ['STRIPE_PRICE_CHANGED','DISCOUNT_QUOTE_CHANGED','DISCOUNT_INVALID'].includes(reason);
        const recipientChanged = reason === 'STRIPE_RECIPIENT_CHANGED';
        const reviewRequired = priceChanged || recipientChanged;
        if (reviewRequired) this._paymentReviewPending = true;
        const message = document.createElement('div'); message.setAttribute('role', 'alert');
        const text = document.createElement('p');
        text.textContent = definitionChanged ? FormStrings.definitionChanged : recipientChanged ? paymentMethodText('reason_recipient_changed') : priceChanged ? paymentMethodText('priceChanged') : WaitlistStrings.text(reason);
        const button = document.createElement('button'); button.type = 'button';
        button.textContent = priceChanged ? paymentMethodText('reviewCurrentPrices') : CommonStrings.refresh;
        if (reviewRequired) button.dataset.refreshPayment = 'true';
        button.onclick = async () => {
            button.disabled = true;
            try {
                const latest = await DbForms.getFormByLink(link);
                if (!latest || this.currentSession !== current || this.currentLink !== link) return;
                if (latest.registrationMode === 'waitlist' && !window.confirm(WaitlistStrings.explanation)) return;
                // Keep the reservation capability while reading fresh seat prices.
                latest.secret = model.secret;
                let spots = [], plan = null, blueprintProducts = null;
                // Seats and standing areas both take fresh prices from the plan.
                if (current.state.tickets.some(ticket => ticket.spot || ticket._blueprintArea) && latest.blueprint && latest.registrationMode !== 'waitlist') {
                    const blueprint = await DbForms.getBlueprint(latest.secret, latest.key, latest.blueprint.id || latest.blueprint);
                    plan = new BlueprintLayoutAdapter(blueprint);
                    spots = [...plan.models.values()];
                    blueprintProducts = plan.measurementProducts;
                }
                if (this.currentSession !== current || this.currentLink !== link) return;
                if (FormAvailabilityService.renderStatus(this.host, latest, FormAvailabilityService.getStatus(latest))) return;
                this._pendingPaymentType = this._pendingPaymentMethod = this._pendingPaymentQuote = null;
                this._paymentReviewPending = false;
                this.renderForm(latest, false, { previous: current, spots, plan, blueprintProducts, review: reviewRequired });
                if (definitionChanged) this.showDefinitionChange();
            } catch {
                text.textContent = paymentMethodText('refreshFailed');
            } finally { button.disabled = false; }
        };
        message.append(text, button); this.host.prepend(message);
        if (definitionChanged) await button.onclick();
    }

    renderWaitlistOutcome(outcome, bundle) {
        this.setOverviewLayout(true);
        const model = new FormModel({ ...bundle?.form, data: { ...bundle?.form?.data, communication_tone: bundle?.form?.data?.communication_tone || bundle?.communicationTone } });
        model.registrationMode = 'waitlist';
        model.occasionTitle = bundle?.occasionTitle || model.occasionTitle;
        const link = bundle?.form?.link || bundle?.formLink || this.currentLink;
        OrderResult.render(this.host, true, {
            waitlistOutcome: outcome,
            ticketOrder: { order: { order_symbol: bundle?.orderSymbol } },
        }, model, () => {
            const url = new URL(window.location.href);
            url.hash = '';
            url.pathname = `/form/${encodeURIComponent(link)}`;
            for (const key of ['order_id', 'offer_id', 'token', 'waitlist', 'admin']) url.searchParams.delete(key);
            window.history.replaceState(null, '', url.pathname + url.search);
            this.waitlistScope = null; this.waitlistBundle = null;
            this.currentLink = null; this.init(link);
        });
        if (!link) this.host.querySelector('.btn-back-to-form')?.remove();
    }

    renderWaitlistManagement(bundle) {
        this.setOverviewLayout(true);
        this.waitlistBundle = bundle;
        const tone = bundle.form ? new FormModel(bundle.form).communicationTone : null;
        const terminal = ['declined', 'cancelled', 'expired', 'accepted'].includes(bundle.offerStatus) ? bundle.offerStatus
            : (bundle.tickets?.length && bundle.tickets.every(person => ['withdrawn', 'cancelled'].includes(person.lifecycle)) ? 'withdrawn' : null);
        if (terminal) {
            this.renderWaitlistOutcome(terminal, bundle);
            return false;
        }
        this.host.replaceChildren();
        if (bundle.form) this.applyTheme(new FormModel(bundle.form));
        const panel = document.createElement('div');
        panel.className = 'customer-waitlist-panel order-overview';
        this.host.appendChild(panel);
        const summary = bundle.waitlistSummary;
        const offers = summary?.pendingPlaces > 0 && summary.earliestExpiry
            ? [{ pendingPlaces: summary.pendingPlaces, expiresAt: summary.earliestExpiry }]
            : [];
        this.renderWaitlistRegistration(panel, bundle, offers, tone);
        return true;
    }

    renderWaitlistRegistration(panel, bundle, offers, tone) {
        const people = bundle.tickets.map((person, index) => ({
            ...person,
            name: ticketLabel(person, index, bundle.form, bundle.tickets.length),
        }));
        const eligible = people.filter(person => !['admitted', 'cancelled', 'withdrawn', 'preparing'].includes(person.lifecycle));
        let outcome;
        if (!eligible.length && people.length) {
            if (people.some(person => person.lifecycle === 'preparing')) outcome = 'preparing';
            else outcome = people.some(person => person.lifecycle === 'admitted') ? 'accepted' : 'withdrawn';
        }
        panel.replaceChildren();
        const status = renderCustomerWaitlistStatus(panel, {
            title: bundle.occasionTitle, symbol: bundle.orderSymbol, people, offers, timeZone: bundle.timeZone || undefined, tone, outcome,
        });
        if (!this.waitlistScope.offerId && eligible.length) {
            const button = document.createElement('button');
            button.type = 'button';
            button.className = 'btn waitlist-withdraw';
            button.textContent = WaitlistStrings.text('customerWithdraw', tone);
            if (eligible.length === 1) {
                button.onclick = () => this.resolveWaitlist('withdraw', [eligible[0].id]);
                status.appendChild(button);
            } else {
                const details = document.createElement('details');
                details.className = 'customer-waitlist-withdraw';
                const toggle = document.createElement('summary');
                toggle.textContent = button.textContent;
                const fields = document.createElement('fieldset');
                const legend = document.createElement('legend');
                legend.textContent = WaitlistStrings.text('withdrawSelection', tone);
                fields.appendChild(legend);
                const selected = new Set();
                button.disabled = true;
                for (const person of eligible) {
                    const label = document.createElement('label');
                    const checkbox = document.createElement('input');
                    checkbox.type = 'checkbox';
                    checkbox.onchange = () => {
                        if (checkbox.checked) selected.add(person.id);
                        else selected.delete(person.id);
                        button.disabled = !selected.size;
                    };
                    label.append(checkbox, person.name);
                    fields.appendChild(label);
                }
                button.onclick = () => this.resolveWaitlist('withdraw', [...selected]);
                details.append(toggle, fields, button);
                status.appendChild(details);
            }
        }
    }

    async resolveWaitlist(operation, ticketIds) {
        if (!ticketIds.length) return;
        const { OrderPreview } = await import('./order_preview.js');
        const bundle = this.waitlistBundle;
        const tone = bundle?.form ? new FormModel(bundle.form).communicationTone : null;
        const title = operation === 'withdraw'
            ? WaitlistStrings.text('customerWithdraw', tone)
            : WaitlistStrings.text(ticketIds.length === 1 ? 'declineOne' : 'decline', tone);
        const model = new FormModel({ registrationMode: 'waitlist', fields: [] });
        OrderPreview.show(null, model, { totalPrice: 0, currency: 'CZK' }, async overlay => {
            const button = overlay.querySelector('.btn-submit-order');
            if (button.disabled) return;
            button.disabled = true;
            try {
                await this.waitlistCommands.command(operation, { ...this.waitlistScope, ticketIds });
                RouterService.goBackProgrammatically();
                if (operation === 'withdraw' && bundle.tickets.some(person =>
                    !ticketIds.includes(person.id) && !['cancelled', 'withdrawn'].includes(person.lifecycle))) {
                    await this.init(this.currentLink, { forceReload: true });
                } else {
                    this.renderWaitlistOutcome(operation === 'decline' ? 'declined' : 'withdrawn', bundle);
                }
            } catch (e) {
                button.disabled = false;
                overlay.querySelector('[role="alert"]')?.remove();
                const error = document.createElement('p'); error.setAttribute('role', 'alert');
                error.textContent = WaitlistStrings.text(e.message);
                overlay.querySelector('.order-preview-body').appendChild(error);
            }
        }, null, { fields: [], ticket: [] }, {
            title,
            submitLabel: operation === 'withdraw' ? WaitlistStrings.text('withdrawAction', tone) : title,
            occasionTitle: bundle?.occasionTitle,
            orderSymbol: operation === 'withdraw' ? undefined : bundle?.orderSymbol,
            explanation: WaitlistStrings.text(operation === 'withdraw' ? (ticketIds.length === 1 ? 'withdrawConfirmationOne' : 'withdrawConfirmation') : (ticketIds.length === 1 ? 'declineConfirmationOne' : 'declineConfirmation'), tone),
            people: (bundle?.tickets || []).flatMap((person, index) => ticketIds.includes(person.id) ? [ticketLabel(person, index, bundle.form, bundle.tickets.length)] : []),
        });
    }

    renderEditButton(link) {
        const occasionLink = RightsService.currentLink;
        if (this._fabBtn || !occasionLink || !link) return;

        const btn = document.createElement('button');
        btn.className = 'fab-edit';
        btn.type = 'button';
        btn.setAttribute('aria-label', CommonStrings.edit);
        btn.title = CommonStrings.edit;
        // Material Edit Icon
        btn.innerHTML = '<svg xmlns="http://www.w3.org/2000/svg" height="24" viewBox="0 -960 960 960" width="24" fill="currentColor"><path d="M200-200h57l391-391-57-57-391 391v57Zm-80 80v-170l528-527q12-11 26.5-17t30.5-6q16 0 31 6t26 17l55 56q12 11 17.5 26t5.5 30q0 16-5.5 30.5T817-647L290-120H120Zm635-498-57-57 57 57Zm-58 58L462-200H368v-94l329-329 57 57Z"/></svg>';

        // CSS
        btn.style.position = 'fixed';
        btn.style.bottom = '24px';
        btn.style.right = '24px';
        btn.style.width = '56px';
        btn.style.height = '56px';
        btn.style.borderRadius = '50%';
        btn.style.backgroundColor = 'var(--fab-color, var(--primary-color, #000))';
        btn.style.color = 'var(--fab-text-color, #fff)';
        btn.style.border = 'none';
        btn.style.boxShadow = '0 3px 6px rgba(0,0,0,0.16), 0 3px 6px rgba(0,0,0,0.23)';
        btn.style.cursor = 'pointer';
        btn.style.display = 'flex';
        btn.style.alignItems = 'center';
        btn.style.justifyContent = 'center';
        btn.style.zIndex = '3001'; // Keep editor access above the order result.

        const reservationsPath = `/${encodeURIComponent(occasionLink)}/reservations`;
        btn.onclick = () => {
            const picker = document.querySelector('.blueprint-modal-container');
            if (picker) {
                const blueprintId = picker.dataset.blueprintId;
                const query = blueprintId ? `?${new URLSearchParams({ blueprintId })}` : '';
                return RouterService.navigateToFlutterRoute(`${reservationsPath}/blueprint${query}`);
            }
            return RouterService.navigateToFlutterRoute(
                `${reservationsPath}/forms/${encodeURIComponent(link)}/editor`,
            );
        };

        document.body.appendChild(btn);
        this._fabBtn = btn;
    }

    renderLoading() {
        if (isEmbed()) {
            this.host.innerHTML = '<span class="form-loading-status" role="status"></span>';
            this.host.firstElementChild.textContent = CommonStrings.loading;
            return;
        }
        this.host.innerHTML = '<div class="sp-loader" role="status"></div>';
        this.host.firstElementChild.setAttribute('aria-label', CommonStrings.loading);
    }

    renderError(message, onRetry) {
        this.identityFooter?.clear();
        this.host.innerHTML = '<div class="error-message" role="alert"></div>';
        const error = this.host.firstElementChild;
        error.textContent = message;
        if (onRetry) {
            const retry = document.createElement('button');
            retry.type = 'button';
            retry.textContent = CommonStrings.retry;
            retry.addEventListener('click', onRetry);
            error.appendChild(retry);
        }
    }

    // Delegated to ThemeService
    applyTheme(formModel) {
        this.embedBridge?.setInheritStyle(formModel.embedInheritStyle);
        ThemeService.applyThemeFromModel(formModel);
    }

    activateMeasurement() {
        const measurement = this.measurementSession;
        if (!measurement || measurement.disposed || measurement.state !== 'active' ||
            this.measurementLayerGeneration !== this.loadGeneration || this.analytics?.sink !== measurement) return;
        // A sale opening has no catalog; only its notification lead is measured.
        if (this.measurementPageType === 'sale_opening') this.analytics.page?.(this.measurementPageType);
        else this.analytics.activate(this.currentSession);
    }

    // The blueprint offers seats and standing areas. Reuse the read a hold
    // restore or capacity refresh already made; otherwise read it once.
    measurementBlueprintCatalog(formModel) {
        const session = this.currentSession;
        if (session?.formModel === formModel && Array.isArray(session.blueprintProducts)) return Promise.resolve(session.blueprintProducts);
        const blueprint = typeof formModel.blueprint === 'object' ? formModel.blueprint?.id : formModel.blueprint;
        if (!blueprint) return Promise.resolve([]);
        return DbForms.getBlueprint(formModel.secret, formModel.key, blueprint).then(data => {
            const products = new BlueprintLayoutAdapter(data).measurementProducts;
            if (this.currentSession?.formModel === formModel) this.currentSession.blueprintProducts = products;
            return products;
        });
    }

    createMeasurementLayer(formModel, measurement) {
        return new FormDataLayer({model:formModel, sink:measurement, blueprintCatalog:model => this.measurementBlueprintCatalog(model), legacySignals:true});
    }

    startMeasurement(formModel, showPreview = false, pageType = 'product') {
        if (showPreview) { this.disposeMeasurement(); return null; }
        this.measurementPageType = pageType;
        this.measurementLayerGeneration = this.loadGeneration;
        if (this.measurementSession && (this.measurementSession.disposed || this.measurementSession.model.link !== formModel.link)) this.disposeMeasurement();
        if (!this.analytics && this.measurementSession) {
            const measurement = this.measurementSession;
            const refresh = this.measurementRefreshPending ?? measurement.refresh();
            this.measurementRefreshPending = refresh;
            // A render during the recheck supersedes the model it measures.
            this.measurementPendingModel = formModel;
            // The form can render while the retained grant is rechecked.
            void refresh.then(() => {
                if (this.measurementRefreshPending !== refresh || this.measurementSession !== measurement) return;
                this.measurementRefreshPending = null;
                this.analytics = this.createMeasurementLayer(this.measurementPendingModel ?? formModel, measurement);
                this.measurementPendingModel = null;
                this.activateMeasurement();
            });
            return null;
        }
        if (!this.analytics) {
            const runtime=this.measurementRuntime=new FormMeasurementRuntime({model:formModel,embedded:!!this.embedBridge,
                campaign:()=>this.embedBridge?.measurementCampaign||{}});
            const transport=this.embedBridge||runtime;
            if(this.embedBridge) {
                this.embedBridge.setMeasurementRuntime(runtime);
            }
            let identity=hasBrowserSession(window)?'authenticated':'anonymous';
            const consentSource=this.embedBridge ? createEmbedConsentSource({bridge:this.embedBridge}) : {
                connect:(policy,notify)=>{
                    let disposed=false,cleanup;
                    if(policy?.visitor_role!=='staff') import('./form_measurement_cmp.js').then(({startMeasurementConsent})=>{
                        if(!disposed)cleanup=startMeasurementConsent({model:formModel,setConsent:notify,host:this.host,includePurchaseConsent:true});
                    }).catch(()=>{if(!disposed)notify(null);});
                    return ()=>{disposed=true;cleanup?.();};
                }
            };
            this.purchaseConsentOrders ??= new PurchaseConsentOrders({revoke:async (scope,denial)=>{
                const {error}=await SupabaseService.getClient().rpc('revoke_meta_purchase_consent',{p_token:scope.token,p_order_id:scope.orderId,p_denial:denial});
                return !error;
            }});
            const measurement=this.measurementSession=new FormMeasurementSession({model:formModel,transport,consentSource,
                onConsent:choice=>this.purchaseConsentOrders.observe(choice), entryAllowed:this.analyticsEntryAllowed,policySource:()=>DbForms.getMeasurementPolicy(formModel.link),
                identitySource:{read:()=>identity,subscribe:notify=>{
                    const subscription=SupabaseService.getClient().auth?.onAuthStateChange?.((_event,value)=>{
                        const next=value?.user?.id||'anonymous';
                        if(identity!==next){identity=next;notify();}
                    })?.data?.subscription;
                    return ()=>subscription?.unsubscribe();
                }},onActive:()=>{ if (this.measurementSession === measurement) this.activateMeasurement(); }});
            this.analytics=this.createMeasurementLayer(formModel, measurement);
            measurement.start();
        } else if (this.analytics.model !== formModel) {
            // A capacity, price or offer refresh renders a new model for the
            // same session: rebuild the catalog instead of measuring the old one.
            this.analytics.setModel(formModel, this.currentSession?.formModel === formModel ? this.currentSession : null);
        }
        return this.analytics;
    }

    renderForm(formModel, showPreview, restoredDraft = null) {
        this.setOverviewLayout(false);
        if (showPreview) formModel.demoSimulation = true;
        this.metaPurchaseNotice = !showPreview && !formModel.offerBundle &&
            !formModel.demoSimulation && formModel.registrationMode !== 'waitlist'
            ? { model: formModel, choice: DbForms.getMetaPurchaseConsent(formModel.link).catch(() => null) }
            : null;
        if (formModel.offerBundle) this.waitlistBundle = formModel.offerBundle;
        this.currentPriceWidget?.destroy();
        this.currentPriceWidget = null;
        // Initialize Session
        const previousSession = this.currentSession;
        const session = new FormSession(formModel);
        if (previousSession?.formModel === formModel) {
            session.restorePage(previousSession);
            session.emailSuffixConfirmations = previousSession.emailSuffixConfirmations;
        }
        this.currentSession = session;
        prepareOfferSession(session, formModel);
        if (restoredDraft) {
            window.FestappRuntime?.protectDraft();
            if (Array.isArray(restoredDraft.blueprintProducts)) session.blueprintProducts = restoredDraft.blueprintProducts;
            session.restoreDraft(restoredDraft.previous, restoredDraft.spots, restoredDraft.plan);
        }

        // Subscribe to Validation Changes
        session.addEventListener('validation-changed', (e) => {
            FormValidator.renderErrors(this.host, e.detail);
        });

        // Initialize Widget (it subscribes itself)
        if (formModel.registrationMode !== 'waitlist') this.currentPriceWidget = new PriceWidget(session, this.host);
        FormRenderer.render(this.host, session, formModel, showPreview, {
            onSubmit: (form, model) => {
                window.FestappRuntime?.protectDraft();
                this.analytics?.started?.();
                return this.validateAndSubmit(form, model);
            },
            onInteraction: () => {
                window.FestappRuntime?.protectDraft();
            },
            checkParticipants: step => this.roomCapacity?.check(true, () => !step.hidden) ?? true,
            onInput: (e, form, model) => {
                if (e.type === 'input') FormValidator.handleInputValidation(e, form, session);

                // Optimized State Update
                // If target has no name (e.g. Ticket Add/Remove button dispatch), refresh full structure
                if (!e.target.name) {
                    // Structural change (e.g. Ticket Removed) logic is now handled by internal state methods
                    // session.removeTicket() etc. No need to re-scrape.
                } else {
                    session.handleInput(e, form);
                    this.analytics?.observe(session);
                }
            }
        });

        const roomForm = this.host.querySelector('form');
        this.roomCapacity = !showPreview && roomForm && formModel.relatedFields.some(field =>
            field.subFields?.some(subField => subField.options?.some(option => option.requiresRoomSex)))
            ? new RoomCapacityCheck(roomForm, session, this.waitlistScope) : null;

        this.discountCode = null;
        if (!formModel.demoSimulation && formModel.registrationMode !== 'waitlist' &&
            formModel.occasionFeatures?.some(f => f.code === 'discount_codes' && (f.is_enabled === true || f.isEnabled === true))) {
            this.discountCode = new DiscountCode(session);
            this.discountCode.mount(this.host.querySelector('form'));
        }
        this.startMeasurement(formModel, showPreview);
        this.analytics?.observe(session);
        session.addEventListener('state-changed', () => {
            if (this.currentSession === session) this.analytics?.observe(session);
        });
        if (formModel.registrationMode !== 'waitlist') new CurrencySelectorWidget(session, this.host);
        renderWaitlistControls(this, formModel);
        if (this.waitlistScope) this.attachOverview();




        // Handle Currency Filtering
        session.addEventListener('state-changed', (e) => {
            const { currency, previousCurrency } = e.detail;
            const form = this.host.querySelector('form'); // Live lookup
            if (!form) return;

            // User Request: "deselect all products if you switch the currency"
            // We should aggressive deselect ALL products if the currency actually changed.
            // But state-changed fires on PRICE updates too.
            // We need to know if CURRENCY changed.
            // The event detail only gives current currency.
            // We need to compare with a tracked previous state, or check if the event provides it.
            // Since we don't have 'previousCurrency' in the event detail yet...
            // Wait, we generate the event in FormSession.

            // To be safe and compliant with "switch currency" implied action:
            // This listener hooks into `state-changed`. If we just uncheck everything every time state changes,
            // we kill partial selections during standard input. BAD.

            // WE MUST CHECK IF CURRENCY CHANGED.
            // But `FormSession` emits `state-changed` with { currency, ... }.
            // We can store last seen currency in a local variable in this scope.

        });

        let lastSeenCurrency = session.state.currency;

        session.addEventListener('state-changed', (e) => {
             const { currency } = e.detail;
             const form = this.host.querySelector('form');
             if (!form) return;

             const currencyChanged = lastSeenCurrency !== currency;
             lastSeenCurrency = currency;

             // 1. Sync Standard Fields from Session (Replaces manual unchecking)
             // Iterate all standard inputs and match against session state
             const allInputs = form.querySelectorAll('input, select, textarea');
             allInputs.forEach(input => {
                 if (input.dataset.ticketId) return; // Skip ticket fields (handled by TicketFieldBuilder)
                 if (input.type === 'submit' || input.type === 'button' || input.type === 'hidden') return;
                 if (!input.name) return;

                 let lookupKey = input.name;
                 let isExpiry = false;

                 if (input.name && input.name.endsWith('_expiry')) {
                     lookupKey = input.name.replace('_expiry', '');
                     isExpiry = true;
                 }

                 const val = session.state.fields.get(lookupKey);

                 // Apply Logic (Standard)
                 if (input.type === 'radio') {
                     const shouldCheck = val !== undefined && String(input.value) === String(val);
                     if (input.checked !== shouldCheck) input.checked = shouldCheck;
                 } else if (input.type === 'checkbox') {
                      let isChecked = false;
                      if (val !== undefined) {
                          if (val === true || val === 'true') isChecked = true;
                          else isChecked = String(val).split(' | ').includes(input.value);
                      }
                      if (input.checked !== isChecked) input.checked = isChecked;
                 } else {
                     let expected = val !== undefined ? val : '';

                     // Handle Composite Objects (e.g. ID Document)
                     if (typeof expected === 'object' && expected !== null) {
                         // Check for ID Document structure
                         if (expected.id_document_number !== undefined) {
                             if (isExpiry) {
                                  expected = expected.id_document_expiry_date || '';
                             } else {
                                  expected = expected.id_document_number || '';
                             }
                         }
                     }

                     if (String(input.value) !== String(expected)) {
                         input.value = expected;
                     }
                 }

                 // Update "Clear Selection" Button Visibility
                 // This effectively handles "Reactive UI" for standard fields
                 const container = input.closest('.form-field-container');
                 if (container) {
                     const clearBtn = container.querySelector('.btn-clear-selection');
                     if (clearBtn) {
                         const anyChecked = container.querySelector('input:checked');
                         clearBtn.style.display = anyChecked ? 'inline-block' : 'none';
                     }
                 }
             });

             // 2. Visibility Logic (CSS)
             const allCurrencyElements = form.querySelectorAll('[data-currency]');

             allCurrencyElements.forEach(el => {
                const itemCurrency = el.getAttribute('data-currency');

                // Only toggle container-like elements, not inputs themselves (inputs are data-driven)
                if (el.classList.contains('form-check') || el.classList.contains('dropdown-item') || el.classList.contains('option-card')) {
                     if (itemCurrency && itemCurrency !== currency) {
                         el.style.display = 'none';
                     } else {
                         el.style.display = '';
                     }
                }
             });

             // 3. Trigger Session Cleanup
             // If currency changed, we command session to drop invalid values.
             // This modifies state -> triggers 'state-changed' again -> runs Sync above -> Unchecks inputs.
             if (currencyChanged) {
                 session.resetIncompatibleCurrencyFields(currency);
             }
        });

        // Trigger initial update for the price widget
        setTimeout(() => {
            if (this.currentSession !== session) return;
            const form = this.host.querySelector('form');
            if (form) {
                // Initial syncing
                // Parse the initial form state (e.g. default values) into the session
                if (restoredDraft) {
                    prefillOfferFields(form, session);
                    session.refreshPayload(form, {includeMissingDefaults: true});
                } else session.initialize(form);
                if (formModel.offerBundle) prefillOfferFields(form, session);

                // Initial syncing
                // If the session initialized with a currency (e.g. from logic), ensure filter runs.
                // Disptach current state to trigger filter
                session.setIsReady(true);
                if (restoredDraft?.review && formModel.registrationMode !== 'waitlist') this.validateAndSubmit(form, formModel);
            }
        }, 100);

        // Optimization: Prefetch OrderPreview
        this.prefetchPreview();
    }

    prefetchPreview() {
        if (this._previewModulePromise) return;

        const fetcher = () => {
             if (this._previewModulePromise) return;
             this._previewModulePromise = import('./order_preview.js');
        };

        if (window.requestIdleCallback) {
            window.requestIdleCallback(fetcher);
        } else {
            setTimeout(fetcher, 2000); // 2s delay
        }
    }


    // --- Validation & Submit Logic ---

    // Delegated to FormValidator
    handleInputValidation(e, form) {
         FormValidator.handleInputValidation(e, form, this.currentSession);
    }

    async validateAndSubmit(form, formModel) {
        if (this._paymentReviewPending) {
            this.host.querySelector('[data-refresh-payment]')?.click();
            return;
        }
        if (this.currentSession.state.tickets.length > this.currentSession.maxTickets) {
            const error = document.createElement('p'); error.setAttribute('role', 'alert'); error.textContent = WaitlistStrings.text('FORM_CAPACITY_EXCEEDED'); form.prepend(error); revealEmbedStep(error); return;
        }
        if (formModel.offerBundle && !formModel.selectedTicketIds?.length) {
            const message = document.createElement('p'); message.setAttribute('role', 'alert'); message.textContent = WaitlistStrings.selectPeople; form.prepend(message); revealEmbedStep(message); return;
        }
        const isValid = FormValidator.validateAndShowErrors(form, formModel, this.currentSession);

        if (isValid && (!this.roomCapacity || await this.roomCapacity.check(true))) {
            if (form.isConnected) this.handlePreview(form, formModel);
        }
    }

    calculateTotal(form, formModel) {
        if (this.currentSession) {
            return this.discountCode?.priceData(this.currentSession.state) ?? this.currentSession.state;
        }
        const payload = FormDataReader.getPayload(form, formModel);
        return FormHelper.calculatePrice(payload, formModel);
    }

    // --- DEBUG HELPER ---
    async handlePreview(form, formModel) {
        if (!formModel.pages?.length && !form.reportValidity()) return;

        if (this.discountCode?.code) {
            try { if (!await this.discountCode.apply()) return; }
            catch { this.discountCode.reportInvalid(); return; }
        }
        // Use prefetched module if available, or fetch now
        if (!this._previewModulePromise) {
            this._previewModulePromise = import('./order_preview.js');
        }

        const consentNotice = this.metaPurchaseNotice?.model === formModel ? this.metaPurchaseNotice.choice : null;
        Promise.all([this._previewModulePromise, consentNotice]).then(([{ OrderPreview }, metaConsent]) => {
             try {
                 const priceData = this.calculateTotal(form, formModel);
                 const precalculatedPayload = this.currentSession ? this.currentSession.payload : null;

                 OrderPreview.show(form, formModel, priceData, (overlay, paymentType, paymentMethod, paymentQuote, newsletterConsent) => {
                     // On Confirm
                     this.analytics?.payment(this.currentSession?.payload, paymentMethod, this.currentSession);
                     this._pendingPaymentType = paymentType || null;
                     this._pendingPaymentMethod = paymentMethod;
                     this._pendingPaymentQuote = paymentQuote;
                     const snapshot = this.currentPurchaseConsent(metaConsent);
                     this.submitOrder(form, formModel, overlay || document.body, null,
                         snapshot ? {...snapshot,userAgent:window.navigator.userAgent} : null, newsletterConsent);
                 }, () => {
                     this.analytics?.page?.('product');
                     if (this.identityFooter) this.pageHost.append(this.identityFooter.host);
                 }, precalculatedPayload, {
                     spotProduct: id => this.currentSession?.spotModels.get(String(id))?.productModel,
                     newsletter: !formModel.demoSimulation && formModel.registrationMode !== 'waitlist' && !formModel.offerBundle,
                 });
                 this.analytics?.review(precalculatedPayload, this.currentSession);
                 const previewContent = document.querySelector('#order-preview-overlay .order-preview-content');
                 if (previewContent && this.identityFooter) previewContent.append(this.identityFooter.host);

             } catch (e) {
                 console.error('[FormPage] OrderPreview.show crashed:', e);
             }
        }).catch(err => {
             console.error('[FormPage] Failed to load OrderPreview module', err);
        });
    }

    closePreview() {
        const overlay = document.getElementById('order-preview-overlay');
        if (overlay) {
            overlay.classList.remove('visible');
            setTimeout(() => {
                overlay.remove();
            }, 300);
        }
    }

    currentPurchaseConsent(notice) {
        const measurement = this.measurementSession;
        return !this.measurementRefreshPending && measurement?.hasCurrentPolicy()
            ? purchaseConsentSnapshot(measurement.consent, notice) : null;
    }

    collectMetaCheckoutMatching(formModel,snapshot,isCurrent=this.checkoutMatchingContext(formModel)) {
        const expiresAt=performance.now()+META_CHECKOUT_MATCHING_TIMEOUT_MS;
        let expired=false;
        let timer;
        const deadline=new Promise(resolve=>{
            timer=setTimeout(()=>{
                expired=true;
                resolve({});
            },META_CHECKOUT_MATCHING_TIMEOUT_MS);
        });
        const lookup=async()=>{
            if (!isCurrent()) return {};
            const notice=await DbForms.getMetaPurchaseConsent(formModel.link);
            const eligible=()=>!expired && performance.now()<expiresAt && isCurrent() && notice?.revision===snapshot.revision &&
                samePurchaseDecision(this.currentPurchaseConsent(notice),snapshot);
            if (!eligible()) return {};
            const matching=snapshot.source==='klaro'
                ? metaBrowserMatching(snapshot,window)
                : this.embedBridge
                    ? await this.embedBridge.collectMetaCheckoutMatching(snapshot)
                    : await collectLinkedMetaMatching(window,snapshot);
            return eligible() ? matching || {} : {};
        };
        return Promise.race([lookup().catch(()=>({})),deadline]).finally(()=>clearTimeout(timer));
    }

    checkoutMatchingContext(formModel) {
        const session=this.currentSession;
        const measurement=this.measurementSession;
        const epoch=measurement?.contextEpoch;
        return ()=>session?.formModel===formModel && this.currentSession===session &&
            this.measurementSession===measurement && measurement?.contextEpoch===epoch && measurement?.hasCurrentPolicy();
    }

    submitOrder(form, formModel, unusedContent, retrySubmission = null, metaPurchaseConsent = null, newsletterConsent = null) {
        // 1. Close Preview
        const previewOverlay = document.getElementById('order-preview-overlay');
        let previewHistoryClosed = Promise.resolve();
        if (previewOverlay) {
             previewOverlay.remove();
             previewHistoryClosed = new Promise(resolve => {
                 let fallbackTimer = null;
                 const handlePreviewClosed = () => {
                     window.removeEventListener('popstate', handlePreviewClosed);
                     if (fallbackTimer) clearTimeout(fallbackTimer);
                     resolve();
                 };

                 window.addEventListener('popstate', handlePreviewClosed, { once: true });
                 RouterService.goBackProgrammatically();

                 // A direct invocation can have no preview history entry. Do not
                 // leave submission completion blocked in that defensive case.
                 fallbackTimer = setTimeout(handlePreviewClosed, 1000);
             });
        } else {
             this.closePreview();
        }

        // 2. Show Loader
        const loader = this.showFullScreenLoader();

        // 3. Prepare Data
        const payload = retrySubmission ? JSON.parse(JSON.stringify(retrySubmission.payload)) : {...(this.currentSession ? this.currentSession.payload : FormDataReader.getPayload(form, formModel)), client_capabilities:['cash_reservations','no_payment_deadline','form_pages_v1',productBuyerCapability, 'contribution_v1', 'contribution_settings_v1', 'contribution_currency_settings_v1'], ...(formModel.formRevision ? {form_revision:formModel.formRevision} : {})};

        if (!retrySubmission && newsletterConsent) payload.newsletterConsent = newsletterConsent;
        if (!retrySubmission && metaPurchaseConsent) payload.metaPurchaseConsent = metaPurchaseConsent;

        // Inject payment_type if deposit option was selected
        if (!retrySubmission && this._pendingPaymentType) {
            payload.payment_type = this._pendingPaymentType;
            this._pendingPaymentType = null;
        }

        // 4. Submit via Network
        if(!retrySubmission && this._pendingPaymentMethod){
            // Submit the method the buyer got, including a single one shown without
            // a choice: the server never guesses among several offered methods.
            // Without a quote (free order) no method was offered or selected.
            if(this._pendingPaymentQuote){
                Object.assign(payload, paymentConnectors.get(this._pendingPaymentMethod).quote(payload, this._pendingPaymentQuote));
            }
            this._pendingPaymentMethod=null;this._pendingPaymentQuote=null;
        }
        const retryPayload = JSON.parse(JSON.stringify(payload));
        const pinnedScope = retrySubmission?.waitlistScope ?? this.waitlistScope;
        const pinnedTicketIds = retrySubmission?.ticketIds ?? formModel.selectedTicketIds;
        const acceptanceOrder = retrySubmission?.acceptanceOrder ?? (formModel.offerBundle ? {
            ...payload, ticket: payload.ticket.map(t => ({ ...t, fields: t.fields.map(f => {
                const def = this.currentSession._getTicketSubDef(f._subFieldId);
                return def && def.type !== 'product_type' ? { ...f, [def.id]: f[def.type] } : f;
            }) })),
        } : null);
        // Start observing before any request/reservation await. Withdrawal is
        // sticky for this submission even when a later choice grants again.
        const consentAttempt=retrySubmission?.consentAttempt ?? this.purchaseConsentOrders?.capture(
            payload.metaPurchaseConsent, payload.metaPurchaseConsent ? {
                revision:payload.metaPurchaseConsent.revision,origin:payload.metaPurchaseConsent.websiteOrigin,
            } : null);
        const submittedSession = this.currentSession;
        const measurementOutcome=this.analytics?.captureSubmission(payload);
        const sendsTicketOrder = !formModel.demoSimulation && formModel.registrationMode !== 'waitlist' && !formModel.offerBundle;
        const matchingContext=sendsTicketOrder && !retrySubmission && metaPurchaseConsent
            ? this.checkoutMatchingContext(formModel) : null;
        const matchingRequest=matchingContext ? this.collectMetaCheckoutMatching(formModel,metaPurchaseConsent,matchingContext) : null;
        let submittedCapability;
        const request = Promise.resolve().then(async () => {
            if (retrySubmission) submittedCapability = retrySubmission.capability;
            else {
                await submittedSession?.awaitPendingReservations();
                submittedCapability = submittedSession?.captureReservationCapability();
            }
            const matching = matchingRequest ? await matchingRequest : null;
            if (matching && Object.keys(matching).length && matchingContext() &&
                samePurchaseDecision(this.currentPurchaseConsent({
                    revision:metaPurchaseConsent.revision,origin:metaPurchaseConsent.websiteOrigin,
                }),metaPurchaseConsent)) {
                payload.metaPurchaseConsent = {...payload.metaPurchaseConsent, matching};
            }
            return formModel.demoSimulation
            ? Promise.resolve({ success: true, data: { demoSimulation: true } })
            : formModel.registrationMode === 'waitlist'
            ? this.waitlistCommands.command('register', waitlistRegistrationPayload(this.currentSession))
                .then(data => ({ success: true, data: { ...data, ticketOrder: { order: data.order, analytics:data.analytics } } }))
            : formModel.offerBundle
            // Offer acceptance answers like checkout, so its order-time purchase reaches the dataLayer.
            ? this.waitlistCommands.accept(pinnedScope, pinnedTicketIds, acceptanceOrder, {reusePendingOnly:!!retrySubmission})
                .then(data => ({ success: true, data: data?.ticketOrder ? data : { ...data, ticketOrder: { order: data?.order, analytics: data?.analytics } } }))
            : FormNetwork.submitOrder(payload, {
                reusePendingOnly: !!retrySubmission,
                canSendMetaPurchaseConsent: () => this.purchaseConsentOrders?.canDispatch(consentAttempt),
            });
        });
        const retryOriginal = () => this.submitOrder(form,formModel,document.body,{
            payload:retryPayload, capability:submittedCapability, acceptanceOrder, consentAttempt,
            waitlistScope:pinnedScope, ticketIds:pinnedTicketIds,
        });
        let outcomeReported = false;
        const reportOutcome = (success, data) => {
            if (outcomeReported || formModel.demoSimulation) return;
            outcomeReported = true;
            try {measurementOutcome?.(success,data);} catch { /* Measurement cannot affect checkout. */ }
        };
        request.then(async result => {
             reportOutcome(result.success === true, result.data);
             if (result.success && payload.metaPurchaseConsent) {
                 const url=result.data?.orderOverviewUrl || result.data?.ticketOrder?.orderOverviewUrl || result.data?.ticketOrder?.order?.orderOverviewUrl;
                 try {
                     const scope=parseOrderLocation(new URL(url));
                     this.purchaseConsentOrders?.authorize(consentAttempt,scope);
                 } catch { /* Missing capability cannot authorize withdrawal. */ }
             }
             // history.back() is asynchronous. Rendering the result before the
             // preview popstate arrives lets that stale event close the result.
             await previewHistoryClosed;

             loader.remove();
             document.body.style.overflow = '';

             if (result.success) {
                 this.discountCode?.clear();
                 submittedSession?.completeReservation(submittedCapability);
                 if (formModel.registrationMode === 'waitlist' && result.data.orderOverviewUrl) {
                     try {
                         const link = this.currentLink;
                         const url = new URL(result.data.orderOverviewUrl);
                         const viewScope = parseOrderLocation(url);
                         window.history.replaceState({}, '', `/order${orderOverviewSearch(viewScope)}${isEmbed() ? "&embed=1" : ""}`);
                         RouterService._lastPath = window.location.pathname;
                         this.currentLink = null;
                         await this.init(link);
                     } catch {
                         // Registration is committed even if the supplementary view cannot open.
                         this.overviewScope = null;
                     }
                     this.showFullScreenResult(true, { ...result.data, overviewAvailable: Boolean(this.overviewScope) }, formModel);
                     return;
                 }
                 if (formModel.offerBundle) {
                     const link = this.currentLink;
                     if (this.overviewScope) {
                         this.continuationScope = this.waitlistScope;
                         window.history.replaceState({}, '', `/order${orderOverviewSearch(this.overviewScope)}${isEmbed() ? "&embed=1" : ""}`);
                         RouterService._lastPath = window.location.pathname;
                     }
                     this.currentLink = null;
                     await this.init(link);
                     this.showFullScreenResult(true, { ...result.data, overviewAvailable: Boolean(this.overviewScope), ticketOrder: { order: result.data.order } }, formModel);
                     return;
                 }
                 // Clean up old widgets first
                 this.cleanup({ preserveEditButton: true });

                 // Do not rebuild from the pre-submission capacity snapshot.
                 this.host?.replaceChildren();
                 window.scrollTo(0, 0);
             }

             if (!result.success && result.data?.errorCode === 'FORM_DEFINITION_CHANGED') {
                 await this.refreshCapacityChoice(formModel, 'FORM_DEFINITION_CHANGED');
                 return;
             }
             if (!result.success && ['ROOM_SEX_REQUIRED', 'ROOM_CAPACITY_EXCEEDED', 'ROOM_TOO_MANY_BEDS'].includes(result.data?.errorCode) && this.roomCapacity) {
                 this.roomCapacity.show(result.data.errorCode, true);
                 return;
             }
             if (!result.success && ['FORM_CAPACITY_EXCEEDED', 'PRODUCT_CAPACITY_EXCEEDED', 'STRIPE_PRICE_CHANGED', 'STRIPE_RECIPIENT_CHANGED', 'DISCOUNT_QUOTE_CHANGED', 'DISCOUNT_INVALID'].includes(result.data?.errorCode)) await this.refreshCapacityChoice(formModel, result.data.errorCode);
             this.showFullScreenResult(result.success, result.data, formModel, payload.discount && result.data?.code===503 ? retryOriginal : null);

        }).catch(async e => {
             reportOutcome(false);
             await previewHistoryClosed;

             // Preserve the stable error UI without logging capability-bearing transport errors.
             loader.remove();
             document.body.style.overflow = '';
             const uncertain = payload.discount && (e.data?.code===503 || e.message==='WAITLIST_COMMAND_FAILED');
             if (this.roomCapacity && ['ROOM_SEX_REQUIRED', 'ROOM_CAPACITY_EXCEEDED', 'ROOM_TOO_MANY_BEDS'].includes(e.data?.errorCode)) {
                 this.roomCapacity.show(e.data.errorCode, true);
                 return;
             }
             if (e.data?.errorCode === 'FORM_DEFINITION_CHANGED') {
                 if (!formModel.offerBundle) {
                     await this.refreshCapacityChoice(formModel, 'FORM_DEFINITION_CHANGED');
                     return;
                 }
                 if (await this.refreshOffer(formModel, true)) return;
             }
             if (formModel.offerBundle && !uncertain) await this.refreshOffer(formModel);
             this.showFullScreenResult(false, e.data || { code: 999, errorCode: e.message }, formModel,uncertain ? retryOriginal : null);
        });
    }

    showFullScreenLoader() {
        const loader = document.createElement('div');
        loader.className = 'fullscreen-loader-overlay';
        loader.setAttribute('role', 'status');
        loader.style.cssText = `
            position: fixed;
            top: 0;
            left: 0;
            width: 100%;
            height: 100%;
            background-color: rgba(0, 0, 0, 0.85); /* Dark background */
            backdrop-filter: blur(5px);
            z-index: 3000;
            display: flex;
            justify-content: center;
            align-items: center;
            flex-direction: column;
            font-family: var(--font-family-base, sans-serif);
        `;

        // Spinner
        loader.innerHTML = `
            <div class="spinner" aria-hidden="true"></div>
            <div style="margin-top: 24px; font-weight: 600; font-size: 1.1rem; color: #ffffff;">
                ${CommonStrings.processing || 'Processing...'}
            </div>
        `;

        document.body.appendChild(loader);
        if (!isEmbed()) document.body.style.overflow = 'hidden'; // Ensure scroll locked

        // Ensure Spinner CSS
        if (!document.getElementById('spinner-style')) {
            const style = document.createElement('style');
            style.id = 'spinner-style';
            style.textContent = `
                .spinner {
                    border: 4px solid rgba(255,255,255,0.1); /* Light track for dark bg */
                    border-top: 4px solid var(--primary-color, #3498db);
                    border-radius: 50%;
                    width: 50px;
                    height: 50px;
                    animation: spin 1s linear infinite;
                }
                @keyframes spin {
                    0% { transform: rotate(0deg); }
                    100% { transform: rotate(360deg); }
                }
            `;
            document.head.appendChild(style);
        }

        revealEmbedStep(loader);
        return loader;
    }

    showFullScreenResult(success, resultData, formModel, retryOriginal = null) {
        let retryAfterClose = false;
        // Push State
        RouterService.pushOverlayState('order-result');

        // Create Full Screen Container
        const container = document.createElement('div');
        container.className = 'fullscreen-result-overlay';
        container.style.position = 'fixed';
        container.style.top = '0';
        container.style.left = '0';
        container.style.width = '100%';
        container.style.height = '100%';
        container.style.backgroundColor = 'var(--background-color, #fff)';
        container.style.zIndex = '3000';
        container.style.overflowY = 'auto'; // Scrollable result
        container.style.padding = '20px';
        container.style.boxSizing = 'border-box'; /* Ensure padding doesn't affect width calculations */
        container.style.display = 'flex';
        container.style.flexDirection = 'column';
        container.style.justifyContent = 'safe center'; /* Center short results without clipping tall results */
        container.style.alignItems = 'center'; /* Center Horizontally */

        document.body.appendChild(container);
        if (!isEmbed()) document.body.style.overflow = 'hidden'; // Ensure scroll locked

        const previousFocus = document.activeElement;
        container.addEventListener('keydown', event => {
            if (isEmbed() && event.key === 'Escape') RouterService.goBackProgrammatically();
        });

        let cardPaymentController = null;
        // Cleanup Function
        const cleanup = () => {
            cardPaymentController?.dispose();
            if (this.identityFooter) this.pageHost.append(this.identityFooter.host);
            container.remove();
            previousFocus?.focus({ preventScroll: true });
            revealEmbedStep(previousFocus);
            document.body.style.overflow = ''; // Restore scroll

            if (success) {
                const link = this.currentLink;
                // Fetch current availability without ending the same-tab consent link.
                void this.init(link, {forceReload:true, preserveMeasurement:
                    publicFormLocation(window.location, {entry:true}) && link === formModel.link});
            } else if (retryAfterClose && retryOriginal) queueMicrotask(retryOriginal);
        };

        // Handle Back History
        const popHandler = () => {
            window.removeEventListener('popstate', popHandler);
            cleanup();
        };
        window.addEventListener('popstate', popHandler, { once: true });

        const renderResult = () => {
            const focusedAction = document.activeElement?.dataset?.paymentAction;
            OrderResult.render(container, success, resultData, formModel, () => {
                RouterService.goBackProgrammatically();
            }, cardPaymentController ? {
                onPay: () => cardPaymentController.continue(),
                onRefresh: () => cardPaymentController.refresh(),
            } : retryOriginal ? {onRetry:()=> {retryAfterClose=true;RouterService.goBackProgrammatically();}} : {});
            if (this.identityFooter) {
                this.identityFooter.render(formModel.organizationIdentity);
                container.append(this.identityFooter.host);
            }
            if (focusedAction) container.querySelector(`[data-payment-action="${focusedAction}"]`)?.focus({preventScroll:true});
        };
        if (!isEmbed()) cardPaymentController = CardPaymentController.fromResult(resultData, {onPayment: payment => {
            resultData.payment = payment;
            if(container.isConnected)renderResult();
        }});
        renderResult();
        revealEmbedStep(container);
        if (cardPaymentController && resultData.checkout_url) {
            try { cardPaymentController.openPrepared(resultData.checkout_url); } catch { /* The same order remains resumable. */ }
        }
    }
}
