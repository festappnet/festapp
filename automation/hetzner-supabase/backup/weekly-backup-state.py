#!/usr/bin/env python3
"""Select a verified weekly asset base and store its private inventory."""
import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

sys.path.append(str(Path(__file__).resolve().parents[1] / 'restore'))
from backup_manifest import parse_prefix, validate_artifacts

ROOT = 'backups/festapp-supabase-rehearsal-01'
ASSET = 'r2-images.tar.age'
COHORTS = ('pilot-v3', 'weekly-v3')
BUCKET = 'festapp-supabase-backups'


def timestamp(run_id):
    return dt.datetime.strptime(run_id, '%Y%m%dT%H%M%SZ').replace(tzinfo=dt.timezone.utc)


def cycle(stamp):
    """The weekly base normally rotates at the Sunday afternoon capture."""
    return (stamp + dt.timedelta(hours=12)).isocalendar()[:2]


def read_cache(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), 'rb') as file:
        mode = os.fstat(file.fileno())
        if mode.st_uid != os.geteuid() or stat.S_IMODE(mode.st_mode) != 0o600 or not stat.S_ISREG(mode.st_mode):
            raise ValueError('Unsafe base inventory permissions')
        return json.load(file)


def select_plan(cohort, run_id, cache, get_manifest, get_size):
    now = timestamp(run_id)
    full_prefix = f'{ROOT}/{cohort}/weekly/{run_id}'
    if cohort not in COHORTS:
        raise ValueError('Unsupported backup cohort')
    full = {'prefix': full_prefix, 'version': 2}
    try:
        record = read_cache(cache)
        prefix = record['base_prefix']
        base_cohort, tier, base_run = parse_prefix(prefix)
        elapsed = now - timestamp(base_run)
        if (base_cohort != cohort or tier != 'weekly' or elapsed <= dt.timedelta(0)
                or elapsed >= dt.timedelta(days=7) or cycle(timestamp(base_run)) != cycle(now)):
            return full
        manifest = get_manifest(prefix)
        asset = manifest['artifacts'][ASSET]
        if (validate_artifacts(manifest) != 2 or manifest['run_id'] != base_run
                or manifest['destination']['prefix'] != prefix or manifest['destination']['bucket'] != BUCKET
                or asset['sha256'] != record['base_asset_sha256']
                or asset['bytes'] != record['base_asset_bytes'] or get_size(prefix) != asset['bytes']):
            return full
        inventory = json.dumps(record['index'], separators=(',', ':'), sort_keys=True).encode()
        if hashlib.sha256(inventory).hexdigest() != record['inventory_sha256']:
            return full
    except (OSError, KeyError, TypeError, ValueError, AssertionError, subprocess.SubprocessError):
        return full
    tier = 'daily' if now.hour >= 12 else 'intraday'
    return {
        'prefix': f'{ROOT}/{cohort}/{tier}/{run_id}',
        'version': 3,
        'base_prefix': prefix,
        'base_asset_sha256': asset['sha256'],
    }


def remember(cache, manifest, index):
    prefix = manifest['destination']['prefix']
    cohort, tier, run_id = parse_prefix(prefix)
    if (validate_artifacts(manifest) != 2 or cohort not in COHORTS or tier != 'weekly'
            or manifest['destination']['bucket'] != BUCKET or manifest['run_id'] != run_id
            or index['version'] != 2 or index['format'] != 'festapp-assets'):
        raise ValueError('Only a verified full weekly inventory can become the base')
    inventory = json.dumps(index, separators=(',', ':'), sort_keys=True).encode()
    asset = manifest['artifacts'][ASSET]
    record = {
        'base_prefix': prefix,
        'base_asset_sha256': asset['sha256'],
        'base_asset_bytes': asset['bytes'],
        'inventory_sha256': hashlib.sha256(inventory).hexdigest(),
        'index': index,
    }
    with tempfile.NamedTemporaryFile(mode='w', dir=cache.parent, delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump(record, file, separators=(',', ':'))
            file.flush()
            os.fsync(file.fileno())
            file.close()
            os.replace(temporary, cache)
        finally:
            temporary.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--cache', type=Path, required=True)
    actions = parser.add_subparsers(dest='operation', required=True)
    plan = actions.add_parser('plan')
    plan.add_argument('--cohort', choices=COHORTS, required=True)
    plan.add_argument('--run-id', required=True)
    plan.add_argument('--rclone-config', type=Path, required=True)
    save = actions.add_parser('remember')
    save.add_argument('--manifest', type=Path, required=True)
    save.add_argument('--index', type=Path, required=True)
    args = parser.parse_args()
    if args.operation == 'remember':
        remember(args.cache, json.loads(args.manifest.read_bytes()), json.loads(args.index.read_bytes()))
        return

    def remote_read(command, prefix, name, *options):
        remote = f'r2:{BUCKET}/{prefix}/{name}'
        return json.loads(subprocess.check_output(
            ['rclone', '--config', str(args.rclone_config), '--retries', '1',
             '--low-level-retries', '1', command, *options, remote],
            stderr=subprocess.DEVNULL, timeout=30,
        ))

    print(json.dumps(select_plan(
        args.cohort, args.run_id, args.cache,
        lambda prefix: remote_read('cat', prefix, 'manifest.json'),
        lambda prefix: remote_read('lsjson', prefix, ASSET, '--stat')['Size'],
    )))


if __name__ == '__main__':
    main()
