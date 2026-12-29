# Supabase Edge Functions Reference

## Reception QR authentication

`exchange-login-qr` is a bounded anonymous proof endpoint. It accepts
only `POST {"payload":"festapp-login:v1:<occasion>:<opaque-token>"}` and is
deployed with JWT verification disabled. It hashes the token, asks a
service-role-only RPC to verify the active credential, membership and enabled
`reception` feature, then exchanges an Admin-generated magic-link proof for a
normal Supabase session. Responses use `Cache-Control: no-store`; payloads,
identity details, generated links and session tokens must never be logged.
It needs `SUPABASE_URL`, `SUPABASE_ANON_KEY`,
`SUPABASE_SERVICE_ROLE_KEY`, and a stable `QR_RATE_SALT`.

`cancel-reception-registration` requires the caller JWT. Its SQL command first
marks the receipt cancelled and removes occasion membership (which cascades the
QR credential). Only after that commit does the function attempt a global Auth
sign-out for the target. An Auth failure returns
`domain_blocked_auth_revocation_pending` and a retry completes the pending
revocation. Global sign-out revokes refresh sessions; it does not promise that
an already issued access JWT dies before `exp`. Immediate occasion protection
therefore comes from membership removal and membership checks on private roots
and writes.

## Overview

Deno-based edge functions for privileged operations, external API calls, and
email delivery. Functions deployed with `--no-verify-jwt` must enforce their
own user, system-secret or verified-provider boundary. The obsolete remote-SQL
`instance-install` source and its `instanceInstall` UI have been removed.
Production packaging still rejects that directory if reintroduced.

## Function Inventory

| Function | Purpose |
|----------|---------|
| `cancel-reception-registration` | Cancels reception membership first, then revokes the user's refresh sessions. |
| `confirm-account-deletion` | Inspects a deletion token and performs the confirmed Auth, Storage and notification cleanup. |
| `exchange-login-qr` | Exchanges a bounded one-time reception QR/manual code for a normal user session. |
| `notify` | Push notifications via OneSignal. Existing SQL domain commands explicitly schedule its signed request through pg_net after admission; no application row trigger. Supports targeted and broadcast sends. |
| `register` | User registration: creates user via RPC, sends welcome email with sign-in code and platform links. |
| `request-account-deletion` | Creates an opaque deletion request and sends its confirmation link to the resolved delivery address. |
| `send-app-links` | Sends CSM application links and records their delivery state idempotently. |
| `send-email` | Enqueues transactional order email; legacy `processQueue` only wakes the canonical worker. Template codes: `TICKET_ORDER_STORNO`, `TICKET_ORDER_UPDATE`, `TICKET_ORDER_REMINDER`. Strategy Pattern for data gathering. |
| `occasion-setup-email-preview` | User JWT and draft creation permission; exact saved revision and server-resolved confirmation template/wrapper. Synthetic content only, with no delivery, identity lookup, QR, invoice or attachment effects. |
| `send-custom-email` | Validates editor role, renders/encrypts a snapshot, enqueues and awaits canonical provider acceptance. |
| `send-sign-in-code` | Resets password and sends sign-in code through the delivery resolver (`email_delivery`, otherwise `email_readonly`). Used by admins/editors to invite users. |
| `process-email-queue` | The only SES sender; drains all message kinds through the global SQL gate. |
| `auth-email-hook` | Verifies signed GoTrue callbacks and persists encrypted Auth email intents in the same queue. |
| `send-reset-password-link` | Self-service "Forgot Password" flow. Resolves the tenant sign-in identity through SQL and uses the same delivery resolver. |
| `send-ticket-order` | Creates/replaces an order through one receipted RPC; confirmation effects are queued transactionally. |
| `send-tickets` | Enqueues PDF ticket email through the canonical global queue. |
| `report-exchange-rates` | Verified-user, fixed CNB endpoint proxy; one-hour cache, dated indicative CZK rates, no event data or service-role path. |
| `preview-ticket-layout` | Unit-editor JWT for editor resources and synthetic PDF; saved-only resolve also accepts existing occasion editor/viewer permissions (including tenant-scoped demos), rejects all layout/artwork overrides, and performs no writes. |
| `delete-order` | Unit manager/editor or organization admin deletion with optional Fakturoid invoice removal before the canonical order command. |
| `download-ticket` | Returns a single ticket PDF as Base64 JSON. Customer access requires the order capability and an issued ticket in that journey; editor/system access retains its existing authorization. Responses are not cached. |
| `fetch-transactions` | Occasion-editor adapter that requests a pull from BankSync; no direct bank access. |
| `fetch-http-data` | Authenticated occasion-editor image fetch. Rejects private/local DNS and redirect targets, non-images and responses over 10 MiB. |
| `generate-order-agreement` | Generates the tenant-configured PDF order agreement using `pdf-lib`; tenant identity is supplied through the canonical configuration boundary. |
| `google-auth-start` | Begins an exact-client/origin Google OIDC attempt; anonymous proof boundary. |
| `google-auth-callback` | Verifies Google signature/nonce and exchanges the attempt for a one-use handoff. |
| `google-auth-complete` | Validates handoff/continuation and issues the existing-user session. |
| `bank-sync-manage` | Authorized account control through durable fenced intents. |
| `bank-sync-reconcile` | Machine-authenticated recovery of incomplete bank control operations. |
| `bank-sync-webhook` | Raw-body HMAC v2 verification followed by atomic inbox/identity/ledger/matcher receipt. |
| `email-provider-events` | Exact-topic SNS v2 provider feedback and durable redacted journal. |
| `email-confirmation-status` | Bounded expiring opaque-capability lookup for confirmation status. |
| `waitlist-commands` | Capability-scoped waitlist offer acceptance, decline and withdrawal commands. |
| `send-occasion-team-invitations` | Confirmed event-team invitations queued by a unit manager, with editor/read-only roles and no password reset. |
| `customer-order-access` | Read-only order overview capability lookup, bootstrap and authorized reissue. |

The inventory follows
[`runtime-writer-policy.json`](../../automation/hetzner-supabase/merge/runtime-writer-policy.json).
The removed `instance-install` name remains on the explicit denylist.

## Test coverage contract

`supabase/functions/test-coverage.json` maps every Function in the production
runtime policy to executable smoke and behavior tests. The removed
`instance-install` remains forbidden; production bundle tests prove this
exclusion even though its source no longer exists. The repository preflight fails when a Function is
missing from the matrix, a mapped test does not exist, or runtime policy and
test scope diverge.

`automation/test_all.sh` runs both established Deno naming conventions,
`test_*.ts` and `*_test.ts`. `_shared/edgeEntrypoints_test.ts` captures the real
registered HTTP handlers and verifies that every production entrypoint is
reachable and rejects invalid or unauthenticated input before privileged work.
Deeper per-Function tests cover authorization, retry/idempotency, provider
verification, bounded network access, templates, delivery and canonical data
contracts.

## Auth Patterns

### `authorizeRequest` (`_shared/auth.ts`)

Dual-path authorization:

```
Path 1: Request Secret (System/Cron)
  - `requestSecret` in body, validated via `check_request_secret` RPC
  - Returns { user: null }
  - Used by: cron jobs, inter-function calls

Path 2: User Token + Editor Check
  - Authorization header + occasionId
  - Token validated, then editor role checked
  - Returns { user: supabaseUser }
  - Used by: editor-initiated actions
```

`AuthError` carries an HTTP status (401, 403); functions catch it and return the appropriate code. The default permission is order-editor access; user-management callers select `manageUsers`, which matches the Users admin UI's manager/admin/unit-editor roles.

### Direct Auth

`send-sign-in-code` creates a user-scoped Supabase client from the `Authorization` header and calls RPCs through it, relying on RLS enforcement.

`send-custom-email` validates the user token via `getSupabaseUser`, then explicitly checks editor role via `isUserEditor`/`isUserEditorOrder` using the admin client (no RLS).

### Provider and system boundaries

`notify` verifies the DB webhook bearer secret. Bank callbacks require raw-body
HMAC v2 in `bank-sync-webhook`; GoTrue hooks require their signed callback;
provider feedback requires exact-topic SNS v2 verification. The QR and three
Google routes accept anonymous proof requests under their specific contracts.
`email-confirmation-status` uses a bounded opaque capability. None of these
boundaries is a blanket permission to disable authentication on another route.

## Deployment

The pinned router includes the complete `ticket-assets` tree in worker static
files, including gallery backgrounds and gallery fonts. `preview-ticket-layout`
and `process-email-queue` retain bounded 20 s soft / 30 s hard CPU budgets;
other routes retain the runtime defaults. The preview allowance is intentionally
retained by the user's 2026-10-22 instruction.

New ticket clients opt into `resourceProtocol: 3` for authorized metadata-only
resolve. This path loads no font/image bytes, gallery, QR matrix or PDF and
imports the shaping engine only for explicit `layout-text` requests. Existing
released clients retain their binary resolve protocol. Built-in font metrics
come from the generated, checked preview manifest. The existing private font
R2 transport accepts immutable `.metrics-v1.json` sidecars only from its trusted
service capability, after the font bytes exist. Read/hash/shape/version checks
fail closed; there is no public font bucket or browser sidecar writer. Deploy
the extended private Worker and Functions before a protocol-3 client.

Canonical production uses the reviewed self-hosted Function bundle, not
`supabase functions deploy` to a cloud project.

1. Prepare checked-in source and policy on clean synchronized `main`. The
   builder `automation/hetzner-supabase/runtime/build-production-function-bundle.sh`
   requires `FESTAPP_FUNCTION_BUNDLE_ACK=build-reviewed-production-function-bundle`
   and an absolute `FESTAPP_FUNCTION_BUNDLE_OUTPUT_DIR` outside the repository.
   It records source/policy/archive digests and excludes operator-only handlers.
2. Transfer the reviewed bundle and matching policy through the protected
   project backend-access channel. The
   [backend-access skill](../../.agents/skills/festapp-backend-access/SKILL.md)
   describes the persisted tunnel and canonical target verification.
3. The approved host installer
   `automation/hetzner-supabase/runtime/install-production-function-bundle.sh`
   verifies the manifest, digests, policy, host and directory set, preserves and
   patches the pinned router, and stages the replacement. **Installation does
   not restart the runtime or activate clients.** Runtime restart/promotion,
   internal verification and external canaries remain separate release steps.

### Notification destinations

`notify` takes the occasion and page from the admitted server record. Its
ordinary push payload uses `data.kind = "occasion_navigation"` with
`data.occasion` and `data.path`. Mobile clients accept the supported
`news` and `cleaning` page identifiers after the first route mounts. For
events outside the current context, the app resolves the occasion through
its normal access checks before displaying it. The webmail message and
reply use the same mobile click entry point with their existing recipient check.

### Selected Function releases

The same canonical builder/installer can release a bounded set of Function
directories without activating unrelated pending schema-dependent code. This
mode preserves the Deno lock, assets and installed router. Shared code is
preserved unless an existing direct code module is explicitly selected.

Collect an inventory with `function-bundle-selection.py inventory --root
<installed-functions>` through the protected backend channel. On clean,
synchronized authoritative main, set `FESTAPP_FUNCTION_BUNDLE_FUNCTIONS` to the
comma-separated canonical Function names and
`FESTAPP_FUNCTION_BUNDLE_BASE_INVENTORY` to that exact inventory when running
the normal builder. The source's Deno lock and every unselected module in the
selected import closure must match the installed bytes. Dynamic module or
filesystem dependencies require a full coordinated release. Missing or changed
shared dependencies are a release blocker, never a reason to copy a private
helper into the selected Function.

The payment QR artwork renderer may read its existing bundled Roboto font in a
selected release. The selector checks the static loader and pins the font to the
same installed bytes as the other dependencies. It also checks the fixed digest
of the self-contained vendored Fontkit browser bundle before pinning it.

For a separately reviewed shared-module edit, set
`FESTAPP_FUNCTION_BUNDLE_SHARED_MODULES` to the comma-separated exact existing
`_shared/*.ts`/`.js`/`.mjs` paths. The builder records each module hash, includes
its import closure and packages only those files. New modules, nested paths,
symlinks, changed unselected dependencies and changed locks are rejected. The
installer verifies the exact shared-file set and hashes, then proves every other
installed byte unchanged against the pinned base before activation. This permits
an isolated renderer correction without replacing schema-dependent workers.
Exact replacements for the order and change overview renderers may add
the ticket-rendering import when that existing module is selected in the same
bundle. The generated email preview fixture can also be selected by its exact
path, with its existing and replacement bytes pinned.

The ordinary installer rechecks the complete installed tree digest under its
existing runtime upgrade lock, recomputes the selected source's closure and
preserves every unselected file. It still requires the complete canonical final
directory set and saves the previous tree for rollback. Install the matching
`function-bundle-selection.py` beside the exact installer revision. The manifest
records the selected source SHA, installed base tree digest and dependency
hashes; it describes a selected release, not a whole-main runtime. Preserve that
distinction in receipts. Code activation still requires the standard email
pause/drain, existing-container reload and health probes.

A bounded authoring release can set
`FESTAPP_FUNCTION_BUNDLE_EXACT_SHARED_MODULES=send-custom-email/authoringContext.ts`.
This replaces the existing handler while pinning the complete installed tree. Exact shared
module replacements can remove imports while remaining bound to the installed
bytes of every retained dependency.
For `_shared/appleWallet.ts`, exact replacements can retain the existing
pass-icon loader. The three icon paths must be pinned in the installed tree, and
the loader must match in the installed and replacement modules. Other filesystem
dependencies still require a full release.
The builder checks that the installed payment QR renderer, artwork module and
Roboto font match canonical source, allowing the pinned earlier QR module
whose sample artwork uses the same renderer. Staging permits the handler to
import the installed QR renderer and Deno's built-in Node buffer module.

The dependency-free `process-meta-purchases/metaPurchase.ts` sender also supports
exact replacement. This preserves the pinned runtime tree, including its Deno
lock and the installed `index.ts`. Install the matching SQL finalizer first when
adding a receipt outcome accepted by the sender.

The Fakturoid invoice payload can be released with
`FESTAPP_FUNCTION_BUNDLE_EXACT_SHARED_MODULES=_shared/orderOverview.ts,send-ticket-order/fakturoidPayload.ts`.
The Fakturoid module must keep its installed imports. The package pins the
remaining Functions tree and preserves all unselected files.

### Deliberate Functions environment changes

The normal restart command preserves the existing environment. A reviewed
one-key configuration migration uses `update-production-function-environment.py`
instead. Supply the already-configured key and an absolute root-owned mode-0600
single-line value file, first without `--apply`. The tool requires the complete
installed Compose overlay list, matching baseline Compose service hash and
canonical database/organization identity. It rejects every model change outside
that exact Functions environment key.

After exact-source release gates, pause/drain email through the ordinary release
workflow and rerun with `--apply`. It retains a mode-0600 `.env` backup and
recreates only Functions with all installed overlays, `--no-deps` and `--pull
never`. It verifies the unchanged image, host configuration, mounts, command and
other environment values, then probes the email worker. A failed migration
restores the original environment through the same bounded recreation. It never
resumes email. Complete authenticated canaries, resume only the preexisting
allowed email state and verify `get_email_delivery_health()`. Keep the source
bundle and configuration rollback receipts together.

See [self-hosted tooling](../../automation/hetzner-supabase/README.md) and the
[current backend rules](../architecture/ai_context.md). Cloud CLI deployment
may serve an explicitly selected development project; it does not update the
canonical host. Exact router proof-route exceptions and per-function credential
isolation must survive every bundle replacement.

## Canonical outbound email

Machine-invoked functions (`process-email-queue` and `bank-sync-reconcile`) use `requestSecret` auth generated by `generate_request_secret` with a TTL. `send-email` retains its old `processQueue` request as a thin authenticated wake adapter.

All outbound application email goes through `public.email_messages`: registration, sign-in, password reset, signed GoTrue Auth hooks, tickets, order notices, custom editor messages and account deletion. Producers create durable intents; only `process-email-queue` receives SES credentials and sends. `claim_email` and `begin_email_send` enforce the same global account capacity, quota, priority, pause, outage circuit and one-shot send fence for every message kind. Security messages have higher priority, not a budget bypass.

A paid BankSync webhook follows the existing SQL matcher into the paid order transition and `enqueue_paid_order_tickets`. The ledger, order/ticket eligibility, immediately due email intent and inbox receipt commit together. `enqueue_email` schedules `wake_email_worker` via pg_net after commit, so normal delivery does not wait for the bank synchronization cron. The global email gate can defer delivery; recovery cron resumes the same intent rather than creating another send path. If creation of the paid transition or ticket intent fails, payment recalculation raises and the webhook remains retryable.

Keep bank-provided dates separate from detection and delivery timestamps: bank statement facts do not promise an exact real-time posting timestamp. API polling and bank availability still determine when BankSync can first observe a movement.

## CORS Pattern

Many browser-facing functions use this shared CORS pattern. Google proof routes
use exact registered origins; provider/system handlers have their own transport
contracts. Check the entrypoint before copying these headers:

```typescript
const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
};
```

- `OPTIONS` preflight returns `200` immediately.
- Browser-facing responses include the headers required by their origin contract.
- `AuthError` instances return their status code; all others return `500`.
# Account deletion

`request-account-deletion` accepts only authenticated `POST {}` requests, derives the identity from the JWT, stores a SHA-256 token hash and sends `ACCOUNT_DELETION_CONFIRM` through the shared template/wrapper delivery boundary. The authenticated request response includes its actual destination as `deliveryEmail` and retains `maskedEmail` for older clients. `confirm-account-deletion` permits side-effect-free `GET` inspection and performs deletion only on explicit `POST {token}`. It owns Supabase Admin hard-delete and OneSignal Delete User by `external_id`; transient vendor failures stay in the durable `processing` state.

Required secrets/config: the existing Supabase URL/anon/service-role and canonical queue configuration, `ACCOUNT_DELETION_ORGANIZATION_ID` matching the reviewed backend
manifest `organizationId` (currently target organization `12`; `9` is only the
pre-merge source ID), and optional `ACCOUNT_DELETION_CONFIRMATION_URL`.
`ONESIGNAL_APP_ID` remains non-secret organization configuration, while the REST
credential lives only in `organization_notification_secrets` and is readable
through the service-role-only delivery-config RPC. Never log tokens, UUIDs,
email addresses, or delivery credentials.

## Google OIDC broker

`google-auth-start`, `google-auth-callback`, and `google-auth-complete` share
`_shared/googleAuthFlow.ts`. They are anonymous proof endpoints with exact client
registry/origin, cookie, Google signature/nonce, one-use handoff and continuation
checks. Their routes are explicitly exempted in the pinned runtime router; no
other Function becomes anonymous. Identity/attempt/lease writes remain service
role only. Capability stays hidden until all private inputs and an enabled client
row exist. Google is not configured as a parallel GoTrue OAuth provider.

Organization admins control `organizations.data.IS_GOOGLE_LOGIN_ENABLED` through
`update_organization_admin`. That writer atomically projects the flag onto each
client's `enabled` capability. Operators approve a client with `provisioned=true`;
when provisioning, set `enabled` to the organization's current flag. The schema
rejects enabled but unprovisioned clients, so an organization switch cannot expose
unfinished native or other clients. Backfill preserves previously enabled clients.
Turning the switch off blocks new attempts and subsequent broker transitions but
keeps linked identities. `IS_REGISTRATION_ENABLED` continues to govern new users
independently of Google sign-in.

The common `_shared/issueExistingUserSession.ts` also owns QR login and cancellation
revocation recovery minting, with database leases and UUID checks. Google MFA
uses an encrypted proof session and real GoTrue challenge, never OTP-derived AAL2.
See [the operation guide](../operations/auth/google-sign-in.md) for configuration,
rollout, cleanup, native links and rollback.

## Order deletion with Fakturoid

The Orders grid offers an unchecked invoice-deletion option only when the unit
has Fakturoid configured. Without it, existing order deletion remains unchanged.
`delete-order` requires a user JWT and an explicit `deleteFakturoidInvoice: true`.
`get_order_deletion_context_v1` checks unit manager/editor or organization admin rights, demo protection
and waitlist restrictions before privileged credentials are read. Requests with a
command ID charge the shared order mutation burst budget before provider work;
metadata reads and completed receipt replays do not charge it. Invoice lookup
uses the checkout command UUID; historical orders without it use a bounded
fulltext VS search, fetch invoice details and reject ambiguous/mismatched results.
The gateway calls the documented Fakturoid v3 DELETE endpoint. Provider refusal
or uncertain transport failure preserves the local order. A missing invoice is
idempotent success. It never recursively deletes related accounting documents.

The final user-scoped deletion RPC rechecks rights and constraints and publishes
the usual client sync replacements. These two systems cannot share a transaction:
if SQL fails after invoice deletion, the local order remains and retry finishes it.
A persisted client command ID and authorized receipt lookup recover a lost success
response without another provider mutation. Configure/release the SQL migration,
Function bundle and client together; local tests stub Fakturoid and never delete
real invoices.

## MCP first-party connection

`mcp-session-exchange` fronts the tenant's explicit MCP consent page. It enforces
an exact tenant Origin, verifies the existing app user access token and relays
only an opaque, expiring issuer request over a secret-authenticated backchannel.
It reuses `issueExistingUserSession` for an independent session of that verified
actor only; browser refresh tokens, passwords and caller-supplied identity fields
are never used. New Auth credentials go server-to-server to MCP, not to the app.
See [the contract and runtime variables](../architecture/operations/remote-mcp-auth.md#first-party-tenant-consent).

### Complianz policy detection

`probe-complianz` uses the caller JWT and public anon key to check unit configuration
management and saved/approved measurement origins before fetching external HTML.
Deploy it alongside organizer UI changes. `verify_jwt = false` delegates JWT
validation to the authenticated PostgREST RPCs; it does not allow anonymous probes.
No additional secrets or database migration are required. The `confirm` action
re-fetches the policy, checks the reviewed ID and calls the existing consent save
RPC with its original version/revision conflict checks. Manual fallback continues
to use that RPC directly. See [the consent contract](../integrations/form-datalayer.md).
