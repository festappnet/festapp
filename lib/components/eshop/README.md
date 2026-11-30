# Eshop (Orders, Tickets, Payments)

## Ticket and application terminology

`FeatureService.usesTicketTerminology` owns the Dart presentation decision.
The public web client and Edge email order overview share
`supabase/functions/_shared/orderItemTerminology.ts` through the web
`FeatureService` adapter. SQL presentation projections use
`public.uses_ticket_terminology_internal(features)`; sale notifications,
occasion sale summaries, customer order overviews and scanner sessions consume
that owner. The client runtimes use the same cases in
`test/fixtures/order_item_terminology.json`: an enabled occasion `ticket`
feature selects ticket wording; otherwise use application/confirmation wording.
Form field visibility, blueprint configuration, item count, payment state and
delivery settings do not change terminology. Issuance and download eligibility
remain separate checks.

`OrderItemStrings.text` in Dart and JavaScript selects authored
`ApplicationTerminology` translations for reusable product-change, payment,
refund, seating and scanner copy. Public forms and payment views pass their
own occasion decision explicitly instead of reading an unrelated admin context.
User-authored form titles and email templates are preserved. Artwork, Wallet,
printed ticket batches and ticket-feature setup describe actual tickets and
keep their literal ticket labels. Organization-wide email history has no single
occasion and retains its generic message-kind labels. Older saved scanner
sessions lack the new presentation field and keep their previous wording until
their normal expiry; new sessions receive the canonical server decision.

## Split Brain: Dart Reads, SQL Writes (CRITICAL)

Dart is a thin RPC wrapper. ALL write logic lives in SQL. Do NOT replicate multi-step logic in Dart -- causes race conditions.

## Atomic order creation and replacement

`send-ticket-order` routes new orders to `create_ticket_order_client_sync_v1`
and authenticated seat replacements to `replace_blueprint_order_client_sync_v1`.
Each operation carries a command ID and uses the receipted SQL boundary for
atomic validation, order/ticket changes and transactional effect intents.
`confirm_blueprint_order_change` is retained as the source of the internal
`confirm_blueprint_order_change_internal_v1` preparation logic still used by
replacement. The public facade is not this client transport. Do not use it to split
replacement into client-side cancellation and creation.

The HTTP response confirms the committed order and reports `delivery: queued`
with an optional confirmation receipt. Email acceptance and later provider
feedback are separate facts.

## Email delivery navigation

Orders exposes current orders, optional pregenerated batches and order history.
Email delivery history belongs to the order detail or scoped user/message
dialogs; there is no standalone Orders email-history tab or route. Notifications
with an order target open that order; message-only targets open the existing
scoped email delivery dialog. Delivery RPCs and the outbound queue remain shared.

## Payment reconciliation and history

`reconcile_order_payment_internal_v1` in
[`recalculate_order_payment_status.sql`](../../../database/functions/eshop_orders/recalculate_order_payment_status.sql)
owns bank-fact and product-edit eligibility, preserving the saved deposit,
protected ticket states and provider boundary. Actual product changes invalidate
email content once; receipt replay and unchanged commands add no effects.
Seat swaps use this same owner once per affected order after all products and
prices are final. They preserve sent eligibility and expose pending customer
updates through the existing product editor and `TICKET_ORDER_UPDATE` email path.
The helper writes no order history. Product edits append one final snapshot;
creation, accepted delivery and cancellation keep their existing snapshot owners.
Manual mark-paid does not enqueue delivery. See the
[payment lifecycle plan](../../../docs/plans/payment-lifecycle-unification-plan-2026-10-29.md)
for the transition, history and concurrency contracts.

## Unified payment operations

The plus and minus actions use `payment-operation`, which authenticates the user
and delegates to `command_payment_operation`. SQL resolves the installed connector
and its capabilities for the stored order/account/currency. Context and previews
are server-owned. The dialog retains its original command and draft across an
uncertain result; closing a prepared bank instruction does not cancel it.

Cash confirmation creates an audited negative CASH movement. Bank preparation
creates an immutable recipient instruction and reservation, using the original
VS or stored EUR RF; only BankSync confirms the actual debit. External dispatch
uses the original connector payment and its existing verified ledger. UI states
must distinguish prepared, pending and confirmed. Barion refund writes remain
unavailable; unsupported currencies/codecs never get a fake QR.

The grid shows net confirmed payment. Detail/report/public order projections
separate received, refunded, net and pending; pending reserves availability
without reducing confirmed money. `payment_financial_totals_internal` and the
shared transaction movement classifier own the calculation. Historical negative
manual corrections retain their meaning. Cash refund corrections are explicit
and audited; generic transaction deletion cannot remove refund history.

Refund reservations/history protect order deletion and source unlinking. Cancelled
or expired orders update finance without reviving tickets or payment reminders.
See [payment connector ownership](../../../docs/architecture/payment-providers.md)
and [local execution evidence](../../../docs/plans/cash-refunds-RESULT-2026-11-10.md).

## Gotchas

- **Stringly Typed**: `OrderModel` fields mapped from `Tb` class strings. Renames break silently.
- **3-Layer Architecture**:

```mermaid
graph LR
    A[Dart / JS] -->|Order create/replace| E[send-ticket-order]
    A -->|Other authorized commands| B[PostgreSQL RPCs]
    E -->|Receipted command| B
    B --> Q[Transactional email intents]
    Q -->|Post-commit wake / recovery| W[process-email-queue]
    W -->|Global send permit| S[SES]
```
- **Storno RPC**: `update_order_and_tickets_to_storno_ws_221` -- the `_ws_221` suffix is not a typo

## SQL RPCs

- `select_spot` -- temporary spot lock with secret + expiration
- `create_ticket_order_client_sync_v1` -- receipted atomic order creation
- `replace_blueprint_order_client_sync_v1` -- receipted atomic seat replacement
- `update_order_and_tickets_to_paid_ws` -- marks order + tickets paid
- `update_order_and_tickets_to_storno_ws_221` -- cancels order + tickets
- `scan_ticket` -- validates + processes ticket scanning (enforces entrance limits)
- `get_report_ws` -- financial report for an occasion

## Occasion report snapshot

`public.get_report_ws(occasion_link text)` is the only report RPC. It checks the
caller's organization and order-view permission, then returns `{code: 200,
data: string, report: {...}}`. `report.schema_version` is 1; it contains occasion
ID/title, UTC snapshot time, spots, order/ticket state counts, money per currency,
confirmed products by ID, and warnings. IDs and numeric money are strings.
`data` is formatted from that same object for older clients. The Flutter text
view and UTF-8 TXT export share a localized formatter of `report`, using the
same translation keys as the graphical view.
The private invoker formatter has no table reads or client execution grants.

Payments are deduplicated before aggregation. Cross-occasion payment sharing or
order/payment currency mismatch returns 409 without a report. Missing access
returns 403; unexpected errors return a safe 500. No SQL details are exposed.
Anonymous execution is revoked. The old bigint helper and unused form-link
report wrappers are removed by the forward migration without CASCADE.

ReportTab keeps one snapshot per occasion/user/organization, ignores stale
responses, and refreshes only on explicit request or context change. Text and
export reuse the snapshot. Financial values describe current prices and stored
payment totals, including refunds; paid orders can have paid only a deposit.
Mobile products use a list; explanations work by tap and keyboard.

### Scheduled product prices

The Products grid reads the complete unapplied timeline from the authorized
`get_products_and_types_for_edit` bundle. `save_product_price_change` and
`cancel_product_price_change` are the only editor write boundaries. Each plan
has its own revision and absolute target price. Applied plans are excluded
from this UI; failed plans remain available for explicit repair or cancellation.

`apply_planned_changes()` keeps the existing Client Sync v1 entrypoint and cron.
It serializes workers, locks product before plan, processes due plans by time/id,
and rolls back an individual price if its sync commit fails. New checkout orders
read the actual server price; existing order/payment snapshots stay fixed.

Products refresh on tab return, application resume and each minute while a plan
is due. Shared administration grids also refresh on tab return, preserving drafts,
filters, sorting, scroll and user column widths. An in-flight refresh rechecks
drafts before replacing rows. Report refreshes on return as a read-only snapshot.

## Waitlist identity and acceptance

`state='waitlisted'` is an existing order identity with NULL price/payment_info
and no sale product or inventory allocation. Its waiting tickets have no valid
admission symbol. Offer slots refer directly to `eshop.tickets.id`; offer status
is derived from those slots. There is no person ledger. Use SQL `isActive`/`allowedActions` for
order UI; waitlisting does not authorize ordinary paid, send or cancel actions.

Full acceptance preserves order ID, symbol and sequence. Partial acceptance
moves the same ticket IDs into a new regular order linked by
`source_waitlist_order_id`; every separate partial confirmation has its own
order. Both regular creation and acceptance use the same private finalizer.
SQL owns form/product/pool locking, allocations, history, command receipts,
Client Sync changes and email intents in one transaction.

Fakturoid acceptance journals its selected tickets/slots while preparation is
pending. Complete and abort use that journal; a failed prepare restores only
that attempt, including still-valid offer slots, without overwriting the rest
of a group. Actual user cancellation never returns an valid ticket to the
waitlist. Waitlisted tickets are excluded from admissions/revenues.

## Local payment-reference reservations

Festapp owns reference issuance independently of BankSync ingestion. Activated
scopes use the private SQL registry in `eshop_payment_references/` in the existing
order transaction. Account aliases share canonical receiving identity; committed
symbols and form watermarks survive order deletion. Enrollment freezes receiving
identity and starts locked. See the [scope/import/activation runbook](../../../docs/operations/banksync/FESTAPP-PAYMENT-REFERENCES-2026-10-18.md).

## Pregenerated ticket visibility

Orders / Pregenerated and the Blueprint batch action require an enabled `ticket`
feature with `pregenerated_tickets: true` (default false). Configure it in the
ticket feature settings. The UI flag does not replace server permission checks.
A single eligible form is selected automatically in the batch creation dialog.

## Authenticated order detail

`get_order_admin_detail(order, occasion)` is the exact-order read boundary. It
checks `can_read_orders` against the stored occasion and returns ordered
snapshots separately from live ticket/item/place identities. Cancelled tickets
retain their last ordered snapshot from this order's history, while their
released seats never become current highlights. Detailed transactions, email
reporting and history retain their existing authorized readers.

`get_order_blueprint_view` checks the same order permission and the core's read
placement fingerprint in one statement snapshot. That fingerprint is neither a
permission nor a mutation fence. The reader returns saved schema-2 geometry and
canonical public resources; it never reserves inventory or prepares authoring
resources. `OrderPlacesView` resolves verified assets with the shared resolver
and uses only the viewer's public generic focus/highlight/hit interface.

`order_admin_placement_internal` owns the existing placement/ticket projection
and its unchanged fingerprint; the map reader does not rebuild unrelated form,
payment or email detail. `get_order_blueprint_view` accepts an optional
`p_known_layout_revision`. A matching revision omits only `layout` and
`resources`; occupancy and placement are always fresh and authorized. Existing
four-argument callers still receive complete drawing data.

One `OrderBlueprintCache` belongs to the Orders screen and retains at most three
immutable drawings and parsed documents, keyed by occasion and plan. It is
cleared on context changes/disposal. Controllers cache no other order's dynamic
seat facts. Every cross-order reuse requires a new authorized map response
confirming the exact revision. Revision/scope mismatches fail closed; changed
revisions replace the drawing, and late disposed-order reads cannot seed it.

`OrderContactController` owns the snapshot, contact draft, pending intent,
command/readback outcome and context lifetime shared by the standalone dialog
and order detail. `OrderDetailController` owns its session across all five tabs.
Contact edits use `OrderCommands.repairEmail`; save-only never
enqueues a message. A retained uncertain command can be verified explicitly
through `RecoverableOrderContactCommands` using its original request and UUID.
A confirmed command remains confirmed if cache activation or readback fails.

Local review setup and actual evidence are recorded in
[`order-detail-local-review.md`](../../../docs/plans/evidence/order-detail-local-review.md).

## Cash payments and payment deadlines

Cash is enabled by default in organization payment-method settings and inherited
by units. Explicit organization/unit disables remain authoritative. The cash
default forward repairs only inferred installation disables, preserving recorded
organization decisions; form checkout methods remain an independent selection.


`payment_providers/registry.sql` classifies builtin bank/cash and installed
online connectors. `payment_policy.sql` resolves a policy once during checkout;
`payment_info.data.payment_policy` stores its metadata and cash instructions.
Existing method/amount/deadline/bank columns remain authoritative. New timed
orders preserve their absolute deadline on repricing. `none` clears ordinary
and deposit deadlines and fences both queued and dispatched reminders. Only
historical rows without a snapshot retain the old repricing deadline behavior.

Cash checkout reserves capacity as an unpaid order and creates no bank reference
or online attempt. Confirmation never records money. Actual cash uses the
existing exact numeric ledger and the receipted `insert_manual_transaction`
command; unit/currency, lifecycle locks, pairing and paid transitions stay with
their existing SQL owners. The order operator command can update
`paymentDeadline` to an ISO instant or null, retaining its revision/receipt and
history. Cash cannot acquire a deadline.

`get_transactions_for_order` reads attached movements by order access and
projects allowed cash, bank setup, pairing and personal-history actions. Wider
statements require the existing account-admin read right through
`get_bank_transaction_history`; disconnection preserves membership/history but
removes bank write rights. CASH movements remain correctable by the actual
unit manager. The shared cash dialog keeps its draft during nested setup and
history navigation. The transaction foreign key restricts account deletion
instead of cascading away financial facts.

The cash-default forward repairs inferred policy disables only for the activated
`vstupenky.online` organization. It uses the policy writer fence and retains
explicit decisions, unit overrides and all other organizations’ stored policies.

## Discount codes and sold prices

`database/functions/eshop_discounts/` owns code definitions, revisions/audit,
quote validation, decimal largest-remainder allocation and atomic consumption.
The `discount_codes` occasion feature defaults off. The existing occasion fence
serializes feature saves against checkout; the finalizer checks current policy
and the quote fingerprint after admission/product locks, before payment.

`orders.data.tickets[].products[].price` is the sold **net** price. Its adjacent
`base_price` and `discount_amount` explain the price; `order_product_ticket`
contains the same explicit base/discount/net columns. No-code orders retain
their old amounts. Backfill reads stored sold JSON only; unknown historical
item amounts stay null. `order_discounts.snapshot` survives cancellation,
detachment and catalogue deletion and never restores a use on cancellation,
expiry or refund. Statistics group discount amounts by currency.

The existing order command identity includes the discount and fingerprint.
The same UUID replays the same order, price and consumption. Product repricing,
seat swaps and replacements of a discounted order are rejected by shared SQL
owners; contact/nonfinancial corrections, delivery, cancellation and refund
continue through their existing owners. Preprinted batches do not apply codes.
Waitlist registration consumes none; each acceptance explicitly supplies a new
code and uses the same finalizer.

Bank, cash and hosted payments use the ordinary payment engine with the net
amount. Discounted Fakturoid orders use its existing invoice preparation lease
and receipt for unknown-outcome recovery, and invoice the stored net lines with
the adapter's existing zero-VAT treatment. There is no second tax/payment engine.
Public quote responses disclose only totals and the selected public product
lines; definitions, audit and usage statistics require the typed organizer
predicates. Raw codes never belong in URLs or generic error logs. The one
deliberate export is form measurement: an applied, SQL-normalized code is
`ecommerce.coupon` on checkout and purchase events (see
[form dataLayer](../../../docs/integrations/form-datalayer.md)), so codes must
not contain personal data; the editor warns organizers about this.

The local forward is assembled with
`python3 automation/assemble-discount-codes-migration.py`; application and
activation are separate operational steps documented in
[the implementation receipt](../../../docs/plans/discount-codes-RESULT-2026-11-15.md).

## Customer order changes

The existing customer overview contains self-service; there is no parallel portal.
`CustomerOrderChanges` consumes the server's allowed-action/preview contract through
`customer-order-changes`. Its write token remains in memory, confirmation is explicit,
and uncertain retries preserve the same command UUID and proposal. The organizer's
form settings own the policy draft; only the ordinary form Save persists it.

`CustomerOrderRequests` belongs to the existing order detail and uses the independently
protected staff decision command. It never represents a request status as refunded
money. Shared SQL ownership, lock ordering and automatic/manual boundaries are
documented in `database/functions/customer_order_changes/README.md`.
