#!/usr/bin/env bash
set -euo pipefail

readonly PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
readonly POLICY_PATH="automation/hetzner-supabase/merge/runtime-writer-policy.json"
readonly OUTPUT_ROOT="${FESTAPP_FUNCTION_BUNDLE_OUTPUT_DIR:-}"

fail() { echo "ERROR: $*" >&2; exit 1; }
[[ "${FESTAPP_FUNCTION_BUNDLE_ACK:-}" == "build-reviewed-production-function-bundle" ]] ||
  fail "set FESTAPP_FUNCTION_BUNDLE_ACK=build-reviewed-production-function-bundle"
[[ "$OUTPUT_ROOT" == /* && "$OUTPUT_ROOT" != "/" ]] ||
  fail "FESTAPP_FUNCTION_BUNDLE_OUTPUT_DIR must be a bounded absolute directory"
case "$OUTPUT_ROOT/" in "$PROJECT_ROOT/"*) fail "bundle output must be outside the repository";; esac
[[ "$(git -C "$PROJECT_ROOT" branch --show-current)" == "main" &&
   "$(git -C "$PROJECT_ROOT" rev-parse HEAD)" == "$(git -C "$PROJECT_ROOT" rev-parse origin/main)" &&
   -z "$(git -C "$PROJECT_ROOT" status --porcelain)" ]] ||
  fail "production Function bundle requires clean synchronized main"

readonly BUILDER_SHA="$(git -C "$PROJECT_ROOT" rev-parse HEAD)"
readonly SOURCE_SHA="${FESTAPP_FUNCTION_BUNDLE_SOURCE_SHA:-$BUILDER_SHA}"
[[ "$SOURCE_SHA" =~ ^[0-9a-f]{40}$ ]] || fail "Function source must be a full Git SHA"
if [[ "$SOURCE_SHA" != "$BUILDER_SHA" ]]; then
  [[ -n "${FESTAPP_FUNCTION_BUNDLE_FUNCTIONS:-}" && -z "${FESTAPP_FUNCTION_BUNDLE_EXACT_SHARED_MODULES:-}" ]] ||
    fail "a pinned historical source requires selected Functions"
  git -C "$PROJECT_ROOT" rev-list --first-parent "$BUILDER_SHA" | grep -Fx "$SOURCE_SHA" >/dev/null ||
    fail "pinned Function source must be on the synchronized main history"
  python3 "$PROJECT_ROOT/automation/ci/release_gate.py" --source-sha "$SOURCE_SHA"
fi
readonly BUNDLE_ID="${SOURCE_SHA:0:12}-$(date -u +%Y%m%dT%H%M%SZ)"
readonly RUN_DIR="$OUTPUT_ROOT/$BUNDLE_ID"
readonly STAGE="$RUN_DIR/functions"
[[ ! -e "$RUN_DIR" ]] || fail "bundle output already exists"
install -d -m 0700 "$STAGE"

if [[ "$SOURCE_SHA" != "$BUILDER_SHA" ]]; then
  readonly SNAPSHOT="$RUN_DIR/source"
  install -d -m 0700 "$SNAPSHOT"
  trap 'rm -rf -- "$SNAPSHOT"' EXIT
  git -C "$PROJECT_ROOT" archive "$SOURCE_SHA" -- supabase/functions "$POLICY_PATH" |
    tar --no-xattrs -C "$SNAPSHOT" -xf -
  readonly SOURCE_ROOT="$SNAPSHOT/supabase/functions"
  readonly POLICY="$SNAPSHOT/$POLICY_PATH"
else
  readonly SOURCE_ROOT="$PROJECT_ROOT/supabase/functions"
  readonly POLICY="$PROJECT_ROOT/$POLICY_PATH"
fi

mapfile_compat() {
  while IFS= read -r line; do FUNCTION_NAMES[${#FUNCTION_NAMES[@]}]="$line"; done
}
FUNCTION_NAMES=()
mapfile_compat < <(jq -r '(.canonical_function_security.excluded|keys) as $excluded |
  .edge_functions|keys[]|select(. as $name | ($excluded|index($name)|not))' "$POLICY" | sort)
SELECTION_JSON=null
EXACT_SHARED_JSON=null
if [[ -n "${FESTAPP_FUNCTION_BUNDLE_EXACT_SHARED_MODULES:-}" ]]; then
  [[ -z "${FESTAPP_FUNCTION_BUNDLE_FUNCTIONS:-}${FESTAPP_FUNCTION_BUNDLE_SHARED_MODULES:-}" ]] ||
    fail "exact shared replacement cannot be combined with Function selection"
  [[ -f "${FESTAPP_FUNCTION_BUNDLE_BASE_INVENTORY:-}" ]] || fail "exact shared replacement requires installed runtime inventory"
  EXACT_SHARED_JSON="$(python3 "$PROJECT_ROOT/automation/hetzner-supabase/runtime/function-bundle-selection.py" plan-exact-shared \
    --root "$SOURCE_ROOT" --base "$FESTAPP_FUNCTION_BUNDLE_BASE_INVENTORY" \
    --shared-modules "$FESTAPP_FUNCTION_BUNDLE_EXACT_SHARED_MODULES")"
  FUNCTION_NAMES=()
elif [[ -n "${FESTAPP_FUNCTION_BUNDLE_FUNCTIONS:-}" ]]; then
  [[ -f "${FESTAPP_FUNCTION_BUNDLE_BASE_INVENTORY:-}" ]] || fail "selected release requires installed runtime inventory"
  SELECTION_JSON="$(python3 "$PROJECT_ROOT/automation/hetzner-supabase/runtime/function-bundle-selection.py" select \
    --root "$SOURCE_ROOT" --base "$FESTAPP_FUNCTION_BUNDLE_BASE_INVENTORY" --functions "$FESTAPP_FUNCTION_BUNDLE_FUNCTIONS" \
    --shared-modules "${FESTAPP_FUNCTION_BUNDLE_SHARED_MODULES:-}")"
  for name in $(jq -r '.functions[]' <<<"$SELECTION_JSON"); do
    [[ " ${FUNCTION_NAMES[*]} " == *" $name "* ]] || fail "selected Function is not canonical"
  done
  FUNCTION_NAMES=()
  mapfile_compat < <(jq -r '.functions[]' <<<"$SELECTION_JSON")
else
  [[ -z "${FESTAPP_FUNCTION_BUNDLE_SHARED_MODULES:-}" ]] || fail "shared module selection requires selected Functions"
  FUNCTION_NAMES+=("_shared")
fi
if [[ "$EXACT_SHARED_JSON" == null ]]; then
  for name in "${FUNCTION_NAMES[@]}"; do [[ -d "$SOURCE_ROOT/$name" ]] || fail "missing source Function: $name"; done
  COPYFILE_DISABLE=1 tar --no-xattrs \
    --exclude='*/test_*.ts' --exclude='*/*_test.ts' \
    -C "$SOURCE_ROOT" -cf - "${FUNCTION_NAMES[@]}" |
    tar --no-xattrs -C "$STAGE" -xf -
  PACKAGED_NAMES=("${FUNCTION_NAMES[@]}")
else
  PACKAGED_NAMES=()
fi
SHARED_PLAN="$SELECTION_JSON"
if [[ "$EXACT_SHARED_JSON" != null ]]; then SHARED_PLAN="$EXACT_SHARED_JSON"; fi
if jq -e '.shared_modules | length > 0' <<<"$SHARED_PLAN" >/dev/null; then
  while IFS= read -r module; do
    install -d -m 0700 "$STAGE/${module%/*}"
    install -m 0600 "$SOURCE_ROOT/$module" "$STAGE/$module"
  done < <(jq -r '.shared_modules | keys[]' <<<"$SHARED_PLAN")
  while IFS= read -r directory; do
    PACKAGED_NAMES+=("$directory")
  done < <(jq -r '[.shared_modules | keys[] | split("/")[0]] | unique[]' <<<"$SHARED_PLAN")
fi
[[ -z "$(find "$STAGE" -type l -print -quit)" ]] || fail "Function bundle must not contain symlinks"
if [[ "$SELECTION_JSON" == null && "$EXACT_SHARED_JSON" == null ]]; then
  TICKET_FONT_ASSET_PROOF="$(python3 "$PROJECT_ROOT/automation/hetzner-supabase/runtime/ticket-font-asset-proof.py" "$STAGE/_shared/ticket-assets")"
  install -m 0600 "$SOURCE_ROOT/deno.lock" "$STAGE/deno.lock"
else
  TICKET_FONT_ASSET_PROOF='{"inheritedFromInstalledBase":true}'
fi
readonly ARCHIVE="$RUN_DIR/functions.tar.gz"
COPYFILE_DISABLE=1 tar --no-xattrs -C "$STAGE" -czf "$ARCHIVE" .
chmod 0600 "$ARCHIVE"
readonly ARCHIVE_SHA256="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
readonly POLICY_SHA256="$(shasum -a 256 "$POLICY" | awk '{print $1}')"

jq -n --arg bundle_id "$BUNDLE_ID" --arg created_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg source_sha "$SOURCE_SHA" --arg archive_file "$(basename "$ARCHIVE")" \
  --arg archive_sha256 "$ARCHIVE_SHA256" --arg policy_sha256 "$POLICY_SHA256" \
  --argjson selection "$SELECTION_JSON" --argjson exact_shared "$EXACT_SHARED_JSON" --argjson ticket_font_assets "$TICKET_FONT_ASSET_PROOF" \
  --argjson functions "$(printf '%s\n' "${PACKAGED_NAMES[@]}" | sort | jq -R . | jq -s .)" \
  '{version:1,bundle_id:$bundle_id,created_at:$created_at,source_sha:$source_sha,
    archive:{file:$archive_file,sha256:$archive_sha256},runtime_writer_policy_sha256:$policy_sha256,
    ticket_font_assets:$ticket_font_assets,packaged_directories:$functions,host_router_directory:"main",excluded_directories:["hello","instance-install"]} + (if $selection == null then {} else {selection:$selection} end) +
    (if $exact_shared == null then {} else {exact_shared_replacement:$exact_shared} end)' \
  >"$RUN_DIR/manifest.json"
chmod 0600 "$RUN_DIR/manifest.json"
rm -rf "$STAGE"
echo "Production Function bundle created without deployment: $RUN_DIR"
