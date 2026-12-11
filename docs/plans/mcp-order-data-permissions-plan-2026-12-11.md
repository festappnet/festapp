# Separate order operations from buyer data in Festapp MCP

Date 2026-12-11. Verification is standard for implementation with the
repository's exact-source release gates for production.

## Outcome

Existing order grants retain reports, order status and capabilities needed to
operate on an order. Contact details, selected registration answers, participant profiles,
identifiable feedback and outbound webhook delivery require separate,
unchecked-by-default permissions. The production rollout concerns
the regional vstupenky.online MCP and its associated API and consent surfaces.
The global sidecar and other tenant releases are outside this rollout.

## Design

- Keep the existing public order-summary projection and existing operational
  OAuth scope. Reports use the canonical aggregate. Standard operator reads
  keep IDs, state, amounts, revision, allowed actions and ticket/product
  identifiers needed by editors. The published v1 operator response's required
  customer object becomes a fixed null-valued compatibility field. Optional
  buyer answers and internal notes are omitted. The v1 HTTP schema still accepts
  the legacy string type for search and permits those optional response keys.
  Runtime search accepts only order symbols, and runtime outputs omit the keys.
- Separate contact and answer tools, each targeting one order in one explicitly
  selected event. Contact reads select from named contact fields. Answer reads
  require specific form-field IDs and withhold core contact fields and document
  and birth-date identifiers. Internal notes stay in the Festapp administration.
  An address or other personal data typed into a permitted free-text answer
  remains personal data when that answer is explicitly requested.
- Resolve operation authorization through the catalog and delegated owner.
  Intersect a protected client ceiling, token scopes, the stored grant, selected
  events, and current order-read rights. Broad request and read-only presets
  exclude the new scopes unless the requester explicitly selects them.
  Existing consent pages and grants carry no approval for the new scopes.
  Introduce no model-side redaction policy.
- Select the exact order symbol in SQL. Searching by buyer name or address via
  standard tools would reveal a match even if the response masked the fields.
  Keep the canonical administrative RPC for native app and legacy internal
  consumers. Add a dedicated database projection for delegated order reads.
- Preserve the existing order CSV column allowlist and delivery-history fields.
  Reuse the restricted waitlist and history projections for delegated reads.
  Seat replacement previews retain the IDs and amounts needed for confirmation
  and withhold the previous buyer and scannable ticket symbols.
  Participant profiles and exports and identifiable feedback have independent
  event-only opt-ins. Profile write responses carry receipts and references.
  Organizer membership, audit, bank membership and legal reads use limited
  projections. Festapp Live counts remain available with names withheld until
  consent. Webhook delivery has its own outbound opt-in, rechecked before
  claiming and sending, including retry. Older webhook grants cannot send until
  authorized again. Preserve immutable event bodies and review active receivers
  before rollout. Document reconnection and controlled recreation for receivers
  using old subscriptions.
- Keep the order status for a customer-facing assistant as a narrow use case.
  The trusted support channel must verify identity and order ownership before
  supplying a scoped order reference. General mailbox ingestion, new outbound
  automations and anonymous lookups by raw email are outside this release.

The design follows Shopify's independent permission for identifying fields,
MCP's incremental least privilege and OWASP's explicit response projections.
[Shopify](https://shopify.dev/docs/apps/launch/protected-customer-data) ·
[MCP](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization) ·
[OWASP](https://api-security.owasp.org/editions/2023/en/0xa3-broken-object-property-level-authorization/)

## Execution

1. Add the canonical SQL projection and a forward migration. Preserve the
   existing native app function and screen. Validate resource equality, current
   rights, exact lookup, private field boundaries and operational revision.
2. Connect MCP and HTTP to the shared catalog, authorization and executor.
   Expose the new scopes only to explicitly configured eligible clients.
   Implement consent controls and update help and contract references. Prove
   MCP and HTTP denial, old-grant behavior and selected-field reads using
   synthetic fixtures, including failure outputs and adjacent projections.
3. Run affected local CI mirror lanes and publish from refreshed upstream.
   Wait for exact-main required checks. Apply the additive SQL migration before
   activating the compatible regional service artifact. Roll out the regional
   web consent UI before enabling eligible regional operator client scopes.
   Inventory active webhook receivers and coordinate reauthorization before the
   regional runtime starts enforcing outbound consent. Existing clients can
   authorize ordinary operations without learning these scopes through discovery.
   Preserve protected client state and old grants. Inspect production with authorized synthetic fixtures and confirm
   public summaries, default operator reads, and explicitly granted reads.
   Capture source SHA, image/version, grant checks and rollback points. Keep the
   additive migration during an app rollback. Treat an old binary as capable of
   disclosing raw data under its old grants and suspend the affected route if a
   rollback would reintroduce that behavior.

References and logs must contain no buyer values. Release requires verified
production authorization and runnable no-UI access to the approved publisher.
