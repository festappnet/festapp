#!/bin/bash
# ==============================================================================
# DIRECT CLOUDFLARE PAGES DEPLOY (no git push)
#
# Builds the site locally (automation/cloudflare_build.sh: Flutter web +
# Web Client + _worker.js) and uploads it straight to the Cloudflare Pages
# project via Wrangler. This is the canonical production web deployment path.
#
# Requirements:
#   - CLOUDFLARE_API_TOKEN in the environment, OR pass --env-file <path> to a
#     dotenv file that defines it (e.g. ~/source/roman_seznamka/.env).
#   - CLOUDFLARE_ACCOUNT_ID (defaults to the festapp account below).
#   - Run from a checkout/worktree of the branch you want to deploy. The Pages
#     project name is read from automation/project.conf (CLOUDFLARE_PROJECT_NAME).
#
# The deploy is tagged with --branch = the current git branch so that, when it
# equals the project's production branch (prod/<instance>), Cloudflare promotes
# it to the production custom domain.
# ==============================================================================
set -euo pipefail

ACCOUNT_ID_DEFAULT="84b32318ac235bf6738bdf1c8caa0795"
ENV_FILE=""
SKIP_BUILD=0
BRANCH_OVERRIDE=""
USE_WRANGLER_OAUTH=0

while [ $# -gt 0 ]; do
  case "$1" in
    --env-file) ENV_FILE="$2"; shift 2 ;;
    --branch) BRANCH_OVERRIDE="$2"; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --wrangler-oauth) USE_WRANGLER_OAUTH=1; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

# One persistent timeline for this release attempt, outside the clean checkout.
FESTAPP_TIMINGS="$(python3 -c 'import sys;from pathlib import Path;sys.path.insert(0,"automation/ci");from telemetry import run_directory;print(run_directory(Path.home()/".cache/festapp-ci")/"timings.jsonl")')"
export FESTAPP_TIMINGS

# Required even for prebuilt uploads; failed or missing source CI blocks release.
python3 automation/ci/telemetry.py release.source-gate python3 automation/ci/release_gate.py

# Load the CF token from a dotenv file if requested.
if [ -n "$ENV_FILE" ]; then
  # shellcheck disable=SC1090
  CLOUDFLARE_API_TOKEN="$(grep -E '^CLOUDFLARE_API_TOKEN=' "$ENV_FILE" | head -1 | sed 's/^CLOUDFLARE_API_TOKEN=//' | tr -d '"'"'"'\r ')"
  export CLOUDFLARE_API_TOKEN
fi

if [ "$USE_WRANGLER_OAUTH" -eq 0 ] && [ -z "${CLOUDFLARE_API_TOKEN:-}" ]; then
  echo "ERROR: CLOUDFLARE_API_TOKEN not set (use --env-file or export it)." >&2
  exit 1
fi
if [ "$USE_WRANGLER_OAUTH" -eq 1 ]; then
  # Do not let an unrelated or expired environment token shadow Wrangler's
  # encrypted OAuth credential from the macOS/Linux credential store.
  unset CLOUDFLARE_API_TOKEN CF_API_TOKEN
fi
export CLOUDFLARE_ACCOUNT_ID="${CLOUDFLARE_ACCOUNT_ID:-$ACCOUNT_ID_DEFAULT}"

# Load the same tenant environment used to compile and seal a standalone build.
source automation/lib/web_project_environment.sh
load_web_project_environment automation/project.conf
PROJECT_NAME="${CLOUDFLARE_PROJECT_NAME:-}"
if [ -z "$PROJECT_NAME" ]; then
  echo "ERROR: CLOUDFLARE_PROJECT_NAME missing in automation/project.conf." >&2
  exit 1
fi
DOMAIN="${DOMAIN:-}"
VERSION="$(node automation/release/project_version.mjs --full)"
if [ -z "$DOMAIN" ] || [ -z "$VERSION" ]; then
  echo "ERROR: DOMAIN and VERSION are required in automation/project.conf." >&2
  exit 1
fi

BRANCH="${BRANCH_OVERRIDE:-$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)}"
if [ -z "$BRANCH" ] || [ "$BRANCH" = "HEAD" ]; then
  echo "ERROR: detached deploy requires --branch prod/<tenant>; project and branch names may differ." >&2
  exit 1
fi
if [[ ! "$BRANCH" =~ ^prod/[a-z0-9][a-z0-9-]*$ ]]; then
  echo "ERROR: deploy branch must match prod/<tenant>." >&2
  exit 1
fi

echo "Project: ${PROJECT_NAME} | Branch tag: ${BRANCH} | Account: ${CLOUDFLARE_ACCOUNT_ID}"

# The regular build performs this check; prebuilt uploads need the same gate.
if [ "$SKIP_BUILD" -eq 1 ]; then
  node automation/verify_image_service.mjs
fi

export CF_ACCOUNT_ID="$CLOUDFLARE_ACCOUNT_ID"
export CF_PROJECT="$PROJECT_NAME"
export BRANCH
# Only the selected tenant's registered receivers are release prerequisites.
# This probes public HTTP responses without executing tags or creating events.
verify_measurement_receivers() {
  local organization="${BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID:-}"
  local backend_origin="${SUPABASE_URL:-}"
  if [[ -z "$organization" ]]; then
    # The receiver registry is scoped to the canonical backend. A separate
    # backend can reuse the same numeric organization ID for unrelated data.
    if [[ "${backend_origin%/}" != "https://api.festapp.net" ]]; then
      echo "No canonical measurement receivers for this backend."
      return 0
    fi
    organization="${ORGANIZATION_ID:?Missing organization for canonical measurement verification}"
  fi
  node automation/verify_measurement_runtimes.mjs \
    --organization "$organization" --require-probe
}
verify_measurement_receivers
if [ "$USE_WRANGLER_OAUTH" -eq 1 ]; then
  # OAuth is deliberately a routine-deploy path only. It may update an already
  # bound Pages project, but it must not silently create projects or DNS.
  PROJECTS_JSON="$(pnpm dlx wrangler@latest pages project list --json)"
  node - "$PROJECT_NAME" "$DOMAIN" "$PROJECTS_JSON" <<'NODE'
const [projectName, domain, source] = process.argv.slice(2);
const projects = JSON.parse(source);
const project = projects.find((item) => item['Project Name'] === projectName);
if (!project) throw new Error(`Wrangler OAuth cannot find Pages project ${projectName}`);
const domains = String(project['Project Domains'] || '')
  .split(',').map((value) => value.trim()).filter(Boolean);
if (!domains.includes(`${projectName}.pages.dev`) || !domains.includes(domain)) {
  throw new Error(`Pages project ${projectName} is not bound to ${domain}`);
}
NODE
  echo "Verified existing Pages project and custom domain through Wrangler OAuth."
else
  export CF_API_TOKEN="$CLOUDFLARE_API_TOKEN"
  node automation/cloudflare/ensure-pages-project.mjs
fi

if [ "$SKIP_BUILD" -eq 0 ]; then
  echo "Building (automation/cloudflare_build.sh)..."
  python3 automation/ci/telemetry.py release.build bash automation/cloudflare_build.sh
else
  echo "Reusing the verified build/web artifact (--skip-build)."
fi

if [ ! -f build/web/_worker.js ]; then
  echo "ERROR: build/web/_worker.js missing — build did not complete." >&2
  exit 1
fi

if [ "${FESTAPP_CANONICAL_CUTOVER_RELEASE:-0}" = 1 ]; then
  node automation/release/client_cutover_preflight.mjs --require-canonical-cutover
else
  node automation/release/client_cutover_preflight.mjs
fi

python3 automation/ci/telemetry.py release.receipt-check python3 automation/release/build_receipt.py verify cloudflare
if [ "$SKIP_BUILD" -eq 1 ]; then
  python3 automation/ci/telemetry.py release.artifact-checks node automation/verify_web_build.mjs build/web "$VERSION" automation/project.conf cloudflare
fi

# Recheck immediately before the irreversible upload (a rerun may have failed).
python3 automation/ci/telemetry.py release.upload-gate python3 automation/ci/release_gate.py
verify_measurement_receivers

echo "Deploying build/web to Cloudflare Pages project '${PROJECT_NAME}'..."
python3 automation/ci/telemetry.py release.upload pnpm dlx wrangler@latest pages deploy build/web \
  --project-name "${PROJECT_NAME}" \
  --branch "${BRANCH}" \
  --commit-dirty=true

echo "Verifying coherent production release at https://${DOMAIN}..."
python3 automation/ci/telemetry.py release.live-probe node automation/verify_web_deployment.mjs "https://${DOMAIN}" "${VERSION}"
