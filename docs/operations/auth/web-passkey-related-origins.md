# Festapp passkey relying parties

The shared Auth broker uses one internal GoTrue with two fixed relying parties.
vstupenky.online and Hvězda Mořská use `vstupenky.online`. Absolventský
Velehrad and Velehrad Webmail use `app.absolventskyvelehrad.cz`. Each
application keeps its registered organization, client ID and callback.

The broker selects the RP from the authorized channel and origin. GoTrue
requires the protected broker context for passkey ceremonies and verifies
against the RP stored at challenge issuance. Normal session issuance and
WebAuthn MFA retain the same owner. Keep both RP IDs stable for enrolled keys.

## Shared Auth operations

The pinned candidate image and its maintenance process are described in the
[unified Auth plan](../../plans/festapp-unified-auth-plan-2026-12-22.md).
Production uses the existing six Compose files. The image and four broker and
alternate RP settings from `docker-compose.auth-unified.yml` belong in the
installed Auth service block in `docker-compose.festapp.yml`. Validate the
complete Compose model and preserve unrelated service settings.

Before another Auth image upgrade, reproduce registration and sign-in on both
RP IDs, including keys made on the current deployment. Qualify challenge
completion and refresh in both directions. Verify the supported Web, Flutter
Web, Webmail and native channels, and include existing integrations and
assurance policies. Production rollback uses the protected configuration and
the same database.

To suspend registration for a channel, use
`set_mfa_channel_method_v1` in the canonical database. Retain sign-in and the
origin for every existing credential that still depends on that channel.

## Absolventský Velehrad apps and Webmail

The canonical AV Web and Flutter Web origins are
`https://app.absolventskyvelehrad.cz`. Its WebAuthn discovery file also
allows `https://mail.absolventskyvelehrad.cz`. Webmail offers sign-in
using the AV key and leaves enrollment to the main AV application.

- Android uses `ANDROID_PASSKEY_RP_ID=app.absolventskyvelehrad.cz`. Keep the
  Play signing certificate for `fstapp.AV25` in the AV host's
  `/.well-known/assetlinks.json` with
  `delegate_permission/common.get_login_creds`. Match the approved certificate
  origin to the exact Android client in `FESTAPP_ANDROID_PASSKEY_ORIGINS`
  and to the alternate GoTrue origin allowlist.
- iOS uses `IOS_PASSKEY_RP_ID=app.absolventskyvelehrad.cz`. The AV host's
  AASA lists `8WKBB6L8LT.festapp.absolventskyvelehrad` under
  `webcredentials.apps`. The broker maps the exact AV iOS client to
  `https://app.absolventskyvelehrad.cz` in `FESTAPP_IOS_PASSKEY_ORIGINS`.
- Both native channels are scoped to organization 8 and use the registered
  callback `https://app.absolventskyvelehrad.cz/app/google-auth`. Keep their
  passkey capabilities sign-in only. Verify a signed installation using
  a key enrolled on the AV site.
