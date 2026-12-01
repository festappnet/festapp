# Order payment webhooks

`net.festapp.order.payment_received.v1` reports each positive incoming money
movement paired to an order, independently of measurement eligibility and the
order's admission state. Card, bank transfer and cash payments include deposits,
balance payments and late payments. Free orders, manual paid-state changes
without a movement, refunds and outgoing movements do not emit this event.
A receiver decides what action a fact warrants. A late card payment on an
expired order requires an organizer decision (`awaitingDecision: true`). Bank
and cash reconciliation may reactivate an expired order and reports
`awaitingDecision: false`.

The strict runtime contract lives in
`tools/festapp/src/remote/webhook-events.mjs`. The generated operator OpenAPI
projections describe its CloudEvents envelope, fields and signing headers.
`order.created.v1` and the synthetic test event retain their released contracts.
The worker validates the allowlisted event data, occasion, subject, organization
source and persisted event identity before dispatch, then checks live lease
permissions before sending the original stored body.

Create subscriptions with a non-empty, duplicate-free `eventTypes` list containing
`net.festapp.order.created.v1`, `net.festapp.order.payment_received.v1`, or both.
Existing subscriptions retain only the created type. Event selection is immutable:
create a replacement subscription to change it. Keep the chosen filter in the
integration configuration; the released subscription response remains unchanged.
The synthetic `webhooks.test` operation works independently of this selection.

Payment fields are `orderId`, `occasionId`, `formId`, `paymentId`, `method`,
`amount`, `currency`, `paidTotal`, `orderPrice`, `remaining`, `fullyPaid`, `late`,
`awaitingDecision`, `paidAt`, `transactionId` and `customer`. Money stays in decimal
strings. `formId` is null for an order without a form. `amount` is the positive amount of this movement; `paidTotal` is net
received after it, and `remaining` is `max(orderPrice - paidTotal, 0)`.
`fullyPaid` means zero remaining. `late` means arrival after the payment deadline;
`awaitingDecision` means a pending organizer decision about a late payment.
Customer name, surname, email and phone have the same nullable source as created.

`paymentId` is the stable, order-bound movement identity. Producer deduplication
uses event type, order and movement. A replay must not create another event.
Consumers deduplicate deliveries using `source` plus event `id` (or stable
`webhook-id` within a subscription), never the order alone. Multiple incoming
movements can have distinct events for one order. Delivery is at least once and
unordered; totals are snapshots at occurrence, not a monotonically ordered feed.

`transactionId` is precisely the browser purchase's `ecommerce.transaction_id`:
the snapshot event ID for order/card_paid cohorts and the paid fact event ID for
paid mode, following `form_purchase_datalayer_internal`. It is null without a
purchase snapshot. It is not a movement identifier and must not deduplicate
multiple payments. No click identifiers or consent flags are disclosed.

The organizer is responsible for selecting the recipient, establishing the legal
basis for customer-data disclosure and agreeing on data protection and retention.
Receiver setup, signature verification, retries and key rotation are described in
the localized webhook guides in `automation/release/help/`.
