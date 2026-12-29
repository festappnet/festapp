#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly EXPECTED_HOSTNAME="festapp-supabase-rehearsal-01"
readonly COMPOSE_DIR="${FESTAPP_LOG_COMPOSE_DIR:-/opt/festapp-supabase/docker}"
readonly CONFIG_FILE="${FESTAPP_LOG_CONFIG:-/etc/festapp-backup/r2.env}"
readonly LOG_ROOT="${FESTAPP_LOG_ROOT:-/var/backups/festapp-supabase-logs}"
readonly EVIDENCE_ROOT="${FESTAPP_LOG_EVIDENCE_ROOT:-/var/lib/festapp-rehearsal-evidence}"
readonly RETENTION_DAYS="${FESTAPP_LOG_RETENTION_DAYS:-30}"

fail() { echo "ERROR: $*" >&2; exit 1; }
[[ "$(id -u)" == "0" && "$(hostname -s)" == "$EXPECTED_HOSTNAME" ]] ||
  fail "run as root on the approved Festapp host"
[[ -f "$CONFIG_FILE" && "$(stat -c '%U:%G' "$CONFIG_FILE")" == "root:root" &&
   "$(stat -c '%a' "$CONFIG_FILE")" == "600" ]] || fail "log archive config must be root-owned mode 0600"
for dependency in age docker flock gzip jq python3 rclone sha256sum; do
  command -v "$dependency" >/dev/null || fail "$dependency is required"
done
set -a
# shellcheck source=/dev/null
source "$CONFIG_FILE"
set +a
for name in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY R2_BUCKET R2_ENDPOINT AGE_RECIPIENT; do
  [[ -n "${!name:-}" ]] || fail "$name is missing from the log archive config"
done
[[ "$R2_BUCKET" == "festapp-supabase-backups" && "$AGE_RECIPIENT" == age1* ]] ||
  fail "unexpected log archive destination or recipient"

install -d -o root -g root -m 0700 "$LOG_ROOT"
exec 9>"$LOG_ROOT/.lock"
flock -n 9 || fail "another log archive is active"
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)"
readonly RUN_ID
readonly DAY="${RUN_ID:0:8}"
readonly ARCHIVE_NAME="runtime-logs.txt.gz.age"
readonly ARTIFACT="$LOG_ROOT/runtime-logs-$RUN_ID.txt.gz.age"
readonly RCLONE_CONFIG="/run/festapp-log-rclone-$RUN_ID.conf"
cleanup() { shred -u "$RCLONE_CONFIG" 2>/dev/null || true; }
trap cleanup EXIT
umask 077
cat >"$RCLONE_CONFIG" <<EOF
[r2]
type = s3
provider = Cloudflare
access_key_id = $AWS_ACCESS_KEY_ID
secret_access_key = $AWS_SECRET_ACCESS_KEY
endpoint = $R2_ENDPOINT
no_check_bucket = true
EOF

cd "$COMPOSE_DIR"
mapfile -t CONTAINERS < <(docker compose ps --format json | jq -r .Name | LC_ALL=C sort)
[[ "${#CONTAINERS[@]}" -ge 10 ]] || fail "runtime container inventory is incomplete"
{
  printf 'festapp encrypted runtime log archive v1\nrun_id=%s\nhost=%s\n' "$RUN_ID" "$EXPECTED_HOSTNAME"
  for container in "${CONTAINERS[@]}"; do
    printf '\n===== container:%s =====\n' "$container"
    docker logs --timestamps --since 70m "$container" 2>&1 || printf 'log-read-failed\n'
  done
  printf '\n===== systemd:docker =====\n'
  journalctl --no-pager --utc --since '70 minutes ago' -u docker.service 2>&1 || printf 'journal-read-failed\n'
} | gzip -1 -n | age -r "$AGE_RECIPIENT" -o "$ARTIFACT"
[[ -s "$ARTIFACT" ]] || fail "encrypted log artifact is empty"
local_sha="$(sha256sum "$ARTIFACT")"
readonly SHA256="${local_sha%% *}"
readonly REMOTE="r2:$R2_BUCKET/logs/$EXPECTED_HOSTNAME/$DAY/$RUN_ID"
rclone --config "$RCLONE_CONFIG" copyto "$ARTIFACT" "$REMOTE/$ARCHIVE_NAME" --immutable --retries 3
remote_sha="$(rclone --config "$RCLONE_CONFIG" cat "$REMOTE/$ARCHIVE_NAME" | sha256sum)"
[[ "${remote_sha%% *}" == "$SHA256" ]] || fail "off-host log artifact checksum mismatch"
python3 "$SCRIPT_DIR/prune-runtime-logs.py" --config "$RCLONE_CONFIG" --days "$RETENTION_DAYS" --apply
install -d -o root -g root -m 0700 "$EVIDENCE_ROOT/runtime-log-upload-$RUN_ID"
jq -n --arg run_id "$RUN_ID" --arg uploaded_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg sha256 "$SHA256" --arg remote_prefix "logs/$EXPECTED_HOSTNAME/$DAY/$RUN_ID" \
  --arg archive_name "$ARCHIVE_NAME" --argjson containers "${#CONTAINERS[@]}" \
  '{version:1,run_id:$run_id,uploaded_at:$uploaded_at,encrypted:true,plaintext_artifacts_written:false,
    container_count:$containers,sha256:$sha256,remote_prefix:$remote_prefix,archive_name:$archive_name,off_host_verified:true,
    production_cutover_authorized:false}' >"$EVIDENCE_ROOT/runtime-log-upload-$RUN_ID/result.json"
rm -- "$ARTIFACT"
find "$LOG_ROOT" -mindepth 1 -maxdepth 1 -type f -mtime +1 -delete
echo "Encrypted runtime logs uploaded and verified: $RUN_ID"
