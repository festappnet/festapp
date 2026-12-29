# Order and payment webhooks

Webhooks extend the existing `/integrations/v1/operations/` API and its personal
OAuth consent. Use an explicitly registered **operator** API client with these
scopes and all corresponding `webhooks.*` operations in its allowlist:

```text
festapp:ticket-layouts:read
festapp:orders:read
festapp:webhooks:read
festapp:webhooks:write
```

Existing Make/order-summary connections do not gain buyer-data access. The
subscription expires with the original consent, stops after revocation or loss
of live order-management rights, and does not transfer to a new connection.
The subscription freezes the connection deadline returned at creation (at most
the current 30-day idle deadline, bounded by consent expiry). Later OAuth refresh
does not extend that subscription; explicitly create a replacement before its
reported `expiresAt` when using longer consent. No worker activity extends it.
The original connection's configured resource, tenant and occasion selection
remain authoritative. This is not an autonomous organization service identity.

Create by POSTing to `/operations/webhooks.create` with a normal OAuth bearer
or DPoP credential according to the registered client's proof policy:

```json
{
  "occasionId": 7,
  "formId": 12,
  "commandId": "11111111-1111-4111-8111-111111111111",
  "expectedContractVersion": 1,
  "eventTypes": ["net.festapp.order.created.v1"],
  "url": "https://your-service.example/webhooks/festapp"
}
```

`formId` is optional; without it the subscription covers the selected occasion's
orders, including orders without a form. Persist `data.subscription.id`,
`version`, and the returned `data.signingSecret` in your protected credential
store. Secrets are returned only by create/rotate, including an authorized replay of the identical command.
Preserve the exact command UUID/body after an uncertain result. A confirmed
conflict requires reading the current version and making a new explicit command.

| Operation | Additional input | Result |
|---|---|---|
| `webhooks.list` | `occasionId` | Subscriptions, versions, state and destination hostname; no secret or URL token |
| `webhooks.update` | Subscription ID, command UUID, expectedVersion, `state` (active/paused) and/or URL | Versioned configuration |
| `webhooks.delete` | Subscription ID, command UUID, expectedVersion | Stops future fanout/dispatch |
| `webhooks.rotate_secret` | Subscription ID, command UUID, expectedVersion | New secret; previous key accepted for one hour |
| `webhooks.test` | Subscription ID, command UUID | Queues one synthetic test event |
| `webhooks.deliveries` | Subscription ID, optional `before` UUID | Up to 50 safe delivery records, ordered by ID; use the last ID as the next page key |
| `webhooks.redeliver` | Subscription ID, delivery ID, command UUID | New attempt series for a completed/exhausted retained event |

All inputs include `occasionId`. Scope, form and event types are immutable.
Order-created-only subscriptions allow URL changes. A payment-enabled
subscription allows state updates and key rotation. Create a new subscription
with a new signing key for a new destination. Pending payment events never
move to the new subscription.
Rotating again during the one-hour overlap is rejected. A 410 receiver response
disables the subscription; list its latest version before explicitly reactivating
it. Paused subscriptions create no new events and pause existing pending work.
Reactivating does not backfill orders placed while paused. Redelivery cannot
reconstruct expired/deleted events or recall data already delivered externally.

Choose one or both types in the non-empty `eventTypes` list:

- `net.festapp.order.created.v1` reports order creation.
- `net.festapp.order.payment_received.v1` reports each positive card, bank transfer
  or cash movement paired to an order, including deposits, balance payments and
  late payments. It excludes free orders, manual paid-state changes without a
  money movement, exact cash corrections, refunds, outgoing movements and hosted checkout sandbox payments.

Existing subscriptions remain opted in only to order creation. `webhooks.test`
queues its synthetic event even on a payment-only subscription. The released
subscription response does not return the filter; retain it in your integration
configuration.

Payment events carry exact decimal-string amounts and totals, an order-bound
`paymentId`, nullable `formId`, payment method and timestamp, customer contact
fields, `late` and `awaitingDecision`. The receiver decides what action a fact
warrants. A null `awaitingDecision` indicates incomplete provider reconciliation.
Bank and cash reconciliation may reactivate an expired order. `transactionId` is the
eligible browser purchase identity at payment observation, or null when the browser projection is unavailable;
it must not be used to deduplicate distinct payment movements. See the
[payment event contract](../../docs/integrations/order-payment-webhooks.md) for
field semantics, cohort identity and deduplication rules. The organizer is
responsible for the recipient and the legal basis for sharing customer data.

A submitted order can contain several people. Creation does not imply payment,
attendance, account login, waitlist entry or offer acceptance. The payload is
structured CloudEvents JSON, with the original saved occurrence time, stable
order/form/occasion IDs, customer name/surname/email/phone, submitted responses keyed
by numeric field ID, field titles/types at submission time, and individual ticket
IDs/answers. No QR/admission symbols, form secrets, internal notes or payment
credentials are included. Subsequent edits do not change an event's saved body.

The operator OpenAPI reference includes a `webhooks` section with complete
order-created, payment-received and synthetic-test JSON schemas and required
signature headers. The sender validates the allowlist before delivery, so an unexpected future SQL field cannot silently
become another disclosure. Summary-profile references omit these receiver schemas.

## Receiving

Verify `webhook-id`, `webhook-timestamp` and `webhook-signature` using
[Standard Webhooks](https://github.com/standard-webhooks/standard-webhooks/blob/main/spec/standard-webhooks.md).
Decode the base64 key after `whsec_`, then HMAC-SHA256 the exact UTF-8 bytes of
`deliveryId.timestamp.body`. Signatures are space-separated `v1,BASE64` entries
during rotation. Check the send timestamp within five minutes and compare the
MAC in constant time. Parse JSON only after signature verification.

`event.id` and its canonical `source` identify the occurrence across recipients.
`webhook-id` identifies the delivery to one subscription and remains stable on
retry and manual redelivery. The send timestamp/signature is refreshed on every
attempt; the body and occurrence time remain unchanged. Do not assume ordering
or exactly-once effects. Deduplicate both delivery and source/event identity as
appropriate for your business action.

Acknowledge 2xx after durable acceptance, then perform your action asynchronously.
See [the runnable Node receiver](examples/webhook-receiver.mjs), which verifies
raw bytes and persists a deduplicated SQLite inbox before 202. It listens on
loopback for your HTTPS reverse proxy; point the subscription to the public
HTTPS URL, not this loopback listener. Supply the existing signing secret via
`FESTAPP_WEBHOOK_SECRET`; the example neither generates nor logs credentials.
Treat saved inbox content as personal data and manage its access/retention.

## Delivery and operations

- Public HTTPS on port 443 only. No userinfo, fragments, local/internal addresses
  or automatic redirects. Every attempt re-resolves DNS and pins a validated
  public address while checking the original TLS hostname.
- Total attempt timeout 10 seconds. At most 4 active subscriptions are drained
  per worker tick, with one leased delivery per subscription. Empty polls use
  one claim RPC. Paused, disabled and expired endpoints make no polling/Auth
  requests; pending management intents still reconcile. Retention runs only
  through the existing cron job.
- At most 16 attempts in 72 hours; exponential backoff begins at 5 seconds,
  jitters 75-125%, and caps at 6 hours. Retry-After is honored within that deadline.
  Unsafe destinations block a delivery. All other non-2xx responses retry except
  410, which disables the endpoint.
- Checkout and payment processing each store one event and its eligible
  recipient IDs in the source transaction. The worker creates delivery rows
  when claiming a receipt. A delivery backlog can delay notifications but
  does not prevent checkout or payment commits. Existing delivery rows stay
  claimable. New subscriptions get independent routing keys so a removed
  subscription's queued snapshots cannot attach to its replacement. Delivery
  history shows each route after claim or expiry. The worker compares capture
  time for unclaimed receipts with the next attempt time for existing deliveries,
  so newer test messages cannot starve an older order. Leases recover on restart
  and retries keep their event and delivery IDs.
- The outbox retains payloads for seven days. The scheduled purge retains
  delivery metadata for 30 days and records expiry even when the worker never
  made a first attempt. Order, form or occasion deletion removes associated
  private snapshots through foreign keys.
- An order-created snapshot over 256 KiB leaves the order intact and records
  `payload_too_large` in delivery history without sending a partial payload.
  Retrying cannot recreate the omitted snapshot. Monitor order and payment backlogs
  with `automation/webhooks/payment-delivery-health.sql` through the approved
  database operator connection.
- The runtime's existing encrypted SQLite owner retains signing keys and
  command intents. Keys are persisted before SQL registration, so lost responses
  reconcile the same subscription/key. No new service/process is installed.

Apply the forward migrations before deploying the updated integration
runtime. Existing webhook write grants can opt in by selecting the payment
type when creating a subscription. Existing selections remain unchanged.
For runtime rollback retain the expanded database schema and pending payment
receipts. Recover schema incidents with a forward repair or the approved
database restore and reconciliation procedure.

Production schema rollout also requires
`automation/hetzner-supabase/runtime/install-integration-webhook-retention.sh`.
Run it on the canonical host with the verified `FESTAPP_RUNTIME_DATABASE` and
`FESTAPP_WEBHOOK_RETENTION_INSTALL_ACK=install-integration-webhook-retention-on-canonical-database`.
The installer owns one ten-minute retention job in the `postgres` control-plane
scheduler and targets the active application database through
`cron.schedule_in_database`. Application schema migrations never schedule local
cron jobs; the application database deliberately disables that scheduler.
Verify the installer's job readback before enabling the new integration runtime.

## Event-owned subscriptions

Organizers can configure Order created and Payment received in event Settings →
Advanced → Webhooks with event-settings and order-management permissions. These
subscriptions belong to the event and survive their creator losing access.
They optionally filter one form; deleting that form deletes its subscriptions.
Deleting the event removes all its subscriptions. OAuth subscriptions retain
all grant-based expiration and revocation rules described above.

The same payment envelope, HTTPS protections, signatures and retry protocol
apply. Event-owned `customer` fields (`name`, `surname`, `email`, `phone`) are
always null. Event-owned Order created sends only `orderId`, `occasionId`
and `formId`. Tests are synthetic. Expect duplicate
and out-of-order deliveries: deduplicate by `webhook-id` and reconcile separate
payment movements independently. Destination changes require a new subscription
and signing secret. Rotate keys in administration; the previous key remains
valid for one hour. HTTP 410 disables delivery and an organizer may resume it.

Pause excludes new events from fanout and keeps existing work queued. Resume
can deliver retained work; the seven-day body retention and 72-hour retry
window continue during pause. Pause, rotation and deletion stop attempts before
final authorization; an authorized request may still arrive. Delivery history
is retained for 30 days and audit for two years. Delete removes destination and
keys immediately. A filtered subscription never becomes unfiltered after form
deletion.

Claims rotate between subscriptions. If one subscription's Vault secret cannot
be read, its delivery is postponed by five minutes without using an attempt and
other events continue to be served.

Runtime rollout is DB A (`20261228090000_event_webhook_storage.sql`), DB B
(`20261228090100_event_webhooks.sql`), provision the worker-key hash, then deploy
the runtime. The optional protected `eventWebhookWorkerKey` is a random 32-byte
base64url value (43 characters); `secrets init` generates it. Print only its
SHA-256 digest with:

```sh
node src/remote/main.mjs secrets webhook-worker-hash /protected/runtime-secrets.json
```

Provision as postgres with `provision_event_webhook_worker_internal(hash)`.
Keep the returned UUID. The worker calls `event_webhook_worker_v1` using the
backend profile's public key and POST, never a service-role credential. Its
contract has only claim, authorize and complete; authorize supplies signing keys
and retry counters, and `authorized:false` sends nothing and never completes.
Transport and validation failures before authorization still require an authorized
attempt before recording a blocked destination or normal retry backoff. Denied
authorization never completes; shutdown aborts leave the lease for recovery.
Readiness requires a heartbeat in the last five minutes. Without a runtime key,
only OAuth runs. Each distinct backend polls once every five seconds while idle
(720 calls/hour/runtime); shared contexts do not multiply polling. Busy cycles
have four parallel sends and at most 16 deliveries. Missing SQL or invalid key
backs off to 60 seconds with sanitized audit. OAuth runs independently.

Rotate by provisioning a second hash, replacing the protected runtime key,
restarting and verifying delivery, then revoking the old UUID with
`revoke_event_webhook_worker_internal(uuid)`. At most two keys can be unrevoked.
For rollback stop the worker or remove its optional key and restart, optionally
revoking its UUID. Keep DB A/B installed so old OAuth runtimes remain compatible;
pause subscriptions to stop accumulating new receipts during rollback. See the
[full event-owned contract and operational guide](../../docs/integrations/order-payment-webhooks.md#event-owned-webhooks).
