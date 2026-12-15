#!/usr/bin/env python3
"""Prune complete daily backup sets, retaining daily and weekly recovery points."""
import argparse
import base64
import datetime as dt
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import socket
import sys
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

# Repository and installed backup toolkit share the selected-set format owner.
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'restore'))
from backup_manifest import (ASSET_ONLY_VERSION, DIFFERENTIAL_VERSIONS, parse_prefix,
                             validate_artifacts, validate_dependency, validate_location)

HOST = 'festapp-supabase-rehearsal-01'
BUCKET = 'festapp-supabase-backups'
PREFIX = f'backups/{HOST}/'
LEGACY_ARTIFACTS = {'postgres.dump.age', 'globals.sql.age', 'storage.tar.age', 'runtime.tar.age'}
ASSET_ARTIFACTS = {'postgres.dump.age', 'globals.sql.age', 'r2-images.tar.age', 'runtime.tar.age'}
WEEKLY_PREFIX = PREFIX + 'weekly-v3/'
LOCK_DAYS = {'weekly': 22, 'daily': 14, 'intraday': 7}
CLOCK_GUARD = dt.timedelta(minutes=5)
NS = {'s': 'http://s3.amazonaws.com/doc/2006-03-01/'}


def choose_sets(complete_sets, now, daily_days=14, weekly_copies=4, *, retain_all_days=None, asset_only=()):
    """Keep all recent sets, then one per UTC day, completed weeks and the latest three."""
    retain_all_days = daily_days if retain_all_days is None else retain_all_days
    if not 7 <= retain_all_days <= daily_days or weekly_copies < 4:
        raise ValueError('Retention must preserve at least 7 days of all sets and 4 weekly copies')
    keep = set()
    daily = {}
    weekly = {}
    now = now.astimezone(dt.timezone.utc)
    daily_cutoff = now - dt.timedelta(days=daily_days)
    all_sets_cutoff = now - dt.timedelta(days=retain_all_days)
    current_week = now.date().isocalendar()[:2]
    by_run = {}
    database_runs = {}
    for prefix in sorted(complete_sets, key=lambda p: (p.rsplit('/', 1)[-1], p)):
        cohort, _, run = parse_prefix(prefix)
        if cohort not in ('', 'weekly-v3'):
            raise ValueError('Unexpected backup prefix')
        by_run.setdefault(run, set()).add(prefix)
        if prefix not in asset_only:
            database_runs.setdefault(run, set()).add(prefix)
        stamp = dt.datetime.strptime(run, '%Y%m%dT%H%M%SZ').replace(tzinfo=dt.timezone.utc)
        if stamp >= all_sets_cutoff:
            keep.add(prefix)
        day = stamp.date()
        if stamp >= daily_cutoff:
            daily[day] = prefix
        week = day.isocalendar()[:2]
        if week < current_week and prefix not in asset_only:
            weekly[week] = prefix
    keep.update(daily.values())
    keep.update(weekly[w] for w in sorted(weekly)[-weekly_copies:])
    for recent in (by_run, database_runs):
        for run in list(recent)[-3:]:
            keep.update(recent[run])
    return keep, sorted(set(complete_sets) - keep)


class Store:
    def __init__(self, config):
        if config.get('R2_BUCKET') != BUCKET:
            raise ValueError('Unexpected bucket')
        endpoint = urllib.parse.urlsplit(config['R2_ENDPOINT'])
        if endpoint.scheme != 'https' or not endpoint.hostname.endswith('.r2.cloudflarestorage.com'):
            raise ValueError('Unexpected R2 endpoint')
        self.host = endpoint.netloc
        self.access = config['AWS_ACCESS_KEY_ID']
        self.secret = config['AWS_SECRET_ACCESS_KEY']

    def request(self, method, key='', params=None, body=b'', md5=False):
        path = '/' + BUCKET + ('/' + urllib.parse.quote(key, safe='/') if key else '')
        query = urllib.parse.urlencode(sorted((params or {}).items()), quote_via=urllib.parse.quote)
        now = dt.datetime.now(dt.timezone.utc)
        stamp, day = now.strftime('%Y%m%dT%H%M%SZ'), now.strftime('%Y%m%d')
        payload_hash = hashlib.sha256(body).hexdigest()
        headers = {'host': self.host, 'x-amz-content-sha256': payload_hash, 'x-amz-date': stamp}
        if md5:
            headers['content-md5'] = base64.b64encode(hashlib.md5(body).digest()).decode()
        names = sorted(headers)
        signed = ';'.join(names)
        canonical_headers = ''.join(f'{name}:{headers[name]}\n' for name in names)
        canonical = '\n'.join([method, path, query, canonical_headers, signed, payload_hash])
        scope = day + '/auto/s3/aws4_request'
        to_sign = '\n'.join(['AWS4-HMAC-SHA256', stamp, scope, hashlib.sha256(canonical.encode()).hexdigest()])
        signing_key = ('AWS4' + self.secret).encode()
        for part in [day, 'auto', 's3', 'aws4_request']:
            signing_key = hmac.new(signing_key, part.encode(), hashlib.sha256).digest()
        signature = hmac.new(signing_key, to_sign.encode(), hashlib.sha256).hexdigest()
        headers['Authorization'] = f'AWS4-HMAC-SHA256 Credential={self.access}/{scope}, SignedHeaders={signed}, Signature={signature}'
        req = urllib.request.Request('https://' + self.host + path + ('?' + query if params else ''),
                                     data=body if method == 'POST' else None, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=30) as response:
                return response.read()
        except urllib.error.HTTPError as error:
            # Never include signed headers, URLs or provider response bodies in logs.
            raise RuntimeError(f'R2 request failed with HTTP {error.code}') from None

    def list(self):
        rows, token = [], None
        while True:
            params = {'list-type': '2', 'prefix': PREFIX, 'max-keys': '1000'}
            if token:
                params['continuation-token'] = token
            root = ET.fromstring(self.request('GET', params=params))
            for obj in root.findall('s:Contents', NS):
                rows.append({'Path': obj.findtext('s:Key', namespaces=NS),
                             'Size': int(obj.findtext('s:Size', namespaces=NS)),
                             'ETag': obj.findtext('s:ETag', namespaces=NS),
                             'ModTime': obj.findtext('s:LastModified', namespaces=NS)})
            truncated = root.findtext('s:IsTruncated', namespaces=NS)
            if truncated not in ('true', 'false'):
                raise RuntimeError('Invalid R2 inventory response')
            if truncated == 'false':
                return rows
            token = root.findtext('s:NextContinuationToken', namespaces=NS)
            if not token:
                raise RuntimeError('Truncated inventory lacks continuation token')

    def delete(self, keys):
        for offset in range(0, len(keys), 1000):
            batch = keys[offset:offset + 1000]
            for key in batch:
                prefix, _, name = key.rpartition('/')
                cohort, _, _ = parse_prefix(prefix)
                if cohort not in ('', 'weekly-v3') or name not in LEGACY_ARTIFACTS | ASSET_ARTIFACTS | {'manifest.json'}:
                    raise ValueError('Delete outside backup scope')
            root = ET.Element('Delete', xmlns=NS['s'])
            for key in batch:
                ET.SubElement(ET.SubElement(root, 'Object'), 'Key').text = key
            ET.SubElement(root, 'Quiet').text = 'true'
            result = ET.fromstring(self.request('POST', params={'delete': ''}, body=ET.tostring(root), md5=True))
            if result.tag != '{' + NS['s'] + '}DeleteResult' or result.findall('.//{*}Error'):
                raise RuntimeError('R2 reported partial deletion; inspect the protected manifest')


def scoped_inventory(rows, include_weekly):
    inventory = {}
    for row in rows:
        key = row['Path']
        prefix, _, name = key.rpartition('/')
        if include_weekly and key.startswith(WEEKLY_PREFIX):
            parse_prefix(prefix)  # Unknown layouts could hide a reference to a base.
            if not name:
                raise ValueError('Missing backup object name')
        elif not re.fullmatch(re.escape(PREFIX) + r'[0-9]{8}T[0-9]{6}Z', prefix):
            continue
        if key in inventory:
            raise RuntimeError('Duplicate backup object in inventory')
        inventory[key] = row
    return inventory


def inspect_sets(store, inventory):
    grouped = {}
    for key, row in inventory.items():
        prefix, _, name = key.rpartition('/')
        grouped.setdefault(prefix, {})[name] = row
    complete, manifests = {}, {}
    for prefix, objects in grouped.items():
        weekly = prefix.startswith(WEEKLY_PREFIX)
        if not weekly and set(objects) not in (LEGACY_ARTIFACTS | {'manifest.json'}, ASSET_ARTIFACTS | {'manifest.json'}):
            continue
        if 'manifest.json' not in objects:
            # The writer publishes the manifest last. These objects are not a recovery point.
            if set(objects) <= ASSET_ARTIFACTS:
                continue
            raise RuntimeError('Incomplete weekly-v3 inventory has unexpected artifacts')
        manifest = json.loads(store.request('GET', prefix + '/manifest.json'))
        try:
            version = validate_artifacts(manifest)
            if weekly:
                _, tier, _ = validate_location(manifest, prefix)
                versions = {'weekly': (2,), 'daily': (3,), 'intraday': DIFFERENTIAL_VERSIONS}
                if version not in versions[tier]:
                    raise ValueError('Unexpected backup version for tier')
            elif (version not in (1, 2) or manifest.get('destination', {}).get('prefix') != prefix
                  or manifest.get('destination', {}).get('bucket') != BUCKET):
                continue
        except (AssertionError, KeyError, ValueError) as error:
            if weekly:
                raise RuntimeError('Invalid weekly-v3 manifest') from error
            continue  # Preserve unknown legacy formats.
        manifests[prefix] = manifest
        facts = manifest['artifacts']
        if set(objects) != set(facts) | {'manifest.json'}:
            continue  # Incomplete and extended sets still pin their bases.
        if any(type(fact.get('bytes')) is not int or objects[name]['Size'] != fact['bytes'] or objects[name]['Size'] <= 0
               or not re.fullmatch(r'[0-9a-f]{64}', fact.get('sha256', ''))
               for name, fact in facts.items()):
            raise RuntimeError('Backup manifest and object inventory disagree')
        complete[prefix] = list(objects.values())

    referenced = set()
    for manifest in manifests.values():
        if manifest['version'] in DIFFERENTIAL_VERSIONS:
            base = manifest['base_prefix']
            if base not in complete:
                raise RuntimeError('Missing or incomplete weekly base')
            validate_dependency(manifest, manifests[base])
            referenced.add(base)
    asset_only = {prefix for prefix, manifest in manifests.items() if manifest['version'] == ASSET_ONLY_VERSION}
    if len({prefix.rsplit('/', 1)[-1] for prefix in complete.keys() - asset_only}) < 3:
        raise RuntimeError('Fewer than three verified complete backup sets; refusing cleanup')
    return complete, referenced, asset_only


def complete_sets(store, rows):
    return inspect_sets(store, scoped_inventory(rows, False))[0]


def lock_expiry(prefix, objects):
    _, tier, _ = parse_prefix(prefix)
    if not tier:
        return None
    stamps = []
    for row in objects:
        stamp = dt.datetime.fromisoformat(row['ModTime'].replace('Z', '+00:00'))
        if stamp.utcoffset() is None:
            raise ValueError('Missing time zone in R2 LastModified')
        stamps.append(stamp)
    return max(stamps) + dt.timedelta(days=LOCK_DAYS[tier]) + CLOCK_GUARD


def plan_cleanup(store, inventory, now, daily_days, weekly_copies, retain_all_days):
    complete, referenced, asset_only = inspect_sets(store, inventory)
    keep, candidates = choose_sets(complete, now, daily_days, weekly_copies,
                                   retain_all_days=retain_all_days, asset_only=asset_only)
    locked = {}
    for prefix in candidates:
        expiry = lock_expiry(prefix, complete[prefix])
        if expiry and expiry > now:
            locked[prefix] = expiry.isoformat()
    # Defer base deletion until a later inventory proves every child is gone.
    keep.update(referenced)
    keep.update(locked)
    remove = sorted(set(complete) - keep)
    selected = [row for prefix in remove for row in complete[prefix]]
    return {'version': 1, 'created_at': now.isoformat(), 'bucket': BUCKET, 'scope_prefix': PREFIX,
            'daily_days': daily_days, 'retain_all_days': retain_all_days, 'weekly_copies': weekly_copies,
            'referenced_bases': sorted(referenced), 'locked_until': locked,
            'status': 'planned', 'selected': selected, 'preserved_sets': sorted(keep),
            'selected_bytes': sum(row['Size'] for row in selected), 'selected_sets': len(remove)}


def apply_cleanup(store, inventory, evidence, evidence_path):
    keys = [row['Path'] for row in evidence['selected']]
    try:
        if keys:
            # Include new references and changes to survivors in the preflight.
            if scoped_inventory(store.list(), evidence['include_weekly']) != inventory:
                raise RuntimeError('Inventory changed before deletion')
            store.delete(keys)
            after = scoped_inventory(store.list(), evidence['include_weekly'])
            deleted = set(keys)
            if after != {key: row for key, row in inventory.items() if key not in deleted}:
                raise RuntimeError('Unexpected inventory after deletion')
    except Exception:
        evidence['status'] = 'failed'
        save(evidence_path, evidence)
        raise
    evidence['status'] = 'deleted_and_verified' if keys else 'nothing_to_delete'
    save(evidence_path, evidence)


def save(path, value):
    # The evidence directory is root-owned; create private files atomically.
    temporary = path.with_suffix(path.suffix + '.tmp')
    with os.fdopen(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as handle:
        json.dump(value, handle, sort_keys=True)
    os.replace(temporary, path)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--apply', action='store_true')
    parser.add_argument('--include-weekly', action='store_true', help='Include weekly-v3 production sets and their dependencies')
    parser.add_argument('--config', default='/etc/festapp-backup/r2.env')
    parser.add_argument('--evidence-dir', required=True)
    parser.add_argument('--daily-days', type=int, default=14)
    parser.add_argument('--retain-all-days', type=int, help='Days to keep every complete set (default: daily-days)')
    parser.add_argument('--weekly-copies', type=int, default=4)
    args = parser.parse_args()
    if os.geteuid() != 0 or socket.gethostname().split('.')[0] != HOST:
        raise RuntimeError('Run as root on the verified Festapp backup host')
    config_path = Path(args.config)
    stat = config_path.stat()
    if stat.st_uid != 0 or stat.st_mode & 0o777 != 0o600:
        raise RuntimeError('Backup config must be root-owned mode 0600')
    config = {}
    for line in config_path.read_text().splitlines():
        key, sep, value = line.strip().partition('=')
        if sep:
            config[key] = value.strip('"').strip("'")
    store = Store(config)
    now = dt.datetime.now(dt.timezone.utc)
    inventory = scoped_inventory(store.list(), args.include_weekly)
    retain_all_days = args.daily_days if args.retain_all_days is None else args.retain_all_days
    evidence = plan_cleanup(store, inventory, now, args.daily_days, args.weekly_copies, retain_all_days)
    evidence['include_weekly'] = args.include_weekly
    evidence_dir = Path(args.evidence_dir)
    if not evidence_dir.is_dir() or evidence_dir.stat().st_uid != 0:
        raise RuntimeError('Evidence directory must exist and be root-owned')
    evidence_path = evidence_dir / ('backup-retention-' + now.strftime('%Y%m%dT%H%M%S') + '-' + os.urandom(4).hex() + '.json')
    save(evidence_path, evidence)
    if args.apply:
        apply_cleanup(store, inventory, evidence, evidence_path)
    print(json.dumps({'status': evidence['status'], 'selected_sets': evidence['selected_sets'],
                      'preserved_sets': len(evidence['preserved_sets']),
                      'selected_objects': len(evidence['selected']), 'selected_bytes': evidence['selected_bytes'],
                      'evidence_file': str(evidence_path)}))


if __name__ == '__main__':
    main()
