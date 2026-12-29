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

For OAuth `order.created.v1`, checkout also captures the snapshot and eligible
recipients in the same transaction. The worker materializes deliveries from
those routes and continues processing delivery rows created before the upgrade.
Delivery capacity does not limit order creation. If the order snapshot exceeds
256 KiB, checkout still succeeds and delivery history reports
`payload_too_large` with zero attempts. The oversized payload is discarded.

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

## Event-owned webhooks

In event administration, open Settings → Advanced → Webhooks. An organizer
needs both event-settings editing and order-management permission in the same
organization. Create a subscription with a label, public HTTPS destination and
optional form filter. Select one or more available events. A subscription keeps
its explicit selection when other types become available. It keeps working
when its creator leaves or loses access. Changes record the acting organizer.
OAuth subscriptions continue to depend on their original grant and permissions.
Use Send test to check delivery with synthetic data. The event administration
owns these subscriptions.

An event-owned `net.festapp.order.created.v1` notification reports the
committed creation of an order, including a free order. Its `data` contains
`orderId`, `occasionId` and `formId` (or null for an order without a form).
Order creation and payment are separate notifications.

An event-owned `net.festapp.order.cancelled.v1` notification has the same
three identifiers and the subject `orders/{orderId}`. It records the full
cancellation of a committed order, including online cancellations. Cancelling
only some tickets, expiration and an aborted waitlist conversion do not qualify.

An event-owned `net.festapp.ticket.checked_in.v1` notification adds `ticketId`
to those identifiers and uses `tickets/{ticketId}` as its subject. It records
a successful admission on the server. An offline admission is reported when
accepted during synchronization. Rejected scans and repeated sync requests
do not create a new event. Undoing admission and successfully admitting the
ticket again creates a new event with a distinct ID. Neither the ticket code
nor its holder's details are included.

The authenticated `get_event_webhooks` response includes `eventCatalog` with
ordered definitions (`id`, localized `labels` and optional `defaultSelected`).
Use `supportedEventTypes` to filter selectable IDs and `deliveryReady` to
check a subscription before sending a test. Keep definitions for unavailable
types when displaying existing subscriptions and the activity `eventType`.
Only the organizer worker accepts these cancellation and check-in schemas.
OAuth API and MCP subscriptions keep the types listed above.

The payment envelope and signing protocol above also apply here. In an
event-owned payment, `customer` is always
`{"name":null,"surname":null,"email":null,"phone":null}`. Buyer answers and
contacts are never sent. Tests contain no buyer data. Verify signatures over the
original bytes and deduplicate by `webhook-id`; retries reuse that delivery ID.
Separate payment movements have separate events, even for one order. Delivery
can be duplicated or arrive out of order, so neither arrival order nor
`fullyPaid` is an instruction to overwrite newer accounting state.

Copy the signing secret when creating or rotating it. Rotation allows the
previous key for one hour, during which another rotation is rejected. An
identical command receipt may reveal the same key for 15 minutes while its
version is unchanged; after losing that window, rotate or recreate. Destination
changes require a new subscription and secret; existing queued deliveries never
move. HTTP 410 disables a subscription; an organizer can resume it.

Pause stops new events from being queued. Existing queued deliveries wait;
resume can deliver them within the seven-day body-retention window. Pause,
rotation and deletion stop an attempt that has not passed final authorization.
An already authorized request can still arrive. The 72-hour retry window keeps
running during a pause, with at most 16 authorized attempts. Bodies expire after
seven days, delivery history remains for 30 days, and change audit for two years.
The audit shows an event-scoped actor reference when the account name is no
longer available. Delivery details show the ID used in the receiver's
`webhook-id` header and the order ID for order and payment events. An event can send at most
100 synthetic tests per rolling hour, including tests from deleted subscriptions.
The per-subscription limit is 10 tests per hour with one outstanding test.
Deleting a subscription immediately removes its destination and signing keys.
Deleting a form also deletes its filtered subscriptions; deleting an event
removes its subscriptions. Unfiltered subscriptions are unaffected by deleting
another form. Recreate a filtered subscription explicitly when replacing a form.

### Runtime rollout and operations

Apply migration A (`20261228090000_event_webhook_storage.sql`) and then B
(`20261228090100_event_webhooks.sql`). Apply the forward outbox migration
(`20261228220000_order_created_webhook_outbox.sql`) after B. It keeps existing
deliveries and queued payment routes intact. The migration fails atomically if
its short lock is unavailable, so retry during a quieter interval. After the
migration, use the updated `automation/webhooks/payment-delivery-health.sql`
to monitor unclaimed routes, age and terminal outcomes for both event types.
Apply `20261229090000_occasion_order_created_webhooks.sql`, followed by
`20261229120000_event_webhook_catalog.sql`. Deploy the updated integration
runtime and confirm that all four event IDs appear in `supportedEventTypes`
before updating the administration client. A worker advertises its validated
event types on each claim. Capabilities expire after five minutes. Older workers
continue serving compatible subscriptions. A subscription waits for a worker
that supports its entire selection, including during a runtime rollback.
Existing subscriptions and pending deliveries keep their original selection.

To add another organizer event, register a localized definition in the SQL
catalog and enqueue a minimal immutable snapshot at its authorized domain
transition. Add its strict organizer schema to the worker and test the signed
delivery and receiver. Keep the synthetic test outside the selectable catalog.
The generic administration client can display the new event after the worker
advertises it.

Add a random 32-byte base64url
`eventWebhookWorkerKey` (43 characters) to the protected runtime secrets file;
`secrets init` includes it for new installations. Never put the key in SQL or
logs. Obtain only its SHA-256 digest with:

```sh
node tools/festapp/src/remote/main.mjs secrets webhook-worker-hash /protected/runtime-secrets.json
```

As postgres, provision that hex digest with
`provision_event_webhook_worker_internal(p_key_hash text)`, retaining its returned
key UUID for revocation. Deploy and start the runtime after provisioning. It
uses each configured backend's public API key for POST RPC
`event_webhook_worker_v1(p_key, p_action, p_input)`, with only `claim`, `authorize`
and `complete` actions. Claim returns the body, destination host, scope, version
and lease; authorize returns the signing keys, attempt and first-attempt time.
A denied authorization withholds delivery and makes no completion call. No
service-role key is needed. The UI becomes ready after the first heartbeat;
readiness expires after five minutes without one. Creation and tests are blocked
until ready. A missing runtime key leaves only OAuth dispatch running.

Each distinct backend has its own loop, shared across its configured contexts.
Idle cost is one claim POST every five seconds per runtime/backend (720 per
hour), with a heartbeat database write at most once per minute. A busy cycle
runs at most four deliveries in parallel and is bounded to 16 deliveries.
Missing RPC or an invalid worker key backs off to one claim per minute with one
sanitized audit entry per outage. OAuth has a separate loop. Shutdown aborts
requests and leaves durable leases for recovery after their 30-second expiry.
A transport or validation failure before final authorization is authorized for
attempt accounting before completion: invalid destinations or bodies become
blocked, while network/deadline failures use normal retry backoff and exhaustion.
If authorization is denied, no completion is submitted.

For key rotation, provision the new digest first (at most two unrevoked keys),
update protected secrets on the selected runtimes and restart them, verify
heartbeat and delivery, then call
`revoke_event_webhook_worker_internal(p_key_id uuid)` for the old UUID. Revoking
both keys stops further event-owned authorization. Rotate receiver signing keys
separately in event administration.

For rollback, stop the event-owned runtime or remove its optional key and restart;
revoke its provisioning UUID if necessary. Keep the database migrations in
place: old runtimes ignore occasion-owned rows and OAuth continues. Pausing
subscriptions before rollback also prevents new receipts from accumulating;
retention continues while dispatch is stopped. Resume with a valid provisioned
key and compatible runtime before bodies expire.
