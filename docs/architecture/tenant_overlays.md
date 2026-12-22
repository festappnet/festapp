# Canonical main and production tenant overlays

`main` owns all shared Flutter, web, SQL, Edge Function, worker, test,
configuration-generator and release-tooling code. Production branches are
forward-only deployment overlays over one recorded main SHA; shared features
must never be implemented by deleting source files or checking a Git branch at
runtime.

## One software version

`automation/release/software-version.conf` is owned by main and supplies one
version/build pair for every tenant and platform. `project_version.mjs` reads
that file; configuration generation, web builds, iOS and Android release tooling
all consume it. `VERSION` in `project.conf` is only a generated projection.
Older tenant input values and inherited environment values do not select versions.
The same file pins `FLUTTER_VERSION` for every overlay. Tenant generation
updates the local FVM and IDE settings from that canonical pin.

Advance the shared generation above the highest existing released build once,
then reuse that same generation for each selected tenant/platform release.
Never bump a package separately. If a store has already consumed that build,
advance the shared generation on main. Historical installations retain their
published versions until their next authorized release; no automatic rollout
to other tenants is implied.

A release must upgrade an older tenant to the verified main generation before
building it. Android planning rejects a source whose software version differs
from the release tooling's canonical version, and AAB verification checks the
actual version name and code against the immutable source. Android builds and
Play access run only in the GitHub-hosted release workflows.

Each production branch owns `automation/project.conf`, explicitly listed brand
assets and namespaced legal/store/offline-map/recovery data. It also records:

```json
{
  "schemaVersion": 1,
  "tenantId": "csmostrava2026",
  "baseMainSha": "<40-character-main-sha>"
}
```

Custom font binaries live under tenant-owned `fonts/` paths. `FONT_FILES` in
`project.conf` lists those source files; `apply_config.sh` generates their web
copies and the Flutter/web font declarations. `FONT_FAMILY_BASE` alone does not
select font files.

`web/loading-logo.svg` is a generated copy of the configured `DARK_LOGO_ASSET`.
The Flutter startup screen selects it with `WEB_LOADING_LOGO_ASSET=loading-logo.svg`
and lays out the wordmark above its loading indicator. Its accent color is
generated from `THEME_SEED_2`, matching the dark-theme brand accent. Installation/PWA icons
remain separate brand assets; custom tenant startup assets remain configurable.
`WEB_LOADING_STYLE=brand-outline` selects the canonical product outline/fill
loop. `WEB_LOADING_ANIMATION_ASSET` and `WEB_LOADING_DARK_ANIMATION_ASSET` select
the light/dark SVG animations. The shared Flutter painter consumes paths
generated from each product's canonical SVG geometry and loading timeline.
Global uses its symbol alone; both
products share the outline/fill generator and reduced-motion/pulse behavior.
Other profiles default to their existing spinner; they do not display this logo.
`WEB_LOADING_BACKGROUND` defaults to `#242424`. `WEB_BRAND_ICON_DIR` optionally
selects an icon export set. The generator emits normal/dark public logos and
loading adapters. These product assets do not replace the Festapp signature.
Absolventský Velehrad uses its own logo and browser icons from its production
overlay. The generator requires `assets/icons/absolventsky-velehrad.png` and an
icon export under `assets/brand/absolventsky-velehrad/web-icons` for the
activated AV profile. For Android package `fstapp.AV25`, the configuration
generator selects the main-owned `ic_launcher_absolventskyvelehrad` mipmaps in
the manifest. Android uses this application icon in system notifications.

Translations under `assets/translations/` are shared application content owned
by `main`. Tenant overlays must not replace whole translation catalogs.

The allowlists, generated-path list, metadata schema and drift checker are
loaded with `git show` from `baseMainSha`. A production branch cannot expand its
own policy. The checker creates a fresh archive of main, overlays only approved
source/data paths, runs `automation/apply_config.sh` once and compares generated
leaves byte-for-byte with the branch:

```bash
git show "$BASE_MAIN_SHA:automation/check_tenant_branch_drift.sh" >/tmp/check-tenant-drift.sh
chmod +x /tmp/check-tenant-drift.sh
CANONICAL_MAIN_REF=origin/main /tmp/check-tenant-drift.sh \
  "$BASE_MAIN_SHA" "$TENANT_ID" HEAD
```

Never generate tenant B over tenant A's mutated tree. Start from a clean main
tree for every profile. `automation/tests/tenant_config_matrix.test.sh` proves
idempotence and cross-tenant isolation with synthetic public identities.

## Required legal and support contract

Every tenant `automation/project.conf` must define `PRIVACY_URL`,
`PRIVACY_CHOICES_URL`, `TERMS_URL`, `SUPPORT_URL`, and `DELETE_ACCOUNT_URL` on
the configured HTTPS deploy origin at their canonical paths. Tenant-owned
Markdown in `automation/release/legal/` is the source for the four public legal
and support documents; their `web/` HTML files are generated leaves and must
never be edited independently.

`automation/apply_config.sh` fails before generation when a required value or
source is missing. `automation/verify_web_build.mjs` rejects missing, duplicate,
foreign-branded, or SPA-fallback output, and
`automation/verify_web_deployment.mjs` repeats those checks against the live
deployment. An HTTP 200 alone is not proof that a legal route exists.

## Normal tenant upgrade

1. Develop and validate shared behavior with targeted local tests. GitHub
   owns authoritative complete lane verification; the full local mirror is
   optional unless explicitly requested. After publishing main, run `python3 automation/ci/release_gate.py
   --source-sha <full-main-sha>` and require all canonical GitHub jobs to pass for
   that exact commit before creating/pushing the overlay. Missing or failed
   checks, including pre-existing failures, block release. Current jobs may
   reuse verified unchanged lane inputs under `ci_input_reuse.md`; a skipped
   whole job is not a pass. See CONTRIBUTING.md.
2. Merge the exact verified main commit forward into the production branch.
3. Reapply only tenant source/data overlay paths from the pre-cutover tip.
4. Run `automation/apply_config.sh automation/project.conf` from the fresh main
   template and update `automation/tenant-overlay.json`.
5. Run the main-owned drift checker and targeted tenant build tests.
6. Commit/push/deploy only through the separately approved release workflow.

To stage a Cloudflare web release ahead of activation, run
`bash automation/cloudflare_build.sh` from the prepared tenant checkout. To
upload the sealed artifact, run `automation/deploy_direct.sh --skip-build`
with the same checkout, build overrides and protected release input. Both
entrypoints load the same exported tenant configuration. Receipt verification
still rejects changed source, compiler inputs or artifact bytes.

Conflicts in shared source always resolve to main's canonical content. A
conflict in an allowed overlay path is an explicit tenant decision; blanket
`ours` resolutions are forbidden.

## Release CI and dependency maintenance

Release admission requires every canonical source CI job, including failures in
additional source workflows. GitHub's automatically generated Dependabot updater
is dependency-maintenance automation, not source verification. Its check is
informational only when Actions API metadata confirms the exact generated path
`dynamic/dependabot/dependabot-updates`, `dynamic` event, `dependabot[bot]` Bot
actor, matching source SHA and check suite. A repository workflow with the same
job name, missing lookup metadata, or a required job always remains blocking.
Security-audit failures and Dependabot security alerts are not dismissed by this
classification.

## Private input boundary

Festapp owns public schemas and authorization/business logic.
`automation/private-inputs.schema.json` and
`automation/tenant-external-services.schema.json` declare input names and
types without values. The designated private configuration repository or an
approved secret manager owns private
credentials, provisioning material and production seed payloads. Missing
required input fails closed; the repository never searches an implicit sibling
directory or prints a supplied value.

The `AGREEMENT_PDF` external-service contract is the canonical source for
tenant organizer, clause, logo and font values used by
`generate-order-agreement`. The old tenant-named endpoint has no runtime caller
in main and is removed from the source tree. Deploying the canonical endpoint
and provisioning its tenant data are separate operational steps.

## Global and Czech ticketing profiles

`prod/festappticketsglobal` is a thin deployment overlay over the same main-owned
core as `prod/festapptickets`. They may share backend organization 3; Git
branch identity is not a database authorization boundary. Do not switch shared
organization defaults to configure one web profile.

The Global source allowlist permits deploy configuration and explicitly named
brand/icon assets only. HTML/CSS/components, SQL, Edge Functions, translations,
product videos, shared capture storyboards and release tools belong to main.
Generated differences are accepted only when `apply_config.sh` reproduces them.
Never copy a translated implementation onto a tenant branch.

When a real additional difference is necessary, add its narrow source/data path
to the main-owned policy, explain the reason and prove it with drift/replay
checks. Do not add broad source-directory exceptions or resolve shared-code
conflicts with tenant-side `ours`. Update main once, merge it forward into each
explicitly requested tenant, reapply the profile and regenerate. A second tenant
is not implicitly authorized for a release by a shared change.

Both locales use `automation/landing_capture/scenarios/storyboard.json`. Native
scene geometry, prices, action order, camera and editing are shared. Locale files
carry only text. Capture-pair evidence is required before calling a replacement
video an original-scenario reproduction; see the capture scenario README.
