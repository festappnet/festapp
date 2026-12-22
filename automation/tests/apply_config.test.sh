#!/bin/bash
# ==============================================================================
# apply_config.sh smoke test
#
# Strategy: copy the real templates that apply_config.sh modifies into a temp
# tree, then run apply_config.sh against the fixture project.conf and assert
# the expected substitutions landed.
#
# Goal: catch regressions in the sed patterns and the portable sed wrapper,
# without spinning up Flutter or npm.
#
# Usage:
#   ./automation/tests/apply_config.test.sh
# Exits non-zero on the first failure.
# ==============================================================================
set -e

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
FIXTURE_CONF="$SCRIPT_DIR/fixtures/project.conf"

if [ ! -f "$FIXTURE_CONF" ]; then
    echo "Fixture missing: $FIXTURE_CONF"
    exit 1
fi

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

echo "Temp project root: $TMP_ROOT"

# 1. Stage the files apply_config.sh writes to. Use the real ones in the repo
#    as the starting state — that way we test against actual templates.
mkdir -p "$TMP_ROOT/automation" \
         "$TMP_ROOT/automation/hetzner-supabase/merge" \
         "$TMP_ROOT/automation/lib" \
         "$TMP_ROOT/automation/release" \
         "$TMP_ROOT/.fvm" \
         "$TMP_ROOT/.vscode" \
         "$TMP_ROOT/automation/release/legal" \
         "$TMP_ROOT/automation/templates/web/delete-account" \
         "$TMP_ROOT/android/app/src/main/kotlin/fstapp/example" \
         "$TMP_ROOT/android/app/src/main" \
         "$TMP_ROOT/ios/Runner.xcodeproj" \
         "$TMP_ROOT/ios/Runner" \
         "$TMP_ROOT/ios/OneSignalNotificationServiceExtension" \
         "$TMP_ROOT/web/.well-known" \
         "$TMP_ROOT/web/delete-account" \
         "$TMP_ROOT/web" \
         "$TMP_ROOT/web_client/src" \
         "$TMP_ROOT/web_client/public" \
         "$TMP_ROOT/lib" \
         "$TMP_ROOT/assets/icons"

cp "$PROJECT_ROOT/automation/apply_config.sh" "$PROJECT_ROOT/automation/flutter_version.mjs" "$TMP_ROOT/automation/"
cp "$PROJECT_ROOT/automation/release/project_version.mjs" "$PROJECT_ROOT/automation/release/software-version.conf" "$TMP_ROOT/automation/release/"
cp "$PROJECT_ROOT/automation/configure_brand_assets.py" "$TMP_ROOT/automation/configure_brand_assets.py"
mkdir -p "$TMP_ROOT/assets/brand"
cp -R "$PROJECT_ROOT/assets/brand/vstupenky-online" "$TMP_ROOT/assets/brand/"
cp "$PROJECT_ROOT/automation/google-auth-links.py" "$TMP_ROOT/automation/google-auth-links.py"
cp "$PROJECT_ROOT/automation/configure_fonts.js" "$TMP_ROOT/automation/configure_fonts.js"
mkdir -p "$TMP_ROOT/automation/fonts"
# Font configuration inspects filenames; this fixture does not render glyphs.
touch "$TMP_ROOT/automation/fonts/Futura-Regular.ttf"
cp "$PROJECT_ROOT/automation/hetzner-supabase/merge/source-registry.json" \
   "$TMP_ROOT/automation/hetzner-supabase/merge/source-registry.json"
cp "$PROJECT_ROOT/automation/lib/write_if_changed.cjs" "$TMP_ROOT/automation/lib/write_if_changed.cjs"
cp "$PROJECT_ROOT/automation/lib/write_if_changed.py" "$TMP_ROOT/automation/lib/write_if_changed.py"
cp "$PROJECT_ROOT/automation/lib/font_cap_height.cjs" "$TMP_ROOT/automation/lib/font_cap_height.cjs"
cp "$PROJECT_ROOT/automation/lib/csp_policy.mjs" "$TMP_ROOT/automation/lib/csp_policy.mjs"
cp "$PROJECT_ROOT/automation/lib/web_headers.template" "$TMP_ROOT/automation/lib/web_headers.template"
cp "$PROJECT_ROOT/automation/lib/supabase_client_config.mjs" "$TMP_ROOT/automation/lib/supabase_client_config.mjs"
cp "$PROJECT_ROOT/automation/lib/backend_activation_manifest.mjs" "$TMP_ROOT/automation/lib/backend_activation_manifest.mjs"
cp "$PROJECT_ROOT/automation/release/generate_backend_activation_manifest.mjs" "$TMP_ROOT/automation/release/generate_backend_activation_manifest.mjs"
cp "$PROJECT_ROOT/automation/release/generate_backend_profile_fingerprint.mjs" "$TMP_ROOT/automation/release/generate_backend_profile_fingerprint.mjs"
cp "$PROJECT_ROOT/automation/release/render_legal_pages.mjs" "$TMP_ROOT/automation/release/render_legal_pages.mjs"
cp "$PROJECT_ROOT/automation/release/render_organizer_page.mjs" "$TMP_ROOT/automation/release/render_organizer_page.mjs"
cp "$PROJECT_ROOT/automation/release/render_help_pages.mjs" "$TMP_ROOT/automation/release/render_help_pages.mjs"
mkdir -p "$TMP_ROOT/automation/release/help" "$TMP_ROOT/web_client/src/services"
cp "$PROJECT_ROOT/automation/release/help/mcp_reference.mjs" "$TMP_ROOT/automation/release/help/mcp_reference.mjs"
cp "$PROJECT_ROOT/automation/release/help/search_index.mjs" "$TMP_ROOT/automation/release/help/search_index.mjs"
cp "$PROJECT_ROOT/web_client/src/services/help_action_routes.js" "$TMP_ROOT/web_client/src/services/help_action_routes.js"
cp -R "$PROJECT_ROOT/automation/release/organizers" "$TMP_ROOT/automation/release/organizers"
mkdir -p "$TMP_ROOT/automation/release/platform_updates" "$TMP_ROOT/content"
cp "$PROJECT_ROOT/automation/release/platform_updates/"*.mjs "$TMP_ROOT/automation/release/platform_updates/"
cp -R "$PROJECT_ROOT/content/platform-updates" "$TMP_ROOT/content/platform-updates"
cp "$PROJECT_ROOT"/automation/release/legal/*.md "$TMP_ROOT/automation/release/legal/"
cp "$PROJECT_ROOT/automation/templates/web/delete-account/index.html" "$TMP_ROOT/automation/templates/web/delete-account/index.html"
cp "$PROJECT_ROOT/automation/templates/web/delete-account/copy.json" "$TMP_ROOT/automation/templates/web/delete-account/copy.json"
cp "$FIXTURE_CONF" "$TMP_ROOT/automation/project.conf"
cp "$PROJECT_ROOT/.vscode/settings.json" "$TMP_ROOT/.vscode/settings.json"

# Snapshot real templates the script edits.
cp "$PROJECT_ROOT/web/index.html"            "$TMP_ROOT/web/index.html"
cp "$PROJECT_ROOT/web/site.webmanifest"      "$TMP_ROOT/web/site.webmanifest"
cp "$PROJECT_ROOT/web_client/index.html"     "$TMP_ROOT/web_client/index.html"
cp "$PROJECT_ROOT/web_client/public/site.webmanifest" "$TMP_ROOT/web_client/public/site.webmanifest"
cp "$PROJECT_ROOT/web_client/src/app_config.js" "$TMP_ROOT/web_client/src/app_config.js"
cp "$PROJECT_ROOT/web_client/public/auth_bridge.html" "$TMP_ROOT/web_client/public/auth_bridge.html"
cp "$PROJECT_ROOT/lib/app_config.dart"       "$TMP_ROOT/lib/app_config.dart"
cp "$PROJECT_ROOT/lib/theme_config.dart"     "$TMP_ROOT/lib/theme_config.dart"
cp "$PROJECT_ROOT/android/app/build.gradle" "$TMP_ROOT/android/app/build.gradle"
cp "$PROJECT_ROOT/android/app/src/main/AndroidManifest.xml" "$TMP_ROOT/android/app/src/main/AndroidManifest.xml"
cp "$PROJECT_ROOT/android/app/src/main/kotlin/fstapp/MainActivity.kt" "$TMP_ROOT/android/app/src/main/kotlin/fstapp/example/MainActivity.kt"
cp "$PROJECT_ROOT/ios/Runner.xcodeproj/project.pbxproj" "$TMP_ROOT/ios/Runner.xcodeproj/project.pbxproj"
cp "$PROJECT_ROOT/ios/Runner/Info.plist" "$TMP_ROOT/ios/Runner/Info.plist"
cp "$PROJECT_ROOT/ios/Runner/Runner.entitlements" "$TMP_ROOT/ios/Runner/Runner.entitlements"
cp "$PROJECT_ROOT/ios/OneSignalNotificationServiceExtension/Info.plist" "$TMP_ROOT/ios/OneSignalNotificationServiceExtension/Info.plist"
cp "$PROJECT_ROOT/ios/OneSignalNotificationServiceExtension/OneSignalNotificationServiceExtensionRelease.entitlements" "$TMP_ROOT/ios/OneSignalNotificationServiceExtension/OneSignalNotificationServiceExtensionRelease.entitlements"
cp "$PROJECT_ROOT/web/apple-app-site-association" "$TMP_ROOT/web/apple-app-site-association"
cp "$PROJECT_ROOT/web/.well-known/apple-app-site-association" "$TMP_ROOT/web/.well-known/apple-app-site-association"
# The fixture validates configured paths, not tenant artwork bytes. Create its
# own assets so this shared test runs from every production overlay even when
# that tenant intentionally replaces the generic main logos.
touch "$TMP_ROOT/assets/icons/fstapplogo.svg" \
      "$TMP_ROOT/assets/icons/fstapplogo.dark.svg" \
      "$TMP_ROOT/web/android-chrome-192x192.png"
printf '<svg xmlns="http://www.w3.org/2000/svg"><text>Configured loading brand</text></svg>\n' > "$TMP_ROOT/assets/icons/fstapplogo.dark.svg"
cp "$TMP_ROOT/assets/icons/fstapplogo.dark.svg" "$TMP_ROOT/assets/icons/fstapplogo.svg"

# theme_config.css is optional but typically present.
if [ -f "$PROJECT_ROOT/web_client/src/theme_config.css" ]; then
    cp "$PROJECT_ROOT/web_client/src/theme_config.css" "$TMP_ROOT/web_client/src/theme_config.css"
fi

# Version generation is optional; keep this fixture focused on configuration.

# 2. Run apply_config.sh in the temp tree.
cd "$TMP_ROOT"
chmod +x automation/apply_config.sh
printf "environment:\n  sdk: ^3.14.0\n  flutter: '>=3.50.0'\n" > pubspec.yaml
sed 's/^FLUTTER_VERSION=.*/FLUTTER_VERSION=3.47.2/' "$FIXTURE_CONF" > stale-flutter.conf
./automation/apply_config.sh stale-flutter.conf > stale-flutter.log 2>&1 || { cat stale-flutter.log; exit 1; }
test "$(jq -r .flutter .fvmrc)" = "$(node automation/flutter_version.mjs)"
cp automation/release/software-version.conf canonical-software.conf
sed 's/^FLUTTER_VERSION=.*/FLUTTER_VERSION=3.47.2/' canonical-software.conf > automation/release/software-version.conf
if ./automation/apply_config.sh > invalid-canonical-flutter.log 2>&1; then
    echo "apply_config.sh accepted a canonical Flutter version below the pubspec minimum" >&2
    exit 1
fi
grep -F 'FLUTTER_VERSION 3.47.2 is below the pubspec.yaml minimum 3.50.0' invalid-canonical-flutter.log
mv canonical-software.conf automation/release/software-version.conf
unlink pubspec.yaml
./automation/apply_config.sh > apply_config.log 2>&1 || {
    echo "apply_config.sh exited non-zero. Log:"
    cat apply_config.log
    exit 1
}

# Identical generation preserves both bytes and mtime of compiler inputs.
python3 - "$TMP_ROOT" > "$TMP_ROOT/generated-before.json" <<'PY_MTIME'
import json, pathlib, sys
root=pathlib.Path(sys.argv[1])
files=['.fvmrc','.fvm/fvm_config.json','lib/app_config.dart','lib/theme_config.dart','web/index.html','web_client/index.html','web_client/src/app_config.js','web_client/src/theme_config.css','web_client/public/robots.txt','web_client/public/sitemap.xml','web/_headers','web_client/public/_headers']
print(json.dumps({name:[(root/name).read_bytes().hex(),(root/name).stat().st_mtime_ns] for name in files if (root/name).exists()}))
PY_MTIME
./automation/apply_config.sh > repeat-config.log 2>&1 || { cat repeat-config.log; exit 1; }
python3 - "$TMP_ROOT" <<'PY_MTIME'
import json, pathlib, sys
root=pathlib.Path(sys.argv[1]);before=json.loads((root/'generated-before.json').read_text())
changed=[name for name,(data,mtime) in before.items() if (root/name).read_bytes().hex()!=data or (root/name).stat().st_mtime_ns!=mtime]
assert not changed, 'Identical generation rewrote inputs: '+', '.join(changed)
PY_MTIME

# Build preparation preserves the complete generated source tree required by
# the clean-checkout upload gate, including sitemap/help and organizer pages.
python3 - "$TMP_ROOT" > "$TMP_ROOT/build-prep-before.json" <<'PY_BUILD_PREP'
import hashlib,json,pathlib,sys
root=pathlib.Path(sys.argv[1])
print(json.dumps({str(p.relative_to(root)):hashlib.sha256(p.read_bytes()).hexdigest() for d in ('web','web_client/public') for p in (root/d).rglob('*') if p.is_file()},sort_keys=True))
PY_BUILD_PREP
./automation/apply_config.sh automation/project.conf --build > build-prep.log 2>&1 || { cat build-prep.log; exit 1; }
python3 - "$TMP_ROOT" <<'PY_BUILD_PREP'
import hashlib,json,pathlib,sys
root=pathlib.Path(sys.argv[1]);before=json.loads((root/'build-prep-before.json').read_text())
after={str(p.relative_to(root)):hashlib.sha256(p.read_bytes()).hexdigest() for d in ('web','web_client/public') for p in (root/d).rglob('*') if p.is_file()}
assert before==after, 'Build preparation changed generated source leaves: '+str([p for p in before.keys()|after.keys() if before.get(p)!=after.get(p)])
PY_BUILD_PREP

# 3. Assertions.
fail=0
assert_contains() {
    local file="$1" needle="$2"
    if grep -F -q "$needle" "$file"; then
        echo "  ok: $file contains '$needle'"
    else
        echo "  FAIL: $file missing '$needle'"
        fail=1
    fi
}
assert_missing() {
    local file="$1" needle="$2"
    if grep -F -q "$needle" "$file"; then
        echo "  FAIL: $file should not contain '$needle' anymore"
        fail=1
    else
        echo "  ok: $file does not contain '$needle'"
    fi
}
assert_not_file() {
    if [ -e "$1" ]; then
        echo "  FAIL: unexpected file exists: $1"
        fail=1
    else
        echo "  ok: file is absent: $1"
    fi
}

echo
echo "--- generated Flutter SDK adapters ---"
assert_contains "$TMP_ROOT/lib/theme_config.dart" 'static Color lllBackground = Color(0xFFf7fbff);'
assert_contains "$TMP_ROOT/web_client/src/theme_config.css" '    --light-background-color: #f7fbff;'

assert_contains "$TMP_ROOT/lib/app_config.dart" 'static const int maxTicketsPerOrder = 7;'
assert_contains "$TMP_ROOT/web_client/src/app_config.js" 'static maxTicketsPerOrder = 7;'

CANONICAL_FLUTTER="$(node "$TMP_ROOT/automation/flutter_version.mjs")"
assert_contains "$TMP_ROOT/.fvmrc" '"flutter": "'"$CANONICAL_FLUTTER"'"'
assert_contains "$TMP_ROOT/.fvm/fvm_config.json" '"flutterSdkVersion": "'"$CANONICAL_FLUTTER"'"'
assert_contains "$TMP_ROOT/.fvm/release" "$CANONICAL_FLUTTER"
assert_contains "$TMP_ROOT/.vscode/settings.json" '"dart.flutterSdkPath": ".fvm/versions/'"$CANONICAL_FLUTTER"'"'
assert_contains "$TMP_ROOT/automation/project.conf" "FLUTTER_VERSION=$CANONICAL_FLUTTER"
assert_contains "$TMP_ROOT/.vscode/settings.json" '"java.configuration.updateBuildConfiguration": "interactive"'

echo
echo "--- web/index.html (Flutter template) ---"
assert_contains "$TMP_ROOT/web/index.html" "<title>Test App Name</title>"
assert_contains "$TMP_ROOT/web/index.html" '<meta name="apple-mobile-web-app-title" content="TST">'
assert_contains "$TMP_ROOT/web/index.html" 'const oneSignalWebAppId = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";'
assert_contains "$TMP_ROOT/web/index.html" 'if (!oneSignalWebAppId) {'
assert_contains "$TMP_ROOT/web/index.html" 'appId: oneSignalWebAppId'
assert_contains "$TMP_ROOT/web/index.html" 'if (!oneSignalWebAppId) return false;'
assert_contains "$TMP_ROOT/web/index.html" 'safari_web_id: "web.onesignal.auto.test"'
assert_contains "$TMP_ROOT/web/index.html" "app_generation: 'test_generation_v1'"
assert_contains "$TMP_ROOT/web/index.html" "occasion: 'test-occasion'"
assert_contains "$TMP_ROOT/web/index.html" '<img class="initial-logo" src="android-chrome-192x192.png"'
assert_missing "$TMP_ROOT/web/index.html" '<svg class="initial-logo"'
assert_contains "$TMP_ROOT/web/index.html" '      --festapp-loading-accent: #445566;'
assert_contains "$TMP_ROOT/web/index.html" 'border-color: var(--festapp-loading-accent) #0000;'
assert_missing "$TMP_ROOT/web/index.html" '#fd6206'
cmp "$TMP_ROOT/web/loading-logo.svg" "$TMP_ROOT/assets/icons/fstapplogo.dark.svg" || { echo "Loading logo must match the configured dark brand logo"; exit 1; }
# Selecting the generated wordmark must not replace the PWA installation icon.
python3 - "$TMP_ROOT/automation/project.conf" <<'LOADING_CONFIG'
import sys
from pathlib import Path
p = Path(sys.argv[1])
p.write_text(p.read_text().replace('WEB_LOADING_LOGO_ASSET=android-chrome-192x192.png', 'WEB_LOADING_LOGO_ASSET=loading-logo.svg'))
LOADING_CONFIG
bash "$TMP_ROOT/automation/apply_config.sh" > "$TMP_ROOT/apply-loading-logo.log" 2>&1
assert_contains "$TMP_ROOT/web/index.html" '<img class="initial-logo" src="loading-logo.svg"'
[ -f "$TMP_ROOT/web/android-chrome-192x192.png" ] || { echo "PWA icon was removed"; exit 1; }

# A PNG brand must become a valid SVG image, not PNG bytes with an SVG MIME type.
python3 - "$TMP_ROOT" <<'PNG_LOADING_LOGO'
import base64
from pathlib import Path
import sys
root = Path(sys.argv[1])
(root / 'assets/icons/loading.dark.png').write_bytes(base64.b64decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jfoUAAAAASUVORK5CYII='))
config = root / 'automation/project.conf'
config.write_text(config.read_text().replace(
    'DARK_LOGO_ASSET=assets/icons/fstapplogo.dark.svg',
    'DARK_LOGO_ASSET=assets/icons/loading.dark.png'))
PNG_LOADING_LOGO
bash "$TMP_ROOT/automation/apply_config.sh" > "$TMP_ROOT/apply-png-loading-logo.log" 2>&1
python3 - "$TMP_ROOT" <<'VERIFY_PNG_LOADING_LOGO'
import base64
from pathlib import Path
import sys
import xml.etree.ElementTree as ET
root = Path(sys.argv[1])
svg = ET.parse(root / 'web/loading-logo.svg').getroot()
assert svg.attrib['viewBox'] == '0 0 1 1'
image = svg.find('{http://www.w3.org/2000/svg}image')
assert base64.b64decode(image.attrib['href'].split(',', 1)[1]) == (
    root / 'assets/icons/loading.dark.png').read_bytes()
VERIFY_PNG_LOADING_LOGO

assert_missing "$TMP_ROOT/web/index.html" 'CSM Ostrava 2026'

echo
echo "--- web_client/index.html (crawler metadata) ---"
assert_contains "$TMP_ROOT/web_client/index.html" '<title>Test App Name</title>'
assert_contains "$TMP_ROOT/web_client/index.html" '<html lang="cs">'
assert_contains "$TMP_ROOT/web_client/index.html" '>Test App Name</h1>'
assert_contains "$TMP_ROOT/web_client/public/robots.txt" 'Sitemap: https://test.example.com/sitemap.xml'
assert_contains "$TMP_ROOT/web_client/public/sitemap.xml" '<loc>https://test.example.com/</loc>'
assert_missing "$TMP_ROOT/web_client/public/sitemap.xml" '<lastmod>'
cmp "$TMP_ROOT/web/loading-logo.svg" "$TMP_ROOT/web_client/public/brand-logo.svg" || { echo "Public header logo must match the configured dark brand"; exit 1; }
assert_contains "$TMP_ROOT/web_client/index.html" '<meta name="description" content="Test application description.">'
assert_contains "$TMP_ROOT/web_client/index.html" '<meta property="og:title" content="Test App Name">'
assert_contains "$TMP_ROOT/web_client/index.html" '<meta property="twitter:description" content="Test application description.">'
assert_contains "$TMP_ROOT/web_client/index.html" '<link rel="canonical" href="https://test.example.com/">'
python3 - "$TMP_ROOT/web_client/index.html" <<'VERIFY_WEBSITE_SCHEMA'
import json
import pathlib
import re
import sys
source = pathlib.Path(sys.argv[1]).read_text()
schema = json.loads(re.search(r'<script type="application/ld\+json">(.*?)</script>', source, re.S).group(1))
assert schema['@type'] == 'WebSite'
assert schema['name'] == 'Test App Name'
assert schema['url'] == 'https://test.example.com/'
if 'potentialAction' in schema:
    assert schema['potentialAction']['target'] == 'https://test.example.com/?q={search_term_string}'
VERIFY_WEBSITE_SCHEMA
assert_contains "$TMP_ROOT/web_client/index.html" 'https://test.example.com/android-chrome-512x512.png'
assert_missing "$TMP_ROOT/web_client/index.html" 'Festapp - Vstupenky.online'

echo
echo "--- web/delete-account/index.html ---"
assert_contains "$TMP_ROOT/web/delete-account/index.html" "<title>Smazání účtu | Test App Name</title>"
assert_contains "$TMP_ROOT/web/delete-account/index.html" 'const endpoint = "https://test.supabase.co/functions/v1/confirm-account-deletion";'
assert_contains "$TMP_ROOT/web/delete-account/index.html" 'const apiKey = "test-anon-key-fixture";'
assert_missing "$TMP_ROOT/web/delete-account/index.html" "CSM Ostrava"

echo
echo "--- required legal pages ---"
assert_contains "$TMP_ROOT/web/privacy/index.html" "<title>Ochrana osobních údajů | Test App Name</title>"
assert_contains "$TMP_ROOT/web/privacy/choices/index.html" "<title>Vaše volby a práva | Test App Name</title>"
assert_contains "$TMP_ROOT/web/terms/index.html" "<title>Podmínky | Test App Name</title>"
assert_contains "$TMP_ROOT/web/support/index.html" "<title>Podpora | Test App Name</title>"
for legal_page in "$TMP_ROOT/web/privacy/index.html" "$TMP_ROOT/web/privacy/choices/index.html" \
    "$TMP_ROOT/web/terms/index.html" "$TMP_ROOT/web/support/index.html"; do
    assert_contains "$legal_page" '<nav aria-label="Právní informace">'
    assert_contains "$legal_page" 'href="/privacy/"'
    assert_contains "$legal_page" 'href="/privacy/choices/"'
    assert_contains "$legal_page" 'href="/terms/"'
    assert_contains "$legal_page" 'href="/support/"'
done

echo
echo "--- installable PWA manifests ---"
for manifest in "$TMP_ROOT/web/site.webmanifest" "$TMP_ROOT/web_client/public/site.webmanifest"; do
    assert_contains "$manifest" '"name": "Test App Name"'
    # Preserve the historical root identity so existing installations update
    # instead of becoming a competing nested PWA after an occasion cutover.
    assert_contains "$manifest" '"id": "/"'
    assert_contains "$manifest" '"start_url": "/test-occasion/event"'
    assert_contains "$manifest" '"scope": "/"'
done

echo
echo "--- installable PWA manifests ---"
for manifest in "$TMP_ROOT/web/site.webmanifest" "$TMP_ROOT/web_client/public/site.webmanifest"; do
    assert_contains "$manifest" '"name": "Test App Name"'
    # Preserve the historical root identity so existing installations update
    # instead of becoming a competing nested PWA after an occasion cutover.
    assert_contains "$manifest" '"id": "/"'
    assert_contains "$manifest" '"start_url": "/test-occasion/event"'
    assert_contains "$manifest" '"scope": "/"'
done

echo
echo "--- web_client/index.html ---"
assert_contains "$TMP_ROOT/web_client/index.html" "https://test.example.com/"

echo
echo "--- web_client/src/app_config.js ---"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "static supabaseUrl = 'https://test.supabase.co';"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "static appName = 'Test App Name';"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "static appTitleShort = 'TST';"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "static anonKey = 'test-anon-key-fixture';"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "static backendActivationTenantId = '';"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "auth: 'sb-test-auth-token'"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "static organization = 42;"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "static isAllUnit = true;"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "static supportedLanguages = ['cs', 'en'];"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" 'static webLink = "https://test.example.com";'
assert_contains "$TMP_ROOT/web_client/src/app_config.js" 'static privacyUrl = "https://test.example.com/privacy/";'
assert_contains "$TMP_ROOT/web_client/src/app_config.js" 'static privacyChoicesUrl = "https://test.example.com/privacy/choices/";'
assert_contains "$TMP_ROOT/web_client/src/app_config.js" 'static termsUrl = "https://test.example.com/terms/";'
assert_contains "$TMP_ROOT/web_client/src/app_config.js" 'static supportUrl = "https://test.example.com/support/";'
assert_contains "$TMP_ROOT/web_client/src/app_config.js" 'static deleteAccountUrl = "https://test.example.com/delete-account/";'
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "static imageApiUrl = 'https://image-api.test.example.com';"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "static imageProjectId = 'a';"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" 'static forceOccasionLink = "test-occasion";'

echo
echo "--- web_client/public/auth_bridge.html ---"
assert_contains "$TMP_ROOT/web_client/public/auth_bridge.html" "const SUPABASE_KEY = 'sb-test-auth-token';"

echo
echo "--- lib/app_config.dart ---"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String supabaseUrl = 'https://test.supabase.co';"
assert_contains "$TMP_ROOT/lib/app_config.dart" "'test-anon-key-fixture';"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String supabaseAuthStorageKey = 'sb-test-auth-token';"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String backendActivationTenantId = '';"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static int organization = 42;"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const bool isAllUnit = true;"
assert_contains "$TMP_ROOT/lib/app_config.dart" 'static const String configuredWebLink = "https://test.example.com";'
assert_contains "$TMP_ROOT/lib/app_config.dart" 'static const String privacyUrl = "https://test.example.com/privacy/";'
assert_contains "$TMP_ROOT/lib/app_config.dart" 'static const String privacyChoicesUrl = "https://test.example.com/privacy/choices/";'
assert_contains "$TMP_ROOT/lib/app_config.dart" 'static const String termsUrl = "https://test.example.com/terms/";'
assert_contains "$TMP_ROOT/lib/app_config.dart" 'static const String supportUrl = "https://test.example.com/support/";'
assert_contains "$TMP_ROOT/lib/app_config.dart" 'static const String deleteAccountUrl = "https://test.example.com/delete-account/";'
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String imageApiUrl = 'https://image-api.test.example.com';"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String imageProjectId = 'a';"
assert_contains "$TMP_ROOT/lib/app_config.dart" 'static const String? forceOccasionLink = "test-occasion";'
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String oneSignalAppId = '11111111-2222-3333-4444-555555555555';"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String oneSignalWebAppId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String pushAppGeneration = 'test_generation_v1';"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String programLogoAsset = 'assets/icons/fstapplogo.svg';"

echo
echo "--- native tenant identity ---"
assert_contains "$TMP_ROOT/android/app/build.gradle" 'namespace = "example.testapp"'
assert_contains "$TMP_ROOT/android/app/build.gradle" 'applicationId = "example.testapp"'
assert_contains "$TMP_ROOT/android/app/src/main/AndroidManifest.xml" 'android:label="Test App Name"'
assert_contains "$TMP_ROOT/android/app/src/main/kotlin/fstapp/example/MainActivity.kt" 'package example.testapp'
assert_contains "$TMP_ROOT/ios/Runner.xcodeproj/project.pbxproj" 'PRODUCT_BUNDLE_IDENTIFIER = example.testapp;'
assert_contains "$TMP_ROOT/ios/Runner.xcodeproj/project.pbxproj" 'PRODUCT_BUNDLE_IDENTIFIER = example.testapp.OneSignalNotificationServiceExtension;'
assert_contains "$TMP_ROOT/ios/Runner.xcodeproj/project.pbxproj" 'DEVELOPMENT_TEAM = TESTTEAM01;'
assert_contains "$TMP_ROOT/ios/Runner.xcodeproj/project.pbxproj" 'PROVISIONING_PROFILE_SPECIFIER = "Test AppStore";'
assert_contains "$TMP_ROOT/ios/Runner.xcodeproj/project.pbxproj" 'PROVISIONING_PROFILE_SPECIFIER = "Test OneSignal AppStore";'
assert_contains "$TMP_ROOT/ios/Runner/Runner.entitlements" '<string>group.example.testapp.onesignal</string>'
assert_contains "$TMP_ROOT/ios/Runner/Runner.entitlements" '<string>applinks:test.example.com</string>'
assert_contains "$TMP_ROOT/ios/OneSignalNotificationServiceExtension/Info.plist" '<string>group.example.testapp.onesignal</string>'
assert_contains "$TMP_ROOT/web/apple-app-site-association" 'TESTTEAM01.example.testapp'
assert_contains "$TMP_ROOT/web/.well-known/apple-app-site-association" 'TESTTEAM01.example.testapp'

echo
echo "--- lib/theme_config.dart (seed colors) ---"
assert_contains "$TMP_ROOT/lib/theme_config.dart" "static Color seed1 = const Color(0xFF112233);"
assert_contains "$TMP_ROOT/lib/theme_config.dart" "static Color seed4 = const Color(0xFFAABBCC);"

echo
echo "--- web_client/public/CNAME ---"
assert_contains "$TMP_ROOT/web_client/public/CNAME" "test.example.com"

echo
echo "--- self-hosted Supabase origin ---"
node - "$TMP_ROOT/automation/project.conf" <<'NODE'
const fs = require('fs');
const configPath = process.argv[2];
const source = fs.readFileSync(configPath, 'utf8');
fs.writeFileSync(
  configPath,
  source.replace(/^SUPABASE_URL=.*$/m, 'SUPABASE_URL=https://api.example.com'),
);
NODE
./automation/apply_config.sh > apply_config-self-hosted.log 2>&1 || {
    echo "apply_config.sh rejected a self-hosted HTTPS origin. Log:"
    cat apply_config-self-hosted.log
    exit 1
}
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "static supabaseUrl = 'https://api.example.com';"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "auth: 'sb-selfhost-d0c43d3885064d9a-auth-token'"
assert_contains "$TMP_ROOT/web_client/public/auth_bridge.html" "const SUPABASE_KEY = 'sb-selfhost-d0c43d3885064d9a-auth-token';"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String supabaseUrl = 'https://api.example.com';"

printf '\nSUPABASE_AUTH_STORAGE_KEY=sb-previous-cloud-auth-token\n' >> "$TMP_ROOT/automation/project.conf"
./automation/apply_config.sh > apply_config-stable-auth-key.log 2>&1 || {
    echo "apply_config.sh rejected an explicit stable auth namespace. Log:"
    cat apply_config-stable-auth-key.log
    exit 1
}
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "auth: 'sb-previous-cloud-auth-token'"
assert_contains "$TMP_ROOT/web_client/public/auth_bridge.html" "const SUPABASE_KEY = 'sb-previous-cloud-auth-token';"

echo
echo "--- one-way backend activation generation ---"
node - "$TMP_ROOT/automation/project.conf" <<'NODE'
const fs = require('fs');
const configPath = process.argv[2];
let source = fs.readFileSync(configPath, 'utf8');
for (const [key, value] of Object.entries({
  BACKEND_ACTIVATION_TENANT_ID: 'fixture-transition',
  BACKEND_ACTIVATION_PHASE: 'legacy',
  BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL: 'https://api.festapp.net',
  BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY: 'fixture-canonical-key',
  BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID: '84',
  SYNC_HEAD_ORIGIN: 'https://sync.festapp.net',
  SYNC_ASSET_ORIGIN: 'https://assets.festapp.net',
})) {
  const line = `${key}=${value}`;
  source = new RegExp(`^${key}=.*$`, 'm').test(source)
    ? source.replace(new RegExp(`^${key}=.*$`, 'm'), line)
    : `${source.trimEnd()}\n${line}\n`;
}
fs.writeFileSync(configPath, source);
NODE
./automation/apply_config.sh > apply_config-activation.log 2>&1 || {
    echo "apply_config.sh rejected complete activation configuration. Log:"
    cat apply_config-activation.log
    exit 1
}
cmp -s "$TMP_ROOT/web/backend-activation.json" \
       "$TMP_ROOT/web_client/public/backend-activation.json" || {
    echo "activation manifests differ" >&2; exit 1;
}
cmp -s "$TMP_ROOT/web/client-sync-config.json" \
       "$TMP_ROOT/web_client/public/client-sync-config.json" || {
    echo "client sync runtime configurations differ" >&2; exit 1;
}
assert_contains "$TMP_ROOT/web/client-sync-config.json" \
    '"syncHeadOrigin":"https://sync.festapp.net"'
assert_contains "$TMP_ROOT/web/client-sync-config.json" \
    '"syncAssetOrigin":"https://assets.festapp.net"'
assert_contains "$TMP_ROOT/web/backend-activation.json" '"backend":"legacy"'
assert_contains "$TMP_ROOT/lib/app_config.dart" \
    "static const String backendActivationTenantId = 'fixture-transition';"
assert_contains "$TMP_ROOT/lib/app_config.dart" \
    "static const String backendActivationManifestUrl = 'https://test.example.com/backend-activation.json';"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" \
    "static backendActivationCanonicalSupabaseUrl = 'https://api.festapp.net';"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" \
    'static backendActivationCanonicalOrganizationId = 84;'
assert_contains "$TMP_ROOT/lib/app_config.dart" \
    'static const int backendActivationCanonicalOrganizationId = 84;'
EXPECTED_ACTIVATION_SHA="$(node --input-type=module - \
    "$TMP_ROOT/automation/lib/backend_activation_manifest.mjs" <<'NODE'
const modulePath = process.argv[2];
const { canonicalBackendActivationSha256 } = await import(`file://${modulePath}`);
process.stdout.write(canonicalBackendActivationSha256('fixture-transition'));
NODE
)"
assert_contains "$TMP_ROOT/lib/app_config.dart" "$EXPECTED_ACTIVATION_SHA"
EXPECTED_PROFILE_SHA="$(node \
    "$TMP_ROOT/automation/release/generate_backend_profile_fingerprint.mjs" \
    fixture-transition https://api.festapp.net fixture-canonical-key 84)"
assert_contains "$TMP_ROOT/lib/app_config.dart" "$EXPECTED_PROFILE_SHA"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" "$EXPECTED_PROFILE_SHA"

sed -i.bak \
    's/^BACKEND_ACTIVATION_PHASE=legacy$/BACKEND_ACTIVATION_PHASE=canonical/' \
    "$TMP_ROOT/automation/project.conf"
./automation/apply_config.sh > apply_config-activation-canonical.log 2>&1 || {
    cat apply_config-activation-canonical.log; exit 1;
}
assert_contains "$TMP_ROOT/web/delete-account/index.html" \
    'const endpoint = "https://api.festapp.net/functions/v1/confirm-account-deletion";'
assert_contains "$TMP_ROOT/web/delete-account/index.html" \
    'const apiKey = "fixture-canonical-key";'

sed -i.bak \
    's#^BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL=.*#BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL=https://api.example.com#' \
    "$TMP_ROOT/automation/project.conf"
set +e
./automation/apply_config.sh > apply_config-activation-same-origin.log 2>&1
same_origin_status=$?
set -e
if [ "$same_origin_status" -eq 0 ]; then
    echo "apply_config.sh accepted identical legacy and canonical origins" >&2
    exit 1
fi
assert_contains "$TMP_ROOT/apply_config-activation-same-origin.log" \
    'backend activation canonical origin must differ from the legacy origin'
mv "$TMP_ROOT/automation/project.conf.bak" "$TMP_ROOT/automation/project.conf"

node - "$TMP_ROOT/automation/project.conf" <<'NODE'
const fs = require('fs');
const configPath = process.argv[2];
let source = fs.readFileSync(configPath, 'utf8');
for (const key of [
  'BACKEND_ACTIVATION_TENANT_ID',
  'BACKEND_ACTIVATION_PHASE',
  'BACKEND_ACTIVATION_CANONICAL_SUPABASE_URL',
  'BACKEND_ACTIVATION_CANONICAL_SUPABASE_ANON_KEY',
  'BACKEND_ACTIVATION_CANONICAL_ORGANIZATION_ID',
]) source = source.replace(new RegExp(`^${key}=.*$`, 'm'), `${key}=`);
fs.writeFileSync(configPath, source);
NODE
./automation/apply_config.sh > apply_config-activation-disabled.log 2>&1 || {
    cat apply_config-activation-disabled.log; exit 1;
}
assert_not_file "$TMP_ROOT/web/backend-activation.json"
assert_not_file "$TMP_ROOT/web_client/public/backend-activation.json"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String backendActivationTenantId = '';"
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String backendActivationCanonicalProfileSha256 = '';"

# A ticket-only tenant must never launch an unavailable forced program URL.
node - "$TMP_ROOT/automation/project.conf" <<'NODE'
const fs = require('fs');
const config = process.argv[2];
fs.writeFileSync(config, fs.readFileSync(config, 'utf8').replace(/^IS_APP_SUPPORTED=.*$/m, 'IS_APP_SUPPORTED=false'));
NODE
./automation/apply_config.sh > "$TMP_ROOT/apply-ticket-only.log" 2>&1
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const bool isAppSupported = bool.fromEnvironment('FESTAPP_APP_SUPPORTED', defaultValue: false);"
assert_contains "$TMP_ROOT/web_client/src/app_config.js" 'static isAppSupported = false;'
for manifest in "$TMP_ROOT/web/site.webmanifest" "$TMP_ROOT/web_client/public/site.webmanifest"; do
    assert_contains "$manifest" '"start_url": "/"'
done

for invalid_url in \
    'https://user:pass@api.example.com' \
    'https://api.example.com/rest/v1' \
    'https://api.example.com?tenant=a' \
    'https://api.example.com#fragment'; do
    node - "$TMP_ROOT/automation/project.conf" "$invalid_url" <<'NODE'
const fs = require('fs');
const [configPath, invalidUrl] = process.argv.slice(2);
const source = fs.readFileSync(configPath, 'utf8');
fs.writeFileSync(configPath, source.replace(/^SUPABASE_URL=.*$/m, `SUPABASE_URL=${invalidUrl}`));
NODE
    if ./automation/apply_config.sh > apply_config-invalid-origin.log 2>&1; then
        echo "apply_config.sh accepted invalid Supabase origin: $invalid_url" >&2
        exit 1
    fi
done

# Use the same config and inherited environment for the full configuration and
# the renderer. This tenant has no organizer publishing flags in its file.
(
    export WEB_ORGANIZER_LANDING_ENABLED=true
    export WEB_ORGANIZER_CONTENT_PROFILE=vstupenky-cs
    config="$SCRIPT_DIR/fixtures/tenants/farnostopava.conf"
    bash automation/apply_config.sh "$config" > apply-inherited-help.log 2>&1 || {
        cat apply-inherited-help.log; exit 1;
    }
    grep -Fq 'static const String organizerHelpLanguage = "";' lib/app_config.dart
    node automation/release/render_help_pages.mjs --config "$config" \
        --output-root "$TMP_ROOT/inherited-help" > render-inherited-help.log 2>&1
    grep -Fq 'Public help disabled for this tenant.' render-inherited-help.log
    test ! -d "$TMP_ROOT/inherited-help/napoveda"
    test ! -d "$TMP_ROOT/inherited-help/help"
)

# 4. Verify the seed Color() change happens in upper-case as the script writes
#    it. We assert lowercase is NOT present because BSD sed and GNU sed differ
#    in how they handle replacement strings on rare flags.
if grep -F -q "static Color seed1 = const Color(0xff112233);" "$TMP_ROOT/lib/theme_config.dart"; then
    echo "  FAIL: lib/theme_config.dart kept lowercase 0xff which the script does not write"
    fail=1
fi

echo
if [ $fail -ne 0 ]; then
    echo "❌ apply_config.sh test FAILED"
    exit 1
fi
# Ticket motion is opt-in and resets when returning to a normal tenant.
cp "$FIXTURE_CONF" "$TMP_ROOT/automation/tickets.conf"
printf '\nWEB_LOADING_STYLE=brand-outline\nWEB_LOADING_ANIMATION_ASSET=assets/icons/fstapplogo.svg\nWEB_LOADING_DARK_ANIMATION_ASSET=assets/icons/fstapplogo.dark.svg\nWEB_LOADING_BACKGROUND=#19243b\n' >> "$TMP_ROOT/automation/tickets.conf"
bash "$TMP_ROOT/automation/apply_config.sh" "$TMP_ROOT/automation/tickets.conf" > "$TMP_ROOT/ticket-brand.log" 2>&1 || { cat "$TMP_ROOT/ticket-brand.log"; exit 1; }
assert_contains "$TMP_ROOT/web/index.html" 'data-loading-style="brand-outline"'
assert_contains "$TMP_ROOT/web_client/index.html" 'data-loading-style="brand-outline"'
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String loadingStyle = 'brand-outline';"
cmp "$TMP_ROOT/web/loading-animation.svg" "$TMP_ROOT/assets/icons/fstapplogo.dark.svg"
bash "$TMP_ROOT/automation/apply_config.sh" "$FIXTURE_CONF" > "$TMP_ROOT/reset-brand.log" 2>&1
assert_contains "$TMP_ROOT/web/index.html" 'data-loading-style="spinner"'
assert_contains "$TMP_ROOT/lib/app_config.dart" "static const String loadingStyle = 'spinner';"

# Android selects the AV application icon from the package identity and resets
# the manifest when generating another tenant from the same checkout.
sed 's/^ANDROID_APPLICATION_ID=.*/ANDROID_APPLICATION_ID=fstapp.AV25/' "$FIXTURE_CONF" > "$TMP_ROOT/automation/av-android.conf"
"$TMP_ROOT/automation/apply_config.sh" "$TMP_ROOT/automation/av-android.conf" > "$TMP_ROOT/av-android.log" 2>&1 || { cat "$TMP_ROOT/av-android.log"; exit 1; }
grep -Fq 'android:icon="@mipmap/ic_launcher_absolventskyvelehrad"' "$TMP_ROOT/android/app/src/main/AndroidManifest.xml"
for density in mdpi hdpi xhdpi xxhdpi xxxhdpi; do
    resource_dir="$PROJECT_ROOT/android/app/src/main/res/mipmap-$density"
    test -s "$resource_dir/ic_launcher_absolventskyvelehrad.png"
    ! cmp -s "$resource_dir/ic_launcher_absolventskyvelehrad.png" "$resource_dir/ic_launcher.png" || exit 1
done
"$TMP_ROOT/automation/apply_config.sh" "$FIXTURE_CONF" > "$TMP_ROOT/reset-android.log" 2>&1
grep -Fq 'android:icon="@mipmap/ic_launcher"' "$TMP_ROOT/android/app/src/main/AndroidManifest.xml"

echo "✅ apply_config.sh test passed"
