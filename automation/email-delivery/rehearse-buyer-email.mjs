import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { spawnSync } from 'node:child_process';
import { randomUUID, createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { assertLocalDatabaseUrl, assertDisposableDatabase } from '../../web_client/tests/database/disposable_database.js';

const root = new URL('../../', import.meta.url);
const require = createRequire(new URL('web_client/package.json', root));
const { Client } = require('pg');
const connectionString = process.env.DATABASE_URL;
assertLocalDatabaseUrl(connectionString);
const db = new Client({ connectionString });
const service = (name, args) => 'select public.' + name + '(' + args + ') value';
async function scalar(sql, args = []) {
  return (await db.query(sql, args)).rows[0].value;
}
async function rpc(name, placeholders, args = []) {
  await db.query('SAVEPOINT buyer_sink_rpc; SET LOCAL ROLE service_role');
  try {
    const value = await scalar(service(name, placeholders), args);
    await db.query('RESET ROLE; RELEASE SAVEPOINT buyer_sink_rpc');
    return value;
  } catch (error) {
    await db.query('ROLLBACK TO SAVEPOINT buyer_sink_rpc; RELEASE SAVEPOINT buyer_sink_rpc');
    throw error;
  }
}
function sink(input) {
  const result = spawnSync('deno', ['run', '--frozen',
    '--lock=supabase/functions/deno.lock', '--allow-env', '--allow-read',
    'automation/email-delivery/buyer-email-rehearsal-render.ts'], {
    cwd: fileURLToPath(root), env: { ...process.env, SUPABASE_URL: 'http://127.0.0.1:1', SUPABASE_SERVICE_ROLE_KEY: 'fixture' }, input: JSON.stringify(input), encoding: 'utf8',
  });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout.trim().split('\n').at(-1));
}
async function prepare(row) {
  const context = await rpc('get_buyer_email_render_context', '$1,$2', [row.message_id, row.lease_token]);
  const result = sink({ action: 'prepare', row, context });
  await rpc('prepare_email', '$1,$2,$3,$4', [row.message_id, row.lease_token, result.prepared, result.postAction]);
}
const draft = { subject: 'Změna sálu', body: '{{greeting}},\n\n{{occasionTitle}} má vchod z nádvoří.\n\nDěkujeme <3', bodyFormat: 'template' };
const contentHash = createHash('sha256').update(JSON.stringify(draft)).digest('hex');

await db.connect();
try {
  await assertDisposableDatabase(db);
  await db.query('BEGIN');
  await db.query(readFileSync(new URL('database/tests/helpers/buyer_email_fixture.sql', root), 'utf8'));
  await db.query(`SELECT set_config('request.jwt.claim.role','service_role',true);
    UPDATE public.email_messages SET workflow_state='cancelled' WHERE workflow_state IN ('blocked','pending','preparing','retry_wait');
    UPDATE public.email_capacity SET paused=false,worker_url=NULL,quota_at=now(),max_rate=10,daily_quota=1000,
      provider_sent_24h=0,shared_account=false,next_send_at=now(),circuit_until=NULL,probe_until=NULL,provider_outage_streak=0`);
  const fixture = await scalar('select pg_temp.buyer_fixture() value');
  const banner = 'https://img.festapp.net/images/internal-rehearsal.jpg';
  await db.query("update public.units set data=coalesce(data,'{}')||jsonb_build_object('email_banner',$2::text) where id=$1", [fixture.unit, banner]);
  await db.query("insert into public.email_wrappers(unit,organization,title,html) values($1,$2,'Rehearsal',public.email_banner_wrapper_internal($3,'Rehearsal'))", [fixture.unit, fixture.org, banner]);
  const content = sink({ action: 'seal', draft });
  const command = (action, input) => rpc('buyer_email_command', '$1,$2,$3,$4', [fixture.actor, fixture.occasion, action, input]);
  const previewDraft = () => command('preview', { contentHash });
  const addOrder = (address) => scalar('select pg_temp.buyer_order($1,$2) value', [fixture, address]);
  const ownAddress = 'organizer-fixture@example.invalid';
  const buyerAddress = 'buyer-fixture@example.invalid';
  const willSkip = 'cancelled-fixture@example.invalid';
  const excludedAddress = 'excluded-fixture@example.invalid';
  await addOrder(buyerAddress);
  await addOrder(willSkip);
  await addOrder(excludedAddress);
  assert.equal((await previewDraft()).testAvailable, false);
  await scalar('select pg_temp.buyer_mailbox_proof($1,$2) value', [fixture, ownAddress]);
  const preview = await previewDraft();
  assert.equal(preview.testAvailable, true);
  assert.equal(preview.recipients, 3);
  assert.equal(preview.bannerUrl, banner);
  assert.deepEqual(preview.recipientList.map((row) => row.address),
    [buyerAddress, willSkip, excludedAddress]);
  const excludedRecipientIds = [preview.recipientList.find((row) => row.address === excludedAddress).id];
  const test = await command('test', { content, contentHash, requestId: randomUUID() });
  const send = { content, contentHash, requestId: randomUUID(), previewId: preview.previewId, confirmedCount: 2, operational: true, excludedRecipientIds };
  const batch = await command('send', send);
  assert.equal((await command('send', send)).id, batch.id);
  assert.equal(await scalar('select count(*)::int value from public.email_messages where buyer_email_batch_id=$1 and recipient=$2',
    [batch.id, excludedAddress]), 0);
  await db.query("UPDATE public.email_messages SET target_time=now()-interval '1 second' WHERE buyer_email_batch_id IN ($1,$2) AND recipient<>$3", [test.id, batch.id, willSkip]);
  const expected = new Set([ownAddress, buyerAddress]);
  let notices = 0;
  let providerCalls = 0;
  let delivered;
  while (expected.size) {
    await db.query('UPDATE public.email_capacity SET next_send_at=now()');
    const row = await rpc('claim_email', '');
    assert.equal(row.message_kind, 'buyer_notice');
    await prepare(row);
    const begin = await rpc('begin_email_send', '$1,$2', [row.attempt_id, row.lease_token]);
    assert.equal(begin.disposition, 'send');
    assert.equal((await rpc('begin_email_send', '$1,$2', [row.attempt_id, row.lease_token])).disposition, 'replay');
    const { providerId, captured } = sink({ action: 'send', prepared: begin.message.prepared });
    providerCalls++;
    const recipient = captured.Destination.ToAddresses[0];
    assert.equal(expected.delete(recipient), true);
    assert.deepEqual(captured.Destination.ToAddresses, [recipient]);
    assert.equal(captured.Destination.BccAddresses, undefined);
    assert.equal(captured.ConfigurationSetName, 'fixture-no-tracking');
    assert.equal(captured.Content.Simple.Body.Html.Data.split(banner).length, 2);
    assert.match(captured.Content.Simple.Body.Html.Data, /<p>Dobrý den,<\/p><p>Jarní koncert má vchod z nádvoří/);
    assert.match(captured.Content.Simple.Body.Html.Data, /Děkujeme &lt;3/);
    assert.doesNotMatch(captured.Content.Simple.Body.Html.Data, /Zpráva pořadatele akce|<h2/);
    assert.deepEqual(captured.ReplyToAddresses, ['organizer@example.com']);
    assert.equal(captured.Content.Simple.Subject.Data, recipient === ownAddress ? '[TEST] ' + draft.subject : draft.subject);
    if (recipient === buyerAddress) {
      notices++;
      // Disable during the already-issued permit, before journaling acceptance.
      await db.query('DELETE FROM public.buyer_email_activation WHERE organization=$1', [fixture.org]);
    }
    await rpc('finish_email_attempt', '$1,$2,$3,$4', [row.attempt_id, row.lease_token, 'accepted', providerId]);
    const type = recipient === buyerAddress ? 'delivery' : 'send';
    const feedback = { key: randomUUID(), provider_id: providerId, attempt_id: row.attempt_id, recipient, type, time: new Date().toISOString() };
    await rpc('record_email_events', '$1', [JSON.stringify([feedback, feedback])]);
    if (type === 'delivery') delivered = feedback;
  }
  assert.equal(notices, 1);
  assert.equal(providerCalls, 2);
  assert.equal((await rpc('claim_email', '')).skipped, true);
  await assert.rejects(command('status', { batchId: batch.id }), { code: 'PT403' });
  assert.deepEqual(await scalar('select public.buyer_email_counts_internal($1) value', [batch.id]), { delivered: 1, skipped: 1 });
  assert.deepEqual(await scalar('select public.buyer_email_counts_internal($1) value', [test.id]), { accepted: 1 });
  await rpc('recover_email_delivery', '');
  assert.equal(await scalar('select count(*)::int value from public.buyer_email_batches where content is not null'), 0);
  // A sibling's unresolved attempt must not retain this resolved address.
  await db.query("UPDATE public.buyer_email_batches SET expires_at=now()-interval '31 days' WHERE id=$1", [batch.id]);
  await db.query("UPDATE public.email_messages SET workflow_state='unknown' WHERE buyer_email_batch_id=$1 AND recipient=$2", [batch.id, willSkip]);
  await rpc('recover_email_delivery', '');
  assert.equal(await scalar('select count(*)::int value from public.email_messages where buyer_email_batch_id=$1 and recipient is not null', [batch.id]), 1);
  assert.deepEqual(await scalar('select public.buyer_email_counts_internal($1) value', [batch.id]), { delivered: 1, unknown: 1 });
  await db.query("UPDATE public.email_messages SET workflow_state='cancelled' WHERE buyer_email_batch_id=$1 AND workflow_state='unknown'", [batch.id]);
  await rpc('recover_email_delivery', '');
  assert.equal(await scalar('select count(*)::int value from public.email_messages where buyer_email_batch_id=$1 and recipient is not null', [batch.id]), 0);
  const lateBounce = { ...delivered, key: randomUUID(), type: 'bounce', hard_bounce: true };
  await rpc('record_email_events', '$1', [JSON.stringify([lateBounce, delivered])]);
  assert.deepEqual(await scalar('select archived_counts value from public.buyer_email_batches where id=$1', [batch.id]), { undeliverable: 1, skipped: 1 });
  assert.equal(await scalar('select recipient value from public.email_delivery_events where event_key=$1', [lateBounce.key]), '');
  console.log('PASS isolated buyer sink: two provider calls, test and delivery, disable, partial redaction, and late feedback.');
} finally {
  await db.query('ROLLBACK');
  await db.end();
}
