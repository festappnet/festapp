#!/bin/bash
set -euo pipefail

package_dir=$(cd "$(dirname "$0")" && pwd)
app_dir=${1:-"$package_dir/.build/Festapp Live.app"}
scratch_dir="$package_dir/.build/app-release"
swift build --package-path "$package_dir" --scratch-path "$scratch_dir" -c release --product FestappLive
bin_dir=$(swift build --package-path "$package_dir" --scratch-path "$scratch_dir" -c release --show-bin-path)
mkdir -p "$(dirname "$app_dir")"
staging=$(mktemp -d "$(dirname "$app_dir")/.festapp-live.XXXXXX")
trap 'rm -rf "$staging"' EXIT
bundle="$staging/Festapp Live.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
brand_dir="$package_dir/../../assets/brand/vstupenky-online"
install -m 644 "$brand_dir/vstupenky-online-header.png" "$bundle/Contents/Resources/PortalLogoLight.png"
install -m 644 "$brand_dir/vstupenky-online-header-dark.png" "$bundle/Contents/Resources/PortalLogo.png"
install -m 644 "$brand_dir/vstupenky-online-icon-64.png" "$bundle/Contents/Resources/PortalIcon.png"
iconset="$staging/Portal.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$brand_dir/vstupenky-online-icon.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    doubled=$((size * 2))
    sips -z "$doubled" "$doubled" "$brand_dir/vstupenky-online-icon.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$bundle/Contents/Resources/Portal.icns"
install -m 755 "$bin_dir/FestappLive" "$bundle/Contents/MacOS/FestappLive"
python3 - "$bundle/Contents/Info.plist" <<'PY'
import plistlib
import sys

with open(sys.argv[1], 'wb') as plist:
    plistlib.dump({
        'CFBundleIdentifier': 'net.festapp.live-widget',
        'CFBundleExecutable': 'FestappLive',
        'CFBundleName': 'Festapp Live',
        'CFBundleDisplayName': 'Festapp Live',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': '1.8.1',
        'CFBundleVersion': '11',
        'CFBundleIconFile': 'Portal',
        'CFBundleDevelopmentRegion': 'cs',
        'LSMinimumSystemVersion': '14.0',
        'LSUIElement': True,
        'NSHighResolutionCapable': True,
    }, plist)
PY
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
if [[ -e "$app_dir" ]]; then
    mv "$app_dir" "$staging/previous.app"
fi
if ! mv "$bundle" "$app_dir"; then
    if [[ -e "$staging/previous.app" ]]; then mv "$staging/previous.app" "$app_dir"; fi
    exit 1
fi
printf '%s\n' "$app_dir"
