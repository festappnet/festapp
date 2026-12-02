# Complete the payment webhook contract

PR #1124 at 879473ac7, with standard verification of payments,
permissions, delivery and migration.

## Contract and ownership

- The payment policy owns the due date for the current stage. Share one pure
  resolver between the customer projection and the pre-movement pairing
  snapshot. A null stage deadline stays null. Verify expired deposit, on-time
  balance and on-site deposit against real pairing.
- The cash writer knows the purpose of its movement. Record exact corrections
  in the pairing audit and exclude them at first write and later re-pairing.
  Recognize historical exact corrections via their linked correction ID.
  Keep the financial balance, released cash receipts and notification behavior.
- Card payment receipt timing stays anchored to the new ledger fact. Set
  awaitingDecision to null if provider reconciliation is incomplete. A later
  decision does not generate another payment receipt. Document the status as
  a snapshot and teach receivers to treat null as unknown.
- Bind any payment-enabled subscription to one destination and key. Preserve
  pause/resume and secret rotation. A destination change requires replacement.
  Reject legacy updates to payment subscriptions at the SQL boundary and use
  a typed state action. Keep released order-only URL updates and receipts.
- Document explicit endpoint selection under the existing OAuth permission.
  Expose backlog age/count and expiry in an operator-only aggregate SQL probe,
  add a 2-second lock and 30-second per-statement budget to the audit-index
  preparation and retain the new
  schema during runtime rollback. Document the current provider writer contract.

## Sequence and release

1. Implement canonical deadline, cash provenance and hosted snapshot semantics.
   Run the actual payment writers, including an exact correction and Stripe
   refund pagination.
2. Enforce destination immutability and write regression cases for typed
   update, legacy/downgrade and new subscription identity. Verify backlog
   monitoring against unclaimed, paused and expired routes.
3. Refresh localized guides and generated API/schema artifacts. Validate
   migration source parity, security, and released compatibility.
4. Fetch authoritative main and PR head, execute affected canonical CI mirror
   lanes, append to PR #1124 and wait for remote CI on the exact head. Submit
   the requested review and merge only after the required checks pass.

Schema migrations and integration runtime activation in production are outside
the requested merge. Release the database forward first. The older runtime can
be restored while retaining the expanded schema and queued receipts.
