# Encrypted Festapp backups

For host/runtime preparation, see [server deployment](../../../docs/setup/server_deployment.md).
The installer requires root on the approved host and
`FESTAPP_BACKUP_INSTALL_ACK=install-encrypted-off-host-backup-without-cutover`.
Provision root-only mode-0600 backup credentials and keep the `age` decryption
identity separately. Check the dependencies and host guard in
`install-online-backup.sh` before installing the scheduled jobs.

Ordinary online backups in `festapp-supabase-backups/backups/festapp-supabase-rehearsal-01/` retain all complete sets from the last 14 days plus the newest complete set in each of the four most recent completed ISO calendar weeks. The latest three complete sets are always kept. Weekly copies can overlap the daily window. The user selected this policy on 2026-10-08.

`create-online-encrypted-backup.sh` first uploads and checks a fresh encrypted set, then calls `prune-online-backups.py`. The helper checks manifests and artifact sizes, preserves incomplete/unrecognized sets, records a protected deletion manifest, rechecks the inventory and verifies both deletion and preserved recovery points. Other bucket prefixes, migration exports, restore evidence and runtime logs are outside its cleanup scope.

Run a read-only preview on the verified backup host:

```sh
flock -n /var/backups/festapp-supabase/.lock python3 /opt/festapp-backup/prune-online-backups.py \
  --evidence-dir /var/lib/festapp-rehearsal-evidence
```

`--apply` performs deletion. Credentials are read only from the root-owned mode-0600 `/etc/festapp-backup/r2.env`; they must never be passed through command arguments or logs. The helper uses Cloudflare's supported [S3 ListObjectsV2/GetObject/DeleteObjects APIs](https://developers.cloudflare.com/r2/api/s3/api/).

Configure retention through `FESTAPP_BACKUP_RETENTION_DAYS`, `FESTAPP_BACKUP_RETAIN_ALL_DAYS` and `FESTAPP_BACKUP_WEEKLY_COPIES`. The middle setting defaults to the full daily window. With `FESTAPP_BACKUP_RETAIN_ALL_DAYS=7` and the default 14-day window, the cleanup keeps all complete sets from the first seven days and the latest complete set per UTC day through day 14. The weekly copies and latest-three fallback still apply. The helper enforces a minimum of seven days at full frequency and four weekly copies.

With weekly-v3, set `FESTAPP_BACKUP_DAILY_DB_EXPORT=1` after updating the independent recovery kit and testing recovery of an asset-only set. The morning differential keeps its asset archive, runtime and globals, and writes a version 4 manifest without a logical dump. The afternoon set includes the daily logical dump. A morning run that must regenerate the weekly base still includes a logical dump so that the fallback full set remains standalone. pgBackRest continues on its own schedule.

Before enabling a shorter full-frequency window, run the preview above with `--retain-all-days 7` and review the exact deletion list. A 14-day lock covering every set prevents objects in the second week from being deleted during that window. Install the helper and scheduled script together using `install-online-backup.sh`.

Validation: `node --test automation/tests/hetzner_supabase_backup.test.mjs` (includes the Python selection/regression tests).

## Encrypted runtime logs

The hourly uploader streams logs through gzip and age without writing plaintext
to disk. It downloads the encrypted object to verify its SHA-256. New R2 archives are named `runtime-logs.txt.gz.age`. Recovery streams
them through `age --decrypt` and then `gzip --decompress --stdout`. Older
`runtime-logs.txt.age` archives contain text after decryption. Both names use
the same 30-day minimum retention. After each verified upload, `prune-runtime-logs.py`
lists the host's log keys recursively without fetching per-object metadata.
It checks all eligible UTC run directories, including missed runs. Only the two
archive names above can expire, and rclone still checks their modification
times with `--min-age`. Unknown paths are preserved. A failed listing or deletion
fails the job before the success receipt. Install the helper with the uploader.
To preview deletions, run the helper with `--config` pointing to the protected
rclone configuration for the backup bucket and omit `--apply`.

## Recovery evidence

The backup manifest identifies the captured asset format. Format 2 includes a
canonical R2 image archive and omits the retired Storage volume. The explicit
runtime list in `archive-runtime.sh` includes present email/PITR Compose
overlays, initialization SQL and the protected admin Tunnel credential.
Systemd jobs and any other omitted host inputs still need their protected
configuration source; the runtime archive is not a complete host image.

The upload receipt uses `rclone check --size-only --one-way`. It verifies remote
object sizes; recorded SHA-256 values describe the local encrypted artifacts.
Downloaded-content verification, decryption and a disposable restore are separate
recovery checks. An enabled timer or successful upload is not restore proof.

## Weekly R2 asset backups

`FESTAPP_BACKUP_MODE=legacy` is the default. `pilot-v3` writes to an isolated
prefix and skips pruning. `weekly-v3` writes the production weekly prefix and
records the cleanup preview. Enable deletion for the combined inventory only
with `FESTAPP_BACKUP_PRUNE_APPLY=1` after the reviewed preview. Set
`FESTAPP_BACKUP_RETAIN_ALL_DAYS=7` with the 14-day window for one daily copy in
the second week. Base dependencies remain protected until their last child
has left the bucket. Keep the existing pgBackRest policy and timer.

First verify the independent recovery kit with a complete v2 base and a v3
differential from the pilot. Use [the recovery guide](../restore/RECOVERY.md)
on a disposable recovery machine. A pilot is an ordinary encrypted backup
using the production read paths. Its evidence is stored separately so it
cannot advance the production backup freshness alarm.

[The lock configuration](weekly-backup-locks.json) applies to the three
production tiers only. On the management workstation, first read and save the
current bucket lock and lifecycle rules. Check for overlapping rules. Add the
three exact rules without replacing unrelated rules, then read the result
back. The scoped rules use 22 days for weekly bases, 14 days for afternoon
differentials and 7 days for morning differentials. If the afternoon capture
fails, a retained morning copy still has the 7-day lock. The 5-minute safety
margin used by the cleanup tool runs in addition to the provider lock.

The producer rereads each source object and verifies its SHA-256. A new
inventory records all original paths and metadata, then uploads only the
changed or new payloads in the differential. The full base index is private
to the backup host. A missing, old or inconsistent index forces a full base.
Backups are verified before their remote manifest is published.
