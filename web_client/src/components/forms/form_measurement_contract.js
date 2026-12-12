// Advanced measurement with consent state and bounded conversion contacts.
export const measurementProtocol = 3;
// Pure contract. Every receiver rebuilds the payload independently.
const ecommerceEvents = new Set(['view_item', 'add_to_cart', 'remove_from_cart', 'begin_checkout', 'add_payment_info', 'purchase', 'meta_purchase']);
export const currencies = value => typeof value === 'string' && /^[A-Z]{3}$/.test(value);
const purchaseItemId = value => typeof value === 'string' && /^(?:product|contribution)_[1-9]\d{0,15}$/.test(value);
const eventIdentity = value => typeof value === 'string' && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value);
const contactEmail = value => typeof value === 'string' && value.length <= 254 && /^[^\s@\u0000-\u001f\u007f]+@[^\s@\u0000-\u001f\u007f]+\.[^\s@\u0000-\u001f\u007f]+$/.test(value);
const contactPhone = value => typeof value === 'string' && /^\+[1-9]\d{7,14}$/.test(value);
const pageTypes = ['product', 'checkout', 'confirmation', 'sale_opening'];

export const measurementNamespace = 'festapp-measurement';
export const measurementId = value => typeof value === 'string' && /^[a-zA-Z0-9_-]{1,80}$/.test(value);

// Saved purposes. A boolean is the earlier API: true grants analytics only.
export function measurementConsent(input) {
    if (input === true) return {analytics: true, marketing: false};
    return {analytics: input?.analytics === true, marketing: input?.marketing === true};
}

// Pages project hostnames are separate sites on the Public Suffix List. A
// shared workers.dev account or sibling custom domains are not this profile.
export function measurementOrigin(value, local = false) {
    try {
        const url = new URL(value);
        if (url.origin !== value || url.username || url.password) return null;
        if (url.protocol === 'https:' && /^[a-z0-9][a-z0-9-]{0,61}[a-z0-9]\.pages\.dev$/.test(url.hostname)) return value;
        if (local && url.protocol === 'http:' && ['localhost', '127.0.0.1'].includes(url.hostname)) return value;
    } catch { /* Invalid deployment configuration fails closed. */ }
    return null;
}

// The single campaign/click allowlist for the URL gate, host handshake and runtime.
export const campaignKeys = ['utm_source', 'utm_medium', 'utm_campaign', 'utm_term', 'utm_content', 'utm_id', 'gclid', 'gbraid', 'wbraid', 'gad_source', 'gad_campaignid', 'srsltid', 'fbclid', 'sznclid', 'ttclid', 'msclkid'];
// Tolerated on arrival but never forwarded: cross-domain linker and GTM Preview signal.
export const measurementSignalKeys = ['_gl', 'gtm_debug'];
const unsafeText = /[@\u0000-\u001f\u007f-\u009f]/;

export function campaignContext(input) {
    const result = {};
    for (const key of campaignKeys) {
        if (typeof input?.[key] === 'string' && input[key].length >= 1 && input[key].length <= 256 && !unsafeText.test(input[key])) result[key] = input[key];
    }
    return result;
}

export function attributionContext(input) {
    try {
        const page = new URL(input.page_location);
        if (!['https:', 'http:'].includes(page.protocol) || page.username || page.password || page.search || page.hash ||
            !/^\/form\/[a-zA-Z0-9_-]+\/?$/.test(page.pathname)) return null;
        const result = {page_location: page.href, form_embedded: input.form_embedded === true};
        if (input.page_referrer) {
            const referrer = new URL(input.page_referrer);
            if (['https:', 'http:'].includes(referrer.protocol) && !referrer.username && !referrer.password)
                result.page_referrer = referrer.origin + '/';
        }
        return {...result,...campaignContext(input)};
    } catch { return null; }
}

// Only validated public context and allowlisted campaign values reach tag URLs.
export function measurementPageLocation(context) {
    const verified = attributionContext(context);
    if (!verified) return null;
    const url = new URL(verified.page_location);
    for (const [key, value] of Object.entries(campaignContext(verified))) url.searchParams.set(key, value);
    return url.href;
}

const textValue = (value, limit = 256) => typeof value === 'string' && !/[\u0000-\u001f]/.test(value) ? value.trim().slice(0, limit) : '';
// Optional public catalog labels. A rejected label is omitted, never the item.
const itemLabel = value => typeof value === 'string' && !unsafeText.test(value) ? value.trim().slice(0, 100) : '';
const money = value => Number.isFinite(value) && value >= 0 && value <= 999999999 ? Math.round((value + Number.EPSILON) * 100) / 100 : null;
// GA4 checkout semantics for an applied SQL-normalized discount code. A
// malformed value is left out, never the event.
const discountEvents = new Set(['begin_checkout', 'add_payment_info', 'purchase', 'meta_purchase']);
const couponReference = value => typeof value === 'string' && value.length === 41 && /^DISCOUNT-[0-9A-F]{32}$/.test(value) ? value : '';
// Per-unit discount on top of the net price. Zero means no discount.
const unitDiscount = (value, price) => {
    const discount = money(value);
    return discount && money(price + discount) !== null ? discount : null;
};

// Only these two bounded fields pass. Anything else, or a malformed value, is left out.
function contactUserData(input) {
    const result = {};
    if (contactEmail(input?.email)) result.email = input.email;
    if (contactPhone(input?.phone_number)) result.phone_number = input.phone_number;
    return Object.keys(result).length ? result : null;
}

// Rebuild at every transport boundary. Never spread form, order or message data.
export function analyticsPayload(input) {
    if (!input || typeof input !== 'object') return null;
    const withUserData = payload => {
        const user_data = contactUserData(input.user_data);
        return user_data ? {...payload, user_data} : payload;
    };
    if (!input.event) {
        if (!pageTypes.includes(input.page_type)) return null;
        const result = {page_type: input.page_type, user_type: 'b2c'};
        if (typeof input.language === 'string' && /^[a-z]{2}$/.test(input.language)) result.language = input.language;
        return result;
    }
    if (['page_view', 'form_start', 'form_submit_error'].includes(input.event)) return {event: input.event};
    if (input.event === 'generate_lead') {
        if (!['free_registration', 'waitlist', 'sale_opening_notification'].includes(input.lead_source) || !currencies(input.currency) || input.value !== 0 || !eventIdentity(input.event_id)) return null;
        return withUserData({event: 'generate_lead', currency: input.currency, value: 0, lead_source: input.lead_source, event_id: input.event_id});
    }
    const conversion=['purchase','meta_purchase'].includes(input.event);
    if(conversion && input.meta_purchase_allowed !== undefined && typeof input.meta_purchase_allowed !== 'boolean')return null;
    const metaExpiry=input.meta_purchase_expires_at;
    const hasMetaExpiry=Number.isSafeInteger(metaExpiry) && metaExpiry>0;
    if(conversion && metaExpiry!==undefined && !hasMetaExpiry)return null;
    if(input.event==='meta_purchase' && (input.meta_purchase_allowed!==true || !hasMetaExpiry))return null;
    const source = input.ecommerce;
    if (!ecommerceEvents.has(input.event) || !source || !currencies(source.currency) ||
        !Array.isArray(source.items) || !source.items.length || source.items.length > 200) return null;
    const items = [];
    for (const item of source.items) {
        const price = money(item?.price);
        const name = textValue(item?.item_name);
        if (!item || !purchaseItemId(item.item_id) || !name || price === null || !Number.isInteger(item.quantity) || item.quantity < 1 || item.quantity > 9999) return null;
        const entry = {item_id: item.item_id, item_name: name, price, quantity: item.quantity};
        for (const key of ['item_category', 'item_brand']) {
            const label = itemLabel(item[key]);
            if (label) entry[key] = label;
        }
        // price stays net, so value never subtracts the discount a second time.
        const discount = discountEvents.has(input.event) ? unitDiscount(item.discount, price) : null;
        if (discount) entry.discount = discount;
        items.push(entry);
    }
    // Integer cents keep values such as 0.10 × 3 stable across both boundaries.
    const cents = items.reduce((sum, item) => sum + Math.round(item.price * 100) * item.quantity, 0);
    if (!Number.isSafeInteger(cents)) return null;
    const value = cents / 100;
    if (Math.round(value * 100) !== cents) return null;
    const ecommerce = {currency: source.currency, items, value};
    const coupon = discountEvents.has(input.event) ? couponReference(source.coupon) : '';
    if (coupon) ecommerce.coupon = coupon;
    if (input.event === 'add_payment_info' || ['purchase','meta_purchase'].includes(input.event)) {
        if (!['bank_transfer', 'card', 'free'].includes(source.payment_type)) return null;
        ecommerce.payment_type = source.payment_type;
        // Cash stays a compatible bank_transfer on the wire, so released peers
        // keep accepting the event. Only the destination projection names it.
        if (input.event !== 'meta_purchase' && ecommerce.payment_type === 'bank_transfer' && source.payment_method === 'cash') {
            ecommerce.payment_method = 'cash';
        }
    }
    if (['purchase','meta_purchase'].includes(input.event)) {
        if (!eventIdentity(source.transaction_id) ||
            (input.event_id !== undefined && input.event_id !== source.transaction_id)) return null;
        ecommerce.transaction_id = source.transaction_id;
    }
    const result = {event: input.event, ecommerce};
    // Released payloads omitted event_id; normalize them at the wire boundary.
    // Order-time purchases state whether the order is already paid.
    const paymentStatus = input.event === 'purchase' && ['paid','pending'].includes(input.payment_status)
        ? {payment_status: input.payment_status} : {};
    return conversion ? withUserData({...result,event_id:source.transaction_id,...paymentStatus,meta_purchase_allowed:input.meta_purchase_allowed ?? true,
        ...(hasMetaExpiry ? {meta_purchase_expires_at:metaExpiry} : {})}) : result;
}

// Keep general analytics deliverable after the Meta-only deduplication window.
export function currentMetaPurchaseRouting(payload, now = Date.now()) {
    if (payload.meta_purchase_expires_at === undefined || payload.meta_purchase_expires_at > now) return payload;
    return payload.event === 'meta_purchase' ? null : {...payload,meta_purchase_allowed:false};
}

// Public dataLayer events. The wire keeps its released names; only this
// projection, shared by the embed host and the isolated runtime, renames them.
export const dataLayerEvents = Object.freeze({view_item:'festapp_view_item', add_to_cart:'festapp_add_to_cart',
    remove_from_cart:'festapp_remove_from_cart', begin_checkout:'festapp_begin_checkout',
    add_payment_info:'festapp_add_payment_info', purchase:'festapp_purchase', generate_lead:'festapp_generate_lead'});
// Exactly the keys each conversion sets. One reset after it keeps later website
// events clean without touching website keys the conversion never set.
const conversionKeys = {
    festapp_purchase: ['ecommerce', 'user_data', 'event_id', 'payment_status', 'meta_purchase_allowed'],
    festapp_generate_lead: ['user_data', 'event_id', 'lead_source', 'value', 'currency'],
};

// The sole projection from the stable wire contract to the destination dataLayer.
// Each event is self-contained: no page context, embed marker or companion.
// _clear makes GTM replace, not merge, so no website or earlier value leaks in;
// a conversion without contacts or payment status states null for the same reason.
// Older peers may still send page context, technical events or the legacy
// Meta companion on the wire; none of them reaches the dataLayer.
export function measurementDataLayerPayload(input) {
    const wire = analyticsPayload(input);
    const routed = wire && currentMetaPurchaseRouting(wire);
    const event = routed && Object.hasOwn(dataLayerEvents, routed.event) ? dataLayerEvents[routed.event] : null;
    if (!event) return null;
    if (routed.event === 'generate_lead') {
        const {currency, value, lead_source, event_id, user_data} = routed;
        return {event, event_id, lead_source, value, currency, user_data: user_data ?? null, _clear: true};
    }
    const {payment_method, ...ecommerce} = routed.ecommerce;
    if (payment_method === 'cash') ecommerce.payment_type = 'cash';
    if (routed.event !== 'purchase') return {event, ecommerce, _clear: true};
    const {transaction_id, value, currency, payment_type, items} = ecommerce;
    return {event, event_id: routed.event_id, payment_status: routed.payment_status ?? null,
        meta_purchase_allowed: routed.meta_purchase_allowed,
        ecommerce: {transaction_id, value, currency, payment_type, items, ...(ecommerce.coupon ? {coupon: ecommerce.coupon} : {})},
        user_data: routed.user_data ?? null, _clear: true};
}

// The only follow-up push: after a conversion, never after funnel events.
export function measurementDataLayerReset(payload) {
    const keys = Object.hasOwn(conversionKeys, payload?.event ?? '') ? conversionKeys[payload.event] : null;
    const set = (keys || []).filter(key => Object.hasOwn(payload, key));
    return set.length ? Object.fromEntries(set.map(key => [key, null])) : null;
}

// Released projection for a consumer that has not yet migrated its triggers.
export function legacyMeasurementDataLayerPayload(input, {embedded = false, pageContext = null} = {}) {
    const wire = analyticsPayload(input);
    const routed = wire && currentMetaPurchaseRouting(wire);
    if (!routed) return null;
    const {meta_purchase_expires_at: _deadline, ...payload}=routed;
    // A shared host layer cannot infer an event's context from its last push:
    // another embed may have published in between. Rebuild only public fields.
    const page = payload.event
        ? analyticsPayload({page_type: pageContext?.page_type, language: pageContext?.language})
        : null;
    const eventContext = payload.event
        ? {page_type: page?.page_type ?? null, user_type: 'b2c', language: page?.language ?? null}
        : {};
    return {...eventContext, ...payload,
        ...(payload.event === 'page_view' && embedded === true ? {event: 'form_page_view'} : {}),
        form_embedded: embedded === true};
}

// Identity of the SQL snapshot that actually supplies the runtime code.
export function measurementManifest(policy, formLink) {
    if (!policy || policy.consent_only === true || policy.measurement_protocol !== measurementProtocol || !Number.isSafeInteger(policy.organization) || !Number.isSafeInteger(policy.unit) || policy.organization<1 || policy.unit<1 ||
        !Number.isSafeInteger(policy.runtime_revision) || policy.runtime_revision<1 ||
        !Number.isSafeInteger(policy.policy_revision) || policy.policy_revision<1 ||
        typeof policy.processing_revision !== 'string' || !policy.processing_revision || policy.processing_revision.length>128 ||
        policy.profile !== 'gtm-v1' || !measurementId(formLink) ||
        JSON.stringify(policy.required_purposes) !== JSON.stringify(['analytics', 'marketing'])) return null;
    if (policy.consent_revision !== undefined && (typeof policy.consent_revision !== 'string' || !/^[a-f0-9]{32}$/.test(policy.consent_revision))) return null;
    return {...(policy.website_consent_bindings !== undefined ? {website_consent_bindings:policy.website_consent_bindings} : {}), ...(policy.consent_revision !== undefined ? {consent_revision:policy.consent_revision} : {}),
        measurement_protocol:measurementProtocol, organization:policy.organization, unit:policy.unit, form_link:formLink,
        measurement_consent_bridge:policy.measurement_consent_bridge === true,
        processing_revision:policy.processing_revision, runtime_revision:policy.runtime_revision,
        policy_revision:policy.policy_revision, profile:policy.profile, required_purposes:['analytics','marketing']};
}
export const sameMeasurementManifest = (a,b) => !!a && !!b &&
    ['consent_only','website_consent_bindings','measurement_protocol','organization','unit','form_link','processing_revision','consent_revision','runtime_revision','policy_revision','profile','required_purposes']
        .every(key => JSON.stringify(a[key]) === JSON.stringify(b[key])) &&
    (a.measurement_consent_bridge === true) === (b.measurement_consent_bridge === true);

// Consent transport may exist before platform runtime provisioning. Its explicit
// marker is rejected by measurementManifest and can never authorize activation.
export function consentTransportManifest(policy, formLink) {
    const runtime = measurementManifest(policy, formLink);
    if (runtime) return runtime;
    if (!policy || policy.measurement_consent_bridge !== true ||
        !Number.isSafeInteger(policy.runtime_revision) || policy.runtime_revision < 0 ||
        !Number.isSafeInteger(policy.policy_revision) || policy.policy_revision < 0 ||
        ![null, 'gtm-v1'].includes(policy.profile ?? null) ||
        typeof policy.consent_revision !== 'string' ||
        !Array.isArray(policy.website_consent_bindings) ||
        !policy.website_consent_bindings.some(b => b.effective === true)) return null;
    const scope = measurementManifest({...policy, consent_only:false,
        runtime_revision:1, policy_revision:1, profile:'gtm-v1'}, formLink);
    return scope ? {...scope, consent_only:true, runtime_revision:policy.runtime_revision,
        policy_revision:policy.policy_revision, profile:policy.profile ?? null} : null;
}
