#!/usr/bin/env bash
# Build the existing Flutter app and add it to the independent public web image.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
tag="${1:-festapp/standalone-organizer:local}"
mkdir -p "$root/build"

artifacts="$(mktemp -d "$root/build/self-hosted-organizer.XXXXXX")"
trap 'rm -rf -- "$artifacts"' EXIT

node automation/configure_fonts.js . --assets-only
python3 automation/ci/resources.py fvm flutter pub get --enforce-lockfile
python3 automation/ci/resources.py fvm flutter build web --target lib/self_hosted_main.dart \
  --release --no-pub --no-web-resources-cdn --no-wasm-dry-run \
  --dart-define=FESTAPP_SELF_HOSTED=true --output "$artifacts"

bash automation/emit_version_manifest.sh "$artifacts"
python3 - "$artifacts" <<'PY'
import json
from pathlib import Path
import re
import sys

directory = Path(sys.argv[1])
index = directory / 'index.html'
version = json.loads((directory / 'festapp-version.json').read_text())['version']
html = index.read_text().replace('<head>', '<head><script src="/instance.js"></script>', 1)
html = re.sub(r'(window\.__FESTAPP_BUILD_VERSION__\s*=\s*)"[^"]*"', lambda m: m[1] + json.dumps(version), html)
(directory / 'flutter.html').write_text(html)
index.unlink()
PY
rm -f -- "$artifacts/flutter_service_worker.js"
cp web_client/public/auth_bridge.html "$artifacts/"

docker build -f automation/self_hosted/Dockerfile -t festapp/standalone-web:local .
docker build -f automation/self_hosted/Dockerfile.organizer \
  --build-context "flutter=$artifacts" -t "$tag" automation/self_hosted
