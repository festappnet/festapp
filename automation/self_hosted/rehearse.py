#!/usr/bin/env python3
"""Exercise a fresh Festapp deployment behind a disposable HTTPS reverse proxy."""

import argparse
from functools import partial
from http.client import HTTPConnection, HTTPSConnection
import json
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
from urllib.error import HTTPError

from preview import HERE, compose, smoke, wait_until

HOST = 'festapp.deployment.test'
ORIGIN = f'https://{HOST}'
CADDY = 'caddy:2.11.4@sha256:0c994536bddb66445885237f1a5dcc1916bccea922661c76b4e9fc24061f9b52'


class LocalTLSConnection(HTTPSConnection):
    """Use a loopback endpoint with the deployment's real SNI and Host header."""

    def __init__(self, local_port, context, timeout):
        super().__init__(HOST, context=context, timeout=timeout)
        self.local_port = local_port
        self.tls_context = context

    def connect(self):
        with socket.create_connection(('127.0.0.1', self.local_port), self.timeout) as plain:
            self.sock = self.tls_context.wrap_socket(plain, server_hostname=HOST)


def fetch(port, context, route, payload=None, token=None, *, timeout=5):
    conn = LocalTLSConnection(port, context, timeout)
    headers = {'Content-Type': 'application/json'}
    if token:
        headers['Authorization'] = f'Bearer {token}'
    try:
        conn.request('GET' if payload is None else 'POST', route,
                     body=None if payload is None else json.dumps(payload), headers=headers)
        response = conn.getresponse()
        data = response.read()
        if response.status >= 400:
            raise HTTPError(ORIGIN + route, response.status, response.reason, response.headers, None)
        return data
    finally:
        conn.close()


def run(*args, quiet=False):
    return subprocess.run(args, check=True, stdout=subprocess.DEVNULL if quiet else None)


def check_redirect(port):
    conn = HTTPConnection('127.0.0.1', port, timeout=5)
    try:
        conn.request('GET', '/', headers={'Host': HOST})
        response = conn.getresponse()
        if response.status != 308 or response.headers.get('Location') != ORIGIN + '/':
            raise RuntimeError('Expected the proxy to redirect HTTP to the canonical HTTPS origin.')
    finally:
        conn.close()


def verify(directory, args, preview):
    state_file = directory / 'instance.json'
    run(*preview, 'up', '--profile', 'standalone', '--demo', '--organizer-app',
        '--web-image', args.web_image, '--edge-image', args.edge_image, '--site-url', ORIGIN,
        '--http-port', str(args.app_port), '--db-port', str(args.db_port))
    state = json.loads(state_file.read_text())
    project = state['project']
    proxy = project + '-rehearsal-tls'
    caddyfile = directory / 'Caddyfile'
    caddyfile.write_text(
        '{\n admin off\n skip_install_trust\n}\n'
        f'{ORIGIN} {{\n tls internal\n reverse_proxy gateway:8080\n}}\n'
    )
    try:
        run('docker', 'run', '-d', '--name', proxy, '--network', project + '_default',
            '-p', f'127.0.0.1:{args.http_port}:80', '-p', f'127.0.0.1:{args.https_port}:443',
            '-v', f'{caddyfile}:/etc/caddy/Caddyfile:ro', CADDY, quiet=True)
        ca = directory / 'root.crt'
        wait_until(lambda: run('docker', 'exec', proxy, 'test', '-s',
                               '/data/caddy/pki/authorities/local/root.crt', quiet=True),
                   'the disposable proxy CA')
        run('docker', 'cp', f'{proxy}:/data/caddy/pki/authorities/local/root.crt', str(ca), quiet=True)
        https = partial(fetch, args.https_port, ssl.create_default_context(cafile=str(ca)))
        wait_until(lambda: https('/auth/v1/health'), 'the HTTPS reverse proxy')
        check_redirect(args.http_port)
        for route, status in (
            ('/auth/v1/admin/users', 404), ('/functions/v1/process-email-queue', 503),
        ):
            try:
                https(route)
            except HTTPError as error:
                if error.code == status:
                    continue
                raise
            raise RuntimeError(f'The public proxy exposed {route}.')
        if b'festapp_flutter_bootstrap_guard' not in https(f"/unit/{state['identity']['unit_id']}/edit"):
            raise RuntimeError('The organizer deep link did not return the Flutter shell.')
        if json.loads(https('/festapp-version.json')).get('version') != args.version:
            raise RuntimeError('The deployed organizer image does not match the requested software version.')
        smoke(state, state['demoPassword'], test_order=True, fetch=https, public_origin=ORIGIN)
        print('HTTPS trust, redirect, software version, organizer route and private paths verified.')
        # Stop and restart the application containers while leaving the simulated
        # public proxy and its independently provisioned certificate in place.
        compose(state, 'stop')
        run(*preview, 'up')
        smoke(state, state['demoPassword'], test_order=True, fetch=https, public_origin=ORIGIN)
    finally:
        check = subprocess.run(['docker', 'container', 'inspect', proxy],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if check.returncode == 0:
            run('docker', 'rm', '-f', proxy, quiet=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--web-image', default='festapp/standalone-organizer:local')
    parser.add_argument('--edge-image', default='festapp/standalone-edge:local')
    parser.add_argument('--version', required=True)
    parser.add_argument('--app-port', type=int, default=56492)
    parser.add_argument('--db-port', type=int, default=56493)
    parser.add_argument('--http-port', type=int, default=56494)
    parser.add_argument('--https-port', type=int, default=56495)
    args = parser.parse_args()
    ports = (args.app_port, args.db_port, args.http_port, args.https_port)
    if len(set(ports)) != len(ports) or not all(1024 <= port <= 65535 for port in ports):
        parser.error('Choose four distinct unprivileged ports.')

    parent = Path.home() / '.local/state/festapp'
    parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    directory = Path(tempfile.mkdtemp(prefix='https-rehearsal-', dir=parent))
    preview = (sys.executable, str(HERE / 'preview.py'), '--state-dir', str(directory))
    try:
        verify(directory, args, preview)
    finally:
        if (directory / 'instance.json').exists():
            try:
                run(*preview, 'purge')
            except subprocess.CalledProcessError:
                print(f'Rehearsal cleanup failed. Instance state preserved at {directory}.', file=sys.stderr)
                raise
        for path in ('Caddyfile', 'root.crt', 'instance.lock'):
            (directory / path).unlink(missing_ok=True)
        if (directory / 'public').is_dir():
            (directory / 'public').rmdir()
        directory.rmdir()


if __name__ == '__main__':
    main()
