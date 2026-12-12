#!/usr/bin/env python3
"""Render the reviewed public Auth route over the installed Caddy template."""
import argparse
import re
from pathlib import Path


def replace_once(source, old, new):
    if source.count(old) != 1:
        raise ValueError('Caddy template changed. Review the Auth route before rendering.')
    return source.replace(old, new, 1)


def render(source, port):
    source = replace_once(source, 'reverse_proxy 127.0.0.1:8000 {',
                          'reverse_proxy {args[0]} {')
    old_import = '\timport festapp_supabase_proxy'
    if source.count(old_import + '\n') != 4:
        raise ValueError('Caddy proxy imports changed. Review the Auth route before rendering.')
    source = source.replace(old_import + '\n', old_import + ' 127.0.0.1:8000\n')
    source = replace_once(
        source,
        '\t@auth path /auth/v1 /auth/v1/*\n\thandle @auth {\n\t\trequest_body {\n'
        '\t\t\tmax_size 64KB\n\t\t}\n' + '\t' + old_import + ' 127.0.0.1:8000',
        '\t@auth path /auth/v1 /auth/v1/*\n\thandle @auth {\n\t\trequest_body {\n'
        '\t\t\tmax_size 64KB\n\t\t}\n' + '\t' + old_import + f' 127.0.0.1:{port}',
    )
    return replace_once(source, ' /auth/v1 /auth/v1/* \\\n', '')


def add_newsletter_unsubscribe(installed, source):
    start = '\t@newsletter_unsubscribe path /functions/v1/newsletter-unsubscribe\n'
    end = '\t@public_api path'
    fragment = source[source.index(start):source.index(end)]
    upstream = re.search(
        r'(?m)^\thandle @public_api \{\n[^}]+\}\n'
        r'\t\t(import festapp_supabase_proxy(?: 127\.0\.0\.1:8000)?)$',
        installed,
    )
    if not upstream:
        raise ValueError('Installed public API upstream differs from the reviewed loopback route.')
    fragment = replace_once(fragment, 'import festapp_supabase_proxy', upstream[1])
    if start in installed:
        if fragment + end not in installed:
            raise ValueError('Existing unsubscribe route differs from the reviewed route.')
        return installed
    return replace_once(installed, end, fragment + end)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument('--port', type=int, help='Auth ingress loopback port')
    modes.add_argument('--newsletter-on', type=Path, help='Installed Caddyfile to extend with the reviewed unsubscribe route')
    args = parser.parse_args()
    if args.port is not None and (not 1024 <= args.port <= 65535 or args.port in (8000, 8443, 8999)):
        parser.error('choose a dedicated loopback port')
    template = Path(__file__).resolve().parents[1] / 'runtime' / 'Caddyfile'
    source = template.read_text()
    result = (add_newsletter_unsubscribe(args.newsletter_on.read_text(), source)
              if args.newsletter_on else render(source, args.port))
    print(result, end='')
