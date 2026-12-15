#!/usr/bin/env bash
set -euo pipefail

readonly EXPECTED_HOSTNAME="festapp-supabase-rehearsal-01"
readonly COMPOSE_DIR="${FESTAPP_RUNTIME_COMPOSE_DIR:-/opt/festapp-supabase/docker}"
readonly EVIDENCE_ROOT="${FESTAPP_RUNTIME_EVIDENCE_ROOT:-/var/lib/festapp-rehearsal-evidence}"
readonly MANIFEST="${FESTAPP_FUNCTION_BUNDLE_MANIFEST:-}"
readonly ROUTER_MODE="${FESTAPP_FUNCTION_BUNDLE_ROUTER_MODE:-refresh}"

fail() { echo "ERROR: $*" >&2; exit 1; }
[[ "$ROUTER_MODE" == "refresh" || "$ROUTER_MODE" == "preserve" ]] ||
  fail "FESTAPP_FUNCTION_BUNDLE_ROUTER_MODE must be refresh or preserve"
[[ "${FESTAPP_FUNCTION_BUNDLE_INSTALL_ACK:-}" == "stage-verified-function-bundle-without-restarting-runtime" ]] ||
  fail "set FESTAPP_FUNCTION_BUNDLE_INSTALL_ACK=stage-verified-function-bundle-without-restarting-runtime"
[[ "$(id -u)" == "0" && "$(hostname -s)" == "$EXPECTED_HOSTNAME" ]] ||
  fail "run as root on the approved Festapp host"
[[ "$MANIFEST" == /* && -f "$MANIFEST" && "$(stat -c '%a' "$MANIFEST")" == "600" ]] ||
  fail "FESTAPP_FUNCTION_BUNDLE_MANIFEST must be an absolute mode-0600 file"
readonly ARTIFACT="$(dirname "$MANIFEST")/$(jq -r .archive.file "$MANIFEST")"
jq -e '
  .version == 1 and
  ((has("selection") and has("exact_shared_replacement")) | not) and
  (.source_sha | test("^[0-9a-f]{40}$")) and
  .host_router_directory == "main" and
  (.excluded_directories | sort) == ["hello", "instance-install"]
' "$MANIFEST" >/dev/null || fail "Function bundle manifest contract is invalid"
[[ -f "$ARTIFACT" && "$(sha256sum "$ARTIFACT" | awk '{print $1}')" == \
  "$(jq -r .archive.sha256 "$MANIFEST")" ]] || fail "Function bundle artifact digest mismatch"

cd "$COMPOSE_DIR"
exec 9>".festapp-runtime-upgrade.lock"
flock -n 9 || fail "another runtime upgrade, promotion or bundle install is active"
[[ -f festapp-runtime-writer-policy.json && "$(sha256sum festapp-runtime-writer-policy.json | awk '{print $1}')" == \
  "$(jq -r .runtime_writer_policy_sha256 "$MANIFEST")" ]] || fail "installed writer policy mismatch"
[[ -d volumes/functions/main && -f volumes/functions/main/index.ts ]] || fail "upstream Function router is missing"
if tar -tzf "$ARTIFACT" | awk '/^\// || /(^|\/)\.\.($|\/)/ {unsafe=1} END {exit !unsafe}'; then
  fail "Function bundle contains an unsafe path"
fi
if tar -tvzf "$ARTIFACT" | awk 'substr($1,1,1) ~ /[lh]/ {unsafe=1} END {exit !unsafe}'; then
  fail "Function bundle contains a link entry"
fi

readonly INSTALL_ID="$(date -u +%Y%m%dT%H%M%SZ)"
readonly STAGE="volumes/functions.stage-$INSTALL_ID"
readonly PREVIOUS="volumes/functions.pre-production-$INSTALL_ID"
[[ ! -e "$STAGE" && ! -e "$PREVIOUS" ]] || fail "Function staging path already exists"
install -d -o root -g root -m 0755 "$STAGE"
tar --no-xattrs --no-same-owner --no-same-permissions -C "$STAGE" -xzf "$ARTIFACT"
if jq -e 'has("exact_shared_replacement")' "$MANIFEST" >/dev/null; then
  python3 "$(dirname "${BASH_SOURCE[0]}")/function-bundle-selection.py" stage-exact-shared \
    --root volumes/functions --stage "$STAGE" --manifest "$MANIFEST"
elif jq -e 'has("selection")' "$MANIFEST" >/dev/null; then
  python3 "$(dirname "${BASH_SOURCE[0]}")/function-bundle-selection.py" stage \
    --root volumes/functions --stage "$STAGE" --manifest "$MANIFEST"
else
  [[ ! -e "$STAGE/main" ]] || fail "Function artifact must not contain a host router"
  cp -a volumes/functions/main "$STAGE/main"
fi
if [[ "$ROUTER_MODE" == "refresh" ]] &&
  ! jq -e 'has("selection") or has("exact_shared_replacement")' "$MANIFEST" >/dev/null; then
python3 "$(dirname "${BASH_SOURCE[0]}")/patch-function-proof-routes.py" "$STAGE/main/index.ts"
python3 "$(dirname "${BASH_SOURCE[0]}")/patch-function-static-assets.py" "$STAGE/main/index.ts"
python3 "$(dirname "${BASH_SOURCE[0]}")/patch-function-email-cpu-budget.py" "$STAGE/main/index.ts"
python3 "$(dirname "${BASH_SOURCE[0]}")/patch-function-monitoring.py" "$STAGE/main/index.ts"
[[ -f "$STAGE/_shared/runtime_resource_metrics.ts" ]] || fail "Function bundle lacks native resource instrumentation"
python3 "$(dirname "${BASH_SOURCE[0]}")/patch-function-resource-metrics.py" "$STAGE/main/index.ts"
if grep -Eq '^[[:space:]]*const memoryLimitMb = (150|256);?$' "$STAGE/main/index.ts"; then
  sed -Ei 's/(const memoryLimitMb = )(150|256);?$/\1512/' "$STAGE/main/index.ts"
elif ! grep -Eq '^[[:space:]]*const memoryLimitMb = 512;?$' "$STAGE/main/index.ts"; then
  fail "upstream Function router memory-limit contract changed"
fi
grep -Eq '^[[:space:]]*const memoryLimitMb = 512;?$' "$STAGE/main/index.ts" ||
  fail "Function router memory limit was not raised for production workloads"
if grep -Eq '^[[:space:]]*const workerTimeoutMs = (1 \* 60 \* 1000|400_000);?$' "$STAGE/main/index.ts"; then
  sed -Ei 's/const workerTimeoutMs = (1 \* 60 \* 1000|400_000);?$/const workerTimeoutMs = 7 * 60 * 1000/' "$STAGE/main/index.ts"
elif ! grep -Eq '^[[:space:]]*const workerTimeoutMs = 7 \* 60 \* 1000;?$' "$STAGE/main/index.ts"; then
  fail "upstream Function router timeout contract changed"
fi
grep -Eq '^[[:space:]]*const workerTimeoutMs = 7 \* 60 \* 1000;?$' "$STAGE/main/index.ts" ||
  fail "Function router timeout was not raised for production workloads"
fi
[[ -z "$(find "$STAGE" -type l -print -quit)" ]] || fail "Function bundle contains symlinks"
ROUTER_PRESERVED=false
if diff -qr volumes/functions/main "$STAGE/main" >/dev/null; then
  ROUTER_PRESERVED=true
elif [[ "$ROUTER_MODE" == "preserve" ]]; then
  fail "staged Function router differs from the installed router"
fi
readonly ROUTER_PRESERVED

mapfile -t EXPECTED < <({ printf '%s\n' _shared main; jq -r '
  (.canonical_function_security.excluded|keys) as $excluded |
  .edge_functions|keys[]|select(. as $name | ($excluded|index($name)|not))
' festapp-runtime-writer-policy.json; } | sort)
mapfile -t ACTUAL < <(find "$STAGE" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
[[ "${EXPECTED[*]}" == "${ACTUAL[*]}" ]] || fail "staged Function directory set is not canonical"
readonly BUNDLE_SHA256="$(cd "$STAGE" &&
  find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}')"

mv volumes/functions "$PREVIOUS"
restore_previous() {
  [[ -e volumes/functions ]] || mv "$PREVIOUS" volumes/functions
}
trap restore_previous ERR
mv "$STAGE" volumes/functions
chown -R root:root volumes/functions
find volumes/functions -type d -exec chmod 0755 {} +
find volumes/functions -type f -exec chmod 0644 {} +
trap - ERR
install -d -o root -g root -m 0700 "$EVIDENCE_ROOT"
readonly RUN_DIR="$EVIDENCE_ROOT/production-function-bundle-$INSTALL_ID"
install -d -o root -g root -m 0700 "$RUN_DIR"
jq --arg installed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg function_bundle_sha256 "$BUNDLE_SHA256" \
  --arg previous_directory "$COMPOSE_DIR/$PREVIOUS" \
  --argjson router_preserved "$ROUTER_PRESERVED" \
  '. + {installed_at:$installed_at,function_bundle_sha256:$function_bundle_sha256,
    previous_directory:$previous_directory,router_preserved:$router_preserved,
    runtime_restarted:false,client_activation_mutated:false,
    external_write_authority_opened:false,deleted_paths:[]}' "$MANIFEST" >"$RUN_DIR/result.json"
chmod 0600 "$RUN_DIR/result.json"
echo "Verified Function bundle staged without runtime restart."
echo "Evidence: $RUN_DIR/result.json"
