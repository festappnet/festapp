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
        const [editor, first, second, guest] = await Promise.all([connect(), connect(), connect(), connect()]);
        const members = [];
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
            members.push(actor);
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

        const issue = expected => value(editor, 'SELECT public.set_volunteer_signup_link($1,$2,true,$3) AS value',
            [occasion, members[2], expected]);
        const { token, linkId } = await issue(null);
        await assert.rejects(issue(null), {code: '40001'});
        await guest.query('SET ROLE anon');
        const byLink = (candidate, scope = org) =>
            value(guest, 'SELECT public.get_volunteer_signup_by_link($1,$2,$3) AS value', [scope, link, candidate]);
        const changeByLink = (candidate, command, join) =>
            value(guest, 'SELECT public.change_volunteer_signup_by_link($1,$2,$3,$4,$5,$6) AS value',
                [org, link, candidate, shift, command, join]);
        await editor.query('SELECT public.set_volunteer_signup_link_mode($1,true)', [occasion]);
        assert.deepEqual(await value(guest, 'SELECT public.get_public_volunteer_signup($1,$2) AS value', [org, link]),
            { personalLinkRequired: true });
        assert.deepEqual(await value(guest, 'SELECT public.get_public_volunteer_signup($1,$2,NULL) AS value', [org, link]),
            { personalLinkRequired: true });
        assert.equal(await value(guest, 'SELECT public.get_public_volunteer_signup($1,$2,true) AS value', [org, link]), null);
        assert.equal((await byLink(token)).shifts[0].mine, false);
        assert.equal(await byLink(token, Number(org) + 1), null);
        assert.equal(await byLink('0'.repeat(64)), null);
        const command = randomUUID();

        await first.query('BEGIN');
        assert.equal((await join(first)).status, 'applied');
        const pending = Promise.allSettled([changeByLink(token, command, true), publish(1, published.data.historyId, [])]);
        let blocked;
        for (let attempt = 0; attempt < 150; attempt++) {
            blocked = await value(first, "SELECT count(*) AS value FROM pg_stat_activity WHERE pid=ANY($1::int[]) AND wait_event_type='Lock'",
                [[guest.processID, editor.processID]]);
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
        assert.deepEqual(await changeByLink(token, command, true), loser.value);
        const cancel = await value(first, 'SELECT public.change_volunteer_signup($1,$2,$3,$4,false) AS value', [org, link, shift, randomUUID()]);
        assert.equal(cancel.status, 'applied');
        const booked = await changeByLink(token, randomUUID(), true);
        assert.equal(booked.status, 'applied');
        assert.equal((await byLink(token)).shifts[0].mine, true);
        assert.equal((await value(second, 'SELECT public.get_public_volunteer_signup($1,$2) AS value', [org, link])).shifts[0].mine, true);
        const replacementToken = (await issue(linkId)).token;
        await assert.rejects(issue(linkId), {code: '40001'});
        assert.equal(await byLink(token), null);
        await assert.rejects(changeByLink(token, command, true), {code: '42501'});
        assert.equal((await changeByLink(replacementToken, randomUUID(), false)).status, 'applied');
        await editor.query('UPDATE public.occasion_users SET is_approved=false WHERE occasion=$1 AND "user"=$2', [occasion, members[2]]);
        await editor.query('UPDATE public.occasion_users SET is_approved=true WHERE occasion=$1 AND "user"=$2', [occasion, members[2]]);
        assert.equal(await byLink(replacementToken), null, 'restoring membership must not reactivate an old personal link');
        const expired = await issue(null);
        await editor.query('UPDATE public.volunteer_signup_links SET expires_at=now() WHERE id=$1', [expired.linkId]);
        assert.equal(await byLink(expired.token), null);
        await assert.rejects(changeByLink(expired.token, randomUUID(), true), {code: '42501'});
    } finally {
        await Promise.allSettled(clients.map(db => db.end()));
        await lease.release();
    }
});
