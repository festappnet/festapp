# Festapp operator - MCP

This private Node package exposes the same fixed operations through a diagnostic
CLI and the official MCP SDK's stdio transport. SQL remains the domain owner;
`preview-ticket-layout` remains the only ticket renderer. Every profile starts
with inspection/preview and enables artwork commands only after an authenticated
backend contract check. The optional hosted OAuth pilot is described below;
it is prepared separately from the local stdio release. The operator catalog includes forms, orders, seating and other administration
operations according to delegated permissions. No arbitrary SQL or shell tool is
exposed. The public ChatGPT summary client remains limited to its read scopes.

Local stdio uses the workstation's ordinary user session and exposes context,
access discovery and ticket-layout tools. Forms, orders and event administration
use the hosted OAuth connection, where the user selects the resources and
permissions and can revoke that connection independently. Sensitive operations
also require fresh MFA assurance. A local profile has no setting that grants
hosted permissions.

The E0 surface is:

- `festapp_context_inspect`: verified ordinary-user identity and pinned target.
- `festapp_ticket_layouts_inspect`: bounded layout projection, original aggregate
  version, owned image references, canonical presets and registered font metadata.
- `festapp_ticket_layouts_preview`: explicit synthetic draft rendering. Returns
  an inline PNG of the canonical PDF, exact draft/scenario fingerprint, source
  aggregate version and a short-lived authenticated PDF resource.

Preview consumes the existing document quota. It does not save active artwork,
open sales, create real tickets or send email. When no candidate is supplied,
the existing resolve endpoint freezes the template/background before PDF rendering.
Both the saved and explicit-candidate paths use the canonical schema/parser.

## Install and provision the selected tenant

Requires Node >=22.13 and macOS Keychain for persistent operator sessions.
`pnpm test` also requires Deno for the canonical renderer fixture.

```sh
pnpm --dir tools/festapp install --frozen-lockfile
```

Use an explicitly reviewed tenant `project.conf`, never main's generic config.
The following exports only literal activation assignments; it never sources
shell configuration. Review the public profile before importing it.

```sh
git show origin/prod/festapptickets:automation/project.conf > /tmp/festapp-selected-tenant.conf
node tools/festapp/src/cli/main.mjs profile from-tenant /tmp/festapp-selected-tenant.conf --name vstupenky-online > /tmp/festapp-operator-profile.json
node tools/festapp/src/cli/main.mjs profile import /tmp/festapp-operator-profile.json
node tools/festapp/src/cli/main.mjs auth login --profile vstupenky-online
node tools/festapp/src/cli/main.mjs context inspect --profile vstupenky-online
```

Login prompts for email and a hidden password in a terminal. Enter the same
email used to sign in to the application; the CLI adds the profile's
organization prefix (for example `3+name@example.com`). This also works when
your personal address begins with the same number and plus sign. If you
already have the internal sign-in address, use
`festapp auth login --canonical-email --profile vstupenky-online` and enter it
at the prompt. Never put passwords or tokens in arguments, environment
variables, tool inputs or profile JSON.
MFA-required accounts fail explicitly until an MFA interaction is implemented.
Local logout removes only this operator's Keychain record; it never globally
signs the user out of the application:

```sh
node tools/festapp/src/cli/main.mjs auth logout --profile vstupenky-online
```

Profiles live under `~/Library/Application Support/Festapp Operator/profiles`.
The root must be owned by the current user with mode 0700. Import creates a
mode-0600 file exclusively; it never silently overwrites a bound profile.
`FESTAPP_OPERATOR_HOME` selects another absolute, private configuration root.
Refresh credentials are kept only in macOS Keychain, bound to the complete
profile/target identity and verified user. No plaintext fallback exists.

Before login and every operation/resource read, activation must match the pinned
manifest digest, generation and tenant. Manifest data never selects the credential
destination. The backend origin/key/organization hash reuses release tooling.
Redirects fail closed. Every operation reloads refresh state under the same
cross-process SQLite kernel lock, persists rotation before reading domain data,
validates Auth identity/MFA and reads the user's organization with their own JWT.
No JWT-claim-only authorization or service credential is used.

Local profile lock acquisition waits asynchronously for at most 10 seconds.
SQLite releases the exclusive lock when a process dies; stable `profile-*.sqlite`
anchors must never be deleted. Hosted sessions share a bounded per-binding queue,
protected across processes by the separate `remote-owner.sqlite` kernel lock.
Legacy directory locks are migration conflicts: stop every old owner before
removing precisely identified empty legacy directories. Never mix protocols.

## Start MCP

```sh
node tools/festapp/src/cli/main.mjs mcp serve --profile vstupenky-online
```

Example client entry, using absolute paths in that client's configuration:

```json
{
  "mcpServers": {
    "festapp": {
      "command": "/absolute/path/to/node",
      "args": ["/absolute/path/to/festapp/tools/festapp/src/cli/main.mjs", "mcp", "serve", "--profile", "vstupenky-online"]
    }
  }
}
```

No credentials belong in this entry. The process cannot change profiles through
a tool call. Stdout is exclusively MCP JSON-RPC. CLI diagnostics share handlers:

Generate the absolute paths for JSON-based desktop clients instead of copying
placeholders (this only prints configuration; it never edits another client):

```sh
node tools/festapp/src/cli/main.mjs mcp config --profile vstupenky-online
```

```sh
printf '%s\n' '{"occasionId":7}' | node tools/festapp/src/cli/main.mjs ticket-layouts inspect --profile vstupenky-online
printf '%s\n' '{"occasionId":7,"type":"named","scenario":"normal"}' | node tools/festapp/src/cli/main.mjs ticket-layouts preview --profile vstupenky-online
```

The occasion ID must come from an authorized selected-tenant context. Preview
accepts an optional explicit layout and background; validation/asset permission
remain in the existing backend. It never accepts a real ticket ID or QR secret.
PDFs expire after 15 minutes or process termination; at most four bounded PDFs
remain in memory. Resource reads recheck user identity and current occasion
permission, including after logout or revocation. The PNG is an MCP image block,
not a filesystem path that the client cannot view.

## E1: reviewed save and exact recovery

All profiles, including disposable loopback fixtures, use the same readiness
check. After login, restart the MCP process: `get_ticket_layout_write_contract_v1`
must attest the reviewed SQL definitions, search paths, executor grants and
absence of ordinary direct DML before registering `festapp_ticket_layouts_save`,
`festapp_ticket_layouts_pending` and `festapp_ticket_layouts_resume`. A missing,
changed or unready contract leaves the three E0 tools available. Each artwork
command rechecks readiness before submission; drift disables its registered
write-family tools. There is no profile/environment override or local bypass.

Preview returns `data.saveRequest`: the original aggregate version/layout,
resolved next layout, narrow background/type appearance, scenario and fingerprint.
Pass that exact reviewed request to `ticket-layouts save`. Editing the candidate
requires another preview/fingerprint; hashes are consistency checks, not a
substitute for server authorization. Resolving a default preview preserves other
saved template variants. SQL still validates layout/font/product/image rules.

The adapter calls only `save_occasion_client_sync_v1` with
`{id,ticket_layout_change:{expected,next,appearance}}`. It never imports the
occasion-wide model or replaces a stale baseline with the preflight reader.
All saves use one original command ID persisted before dispatch in a private
mode-0600 file under `pending-layouts`. Profile/actor/occasion and the original
request are bound and verified on reopening. File/directory fsync, atomic rename
and the shared SessionOwner lock protect recovery across processes/restarts.
This is client recovery state; the existing SQL receipts remain the sole backend
idempotency store. Other clients' payment intents are untouched.

An ambiguous response keeps that intent. New content on the same occasion is
refused until the old outcome is resolved. `ticket-layouts pending` returns the
original command and request; `ticket-layouts resume` takes its occasion and
command ID and sends the stored bytes/baseline. Malformed replies, ID mismatch,
expired receipts and unconfirmed errors never allocate a replacement ID.
Only a valid terminal receipt can compare-and-clear its exact pending identity.
A confirmed conflict is returned as a domain outcome for a new inspect/review;
it is never automatically rebased. The backend may return its stored envelope
verbatim on replay, including the original `replayed` flag.

Logout removes credentials but preserves pending artwork state for the same
actor's later login. Do not delete a pending file to work around an uncertain
outcome. Backend exceptions without a confirmed receipt remain pending and need
authoritative diagnosis/recovery; this wave deliberately provides no abandon or
force-save bypass. Save results expose only status/version/identity/fingerprint,
never the full occasion payload returned by SQL.

Released `update_occasion`, `update_occasion_203` and `update_occasion_182`
retain their signatures and general settings/create behavior. Their one private
facade now rejects an explicit layout change or changed background/type without
the original editor version, using SQLSTATE 40001 and
`ticket_layout_editor_upgrade_required`. They never reconstruct a version for
artwork updates. The modern versioned occasion command remains the only writer
for such changes. No unversioned alternative is removed or silently treated as
an original editor baseline.

The new forward migration must be deployed before a live connection can expose
E1. If deployment is absent or rolled back, the runtime contract fails closed.

The form snapshot response projects an explicit allowlist of form properties;
new internal UI fields are omitted from MCP output. Missing measurement status
is `null` (unknown), including the authorized readback after a mutation. Known
fields still undergo type validation; unknown properties are never forwarded.

After an attested write commit, a failed result projection or follow-up read returns
`COMMITTED_READBACK_FAILED` with `retryable:false`. The existing error message
contains `commandId` and `receiptId` plus the verified form identity when available.
Check the saved resource in administration. For a deleted form, check the form list.
If you need the original result, use the identical command ID and payload.

For HTTP clients, `Festapp-Write-Outcome: committed` confirms the write.
Read `Festapp-Command-Id` and `Festapp-Receipt-Id` for recovery. Verified form
identity is available in `Festapp-Occasion-Id` and `Festapp-Form-Id`. The v1
problem body retains its existing outcome enum and a stable problem title. The MCP stores no failure state of its own. Only the canonical SQL
receipt envelope (`mutation.commandId` and `receiptId` equal to the command ID)
attests a commit, and the SQL receipt owner replays that committed receipt for
the same command. A replay therefore returns `COMMITTED_READBACK_FAILED` again
while readback still fails, or the saved result once it recovers; current
authorization, payload conflicts (409) and receipt expiry (410) still win.
Unconfirmed transport failures retain their existing same-command retry policy.
Writes without that envelope (for example bank sync actions and scanner
admission) and ticket layout saves, which keep their pending/resume recovery,
keep their existing errors. Only calls that sent the command ID count.
Form write receipts and public links are built from their contract keys only.
New internal form snapshot keys are projected away before strict validation;
invalid known values remain errors. Server diagnostics include operation, phase,
issue codes and depths, and allowlisted form paths. They omit snapshot values, unknown keys and upstream exception messages.
Public `/healthz` includes `sourceCommit`, a validated build SHA or `null` for an
unidentified development build. Production images inherit `FESTAPP_SOURCE_SHA`.

## Verification and next wave

```sh
FESTAPP_MCP_TEST_DATABASE_URL=YOUR_DISPOSABLE_LOCAL_DB \
FESTAPP_AUTHORIZATION_DATABASE_URL=YOUR_DISPOSABLE_LOCAL_DB \
pnpm --dir tools/festapp test
DATABASE_URL=YOUR_DISPOSABLE_LOCAL_DB node web_client/scripts/run_db_tests.js database/tests/ticket_layout_mcp_read_test.sql
```

The complete SQL source-parity gate is `pnpm --dir tools/festapp exec node
test/run-source-parity.mjs`. It requires an already migrated disposable database,
never installs selected functions to make parity pass, and rolls back assertions.
The dedicated hardening fixture uses project `festapp-mcp-hardening-20261029`
on loopback 61032. Its guard requires both `FESTAPP_MCP_TEST_DATABASE_URL` and
`FESTAPP_AUTHORIZATION_DATABASE_URL` to match, plus the exact project marker,
disabled cron and paused email workers with no worker URL.


Tests cover activation/tenant/ordinary-role boundaries, session rotation,
revocation/MFA, secure-persistence failure, fixed schemas, actual SDK stdio
interoperability, shared CLI/MCP results and a synthetic canonical PDF rendered
to PNG. Node boundary tests mock Auth/HTTP and secure storage; they do not prove
a successful real-account Keychain login or live tenant operation. The SQL test
uses a real disposable backend and rolls back its two synthetic identities.

The complete Node suite requires an explicitly selected, fully migrated marked
disposable database. Both database variables must identify the same guarded
fixture. Production definitions are installed only by the real migration chain;
test fixtures create synthetic data and test-only helpers, and do not replay
historical application migrations. The source-parity gate runs against that
installed schema. Missing database configuration is a setup error, not a passing
or partially skipped integration suite.

E1 code, the legacy artwork fence and authenticated runtime registration are
implemented. Live exposure depends on the selected backend migration and a
normal operator login; no service credential is used. The remaining report/event/order readers belong to later
E5; the current visual/layout slice is not completion of the overall MCP plan.
The hosted OAuth read pilot is implemented in `src/remote`, with its activation
gates and client setup in [remote-mcp-auth.md](../../docs/architecture/operations/remote-mcp-auth.md).
It adds context, access discovery and ticket-artwork reads scoped to selected occasions
or one whole organizer. Explicitly consented organizer grants can also create
hidden occasions with sales closed through the canonical command. Hosted artwork
writes, preview and issued-ticket actions remain separate waves.

## Hosted OAuth pilot: connect in a browser

The live regional endpoint is `https://mcp.vstupenky.online/mcp`. The former
`mcp.festapp.net` endpoint is retired with HTTP 410. The regional cutover and
first-party ChatGPT consent completed on 2026-10-27; the account discovers six
read tools. See the [pilot record](../../docs/operations/chatgpt-mcp-pilot-2026-10-26.md)
for executed acceptance cases and remaining checks.

Add the regional URL as a custom remote MCP server named `vstupenky.online` in ChatGPT, choose
OAuth and the pre-registered public client `festapp-chatgpt` with no client secret.
Register the exact callback shown by ChatGPT's server management page. The
verified account configuration uses its stable callback
`https://chatgpt.com/connector_platform_oauth_redirect`; issuer identification is
advertised and verified locally. Automatic/open client registration is disabled.

Click connect. The configured first-party tenant page reuses the application
login, then lets you select allowed occasions and confirm access. No API key or refresh token is copied into ChatGPT. The base scope exposes access/context discovery and ticket artwork. The sales
pilot additionally needs explicit `festapp:orders:read` in the requested scopes
and consent, giving report/list/detail readers. The configured ordinary-user
rights, client ceiling and consent are checked again for every call. Disconnect at
`https://mcp.vstupenky.online/connections`, independently of the Festapp application.

Connection activation, replacement, expiry, refresh replay and encrypted storage
upgrade are documented in [the authorization lifecycle](../../docs/architecture/operations/remote-mcp-auth.md#connection-lifecycle-and-recovery).
Both consent entries use the same policy; pending approval grants no MCP access.

Private setup with the provided client and both read scopes is recorded in
[integrations/chatgpt](../../integrations/chatgpt/README.md). A bare URL/base-only
connection does not establish sales access. `allowedScopes` is an optional
per-client issuer ceiling; omitted ceilings preserve existing clients. Configure
`festapp-chatgpt` with base + order read for the regional pilot. Never remove this
ceiling to make a rollback image accept old configuration.

The regional account connection is named **vstupenky.online**, powered by Festapp.
Its optional `regionalPortal` configuration explains this relationship on consent;
global Festapp Tickets deployments omit it. The
[brand/URL decision](../../docs/plans/chatgpt-mcp-branding-and-urls-2026-10-27.md)
distinguishes two branded listings from the shared operation implementation.
No new global registration or public directory submission is included. The live
endpoint has not yet been updated to the locally tested read-pilot contract; see
[the execution record](../../docs/operations/chatgpt-mcp-pilot-2026-10-26.md).

The first-party page uses the application's existing login choices. MFA accounts
currently fail closed at independent session issuance. The local terminal login
is unchanged. Mendelio Voice's remote
OAuth and local device-login pattern informed the connection UX, not shared
credentials or identity-provider configuration.

Runtime: Node 24 LTS. Configuration and the separate secret file are private,
outside Git. Validate and provision without printing secrets:

```sh
node tools/festapp/src/remote/main.mjs check /absolute/private/config.json
node tools/festapp/src/remote/main.mjs secrets init /absolute/private/secrets/issuer.json
node tools/festapp/src/remote/main.mjs serve /absolute/private/config.json --secrets /absolute/private/secrets/issuer.json --data /absolute/private/data --port 3399
```

Secret initialization is exclusive. Keep the AES storage key, cookie keys and
issuer signing key stable across restarts. The server binds only loopback;
canonical requests require the exact Host, trusted HTTPS proxy header and one
Caddy-overwritten `X-Festapp-Client-IP`. The health probe requires Host/peer/proto
but is exempt from IP quotas. Public quotas are fixed 60-second windows (240/IP,
60/grant, 5/login or management flow), with bounded memory and Retry-After.
`Dockerfile.remote`, `remote-compose.yml` and `Caddyfile.remote` prepare the
bounded sidecar, leaving the existing API release separate. Only one process
may own its SQLite volume. SIGKILL releases the separate kernel lock automatically;
never delete or replace SQLite lock anchors. Close storage only after requests drain.

Public API JSON and HTML are ignored build outputs. After a frozen package
install, run `pnpm --dir tools/festapp run api:prepare` before API tests or
packaging. Ordinary `api:generate` writes only the eight current projections;
preparation materializes the pinned release archive and those current immutable
URLs, then builds the offline HTML. `api:check` verifies the released baseline
and never skips unavailable or corrupt archive inputs. The archive locator and
SHA256 are in `api-contract-archive.json`; release approval remains in
`api-release-baseline.json`. Set `FESTAPP_API_CONTRACT_ARCHIVE` to a verified
local archive for offline preparation. Runtime requests serve local bytes.

The Docker build generates its artifacts in a separate stage without Git or
host build outputs. Pass `--build-arg FESTAPP_SOURCE_SHA=$(git rev-parse HEAD)`
when building `Dockerfile.remote` from the repository root. Provenance lives in
the manifest; changing implementation bytes alone does not change contract
identity. Make explicitly prepares its current projection. Help uses the same
authored facade metadata as the API, without a dependency on generated files.

Order-summary clients use only `get_operator_order_summaries_v1`: SQL returns
safe facts directly, without customer data or revisions. Exact symbols are
filtered before pagination; missing migration fails closed without full RPC fallback.


The MCP boundary uses stable `@modelcontextprotocol/server` 2.3.1 and
`@modelcontextprotocol/node` 2.1.1, explicitly serving protocol `2026-07-28`
through `createMcpHandler` (HTTP) and `serveStdio`. The SDK's official legacy
boundary serves existing clients through the identical domain catalog. The
v1 SDK alias is test-only interoperability coverage; remove it and the legacy
boundary when support for those clients ends. Modern and real v1 clients are
tested over both HTTP/OAuth and subprocess stdio. Transport cancellation does
not undo committed database commands: recovery keeps the same command ID.
An SDK upgrade never adds scopes to existing OAuth grants.

References: [MCP SDK v2 migration](https://ts.sdk.modelcontextprotocol.io/v2/migration/support-2026-07-28),
[Supabase password authentication](https://supabase.com/docs/reference/javascript/auth-signinwithpassword),
[Keychain binding](https://github.com/Brooooooklyn/keyring-node).

### Upload occasion images

`festapp_images_upload` and `POST /integrations/v1/operations/images.upload`
accept an occasion ID, filename and base64-encoded JPEG, PNG or WebP file up to
1 MiB. Use profile `portrait` for speaker photos or `standard` for images in
descriptions. The operation requires the program write scope, consent for the
occasion and live image upload rights. It returns the public Festapp image URL.
Pass that URL to the speaker or event save operation to place the image.
Check the occasion before repeating an upload with an uncertain outcome.

### Codex remote connection

Register a separate public client `festapp-codex` with `applicationType: "native"`
and redirect URI `http://127.0.0.1/callback`. Native clients accept HTTP
callbacks on `127.0.0.1` or `[::1]`; public native clients statically configured
in `clients` may also register exactly `localhost`. Trusted client metadata
documents (CIMD) stay limited to the IP literals. The registered hostname and
path govern access; the maintained provider permits a variable port, while the
callback path remains exact. Web clients retain their HTTPS policy.

```sh
codex mcp add festapp --url https://mcp.vstupenky.online/mcp --oauth-client-id festapp-codex
codex mcp login festapp --scopes offline_access,festapp:ticket-layouts:read
```

Codex discovers the resource from the MCP protected-resource metadata. Do not
add `--oauth-resource`; if an older setup contains `oauth_resource`, remove that
entry from this server’s Codex configuration and sign in again. The issuer
validates each requested resource through `getResourceServerInfo`, including
repeated values; any value other than the configured MCP resource is rejected.

Request `offline_access` during login: Codex 0.166.0 adds this scope when
refreshing credentials if OAuth discovery advertises it. Refresh is a subset
of the original grant; an older token without this scope must reconnect using
the command above. Never discard the refresh scope check or silently widen an
existing grant.

Complete the fresh browser login and occasion consent for this client. The
example starts with read-only access to context, access discovery and ticket
artwork. Request extra scopes explicitly when the registered client supports them.
For example, the regional Codex registration supports reading orders:

```sh
codex mcp login festapp --scopes offline_access,festapp:ticket-layouts:read,festapp:orders:read
```

Check the scopes shown on the consent screen before approving. Select individual
occasions to share only those occasions. Select the whole organizer only when
you intend to share current and future occasions and authorize any requested
organizer-level operation for which you have permission. Even when every
occasion is checked individually, the grant stays limited to those occasions.

### Claude Code remote connection

Once the issuer has enabled the Claude Code client, run the command from the
project where you use Claude Code. If you previously added `festapp` with the
Codex client ID in this project, remove that local entry first with `claude mcp remove --scope local festapp`. To keep the existing
entry, use a different server name in the command and select that name in
`/mcp`.

```sh
claude mcp add --transport http --scope local --client-id festapp-claude-code --callback-port 51789 festapp https://mcp.vstupenky.online/mcp
```

Open `/mcp`, select the server and authenticate. Sign in to vstupenky.online
in your browser, choose the occasions to share, and approve the connection.
Return to Claude Code and check the connection and available tools in `/mcp`.
If port 51789 is busy, choose a free port with `--callback-port`.

The initial connection starts with the base read-only scope. Claude Code's
`--scope local` controls where the server is configured. If your client supports
the server's incremental OAuth authorization for a particular tool, open that
tool and review the exact additional scopes requested before approving.
Otherwise use an approved client that can request the needed scopes explicitly.
Choose individual occasions for access to those occasions. Whole-organizer
consent can also cover future occasions and requested organizer-level operations,
subject to your existing role. For example, editing orders requires both
`festapp:orders:read` and `festapp:orders:write`, if the issuer permits them for
that client.

Self-hosted operators must [register the Claude Code client](../../docs/architecture/operations/remote-mcp-auth.md#claude-code-client-registration)
before using this command with their issuer.

### First-party consent

The pilot redirects OAuth connections to the configured tenant's
`/settings/mcp-connect` web-client page (no Flutter runtime is loaded). On vstupenky.online, use the existing application
login, select occasions and approve. The tenant exchanges the app access proof
for a separate MCP-owned Auth session over the first-party Edge broker. No app
refresh token is shared and no token is placed in a redirect URL. Deployment
variables and security boundaries are documented in the
[first-party consent contract](../../docs/architecture/operations/remote-mcp-auth.md#first-party-tenant-consent).

### Per-client data profiles

The protected server registration chooses `clients[].dataProfile` independently
of OAuth scopes, model vendor, client name, and event consent:

- `operator` (backwards-compatible default) preserves ordinary operator DTOs,
  including buyer fields and registration answers when the granted scopes and
  live event permissions allow them. Use a separate registered client for a
  trusted private model or native operator integration.
- `order-summary` exposes order identifiers/symbols, states, counts and monetary
  totals, withholding buyer contacts, notes, answers, field definitions and
  ticket/product free text. It also omits the connected user ID from context and
  permits only exact-symbol order search. Bounded incomplete search returns an
  explicit error rather than a false empty result. The catalog reader's
  additional operations limit participant, finance and waitlist details and
  restrict the columns of CSV export tools. Resource readback checks the same
  projection as export creation.

The public `festapp-chatgpt` registration must explicitly select `order-summary`
(as recorded in `integrations/chatgpt/client-policy.json`). A request, prompt or
OAuth scope cannot upgrade this server-owned profile. A private client selecting
`operator` still cannot exceed its independent scope ceiling, user consent or
live backend permissions. Existing native/operator clients retain their current
profile and operations; this is not a system-wide MCP redaction. Event labels,
aggregate reports and template configuration remain organizer-authored content.

## Generated public MCP reference

The organizer help links to `/napoveda/mcp-podporovane-operace/` (English preview:
`/napoveda/mcp-supported-operations/`). Its tool catalog and downloadable
`assets/mcp-reference.json` are generated from `Operations.catalog`, Zod input
schemas, the shared permission contract, consent translations and the checked-in
public ChatGPT client policy. No session, backend call or tool invocation is used.
The full operator implementation and the public summary projection are distinct;
the snapshot does not establish deployment or live grants.

```sh
pnpm --dir tools/festapp run docs:generate
pnpm --dir tools/festapp run docs:check
```

`automation/release/help/mcp-reference.json` is generated; do not edit it manually.
Help rendering checks its source digest without requiring operator dependencies.
`test/documentation.test.mjs` checks exact regeneration as part of the normal
operator test suite. A new tool, permission, input schema, client policy or consent
translation therefore requires regeneration before help can build.

Editorial CS/EN prompt examples live in `automation/release/help/mcp-prompts.json`.
Each references actual operation IDs; required scopes, tool links and public
ChatGPT eligibility are derived during help rendering. Unknown operations fail
the build. Add examples there rather than maintaining another capability list.


## Reproducible local functional acceptance

Use Node 24 and explicit `FESTAPP_AUTHORIZATION_DATABASE_URL` and
`FESTAPP_MCP_TEST_DATABASE_URL` values for the marker-verified loopback fixture.
The marked disposable database must be migrated through the latest repository
migration before tests start. The shared `assertSchema` guard rejects a stale
schema; fixture transactions insert synthetic data and never install application
SQL. Use the canonical local database bootstrap/migration workflow rather than
patching missing routines or changing migration ledger entries by hand.

`test/local/pilot.e2e.mjs` uses that same schema guard and actual local Auth, Edge,
OAuth and MCP. Besides the public summary client, its separate native operator
connection exercises form inspection, a versioned metadata/schedule save,
identical-command replay, persisted readback, a non-default event time zone,
the saved public link, scope denial and independent connection revocation.
This uses synthetic task data with cron and external email disabled. It does not
establish public ChatGPT acceptance or authorize production changes.

## Delegated integrations API (local implementation)

The existing hosted process now owns `/integrations/v1` for the global Festapp
and regional vstupenky.online facades. Configuration schema 3 requires explicit
client transport/resource/operation/scope/proof policy and endpoint bindings.
Schema 2 upgrades only to its historical MCP/Make boundary. New API connections
never adopt old Make/MCP tokens. Public addresses are prepared, not deployed.

Run `pnpm run api:generate`, `pnpm run api:check`, `pnpm run api:docs` using the
pinned package manager. Full offline reference artifacts are under
`contracts/api-v1/{global-api,regional-api}/docs/index.html`, with summary
variants in `profiles/order-summary/docs/`. API and docs ship in the same image.
`api:compatibility` intentionally blocks initial publication until an approved
released baseline is sealed. A generated file is not evidence of publication.

API and MCP use `DELEGATED_OPERATIONS` and the same `Operations` executor,
input/output validation, SQL authorization, preview/version checks and receipts.
Their hosted adapters also share the operation admission decision. An operation
outside the registered client policy returns `FORBIDDEN`. An allowed operation
missing from the current grant returns `INSUFFICIENT_SCOPE` with an OAuth
challenge for the transport's protected resource. Consent and ordinary resource
permissions are checked by the common executor. Both transports also use the
same ticket-layout write readiness check. MCP discovery omits unavailable
write tools, and direct calls through either transport return
`FAMILY_NOT_READY` until the backend enables that family.
The operator contract exposes 198 operations for Bearer clients and all 220 for
registered DPoP + PAR clients. The 22 sensitive operations additionally require
GoTrue-verified AAL2 authentication no older than 300 seconds; refreshing tokens
does not renew that authentication time. The first-party consent upgrades a
separate delegated session using the account's verified TOTP factor, preserving
the browser's independent refresh credential. API bodies cannot assert MFA.

### Multi-page forms

Read the saved layout with `festapp_forms_inspect` or `POST /integrations/v1/operations/forms.inspect`.
Page definitions are available in `authoring.form.data.pages` when the form has explicit pages.
Question IDs, page membership and order are in `authoring.fields`.

Save through `festapp_forms_save` or `POST /integrations/v1/operations/forms.save`
using the form and catalog versions from the read, a fresh `commandId` and
`form.client_capabilities: ["form_pages_v1"]`. Send the full list of pages with
stable UUIDs and zero-based `order` when editing the layout. Assign all root
fields when first splitting a form. For a new question, omit its `id`.
For a move, keep its existing `id`, set the destination `page_id` and update its
`order` and the affected siblings in the same save. Ticket subfields inherit
the ticket page. Use `pages: []` to return to a single implicit page.

A read-only connection can inspect its approved forms. Editing requires a
connection explicitly granted `festapp:forms:write` and authoring rights for
the event. Reload and reapply the intended change after a version conflict.
After a lost response, retry the same `commandId` with the original payload.

Consent defaults to seven days; explicit client policy may allow 30/90/365 days
with the fixed deadline and 30-day idle limit. Exact spent-token replay evidence
is packed into capped encrypted buckets in the existing store. No service
credentials grant exists. Registration ceilings never grant account roles or
expand existing connections; the user must explicitly approve the requested scopes.
Measurement approval requests use their own `festapp:unit-approvals:request`
scope rather than `festapp:unit-settings:write`: they email every organization administrator
for the selected organizer. Add it to a client registration ceiling only
where those requests are intended; existing settings grants do not include it.
Before offering it on a hosted tenant, deploy the tenant's first-party consent
and connected-applications UI that recognizes the scope. Then update the client
ceiling and have the organizer authorize it. If a request response is uncertain,
read the approval status before deciding whether to request again.

Artwork recovery is shared across API/MCP connections of the same actor and
canonical tenant. Preserve the full original `saveRequest`: repeating it retains
the same SQL command identity even when an outward reply was lost after commit.
Pending/resume handles unresolved upstream responses. Before upgrading a hosted
store, stop its runtime and run `migrate-layout-intents CONFIG --secrets SECRETS
--data DATA` with the remote CLI. This offline migration preserves legacy UUIDs
and baselines and fails closed for unknown owners or conflicting pending intents.
There is no request-time legacy-store fallback.

Make generation consumes the public regional summary contract and preserves
`festapp-make`, its callback and scope ceiling. It requires a new connection to
`https://mcp.festapp.net` for `https://api.vstupenky.online/integrations`.
The bounded migration example `examples/unified-api-migration-config.json` keeps
the original MCP resource and legacy transport on the same registered Make client
while issuing distinct new regional API grants. It does not copy credentials
between issuers or upgrade old grants. Keep any original issuer/store intact
until real consumers reconsent; do not relabel its audience.
Keep the current Make connector and connections unchanged until the existing review is accepted. API rollout does not authorize Make publication or cutover. See the
[cutover ledger](../../docs/plans/festapp-unified-api-DELETION-LEDGER-2026-11-13.md)
and [authorization recovery](../../docs/operations/festapp-api-auth-recovery.md).

The protected remote-runtime secrets may include `eventWebhookWorkerKey`, a
43-character base64url secret generated by `secrets init`. Provision only the
SHA-256 digest printed by `node src/remote/main.mjs secrets webhook-worker-hash
/protected/runtime-secrets.json` in each selected backend. This enables
[event-owned payment delivery](WEBHOOKS.md#event-owned-subscriptions) independently
of OAuth dispatch. Storage rekeying must preserve this field unchanged.
