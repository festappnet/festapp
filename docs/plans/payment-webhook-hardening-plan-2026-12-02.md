# Harden the payment-received webhook

Date 2026-12-02
Verification standard
Source PR #1124 at `cf3aa395`, based on `ca9e082e`

## Outcome and scope

Deliver one signed order payment receipt for each new positive, real movement
attributed to an order with an active opt-in. Preserve existing
`order.created` subscriptions and the canonical bank, cash and hosted payment
transactions. GitHub lists no originating issue for #1124. The proposal in that
PR is the working specification. Issue #917 covers the separate Meta CAPI
integration and explains why order submission time differs from payment time.

## Evidence and decisions

- `emit_payment_received_webhook_internal` currently writes deliveries and
  enforces the organization cap in the financial transaction. The 100,000
  row limit was reproduced against real pairing.
- Applying the PR migration with an order locked deadlocked on the backfill.
  Replace historical seeding with source-level first recognition. Provider
  writers know whether they inserted an immutable payment movement. Bank/cash
  pairing already locks the movement and records old/new bindings in its audit.
- Use the existing webhook events table as the durable outbox. Capture eligible
  recipients at recognition without the organization advisory lock. The
  authorized worker materializes one eligible delivery when its queue is idle.
  Keep payment deliveries outside the order-creation backlog limit. Existing
  delivery authorization, scope, lease, retry and body-retention rules apply.
- The previous SQL silently ignores new parameters on the existing create
  action. Add explicitly gated typed actions to the same SQL owner. The old
  action accepts only the existing subscription contract. Old workers must
  never claim payment events during a rolling update or rollback.
- Use the canonical browser SQL projection for the correlation field. A
  correlation key is evidence of a current eligible projection, not evidence
  that an analytics tag fired. Bound each optional contact field so persisted
  free text cannot exceed the event body limit and roll back a payment.
- Use finance classification and UTC for bank/cash, and live mode for hosted
  providers. Totals describe the known ledger after the observation is applied,
  including multiple movements observed together. Without reversal events an
  attributed receipt is insufficient for accounting reconciliation.

## Implementation and verification

1. Remove activation-history tables/functions and their write locks. Publish
   from actual inserts in provider ingestion and first bank/cash attributions.
   Add an indexed lookup on the movement audit in a standalone migration
   transaction. Verify replay, re-pair, refund classification and sandbox behavior.
2. Persist payment facts with the payment and move delivery fanout to authorized
   typed claims. Keep routing scoped and immutable at occurrence. Verify a
   saturated checkout queue cannot prevent posting payments, historical
   subscriptions cannot receive a later backfill, and a legacy claim cannot
   consume the typed backlog.
3. Gate typed create on a distinct SQL action and verify the effective filter in
   its receipt. Preserve released create inputs and receipt hashes. Verify
   both versions of management/worker behavior and command replays.
4. Regenerate the migration, source-hash contracts, tool reference and affected
   public docs. Run the payment SQL scenarios, webhook PostgreSQL and protocol
   tests, migration generation and the affected security/contract checks.

## Rollout boundary

Production rollout is separate. Briefly drain webhook dispatch and retention
activity before applying the migration. The webhook schema migration requests
its table locks with NOWAIT and can be retried if checkout or a worker holds
them. Apply the migration before exposing the new runtime. Allow in-flight pre-migration writer transactions to finish before
enabling typed create. A runtime rollback leaves pending payment events
available for a compatible worker. Monitor deferred delivery age within the
existing seven-day body-retention period. The source branch is based on the
unreleased PR migration, which can be replaced in place.
