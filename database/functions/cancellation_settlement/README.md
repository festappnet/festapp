# Cancellation settlement

Unit managers create and publish cancellation policies in Unit settings.
A form-specific policy takes precedence over that unit's default. Published
revisions bind to a purchase at finalization. A scoped contract addendum keeps
the original purchase evidence alongside later price or service-date evidence.
Checkout discount allocations are read from the granted line amounts.

PostgreSQL computes the preview. The confirmation locks the stored order scope,
recomputes the preview and compares the fingerprint before changing admission.
The released cancellation commands still own admission, capacity and Client
Sync. The private transaction binding lets their domain functions require an
exact settlement selection for a configured purchase. Customer self-service
creates an existing support request when the purchase requires this workflow.

Movements stay in the existing transaction ledger. Case allocations reduce the
participation balance without rewriting the original movement. Collection
instructions use a dedicated payment identity, the existing account-scoped
reference registry and the same bank matcher. The original refund operation
checks the case revision and the amount that remains available from that source.
A pending or unknown refund retains its reservation. An unassigned late movement
on a partially cancelled order requires an allocation decision. An incoming
movement on a settlement collection reference belongs to that case.

The CNB catalog distinguishes requested validity from the underlying fixing
date. The report endpoint still provides the original indicative report
contract. A dated lookup uses a shared database claim and tries the official
dated TXT when the API cannot supply the requested date. The daily refresh is
registered by the normal cron setup or explicitly by
`configure_cancellation_cnb_refresh` during authorized runtime setup.
Confirmed cases retain the selected rate until an operator explicitly requests
a recalculation. Exact payment of an issued instruction uses its saved amount.

Each revision keeps the calculated proposal and the confirmed result, including
an override with no note. A customer notice is queued through
`public.email_messages` in the same transaction. The renderer reads the frozen
revision and its collection instructions. A queue send permit rechecks the
current revision, recipient and balance. A correction invalidates only that
case's superseded waiting notice.

Local fixtures model Hvězda Mořská and a workshop. Published configuration,
contract acceptance dates and accounting evidence for real bookings are separate
pilot decisions. Hosted card admission and refunds continue through their
provider-owned workflows. A case whose refund exceeds the amount available from
the supported original source stays visible for financial review.

## Release record

The forward migration carries the canonical SQL definitions into existing
installations. Keeping both the source definitions and the generated migration
lets CI check parity while preserving the original migration history. The
editor, admission commands, payment reconciliation and email rendering ship
together so a confirmed settlement revision can be followed across all four.
