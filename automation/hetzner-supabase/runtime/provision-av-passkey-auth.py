#!/usr/bin/env python3
"""Verify or provision the loopback-only GoTrue provider for AV passkeys."""

import argparse
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import re
import tempfile
import urllib.request
import time


spec = importlib.util.spec_from_file_location('passkey_runtime', Path(__file__).with_name(
    'configure-passkey-related-origins.py'))
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)
guard = runtime.guard

NAME = 'festapp-av-passkey-auth'
PORT = '9998'
RP_ID = 'app.absolventskyvelehrad.cz'
WEBMAIL_ORIGIN = 'https://mail.absolventskyvelehrad.cz'


def expected_environment(primary):
    env = primary.copy()
    origins = set(env['GOTRUE_WEBAUTHN_RP_ORIGINS'].split(','))
    android = [origin for origin in origins if origin.startswith('android:apk-key-hash:')]
    guard.require(len(android) == 1 and re.fullmatch(r'android:apk-key-hash:[A-Za-z0-9_-]{43}', android[0]),
                  'Expected one verified AV Android origin.')
    env.update({
        'GOTRUE_WEBAUTHN_RP_ID': RP_ID,
        'GOTRUE_WEBAUTHN_RP_DISPLAY_NAME': 'Absolventský Velehrad',
        'GOTRUE_WEBAUTHN_RP_ORIGINS': ','.join(('https://' + RP_ID, WEBMAIL_ORIGIN, *android)),
        'GOTRUE_DB_CLEANUP_ENABLED': 'false',
        'GOTRUE_DB_MAX_POOL_SIZE': '5',
    })
    guard.require(all('\n' not in value and '\r' not in value for value in env.values()),
                  'Auth environment needs a multiline-safe deployment.')
    return env


def verify_sidecar(container, image, port, network, environment):
    env = dict(item.split('=', 1) for item in container['Config']['Env'])
    host = container['HostConfig']
    bindings = host['PortBindings']
    guard.require(container['State']['Running'] and container['Config']['Image'] == image
                  and all(env.get(key) == value for key, value in environment.items())
                  and set(container['NetworkSettings']['Networks']) == {network}
                  and bindings == {port + '/tcp': [{'HostIp': '127.0.0.1', 'HostPort': PORT}]}
                  and host['RestartPolicy']['Name'] == 'unless-stopped'
                  and host['Memory'] == 256 * 1024 * 1024 and host['NanoCpus'] == 500_000_000
                  and set(host['CapDrop']) == {'ALL'}
                  and 'no-new-privileges:true' in host['SecurityOpt']
                  and not container['Mounts'],
                  'AV Auth sidecar differs from the verified plan.')
    for _ in range(25):
        try:
            with urllib.request.urlopen(f'http://127.0.0.1:{PORT}/health', timeout=2) as health:
                if health.status == 200:
                    return
        except OSError:
            pass
        time.sleep(1)
    raise RuntimeError('AV Auth sidecar health check failed.')


def run(apply):
    guard.require(os.geteuid() == 0 and os.uname().nodename.split('.')[0] == guard.HOST,
                  'Wrong runtime identity.')
    with (guard.ROOT / '.festapp-runtime-upgrade.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        env_path = guard.ROOT / '.env'
        metadata = env_path.stat()
        guard.require(metadata.st_uid == 0 and not metadata.st_mode & 0o077,
                      'Production environment must be private.')
        files, inherited = guard.compose_inputs(env_path.read_text(), os.environ)
        compose = ['docker', 'compose', '--env-file', str(env_path)]
        for file in files:
            compose.extend(['-f', file])
        model = json.loads(guard.command(compose + ['config', '--format', 'json'], inherited))
        primary = runtime.auth_container()
        runtime.verify_container(model, primary)
        guard.require(guard.sql(f"SELECT current_database() = '{guard.DATABASE}'") == 't',
                      'Wrong runtime database.')
        environment = expected_environment(model['services']['auth']['environment'])
        port = environment['GOTRUE_API_PORT']
        guard.require(port.isdecimal() and 1024 <= int(port) < 65536, 'Unexpected Auth listen port.')
        networks = primary['NetworkSettings']['Networks']
        guard.require(len(networks) == 1, 'Expected one canonical Auth network.')
        network = next(iter(networks))
        image = model['services']['auth']['image']

        if NAME in guard.command(['docker', 'ps', '-a', '--format', '{{.Names}}']).splitlines():
            sidecar = json.loads(guard.command(['docker', 'inspect', NAME]))[0]
            verify_sidecar(sidecar, image, port, network, environment)
            print('Existing AV Auth sidecar verified.')
            return
        if not apply:
            print('AV Auth sidecar preflight passed. No changes applied.')
            return

        with tempfile.NamedTemporaryFile(mode='w', dir=guard.ROOT, prefix='.av-auth-env-') as staged:
            staged.write(''.join(f'{key}={value}\n' for key, value in environment.items()))
            staged.flush()
            container = guard.command([
                'docker', 'create', '--pull=never', '--name', NAME, '--network', network,
                '--publish', f'127.0.0.1:{PORT}:{port}', '--restart', 'unless-stopped',
                '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges:true',
                '--memory', '256m', '--cpus', '0.5',
                '--log-driver', 'json-file', '--log-opt', 'max-size=20m', '--log-opt', 'max-file=3',
                '--env-file', staged.name, image,
            ]).strip()
        try:
            guard.command(['docker', 'start', container])
            sidecar = json.loads(guard.command(['docker', 'inspect', container]))[0]
            verify_sidecar(sidecar, image, port, network, environment)
        except Exception:
            guard.command(['docker', 'rm', '-f', container])
            raise
        print('AV Auth sidecar verified on IPv4 loopback.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--apply', action='store_true')
    try:
        run(parser.parse_args().apply)
    except RuntimeError as error:
        raise SystemExit(str(error)) from None
    except Exception:
        raise SystemExit('AV Auth sidecar configuration refused. Private diagnostics withheld.') from None
