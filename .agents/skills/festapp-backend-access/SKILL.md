---
name: festapp-backend-access
description: Use the persisted, protected SSH tunnel to the canonical self-hosted Festapp Supabase backend for authorized diagnostics, SQL migrations, Edge Functions or backend configuration. Use the approved access path for the operation and resolve the live backend from activation.
---

# Festapp backend access

Use current monitoring and backup evidence for routine health checks. Use the
named human SSH account for server administration, with Cloudflare Access and
a personal SSH key. Elevate through `sudo` for the individual operation.
Use the [production host access runbook](../../../docs/operations/supabase-self-hosted/production-host-access.md)
to verify the connection and use the independent recovery console.

During the migration, the existing `festapp-backend-agent` alias remains
available for existing callers. Treat it as privileged access and follow the
runbook before retiring it.

## Resolve and verify the target

Read the Festapp repository's `CLAUDE.md`, `docs/architecture/ai_context.md` and
applicable agent rules. Resolve the requested tenant from its project.conf and
live backend-activation.json, including generation and canonical organization.
Authorization for one tenant does not authorize other tenant writes or releases.

Read the private connection's non-secret target assertions:

```sh
python3 <this-skill-directory>/scripts/target.py
ssh <approved-named-ssh-target> hostname -s
```

Use the skill directory in the canonical Festapp checkout. Target assertions
must match the SSH
hostname, active `FESTAPP_RUNTIME_DATABASE` in `/opt/festapp-supabase/docker/.env`,
`current_database()` and requested tenant organization before querying data or
writing. Do not print the runtime .env, credentials or private connection data
into public artifacts. Stop on a mismatch rather than trying another backend.

## Existing machine authentication during migration

The local SSH alias and known-host identity are in `~/.ssh/config` and
`~/.ssh/known_hosts`; do not overwrite other entries or disable host-key checks.
Its ProxyCommand runs this skill's `scripts/proxy.py`. The proxy reads Keychain
service `festapp-backend-ssh`, account `festapp-workstation`, through the macOS
Security framework. It verifies that user interaction is disabled before reading.
It supplies service credentials to cloudflared through child environment
variables and refuses missing, invalid, expired or UI-protected credentials.

There is no public direct SSH rule and no retained Hetzner administration token.
The temporary bootstrap token was revoked and removed from Keychain. Do not
recreate it, expose port 22, grant a machine token access to Studio, export
credentials or reuse the machine token for the named administrator.

The connection is privileged server administration using the existing SSH key;
it is **not** a restricted SQL role. An authenticated machine does not authorize
arbitrary shell commands, production writes or other tenants. Default database
diagnostics to an explicit read-only transaction and prefer fixed catalog/identity
queries over customer rows. A compromised workstation/SSH key requires revocation;
a public explanation of the method does not supply either authentication secret.

If a credential is expired/revoked or the alias/host-key assertion is missing,
report the specific blocker. Provisioning, rotation and recovery require appropriate
task authorization. Revoke the dedicated Cloudflare service token to disable this
route; Studio and unrelated applications need no policy changes.

## Authorized backend releases

For a Functions code reload, use the repository's
`automation/hetzner-supabase/runtime/restart-production-functions.py`: run it
without arguments first, then with `--restart` after the authorized release
workflow pauses and drains email. It checks the complete canonical Compose
configuration against the running container, then restarts that same container
without recreating it or replacing its environment. Resume email only after the
worker probe passes, and verify `get_email_delivery_health()` after resuming.
The tool leaves email paused on failure; retain that state while recovering.
Never use an ad-hoc `docker compose -f ... up` to reload Functions. Explicit
`-f` arguments replace the installed `COMPOSE_FILE` list and previously dropped
the email and monitoring settings in production. A deliberate environment/image
change needs its own reviewed configuration migration using the complete
installed overlay list, pause/drain, health checks and rollback evidence.

Use SSH and `docker exec -i supabase-db psql -X -U postgres -d <verified-database>
-v ON_ERROR_STOP=1`, following the repository's approved release workflow. Do not
retrieve postgres passwords or Supabase service-role keys. Use exact canonical
repository SQL from verified authoritative main, verify its digest and migration
ledger, preserve required rollback evidence, apply SQL and ledger atomically,
notify PostgREST when required and verify the result. Preserve required review
and production-write gates. Never run production fixtures/tests or touch other
sessions' worktrees.

The named-user `automation/hetzner-supabase/runtime/access-sql.py` remains a
recovery fallback, not the default path. The proposed bounded SQL diagnostics
broker is **not enabled**: inherited PUBLIC grants prevent its planned role
isolation. The active SSH tunnel is a separate administrative transport; do not
represent the broker prototype in Festapp PR #252 as an active restricted channel.

This skill is project-scoped to the Festapp repository under
`.agents/skills/festapp-backend-access`. Do not install it globally or apply it to
unrelated projects. Credentials are protected workstation provisioning inputs
and never repository content. Never commit private target metadata.
