# Production host access

Use the existing host monitor and backup receipts for routine diagnostics.
Use named SSH for approved host administration and the Hetzner web console for
independent recovery. The controls apply to the shared canonical backend.
Confirm the tenant and database with the
[backend access skill](../../../.agents/skills/festapp-backend-access/SKILL.md).

## Named SSH administration

1. Authenticate to the existing Festapp SSH application in Cloudflare Access
   with the enrolled Google account and configured MFA. Use the Access login
   for the SSH client if its session has expired.
2. Connect with the assigned Unix username, its individual SSH key and strict
   host-key checking against the previously verified host key. Verify
   `hostname -s` and `id -un` before operating on the host. A connection
   through the existing machine Service Auth policy is a different identity.
3. Use `sudo` only for the approved operation. Verify a new session with
   `sudo -k` followed by `sudo id -u`, which returns `0` after authentication.
   Avoid the Docker group because the Docker socket confers host privileges.

## Operator tools

Set `FESTAPP_ADMIN_SSH` to the absolute path of the provisioned named
administration executable if it differs from
`~/.config/festapp/bin/named-admin-ssh`. The executable takes one remote command,
passes its stdin and stdout through, checks the host and uses the named SSH
identity with password-backed `sudo`. For `--target`, it returns private,
non-secret hostname and database assertions from the workstation. The
canonical SQL caller checks those assertions against the live host and database.
Keep the executable and its provisioning outside tracked source.

The client-sync operational tools and the asset inventory and copy tools use
this named transport. The historical restore drill uses it for the canonical
host. Keep an explicit `FESTAPP_REHEARSAL_SSH_TARGET` confined to its approved
isolated rehearsal target.

## Recovery outside Cloudflare

Open the normal Hetzner server console and check that its login prompt belongs
to the canonical host. Sign in with the designated console account and its
separate recovery credential from the operator's protected credential store.
Confirm `tty`, `id -un` and `sudo id -u`. Keep that session open during an SSH
cutover, record the result without credentials and sign out after verification.
The standard console check requires no server restart. Keep the public SSH
firewall rule closed for IPv4 and IPv6.

## Retire the existing machine access

The named route and the legacy privileged alias coexist during the migration.
Regular host monitoring and scheduled backups run on the server. Review and
move the remaining operator-initiated callers before removing the legacy alias:

- The canonical SQL helper serves client-sync catalog checks and privileged
  cutovers. Run privileged operations under named administration with their
  existing authorization and tenant checks. A machine diagnostic must use fixed
  read-only queries with only the required database privileges.
- The release surface and RPC contract audits read PostgreSQL catalogs.
  Verify any retained live audit with named administration. Keep its explicit
  database validation and read-only operation.
- Asset inventory, verified copy and historical rehearsal backup and restore
  commands are separately authorized operator tools. Verify their retained use
  cases with named administration before retiring their old transport. Run
  restoration against an isolated target.
- Email queue interventions and runtime deployments require named administration
  and their existing release and queue safeguards.

Use a protected copy of the running SSH configuration for rollback. Validate
the new configuration with `sshd -t` and verify the effective configuration
with `sshd -T -C` for the named user and for root. Keep the working named
session and verified console open during the SSH reload. Test a new named
connection and confirm that a fresh connection using the legacy root identity
is refused. Verify the firewall and production health from outside the server.
If the new connection fails, restore the saved configuration through the
verified session and repeat the original connectivity check.

After verification, retire the old client alias, SSH key authorization and
dedicated Service Auth policy and token if they have no remaining consumers.
Update the backend access skill and dependent tools to agree with the live
configuration.
