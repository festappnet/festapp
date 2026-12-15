"""Explicit selected-set contracts. Historical sets are never relabelled."""
import datetime as dt
import hashlib
import re

ROOT = 'backups/festapp-supabase-rehearsal-01'
BUCKET = 'festapp-supabase-backups'
ASSET = 'r2-images.tar.age'
DIFFERENTIAL_VERSIONS = (3, 4)
ASSET_ONLY_VERSION = 4
STAMP = '%Y%m%dT%H%M%SZ'


def parse_prefix(prefix):
    match = re.fullmatch(re.escape(ROOT) + r'/(?:(weekly-v3|pilot-v3)/(weekly|daily|intraday)/)?([0-9]{8}T[0-9]{6}Z)',
                         prefix if isinstance(prefix, str) else '')
    if not match:
        raise ValueError('invalid backup prefix')
    cohort, tier, run = match.groups('')
    dt.datetime.strptime(run, STAMP)
    return cohort, tier, run


def validate_location(manifest, prefix):
    cohort, tier, run = parse_prefix(prefix)
    destination = manifest.get('destination', {})
    if (manifest.get('run_id') != run or destination.get('bucket') != BUCKET
            or destination.get('prefix') != prefix):
        raise ValueError('backup location mismatch')
    return cohort, tier, run


def _validate_link(manifest):
    cohort, tier, run = validate_location(manifest, manifest.get('destination', {}).get('prefix'))
    parent, role, base = parse_prefix(manifest.get('base_prefix'))
    elapsed = dt.datetime.strptime(run, STAMP) - dt.datetime.strptime(base, STAMP)
    if manifest['version'] == ASSET_ONLY_VERSION and (cohort, tier) != ('weekly-v3', 'intraday'):
        raise ValueError('asset-only backup is limited to the morning production tier')
    if (not cohort or parent != cohort or role != 'weekly' or tier not in ('daily', 'intraday')
            or not dt.timedelta(0) < elapsed <= dt.timedelta(days=8)
            or not isinstance(manifest.get('base_asset_sha256'), str)
            or not re.fullmatch('[a-f0-9]{64}', manifest['base_asset_sha256'])):
        raise ValueError('invalid differential backup dependency')


def validate_artifacts(manifest):
    common = {'postgres.dump.age', 'globals.sql.age', 'runtime.tar.age'}
    version = manifest['version']
    if type(version) is not int:
        raise ValueError('unsupported_backup_format')
    if version == 1:
        required = common | {'storage.tar.age'}
        allowed = required | {ASSET}
    elif version == 2 or version in DIFFERENTIAL_VERSIONS:
        if version in DIFFERENTIAL_VERSIONS:
            _validate_link(manifest)
        if manifest['format'] != 'festapp-assets' or manifest['storage_extended_attributes'] is not False:
            raise AssertionError('invalid canonical asset format')
        required = allowed = common | {ASSET}
        if version == ASSET_ONLY_VERSION:
            if manifest.get('capture_points', {}).get('database', False) is not None:
                raise ValueError('asset-only backup cannot declare a database capture')
            required = allowed = required - {'postgres.dump.age'}
    else:
        raise ValueError('unsupported_backup_format')
    if version not in DIFFERENTIAL_VERSIONS and ('base_prefix' in manifest or 'base_asset_sha256' in manifest):
        raise ValueError('full backup cannot have dependencies')
    if not isinstance(manifest.get('artifacts'), dict) or not required <= set(manifest['artifacts']) <= allowed:
        raise AssertionError('backup artifact format mismatch')
    if (manifest['encrypted'] is not True
            or manifest['consistency'] != 'online-operational-backup-not-promotion-rpo0'
            or manifest['source_host'] != 'festapp-supabase-rehearsal-01'
            or manifest['source_database'] != 'festapp_rehearsal_20260909220601'):
        raise AssertionError('invalid backup origin or encryption')
    return version


def validate_dependency(manifest, base_manifest):
    if validate_artifacts(manifest) not in DIFFERENTIAL_VERSIONS or validate_artifacts(base_manifest) != 2:
        raise ValueError('differential backup requires a v2 full base')
    validate_location(base_manifest, manifest['base_prefix'])
    if base_manifest['artifacts'][ASSET]['sha256'] != manifest['base_asset_sha256']:
        raise ValueError('base ciphertext digest mismatch')


def verify_file(path, metadata):
    if path.is_symlink() or not path.is_file() or path.stat().st_size != metadata['bytes']:
        raise ValueError('invalid backup artifact or size')
    with path.open('rb') as stream:
        if hashlib.file_digest(stream, 'sha256').hexdigest() != metadata['sha256']:
            raise ValueError('backup artifact hash mismatch')
