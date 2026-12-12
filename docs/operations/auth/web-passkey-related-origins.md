# Passkeys on Hvězda Mořská and Absolventský Velehrad

Both websites use the existing WebAuthn relying party ID
`vstupenky.online`. The two web origins appear in its public discovery response
and in GoTrue's exact origin allowlist. Authentication and registration still
use each site's own client ID, callback, and organization. The optional
passkey method applies to the web and Flutter web channels at both sites.

## Release

1. Qualify the exact GoTrue image and broker with disposable accounts. Cover
   registration, sign-in, a rejected unlisted origin, a rejected account from
   a different organization, and a pre-existing key on the RP origin.
2. Deploy `workers/passkey-related-origins/wrangler.toml` after source review.
   Verify that `https://vstupenky.online/.well-known/webauthn` returns JSON with
   exactly the two approved origins. The route has no Pages build dependency.
3. Run `configure-passkey-related-origins.py` without flags on the verified
   canonical host. After the approved runtime release procedure pauses and
   drains email, run it with `--apply`. The script compares the full installed
   Compose model, updates the Auth origins, and checks Auth health. Restore
   the previous queue state through the release procedure when Auth is healthy.
4. On the verified canonical database, apply
   `hvezdamorska-velehrad-web-passkeys.sql` as one transaction. Verify
   all four channels report passkey offer, registration, and sign-in. Verify the
   account security and sign-in UI on both sites. Include a browser that
   implements WebAuthn Related Origin Requests.

To suspend rollout, disable registration for the affected channels using
`set_mfa_channel_method_v1`. Retain sign-in and the origin of any already-issued
keys until users with those keys have a verified alternative.
