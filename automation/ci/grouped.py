#!/usr/bin/env python3
"""Verify complete reusable coverage for the lanes of one CI workflow."""
from concurrent.futures import ThreadPoolExecutor
import argparse
import json
import os
from pathlib import Path

MARKER = 'Grouped lane coverage verified'
PREFIX = 'CI verified reuse: '


def check_name(workflow):
    return 'verified-inputs-' + Path(workflow).stem


def complete_job(job):
    return (job is not None and job['status'] == 'completed' and job['conclusion'] == 'success' and
            any(step['name'] == MARKER and step['conclusion'] == 'success' for step in job['steps']))


def skipped_lane(job):
    return (job is not None and job['status'] == 'completed' and
            job['conclusion'] == 'skipped' and job['steps'] == [])


def lanes_by_workflow(contract):
    groups = {}
    for lane, definition in contract['jobs'].items():
        if workflow := definition.get('workflow'):
            groups.setdefault(workflow, []).append(lane)
    return groups


def grouped_plan(workflow, sha, repository, contract):
    import selection

    lanes = lanes_by_workflow(contract)[workflow]

    def verify(lane):
        result = selection.decide(lane, 'push', 'refs/heads/main', sha, repository, contract, contract)
        return selection.prepare_plan(result, lane, sha, repository, contract)

    with ThreadPoolExecutor(max_workers=min(6, len(lanes))) as pool:
        return dict(zip(lanes, pool.map(verify, lanes), strict=True))


def main():
    import selection

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('workflow')
    parser.add_argument('receipt', type=Path)
    args = parser.parse_args()
    if (os.environ['GITHUB_EVENT_NAME'] != 'push' or os.environ['GITHUB_REF'] != 'refs/heads/main' or
            os.environ['GITHUB_RUN_ATTEMPT'] != '1'):
        raise ValueError('Grouped verification requires a first-attempt push to main')
    event = json.loads(Path(os.environ['GITHUB_EVENT_PATH']).read_bytes())
    sha = selection.git('rev-parse', 'HEAD').decode().strip()
    if (sha != event['after'] or sha != os.environ['GITHUB_SHA'] or
            not event['head_commit']['message'].startswith(PREFIX)):
        raise ValueError('Grouped verification must cover the opted-in push')
    if not os.environ['GITHUB_WORKFLOW_REF'].endswith(
            f'/.github/workflows/{args.workflow}@refs/heads/main'):
        raise ValueError('Grouped verification workflow identity mismatch')

    contract = json.loads((selection.ROOT / selection.POLICY).read_bytes())
    selection.preflight_inventory()
    plans = grouped_plan(args.workflow, sha, os.environ['GITHUB_REPOSITORY'], contract)
    for lane, plan in plans.items():
        print(f'{lane}: {len(plan["reuse"])} verified, {len(plan["execute"])} require execution. {plan["reason"]}')
    if any(plan['run'] or plan['execute'] or not plan['reuse'] for plan in plans.values()):
        print('The ordinary lane jobs will run for this workflow.')
        return

    args.receipt.write_text(json.dumps({'sha': sha, 'workflow': args.workflow, 'lanes': plans}) + '\n')
    with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
        output.write('complete=true\n')


if __name__ == '__main__':
    main()
