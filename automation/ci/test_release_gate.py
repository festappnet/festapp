"""Release admission: actual CLI/git boundary plus check-run policy cases."""
import json
import copy
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import release_gate as gate

SHA = 'a' * 40


def check(name, conclusion='success', status='completed', id=1, sha=SHA):
    return dict(name=name, conclusion=conclusion, status=status, id=id,
                head_sha=sha, app={'slug': 'github-actions'})


class CheckPolicyTest(unittest.TestCase):
    def test_group_only_covers_its_exact_skipped_jobs(self):
        repository = 'fixture/repo'
        workflow = 'checks.yml'
        name = gate.grouped.check_name(workflow)
        groups = {workflow: ['a', 'b']}
        group_check = {**check(name, id=10),
                       'details_url': f'https://github.com/{repository}/actions/runs/50/job/10'}
        run = dict(id=50, head_sha=SHA, event='push', head_branch='main', run_attempt=1,
                   path=f'.github/workflows/{workflow}',
                   repository={'full_name':repository}, head_repository={'full_name':repository})
        binding = dict(run_id=50, head_sha=SHA, run_attempt=1, status='completed')
        group = dict(binding, name=name, id=10, conclusion='success',
                     steps=[{'name':gate.grouped.MARKER, 'conclusion':'success'}])
        a = dict(binding, name='a', id=11, conclusion='skipped', steps=[])
        b = dict(binding, name='b', id=12, conclusion='skipped', steps=[])
        checks = [group_check, check('a', 'skipped', id=11), check('b', 'skipped', id=12)]

        def verify(run_metadata, jobs):
            with patch.object(gate, 'actions_api', side_effect=[run_metadata, {'jobs':jobs}]):
                return gate.grouped_coverage(checks, groups, SHA, repository)

        covered = verify(run, [group, a, b])
        self.assertEqual(covered, {11, 12})
        self.assertEqual(gate.problems(checks, ['a', 'b'], SHA, grouped_jobs=[name], covered_jobs=covered), [])
        for outcome in ('failure', 'skipped', None):
            latest = [*checks, check('a', outcome, id=20)]
            self.assertTrue(gate.problems(latest, ['a', 'b'], SHA, grouped_jobs=[name], covered_jobs=covered))
        for metadata in ({**run, 'run_attempt':2}, {**run, 'head_sha':'b'*40},
                         {**run, 'path':'.github/workflows/other.yml'}, {**run, 'event':'workflow_dispatch'}):
            self.assertFalse(verify(metadata, [group, a, b]))
        for jobs in ([{**group, 'steps':[]}, a, b], [group, a],
                     [group, {**a, 'run_attempt':2}, b], [group, a, {**b, 'conclusion':'failure'}]):
            self.assertFalse(verify(run, jobs))

    def test_incomplete_group_leaves_the_ordinary_checks_required(self):
        name = gate.grouped.check_name('checks.yml')
        self.assertFalse(gate.problems([check(name, 'failure'), check('a')], ['a'], SHA, grouped_jobs=[name]))
        self.assertTrue(gate.problems([check(name), check('a', 'skipped')], ['a'], SHA, grouped_jobs=[name]))

    def test_every_required_job_must_succeed(self):
        self.assertEqual(gate.problems([check('a'), check('b')], ['a', 'b'], SHA), [])
        for outcome in ['failure', 'cancelled', 'skipped', 'neutral', 'timed_out', None]:
            with self.subTest(outcome=outcome):
                self.assertTrue(gate.problems([check('a', outcome)], ['a'], SHA))

    def test_missing_pending_and_wrong_head_are_not_passes(self):
        for checks in [[], [check('a', status='in_progress')], [check('a', sha='b'*40)]]:
            self.assertTrue(gate.problems(checks, ['a'], SHA))

    def test_latest_rerun_wins_even_if_older_attempt_passed(self):
        self.assertTrue(gate.problems([check('a'), check('a', 'failure', id=2)], ['a'], SHA))
        self.assertFalse(gate.problems([check('a', 'failure'), check('a', id=2)], ['a'], SHA))

    def test_unlisted_failed_check_also_blocks(self):
        self.assertTrue(gate.problems([check('a'), check('new-job', 'failure')], ['a'], SHA))

    def test_failed_runtime_drift_monitor_does_not_block_its_repair(self):
        drift = check('measurement-runtime-drift', 'failure')
        self.assertTrue(gate.problems([check('a'), drift], ['a'], SHA))
        drift['_workflow_path'] = '.github/workflows/other.yml'
        self.assertTrue(gate.problems([check('a'), drift], ['a'], SHA))
        drift['_workflow_path'] = '.github/workflows/measurement-runtime-drift.yml'
        self.assertEqual(gate.problems([check('a'), drift], ['a'], SHA), [])
        self.assertTrue(gate.problems([check('a'), drift], ['a', 'measurement-runtime-drift'], SHA))

    def test_workflow_identity_comes_from_matching_suite(self):
        drift = check('measurement-runtime-drift', 'failure')
        drift['check_suite'] = {'id': 42}
        for path, expected in [('.github/workflows/other.yml', True),
                               ('.github/workflows/measurement-runtime-drift.yml', False)]:
            with patch.object(gate.subprocess, 'check_output', return_value=json.dumps({
                    'workflow_runs': [{'check_suite_id': 42, 'path': path}]})):
                gate.identify_informational_workflows([drift], 'fixture/repo')
            self.assertEqual(bool(gate.problems([drift], [], SHA)), expected)

    def test_scheduled_artifact_storage_monitor_requires_exact_provenance(self):
        monitor = check('cleanup', 'failure')
        monitor['check_suite'] = {'id': 42}
        run = dict(check_suite_id=42, path='.github/workflows/artifact-retention.yml',
                   event='schedule', head_sha=SHA)
        def resolve(value):
            with patch.object(gate.subprocess, 'check_output', return_value=json.dumps(
                    {'workflow_runs': [value]})):
                gate.identify_informational_workflows([monitor], 'fixture/repo')
        self.assertTrue(gate.problems([check('a'), monitor], ['a'], SHA))
        resolve(run)
        self.assertEqual(gate.problems([check('a'), monitor], ['a'], SHA), [])
        self.assertTrue(gate.problems([monitor], ['a'], SHA))
        self.assertTrue(gate.problems([monitor], ['cleanup'], SHA))
        for field, value in [('path', '.github/workflows/other.yml'),
                             ('event', 'push'), ('event', 'workflow_dispatch'),
                             ('head_sha', 'b' * 40), ('check_suite_id', 99)]:
            with self.subTest(field=field, value=value):
                resolve({**run, field: value})
                self.assertTrue(gate.problems([check('a'), monitor], ['a'], SHA))
        with patch.object(gate.subprocess, 'check_output', side_effect=OSError('unavailable')):
            gate.identify_informational_workflows([monitor], 'fixture/repo')
        self.assertTrue(gate.problems([check('a'), monitor], ['a'], SHA))

    def test_other_app_cannot_supply_missing_github_job(self):
        fake = check('a')
        fake['app'] = {'slug': 'unrelated'}
        self.assertTrue(gate.problems([fake], ['a'], SHA))

    def test_generated_dependency_updater_is_not_source_ci(self):
        bot = check('Dependabot', 'failure')
        bot['check_suite'] = {'id': 42}
        run = dict(check_suite_id=42, path='dynamic/dependabot/dependabot-updates',
                   event='dynamic', head_sha=SHA,
                   actor={'login': 'dependabot[bot]', 'type': 'Bot'})
        self.assertTrue(gate.problems([check('a'), bot], ['a'], SHA))
        with patch.object(gate.subprocess, 'check_output', return_value=json.dumps({'workflow_runs': [run]})):
            gate.identify_informational_workflows([bot], 'fixture/repo')
        self.assertEqual(gate.problems([check('a'), bot], ['a'], SHA), [])
        self.assertTrue(gate.problems([bot], ['a'], SHA))
        self.assertTrue(gate.problems([bot], ['Dependabot'], SHA))

        for field, replacement in [
            ('path', '.github/workflows/security-audit.yml'), ('event', 'push'),
            ('head_sha', 'b' * 40), ('actor', {'login': 'other[bot]', 'type': 'Bot'}),
            ('actor', {'login': 'dependabot[bot]', 'type': 'User'}),
        ]:
            with self.subTest(field=field, replacement=replacement):
                altered = {**copy.deepcopy(run), field: replacement}
                with patch.object(gate.subprocess, 'check_output', return_value=json.dumps({'workflow_runs': [altered]})):
                    gate.identify_informational_workflows([bot], 'fixture/repo')
                self.assertTrue(gate.problems([check('a'), bot], ['a'], SHA))

    def test_dependency_updater_lookup_failure_remains_blocking(self):
        bot = check('Dependabot', 'failure')
        bot['check_suite'] = {'id': 42}
        bot['_workflow_run'] = {'path': 'stale lookup'}
        with patch.object(gate.subprocess, 'check_output', side_effect=OSError('unavailable')):
            gate.identify_informational_workflows([bot], 'fixture/repo')
        self.assertTrue(gate.problems([bot], [], SHA))
        self.assertIsNone(bot['_workflow_run'])


class ReleaseCliTest(unittest.TestCase):
    def test_real_git_source_binding_and_prebuilt_deploy_failure_boundary(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'automation/ci').mkdir(parents=True)
            for name in [*gate.CANONICAL_RELEASE_FILES, 'automation/deploy_direct.sh']:
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_bytes((gate.ROOT / name).read_bytes())
            (root / 'automation/ci/checks.json').write_text(json.dumps({'jobs': {'seat-checkout': {}}}))
            def git(*args):
                return subprocess.check_output(['git', *args], cwd=root, text=True, stderr=subprocess.DEVNULL).strip()
            git('init', '-q')
            git('config', 'user.email', 'test@example.invalid')
            git('config', 'user.name', 'Release fixture')
            (root / '.gitignore').write_text('/bin/\n/checks.json\n/upload-must-not-run\n__pycache__/\n')
            git('add', '.')
            git('commit', '-qm', 'canonical source')
            sha = git('rev-parse', 'HEAD')
            (root / 'automation/tenant-overlay.json').write_text(json.dumps({'baseMainSha': sha}))
            git('add', '.')
            git('commit', '-qm', 'tenant overlay')
            with patch.object(gate, 'ROOT', root):
                self.assertEqual(gate.release_source(), sha)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            fake_gh = bin_dir / 'gh'
            fake_gh.write_text('#!/usr/bin/env python3\nimport json,sys\nfrom pathlib import Path\nprint(json.dumps({"nameWithOwner":"fixture/repo"}) if sys.argv[1]=="repo" else Path("checks.json").read_text())\n')
            fake_gh.chmod(0o755)
            marker = root / 'upload-must-not-run'
            fake_pnpm = bin_dir / 'pnpm'
            fake_pnpm.write_text('#!/bin/sh\ntouch "'+str(marker)+'"\nexit 99\n')
            fake_pnpm.chmod(0o755)
            env = {**os.environ, 'PATH': str(bin_dir)+os.pathsep+os.environ['PATH']}
            response = root / 'checks.json'
            response.write_text(json.dumps([{'check_runs': [check('seat-checkout', sha=sha)]}]))
            command = ['python3', 'automation/ci/release_gate.py']
            result = subprocess.run(command, cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            (root / 'uncommitted-source.js').write_text('new source')
            result = subprocess.run(command, cwd=root, env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('clean checkout', result.stderr)
            (root / 'uncommitted-source.js').unlink()
            response.write_text(json.dumps([{'check_runs': [check('seat-checkout', 'failure', sha=sha)]}]))
            result = subprocess.run(['bash', 'automation/deploy_direct.sh', '--skip-build', '--wrangler-oauth'], cwd=root, env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('Release blocked: CI is not green', result.stderr)
            self.assertFalse(marker.exists())
            # A tenant cannot weaken its required job set after source admission.
            (root / 'automation/ci/checks.json').write_text('{"jobs": {}}')
            git('add', 'automation/ci/checks.json')
            git('commit', '-qm', 'forged tenant policy')
            with patch.object(gate, 'ROOT', root):
                with self.assertRaisesRegex(RuntimeError, 'match canonical main'):
                    gate.release_source()


if __name__ == '__main__':
    unittest.main()
