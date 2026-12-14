#!/usr/bin/env python3
"""Configure reviewed origins or the display name for the pinned passkey relying party."""

import argparse
import base64
import copy
import fcntl
import importlib.util
from ipaddress import IPv4Address
import json
import os
from pathlib import Path
import re
import stat
import tempfile
import time
import urllib.request
from urllib.parse import urlsplit


spec = importlib.util.spec_from_file_location('runtime_guard', Path(__file__).with_name('restart-production-functions.py'))
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)

RP_ID = 'vstupenky.online'
RP_ORIGIN = 'https://' + RP_ID
PREVIOUS_ORIGINS = ('https://hvezdamorska.festapp.net', 'https://app.absolventskyvelehrad.cz')
ORIGINS = (*PREVIOUS_ORIGINS, 'https://mail.absolventskyvelehrad.cz')
SETTING = 'FESTAPP_PASSKEY_RP_ORIGINS'
AUTH_SETTING = 'GOTRUE_WEBAUTHN_RP_ORIGINS'
DISPLAY_NAME_SETTING = 'FESTAPP_PASSKEY_RP_DISPLAY_NAME'
AUTH_DISPLAY_NAME_SETTING = 'GOTRUE_WEBAUTHN_RP_DISPLAY_NAME'
DISPLAY_NAME = 'Festapp'
AUTH_CONTAINER = 'supabase-auth'
ANDROID_PACKAGE = 'fstapp.AV25'
ANDROID_RELATION = 'delegate_permission/common.get_login_creds'


def planned_env(original, android_digest=None):
    lines = re.findall(r'^' + SETTING + r'=(.*)$', original, re.M)
    guard.require(len(lines) == 1, 'Expected exactly one pinned passkey origins setting.')
    current = lines[0].strip().strip('"\'')
    updated = ','.join((RP_ORIGIN, *ORIGINS))
    previous = ','.join((RP_ORIGIN, *PREVIOUS_ORIGINS))
    valid_current = (RP_ORIGIN, previous, updated)
    if android_digest is not None:
        origin = 'android:apk-key-hash:' + base64.urlsafe_b64encode(android_digest).decode().rstrip('=')
        updated += ',' + origin
        valid_current += (updated,)
    guard.require(current in valid_current, 'The installed passkey origins differ from the reviewed scope.')
    return re.sub(r'^' + SETTING + r'=.*$', SETTING + '=' + updated, original, flags=re.M), updated


def planned_display_name_env(original):
    pattern = r'^' + DISPLAY_NAME_SETTING + r'=(.*)$'
    names = re.findall(pattern, original, re.M)
    guard.require(len(names) <= 1, 'Expected at most one passkey display name setting.')
    if not names:
        return original
    current = names[0].strip().strip('"\'')
    guard.require(current in (RP_ID, DISPLAY_NAME), 'Unexpected installed passkey display name.')
    if current == DISPLAY_NAME:
        return original
    return re.sub(pattern, DISPLAY_NAME_SETTING + '=' + DISPLAY_NAME, original, flags=re.M)


class RejectRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def verify_discovery():
    url = RP_ORIGIN + '/.well-known/webauthn'
    request = urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0'})
    try:
        with urllib.request.build_opener(RejectRedirect()).open(request, timeout=10) as response:
            guard.require(response.geturl() == url and response.headers.get_content_type() == 'application/json',
                          'Passkey discovery must be on the existing relying party domain.')
            payload = json.loads(response.read(4096))
    except (OSError, ValueError):
        raise RuntimeError('Could not verify the public relying party discovery document.') from None
    guard.require(payload == {'origins': list(ORIGINS)}, 'Public passkey discovery does not match the reviewed origins.')


def verify_android_association(android_digest):
    url = RP_ORIGIN + '/.well-known/assetlinks.json'
    expected = android_digest.hex(':').upper()
    try:
        request = urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0'})
        with urllib.request.build_opener(RejectRedirect()).open(request, timeout=10) as response:
            guard.require(response.geturl() == url and response.headers.get_content_type() == 'application/json',
                          'Android credentials must be associated on the relying-party domain.')
            statements = json.loads(response.read(65536))
    except (OSError, ValueError):
        raise RuntimeError('Could not verify the public Android credential association.') from None
    guard.require(isinstance(statements, list) and any(
        isinstance(statement, dict)
        and ANDROID_RELATION in statement.get('relation', [])
        and isinstance(target := statement.get('target'), dict)
        and target.get('namespace') == 'android_app'
        and target.get('package_name') == ANDROID_PACKAGE
        and expected in target.get('sha256_cert_fingerprints', [])
        for statement in statements
    ), 'Public Android credentials do not match the reviewed Play APK signing certificate.')


def auth_container():
    return json.loads(guard.command(['docker', 'inspect', AUTH_CONTAINER]))[0]


def verify_container(model, container):
    auth = model['services']['auth']
    environment = auth['environment']
    current_env = dict(item.split('=', 1) for item in container['Config']['Env'])
    guard.require(container['State']['Running'] and auth['image'] == container['Config']['Image'],
                  'Current Auth container does not match the installed image.')
    guard.require(all(str(value) == current_env.get(key) for key, value in environment.items()),
                  'Installed and running Auth settings differ.')
    guard.require(environment.get('GOTRUE_WEBAUTHN_RP_ID') == RP_ID
                  and environment.get('GOTRUE_PASSKEY_ENABLED') == 'true'
                  and urlsplit(environment['GOTRUE_DB_DATABASE_URL']).path == '/' + guard.DATABASE,
                  'Unexpected Auth relying party or database.')


def probe_auth(container):
    networks = container['NetworkSettings']['Networks']
    guard.require(len(networks) == 1, 'Expected one network for the canonical Auth container.')
    address = IPv4Address(next(iter(networks.values()))['IPAddress'])
    health = f'http://{address}:9999/health'
    for _ in range(25):
        try:
            with urllib.request.urlopen(health, timeout=2) as response:
                if response.status == 200:
                    return
        except OSError:
            pass
        time.sleep(1)
    raise RuntimeError('Canonical Auth did not pass its health probe.')


def run(apply, android_digest=None, display_name_only=False):
    guard.require(os.geteuid() == 0 and os.uname().nodename.split('.')[0] == guard.HOST, 'Wrong runtime identity.')
    env_path = guard.ROOT / '.env'
    with (guard.ROOT / '.festapp-runtime-upgrade.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        metadata = env_path.stat()
        guard.require(metadata.st_uid == 0 and metadata.st_mode & 0o077 == 0, 'Production environment must be private.')
        original = env_path.read_text()
        if display_name_only:
            updated = planned_display_name_env(original)
            setting, value = AUTH_DISPLAY_NAME_SETTING, DISPLAY_NAME
        else:
            updated, value = planned_env(original, android_digest)
            setting = AUTH_SETTING
        files, environment = guard.compose_inputs(original, os.environ)
        compose = ['docker', 'compose', '--env-file', str(env_path)]
        for file in files:
            compose.extend(['-f', file])
        model_command = compose + ['config', '--format', 'json']
        before = json.loads(guard.command(model_command, environment))
        container = auth_container()
        verify_container(before, container)
        guard.require(guard.sql("SELECT current_database() = '" + guard.DATABASE + "'") == 't', 'Wrong runtime database.')
        expected = copy.deepcopy(before)
        expected['services']['auth']['environment'][setting] = value
        with tempfile.TemporaryDirectory(prefix='.passkey-auth-render-', dir=guard.ROOT) as render_dir:
            render_env = Path(render_dir) / '.env'
            render_env.write_text(updated)
            rendered = json.loads(guard.command(
                ['docker', 'compose', '--env-file', str(render_env), *model_command[4:]], environment))
            guard.require(rendered == expected, 'Compose rendering has unrelated changes.')
        if not apply or original == updated:
            print('Auth configuration verified.' if original == updated else 'Auth preflight passed. No changes applied.')
            return

        if not display_name_only:
            verify_discovery()
        if android_digest is not None:
            verify_android_association(android_digest)
        guard.require(guard.sql("SELECT paused AND NOT EXISTS (SELECT FROM public.email_messages "
                                "WHERE workflow_state IN ('preparing','sending')) FROM public.email_capacity") == 't',
                      'Pause and drain the canonical email queue before updating Auth.')

        backup_dir = Path(tempfile.mkdtemp(prefix='.passkey-auth-backup-', dir=guard.ROOT))
        (backup_dir / '.env').write_text(original)
        (backup_dir / '.env').chmod(0o600)

        def write_env(text):
            with tempfile.NamedTemporaryFile(mode='w', dir=guard.ROOT, delete=False) as pending:
                pending.write(text)
                os.fchown(pending.fileno(), metadata.st_uid, metadata.st_gid)
                os.fchmod(pending.fileno(), stat.S_IMODE(metadata.st_mode))
            os.replace(pending.name, env_path)

        def recreate(model):
            guard.command(compose + ['up', '-d', '--no-deps', '--no-build', '--pull', 'never', '--force-recreate', 'auth'], environment)
            running = auth_container()
            verify_container(model, running)
            probe_auth(running)

        try:
            write_env(updated)
            guard.require(json.loads(guard.command(model_command, environment)) == expected, 'Installed model changed unexpectedly.')
            recreate(expected)
        except Exception:
            write_env(original)
            try:
                recreate(before)
            except Exception:
                raise RuntimeError('Auth rollback needs operator recovery. Email remains paused.') from None
            raise RuntimeError('Auth configuration was restored. Email remains paused.') from None
        print(f'{setting} updated and Auth health verified. Email remains paused.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--apply', action='store_true')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--av-android-signing-sha256', help='64 hexadecimal digits from the Play-generated AV APK certificate')
    mode.add_argument('--display-name-festapp', action='store_true', help='Set only the relying party display name to Festapp')
    args = parser.parse_args()
    digest = args.av_android_signing_sha256
    if digest is not None and not re.fullmatch(r'[0-9a-fA-F]{64}', digest):
        parser.error('Expected an exact SHA-256 certificate digest in hexadecimal.')
    try:
        run(args.apply, bytes.fromhex(digest) if digest is not None else None, args.display_name_festapp)
    except RuntimeError as error:
        raise SystemExit(str(error)) from None
    except Exception:
        raise SystemExit('Auth configuration refused. Private diagnostics withheld.') from None
