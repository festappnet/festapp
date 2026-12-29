#!/usr/bin/env python3
"""Generate browser brand adapters from the selected tenant's source artwork."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import struct
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit
import xml.etree.ElementTree as ET

parser = argparse.ArgumentParser()
for flag in ('root', 'logo', 'dark-logo', 'loading-style'):
    parser.add_argument('--' + flag, required=True)
for flag in ('animation', 'dark-animation', 'icon-dir', 'tenant-id'):
    parser.add_argument('--' + flag, default='')
parser.add_argument('--version-pwa-icons', action='store_true')
args = parser.parse_args()
root = Path(args.root)
av_icon_dir = 'assets/brand/absolventsky-velehrad/web-icons'
is_av = args.tenant_id == 'absolventskyvelehrad'
if is_av and args.icon_dir != av_icon_dir:
    parser.error(f'{args.tenant_id} requires its own web icons in {av_icon_dir}')
av_logo = 'assets/icons/absolventsky-velehrad.png'
if is_av and (args.logo != av_logo or args.dark_logo != av_logo):
    parser.error(f'{args.tenant_id} requires its own logo at {av_logo}')

def svg_adapter(source):
    path = root / source
    data = path.read_bytes()
    if path.suffix.lower() == '.svg':
        return data
    if not data.startswith(b'\x89PNG\r\n\x1a\n'):
        raise ValueError('Configured brand artwork must be SVG or PNG')
    width, height = struct.unpack('>II', data[16:24])
    image = base64.b64encode(data).decode('ascii')
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {width} {height}">'
            f'<image width="{width}" height="{height}" href="data:image/png;base64,{image}"/>'
            '</svg>\n').encode()

if args.loading_style not in ('spinner', 'brand-outline'):
    raise ValueError('Unsupported loading style')
normal, dark = svg_adapter(args.logo), svg_adapter(args.dark_logo)
if args.loading_style == 'brand-outline':
    if not args.animation or not args.dark_animation:
        raise ValueError('The outline loader requires light and dark animation sources')
    animation, dark_animation = svg_adapter(args.animation), svg_adapter(args.dark_animation)
else:
    # Regenerating another tenant cannot retain the previous product animation.
    animation, dark_animation = normal, dark
outputs = {
    'web/loading-logo.svg': dark,
    'web/loading-logo-light.svg': normal,
    'web/loading-animation.svg': dark_animation,
    'web/loading-animation-light.svg': animation,
    'web_client/public/brand-logo.svg': dark,
    'web_client/public/brand-logo-light.svg': normal,
    'web_client/public/loading-animation.svg': dark_animation,
    'web_client/public/loading-animation-light.svg': animation,
}
if args.icon_dir == 'assets/brand/vstupenky-online/web-icons':
    brand = root / 'assets/brand/vstupenky-online'
    outputs['web_client/public/brand-wordmark-stacked.svg'] = (brand / 'vstupenky-online-wordmark-dark.svg').read_bytes()
    wordmark = ET.parse(brand / 'vstupenky-online-wordmark-dark.svg').getroot()
    wordmark.set('viewBox', '65 580 1320 200')
    wordmark.set('width', '1320')
    wordmark.set('height', '200')
    domain = wordmark.find(".//*[@id='domain']")
    if domain is None:
        raise ValueError('The ticketing wordmark requires its domain lettering')
    # Keep the original outlined lettering, aligned on one desktop baseline.
    domain.set('transform', 'translate(610 -166)')
    outputs['web_client/public/brand-wordmark.svg'] = ET.tostring(wordmark)
    outputs['web_client/public/brand-symbol.svg'] = (brand / 'vstupenky-online-symbol-dark.svg').read_bytes()
elif args.icon_dir == 'assets/brand/festapp-tickets/web-icons':
    brand = root / 'assets/brand/festapp-tickets'
    outputs['web_client/public/brand-wordmark-stacked.svg'] = (brand / 'festapp-tickets-wordmark-stacked-header-dark.svg').read_bytes()
    outputs['web_client/public/brand-wordmark.svg'] = (brand / 'festapp-tickets-wordmark-horizontal-dark.svg').read_bytes()
    outputs['web_client/public/brand-symbol.svg'] = (brand / 'festapp-tickets-symbol-dark.svg').read_bytes()
else:
    outputs['web_client/public/brand-wordmark-stacked.svg'] = dark
    outputs['web_client/public/brand-wordmark.svg'] = dark
    outputs['web_client/public/brand-symbol.svg'] = dark
for name in ('favicon.ico', 'favicon-16x16.png', 'favicon-32x32.png',
             'android-chrome-192x192.png', 'android-chrome-512x512.png', 'apple-touch-icon.png'):
    source = root / args.icon_dir / name if args.icon_dir else root / 'web' / name
    if source.exists():
        data = source.read_bytes()
        if is_av:
            for product in ('vstupenky-online', 'festapp-tickets'):
                product_icon = root / 'assets' / 'brand' / product / 'web-icons' / name
                if product_icon.is_file() and product_icon.read_bytes() == data:
                    raise ValueError(f'{args.tenant_id} has a {product} icon: {name}')
        if args.icon_dir:
            outputs['web/' + name] = data
        outputs['web_client/public/' + name] = data
        if name == 'favicon.ico':
            outputs['web_client/favicon.ico'] = data
    elif args.icon_dir:
        raise ValueError('Missing configured icon: ' + name)
for target, data in outputs.items():
    path = root / target
    path.parent.mkdir(parents=True, exist_ok=True)
    if not path.exists() or path.read_bytes() != data:
        path.write_bytes(data)

# A fresh icon URL stops Chrome reusing the previous install artwork when a
# tenant changes the PNGs. Leave the PWA identity and non-brand URLs alone.
pwa_icons = {'/android-chrome-192x192.png', '/android-chrome-512x512.png'}
cache_key = 'festapp-icon'
for target in ('web/site.webmanifest', 'web_client/public/site.webmanifest'):
    manifest_path = root / target
    if not manifest_path.is_file():
        continue
    manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
    changed = False
    for icon in manifest.get('icons', []):
        src = urlsplit(icon['src'])
        if src.scheme or src.netloc or src.path not in pwa_icons:
            continue
        original_query = parse_qsl(src.query, keep_blank_values=True)
        query = [(key, value) for key, value in original_query if key != cache_key]
        if args.version_pwa_icons:
            image = root / 'web' / src.path.lstrip('/')
            version = hashlib.sha256(image.read_bytes()).hexdigest()[:12]
            query.append((cache_key, version))
        elif query == original_query:
            continue
        revised = urlunsplit(src._replace(query=urlencode(query)))
        if revised != icon['src']:
            icon['src'] = revised
            changed = True
    if changed:
        manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')

# Chrome can retain the icon associated with a tab URL after a release.
# Use the same content key as the install manifest for icon links in both shells.
icon_link = re.compile(r'(?<=href=")(/?(?:favicon\.ico|android-chrome-192x192\.png|apple-touch-icon\.png))(?:\?festapp-icon=[0-9a-f]{12})?(?=")')


def version_icon_link(match):
    url = match.group(1)
    if not args.version_pwa_icons:
        return url
    contents = (root / 'web' / url.lstrip('/')).read_bytes()
    return url + '?' + cache_key + '=' + hashlib.sha256(contents).hexdigest()[:12]


for target in ('web/index.html', 'web_client/index.html'):
    shell = root / target
    if shell.is_file():
        html = shell.read_text(encoding='utf-8')
        updated = icon_link.sub(version_icon_link, html)
        if updated != html:
            shell.write_text(updated, encoding='utf-8')
