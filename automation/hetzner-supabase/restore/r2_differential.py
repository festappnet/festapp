"""Reconstruct one canonical TAR from one selected differential and its full base."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile

from backup_manifest import ASSET, validate_dependency, verify_file

INDEX = '.r2-objects.json'
BUCKETS = {'festapp-images', 'festapp-images-private'}
MAX_INDEX = 16 * 1024 * 1024


def _check(condition, reason):
    if not condition:
        raise ValueError(reason)


def _index(archive, version):
    members = {}
    for member in archive:
        _check(member.type in (tarfile.REGTYPE, tarfile.AREGTYPE) and not member.issparse()
               and member.name not in members and member.size >= 0, 'invalid or duplicate TAR member')
        members[member.name] = member
    _check(INDEX in members and members[INDEX].size <= MAX_INDEX, 'invalid asset index')
    with archive.extractfile(members.pop(INDEX)) as stream:
        index = json.load(stream)
    _check(index['version'] == version and index['format'] == 'festapp-assets'
           and len(index['buckets']) == 2 and set(index['buckets']) == BUCKETS
           and isinstance(index['objects'], list), 'unexpected asset topology or format')
    objects = {}
    for obj in index['objects']:
        key = obj['key']
        _check(obj['bucket'] in BUCKETS and isinstance(key, str) and '\\' not in key
               and '\x00' not in key and not set(key.split('/')) & {'', '.', '..'}, 'unsafe asset path')
        name = obj['bucket'] + '/' + key
        _check(name not in objects and type(obj['size']) is int and obj['size'] >= 0
               and re.fullmatch('[0-9a-f]{64}', obj['sha256'])
               and isinstance(obj['source_metadata'], dict), 'invalid asset record')
        objects[name] = obj
    _check(members.keys() <= objects.keys(), 'unindexed payload')
    if version == 2:
        _check(objects.keys() == members.keys() and 'base_prefix' not in index
               and 'base_asset_sha256' not in index, 'incomplete or dependent full base')
    return index, objects, members


class _Reader:
    def __init__(self, stream):
        self.stream = stream
        self.digest = hashlib.sha256()

    def read(self, size):
        data = self.stream.read(size)
        self.digest.update(data)
        return data


def _payload(source, member, obj, output=None):
    _check(member.size == obj['size'], 'asset payload size mismatch')
    with source.extractfile(member) as stream:
        reader = _Reader(stream)
        if output is None:
            while reader.read(1024 * 1024):
                pass
        else:
            clean = tarfile.TarInfo(member.name)
            clean.mode, clean.size = 0o600, member.size
            output.addfile(clean, reader)
        _check(reader.digest.hexdigest() == obj['sha256'], 'asset content digest mismatch')


def materialize(base_path, diff_path, target, manifest):
    """No filesystem extraction. Publish a new 0600 TAR only after full validation."""
    with tarfile.open(base_path, 'r:') as base, tarfile.open(diff_path, 'r:') as diff:
        _, original, full = _index(base, 2)
        index, current, changed = _index(diff, 3)
        for field in ('base_prefix', 'base_asset_sha256'):
            _check(index.pop(field) == manifest[field], 'encrypted dependency does not match manifest')
        index['version'] = 2
        data = json.dumps(index, separators=(',', ':')).encode()
        _check(len(data) <= MAX_INDEX, 'oversize reconstructed asset index')
        with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
            path = Path(tmp) / 'assets.tar'
            with tarfile.open(path, 'w', format=tarfile.PAX_FORMAT) as output:
                path.chmod(0o600)
                for name, obj in current.items():
                    if name in changed:
                        _payload(diff, changed[name], obj, output)
                    else:
                        _check(name in original and all(original[name][field] == obj[field]
                               for field in ('size', 'sha256')), 'missing changed asset')
                        _payload(base, full[name], obj, output)
                # Validate even the obsolete bytes in the original full archive.
                for name in full:
                    if name in changed or name not in current:
                        _payload(base, full[name], original[name])
                member = tarfile.TarInfo(INDEX)
                member.mode, member.size = 0o600, len(data)
                output.addfile(member, io.BytesIO(data))
            os.link(path, target)


def verify_base(folder, manifest):
    base = json.loads((folder / 'base/manifest.json').read_text())
    validate_dependency(manifest, base)
    verify_file(folder / 'base' / ASSET, base['artifacts'][ASSET])


def recover(folder, identity, target, manifest):
    """Verify both ciphertexts and remove decrypted intermediates even on failure."""
    verify_base(folder, manifest)
    verify_file(folder / ASSET, manifest['artifacts'][ASSET])
    with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        base, diff = Path(tmp) / 'base.tar', Path(tmp) / 'diff.tar'
        for source, output in ((folder / 'base' / ASSET, base), (folder / ASSET, diff)):
            subprocess.run(['age', '-d', '-i', str(identity), '-o', str(output), str(source)],
                           check=True, stdout=subprocess.DEVNULL)
        materialize(base, diff, target, manifest)


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--backup-dir', type=Path, required=True)
    parser.add_argument('--identity', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True, help='New plaintext v2 TAR in a private directory')
    args = parser.parse_args()
    recover(args.backup_dir, args.identity, args.output, json.loads((args.backup_dir / 'manifest.json').read_text()))
