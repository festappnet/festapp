#!/usr/bin/env python3
"""Own a complete isolated CMS/backend/browser matrix; no production credentials.

The database, CMS and public form are real. CMP APIs and Wix Site viewMode are
modeled at their documented public boundary. Default Joomla COOP is retained
for installed tests; positive-path proxy routing explicitly removes that header.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import tempfile
import uuid

ROOT=Path(__file__).resolve().parents[2]
sys.path.insert(0,str(ROOT/'automation/ci'))
sys.path.insert(0,str(ROOT/'automation'))
from telemetry import phase as timed_phase, emit
from wordpress_runtime import WordPress
from cms_browser_dependencies import missing_playwright_packages, simulated_missing_packages, ubuntu_archive_sources, apt_failure_summary
from cms_fixture_rest import prepare_rest_image, start_rest, stop_rest
from cms_fixture_postgres import CmsPostgres
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--base-port',type=int,default=int(os.environ.get('FESTAPP_CMS_FIXTURE_BASE_PORT','61000')))
parser.add_argument('--suite', choices=('all', 'wordpress', 'joomla-wix-html'), default='all')
parser.add_argument('--list-cases', action='store_true', help='List the selected cases without starting services')
parser.add_argument('--keep',action='store_true',help='Keep only this owned environment after verification for diagnosis')
args=parser.parse_args()
matrix = [
 (0,'wordpress',31,'cli','chromium',False),
 (1,'wordpress',31,'cli','firefox',False),
 (2,'wordpress',31,'cli','webkit',False),
 (3,'wordpress',36,'tests-cli','chromium',False),
 (4,'joomla',34,'5','chromium',False),
 (5,'joomla',35,'6','chromium',False),
 (6,'wix',37,None,'chromium',False),
 (7,'html',38,None,'chromium',False),
 (8,'joomla',34,'5','chromium',True),
]
cases = [case for case in matrix if args.suite == 'all' or (case[1] == 'wordpress') == (args.suite == 'wordpress')]
if args.list_cases:
 print(json.dumps(cases));sys.exit(0)
needs_wordpress = any(case[1] == 'wordpress' for case in cases)
needs_joomla = any(case[1] == 'joomla' for case in cases)
base=args.base_port
if base<1024 or base>65480:raise SystemExit('Invalid loopback port block')
for offset in [1,11,12,15,16,20,21,22,23,24,27,29,31,32,33,34,35,36,37,38]:
 with socket.socket() as s:
  try:s.bind(('127.0.0.1',base+offset))
  except OSError:raise SystemExit(f'Port {base+offset} is in use; choose a different --base-port, never stop another task')
project='festapp-cms-consent-'+uuid.uuid4().hex[:12]
fixture=ROOT/'.private'/project
fixture.mkdir(parents=True,mode=0o700)
log=fixture/'owner.log'
log.touch(mode=0o600)
env={**os.environ,'FESTAPP_CMS_TEST_PROJECT':project,'FESTAPP_CMS_TEST_BASE_PORT':str(base+20),'FESTAPP_CMS_TEST_SERVICE':f'https://127.0.0.1:{base+32}',
 'FESTAPP_JOOMLA_TEST_PREFIX':project+'-joomla','FESTAPP_JOOMLA_TEST_PORT5':str(base+15),'FESTAPP_JOOMLA_TEST_PORT6':str(base+16)}
sys.path.insert(0,str(ROOT/'automation'))
from migration_inputs import read_bytes as read_sql_input

def input_digests():
 paths=set()
 for directory in ['integrations/wordpress/shared','integrations/joomla/shared','integrations/wix/src','web_client/src']:
  paths.update(p for p in (ROOT/directory).rglob('*') if p.is_file())
 for name in ['automation/testing/cms_consent_fixture.py','automation/testing/cms_browser_dependencies.py','automation/testing/cms_fixture_rest.py','automation/testing/cms_fixture_postgres.py','automation/local_db/runtime.py','automation/local_db/images.py','automation/local_db/test-base.json','automation/testing/wordpress_runtime.py','integrations/wordpress/docker-images.json','integrations/wordpress/core-archives.json','web_client/scripts/cms_consent_fixture_server.mjs','web_client/scripts/cms_consent_fixture_prepare.mjs','web_client/scripts/test_cms_managed_consent_browser.mjs','web_client/scripts/native_browser.mjs','supabase/migrations/20261114170000_website_consent_bindings.sql','automation/release/help/help.js','automation/release/help/en/embed-generator.html']:
  paths.add(ROOT/name)
 return {p.relative_to(ROOT).as_posix():hashlib.sha256(read_sql_input(p)).hexdigest() for p in sorted(paths)}
source_inputs=input_digests()
processes=[]
started={'backend':False,'wordpress':False,'joomla':False}

def run(command,cwd=ROOT,extra=None,capture=False,label='command',timeout=180):
 with timed_phase('cms.'+label), log.open('a') as output:
  try:
   result=subprocess.run([str(v) for v in command],cwd=cwd,env={**env,**(extra or {})},stdout=subprocess.PIPE if capture else output,stderr=output,text=True,timeout=timeout)
  except subprocess.TimeoutExpired as error:
   raise RuntimeError(f'{label} exceeded {timeout} seconds; private log: {log}') from error
  if result.returncode:raise RuntimeError(f'{Path(str(command[0])).name} failed ({result.returncode}); private log: {log}')
 return result.stdout if capture else ''

# The hosted WordPress lane uses all three engines. Keep its native libraries
# and browsers together in the official image matching the pinned JS package.
browser_image=None
if env.get('GITHUB_ACTIONS')=='true' and args.suite=='wordpress':
 browser_image=('mcr.microsoft.com/playwright:v1.65.1-noble'
                '@sha256:1507cbfc550a63a6b7396791ca4f00df17beb56342d2447b3f106c306f525579')

def run_browser(extra,label):
 script=['node','scripts/test_cms_managed_consent_browser.mjs']
 command=script
 if browser_image:
  client=ROOT/'web_client'
  # Linux host networking reaches the same loopback-only fixture and database.
  # Only the browser test inputs and its optional telemetry file enter the image.
  command=['docker','run','--rm','--init','--network=host','--shm-size=256m',
           '--user',f'{os.getuid()}:{os.getgid()}','--env','HOME=/tmp',
           '--volume',f'{client}:{client}:ro','--workdir',client]
  if timing_file:=env.get('FESTAPP_TIMINGS'):
   Path(timing_file).touch(mode=0o600,exist_ok=True)
   command+=['--volume',f'{timing_file}:{timing_file}','--env',f'FESTAPP_TIMINGS={timing_file}']
  for key in extra:
   command+=['--env',key]
  command+=[browser_image,'timeout','--kill-after=5s','165s',*script]
 return run(command,cwd=ROOT/'web_client',extra=extra,capture=True,label=label)

def start(command,cwd=ROOT):
 with log.open('a') as output:
  p=subprocess.Popen([str(v) for v in command],cwd=cwd,env=env,stdout=output,stderr=output,start_new_session=True)
 processes.append(p)
 return p

def phase(message):print(message,flush=True)

def sql(query):
 return run(['psql',f'postgresql://supabase_admin:postgres@127.0.0.1:{base+22}/postgres','-X','-qAt','-v','ON_ERROR_STOP=1','-c',query],capture=True).strip()

wp=fixture/'integrations/wordpress';joomla=fixture/'integrations/joomla'
wordpress=None
database=CmsPostgres(project, base+22, run)
try:
 phase('Preparing owned CMS package copies and frozen dependencies')
 for cms in (['wordpress','joomla'] if needs_joomla else ['wordpress']):
  target=fixture/'integrations'/cms;target.mkdir(parents=True)
  for name in ['scripts','shared','tests']:
   shutil.copytree(ROOT/'integrations'/cms/name,target/name,ignore=shutil.ignore_patterns('__pycache__','node_modules'))
  for name in ['products.json','translations.json','package.json','pnpm-lock.yaml','pnpm-workspace.yaml','.wp-env.json','docker-images.json','core-archives.json']:
   source=ROOT/'integrations'/cms/name
   if source.is_file():shutil.copy2(source,target/name)
  (target/'evidence').mkdir()
 # Canonical SQL is read through source paths; no node_modules is copied/shared.
 for name in ['automation','database','supabase']:(fixture/name).symlink_to(ROOT/name,target_is_directory=True)
 (fixture/'web_client/tests/fixtures').mkdir(parents=True)
 (fixture/'web_client/tests/fixtures/embedded-checkout').symlink_to(ROOT/'web_client/tests/fixtures/embedded-checkout',target_is_directory=True)
 (fixture/'integrations/measurement').mkdir()
 shutil.copy2(ROOT/'integrations/measurement/consent-export.php',fixture/'integrations/measurement/consent-export.php')
 service=f'https://127.0.0.1:{base+32}'
 for cms in [name for name, enabled in [('wordpress',needs_wordpress),('joomla',needs_joomla)] if enabled]:
  p=fixture/'integrations'/cms/'products.json';products=json.loads(p.read_text())
  for product in products:product['origin']=service
  p.write_text(json.dumps(products,indent=2)+'\n')
 if needs_wordpress:
  # Test product origin has a loopback port; renderer/parser/runtime stay unchanged.
  build=wp/'scripts/build-plugins.py';text=build.read_text();old="r'https://[a-z0-9.-]+'";assert old in text
  build.write_text(text.replace(old,"r'https://[a-z0-9.-]+(?::[0-9]+)?'"))
  config=json.loads((wp/'.wp-env.json').read_text());config['port']=base+11;config['testsPort']=base+12
  config['config'].update({'WP_HOME':f'https://127.0.0.1:{base+31}','WP_SITEURL':f'https://127.0.0.1:{base+31}'})
  config['env']['tests']['config']={'WP_HOME':f'https://127.0.0.1:{base+36}','WP_SITEURL':f'https://127.0.0.1:{base+36}'}
  (wp/'.wp-env.json').write_text(json.dumps(config,indent=2)+'\n')
  wordpress=WordPress(wp,project,run)
  run(['python3','scripts/package.py'],wp)
 if needs_joomla:run(['python3','scripts/package.py'],joomla)
 (wp/'.private').mkdir(mode=0o700,exist_ok=True)
 phase('Starting independent owned services and browser dependencies concurrently')
 jprefix=project+'-joomla'
 def prepare_backend(rest_platform):
  started['backend']=True
  with timed_phase('cms.backend.start'):database.start()
  run(['bash','scripts/bootstrap-backend.sh','--database-only'],wp,label='backend.bootstrap')
  sql("CREATE SCHEMA IF NOT EXISTS festapp_test_support; CREATE TABLE IF NOT EXISTS festapp_test_support.disposable_environment(singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),project text NOT NULL); INSERT INTO festapp_test_support.disposable_environment VALUES(true,'"+project+"') ON CONFLICT(singleton) DO UPDATE SET project=EXCLUDED.project; GRANT USAGE ON SCHEMA festapp_test_support TO postgres; GRANT SELECT ON festapp_test_support.disposable_environment TO postgres")
  start_rest(rest_platform.result(), wp, project, database.runtime.container, database.network, base + 21, run)
 def prepare_wordpress(core_archive):
  started['wordpress']=True
  with timed_phase('cms.wordpress.start'):wordpress.start(core_archive)
  products=json.loads((wp/'products.json').read_text())
  for cli in ['cli','tests-cli']:
   archives=[f'/var/www/html/wp-content/vo-artifacts/{p["slug"]}-{p["version"]}.zip' for p in products]
   wordpress.cli(cli,'plugin','install',*archives,'--activate','--force')
   wordpress.cli(cli,'eval-file','/var/www/html/wp-content/plugins/vstupenky-online-tests/consent-installed.php')
 def prepare_joomla():
  started['joomla']=True;run(['python3','scripts/environment.py','start'],joomla,label='joomla.start')
  for major in [5,6]:
   for p in json.loads((joomla/'products.json').read_text()):
    archive=f'{p["element"]}-{p["version"]}.zip'
    run(['docker','cp',joomla/'artifacts'/archive,jprefix+'-'+str(major)+':/tmp/'+archive])
    # docker cp retains a private ZIP's 0600 mode but assigns root ownership.
    # Give only the installer user access; keep the host artifact private.
    run(['docker','exec','--user','root',jprefix+'-'+str(major),'chown','www-data:www-data','/tmp/'+archive])
    run(['docker','exec','--user','www-data',jprefix+'-'+str(major),'php','cli/joomla.php','extension:install','--path','/tmp/'+archive])
  run(['python3','tests/consent-installed.py'],joomla)
 def prepare_browsers():
  if browser_image:
   if not sys.platform.startswith('linux'):
    raise RuntimeError('The CMS browser image requires Linux host networking')
   run(['docker','pull',browser_image],label='browsers.pull-image')
   return
  browser_cache=Path(os.environ.get('PLAYWRIGHT_BROWSERS_PATH',Path.home()/('Library/Caches/ms-playwright' if sys.platform=='darwin' else '.cache/ms-playwright')))
  def cache_bytes():return sum(p.stat().st_size for p in browser_cache.rglob('*') if p.is_file()) if browser_cache.exists() else 0
  cache_before=cache_bytes();browser_started=time.monotonic()
  engines = list(dict.fromkeys(case[4] for case in cases))
  playwright=['pnpm','--dir',ROOT/'web_client','exec','playwright']
  run([*playwright,'install','--only-shell',*engines],label='browsers.install')
  if sys.platform.startswith('linux'):
   # Package checks may flag optional dependencies on newer runner images.
   # Verify the exact pinned browser and launch configuration used by the suite.
   probe = [
    'node', '--input-type=module', '-e',
    '''import {createNativeBrowser} from './scripts/native_browser.mjs';
const owner = await createNativeBrowser({engine: process.argv[1]});
try {
  const context = await owner.context();
  await context.newPage();
} finally {
  await owner.close();
}''',
   ]
   def probe_engine(engine, stage="probe"):
    with timed_phase(f'cms.browsers.{stage}.{engine}'):
     result = subprocess.run([*probe, engine], cwd=ROOT/'web_client', env=env,
                             capture_output=True, text=True, timeout=30)
    if result.returncode:
     with log.open('a') as output:
      output.write(result.stdout + result.stderr)
     return result.stderr
    return None

   elevation = ['sudo', '-n'] if os.getuid() else []
   apt = ['apt-get','-o','Acquire::Retries=2','-o','Acquire::http::Timeout=10',
          '-o','Acquire::https::Timeout=10','-o','DPkg::Lock::Timeout=15']

   def run_apt(command, label, seconds, apt_config=None):
    options=['-c',str(apt_config)] if apt_config else []
    with timed_phase(f'cms.{label}'):
     result=subprocess.run([*elevation,'timeout','--kill-after=3s',f'{seconds}s',*apt,*options,*command],
                           env=env,capture_output=True,text=True,timeout=seconds+6)
    with log.open('a') as output:
     output.write(result.stdout+result.stderr)
    if result.returncode:
     raise RuntimeError(f'{label}: {apt_failure_summary(result.stdout+result.stderr,result.returncode)}')

   def simulate_packages(engine, apt_config, timeout):
    with timed_phase(f'cms.browsers.simulate-deps.{engine}'):
     result=subprocess.run([*map(str,playwright),'install-deps','--dry-run',engine],cwd=ROOT,
                           env={**env,**({'APT_CONFIG':str(apt_config)} if apt_config else {})},
                           capture_output=True,text=True,timeout=timeout)
    with log.open('a') as output:
     output.write(result.stdout+result.stderr)
    packages=simulated_missing_packages(result.stdout)
    if not packages and result.returncode:
     raise RuntimeError(f'Playwright dependency simulation failed for {engine}: {apt_failure_summary(result.stderr,result.returncode)}')
    return packages

   missing={engine:diagnostic for engine in engines if (diagnostic:=probe_engine(engine)) is not None}
   if missing:
    def install(apt_config=None, refresh=False):
     if refresh:
      run_apt(['update','-o','APT::Update::Error-Mode=any'],
              'browsers.refresh-package-index',60,apt_config)
     packages=set()
     for engine, diagnostic in missing.items():
      # A launch diagnostic can identify only the small set of libraries the engine actually needs.
      found=missing_playwright_packages(diagnostic) or simulate_packages(engine,apt_config,60 if refresh else 25)
      packages.update(found)
     if not packages:
      raise RuntimeError('Playwright found no missing system package for the failed browser launch')
     phase(f'Installing {len(packages)} Playwright system packages')
     run_apt(['install','--yes','--no-install-recommends','--',*sorted(packages)],
             'browsers.system-dependencies',90,apt_config)

    try:
     install()
    except (RuntimeError, subprocess.TimeoutExpired) as native_error:
     phase(f'Host package repair failed: {native_error}')
     # Hosted Ubuntu mirror and package indices can move independently of a runner build.
     # Use one signed, fresh official index for both resolution and installation on retry.
     sources=ubuntu_archive_sources(Path('/etc/os-release').read_text(),os.uname().machine) if env.get('GITHUB_ACTIONS')=='true' else None
     if sources is None:
      install(refresh=True)
     else:
      with tempfile.TemporaryDirectory(prefix='festapp-browser-apt-') as scratch:
       source_path=Path(scratch)/'ubuntu.list'
       source_path.write_text(sources)
       config_path=Path(scratch)/'apt.conf'
       config_path.write_text(f'Dir::Etc::sourcelist "{source_path}";\nDir::Etc::sourceparts "-";\nAPT::Get::List-Cleanup "false";\n')
       phase('Refreshing signed Ubuntu package indices from the official archive')
       install(config_path,refresh=True)
   for engine in missing:
     if probe_engine(engine, "probe.after-install") is not None:
      raise RuntimeError(f'{engine} launch failed after system package install; private log: {log}')
  emit('cms.browsers.cache',browser_started,bytesBefore=cache_before,bytesAfter=cache_bytes(),binaryCache='cold' if cache_before==0 else 'warm',networkTransferBytes=None)
 preparation = [('browsers',prepare_browsers)]
 if needs_joomla:preparation.append(('joomla',prepare_joomla))
 with ThreadPoolExecutor(max_workers=len(preparation)+2+2*needs_wordpress) as workers:
  rest_platform = workers.submit(prepare_rest_image, run)
  pending = [('backend', workers.submit(prepare_backend, rest_platform))]
  pending.extend((name,workers.submit(prepare)) for name,prepare in preparation)
  if needs_wordpress:
   core_archive = workers.submit(wordpress.prepare_core_cache)
   pending.append(('wordpress',workers.submit(prepare_wordpress,core_archive)))
  failures=[]
  for name,future in pending:
   try:future.result()
   except Exception as error:failures.append((name,error))
  if failures:raise RuntimeError('Owned CMS preparation failed: '+', '.join(name for name,_ in failures)) from failures[0][1]
 phase('Starting explicit local HTTPS transports (modeled CMP; Joomla positive proxy excludes COOP)')
 (fixture/'tls').mkdir()
 run(['openssl','req','-x509','-newkey','rsa:2048','-nodes','-keyout',fixture/'tls/key.pem','-out',fixture/'tls/cert.pem','-subj','/CN=127.0.0.1','-addext','subjectAltName=IP:127.0.0.1','-days','1'])
 (fixture/'tls/key.pem').chmod(0o600)
 (fixture/'fixture-state.json').write_text(json.dumps({'exports':{},'coop':False}))
 server=start(['node','web_client/scripts/cms_consent_fixture_server.mjs',fixture,str(base)])
 for _ in range(120):
  if (fixture/'transport-ready').exists():break
  if server.poll() is not None:raise RuntimeError('Fixture transport exited; inspect private owner log')
  time.sleep(.5)
 else:raise RuntimeError('Fixture transport readiness timeout')
 results=[]
 for case_index,platform,offset,variant,engine,coop in cases:
  state_file=fixture/'fixture-state.json';state=json.loads(state_file.read_text());state['coop']=coop;state_file.write_text(json.dumps(state))
  phase(f'Verifying {platform} {variant or "generated"} with {engine}')
  prepared=json.loads(run(['node','web_client/scripts/cms_consent_fixture_prepare.mjs',fixture,str(base),str(offset),platform],capture=True))
  if platform=='wordpress':wordpress.cli(variant,'eval-file','/var/www/html/wp-content/plugins/vstupenky-online-tests/consent-journey.php')
  elif platform=='joomla':
   container=jprefix+'-'+variant
   run(['docker','exec',container,'php','/tests/consent-journey.php']);run(['docker','exec',container,'php','/tests/clear-cache.php'])
   # Test installation trusts only its loopback reverse proxy; production source is unchanged.
   run(['docker','exec',container,'php','-r',"$f='configuration.php';$s=file_get_contents($f);if(!str_contains($s,'HTTP_X_FORWARDED_PROTO')){$s=str_replace('<?php',\"<?php if ((\\$_SERVER['HTTP_X_FORWARDED_PROTO'] ?? '') === 'https') { \\$_SERVER['HTTPS']='on'; }\",$s);file_put_contents($f,$s);}"])
  extra={'FESTAPP_CMS_TEST_SITE':f'https://127.0.0.1:{base+offset}','FESTAPP_CMS_TEST_SERVICE':service,'FESTAPP_CMS_TEST_API':f'https://127.0.0.1:{base+33}',
   'FESTAPP_CMS_TEST_DATABASE':f'postgresql://postgres:postgres@127.0.0.1:{base+22}/postgres','FESTAPP_CMS_TEST_MARKER':project,'FESTAPP_CMS_TEST_ACTOR':prepared['actor'],
   'FESTAPP_CMS_TEST_PATH':'/managed-consent-test/' if platform=='wordpress' else '/','FESTAPP_CMS_TEST_ENGINE':engine}
  if platform=='wix':extra['FESTAPP_CMS_TEST_IFRAME']='1'
  if coop:extra['FESTAPP_CMS_EXPECT_COOP']='1'
  else:extra['FESTAPP_CMS_TEST_WITHDRAWAL']='1'
  output=run_browser(extra,label=f'case.{case_index}.{platform}.{engine}')
  lines=[line for line in output.splitlines() if line.startswith('PASS ')];assert lines,output
  for line in lines:phase(line)
  results.append({'platform':platform,'variant':variant,'engine':engine,'result':'passed','scenario':'blocked COOP fallback' if coop else 'grant/refusal/withdrawal/disable/stale export','boundary':'modeled CMP; modeled Wix Site mode'})
 if input_digests()!=source_inputs:raise RuntimeError('Fixture source changed during verification; repeat affected checks')
 (fixture/'result.json').write_text(json.dumps({'sourceInputs':source_inputs,'project':project,'basePort':base,'suite':args.suite,'cases':results,'state':'passed','productionWrites':False},indent=2)+'\n')
 phase(f'PASS complete owned CMS/backend matrix: {len(results)} cases; receipt {fixture}/result.json')
finally:
 if not args.keep:
  for p in reversed(processes):
   if p.poll() is None:
    os.killpg(p.pid,signal.SIGTERM)
    try:p.wait(timeout=10)
    except subprocess.TimeoutExpired:os.killpg(p.pid,signal.SIGKILL);p.wait()
  def stop_backend():
   try:
    stop_rest(project, run)
   finally:
    with timed_phase('cms.cleanup.backend'):database.close()
  cleanup_errors=[]
  with ThreadPoolExecutor(max_workers=3) as workers:
   pending=[]
   if started['backend']:pending.append(('backend',workers.submit(stop_backend)))
   if started['joomla']:pending.append(('joomla',workers.submit(run,['python3','scripts/environment.py','stop'],joomla,label='cleanup.joomla')))
   if started['wordpress']:pending.append(('wordpress',workers.submit(wordpress.stop)))
   for key,future in pending:
    try:future.result()
    except Exception as error:
     cleanup_errors.append(key)
     print(f'Owned {key} cleanup failed: {error}',file=sys.stderr)
  if cleanup_errors and sys.exc_info()[0] is None:raise RuntimeError('Owned CMS cleanup failed: '+','.join(cleanup_errors))
