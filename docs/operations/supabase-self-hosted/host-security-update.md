# Docker and selected runtime image maintenance

The host update uses `automation/hetzner-supabase/runtime/apply-host-security-update.py`.
This path preserves the installed PostgreSQL image and PGDATA. It replaces
Docker and containerd packages, then updates the Caddy and Postgres Meta
images against the complete installed Compose stack. The November PostgreSQL
migration updater remains the owner of the historical migration receipt.

## Prepare the maintenance window

- Rehearse the full admission fence, worker and cron pause, Docker transaction,
  service startup, health and return on a host with the same base. Retain the
  measured forward and return timings and current independent pgBackRest
  recovery evidence. Confirm the independent recovery console before stopping
  Docker, because the production Cloudflare administration tunnel is a container.
- Seal the exact source SHA, installed overlay digests, original DB image ID,
  the candidate image manifest digests, and SHA-256 for both six-package ARM64
  sets. Record the rehearsed phase budgets and recovery space. Keep the
  specification and command evidence private and root-owned. Stage the packages
  in APT's offline archives and load the candidate and return images while
  production remains available.
- Verify exact-source CI. Run the updater with `--dry-run` against the sealed
  specification and source and review the current capacity, versions, package
  plan, live mount and complete Compose render before authorizing an exact
  operating window. The release plan owns the cutover and recovery approval.

## Run and record the result

Run the reviewed command in a local systemd unit using the target, run ID and
specification digest from the frozen package. Pass `--apply` and the approved
`--window-start` and `--window-end` with explicit timezone offsets. Use the same
source, specification and run ID for any operator action. The journal and
protected command log are under `/var/lib/festapp-host-security-update/`.

If an action fails, read the pending journal phase and first error immediately.
Before the recorded opening phase, the rehearsed binary return is
`--return-to-original` with the same input. It restores the original packages
and images against the original PostgreSQL container. After opening, preserve
the live database and use the forward recovery procedure. Monitor public Auth,
REST and Functions availability, worker state, backups and archive health.
Record the actual outage and independently restore the new off-host backup.
