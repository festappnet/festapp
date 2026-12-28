import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { campaignSink as sink } from './campaign-rehearsal.mjs';
import { assertDisposableDatabase, assertLocalDatabaseUrl } from '../../web_client/tests/database/disposable_database.js';

const root = new URL('../../', import.meta.url);
const require = createRequire(new URL('web_client/package.json', root));
const { Client } = require('pg');
const connectionString = process.env.DATABASE_URL;
assertLocalDatabaseUrl(connectionString);
const db = new Client({ connectionString });

async function scalar(sql, args = []) {
  return (await db.query(sql, args)).rows[0].value;
}

async function rpc(name, placeholders, args = []) {
  await db.query('SAVEPOINT newsletter_rpc; SET LOCAL ROLE service_role');
  try {
    const value = await scalar('SELECT public.' + name + '(' + placeholders + ') value', args);
    await db.query('RESET ROLE; RELEASE SAVEPOINT newsletter_rpc');
    return value;
  } catch (error) {
    await db.query('ROLLBACK TO SAVEPOINT newsletter_rpc; RELEASE SAVEPOINT newsletter_rpc');
    throw error;
  }
}


const draft = { subject: 'Letní program', body: 'Vítejte na našem letním setkání.' };
const recipients = ['alena@example.invalid', 'barbora@example.invalid', 'cyril@example.invalid'];
await db.connect();
try {
  await assertDisposableDatabase(db);
  await db.query('BEGIN');
  await db.query(readFileSync(new URL('database/tests/helpers/buyer_email_fixture.sql', root), 'utf8'));
  await db.query(`SELECT set_config('request.jwt.claim.role','service_role',true),
    set_config('festapp.email_wake','scheduled',true);
    UPDATE public.email_messages SET workflow_state='cancelled' WHERE workflow_state IN ('blocked','pending','preparing','retry_wait');
    UPDATE public.email_capacity SET paused=false,worker_url=NULL,quota_at=now(),max_rate=10,daily_quota=1000,
      provider_sent_24h=0,shared_account=false,next_send_at=now(),circuit_until=NULL,probe_until=NULL,provider_outage_streak=0`);
  const fixture = await scalar('SELECT pg_temp.buyer_fixture() value');
  await db.query(`INSERT INTO public.newsletter_delivery_activation(organization,default_from,max_recipients,max_daily)
    VALUES($1,'sender@example.invalid',10,1)`, [fixture.org]);
  const command = (action, input, actor = fixture.actor) =>
    rpc('newsletter_unit_command', '$1,$2,$3,$4', [actor, fixture.unit, action, { workspace: 'mail', ...input }]);

  const campaignId = randomUUID();
  await assert.rejects(command('list', {}, randomUUID()), { code: 'PT403' });
  await command('importContacts', { consentConfirmed: true, contacts: recipients.map(email =>
    ({ email, source: 'Prezenční listina', consentedAt: '2025-01-01T10:00:00Z' })) });
  const content = sink({ action: 'seal', draft });
  const contentHash = createHash('sha256').update(JSON.stringify(draft)).digest('hex');
  const saved = await command('save', { campaignId, revision: 0, title: draft.subject, includeExternal: true, formIds: [], content, contentHash });
  const request = { campaignId, revision: saved.revision };
  const reviewed = await command('preview', request);
  assert.deepEqual(reviewed.recipientList, recipients);
  assert.equal(reviewed.maxRecipients, 1);
  // Exclude the third recipient. A rolling daily quota of one defers the second.
  const approval = { ...request, requestId: randomUUID(), previewKey: reviewed.previewKey, confirmedCount: 2, excludedRecipientMask: '04' };
  const queued = await command('confirm', approval);
  assert.equal(queued.counts.waiting, 1);
  await command('confirm', approval);
  assert.equal(await scalar('SELECT count(*)::int value FROM public.newsletter_recipients WHERE campaign_id=$1', [campaignId]), 2);
  assert.equal(await scalar('SELECT count(*)::int value FROM public.newsletter_recipients WHERE campaign_id=$1 AND message_id IS NOT NULL', [campaignId]), 1);

  const observed = new Set();
  for (const [index, eventType] of ['delivery', 'bounce'].entries()) {
    if (index) {
      // Expire the first rolling allowance in the disposable database.
      await db.query("UPDATE public.newsletter_runs SET expires_at=now()-interval '25 hours' WHERE campaign_id=$1", [campaignId]);
      await db.query("UPDATE public.newsletter_campaigns SET next_batch_at='-infinity' WHERE id=$1", [campaignId]);
      // Keep the send-rate check deterministic inside this single test transaction.
      await db.query(`UPDATE public.email_attempts a SET began_at=now()-interval '2 seconds'
        FROM public.newsletter_recipients r WHERE r.campaign_id=$1 AND r.message_id=a.message_id`, [campaignId]);
      await rpc('recover_scheduled_emails', '');
    }
    await db.query('UPDATE public.email_capacity SET next_send_at=now()');
    const row = await rpc('claim_email', '');
    assert.equal(row.message_kind, 'newsletter');
    const context = await rpc('get_newsletter_render_context', '$1,$2', [row.message_id, row.lease_token]);
    const snapshot = sink({ action: 'prepare', row, context });
    await rpc('prepare_email', '$1,$2,$3,$4', [row.message_id, row.lease_token, snapshot.prepared, snapshot.postAction]);
    const begin = await rpc('begin_email_send', '$1,$2', [row.attempt_id, row.lease_token]);
    assert.equal(begin.disposition, 'send');
    assert.equal((await rpc('begin_email_send', '$1,$2', [row.attempt_id, row.lease_token])).disposition, 'replay');

    const { providerId, captured } = sink({ action: 'send', prepared: begin.message.prepared });
    const [recipient] = captured.Destination.ToAddresses;
    assert.deepEqual(captured.Destination.ToAddresses, [recipient]);
    assert.ok(recipients.slice(0, 2).includes(recipient));
    assert.equal(observed.has(recipient), false);
    observed.add(recipient);
    assert.equal(captured.ConfigurationSetName, 'fixture-newsletter');
    assert.equal(captured.Content.Simple.Subject.Data, draft.subject);
    assert.ok(captured.Content.Simple.Body.Html.Data.includes(draft.body));
    assert.ok(captured.Content.Simple.Body.Text.Data.includes(draft.body));
    assert.ok(captured.Content.Simple.Headers.some(header => header.Name === 'List-Unsubscribe-Post'
      && header.Value === 'List-Unsubscribe=One-Click'));

    await rpc('finish_email_attempt', '$1,$2,$3,$4', [row.attempt_id, row.lease_token, 'accepted', providerId]);
    const feedback = { key: randomUUID(), provider_id: providerId, attempt_id: row.attempt_id,
      recipient, type: eventType, hard_bounce: eventType === 'bounce', time: new Date().toISOString() };
    await rpc('record_email_events', '$1', [JSON.stringify([feedback, feedback])]);
    await rpc('reconcile_email_events', '');
  }
  assert.deepEqual(observed, new Set(recipients.slice(0, 2)));
  assert.equal(await rpc('claim_email', ''), null);
  const report = await command('deliveryPage', { campaignId });
  assert.deepEqual(report.rows.map(row => row.state).sort(), ['bounce', 'delivery']);
  await assert.rejects(command('deliveryPage', { campaignId }, randomUUID()), { code: 'PT403' });
  console.log('PASS newsletter command → deferred queue → production renderer and SES request sink → delivery and bounce report');
} finally {
  await db.query('ROLLBACK');
  await db.end();
}
