# Order payment webhooks

`net.festapp.order.payment_received.v1` reports each new positive, real money
movement paired to an order, independently of measurement eligibility and the
order's admission state. Card, bank transfer and cash payments include deposits,
balance payments and late payments. Free orders, manual paid-state changes
without a movement, exact cash-record corrections, refunds, outgoing
movements and hosted checkout sandbox transactions are excluded.
A receiver decides what action a fact warrants. A late card payment on an
expired order can require an organizer decision after reconciliation. Bank
and cash reconciliation may reactivate an expired order and reports
`awaitingDecision: false`.

The strict runtime contract lives in
`tools/festapp/src/remote/webhook-events.mjs`. The generated operator OpenAPI
projections describe its CloudEvents envelope, fields and signing headers.
`order.created.v1` and the synthetic test event retain their released contracts.
The worker validates the allowlisted event data, occasion, subject, organization
source and persisted event identity before dispatch, then checks live lease
permissions before sending the original stored body. The payment transaction
stores the receipt and eligible subscription IDs. The worker creates delivery
records when claiming work, independently of the checkout delivery quota.
Retry backoff for one event leaves other events eligible. After the seven-day
body-retention window, an undelivered receipt appears as expired in delivery
history.

Create subscriptions with a non-empty, duplicate-free `eventTypes` list containing
`net.festapp.order.created.v1`, `net.festapp.order.payment_received.v1`, or both.
Existing subscriptions retain only the created type. Event selection is immutable:
create a replacement subscription to change it. A payment-enabled
subscription also binds one destination. Use a fresh subscription and signing
key to change destinations. Existing webhook write consent permits explicitly
selecting the payment event for a new subscription. Keep the filter in your
integration configuration; the released subscription response remains unchanged.
The synthetic `webhooks.test` operation works independently of this selection.

Payment fields are `orderId`, `occasionId`, `formId`, `paymentId`, `method`,
`amount`, `currency`, `paidTotal`, `orderPrice`, `remaining`, `fullyPaid`, `late`,
`awaitingDecision`, `paidAt`, `transactionId` and `customer`. Money stays in decimal
strings. `formId` is null for an order without a form. `amount` is the positive amount of this movement; `paidTotal` is net
received after processing the observation, and `remaining` is `max(orderPrice - paidTotal, 0)`.
`fullyPaid` means zero remaining. `late` compares the movement time to
the deadline for the stage still due immediately before the movement. An
on-site stage has no late deadline. `awaitingDecision` is true when a late
payment decision is pending at observation time, false when no such decision
is pending, and null when provider reconciliation is incomplete. A later
decision does not generate another receipt. Use the current order payment
state before acting on an incomplete snapshot.
Customer name, surname, email and phone have the same nullable source as
created. A contact field exceeding 4 KiB is emitted as null to keep the
receipt within the delivery size limit.

`paymentId` is the stable, order-bound movement identity. Producer deduplication
uses event type, order and movement. A replay must not create another event.
Consumers deduplicate deliveries using `source` plus event `id` (or stable
`webhook-id` within a subscription), never the order alone. Multiple incoming
movements can have distinct events for one order. Delivery is at least once and
unordered. Totals reflect all movements applied in the observation, including
refunds reported alongside a payment. A later manual reassignment to a
different order can produce a receipt for that order. This version has no
reversal event for the previous attribution, so receivers must use the ledger
for accounting reconciliation.

`transactionId` is the canonical browser purchase projection's
`ecommerce.transaction_id` at observation time. It is null when that projection
is unavailable, including ineligible or disabled measurement. A value is a
correlation key. Actual browser tag delivery is independent. Use `paymentId`
or the event ID to deduplicate movements. The event includes no click
identifiers or consent flags.

The organizer is responsible for selecting the recipient, establishing the legal
basis for customer-data disclosure and agreeing on data protection and retention.
Receiver setup, signature verification, retries and key rotation are described in
the localized webhook guides in `automation/release/help/`.
