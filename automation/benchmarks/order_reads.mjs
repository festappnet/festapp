// Compare the installed reader with a candidate inside one disposable rollback.
// DATABASE_URL=... pnpm exec node ../automation/benchmarks/order_reads.mjs
// Optional --baseline-sql restores a saved pre-change function definition file.
// For large administration grids pass --admin-grids --rows 500 (or 1500),
// --baseline-sql and --candidate-sql. Run on a disposable canonical local DB.
import assert from 'node:assert/strict';
import fs from '../lib/migration_inputs.mjs';
import { createRequire } from 'node:module';
import { assertLocalDatabaseUrl, assertDisposableDatabase } from '../../web_client/tests/database/disposable_database.js';

const require = createRequire(new URL('../../web_client/package.json', import.meta.url));
const { Client } = require('pg');
const root = new URL('../../', import.meta.url);
const read = path => fs.readFileSync(new URL(path, root), 'utf8');
const databaseUrl = process.env.DATABASE_URL;
assert.ok(databaseUrl, 'DATABASE_URL must identify a local disposable database');
assertLocalDatabaseUrl(databaseUrl);
const client = new Client({ connectionString: databaseUrl, statement_timeout: 30000 });
function option(name) {
  const index = process.argv.indexOf(name);
  if (index === -1) return undefined;
  const value = process.argv[index + 1];
  assert.ok(value && !value.startsWith('--'), `${name} requires a value`);
  return value;
}

const adminGrids = process.argv.includes('--admin-grids');
const baselineFile = option('--baseline-sql');
const candidateFile = option('--candidate-sql');
const rowCount = Number(option('--rows') ?? 113);
const sampleCount = Number(option('--samples') ?? 5);
assert.ok(Number.isInteger(rowCount) && rowCount >= 2 && rowCount <= 3000);
assert.ok(Number.isInteger(sampleCount) && sampleCount >= 3 && sampleCount <= 100);
assert.ok(!adminGrids || baselineFile && candidateFile,
  'Admin grids require explicit baseline and candidate SQL files');
const candidate = candidateFile ? fs.readFileSync(candidateFile, 'utf8') :
  read('supabase/migrations/20261111123041_order_read_performance.sql');
const minimumSpeedup = Number(process.env.FESTAPP_ORDER_READ_MIN_SPEEDUP ?? 0);
assert.ok(Number.isFinite(minimumSpeedup) && minimumSpeedup >= 0 && minimumSpeedup < 1);

// Capacity snapshots deliberately use clock_timestamp(), even in one transaction.
function comparable(value) {
  if (Array.isArray(value)) return value.map(comparable);
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.entries(value)
      .filter(([key]) => key !== 'serverTime')
      .map(([key, item]) => [key, comparable(item)]));
  }
  return value;
}

await client.connect();
try {
  await assertDisposableDatabase(client);
  await client.query('BEGIN');
  if (baselineFile) await client.query(fs.readFileSync(baselineFile, 'utf8'));
  if (adminGrids) await client.query('DROP INDEX IF EXISTS public.event_users_saved_event_idx');
  for (const file of [
    'database/tests/helpers/assertions.sql', 'database/tests/scanning/fixture.sql',
    'database/tests/helpers/payment_lifecycle_fixture.sql',
    'database/tests/helpers/refund_operation_fixture.sql',
  ]) await client.query(read(file));
  const { rows: [{ x }] } = await client.query('SELECT pg_temp.refund_fixture() x');
  await client.query('INSERT INTO public.occasion_link_reservations(slug,occasion) VALUES($1,$2)', [x.link, x.occasion]);
  // Use real ticket links and e-mail history. Unrelated ledger rows expose
  // repeated scans that would be invisible against an empty ledger.
  await client.query(`DO $fixture$
    DECLARE i int; pi bigint; oid bigint; tid bigint;
    BEGIN
      FOR i IN 2..${rowCount} LOOP
        INSERT INTO eshop.payment_info(bank_account,variable_symbol,amount,paid,currency_code,payment_method)
        VALUES(${Number(x.bank)},900000000+i,1000,0,'CZK','bank') RETURNING id INTO pi;
        INSERT INTO eshop.orders(occasion,form,price,state,currency_code,payment_info,order_symbol,order_sequence,data)
        SELECT occasion,form,price,state,currency_code,pi,public.generate_order_symbol(),i,
          data||jsonb_build_object('email','benchmark-'||i||'@example.invalid')
        FROM eshop.orders WHERE id=${Number(x.order)} RETURNING id INTO oid;
        INSERT INTO eshop.tickets(occasion,state,ticket_symbol)
        VALUES(${Number(x.occasion)},'ordered',public.generate_order_symbol()) RETURNING id INTO tid;
        INSERT INTO eshop.order_product_ticket("order",product,ticket) VALUES(oid,${Number(x.product)},tid);
        UPDATE eshop.orders SET data=jsonb_set(data,'{tickets,0,id}',to_jsonb(tid)) WHERE id=oid;
        -- Synthetic, already accepted history for a read benchmark.
        INSERT INTO public.email_messages(target_time,code,data,organization,occasion,unit,order_id,
          message_kind,dedupe_key,input_hash,recipient,source_version,workflow_state,created_at,delivered_at,bounced_at)
        SELECT now(),'TICKET_ORDER_CONFIRMATION','{}',${Number(x.organization)},${Number(x.occasion)},${Number(x.unit)},oid,
          'order_confirmation','order-read-benchmark-'||oid,'order-read-benchmark-'||oid,
          'benchmark-'||i||'@example.invalid',email_payment_version,'accepted',now()-interval '2 days',
          CASE WHEN i%5<>0 THEN now()-interval '1 day' END,
          CASE WHEN i%5=0 THEN now()-interval '1 day' END
        FROM eshop.orders WHERE id=oid;
      END LOOP;
    END $fixture$;`);
  await client.query(`INSERT INTO eshop.transactions(date,amount,currency,bank_account_id)
    SELECT now(),100,'CZK',$1 FROM generate_series(1,4284)`, [x.bank]);
  // A larger hall has many saved layout nodes even when only some seats have
  // been ordered. Every ticket here has a real current seat binding.
  await client.query(`DO $seating$
    DECLARE bp bigint; group_node uuid:=gen_random_uuid(); seat_node uuid; spot bigint; item record;
      nodes jsonb:=jsonb_build_array(jsonb_build_object('id',group_node,'kind','group','label','12',
        'width',1,'height',1,'transform',jsonb_build_object('x',0,'y',0,'rotation',0)));
    BEGIN
      INSERT INTO eshop.blueprints(organization,occasion,title)
      VALUES(${Number(x.organization)},${Number(x.occasion)},'Velký sál') RETURNING id INTO bp;
      FOR item IN SELECT opt.id,row_number() OVER(ORDER BY opt.id) ordinal FROM eshop.order_product_ticket opt
        JOIN eshop.orders o ON o.id=opt."order" WHERE o.occasion=${Number(x.occasion)} LOOP
        seat_node:=gen_random_uuid();
        INSERT INTO eshop.spots(occasion,title,blueprint,order_product_ticket)
        VALUES(${Number(x.occasion)},item.ordinal::text,bp,item.id) RETURNING id INTO spot;
        INSERT INTO eshop.blueprint_seat_bindings(blueprint,node_id,spot,group_node) VALUES(bp,seat_node,spot,group_node);
        nodes:=nodes||jsonb_build_array(jsonb_build_object('id',seat_node,'kind','seat','parentId',group_node,
          'width',40,'height',40,'transform',jsonb_build_object('x',60,'y',60,'rotation',0)));
      END LOOP;
      SELECT nodes||coalesce(jsonb_agg(jsonb_build_object('id',gen_random_uuid(),'kind','seat','parentId',group_node,
        'width',40,'height',40,'transform',jsonb_build_object('x',100,'y',100,'rotation',0))),'[]')
      INTO nodes FROM generate_series(1,${Math.max(0, 999 - rowCount)});
      UPDATE eshop.blueprints SET layout=jsonb_set(layout,'{nodes}',nodes) WHERE id=bp;
    END $seating$;`);
  // Histories promise ordering by creation time, with no tie-break contract.
  // Make synthetic same-transaction creation times distinct for exact parity.
  await client.query("UPDATE public.email_messages SET created_at=created_at+id*interval '1 microsecond' WHERE occasion=$1", [x.occasion]);
  const { rows: [workload] } = await client.query(`SELECT
    (SELECT count(*)::int FROM eshop.orders WHERE occasion=$1) orders,
    (SELECT count(*)::int FROM eshop.tickets WHERE occasion=$1) tickets,
    (SELECT count(*)::int FROM public.email_messages WHERE occasion=$1 AND order_id IS NOT NULL) messages,
    (SELECT count(*)::int FROM eshop.spots WHERE occasion=$1 AND order_product_ticket IS NOT NULL) seats,
    (SELECT jsonb_array_length(layout->'nodes') FROM eshop.blueprints WHERE occasion=$1) nodes`, [x.occasion]);
  assert.equal(workload.orders, rowCount);
  assert.equal(workload.tickets, rowCount);
  assert.ok(workload.messages >= rowCount, 'Every order needs email history in this workload');
  assert.equal(workload.seats, rowCount);
  assert.equal(workload.nodes, Math.max(1000, rowCount + 1));
  console.log('workload:', JSON.stringify(workload));
  await client.query("SELECT set_config('request.jwt.claim.sub',$1,true)", [x.actor]);
  if (adminGrids) {
    await client.query('UPDATE public.occasion_users SET is_editor_view=true WHERE occasion=$1 AND "user"=$2',
      [x.occasion, x.actor]);
    await client.query(`WITH slots AS (
      INSERT INTO public.events(occasion,title,start_time,end_time)
      SELECT $1,'Program '||n,now()+n*interval '1 minute',now()+(n+1)*interval '1 minute'
      FROM generate_series(1,$2) n RETURNING id
    )
    INSERT INTO public.event_users_saved(event,"user") SELECT id,$3 FROM slots`, [x.occasion, rowCount, x.actor]);

    // Reproduce the global saved-activity table the occasion query reads in
    // production. The extra rows belong to an entirely different program.
    await client.query(`DO $program$
      DECLARE background bigint; reader uuid; alias text; readers uuid[] := '{}';
      BEGIN
        INSERT INTO public.occasions(title,link,organization,unit,start_time,end_time)
        VALUES ('Other program','other-'||gen_random_uuid(),${Number(x.organization)},${Number(x.unit)},
          now(),now()+interval '2 days') RETURNING id INTO background;
        FOR i IN 1..32 LOOP
          alias:='program-reader-'||gen_random_uuid();
          PERFORM public.create_user_for_test(alias,alias||'@example.invalid');
          reader:=public.get_user_id(alias);
          readers:=array_append(readers,reader);
        END LOOP;
        WITH events AS (
          INSERT INTO public.events(occasion,title,start_time,end_time)
          SELECT background,'Other event '||n,now(),now()+interval '1 minute'
          FROM generate_series(1,1500) n RETURNING id
        )
        INSERT INTO public.event_users_saved(event,"user")
        SELECT events.id, member FROM events CROSS JOIN unnest(readers) AS member;
      END $program$;`);
    await client.query("SELECT set_config('request.jwt.claim.sub',$1,true)", [x.actor]);
  }

  const readers = [
    ['orders', 'SELECT public.get_orders_tab_data($1,NULL) r'],
    ['tickets', `SELECT public.get_orders($1,NULL,'{"include_full_order_data":true,"include_spots":true}') r`,
      adminGrids ? `SELECT public.get_orders($1,NULL,'{"ticket_grid":true,"include_spots":true}') r` : undefined],
    adminGrids
      ? ['program', 'SELECT public.get_all_events_for_datagrid((SELECT id FROM public.occasions WHERE link=$1)) r']
      : ['history', `SELECT public.get_orders($1,NULL,'{"include_full_order_data":true,"include_orders_history":true}') r`],
  ];
  // Keep the database measurement independent of sending and decoding large
  // responses across the local container boundary.
  await client.query(`CREATE FUNCTION pg_temp.time_grid_read(query_text text, occasion_link text)
    RETURNS TABLE (r jsonb, db_ms double precision) LANGUAGE plpgsql AS $timing$
    DECLARE started timestamptz := clock_timestamp();
    BEGIN
      EXECUTE query_text INTO r USING occasion_link;
      db_ms := extract(epoch FROM clock_timestamp() - started) * 1000;
      RETURN NEXT;
    END
    $timing$`);
  function median(samples) {
    return samples.sort((a, b) => a - b)[Math.floor(samples.length / 2)];
  }
  async function measure(useCandidate) {
    const results = {};
    for (const [name, sql, candidateSql = sql] of readers) {
      const samples = [];
      const databaseSamples = [];
      let result;
      let bytes;
      for (let i = 0; i <= sampleCount; i++) {
        const started = performance.now();
        const { rows: [{ r, db_ms }] } = await client.query(
          'SELECT * FROM pg_temp.time_grid_read($1,$2)', [useCandidate ? candidateSql : sql, x.link]);
        if (i > 0) {
          samples.push(performance.now() - started);
          databaseSamples.push(db_ms);
        }
        bytes = Buffer.byteLength(JSON.stringify(r));
        result = comparable(r);
      }
      results[name] = { result, bytes, ms: median(samples), dbMs: median(databaseSamples) };
    }
    return results;
  }
  const before = await measure();
  await client.query(candidate);
  const after = await measure(true);
  for (const [name] of readers) {
    if (adminGrids && name !== 'program') {
      const ids = result => (name === 'tickets' ? result.data.tickets : result.orders)
        .map(row => row.id).sort((a, b) => a - b);
      assert.equal(ids(before[name].result).length, rowCount, `${name}: fixture row count`);
      assert.deepEqual(ids(after[name].result), ids(before[name].result), `${name}: grid rows changed`);
      if (name === 'orders') {
        const paymentRows = result => result.payment_info
          .map(({ paymentOperations, ...row }) => row)
          .sort((a, b) => a.id - b.id);
        assert.deepEqual(paymentRows(after[name].result), paymentRows(before[name].result),
          'Orders grid payment rows changed');
        assert.deepEqual(after[name].result.email_delivery, before[name].result.email_delivery,
          'Orders grid email delivery changed');
      } else {
        const soldProducts = result => Object.fromEntries(result.data.orders
          .flatMap(row => row.data?.tickets ?? [])
          .map(ticket => [ticket.id, (ticket.products ?? []).map(product =>
            [product.price ?? null, product.is_standing === true])]));
        assert.deepEqual(soldProducts(after[name].result), soldProducts(before[name].result),
          'Ticket grid historical prices or standing places changed');
      }
    } else {
      assert.deepEqual(after[name].result, before[name].result, `${name}: response contract changed`);
    }
    console.log(`${name}: database median ${before[name].dbMs.toFixed(1)} -> ${after[name].dbMs.toFixed(1)} ms; ` +
      `client median ${before[name].ms.toFixed(1)} -> ${after[name].ms.toFixed(1)} ms; ` +
      `${before[name].bytes} -> ${after[name].bytes} JSON bytes`);
    if (minimumSpeedup > 0) assert.ok(1 - after[name].ms / before[name].ms >= minimumSpeedup,
      `${name}: measured gain below required ${Math.round(minimumSpeedup * 100)}%`);
  }
} finally {
  await client.query('ROLLBACK');
  await client.end();
}
