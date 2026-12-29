#!/usr/bin/env python3
"""Generate only public verified-link adapters for the currently selected tenant."""
import json, pathlib, re, sys
from urllib.parse import urlparse

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent / 'lib'))
from write_if_changed import write_text

root, web_link, android_id, fingerprints = sys.argv[1:5]
passkey_rp_id = sys.argv[5] if len(sys.argv) > 5 else ''
related_origins = json.loads(sys.argv[6] or '[]') if len(sys.argv) > 6 else []
root = pathlib.Path(root)
url = urlparse(web_link)
if url.scheme != 'https' or not url.hostname or url.path not in ('', '/') or url.username or url.password or url.query or url.fragment:
    raise SystemExit('Google auth App Links require a canonical HTTPS web origin')
payment_paths = ['/stripe/pay', '/stripe/return', '/app/stripe/pay', '/app/stripe/return', '/payments/*', '/app/payments/*']
link_paths = ['/app/google-auth', *payment_paths]
browser_only_paths = ['/google-auth', '/app/web-google-auth', '/activities/*', '/shifts/*']
port_attribute = f' android:port="{url.port}"' if url.port and url.port != 443 else ''
android_data = '\n'.join(f'                <data android:scheme="https" android:host="{url.hostname}"{port_attribute} android:{"pathPrefix" if path.endswith("*") else "path"}="{path[:-1] if path.endswith("*") else path}" />' for path in link_paths)
prints = [v.strip().upper() for v in fingerprints.split(',') if v.strip()]
if any(not re.fullmatch(r'(?:[0-9A-F]{2}:){31}[0-9A-F]{2}', v) for v in prints):
    raise SystemExit('Invalid public Android SHA-256 signing certificate fingerprint')
if passkey_rp_id and (passkey_rp_id != url.hostname or url.port not in (None, 443) or not prints):
    raise SystemExit('Android passkeys require the tenant HTTPS host and a public signing fingerprint')
if not isinstance(related_origins, list) or not all(isinstance(item, str) for item in related_origins):
    raise SystemExit('Passkey related origins must be a JSON array of HTTPS origins')
if related_origins and (not passkey_rp_id or len(related_origins) != len(set(related_origins))):
    raise SystemExit('Passkey related origins require a tenant relying party and unique origins')
for related in related_origins:
    target = urlparse(related)
    if target.scheme != 'https' or target.hostname != target.netloc or not target.hostname or '*' in target.hostname or related != f'https://{target.hostname}':
        raise SystemExit('Passkey related origins must be exact HTTPS origins')
manifest = root / 'android/app/src/main/AndroidManifest.xml'
if manifest.exists():
    source = manifest.read_text()
    block = f'''<!-- FESTAPP_GOOGLE_AUTH_LINK_BEGIN -->
            <meta-data android:name="flutter_deeplinking_enabled" android:value="false" />
            <intent-filter android:autoVerify="true">
                <action android:name="android.intent.action.VIEW" />
                <category android:name="android.intent.category.DEFAULT" />
                <category android:name="android.intent.category.BROWSABLE" />
{android_data}
            </intent-filter>
            <!-- FESTAPP_GOOGLE_AUTH_LINK_END -->'''
    if '<!-- FESTAPP_GOOGLE_AUTH_LINK_BEGIN -->' in source:
        source = re.sub(r'<!-- FESTAPP_GOOGLE_AUTH_LINK_BEGIN -->.*?<!-- FESTAPP_GOOGLE_AUTH_LINK_END -->',block,source,flags=re.S)
    else:
        source = source.replace('        </activity>', '            '+block+'\n        </activity>',1)
    write_text(manifest, source)
relations = ['delegate_permission/common.handle_all_urls']
if passkey_rp_id:
    relations.append('delegate_permission/common.get_login_creds')
assetlinks = [] if not prints else [{'relation': relations, 'target':{'namespace':'android_app','package_name':android_id,'sha256_cert_fingerprints':prints}}]
for relative in ['web/.well-known/assetlinks.json','web_client/public/.well-known/assetlinks.json']:
    path=root/relative;path.parent.mkdir(parents=True,exist_ok=True);write_text(path, json.dumps(assetlinks,indent=2)+'\n')
for relative in ['web/.well-known/webauthn', 'web_client/public/.well-known/webauthn']:
    path = root / relative
    if related_origins:
        write_text(path, json.dumps({'origins': related_origins}, indent=2) + '\n')
    else:
        path.unlink(missing_ok=True)
strings = root / 'android/app/src/main/res/values/strings.xml'
if strings.exists():
    rp_host = passkey_rp_id or 'vstupenky.online'
    content = json.dumps([{'include': f'https://{rp_host}/.well-known/assetlinks.json'}], separators=(',', ':'))
    content = content.replace('"', r'\"')
    source, count = re.subn(
        r'(<string name="asset_statements" translatable="false">)[^<]*(</string>)',
        lambda match: match[1] + content + match[2], strings.read_text(),
    )
    if passkey_rp_id and count != 1:
        raise SystemExit('Expected one Android asset_statements resource')
    if count == 1:
        write_text(strings, source)
# Existing tenant-generated AASA identifiers stay authoritative.
for relative in ['web/apple-app-site-association','web/.well-known/apple-app-site-association']:
    path=root/relative
    if path.exists():
        data=json.loads(path.read_text())
        for detail in data.get('applinks',{}).get('details',[]):
            if 'paths' in detail:
                exclusions = ['NOT ' + p for p in browser_only_paths]
                detail['paths'] = exclusions + link_paths + [
                    p for p in detail['paths'] if p not in exclusions + link_paths
                ]
            if 'components' in detail:
                # Match exclusions before the tenant's catch-all Universal Link.
                components = [c for c in detail['components'] if c.get('/') not in browser_only_paths]
                present = {c.get('/') for c in components}
                detail['components'] = [
                    {'/': p, 'exclude': True} for p in browser_only_paths
                ] + [{'/': p} for p in link_paths if p not in present] + components
        write_text(path, json.dumps(data,indent=2)+'\n')

well_known = root / 'web/.well-known/apple-app-site-association'
if well_known.exists():
    for relative in ['web_client/public/.well-known/apple-app-site-association','web_client/public/apple-app-site-association']:
        path=root/relative;path.parent.mkdir(parents=True,exist_ok=True);write_text(path, well_known.read_text())
headers = root / 'web/_headers'
if headers.exists():
    path=root / 'web_client/public/_headers';path.parent.mkdir(parents=True,exist_ok=True);write_text(path, headers.read_text())
