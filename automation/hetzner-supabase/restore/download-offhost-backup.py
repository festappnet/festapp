#!/usr/bin/env python3
"""Read-only off-server recovery. Requires Python 3.11+, age and rclone."""
import argparse
import json
import os
from pathlib import Path
import subprocess

from backup_manifest import (ASSET, BUCKET, DIFFERENTIAL_VERSIONS, ROOT, parse_prefix, validate_artifacts,
                             validate_dependency, validate_location, verify_file)

REMOTE = 'recovery:' + BUCKET + '/'


def list_sets(call, cohort=None):
    root = ROOT + ('/' + cohort if cohort and cohort != 'legacy' else '')
    result = call('lsf', '--recursive', '--files-only', '--max-depth', '4',
                  REMOTE + root, stdout=subprocess.PIPE, text=True)
    for path in result.stdout.splitlines():
        if not path.endswith('/manifest.json'):
            continue
        prefix = root + '/' + path.removesuffix('/manifest.json')
        try:
            parse_prefix(prefix)
        except ValueError:
            continue
        if cohort != 'legacy' or not parse_prefix(prefix)[0]:
            yield prefix


def select_set(prefixes, run, cohort=None):
    matches = []
    for prefix in prefixes:
        group, _, stamp = parse_prefix(prefix)
        if stamp == run and ((group or 'legacy') == cohort if cohort else group != 'pilot-v3'):
            matches.append(prefix)
    if len(matches) != 1:
        raise ValueError('missing or ambiguous backup run, check listing and --cohort')
    return matches[0]


def download(call, prefix, output):
    def fetch_manifest(source, folder):
        parse_prefix(source)
        folder.mkdir(mode=0o700)
        path = folder / 'manifest.json'
        call('copyto', REMOTE + source + '/manifest.json', str(path))
        manifest = json.loads(path.read_text())
        validate_location(manifest, source)
        validate_artifacts(manifest)
        return manifest

    def fetch(source, folder, name, metadata):
        target = folder / name
        call('copyto', REMOTE + source + '/' + name, str(target))
        verify_file(target, metadata)

    selected = fetch_manifest(prefix, output)
    if selected['version'] in DIFFERENTIAL_VERSIONS:
        parent = selected['base_prefix']
        base = fetch_manifest(parent, output / 'base')
        validate_dependency(selected, base)
        fetch(parent, output / 'base', ASSET, base['artifacts'][ASSET])
    for name, metadata in selected['artifacts'].items():
        fetch(prefix, output, name, metadata)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--run')
    parser.add_argument('--cohort', choices=['legacy', 'weekly-v3', 'pilot-v3'])
    parser.add_argument('--output', type=Path)
    parser.add_argument('--pgbackrest', action='store_true')
    args = parser.parse_args()
    if (args.run or args.pgbackrest) and (not args.output or args.output.exists()):
        parser.error('specify a new --output directory')
    if args.pgbackrest and (args.run or args.cohort):
        parser.error('--pgbackrest cannot select an online set')
    os.umask(0o077)
    kit = Path(__file__).resolve().parent
    c = json.loads(subprocess.check_output(['age', '-d', '-i', str(kit / 'age-identity.txt'),
                                            str(kit / 'backup-reader.json.age')]))
    if c['buckets'] != [BUCKET]:
        raise ValueError('unexpected recovery bucket')
    env = os.environ.copy()
    for key, value in {'TYPE': 's3', 'PROVIDER': 'Cloudflare', 'ACCESS_KEY_ID': c['access_key_id'],
                       'SECRET_ACCESS_KEY': c['secret_access_key'], 'ENDPOINT': c['endpoint'],
                       'NO_CHECK_BUCKET': 'true'}.items():
        env['RCLONE_CONFIG_RECOVERY_' + key] = value

    def call(*args, **kw):
        return subprocess.run(['rclone', '--config', '/dev/null', *args], env=env, check=True, **kw)

    if args.pgbackrest:
        args.output.mkdir(mode=0o700)
        call('copy', REMOTE + 'pgbackrest/festapp-production', str(args.output))
        print('Encrypted pgBackRest repository downloaded')
    elif not args.run:
        for prefix in sorted(list_sets(call, args.cohort)):
            print(prefix.removeprefix(ROOT + '/') + '/')
    else:
        prefix = select_set(list_sets(call, args.cohort), args.run, args.cohort)
        download(call, prefix, args.output)
        print('Downloaded and verified encrypted backup: ' + prefix)


if __name__ == '__main__':
    main()
