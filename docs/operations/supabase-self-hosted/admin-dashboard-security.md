# Supabase administrator dashboard boundary

The Cloudflare control-plane tunnel `festapp-supabase-admin`
(`40e1a9a2-d1d5-4789-a691-20818d648b95`) was provisioned on 2026-09-10 with
the exact loopback ingress and a `404` catch-all. On 2026-09-23, the public
administrator hostname returned `302` to Cloudflare Access, so the earlier
"inactive/no public DNS" observation is obsolete. This read-only check did not
verify an authenticated Studio login or the origin configuration; retain the
activation gates below as the required proof for those properties.

## Target state

- `api.festapp.net` remains the canonical application endpoint. Only the
  established Auth, REST, Storage, Realtime, Functions, and GraphQL path
  families reach the Supabase gateway.
- `supabase.festapp.net` is the only browser administration endpoint. It is
  published through the dedicated `festapp-supabase-admin` Cloudflare Tunnel;
  the origin listener remains `http://127.0.0.1:8999` and receives no inbound
  Internet traffic.
- Cloudflare Access protects the entire administrator hostname before traffic
  reaches the origin. Its allow policy contains only `bujnmi@gmail.com` and
  `vichapavel@gmail.com`; no domain-wide, country-wide, bypass, or
  service-token rule grants interactive access.
- Administrators authenticate through Google and Cloudflare independent MFA.
  The Access application requires MFA and uses a one-hour maximum session.
  After Access succeeds, the loopback-only Caddy proxy supplies the existing
  Supabase HTTP Basic credential to the upstream gateway; the credential is
  never sent to the browser, so the user proceeds directly to Studio.
- Cloudflare Access logs identify the person. Runtime access logs and PostgreSQL
  audit logs remain encrypted off-host for 30 days. Studio still uses one
  database role, so durable SQL changes belong in reviewed repository
  migrations; dashboard SQL is an emergency/diagnostic path.

Follow the [production host access runbook](production-host-access.md) for named administration and SSH access migration.

## Command-line SQL fallback

`automation/hetzner-supabase/runtime/access-sql.py` uses the same protected
Studio database API without keeping the SQL editor open. It adds no public
endpoint or service credential. An approved administrator first completes the
normal named-user Cloudflare Access login and MFA with `cloudflared access
login https://supabase.festapp.net`; subsequent commands pipe its locally
cached session token through stdin. The helper never prints or saves the token.
Access sessions expire normally.

```bash
FESTAPP_EXPECTED_DB=festapp_rehearsal_20260909220601
cloudflared access token https://supabase.festapp.net |
  python3 automation/hetzner-supabase/runtime/access-sql.py \
    --token-stdin --expect-database "$FESTAPP_EXPECTED_DB" --check

FESTAPP_MIGRATION=supabase/migrations/20260923120000_scope_admin_password_reset_to_membership.sql
FESTAPP_SQL_SHA=$(shasum -a 256 "$FESTAPP_MIGRATION" | awk '{print $1}')
cloudflared access token https://supabase.festapp.net |
  python3 automation/hetzner-supabase/runtime/access-sql.py \
    --token-stdin --expect-database "$FESTAPP_EXPECTED_DB" \
    --migration-file "$FESTAPP_MIGRATION" --sha256 "$FESTAPP_SQL_SHA"
```

The helper checks the exact database name and file hash before execution. For a
migration it requires the canonical repository path, rejects an existing
version, writes the migration and ledger row in one transaction, then verifies
the ledger. Use `--sql-file` with an exact SHA-256 for reviewed diagnostic SQL.
Replace the example database and migration path with the current reviewed
values; the pictured password migration is already applied and will be
rejected on a repeat attempt. The Studio API is an internal interface, so
recheck this path after a Studio upgrade; restore approved direct database
access if it changes.

## Ordered activation

1. Enable Cloudflare Zero Trust for the existing account and configure the
   approved MFA-capable identity provider.
2. Create a self-hosted Access application for the exact administrator
   hostname. Add only approved email identities and require MFA. Verify an
   anonymous request is intercepted by the Cloudflare Access login endpoint.
3. Route `supabase.festapp.net` only to Cloudflare Tunnel
   `40e1a9a2-d1d5-4789-a691-20818d648b95`; never point it at the server IP.
   The tunnel has one ingress rule to `http://127.0.0.1:8999` and a mandatory
   `http_status:404` catch-all. Do not change the `api.festapp.net` record.
4. Install the root-only tunnel token and the candidate Caddy and Compose files with
   `upgrade-installed-production-runtime.sh`. This step does not restart the
   runtime and leaves the administrator listener on loopback. The pinned,
   capability-free, read-only `cloudflared` container is disabled behind the
   `admin-dashboard` Compose profile until activation. It runs as container
   root only because Compose preserves the host's root-only `0600` permissions
   for file-backed secrets; it has no Linux capabilities or writable root
   filesystem.
5. Run `activate-admin-dashboard.sh` with its exact acknowledgement. The script
   proves the Access interception, validates that the token belongs to the
   approved tunnel, records baseline API canaries, starts Caddy plus the tunnel,
   and then proves a live tunnel, an authenticated local Studio redirect plus
   an unauthenticated `401` from the upstream gateway, Auth `200`, REST
   `200`, Storage `200`, Realtime `101`, plus `404` for Studio and postgres-meta
   on the public API hostname.
6. Complete a login through Access, open Studio, and run only
   `select current_user;` for the first authenticated check. Confirm the Access
   event contains the expected administrator identity.

The activation script preserves the prior environment, Caddy configuration,
and Compose override and restores them automatically if any post-change API or
exposure check fails. It does not change the database, API credentials, Auth
configuration, client configuration, or any tenant branch.

## Non-negotiable gates

- Do not activate while Access is disabled or only an email OTP identity is
  available without the retained second authentication layer.
- Do not enable One-time PIN as an alternate Access login method. Require the
  MFA claim from the selected IdP; prefer a passkey or hardware security key.
- Enable Access denied-login alerting and tunnel disconnect alerting before
  adding the second administrator.
- Do not add `supabase.festapp.net` to application CORS or Auth redirect lists.
- Do not expose ports 3000, 5432, 6543, 8000, or 8443 publicly.
- Do not share the existing administrator identity as a substitute for adding
  a named Access user.
