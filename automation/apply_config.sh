#!/bin/bash
# ==============================================================================
# APPLY CONFIGURATION
# Purpose: Reads configuration from project.conf and applies it to:
#          - web_client/src/app_config.js (Web Client)
#          - lib/app_config.dart (Flutter App)
#          - web_client/index.html (Meta tags)
#          - web/index.html (Flutter web template title + iOS app title)
#          - web/delete-account/index.html (Tenant account deletion page)
#          - web_client/public/CNAME (Domain)
# Usage: ./automation/apply_config.sh
# ==============================================================================
set -e

# Compare temporary output before replacing a generated input.
sed_inplace() {
    local expression="$1" file="$2" temporary
    temporary="$(mktemp "${file}.XXXXXX")"
    if sed "$expression" "$file" > "$temporary"; then
        if ! cmp -s "$file" "$temporary"; then cat "$temporary" > "$file"; fi
        rm -f "$temporary"
    else
        rm -f "$temporary"
        return 1
    fi
}
write_stdin_if_changed() {
    local file="$1" temporary
    temporary="$(mktemp "${file}.XXXXXX")"
    cat > "$temporary"
    if ! cmp -s "$file" "$temporary"; then cat "$temporary" > "$file"; fi
    rm -f "$temporary"
}

# Usage: ./scripts/configure_project.sh [optional_config_path]

# 1. Load Configuration
PROJECT_ROOT="$( cd "$( dirname "${BASH_SOURCE[0]}" )/.." && pwd )"
CONFIG_FILE="${1:-$PROJECT_ROOT/automation/project.conf}"
case "${2:-}" in ''|--build) ;; *) echo 'Usage: apply_config.sh [config] [--build]' >&2; exit 1 ;; esac
export FESTAPP_WRITE_HELPER="$PROJECT_ROOT/automation/lib/write_if_changed.cjs"
export PYTHONPATH="$PROJECT_ROOT/automation/lib${PYTHONPATH:+:$PYTHONPATH}"

if [ ! -f "$CONFIG_FILE" ]; then
    echo "Error: Configuration file not found at $CONFIG_FILE"
    exit 1
fi

# Source the config (DOMAIN)
unset WEB_LEGACY_AUTO_LANGUAGE INFORMATION_SECTION_LABEL WEBMAIL_ENABLED WEBMAIL_ORIGIN
source "$CONFIG_FILE"
# VERSION in older tenant inputs is ignored. Main owns the software generation.
VERSION="$(node "$PROJECT_ROOT/automation/release/project_version.mjs" --full)"
FLUTTER_VERSION="$(node "$PROJECT_ROOT/automation/flutter_version.mjs")"
WEBMAIL_ENABLED="${WEBMAIL_ENABLED:-false}"
case "$WEBMAIL_ENABLED" in true|false) ;; *)
    echo "Error: WEBMAIL_ENABLED must be true or false"; exit 1 ;;
esac
WEBMAIL_ORIGIN="${WEBMAIL_ORIGIN:-}"
if [[ "$WEBMAIL_ENABLED" == true || -n "$WEBMAIL_ORIGIN" ]] &&
   [[ ! "$WEBMAIL_ORIGIN" =~ ^https://[a-z0-9]+([.-][a-z0-9]+)*\.[a-z0-9]+$ ]]; then
    echo "Error: WEBMAIL_ORIGIN must be an exact HTTPS origin without a path" >&2
    exit 1
fi
MAX_TICKETS_PER_ORDER="${MAX_TICKETS_PER_ORDER:-20}"
INFORMATION_SECTION_LABEL="${INFORMATION_SECTION_LABEL:-information}"
case "$INFORMATION_SECTION_LABEL" in information|prayers) ;; *)
    echo "Error: INFORMATION_SECTION_LABEL must be information or prayers"; exit 1 ;;
esac
WEB_ORGANIZER_LANDING_ENABLED="${WEB_ORGANIZER_LANDING_ENABLED:-false}"
case "$WEB_ORGANIZER_LANDING_ENABLED" in true|false) ;; *)
    echo "Error: WEB_ORGANIZER_LANDING_ENABLED must be true or false"; exit 1 ;;
esac
[[ "$MAX_TICKETS_PER_ORDER" =~ ^[1-9][0-9]{0,3}$ ]] || {
    echo "Error: MAX_TICKETS_PER_ORDER must be a positive integer up to 9999"
    exit 1
}

for required_key in DOMAIN APP_NAME APP_TITLE_SHORT APP_DESCRIPTION VERSION FLUTTER_VERSION \
    ANDROID_APPLICATION_ID IOS_BUNDLE_ID IOS_DEVELOPMENT_TEAM \
    IOS_ONESIGNAL_APP_GROUP IOS_ASSOCIATED_DOMAIN LOGO_ASSET DARK_LOGO_ASSET \
    PROGRAM_LOGO_ASSET WEB_LOADING_LOGO_ASSET WEB_IS_ALL_UNIT \
    WEB_SUPPORTED_LANGUAGES SUPABASE_URL SUPABASE_ANON_KEY ORGANIZATION_ID \
    IS_APP_SUPPORTED WEB_LINK THEME_SEED_1 THEME_SEED_2 THEME_SEED_3 \
    THEME_SEED_4 FONT_FAMILY_BASE FORM_FONT_SCALE IMAGE_API_URL \
    IMAGE_PROJECT_ID PWA_CORE_CACHE_BUDGET_BYTES \
    PWA_KNOWN_CACHE_BUDGET_BYTES PRIVACY_URL PRIVACY_CHOICES_URL TERMS_URL \
    SUPPORT_URL DELETE_ACCOUNT_URL; do
    if [ -z "${!required_key}" ]; then
        echo "Error: $required_key must be defined in $CONFIG_FILE"
        exit 1
    fi
done

LEGAL_RENDERER="$PROJECT_ROOT/automation/release/render_legal_pages.mjs"
if [ ! -f "$LEGAL_RENDERER" ]; then
    echo "Error: required legal page renderer not found at $LEGAL_RENDERER"
    exit 1
fi
node "$LEGAL_RENDERER" --config "$CONFIG_FILE" --validate
node "$PROJECT_ROOT/automation/release/organizers/context.mjs" --config "$CONFIG_FILE" >/dev/null

case "${DEPLOY_TARGET:-skip}" in cloudflare|skip|'') ;; *)
    echo "Error: DEPLOY_TARGET must be cloudflare or skip"; exit 1 ;;
esac
case "$WEB_IS_ALL_UNIT:$IS_APP_SUPPORTED" in
    true:true|true:false|false:true|false:false) ;;
    *) echo "Error: WEB_IS_ALL_UNIT and IS_APP_SUPPORTED must be true or false"; exit 1 ;;
esac
[[ "$ORGANIZATION_ID" =~ ^[1-9][0-9]*$ ]] || {
    echo "Error: ORGANIZATION_ID must be a positive integer"; exit 1;
}
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+\+[0-9]+$ ]] || {
    echo "Error: VERSION must use semantic-version+build format"; exit 1;
}
[[ "$FLUTTER_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    echo "Error: FLUTTER_VERSION must use semantic version format"; exit 1;
}

# Generate the Flutter version projections from the canonical main pin.
python3 - "$PROJECT_ROOT" "$FLUTTER_VERSION" <<'PY'
from write_if_changed import write_text
import json
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
version = sys.argv[2]
pubspec = root / 'pubspec.yaml'
if pubspec.is_file():
    environment = re.search(r'^environment:[ \t]*\n((?:[ \t]+[^\n]*\n)*)',
                            pubspec.read_text(), re.MULTILINE)
    if environment:
        minimum = re.search(r'''^[ 	]+flutter:[ 	]*['"]?>=[ 	]*(\d+\.\d+\.\d+)(?=['"\s]|$)''',
                            environment[1], re.MULTILINE)
        if minimum and tuple(map(int, version.split('.'))) < tuple(map(int, minimum[1].split('.'))):
            raise SystemExit(f'Error: FLUTTER_VERSION {version} is below the pubspec.yaml minimum {minimum[1]}')
project_config = root / 'automation/project.conf'
configuration = project_config.read_text()
if re.search(r'^FLUTTER_VERSION=.*$', configuration, flags=re.MULTILINE):
    configuration = re.sub(r'^FLUTTER_VERSION=.*$', f'FLUTTER_VERSION={version}', configuration, flags=re.MULTILINE)
else:
    configuration = configuration.rstrip() + f'\nFLUTTER_VERSION={version}\n'
write_text(project_config, configuration)
(root / '.fvm').mkdir(exist_ok=True)
(root / '.vscode').mkdir(exist_ok=True)
write_text(root / '.fvmrc', json.dumps({'flutter': version}, indent=2) + '\n')
write_text(root / '.fvm' / 'fvm_config.json', json.dumps({'flutterSdkVersion': version}, indent=2) + '\n')
write_text(root / '.fvm' / 'release', version + '\n')
settings_path = root / '.vscode' / 'settings.json'
settings = json.loads(settings_path.read_text()) if settings_path.exists() else {}
settings['dart.flutterSdkPath'] = f'.fvm/versions/{version}'
write_text(settings_path, json.dumps(settings, indent=2) + '\n')
PY
[[ "$ANDROID_APPLICATION_ID" =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$ ]] || {
    echo "Error: invalid ANDROID_APPLICATION_ID"; exit 1;
}
[[ "$IOS_BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || {
    echo "Error: invalid IOS_BUNDLE_ID"; exit 1;
}
SUPABASE_ORIGIN="$(node "$PROJECT_ROOT/automation/lib/supabase_client_config.mjs" origin "$SUPABASE_URL")" || {
    echo "Error: SUPABASE_URL must be an HTTPS origin without credentials, path, query, or fragment"; exit 1;
}
CONFIGURED_AUTH_STORAGE_KEY="$(sed -n 's/^SUPABASE_AUTH_STORAGE_KEY=//p' "$CONFIG_FILE" | tail -1 | tr -d '\r')"
CONFIGURED_AUTH_STORAGE_KEY="${CONFIGURED_AUTH_STORAGE_KEY#\"}"
CONFIGURED_AUTH_STORAGE_KEY="${CONFIGURED_AUTH_STORAGE_KEY%\"}"
CONFIGURED_AUTH_STORAGE_KEY="${CONFIGURED_AUTH_STORAGE_KEY#\'}"
CONFIGURED_AUTH_STORAGE_KEY="${CONFIGURED_AUTH_STORAGE_KEY%\'}"
SUPABASE_AUTH_STORAGE_KEY="$(node "$PROJECT_ROOT/automation/lib/supabase_client_config.mjs" auth-key \
    "$SUPABASE_ORIGIN" "$CONFIGURED_AUTH_STORAGE_KEY")" || exit 1
BACKEND_ACTIVATION_TENANT_ID="${BACKEND_ACTIVATION_TENANT_ID:-}"
BACKEND_ACTIVATION_PHASE="${BACKEND_ACTIVATION_PHASE:-}"
BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL="${BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL:-}"
BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY="${BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY:-}"
BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID="${BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID:-}"
BACKEND_ACTIVATION_CANONICAL_PROFILE_SHA256=""
if [ -n "$BACKEND_ACTIVATION_TENANT_ID$BACKEND_ACTIVATION_PHASE$BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL$BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY$BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID" ]; then
    [ -n "$BACKEND_ACTIVATION_TENANT_ID" ] && [ -n "$BACKEND_ACTIVATION_PHASE" ] && \
        [ -n "$BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL" ] && \
        [ -n "$BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY" ] && \
        [ -n "$BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID" ] || {
        echo "Error: backend activation configuration must be complete"; exit 1;
    }
    [[ "$BACKEND_ACTIVATION_TENANT_ID" =~ ^[a-z0-9][a-z0-9-]*$ ]] || {
        echo "Error: BACKEND_ACTIVATION_TENANT_ID must be a lowercase slug"; exit 1;
    }
    case "$BACKEND_ACTIVATION_PHASE" in legacy|canonical) ;; *)
        echo "Error: BACKEND_ACTIVATION_PHASE must be legacy or canonical"; exit 1 ;;
    esac
    if [ "$BACKEND_ACTIVATION_PHASE" = canonical ]; then
        [ "${SYNC_HEAD_ORIGIN:-}" = "https://sync.festapp.net" ] &&
            [ "${SYNC_ASSET_ORIGIN:-}" = "https://assets.festapp.net" ] || {
            echo "Error: canonical activation requires the shared Festapp sync and asset origins"
            exit 1
        }
    fi
    [[ "$BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID" =~ ^[1-9][0-9]*$ ]] || {
        echo "Error: BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID must be a positive integer"; exit 1;
    }
    BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL="$(node \
        "$PROJECT_ROOT/automation/lib/supabase_client_config.mjs" origin \
        "$BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL")" || exit 1
    [ "$BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL" != "$SUPABASE_ORIGIN" ] || {
        echo "Error: backend activation canonical origin must differ from the legacy origin"; exit 1;
    }
    BACKEND_ACTIVATION_CANONICAL_PROFILE_SHA256="$(node \
        "$PROJECT_ROOT/automation/release/generate_backend_profile_fingerprint.mjs" \
        "$BACKEND_ACTIVATION_TENANT_ID" \
        "$BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL" \
        "$BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY" \
        "$BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID")" || exit 1
fi
BACKEND_ACTIVATION_MANIFEST_URL="${WEB_LINK%/}/backend-activation.json"
BACKEND_ACTIVATION_CANONICAL_MANIFEST_SHA256="$(node \
    "$PROJECT_ROOT/automation/release/generate_backend_activation_manifest.mjs" \
    "$BACKEND_ACTIVATION_TENANT_ID" "$BACKEND_ACTIVATION_PHASE" \
    "$PROJECT_ROOT/web/backend-activation.json" \
    "$PROJECT_ROOT/web_client/public/backend-activation.json")"
if [ "$BACKEND_ACTIVATION_CANONICAL_MANIFEST_SHA256" = disabled ]; then
    BACKEND_ACTIVATION_CANONICAL_MANIFEST_SHA256=""
    BACKEND_ACTIVATION_MANIFEST_URL=""
fi
CLIENT_SYNC_CONFIG_PATHS=(
    "$PROJECT_ROOT/web/client-sync-config.json"
    "$PROJECT_ROOT/web_client/public/client-sync-config.json"
)
CLIENT_SYNC_TENANT_ID="${BACKEND_ACTIVATION_TENANT_ID:-${IMAGE_PROJECT_ID:-}}"
if [ -n "${SYNC_HEAD_ORIGIN:-}" ] || [ -n "${SYNC_ASSET_ORIGIN:-}" ]; then
    [ -n "$CLIENT_SYNC_TENANT_ID" ] &&
        [ -n "${SYNC_HEAD_ORIGIN:-}" ] && [ -n "${SYNC_ASSET_ORIGIN:-}" ] || {
        echo "Error: client sync runtime configuration must be complete"; exit 1;
    }
    node - "$CLIENT_SYNC_TENANT_ID" "$SYNC_HEAD_ORIGIN" \
        "$SYNC_ASSET_ORIGIN" "${CLIENT_SYNC_CONFIG_PATHS[@]}" <<'NODE'
const fs = require('fs');
const [tenantId, syncHeadOrigin, syncAssetOrigin, ...paths] = process.argv.slice(2);
for (const value of [syncHeadOrigin, syncAssetOrigin]) {
  const url = new URL(value);
  if (url.protocol !== 'https:' || url.username || url.password ||
      !url.hostname || (url.pathname !== '/' && url.pathname !== '') ||
      url.search || url.hash) {
    throw new Error('client sync endpoint must be an HTTPS origin');
  }
}
const document = `${JSON.stringify({
  schemaVersion: 1,
  tenantId,
  syncHeadOrigin,
  syncAssetOrigin,
})}\n`;
for (const path of paths) require(process.env.FESTAPP_WRITE_HELPER).writeFileSync(path, document);
NODE
else
    rm -f "${CLIENT_SYNC_CONFIG_PATHS[@]}"
fi
[[ "$WEB_LINK" =~ ^https?://[^[:space:]]+$ ]] || {
    echo "Error: WEB_LINK must be an absolute HTTP(S) URL"; exit 1;
}
for color_key in THEME_SEED_1 THEME_SEED_2 THEME_SEED_3 THEME_SEED_4; do
    [[ "${!color_key}" =~ ^#[0-9A-Fa-f]{6}$ ]] || {
        echo "Error: $color_key must use #RRGGBB format"; exit 1;
    }
done
[[ "$FORM_FONT_SCALE" =~ ^[0-9]+([.][0-9]+)?$ ]] || {
    echo "Error: FORM_FONT_SCALE must be numeric"; exit 1;
}
if [ -n "${THEME_LIGHT_BACKGROUND:-}" ] && [[ ! "$THEME_LIGHT_BACKGROUND" =~ ^#[0-9A-Fa-f]{6}$ ]]; then
    echo "Error: THEME_LIGHT_BACKGROUND must use #RRGGBB format"
    exit 1
fi
for budget_key in PWA_CORE_CACHE_BUDGET_BYTES PWA_KNOWN_CACHE_BUDGET_BYTES; do
    if ! [[ "${!budget_key}" =~ ^[1-9][0-9]*$ ]]; then
        echo "Error: $budget_key must be a positive integer"; exit 1
    fi
done
for asset_path in "$LOGO_ASSET" "$DARK_LOGO_ASSET" "$PROGRAM_LOGO_ASSET"; do
    [ -f "$PROJECT_ROOT/$asset_path" ] || {
        echo "Error: configured asset does not exist: $asset_path"; exit 1;
    }
done
WEB_LOADING_STYLE="${WEB_LOADING_STYLE:-spinner}"
WEB_LOADING_BACKGROUND="${WEB_LOADING_BACKGROUND:-#242424}"
case "$WEB_LOADING_STYLE" in spinner|brand-outline) ;; *) echo "Error: invalid WEB_LOADING_STYLE"; exit 1 ;; esac
[[ "$WEB_LOADING_BACKGROUND" =~ ^#[0-9A-Fa-f]{6}$ ]] || { echo "Error: invalid WEB_LOADING_BACKGROUND"; exit 1; }
PWA_ICON_OPTIONS=()
if [[ "${PWA_VERSION_ICON_URLS:-false}" == "true" ]]; then
    PWA_ICON_OPTIONS+=(--version-pwa-icons)
fi
python3 "$PROJECT_ROOT/automation/configure_brand_assets.py" --root "$PROJECT_ROOT" \
    --logo "$LOGO_ASSET" --dark-logo "$DARK_LOGO_ASSET" \
    --loading-style "$WEB_LOADING_STYLE" \
    --animation "${WEB_LOADING_ANIMATION_ASSET:-}" \
    --dark-animation "${WEB_LOADING_DARK_ANIMATION_ASSET:-}" \
    --tenant-id "${BACKEND_ACTIVATION_TENANT_ID:-}" \
    --icon-dir "${WEB_BRAND_ICON_DIR:-}" "${PWA_ICON_OPTIONS[@]}"
[ -f "$PROJECT_ROOT/web/$WEB_LOADING_LOGO_ASSET" ] || {
    echo "Error: configured web loading asset does not exist: $WEB_LOADING_LOGO_ASSET"; exit 1;
}
SOURCE_REGISTRY="$PROJECT_ROOT/automation/hetzner-supabase/merge/source-registry.json"
if ! jq -e --arg source "$IMAGE_PROJECT_ID" '.sources | any(.alias == $source)' "$SOURCE_REGISTRY" >/dev/null; then
    echo "Error: IMAGE_PROJECT_ID must be a registered canonical migration source alias"
    exit 1
fi
if ! printf '%s' "$IMAGE_API_URL" | grep -Eq '^https://[^/]+$'; then
    echo "Error: IMAGE_API_URL must be an https origin without a path"
    exit 1
fi

echo "Detailed Configuration:"
echo "  - Domain: $DOMAIN"
echo "  - Supabase URL: $SUPABASE_URL"
echo "  - Organization ID: $ORGANIZATION_ID"
echo "  - Android application ID: $ANDROID_APPLICATION_ID"
echo "  - iOS bundle ID: $IOS_BUNDLE_ID"



# 2. Update index.html meta tags (Domain)
INDEX_FILE="$PROJECT_ROOT/web_client/index.html"
if [ -f "$INDEX_FILE" ]; then
    echo "Updating $INDEX_FILE..."
    # Replace content="https://<anything>/" with content="https://$DOMAIN/" in meta tags
    sed_inplace "s|content=\"https://[^/]*|content=\"https://$DOMAIN|g" "$INDEX_FILE"
    # The web-client shell is also the server-rendered document seen by social
    # crawlers before a forced-occasion tenant hands off to Flutter. Keep its
    # title and descriptions tenant-owned instead of leaking the generic
    # vstupenky.online branding into every production application.
    python3 - "$INDEX_FILE" "$APP_NAME" "$APP_DESCRIPTION" "$DOMAIN" "$WEB_SUPPORTED_LANGUAGES" "${WEB_PAGE_TITLE:-$APP_NAME}" "${WEB_LEGACY_AUTO_LANGUAGE:-}" <<'PY'
from write_if_changed import write_text
import html
import re
import sys

path, app_name, app_description, domain, languages, page_title, legacy_auto_language = sys.argv[1:]
source = open(path, encoding="utf-8").read()
title = html.escape(page_title, quote=True)
site_name = html.escape(app_name, quote=True)
description = html.escape(app_description, quote=True)
origin = f"https://{domain}"
language = languages.split(',')[0].strip()
source = re.sub(r'(<html\s+lang=")[^"]*(")', lambda m: m.group(1) + language + m.group(2), source, count=1)
source = re.sub(r"<title>.*?</title>", f"<title>{title}</title>", source, count=1, flags=re.DOTALL)
legal = ('Legal information', 'Privacy', 'Terms') if language == 'en' else ('Právní informace', 'Soukromí', 'Podmínky')
source = re.sub(r'(<nav class="site-legal-links" aria-label=")[^"]*(")', lambda m: m[1] + legal[0] + m[2], source)
for href, label in zip(('privacy', 'terms'), legal[1:]):
    source = re.sub(r'(<a href="/' + href + r'/">)[^<]*(</a>)', lambda m: m[1] + label + m[2], source)

source, count = re.subn(
    r'(<section id="site-introduction"[^>]*>\s*<h1[^>]*>).*?(</h1>\s*<p[^>]*>).*?(</p>\s*</section>)',
    lambda m: m.group(1) + site_name + m.group(2) + description + m.group(3),
    source, count=1, flags=re.DOTALL,
)
if count != 1:
    raise SystemExit(f"missing site introduction in {path}")

def replace_meta(attribute, key, value):
    global source
    pattern = re.compile(
        rf'(<meta\s+[^>]*{attribute}=["\']{re.escape(key)}["\'][^>]*content=["\'])(.*?)(["\'][^>]*>)',
        re.IGNORECASE,
    )
    source, count = pattern.subn(lambda match: match.group(1) + value + match.group(3), source, count=1)
    if count != 1:
        raise SystemExit(f"missing {attribute}={key} metadata in {path}")

replace_meta("name", "festapp-supported-languages", html.escape(languages, quote=True))
replace_meta("name", "festapp-legacy-auto-language", html.escape(legacy_auto_language, quote=True))
replace_meta("name", "description", description)
for property_name, value in (
    ("og:url", origin + "/"),
    ("og:title", title),
    ("og:description", description),
    ("twitter:url", origin + "/"),
    ("twitter:title", title),
    ("twitter:description", description),
):
    replace_meta("property", property_name, value)

# This is the one WebSite name in the static JSON-LD template. URLs were
# already rewritten above by the canonical DOMAIN propagation.
source, count = re.subn(
    r'("@type"\s*:\s*"WebSite"\s*,\s*"name"\s*:\s*)"[^"]*"',
    lambda match: match.group(1) + __import__("json").dumps(app_name, ensure_ascii=False),
    source,
    count=1,
)
if count != 1:
    raise SystemExit(f"missing WebSite JSON-LD name in {path}")
source, count = re.subn(
    r'("url"\s*:\s*)"[^"]*"',
    lambda match: match.group(1) + __import__("json").dumps(origin + "/"),
    source,
    count=1,
)
if count != 1:
    raise SystemExit(f"missing WebSite JSON-LD URL in {path}")
source, count = re.subn(
    r'("target"\s*:\s*)"[^"]*"',
    lambda match: match.group(1) + __import__("json").dumps(origin + "/?q={search_term_string}"),
    source,
    count=1,
)
if '"SearchAction"' in source and count != 1:
    raise SystemExit(f"missing WebSite JSON-LD search target in {path}")
source, count = re.subn(
    r'(<link\s+[^>]*rel=["\']canonical["\'][^>]*href=["\'])[^"\']*(["\'][^>]*>)',
    lambda match: match.group(1) + origin + "/" + match.group(2),
    source,
    count=1,
    flags=re.IGNORECASE,
)
if count != 1:
    raise SystemExit(f"missing canonical link in {path}")
write_text(path, source, encoding="utf-8")
PY
    echo "✔ Updated meta tags"
else
    echo "Warning: $INDEX_FILE not found."
fi

# Static host fallback; the Cloudflare router supplies the live public catalog.
if [ -d "$PROJECT_ROOT/web_client/public" ]; then
    printf 'User-agent: *\nAllow: /\nSitemap: https://%s/sitemap.xml\n' "$DOMAIN" | write_stdin_if_changed "$PROJECT_ROOT/web_client/public/robots.txt"
    # A canonical overlay already owns the complete source sitemap.
    if [ "${2:-}" != --build ] || [ ! -f "$PROJECT_ROOT/web_client/public/sitemap.xml" ]; then
    python3 - "$PROJECT_ROOT/web_client/public/sitemap.xml" "$CONFIG_FILE" "$PROJECT_ROOT" <<'SITEMAP'
from write_if_changed import write_text
import html
import json
import pathlib
import subprocess
import sys
path, config, root = sys.argv[1:]
manifest = json.loads(subprocess.check_output(['node', str(pathlib.Path(root) / 'automation/release/organizers/context.mjs'), '--config', config], text=True))
write_text(pathlib.Path(path), '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
    + ''.join(f'  <url><loc>{html.escape(manifest["origin"] + route)}</loc></url>\n' for route in manifest['sitemapPaths'])
    + '</urlset>\n', encoding='utf-8')
SITEMAP
    fi
fi

# 2b. Update Flutter web template (web/index.html): <title> and the
#     iOS apple-mobile-web-app-title meta tag. Two app-title metas may exist;
#     only the second (override, self-closing /> variant) is rewritten so the
#     upstream Flutter default stays put.
FLUTTER_INDEX="$PROJECT_ROOT/web/index.html"
if [ -f "$FLUTTER_INDEX" ]; then
    if [ ! -z "$APP_NAME" ]; then
        echo "Updating $FLUTTER_INDEX title to '$APP_NAME'..."
        sed_inplace "s|<title>.*</title>|<title>$APP_NAME</title>|" "$FLUTTER_INDEX"
    fi
    if [ ! -z "$APP_TITLE_SHORT" ]; then
        # Match both `<meta ... content="X">` and `<meta ... content="X" />`.
        sed_inplace "s|<meta name=\"apple-mobile-web-app-title\" content=\"[^\"]*\"[[:space:]]*/\{0,1\}>|<meta name=\"apple-mobile-web-app-title\" content=\"$APP_TITLE_SHORT\">|g" "$FLUTTER_INDEX"
    fi
    python3 - "$FLUTTER_INDEX" "${ONESIGNAL_WEB_APP_ID:-}" \
        "${ONESIGNAL_SAFARI_WEB_ID:-}" "${PUSH_APP_GENERATION:-}" \
        "${FORCE_OCCASION_LINK:-}" <<'PY'
from write_if_changed import write_text
import re
import sys

path, app_id, safari_id, generation, occasion = sys.argv[1:]
source = open(path, encoding="utf-8").read()
source, count = re.subn(
    r'const oneSignalWebAppId = "[^"]*";',
    f'const oneSignalWebAppId = "{app_id}";',
    source,
    count=1,
)
if count != 1:
    raise SystemExit(f"missing OneSignal web app ID constant in {path}")
source = re.sub(r'safari_web_id: "[^"]*"', f'safari_web_id: "{safari_id}"', source)
source = re.sub(r"app_generation: '[^']*'", f"app_generation: '{generation}'", source)
source = re.sub(r"occasion: '[^']*'", f"occasion: '{occasion}'", source)
write_text(path, source, encoding="utf-8")
PY
    sed_inplace "s|<img class=\"initial-logo\" src=\"[^\"]*\"|<img class=\"initial-logo\" src=\"$WEB_LOADING_LOGO_ASSET\"|" "$FLUTTER_INDEX"
    if [ ! -z "$THEME_SEED_2" ]; then
        sed_inplace "s|--festapp-loading-accent: [^;]*;|--festapp-loading-accent: $THEME_SEED_2;|" "$FLUTTER_INDEX"
    fi
    python3 - "$FLUTTER_INDEX" "$PROJECT_ROOT/web_client/index.html" "$WEB_LOADING_STYLE" "$WEB_LOADING_BACKGROUND" "$PROJECT_ROOT/web/loading-animation.svg" <<'BRAND_LOADER'
from write_if_changed import write_text
import re, sys
from pathlib import Path
flutter, client, style, background, animation = sys.argv[1:]
import xml.etree.ElementTree as ET
box = ET.parse(animation).getroot().get("viewBox", "").split()
ratio = f"{box[2]}/{box[3]}" if len(box) == 4 else "auto"
for filename in [flutter, client]:
    p = Path(filename); text = p.read_text()
    text = re.sub(r'data-loading-style="[^"]*"', f'data-loading-style="{style}"', text)
    text = re.sub(r'(startup-spinner\[data-loading-style="brand-outline"\]\{[^}]*aspect-ratio:)[^;}]+', lambda m: m[1] + ratio, text)
    write_text(p, text)
p = Path(flutter); text = p.read_text()
text = re.sub(r'(<meta name="theme-color" content=")[^"]*', lambda m: m[1] + background, text)
text = re.sub(r'(html, body \{ background-color: )#[0-9a-fA-F]{6}', lambda m: m[1] + background, text)
text = re.sub(r'(background: )#[0-9a-fA-F]{6}(; /\* startup-surface \*/)', lambda m: m[1] + background + m[2], text)
write_text(p, text)
BRAND_LOADER
    echo "✔ Updated web/index.html"
else
    echo "Warning: $FLUTTER_INDEX not found."
fi

# 2c. Generate the public account-deletion page from tenant configuration.
# The anon key is intentionally a public client credential; privileged access
# remains enforced by the Edge Function and database authorization boundaries.
DELETE_ACCOUNT_TEMPLATE="$PROJECT_ROOT/automation/templates/web/delete-account/index.html"
DELETE_ACCOUNT_FILE="$PROJECT_ROOT/web/delete-account/index.html"
if [ ! -f "$DELETE_ACCOUNT_TEMPLATE" ]; then
    echo "Error: account deletion template not found at $DELETE_ACCOUNT_TEMPLATE"
    exit 1
fi
mkdir -p "$(dirname "$DELETE_ACCOUNT_FILE")"
DELETE_ACCOUNT_SUPABASE_URL="$SUPABASE_URL"
DELETE_ACCOUNT_ANON_KEY="$SUPABASE_ANON_KEY"
if [ "$BACKEND_ACTIVATION_PHASE" = canonical ]; then
    DELETE_ACCOUNT_SUPABASE_URL="$BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL"
    DELETE_ACCOUNT_ANON_KEY="$BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY"
fi
python3 - "$DELETE_ACCOUNT_TEMPLATE" "$DELETE_ACCOUNT_FILE" "$APP_NAME" \
    "$DELETE_ACCOUNT_SUPABASE_URL" "$DELETE_ACCOUNT_ANON_KEY" "$WEB_SUPPORTED_LANGUAGES" \
    "$SUPABASE_AUTH_STORAGE_KEY" <<'PY'
from write_if_changed import write_text
import html
import json
import sys

template_path, output_path, app_name, supabase_url, anon_key, languages, auth_storage_key = sys.argv[1:]
source = open(template_path, encoding="utf-8").read()
from pathlib import Path
locale = languages.split(',')[0]
# Other existing profiles retain the Czech copy until their own content exists.
copy_locale = 'en' if locale == 'en' else 'cs'
copy = json.loads(Path(template_path).with_name('copy.json').read_text())[copy_locale]
for key, text in copy.items():
    token = '__FESTAPP_COPY_' + key.upper()
    source = source.replace(token + '_HTML__', html.escape(text)).replace(token + '_JSON__', json.dumps(text, ensure_ascii=False))
source = source.replace('__FESTAPP_LOCALE__', locale).replace('__FESTAPP_LOCALE_JSON__', json.dumps(locale))
replacements = {
    "__FESTAPP_APP_NAME_HTML__": html.escape(app_name),
    "__FESTAPP_DELETE_ENDPOINT__": json.dumps(
        supabase_url.rstrip("/") + "/functions/v1/confirm-account-deletion"
    ),
    "__FESTAPP_ANON_KEY__": json.dumps(anon_key),
    "__FESTAPP_AUTH_STORAGE_KEY__": json.dumps(auth_storage_key),
}
for token, value in replacements.items():
    if token not in source:
        raise SystemExit(f"Error: missing account deletion template token: {token}")
    source = source.replace(token, value)
if "__FESTAPP_" in source:
    raise SystemExit("Error: unresolved account deletion template token")
write_text(output_path, source.rstrip() + "\n", encoding="utf-8")
PY
echo "✔ Generated account deletion page"

# 3. Update CNAME file (Domain)
# Generate the installable PWA identity from the same brand source.
for PWA_MANIFEST in "$PROJECT_ROOT/web/site.webmanifest" "$PROJECT_ROOT/web_client/public/site.webmanifest"; do
    if [ -f "$PWA_MANIFEST" ] && [ -n "$APP_NAME" ] && [ -n "$APP_DESCRIPTION" ]; then
        node -e 'const fs=require("fs");const p=process.argv[1];const m=JSON.parse(fs.readFileSync(p,"utf8"));const slug=process.argv[5].replace(/^\/+|\/+$/g,"");const start=slug&&process.argv[6]==="true"?"/"+slug+"/event":"/";m.name=process.argv[2];m.short_name=process.argv[3];m.description=process.argv[4];m.id="/";m.start_url=start;m.scope="/";require(process.env.FESTAPP_WRITE_HELPER).writeFileSync(p,JSON.stringify(m,null,2)+"\n")' "$PWA_MANIFEST" "$APP_NAME" "$APP_TITLE_SHORT" "$APP_DESCRIPTION" "$FORCE_OCCASION_LINK" "$IS_APP_SUPPORTED"
        echo "✔ Updated PWA manifest: $PWA_MANIFEST"
    fi
done

# 3. Update CNAME file (Domain)
CNAME_FILE="$PROJECT_ROOT/web_client/public/CNAME"
mkdir -p "$(dirname "$CNAME_FILE")"
echo "$DOMAIN" | write_stdin_if_changed "$CNAME_FILE"
echo "✔ Updated CNAME"


# 4. Update app_config.js (Entry Point)
APP_CONFIG="$PROJECT_ROOT/web_client/src/app_config.js"
if [ -f "$APP_CONFIG" ]; then
    echo "Updating $APP_CONFIG..."
    sed_inplace "s|static maxTicketsPerOrder = .*;|static maxTicketsPerOrder = $MAX_TICKETS_PER_ORDER;|g" "$APP_CONFIG"

    sed_inplace "s|static appName = '.*';|static appName = '$APP_NAME';|g" "$APP_CONFIG"
    sed_inplace "s|static appTitleShort = '.*';|static appTitleShort = '$APP_TITLE_SHORT';|g" "$APP_CONFIG"

    # Update Supabase URL
    if [ ! -z "$SUPABASE_URL" ]; then
        sed_inplace "s|static supabaseUrl = '.*';|static supabaseUrl = '$SUPABASE_URL';|g" "$APP_CONFIG"

        sed_inplace "s|auth: 'sb-[^']*-auth-token'|auth: '$SUPABASE_AUTH_STORAGE_KEY'|g" "$APP_CONFIG"

        AUTH_BRIDGE="$PROJECT_ROOT/web_client/public/auth_bridge.html"
        if [ -f "$AUTH_BRIDGE" ]; then
            sed_inplace "s|const SUPABASE_KEY = 'sb-[^']*-auth-token';|const SUPABASE_KEY = '$SUPABASE_AUTH_STORAGE_KEY';|g" "$AUTH_BRIDGE"
        fi
    fi
    
    # Update Anon Key
    if [ ! -z "$SUPABASE_ANON_KEY" ]; then
        sed_inplace "s|static anonKey = '.*';|static anonKey = '$SUPABASE_ANON_KEY';|g" "$APP_CONFIG"
    fi

    python3 - "$APP_CONFIG" "$BACKEND_ACTIVATION_TENANT_ID" \
        "$BACKEND_ACTIVATION_MANIFEST_URL" \
        "$BACKEND_ACTIVATION_CANONICAL_MANIFEST_SHA256" \
        "$BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL" \
        "$BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY" \
        "$BACKEND_ACTIVATION_CANONICAL_PROFILE_SHA256" <<'PY'
from write_if_changed import write_text
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
names = [
    "backendActivationTenantId", "backendActivationManifestUrl",
    "backendActivationCanonicalManifestSha256",
    "backendActivationCanonicalSupabaseUrl", "backendActivationCanonicalAnonKey",
    "backendActivationCanonicalProfileSha256",
]
source = path.read_text(encoding="utf-8")
for name, value in zip(names, sys.argv[2:]):
    source, count = re.subn(
        rf"static {name} = '[^']*';", f"static {name} = '{value}';", source, count=1
    )
    if count != 1:
        raise SystemExit(f"Could not update web {name}")
write_text(path, source, encoding="utf-8")
PY
    sed_inplace "s|static backendActivationCanonicalOrganizationId = .*;|static backendActivationCanonicalOrganizationId = ${BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID:-0};|g" "$APP_CONFIG"


    # Update Organization
    if [ ! -z "$ORGANIZATION_ID" ]; then
        sed_inplace "s|static organization = .*;|static organization = $ORGANIZATION_ID;|g" "$APP_CONFIG"
    fi
    
    sed_inplace "s|static webmailEnabled = .*;|static webmailEnabled = $WEBMAIL_ENABLED;|g" "$APP_CONFIG"
    sed_inplace "s|static webmailOrigin = .*;|static webmailOrigin = '$WEBMAIL_ORIGIN';|g" "$APP_CONFIG"

    # Update Flutter App URL
    if [ ! -z "${FLUTTER_APP_URL+x}" ]; then
         sed_inplace "s|static flutterAppUrl = '.*';|static flutterAppUrl = '$FLUTTER_APP_URL';|g" "$APP_CONFIG"
    fi

    # Update Is App Supported
    if [ ! -z "$IS_APP_SUPPORTED" ]; then
        sed_inplace "s|static isAppSupported = .*;|static isAppSupported = $IS_APP_SUPPORTED;|g" "$APP_CONFIG"
    fi

    # Update tenant-specific web behavior from the canonical configuration.
    python3 - "$APP_CONFIG" "$WEB_IS_ALL_UNIT" "$WEB_SUPPORTED_LANGUAGES" "${WEB_LEGACY_AUTO_LANGUAGE:-}" <<'PY'
from write_if_changed import write_text
import re
import sys

path, is_all_unit, supported_languages, legacy_auto_language = sys.argv[1:]
if is_all_unit not in {"true", "false"}:
    raise SystemExit("WEB_IS_ALL_UNIT must be true or false")
languages = supported_languages.split(",")
if not languages or any(not re.fullmatch(r"[a-z]{2}", language) for language in languages):
    raise SystemExit("WEB_SUPPORTED_LANGUAGES must be comma-separated ISO 639-1 codes")
source = open(path, encoding="utf-8").read()
source = re.sub(r"static isAllUnit = .*;", f"static isAllUnit = {is_all_unit};", source)
language_list = ", ".join(repr(language) for language in languages)
source = re.sub(r"static supportedLanguages = .*;", f"static supportedLanguages = [{language_list}];", source)
source = re.sub(r"static defaultLanguage = .*;", f"static defaultLanguage = {languages[0]!r};", source)
if legacy_auto_language and legacy_auto_language not in languages:
    raise SystemExit("WEB_LEGACY_AUTO_LANGUAGE must be a supported language")
legacy = repr(legacy_auto_language) if legacy_auto_language else "null"
source = re.sub(r"static legacyAutoLanguage = .*;", f"static legacyAutoLanguage = {legacy};", source)
write_text(path, source, encoding="utf-8")
PY

    # Update Web Link
    if [ ! -z "$WEB_LINK" ]; then
        sed_inplace "s|static webLink = \".*\";|static webLink = \"$WEB_LINK\";|g" "$APP_CONFIG"
    fi
    sed_inplace "s|static privacyUrl = \".*\";|static privacyUrl = \"$PRIVACY_URL\";|g" "$APP_CONFIG"
    sed_inplace "s|static privacyChoicesUrl = \".*\";|static privacyChoicesUrl = \"$PRIVACY_CHOICES_URL\";|g" "$APP_CONFIG"
    sed_inplace "s|static termsUrl = \".*\";|static termsUrl = \"$TERMS_URL\";|g" "$APP_CONFIG"
    sed_inplace "s|static supportUrl = \".*\";|static supportUrl = \"$SUPPORT_URL\";|g" "$APP_CONFIG"
    sed_inplace "s|static deleteAccountUrl = \".*\";|static deleteAccountUrl = \"$DELETE_ACCOUNT_URL\";|g" "$APP_CONFIG"
    sed_inplace "s|static imageApiUrl = '.*';|static imageApiUrl = '$IMAGE_API_URL';|g" "$APP_CONFIG"
    sed_inplace "s|static imageProjectId = '.*';|static imageProjectId = '$IMAGE_PROJECT_ID';|g" "$APP_CONFIG"

    # Update Force Occasion Link (empty value -> null)
    if [ -z "$FORCE_OCCASION_LINK" ]; then
        sed_inplace "s|static forceOccasionLink = .*;|static forceOccasionLink = null;|g" "$APP_CONFIG"
    else
        sed_inplace "s|static forceOccasionLink = .*;|static forceOccasionLink = \"$FORCE_OCCASION_LINK\";|g" "$APP_CONFIG"
    fi

    echo "✔ Updated app_config.js (tenant identity, behavior, and endpoints)"
else
    echo "Warning: $APP_CONFIG not found."
fi



# 5. Update lib/app_config.dart (Flutter App)
FLUTTER_CONFIG="$PROJECT_ROOT/lib/app_config.dart"
if [ -f "$FLUTTER_CONFIG" ]; then
    sed_inplace "s|static const int maxTicketsPerOrder = .*;|static const int maxTicketsPerOrder = $MAX_TICKETS_PER_ORDER;|g" "$FLUTTER_CONFIG"
fi
if [ -f "$FLUTTER_CONFIG" ]; then
    echo "Updating $FLUTTER_CONFIG..."

    # Update Supabase URL
    if [ ! -z "$SUPABASE_URL" ]; then
        sed_inplace "s|static const String supabaseUrl = '.*';|static const String supabaseUrl = '$SUPABASE_URL';|g" "$FLUTTER_CONFIG"
    fi

    # Update Anon Key. Keep this multiline-safe because dart format wraps the
    # long JWT after `=`; a line-based sed silently left the previous tenant's
    # key in production.
    if [ ! -z "$SUPABASE_ANON_KEY" ]; then
        python3 - "$FLUTTER_CONFIG" "$SUPABASE_ANON_KEY" <<'PY'
from write_if_changed import write_text
import pathlib
import re
import sys

path, anon_key = sys.argv[1:]
source = pathlib.Path(path).read_text(encoding="utf-8")
source, count = re.subn(
    r"static const String anonKey\s*=\s*'[^']*';",
    f"static const String anonKey = '{anon_key}';",
    source,
    count=1,
)
if count != 1:
    raise SystemExit("Could not update Flutter anonKey")
write_text(pathlib.Path(path), source, encoding="utf-8")
PY
    fi

    python3 - "$FLUTTER_CONFIG" "$SUPABASE_AUTH_STORAGE_KEY" \
        "$BACKEND_ACTIVATION_TENANT_ID" "$BACKEND_ACTIVATION_MANIFEST_URL" \
        "$BACKEND_ACTIVATION_CANONICAL_MANIFEST_SHA256" \
        "$BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL" \
        "$BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY" \
        "$BACKEND_ACTIVATION_CANONICAL_PROFILE_SHA256" <<'PY'
from write_if_changed import write_text
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
names = [
    "supabaseAuthStorageKey", "backendActivationTenantId",
    "backendActivationManifestUrl", "backendActivationCanonicalManifestSha256",
    "backendActivationCanonicalSupabaseUrl", "backendActivationCanonicalAnonKey",
    "backendActivationCanonicalProfileSha256",
]
source = path.read_text(encoding="utf-8")
for name, value in zip(names, sys.argv[2:]):
    source, count = re.subn(
        rf"static const String {name}\s*=\s*'[^']*';",
        f"static const String {name} = '{value}';", source, count=1,
    )
    if count != 1:
        raise SystemExit(f"Could not update Flutter {name}")
write_text(path, source, encoding="utf-8")
PY
    sed_inplace "s|static const int backendActivationCanonicalOrganizationId = .*;|static const int backendActivationCanonicalOrganizationId = ${BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID:-0};|g" "$FLUTTER_CONFIG"

    sed_inplace "s|static const String informationSectionLabel = '.*';|static const String informationSectionLabel = '$INFORMATION_SECTION_LABEL';|g" "$FLUTTER_CONFIG"

    # Update App Name (used as the app title / OccasionHomePage.homePageTitle)
    if [ ! -z "$APP_NAME" ]; then
        sed_inplace "s|static const String appName = '.*';|static const String appName = '$APP_NAME';|g" "$FLUTTER_CONFIG"
    fi

    sed_inplace "s|static const String oneSignalAppId = '.*';|static const String oneSignalAppId = '${ONESIGNAL_NATIVE_APP_ID:-}';|g" "$FLUTTER_CONFIG"
    sed_inplace "s|static const String oneSignalWebAppId = '.*';|static const String oneSignalWebAppId = '${ONESIGNAL_WEB_APP_ID:-}';|g" "$FLUTTER_CONFIG"
    sed_inplace "s|static const String pushAppGeneration = '.*';|static const String pushAppGeneration = '${PUSH_APP_GENERATION:-}';|g" "$FLUTTER_CONFIG"
    sed_inplace "s|static const String logoAsset = '.*';|static const String logoAsset = '$LOGO_ASSET';|g" "$FLUTTER_CONFIG"
    sed_inplace "s|static const String darkLogoAsset = '.*';|static const String darkLogoAsset = '$DARK_LOGO_ASSET';|g" "$FLUTTER_CONFIG"
    sed_inplace "s|static const String programLogoAsset = '.*';|static const String programLogoAsset = '$PROGRAM_LOGO_ASSET';|g" "$FLUTTER_CONFIG"

    sed_inplace "s|static const String loadingStyle = '.*';|static const String loadingStyle = '$WEB_LOADING_STYLE';|g" "$FLUTTER_CONFIG"

    # Update Organization
    if [ ! -z "$ORGANIZATION_ID" ]; then
        sed_inplace "s|static int organization = .*;|static int organization = $ORGANIZATION_ID;|g" "$FLUTTER_CONFIG"
    fi

    # Update Is App Supported
    if [ ! -z "$IS_APP_SUPPORTED" ]; then
        sed_inplace "s|static const bool isAppSupported = .*;|static const bool isAppSupported = bool.fromEnvironment('FESTAPP_APP_SUPPORTED', defaultValue: $IS_APP_SUPPORTED);|g" "$FLUTTER_CONFIG"
    fi

    sed_inplace "s|static const bool webmailEnabled = .*;|static const bool webmailEnabled = $WEBMAIL_ENABLED;|g" "$FLUTTER_CONFIG"
    sed_inplace "s|static const String webmailOrigin = .*;|static const String webmailOrigin = '$WEBMAIL_ORIGIN';|g" "$FLUTTER_CONFIG"

    # Keep Flutter's unit-level startup mode on the same canonical tenant flag
    # as the web client. Missing this propagation makes an all-unit deployment
    # query an occasion from the bare host and render a blank application.
    sed_inplace "s|static const bool isAllUnit = .*;|static const bool isAllUnit = $WEB_IS_ALL_UNIT;|g" "$FLUTTER_CONFIG"

    # Update Web Link
    if [ ! -z "$WEB_LINK" ]; then
        PLATFORM_UPDATES_ENABLED=$(node "$PROJECT_ROOT/automation/release/organizers/context.mjs" --config "$CONFIG_FILE" | node -e 'let s="";process.stdin.on("data",d=>s+=d);process.stdin.on("end",()=>process.stdout.write(String((JSON.parse(s).feeds??[]).includes("/platform-updates.json"))))')
        sed_inplace "s|static const bool platformUpdatesEnabled = .*;|static const bool platformUpdatesEnabled = $PLATFORM_UPDATES_ENABLED;|g" "$FLUTTER_CONFIG"
        sed_inplace "s|static const String configuredWebLink = \".*\";|static const String configuredWebLink = \"$WEB_LINK\";|g" "$FLUTTER_CONFIG"
    fi
    python3 - "$FLUTTER_CONFIG" "$PRIVACY_URL" "$PRIVACY_CHOICES_URL" \
        "$TERMS_URL" "$SUPPORT_URL" "$DELETE_ACCOUNT_URL" <<'PY'
from write_if_changed import write_text
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
values = dict(zip(
    ["privacyUrl", "privacyChoicesUrl", "termsUrl", "supportUrl", "deleteAccountUrl"],
    sys.argv[2:],
))
source = path.read_text(encoding="utf-8")
for name, value in values.items():
    source, count = re.subn(
        rf"static const String {name}\s*=\s*\"[^\"]*\";",
        f'static const String {name} = "{value}";',
        source,
        count=1,
    )
    if count != 1:
        raise SystemExit(f"Could not update Flutter {name}")
write_text(path, source, encoding="utf-8")
PY

    sed_inplace "s|static const String syncHeadOrigin = \".*\";|static const String syncHeadOrigin = \"${SYNC_HEAD_ORIGIN:-}\";|g" "$FLUTTER_CONFIG"
    sed_inplace "s|static const String syncAssetOrigin = \".*\";|static const String syncAssetOrigin = \"${SYNC_ASSET_ORIGIN:-}\";|g" "$FLUTTER_CONFIG"
    sed_inplace "s|static const String clientSyncTenantId = '.*';|static const String clientSyncTenantId = '$CLIENT_SYNC_TENANT_ID';|g" "$FLUTTER_CONFIG"
    sed_inplace "s|static const String imageApiUrl = '.*';|static const String imageApiUrl = '$IMAGE_API_URL';|g" "$FLUTTER_CONFIG"
    sed_inplace "s|static const String imageProjectId = '.*';|static const String imageProjectId = '$IMAGE_PROJECT_ID';|g" "$FLUTTER_CONFIG"

    # Update Force Occasion Link (empty value -> null)
    if [ -z "$FORCE_OCCASION_LINK" ]; then
        sed_inplace "s|static const String? forceOccasionLink = .*;|static const String? forceOccasionLink = null;|g" "$FLUTTER_CONFIG"
    else
        sed_inplace "s|static const String? forceOccasionLink = .*;|static const String? forceOccasionLink = \"$FORCE_OCCASION_LINK\";|g" "$FLUTTER_CONFIG"
    fi

    echo "✔ Updated lib/app_config.dart"
else
    echo "Warning: $FLUTTER_CONFIG not found."
fi

# 5a. Generate native tenant identity from project.conf. Source paths are
# deliberately stable; Java/Kotlin packages do not need to mirror directories.
ANDROID_GRADLE="$PROJECT_ROOT/android/app/build.gradle"
ANDROID_MANIFEST="$PROJECT_ROOT/android/app/src/main/AndroidManifest.xml"
IOS_PROJECT_FILE="$PROJECT_ROOT/ios/Runner.xcodeproj/project.pbxproj"
python3 - "$ANDROID_GRADLE" "$ANDROID_MANIFEST" "$PROJECT_ROOT/android/app/src/main/kotlin" \
    "$IOS_PROJECT_FILE" "$ANDROID_APPLICATION_ID" "$IOS_BUNDLE_ID" \
    "$IOS_DEVELOPMENT_TEAM" "${IOS_PROVISIONING_PROFILE:-}" \
    "${IOS_ONESIGNAL_PROVISIONING_PROFILE:-}" "$APP_NAME" "${ANDROID_APP_LABEL:-$APP_NAME}" <<'PY'
from write_if_changed import write_text
from xml.sax.saxutils import escape
import pathlib
import re
import sys

(gradle_path, manifest_path, kotlin_root, pbx_path, android_id, ios_id,
 team_id, app_profile, extension_profile, app_name, android_label) = sys.argv[1:]

gradle = pathlib.Path(gradle_path)
if gradle.exists():
    source = gradle.read_text(encoding="utf-8")
    source = re.sub(r'namespace = "[^"]+"', f'namespace = "{android_id}"', source)
    source = re.sub(r'applicationId = "[^"]+"', f'applicationId = "{android_id}"', source)
    write_text(gradle, source, encoding="utf-8")

manifest = pathlib.Path(manifest_path)
if manifest.exists():
    source = manifest.read_text(encoding="utf-8")
    label = escape(android_label, {'"': "&quot;"})
    source = re.sub(r'android:label="[^"]*"', lambda _: f'android:label="{label}"', source, count=1)
    # Android also uses the application icon in system notification previews.
    icon = 'ic_launcher_absolventskyvelehrad' if android_id == 'fstapp.AV25' else 'ic_launcher'
    source = re.sub(r'android:icon="[^"]*"', f'android:icon="@mipmap/{icon}"', source, count=1)
    write_text(manifest, source, encoding="utf-8")

for activity in pathlib.Path(kotlin_root).glob("**/MainActivity.kt"):
    source = activity.read_text(encoding="utf-8")
    source = re.sub(r'^package\s+\S+', f'package {android_id}', source, count=1, flags=re.M)
    write_text(activity, source, encoding="utf-8")

pbx = pathlib.Path(pbx_path)
if pbx.exists():
    source = pbx.read_text(encoding="utf-8")
    source = re.sub(r'DEVELOPMENT_TEAM = [^;]+;', f'DEVELOPMENT_TEAM = {team_id};', source)
    source = re.sub(r'INFOPLIST_KEY_CFBundleDisplayName = (?:"[^"]*"|[^;]+);',
                    f'INFOPLIST_KEY_CFBundleDisplayName = "{app_name}";', source)

    def identity(match):
        value = match.group(1)
        if value.endswith('.RunnerTests'):
            return match.group(0)
        if value.endswith('.OneSignalNotificationServiceExtension'):
            return f'PRODUCT_BUNDLE_IDENTIFIER = {ios_id}.OneSignalNotificationServiceExtension;'
        return f'PRODUCT_BUNDLE_IDENTIFIER = {ios_id};'

    source = re.sub(r'PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);', identity, source)

    def signing(block_match):
        block = block_match.group(0)
        is_extension = f'{ios_id}.OneSignalNotificationServiceExtension;' in block
        is_app = f'PRODUCT_BUNDLE_IDENTIFIER = {ios_id};' in block
        if not (is_extension or is_app):
            return block
        profile = extension_profile if is_extension else app_profile
        block = re.sub(r'^\s*PROVISIONING_PROFILE_SPECIFIER = .*\n', '', block, flags=re.M)
        if profile:
            block = re.sub(r'CODE_SIGN_STYLE = \w+;', 'CODE_SIGN_STYLE = Manual;', block)
            line = f'\n\t\t\t\tPROVISIONING_PROFILE_SPECIFIER = "{profile}";'
            block = re.sub(r'(PRODUCT_BUNDLE_IDENTIFIER = [^;]+;)', r'\1' + line, block, count=1)
        else:
            block = re.sub(r'CODE_SIGN_STYLE = Manual;', 'CODE_SIGN_STYLE = Automatic;', block)
            block = re.sub(r'^\s*"CODE_SIGN_IDENTITY\[sdk=iphoneos\*\]" = .*\n', '', block, flags=re.M)
        return block

    source = re.sub(r'buildSettings = \{[\s\S]*?\n\s*\};', signing, source)
    write_text(pbx, source, encoding="utf-8")
PY

# Public associated-domain and OneSignal app-group files are generated too.
python3 - "$PROJECT_ROOT" "$IOS_DEVELOPMENT_TEAM" "$IOS_BUNDLE_ID" \
    "$IOS_ONESIGNAL_APP_GROUP" "$IOS_ASSOCIATED_DOMAIN" "${IOS_PASSKEY_RP_ID:-}" <<'PY'
from write_if_changed import write_text
import json
import pathlib
import plistlib
import re
import sys

root, team, bundle, app_group, associated_domain, passkey_rp = sys.argv[1:]
root = pathlib.Path(root)
for relative in ('web/apple-app-site-association', 'web/.well-known/apple-app-site-association'):
    path = root / relative
    if not path.exists():
        continue
    data = json.loads(path.read_text(encoding='utf-8'))
    def replace_identifiers(value, key=None):
        if isinstance(value, dict):
            return {child_key: replace_identifiers(item, child_key) for child_key, item in value.items()}
        if isinstance(value, list):
            if key in {'appIDs', 'apps'}:
                return [f'{team}.{bundle}']
            return [replace_identifiers(item) for item in value]
        if isinstance(value, str) and key == 'appID':
            return f'{team}.{bundle}'
        return value
    data = replace_identifiers(data)
    write_text(path, json.dumps(data, indent=2) + '\n', encoding='utf-8')

for relative in (
    'ios/Runner/Info.plist',
    'ios/Runner/Runner.entitlements',
    'ios/OneSignalNotificationServiceExtension/Info.plist',
    'ios/OneSignalNotificationServiceExtension/OneSignalNotificationServiceExtensionRelease.entitlements',
):
    path = root / relative
    if not path.exists():
        continue
    with path.open('rb') as source:
        data = plistlib.load(source)
    if 'OneSignal_app_groups_key' in data:
        data['OneSignal_app_groups_key'] = app_group
    if 'com.apple.security.application-groups' in data:
        data['com.apple.security.application-groups'] = [app_group]
    if 'com.apple.developer.associated-domains' in data:
        data['com.apple.developer.associated-domains'] = [f'applinks:{associated_domain}']
        if passkey_rp:
            if not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+', passkey_rp):
                raise SystemExit('Invalid iOS passkey relying-party domain')
            data['com.apple.developer.associated-domains'].append(f'webcredentials:{passkey_rp}')
    with path.open('wb') as destination:
        plistlib.dump(data, destination, sort_keys=False)
PY

# Public certificate fingerprints are optional; an empty list disables Android verification.
python3 "$PROJECT_ROOT/automation/google-auth-links.py" "$PROJECT_ROOT" "$WEB_LINK" \
    "$ANDROID_APPLICATION_ID" "${ANDROID_APP_LINK_SHA256_FINGERPRINTS:-}" "${ANDROID_PASSKEY_RP_ID:-}" "${PASSKEY_RELATED_ORIGINS:-}"

# 5b. Update lib/theme_config.dart (Flutter Theme — seed colors live here, not in app_config.dart).
# Generate visible/internal iOS names while preserving the bundle ID.
IOS_INFO_PLIST="$PROJECT_ROOT/ios/Runner/Info.plist"
if [ -f "$IOS_INFO_PLIST" ] && [ -n "$APP_NAME" ] && [ -n "$IOS_BUNDLE_NAME" ]; then
    python3 - "$IOS_INFO_PLIST" "$APP_NAME" "$IOS_BUNDLE_NAME" <<'PY'
import plistlib
import sys

path, display_name, bundle_name = sys.argv[1:]
with open(path, "rb") as source:
    plist = plistlib.load(source)
plist["CFBundleDisplayName"] = display_name
plist["CFBundleName"] = bundle_name
with open(path, "wb") as destination:
    plistlib.dump(plist, destination, sort_keys=False)
PY
    echo "✔ Updated iOS display and bundle names"
fi

# 5b. Update lib/theme_config.dart (Flutter Theme — seed colors live here, not in app_config.dart).
FLUTTER_THEME="$PROJECT_ROOT/lib/theme_config.dart"
if [ -f "$FLUTTER_THEME" ]; then
    echo "Updating $FLUTTER_THEME..."
    # Convert #RRGGBB to 0xFFRRGGBB
    if [ ! -z "$THEME_SEED_1" ]; then
        VAL="0xFF${THEME_SEED_1:1}"
        sed_inplace "s|static Color seed1 = const Color(.*);|static Color seed1 = const Color($VAL);|g" "$FLUTTER_THEME"
    fi
    if [ ! -z "$THEME_SEED_2" ]; then
        VAL="0xFF${THEME_SEED_2:1}"
        sed_inplace "s|static Color seed2 = const Color(.*);|static Color seed2 = const Color($VAL);|g" "$FLUTTER_THEME"
    fi
    if [ ! -z "$THEME_SEED_3" ]; then
        VAL="0xFF${THEME_SEED_3:1}"
        sed_inplace "s|static Color seed3 = const Color(.*);|static Color seed3 = const Color($VAL);|g" "$FLUTTER_THEME"
    fi
    if [ ! -z "$THEME_SEED_4" ]; then
        VAL="0xFF${THEME_SEED_4:1}"
        sed_inplace "s|static Color seed4 = const Color(.*);|static Color seed4 = const Color($VAL);|g" "$FLUTTER_THEME"
    fi
    FLUTTER_LIGHT_BACKGROUND="${THEME_LIGHT_BACKGROUND:-#e3e2d3}"
    sed_inplace "s|static Color lllBackground = Color(.*);|static Color lllBackground = Color(0xFF${FLUTTER_LIGHT_BACKGROUND:1});|" "$FLUTTER_THEME"
    echo "✔ Updated lib/theme_config.dart colors"
else
    echo "Warning: $FLUTTER_THEME not found."
fi

# 6. Update web_client/src/theme_config.css (Web Client Theme)
WEB_THEME="$PROJECT_ROOT/web_client/src/theme_config.css"
if [ -f "$WEB_THEME" ]; then
    echo "Updating $WEB_THEME..."

    if [ ! -z "$THEME_SEED_1" ]; then
        sed_inplace "s|--seed-1: .*;|--seed-1: $THEME_SEED_1;|g" "$WEB_THEME"
    fi
    if [ ! -z "$THEME_SEED_2" ]; then
        sed_inplace "s|--seed-2: .*;|--seed-2: $THEME_SEED_2;|g" "$WEB_THEME"
    fi
    if [ ! -z "$THEME_SEED_3" ]; then
        sed_inplace "s|--seed-3: .*;|--seed-3: $THEME_SEED_3;|g" "$WEB_THEME"
    fi

    WEB_LIGHT_BACKGROUND="${THEME_LIGHT_BACKGROUND:-#ebf1f6}"
    sed_inplace "s|--light-background-color: [^;]*;|--light-background-color: $WEB_LIGHT_BACKGROUND;|" "$WEB_THEME"

    if [ ! -z "$FORM_FONT_SCALE" ]; then
        sed_inplace "s|--font-scale: .*;|--font-scale: $FORM_FONT_SCALE;|g" "$WEB_THEME"
    fi

    echo "✔ Updated web_client/src/theme_config.css"
else
    echo "Warning: $WEB_THEME not found."
fi

# Legal and support pages are deterministic generated leaves. Their URLs and
# tenant identity come from the same project.conf used for the application.
node "$LEGAL_RENDERER" --config "$CONFIG_FILE"
if [ "${2:-}" = --build ]; then
    # Build documents once, after compilation, using the final Vite runtime.
    node "$PROJECT_ROOT/automation/release/render_organizer_page.mjs" --config "$CONFIG_FILE" --catalog-only
else
    node "$PROJECT_ROOT/automation/release/render_organizer_page.mjs" --config "$CONFIG_FILE"
    node "$PROJECT_ROOT/automation/release/render_help_pages.mjs" --config "$CONFIG_FILE"
fi

echo "Project configuration applied successfully."

# 7. Font Configuration (Handled by configure_fonts.js)
# We invoke the helper script to handle dynamic file detection and rewrites
NODE_SCRIPT="$PROJECT_ROOT/automation/configure_fonts.js"

if [ -f "$NODE_SCRIPT" ]; then
    echo "Running Dynamic Font Configuration..."
    node "$NODE_SCRIPT" "$PROJECT_ROOT" "$FONT_FAMILY_BASE" "${FONT_FILES:-}"
else
    echo "Error: Font configuration script not found: $NODE_SCRIPT"
    exit 1
fi

# 8. Version Configuration (Handled by configure_version.js)
VERSION_SCRIPT="$PROJECT_ROOT/automation/configure_version.js"
if [ -f "$VERSION_SCRIPT" ] && [ -n "$VERSION" ]; then
    echo "Running Version Configuration ($VERSION)..."
    node "$VERSION_SCRIPT" "$VERSION"
else
    echo "Skipping Version Configuration (Script missing or VERSION not set)"
fi

# Security headers are generated from the main-owned policy, never tenant copies.
node "$PROJECT_ROOT/automation/lib/csp_policy.mjs" --sync-headers

python3 - "$PROJECT_ROOT" "$WEB_ORGANIZER_LANDING_ENABLED" <<'LANDING_CONFIG'
from write_if_changed import write_text
from pathlib import Path
import re,sys
root, enabled = Path(sys.argv[1]), sys.argv[2]
for file, declaration in [('web_client/src/app_config.js', 'static organizerLandingEnabled = '), ('lib/app_config.dart', 'static const bool organizerLandingEnabled = ')]:
    p = root / file
    text = p.read_text()
    pattern = r'  static (?:const bool )?organizerLandingEnabled = (?:true|false);\n'
    text = re.sub(pattern, '', text)
    marker = 'class AppConfig {'
    if marker not in text: raise SystemExit('Missing AppConfig class')
    write_text(p, text.replace(marker, marker + '\n  ' + declaration + enabled + ';', 1))
LANDING_CONFIG

organizer_help_language="$(node "$PROJECT_ROOT/automation/release/render_help_pages.mjs" --config "$CONFIG_FILE" --published-language)"
python3 - "$PROJECT_ROOT/lib/app_config.dart" "$WEB_SUPPORTED_LANGUAGES" "$WEB_ORGANIZER_LANDING_ENABLED" "$organizer_help_language" "${WEB_LEGACY_AUTO_LANGUAGE:-}" <<'FLUTTER_LANGUAGES'
from write_if_changed import write_text
from pathlib import Path
import re,sys
p=Path(sys.argv[1])
names={'cs':'Čeština','en':'English','es':'Español','de':'Deutsch','pl':'Polski','sk':'Slovenčina','uk':'Українська'}
languages=sys.argv[2].split(',')
if not languages or any(code not in names for code in languages): raise SystemExit('Unsupported Flutter language')
entries='\n'.join('        LanguageModel(const Locale("'+code+'"), "'+names[code]+'"),' for code in languages)
source,count=re.subn(r'static List<LanguageModel> availableLanguages\(\) => \[[\s\S]*?\];', 'static List<LanguageModel> availableLanguages() => [\n'+entries+'\n      ];',p.read_text())
if count != 1: raise SystemExit('Missing Flutter language adapter')
help_language = sys.argv[4]
legacy = f'"{sys.argv[5]}"' if sys.argv[5] else 'null'
source = re.sub(r'static const String\? legacyAutoLanguage = .*;', f'static const String? legacyAutoLanguage = {legacy};', source)
source = re.sub(r'^  static const String\?? organizerHelpLanguage = .*;\n', '', source, flags=re.M)
literal = f'"{help_language}"'
marker = '  static const bool organizerLandingEnabled = ' + sys.argv[3] + ';'
source = source.replace(marker, marker + f'\n  static const String organizerHelpLanguage = {literal};', 1)
write_text(p, source)
FLUTTER_LANGUAGES
