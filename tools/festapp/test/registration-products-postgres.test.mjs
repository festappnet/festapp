import test from 'node:test';
import assert from 'node:assert/strict';
import {fixture} from '../../../automation/authorization/benchmark.mjs';
import {openDisposableDatabase} from './postgres.mjs';
import {invokeOrderOperation} from '../src/operations/orders.mjs';

test('registration products count active applications by order and tickets by admission', {
    skip: !process.env.FESTAPP_MCP_TEST_DATABASE_URL,
}, async t => {
    const db = await openDisposableDatabase(process.env.FESTAPP_MCP_TEST_DATABASE_URL);
    await db.query('BEGIN');
    t.after(async () => { await db.query('ROLLBACK'); await db.end(); });
    const f = await fixture(db, 2);
    const otherOccasion = (await db.query('select id from occasions where organization=$1 and id<>$2', [f.org, f.occasion])).rows[0].id;
    const insertId = async (sql, args) => Number((await db.query(sql, args)).rows[0].id);
    const product = (occasion, title) => insertId(
        'insert into eshop.products(occasion,title,price,currency_code) values($1,$2,0,\'CZK\') returning id', [occasion, title]);
    const free = await product(f.occasion, 'Workshop');
    const second = await product(f.occasion, 'Dinner');
    const foreign = await product(otherOccasion, 'Other workshop');
    async function addTicket(orderState, ticketState, productId=free) {
        const order = await insertId('insert into eshop.orders(occasion,state,order_symbol,order_sequence) values($1,$2,generate_order_symbol(),next_order_sequence($1)) returning id', [f.occasion, orderState]);
        const ticket = await insertId('insert into eshop.tickets(occasion,state) values($1,$2) returning id', [f.occasion, ticketState]);
        await db.query('insert into eshop.order_product_ticket("order",ticket,product) values($1,$2,$3)', [order,ticket,productId]);
        return {order,ticket};
    }
    const waiting = await addTicket('waitlisted','waitlisted');
    const unpaid = await addTicket('ordered','ordered');
    const paid = await addTicket('paid','paid');
    const legacy = await addTicket(null,null,second);
    const sent = await addTicket('sent','sent',second);
    const withoutProduct = await addTicket('paid','paid',null);
    await addTicket('stock','ordered');
    await addTicket('storno','paid');
    const cancelledTicket = await addTicket('ordered','storno');
    const waitingTicket = await addTicket('ordered','waitlisted');
    await db.query('insert into eshop.order_product_ticket("order",ticket,product) values($1,$2,$3)', [paid.order,paid.ticket,free]);

    const owner = {delegatedContext: async () => ({organizationId:f.org,unitId:f.unit})};
    const client = {rpc:async (name, args) => {
        assert.equal(name,'get_operator_registration_products_v1');
        const {p_occasion,p_organization,p_unit,p_product,p_after,p_limit,p_registrations,p_name_style}=args;
        const {rows}=await db.query('select public.get_operator_registration_products_v1($1,$2,$3,$4,$5,$6,$7,$8) data',
            [p_occasion,p_organization,p_unit,p_product,p_after,p_limit,p_registrations,p_name_style]);
        return rows[0];
    }};
    const read = args => invokeOrderOperation(owner,client,'orders.registrationProducts',{occasionId:f.occasion,...args});
    let hasTickets = false;
    const application = ({order}) => ({id:order,selectedProduct:false});
    const page = (products,selections,nextCursor=null) => ({occasionId:f.occasion,hasTickets,products,selections,nextCursor});
    await db.query('SET LOCAL ROLE authenticated');
    assert.deepEqual(await read({limit:1}), page([{id:free,title:'Workshop'}],[],free));
    assert.deepEqual(await read({limit:1,after:free}), page([{id:second,title:'Dinner'}],[]));
    assert.deepEqual(await read({productId:free,limit:1}), page([],[{id:unpaid.ticket}],unpaid.ticket));
    assert.deepEqual(await read({productId:free,limit:1,after:unpaid.ticket}), page([],[{id:paid.ticket}]));
    assert.deepEqual(await read({productId:second}), page([],[legacy,sent].map(({ticket})=>({id:ticket}))));
    assert.deepEqual(await read({registrations:true,limit:2}), page([],[unpaid,paid].map(application),paid.order));
    assert.deepEqual(await read({registrations:true,after:paid.order}), page([],[legacy,sent,withoutProduct,cancelledTicket,waitingTicket].map(application)));
    await db.query('RESET ROLE');
    await db.query('update occasions set features=$2::jsonb where id=$1', [f.occasion,JSON.stringify([{code:'ticket',is_enabled:true}])]);
    hasTickets = true;
    await db.query("update eshop.orders set state='paid' where id=$1", [waiting.order]);
    await db.query("update eshop.tickets set state='paid' where id=$1", [waiting.ticket]);
    const form = await insertId("insert into forms(occasion,title,key,link,data) values($1,'Admission',gen_random_uuid(),gen_random_uuid()::text,'{}') returning id",[f.occasion]);
    const field = (type,ticket,hidden=false) => insertId('insert into form_fields(form,type,title,is_ticket_field,is_hidden) values($1,$2,$2,$3,$4) returning id',[form,type,ticket,hidden]);
    const given = await field('name',true), surname = await field('surname',true);
    const buyer = await field('name',false), hidden = await field('surname',true,true);
    await db.query("update eshop.orders set form=$1, data=$2 where id=any($3::bigint[])",[form,{name:'Buyer only',surname:'Secret'},[paid.order,unpaid.order]]);
    const sibling = await insertId("insert into eshop.tickets(occasion,state) values($1,'paid') returning id",[f.occasion]);
    await db.query('update eshop.products set price=125 where id=$1',[second]);
    await db.query('insert into eshop.order_product_ticket("order",ticket,product,net_price) values($1,$2,$3,125)',[paid.order,sibling,second]);
    await db.query('update eshop.tickets set data=$1 where id=$2', [{fields:[{[surname]:'Nováková'},{[given]:'Eliška'},{[buyer]:'Buyer only'},{[hidden]:'Other secret'}]},paid.ticket]);
    await db.query('update eshop.tickets set data=$1 where id=$2', [{fields:[{[given]:'Jan'},{[surname]:'Říha'}]},sibling]);
    await db.query('SET LOCAL ROLE authenticated');
    const select = style => read({registrations:true,productId:free,nameStyle:style});
    const rows = (await select('hidden')).selections;
    assert.deepEqual(rows,[waiting,unpaid,paid,legacy,sent,withoutProduct,{ticket:sibling}].map(({ticket})=>({
        id:ticket,selectedProduct:[waiting.ticket,unpaid.ticket,paid.ticket].includes(ticket),
    })));
    const byId = (rows,id) => rows.find(row=>row.id===id);
    for (const [style,first,other] of [['givenName','Eliška','Jan'],['initials','E. N.','J. Ř.'],['fullName','Eliška Nováková','Jan Říha']]) {
        const {selections} = await select(style);
        assert.equal(byId(selections,paid.ticket).displayName,first);
        assert.equal(byId(selections,sibling).displayName,other);
        assert.equal(byId(selections,unpaid.ticket).displayName,undefined);
    }
    const paidMatch = (await read({registrations:true,productId:second})).selections;
    assert.equal(byId(paidMatch,sibling).selectedProduct,true);
    assert.equal(byId(paidMatch,paid.ticket).selectedProduct,false);
    assert.deepEqual(await read({productId:free}), page([],[waiting,unpaid,paid].map(({ticket})=>({id:ticket}))));
    await db.query('RESET ROLE');
    await db.query("update occasions set features='[]' where id=$1", [f.occasion]);
    await db.query('SET LOCAL ROLE authenticated');
    const applications = (await read({registrations:true,productId:second,nameStyle:'givenName'})).selections;
    assert.equal(applications.filter(row=>row.id===paid.order).length,1,'multiple tickets and products count as one application');
    assert.deepEqual(byId(applications,paid.order),{id:paid.order,selectedProduct:true,displayName:'Jan'});
    assert.deepEqual(byId(applications,cancelledTicket.order),application(cancelledTicket));
    await db.query('SAVEPOINT foreign_product');
    await assert.rejects(read({productId:foreign}), {code:'42501'});
    await db.query('ROLLBACK TO SAVEPOINT foreign_product');
    const privileges = await db.query("select has_function_privilege('authenticated', signature, 'EXECUTE') permitted, has_function_privilege('anon', signature, 'EXECUTE') anonymous, has_function_privilege('service_role', signature, 'EXECUTE') service from (values ('public.get_operator_registration_products_v1(bigint,bigint,bigint,bigint,bigint,integer,boolean,text)')) s(signature)");
    assert.deepEqual(privileges.rows[0],{permitted:true,anonymous:false,service:false});
    await db.query("select set_config('request.jwt.claim.sub',gen_random_uuid()::text,true)");
    await assert.rejects(read({}), {code:'42501'});
});

test('the widget revision follows committed event changes without exposing their contents', {
    skip: !process.env.FESTAPP_MCP_TEST_DATABASE_URL,
}, async t => {
    const db = await openDisposableDatabase(process.env.FESTAPP_MCP_TEST_DATABASE_URL);
    await db.query('BEGIN');
    t.after(async () => { await db.query('ROLLBACK'); await db.end(); });
    const f = await fixture(db, 2);
    const otherOccasion = (await db.query('SELECT id FROM occasions WHERE organization=$1 AND id<>$2', [f.org, f.occasion])).rows[0].id;
    const commit = (occasion, entityType) => db.query(
        "SELECT public.record_client_sync_commit_v1($1,'widget.registration.test','inventory',$2,'{}')",
        [occasion, JSON.stringify([{entityType, entityId: '1', operation: 'insert', changedFields: ['state']}])],
    );
    const read = async ({occasion=f.occasion, organization=f.org, unit=f.unit} = {}) => {
        await db.query('SET LOCAL ROLE authenticated');
        const result = await db.query('SELECT public.get_operator_registration_revision_v1($1,$2,$3) data',
            [occasion, organization, unit]);
        await db.query('RESET ROLE');
        return result.rows[0].data;
    };
    const initial = await read();
    assert.deepEqual(Object.keys(initial).sort(), ['occasionId', 'revision']);
    assert.equal(initial.occasionId, f.occasion);
    assert.match(initial.revision, /^[a-f0-9]{64}$/);
    await commit(otherOccasion, 'order');
    await commit(f.occasion, 'newsletter');
    assert.deepEqual(await read(), initial);
    await db.query('SAVEPOINT before_order');
    await commit(f.occasion, 'order');
    assert.notEqual((await read()).revision, initial.revision);
    await db.query('ROLLBACK TO before_order');
    assert.deepEqual(await read(), initial);

    await commit(f.occasion, 'occasion_user');
    const roster = await read();
    assert.notEqual(roster.revision, initial.revision);
    const form = (await db.query(
        "INSERT INTO public.forms(occasion,title,key,link,data) VALUES($1,'Přihlášky',gen_random_uuid(),gen_random_uuid()::text,'{}') RETURNING id",
        [f.occasion],
    )).rows[0].id;
    const withForm = await read();
    assert.notEqual(withForm.revision, roster.revision);
    await db.query('UPDATE forms SET capacity_revision=capacity_revision+1 WHERE id=$1', [form]);
    assert.notEqual((await read()).revision, withForm.revision);

    // Check cross-tenant / cross-organizer rejection and the grant's ACL.
    for (const context of [{organization:f.org + 1}, {unit:f.unit + 1}]) {
        await db.query('SAVEPOINT denied');
        await assert.rejects(read(context), {code:'42501'});
        await db.query('ROLLBACK TO denied');
    }
    const {rows:[privileges]} = await db.query(`SELECT
        has_function_privilege('authenticated',signature,'EXECUTE') permitted,
        has_function_privilege('anon',signature,'EXECUTE') anonymous,
        has_function_privilege('service_role',signature,'EXECUTE') service
        FROM (VALUES ('public.get_operator_registration_revision_v1(bigint,bigint,bigint)')) s(signature)`);
    assert.deepEqual(privileges,{permitted:true,anonymous:false,service:false});
});
