import copy
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1] / 'hetzner-supabase'
sys.path.insert(0, str(ROOT / 'restore'))

from r2_differential import materialize


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


archive = load('archive_writer', ROOT / 'backup/create-r2-image-archive.py')
state = load('weekly_state', ROOT / 'backup/weekly-backup-state.py')
BASE = state.ROOT + '/pilot-v3/weekly/20261213T143000Z'


class Object:
    def __init__(self, value):
        self.stdout = io.BytesIO(value)

    def wait(self):
        return 0

    def poll(self):
        return 0


def pack(values, base=None):
    inventories = {b: [] for b in archive.ASSET_BUCKETS}
    for (b, key), (contents, metadata) in values.items():
        inventories[b].append({'Path': key, 'Size': len(contents), 'Metadata': metadata})
    output = io.BytesIO()
    result = archive.write_archive(
        inventories, lambda b, key: Object(values[(b, key)][0]), output,
        asset_format=True, base=base,
    )
    return output.getvalue(), result


class ArchiveWriterTest(unittest.TestCase):
    def test_roundtrip_removals_metadata_and_large_changed_payload(self):
        public, private = archive.ASSET_BUCKETS
        large = b'x' * (4 * 1024 * 1024 + 1)
        original = {
            (public, 'old/image.jpg'): (b'removed', {}),
            (private, 'mail/original.eml'): (b'raw mail', {'content-type': 'old'}),
            (private, 'large'): (large, {}),
            (public, 'unchanged'): (b'unchanged', {}),
        }
        base_tar, _ = pack(original)
        with tarfile.open(fileobj=io.BytesIO(base_tar)) as tar:
            index = json.load(tar.extractfile('.r2-objects.json'))
        base = {
            'base_prefix': BASE, 'base_asset_sha256': hashlib.sha256(base_tar).hexdigest(),
            'index': index,
        }
        current = copy.deepcopy(original)
        del current[(public, 'old/image.jpg')]
        current[(private, 'mail/original.eml')] = (b'raw mail', {'content-type': 'message/rfc822'})
        current[(private, 'large')] = (b'y' + large[1:], {})
        current[(public, 'new')] = (b'new asset', {})
        diff_tar, result = pack(current, base)
        self.assertEqual((result['archive_version'], result['stored_objects']), (3, 2))
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            (directory / 'base.tar').write_bytes(base_tar)
            (directory / 'diff.tar').write_bytes(diff_tar)
            output = directory / 'restored.tar'
            materialize(directory / 'base.tar', directory / 'diff.tar', output, base)
            with tarfile.open(output) as restored:
                self.assertEqual(set(restored.getnames()),
                                 {f'{b}/{k}' for b, k in current} | {'.r2-objects.json'})
                for (bucket, key), (payload, _) in current.items():
                    self.assertEqual(restored.extractfile(f'{bucket}/{key}').read(), payload)
                reconstructed = json.load(restored.extractfile('.r2-objects.json'))
                mail = next(obj for obj in reconstructed['objects'] if obj['key']=='mail/original.eml')
                self.assertEqual(mail['source_metadata']['Metadata']['content-type'], 'message/rfc822')

    def test_cumulative_differences_restore_across_weekly_base_rotation(self):
        public, private = archive.ASSET_BUCKETS
        first = {(public, 'banner'): (b'old', {}), (private, 'message'): (b'private', {})}
        monday = {**first, (public, 'banner'): (b'new', {})}
        tuesday = {**monday, (public, 'extra'): (b'file', {})}
        next_monday = {(public, 'banner'): (b'new', {}), (public, 'extra'): (b'file', {})}

        def write_base(directory, values, object_prefix, name):
            payload, _ = pack(values)
            path = directory / name
            path.write_bytes(payload)
            with tarfile.open(path) as af:
                index = json.load(af.extractfile('.r2-objects.json'))
            return path, {
                'index': index, 'base_prefix': object_prefix,
                'base_asset_sha256': hashlib.sha256(payload).hexdigest(),
            }

        def difference(directory, values, base, name):
            payload, _ = pack(values, base)
            path = directory / name
            path.write_bytes(payload)
            return path

        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            older_path, older = write_base(directory, first, BASE, 'first-base.tar')
            intermediate = difference(directory, monday, older, 'intermediate.tar')
            newest_older = difference(directory, tuesday, older, 'last-older.tar')
            intermediate.unlink()
            later_prefix = state.ROOT + '/pilot-v3/weekly/20261220T143000Z'
            later_path, later = write_base(directory, tuesday, later_prefix, 'later-base.tar')
            newest = difference(directory, next_monday, later, 'last-new.tar')
            for name, base_path, diff, expected, base in (
                ('old', older_path, newest_older, tuesday, older),
                ('new', later_path, newest, next_monday, later),
            ):
                target = directory / (name + '-restored.tar')
                materialize(base_path, diff, target, base)
                with tarfile.open(target) as recovered:
                    files = {f'{bucket}/{key}' for bucket, key in expected}
                    self.assertEqual(set(recovered.getnames()), files | {'.r2-objects.json'})
                    for (bucket,key), (contents, _) in expected.items():
                        self.assertEqual(recovered.extractfile(f'{bucket}/{key}').read(), contents)

    def test_large_object_changing_between_reads_aborts_difference(self):
        public, private = archive.ASSET_BUCKETS
        size = 4 * 1024 * 1024 + 1
        inventories = {public: [{'Path': 'large', 'Size': size}], private: []}
        previous = {
            'base_prefix': BASE, 'base_asset_sha256': 'a' * 64,
            'index': {'version': 2, 'format': 'festapp-assets', 'buckets': [public, private],
                      'objects': [{'bucket': public, 'key': 'large', 'size': size, 'sha256': 'b' * 64}]},
        }
        contents = iter([b'a' * size, b'b' * size])
        with self.assertRaisesRegex(AssertionError, 'changed between'):
            archive.write_archive(inventories, lambda *_: Object(next(contents)), io.BytesIO(),
                                  asset_format=True, base=previous)


class WeeklyStateTest(unittest.TestCase):
    def test_missing_stale_or_mismatched_base_forces_a_new_full(self):
        manifest = {
            'version': 2, 'format': 'festapp-assets', 'run_id': '20261213T143000Z',
            'storage_extended_attributes': False, 'encrypted': True,
            'consistency': 'online-operational-backup-not-promotion-rpo0',
            'source_host': 'festapp-supabase-rehearsal-01',
            'source_database': 'festapp_rehearsal_20260909220601',
            'destination': {'prefix': BASE, 'bucket': state.BUCKET},
            'artifacts': {name: {'sha256': 'b' * 64, 'bytes': 3}
                          for name in ('postgres.dump.age', 'globals.sql.age', 'runtime.tar.age', state.ASSET)},
        }
        index = {'version': 2, 'format': 'festapp-assets',
                 'buckets': list(archive.ASSET_BUCKETS), 'objects': []}
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / 'base.json'

            def choose(run_id, size=3, cohort='pilot-v3'):
                return state.select_plan(cohort, run_id, cache, lambda _: manifest, lambda _: size)

            self.assertEqual(choose('20261214T023000Z')['version'], 2)
            state.remember(cache, manifest, index)
            self.assertEqual(choose('20261214T023000Z')['prefix'],
                             state.ROOT + '/pilot-v3/intraday/20261214T023000Z')
            self.assertEqual(choose('20261214T143000Z')['prefix'],
                             state.ROOT + '/pilot-v3/daily/20261214T143000Z')
            self.assertEqual(choose('20261214T143000Z', size=4)['version'], 2)
            self.assertEqual(choose('20261214T143000Z', cohort='weekly-v3')['version'], 2)
            self.assertEqual(choose('20261220T143000Z')['version'], 2)
            record = json.loads(cache.read_bytes())
            record['index']['objects'].append({'invalid': True})
            cache.write_text(json.dumps(record))
            self.assertEqual(choose('20261214T143000Z')['version'], 2)


if __name__ == '__main__':
    unittest.main()
