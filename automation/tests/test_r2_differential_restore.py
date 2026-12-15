"""Offline v3 recovery with synthetic public and private assets."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

RESTORE = Path(__file__).resolve().parents[1] / 'hetzner-supabase/restore'
sys.path.insert(0, str(RESTORE))
import backup_manifest as bm
import r2_differential as rd
from r2_archive import verify_archive

spec = importlib.util.spec_from_file_location('downloader', RESTORE / 'download-offhost-backup.py')
downloader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(downloader)

PARENT = bm.ROOT + '/pilot-v3/weekly/20261207T090000Z'
CHILD = bm.ROOT + '/pilot-v3/daily/20261213T210000Z'
PRIVATE = 'festapp-images-private/mail/message.eml'
UPDATED = 'festapp-images/image.jpg'
DELETED = 'festapp-images/old'
NEW = 'festapp-images-private/new'
ORIGINAL = {PRIVATE: b'mail', UPDATED: b'old', DELETED: b'deleted'}
CURRENT = {PRIVATE: b'mail', UPDATED: b'new', NEW: b''}


def fact(data):
    return {'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest()}


def manifest(prefix, version, asset=b'original'):
    return dict(version=version, format='festapp-assets', encrypted=True, storage_extended_attributes=False,
                consistency='online-operational-backup-not-promotion-rpo0', run_id=prefix.split('/')[-1],
                source_host='festapp-supabase-rehearsal-01', source_database='festapp_rehearsal_20260909220601',
                destination=dict(bucket=bm.BUCKET, prefix=prefix),
                artifacts={name: fact(asset if name == bm.ASSET else b'other') for name in
                           (bm.ASSET, 'postgres.dump.age', 'globals.sql.age', 'runtime.tar.age')})


def archive(path, version, objects, payloads, **link):
    records = []
    for name, data in objects.items():
        bucket, key = name.split('/', 1)
        records.append(dict(bucket=bucket, key=key, size=len(data), sha256=fact(data)['sha256'],
                            source_metadata={'Path': key, 'Metadata': {'revision': str(version)}}))
    index = dict(format='festapp-assets', version=version, buckets=sorted(rd.BUCKETS), objects=records, **link)
    with tarfile.open(path, 'w') as stream:
        for name, data in [*payloads, (rd.INDEX, json.dumps(index).encode())]:
            member = tarfile.TarInfo(name)
            member.size = len(data)
            stream.addfile(member, io.BytesIO(data))


class DifferentialRecovery(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.base, self.diff, self.out = [self.root / name for name in ('base.tar', 'diff.tar', 'output.tar')]
        self.link = dict(base_prefix=PARENT, base_asset_sha256=fact(b'original')['sha256'])
        self.child = dict(manifest(CHILD, 3), **self.link)
        self.changed = [(UPDATED, CURRENT[UPDATED]), (NEW, CURRENT[NEW])]
        archive(self.base, 2, ORIGINAL, ORIGINAL.items())
        archive(self.diff, 3, CURRENT, self.changed, **self.link)

    def test_exact_snapshot_and_updated_metadata(self):
        rd.materialize(self.base, self.diff, self.out, self.child)
        self.assertTrue(verify_archive(self.out, [{'bucket': 'festapp-images-private',
                                                   'key': 'mail/message.eml'}])['consistent'])
        self.assertEqual(self.out.stat().st_mode & 0o777, 0o600)
        with tarfile.open(self.out) as recovered:
            self.assertEqual(set(recovered.getnames()), set(CURRENT) | {rd.INDEX})
            self.assertEqual({name: recovered.extractfile(name).read() for name in CURRENT}, CURRENT)
            index = json.load(recovered.extractfile(rd.INDEX))
            self.assertEqual(index['version'], 2)
            self.assertNotIn('base_prefix', index)
            self.assertEqual(index['objects'][0]['source_metadata']['Metadata']['revision'], '3')
        with self.assertRaises(FileExistsError):
            rd.materialize(self.base, self.diff, self.out, self.child)

    def test_rejects_bad_payloads_and_never_publishes_partial_tar(self):
        for changed in [self.changed[1:], self.changed + self.changed,
                        self.changed + [('festapp-images/../x', b'')], self.changed + [(DELETED, b'')],
                        [(UPDATED, b'bad'), (NEW, b'')]]:
            archive(self.diff, 3, CURRENT, changed, **self.link)
            with self.assertRaises(ValueError):
                rd.materialize(self.base, self.diff, self.out, self.child)
            self.assertFalse(self.out.exists())
        archive(self.diff, 3, CURRENT, self.changed, **self.link)
        archive(self.base, 2, ORIGINAL, dict(ORIGINAL, **{DELETED: b'corrupt'}).items())
        with self.assertRaises(ValueError):
            rd.materialize(self.base, self.diff, self.out, self.child)

    def test_rejects_invalid_dependencies(self):
        bm.validate_dependency(self.child, manifest(PARENT, 2))
        for bad in [PARENT.replace('pilot', 'weekly'), PARENT.replace('weekly/', 'daily/'),
                    PARENT.replace('1207', '1202'), PARENT.replace('1207', '1214'), PARENT + '/..']:
            with self.assertRaises(ValueError):
                bm.validate_dependency(dict(self.child, base_prefix=bad), manifest(bad, 2))
        for wrong in [manifest(PARENT, 2, b'other'), self.child, manifest(CHILD, 2)]:
            with self.assertRaises(ValueError):
                bm.validate_dependency(self.child, wrong)
        with self.assertRaises(ValueError):
            rd.materialize(self.base, self.diff, self.out, dict(self.child, base_asset_sha256='0'*64))

    def test_discovery_is_unambiguous_and_keeps_pilot_explicit(self):
        run = self.child['run_id']
        flat = bm.ROOT + '/' + run
        live = CHILD.replace('pilot', 'weekly')
        paths = [flat, live, CHILD]
        listing = ''.join(path.removeprefix(bm.ROOT + '/') + '/manifest.json\n' for path in paths)
        def fake(*args, **kwargs):
            return subprocess.CompletedProcess(args, 0, stdout=listing + '../unknown/manifest.json\n')
        self.assertEqual(list(downloader.list_sets(fake)), paths)
        self.assertEqual(downloader.select_set([flat, CHILD], run), flat)
        self.assertEqual(downloader.select_set(paths, run, 'pilot-v3'), CHILD)
        with self.assertRaises(ValueError):
            downloader.select_set(paths, run)

    @unittest.skipUnless(shutil.which('age') and shutil.which('age-keygen'), 'requires age')
    def test_download_and_independent_age_restore(self):
        for version in (3, 4):
            with self.subTest(version=version):
                self.download_and_restore(version)

    def download_and_restore(self, version):
        root = self.root / str(version)
        root.mkdir()
        parent = PARENT if version == 3 else PARENT.replace('/pilot-v3/', '/weekly-v3/')
        child = CHILD if version == 3 else CHILD.replace('/pilot-v3/daily/', '/weekly-v3/intraday/').replace('T210000Z', 'T030000Z')
        key = root / 'identity'
        subprocess.run(['age-keygen', '-o', str(key)], check=True, capture_output=True)
        recipient = subprocess.check_output(['age-keygen', '-y', str(key)], text=True).strip()
        def encrypt(path):
            return subprocess.check_output(['age', '-r', recipient, str(path)])
        base = encrypt(self.base)
        link = dict(base_prefix=parent, base_asset_sha256=fact(base)['sha256'])
        archive(self.diff, 3, CURRENT, self.changed, **link)
        diff = encrypt(self.diff)
        selected = dict(manifest(child, version, diff), **link)
        if version == 4:
            selected['capture_points'] = {'database': None}
            del selected['artifacts']['postgres.dump.age']
        files = {parent + '/manifest.json': json.dumps(manifest(parent, 2, base)).encode(),
                 parent + '/' + bm.ASSET: base, child + '/manifest.json': json.dumps(selected).encode(),
                 child + '/' + bm.ASSET: diff}
        for name in selected['artifacts'].keys() - {bm.ASSET}:
            files[child + '/' + name] = b'other'
        def fetch(command, remote, target):
            self.assertEqual(command, 'copyto')
            Path(target).write_bytes(files.pop(remote.removeprefix(downloader.REMOTE)))
        folder = root / 'downloaded'
        downloader.download(fetch, child, folder)
        self.assertFalse(files)
        self.assertEqual((folder / 'postgres.dump.age').exists(), version == 3)
        output = root / 'output.tar'
        rd.recover(folder, key, output, selected)
        with tarfile.open(output) as recovered:
            self.assertEqual(recovered.extractfile(PRIVATE).read(), b'mail')
        (folder / 'base' / bm.ASSET).write_bytes(base[::-1])
        with self.assertRaises(ValueError):
            rd.recover(folder, key, self.root / 'bad.tar', selected)


if __name__ == '__main__':
    unittest.main()
