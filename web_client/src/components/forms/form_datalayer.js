import {randomUuid} from '../../utils/random_uuid.js';
import {analyticsPayload, currencies} from './form_measurement_contract.js';
import {FormHelper} from './form_helper.js';
import {isValidEmail} from '../../logic/email_address.js';
import {normalizeE164Phone} from '../../utils/phone_formatter.js';
import {isCardPaymentMethod} from './payment_connector_registry.js';

const productIdentity = value => /^[1-9]\d{0,15}$/.test(String(value));
// Public catalog labels only: the product type and the occasion it belongs to.
const catalogItem = (product, currency, item_category, item_brand) => ({item_id: `product_${product.id}`, item_name: product.title,
    price: Number(product.price), quantity: 1, currency, item_category, item_brand});
// view_item offers only what a visitor can buy now.
const purchasable = product => product?.isAvailable !== false && product?.is_dynamically_available !== false &&
    product?.is_available_dynamic_capacity !== false && product?.is_hidden !== true;
const blueprintOf = model => typeof model?.blueprint === 'object' ? model.blueprint?.id : model?.blueprint;
// The same condition as TicketFieldBuilder's blueprint mode: a ticket block
// with a visible spot field on a form bound to a blueprint.
const rendersSeatPlan = model => {
    if (!blueprintOf(model) || model.registrationMode === 'waitlist' || model.demoSimulation === true) return false;
    const visit = fields => (fields || []).some(field => (field.type === 'ticket' &&
        (field.subFields || []).some(sub => sub.type === 'spot' && sub.isHidden !== true)) || visit(field.subFields));
    return visit(model.visibleFields || model.relatedFields);
};
const lineKey = item => `${item.item_id} ${item.currency}`;
const byProduct = units => {
    const groups = new Map();
    for (const unit of units) {
        const key = lineKey(unit.item);
        if (!groups.has(key)) groups.set(key, []);
        groups.get(key).push(unit);
    }
    return groups;
};
const merge = units => {
    const result = [];
    for (const {item} of units) {
        const existing = result.find(line => lineKey(line) === lineKey(item) && line.price === item.price && line.discount === item.discount);
        if (existing) existing.quantity++;
        else result.push({...item});
    }
    return result;
};
const unpaired = (from, to) => {
    const counts = new Map();
    for (const {selectionKey} of to) counts.set(selectionKey, (counts.get(selectionKey) ?? 0) + 1);
    return from.filter(({selectionKey}) => {
        const count = counts.get(selectionKey) ?? 0;
        if (!count) return true;
        counts.set(selectionKey, count - 1);
        return false;
    });
};
// Product quantities decide whether to emit. Selection identity decides which
// unit prices to use when a product's quantity actually changes.
const delta = (from, to) => {
    const target = byProduct(to), excess = [];
    for (const [key, list] of byProduct(from)) {
        const others = target.get(key) ?? [];
        const quantity = list.length - others.length;
        if (quantity > 0) excess.push(...unpaired(list, others).slice(0, quantity));
    }
    return merge(excess);
};
const signature = lines => JSON.stringify(lines.map(line => [line.item_id, line.currency, line.price, line.discount, line.quantity]).sort());
// A rejected hold restores the confirmed selection and settles cleanly. An
// expired or unresolved hold leaves the seats unknown until a reconcile.
const settled = session => Promise.resolve().then(() => session?.awaitPendingReservations?.({recover: false})).then(() => true, () => false);

export class FormDataLayer {
    constructor({win = window, model, sink, blueprintCatalog = null, legacySignals = false}) {
        this.win=win; this.sink=sink; this.blueprintCatalog=blueprintCatalog;
        this.legacySignals = legacySignals;
        this.legacyPageType = 'product';
        this.viewedPages = new Set();
        this.previous=[]; this.previousSeats=[];
        this.viewedItems=new Map(); this.conversions=new Set();
        this.catalogGeneration=0;
        this.setModel(model);
    }
    // A refreshed model (capacity, price or offer) replaces the whole catalog.
    // The page passes the session rendered for that model.
    setModel(model, session = null) {
        if (session) this.session = session;
        this.model=model;
        this.adoptedBlueprint=null;
        this.products=new Map(); this.offered=new Set(); this.fields=new Map();
        this.catalogGeneration++;
        const visit = fields => {
            for (const field of fields || []) {
                if (field.type === 'product_type') {
                    if (field.isHidden) continue;
                    this.fields.set(String(field.id), field);
                    for (const product of field.options || []) this.#register(product, product.currency || product.currency_code, field.productTypeData?.title);
                }
                // A hidden structural ticket only disables issuance. Its nested
                // product choices stay on sale, as get_form_by_link keeps them.
                else if (field.isHidden && field.type !== 'ticket') continue;
                visit(field.subFields);
            }
        };
        visit(model.visibleFields || model.relatedFields);
        // Seats and standing areas are offered by the blueprint, not by form fields,
        // and only when the form actually renders its seating plan.
        this.seatPlan = rendersSeatPlan(model);
        this.catalogReady = !this.blueprintCatalog || !this.seatPlan;
        this.catalogLoading = null;
        if (this.activated) this.#loadCatalog();
    }
    #register(product, currency, category) {
        if (!product || !productIdentity(product.id) || !currencies(currency) || !Number.isFinite(Number(product.price)) || !product.title) return;
        const id = String(product.id);
        this.products.set(id, catalogItem(product, currency, category ?? this.products.get(id)?.item_category, this.model.occasionTitle));
        if (purchasable(product)) this.offered.add(id); else this.offered.delete(id);
    }
    #loadCatalog() {
        if (this.catalogReady || this.catalogLoading === this.catalogGeneration) return;
        const generation = this.catalogLoading = this.catalogGeneration, model = this.model;
        // One read per catalog; the page reuses a blueprint it already holds.
        // Waiting for pending holds lets a reservation restore supply it.
        settled(this.session).then(() => this.blueprintCatalog(model)).then(products => {
            if (generation !== this.catalogGeneration || this.disposed) return;
            for (const product of Array.isArray(products) ? products : []) this.#register(product, product?.currency_code, product?.type_title);
            this.catalogReady = true;
            this.view(this.session);
        }).catch(() => {
            if (generation !== this.catalogGeneration || this.disposed) return;
            this.catalogReady = true;
            this.view(this.session);
        });
    }
    // A later successful plan read (or a cached one) completes the catalog,
    // including after an initial read failed.
    #adoptSessionCatalog(session) {
        const products = session?.blueprintProducts;
        if (!this.seatPlan || !Array.isArray(products) || products === this.adoptedBlueprint ||
            (session.formModel && session.formModel !== this.model)) return;
        this.catalogReady = true;
        this.adoptedBlueprint = products;
        for (const product of products) this.#register(product, product?.currency_code, product?.type_title);
    }
    cancelPending() {this.observation=(this.observation||0)+1;}
    dispose() {this.cancelPending(); this.disposed=true;}
    emit(input) {return !this.disposed && this.sink.record(input);}
    // The baseline is the cart at activation, taken synchronously so a later
    // change always diffs against it. Seats join it only once their holds are
    // confirmed, so a failed or unresolved hold is never removed unadded.
    activate(session) {
        this.session = session;
        this.activated = true;
        this.page(this.legacyPageType);
        const activation = this.activation = (this.activation || 0) + 1;
        this.cancelPending(); // Observations from before activation are not replayed.
        const {units} = this.lines(session?.payload, session);
        const activationSeats = units.filter(unit => unit.seat);
        this.previous = units.filter(unit => !unit.seat); this.previousSeats = [];
        this.baseline = settled(session).then(confirmed => {
            if (activation !== this.activation || this.disposed || !confirmed) return;
            const current = new Map(this.lines(session?.payload, session).units
                .filter(unit => unit.seat).map(unit => [unit.selectionKey, lineKey(unit.item)]));
            const kept = activationSeats.filter(unit => current.get(unit.selectionKey) === lineKey(unit.item));
            this.previousSeats = kept; this.previous = [...this.previous, ...kept];
        });
        if (this.catalogReady) this.view(session);
        else this.#loadCatalog();
    }
    // Normalized as Google requires: e-mail trimmed and lowercased, phone in E.164.
    // A value that cannot be normalized safely is left out rather than guessed.
    // Runs inside order submission, so no failure here may reach the caller.
    contact(payload) {
        try {
            const answer = type => {
                const field = (this.model.visibleFields || this.model.relatedFields)?.find(item => item.type === type);
                const id = String(field?.id);
                return payload?.fields?.find(entry => Object.prototype.hasOwnProperty.call(entry, id))?.[id];
            };
            const email = String(answer('email') ?? '').trim().toLowerCase();
            const prefixes = this.model.data?.phone_prefixes;
            const phone = normalizeE164Phone(answer('phone'), {defaultPrefix: Array.isArray(prefixes) && prefixes.length === 1 ? prefixes[0] : null});
            return {email: isValidEmail(email) ? email : null, phone_number: phone};
        } catch { return null; }
    }
    captureSubmission(payload) {
        const send=this.sink.capture();
        const sendConversion=this.sink.captureConversion?.() || send;
        const contact=this.contact(payload);
        return (success,data)=>{
            if(this.disposed)return;
            if(!success){if(this.legacySignals)send({event:'form_submit_error'});return;}
            this.legacyPageType = 'confirmation';
            this.#publishLegacyPage(this.legacyPageType,send);
            const lead=analyticsPayload(data?.ticketOrder?.analytics);
            const identity=lead?.ecommerce?.transaction_id || lead?.event_id;
            if(!['purchase','generate_lead'].includes(lead?.event) || this.conversions.has(identity))return;
            if(sendConversion(contact?{...lead,user_data:contact}:lead))this.conversions.add(identity);
        };
    }

    captureSaleOpening(email) {
        const send=this.sink.capture();
        const event_id=randomUuid(this.win.crypto);
        const currency=FormHelper.getAvailableCurrencies(this.model)[0];
        const normalized=String(email ?? '').trim().toLowerCase();
        let completed=false;
        return ()=>{
            if(this.disposed || completed)return;
            completed=true;
            send({event:'generate_lead', lead_source:'sale_opening_notification', value:0, currency, event_id,
                user_data:{email:isValidEmail(normalized)?normalized:null}});
        };
    }

    page(pageType) {
        this.legacyPageType = pageType;
        this.#publishLegacyPage(pageType,input=>this.emit(input));
    }
    #publishLegacyPage(pageType, send) {
        if (!this.legacySignals) return;
        const language = this.win.document?.documentElement.lang?.slice(0,2);
        if (!send({page_type:pageType,language})) return;
        if (!this.viewedPages.has(pageType) && send({event:'page_view'})) this.viewedPages.add(pageType);
    }
    started() {
        if (this.legacySignals && !this.formStarted && this.emit({event:'form_start'})) this.formStarted=true;
    }
    groups(event, items, extra = {}, send = input=>this.emit(input)) {
        let delivered = true;
        for (const currency of new Set(items.map(item => item.currency))) {
            delivered = send({event, ecommerce: {currency, items: items.filter(item => item.currency === currency), ...extra}}) && delivered;
        }
        return delivered;
    }
    // Each offered product is viewed once per currency. A recovered plan can
    // add products without reporting the already viewed form catalog again.
    view(session = this.session) {
        this.#adoptSessionCatalog(session);
        if (!this.activated || !this.catalogReady || this.disposed) return false;
        const offered = [...this.offered].map(id => this.products.get(id)).filter(Boolean);
        // The session's currency counts only when the catalog has it: a form
        // whose products are all in the plan starts with a CZK default.
        const selected = session?.state?.currency;
        const known = new Set([...this.products.values()].map(item => item.currency));
        const currency = currencies(selected) && known.has(selected) ? selected : offered[0]?.currency;
        if (!currency) return false;
        const viewed = this.viewedItems.get(currency) ?? new Set();
        const items = offered.filter(item => item.currency === currency && !viewed.has(item.item_id));
        if (!items.length || !this.emit({event:'view_item', ecommerce:{currency, items}})) return false;
        for (const item of items) viewed.add(item.item_id);
        this.viewedItems.set(currency, viewed);
        return true;
    }
    // A seat or area product from the session is the validated current offer
    // and wins over the catalog snapshot; the catalog supplies missing labels.
    #product(id, current) {
        const known = this.products.get(String(id));
        const currency = current?.currency_code || current?.currencyCode || current?.currency;
        if (current && String(current.id) === String(id) && productIdentity(current.id) && current.title &&
            Number.isFinite(Number(current.price)) && currencies(currency))
            return catalogItem(current, currency, current.type_title ?? known?.item_category, this.model.occasionTitle);
        return known ?? null;
    }
    // Preserve private selection identity until after quote projection and cart
    // comparison. Only the aggregated public items are passed to measurement.
    lines(payload = {}, session) {
        const fields = [], tickets = [];
        const choose = (target, value, selectionKey, fallback, quantity = 1) => {
            for (const id of Array.isArray(value) ? value : String(value ?? '').split(' | ')) {
                const item = this.#product(id, fallback);
                if (item) for (let unit = 0; unit < quantity; unit++) target.push({selectionKey, item});
            }
        };
        for (const field of payload?.fields || []) {
            for (const id of this.fields.keys()) {
                if (Object.prototype.hasOwnProperty.call(field,id)) choose(fields,field[id],`form:${id}`);
            }
        }
        for (const [index, ticket] of (payload?.ticket || []).entries()) {
            const state = session?.state?.tickets?.[index];
            const ticketKey = state?.id ?? ticket.ticketId ?? index;
            // The SQL quote follows ticket order, then product-answer order,
            // with the reserved seat's product last for each ticket.
            for (const field of ticket.fields || []) {
                if (Object.prototype.hasOwnProperty.call(field,'product_type')) {
                    choose(tickets,field.product_type,`ticket:${ticketKey}:${field._subFieldId ?? ''}`,state?._blueprintProduct, field.quantity);
                }
            }
            if (ticket.spot) {
                const cached = session?.spotModels?.get(String(ticket.spot));
                const product = cached?.productModel || cached?.product;
                const item = product && this.#product(product.id,{...product,
                    currency_code:product.currency_code || product.currencyCode || product.currency || session?.state?.currency});
                if (item) tickets.push({selectionKey:`seat:${ticket.spot}`,item,seat:true});
            }
        }
        const quote = session?.discountCode?.valid ? session.discountCode.quote?.lines : null;
        if (Array.isArray(quote) && quote.length && quote.length === tickets.length && quote.every((line,index) =>
            tickets[index].item.item_id === `product_${line?.productId}` &&
            tickets[index].item.currency === line.currency && Number.isFinite(Number(line.net)))) {
            const units = tickets.map((unit,index) => ({
                ...unit,
                item:{...unit.item,price:Number(quote[index].net),discount:Number(quote[index].discount) || 0},
            }));
            return {units, quoted:true};
        }
        return {units:[...fields,...tickets],quoted:false};
    }
    cart(payload = {}, session) {
        return merge(this.lines(payload,session).units);
    }
    // A hold can expire or stay unresolved while non-seat selections change.
    // Keep the last confirmed seats until the reservation reconciles.
    update(payload, session, send = input=>this.emit(input), {confirmed = true} = {}) {
        const {units} = this.lines(payload,session);
        const next = confirmed ? units : [...units.filter(unit => !unit.seat),...this.previousSeats];
        if (confirmed) this.previousSeats = units.filter(unit => unit.seat);
        this.groups('add_to_cart',delta(next,this.previous),{},send);
        this.groups('remove_from_cart',delta(this.previous,next),{},send);
        this.previous = next;
    }
    observe(session) {
        if (session) this.session = session;
        const send=this.sink.capture();
        const version = this.observation = (this.observation || 0) + 1;
        // Every later change diffs against the activation baseline once it is complete.
        Promise.all([this.baseline, settled(session)]).then(([, confirmed]) => {
            if (version !== this.observation || this.disposed) return;
            this.update(session?.payload, session, send, {confirmed});
            // A currency switch shows the new currency's catalog once.
            this.view(session);
        });
    }
    // Only the code SQL confirmed for the current selection, never typed input.
    coupon(session) {
        const reference = session?.discountCode?.valid && session.discountCode.quote?.analyticsCoupon;
        return reference ? {coupon: reference} : {};
    }
    // Repeated only when the cart changed since the last begin_checkout.
    review(payload, session) {
        this.page('checkout');
        const {units, quoted} = this.lines(payload,session);
        const items = merge(units);
        const coupon = quoted ? this.coupon(session) : {};
        const current = JSON.stringify([signature(items), coupon.coupon ?? null]);
        if (!items.length || current === this.checkoutSignature) return;
        if (this.groups('begin_checkout', items, coupon)) this.checkoutSignature = current;
    }
    payment(payload, method, session) {
        const {units, quoted} = this.lines(payload,session);
        const items = merge(units);
        const coupon = quoted ? this.coupon(session) : {};
        const payment = items.every(item => item.price === 0) ? {payment_type: 'free'}
            : isCardPaymentMethod(method) ? {payment_type: 'card'}
            : method === 'cash' ? {payment_type: 'bank_transfer', payment_method: 'cash'} : {payment_type: 'bank_transfer'};
        this.groups('add_payment_info', items, {...payment, ...coupon});
    }
}
