# Passkeys on Hvězda Mořská and Absolventský Velehrad

The Hvězda Mořská and Absolventský Velehrad apps and Velehrad Webmail use the existing WebAuthn relying party ID
`vstupenky.online`. The three web origins appear in its public discovery response
and in GoTrue's exact origin allowlist. Authentication and registration still
use each site's own client ID, callback, and organization. The optional
passkey method applies to the web and Flutter web channels at both sites.

The shared relying party display name is **Festapp**. To update that name alone,
preflight `configure-passkey-related-origins.py --display-name-festapp` and use
the same guarded Auth runtime procedure with `--apply`. The relying party ID and
allowed origins remain the same. System dialogs can still show the domain
`vstupenky.online` when they present the relying party ID.

## Release

1. Qualify the exact GoTrue image and broker with disposable accounts. Cover
   registration, sign-in, a rejected unlisted origin, a rejected account from
   a different organization, and a pre-existing key on the RP origin.
2. Deploy `workers/passkey-related-origins/wrangler.toml` after source review.
   Verify that `https://vstupenky.online/.well-known/webauthn` returns JSON with
   exactly the three approved origins. The route has no Pages build dependency.
3. Run `configure-passkey-related-origins.py` without flags on the verified
   canonical host. After the approved runtime release procedure pauses and
   drains email, run it with `--apply`. The script compares the full installed
   Compose model, updates the Auth origins, and checks Auth health. Restore
   the previous queue state through the release procedure when Auth is healthy.
4. On the verified canonical database, apply
   `hvezdamorska-velehrad-web-passkeys.sql` as one transaction. Verify
   the four app channels report passkey offer, registration, and sign-in. After Google client provisioning, apply `velehrad-webmail-passkey.sql` and verify offer and sign-in for the Webmail client. Verify the
   account security and sign-in UI on both sites. Include a browser that
   implements WebAuthn Related Origin Requests.

To suspend rollout, disable registration for the affected channels using
`set_mfa_channel_method_v1`. Retain sign-in and the origin of any already-issued
keys until users with those keys have a verified alternative.


## Android sign-in for Absolventský Velehrad

Android sign-in reuses keys enrolled on the website for `vstupenky.online`.
The Credential Manager prompt verifies the user on the device. The broker binds
its assertion to the reserved Android client and Play signing certificate.
GoTrue independently verifies the assertion and the configured origin.

1. Read the Play-generated APK certificate for package `fstapp.AV25` and the
   exact production version with the Google Play gateway
   `app.signing-certificates` operation. Use the certificate for Play-delivered
   APKs. If Play reports multiple certificates, qualify all supported signing
   variants before enabling the channel.
2. Publish the colon-separated SHA-256 fingerprint for `fstapp.AV25` under the
   `delegate_permission/common.get_login_creds` relation at
   `https://vstupenky.online/.well-known/assetlinks.json`. The existing worker
   takes `ANDROID_PASSKEY_PACKAGE` and `ANDROID_PASSKEY_CERT_SHA256`. Before
   publishing, read the current JSON from the verified Pages origin's
   `/.well-known/assetlinks.json` and pass that exact array as
   `ANDROID_ASSET_LINKS_BASE` to retain existing links. Set the same Play certificate
   as `ANDROID_APP_LINK_SHA256_FINGERPRINTS` in the AV overlay for
   `https://app.absolventskyvelehrad.cz/.well-known/assetlinks.json` and set
   `ANDROID_APP_LABEL="AV 2027"` for the Android launcher.
3. Apply the Android passkey scope migration before configuring the Auth
   ingress. Run `configure-passkey-related-origins.py` with
   `--av-android-signing-sha256` and the verified Play certificate digest to
   check the proposed Auth configuration. Follow the guarded queue pause,
   `--apply`, and health-check steps above. Add an exact mapping from
   `8:android:https://app.absolventskyvelehrad.cz` to that same Android origin
   in the ingress's `FESTAPP_ANDROID_PASSKEY_ORIGINS` JSON object.
4. Provision the one Android client with organization `8`, origin
   `https://app.absolventskyvelehrad.cz`, and callback
   `https://app.absolventskyvelehrad.cz/app/google-auth`. Enable the passkey
   offer and sign-in for this client with `set_mfa_channel_method_v1`, keeping
   registration disabled for this channel. Verify a signed Android install
   with an existing key and verify the corresponding web passkey flow.


## iOS sign-in for Absolventský Velehrad

1. Set `IOS_PASSKEY_RP_ID=vstupenky.online` on the AV overlay to add the
   `webcredentials` entitlement. Keep the existing associated link domain.
2. Add the signed AV app identifier `8WKBB6L8LT.festapp.absolventskyvelehrad`
   to `webcredentials.apps` at
   `https://vstupenky.online/.well-known/apple-app-site-association`. The
   discovery worker takes `IOS_PASSKEY_APP_ID` and the current audited Pages
   association JSON as `IOS_ASSOCIATION_BASE` to retain existing associations.
3. Set `FESTAPP_IOS_PASSKEY_ORIGINS` in Auth ingress to a JSON object mapping
   `8:ios:https://app.absolventskyvelehrad.cz` to `https://vstupenky.online`.
   Provision this exact channel for organization 8 with callback
   `https://app.absolventskyvelehrad.cz/app/google-auth`; enable passkey offer
   and sign-in only. AuthenticationServices produces an assertion for the
   relying party, while the broker still binds it to the reserved client and
   checks the proof with GoTrue.
4. Verify the signed app has the entitlement and the published AASA contains
   the exact app identifier before enabling the channel. On iOS 16 or newer,
   verify from a signed install that an existing key signs in without a
   browser, including an account that requires a passkey.
