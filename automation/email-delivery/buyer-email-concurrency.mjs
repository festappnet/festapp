import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';
import { assertLocalDatabaseUrl, assertDisposableDatabase } from '../../web_client/tests/database/disposable_database.js';

const require = createRequire(new URL('../../web_client/package.json', import.meta.url));
const { Client } = require('pg');
const connectionString = process.env.DATABASE_URL;
assertLocalDatabaseUrl(connectionString);
const [seed, a, b] = Array.from({ length: 3 }, () => new Client({ connectionString, statement_timeout: 8000, lock_timeout: 5000 }));
const scalar = async (client, source, args = []) => (await client.query(source, args)).rows[0].value;

async function blocked(waiting, holder, pending) {
  let settled = false;
  void pending.then(() => { settled = true; }, () => { settled = true; });
  for (let i = 0; i < 60; i++) {
    assert.equal(settled, false, 'operation crossed an uncommitted domain fence');
    if (await scalar(seed, 'select $2=any(pg_blocking_pids($1)) value', [waiting.processID, holder.processID])) return;
    await sleep(20);
  }
  assert.fail('database did not observe the expected lock wait');
}

await Promise.all([seed.connect(), a.connect(), b.connect()]);
try {
  await assertDisposableDatabase(seed);
  for (const db of [seed, a, b]) await db.query("SELECT set_config('request.jwt.claim.role','service_role',false)");
  await seed.query(readFileSync(new URL('../../database/tests/helpers/buyer_email_fixture.sql', import.meta.url), 'utf8'));
  const f = await scalar(seed, 'select pg_temp.buyer_fixture() value');
  const first = await scalar(seed, 'select pg_temp.buyer_order($1,$2) value', [f, 'concurrent-1@example.invalid']);
  const second = await scalar(seed, 'select pg_temp.buyer_order($1,$2) value', [f, 'concurrent-2@example.invalid']);
  await seed.query(`UPDATE public.email_capacity SET quota_at=now(),daily_quota=10000,max_rate=10,provider_sent_24h=0,
   shared_account=false,paused=false,worker_url=NULL,next_send_at=now(),circuit_until=NULL,probe_until=NULL,provider_outage_streak=0`);
  const draft = { contentHash: 'a'.repeat(64), content: { ciphertext: 'fixture' } };
  const command = (db, action, input) => scalar(db, 'select public.buyer_email_command($1,$2,$3,$4) value', [f.actor, f.occasion, action, input]);
  const prepareRequest = async () => ({ ...draft, requestId: randomUUID(),
    previewId: (await command(seed, 'preview', draft)).previewId, confirmedCount: 2, operational: true });
  const firstRequest = await prepareRequest();
  const secondRequest = await prepareRequest();
  await a.query('BEGIN');
  const batch = await command(a, 'send', firstRequest);
  const parallel = command(b, 'send', secondRequest);
  await blocked(b, a, parallel);
  await a.query('COMMIT');
  assert.equal((await parallel).id, batch.id);
  assert.equal(await scalar(seed, 'select count(*)::int value from public.email_messages where buyer_email_batch_id=$1', [batch.id]), 2);
  assert.equal((await command(a, 'status', { requestId: firstRequest.requestId })).id, batch.id);

  // The due times make this fixture independent of address hash order.
  await seed.query("UPDATE public.email_messages SET target_time=now()-interval '5 seconds' WHERE buyer_email_batch_id=$1 AND recipient='concurrent-1@example.invalid'", [batch.id]);
  const prepare = async () => {
    const row = await scalar(seed, 'select public.claim_email() value');
    assert.equal(row.message_kind, 'buyer_notice');
    await scalar(seed, "select public.prepare_email($1,$2,'{\"ciphertext\":\"fixture\"}','{}') value", [row.message_id, row.lease_token]);
    return [row.attempt_id, row.lease_token];
  };
  const begin = (client, params) => scalar(client, 'select public.begin_email_send($1,$2) value', params);

  const firstAttempt = await prepare();
  await a.query('BEGIN');
  await a.query("UPDATE eshop.orders SET data=jsonb_build_object('email','changed-address@example.invalid') WHERE id=$1", [first]);
  assert.equal((await begin(b, firstAttempt)).disposition, 'deferred');
  const essential = await scalar(b, "select public.enqueue_email('sign_in',jsonb_build_object('organization',$1::bigint),'essential-while-locked@example.invalid','{}',$2) value", [f.org, randomUUID()]);
  const authClaim = await scalar(b, 'select public.claim_email() value');
  assert.equal(authClaim.message_id, essential.message_id);
  await scalar(b, "select public.prepare_email($1,$2,'{\"ciphertext\":\"fixture\"}','{}') value", [authClaim.message_id, authClaim.lease_token]);
  const authPermit = [authClaim.attempt_id, authClaim.lease_token];
  assert.equal((await begin(b, authPermit)).disposition, 'send');
  await scalar(b, "select public.finish_email_attempt($1,$2,'accepted','concurrent-essential-sink') value", authPermit);
  await seed.query('UPDATE public.email_capacity SET next_send_at=now()');

  await seed.query("UPDATE public.email_messages SET target_time=now()-interval '5 seconds' WHERE message_id=(SELECT message_id FROM public.email_attempts WHERE attempt_id=$1)", [firstAttempt[0]]);
  await a.query('COMMIT');
  assert.equal((await scalar(seed, 'select public.claim_email() value')).skipped, true);

  const secondAttempt = await prepare();
  await a.query('BEGIN');
  assert.equal((await begin(a, secondAttempt)).disposition, 'send');
  const revoke = b.query('UPDATE public.unit_users SET is_manager=false WHERE unit=$1 AND "user"=$2', [f.unit, f.actor]);
  await blocked(b, a, revoke);
  await a.query('COMMIT');
  await revoke;
  await scalar(seed, "select public.finish_email_attempt($1,$2,'accepted','concurrent-sink-receipt') value", secondAttempt);
  await assert.rejects(command(a, 'send', firstRequest), { code: 'PT403' });
  assert.equal(await scalar(seed, 'select state value from public.email_attempts where attempt_id=$1', [secondAttempt[0]]), 'accepted');
  assert.ok(second);
  console.log('PASS concurrent confirmation, old contact fence, and permit-before-revocation boundary.');
} finally {
  await Promise.allSettled([a.query('ROLLBACK'), b.query('ROLLBACK')]);
  await Promise.all([seed.end(), a.end(), b.end()]);
}
