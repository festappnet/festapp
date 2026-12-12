# Forms (Dynamic Data Collection & Ticket Ordering)

## The Form Bundle (CRITICAL)

Forms are NOT simple definitions. `get_form_by_link` RPC returns a massive bundle:
- Form metadata + field definitions
- Products with dynamic availability (checked via `is_product_dynamically_available` SQL)
- Session `secret` UUID for spot locking

If a product isn't showing, check `is_product_dynamically_available` in SQL, not Dart.

The structural `ticket` field remains in the public bundle even when its
`is_hidden` flag is true. On that field the flag disables ticket issuance;
it must not suppress application price choices or participant fields.
Ordinary hidden fields and hidden catalog products remain excluded.

Application-only checkout accepts ordinary participation fee products without
requiring an admission (`spot`) product. Required participant product groups
must still be selected; neither an empty selection nor an optional add-on can
replace the required fee. Enabled or missing ticket containers retain the
admission-product requirement.

## Saved seat selection

Seat selection uses the form's saved `blueprint` association immediately after
ordinary plan/form Save, including preview. It has no independent publication
step; the form's existing availability settings control sales. See the
[plan association owner](../blueprint/README.md#saved-form-plans-and-existing-admissions).
Missing associations never render as a free-text seat field.

## Gotchas

- **Never hardcode field IDs**. Find fields by `type` or `data` attributes -- IDs are generated.
- **Two submit paths**: Registration -> `create_form_ws` RPC. Ticket orders -> `send-ticket-order` Edge Function.
- **`widgets_view/`** = runtime (user-facing). **`widgets_editor/`** = design-time (admin drag-and-drop). Don't mix them.

## Rendering Engine

`FormPage` calls `DbForms.getFormFromLink`, iterates `form.fields`, selects widget by `field.type`, collects data into `FormHolder`.

## Email suffix confirmation

Public email fields in both clients use the same offline
[IANA snapshot and update procedure](../../../shared/email/README.md).
After syntax/required checks pass, an unknown suffix requires explicit confirmation
of that field's current value before the ordinary submit action. Confirmation
never submits, is revoked by edits, and remains only in the current form session.
Visible ticket email fields follow the same rule. Login, reset and Google proof
remain outside this confirmation gate; manual web registration uses it.

## Before registration opens

One HTML document in `schedule.countdown_title` owns the complete presale page.
`presaleContent` is its application name, not another wire key. The **Obsah zavřeného formuláře**
section starts collapsed and combines **Před otevřením** / **Po uzavření**.
Each page uses a rendered preview with a pencil to edit directly in place.
Presale **Hotovo** returns to the preview without saving or resetting its native history.
Both panels remain mounted across selection and collapse. **Nastavení** starts collapsed
and contains email collection, heading, countdown and preview controls.
The preview uses the actual public `PresaleContent` with the administration system theme and natural height. Form branding is applied only on the public page.
View changes never alter HTML, flags or the parent dirty state. The form's existing Save owns persistence,
media preparation, original aggregate/product versions and command identity.

`design.presale_header` is `event_and_date`, `date` or `none`. New forms use
`event_and_date`; the heading reads the owning occasion title (form title as
fallback) and the existing localized schedule. It never writes dates into HTML.
Migrated forms explicitly retain `date` for countdowns and `none` otherwise.
Both clients route a header-only page through BEFORE_START. Empty/inactive
content without a heading falls back to the localized opening date.

`PresaleContentDraft` coordinates atomic timer/subscription slots and feature
flags. Its immutable state participates in the common rich-text engine's native
history, including Delete, Cut, text, paste and toolbar changes. Generic slot
insertion is hidden in this domain. Inert pasted HTML cannot activate collection.
Removal pauses new collection and Undo restores the exact prior state/position;
ending the campaign remains explicit and irreversible. The availability menu
focuses this same section instead of opening a second draft/dialog.

The retired `before_start_message` document is converted once by the explicit
operational converter, with a private archive under the form lock. It is never
read by current public renderers or written by current UI/MCP. The named
`form-presale-legacy-secondary` wrapper retains smaller, left-aligned secondary
content; its formerly inert interactive markers remain inert. An implicit
countdown is materialized at the end of the original primary fragment, before
any secondary content. A named system-title paragraph retains localized system
semantics for null legacy titles; intentional empty titles stay empty.

The archive has no direct API-role grants or public metadata projection.
`get_form_presale_archive` checks live form-author rights before returning only
previously hidden secondary content. Recovery is an explicit draft edit in the
expanded editor and uses the same Save/media owner. The installed-client ingress
rejects meaningful retired fields and unversioned protected changes; omitted/null
headings preserve the canonical key. See the [cutover runbook](../../../docs/plans/presale-content-editor-RESULT-2026-11-05.md)
for size preflight, migration order and the separate production authorization.

## SQL RPCs

- `get_form_by_link` -- complete form bundle for user rendering (includes session secret)
- `get_form_for_edit` -- form + fields + products + bank accounts for admin
- `create_form_ws` -- creates an administrative form; participant registration uses the order endpoint
- `update_form` -- updates form metadata
- `duplicate_form_to_occasion` -- copies form to target occasion
- `get_blueprint` -- loads blueprint seat map for form session

## Editor deletion

`get_form_for_edit` returns `can_delete` and `delete_blocked_reason` for each
field/product. Missing usage metadata keeps saved items non-deletable. The
editor stages explicit `deleted_field_ids` / `deleted_product_ids`; only the
existing form-save command applies them in `update_form_internal_v1`. Partial
settings saves never infer deletion from omitted fields.

The linked `spot` product group is the structural primary offer, even for
application-only forms with ticket issuance disabled. It and its parent cannot
be removed, hidden or demoted to an ordinary group. At least one visible variant
must remain; names and prices stay editable. The editor protects these controls
locally, and SQL rechecks the invariant atomically for form and catalog saves.
Form creation and both copy commands validate this invariant before returning.
Creation adds a new `spot` group with one starter variant for the new form, so
a draft never shares another form's stock or orders. A form that binds the
occasion's seating plan instead uses the `spot` group with the most
visible seat and capacity assignments from that plan. The lowest group ID
breaks ties. A plan without a visible bound admission product gets a fresh
group. Changing the seat selector keeps the form's existing product groups.
An editor can add an existing group explicitly to share its product IDs, stock
and limits across forms.
Copies canonicalize hidden primary child selectors to visible and omit empty
hidden primary selectors. Seat-selection mode already suppresses these selectors
in both clients; persisted visibility must not encode that presentation choice.
Catalog mutations lock the affected forms before products so concurrent variant
deletions cannot each remove the other's last remaining option.

Save checks current answers and current order products (including cancelled
orders), blueprint spots, inventory links, and shared product groups. Removing
a ticket container includes its nested fields; removing a product field also
removes its unused products. The form row lock coordinates save with order
creation and response editing; product/type locks protect concurrent FK links.
Historical snapshots alone do not block deletion; order history remains intact.
A rejected save rolls back every change and leaves the editor draft intact.

## Editor draft actions

The form, settings, and design tabs use `EditorActionBar`: Save and Discard
changes are disabled until editable values differ from the loaded baseline.
Discard confirms, reloads the tab, and never pops the administration route or
invokes its close callback. Model snapshots include nested fields, products,
and staged deletions. Child editors report changes to refresh the action bar;
plain text fields also use the surrounding Form's change callback. HTML drafts
that are still open are included via `HtmlSaveCoordinator.hasActiveDraft`.
Keep model getters free of writes so rendering defaults does not create edits.

## Single-application form

When both the ticket and blueprint features are disabled, the editor hides the
order-quantity setting and saves `max_tickets: 1`. Read-only inspection hides it
too. Ticket-enabled or blueprint-enabled occasions retain the quantity editor.
Feature checks use the form's owning occasion, including isolated setup drafts.
Email authoring examples use a single application and its price in this mode;
blueprint-enabled applications and ticket orders retain the multi-item sample.
The build-time generator owns the canonical single-item email markup.

## Global ticket order limit

`MAX_TICKETS_PER_ORDER=20` in `automation/project.conf` is the technical ceiling
for every order, including editor-created orders. Individual forms may choose
lower limits. `apply_config.sh` generates the Flutter/public-client cap; values
above it cannot be typed into the form editor and old oversized settings are
clamped when read. SQL rejects oversized form settings and order payloads before
creating any tickets. To change the ceiling, run `apply_config.sh` and
`python3 automation/assemble-ticket-limits-migration.py --output supabase/migrations/<timestamp>_global_ticket_order_limit.sql`; ship the resulting SQL
and both clients together. After the initial migration is deployed, publish a new
migration for later cap changes instead of rewriting the deployed migration.

## Participant capacity and waitlisted orders

Capacity counts DISTINCT eligible `eshop.tickets` through existing
order_product_ticket links, including unpaid regular orders. Waiting tickets and
storno do not consume occupied capacity. There is no person ledger or backfill. `participant_capacity=NULL` preserves unlimited registration. Forms with an enabled blueprint feature and an attached blueprint cannot enable
this limit or waitlisting. A stored blueprint is retained but ignored when the
occasion blueprint feature is disabled. Form saves preserve omitted
settings; removing a limit uses an explicit NULL. Live waiting tickets or offers
block disabling waitlisting, removing the limit and switching a form to a blueprint.
Enabling blueprint editing preserves ordinary sales and detaches inactive retained
bindings atomically. Organizer-managed seating is a complete operating mode;
waiting/offered admissions remain in their existing lifecycle. Configuration and
placement use the shared [seating transition contract](../blueprint/README.md#existing-admissions).
Only explicit cohort publication activates seat sales and replaces participant
capacity with reviewed seat/standing supply. Every materializer rejects seatless
addressed admissions after publication, including stale and editor payloads.

The server bundle owns `capacity` and `registrationMode`. Public availability
subtracts eligible tickets, valid offer slots and the priority of active waiting
tickets. Expired offers cease holding capacity even before the bounded cleanup
job runs. Clients must use the snapshot rather than calculate availability.

Waitlisted orders collect contact answers and waiting tickets with their own
answers, without sale products or payments. Waiting tickets are not valid
admissions and have no ticket symbol. Acceptance reuses their ticket IDs. Editors explicitly confirm offers of a number of places. A personal
link opens a prefilled form; only its explicit submit accepts selected tickets
and currently available products. Offers hold person capacity only. The same
per-order person ceiling applies to both modes. See the
[implementation contract](../../../docs/plans/form-capacity-waitlist-plan-2026-10-13.md).

## Payment and reminder defaults

Each form inherits the occasion's Form feature unless an explicit override is
stored. `forms.deadline_duration_seconds = NULL` inherits the feature deadline
(default 7 days); zero is an immediate deadline. This resolves when creating a
payment or recalculating its deadline, without rewriting existing deadlines on
settings saves. In `forms.data`, absent/null `is_reminder_enabled` inherits the
feature (default true), while explicit false/true overrides it. Absent/null
`reminder_interval_seconds` inherits the feature (default 1 day). Clearing a
form override restores inheritance, so subsequent occasion changes apply.
The Form feature itself must remain enabled for reminders to send.

Both reminder queueing and send-time eligibility honor the same enablement
precedence, including deposit reminders. Queue timing uses persisted per-form
and per-occasion values; the legacy interval argument on
`queue_payment_reminders` remains callable but no longer overrides them.

## Customer order overview

Waitlist registrations, offers and resulting orders share one stable customer
URL: `/order?order_id=<root>&token=<view>`. Form-based and hash capability URLs are not accepted. The same root token is reused by every order
email, including split children. Query capabilities are protected by no-store,
no-referrer and noindex response headers; never log or persist them in clients.

The page reads `get_customer_order_overview` through POST RPC without offline
storage. While visible it refreshes every 30 seconds and immediately after
returning to the tab; unchanged content keeps its DOM and there is no refresh
button. Leaving the page cancels polling and ignores pending responses. SQL allowlists current payment facts, matched transaction dates/amounts,
and recorded history transitions and item/price changes. Private transaction
metadata, admin notes and raw history payloads are never returned. Timeline
entries are historical observations; the current payment status distinguishes
paid deposits from fully paid orders.

View access permits reads only. Accept/decline and waiting withdrawal retain
their existing write capabilities on `/order?waitlist=1`. The
orders grid opens the same view URL through authenticated
`get_order_overview_admin_context`, which checks order-view permission before
`customer-order-access` opens or initially creates the root's encrypted source.
It never rotates a token or sends a standalone email. Expired/revoked sources
are not replaced. `ORDER_OVERVIEW` is retired from the template catalog.

The journey migration is `20261015210000_customer_order_journey.sql`, assembled
from `order_overview.sql` and `order_overview_admin.sql`.

Use `python3 automation/assemble-order-overview-migration.py --check` for source
parity; do not regenerate the published capacity migration for this follow-up.
See [implementation and targeted evidence](../../../docs/plans/order-overview-waitlist-follow-up-implementation-2026-10-15.md).

## Public URL ownership

SQL `public_links/registry.sql` owns current and historical public slugs. New
items with a blank slug receive an independent cryptographic 8-character code.
Explicit changes use lowercase ASCII letters/digits and single hyphens, up to
80 characters; unchanged legacy links are retained exactly. Domain commands
reserve URLs atomically with writes and receipts. Reservations survive deletion
as tombstones. Aliases resolve to stable IDs under the existing permissions.

Settings keep a separate server-confirmed link baseline: Copy uses the saved
public URL, while an unsaved proposal is plain text. Loaded aliases replace the
URL without adding history or discarding query/capability fragments. Unknown
aliases require an online resolve. Occasion copy locale is captured once and
persisted in the command/draft; SQL alone owns the localized copy title.

Existing cross-tenant occasion duplicates keep frozen tenant-scoped ID bindings.
New writes cannot claim those slugs; canonical links and titles are never bulk renamed.

Veřejné vložení formuláře používá stejný checkout. URL, integrační varianty,
bezpečný protokol a limity obnovy vlastní
[embedded checkout contract](../../../docs/integrations/embedded-checkout.md).

## Selection validity

Choice fields must have at least one nonblank string option. Editor validation
retains the draft and marks the field; the form-save SQL validates the same
contract transactionally. Partial settings saves do not revalidate omitted
fields. Public readers tolerate legacy missing options so one malformed field
cannot turn the whole form into an unavailable page.

## Contribution settings by currency

The ordinary field draft saves configuration in `form_fields.data.contribution`.
Fixed settings without `currencyProfiles` keep their shared amounts. Splitting
them into profiles preserves the effective values for the other active currencies.
Once profiles exist, a currency without an entry uses the standard fixed
suggestions until an organizer saves a profile for it. Opening or trying a
suggestion leaves the field draft unchanged. Confirming the settings updates the
draft, and the normal form save persists it. Checkout and SQL resolve settings by
the order currency. Completed orders retain their recorded contribution.

## Admin authoring: canonical UI/MCP path

Public runtime form submission remains a separate lifecycle from administrative
editing. Admin reads share `get_form_editor_bundle_internal`; MCP uses its
related-only projection through `get_form_for_authoring`. Catalog rows use
`get_order_catalog_counts_internal` after paging. Order counts follow the
relational form in the saved occasion. The editor and deletion guard use
`get_form_usage_rows_internal` to block deletion while any relational or
historical UUID reference remains.

`manage_form` delegates to the existing create/save/copy/delete client-sync
commands and their receipts. It creates no second receipt or transaction owner.
The receipt freezes the authoritative authoring snapshot; Flutter adopts it and
updates the draft baseline without reloading the full editor. Cached unrelated
product choices retain their original versions. Current clients must supply
original form/product/type versions; released public RPC signatures remain
compatibility boundaries on those same domain owners until client upgrade.

Both UI and MCP use `forms.write` from the canonical `can_author_forms` rule.
Catalog reads include actual form authors without granting access to customer
orders. Copy rechecks both source and target permissions, including source MCP
consent; replay never bypasses current authority. Explicit scopes require a new
user grant and do not widen older grants.

MCP supports list/inspect/paymentOptions/create/save/duplicate/delete, basic
fields and existing product-type references, capacity and waitlist configuration.
`settings` is the shared narrow patch for reminders, communication tone, payment
method selection/message, VS policy, design and sale schedule. Omitted keys
preserve stored values; explicit null removes a known override and restores
inherited/default behavior. Null sections reset only their known keys, preserving
lifecycle flags such as `sale_preparation` and metadata owned by other modules.
Schedule instants require explicit timezones; SQL checks their actual order.

`form_settings.sql` owns metadata normalization, patch semantics and validation.
Admin reads and saves also adopt historical root-level start/end dates into
`schedule`, matching the runtime's nested/root precedence and retiring the root
aliases. Released date spellings become explicit instants under their existing
runtime interpretation; new patches still require ISO with a timezone. Clearing
a schedule cannot resurrect a retained root date. The public runtime's read
fallback remains intentional for unsaved legacy records; remove it after those
records and clients have migrated.
Current Flutter drafts send a known-settings snapshot (including null resets),
never an opaque metadata replacement. Released clients may still send full
`data`; that boundary normalizes historical arrays and passes known settings to
the same owner. Retire this boundary after client upgrade. Mixing both transports
is rejected. MCP accepts no arbitrary form data, public key or URL writes.

`get_form_bank_accounts_internal` owns the editor and MCP bank choice projection.
`forms.paymentOptions` requires current form-author rights and forms write consent;
it returns linked non-cash accounts, the persisted Stripe recipient for an explicit
live/test environment, and current configured/available methods. Reads are bounded
to 100 accounts / 1 MiB. Bank management, Stripe onboarding and live activation
remain separate operations. Selecting a method delegates existing same-unit and
payment compatibility validation; temporary runtime restrictions do not erase the
saved selection. VS settings change only future allocation policy, never issue a
reference or rewrite existing orders. Reminder changes reuse the existing queue
owner, not a new sender. Authoring patches are bounded to 128 KiB.

The full inline product/type aggregate uses the same form Save, original child
versions and explicit deletion lists as Flutter. Current field settings include
age limits/warnings, ID-document expiry labels and ticket surcharge visibility.
An invalid child rolls back the entire aggregate; historical purchased amounts
remain owned by the order ledger.

Saved public links have explicit `forms.publicLink` / `forms.setPublicLink`
intents, returning a slug and encoded public path rather than an access UUID.
Writes reuse the form receipt and canonical allocator/history. Generic authoring
DTOs still omit public keys/links; replay returns the saved slug, not a fresh read.

Administrative orders and offer acceptance preview the actual command in a
rollback subtransaction (including invoice/email gating), then confirm its
actor-bound hash under the same parent locks. Inputs, saved form/product facts,
price and receiving-account details bind the decision. Preview may advance SQL
sequences; it persists no order, receipt, notification or email. Creation delegates
the single existing command/receipt. The released checkout signature is a thin
facade on that same core, preserving historical request hashes. Scope and current
rights are checked before replay; expired commands cannot allocate another order.

Waitlist proposal/detail/send/cancel/decline/withdraw and confirmed acceptance use
existing waiting tickets, offer slots, FIFO/capacity calculations and receipts.
The proposal's private projection pages before JSON aggregation; the UI's released
unpaged reader uses that same owner. MCP pages by order ID while FIFO suggestions
remain global. Acceptance keeps the original waiting ticket IDs. Public customer
registration/capability access keeps its own supported boundary, not an admin
simulation.

Both UI and MCP call the same Edge coordinators and globally gated queue. The
acceptance payload consists of one intent plus its ordinary `orderDetails`;
combining an independent replacement or admin order is rejected. Existing
capability preparation is shared, and a typed scope check precedes it. Service-only
administration wrappers recheck the stored hierarchy and live authority in the
write transaction. Tokens, sealing material and customer capabilities are never
returned through MCP.

Confirmed seat orders, form orders and administrative offer acceptance share
invoice preparation. Fresh confirmed receipts carry the existing
`leased_keep_pending` policy, so a durable lease fences the first invoice POST.
After an uncertain dispatch, retries perform lookup only. Original pending receipts
without that proof remain lookup-only too. The same preparation table and owner
serve these cases; there is no second invoice ledger. A pending/closed result
always refers to its original committed order. Admin tools create bank/invoice
orders and do not charge a card or refund money; customer online payment remains
the existing public checkout journey.

## Form appearance

`data.design.theme_mode` accepts `system`, `light`, or `dark` through the shared
settings owner (including MCP). Missing/null values follow the visitor's device.
The design editor saves this with its normal draft; it never changes the admin's
personal theme. Both public clients apply the appearance locally to the form;
JavaScript restores the personal preference and previous theme styles on exit.
The forward migration is `20261031191700_form_design_theme_mode.sql`.

## Sale opening notifications

`database/functions/sale_opening_notifications/` owns one campaign per form,
verified contact subscriptions and hashed purpose capabilities. These records
never create an order, ticket, reservation or waitlist entry. Authoring stores
only `data.sale_opening_notifications.enabled/collection_paused`; the existing
schedule remains the sole clock and the form aggregate remains the sole settings
writer. Released full saves preserve the new configuration when omitted.

The presale HTML document (`schedule.countdown_title`) owns component order.
`form-sale-opening-notification` and `form-countdown` are registered atomic HTML
slots in the common HTML editor. Removing the subscription slot pauses collection;
it does not revoke existing subscribers or silently reinsert the slot. Both
public readers hydrate once after sanitization and preserve content when the
countdown is hidden. Personal action links use fragments, memory-only bootstrap
capture and explicit POST unsubscription. A GET never unsubscribes.
Subscribing activates immediately without a confirmation email. Disabling
`enable_countdown` hides the timer; the explicit presale heading owns date visibility independently.

The minute maintenance job uses live availability and regular/blueprint mode,
with at most 100 new launch intents per tick. Collection pause preserves the
notification commitment; ending cancels it even after fanout has completed.
A first observed opening fixes a 24 hour window, bounded by the schedule end.
The existing queue rechecks scope, subscriber version, expiry and availability
at its final send fence. Unknown provider outcomes are never blindly replayed.

Subscriber contact reads use `can_read_sale_opening_subscribers`, the same
contact rule projected as `forms.sale_opening_subscribers.read`. Authoring rights
alone do not grant PII. Pending contacts expire for verification after 24 hours
and are removed within seven days; closed contacts and encrypted token sources
are removed after 30 days by bounded retention sweeps, preserving anonymous totals.
Unsubscribe capabilities have no separate calendar cutoff: campaign/subscription
lifecycle and contact deletion revoke them, so moving a future start cannot
remove the unsubscribe path. Queue audit/unknown outcomes retain the existing
email retention policy.
Form/occasion copies start disabled and never copy campaigns or contacts;
aggregate deletion cascades their removal and makes old intents invalid.

The additive migration installs the new cron inactive. Production activation,
provider credentials and release are separate operations. See the
[local execution evidence](../../../docs/plans/sale-opening-notifications-RESULT-2026-11-04.md).

## Cash reservations and deadline policy

The existing per-form payment picker stores one canonical `data.payments` choice.
Cash-only means `cashEnabled=true`, `bankEnabled=false`, no provider bindings;
`cashInstructions` is plain text (up to 1000 characters). SQL rejects mixed cash
methods and mandatory Fakturoid invoicing. A missing account never selects cash.
`payment_deadline.mode` is `inherit`, `custom` or `none`; only
`deadline_duration_seconds` stores a custom duration, including zero.

The versioned form command owns normalization and `payment_selection_intent:
'replace'`. Modern editors declare explicit selection changes; omitted fields
are retained and conflicting older full saves fail with
`PAYMENT_CLIENT_UPDATE_REQUIRED`. Public form/order reads and checkout declare
`cash_reservations` and `no_payment_deadline` in `client_capabilities`. Released
RPC signatures delegate to those readers with no capabilities and refuse new
unsupported instructions. Setup, MCP, duplication and waitlist conversion use
the same settings/finalization owners. See the [payment contract](../eshop/README.md#cash-payments-and-payment-deadlines).

The web embed uses the shared page context and update policy in
`web_client/src/runtime/`. `EmbedBridge` composes the validated channel, layout,
measurement transport and `EmbedTheme`; the public step, price and scroll
helpers retain their existing callers. `FormMeasurementSession` remains the
measurement policy owner. The host projects the existing price widget and
never computes an order total. Flutter has no embed presentation variant.

## Discount quote at checkout

The `discount_codes` occasion feature reveals the collapsed discount entry in
Flutter and the public web client. Missing/off is also denied by SQL. Clients
only display `quote_order_discount` totals and lines, then send its opaque
fingerprint in the existing order payload; they do not calculate a percentage
or reserve a use. Selection, price, code revision or policy changes require
another review. The web controller deliberately retains a stale fingerprint
until explicit removal/revalidation so a skipped preview cannot silently charge
an undiscounted price. Successful acceptance clears the draft code; another
waitlist acceptance must enter it explicitly.

The customer's existing email overview link shows the granted code and original
sale breakdown, including after feature suspension. A cancelled order labels
that breakdown as historical and displays its current payment balance separately.
Commerce review/payment events project SQL net lines, and SQL conversion facts
use those same sold amounts. Checkout and purchase events carry the SQL-issued analytics reference as
`ecommerce.coupon` and the per-unit amount as item `discount`. Financial semantics,
refunds and immutable snapshots are owned by the
[Eshop contract](../eshop/README.md#discount-codes-and-sold-prices).


Unknown discounted submission outcomes expose an explicit retry action. It
resends the frozen original payload and retains the existing command/client
identity, without a new quote or reservation preflight. Missing pending identity
or a changed principal fails closed instead of allocating a replacement UUID.
Flutter also freezes the confirmed quote outside the review builder; invalidating
a form draft cannot remove a discount from an already confirmed request.

## Form bank account selection

The editor's linked-account projection permits selection without bank management
access. Management capability only gates navigation to organization bank settings.
Currencies come from visible fields and visible products with price > 0; trim
currency codes and ignore blanks. Explicit accounts must support all of these
currencies; organization order resolves each payment currency separately.

The picker sets both `definition.bankAccountId` and `bankAccount`. Serialization
keeps the existing `bankAccount?.id` behavior: an unchanged unlinked account
serializes as NULL, restoring organization order on save. Selecting organization
order also sends explicit NULL. A linked account with a currency mismatch remains
selected until repaired; saving an open form with paid products also runs
`validate_form_payment_configuration_internal` and may reject it with
`PAYMENT_CONFIGURATION_INCOMPLETE`. An ineligible explicit account cannot fall
back when new instructions are issued (1018). Existing issued references retain
their account. No bank management RPC is needed for form authoring.
