import test from 'node:test';
import {readFileSync} from 'node:fs';
import assert from 'node:assert/strict';
import {cleanArtifacts, retentionPlan, publicationFromJob, readJobLog} from '../release/artifact_retention.mjs';

const now = Date.parse('2026-10-28T12:00:00Z');
const sha = 'a'.repeat(40);
function fixture() {
  const run = {id: 42, head_branch: 'main', head_sha: sha, status: 'completed', conclusion: 'success',
    path: '.github/workflows/android-candidate.yml'};
  const artifact = (id, name, age) => ({id, name, size_in_bytes: 100, expired: false,
    workflow_run: {id: 42, head_sha: sha}, created_at: new Date(now - age * 86400000).toISOString()});
  const artifacts = [artifact(1, `android-candidate-one-${sha}`, 8),
    artifact(2, `android-candidate-two-${sha}`, 2),
    artifact(3, `android-raw-two-${sha}-42`, 2),
    artifact(4, `android-raw-three-${sha}-42`, 2),
    artifact(5, `android-raw-four-${sha}-42`, 4), artifact(6, 'release-evidence', 90)];
  const deleted = [];
  const api = {publications: async () => [], activeRuns: async () => [], artifacts: async () => artifacts,
    run: async () => run, remove: async id => { deleted.push(id); }};
  return {artifacts, runs: [run], now, api, deleted};
}

test('prunes historical 30-day candidates at seven days and raw duplicates, preserving recent recovery and evidence', () => {
  const f = fixture();
  assert.deepEqual(retentionPlan(f).map(a => a.id), [1, 3, 5]);
  f.runs[0].conclusion = 'failure';
  assert.deepEqual(retentionPlan(f).map(a => a.id), [1, 5]);
});

test('unknown names, mismatched run IDs, branches and workflow provenance never authorize deletion', () => {
  for (const change of [r => r.head_branch = 'prod/one', r => r.status = 'in_progress',
    r => r.path = '.github/workflows/unrelated.yml', r => r.head_sha = 'b'.repeat(40), r => r.id = 99]) {
    const f = fixture(); change(f.runs[0]);
    assert.deepEqual(retentionPlan(f), []);
  }
  const f = fixture(); f.artifacts.forEach(a => a.created_at = 'invalid');
  assert.deepEqual(retentionPlan(f), []);
});

test('dry run is read only; apply removes exactly planned IDs and reports remaining storage', async () => {
  const f = fixture();
  const plan = await cleanArtifacts(f);
  assert.deepEqual(f.deleted, []);
  const applied = await cleanArtifacts({...f, apply: true});
  assert.deepEqual(f.deleted, plan.removed.map(a => a.id));
  assert.equal(applied.bytes, 300);
  assert.equal(applied.retainedBytes, 300);
});

test('explicit AV retirement applies only to the exact archived superseded candidate', async () => {
  const f = fixture();
  const candidate = f.artifacts[1];
  candidate.name = `android-candidate-absolventskyvelehrad-${sha}`;
  candidate.digest = 'sha256:' + 'c'.repeat(64);
  const newer = 'b'.repeat(40);
  const options = {...f, retireAV: {[candidate.id]: candidate.digest}};
  f.api.avHead = async () => newer;
  f.api.isAncestor = async (source, head) => source === sha && head === newer;
  const planned = await cleanArtifacts(options);
  assert.deepEqual(planned.removed.map(artifact => artifact.id), [candidate.id]);
  assert.deepEqual(f.deleted, []);

  await assert.rejects(cleanArtifacts({...options, apply: true,
    retireAV: {[candidate.id]: 'sha256:' + 'd'.repeat(64)}}), /not the archived/);
  f.api.avHead = async () => sha;
  await assert.rejects(cleanArtifacts({...options, apply: true}), /not the archived/);

  let headReads = 0;
  f.api.avHead = async () => ++headReads === 1 ? newer : 'e'.repeat(40);
  await assert.rejects(cleanArtifacts({...options, apply: true}), /branch advanced/);
  assert.deepEqual(f.deleted, []);

  f.api.avHead = async () => newer;
  await cleanArtifacts({...options, apply: true});
  assert.deepEqual(f.deleted, [candidate.id]);
});

test('CI evidence counts toward total storage without consuming the Android budget', async () => {
  const f = fixture();
  f.artifacts[5].name = 'ci-server-policy-1';
  f.artifacts[5].size_in_bytes = 235 * 1024 * 1024;
  f.artifacts.push({...f.artifacts[1], id: 7, expired: true});
  const result = await cleanArtifacts(f);
  assert.equal(result.retainedBytes, 235 * 1024 * 1024 + 200);
  assert.equal(result.retainedAndroidBytes, 200);
});

test('active consumers, consumers starting during planning and API errors prevent deletion', async () => {
  const f = fixture();
  const active = [{path: '.github/workflows/android-production.yml'}];
  f.api.activeRuns = async () => active;
  assert.match((await cleanArtifacts({...f, apply: true})).skipped, /active or queued/);
  assert.deepEqual(f.deleted, []);
  let reads = 0;
  f.api.activeRuns = async () => ++reads === 1 ? [] : active;
  await assert.rejects(cleanArtifacts({...f, apply: true}), /started during planning/);
  assert.deepEqual(f.deleted, []);
  f.api.activeRuns = async () => [];
  f.api.run = async () => { throw Error('HTTP 403'); };
  await assert.rejects(cleanArtifacts({...f, apply: true}), /403/);
  assert.deepEqual(f.deleted, []);
});


test('completed exact production publication retires a candidate inside its promotion window', () => {
  const f = fixture();
  f.publications = [{candidateRunId:42, candidateName:`android-candidate-two-${sha}`, productionRunId:80}];
  assert.deepEqual(retentionPlan(f).map(a=>a.id), [1,2,3,5]);
});


const publicationFixture = () => JSON.parse(readFileSync(new URL('./fixtures/android_published_candidate.json', import.meta.url)));
test('replays actual successful candidate download and completed Play readback boundaries', () => {
  const f = publicationFixture();
  assert.deepEqual(publicationFromJob(f.run,f.job,f.log), {
    candidateName:'android-candidate-cavfotofest-e2fb67b22ffad245fb65d0f121085acc74d4b463',
    candidateRunId:43695254882,productionRunId:43696918865,jobId:132759465611,
    packageName:'fstapp.cav',versionCode:1143,
  });
});

test('failed, skipped, foreign, ambiguous and incomplete publication evidence never retires candidates', () => {
  const changes = [f=>f.run.path='.github/workflows/unrelated.yml', f=>f.run.head_branch='prod/cavfotofest',
    f=>f.run.event='pull_request', f=>f.run.status='in_progress', f=>f.run.conclusion='failure',
    f=>f.job.conclusion='failure', f=>f.job.run_id=1,
    f=>f.job.steps.find(s=>s.name==='Read production state back from Google Play').conclusion='skipped',
    f=>f.job.steps.find(s=>s.name==='Verify the downloaded receipt and hash').conclusion='failure',
    f=>f.log=f.log.replace('PLAY_EXPECTED_VERSION_CODE: 1143','PLAY_EXPECTED_VERSION_CODE: 1144'),
    f=>f.log=f.log.replace('PLAY_PACKAGE: fstapp.cav','PLAY_PACKAGE: fstapp.fstapp'),
    f=>f.log=f.log.replace('run-id: 43695254882','run-id: 0'), f=>f.log+=f.log];
  for (const change of changes) {
    const f=publicationFixture();change(f);
    assert.equal(publicationFromJob(f.run,f.job,f.log),null);
  }
  for (const publication of [
    {candidateRunId:99,candidateName:`android-candidate-two-${sha}`},
    {candidateRunId:42,candidateName:`android-candidate-other-${sha}`},
  ]) assert.deepEqual(retentionPlan({...fixture(),publications:[publication]}).map(a=>a.id),[1,3,5]);
});

test('applied retirement includes the exact publication receipt and still blocks active operations', async () => {
  const f=fixture();
  const publication={candidateRunId:42,candidateName:`android-candidate-two-${sha}`,productionRunId:80};
  f.api.publications=async()=>[publication];
  const result=await cleanArtifacts({...f,apply:true});
  assert.deepEqual(f.deleted,[1,2,3,5]);
  assert.deepEqual(result.removed.find(a=>a.id===2).publication,publication);
  assert.equal(result.retainedBytes,200);
});

test('the forbidden original Android app is excluded before producer lookup and deletion', async () => {
  const f=fixture();
  f.artifacts.push({...f.artifacts[0],id:99,name:`android-candidate-festapp-${sha}`,workflow_run:{id:99,head_sha:sha}});
  f.api.run=async id=>{assert.notEqual(id,99);return f.runs[0];};
  await cleanArtifacts({...f,apply:true});
  assert.ok(!f.deleted.includes(99));
});


test('captures old CLI log data privately without sending an unsupported flag', () => {
  const f=publicationFixture();const calls=[];
  const log=readJobLog(f.job.id,(command,args,options)=>{
    calls.push({command,args,options});
    assert.ok(!args.includes('--allow-escape-sequences'));
    return Buffer.from(f.log.replace('##[group]','\x1b[36m##[group]\x1b[0m'));
  });
  assert.equal(calls.length,1);
  assert.deepEqual(calls[0].options.stdio,['ignore','pipe','pipe']);
  assert.equal(log.includes('\x1b'),false);
  assert.ok(publicationFromJob(f.run,f.job,log));
});

test('replays hosted gh escape rejection through the real read-only recovery executor', () => {
  const f=publicationFixture();const calls=[];
  const rejection=Object.assign(new Error('Command failed: gh api job/logs'),{status:1,
    stderr:Buffer.from('the response contains terminal escape sequences; pass --allow-escape-sequences to output it anyway\n')});
  const log=readJobLog(f.job.id,(command,args,options)=>{
    calls.push(args);
    if(calls.length===1) throw rejection;
    assert.deepEqual(options.stdio,['ignore','pipe','pipe']);
    return Buffer.from(f.log);
  });
  const endpoint=`repos/festappnet/festapp/actions/jobs/${f.job.id}/logs`;
  assert.deepEqual(calls,[['api',endpoint],['api','--allow-escape-sequences',endpoint]]);
  assert.ok(publicationFromJob(f.run,f.job,log));
});

test('auth, network and other CLI errors fail closed without retries; recovery also has one attempt', () => {
  for(const error of [Object.assign(new Error('HTTP403'),{status:1,stderr:Buffer.from('HTTP403')}),
    Object.assign(new Error('network failure'),{status:2,stderr:Buffer.from('network failure')})]) {
    let calls=0;
    assert.throws(()=>readJobLog(42,()=>{calls++;throw error;}),e=>e===error);
    assert.equal(calls,1);
  }
  let calls=0;
  assert.throws(()=>readJobLog(42,()=>{calls++;throw Object.assign(new Error('escape rejection'),{status:1,
    stderr:Buffer.from('the response contains terminal escape sequences; pass --allow-escape-sequences to output it anyway')});}),/escape rejection/);
  assert.equal(calls,2);
});
