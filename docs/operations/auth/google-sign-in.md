# Google sign-in broker

Implementation: `docs/plans/google-sign-in-plan-2026-10-01.md`.
Local validation and console evidence: [historical evidence and recovery](../../archive/repository-artifact-followup-2026-10-21.md#google-sign-in).

## Scope and evidence

This guide retains the initial setup snapshot below. Server installation and
selected web rollout were subsequently recorded in the
[FestApp rollout](google-sign-in-live-rollout-2026-10-02.md) and
[vstupenky rollout](vstupenky-google-rollout-2026-10-02.md), with
[context fixes](google-login-context-fixes-2026-10-02.md) and
[organization setting](organization-google-login-setting-2026-10-02.md).
Those dated receipts supersede the initial "not installed" statement for their
named scope; they do not prove current native or other-tenant readiness. Select
and verify the intended tenant/client before applying any provisioning step.

## Initial console/setup snapshot (before server rollout)

Google Cloud project `festapp-d23ef`, brand FestApp, External audience, publishing
status **In production**. The dedicated Web application OAuth client is recorded
in `google-console-config.json`. Its sole redirect is
`https://api.festapp.net/functions/v1/google-auth-callback`. It uses only openid,
userinfo.email and userinfo.profile. No native Google SDK/provider credentials
are shared with Mendelio. This is a server OIDC client for all FestApp adapters.
Authorized brand domains: vstupenky.online, festapp.net. The consent homepage,
privacy and terms point to vstupenky.online. No sensitive/restricted scopes or
logo verification were requested.

Local credentials are in ignored `automation/auth/.env.local`, mode 0600.
Do not print, commit or include that file in build output. They have **not** been
installed on the server. Google Console configuration is not an application deploy
or proof of a live end-to-end login.

## Provisioning procedure (original rollout scope)

1. Rehearse migration `20261001150000_google_auth_broker.sql` on the canonical
   backend. Apply through the existing approved migration path. It creates RLS
   protected identity, attempt, rate-limit and distributed lease tables and an
   cleanup function. No existing UUID/email backfill is performed. The canonical
   self-hosted database has rehearsal cron stubs; its real pg_cron extension is
   in the control-plane `postgres` database. After applying the migration, run
   `install-google-auth-cleanup.sh` on the host with the canonical database and
   `FESTAPP_GOOGLE_CLEANUP_INSTALL_ACK=install-google-auth-cleanup-on-canonical-database`.
   This schedules only the Google hourly cleanup using `schedule_in_database`.
   Verify its active row before enabling any tenant client. Do not run the broad
   database-finalization script or enable unrelated background jobs.
2. Provision these server-only private inputs through the approved secret manager:
   `GOOGLE_OIDC_CLIENT_ID`, `GOOGLE_OIDC_CLIENT_SECRET`,
   `GOOGLE_OIDC_CALLBACK_URL`, `GOOGLE_AUTH_ENCRYPTION_KEY`,
   `GOOGLE_AUTH_MAILBOX_HMAC_KEY`. The last two are independent 32-byte hex keys.
   Compose passes them to Edge runtime; absent inputs keep capability unavailable.
   Do not enable Supabase's separate Google provider.
3. Install the production Function bundle with the canonical installer, including
   `patch-function-proof-routes.py`. Its exact anonymous exceptions are
   google-auth-start/callback/complete; other JWT routes retain their existing
   protection. The patch matches the pinned upstream router and fails on drift.
   All three handlers additionally validate their own attempt/client boundaries.
4. Provision the **one approved tenant**, FestApp at live.festapp.net, organization 1, using the registry
   template below. Keep rows disabled until runtime, current clients and callback
   URLs have been verified. Preview/rehearsal origins need separate exact registry
   entries and a separate Google callback/client; do not reuse production redirects.
5. Build the selected tenant normally. `/google-auth` serves the web client.
   Flutter in a browser opts in to `/app/web-google-auth`. Installed apps use
   `/app/google-auth` through verified HTTPS App Links and Universal Links.
   All three paths use no-store/no-referrer and bypass PWA caches. Keep
   `/app/google-auth` in the existing client registry. The Google broker derives
   the browser-only path for opted-in Flutter web attempts while the registered
   URI continues to scope passkey operations.
6. Android: set public `ANDROID_APP_LINK_SHA256_FINGERPRINTS` in the selected
   tenant's project.conf to its **Play App Signing** SHA-256 certificate(s),
   comma-separated. Run normal configuration generation. Empty input intentionally
   generates `[]` and is **not verified Android readiness**. Verify the served
   assetlinks.json, package and installed signing identity on a device before
   enabling its row. iOS: verify generated AASA/associated-domain bundle identity,
   warm and cold callbacks on a device, and resolve Apple 4.8 before release.
7. With an explicitly authorized synthetic/test account, run live Google E2E:
   existing-account proof, repeat login, wrong tenant, new registration, external
   mailbox, cancel/retry/expired callback, password reset, MFA, unlink, deletion,
   refresh/logout and preserved ticket/program permissions. Never use real account
   mutations merely for screenshots. Test SMTP delivery and phone MFA separately.
8. Enable only validated platform rows. No other prod/* branch is in scope.

```sql
INSERT INTO public.external_login_clients
  (client_id, organization, platform, origin, redirect_uri, enabled)
VALUES
  ('1:web:https://live.festapp.net',1,'web','https://live.festapp.net','https://live.festapp.net/google-auth',false),
  ('1:flutter-web:https://live.festapp.net',1,'flutter-web','https://live.festapp.net','https://live.festapp.net/app/google-auth',false),
  ('1:android:https://live.festapp.net',1,'android','https://live.festapp.net','https://live.festapp.net/app/google-auth',false),
  ('1:ios:https://live.festapp.net',1,'ios','https://live.festapp.net','https://live.festapp.net/app/google-auth',false);
```

## Absolventský Velehrad Android rollout

The canonical app origin is `https://app.absolventskyvelehrad.cz`. Its activation
document selects organization 8 through the canonical backend configuration.
The public Google capability check returned enabled for Web and Flutter Web and
`provider_unavailable` for Android and iOS. The Android association serves the
`fstapp.AV25` package and its Play signing fingerprint. Before the browser route
split, an installed app could receive the Flutter web handoff and could not read
the verifier saved in that browser tab.

1. Publish the compatible broker and the Velehrad web build. Verify the served
   association, no-store/no-referrer on the callback routes, and both Web and
   Flutter Web Google sign-in in Chrome and Brave with the app installed.
   Cancel and retry in the same tab. Check that the browser stays in its own flow.
2. Build the Velehrad Android app through its canonical release workflow.
   Verify the installed Play-signed package resolves `/app/google-auth`.
   In a Velehrad rehearsal environment with matching associations, run the
   Google flow from inside the installed app using a test account. Cover the
   return with the app running and after process termination, cancellation and
   retry, first account proof, repeat sign-in, and existing MFA/passkey policy.
3. After the rehearsal, activate only the reviewed Android client on the
   canonical Velehrad database with the approved backend change workflow.
   Verify the organization Google setting, exact client ID
   `8:android:https://app.absolventskyvelehrad.cz`, platform, origin and registered
   native redirect before enabling Google on the existing provisioned row. Use
   [the scoped activation transaction](velehrad-android-google.sql).
   Confirm the public Android capability returns enabled, then repeat the
   installed-app check with the authorized test account. To withdraw Android
   Google sign-in, clear `enabled` on that exact client and recheck capability.
   Keep the shared row provisioned for passkey policy. The organization Google
   switch recalculates Google availability for provisioned rows, so check the
   Android capability after any later change to that switch.
4. Qualify iOS separately using a signed build, the served AASA and both warm and
   cold returns. Review App Store login requirements before enabling iOS.

## Google account selection with Android Credential Manager

Only an enabled, provisioned Android client can opt in to Credential Manager.
The existing web flow, iOS flow, older Android app versions and Android clients
without native provisioning use the existing browser handoff. The Android app
requests the native mode on sign-in only. Unlink still asks for fresh account
proof through its existing flow.

1. In the Google Cloud project that owns the existing broker Web OAuth client,
   verify or create the OAuth client for the exact Android package and the
   SHA-1 fingerprint of the **Play App Signing** certificate. For the Velehrad
   rollout, the package is `fstapp.AV25` and the registry client is
   `8:android:https://app.absolventskyvelehrad.cz`. Obtain the fingerprint from
   Play or from the certificate of a verified Play-generated APK.
   The broker returns its existing Web OAuth client ID as the token audience.
2. Apply the forward schema migration and publish the compatible broker. The
   new `native_google_android_client_id` column is nullable and readable and
   writable through the existing protected client registry. Deploy the
   selected tenant’s Android app through its canonical release workflow.
3. For the approved Android row, set `native_google_android_client_id` to
   the verified **Android OAuth client ID**, keeping the registered origin,
   redirect and enabled/provisioned settings. Verify the app’s installed
   package, version and Play signing certificate before testing. With an
   authorized test account, tap **Continue with Google** and check that the
   Android account prompt appears, then complete sign-in. Test cancellation
   and retry, a first link to an existing account, repeat sign-in, and an
   account that requires additional verification.
4. To withdraw the native mode for that client, clear
   `native_google_android_client_id` on the same row. The next sign-in uses
   the existing browser flow. Existing identity links and sessions do not
   require a migration. Verify the client still has the expected Google
   availability and leave other client rows untouched.

The broker issues a fresh nonce and verifies the signed ID token, audience,
authorized-party claim when present, nonce, and attempt verifier before using
the same one-time provider and claim transitions as the browser flow. Android
does not store the ID token or send it in a URL. A cancelled Android prompt
returns to the app with its ordinary sign-in options. When the Android
credential provider is unavailable, the app requests a separate browser
attempt with a fresh verifier. Cancellation or a failed token verification
leaves the existing sign-in options available without launching the browser.

## Security and lifecycle

Raw email normalization/prefixing belongs to SQL's format_auth_email. Resolution
uses profile UUID and organization, and validates live auth.users email/deletion/
ban. Google links use verified issuer/sub plus organization, never automatic email
linking. Existing accounts require fresh password proof for first linking and
unlinking. A linked MFA account requires password plus its verified GoTrue TOTP
or phone challenge. The broker holds the proof session encrypted and returns it
only after verified AAL2; it never labels a recovery session AAL2. Unsupported
factors fail closed. No application JWT signer or auth.sessions writer exists.

Non-MFA internal session issuance uses recovery generateLink + verifyOtp under a
shared 120-second per-user lease and 20-second overall deadline. Dedicated Auth
clients bound HTTP to 8 seconds. QR login and cancellation/global revocation share
this issuer. Uncertain remote responses quarantine the lease until TTL; retry
means starting a new attempt. Recovery proofs/action links stay server-side.

Browser bootstrap sets host-only Secure HttpOnly SameSite=Lax cookies. Attempts
last 10 minutes, handoffs 60 seconds and are consumed once with a client verifier.
Continuation secrets rotate and exist only in live client memory; native cold-start
verifiers use secure storage, web uses tab sessionStorage. Callback URLs contain
only the short-lived handoff, and are removed synchronously on startup.

External Google mailboxes require a fresh attempt-bound HMAC code, maximum five
tries; registration policy must be exactly true. Profile, original registration
unit and manager/editor initialization, identity link and readiness are one SQL
transaction. Random unknown passwords are never shown/emailed. Original password
reset remains the supported recovery route.

Account deletion explicitly invalidates email/subject attempts, links and leases
before deleting the public profile; FK cascades also cover direct profile/Auth
removal. Hourly cleanup removes expired attempts/leases and old rate counters.

## Operations and rollback

Leave GOOGLE_AUTH_TRUSTED_IP_HEADER unset unless the gateway removes incoming
values and supplies that header itself. Global/client/attempt/target rate limits
remain active without it. Tokens, codes and passwords must not enter logs.

Google second-factor verification with a WebAuthn key uses the same public Auth
ingress as direct sign-in. During an authorized MFA pilot, configure
`GOOGLE_AUTH_WEBAUTHN_INGRESS` with the exact canonical HTTPS API origin and
verify access to it from Edge runtime, including the public `/auth/v1` route.
Existing Google TOTP continues to use its current provider path. The Google broker
holds the password session on the server until the second factor produces AAL2
for the same account and session. A browser must support WebAuthn to receive this
challenge. If the ingress setting is absent, Google can still use an existing
TOTP or phone factor.

Disable external_login_clients.enabled for the affected client to stop new and
pending attempts and hide its CTA. Preserve identity rows and users. Existing
password login/session/refresh continues; revoke already issued sessions only
under a separate approved operation. Do not roll back by deleting Google-created
users or returning to a historical backend.

## Reproducible local checks

- `deno run --allow-run=docker,fvm --allow-net --allow-read --allow-write --allow-env automation/auth/existing-user-session.integration.ts`
  creates and removes isolated synthetic Docker fixtures. Uses the exact repo
  GoTrue digest; checks JS and Flutter SDK events, UUID, prefix, password, refresh,
  logout, replay, concurrent SQL leases, deletion and real TOTP AAL2.
- Canonical SQL plus google_auth_test.sql/registration/reception/account-deletion
  assertions run inside a rolled-back local transaction. No production migrations.
- Targeted Deno protocol/broker/issuer/QR/cancel/entrypoint tests; Node client,
  generated runtime/hosting/link/config/PWA checks; Flutter panel and existing
  navigation/refresh tests. Mock Google signature/JWKS tests are not live Google E2E.
- `node automation/auth/build-visual-preview.mjs` creates a self-contained actual
  web LoginModal fixture. `python3 automation/auth/capture-visual-preview.py`
  captures it in an isolated headless agent-browser session.
- `FESTAPP_EXPORT_GOOGLE_VISUALS=1 fvm flutter test --concurrency=1 test/sessions/shared_locale_matrix_test.dart --name google_login_panel`
  exports actual Flutter panel PNGs. These are component renders, not device-link
  or live-backend tests. Outputs use ignored `.codex-artifacts/google-auth/run/implementation/`; override the run root with `FESTAPP_GOOGLE_AUTH_EVIDENCE_DIR`. Browse its generated web-preview.html directly from disk.

MFA protocol reference: [Supabase MFA](https://supabase.com/docs/guides/auth/auth-mfa)
and [TOTP challenge](https://supabase.com/docs/guides/auth/auth-mfa/totp).
