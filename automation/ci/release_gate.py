#!/usr/bin/env python3
"""Require successful GitHub CI for the exact canonical source of a web release."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

import grouped

ROOT = Path(__file__).resolve().parents[2]
CANONICAL_RELEASE_FILES = (
    'automation/ci/checks.json', 'automation/ci/release_gate.py',
    'automation/ci/grouped.py',
    'automation/ci/selection.py', 'automation/ci/run.py',
    'automation/ci/telemetry.py', 'automation/ci/resources.py',
    'automation/release/build_receipt.py', 'automation/build_web_bundle.sh',
    'automation/cloudflare_build.sh', 'automation/ci_build.sh',
    'automation/verify_web_build.mjs', 'automation/lib/verify_bundle_entries.mjs',
)


def git(*args):
    return subprocess.check_output(['git', *args], cwd=ROOT, text=True).strip()


# Informational monitors of deployed state. A failing drift check must not block
# the release that repairs the drift.
INFORMATIONAL_CHECKS = {'measurement-runtime-drift'}


def dependency_update(check):
    """GitHub's generated updater creates dependency PRs; it does not test source."""
    run = check.get('_workflow_run') or {}
    actor = run.get('actor') or {}
    return (check.get('name') == 'Dependabot'
            and run.get('path') == 'dynamic/dependabot/dependabot-updates'
            and run.get('event') == 'dynamic'
            and actor.get('login') == 'dependabot[bot]' and actor.get('type') == 'Bot'
            and run.get('head_sha') == check.get('head_sha'))


def scheduled_artifact_storage_monitor(check):
    """Only the repository's scheduled storage monitor, bound to this source."""
    run = check.get('_workflow_run') or {}
    return (check.get('name') == 'cleanup'
            and run.get('path') == '.github/workflows/artifact-retention.yml'
            and run.get('event') == 'schedule'
            and run.get('head_sha') == check.get('head_sha'))


def problems(checks, required, sha, *, grouped_jobs=(), covered_jobs=()):
    latest = {}
    for check in checks:
        if check.get('head_sha') != sha or check.get('app', {}).get('slug') != 'github-actions':
            continue
        if (check['name'] in INFORMATIONAL_CHECKS and check['name'] not in required
                and check.get('_workflow_path') == '.github/workflows/measurement-runtime-drift.yml'):
            continue
        if check['name'] not in required and scheduled_artifact_storage_monitor(check):
            continue
        if check['name'] not in required and dependency_update(check):
            continue
        if check['name'] in grouped_jobs and check['name'] not in required:
            continue
        name = check['name']
        if name not in latest or check['id'] > latest[name]['id']:
            latest[name] = check
    failures = []
    for name in sorted(set(required) | set(latest)):
        check = latest.get(name)
        if check is None:
            failures.append(f'{name}: missing')
        elif check['status'] == 'completed' and check['conclusion'] == 'skipped' and check['id'] in covered_jobs:
            continue
        elif check['status'] != 'completed' or check.get('conclusion') != 'success':
            failures.append(f'{name}: {check["status"]}/{check.get("conclusion")} {check.get("html_url", "")}')
    return failures


def grouped_coverage(checks, groups, sha, repository):
    """Only a successful group can discharge skipped jobs from its exact push attempt."""
    expected = {grouped.check_name(workflow): (workflow, lanes) for workflow, lanes in groups.items()}
    skipped = {check['name'] for check in checks if check.get('head_sha') == sha and
               check.get('app', {}).get('slug') == 'github-actions' and
               check['status'] == 'completed' and check.get('conclusion') == 'skipped'}
    covered = set()
    url = re.compile(r'https://github\.com/' + re.escape(repository) + r'/actions/runs/([1-9]\d*)/job/([1-9]\d*)')
    for check in checks:
        if (check['name'] not in expected or check.get('head_sha') != sha or
                check.get('app', {}).get('slug') != 'github-actions' or
                check['status'] != 'completed' or check.get('conclusion') != 'success'):
            continue
        workflow, lanes = expected[check['name']]
        if not skipped.intersection(lanes):
            continue
        match = url.fullmatch(check.get('details_url') or '')
        if not match or int(match[2]) != check['id']:
            continue
        run_id = int(match[1])
        run = actions_api(repository, f'runs/{run_id}')
        if (run['id'] != run_id or run['head_sha'] != sha or run['event'] != 'push' or
                run['head_branch'] != 'main' or run['run_attempt'] != 1 or
                run['path'] != f'.github/workflows/{workflow}' or
                run['repository']['full_name'].lower() != repository.lower() or
                run['head_repository']['full_name'].lower() != repository.lower()):
            continue
        jobs = actions_api(repository, f'runs/{run_id}/attempts/1/jobs?per_page=100')['jobs']
        bound = {job['name']:job for job in jobs
                 if job.get('run_id') == run_id and job.get('run_attempt') == 1 and job.get('head_sha') == sha}
        if len(bound) != len(jobs):
            continue
        group = bound.get(check['name'])
        if not grouped.complete_job(group) or group['id'] != check['id']:
            continue
        members = [bound.get(lane) for lane in lanes]
        if all(grouped.skipped_lane(job) for job in members):
            covered.update(job['id'] for job in members)
    return covered


def actions_api(repository, endpoint):
    return json.loads(subprocess.check_output(
        ['gh', 'api', f'repos/{repository}/actions/{endpoint}'], cwd=ROOT, text=True))


def identify_informational_workflows(checks, repository):
    """Check-runs lack workflow paths; resolve their suite via Actions runs.

    Missing metadata or unavailable lookup fails closed: the check still blocks.
    """
    runs_by_suite = {}
    for check in checks:
        if check.get('name') not in INFORMATIONAL_CHECKS | {'Dependabot', 'cleanup'}:
            continue
        check['_workflow_path'] = None
        check['_workflow_run'] = None
        suite = check.get('check_suite', {}).get('id')
        if not isinstance(suite, int):
            continue
        if suite not in runs_by_suite:
            runs_by_suite[suite] = None
            try:
                data = json.loads(subprocess.check_output(['gh', 'api',
                    f'repos/{repository}/actions/runs?check_suite_id={suite}&per_page=100'],
                    cwd=ROOT, text=True, stderr=subprocess.DEVNULL))
                runs = [r for r in data['workflow_runs'] if r.get('check_suite_id') == suite]
                if len(runs) == 1:
                    runs_by_suite[suite] = runs[0]
            except (subprocess.CalledProcessError, OSError, ValueError, KeyError):
                pass
        check['_workflow_run'] = runs_by_suite[suite]
        check['_workflow_path'] = (runs_by_suite[suite] or {}).get('path')


def release_source():
    metadata = json.loads((ROOT / 'automation/tenant-overlay.json').read_text())
    sha = metadata['baseMainSha']
    if not re.fullmatch(r'[0-9a-f]{40}', sha):
        raise RuntimeError('Invalid canonical baseMainSha')
    subprocess.run(['git', 'merge-base', '--is-ancestor', sha, 'HEAD'], cwd=ROOT, check=True)
    if git('status', '--porcelain', '--untracked-files=normal'):
        raise RuntimeError('Release requires a clean checkout, including untracked source files')
    # The tenant cannot weaken the required job set or the gate itself.
    for name in CANONICAL_RELEASE_FILES:
        if subprocess.check_output(['git', 'show', f'{sha}:{name}'], cwd=ROOT) != (ROOT / name).read_bytes():
            raise RuntimeError(f'Release gate must match canonical main: {name}')
    return sha


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source-sha', help='Inspect a main commit before preparing its tenant overlay')
    args = parser.parse_args()
    sha = args.source_sha or release_source()
    if not re.fullmatch(r'[0-9a-f]{40}', sha):
        raise RuntimeError('A full source SHA is required')
    repository = json.loads(subprocess.check_output(
        ['gh', 'repo', 'view', '--json', 'nameWithOwner'], cwd=ROOT, text=True))['nameWithOwner']
    pages = json.loads(subprocess.check_output(['gh', 'api', '--paginate', '--slurp',
        f'repos/{repository}/commits/{sha}/check-runs?per_page=100'], cwd=ROOT, text=True))
    checks = [check for page in pages for check in page['check_runs']]
    identify_informational_workflows(checks, repository)
    contract = json.loads((ROOT / 'automation/ci/checks.json').read_text())
    groups = grouped.lanes_by_workflow(contract)
    covered = grouped_coverage(checks, groups, sha, repository)
    required = contract['jobs']
    failures = problems(checks, required, sha, grouped_jobs={grouped.check_name(workflow) for workflow in groups},
                        covered_jobs=covered)
    if failures:
        raise RuntimeError('Release blocked: CI is not green for ' + sha + '\n' + '\n'.join(failures))
    print(f'Release CI passed: {len(required)} required jobs at {sha}')


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, subprocess.CalledProcessError, OSError, ValueError, KeyError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
