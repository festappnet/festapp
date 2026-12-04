import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import {setTimeout as delay} from 'node:timers/promises';
import pg from 'pg';
import {assertDisposableDatabase, assertLocalDatabaseUrl} from './disposable_database.js';
import {createTestWorkspace} from './runtime_workspace.js';

test('the last shirt is shared by sizes and concurrent corrections own one history revision', async () => {
    const lease = await createTestWorkspace();
    assertLocalDatabaseUrl(lease.databaseUrl);
    const clients = [];
    async function connect() {
        const db = new pg.Client({connectionString: lease.databaseUrl});
        await db.connect();
        clients.push(db);
        await assertDisposableDatabase(db);
        await db.query("SET statement_timeout='20s'; SET lock_timeout='15s'; SET festapp.email_wake='scheduled'");
        return db;
    }
    const value = async (db, sql, args) => (await db.query(sql, args)).rows[0].value;
    try {
        const [control, first, second] = await Promise.all([connect(), connect(), connect()]);
        for (const path of ['helpers/assertions.sql', 'eshop/fixtures/product_buyer_fields.sql']) {
            await control.query(await readFile(new URL('../../../database/tests/' + path, import.meta.url), 'utf8'));
        }
        const fixture = await value(control, 'SELECT pg_temp.gift_catalog() AS value');
        const shirt = fixture.products[1];
        const revision = await value(control, "SELECT public.get_customer_form_revision_internal($1,'regular') AS value", [fixture.form]);
        const buy = async (connection, size, quantity) => value(connection,
            'SELECT public.create_ticket_order_client_sync_v1($1,$2,$3) AS value', [{
                form: fixture.key, form_revision: revision, client_capabilities:['product_buyer_fields_v1','form_pages_v1'],
                email:'buyer@example.invalid', ticket:[{fields:[{product_type: fixture.admission},
                    {product_type:shirt, _subFieldId:fixture.giftField, quantity, customization:{size}}]}]
            }, randomUUID(), randomUUID()]);
        const original = await buy(control, 'm', 2);
        assert.equal(original.code, 200, JSON.stringify(original));
        const order = original.data.order.id;
        for (const db of [first, second]) {
            await db.query("SELECT set_config('request.jwt.claim.sub',$1,false)", [fixture.actor]);
        }
        async function waitForLock(pid) {
            for (let attempt=0; attempt<100; attempt++) {
                if (await value(control, "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE pid=$1 AND wait_event_type='Lock') AS value", [pid])) return;
                await delay(25);
            }
            throw new Error('Second transaction never waited on the first write');
        }
        await first.query('BEGIN');
        const winner = await buy(first, 's', 1);
        assert.equal(winner.code, 200, JSON.stringify(winner));
        const pending = buy(second, 'l', 1);
        await waitForLock(second.processID);
        await first.query('COMMIT');
        const loser = await pending;
        assert.equal(loser.data.errorCode,'PRODUCT_CAPACITY_EXCEEDED',JSON.stringify(loser));
        assert.equal(await value(control,'SELECT count(*)::int AS value FROM eshop.order_product_ticket WHERE product=$1',[shirt]),3);
        const row = (await control.query('SELECT id,ticket FROM eshop.order_product_ticket WHERE product=$1 AND "order"=$2 ORDER BY id LIMIT 1',[shirt,order])).rows[0];
        const before = await value(control,'SELECT count(*)::int AS value FROM eshop.orders_history WHERE "order"=$1',[order]);
        const expected = await value(control,'SELECT public.operator_order_revision_internal_v1($1) AS value',[order]);
        const correct = (db,size) => value(db,'SELECT public.update_order_product_buyer_answers_client_sync_v1($1,$2,$3,$4,$5,$6) AS value',
            [order,row.ticket,row.id,expected,{size},randomUUID()]);
        await first.query('BEGIN');
        assert.equal((await correct(first,'s')).code,200);
        const conflict = correct(second,'l');
        await waitForLock(second.processID);
        await first.query('COMMIT');
        assert.equal((await conflict).code,409);
        assert.equal(await value(control,'SELECT count(*)::int AS value FROM eshop.orders_history WHERE "order"=$1',[order]),before+1);
    } finally {
        await Promise.allSettled(clients.map(client => client.end()));
        await lease.release();
    }
});
