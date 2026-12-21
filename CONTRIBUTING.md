# Contributing to Festapp

> **Single Source of Truth** for workflows, testing, and committing.

## 0. Developer Setup (First Time)

Follow [docs/setup/local_development.md](docs/setup/local_development.md) for
the supported Flutter/FVM and isolated database setup. Project-specific agent
rules are tracked in `AGENTS.md`, `CLAUDE.md`, and
`docs/architecture/ai_context.md`; no third-party skill repository is required.

## 1. Testing Workflow

### A. Broad test wrapper

Selects the repository's Web Client, SQL, client, Deno, image integration and
explicit automation lanes. Install their dependencies and choose a disposable
local database before running it. Without an explicit disposable `DATABASE_URL`, the wrapper acquires an owned
workspace. It never guesses an existing localhost database.

```bash
./automation/test_all.sh
```

The GitHub web regression jobs have a native local mirror:

```bash
./automation/test_ci.sh                    # All GitHub regression jobs
./automation/test_ci.sh seat-checkout      # Partial: SQL + real checkout browser
python3 automation/ci/run.py list          # Available job names
```

GitHub and the mirror consume the same unit DAG from
`automation/ci/checks.json`. Units declare dependencies, source inputs, test
groups and resource claims. The local scheduler bounds RAM, browser work,
cluster mutation and the single workstation Flutter slot. Required units with a
failed dependency are `INCOMPLETE`, never successful skips. All canonical job
names and exact-SHA release gates remain mandatory.

Install pnpm 11.24.0, FVM/project SDK, Deno 2.9.0, Supabase CLI 2.111.0, Docker,
psql and Chrome/Chromium for Flutter. After the frozen web-client install, run
`pnpm --dir web_client exec playwright install --only-shell chromium` to provision the managed
browser pinned by the declared Playwright dependency. Hosted lanes install its
system dependencies through `automation/ci/browser.sh`, downloading only the
headless shell used by the native suites. Seat CI overlaps this provisioning
with pulling the digest-pinned database image through
`automation/ci/prepare-seat.sh`; both must succeed before the lane runs.
Ticket Edge checks run alongside client preparation; all units remain required.
The mirror pins Node per job and shares a frozen package install only within the same run when Node,
manifests, lockfiles and the installed-module manifest match. Different Node
versions cannot concurrently rewrite shared dependencies. It never copies
`node_modules` between worktrees. Flutter's separate Chrome runner receives
`CHROME_EXECUTABLE`. PyYAML 6.0.3 is installed in an isolated cached Python
environment.

The PostgreSQL-only runtime is owned by `automation/local_db/runtime.py` and
`test-base.json`. It uses a pinned Supabase image digest and verified provider
SQL/roles, including actual Auth/Storage helpers and ACLs. No application or
production environment is loaded. Cron execution is disabled; pg_net workers
process a separate empty sink database, never test queues. Default ownership is
`festapp-sql-runtime` on **127.0.0.1:55542**; use
`FESTAPP_LOCAL_DB_PROJECT_ID`/`FESTAPP_LOCAL_DB_PORT` for another task-owned cluster.
Existing unowned containers or non-loopback mappings are rejected.

Behavior units receive unique lease-owned databases from immutable fenced
bases. Fingerprints include image/platform/toolchain, provider content, verified
baseline inputs, complete migration content/order, backfills, seed/owner tools
and canonical SQL. Literal nested seed includes, generator configuration and
validation-policy inputs are included transitively. Same-name rewrites invalidate
both bases and cached prefixes.
Append-only migrations can clone a verified prefix and execute the real tail;
full seat CI separately performs the real cold history replay and populated
upgrade proofs. Snapshot reuse never substitutes for the upgrade gate.

Logs, immutable `runs/<id>/receipt.json` and structured `timings.jsonl` live under
`~/Library/Caches/festapp-ci` (macOS) or `~/.cache/festapp-ci` (Linux).
`latest.json` is a path pointer. Receipts record selected units, source content,
actual tool versions, host load/swap, outcomes, host process-tree sampled RSS and
cleanup-inclusive elapsed time. Container memory samples are reported separately.
Set `FESTAPP_TIMINGS` for standalone profiling; traces omit query bodies, command
arguments and error contents. Node monotonic origins are per process: durations
are comparable, unrelated `monotonicStart` values are not.

`python3 automation/ci/run.py affected <paths...>` reports explicit affected job
recommendations. Unknown paths/tests request the full set; new test files must
have explicit inventory ownership. Hosted lanes verify complete coverage of every required unit; direct unit evidence may discharge unchanged verification. Preparation dependencies execute with their selected consumers. Explicit local lanes always execute their full inventory.
No source publication or production deployment is implied by these local tools.
A dirty receipt is development evidence, not a release attestation. The selector has a 20-second total evidence lookup budget and reports API calls, candidates and downloaded bytes; timeout conservatively executes tests. Baseline job/attempt timing is available through `python3 automation/ci/telemetry.py hosted-report festappnet/festapp <output.json>`, without dispatching runs. Measurements,
limits and the retirement ledger are recorded in
[`test-runtime-speedup-RESULT-2026-11-09.md`](docs/plans/test-runtime-speedup-RESULT-2026-11-09.md).

### Required web release CI gate

Before publishing shared changes, run targeted local tests of the affected
behavior. GitHub performs authoritative complete lane verification; a duplicate
full local mirror is not required. `automation/test_ci.sh` remains an explicit
full mirror for diagnosis, offline work and requested full verification. Before a
web release, all lanes in `automation/ci/checks.json` need successful coverage
in GitHub on the exact canonical `baseMainSha`. Each lane covers every declared unit by execution or identical-input direct evidence from successful main or internal-PR artifacts within the evidence window in `automation/ci/checks.json` (90 days from direct job completion). Mixed coverage is recorded explicitly in schema-2 receipts. Reused
evidence is recorded in the job summary;
it cannot refresh its own age. Missing evidence or an uncertain impact runs tests.
A failed baseline is still a blocked release. A build or local receipt does not
replace this gate. See [CI input reuse](docs/architecture/ci_input_reuse.md).

Draft pull requests defer the regression jobs until Ready for review. The first
ready check, later PR updates and pushes to main can reuse directly executed,
artifact-verified identical units from main or internal PRs. Changed units
execute with their preparation dependencies. Unknown inputs select the full scope. Manual workflow
dispatch, reruns and merge-queue checks always run full lanes.
Ready PR updates cancel superseded ready runs of that PR. Draft events have a
separate concurrency group. Pushes to main keep their own group.
The local mirror still executes explicitly selected lanes without GitHub reuse.

A main commit whose subject begins with `CI verified reuse: ` opts into one
proof job per workflow. Use this for a push expected to have complete verified
coverage, such as a documentation-only follow-up after green CI. Each group
verifies all its lanes on the exact checkout. A group with missing evidence
starts its ordinary parallel jobs. Ordinary pushes, PRs and reruns skip the
group job before it acquires a runner. Grouped main pushes use a separate
concurrency group so ordinary pushes can start independently.

After publishing main, inspect it before creating/pushing a tenant overlay:

```bash
python3 automation/ci/release_gate.py --source-sha <full-main-sha>
```

Path filters can omit jobs. If a required job is missing, dispatch its workflow
from `automation/ci/checks.json` with `gh workflow run <workflow> --ref main`,
checking that main still points to the intended SHA. Wait for completion and
repeat the gate. Do not dispatch Deploy or treat a queued workflow as success.

`automation/deploy_direct.sh` enforces the same gate before build and immediately
before upload, including `--skip-build`. The manual GitHub Deploy fallback also
requires it before tenant/build jobs. These entrypoints resolve the source from
committed tenant metadata, require its ancestry and a clean tree including untracked source files,
and reject tenant edits to the source-owned gate or required job contract.
Unavailable GitHub access, missing, pending, skipped, cancelled or failed checks
all block deployment. There is no bypass flag. The latest attempt of every job
must pass; any additional failed GitHub Actions check also blocks release.


Public form startup has a real Chromium gate in `automation/test_web_startup.sh`
and every web release build. Install the frozen web-client dependencies and
provision the browser with `pnpm --dir web_client exec playwright install chromium`.
The declared Playwright SDK owns one headless, muted browser per suite and a fresh
nonpersistent context per scenario. All fixture traffic, including service
workers and WebSockets, passes through an owned proxy limited to registered
loopback origins. The explicit measurement `--live-gtm` diagnostic additionally
permits its exact approved Google Tag Manager origin; ordinary CI remains local.
Theme fixtures set the main page preference through the public CDP session API,
preserving cross-origin iframe media behavior. Interactive agent-browser use is
separate from the deterministic test and release contract.
`pnpm --dir web_client run test:form-access-browser` exercises the real HTML,
Main startup, unbranded form routing, catalogue login/Google handoff and editor/visitor access
for open and closed forms. Backend transport and the final provider/admin
handoffs are simulated; element visibility is checked in the browser.

The Google broker also runs against actual SQL in the database-regressions CI job.
To reproduce it against a bootstrapped disposable local database, run:

```bash
GOOGLE_AUTH_DATABASE_URL="$DATABASE_URL" deno test --allow-env --allow-net --allow-read --allow-run=psql supabase/functions/_shared/googleAuthFlow_test.ts
```

This mode rejects remote/unmarked databases and rolls back admission counters.

The database must already be running; this command does not start it. Every
selected lane reports PASS, FAIL or INCOMPLETE with monotonic elapsed time.
Missing required tools, credentials or files make the run incomplete and nonzero.
Failures do not prevent later selected lanes from running. Established optional
skips inside individual tests retain their own test-runner semantics.
A JSON summary is written under `FESTAPP_ALL_RESULTS` (a fresh temporary directory
by default). The web lane retains its 60-second timeout and executes `pnpm test`;
timeout and interruption terminate the owned process group, including descendants.
The web runner discovers all `tests/**/*.test.js` files recursively. Independent
web files run in four isolated Node processes; `tests/database/` runs afterward
with one process to preserve shared disposable-database fixture ordering. Both
batches run even when the first fails, and either failure makes the command
nonzero. Generated embed, measurement and email-TLD checks still run first.
Use pnpm 11.24.0 for JavaScript packages; install with
`pnpm install --frozen-lockfile` in the package directory.

Scopes are `web`, `db`, `flutter`, `integration` and `automation`. Both `db` and
`integration` also run the Deno lane. `automation` uses `automation/test_all_commands.json` as its explicit
command list; it does not discover every test in that directory.

### B. Running Only Database Tests

Use when modifying SQL functions or migrations.

```bash
./automation/bootstrap_local_db.sh             # Prepare/reuse a verified clean base
./automation/bootstrap_local_db.sh --upgrade   # Real full supported-history replay
node web_client/scripts/run_db_tests.js        # Acquire clone, run full SQL inventory, release
node web_client/scripts/run_db_tests.js database/tests/path/to/test.sql
node web_client/scripts/run_db_tests.js --group seat-order-payments --list
python3 automation/local_db/runtime.py exec -- node --test web_client/tests/database/retired_waitlist_registry.test.js
./automation/bootstrap_local_db.sh --status
./automation/bootstrap_local_db.sh --prune
./automation/bootstrap_local_db.sh --stop
```

The public SQL CLI and broad wrapper acquire from the same owner when no
explicit disposable `DATABASE_URL` is supplied. They do not guess a running
localhost port or load production defaults. Explicit marked local fixtures remain
supported for deliberate upgrade/transport work. Pools close before lease
release; active connections, bad markers or live leases block cleanup/stop.
Pruning checks persisted run/database ownership, PID start identity and age; it
never drops a database merely because its name has a matching prefix.

SQL groups install public assertion/scanner helpers once in the disposable
workspace and use a bounded work-conserving pool, one sequence-maintenance
barrier per group, and session cleanup after every file (rollback, role reset, temporary
objects/GUC/advisory-lock discard). Notification fixtures retain their real
projector lock and are explicitly serial within a workspace. Actual multi-client
concurrency scenarios remain real. First-attempt failure always fails the gate;
`--diagnostic-retry` records additional outcomes without turning a failure green.
Unknown filters and empty selections fail. `FESTAPP_SQL_CONCURRENCY` supports
bounded experiments; default 2 limits pressure when several isolated units run
together. In the pre-main-integration 108-execution matrix, 2/4/5 workers took 15.72/14.14/13.75 s
and used 347.0/375.8/432.9 MiB sampled PostgreSQL container memory. An earlier
matched matrix took 19.08/19.45/28.84 s; higher concurrency was less predictable.
Declared resources serialize shared fixture mutations; rollback fixtures that
truncate shared tables run exclusively within their workspace.

Provider artifacts are generated only from a fresh isolated CLI provider:
`python3 automation/local_db/provider/generate.py --output /absolute/new/path`.
Review schema/ACL/role parity and digests before replacing versioned artifacts.
Normal SQL runs pull only the pinned PostgreSQL image; artifact regeneration is
an explicit authoring operation and may pull the CLI's provider prerequisites.
No live PGDATA is restored across hosts or architectures; hosted runners build
from the verified initialization artifact and actual migration engine.

The separate payment-reference transport gate retains its explicit
`PAYMENT_REFERENCE_DATABASE_URL` contract. Canonical seat upgrade, Stripe and
seating fixtures use runtime-owned clones while still reconstructing and
executing their actual populated predecessors and forward migrations.

### C. Client tests

```bash
./automation/test_client.sh              # Complete Dart + Flutter client suite
./automation/test_client.sh core         # Partial: portable package only
./automation/test_client.sh flutter      # Partial: Flutter lane only
(cd packages/festapp_core && fvm dart test test/sync) # One core area
fvm dart test test_dart                  # Dart/VM adapters and SDK contracts, no engine
fvm flutter test --concurrency=1 test/sessions/shared_czech_test.dart # One environment group
fvm flutter test test/components/forms/default_values_cases.dart # One suite
```

Resolve dependencies with `fvm flutter pub get` in the repository and
`fvm dart pub get` in `packages/festapp_core` before running the client runner.
The complete command runs the architecture check, core and native Dart adapters
together, then Flutter, each exactly once. It checks semantic discovery against
the migration inventory and propagates every
failure. It works from any working directory and needs no backend credentials.
Separate JSON results and lane timings are saved in a temporary directory; set
`FESTAPP_CLIENT_RESULTS` to select an artifact directory. Dependencies are not
resolved during measured test runs. `fvm flutter test` alone covers only the
Flutter lane. Pure rules belong in the core package; application composition
chooses their storage, network and platform adapters explicitly.

The client runner uses one worker per lane. `FESTAPP_CLIENT_CONCURRENCY=1`
is accepted; other positive values are rejected under the workstation policy.
Run only one Flutter task across the workstation at a time.
Small compatible suites share an engine through `registerClientSuites`; verify
both normal and `FESTAPP_FIXTURE_ORDER=reverse` group orders when changing them.
For the measured local performance changes and remaining limits, see
[`docs/development/local-test-performance-2026-11-06.md`](docs/development/local-test-performance-2026-11-06.md).

Small suites in the same feature share a `<feature>_unit_test.dart` or
`<feature>_widget_test.dart` entrypoint to avoid starting a Flutter engine for
each file. Their original
tests live in `*_cases.dart` files, each with its own `main()`, registered under
a named `group` in the entrypoint. Flutter discovers only the entrypoint during
a directory run; explicitly naming a cases file still runs that suite directly.

Add new tests as `*_test.dart` by default. Use `*_cases.dart` only when importing
and registering it in the feature entrypoint. Group related widget suites only
when their setup and teardown can safely share one engine. Keep tests that
replace platform singletons, use custom bindings, or leave process state behind
in separate `*_test.dart` files. Shared suites must use local instances or
restore any state they change; setup and teardown hooks belong inside their
named group. Initialization that mutates shared state belongs in scoped hooks,
not in the suite's `main()`.

The exact remaining Flutter roots and reasons are listed in
`automation/client_test_classification.json`; the architecture guard rejects
missing/stale classifications, registration-time resource setup and private
SDK fixture imports. Localized suites use the public widget/delegate fixture. Explicit
physical-source moves and added parent groups preserve semantic test origins.
Fixture contracts live in `test/support/fixtures/README.md`.

For a comparable measurement after implementation is final:

```bash
python3 automation/benchmark_client.py --output /tmp/festapp-client-benchmark
```

This runs the complete command once to warm it and three times for the median,
checks source/lock/tool inputs before and after every run, and records each
lane, counts, SDK/host and sampled owned-process RSS. It fails on test/inventory
errors or changed inputs; unmet performance targets remain explicit in JSON.
The pre-existing loopback-only GoTrue SDK test is in `test_dart/integration`;
it retains its explicit skip without its `FESTAPP_FIXTURE_*` environment.

`test_client.sh` already passes `--no-pub` to its Flutter lane and does not
accept that flag itself. When running `fvm flutter test` directly, add
`--no-pub` only after resolving dependencies.

### D. Troubleshooting

If a test fails saying "function does not exist":

1. Verify the runner is using the dedicated local database. If its schema is
   stale, rebuild it with `./automation/bootstrap_local_db.sh`; this deletes
   that fixture's data.
2. Check that every active migration has a unique 14-digit timestamp.
3. Run schema check tests if available.

### E. Remote database and Edge Function changes

Do not use a remote database as a substitute for the isolated test database.
Version every SQL change in the repository and deploy it through the approved
release workflow to the canonical self-hosted backend at `https://api.festapp.net`.
The production switch completed on 2026-09-10. Former cloud sources are frozen
retention/reconciliation targets; routine changes must not reopen their writes.

For a production tenant, require `BACKEND_ACTIVATION_PHASE=canonical` in
its `automation/project.conf` and verify the published
`WEB_LINK/backend-activation.json`: tenant ID, canonical generation and endpoint
must match the selected configuration. Verify
`BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID` and any `FORCE_OCCASION_LINK`
in that same canonical database before reading event or user data. Stop on a
mismatch. `SUPABASE_URL` can be a compiled legacy mobile fallback; neither it
nor a project ref in `.env.local` selects the live database. The shared main
configuration is a development template, not evidence of a tenant's activation.

Deploy Deno functions from their checked-in
`supabase/functions/<name>/` source and follow
[docs/backend/edge_functions.md](docs/backend/edge_functions.md).

## 2. Secrets & Configuration

- **Local**: Ignored `.env.local` holds private local inputs for scripts that
  explicitly load them. Follow service-specific secret paths and production
  private-input schemas; never expose private values through Vite/client assets.
- **Web Client**: Generated public settings in `web_client/src/app_config.js`,
  sourced from `automation/project.conf`; no service-role or provider credentials.
- **Database**: `DATABASE_URL` required for test runner.

## 3. Security Audit (Before Commit)

**CRITICAL**: Every time you write a new PostgreSQL function (RPC), especially
with `SECURITY DEFINER`, you MUST verify:

1. **Search Path**: Use `SET search_path = public, extensions`. Qualify every
   `eshop` object explicitly (for example `eshop.orders`); never add `eshop` to
   the search path.
   - _Why?_ Prevents search_path hijacking where malicious users create objects
     in public schema.
2. **Permissions Check**: If the function modifies data or returns sensitive
   info, it MUST check permissions.
   - Example: `PERFORM public.check_is_admin_for_bank_account(p_account_id);`
   - _Why?_ `SECURITY DEFINER` runs with superuser-like (or owner) privileges,
     bypassing RLS. explicit checks are mandatory.
3. **Input sanitization**: Avoid `EXECUTE` with raw strings. Use `format()` or
   parameter binding.

## 4. Commit Workflow

Festapp releases share one software version/build pair from
`automation/release/software-version.conf` on main. Advance it once above the
highest already released build for a new software generation and reuse it
across the authorized tenant/platform releases. Upgrade stale tenant bases
before releasing; never choose a separate package version or retain an old
tenant counter. `increment_version.js` updates this owner and generated leaves.
`project.conf`, pubspec and web metadata do not independently own versions.
Android builds and Play operations run only in the GitHub-hosted release lanes.

Shared application, SQL, Edge, worker, test and generic automation changes are
made on a branch from `main`. A `prod/*` change may contain only an approved
tenant overlay path and must record the main SHA it overlays. Before proposing a
production-branch commit, run the checker extracted from that recorded main SHA
as documented in `docs/architecture/tenant_overlays.md`.

Tenant releases are sequential. Push exactly one `prod/*` release, then run the
canonical `automation/deploy_direct.sh` path or explicitly dispatch the GitHub
`Deploy` workflow for that exact branch. Wait for deployment to finish and
complete the public production smoke test before preparing or pushing the next
tenant release. A push alone never starts a production build. Do not batch,
queue, or run several Flutter tenant builds in parallel unless the user
explicitly asks for that specific release batch.

Follow this checklist **before** every commit:

### Step 1: Configuration Check

Ensure your local configuration is applied to the code:

```bash
./automation/apply_config.sh
```

### Step 2: Cleanup and Hygiene

Ensure the codebase is clean:

- **Remove Temporary Files**: `rm database/tests/temp_*.sql`,
  `rm web_client/scripts/temp_*.js`, `rm analysis.txt test_results.txt`.
- **Remove Dead Code**: Delete unused files/comments.
- **Remove Debug Logs**: No `console.log` in production code.

### Step 2.5: Dealing with Complex Refactors (Checklist Strategy)

If you are dealing with a complex issue (e.g., data leaks, wide-spread API
changes):

1. **Search**: Use `rg` and `rg --files` to identify all affected files.
   - Example: `rg -l "CREATE OR REPLACE FUNCTION" database/tests`
2. **List**: Create a checklist in `task.md` or a temporary artifact.
3. **Execute**: systematically go through each file in the list.
4. **Mark and Verify**: Check off each item as you fix it. Verify after each
   batch.

### Step 3: Verify Integrity

Run checks appropriate to the change and required by repository/user
verification scope. For a full validation, run the broad wrapper with explicit
local database configuration and inspect every lane as described above.

```bash
./automation/test_all.sh
```

> A skipped or warning-only failed lane is not a passing full validation.

### Step 4: Synchronize Translations

If you modified `en.json` or `cs.json`:

1. **Unify** (Flutter <-> Web):
   ```bash
   node web_client/scripts/unify_translations.js
   ```
2. **Reorder** (CS structure matches EN):
   ```bash
   node web_client/scripts/reorder_cs_like_en.js
   ```

### Step 5: Stage and Commit

Review status, stage, and commit.

Stage only the files belonging to the change. Agents follow `AGENTS.md` and the
user's explicit commit and publication scope.

Changes adding at least 10,000 text lines require a concrete explanation,
including ordinary source, tests, lockfiles and documentation. Explain the
purpose, affected files and why a smaller change is insufficient in a
`Large-change-reason:` commit trailer (at least 80 characters). The
`server-policy` job checks both individual commits and the complete push/PR,
including additions deleted again within the same change. Agents must also
explain this growth to the user before publication. This records justification;
it does not replace human review or establish that the explanation is correct.

Run `python3 automation/check_repository_growth.py --base <base-sha>` locally
against committed changes. There are no path exemptions for large text files;
binary files have no line count. The existing API artifact prohibition remains
unconditional.

```bash
git status
git add path/to/changed-files
git commit -m "feat: description of changes"
```

## 5. Web Client Development

The `web_client/` directory contains a standalone vanilla JavaScript application
for public-facing features (forms, blueprints, e-shop). It is separate from the
Flutter app but shares the same Supabase backend.

### Setup

```bash
cd web_client
pnpm install
pnpm run dev    # Vite dev server
pnpm test       # Node.js native test runner
```

### Component Pattern

Page components extend a base class (`src/components/base/component.js`) with a
standard lifecycle:

- `init()` - Initialize state and fetch data
- `render()` - Build DOM elements
- `clear()` - Cleanup listeners and DOM

Small widgets such as dialogs and floating action buttons need not inherit
this page lifecycle.

### Key Directories

- `src/components/` - UI components (forms, blueprint, eshop, feedback, etc.)
- `src/services/` - Singleton services (supabase, router, auth, theme, localization, rights, seo, time)
- `scripts/` - Build tools (version sync, DB test runner, translation scripts)
- `tests/` - Test files organized by area (components, core, forms, logic, issues)

### Relationship to Flutter App

- Both apps share the same Supabase backend (same PostgreSQL functions/RPC)
- Configuration is shared via `automation/project.conf` (propagated by
  `apply_config.sh` to both `lib/app_config.dart` and
  `web_client/src/app_config.js`)
- Translation keys should be kept in sync using `unify_translations.js`

## 6. Edge Function Development

Edge Functions live in `supabase/functions/` and are written in TypeScript for
the Deno runtime.

### Local Development

```bash
# Serve locally
supabase functions serve <function-name> --env-file .env.local

```

Production deployment uses the canonical reviewed Function bundle, not the
cloud CLI deploy command. Follow [Edge deployment](docs/backend/edge_functions.md#deployment).

### Shared Utilities

Common code lives in `supabase/functions/_shared/`:

- `supabaseUtil.ts` - Admin client, template fetching
- `emailQueueClient.ts` / `emailDelivery.ts` - Render and encrypt snapshots,
  enqueue durable intents, and optionally await provider acceptance
- `emailSender.ts` - SES transport used only by `process-email-queue` after the
  canonical SQL send gate grants its fenced permit
- `auth.ts` - Request authorization (`authorizeRequest`)
- `utilities.ts` - General helpers

### Testing

Edge Functions are tested as part of the full test suite
(`./automation/test_all.sh`). For manual testing, use `curl` or the Supabase
Dashboard.

## 7. Code Review Checklist

Before submitting code for review, verify:

### Dart / Flutter

- [ ] No `print()` statements in production code (use proper logging)
- [ ] No hardcoded strings in UI (use `*_strings.dart` localization pattern)
- [ ] `ExceptionHandler.guard()` used instead of raw `try-catch` in UI code
- [ ] `RightsService` checked before displaying admin/editor features
- [ ] No `dart:io` imports in shared UI code (breaks web)

### SQL / PostgreSQL

- [ ] `SECURITY DEFINER` functions have `SET search_path = public, ...`
- [ ] Permission checks present (e.g., `check_is_editor_order_on_occasion`, `check_is_manager_on_unit`)
- [ ] No `EXECUTE` with raw string concatenation (use `format()`)
- [ ] Function follows `verb_noun` naming convention
- [ ] Corresponding test in `database/tests/`

### Web Client

- [ ] No `console.log` in production code
- [ ] Event listeners cleaned up in `clear()` method
- [ ] Supabase calls use service layer (not direct client access)

### Edge Functions

- [ ] CORS headers present on all responses
- [ ] Auth check via `authorizeRequest()` for sensitive operations
- [ ] Error responses include proper HTTP status codes
- [ ] Shared code imported from `_shared/` (no duplication)

Hosted canonical lanes archive their immutable run receipts, timings and unit logs
for the configured 90-day retention window, including failed runs. The artifact is named by job and attempt;
local receipts keep the same structure under the documented CI cache.


### Flutter CI session ownership

`client-browser-contract` runs the Flutter Chrome contracts in one invocation:
`test/browser/browser_preference_store_test.dart` and
`test/components/html/html_image_preview_cases.dart`. `navigation-interactions`
retains its VM and unsupported-application variant; its compatible default
suites register through `automation/testing/navigation_default.dart` and the
existing scoped `registerClientSuites` helper. Root backend/service environments
and different locale/compile/browser environments keep their original boundaries.
The ticket rendering root runs in `ticket-rendering-contracts`. The remaining
ticket cases run in `ticket-preview-and-delivery`.
The CI subset entrypoint lives outside default test discovery; full-client
registrations remain authoritative for their existing roots.

The existing `automation/client_test_inventory.json` records original semantic
cases and skip states for ticket, navigation and Flutter browser units. Both
local mirrors and hosted lanes enforce those inventories. Keep the canonical public
release jobs; moving a case between owners must move its workflow source filters
and inventory coverage too. Use `FESTAPP_FIXTURE_ORDER=reverse` to verify the
scoped navigation registrations in reverse order.

The large preview JPEG is immutable test data generated by
`fvm dart run automation/testing/generate_preview_image_fixture.dart`.
Its generated Dart representation works in both VM and browser without adding
production assets. Use the generator's `--check` mode when maintaining the fixture.
Every browser run asserts its original byte length and SHA-256 without repeating
JPEG encoding. The browser still decodes the same 3000x2000 JPEG
and verifies the 1200x800 preview and unchanged source bytes.

### Local web build cache and prebuilt uploads

`automation/build_web_bundle.sh <cloudflare|static>` remains the only compiler
orchestrator. Hosting adapters finish and verify their bundle before sealing
`festapp-version.json.buildReceipt` with its full inventory in
`build/web-build-receipt.json`. Flutter and Vite cache their raw output separately
under `${XDG_CACHE_HOME:-$HOME/.cache}/festapp/web-build/`. Restored files are
copied before font/JS processing, version stamping, content rendering and PWA/CSP
generation. Preflights and final verification still run on hits. The exact-source CI gate
owns the startup suite, preserving main's removal of duplicate release tests.

`automation/web_build_inputs.json` declares conservative input ownership. Unknown
tracked or untracked files affect both compilers. Ignored generated assets and
Vite `.env*` files are included explicitly. Resolved dependencies, actual SDK and
compiler bytes, tool versions, file paths/modes, tenant, build policy and relevant
environment are fingerprinted by `automation/lib/web_build_cache.mjs`; source SHA
and mtime are insufficient. Receipts contain hashes, never environment values or
the private backend release manifest. Flutter version-only reuse is enabled only
for the SDK revision and compiler bytes proved in `flutterVersionPackaging`.
Other SDKs conservatively include version until equivalent evidence is added.
Vite's `APP_VERSION` remains a compilation input. Restored Flutter metadata,
HTML, bootstrap, main/deferred filenames and PWA state receive the current
release identity during assembly. Native PackageInfo is unchanged.

Build preparation uses `apply_config.sh <config> --build` to configure the
catalogue without rendering disposable public documents. Help/organizer pages
are rendered once against the completed Vite runtime. Their content can change
without either compiler; SEO changes that modify the Vite HTML still invalidate
Vite. A separate complete bundle fingerprint protects packaging-only changes
when validating an upload retry.

Installed dependency hashing preserves actual bytes, modes and alias targets.
Only pnpm's administrative `prunedAt` and `lastValidatedTimestamp` are normalized;
changing installed code, settings or dependency bindings invalidates the key.
The final hosted bundle excludes Flutter's incremental `.last_build_id` scratch
file; its original raw identity remains in component provenance.

The log distinguishes hits and misses (`inputs-or-first-build`, `invalid-entry`,
`disabled`). An invalid or incomplete cache entry rebuilds. To diagnose a cache
problem, run the same adapter with `FESTAPP_WEB_BUILD_CACHE=off`; this disables
reuse without weakening checks. Per-key locks and the shared Flutter compile
lock serialize writers. Interrupted owners with no live compiler can be
recovered; inspect owner metadata before manually removing an incomplete lock.
Sealing retains up to 12 recent unlocked entries per component, with a 30-day
maximum age. Cache cleanup never traverses other worktrees.

`automation/deploy_direct.sh --skip-build` validates the receipt and exact file
inventory, including unexpected additions, current source inputs, packaging
revision, tenant, hosting target and version before uploading. Reuse the original
verified `build/web` for an upload retry. On mismatch rebuild through the normal
adapter; do not edit or bypass the receipt. Exact-source CI admission and image
and backend preflights remain mandatory.

Build/deploy logs emit `timing phase=... seconds=... status=...` and total time,
including failed attempts. Measure cold (`FESTAPP_WEB_BUILD_CACHE=off`) and warm
builds on the same disposable tenant checkout, sequentially, three times per
main scenario. Include startup tests in total time and report median/range.
Local measurement never calls the deploy script. Commands, raw-output version
proof, artifact parity and measured results are recorded in
`docs/plans/build-speed-RESULT-2026-11-11.md`.
