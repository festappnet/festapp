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

## Resolve and verify the target

Read the Festapp repository's `CLAUDE.md`, `docs/architecture/ai_context.md` and
applicable agent rules. Resolve the requested tenant from its project.conf and
live backend-activation.json, including generation and canonical organization.
Authorization for one tenant does not authorize other tenant writes or releases.

Read the private connection's non-secret target assertions:

```sh
admin_ssh="${FESTAPP_ADMIN_SSH:-$HOME/.config/festapp/bin/named-admin-ssh}"
"$admin_ssh" --target
"$admin_ssh" 'hostname -s' </dev/null
```

The named SSH profile serves the entire canonical Supabase backend. Its target
assertions cover the SSH hostname and database. Verify both against the live
hostname, active `FESTAPP_RUNTIME_DATABASE` in
`/opt/festapp-supabase/docker/.env` and `current_database()`.

For a tenant operation, resolve the organization from that tenant's project
configuration and live activation, then verify the organization in the
database before accessing tenant data or making changes. For a shared backend
operation, verify the host and database and follow the authorized release scope.
Do not print the runtime .env, credentials or private connection data into
public artifacts. Stop on a mismatch.

## Named SSH and recovery

Use the verified host key and the administrator's personal SSH key. Renew the
approved Cloudflare Access session in the operator's Chrome when needed. Use
the independent Hetzner web console for recovery and follow the runbook for
the designated console account. Store credentials in the protected
credential store and keep them out of tool outputs. Keep the public SSH
firewall rule closed.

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
