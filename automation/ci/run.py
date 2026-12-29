#!/usr/bin/env python3
"""Canonical CI unit DAG for GitHub and the resource-bounded native local mirror."""
import argparse
import fcntl
import hashlib
import platform
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import time
from telemetry import execution_identity, input_identity, phase, measured_process, run_directory, write_receipt, emit, sparse_checkout
from selection import owners, unit_owners, fingerprint, read_verified_plan, lookup, explain_impact, tree
from scheduler import execute_dag
from resources import flutter_slot
from contextlib import nullcontext

ROOT=Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT/'automation'))
from client_test_inventory import check_ci_entrypoints
CONTRACT=json.loads((ROOT/'automation/ci/checks.json').read_text())
CACHE=Path.home()/('Library/Caches/festapp-ci' if sys.platform=='darwin' else '.cache/festapp-ci')


def call(argv,**kwargs):return subprocess.run(argv,check=True,cwd=ROOT,**kwargs)


def step(name):
    script=CONTRACT['steps'][name]['script']
    if os.environ.get('FESTAPP_CLIENT_RESULTS') and 'fvm flutter test' in script:
        output=Path(os.environ['FESTAPP_CLIENT_RESULTS']);output.mkdir(parents=True,exist_ok=True)
        lines=[]
        for index,line in enumerate(script.splitlines()):
            if line.startswith('fvm flutter test '):
                line+=' --reporter=json > '+shlex.quote(str(output/f'{name}-{index}.jsonl'))+' 2> '+shlex.quote(str(output/f'{name}-{index}.stderr'))
            lines.append(line)
        script='\n'.join(lines)
    with flutter_slot() if 'fvm flutter' in script else nullcontext():
        with phase('step.'+name):call(['bash','-euo','pipefail','-c',script])


def require_version(command,expected):
    actual=subprocess.check_output(command,text=True).strip()
    if expected not in actual.split():raise RuntimeError(f'{command[0]} must be {expected}; got {actual}')
    return actual


def install(package):
    directory=Path(package).resolve()
    if not directory.is_relative_to(ROOT) or not (directory/'pnpm-lock.yaml').is_file():
        raise ValueError('Install must name a repository package with its frozen pnpm lockfile')
    paths=[directory/name for name in ('package.json','pnpm-lock.yaml','pnpm-workspace.yaml','.npmrc') if (directory/name).is_file()]
    versions={tool:subprocess.check_output([tool,'--version'],text=True).strip() for tool in ('node','pnpm')}
    if versions['pnpm']!='11.24.0':raise ValueError('pnpm 11.24.0 is required')
    digest=hashlib.sha256(json.dumps(versions,sort_keys=True).encode())
    for path in paths:digest.update(path.name.encode()+b'\0'+path.read_bytes())
    key=hashlib.sha256(str(directory).encode()).hexdigest()
    run=Path(os.environ.get('FESTAPP_CI_RUN_DIRECTORY',CACHE/'standalone-install'))
    run.mkdir(parents=True,exist_ok=True)
    with (run/('install-'+key+'.lock')).open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        stamp=run/('install-'+key+'.json');modules=directory/'node_modules/.modules.yaml'
        matching=False
        if os.environ.get('FESTAPP_CI_RUN_DIRECTORY') and stamp.exists() and modules.is_file():
            matching=json.loads(stamp.read_text())=={'input':digest.hexdigest(),'modules':hashlib.sha256(modules.read_bytes()).hexdigest()}
        if matching:
            emit('dependencies.reuse',time.monotonic(),package=str(directory.relative_to(ROOT)),node=versions['node'])
            return
        with phase('dependencies.install',package=str(directory.relative_to(ROOT)),node=versions['node']):
            subprocess.run(['pnpm','install','--frozen-lockfile'],cwd=directory,check=True,env={**os.environ,'CI':'true'})
        if modules.is_file():
            stamp.write_text(json.dumps({'input':digest.hexdigest(),'modules':hashlib.sha256(modules.read_bytes()).hexdigest()})+'\n')


def selected_units(names):
    ownership={unit:job for job,value in CONTRACT['jobs'].items() for unit in value['steps']}
    selected={name for job in names for name in CONTRACT['jobs'][job]['steps']}
    return {name:{**definition,'job':ownership[name],'after':[dependency for dependency in
                 dict.fromkeys([*definition.get('after',[]),*definition.get('requires',[])]) if dependency in selected]}
            for name,definition in CONTRACT['steps'].items() if name in selected}


def inventory(*, committed=False):
    if committed:
        paths = {
            entry.split(b'\t', 1)[1].decode()
            for entry in tree('HEAD') if entry.startswith((b'100644 blob ', b'100755 blob '))
        }
        actual = {path for path in paths if path.startswith('database/tests/') and path.endswith('_test.sql')}
    else:
        tracked = subprocess.check_output(
            ['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard'], cwd=ROOT)
        paths = {path for path in tracked.decode().split('\0') if path and (ROOT/path).is_file()}
        actual = {str(path.relative_to(ROOT)) for path in (ROOT/'database/tests').rglob('*_test.sql')}
    expected=set(CONTRACT['sqlInventory']['knownTests'])
    roots=('database/tests/', 'web_client/tests/', 'automation/tests/', 'supabase/functions/',
           'test/', 'test_dart/', 'tools/festapp/test/', 'integrations/', 'packages/festapp_core/test/')
    suffixes=('_test.sql', '.test.js', '.test.mjs', '_test.ts', '_test.dart')
    current={path for path in paths if path.startswith(roots) and path.endswith(suffixes)}
    recorded=set(CONTRACT['knownTestInputs'])
    if current!=recorded:
        raise ValueError('Test inventory ownership changed. New: '+str(sorted(current-recorded))+'; removed: '+str(sorted(recorded-current)))
    if actual!=expected:
        raise ValueError('SQL inventory changed; assign explicit CI/broad DB ownership. New: '+str(sorted(actual-expected))+'; removed: '+str(sorted(expected-actual)))
    check_ci_entrypoints(CONTRACT,json.loads((ROOT/'automation/client_test_inventory.json').read_text()))
    selected=set()
    for value in CONTRACT['sqlGroups'].values():
        selected.update(path for path in actual if any(filter in path for filter in value['filters']))
    print(json.dumps({'knownSqlTests':len(actual),'seatSqlTests':sorted(selected),'broadDbTests':len(actual-selected)}))


def affected(paths):
    if not paths:return list(CONTRACT['jobs'])
    selected=set()
    for path in paths:
        matches=owners(path,CONTRACT)
        selected.update(matches)
    return [name for name in CONTRACT['jobs'] if name in selected]


def host_state():
    state={'loadAverage':os.getloadavg(),'cpuCount':os.cpu_count(),'host':platform.platform()}
    if sys.platform=='darwin':
        state['swap']=subprocess.check_output(['sysctl','-n','vm.swapusage'],text=True).strip()
        state['physicalMemoryBytes']=int(subprocess.check_output(['sysctl','-n','hw.memsize'],text=True))
    return state


def _execute(names, *, pinned=False, command_started=None):
    started=time.monotonic() if command_started is None else command_started
    ci_inventory_lanes=set(json.loads((ROOT/'automation/client_test_inventory.json').read_text()).get('ci_cases',{}))
    directory=run_directory(CACHE)
    env={**os.environ,'CI':'true','FESTAPP_CI_RUN_DIRECTORY':str(directory),'FESTAPP_TIMINGS':str(directory/'timings.jsonl')}
    plan = None
    hosted = os.environ.get('GITHUB_ACTIONS') == 'true'
    sparse = hosted and sparse_checkout(ROOT)
    if len(names) == 1 and not pinned and os.environ.get('FESTAPP_CI_SELECTION_PATH'):
        if not hosted:
            raise ValueError('Hosted selection requires GitHub Actions')
        sha = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
        plan = read_verified_plan(Path(os.environ['FESTAPP_CI_SELECTION_PATH']),
                                  os.environ['FESTAPP_CI_SELECTION_SHA256'], names[0], sha, CONTRACT)
    if sparse and (plan is None or plan['execute'] or not plan['reuse']):
        raise ValueError('Selected CI tests require the full source checkout')
    identity = input_identity(ROOT, committed_tree=True) if sparse else input_identity(ROOT)
    if plan is not None and identity['head'] != sha:
        raise ValueError('CI checkout changed after the plan was verified')
    receipt={**identity,'selectedJobs':names,'scope':'full' if set(names)==set(CONTRACT['jobs']) else 'partial',
             'complete':False,'jobs':[],'units':{},'hostStart':host_state(),'memoryMethod':'250ms sampled host process-tree RSS; Docker VM excluded. Container memory sampled separately.'}
    if len(names) == 1 and not pinned:
        if plan is not None and not plan['execute']:
            # Reuse-only receipts carry the original producer IDs on every unit.
            receipt['execution'] = {'schemaVersion': 2, 'state': 'reused',
                                    'lane': names[0], 'checkoutSha': sha}
        else:
            receipt['execution'] = execution_identity(ROOT, names[0], CONTRACT)
    receipt['schemaVersion']=2
    nodes={}
    if pinned:
        for version in {CONTRACT['jobs'][name]['node'] for name in names}:
            nodes[version]=subprocess.check_output(['pnpm',f'--package=node@{version}','dlx','node','-p','process.execPath'],cwd=ROOT,text=True).strip()
    units=selected_units(names)
    all_units=units
    reused={} if plan is None else {unit:{'status':'PASS','state':'reused','inputSha256':proof['inputSha256'],'origin':proof,'seconds':0} for unit,proof in plan['reuse'].items()}
    if plan is not None:
        units={unit:{**row,'after':[dep for dep in row['after'] if dep in plan['execute']]} for unit,row in units.items() if unit in plan['execute']}
    capacities = CONTRACT['resources']
    if len(names) == 1 and not pinned and os.environ.get('GITHUB_ACTIONS') == 'true':
        capacities = {**capacities, **CONTRACT['jobs'][names[0]].get('hostedResources', {})}
    receipt['resourceCapacities'] = capacities
    execution_started=time.monotonic()
    receipt['preparationSeconds']=execution_started-started
    receipt['preparationScope']='command preflight, Python environment and pinned Node resolution; hosted action provisioning is outside the lane'
    def execute(name,unit):
        before=time.monotonic();log=directory/(name+'.log')
        print('CI unit: '+name+' (log: '+str(log)+')',flush=True)
        unit_env={**env,'FESTAPP_CLIENT_RESULTS':str(directory/(name+'-client'))}
        version=CONTRACT['jobs'][unit['job']]['node']
        node=nodes[version] if pinned else shutil.which('node')
        if pinned:
            unit_env['PATH']=str(Path(node).parent)+os.pathsep+unit_env['PATH']
        elif subprocess.check_output([node,'--version'],text=True).strip()!='v'+version:
            raise RuntimeError('Hosted lane Node version does not match the canonical contract')
        if name in ('seat-upgrade','seat-database') and runtime.inspect():
            unit_env['FESTAPP_MONITOR_CONTAINER']=runtime.container
        command=[node,'automation/ci/node-runtime.mjs',sys.executable,'automation/ci/run.py','step',name]
        def run(lease=None):
            if lease:
                unit_env.update(runtime_module.workspace_env(lease))
                unit_env['FESTAPP_TEST_ADMIN_DATABASE_URL']=runtime.url('supabase_admin',lease['database'])
                unit_env['FESTAPP_MONITOR_CONTAINER']=runtime.container
            with log.open('w') as output:
                code,seconds,peak=measured_process(command,cwd=ROOT,env=unit_env,stdout=output,stderr=subprocess.STDOUT)
            if code:
                print('\n'.join(log.read_text().splitlines()[-35:]),file=sys.stderr)
                raise RuntimeError(f'{name} exited {code}; log: {log}')
            if name in ci_inventory_lanes:
                subprocess.run([sys.executable,'automation/client_test_inventory.py','check-ci',unit_env['FESTAPP_CLIENT_RESULTS'],name],cwd=ROOT,check=True)
            return {'log':str(log),'exitCode':code,'seconds':seconds,'peakSummedRssBytes':peak,
                    'workspace':lease['database'] if lease else None,'node':version,'resources':unit.get('resources',{})}
        if name in CONTRACT.get('databaseUnits',[]):
            with runtime.workspace() as lease:result=run(lease)
        else:result=run()
        print(f'PASS {name}: {time.monotonic()-before:.1f}s',flush=True)
        return result
    runtime=None;runtime_module=None
    if any(name in CONTRACT.get('databaseUnits',[]) or name in ('seat-upgrade','seat-database','seat-runtime-contract') for name in units):
        sys.path.insert(0,str(ROOT/'automation/local_db'))
        import runtime as runtime_module
        runtime=runtime_module.Runtime()
    try:
        receipt['units']=execute_dag(units,capacities,execute,workers=3)
        with lookup(seconds=120):
            for unit,row in receipt['units'].items():
                row['state']='executed'
                if receipt.get('execution'):
                    row['inputSha256']=fingerprint(receipt['execution']['checkoutSha'],all_units[unit]['job'],CONTRACT,unit)
        receipt['units'].update(reused)
        if set(receipt['units'])!=set(all_units): raise ValueError('Incomplete lane coverage')
        for name in names:
            results=[receipt['units'][unit] for unit in CONTRACT['jobs'][name]['steps']]
            receipt['jobs'].append({'name':name,'status':'PASS' if all(row['status']=='PASS' for row in results) else 'FAIL'})
        receipt['complete']=all(row['status']=='PASS' for row in receipt['units'].values())
    finally:
        receipt['hostEnd']=host_state()
        receipt['executionSeconds']=time.monotonic()-execution_started
        cleanup=time.monotonic()
        try:
            if runtime:
                with runtime.locked():runtime.stop()
        except Exception as error:
            receipt['complete']=False;receipt['cleanupError']=str(error)
        receipt['cleanupSeconds']=time.monotonic()-cleanup
        receipt['seconds']=time.monotonic()-started
        final_identity = input_identity(ROOT, committed_tree=True) if sparse else input_identity(ROOT)
        receipt['inputsUnchanged'] = (final_identity['inputSha256'] == identity['inputSha256'] and
                                     final_identity.get('head') == identity.get('head'))
        if not receipt['inputsUnchanged']:
            paths = subprocess.check_output(
                ['git','status','--porcelain','--untracked-files=all'], cwd=ROOT, text=True)
            print('CI input files changed during execution:\n' + paths.rstrip(), file=sys.stderr)
        receipt['complete'] &= receipt['inputsUnchanged']
        write_receipt(directory,receipt,CACHE)
    print('CI receipt: '+str(directory/'receipt.json'),flush=True)
    if not receipt['complete']:raise RuntimeError('CI did not complete successfully; inspect the immutable receipt')
    return receipt


def lane(name):return _execute([name],pinned=False)


def local(names):
    command_started=time.monotonic()
    previous=os.environ.copy()
    try:
        CACHE.mkdir(parents=True,exist_ok=True)
        with (CACHE/'mirror.lock').open('a') as lock:
            try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
            except BlockingIOError:raise RuntimeError('Another local CI mirror is running; wait for it to finish.')
            require_version(['pnpm','--version'],'11.24.0')
            if any(name in names for name in ('seat-checkout','database-regressions','ticket-preview-and-delivery','server-policy','backend-policy')):require_version(['deno','--version'],'2.9.0')
            if {'seat-checkout','server-policy','client-contract','client-browser-contract'}.intersection(names):
                browser=(os.environ.get('CHROME_EXECUTABLE') or shutil.which('google-chrome') or shutil.which('chromium'))
                if not browser and sys.platform=='darwin':browser='/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
                if not browser or not Path(browser).is_file():raise RuntimeError('Install Chrome/Chromium before browser lanes')
                os.environ['CHROME_EXECUTABLE']=browser
            if {'server-policy','backend-policy'}.intersection(names):
                venv=CACHE/'python'
                call([sys.executable,'-m','venv',str(venv)])
                call([str(venv/'bin/pip'),'--quiet','install','PyYAML==6.0.3'])
                os.environ['PATH']=str(venv/'bin')+os.pathsep+os.environ['PATH']
            if {'seat-checkout','database-regressions','mcp-database-contracts','database-service-regressions'}.intersection(names):
                require_version(['supabase','--version'],'2.111.0')
            return _execute(names,pinned=True,command_started=command_started)
    finally:os.environ.clear();os.environ.update(previous)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode',choices=['local','lane','step','list','install','affected','inventory','impact'])
    parser.add_argument('names',nargs='*')
    parser.add_argument('--current-policy', action='store_true',
                        help='Use the worktree dependency map for both revisions in impact')
    parser.add_argument('--committed', action='store_true',
                        help='Read inventory from the checked-out Git tree')
    args=parser.parse_args()
    if args.committed and args.mode != 'inventory':
        parser.error('--committed requires inventory')
    if args.current_policy and args.mode != 'impact':
        parser.error('--current-policy requires impact')
    if args.mode == 'impact':
        if len(args.names) != 2:
            parser.error('impact requires BASE HEAD')
        base, head = [subprocess.check_output(
            ['git', 'rev-parse', '--verify', '--end-of-options', ref + '^{commit}'],
            cwd=ROOT, text=True).strip() for ref in args.names]
        print(json.dumps(explain_impact(base, head, policy=CONTRACT if args.current_policy else None)))
        return
    if args.mode=='list':print('\n'.join(CONTRACT['jobs']));return
    if args.mode=='install':install(args.names[0]);return
    if args.mode=='inventory':inventory(committed=args.committed);return
    if args.mode=='affected':
        jobs=affected(args.names)
        units={lane:sorted(set().union(*(unit_owners(path,lane,CONTRACT) for path in args.names))) for lane in jobs}
        print(json.dumps({'scope':'targeted-recommendation','jobs':jobs,'units':units,'reason':'Fingerprint ownership; execution adds dependency closure; unknown inputs select full scope','paths':args.names,'broaderDbCommand':['bash','automation/test_all.sh','db'] if any(path.endswith('_test.sql') for path in args.names) else None}));return
    if args.mode=='step':step(args.names[0]);return
    names=args.names or list(CONTRACT['jobs'])
    for name in names:
        if name not in CONTRACT['jobs']:parser.error('Unknown lane: '+name)
    if args.mode=='lane':lane(names[0])
    else:local(names)


if __name__=='__main__':
    try:main()
    except (RuntimeError,ValueError,subprocess.CalledProcessError,KeyError,IndexError) as error:
        print(str(error),file=sys.stderr);sys.exit(1)
