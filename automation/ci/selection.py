#!/usr/bin/env python3
"""Reuse main CI only when the complete conservative lane input tree matches."""
import argparse
from datetime import datetime, timedelta, timezone
import fnmatch
from functools import lru_cache
import hashlib
import json
import io
import platform
import re
import zipfile
import os
from pathlib import Path
import subprocess
import sys
import time
import signal
from concurrent.futures import ThreadPoolExecutor
from contextvars import ContextVar, copy_context
from contextlib import contextmanager

import grouped

ROOT = Path(__file__).resolve().parents[2]
POLICY = 'automation/ci/checks.json'
ACTIVE_RUN_STATUSES = {'queued', 'in_progress', 'requested', 'waiting', 'pending'}


LOOKUP = ContextVar('ci_lookup', default=None)


class BudgetExpired(TimeoutError):
    pass


class EvidenceArtifactMissing(ValueError):
    pass


def timestamp(value):
    result = datetime.fromisoformat(value.replace('Z', '+00:00'))
    if result.tzinfo is None:
        raise ValueError('GitHub timestamp has no timezone')
    return result


def evidence_window(policy, now=None):
    days = policy['reusePolicy']['maxAgeDays']
    if type(days) is not int or not 1 <= days <= 90:
        raise ValueError('CI evidence retention must be between 1 and 90 days')
    now = now or datetime.now(timezone.utc)
    return now - timedelta(days=days), now


def recent_execution(job, cutoff, now):
    return cutoff <= timestamp(job['completed_at']) <= now


def candidate_runs(repository, workflow):
    page = 1
    while True:
        endpoint = f'actions/workflows/{workflow}/runs?per_page=100'
        if page > 1:
            endpoint += f'&page={page}'
        runs = api(repository, endpoint)['workflow_runs']
        yield from sorted(runs, key=lambda run: (run['run_number'], run['run_attempt']), reverse=True)
        if len(runs) < 100:
            return
        page += 1


@contextmanager
def lookup(seconds=20):
    started = time.monotonic()
    token = LOOKUP.set({'started':started, 'deadline':started+seconds, 'cache':{},
                        'apiCalls':0, 'candidates':0, 'downloadedBytes':0})
    try:
        yield LOOKUP.get()
    finally:
        LOOKUP.reset(token)


def lookup_metrics(state):
    return {**{key:state[key] for key in ('apiCalls', 'candidates', 'downloadedBytes')},
            'seconds':round(time.monotonic()-state['started'],3)}


def command(argv):
    state=LOOKUP.get()
    remaining=state['deadline']-time.monotonic() if state else 20
    if remaining <= 0: raise BudgetExpired('Selector budget exhausted')
    # Kill the entire owned group, including gh credential/fetch subprocesses.
    process=subprocess.Popen(argv,cwd=ROOT,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,start_new_session=True)
    try:
        output,_=process.communicate(timeout=remaining)
    except subprocess.TimeoutExpired:
        os.killpg(process.pid,signal.SIGKILL)
        process.communicate()
        raise BudgetExpired('Selector network/process budget exhausted') from None
    if process.returncode: raise subprocess.CalledProcessError(process.returncode,argv)
    return output


def cached(key, compute):
    state=LOOKUP.get()
    if state is None: return compute()
    if time.monotonic()>=state['deadline']: raise BudgetExpired('Selector budget exhausted')
    if key not in state['cache']: state['cache'][key]=compute()
    return state['cache'][key]


def git(*args):
    # Only immutable content is cached. Refs, ancestry and run status are fresh.
    return command(['git', *args])


def api(repository, endpoint, paginate=False):
    state=LOOKUP.get()
    if state is not None: state['apiCalls']+=1
    return json.loads(command(['gh', 'api', *(['--paginate', '--slurp'] if paginate else []),
                              f'repos/{repository}' + (f'/{endpoint}' if endpoint else '')]))


def repository_identity(repository):
    # The current GitHub workflow already provides the numeric repository ID.
    # Run, head repository and artifact bindings are checked against it.
    if os.environ.get('GITHUB_ACTIONS') == 'true' and repository == os.environ.get('GITHUB_REPOSITORY'):
        repository_id = os.environ.get('GITHUB_REPOSITORY_ID', '')
        if re.fullmatch(r'[1-9][0-9]*', repository_id):
            return int(repository_id)
    return api(repository, '')['id']


def owners(path, contract):
    return cached(('owners',id(contract),path),lambda:_owners(path,contract))


def known_tests(contract):
    return cached(('known-tests',id(contract)),lambda:set(contract['knownTestInputs']))


def lane_inputs(lane):
    yield from lane.get('inputs', [])
    for group in lane.get('inputGroups', []):
        yield from group['inputs']


@lru_cache(maxsize=256)
def _glob_matcher(patterns):
    # Each translated glob is independently end-anchored. Like fnmatch, normalize
    # both sides and match from the start, including slashes and newlines.
    expression = '|'.join(fnmatch.translate(os.path.normcase(p)) for p in patterns)
    return re.compile(expression or r'(?!)').match


def _lane_matchers(contract):
    return {name: (_glob_matcher(tuple(lane_inputs(lane))),
                   _glob_matcher(tuple(lane.get('excludeInputs', ()))))
            for name, lane in contract['jobs'].items()}


def _owners(path, contract):
    # The same map governs local affected selection and hosted input digests.
    if (path.startswith(('automation/ci/', '.github/workflows/', '.github/actions/')) or
            (path.endswith(('_test.sql', '.test.js', '.test.mjs', '_test.ts', '_test.dart'))
             and path not in known_tests(contract))):
        return set(contract['jobs'])
    path = os.path.normcase(path)
    matchers = cached(('lane-matchers', id(contract)), lambda: _lane_matchers(contract))
    matches = {name for name, (match, exclude) in matchers.items()
               if match(path) and not exclude(path)}
    if matches:
        return matches
    if _glob_matcher(tuple(contract.get('independentInputs', ())))(path):
        return set()
    return set(contract['jobs'])


def tree(sha):
    return cached(('tree',str(ROOT),sha),lambda:git('ls-tree','-r','-z',sha).split(b'\0'))


def unit_owners(path, lane, policy):
    return cached(('unit-owners',id(policy),lane,path),lambda:_unit_owners(path,lane,policy))


def _unit_owners(path, lane, policy):
    if lane not in owners(path,policy): return set()
    units=policy['jobs'][lane]['steps']
    # Unknown inputs and CI changes invalidate every unit, even with a fine map.
    if (path.startswith(('automation/ci/','.github/workflows/','.github/actions/')) or
            (path.endswith(('_test.sql','.test.js','.test.mjs','_test.ts','_test.dart')) and path not in known_tests(policy))):
        return set(units)
    job = policy['jobs'][lane]
    path = os.path.normcase(path)

    def matches_inputs(patterns):
        return _glob_matcher(tuple(patterns))(path)

    def group_owners(group):
        inputs = group['inputs']
        matched = {unit for unit in group['steps']
                   if matches_inputs(policy['steps'][unit].get('inputs', inputs))}
        return matched or set(group['steps'])

    if 'inputGroups' not in job:
        return group_owners(job)
    matches = set()
    for group in job['inputGroups']:
        if matches_inputs(group['inputs']):
            matches.update(group_owners(group))
    return matches or set(units)


def policy_inputs(lane, policy, unit=None):
    """Hash the executed contract, not unrelated test-list edits.

    Shared policy fields stay conservative. Steps include the environment
    dependency closure; a sibling command is not an input to an independent
    unit. The actual files are still classified and hashed separately.
    """
    def compute():
        units=set(policy['jobs'][lane]['steps'])
        selected={unit} if unit else set(units)
        while True:
            expanded=selected|{dep for name in selected for dep in
                policy['steps'][name].get('requires',policy['steps'][name].get('after',[])) if dep in units}
            if expanded==selected: break
            selected=expanded
        result={key:value for key,value in policy.items() if key not in ('jobs','steps','knownTestInputs')}
        job = policy['jobs'][lane]
        result['job'] = {key: value for key, value in job.items() if key != 'steps'}
        if unit is not None and 'inputGroups' in job:
            result['job']['inputGroups'] = [
                {**group, 'steps': sorted(selected.intersection(group['steps']))}
                for group in job['inputGroups'] if selected.intersection(group['steps'])
            ]
        result['steps']={name:{**policy['steps'][name],
            'after':[dep for dep in policy['steps'][name].get('after',[]) if dep in units]}
            for name in sorted(selected)}
        result['inventory']=[path for path in policy['knownTestInputs'] if
            (lane in owners(path,policy) if unit is None else unit in unit_owners(path,lane,policy))]
        return json.dumps(result,sort_keys=True,separators=(',',':')).encode()
    return cached(('policy-inputs',id(policy),lane,unit),compute)


def source_policy(sha):
    return cached(('source-policy',str(ROOT),sha),lambda:json.loads(git('show',f'{sha}:{POLICY}')))


def projected_entry(entry, projections):
    header,path=entry.split(b'\t',1)
    rule=projections.get(path.decode())
    if not rule: return entry
    mode,kind,oid=header.split()
    if kind!=b'blob': return entry
    content=cached(('blob',str(ROOT),oid),lambda:git('cat-file','blob',oid.decode()))
    try:
        text=content.decode()
        if rule=='package-version':
            package=json.loads(text)
            if not isinstance(package,dict) or not isinstance(package.get('version'),str) or not re.fullmatch(r'\d+\.\d+\.\d+(?:\+\d+)?',package['version']): return entry
            matches=list(re.finditer(r'(?m)^  "version": "(\d+\.\d+\.\d+(?:\+\d+)?)",?\r?$',text))
            if len(matches)!=1 or matches[0][1]!=package['version']: return entry
            # Preserve all other bytes, including conditional export key order.
            start,end=matches[0].span(1)
            content=(text[:start]+'<app-version>'+text[end:]).encode()
        elif rule in ('generated-web-version','html-build-version'):
            pattern=(r"\A// Auto-generated by automation/configure_version\.js\nexport const APP_VERSION = '(\d+\.\d+\.\d+\+\d+)';\n?\Z"
                     if rule=='generated-web-version' else r'window\.__FESTAPP_BUILD_VERSION__ = "(\d+\.\d+\.\d+\+\d+)";')
            matches=list(re.finditer(pattern,text))
            if len(matches)!=1: return entry
            start,end=matches[0].span(1)
            content=(text[:start]+'<app-version>'+text[end:]).encode()
        else: raise ValueError('Unknown CI input projection: '+rule)
    except (UnicodeError,json.JSONDecodeError):
        return entry
    return mode+b' '+kind+b' '+hashlib.sha256(content).hexdigest().encode()+b'\t'+path


def fingerprint_entries(sha, lane, policy):
    """Classify a Git tree once for the lane and all its units."""
    def compute():
        entries = {unit: [] for unit in policy['jobs'][lane]['steps']}
        entries[None] = []
        for entry in tree(sha):
            if not entry:
                continue
            path = entry.split(b'\t', 1)[1].decode('utf-8')
            if path == POLICY or lane not in owners(path, policy):
                continue
            entries[None].append((path, entry))
            for unit in unit_owners(path, lane, policy):
                entries[unit].append((path, entry))
        return entries
    return cached(('fingerprint-entries', str(ROOT), sha, lane, id(policy)), compute)


def unit_entries(sha, lane, policy, unit):
    projections = policy['steps'][unit].get('inputProjections', {}) if unit else {}
    for path, entry in fingerprint_entries(sha, lane, policy)[unit]:
        yield path, projected_entry(entry, projections) if path in projections else entry


def fingerprint(sha, lane, policy, unit=None):
    def compute():
        digest = hashlib.sha256(policy_inputs(lane, policy, unit) + b'\0')
        for _, entry in unit_entries(sha, lane, policy, unit):
            digest.update(entry + b'\0')
        return digest.hexdigest()
    # Registry objects are stable for this lookup, as in policy_inputs and
    # fingerprint_entries. A cache key need not reserialize the registry.
    key=('fingerprint',str(ROOT),sha,lane,unit,id(policy))
    return cached(key,compute)


def definition(sha):
    """Trust the complete evidence producer, selector and workflow definitions."""
    # The policy's relevant commands, inventory and inputs are authenticated in
    # each fingerprint. Keep every executable evidence producer/workflow here.
    def compute():
        entries=git('ls-tree','-r','-z',sha,'automation/ci','.github/workflows','.github/actions','automation/test_ci.sh').split(b'\0')
        return hashlib.sha256(b'\0'.join(entry for entry in entries if entry and
            entry.split(b'\t',1)[1].decode()!=POLICY)).hexdigest()
    return cached(('definition',str(ROOT),sha),compute)


def toolchain(lane, contract):
    return {**{key: os.environ.get(key) for key in
               ('RUNNER_OS', 'RUNNER_ARCH', 'ImageOS', 'ImageVersion')},
            'node': contract['jobs'][lane]['node'], 'pnpm': '11.24.0',
            'python': platform.python_version()}


def compatible_toolchain(recorded, expected):
    # ImageVersion is the host fleet's opaque build ID, not a pinned runtime.
    # Keep it in the audit receipt; reuse requires the same OS family, CPU and
    # every declared runtime version. Source/locks bind SDKs and container pins.
    return (isinstance(recorded,dict) and set(recorded)==set(expected) and
            all(isinstance(value,str) and value for value in [*recorded.values(),*expected.values()]) and
            all(recorded[key]==value for key,value in expected.items() if key!='ImageVersion'))


def ensure_commit(sha):
    return cached(('commit',sha),lambda:_ensure_commit(sha))


def _ensure_commit(sha):
    if not re.fullmatch('[0-9a-f]{40}', sha):
        raise ValueError('Invalid checkout SHA')
    try:
        git('cat-file', '-e', sha + '^{commit}')
    except subprocess.CalledProcessError:
        git('fetch', '--no-tags', 'origin', sha)


def read_artifact(repository, run, lane):
    artifacts = api(repository, f'actions/runs/{run["id"]}/artifacts?per_page=100')['artifacts']
    matches = [a for a in artifacts if a['name'] == f'ci-{lane}-{run["run_attempt"]}']
    if not matches:
        raise EvidenceArtifactMissing('Execution artifact no longer available')
    if len(matches) != 1:
        raise ValueError('Ambiguous execution artifact')
    return read_execution_archive(repository, run, lane, matches[0])


def read_execution_archive(repository, run, lane, artifact):
    if artifact['name'] != f'ci-{lane}-{run["run_attempt"]}':
        raise ValueError('Artifact name does not bind the lane and attempt')
    binding = artifact['workflow_run']
    if (artifact.get('size_in_bytes', 0) > 100_000_000 or binding['id'] != run['id'] or
            binding['repository_id'] != run['repository']['id'] or
            binding['head_repository_id'] != run['head_repository']['id'] or
            binding['head_sha'] != run['head_sha']):
        raise ValueError('Foreign or expired artifact')
    if artifact['expired'] or (artifact.get('expires_at') and timestamp(artifact['expires_at']) <= datetime.now(timezone.utc)):
        raise EvidenceArtifactMissing('Execution artifact expired')
    expected_digest=artifact['digest']
    if not re.fullmatch('sha256:[0-9a-f]{64}',expected_digest): raise ValueError('Invalid artifact digest')
    local=None
    if os.environ.get('GITHUB_ACTIONS')=='true':
        directory=Path.home()/'.cache/festapp-ci/evidence'
        directory.mkdir(parents=True,exist_ok=True)
        local=directory/(expected_digest.split(':')[1]+'.zip')
    if local is not None and local.is_file():
        archive=local.read_bytes()
    else:
        archive=command(['gh','api',f'repos/{repository}/actions/artifacts/{artifact["id"]}/zip'])
        state=LOOKUP.get()
        if state is not None:
            state['apiCalls']+=1;state['downloadedBytes']+=len(archive)
    if len(archive)>100_000_000: raise ValueError('Oversized execution archive')
    if artifact['digest'] != 'sha256:' + hashlib.sha256(archive).hexdigest():
        raise ValueError('Artifact digest mismatch')
    if local is not None and not local.exists(): local.write_bytes(archive)
    # Never extract untrusted zip paths. Only one bounded JSON receipt is read.
    with zipfile.ZipFile(io.BytesIO(archive)) as bundle:
        receipts = [entry for entry in bundle.infolist() if entry.filename.endswith('/receipt.json')
                    or entry.filename == 'receipt.json']
        if len(receipts) != 1 or receipts[0].file_size > 2_000_000:
            raise ValueError('Invalid receipt archive')
        receipt=json.loads(bundle.read(receipts[0]))
        return receipt, {'id':artifact['id'],'digest':artifact['digest']}


def verify_execution(receipt, run, job, lane, current, repository_id, contract, policy, trusted, unit=None):
    evidence=receipt['execution']
    source=evidence['checkoutSha']
    ensure_commit(source)
    original=source_policy(source)
    expected=set(original['jobs'][lane]['steps'])
    rows=receipt['units']
    if unit is None and evidence['inputSha256']!=current:
        raise ValueError('Aggregate inputs changed')
    if (evidence['schemaVersion'] != 2 or evidence['state'] != 'executed' or
            not receipt['complete'] or receipt['dirty'] or not receipt['inputsUnchanged'] or
            receipt['selectedJobs'] != [lane] or evidence['repositoryId'] != repository_id or
            evidence['runId'] != run['id'] or evidence['attempt'] != run['run_attempt'] or
            evidence['jobId'] != job['id'] or evidence['lane'] != lane or
            evidence['event'] != run['event'] or evidence['workflow'] != run['path'] or
            evidence['definition'] != trusted or definition(source) != trusted or
            evidence['tree'] != git('rev-parse',source+'^{tree}').decode().strip() or
            not compatible_toolchain(evidence['toolchain'],toolchain(lane,original)) or
            not compatible_toolchain(evidence['toolchain'],toolchain(lane,contract)) or
            not all(evidence['toolchain'].get(k) for k in ('RUNNER_OS','RUNNER_ARCH','ImageOS','ImageVersion')) or
            evidence['inventory'] != original['knownTestInputs'] or
            evidence['inputSha256'] != fingerprint(source,lane,original) or set(rows) != expected or
            not all(row['status']=='PASS' and row['state'] in ('executed','reused') for row in rows.values())):
        raise ValueError('Execution receipt does not attest these inputs')
    for name,row in rows.items():
        if row['inputSha256']!=fingerprint(source,lane,original,name):
            raise ValueError('Incomplete aggregate unit fingerprints')
        if row['state']=='reused':
            origin=row['origin']
            if (origin['inputSha256']!=row['inputSha256'] or
                    not re.fullmatch('[0-9a-f]{40}',origin['source']) or
                    not re.fullmatch('sha256:[0-9a-f]{64}',origin['artifact']['digest']) or
                    not all(isinstance(origin[key],int) and origin[key]>0 for key in ('runId','attempt','jobId'))):
                raise ValueError('Incomplete aggregate origin')
    targets=[unit] if unit else expected
    for name in targets:
        row=rows[name]
        wanted=current if unit else fingerprint(source,lane,policy,name)
        if row['state']!='executed' or row['inputSha256']!=wanted or fingerprint(source,lane,original,name)!=wanted:
            raise ValueError('Unit has no direct matching execution')
    cached(('checkout',source,run['id'],run['run_attempt']),lambda:validate_checkout(source,run))
    return source


def validate_checkout(source, run):
    if run['event'] == 'pull_request':
        parents = git('show', '-s', '--format=%P', source).decode().split()
        if len(parents) != 2 or parents[1] != run['head_sha']:
            raise ValueError('PR receipt is not its tested merge checkout')
        git('merge-base', '--is-ancestor', parents[0], 'origin/main')
        merged = git('merge-tree', '--write-tree', *parents).decode().strip()
        if merged != git('rev-parse', source + '^{tree}').decode().strip():
            raise ValueError('PR receipt differs from the merge result')
    else:
        if source != run['head_sha'] or run['head_branch'] != 'main':
            raise ValueError('Main execution checkout mismatch')
        git('merge-base', '--is-ancestor', source, 'origin/main')


def attempt_jobs(repository, run):
    return api(repository, f'actions/runs/{run["id"]}/attempts/{run["run_attempt"]}/jobs?per_page=100')['jobs']


def lane_job(repository, run, lane, *, allow_missing=False, jobs=None):
    if jobs is None:
        jobs = attempt_jobs(repository, run)
    matches=[job for job in jobs if job['name']==lane]
    if not matches and allow_missing:
        return None
    if len(matches)!=1: raise ValueError('Execution job identity unavailable')
    job=matches[0]
    if job['run_id'] != run['id'] or job['run_attempt'] != run['run_attempt']:
        raise ValueError('Lane job belongs to a different run or attempt')
    return job


def cancelled_run(run):
    return run['status'] == 'completed' and run['conclusion'] == 'cancelled'


def run_has_jobs(run):
    return (run['status'] in ACTIVE_RUN_STATUSES and run['conclusion'] is None or
            run['status'] == 'completed' and run['conclusion'] in ('success', 'failure', 'skipped', 'cancelled'))


def cancelled_before_runner(job, jobs):
    if job is None:
        # A workflow replaced while waiting for concurrency has no attempt jobs.
        return jobs == []
    return (job['status'] == 'completed' and
            job['conclusion'] in ('cancelled', 'skipped') and job['steps'] == [] and
            job.get('runner_id', -1) in (None, 0) and job.get('runner_name', '-') in (None, ''))


def ignored_cancellation_phase(run, job, jobs, trusted):
    if cancelled_before_runner(job, jobs):
        return 'before runner assignment'
    if job is None or job['status'] != 'completed' or job['conclusion'] != 'cancelled':
        return None
    steps = job['steps']
    outcomes = {step.get('name'): step.get('conclusion') for step in steps}
    if len(outcomes) != len(steps) or any(
            not step.get('name') or step.get('status') != 'completed' or
            step.get('conclusion') not in ('success', 'skipped', 'cancelled')
            for step in steps):
        return None
    cancelled = {name for name, result in outcomes.items() if result == 'cancelled'}
    if len(cancelled) != 1 or not cancelled <= {'Materialize sources for selected tests', 'Run pnpm/action-setup@v6'}:
        return None
    if any(outcomes.get(name) != 'skipped' for name in (
            'Run canonical regression DAG', 'All lane tests executed',
            'Some lane tests executed', 'Lane coverage verified')):
        return None
    # Only the trusted definition gives the named setup and regression steps
    # their meaning. A PR head is never treated as a tested checkout.
    ensure_commit(run['head_sha'])
    if definition(run['head_sha']) == trusted:
        return 'during preparation'
    return None


def candidate_details(run, job, units):
    return {'runId':run['id'], 'attempt':run['run_attempt'], 'event':run['event'],
            'headSha':run['head_sha'], 'runStatus':run['status'], 'runConclusion':run['conclusion'],
            'jobId':job['id'] if job else None, 'jobStatus':job['status'] if job else None,
            'jobConclusion':job['conclusion'] if job else None, 'units':sorted(units)}


def refresh_candidate(repository, listed, repository_id):
    """Read candidate status and jobs together, keyed by the current attempt."""
    def refreshed_run():
        run = api(repository, f'actions/runs/{listed["id"]}')
        if (run['id'] != listed['id'] or run['repository']['id'] != repository_id or
                run['head_repository']['id'] != repository_id or run['event'] != listed['event'] or
                run['head_sha'] != listed['head_sha'] or run['path'] != listed['path']):
            raise ValueError('Fresh run binding changed')
        return run

    if not run_has_jobs(listed):
        return refreshed_run(), None
    with ThreadPoolExecutor(max_workers=1) as executor:
        jobs = executor.submit(copy_context().run, attempt_jobs, repository, listed)
        run = refreshed_run()
        if run_has_jobs(run) and run['run_attempt'] == listed['run_attempt']:
            return run, jobs.result()
    return run, None


def direct_marker(job):
    return any(step['name'] in ('All lane tests executed','Some lane tests executed') and step['conclusion']=='success'
               for step in job['steps']) and any(step['name']=='Lane coverage verified' and step['conclusion']=='success' for step in job['steps'])


def reusable(lane, sha, repository, contract, policy, *, main_push=False, pr_head_sha=None):
    trusted=definition('origin/main')
    if definition(sha)!=trusted: return {'run':True,'reason':'CI policy changes require execution'}
    units=contract['jobs'][lane]['steps']
    lane_input=fingerprint(sha,lane,policy)
    current={unit:fingerprint(sha,lane,policy,unit) for unit in units}
    remaining=set(units);proofs={}
    repository_id=repository_identity(repository)
    workflow=contract['jobs'][lane]['workflow']
    cutoff, now = evidence_window(policy)
    stop_reason = None
    blockers = []
    ignored_cancellations = []
    current_pr = os.environ.get('GITHUB_HEAD_REF')
    try:
        for run in candidate_runs(repository, workflow):
            if str(run['id'])==os.environ.get('GITHUB_RUN_ID'): continue
            if (run['repository']['id']!=repository_id or run['head_repository']['id']!=repository_id or
                    run['event'] not in ('push','workflow_dispatch','pull_request') or
                    run['path']!=f'.github/workflows/{workflow}' or
                    timestamp(run.get('updated_at') or run['created_at'])<cutoff): continue
            state=LOOKUP.get()
            if state is not None: state['candidates']+=1
            # A rerun keeps the original pushed commit. Disjoint inputs cannot
            # supply proof or block older evidence regardless of attempt status.
            # A PR's head SHA is not the tested merge, so refresh it as before.
            candidates = remaining
            if run['event'] != 'pull_request':
                ensure_commit(run['head_sha'])
                candidates = {u for u in remaining if fingerprint(run['head_sha'],lane,policy,u)==current[u]}
                if not candidates:
                    continue
            run, jobs = refresh_candidate(repository, run, repository_id)
            if timestamp(run.get('updated_at') or run['created_at'])<cutoff: continue
            active = run['status'] in ACTIVE_RUN_STATUSES and run['conclusion'] is None
            pr_branch = run.get('head_branch') if run['event'] == 'pull_request' else None
            other_active_pr = (active and pr_branch and run['head_sha'] != (pr_head_sha or sha) and
                               (main_push or (current_pr and pr_branch != current_pr)))
            cancelled = cancelled_run(run)
            if cancelled and jobs is None:
                jobs = attempt_jobs(repository, run)
            job = (lane_job(repository, run, lane, allow_missing=active or cancelled, jobs=jobs)
                   if run_has_jobs(run) else None)
            if cancelled:
                phase = ignored_cancellation_phase(run, job, jobs, trusted)
                if phase:
                    ignored_cancellations.append({**candidate_details(run, job, candidates), 'phase':phase})
                    continue
            if run['status'] == 'completed' and run['conclusion'] == 'skipped':
                if grouped.skipped_lane(job):
                    # Draft workflows never entered the regression job.
                    continue
                job = None
            if (grouped.skipped_lane(job) and run['event'] == 'push' and run['head_branch'] == 'main' and
                    definition(run['head_sha']) == trusted):
                group = lane_job(repository, run, grouped.check_name(workflow), allow_missing=True, jobs=jobs)
                if grouped.complete_job(group):
                    # The group reused earlier proofs. The skipped lane has no execution verdict.
                    continue
            if other_active_pr and (job is None or (job['status'] in ACTIVE_RUN_STATUSES and job['conclusion'] is None)):
                # A pending lane on a separate ref gives no result about these
                # inputs. Still check a terminal lane, including any failure.
                continue
            if job is None or job['status'] != 'completed' or job['conclusion'] != 'success':
                # Block older evidence only for unresolved inputs this run may
                # have tested. Evidence from newer runs is already verified.
                blockers.append(candidate_details(run, job, candidates))
                remaining.difference_update(candidates)
                stop_reason = 'Newer matching or unresolved workflow did not pass'
                if not remaining: break
                continue
            if run['event']!='pull_request' and definition(run['head_sha'])!=trusted: continue
            if not direct_marker(job) or not recent_execution(job, cutoff, now): continue
            try:
                receipt,artifact=read_artifact(repository,run,lane)
            except EvidenceArtifactMissing:
                continue
            # Old lane receipts never supply unit evidence. Mixed receipts supply
            # only directly executed rows, never the rows that they reused.
            if receipt.get('execution',{}).get('schemaVersion')!=2: continue
            for unit in sorted(candidates):
                row=receipt.get('units',{}).get(unit,{})
                if row.get('state')!='executed' or row.get('inputSha256')!=current[unit]: continue
                source=verify_execution(receipt,run,job,lane,current[unit],repository_id,contract,policy,trusted,unit)
                proofs[unit]={'source':source,'inputSha256':current[unit],'url':job['html_url'],
                              'runId':run['id'],'attempt':run['run_attempt'],'jobId':job['id'],'artifact':artifact}
                remaining.remove(unit)
            if not remaining: break
    except BudgetExpired:
        # Only fully verified proofs have been admitted. Older, unvisited runs
        # cannot supersede them; unresolved units and their preparation execute.
        stop_reason = 'Selector budget exhausted'
    except (OSError, subprocess.CalledProcessError, ValueError, KeyError, TypeError, AttributeError,
            IndexError, RuntimeError, zipfile.BadZipFile):
        # A historical candidate with unavailable or invalid provenance cannot
        # supply evidence. Run unresolved units, retaining verified newer rows.
        stop_reason = 'Reuse evidence unavailable'
    # Environment preparation cannot be reused as installed state. Any selected
    # consumer reruns its dependency closure even if a dependency has a PASS.
    selected = execution_closure(set(units) - proofs.keys(), lane, contract)
    repeat_setup = [unit for unit in units if unit in selected and unit in proofs]
    proofs={u:p for u,p in proofs.items() if u not in selected}
    result={'run':bool(selected),'reason':'Verified unit coverage' if proofs else 'No verified direct unit evidence',
            'execute':[u for u in units if u in selected],'reuse':proofs}
    if repeat_setup: result['repeatSetup'] = repeat_setup
    if blockers: result['evidenceBlockers'] = blockers
    if ignored_cancellations: result['ignoredCancellations'] = ignored_cancellations
    if stop_reason and selected:
        outcome = 'retained verified coverage' if proofs else 'running tests'
        result['reason'] = f'{stop_reason}; {outcome}'
        if stop_reason == 'Selector budget exhausted':
            result['budgetExhausted'] = True
    if not selected:
        first=next(iter(proofs.values()))
        result.update(source=first['source'],fingerprint=lane_input,url=first['url'],
                      runId=first['runId'],attempt=first['attempt'],jobId=first['jobId'])
    return result


def execution_closure(selected, lane, contract):
    units = set(contract['jobs'][lane]['steps'])
    while True:
        expanded = selected | {
            dep for unit in selected
            for dep in contract['steps'][unit].get('requires', contract['steps'][unit].get('after', []))
            if dep in units
        }
        if expanded == selected:
            return expanded
        selected = expanded


def explain_impact(base, head, *, policy=None):
    """Report input changes independently of evidence availability."""
    with lookup():
        before = policy or source_policy(base)
        after = policy or source_policy(head)
        definition_changed = definition(base) != definition(head)
        jobs = {}
        for lane, job in after['jobs'].items():
            old_units = set(before['jobs'].get(lane, {}).get('steps', []))
            changed = {}
            for unit in job['steps']:
                if unit not in old_units:
                    changed[unit] = {'reason': 'unit-added'}
                    continue
                old_entries = dict(unit_entries(base, lane, before, unit))
                new_entries = dict(unit_entries(head, lane, after, unit))
                paths = sorted(path for path in old_entries.keys() | new_entries.keys()
                               if old_entries.get(path) != new_entries.get(path))
                registry_changed = policy_inputs(lane, before, unit) != policy_inputs(lane, after, unit)
                if paths or registry_changed or definition_changed:
                    changed[unit] = {
                        'paths': paths,
                        'registryChanged': registry_changed,
                        'definitionChanged': definition_changed,
                    }
            execute = execution_closure(set(changed), lane, after)
            jobs[lane] = {
                'changed': changed,
                'preparation': [unit for unit in job['steps'] if unit in execute - changed.keys()],
                'unchanged': [unit for unit in job['steps'] if unit not in execute],
            }
        return {
            'base': base, 'head': head,
            'policy': 'worktree' if policy is not None else 'revisions',
            'removedJobs': sorted(before['jobs'].keys() - after['jobs'].keys()),
            'jobs': jobs,
        }


def verify_plan_binding(plan, lane, sha, contract):
    units=set(contract['jobs'][lane]['steps'])
    execute=plan['execute'];reuse=plan['reuse']
    if (plan['schemaVersion']!=2 or plan['sha']!=sha or plan['lane']!=lane or
            set(execute)&set(reuse) or len(execute)!=len(set(execute)) or set(execute)|set(reuse)!=units or
            plan['definition']!=definition(sha) or (reuse and definition(sha)!=definition('origin/main'))):
        raise ValueError('Incomplete or foreign unit selection')
    for unit in execute:
        if any(dep in units and dep not in execute for dep in contract['steps'][unit].get('requires',contract['steps'][unit].get('after',[]))):
            raise ValueError('Missing execution dependency')


def read_latest_origins(repository, lane, origins, repository_id, workflow, cutoff, now):
    """Refresh each known producer concurrently under one bounded lookup."""
    with ThreadPoolExecutor(max_workers=6) as executor:
        requests = {}
        for run_id, attempt, artifact_id in origins:
            run = {'id': run_id, 'run_attempt': attempt}
            requests[run_id, attempt, artifact_id] = (
                executor.submit(copy_context().run, api, repository, f'actions/runs/{run_id}'),
                executor.submit(copy_context().run, attempt_jobs, repository, run),
                executor.submit(copy_context().run, api, repository, f'actions/artifacts/{artifact_id}'),
            )
        refreshed = {}
        for origin, (run_request, jobs_request, artifact_request) in requests.items():
            run_id, attempt, artifact_id = origin
            run = run_request.result()
            if (run['id'] != run_id or run['repository']['id'] != repository_id or
                    run['head_repository']['id'] != repository_id or
                    run['event'] not in ('push', 'workflow_dispatch', 'pull_request') or
                    not run_has_jobs(run) or run['conclusion'] == 'skipped' or
                    run['run_attempt'] != attempt or run['path'] != f'.github/workflows/{workflow}'):
                raise ValueError('Unit source run is stale or foreign')
            job = lane_job(repository, run, lane, jobs=jobs_request.result())
            if (job['status'] != 'completed' or job['conclusion'] != 'success' or
                    not recent_execution(job, cutoff, now) or not direct_marker(job)):
                raise ValueError('Latest lane attempt did not provide direct execution')
            metadata = artifact_request.result()
            if metadata['id'] != artifact_id:
                raise ValueError('Execution artifact identity changed')
            receipt, artifact = read_execution_archive(repository, run, lane, metadata)
            refreshed[origin] = run, job, receipt, artifact
    return refreshed


def verify_plan(plan, lane, sha, repository, contract):
    """Recheck current GitHub provenance before preparing the selected tools."""
    verify_plan_binding(plan, lane, sha, contract)
    reuse = plan['reuse']
    if not reuse:
        return plan

    def origin_key(proof):
        return proof['runId'], proof['attempt'], proof['artifact']['id']

    repository_id = repository_identity(repository)
    cutoff, now = evidence_window(contract)
    origins = dict.fromkeys(origin_key(proof) for proof in reuse.values())
    trusted = definition(sha)
    # A rerun of an ignored cancellation could now have a verdict.
    for cancellation in plan.get('ignoredCancellations', []):
        if reuse.keys().isdisjoint(cancellation['units']):
            continue
        run = api(repository, f'actions/runs/{cancellation["runId"]}')
        if (run['id'] != cancellation['runId'] or run['run_attempt'] != cancellation['attempt'] or
                run['head_sha'] != cancellation['headSha'] or not cancelled_run(run)):
            raise ValueError('Ignored cancelled attempt changed')
        jobs = attempt_jobs(repository, run)
        job = lane_job(repository, run, lane, allow_missing=True, jobs=jobs)
        if ((job['id'] if job else None) != cancellation['jobId'] or
                ignored_cancellation_phase(run, job, jobs, trusted) != cancellation['phase']):
            raise ValueError('Ignored cancelled attempt now has runner activity')
    refreshed = read_latest_origins(repository, lane, origins, repository_id,
                                    contract['jobs'][lane]['workflow'], cutoff, now)
    for unit, proof in reuse.items():
        run, job, receipt, artifact = refreshed[origin_key(proof)]
        if job['id'] != proof['jobId'] or artifact != proof['artifact']:
            raise ValueError('Unit origin changed')
        current = fingerprint(sha, lane, contract, unit)
        source = verify_execution(receipt, run, job, lane, current, repository_id, contract, contract, trusted, unit)
        if source != proof['source'] or proof['inputSha256'] != current:
            raise ValueError('Unit fingerprint/source changed')
    return plan


def prepare_plan(result, lane, sha, repository, contract):
    units=contract['jobs'][lane]['steps']
    binding=dict(schemaVersion=2,sha=sha,lane=lane,definition=definition(sha))
    plan={'execute':units,'reuse':{},**result,**binding}
    if not plan['reuse']:
        return plan
    original_metrics = result.get('metrics', {})
    try:
        with lookup() as metrics:
            verify_plan(plan,lane,sha,repository,contract)
    except BudgetExpired:
        reason='Reuse verification timed out; running all lane tests'
        verification='timeout'
    except (OSError, subprocess.CalledProcessError, ValueError, KeyError, TypeError, AttributeError,
            IndexError, RuntimeError, zipfile.BadZipFile):
        reason='Reuse proof could not be reverified; running all lane tests'
        verification='unavailable'
    else:
        verification='verified'
    combined_metrics={**original_metrics, 'lookupReason':plan.get('reason'),
                      'revalidation':{**lookup_metrics(metrics), 'outcome':verification}}
    if verification=='verified':
        return {**plan, 'metrics':combined_metrics}
    audit = {key:plan[key] for key in ('evidenceBlockers', 'ignoredCancellations') if key in plan}
    return {**binding,**audit,'run':True,'reason':reason,'execute':units,'reuse':{},'metrics':combined_metrics}


def read_verified_plan(path, digest, lane, sha, contract):
    payload=path.read_bytes()
    if hashlib.sha256(payload).hexdigest()!=digest:
        raise ValueError('CI selection changed after provisioning was chosen')
    plan=json.loads(payload)
    verify_plan_binding(plan,lane,sha,contract)
    return plan


def decide(lane, event, ref, sha, repository, contract, policy, attempt=1, budget=20, pr_head_sha=None):
    if attempt > 1:
        return {'run': True, 'reason': 'Reruns require a fresh execution'}
    if event not in ('push', 'pull_request') or (event == 'push' and ref != 'refs/heads/main'):
        return {'run': True, 'reason': 'Explicit, merge-queue or non-main verification'}
    try:
        with lookup(seconds=budget) as metrics:
            result=reusable(lane,sha,repository,contract,policy,main_push=event == 'push', pr_head_sha=pr_head_sha)
            result['metrics']=lookup_metrics(metrics)
            return result
    except BudgetExpired:
        return {'run':True,'reason':'Selector 20s budget exhausted; running tests','metrics':lookup_metrics(metrics)}
    except (OSError, subprocess.CalledProcessError, ValueError, KeyError, TypeError, AttributeError, IndexError, RuntimeError, zipfile.BadZipFile):
        # No network, shallow history, malformed data or missing permission means
        # tests run. Selection failure must never manufacture a green result.
        return {'run': True, 'reason': 'Reuse evidence unavailable; running tests','metrics':lookup_metrics(metrics)}


def provisioning_flags(execute, contract):
    rows=[contract['steps'][unit] for unit in execute]
    return {'flutter':any(row.get('resources',{}).get('flutter') or
                         'fvm flutter ' in row['script'] or 'fvm dart ' in row['script'] for row in rows),
            'sql':any(unit in contract.get('databaseUnits',[]) or
                      contract['steps'][unit].get('resources',{}).get('dbCluster') for unit in execute),
            'browser':any(row.get('resources',{}).get('browser') for row in rows),
            'go':any(row.get('requiresGo',False) for row in rows),
            'deno':any(re.search(r'\bdeno (?:test|check|run)\b', row['script']) for row in rows),
            'python_yaml':bool({'image-storage','deploy-contract'}.intersection(execute)),
            'webmail_build':'webmail-build' in execute}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('lane')
    args = parser.parse_args()
    started=time.monotonic()
    contract = json.loads((ROOT / 'automation/ci/checks.json').read_text())
    if args.lane not in contract['jobs']:
        parser.error('Unknown CI lane')
    evidence_window(contract)
    github_output = os.environ.get('GITHUB_OUTPUT')
    if github_output:
        with open(github_output, 'a') as output:
            output.write(f'evidence_retention_days={contract["reusePolicy"]["maxAgeDays"]}\n')
    # Check source/semantic ownership before downloads, compilation or reuse.
    preflight_inventory()
    policy = contract
    event_path = os.environ.get('GITHUB_EVENT_PATH')
    event = json.loads(Path(event_path).read_text()) if event_path else {}
    if (os.environ.get('GITHUB_EVENT_NAME') == 'pull_request' and
            str(event.get('pull_request', {}).get('head', {}).get('repo', {}).get('id'))
            != os.environ.get('GITHUB_REPOSITORY_ID')):
        result = {'run': True, 'reason': 'Fork or unknown PR origin requires execution'}
    else:
        result = decide(args.lane, os.environ.get('GITHUB_EVENT_NAME'),
                        os.environ.get('GITHUB_REF'), git('rev-parse', 'HEAD').decode().strip(),
                        os.environ.get('GITHUB_REPOSITORY'), contract, policy,
                        attempt=int(os.environ.get('GITHUB_RUN_ATTEMPT', '1')),
                        budget=max(.001,20-(time.monotonic()-started)),
                        pr_head_sha=event.get('pull_request', {}).get('head', {}).get('sha'))
    from telemetry import emit
    sha=git('rev-parse','HEAD').decode().strip()
    units=contract['jobs'][args.lane]['steps']
    result=prepare_plan(result,args.lane,sha,os.environ.get('GITHUB_REPOSITORY'),contract)
    cache=Path.home()/'.cache/festapp-ci'
    cache.mkdir(parents=True,exist_ok=True)
    plan=cache/('selection-'+args.lane+'.json')
    payload=(json.dumps(result)+'\n').encode()
    plan.write_bytes(payload)
    emit('ci.selection', started, destination=str(cache/('selection-'+args.lane+'.jsonl')), lane=args.lane, **{k:v for k,v in result.items() if k not in ('lane','reuse')})
    if os.environ.get('GITHUB_ENV'):
        with open(os.environ['GITHUB_ENV'],'a') as env:
            env.write('FESTAPP_CI_SELECTION_PATH='+str(plan)+'\n')
            env.write('FESTAPP_CI_SELECTION_SHA256='+hashlib.sha256(payload).hexdigest()+'\n')
    print(json.dumps(result, sort_keys=True))
    if os.environ.get('GITHUB_OUTPUT'):
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            output.write(f'run={str(result["run"]).lower()}\nfull={str(len(result["execute"])==len(units)).lower()}\ncms={str(bool({"wix-cms", "wordpress-cms"}.intersection(result["execute"]))).lower()}\n')
            for name,value in provisioning_flags(result['execute'],contract).items():
                output.write(f'{name}={str(bool(value)).lower()}\n')
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as output:
            output.write(f'Units: {len(result["execute"])} execute, {len(result["reuse"])} verified reuse.\n\n')
            if result['execute']:
                output.write('Selected to execute: '+', '.join(result['execute'])+'.\n\n')
            if result.get('repeatSetup'):
                output.write('Verified preparation required by selected tests: '+
                             ', '.join(result['repeatSetup'])+'.\n\n')
            write_candidate_summary(output, result, os.environ.get('GITHUB_REPOSITORY'))
            for unit,proof in result['reuse'].items():
                output.write(f'- {unit}: [direct execution]({proof["url"]}), `{proof["inputSha256"]}`\n')
            if result['run']:
                output.write(f'### {args.lane}: run tests\n{result["reason"]}\n')
            else:
                output.write(f'### {args.lane}: reuse verified inputs\n'
                             f'Previous check: {result["url"]}\n\n'
                             f'Source: `{result["source"]}`\n\n'
                             f'Input SHA-256: `{result["fingerprint"]}`\n')


def write_candidate_summary(output, plan, repository):
    for key, title in (('evidenceBlockers', 'Runs that blocked older evidence'),
                       ('ignoredCancellations', 'Attempts cancelled before regression execution')):
        if not plan.get(key):
            continue
        output.write(f'### {title}\n\n')
        for row in plan[key]:
            run_id, attempt, job_id = row['runId'], row['attempt'], row['jobId']
            path = f'job/{job_id}' if job_id else f'attempts/{attempt}'
            url = f'https://github.com/{repository}/actions/runs/{run_id}/{path}'
            run_result = row['runConclusion'] or row['runStatus']
            job_result = row['jobConclusion'] or row['jobStatus'] or 'job unavailable'
            phase = f', {row["phase"]}' if 'phase' in row else ''
            units = ', '.join(row['units'])
            output.write(f'- [Run {run_id}, attempt {attempt}]({url}) ({row["event"]}, '
                         f'workflow {run_result}, lane {job_result}{phase}): {units}\n')
        output.write('\n')


def preflight_inventory():
    from telemetry import sparse_checkout
    command = [sys.executable, str(ROOT/'automation/ci/run.py'), 'inventory']
    if sparse_checkout(ROOT):
        if git('status', '--porcelain', '-z', '--untracked-files=all'):
            raise ValueError('CI inventory requires a clean sparse checkout')
        command.append('--committed')
    subprocess.run(command, cwd=ROOT, check=True, stdout=subprocess.DEVNULL)


if __name__ == '__main__':
    main()
