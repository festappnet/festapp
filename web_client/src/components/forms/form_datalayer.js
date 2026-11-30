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
// Quantities are compared per product and currency, never per price line, so
// discount allocation or rounding cannot invent an addition or a removal.
const lineKey = item => `${item.item_id} ${item.currency}`;
const units = lines => {
    const result = new Map();
    for (const line of lines) {
        const list = result.get(lineKey(line)) || [];
        for (let unit = 0; unit < line.quantity; unit++) list.push(line);
        result.set(lineKey(line), list);
    }
    return result;
};
const merge = list => {
    const result = [];
    for (const line of list) {
        const existing = result.find(item => item.item_id === line.item_id && item.currency === line.currency && item.price === line.price && item.discount === line.discount);
        if (existing) existing.quantity++;
        else result.push({...line, quantity: 1});
    }
    return result;
};
// Units present in `from` beyond the quantity of the same product in `to`.
const delta = (from, to) => {
    const target = units(to), result = [];
    for (const [key, list] of units(from)) result.push(...merge(list.slice(target.get(key)?.length || 0)));
    return result;
};
// Units of `from` that `to` also has, per product and currency.
const common = (from, to) => {
    const target = units(to), result = [];
    for (const [key, list] of units(from)) result.push(...merge(list.slice(0, Math.min(target.get(key)?.length || 0, list.length))));
    return result;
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
        const {nonSeat, seats, quoted} = this.lines(session?.payload, session);
        const activationSeats = quoted ? common(quoted, seats) : seats;
        this.previous = nonSeat; this.previousSeats = [];
        this.baseline = settled(session).then(confirmed => {
            if (activation !== this.activation || this.disposed || !confirmed) return;
            const kept = common(activationSeats, this.lines(session?.payload, session).seats);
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
    // Item data for cart lines. Reading the cart never changes the catalog.
    lines(payload = {}, session) {
        const selection = new Map(), seats = new Map(), seen = new Map();
        const add = (target, item) => {
            seen.set(item.item_id, item);
            target.set(item.item_id, {...item, quantity: (target.get(item.item_id)?.quantity || 0) + 1});
        };
        const choose = (value, fallback) => {
            for (const id of Array.isArray(value) ? value : String(value ?? '').split(' | ')) {
                const item = this.#product(id, fallback);
                if (item) add(selection, item);
            }
        };
        for (const field of payload?.fields || []) {
            for (const id of this.fields.keys()) if (Object.prototype.hasOwnProperty.call(field, id)) choose(field[id]);
        }
        for (const [index, ticket] of (payload?.ticket || []).entries()) {
            if (ticket.spot) {
                const cached = session?.spotModels?.get(String(ticket.spot));
                const product = cached?.productModel || cached?.product;
                const item = product && this.#product(product.id, {...product,
                    currency_code: product.currency_code || product.currencyCode || product.currency || session?.state?.currency});
                // Seat labels and spot IDs never leave; only the seat's product.
                if (item) add(seats, item);
            }
            const area = session?.state?.tickets?.[index]?._blueprintProduct;
            // Only a catalog product is accepted. Notes and all answers are ignored.
            for (const field of ticket.fields || []) if (Object.prototype.hasOwnProperty.call(field, 'product_type')) choose(field.product_type, area);
        }
        let quoted = null;
        const quoteLines = session?.discountCode?.valid ? session.discountCode.quote?.lines : null;
        // A quote without lines covers nothing; keep the selection.
        if (Array.isArray(quoteLines) && quoteLines.length) {
            // Project the SQL line snapshot. Never derive a discount from catalog prices.
            quoted = [];
            for (const line of quoteLines) {
                const product = seen.get(`product_${line.productId}`) || this.products.get(String(line.productId));
                // An unknown line cannot become an item; keep the selection instead.
                if (!product || !currencies(line.currency) || !Number.isFinite(Number(line.net))) { quoted = null; break; }
                const discount = Number(line.discount) || 0;
                const existing = quoted.find(item => item.item_id === product.item_id && item.price === Number(line.net) && item.currency === line.currency && item.discount === discount);
                if (existing) existing.quantity++;
                else quoted.push({...product, price:Number(line.net), discount, quantity:1, currency:line.currency});
            }
        }
        const seatLines = [...seats.values()], selectionLines = [...selection.values()];
        // The non-seat part keeps quoted net prices while seats are unknown.
        return {selection: selectionLines, seats: seatLines, quoted, nonSeat: quoted ? delta(quoted, seatLines) : selectionLines};
    }
    cart(payload = {}, session) {
        const {selection, seats, quoted} = this.lines(payload, session);
        return quoted ?? [...selection, ...seats];
    }
    // confirmed=false: a hold expired or is unresolved. Every other change still
    // flows; seats stay as last confirmed until the reservation is reconciled.
    update(payload, session, send = input=>this.emit(input), {confirmed = true} = {}) {
        const {selection, seats, quoted, nonSeat} = this.lines(payload, session);
        const next = confirmed ? quoted ?? [...selection, ...seats] : [...nonSeat, ...this.previousSeats];
        if (confirmed) this.previousSeats = quoted ? common(quoted, seats) : seats;
        this.groups('add_to_cart', delta(next, this.previous), {}, send);
        this.groups('remove_from_cart', delta(this.previous, next), {}, send);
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
        const {selection, seats, quoted} = this.lines(payload, session);
        const items = quoted ?? [...selection, ...seats];
        const coupon = quoted ? this.coupon(session) : {};
        const current = JSON.stringify([signature(items), coupon.coupon ?? null]);
        if (!items.length || current === this.checkoutSignature) return;
        if (this.groups('begin_checkout', items, coupon)) this.checkoutSignature = current;
    }
    payment(payload, method, session) {
        const {selection, seats, quoted} = this.lines(payload, session);
        const items = quoted ?? [...selection, ...seats];
        const coupon = quoted ? this.coupon(session) : {};
        const payment = items.every(item => item.price === 0) ? {payment_type: 'free'}
            : isCardPaymentMethod(method) ? {payment_type: 'card'}
            : method === 'cash' ? {payment_type: 'bank_transfer', payment_method: 'cash'} : {payment_type: 'bank_transfer'};
        this.groups('add_payment_info', items, {...payment, ...coupon});
    }
}
