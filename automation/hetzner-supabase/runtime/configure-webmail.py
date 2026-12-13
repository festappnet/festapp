#!/usr/bin/env python3
"""Bootstrap Webmail for org 8 with the reviewed Functions migration and rollback."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import stat

spec = importlib.util.spec_from_file_location('migration', Path(__file__).with_name('configure-apple-wallet.py'))
migration = importlib.util.module_from_spec(spec)
spec.loader.exec_module(migration)
guard = migration.guard

KEYS = ('WEBMAIL_TRANSPORT_TOKEN', 'WEBMAIL_WORKSPACE_ORGANIZATION',
        'WEBMAIL_STORAGE_URL', 'WEBMAIL_STORAGE_TOKEN')
# An old filter passes unknown keys to every privileged worker.
FILTER_SHA256 = '494cc52471a92593282e7772f0de304180a9a374d8c2d01195f15376ce0a376e'


def planned_files(env, overlay, credentials):
    guard.require(isinstance(credentials, dict) and set(credentials) == set(KEYS),
                  'Expected exactly four Webmail inputs.')
    guard.require(credentials[KEYS[1]] == '8' and credentials[KEYS[2]] == 'https://mail.festapp.net',
                  'Unexpected archive organization or storage origin.')
    tokens = [credentials[KEYS[i]] for i in (0, 3)]
    guard.require(all(isinstance(t, str) and re.fullmatch('[0-9a-f]{64}', t) for t in tokens)
                  and tokens[0] != tokens[1], 'Expected two distinct 32-byte hex tokens.')
    guard.require(not re.search(r'(?m)^\s*(?:export\s+)?WEBMAIL_', env)
                  and 'WEBMAIL_' not in overlay and not any(k.startswith('WEBMAIL_') for k in os.environ),
                  'Webmail bootstrap requires absent Webmail inputs and no shell overrides.')
    marker = '      APP_LINKS_ORGANIZATION_ID:'
    guard.require(overlay.count(marker) == 1, 'Email overlay anchor drift.')
    lines = ''.join(f'      {key}: ${{{key}:-}}\n' for key in KEYS)
    new_env = env + ('' if env.endswith('\n') else '\n')
    new_env += ''.join(f"{key}='{credentials[key]}'\n" for key in KEYS)
    return new_env, overlay.replace(marker, lines + marker, 1), credentials


def verify_bundle(root):
    router = (root / 'main/index.ts').read_text()
    routes = re.search(r'!\[(.*?)\]\.includes\(new URL\(req.url\)\.pathname\.split\("/"\)\[1\]\)', router)
    guard.require(routes and '"webmail-transport"' in routes.group(1)
                  and (root / 'webmail-transport/index.ts').is_file()
                  and 'import { emailWorkerEnvironment } from "../_shared/emailWorkerEnvironment.ts";' in router
                  and 'const envVars = emailWorkerEnvironment(service_name, envVarsObj)' in router
                  and hashlib.sha256((root / '_shared/emailWorkerEnvironment.ts').read_bytes()).hexdigest() == FILTER_SHA256,
                  'Install the reviewed Webmail transport, proof route and worker filter before applying.')


def run(path, apply=False):
    guard.require(path.is_absolute() and stat.S_IMODE(path.lstat().st_mode) == 0o600,
                  'Expected an absolute path to a mode-0600 credentials file.')

    def plan(env, overlay, credentials):
        # The shared runner holds the runtime lock throughout planning and apply.
        proposal = planned_files(env, overlay, credentials)
        files, inherited = guard.compose_inputs(env, os.environ)
        args = ['docker', 'compose', '--env-file', str(guard.ROOT / '.env')]
        for file in files:
            args.extend(['-f', file])
        configured = guard.command(args + ['config', '--hash', 'functions'], inherited).strip().split()[-1]
        before = json.loads(guard.command(['docker', 'inspect', 'supabase-edge-functions']))[0]
        guard.require(configured == before['Config']['Labels']['com.docker.compose.config-hash'],
                      'Installed Functions configuration hash differs.')
        if apply:
            verify_bundle(guard.ROOT / 'volumes/functions')
        return proposal

    migration.run(path, apply, planner=plan, operation='webmail', organization=8)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--credentials', type=Path, required=True)
    parser.add_argument('--apply', action='store_true')
    options = parser.parse_args()
    os.umask(0o077)
    try:
        run(options.credentials, options.apply)
    except RuntimeError as error:
        raise SystemExit(str(error)) from None
    except Exception:
        raise SystemExit('Webmail configuration refused. Protected diagnostics withheld.') from None
