import test from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import pg from 'pg';
import { createTestWorkspace } from './runtime_workspace.js';
import { assertDisposableDatabase, assertLocalDatabaseUrl } from './disposable_database.js';

test('volunteer signup serializes the last place with another signup and a plan replacement', async () => {
    const lease = await createTestWorkspace();
    assertLocalDatabaseUrl(lease.databaseUrl);
    const clients = [];
    async function connect() {
        const db = new pg.Client({ connectionString: lease.databaseUrl });
        await db.connect();
        clients.push(db);
        await assertDisposableDatabase(db);
        await db.query("SET statement_timeout='15s'; SET lock_timeout='10s'");
        return db;
    }
    const value = async (db, query, args) => (await db.query(query, args)).rows[0].value;
    try {
        const [editor, first, second] = await Promise.all([connect(), connect(), connect()]);
        const org = await value(editor, "INSERT INTO public.organizations(title) VALUES('Podzimní slavnosti') RETURNING id AS value");
        const unit = await value(editor, "INSERT INTO public.units(organization,title) VALUES($1,'Spolek') RETURNING id AS value", [org]);
        const link = randomUUID();
        const occasion = await value(editor, `INSERT INTO public.occasions
            (organization,unit,title,link,start_time,end_time,is_hidden)
            VALUES($1,$2,'Podzimní slavnosti',$3,now()+interval '1 day',now()+interval '2 days',false) RETURNING id AS value`,
        [org, unit, randomUUID()]);
        await editor.query("UPDATE public.occasions SET link=public.reserve_public_link_internal('occasion',$1,$2) WHERE id=$1", [occasion, link]);
        for (const [db, isEditor] of [[editor, true], [first, false], [second, false]]) {
            const actor = randomUUID();
            await editor.query('INSERT INTO auth.users(id) VALUES($1)', [actor]);
            await editor.query('INSERT INTO public.user_info(id,organization) VALUES($1,$2)', [actor, org]);
            await editor.query(`INSERT INTO public.occasion_users(occasion,"user",is_editor,is_editor_view,is_approved,data)
                VALUES($1,$2,$3,$3,true,'{"is_volunteer":true}')`, [occasion, actor, isEditor]);
            await db.query("SELECT set_config('request.jwt.claim.sub',$1,false)", [actor]);
        }
        const place = await value(editor, "INSERT INTO public.places(title,occasion,is_hidden) VALUES('Nádvoří',$1,false) RETURNING id AS value", [occasion]);
        const shift = randomUUID();
        const start = Date.now() + 86400000;
        const graph = [{ id: randomUUID(), title: 'Příprava', is_hidden: false, order: 0, assignments: [],
            data: { volunteerSignup: { version: 1, placeId: Number(place), difficulty: 'hard',
                shifts: [{ id: shift, startUtc: new Date(start).toISOString(),
                    endUtc: new Date(start + 3600000).toISOString(), capacity: 1, difficulty: 'hard' }] } } }];
        const publish = (version, parent, payload) => value(editor,
            'SELECT public.publish_activities_client_sync_v1($1,$2,$3,$4,public.activity_graph_history_internal_v1($4),$5) AS value',
            [occasion, randomUUID(), version, JSON.stringify(payload), parent]);
        const published = await publish(0, null, graph);
        assert.equal(published.status, 'applied', JSON.stringify(published));
        await editor.query('SELECT public.set_volunteer_signup_settings($1,true,4)', [occasion]);
        const join = db => value(db, 'SELECT public.change_volunteer_signup($1,$2,$3,$4,true) AS value',
            [org, link, shift, randomUUID()]);

        await first.query('BEGIN');
        assert.equal((await join(first)).status, 'applied');
        const pending = Promise.allSettled([join(second), publish(1, published.data.historyId, [])]);
        let blocked;
        for (let attempt = 0; attempt < 150; attempt++) {
            blocked = await value(first, "SELECT count(*) AS value FROM pg_stat_activity WHERE pid=ANY($1::int[]) AND wait_event_type='Lock'",
                [[second.processID, editor.processID]]);
            if (blocked === '2') break;
            await first.query('SELECT pg_stat_clear_snapshot()');
            await delay(20);
        }
        await first.query('COMMIT');
        const [loser, replacement] = await pending;
        assert.equal(blocked, '2');
        assert.equal(loser.status, 'fulfilled', String(loser.reason));
        assert.equal(replacement.status, 'fulfilled', String(replacement.reason));
        assert.equal(loser.value.data.reason, 'full');
        assert.equal(replacement.value.data.reason, 'occupied_volunteer_offer');
        assert.equal(await value(first, 'SELECT count(*) AS value FROM public.volunteer_shift_registrations WHERE shift_id=$1 AND cancelled_at IS NULL', [shift]), '1');
    } finally {
        await Promise.allSettled(clients.map(db => db.end()));
        await lease.release();
    }
});
