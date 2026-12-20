#!/usr/bin/env python3
"""Bring up a guarded public demo through a Quick Tunnel, verify it, and remove it."""

import argparse
from functools import partial
from http.client import HTTPSConnection
import json
from pathlib import Path
import re
import secrets
import signal
import socket
import subprocess
import sys
import tempfile
from urllib.error import HTTPError

from preview import HERE, smoke, wait_until
from rehearse import CADDY, run

TUNNEL_URL = re.compile(r'https://[a-z0-9-]+\.trycloudflare\.com\b')


def fetch(host, key, route, payload=None, token=None, *, timeout=10):
    conn = HTTPSConnection(host, timeout=timeout)
    headers = {'Content-Type': 'application/json', 'Cache-Control': 'no-store'}
    if key:
        headers['X-Festapp-Pilot-Key'] = key
    if token:
        headers['Authorization'] = f'Bearer {token}'
    try:
        conn.request('GET' if payload is None else 'POST', route,
                     body=None if payload is None else json.dumps(payload), headers=headers)
        response = conn.getresponse()
        data = response.read()
        if response.status >= 400:
            raise HTTPError(f'https://{host}{route}', response.status, response.reason, response.headers, None)
        return data
    finally:
        conn.close()


def tunnel_origin(process, output):
    if process.poll() is not None:
        raise ValueError(f'Quick Tunnel stopped before publishing an address. See {output}.')
    match = TUNNEL_URL.search(output.read_text(errors='replace'))
    return match.group(0) if match else None


def require_status(request, route, status):
    try:
        request(route)
    except HTTPError as error:
        if error.code == status:
            return
        raise
    raise RuntimeError(f'Expected HTTP {status} at {route}.')


def verify_tunnel_down(host, key):
    # A cached success or a bare 404 from our guarded relay is not teardown proof.
    try:
        fetch(host, key, '/auth/v1/health?pilot=teardown')
    except HTTPError as error:
        return error.code in (502, 503, 504, 530)
    except socket.gaierror:
        return True
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--web-image', default='festapp/standalone-organizer:local')
    parser.add_argument('--edge-image', default='festapp/standalone-edge:local')
    parser.add_argument('--version', required=True)
    parser.add_argument('--app-port', type=int, default=56502)
    parser.add_argument('--db-port', type=int, default=56503)
    parser.add_argument('--relay-port', type=int, default=56504)
    args = parser.parse_args()
    ports = (args.app_port, args.db_port, args.relay_port)
    if len(set(ports)) != len(ports) or not all(1024 <= port <= 65535 for port in ports):
        parser.error('Choose three distinct unprivileged ports.')

    parent = Path.home() / '.local/state/festapp'
    parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    directory = Path(tempfile.mkdtemp(prefix='public-pilot-', dir=parent))
    preview = (sys.executable, str(HERE / 'preview.py'), '--state-dir', str(directory))
    relay = 'festapp-pilot-' + secrets.token_hex(8)
    key = secrets.token_hex(32)
    caddyfile = directory / 'Caddyfile'
    caddyfile.write_text(
        '{\n admin off\n auto_https off\n}\n'
        ':8080 {\n'
        f' @authorized header X-Festapp-Pilot-Key {key}\n'
        ' handle @authorized {\n reverse_proxy gateway:8080 {\n header_up -X-Festapp-Pilot-Key\n }\n }\n'
        ' handle {\n respond 404\n }\n}\n'
    )
    output = directory / 'tunnel.log'
    state_file = directory / 'instance.json'
    tunnel = None
    host = None
    try:
        run('docker', 'network', 'create', relay, quiet=True)
        run('docker', 'run', '-d', '--name', relay, '--network', relay,
            '-p', f'127.0.0.1:{args.relay_port}:8080',
            '-v', f'{caddyfile}:/etc/caddy/Caddyfile:ro', CADDY, quiet=True)
        with output.open('wb') as log:
            tunnel = subprocess.Popen(
                ['cloudflared', 'tunnel', '--config', '/dev/null', '--no-autoupdate',
                 '--protocol', 'http2', '--url', f'http://127.0.0.1:{args.relay_port}'],
                stdout=log, stderr=subprocess.STDOUT,
            )
        wait_until(lambda: tunnel_origin(tunnel, output), 'a temporary public address')
        origin = tunnel_origin(tunnel, output)
        host = origin.removeprefix('https://')
        run(*preview, 'up', '--profile', 'standalone', '--demo', '--organizer-app',
            '--web-image', args.web_image, '--edge-image', args.edge_image, '--site-url', origin,
            '--http-port', str(args.app_port), '--db-port', str(args.db_port))
        state = json.loads(state_file.read_text())
        run('docker', 'network', 'connect', state['project'] + '_default', relay, quiet=True)
        public = partial(fetch, host, key)
        wait_until(lambda: public('/auth/v1/health'), 'the public deployment')
        require_status(partial(fetch, host, None), '/', 404)
        require_status(public, '/auth/v1/admin/users', 404)
        require_status(public, '/functions/v1/process-email-queue', 503)
        if json.loads(public('/festapp-version.json')).get('version') != args.version:
            raise RuntimeError('The public version does not match the requested release.')
        if b'festapp_flutter_bootstrap_guard' not in public(f"/unit/{state['identity']['unit_id']}/edit"):
            raise RuntimeError('The public organizer route did not serve the Flutter shell.')
        smoke(state, state['demoPassword'], test_order=True, fetch=public, public_origin=origin)
    finally:
        if tunnel is not None and tunnel.poll() is None:
            tunnel.terminate()
            try:
                tunnel.wait(timeout=12)
            except subprocess.TimeoutExpired:
                tunnel.kill()
                tunnel.wait()
        cleanup = []
        if subprocess.run(['docker', 'container', 'inspect', relay], capture_output=True).returncode == 0:
            cleanup.append(('docker', 'rm', '-f', relay))
        if state_file.exists():
            cleanup.append((*preview, 'purge'))
        if subprocess.run(['docker', 'network', 'inspect', relay], capture_output=True).returncode == 0:
            cleanup.append(('docker', 'network', 'rm', relay))
        failed = [args[0:3] for args in cleanup if subprocess.run(args).returncode]
        caddyfile.unlink(missing_ok=True)
        if failed:
            raise RuntimeError(f'Cleanup incomplete for {relay}. Recovery files preserved in {directory}.')
        print('Pilot relay, application, database volumes and networks removed.')
        if host is not None:
            wait_until(lambda: verify_tunnel_down(host, key), 'withdrawal of the public URL')
            print('Cloudflare no longer serves the pilot application.')

    for path in ('tunnel.log', 'instance.lock'):
        (directory / path).unlink(missing_ok=True)
    if (directory / 'public').is_dir():
        (directory / 'public').rmdir()
    directory.rmdir()


if __name__ == '__main__':
    def interrupt(_signum, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupt)
    main()
