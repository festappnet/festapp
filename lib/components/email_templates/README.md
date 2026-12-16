# Email Templates

## 3-Level Inheritance (CRITICAL)

```mermaid
graph LR
    O[Occasion] -->|fallback| U[Unit] -->|fallback| Org[Organization]
```

Most specific wins. This applies to both template content AND banners/wrappers.

## Split Brain: Content vs Design

- **Content** (subject, body): `email_templates` table
- **Design** (banner, layout): `email_wrappers` table with `{{content}}` placeholder

Banner upload uses the receipted `manage_email_banner` command. Its domain owner
regenerates wrapper HTML, and SQL returns stored, inherited and effective banner
state. The card consumes that snapshot without rebuilding inheritance.

## Structured organizer messages

The shared composition contract in
`packages/festapp_contracts/email-composition-blocks.json` covers invitation,
information and arrival instructions. Newsletter and buyer notice commands
authorize their own templates, audience and sending workflow. The organization
switch `EMAIL_COMPOSITION_ENABLED` enables authoring of structured drafts.

The Edge functions normalize and seal the structured fields alongside the
existing draft content. Preview and delivery use the same presentation blocks
and selected wrapper. Newsletter retains ownership of public links and
unsubscribe. Buyer notices retain their existing restrictions on authored
links and recipients. Organization settings and existing wrappers determine
the presentation context. Order and waitlist messages use the shared
presentation helpers with domain-generated content and links.

The newsletter editor also renders the draft as it is being edited. The scoped
`renderDraft` command resolves the sender, permitted images and inherited
wrapper without selecting recipients, saving the campaign or issuing a send
confirmation. The explicit review still validates the saved draft and its
audience before sending.

The template picker uses miniature renders with the current palette and the
same verified organizer context as the draft. It shares the inherited wrapper,
safe substitutions and rendering path used by authored email. A sample action
in a template tile has no destination.

## Global order defaults

`database/seeds/order_symbol_email_defaults.sql` owns the five global order
messages. Confirmation, update, reminder and payment-received content use
`{{balanceReasoning}}` so free orders, deposits and remaining balances use the
producer's actual payment state. Never replace it with unconditional payment
instructions or example organizer/site text. Imported global copies can share a
code; the seed synchronizes their content while retaining IDs and scoped overrides.

## Editor visibility

`get_all_email_templates` explicitly lists editor-supported codes. Order templates
are always eligible; waitlist templates additionally require an enabled waitlist
on a capacity-limited form in the requested scope. App/account templates require
organization `IS_APP_SUPPORTED=true`. The standalone `ORDER_OVERVIEW` template,
internal team messages and unknown codes stay hidden. Adding a stored template
alone never enables it. Sender resolution and stored content are unchanged.

## Sending Emails

`send-custom-email` validates the editor, resolves content through
`get_email_template_and_wrapper`, substitutes `{{var}}` values, encrypts the
rendered snapshot and enqueues it in `public.email_messages`. Its
`enqueueAndAwaitEmail` adapter waits for canonical provider acceptance.

Only `process-email-queue` sends through SES after the global SQL quota/rate/pause
and fenced-send gates. Diagnose rendering/authorization at the producer, queue
state and worker wakeups at the canonical queue, and delivery/bounce/complaint
receipts at `email-provider-events`. An accepted or compatibility `sent` response
does not prove mailbox delivery. See
[the SES queue guide](../../../docs/setup/aws_ses.md).

## SQL RPCs

- `get_entity_email_templates` -- fetches templates with inheritance resolution
- `manage_email_template` -- compare-and-set save/reset with one durable command receipt
- `manage_email_banner` -- compare-and-set banner save/reset and authoritative snapshot
- `get_email_template_catalog` -- bounded summaries or one full effective template
- `get_email_template_preview_context` -- permission-bound saved template/wrapper for synthetic rendering
- `update_email_template`, `delete_entity_email_template`, `update_entity_email_banner` -- supported released-client entries and the single existing persistence owners; current editor calls only the receipted adapters
- `get_email_template_and_wrapper` -- resolves template + wrapper for sending

## Waitlist messages

`waitlist_confirmation` and `waitlist_offer` use this same inherited resolver,
wrapper and editor. SQL creates their intents atomically with registration or
offer slots in `public.email_messages`. The producer encrypts the capability
source; the queue renderer resolves the committed order symbol and trusted
organization `DEFAULT_URL`. Raw tokens never enter order data, Client Sync,
delivery status or history. Links carry them in URL fragments, with tracking
disabled and referrer/cache protection.

Confirmation has no payment information. Offer templates explain that products
are chosen according to availability during explicit acceptance. Their renderer
uses current pending places; the existing send gate invalidates a cached snapshot
after partial acceptance and sends only after re-rendering. Expired or cancelled
offers fail the canonical intent-validity gate before any provider call.
An editor preview resolves the same template/wrapper without issuing tokens or
creating offers. Acceptance uses the ordinary order confirmation/ticket flow.

## Stable order overview link

The first confirmation includes a read-only overview link. All subsequent order
emails, including payment, update, reminder, cancellation and ticket delivery,
reuse the root order's encrypted source and token. Split orders share that root
link. Rendering does not rotate revoked/expired capabilities. Formless orders
have no public form route and omit the link.

There is no standalone `ORDER_OVERVIEW` email. Its historical rows remain for
history, but the template catalog excludes the code, its enqueue RPC is retired,
and the send-time intent gate rejects old queued messages. The access endpoint
never sends mail or rotates the link. The overview action belongs to the
`fullOrder` component, or can be inserted explicitly with `order_overview_button`. A custom template without either does
not receive an appended link, including cancellation templates. Authored wrapper
slots and links remain part of the chosen wrapper design.

## Authoring and generated examples

Communication tone is defined by `packages/festapp_contracts/communication-tone.json`.
`automation/generate_communication_tone.py` produces the SQL, Dart and TypeScript
adapters; web uses the same TypeScript module as Edge Functions. They resolve an
explicit form/draft setting, then the organizer setting, then the platform default.
Persisted form metadata and setup previews use the generated SQL resolver. Shared
contract cases verify the same behavior in all runtimes, including invalid values.

`_shared/emailCommunication.ts` owns introductions for all five global order
templates. Delivery and generated previews insert the same `orderCommunication`
HTML block. Payment presentation consumes the same resolved tone. Waitlist wording is generated from `packages/festapp_contracts/waitlist-email-copy.json`
for SQL delivery/offer previews and TypeScript offline examples; the preview generator
does not parse SQL source. Neutral messages need no artificial formal/informal wording branch.
Scoped custom prose, formatting and custom payment instructions are preserved;
only inserted dynamic blocks adapt to tone. The editor's scenario selector affects
preview state, while form/organizer settings control actual delivery.

`packages/festapp_contracts/email-variables.json` owns every supported template's
canonical variables, value kinds, HTML/scalar distinction and repeatability.
`automation/generate_email_variables.py` generates the TypeScript and Dart catalogs.
The Flutter adapter supplies localized descriptions. Order identity is assembled
by `orderIdentityValues` using only `orderSymbol` and `occasionTitle`.
The forward data migration converts existing scoped/global templates, wrappers
and draft overrides; storage constraints and the delivery guard reject retired
placeholders. There is no runtime alias conversion. See the
[cutover procedure](../../../docs/operations/email-template-variable-cutover.md).
Delivery and preview substitute once, so a token-looking event title
cannot trigger another substitution. The existing shared money/date formatters,
order overview, payment presentation and capability-link owners remain the source
for their respective values; the catalog does not recalculate business facts.
Producers pass raw scalar values; the shared delivery renderer escapes catalogued
text/URLs for HTML while leaving subjects plain and generated HTML blocks intact.
Order overview rendering escapes its raw customer/product fields itself. Preview
adapters must not pre-escape those same fields or maintain a second substitution loop.

Email authoring uses native Super Editor action-tag composition and atomic
placeholder objects. The explicit variable chooser follows its toolbar button,
so an expanded or offscreen document selection cannot hide it; typed `@` queries
still follow the caret. Every variable exposes an information action, including
empty block previews. Inline actions use the editor's native tap delegate because
inline widget gestures do not receive document taps. The editor serializes them only as existing `{{code}}`
substitutions. Preview data and editor metadata never enter the saved HTML.
The portable rules and preview composer live in `festapp_core/email_templates.dart`;
localized authoring labels remain in the Flutter adapter. Required overview actions
are also shown as read-only generated content inside the editor, in the
component slot selected by delivery. Only genuine leading/trailing additions
appear outside the authored document. They follow the same wrapper/body
deduplication as delivery and never enter the saved draft.

Payment-state presentation is owned by `_shared/orderEmailPresentation.ts`, used
by both actual order email producers and the preview generator. Synthetic
scenarios select payment facts, not separate wording or payment-state branches.
A zero-price scenario uses the canonical zero-order explanation. Authored fixed
text is preserved verbatim; templates that need conditional payment instructions
should use `balanceReasoning` (Stav platby). The confirmation `amount` is the full
order total even when a deposit is requested; payment-received `amount` is the
received amount.

Preview HTML is generated from production pure renderers, using synthetic inputs
in `automation/fixtures/email_preview/order.json`. Regenerate from the repository
root with:

```sh
deno run --frozen --lock=supabase/functions/deno.lock --allow-read --allow-write=assets/email_templates,supabase/functions/_shared automation/generate_email_preview_examples.ts
```

Use the same command with `--check` and without `--allow-write` to check freshness.
`automation/test_all.sh` runs that check once with Edge Function validation.
The versioned asset records a deterministic source digest, not a generation time.
The small scenario matrix uses actual email languages (cs/en orders and cs waitlist)
and relevant producer scenarios. Order amounts, product groups and payment text
come from one fixture. The occasion ticket feature also selects ticket versus
application headings, using variants generated by the same production
`generateFullOrder` renderer. For inline bank-transfer QR previews, the existing
`authoringContext` action renders a nonpayable sample PNG using the delivery
artwork renderer and the current example's title, amount and account. The
template catalog permission check also applies to this request. Payment examples use configured form accounts linked to the
scope's unit, followed by unit-account examples supporting the sample currency.
The endpoint reads these through the service-only public
`get_email_authoring_payment_accounts` RPC; the private `eshop` schema stays
unexposed through PostgREST.
The permission-gated metadata includes only the account number, formatted IBAN
and supported currencies. The deliberately nonpayable model remains a fallback
when no matching account metadata is available. Generated context slots keep the
payment prose and card markup owned by the delivery renderer.

The received-message preview loads the actual inherited wrapper and runtime
sender address through the read-only `authoringContext` action of the existing
`send-custom-email` function. The caller's JWT must first pass the existing
`get_entity_email_templates` catalog permission gate; wrapper resolution uses
only the returned hierarchy. This action cannot enqueue mail, read orders or
issue capabilities. Metadata failures keep the draft and offer retry rather
than presenting an invented sender or claiming an unwrapped body is complete.
Deploy this backward-compatible function action before the web client.

Preview composition follows delivery: substitute authored content once, apply
the resolved wrapper once, then fill its first explicit overview slot. Explicit
links in either content or wrapper suppress duplicate additions. Completion
never reserves a fallback or appends an action to an otherwise complete custom
body. Inserted actions inherit the surrounding card or wrapper padding. Email
content uses its own typography rather than the application's font, and empty
fixed-height spacers retain their canonical height. The current app theme only
adapts presentation colors. The resolved wrapper's banners load through the
existing canonical image delivery path, including inherited banners. Only
exact wrapper image sources on approved canonical asset hosts opt into this;
other remote images, tracking pixels and CID attachments remain inert
placeholders. Flutter and individual mail clients may differ in unsupported
CSS or available fonts.

Production action HTML belongs to `_shared/emailActionLink.ts`; completion belongs
to `_shared/emailContentCompletion.ts`, including the current order-card slot.
TS and Dart completion use identical generated fixtures to prevent missing or
duplicate opted-in overview links. There is no standalone ORDER_OVERVIEW template.

## Ticket delivery block

`TICKET_ORDER_PAYMENT_DONE` supports one reserved `{{tickets}}` block in its
HTML content. The queue renderer supplies simple CID PNGs for `inline_qr` and
`both`; PDF mode and payment notices leave it empty. An older inherited template
without the block receives it at the end of its content, before the inherited
wrapper. Duplicate blocks are rejected on save and rendered only once defensively.
The ordinary template text owns all event, product and seating information.
Payment notices, ticket messages and ticket previews share their payment-content
substitutions, while order confirmation retains its own content.

Inline PNG disposition and CID metadata survive the encrypted prepared snapshot
and reach SES unchanged. Legacy snapshots without metadata remain PDF attachments.
A retry reuses that snapshot; changing the event affects only later preparations
or an explicit new resend. No QR URL, additional ticket identity or send path is
introduced. Real Gmail, Outlook, Seznam and Apple Mail delivery checks remain a
separate release gate requiring approved test mailboxes.

The ticket-delivery preview reads its permission-checked template context once
through `get_occasion_setup_email_preview` and uses these same generated examples,
composer and received-message component. Count and delivery-mode changes render
invalid sample QR widgets and PDF attachment names locally, without calling an
Edge Function or preparing PDFs. Draft template changes invalidate the context.

## Canonical UI/MCP authoring contract

`DbEmailTemplates -> EmailTemplateCommands` and MCP use the same
`manage_email_template` / `manage_email_banner` commands. The original SQL
snapshot token is mandatory, including when no override exists. It fingerprints
the effective row and target override identity; returning to identical content
is an equivalent state, not a separate historical version. Banner tokens also
include inherited banner/wrapper state. A stale token returns a receipted 409;
UI keeps the draft, and MCP reports a reload-required conflict. A timeout reuses
the original UUID, token and payload through the existing durable command journal.
Receipts precede hierarchy locks; live rights and stored tenant/organizer bindings
are checked before replay and again after locking. No email is enqueued.

The template resolver and editor visibility remain owned by
`get_resolved_email_template` and `get_all_email_templates`. Source labels and
snapshot tokens come from `get_email_template_state_internal`; the adapter never
reconstructs inheritance. Ticket-block validation for ordinary saves and setup
draft overrides has one owner, `validate_email_template_content_internal`.

The read-only `authoringPreview` action of `send-custom-email` calls the same
production `renderEmail` function as delivery. Its frozen synthetic scenarios
are generated together with the Flutter asset by
`automation/generate_email_preview_examples.ts`; `_shared/emailPreviewScenarios.json`
is a generated deployment artifact, not a second source. The action accepts only
a scenario/scope, never a recipient, order ID, arbitrary substitutions or draft
HTML. The authenticated SQL reader binds the exact delegation hierarchy before
returning content. No order, bank, queue, provider or capability creation is used.
The Flutter editor may additionally overlay its permission-checked occasion
product examples; MCP deliberately uses frozen synthetic facts. Shared cases
cover languages, currency/payment states, substitution and inherited wrappers.

Cancellation authoring opens with a plain confirmation. The financial examples
use the catalog products and their currency when available. The settlement card
appears at the authored `{{cancellationSettlement}}` slot. When a custom template
omits it, the shared renderer supplies the cancellation scope, balance and next
steps. Actual order previews and delivery read the canonical settlement snapshot.

The three old public mutation signatures remain for already released clients.
They contain the same existing domain persistence used by the new commands,
not another business engine. Remove their public grants only after all supported
clients use the receipted commands; setup finalization still calls the banner
owner within its own atomic receipt. Occasion copy/setup initialization and
occasion deletion retain their distinct aggregate transactions. They do not
become interactive per-template receipts or nested commits.

Local stage-3 evidence and the exact cutover ledger are in
[the checkpoint](../../../docs/plans/admin-mcp-canonical-checkpoint-2026-10-23.md).
Production requires the additive SQL migration before activating the new Flutter
client, Edge action, MCP issuer and consent clients. Earlier grants never acquire
the two new email-template scopes automatically.

## Sale opening messages

`sale_opening_opened` is the only sale-opening queue kind and inherited template
code. Subscribing activates immediately and creates no email. Catalog visibility follows the
notification setting in the stored scope. They use the current wrapper/banner,
reply-to and the same production renderer as synthetic editor scenarios.
Unsubscribe capabilities remain encrypted until rendering;
these messages disable tracking and contain no order/payment/ticket blocks.
The subject uses plain event text while the HTML substitutions escape it.
Opening previews use the existing occasion ticket feature context to select
presale or application wording. Both variants, including the disclaimer, are
generated from the delivery substitutions rather than maintained in the editor.

Atomic HTML slots and block email variables share `HtmlAtomicBlock` presentation
and the editor's selection/move/delete/history operations. Stored email blocks
remain `{{code}}`, inline variables remain inline, and safe unknown HTML remains
preserved content rather than a functional component. Generated preview scenarios
cover the opening message in every supported language.

The shared variable catalog covers all 15 registered system template kinds,
including team invitation/access messages. Team producers
supply raw canonical values; the common composer owns escaping for both
preview and delivery. The forward system-variable migration preserves the
installed earlier migration and converts existing sources at every scope.

The retired `ORDER_OVERVIEW` type remains data-only for historical identity
retention; it has no first-party sender or registered editor preview. Password reset
uses `resetLink` everywhere; forward17 also converts `resetPasswordLink`.

## Member access messages

Manual unit/occasion access uses `manage-member-access` and the SQL owner in
`database/functions/people/`. `TEAM_INVITATION` offers scoped permissions;
`TEAM_ACCESS_NOTICE` reports existing access; `SIGN_IN_CODE` remains the supported
participant password message. Team messages never reset an existing password.
Unit scope cannot request participant credentials. A plain profile save sends
nothing. Setup forwards only its explicitly confirmed recipient selection.

The existing resolver, inherited wrapper, renderer, recipient admission,
encrypted snapshot and queue own delivery. Common role/title/link substitutions
retain `occasionTitle`, `roleLabel`, `invitationUrl` and `occasionAdminUrl` for existing
custom templates, including unit messages. The forward migration only adjusts
byte-identical system defaults; customized global/tenant/unit/occasion content
is preserved. Queue/provider/delivery facts and invitation acceptance are
separate projections; neither membership nor provider acceptance proves inbox
reading. Historical participant sending evidence remains valid.
