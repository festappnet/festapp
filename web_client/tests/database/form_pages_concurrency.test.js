import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {setTimeout as delay} from 'node:timers/promises';
import pg from 'pg';
import {createTestWorkspace} from './runtime_workspace.js';
import {assertLocalDatabaseUrl, assertDisposableDatabase} from './disposable_database.js';

test('page save serializes both a second editor and stale checkout', async () => {
    const lease = await createTestWorkspace();
    assertLocalDatabaseUrl(lease.databaseUrl);
    const clients = [];
    async function connect() {
        const db = new pg.Client({connectionString: lease.databaseUrl});
        await db.connect();
        clients.push(db);
        await assertDisposableDatabase(db);
        await db.query("SET statement_timeout='15s'; SET lock_timeout='10s'; SET festapp.email_wake='scheduled'");
        return db;
    }
    const value = async (db, query, args) => (await db.query(query, args)).rows[0].value;
    try {
        const [editor, second, buyer, monitor] = await Promise.all(Array.from({length: 4}, connect));
        const actor = randomUUID();
        const org = await value(editor, "INSERT INTO public.organizations(title) VALUES('Pages race') RETURNING id AS value");
        const unit = await value(editor, "INSERT INTO public.units(organization,title) VALUES($1,'Pages race') RETURNING id AS value", [org]);
        const occasion = await value(editor, "INSERT INTO public.occasions(organization,unit,title,link,start_time,end_time) VALUES($1,$2,'Pages race',$3,now(),now()+interval '1 day') RETURNING id AS value", [org, unit, randomUUID()]);
        await editor.query('INSERT INTO auth.users(id) VALUES($1)', [actor]);
        await editor.query('INSERT INTO public.user_info(id,organization) VALUES($1,$2)', [actor, org]);
        await editor.query('INSERT INTO public.occasion_users(occasion,"user",is_editor,is_editor_view) VALUES($1,$2,true,true)', [occasion, actor]);
        for (const db of [editor, second]) {
            await db.query("SELECT set_config('request.jwt.claim.sub',$1,false)", [actor]);
        }
        const form = await value(editor, "INSERT INTO public.forms(occasion,is_open) VALUES($1,true) RETURNING jsonb_build_object('id',id,'key',key) AS value", [occasion]);
        const revision = await value(editor, "SELECT public.get_customer_form_revision_internal($1,'regular') AS value", [form.id]);
        const pages = ['Contact', 'Question'].map((title, order) => ({id: randomUUID(), title, order}));
        const patch = {
            id: form.id, occasion, expected_aggregate_version: 0,
            client_capabilities: ['form_pages_v1'], pages,
            form_fields: pages.map((page, order) => ({page_id: page.id, type: order ? 'text' : 'email', order})),
        };
        const save = (db, input) => value(db, 'SELECT public.update_form_client_sync_v1($1,$2) AS value', [input, randomUUID()]);
        await editor.query('BEGIN');
        const saved = await save(editor, patch);
        assert.equal(saved.code, 200, JSON.stringify(saved));
        const concurrentSave = save(second, {...patch, pages: [{...pages[0], title: 'Concurrent rename'}, pages[1]]});
        const staleCheckout = value(buyer, 'SELECT public.create_ticket_order_client_sync_v1($1,$2,$3) AS value', [{
            form: form.key, form_revision: revision, client_capabilities: ['form_pages_v1'],
        }, randomUUID(), randomUUID()]);
        const outcomes = Promise.allSettled([concurrentSave, staleCheckout]);
        let blocked = 0;
        for (let attempt = 0; attempt < 150 && blocked !== 2; attempt++) {
            blocked = Number(await value(monitor, "SELECT count(*) AS value FROM pg_stat_activity WHERE pid=ANY($1::int[]) AND wait_event_type='Lock'", [[second.processID, buyer.processID]]));
            if (blocked !== 2) await delay(20);
        }
        await editor.query('COMMIT');
        const results = await outcomes;
        assert.equal(blocked, 2, JSON.stringify(results));
        assert.deepEqual(results.map(result => result.status), ['fulfilled', 'fulfilled']);
        assert.equal(results[0].value.status, 'conflict');
        assert.equal(results[1].value.data.errorCode, 'FORM_DEFINITION_CHANGED');
        assert.equal(await value(monitor, 'SELECT count(*) AS value FROM eshop.orders WHERE form=$1', [form.id]), '0');
        assert.equal(await value(monitor, 'SELECT title AS value FROM public.form_pages WHERE id=$1', [pages[0].id]), 'Contact');
    } finally {
        await Promise.allSettled(clients.map(db => db.end()));
        await lease.release();
    }
});
