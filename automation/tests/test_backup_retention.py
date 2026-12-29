import datetime as dt
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location('retention', Path(__file__).parents[1] / 'hetzner-supabase/backup/prune-online-backups.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
log_spec = importlib.util.spec_from_file_location('runtime_logs', Path(spec.origin).with_name('prune-runtime-logs.py'))
logs = importlib.util.module_from_spec(log_spec)
log_spec.loader.exec_module(logs)


def prefix(day):
    return module.PREFIX + day.strftime('%Y%m%dT%H%M%SZ')


class RetentionTest(unittest.TestCase):
    def test_scoped_lock_rules_match_cleanup_wait(self):
        path = Path(__file__).parents[1] / 'hetzner-supabase/backup/weekly-backup-locks.json'
        rules = json.loads(path.read_bytes())['rules']
        self.assertEqual(len(rules), len(module.LOCK_DAYS))
        self.assertEqual(
            {rule['prefix']: rule['condition'] for rule in rules if rule['enabled']},
            {f'{module.PREFIX}weekly-v3/{tier}/': {'type': 'Age', 'maxAgeSeconds': days * 86400}
             for tier, days in module.LOCK_DAYS.items()},
        )


    def test_daily_window_and_four_completed_weeks_across_year_boundary(self):
        now = dt.datetime(2027, 1, 7, 12, tzinfo=dt.timezone.utc)
        sets = {prefix(now - dt.timedelta(days=days, hours=10)) for days in range(50)}
        keep, remove = module.choose_sets(sets, now)
        self.assertEqual(set(remove) | keep, sets)
        self.assertFalse(set(remove) & keep)
        recent = {p for p in sets if p >= prefix(now - dt.timedelta(days=14))}
        self.assertTrue(recent <= keep)
        weekly = {}
        for p in sorted(sets):
            stamp = dt.datetime.strptime(p.rsplit('/', 1)[-1], '%Y%m%dT%H%M%SZ')
            week = stamp.date().isocalendar()[:2]
            if week < now.date().isocalendar()[:2]:
                weekly[week] = p
        self.assertTrue({weekly[w] for w in sorted(weekly)[-4:]} <= keep)
        self.assertTrue(remove)

    def test_keeps_latest_complete_set_per_utc_day_in_second_week(self):
        now = dt.datetime(2026, 12, 14, 12, tzinfo=dt.timezone.utc)
        morning = now.replace(hour=3)
        afternoon = now.replace(hour=15)
        sets = {
            prefix(stamp - dt.timedelta(days=days))
            for days in range(32)
            for stamp in (morning, afternoon)
            if stamp - dt.timedelta(days=days) <= now
        }
        missing_later_set = prefix(afternoon - dt.timedelta(days=9))
        sets.remove(missing_later_set)
        keep, remove = module.choose_sets(sets, now, retain_all_days=7)
        boundary_morning = prefix(morning - dt.timedelta(days=7))
        boundary_afternoon = prefix(afternoon - dt.timedelta(days=7))
        second_week_morning = prefix(morning - dt.timedelta(days=8))
        second_week_afternoon = prefix(afternoon - dt.timedelta(days=8))
        only_complete_on_its_day = prefix(morning - dt.timedelta(days=9))
        self.assertIn(boundary_afternoon, keep)
        self.assertIn(boundary_morning, remove)
        self.assertIn(second_week_morning, remove)
        self.assertIn(second_week_afternoon, keep)
        self.assertIn(only_complete_on_its_day, keep)
        self.assertIn(prefix(morning - dt.timedelta(days=6)), keep)
        self.assertTrue(set(sorted(sets)[-3:]) <= keep)
        for days in (1, 8, 15, 22):
            self.assertIn(prefix(afternoon - dt.timedelta(days=days)), keep)
        keep_default, _ = module.choose_sets(sets, now)
        self.assertIn(second_week_morning, keep_default)

    def test_retains_weekly_candidate_outside_shorter_window(self):
        now = dt.datetime(2027, 1, 7, 23, tzinfo=dt.timezone.utc)
        older = {prefix(now - dt.timedelta(days=days)) for days in (10, 17, 24, 31)}
        recent = {prefix(now - dt.timedelta(hours=hours)) for hours in (1, 13, 25)}
        self.assertEqual(module.choose_sets(older | recent, now, retain_all_days=7)[0], older | recent)

    def test_rejects_full_frequency_window_outside_retention_bounds(self):
        now = dt.datetime.now(dt.timezone.utc)
        for retain_all_days in (6, 15):
            with self.subTest(retain_all_days=retain_all_days), self.assertRaises(ValueError):
                module.choose_sets(set(), now, retain_all_days=retain_all_days)

    def test_preserves_three_latest_even_when_backup_schedule_has_stopped(self):
        now = dt.datetime(2026, 10, 8, tzinfo=dt.timezone.utc)
        sets = {prefix(now - dt.timedelta(days=40 + i)) for i in range(3)}
        keep, remove = module.choose_sets(sets, now)
        self.assertEqual(keep, sets)
        self.assertEqual(remove, [])

    def test_never_selects_another_bucket_prefix(self):
        with self.assertRaises(ValueError):
            module.choose_sets({'logs/20260901T000000Z'}, dt.datetime.now(dt.timezone.utc))

    def test_minimum_retention_guard(self):
        with self.assertRaises(ValueError):
            module.choose_sets(set(), dt.datetime.now(dt.timezone.utc), daily_days=1)

    def test_mixed_real_formats_preserve_unknown_and_reject_changed_bytes(self):
        manifests = {}
        rows = []
        for index, version in enumerate([1, 2, 2, 3]):
            name = module.PREFIX + f'2026101{index}T000000Z'
            artifacts = module.LEGACY_ARTIFACTS if version == 1 else module.ASSET_ARTIFACTS
            manifests[name + '/manifest.json'] = {
                'version': version, 'format': 'festapp-assets' if version != 1 else 'legacy-storage',
                'source_host': module.HOST, 'source_database': 'festapp_rehearsal_20260909220601',
                'encrypted': True, 'storage_extended_attributes': version == 1,
                'consistency': 'online-operational-backup-not-promotion-rpo0',
                'destination': {'bucket': module.BUCKET, 'prefix': name},
                'artifacts': {a: {'bytes': 42, 'sha256': 'a' * 64} for a in artifacts},
            }
            rows.extend({'Path': name + '/' + a, 'Size': 42} for a in artifacts | {'manifest.json'})
        class Store:
            def request(self, method, name):
                return json.dumps(manifests[name]).encode()
        complete = module.complete_sets(Store(), rows)
        self.assertEqual(len(complete), 3)
        self.assertNotIn(module.PREFIX + '20261013T000000Z', complete)
        row = next(r for r in rows if r['Path'].endswith('/r2-images.tar.age'))
        row['Size'] = 41
        with self.assertRaisesRegex(RuntimeError, 'inventory disagree'):
            module.complete_sets(Store(), rows)

    def test_incomplete_or_nonroutine_sets_remain_outside_cleanup(self):
        class FakeStore:
            def request(self, *args):
                raise AssertionError('An incomplete set must not be fetched or deleted')
        row = {'Path': module.PREFIX + '20260901T000000Z/postgres.dump.age', 'Size': 42}
        # Fewer than three complete recovery points abort the cleanup entirely.
        with self.assertRaisesRegex(RuntimeError, 'Fewer than three'):
            module.complete_sets(FakeStore(), [row])


class WeeklyRetentionTest(unittest.TestCase):
    now = dt.datetime(2026, 12, 14, 12, tzinfo=dt.timezone.utc)

    def setUp(self):
        self.rows = []
        self.manifests = {}
        self.store = mock.Mock()
        self.store.request.side_effect = lambda method, key: json.dumps(self.manifests[key.rsplit('/', 1)[0]])
        self.store.list.side_effect = lambda: list(self.rows)
        def delete(keys):
            self.rows = [row for row in self.rows if row['Path'] not in keys]

        self.store.delete.side_effect = delete
        for days in (1, 8, 15, 22):
            self.add(days)
        self.base = self.add(50, 'weekly')
        self.child = self.add(49, 'daily', self.base)

    def add(self, days, tier='', base=None):
        stamp = self.now - dt.timedelta(days=days)
        run = stamp.strftime('%Y%m%dT%H%M%SZ')
        name = module.WEEKLY_PREFIX + tier + '/' + run if tier else prefix(stamp)
        manifest = {
            'run_id': run, 'version': 3 if base else 2, 'format': 'festapp-assets',
            'source_host': module.HOST, 'source_database': 'festapp_rehearsal_20260909220601',
            'encrypted': True, 'storage_extended_attributes': False,
            'consistency': 'online-operational-backup-not-promotion-rpo0',
            'destination': {'bucket': module.BUCKET, 'prefix': name},
            'artifacts': {a: {'bytes': 42, 'sha256': 'a' * 64} for a in module.ASSET_ARTIFACTS},
        }
        if base:
            manifest.update(base_prefix=base, base_asset_sha256='a' * 64)
        self.manifests[name] = manifest
        self.rows.extend({'Path': name + '/' + a, 'Size': 42, 'ModTime': stamp.isoformat()}
                         for a in sorted(module.ASSET_ARTIFACTS | {'manifest.json'}))
        return name

    def plan(self, include=True):
        self.inventory = module.scoped_inventory(self.rows, include)
        evidence = module.plan_cleanup(self.store, self.inventory, self.now, 14, 4, 7)
        evidence['include_weekly'] = include
        return evidence

    def test_latest_three_and_daily_selection_use_time_across_tiers(self):
        day = self.now - dt.timedelta(days=9)
        older = module.WEEKLY_PREFIX + 'weekly/' + day.strftime('%Y%m%dT010000Z')
        newer = prefix(day)
        sets = {older, newer, prefix(self.now), prefix(self.now - dt.timedelta(days=1))}
        keep, remove = module.choose_sets(sets, self.now, retain_all_days=7)
        self.assertIn(newer, keep)
        self.assertEqual(remove, [older])
        keep, remove = module.choose_sets(sets, self.now + dt.timedelta(days=60))
        self.assertEqual(remove, [older])
        self.assertEqual(len(keep), 3)

    def test_multiple_copies_of_same_run_count_as_one_recovery_point(self):
        day = self.now - dt.timedelta(days=50)
        sets = {prefix(day - dt.timedelta(hours=hours)) for hours in (0, 1, 2)}
        sets.add(module.WEEKLY_PREFIX + 'weekly/' + day.strftime('%Y%m%dT%H%M%SZ'))
        keep, remove = module.choose_sets(sets, self.now)
        self.assertEqual(keep, sets)
        self.assertFalse(remove)

    def test_pilot_and_unrelated_paths_never_enter_cleanup(self):
        self.rows.extend({'Path': module.PREFIX + path} for path in
                         ('pilot-v3/daily/20261201T000000Z/manifest.json', 'logs/unrelated'))
        self.assertEqual(self.plan(False)['selected_sets'], 0)
        self.assertEqual(len(self.inventory), 20)
        self.assertEqual(len(self.plan()['selected']), 5)
        self.assertEqual(len(self.inventory), 30)
        with self.assertRaises(ValueError):
            module.Store.delete(self.store, [self.rows[-2]['Path']])

    def test_base_is_only_eligible_in_later_inventory(self):
        evidence = self.plan()
        self.assertEqual(evidence['referenced_bases'], [self.base])
        self.assertEqual({row['Path'].rsplit('/', 1)[0] for row in evidence['selected']}, {self.child})
        with tempfile.TemporaryDirectory() as tmp:
            module.apply_cleanup(self.store, self.inventory, evidence, Path(tmp) / 'receipt.json')
        self.assertEqual(evidence['status'], 'deleted_and_verified')
        self.assertEqual({row['Path'].rsplit('/', 1)[0] for row in self.plan()['selected']}, {self.base})

    def test_morning_asset_only_set_pins_base_without_counting_as_weekly_database_backup(self):
        morning = self.add(46, 'intraday', self.base)
        manifest = self.manifests[morning]
        manifest.update(version=4, capture_points={'database': None})
        del manifest['artifacts']['postgres.dump.age']
        self.rows = [row for row in self.rows if row['Path'] != morning + '/postgres.dump.age']
        evidence = self.plan()
        self.assertIn(self.base, evidence['referenced_bases'])
        self.assertIn(morning + '/manifest.json', {row['Path'] for row in evidence['selected']})
        manifest['capture_points']['database'] = {'started_at': self.now.isoformat()}
        with self.assertRaisesRegex(RuntimeError, 'Invalid weekly-v3 manifest'):
            self.plan()

    def test_incomplete_child_still_pins_base_until_its_manifest_is_absent(self):
        self.rows = [row for row in self.rows if row['Path'] != self.child + '/postgres.dump.age']
        self.assertEqual(self.plan()['selected_sets'], 0)
        self.rows = [row for row in self.rows if row['Path'] != self.child + '/manifest.json']
        self.assertEqual({row['Path'].rsplit('/', 1)[0] for row in self.plan()['selected']}, {self.base})

    def test_manifestless_set_with_an_unexpected_artifact_aborts(self):
        self.rows = [row for row in self.rows if row['Path'] != self.child + '/manifest.json']
        self.rows.append({'Path': self.child + '/unexpected', 'Size': 1})
        with self.assertRaisesRegex(RuntimeError, 'unexpected artifacts'):
            self.plan()

    def test_missing_incomplete_or_untrusted_base_aborts(self):
        manifest = self.manifests[self.child]
        for field, value in [('base_prefix', self.base.replace('weekly-v3', 'pilot-v3')),
                             ('base_prefix', self.base.replace('20261025', '20261024')),
                             ('base_asset_sha256', 'b' * 64)]:
            with self.subTest(field=field, value=value), mock.patch.dict(manifest, {field: value}):
                with self.assertRaises((ValueError, RuntimeError)):
                    self.plan()
        self.rows = [row for row in self.rows if row['Path'] != self.base + '/globals.sql.age']
        with self.assertRaisesRegex(RuntimeError, 'incomplete weekly base'):
            self.plan()

    def test_lock_uses_latest_server_timestamp_and_guard_for_every_tier(self):
        for tier, days in [('weekly', 22), ('daily', 14), ('intraday', 7)]:
            name = self.add(45, tier, self.base if tier != 'weekly' else None)
            for artifact in module.ASSET_ARTIFACTS | {'manifest.json'}:
                with self.subTest(tier=tier, artifact=artifact):
                    row = next(r for r in self.rows if r['Path'] == name + '/' + artifact)
                    boundary = self.now - dt.timedelta(days=days, minutes=5)
                    row['ModTime'] = (boundary + dt.timedelta(seconds=1)).isoformat()
                    evidence = self.plan()
                    self.assertIn(name, evidence['locked_until'])
                    self.assertIn(name, evidence['preserved_sets'])
                    row['ModTime'] = boundary.isoformat().replace('+00:00', 'Z')
                    self.assertNotIn(name, self.plan()['preserved_sets'])
                    row['ModTime'] = (self.now - dt.timedelta(days=45)).isoformat()

    def test_missing_server_timestamp_blocks_cleanup(self):
        self.rows[-1]['ModTime'] = '2026-10-25T00:00:00'
        with self.assertRaisesRegex(ValueError, 'time zone'):
            self.plan()

    def test_new_dependency_aborts_preflight(self):
        evidence = self.plan()
        self.add(48, 'intraday', self.base)
        with tempfile.TemporaryDirectory() as tmp, self.assertRaisesRegex(RuntimeError, 'before deletion'):
            module.apply_cleanup(self.store, self.inventory, evidence, Path(tmp) / 'receipt.json')
        self.store.delete.assert_not_called()

    def test_partial_or_blocked_deletion_cannot_record_success(self):
        for failure in (RuntimeError('blocked'), None):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as tmp:
                evidence = self.plan()
                self.store.delete.side_effect = failure
                path = Path(tmp) / 'receipt.json'
                with self.assertRaises(RuntimeError):
                    module.apply_cleanup(self.store, self.inventory, evidence, path)
                self.assertEqual(json.loads(path.read_text())['status'], 'failed')

    def test_provider_partial_error_in_successful_http_response_is_failure(self):
        self.store.request.side_effect = None
        self.store.request.return_value = (
            f'<DeleteResult xmlns="{module.NS["s"]}"><Error><Code>AccessDenied</Code></Error></DeleteResult>')
        with self.assertRaisesRegex(RuntimeError, 'partial deletion'):
            module.Store.delete(self.store, [self.child + '/manifest.json'])


class RuntimeLogRetentionTest(unittest.TestCase):
    def test_exact_utc_cutoff_missed_runs_and_unknown_paths(self):
        cutoff = dt.datetime(2026, 12, 1, tzinfo=dt.timezone.utc)
        aged = '20261128/20261128T235959Z'
        boundary = '20261201/20261201T000000Z'
        paths = [
            aged + '/runtime-logs.txt.age', boundary + '/runtime-logs.txt.gz.age',
            boundary + '/runtime-logs.txt.age', aged + '/other.age',
            '20261201/20261201T000001Z/runtime-logs.txt.age',
            '20261101/20261102T000000Z/runtime-logs.txt.age',
            '20261131/20261131T000000Z/runtime-logs.txt.age',
            '20261001/20261001T000000Z/unrelated.age',
            '../20261001T000000Z/runtime-logs.txt.age',
            '../' + aged + '/runtime-logs.txt.age',
        ]
        self.assertEqual(logs.candidate_runs([{'Path': p} for p in paths], cutoff), [aged, boundary])

    def test_discovery_is_metadata_free_and_failures_propagate(self):
        with mock.patch.object(subprocess, 'check_output') as listing, mock.patch.object(subprocess, 'run') as run:
            with self.assertRaises(ValueError):
                logs.prune('config', 29, apply=True)
            listing.assert_not_called()
            listing.return_value = b'[]'
            logs.prune('config', 30)
            self.assertEqual(listing.call_args.args[0], [
                'rclone', '--config', 'config', 'lsjson', logs.REMOTE, '--files-only',
                '--recursive', '--fast-list', '--no-modtime', '--no-mimetype',
            ])
            listing.side_effect = subprocess.CalledProcessError(1, 'lsjson')
            with self.assertRaises(subprocess.CalledProcessError):
                logs.prune('config', 30, apply=True)
            run.assert_not_called()
            listing.side_effect = None
            listing.return_value = b'[{"Path":"20200101/20200101T000000Z/runtime-logs.txt.age"}]'
            run.side_effect = subprocess.CalledProcessError(1, 'delete')
            with self.assertRaises(subprocess.CalledProcessError):
                logs.prune('config', 37, apply=True)
            cmd = run.call_args.args[0]
            self.assertTrue(run.call_args.kwargs['check'])
            self.assertNotIn('--dry-run', cmd)
            self.assertEqual(cmd[cmd.index('--min-age') + 1], '37d')

    @unittest.skipUnless(shutil.which('rclone'), 'Local rclone required to compare dry runs')
    def test_local_dry_run_matches_previous_mtime_selection(self):
        real_run = subprocess.run
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(logs, 'REMOTE', tmp):
            now = dt.datetime.now(dt.timezone.utc)
            expected = set()
            for age, mtime_age, name in [(45, 45, logs.ARCHIVES[0]), (31, 31, logs.ARCHIVES[1]),
                                         (32, 29, logs.ARCHIVES[0]), (1, 1, logs.ARCHIVES[1])]:
                run = (now - dt.timedelta(days=age)).strftime('%Y%m%d/%Y%m%dT%H%M%SZ')
                path = Path(tmp, run, name)
                path.parent.mkdir(parents=True)
                path.touch()
                mtime = (now - dt.timedelta(days=mtime_age)).timestamp()
                os.utime(path, (mtime, mtime))
                if mtime_age > 30:
                    expected.add(path)

            def preview(cmd, **kwargs):
                if cmd[3] != 'delete':
                    return real_run(cmd, **kwargs)
                self.assertIn('--dry-run', cmd)
                self.assertTrue(Path(cmd[4]).is_relative_to(tmp))
                result = real_run([*cmd, '--use-json-log'], stderr=subprocess.PIPE, **kwargs)
                for line in result.stderr.splitlines():
                    entry = json.loads(line)
                    if entry.get('msg', '').startswith('Skipped delete as --dry-run'):
                        selected.add(Path(cmd[4], entry['object']))
                return result

            selected = set()
            preview(['rclone', '--config', '/dev/null', 'delete', tmp, '--min-age', '30d',
                     '--rmdirs', '--dry-run'], check=True)
            self.assertEqual(selected, expected)
            selected.clear()
            with mock.patch.object(subprocess, 'run', side_effect=preview):
                logs.prune('/dev/null', 30)
            self.assertEqual(selected, expected)
            self.assertEqual(len(list(Path(tmp).rglob('*.age'))), 4)


if __name__ == '__main__':
    unittest.main()
