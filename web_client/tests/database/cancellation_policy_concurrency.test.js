import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {setTimeout as delay} from 'node:timers/promises';
import pg from 'pg';
import {createTestWorkspace} from './runtime_workspace.js';
import {assertLocalDatabaseUrl, assertDisposableDatabase} from './disposable_database.js';

test('a concurrent form assignment is rechecked after acquiring the Unit publication lock', async () => {
  const lease = await createTestWorkspace();
  const clients = [];
  try {
    assertLocalDatabaseUrl(lease.databaseUrl);
    for (let i = 0; i < 3; i++) {
      const client = new pg.Client({connectionString: lease.databaseUrl});
      clients.push(client);
      await client.connect();
      await assertDisposableDatabase(client);
      await client.query("SET statement_timeout='15s'; SET festapp.email_wake='scheduled'");
    }
    const [control, first, second] = clients;
    for (const helper of ['assertions', 'payment_lifecycle_fixture']) {
      const path = new URL('../../../database/tests/helpers/' + helper + '.sql', import.meta.url);
      await control.query(readFileSync(path, 'utf8'));
    }
    const {rows: [{x}]} = await control.query('SELECT pg_temp.payment_fixture() x');
    const {rows: [{unit}]} = await control.query('SELECT unit FROM public.occasions WHERE id=$1', [x.occasion]);
    const rules = {
      name: 'Pilgrimage', scope: 'forms', formIds: [x.form], timezone: 'Europe/Prague',
      basis: 'gross', currency: 'CZK', startSource: 'occasion', dueDays: 7,
      reasons: {withdrawal: 'bands'}, bands: [{from: 0, to: null, method: 'review'}],
      profileId: '00000000-0000-0000-0000-000000000000',
    };
    for (const editor of [first, second]) {
      await editor.query("SELECT set_config('request.jwt.claim.sub',$1,false),set_config('request.jwt.claim.role','authenticated',false)", [x.actor]);
      await editor.query('SET ROLE authenticated');
    }
    const publish = (editor, version, proposal) => editor.query(
      'SELECT public.publish_cancellation_policy($1,$2,now(),$3) result', [unit, version, proposal]);
    const preview = async () => (await second.query(
      'SELECT public.preview_cancellation_policy_publication($1,now(),$2) impact', [unit, rules])).rows[0].impact;

    assert.equal((await preview()).confirmation, null);
    await first.query('BEGIN');
    await publish(first, 0, {...rules, name: 'First editor'});
    const pending = assert.rejects(publish(second, 0, rules), {code: '40001', message: 'CANCELLATION_POLICY_CHANGED'});
    let blocked = false;
    for (let i = 0; i < 200 && !blocked; i++) {
      const {rows} = await control.query('SELECT $1::int = ANY(pg_blocking_pids($2)) blocked', [first.processID, second.processID]);
      blocked = rows[0].blocked;
      if (!blocked) await delay(10);
    }
    await first.query('COMMIT');
    await pending;
    assert.ok(blocked, 'Second writer did not wait for the first publication');
    assert.equal((await preview()).assignments[0].before.name, 'First editor');
    await assert.rejects(publish(second, 1, rules), {message: 'CANCELLATION_ASSIGNMENT_CONFLICT'});
  } finally {
    await Promise.allSettled(clients.map(client => client.end()));
    await lease.release();
  }
});
