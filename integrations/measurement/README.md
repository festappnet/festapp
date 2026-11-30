# Host measurement preset

Import `festapp-host-gtm.json` into the organizer website's **web GTM container**.
The website owns consent, its Google tag and attribution. The preset consumes
Festapp's approved first-party dataLayer events; it neither scrapes checkout nor
copies cookies or promises a shared session with an isolated Unit runtime.

## Import and configure

1. Back up the website container and create a separate workspace. Import using
   **Merge** and **Rename conflicting tags, triggers and variables**. Review the
   conflict preview, including the gallery template. Do not overwrite published
   configuration. All 15 imported tags remain paused in the **Festapp** folder.
2. Fill the five destination constants once: **GA4 ID - Festapp**, **GAds ID -
   Festapp**, **GAds label - Festapp - Purchase**, **GAds label - Festapp -
   Registrace**, and **FB Pixel ID - Festapp**. Use the website's intended measurement destinations. Placeholder
   values are not a working destination. Treat a preset that listens to
   unprefixed events (including the four-tag and gallery-template versions) as
   a released consumer. Follow the [receiver and container rollout](../../docs/integrations/form-datalayer.md#attribution-and-gtm-profile)
   before upgrading an existing host or Unit receiver. Check for overlapping
   website event and conversion tags in the target workspace. The
   `festapp_*` preset requires `data-festapp-datalayer="2"` on the embed
   or `FESTAPP_DATALAYER_VERSION=2` on the isolated Pages project.
3. Keep the website's existing Google tag and Conversion Linker. This preset
   adds no Google initialization or native website page-view tag. Festapp
   publishes no page views, and its events are prefixed `festapp_`, so the
   website's own `purchase`, `view_item` or `page_view` never fire these tags.
4. Review the existing Meta installation before enabling our Meta tags. The
   official template loads/reuses the SDK and initializes its configured pixel;
   Advanced Matching can reinitialize that same pixel with customer data. Use
   one coherent site pixel setup and the same configured ID. Preserve the site's
   intended baseline PageView and prove that conversions/PageViews do not double.
   Do not modify SDK-private globals to hide duplicate initialization.

## Consent and contact setup

This preset selects **advanced Google Consent Mode**: native Google tags have
**No additional consent required**, letting their built-in checks adapt storage,
contact use and cookieless measurement. The website CMP must set Consent Mode v2
states before tags and update them from the saved visitor choice. Denied states
are not changed to grants by the preset. `ad_personalization` governs personalized
advertising, not an extra firing condition for the conversion tags. A merchant
choosing basic Consent Mode needs a separately reviewed website setup.

GA4 `purchase` / `generate_lead` and the Ads purchase / registration tags use the native
**User-Provided Data - Festapp - manual** variable. It reads only the existing
canonical email/phone from `festapp_purchase` and `festapp_generate_lead`. Configure GA4's
user-provided-data feature, required Ads linking/data capabilities and relevant
Google Ads enhanced-conversion eligibility/policies in the merchant accounts
before enabling those destinations. The preset accepts no policies, enables no
account feature and performs no automatic DOM contact detection. Google calls
GA4 user-provided data an open beta; review its current account prerequisites.
Never map email/phone as ordinary custom dimensions, ordinary event fields or URLs.

Meta tags require **ad_storage** as an additional GTM check. The merchant CMP
must map that gate to consent covering Meta tracking and, for Purchase and Lead,
customer matching. The name of a Google consent type alone is not proof of that
coverage. The site CMP owns SDK consent withdrawal too, including queued work
while the SDK loads; confirm its supported Meta consent/revocation integration.

Only the Meta Purchase and Lead tags supply Advanced Matching fields. Google retains
canonical E.164 phone numbers; the Meta adapter removes only the leading `+`
from an already valid E.164 value. It never guesses a country or rewrites source
contact data. Invalid/missing contacts are omitted. Public Meta properties and
`contents` use only currency/value and item ID/quantity/price.

Meta matching state can remain in the SDK after a conversion. Clearing Festapp's
dataLayer contact state does not erase dataLayer history or SDK matching state;
do not promise that subsequent SDK events can never be associated with that
identity. Review this behavior and notice coverage with the website's pixel setup.

Every Meta tag explicitly sets **Meta-enabled Conversions API** to **false**.
No access token or server destination is configured. This opt-out does not mean
that no external library can load: the pinned official template can load its
client parameter builder from jsDelivr/unpkg behind a Meta SDK gate. Its gallery
permissions/dependencies are retained and must be included in the site's review.
Pixel Purchase receives `eventID` from the canonical `ecommerce.transaction_id`, equal to top-level `event_id` and the CAPI paid-fact UUID. Do not generate a second ID in GTM.

## Event meanings

- Seven GA4 tags, one per `festapp_` event, send the standard GA4 names
  (`view_item`, `add_to_cart`, `remove_from_cart`, `begin_checkout`,
  `add_payment_info`, `purchase`, `generate_lead`). Ecommerce is read from the
  dataLayer for the six ecommerce events. Every Festapp event is self-contained
  (`_clear: true` on all seven, `payment_status` and `user_data` stated as `null`
  when unknown) and each conversion is followed by one reset push of exactly the
  keys it set, so no event inherits the website's or an earlier Festapp payload
  and the website's other keys stay. No variable or filter uses
  `form_embedded`, `page_type`, `user_type` or `language`; those fields no longer
  exist.
- `ecommerce.payment_type` is `bank_transfer`, `cash`, `card` or `free`. GA4
  `purchase` also sends `payment_status` (`pending` or `paid`).
- Remove overlapping Festapp Purchase tags before enabling the preset.
  The preset sends checkout interactions, Purchase and registration leads.
- Ads **Registrace** uses a dedicated `festapp_generate_lead` trigger restricted to
  `lead_source = free_registration`. Waitlist and sale-opening interest stay
  generic leads for GA4/Meta and do not count as completed registrations. The dedicated subtype filter does not include paid purchases.
- Meta uses ViewContent, AddToCart, InitiateCheckout, AddPaymentInfo,
  Purchase (only when `meta_purchase_allowed` is `true`) and Lead. It sends no duplicate website PageView. Lead value remains zero.
- VAT/net-revenue policy and estimated lead values are separate domain changes.
  The preset preserves the current charged item amounts and never invents a
  VAT rate, subtracts assumed taxes or estimates a lead's commercial value.

## Preview and publish

In the task-owned test workspace, verify denied/granted/withdrawn consent, delayed
SDK loading, native website events and two interleaved forms. Check all three lead sources, value, currency and event identity, contact scoping,
existing pixel coexistence and no stale data after a conversion. Google tags may
run in denied mode; Meta must not run before its mapped consent is granted.

Unpause only reviewed destination tags, preview again and use the merchant's
normal publishing process. A descriptive version name is **Added Festapp form
tracking for GA4, Google Ads and Meta**. Import acceptance does not establish
account eligibility, delivery, attribution or campaign reporting. Confirm these
in the approved destination accounts before treating the installation as live.

## Canonical sources

`build_gtm_preset.mjs` generates the sole `festapp-host-gtm.json`; run it with
`node integrations/measurement/build_gtm_preset.mjs` and use `--check` for parity.
The help download copies those exact bytes. The pinned official Meta source,
license and provenance are in `vendor/meta-pixel/`; the gallery-linked container
record is `meta-pixel-template.json`. It contains no merchant account identity.
See `VALIDATION.md` for evidence tied to the current artifact, not an earlier file.

References: [GTM import/export](https://support.google.com/tagmanager/answer/6106997?hl=en),
[consent checks](https://support.google.com/tagmanager/answer/10718549?hl=en-GB),
[GA4 native user-provided data](https://support.google.com/analytics/answer/14179229?hl=en),
[GA4 prerequisites](https://support.google.com/analytics/answer/14077171?hl=en),
[official Meta template](https://github.com/meta/GoogleTagManager-WebTemplate-For-FacebookPixel).

## Complete conversion payload examples

These example payloads use fictional contacts. Order leads use a
server-generated `event_id`; notification
subscriptions use a client UUID created for that submission. Replays keep the
same fact ID. Deduplicate by that ID; do not generate a new ID on retry. Product
IDs identify catalog products. Example IDs must be replaced with actual event
IDs, never reused for real conversions. `user_data` is `null` when no usable
contact is available; sale-opening subscriptions provide email only. Successful
recovery after transport replacement contains the conversion fact with
`user_data: null`. Consent remains the current state passed to tags, including denial.

```json
{
  "event": "festapp_generate_lead",
  "event_id": "d5c624bd-01b6-4dcf-9bf9-00dcb73a7b44",
  "lead_source": "free_registration",
  "value": 0,
  "currency": "CZK",
  "user_data": {
    "email": "buyer@example.test",
    "phone_number": "+420601234567"
  },
  "_clear": true
}
```

```json
{
  "event": "festapp_generate_lead",
  "event_id": "e5c624bd-01b6-4dcf-9bf9-00dcb73a7b44",
  "lead_source": "waitlist",
  "value": 0,
  "currency": "CZK",
  "user_data": {
    "email": "buyer@example.test",
    "phone_number": "+420601234567"
  },
  "_clear": true
}
```

```json
{
  "event": "festapp_generate_lead",
  "event_id": "f5c624bd-01b6-4dcf-9bf9-00dcb73a7b44",
  "lead_source": "sale_opening_notification",
  "value": 0,
  "currency": "CZK",
  "user_data": {
    "email": "buyer@example.test"
  },
  "_clear": true
}
```

Each lead is followed by `{user_data: null, event_id: null, lead_source: null, value: null, currency: null}`
and each purchase by `{ecommerce: null, user_data: null, event_id: null, payment_status: null, meta_purchase_allowed: null}`.

Initial measurement approval is handled manually by the platform administrator,
who replies by email. No standard processing time is specified.

`festapp_purchase` is released at order acceptance for offline payments (bank transfer, cash, `payment_status: pending` until paid) and after provider confirmation for hosted card payments (`payment_status: paid`); `analytics.purchase_timing` applies only to the legacy card cohort. Meta CAPI independently sends paid orders from the server and does not change the browser timing. The preset maps GA4 purchase, Ads Purchase and Meta Purchase; Meta eventID is ecommerce.transaction_id, equal to event_id and the order snapshot UUID shared with CAPI. Browser purchases on the authorized order overview or a payment return require a visit and current policy and consent. General GA4/Ads purchase does not depend on advertising consent or CAPI success. The CAPI cohort sets meta_purchase_allowed=false on festapp_purchase, so Pixel Purchase does not fire and Meta receives the purchase from the server. The legacy `meta_purchase` companion reaches only receivers still using the released dataLayer family (host attribute value other than `"2"`, including empty, or Unit `FESTAPP_DATALAYER_VERSION` other than `2`, including unset), for eligible legacy paid-cohort orders. The `festapp_*` family never contains it. With `FESTAPP_DATALAYER_VERSION=2`, the isolated Festapp container receives the same festapp_ events on the authorized order overview and payment returns, so the same triggers apply there.

All GA4 event tags map `page_location` and `page_referrer` from dataLayer v2 variables without default values. Unit runtime attribution supplies the public form URL and referrer; absent host-mode values resolve to `undefined`, leaving the website Google tag context in use. Meta Lead maps `lead_source` to `content_category`, so free registrations, waitlists and sale-opening interest can be distinguished in Meta.
