import {readFile} from '../../../automation/lib/migration_inputs_async.mjs';
import test from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID, createHash } from 'node:crypto';
import {openDisposableDatabase} from './postgres.mjs';
import {truthTableRows} from './authorization-truth-table.mjs';
import {enableFixtureBankPayments} from './form-fixtures.mjs';
import { connect, fixture } from '../../../automation/authorization/benchmark.mjs';
const options={skip:!process.env.FESTAPP_AUTHORIZATION_DATABASE_URL};
async function within(t,body,{administrative=false}={}) {
    const db=administrative?await openDisposableDatabase(process.env.FESTAPP_MCP_TEST_DATABASE_URL,{administrative:true}):await connect(); await db.query('BEGIN');
    try {if(administrative)await db.query("select set_config('festapp.authorization_fixture_project',$1,true)",[process.env.FESTAPP_LOCAL_DB_PROJECT_ID]);const f=await fixture(db,1); await body(db,f);} finally {await db.query('ROLLBACK');await db.end();}
}
async function identity(db,f,role='authenticated') {
    await db.query("select set_config('request.jwt.claim.sub',$1,true),set_config('request.jwt.claim.role',$2,true)",[f.actor,role]);
    await db.query('SET LOCAL ROLE '+role);
}
async function forbidden(db,sql,args) {
    await db.query('SAVEPOINT denied');
    await assert.rejects(db.query(sql,args),e=>e.code==='42501');
    await db.query('ROLLBACK TO SAVEPOINT denied');await db.query('RELEASE SAVEPOINT denied');
}

test('canonical truth table preserves server operation rights across 2048 role combinations',options,async t=>within(t,async(db,f)=>{
    await db.query("update units set data='{\"measurement_consent_version\":1,\"measurement_consent_bridge\":false}' where id=$1",[f.unit]);
    await db.query('insert into organization_users(organization,"user",is_admin) values($1,$2,false)',[f.org,f.actor]);
    await db.query("update occasions set features='[{\"code\":\"reception\",\"is_enabled\":true}]' where id=$1",[f.occasion]);
    await db.query(await readFile(new URL('../../../database/tests/helpers/authorization_context_reference.sql',import.meta.url),'utf8'));
    const rows=await truthTableRows(db,f,`select can_read_orders($1) read,can_write_orders($1) write,
          can_edit_occasion($1) edit,can_edit_ticket_layout($1) layout,
          can_read_occasion_client_commits($1) occasion_audit,can_read_unit_client_commits($2) unit_audit,can_read_organization_client_commits($3) organization_audit,
          can_read_unit_app_landing($2) landing_read,can_manage_unit_app_landing($2) landing_write,
          can_read_unit_abuse_policy($2) abuse_read,can_read_unit_legal_profile($2) legal_read,
          can_write_unit_icons($2) icons_write,can_copy_occasion_target($2) copy_occasion_target,can_read_client_activity($1) activity_log,
          can_materialize_public_occasion($1) publish,can_migrate_reviewed_legacy_blueprint($1) reviewed,
          can_create_occasion($2) AS "create",can_read_occasion_editor_data($1) occasion_editor_read,
          can_upload_blueprint_background($1,NULL) background_occasion,can_upload_blueprint_background(NULL,$2) background_unit,
          can_read_information_editor_bundle($1) information,can_read_map_editor_bundle($1) map,
          can_delete_orders($1) AS "delete",
          can_author_forms($1) forms_author,can_read_form_catalog($1) forms_catalog,
          can_copy_form_source($1) copy_source,can_copy_form_target($1) copy_target,
          can_write_news($1) news,can_write_information($1) information_write,
          can_read_legacy_unit_occasion_catalog($2) legacy_unit_occasion_catalog,can_read_unit_occasion_catalog($2) unit_occasion_catalog,can_read_occasion_directory($1) directory_read,can_read_unit_information($2) unit_information_read,can_write_unit_information($2) unit_information_write,
          get_can_use_reception($1) reception,
          can_write_schedule($1) schedule,can_read_schedule_editor($1) schedule_read,
          can_read_schedule_participants($1) schedule_participants,can_read_schedule_feedback($1) feedback,
          can_write_speakers($1) speakers,can_read_speakers_editor($1) speakers_read,
          can_write_service_items($1) services,can_manage_occasion_participants($1) participants,get_can_manage_occasion_users($1) users_manage,
          can_read_participant_contacts($1) contacts,can_import_group_assignments($1) group_import,
          can_write_blueprints($1) blueprints,can_copy_inventory_target($1) inventory,
          can_write_activity_plan($1) activities,can_read_activity_editor($1) activities_read`);
    for(const {bits,rights:r,context:c,original} of rows) {
        const b=Array.from({length:11},(_,i)=>Boolean(bits&(1<<i)));
        assert.deepEqual(r,{read:b[3],write:b[2],edit:b[5],layout:b[5],
          occasion_audit:b[4]||b[7],unit_audit:b[6],organization_audit:b[7],
          landing_read:b[7]||b[8]||b[5]||b[6],landing_write:b[7],abuse_read:b[5]||b[6],legal_read:b[6]||b[7],icons_write:b[5],copy_occasion_target:b[6],activity_log:b[4]||b[6]||b[7],
          publish:b[0]||b[5]||b[7],reviewed:b[0]||b[4],
          create:b[5]||b[6],occasion_editor_read:b[1]||b[4]||b[7],background_occasion:b[0]||b[4],background_unit:b[5]||b[6],information:b[1],map:b[0]||b[1],delete:b[5]||b[6]||b[7],
          forms_author:b[0]||b[5],forms_catalog:b[1]||b[3]||b[0]||b[5],copy_source:b[1]||b[8],copy_target:b[0],
          news:b[0],information_write:b[0],directory_read:b[1]||b[3],unit_occasion_catalog:b.slice(0,7).some(Boolean)||b[8],legacy_unit_occasion_catalog:b[5]||b[6]||b[8],unit_information_read:b[8],unit_information_write:b[5],
          reception:b[9]||b[4]||b[7],schedule:b[0],schedule_read:b[1],schedule_participants:b[0]||b[1]||b[7],feedback:b[1]||b[7],
          speakers:b[0],speakers_read:b[1],services:b[4],participants:b[4]||b[7],users_manage:b[4]||b[7]||b[5],contacts:b[0]||b[4]||b[10],
          group_import:b[0]||b[4]||b[5]||b[7],blueprints:b[0]||b[4],inventory:b[2]||b[6],activities:b[0],activities_read:b[0]||b[1]},`roles ${bits}`);
        assert.equal(c.code,200);
        assert.equal(c.capabilities['occasions.editor.read'],r.occasion_editor_read);
        assert.equal(c.capabilities['organization.settings.write'],b[7]);
        assert.equal(c.capabilities['blueprints.write'],r.background_occasion);
        const {capabilities,bank_capabilities,...currentEnvelope}=c;
        // Keep the historical reference exact and assert the approved additive
        // projections separately from authorization facts.
        const {stripe_preview_enabled,payment_providers,providerFields,payment_method_policy,...unitEnvelope}=currentEnvelope.unit;
        const {FORM_MEASUREMENT_ENABLED,...organizationEnvelope}=currentEnvelope.organization;
        const {favorite_unit_ids,...userInfoEnvelope}=currentEnvelope.user_info;
        assert.deepEqual(favorite_unit_ids,[],`fixture organization favorites default, roles ${bits}`);
        assert.equal(stripe_preview_enabled,null,`fixture Stripe feature default, roles ${bits}`);
        assert.equal(FORM_MEASUREMENT_ENABLED,false,`fixture measurement default, roles ${bits}`);
        assert.deepEqual(payment_providers,{stripe:false,barion:false,gopay:false});
        assert.deepEqual(providerFields,{stripe:{},barion:{},gopay:{}});
        assert.equal(payment_method_policy.organizationId,f.org);
        assert.equal(payment_method_policy.unitId,f.unit);
        assert.deepEqual(Object.fromEntries(Object.entries(payment_method_policy.methods).map(([method,policy])=>[method,policy.policyEnabled])),{bank:false,cash:true,barion:false,gopay:false,stripe:false});
        assert.deepEqual({...currentEnvelope,unit:unitEnvelope,organization:organizationEnvelope,user_info:userInfoEnvelope},original,`unchanged context envelope, roles ${bits}`);
        for(const [key,expected] of Object.entries({
          'orders.read':r.read,'orders.write':r.write,'orders.delete':r.delete,
          'ticket_layouts.read':r.layout,'ticket_layouts.write':r.layout,
          'occasions.create':r.create,'occasions.write':r.edit,
          'information.editor.read':r.information,'map.editor.read':r.map,
          'forms.create':r.forms_author,'forms.write':r.forms_author,'forms.delete':r.forms_author,'forms.catalog.read':r.forms_catalog,
          'forms.copy.source':r.copy_source,'forms.copy.target':r.copy_target,
          'news.write':r.news,'information.write':r.information_write,
          'unit_information.read':r.unit_information_read,'unit_information.write':r.unit_information_write,
          'navigation.schedule_entry_check':b[10],
          'scanner.settings.write':b[0]||b[2],'reception.use':r.reception,
          'schedule.write':r.schedule,'schedule.editor.read':r.schedule_read,
          'schedule.participants.read':r.schedule_participants,'schedule.feedback.read':r.feedback,
          'speakers.write':r.speakers,'speakers.editor.read':r.speakers_read,'services.write':r.services,
          'participants.write':r.participants,'participants.contacts.read':r.contacts,'groups.assignments.write':r.group_import,
          'blueprints.write':r.blueprints,'inventory.copy.target':r.inventory,'activities.write':r.activities,'activities.editor.read':r.activities_read,
        })) assert.equal(c.capabilities[key],expected,`projection ${key}, roles ${bits}`);
    }
}));

test('projection travels with context; demo, anon, missing and foreign resources fail closed',options,async t=>within(t,async(db,f)=>{
    await identity(db,f);
    const context=(await db.query('select get_app_config_v218($1::jsonb) c',[JSON.stringify({organization:f.org,link:f.link,platform:{platform:'web'}})])).rows[0].c;
    assert.equal(context.code,200);assert.equal(context.capabilities['orders.write'],true);
    assert.equal(context.capabilities['ticket_layouts.read'],true);
    await forbidden(db,'select get_context_capabilities_v1($1,NULL,NULL,false,false,false,false,false,false,false)',[f.occasion]);
    const fenced=(await db.query(`select bool_and(NOT has_function_privilege('authenticated',p.oid,'EXECUTE')
       AND NOT has_function_privilege('anon',p.oid,'EXECUTE')
       AND NOT has_function_privilege('service_role',p.oid,'EXECUTE')) safe
       from pg_proc p join pg_namespace n on n.oid=p.pronamespace
       where n.nspname='public' and (p.proname IN ('order_read_rule','order_write_rule','occasion_create_rule','occasion_edit_rule','order_delete_rule','ticket_layout_rule','map_editor_read_rule','occasion_users_write_rule','unit_users_read_rule','participant_manage_rule','administration_navigation_rule','form_authoring_rule','form_catalog_read_rule','form_copy_source_rule','scanner_settings_rule','reception_enabled','reception_use_rule','schedule_participants_read_rule','schedule_feedback_read_rule','participant_contacts_read_rule','group_assignments_write_rule','blueprint_write_rule','inventory_copy_target_rule')
         OR p.proname IN ('active_membership','readable_membership','insert_form_for_occasion_internal_v1','create_initial_occasion_form_internal_v1','demo_unit_ids_internal','bank_context_capabilities'))`)).rows[0].safe;
    assert.equal(fenced,true,'fact-based policies and private constructors cannot be supplied by an external caller');
    assert.equal((await db.query("select to_regprocedure('public.delete_order(bigint)') absent")).rows[0].absent,null,'unversioned physical order deletion bypass is retired');
    for (const signature of ["get_bank_sync_connections_for_unit(bigint)", "update_user(uuid,bigint,jsonb)", "delete_form_ws_obsolete_v1(bigint)", "storno_ticket(bigint)", "storno_ticket_221(bigint)", "copy_product_type_with_products(bigint)", "duplicate_form_ws(bigint)", "update_ticket_products_ws(bigint,bigint[])", "update_order_data_to_sent(bigint)"]) {
        assert.equal((await db.query('select to_regprocedure($1) absent',['public.'+signature])).rows[0].absent,null,signature+' retired');
    }
    assert.equal((await db.query("select count(*)::integer n from pg_proc where pronamespace='public'::regnamespace AND proname IN ('set_claim','delete_claim','get_claims','get_claim','get_my_claim','get_my_claims','is_claims_admin')")).rows[0].n,0,'obsolete token-claim permission engine is absent');
    const pure=(await db.query(`select bool_and(p.provolatile='i' AND NOT p.prosecdef
       AND p.prorettype='boolean'::regtype AND p.prosrc !~* '(^|[^a-z_])(FROM|JOIN|EXECUTE|INSERT|UPDATE|DELETE)([^a-z_]|$)') safe
       FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public'
       AND p.proname IN ('active_membership','readable_membership','order_read_rule','order_write_rule','occasion_create_rule','occasion_edit_rule','order_delete_rule','ticket_layout_rule','map_editor_read_rule','occasion_users_write_rule','unit_users_read_rule','participant_manage_rule','administration_navigation_rule','form_authoring_rule','form_catalog_read_rule','form_copy_source_rule','scanner_settings_rule','reception_enabled','reception_use_rule','schedule_participants_read_rule','schedule_feedback_read_rule','participant_contacts_read_rule','group_assignments_write_rule','blueprint_write_rule','inventory_copy_target_rule')`)).rows[0].safe;
    assert.equal(pure,true,'inlinable rules are immutable invoker-only boolean expressions');
    await forbidden(db,'select get_delegated_ticket_layout_for_authoring_v1($1,$2,$3)',[f.occasion,f.org+999999,f.unit]);
    await forbidden(db,'select get_delegated_ticket_layout_for_authoring_v1($1,$2,$3)',[f.occasion,f.org,f.unit+999999]);
    await forbidden(db,'select get_delegated_ticket_layout_for_authoring_v1($1,$2,$3)',[999999999,f.org,f.unit]);
    assert.equal((await db.query('select can_write_orders($1) allowed',[999999999])).rows[0].allowed,false);

    await db.query('RESET ROLE');
    const foreign=Number((await db.query("insert into organizations(title,data) values('Foreign authorization tenant','{}') returning id")).rows[0].id);
    const foreignUnit=Number((await db.query("insert into units(title,organization) values('Foreign organizer',$1) returning id",[foreign])).rows[0].id);
    const foreignOccasion=Number((await db.query("insert into occasions(title,link,organization,unit,start_time,end_time) values('Foreign default',gen_random_uuid()::text,$1,$2,now(),now()+interval '1 day') returning id",[foreign,foreignUnit])).rows[0].id);
    await db.query("update organizations set data=jsonb_build_object('DEFAULT_OCCASION',$1::bigint) where id=$2",[foreignOccasion,f.org]);
    await identity(db,f);
    const invalidDefault=(await db.query('select get_app_config_v218($1::jsonb) c',[JSON.stringify({organization:f.org,platform:{platform:'web'}})])).rows[0].c;
    assert.equal(invalidDefault.code,404,'a stored default cannot bind a foreign tenant resource');
    const demo=(await db.query('RESET ROLE; select occasion,organization from demo_occasions order by occasion limit 1'))[1].rows[0];
    assert(demo,'versioned demo seed is present');
    await db.query('update demo_occasions set is_listed=true where occasion=$1',[demo.occasion]);
    await db.query('update user_info set organization=$1 where id=$2',[demo.organization,f.actor]);
    await identity(db,f);
    assert.deepEqual((await db.query('select can_read_orders($1) read,can_write_orders($1) write,can_edit_ticket_layout($1) layout',[demo.occasion])).rows[0],{read:true,write:false,layout:false});
    assert.equal((await db.query('select can_read_map_editor_bundle($1) = (get_is_editor_view_on_occasion($1) OR get_is_editor_on_occasion($1)) same',[demo.occasion])).rows[0].same,true);
    await db.query('RESET ROLE');await db.query("select set_config('request.jwt.claim.sub','',true),set_config('request.jwt.claim.role','anon',true)");
    await db.query('SET LOCAL ROLE anon');
    assert.deepEqual((await db.query('select can_read_orders($1) read,can_write_orders($1) write',[f.occasion])).rows[0],{read:false,write:false});
    await db.query('select id from public.places where occasion=$1',[f.occasion]); // actual anon RLS, no helper EXECUTE failure
}));

test('editor alone creates and replays through the shared application and delegated boundary',options,async t=>within(t,async(db,f)=>{
    const args=[randomUUID(),JSON.stringify({unit:f.unit,organization:f.org,title:'Authorization replay',is_hidden:true,is_open:false,start_time:'2027-01-01T18:00:00Z',end_time:'2027-01-02T02:00:00Z'})];
    await identity(db,f);
    const created=(await db.query('select create_delegated_occasion_client_sync_v1($1,$2::jsonb) value',args)).rows[0].value;
    assert.equal(created.status,'applied');
    const replay=(await db.query('select create_delegated_occasion_client_sync_v1($1,$2::jsonb) value',args)).rows[0].value;
    assert.equal(replay.data.occasionId,created.data.occasionId);
    await db.query('RESET ROLE');await db.query('update unit_users set is_manager=false where unit=$1 and "user"=$2',[f.unit,f.actor]);
    await identity(db,f);
    const delegatedReplay=(await db.query('select create_delegated_occasion_client_sync_v1($1,$2::jsonb) value',args)).rows[0].value;
    assert.equal(delegatedReplay.data.occasionId,created.data.occasionId);
    const editorCreated=(await db.query('select create_occasion_client_sync_v1($1,$2::jsonb) value',[randomUUID(),args[1]])).rows[0].value;
    assert.equal(editorCreated.status,'applied');
    await db.query('RESET ROLE');await db.query('update unit_users set is_editor=false where unit=$1 and "user"=$2',[f.unit,f.actor]);
    await identity(db,f);
    await forbidden(db,'select create_occasion_client_sync_v1($1,$2::jsonb)',args);
    await forbidden(db,'select get_delegated_ticket_layout_for_authoring_v1($1,$2,$3)',[f.occasion,f.org,f.unit]);
    await db.query('RESET ROLE');await db.query('update unit_users set is_manager=true where unit=$1 and "user"=$2',[f.unit,f.actor]);
    await identity(db,f);
    const managerCreated=(await db.query('select create_delegated_occasion_client_sync_v1($1,$2::jsonb) value',[randomUUID(),args[1]])).rows[0].value;
    assert.equal(managerCreated.status,'applied');
    assert.equal((await db.query('select can_edit_occasion($1) allowed',[managerCreated.data.occasionId])).rows[0].allowed,false);
    const managerDeleted=(await db.query('select delete_occasion_client_sync_v1($1,$2) value',[managerCreated.data.occasionId,randomUUID()])).rows[0].value;
    assert.equal(managerDeleted.status,'applied','manager alone may delete without also being an editor');
}));

test('concurrent move outside consent is rechecked after the resource lock, as authenticated',options,async t=>{
    const admin=await connect(),mover=await connect(),reader=await connect();
    t.after(async()=>{for(const db of [admin,mover,reader]) {await db.query('ROLLBACK');await db.end();}});
    await admin.query('BEGIN');const f=await fixture(admin,1);
    const other=Number((await admin.query("insert into units(title,organization) values('Outside consent',$1) returning id",[f.org])).rows[0].id);
    await admin.query('COMMIT');
    await mover.query('BEGIN');await mover.query('update occasions set unit=$1 where id=$2',[other,f.occasion]);
    await reader.query('BEGIN');await identity(reader,f);
    const pid=reader.processID;
    const pending=reader.query('select get_delegated_ticket_layout_for_authoring_v1($1,$2,$3)',[f.occasion,f.org,f.unit]);
    // Attach rejection handling before allowing the mover to release the lock.
    const rejected=assert.rejects(pending,e=>e.code==='42501');
    let blocked=false;
    for(let i=0;i<50;i++) {
        const r=(await admin.query('select wait_event_type from pg_stat_activity where pid=$1',[pid])).rows[0];
        if(r?.wait_event_type==='Lock'){blocked=true;break;}
        await new Promise(r=>setTimeout(r,20));
    }
    assert(blocked,'reader must actually wait on the concurrently moved row');
    await mover.query('COMMIT');await rejected;
});

test('group resource projection and mutation share scoped rights and revoke before replay',options,async t=>within(t,async(db,f)=>{
    await db.query('update occasion_users set is_editor=false,is_editor_view=false,is_manager=false where occasion=$1 and "user"=$2',[f.occasion,f.actor]);
    await db.query('update unit_users set is_editor=false,is_manager=false,is_editor_view=false where unit=$1 and "user"=$2',[f.unit,f.actor]);
    const privatePlace=Number((await db.query(`insert into places(occasion,title,type,is_hidden,coordinates) values($1,'Owned private location','group',true,'{"latLng":{"lat":0,"lng":0}}') returning id`,[f.occasion])).rows[0].id);
    const otherPlace=Number((await db.query(`insert into places(occasion,title,type,is_hidden,coordinates) values($1,'Other private location','group',true,'{"latLng":{"lat":0,"lng":0}}') returning id`,[f.occasion])).rows[0].id);
    const group=Number((await db.query("insert into user_group_info(occasion,title,place) values($1,'Owned group',$2) returning id",[f.occasion,privatePlace])).rows[0].id);
    await db.query('insert into user_groups("group","user",is_admin) values($1,$2,true)',[group,f.actor]);
    await identity(db,f);
    const rights=async()=> (await db.query('select can_write_group($1,$2) write,can_read_group_editor($1,$2) read,can_move_map_place($1,$3) move,can_move_map_place($1,$4) other',[f.occasion,group,privatePlace,otherPlace])).rows[0];
    assert.deepEqual(await rights(),{write:true,read:true,move:true,other:false});
    const context=async()=> (await db.query('select get_app_config_v218($1::jsonb) c',[JSON.stringify({organization:f.org,link:f.link,platform:{platform:'web'}})])).rows[0].c;
    const c=await context();
    assert.equal(c.groups[group].capabilities['groups.write'],true);
    assert.equal(c.groups[group].capabilities['map.place.move'],true);
    assert.equal(c.capabilities['map.places.write'],false);
    assert.equal((await db.query('select can_add_group_members($1,$2) allowed',[f.occasion,group])).rows[0].allowed,true);
    assert.equal((await db.query('select can_add_group_members($1,$2) allowed',[f.occasion+999999,group])).rows[0].allowed,false);
    const memberArgs=[f.occasion,group,[f.actor],randomUUID()];
    const memberResult=(await db.query('select add_user_group_members_client_sync_v1($1,$2,$3,$4) r',memberArgs)).rows[0].r;
    assert.equal(memberResult.status,'unchanged');
    await forbidden(db,'select get_user_groups_for_context_internal_v1($1,true,true,true)',[f.occasion]);
    const args=[f.occasion,privatePlace,randomUUID(),0,1,2];
    const moved=(await db.query('select move_place_client_sync_v1($1,$2,$3,$4,$5,$6) result',args)).rows[0].result;
    assert.equal(moved.status,'applied');
    assert.equal((await db.query('select save_place_location($1,$2,$3) result',[privatePlace,1.5,2.5])).rows[0].result.code,200);
    assert.equal((await db.query('select save_place_location($1,$2,$3) result',[otherPlace,1.5,2.5])).rows[0].result.code,403);
    await db.query('RESET ROLE');
    await db.query('update user_groups set is_admin=false where "group"=$1 and "user"=$2',[group,f.actor]);
    await identity(db,f);
    assert.deepEqual(await rights(),{write:false,read:false,move:false,other:false});
    assert.equal((await db.query('select can_read_group_members($1) allowed',[group])).rows[0].allowed,true,'ordinary member keeps member read without group-admin edit rights');
    assert.equal(Number((await db.query('select get_user_group_info_with_users($1) result',[group])).rows[0].result.id),group);
    assert.equal((await context()).groups[group].capabilities['map.place.move'],false);
    await forbidden(db,'select move_place_client_sync_v1($1,$2,$3,$4,$5,$6)',args);
    await forbidden(db,'select add_user_group_members_client_sync_v1($1,$2,$3,$4)',memberArgs);
}));

test('team access notice capability follows live actor rights',options,async t=>within(t,async(db,f)=>{
    for(let bits=0;bits<8;bits++) {
        await db.query('RESET ROLE');
        const b=Array.from({length:3},(_,i)=>Boolean(bits&(1<<i)));
        await db.query('update occasion_users set is_editor=$1,is_editor_view=$2,is_manager=$3 where occasion=$4 and "user"=$5',[...b,f.occasion,f.actor]);
        await identity(db,f,'service_role');
        const recipient=(await db.query('select get_sign_in_recipient_context_v1($1,$2) result',[f.actor,f.occasion])).rows[0].result;
        assert.equal(recipient.capabilities['emails.team_access_notice'],b.some(Boolean));
    }
}));

test('service order operations share live actor policy without exposing arbitrary-actor helpers',options,async t=>within(t,async(db,f)=>{
    for(const role of ['anon','authenticated','service_role']) {
        await identity(db,f,role);
        await forbidden(db,'select order_editor_membership_as_actor_internal($1,$2)',[f.actor,f.occasion]);
        await forbidden(db,'select can_write_orders_as_actor_internal($1,$2)',[f.actor,f.occasion]);
    }
    await db.query('RESET ROLE');
    assert.equal((await db.query('select can_write_orders_as_actor_internal($1,$2) allowed',[f.actor,f.occasion])).rows[0].allowed,true);
    assert.equal((await db.query('select can_write_orders_as_actor_internal($1,$2) allowed',[randomUUID(),f.occasion])).rows[0].allowed,false);
    await db.query('update occasion_users set is_editor_order=false where occasion=$1 and "user"=$2',[f.occasion,f.actor]);
    assert.equal((await db.query('select can_write_orders_as_actor_internal($1,$2) allowed',[f.actor,f.occasion])).rows[0].allowed,false);
    assert.equal((await db.query('select order_editor_membership_as_actor_internal($1,$2) allowed',[f.actor,f.occasion])).rows[0].allowed,false);
}));

test('app links enqueue binds live participant-management rights before replay',options,async t=>within(t,async(db,f)=>{
    const context=JSON.stringify({organization:f.org,occasion:f.occasion,unit:f.unit,recipient_user:f.actor});
    const args=[f.actor,'app_links',context,'recipient@example.invalid',JSON.stringify({sealed:'task-owned-fixture'}),'authorization-'+randomUUID(),'d'.repeat(64),'APP_LINKS',null];
    const sql='select enqueue_participant_notice_for_actor_v1($1,$2,$3::jsonb,$4,$5::jsonb,$6,$7,$8,$9) result';
    await identity(db,f);
    await forbidden(db,sql,args);
    await forbidden(db,'select can_manage_occasion_users_as_actor_internal_v1($1,$2)',[f.actor,f.occasion]);
    await identity(db,f,'service_role');
    const queued=(await db.query(sql,args)).rows[0].result;
    assert(queued.message_id);
    assert.equal((await db.query(sql,args)).rows[0].result.message_id,queued.message_id);
    const teamArgs=[...args];teamArgs[1]='custom';teamArgs[7]='TEAM_ACCESS_NOTICE';teamArgs[5]='authorization-'+randomUUID();
    // Team notices have their own canonical producer; this entrypoint accepts APP_LINKS only.
    await forbidden(db,sql,teamArgs);
    const invalidKind=[...args];invalidKind[1]=null;
    await forbidden(db,sql,invalidKind);
    await db.query('RESET ROLE');
    assert.equal((await db.query('select producer_actor from email_messages where message_id=$1',[queued.message_id])).rows[0].producer_actor,f.actor);
    await db.query('update occasion_users set is_manager=false where occasion=$1 and "user"=$2',[f.occasion,f.actor]);
    await db.query('update unit_users set is_editor=false where unit=$1 and "user"=$2',[f.unit,f.actor]);
    await identity(db,f,'service_role');
    await forbidden(db,sql,args);
    await db.query('RESET ROLE');
    await db.query('update occasion_users set is_manager=true where occasion=$1 and "user"=$2',[f.occasion,f.actor]);
    await identity(db,f,'service_role');
    const foreign=[...args];foreign[2]=JSON.stringify({organization:f.org+1,occasion:f.occasion,unit:f.unit,recipient_user:f.actor});
    await forbidden(db,sql,foreign);
    const unknownRecipient=[...args];unknownRecipient[2]=JSON.stringify({organization:f.org,occasion:f.occasion,unit:f.unit,recipient_user:randomUUID()});
    await forbidden(db,sql,unknownRecipient);
}));

test('bank management requires both live unit and bank administration, including revocation and demo fences',options,async t=>within(t,async(db,f)=>{
    await enableFixtureBankPayments(db,f);
    const bank=Number((await db.query("insert into eshop.bank_accounts(account_number,title,type) values($1,'Authorization bank','FIO') returning id",['authz-'+randomUUID()])).rows[0].id);
    await db.query('insert into eshop.bank_account_users(bank_account,"user",is_admin,is_support) values($1,$2,true,false)',[bank,f.actor]);
    await db.query('insert into eshop.unit_bank_accounts(bank_account,unit,priority) values($1,$2,0)',[bank,f.unit]);
    const context=async()=> (await db.query('select get_app_config_v218($1::jsonb) c',[JSON.stringify({organization:f.org,link:f.link,platform:{platform:'web'}})])).rows[0].c;
    for (const manager of [false,true]) for (const admin of [false,true]) {
        await db.query('RESET ROLE');
        await db.query('update unit_users set is_manager=$3,is_editor=false where unit=$1 and "user"=$2',[f.unit,f.actor,manager]);
        await db.query('update eshop.bank_account_users set is_admin=$3 where bank_account=$1 and "user"=$2',[bank,f.actor,admin]);
        await identity(db,f);
        const c=await context();
        assert.equal(c.bank_capabilities[bank]?.['bank_accounts.write'] ?? false,manager && admin);
        assert.equal(c.capabilities['bank_accounts.unit.manage'],manager);
        if (manager) {
            assert.equal((await db.query('select id from get_bank_accounts_for_unit_management($1)',[f.unit])).rows.some(row=>Number(row.id)===bank),true,'unit manager can read the linked card without inventing account administration');
        } else {
            await forbidden(db,'select * from get_bank_accounts_for_unit_management($1)',[f.unit]);
        }

        assert.equal((await db.query('select can_manage_bank_account($1) allowed',[bank])).rows[0].allowed,manager && admin);
        if (manager && admin) {
            await db.query('select get_bank_sync_connection($1)',[bank]);
            await db.query('select update_bank_account($1,$2,$3,p_creditor_name=>NULL)',[bank,bank+'/2010','Allowed details']);
        } else {
            for (const [sql,args] of [
                ['select get_bank_sync_connection($1)',[bank]],
                ['select update_bank_account_user($1,$2,true,false)',[bank,'nobody@example.invalid']],
                ['select update_bank_account($1,$2,$3,p_creditor_name=>NULL)',[bank,bank+'/2010','Denied details']],
                ['select begin_bank_sync_operation($1,$2,$3,$4)',[randomUUID(),bank,'sync','a'.repeat(64)]],
            ]) {
                await db.query('SAVEPOINT bank_denied');
                await assert.rejects(db.query(sql,args),e=>e.code==='42501');
                await db.query('ROLLBACK TO SAVEPOINT bank_denied');
            }
        }
    }
    const operationId=randomUUID();
    await db.query('select begin_bank_sync_operation($1,$2,$3,$4)',[operationId,bank,'sync','a'.repeat(64)]);
    // Revocation of the linked unit role is effective without changing bank membership.
    await db.query('RESET ROLE');
    await db.query('update unit_users set is_manager=false where unit=$1 and "user"=$2',[f.unit,f.actor]);
    await identity(db,f);
    assert.equal((await context()).bank_capabilities[bank]['bank_sync.manage'],false);
    await forbidden(db,'select get_bank_sync_connection($1)',[bank]);
    await forbidden(db,'select begin_bank_sync_operation($1,$2,$3,$4)',[operationId,bank,'sync','a'.repeat(64)]);
    await db.query('RESET ROLE');
    await db.query('update eshop.bank_account_users set is_admin=false where bank_account=$1 and "user"=$2',[bank,f.actor]);
    const demo=Number((await db.query('select bank_account from demo_occasions where bank_account IS NOT NULL limit 1')).rows[0].bank_account);
    await db.query('insert into eshop.bank_account_users(bank_account,"user",is_admin,is_support) values($1,$2,true,false)',[demo,f.actor]);
    await identity(db,f);
    assert.equal((await context()).bank_capabilities[bank],undefined,'revocation removes the resource projection');
    assert.equal((await context()).bank_capabilities[demo]['bank_accounts.users.write'],false);
    assert.equal((await db.query('select can_manage_bank_account($1) allowed',[bank])).rows[0].allowed,false);
    await db.query('SAVEPOINT readonly_bank');
    await assert.rejects(db.query('select update_bank_account_user($1,$2,false,false)',[demo,'someone@example.invalid']),e=>e.code==='42501'&&e.message==='PAYMENT_BANK_SCOPE_UNAVAILABLE');
    await db.query('ROLLBACK TO SAVEPOINT readonly_bank');
}));


test('bank linking requires target-unit manager and account admin without authorizing an unrelated unit',options,async t=>within(t,async(db,f)=>{
    await enableFixtureBankPayments(db,f);
    const bank=Number((await db.query("insert into eshop.bank_accounts(account_number,title,type) values($1,'Unlinked authorization bank','FIO') returning id",['authz-'+randomUUID()])).rows[0].id);
    await db.query('insert into eshop.bank_account_users(bank_account,"user",is_admin) values($1,$2,true)',[bank,f.actor]);
    await identity(db,f);
    assert.equal((await db.query('select can_manage_bank_account($1) allowed',[bank])).rows[0].allowed,false,'management of an unrelated unit is insufficient');
    // Linking establishes the actual resource scope; it needs no previous link.
    await db.query('select link_bank_account_to_unit($1,$2,0)',[bank,f.unit]);
    assert.equal((await db.query('select can_manage_bank_account($1) allowed',[bank])).rows[0].allowed,true);
    await db.query('RESET ROLE');
    await db.query('update eshop.bank_account_users set is_admin=false where bank_account=$1 and "user"=$2',[bank,f.actor]);
    await identity(db,f);
    await db.query('select link_bank_account_to_unit($1,$2,NULL,true)',[bank,f.unit]);
    await db.query('SAVEPOINT cannot_relink');
    await assert.rejects(db.query('select link_bank_account_to_unit($1,$2,0)',[bank,f.unit]),e=>e.message.includes('not an admin'));
    await db.query('ROLLBACK TO SAVEPOINT cannot_relink');
    await db.query('RESET ROLE');
    await db.query('update eshop.bank_account_users set is_admin=true where bank_account=$1 and "user"=$2',[bank,f.actor]);
    await db.query('update unit_users set is_manager=false where unit=$1 and "user"=$2',[f.unit,f.actor]);
    await identity(db,f);
    await db.query('SAVEPOINT cannot_link_without_unit');
    await assert.rejects(db.query('select link_bank_account_to_unit($1,$2,0)',[bank,f.unit]),e=>e.code==='42501'&&e.message==='PAYMENT_BANK_SCOPE_UNAVAILABLE');
    await db.query('ROLLBACK TO SAVEPOINT cannot_link_without_unit');
    await forbidden(db,'select update_bank_account(NULL,$1,$2,p_creditor_name=>NULL)',[bank+'/2010','No unit supplied']);
    await db.query('RESET ROLE');
    const demoUnit=Number((await db.query('select o.unit from demo_occasions d join occasions o on o.id=d.occasion where o.unit IS NOT NULL limit 1')).rows[0].unit);
    await db.query('insert into unit_users(unit,"user",is_manager) values($1,$2,true)',[demoUnit,f.actor]);
    await db.query('insert into eshop.unit_bank_accounts(unit,bank_account,priority) values($1,$2,0)',[demoUnit,bank]);
    await identity(db,f);
    assert.equal((await db.query('select can_manage_bank_account($1) allowed',[bank])).rows[0].allowed,false,'demo unit membership never authorizes a live account');
    const c=(await db.query('select get_app_config_v218($1::jsonb) c',[JSON.stringify({organization:f.org,link:f.link,platform:{platform:'web'}})])).rows[0].c;
    assert.equal(c.bank_capabilities[bank]['bank_sync.manage'],false);

}));


test('demo unit facts are private and change with the live registry',options,async t=>within(t,async(db,f)=>{
    const bank=Number((await db.query("insert into eshop.bank_accounts(account_number,title,type) values($1,'Demo facts bank','FIO') returning id",['authz-'+randomUUID()])).rows[0].id);
    await identity(db,f);
    await forbidden(db,'select * from demo_unit_ids_internal()',[]);
    assert.equal((await db.query('select is_demo_unit($1) demo,can_create_occasion($1) allowed',[f.unit])).rows[0].allowed,true);
    await db.query('RESET ROLE');
    await db.query("insert into demo_occasions(occasion,organization,demo_key,fixture_version,bank_account,sort_order,description,reference_at) values($1,$2,'ball',$3,$4,0,'Synthetic authorization registry',now())",[f.occasion,f.org,randomUUID(),bank]);
    await identity(db,f);
    assert.deepEqual((await db.query('select is_demo_unit($1) demo,can_create_occasion($1) allowed',[f.unit])).rows[0],{demo:true,allowed:false});
    assert.deepEqual((await db.query('select can_write_blueprints($1) regular,can_migrate_reviewed_legacy_blueprint($1) reviewed',[f.occasion])).rows[0],{regular:false,reviewed:true},'reviewed offline demo migration is a distinct retained exception');
    await db.query('RESET ROLE');
    const blueprint=Number((await db.query("insert into eshop.blueprints(occasion,organization,title) values($1,$2,'Review authorization fixture') returning id",[f.occasion,f.org])).rows[0].id);
    const reviewedBlueprint=JSON.stringify({id:blueprint,expected_layout_revision:0});
    // Authorized review reaches document validation; it does not fail the role gate.
    await db.query('SAVEPOINT authorized_review');
    await assert.rejects(db.query('select save_blueprint_layout_impl_internal($1,true)',[reviewedBlueprint]),error=>error.code==='23514');
    await db.query('ROLLBACK TO SAVEPOINT authorized_review');await db.query('RELEASE SAVEPOINT authorized_review');
    await identity(db,f);
    const reviewedArgs=[randomUUID(),'blueprint.layout.reviewed_migration',f.occasion,f.actor,'a'.repeat(64),true];
    await forbidden(db,'select begin_client_mutation_reviewed_impl_internal($1,$2,$3,$4,$5,$6)',reviewedArgs);
    await db.query('RESET ROLE');
    assert.equal((await db.query('select begin_client_mutation_reviewed_impl_internal($1,$2,$3,$4,$5,$6) r',reviewedArgs)).rows[0].r.disposition,'claimed');
    await db.query('RESET ROLE');
    await db.query('update occasion_users set is_editor=false,is_manager=false where occasion=$1 and \"user\"=$2',[f.occasion,f.actor]);
    await identity(db,f);
    assert.equal((await db.query('select can_migrate_reviewed_legacy_blueprint($1) allowed',[f.occasion])).rows[0].allowed,false);
    await db.query('RESET ROLE');
    await forbidden(db,'select begin_client_mutation_reviewed_impl_internal($1,$2,$3,$4,$5,$6)',reviewedArgs);
    await forbidden(db,'select save_blueprint_layout_impl_internal($1,true)',[reviewedBlueprint]);
    await db.query('RESET ROLE');
    await db.query('delete from demo_occasions where occasion=$1',[f.occasion]);
    await identity(db,f);
    assert.deepEqual((await db.query('select is_demo_unit($1) demo,can_create_occasion($1) allowed',[f.unit])).rows[0],{demo:false,allowed:true});
}));

test('private sync binds membership, tenant and hidden-occasion access on every request',options,async t=>within(t,async(db,f)=>{
    await db.query('update occasion_users set is_editor=false,is_editor_view=false,is_manager=false where occasion=$1 and "user"=$2',[f.occasion,f.actor]);
    const known=JSON.stringify(Object.fromEntries(['private_program','private_profile','private_inventory','private_activity','private_news','private_feedback'].map(k=>[k,0])));
    const read=async(organization=f.org)=>(await db.query('select get_private_client_sync_v1($1::jsonb,$2::jsonb) result',[JSON.stringify({organizationId:organization,occasionId:f.occasion}),known])).rows[0].result;
    await identity(db,f);
    assert.equal((await read()).code,200,'ordinary member retains private personal sync');
    assert.equal((await read(f.org+1)).code,403);
    await db.query('RESET ROLE');
    await db.query('update occasions set is_hidden=true where id=$1',[f.occasion]);
    await identity(db,f);
    assert.equal((await read()).code,403,'unit management does not replace hidden occasion viewer membership');
    await db.query('RESET ROLE');
    await db.query('update occasion_users set is_editor_view=true where occasion=$1 and "user"=$2',[f.occasion,f.actor]);
    await identity(db,f);
    assert.equal((await read()).code,200);
    await db.query('RESET ROLE');
    await db.query('delete from occasion_users where occasion=$1 and "user"=$2',[f.occasion,f.actor]);
    await identity(db,f);
    assert.equal((await read()).code,403,'membership revocation cannot reuse the previous private response');
}));

test('unit-access deletion and audit reads preserve their distinct resource scopes and deny revoked replay',options,async t=>within(t,async(db,f)=>{
    assert.equal((await db.query("select has_function_privilege('service_role','public.delete_unit_user_internal_v1(uuid,bigint)','EXECUTE') allowed")).rows[0].allowed,false);
    const alias='audit-target-'+randomUUID();
    await db.query('select create_user_for_test($1,$2)',[alias,alias+'@example.invalid']);
    const target=(await db.query('select get_user_id($1) id',[alias])).rows[0].id;
    await db.query('insert into unit_users(unit,"user",is_manager,is_editor,is_editor_view) values($1,$2,true,true,true)',[f.unit,target]);
    await db.query('insert into occasion_users(occasion,"user",is_manager,is_editor,is_editor_view) values($1,$2,true,true,true)',[f.occasion,target]);
    const place=(await db.query('select id from places where occasion=$1 order by id limit 1',[f.occasion])).rows[0].id;
    const command=randomUUID();
    await identity(db,f);
    const deletion=(await db.query('select delete_unit_user_client_sync_v1($1,$2,$3) result',[target,f.unit,command])).rows[0].result;
    assert.equal(deletion.status,'applied');
    const movement=(await db.query('select move_place_client_sync_v1($1,$2,$3,0,1,2) result',[f.occasion,place,randomUUID()])).rows[0].result;
    assert.equal(movement.status,'applied');
    const unitCommit=deletion.mutation.commitId,occasionCommit=movement.mutation.commitId;
    assert.ok(unitCommit);assert.ok(occasionCommit);
    await db.query('RESET ROLE');
    assert.equal((await db.query('select count(*)::int n from unit_users where unit=$1 and "user"=$2',[f.unit,target])).rows[0].n,0);
    assert.deepEqual((await db.query('select is_editor,is_manager,is_editor_view from occasion_users where occasion=$1 and "user"=$2',[f.occasion,target])).rows[0],{is_editor:false,is_manager:false,is_editor_view:false});
    await db.query('update unit_users set is_manager=false where unit=$1 and "user"=$2',[f.unit,f.actor]);
    await identity(db,f);
    const list=async()=>(await db.query('select get_client_commits_v1($1) result',[f.occasion])).rows[0].result;
    const detail=async(id)=>(await db.query('select get_client_commit_v1($1) result',[id])).rows[0].result;
    const occasionList=await list();assert.equal(occasionList.code,200);
    assert.equal(occasionList.data.some(c=>c.commitId===occasionCommit),true);
    assert.equal(occasionList.data.some(c=>c.commitId===unitCommit),false,'occasion management cannot expose a unit-only commit');
    assert.equal((await detail(occasionCommit)).code,200);
    assert.equal((await detail(unitCommit)).code,403);
    await db.query('RESET ROLE');
    await db.query('update occasion_users set is_manager=false where occasion=$1 and "user"=$2',[f.occasion,f.actor]);
    await identity(db,f);
    assert.equal((await list()).code,403);
    assert.equal((await detail(occasionCommit)).code,403);
    await forbidden(db,'select delete_unit_user_client_sync_v1($1,$2,$3)',[target,f.unit,command]);
    await db.query('RESET ROLE');
    await db.query('update unit_users set is_manager=true where unit=$1 and "user"=$2',[f.unit,f.actor]);
    await identity(db,f);
    assert.equal((await list()).data.some(c=>c.commitId===unitCommit),true);
    assert.equal((await detail(unitCommit)).code,200,'unit manager retains the unit-only audit scope');
}));


test('order deletion rechecks the actual unit after waiting on a concurrent occasion move',options,async t=>{
    const admin=await connect(),mover=await connect(),writer=await connect();
    t.after(async()=>{for(const db of [admin,mover,writer]) {await db.query('ROLLBACK');await db.end();}});
    await admin.query('BEGIN');const f=await fixture(admin,1);
    const other=Number((await admin.query("insert into units(title,organization) values('Outside order authorization',$1) returning id",[f.org])).rows[0].id);
    const payment=(await admin.query("insert into eshop.payment_info(variable_symbol,amount,paid,currency_code) values($1,100,0,'CZK') returning id",[f.occasion])).rows[0].id;
    const order=(await admin.query("insert into eshop.orders(order_sequence,order_symbol,occasion,payment_info,state,price,currency_code) values(next_order_sequence($1),generate_order_symbol(),$1,$2,'storno',100,'CZK') returning id",[f.occasion,payment])).rows[0].id;
    await admin.query('COMMIT');
    await mover.query('BEGIN');await mover.query('update occasions set unit=$1 where id=$2',[other,f.occasion]);
    await writer.query('BEGIN');await identity(writer,f);
    const pending=writer.query('select delete_order_client_sync_v1($1,$2)',[order,randomUUID()]);
    const rejected=assert.rejects(pending,e=>e.code==='42501');
    let blocked=false;
    for(let i=0;i<50;i++) {
        const r=(await admin.query('select wait_event_type from pg_stat_activity where pid=$1',[writer.processID])).rows[0];
        if(r?.wait_event_type==='Lock'){blocked=true;break;}
        await new Promise(r=>setTimeout(r,20));
    }
    assert(blocked,'deletion must actually wait on the concurrently moved resource');
    await mover.query('COMMIT');await rejected;
    await writer.query('ROLLBACK');
    assert.equal((await admin.query('select count(*)::integer n from eshop.orders where id=$1',[order])).rows[0].n,1,'denied mutation keeps the order');
});


test('setup finalization and its replay accept either creation role independently',options,async t=>within(t,async(db,f)=>{
    for(const manager of [false,true]) {
        await db.query('RESET ROLE');
        await db.query('update unit_users set is_manager=$1,is_editor=NOT $1 where unit=$2 and "user"=$3',[manager,f.unit,f.actor]);
        await identity(db,f);
        const draftId=randomUUID(),command=randomUUID();
        const draft=(await db.query('select create_occasion_setup_draft($1,$2) d',[draftId,f.unit])).rows[0].d;
        const payload={...draft.data,title:'Single creation role setup',start:'2090-08-01T18:00:00Z',end:'2090-08-02T02:00:00Z',reviewConfirmed:true,formEnabled:true,blueprintMode:'Bez plánku',blueprintObjects:[]};
        payload.formDraft.fields[2].product_type_data.products[0].price=0;
        const saved=(await db.query('select save_occasion_setup_draft($1,$2,$3::jsonb,5) d',[draftId,draft.revision,JSON.stringify(payload)])).rows[0].d;
        const args=[draftId,saved.revision,command];
        const created=(await db.query('select finalize_occasion_setup_draft($1,$2,$3) d',args)).rows[0].d;
        assert.equal(created.code,200);
        assert.ok(created.data.occasionId);
        assert.deepEqual((await db.query('select finalize_occasion_setup_draft($1,$2,$3) d',args)).rows[0].d,created);
        await db.query('RESET ROLE');
        assert.equal(Number((await db.query('select count(*) n from forms where occasion=$1',[created.data.occasionId])).rows[0].n),1);
        await db.query('update unit_users set is_manager=false,is_editor=false where unit=$1 and "user"=$2',[f.unit,f.actor]);
        await identity(db,f);
        await forbidden(db,'select finalize_occasion_setup_draft($1,$2,$3)',args);
    }
}));


test('gallery deletion uses the same media operation for editors and rechecks revoked roles atomically',options,async t=>within(t,async(db,f)=>{
    const occasionLink='https://img.festapp.net/images/authz/'+randomUUID()+'.png';
    const unitLink='https://img.festapp.net/images/authz/'+randomUUID()+'.png';
    for(const [editor,orderEditor,unitEditor,allowed] of [[true,false,false,true],[false,true,false,true],[false,false,true,true],[false,false,false,false]]) {
        await db.query('RESET ROLE');
        await db.query('update occasion_users set is_editor=$1,is_editor_order=$2 where occasion=$3 and "user"=$4',[editor,orderEditor,f.occasion,f.actor]);
        await db.query('update unit_users set is_editor=$1 where unit=$2 and "user"=$3',[unitEditor,f.unit,f.actor]);
        await db.query('insert into images(link,occasion) values($1,$2)',[occasionLink,f.occasion]);
        await db.query('insert into images(link,unit) values($1,$2)',[unitLink,f.unit]);
        await identity(db,f);
        const rights=(await db.query('select can_upload_occasion_media($1) occasion,can_upload_unit_media($2) unit',[f.occasion,f.unit])).rows[0];
        assert.deepEqual(rights,{occasion:editor||orderEditor,unit:unitEditor});
        if(allowed) {
            const permitted=unitEditor?unitLink:occasionLink,denied=unitEditor?occasionLink:unitLink;
            await forbidden(db,'select remove_image_records($1)',[[permitted,denied]]);
            await db.query('select remove_image_records($1)',[[permitted]]);
            await db.query('RESET ROLE');
            assert.equal(Number((await db.query('select count(*) n from images where link=$1',[permitted])).rows[0].n),0);
            assert.equal(Number((await db.query('select count(*) n from images where link=$1',[denied])).rows[0].n),1,'mixed-scope denial never deletes the permitted subset');
        } else {
            await forbidden(db,'select remove_image_records($1)',[[occasionLink,unitLink]]);
            await db.query('RESET ROLE');
            assert.equal(Number((await db.query('select count(*) n from images where link=ANY($1)',[[occasionLink,unitLink]])).rows[0].n),2);
        }
        await db.query('delete from images where link=ANY($1)',[[occasionLink,unitLink]]);
    }
}));


const scopedProgramTables=['event_speakers','speaker_topic_links','speaker_topics','speakers'];

test('RLS cutover preserves unrelated policy commands, executors and permissiveness',options,async t=>within(t,async(db)=>{
    const before=JSON.parse(await readFile(new URL('../../../database/fixtures/authorization/pre-cutover-policies.json',import.meta.url),'utf8'));
    const key=p=>[p.schemaname,p.tablename,p.policyname].join('/');
    const metadata=p=>({schemaname:p.schemaname,tablename:p.tablename,policyname:p.policyname,cmd:p.cmd,permissive:p.permissive,roles:p.roles});
    const current=(await db.query("select to_jsonb(p)-'qual'-'with_check' metadata from pg_policies p where schemaname in ('public','eshop','storage')")).rows.map(r=>r.metadata);
    const retiredSpeakerRead=p=>p.schemaname==='public' && scopedProgramTables.includes(p.tablename)
        && p.policyname==='Enable select for all' && p.cmd==='SELECT' && p.permissive==='PERMISSIVE';
    assert.equal(before.policies.filter(retiredSpeakerRead).length,scopedProgramTables.length);
    assert.deepEqual(current.sort((a,b)=>key(a).localeCompare(key(b))),before.policies.filter(p=>!retiredSpeakerRead(p)).map(metadata).sort((a,b)=>key(a).localeCompare(key(b))));
}));

test('historical template delete retains its narrower role while delegating the only writer',options,async t=>within(t,async(db,f)=>{
    const code='AUTHZ_LEGACY_DELETE';
    await db.query('update occasion_users set is_editor=false,is_editor_order=true where occasion=$1 and "user"=$2',[f.occasion,f.actor]);
    await db.query("insert into email_templates(occasion,code,subject,html) values($1,$2,'Authorization fixture','Task-owned template')",[f.occasion,code]);
    await identity(db,f);
    await db.query('SAVEPOINT legacy_denied');
    await assert.rejects(db.query('select delete_occasion_email_template($1,$2)',[f.occasion,code]),e=>e.message==='User is not an editor for this occasion');
    await db.query('ROLLBACK TO SAVEPOINT legacy_denied');await db.query('RELEASE SAVEPOINT legacy_denied');
    await db.query('select delete_entity_email_template($1,$2,$3)',['occasion',f.occasion,code]);
    await db.query('RESET ROLE');
    assert.equal(Number((await db.query('select count(*) n from email_templates where occasion=$1 and code=$2',[f.occasion,code])).rows[0].n),0);
    await db.query('update occasion_users set is_editor=true,is_editor_order=false where occasion=$1 and "user"=$2',[f.occasion,f.actor]);
    await db.query("insert into email_templates(occasion,code,subject,html) values($1,$2,'Authorization fixture','Task-owned template')",[f.occasion,code]);
    await identity(db,f);await db.query('select delete_occasion_email_template($1,$2)',[f.occasion,code]);
    await db.query('RESET ROLE');
    assert.equal(Number((await db.query('select count(*) n from email_templates where occasion=$1 and code=$2',[f.occasion,code])).rows[0].n),0);
}));


test('full ACL comparison preserves tables and all unrelated function grants',options,async t=>within(t,async(db)=>{
    const before=JSON.parse(await readFile(new URL('../../../database/fixtures/authorization/pre-cutover-acl.json',import.meta.url),'utf8'));
    const query=await readFile(new URL('../../../automation/authorization/catalog.sql',import.meta.url),'utf8');
    const responses=await db.query(query),after=responses.at(-1).rows[0].jsonb_build_object;
    // Canonical CI clones the marked base into a unique database. Bind the
    // historical catalog identity to that exact clone, preserving every ACL.
    const catalog=(await db.query('select current_database() name')).rows[0].name;
    for(const field of ['tableGrants','columnGrants']) {
        assert.deepEqual([...new Set(before[field].map(g=>g.table_catalog))],['postgres']);
        assert.deepEqual([...new Set(after[field].map(g=>g.table_catalog))],[catalog]);
        before[field]=before[field].map(g=>({...g,table_catalog:catalog}));
    }
    const sorted=rows=>(rows??[]).map(r=>JSON.stringify(r)).sort();
    // The pinned native provider predates these four historical GraphQL
    // schema grants. Assert their exact absence; never restore API access.
    const nativeProvider=await readFile(new URL('../../../automation/local_db/provider/pg15.sql',import.meta.url),'utf8');
    assert.doesNotMatch(nativeProvider,/^GRANT .*ON SCHEMA graphql_public TO (?:anon|authenticated|service_role|postgres)/m);
    {
        const extensionGrant=g=>g.schema==='graphql_public' && g.privilege==='USAGE'
          && (['anon','authenticated','service_role'].includes(g.grantee)&&g.grantable===false
            ||g.grantee==='postgres'&&g.grantable===true);
        assert.equal(before.schemaGrants.filter(extensionGrant).length,4);
        assert.deepEqual(after.schemaGrants.filter(extensionGrant),[]);
        before.schemaGrants=before.schemaGrants.filter(g=>!extensionGrant(g));
    }
    for(const field of ['schemaGrants','defaultGrants','roles','roleMemberships']) {
        assert.deepEqual(sorted(after[field]),sorted(before[field]),field+' remains unchanged');
    }
    // The disposable bootstrap aligns historical admin-owned application tables
    // to postgres. Normalize only the previous owner's ACL, never API principals.
    const adminOwned=new Set(before.tableGrants.filter(g=>g.grantee==='supabase_admin'&&g.grantor==='supabase_admin'&&g.is_grantable==='YES').map(g=>g.table_schema+'.'+g.table_name));
    for(const field of ['tableGrants','columnGrants']) before[field]=before[field]
      .filter(g=>!(adminOwned.has(g.table_schema+'.'+g.table_name)&&g.grantee==='supabase_admin'&&g.grantor==='supabase_admin'))
      .map(g=>adminOwned.has(g.table_schema+'.'+g.table_name)?{...g,grantor:g.grantor==='supabase_admin'?'postgres':g.grantor,...(g.grantee==='postgres'?{is_grantable:'YES'}:{})}:g);
    const retiredRelation=g=>g.table_schema==='public'&&g.table_name==='occasion_team_invitations';
    assert.equal(await db.query("select to_regclass('public.occasion_team_invitations') old").then(r=>r.rows[0].old),null);
    const removedPolicyWrites=g=>['anon','authenticated','service_role'].includes(g.grantee)
      && ['INSERT','UPDATE','DELETE'].includes(g.privilege_type)
      && (g.table_schema==='eshop'&&g.table_name==='bank_account_requests'
        ||g.table_schema==='public'&&['email_templates','email_wrappers'].includes(g.table_name));
    for(const field of ['tableGrants','columnGrants'])before[field]=before[field].filter(g=>!retiredRelation(g)&&!removedPolicyWrites(g));
    const removedDirectDelete=g=>g.table_schema==='public'&&['images','log_notifications'].includes(g.table_name)
        &&['anon','authenticated'].includes(g.grantee)&&g.privilege_type==='DELETE';
    assert.equal(before.tableGrants.filter(removedDirectDelete).length,4);
    const removedSpeakerRead=g=>g.table_schema==='public' && scopedProgramTables.includes(g.table_name)
        && ['anon','authenticated'].includes(g.grantee) && g.privilege_type==='SELECT';
    assert.equal(before.tableGrants.filter(removedSpeakerRead).length,scopedProgramTables.length*2);
    for(const field of ['tableGrants','columnGrants']) before[field]=before[field].filter(g=>!removedSpeakerRead(g));
    // Approved additive Stripe schema (20261022160000/170000) explicitly owns
    // these tables as postgres and revokes all API-role access. Do not replace
    // the historical snapshot or ignore arbitrary new tables/column grants.
    const stripeTables=['stripe_admission_decisions','stripe_capabilities','stripe_checkout_attempts',
        'stripe_connection_audit','stripe_connection_flows','stripe_connections','stripe_disconnect_intents',
        'stripe_disputes','stripe_event_inbox','stripe_payment_link_sources','stripe_payment_movements',
        'stripe_runtime_policy'];
    // 240230 adds exactly one private invoice journal. Current-main 240100/240200
    // add the exact notification/batch tables below. Live role grants verified.
    const batchTables=['ticket_batches','ticket_batch_items','ticket_batch_document_parts'];
    const approvedPrivateTables=[...stripeTables,...batchTables,'replacement_invoice_preparations'];
    const notificationTables=['organizations','events','recipients','user_state','deliveries','preferences','source_state','maintenance'].map(name=>'notification_center_'+name);
    const ownerTables=before.tableGrants.filter(g=>g.table_schema==='eshop'&&g.table_name==='payment_info'&&g.grantee==='postgres');
    const ownerColumns=before.columnGrants.filter(g=>g.table_schema==='eshop'&&g.table_name==='payment_info'&&g.column_name==='id'&&g.grantee==='postgres');
    assert.equal(ownerTables.length,7);assert.equal(ownerColumns.length,4);
    // Forward additions through 20261104130000: these exact relations are
    // private. Email seating inspection has one reviewed service SELECT.
    const forwardPrivateTables=[
      ['eshop','checkout_origin_signing_key'],['eshop','order_checkout_origins'],
      ['eshop','bank_sync_review_signing_key'],['eshop','bank_sync_api_review_events'],
      ['eshop','bank_sync_email_automation'],
      ...['notification_center_read_batches','occasion_media_jobs',
      'sale_opening_campaigns','sale_opening_subscriptions','sale_opening_capabilities',
      'service_fee_agreements','service_fee_allocations','service_fee_customer_acquisitions','service_fee_settlements',
      'wix_billing_activation','wix_billing_attempts','wix_billing_deliveries'].map(name=>['public',name])];
    // Exact reviewed additions, pinned to their canonical declaration owners.
    // A new table in any source requires an explicit review of this inventory.
    // Exact later schema owners; all retain owner-only table/column ACLs.
    forwardPrivateTables.push(...['organization_payment_method_policies','unit_payment_method_policies',
      'payment_method_policy_scopes','payment_method_policy_commands','payment_method_policy_unit_preferences']
      .map(name=>['eshop',name]));
    forwardPrivateTables.push(['public','access_invitations']);
    const firstLoginForward=await readFile(new URL('../../../supabase/migrations/20261227110100_first_login_pending_profiles.sql',import.meta.url),'utf8');
    const firstLoginTables=[...firstLoginForward.matchAll(/^CREATE TABLE IF NOT EXISTS public\.(\w+)/gm)].map(match=>match[1]);
    assert.deepEqual(firstLoginTables,['first_login_notification_candidates']);
    forwardPrivateTables.push(['public','first_login_notification_candidates']);
    const reviewedPrivateSources={
      'integration_webhooks/event_webhook_storage.sql':['public.integration_webhook_audit','public.event_webhook_worker_keys'],
      'activities/volunteer_signup.sql':['public.volunteer_signup_settings','public.volunteer_shift_offers','public.volunteer_shift_registrations'],
      'activities/volunteer_personal_link_schema.sql':['public.volunteer_signup_links'],
      'organization/gmail_account_merges.sql':['public.organization_gmail_account_merges'],
      'users/sign_in_email_policy.sql':['public.sign_in_email_domain_rules','public.sign_in_email_rule_domains'],
      "user_permissions/session_assurance.sql":["public.account_mfa_recovery_holds","public.account_passkey_primary_proofs"],
      "user_permissions/account_mfa_channel_policy.sql":["public.account_mfa_channel_methods"],
      "user_permissions/account_mfa_registration_handoff.sql":["public.account_mfa_registration_handoffs"],
      "user_permissions/account_mfa_factor_removal.sql":["public.account_mfa_factor_removals"],
      "user_permissions/account_passkey_required.sql":["public.account_passkey_requirements"],
      "user_permissions/account_passkey_assignments.sql":["public.account_passkey_assignments","public.account_passkey_assignment_audit"],
      "user_permissions/account_passkey_sign_in.sql":["public.account_passkey_sign_in_attempts"],
      "user_permissions/unit_passkeys.sql":["public.unit_passkey_assignments"],
      "user_permissions/account_passkey_replacement.sql":["public.account_passkey_replacement_fences"],
      "user_permissions/account_passkey_recovery.sql":["public.passkey_recovery_grants","public.passkey_recovery_operators","public.passkey_recovery_audit","public.passkey_recovery_requests","public.passkey_recovery_challenges","public.account_passkey_recovery_pending_login"],
      "user_permissions/organization_passkeys.sql":["public.organization_passkey_recovery_reviewers"],
      "user_permissions/manager_passkey_policies.sql":["public.manager_passkey_policies","public.manager_passkey_policy_audit"],
      "user_permissions/account_mfa_recovery.sql":["public.account_mfa_recovery_approvals","public.account_mfa_recovery_completions"],
      "user_permissions/account_private_image_grants.sql":["public.account_private_image_grants"],
      "units/unit_picker_favorites.sql":["public.unit_picker_favorites"],
      'buyer_email/schema.sql':['activation','batches','previews','requests','sources'].map(name=>'public.buyer_email_'+name),
      "integration_webhooks/webhooks.sql":["public.integration_webhook_subscriptions", "public.integration_webhook_events", "public.integration_webhook_deliveries", "public.integration_webhook_commands"],
      "people/access_schema.sql":["public.access_email_preparations", "public.access_preparation_key"],
      "notification_center/email_delivery_schema.sql":["public.notification_center_email_profiles", "public.notification_center_email_subscriptions", "public.notification_center_email_dispatches", "public.notification_center_email_items", "public.notification_center_email_item_sources"],
      "notification_center/provider_connections.sql":["eshop.provider_connection_notification_incidents"],
      "notification_center/payment_sources.sql":["eshop.payment_notification_incidents"],
      "scanning/credential_revocations.sql":["public.scanner_revoked_credentials"],
      "ticket_wallet/schema.sql":["eshop.ticket_wallet_integrations", "eshop.ticket_wallet_capabilities", "eshop.ticket_wallet_objects", "eshop.ticket_wallet_audit", "eshop.ticket_wallet_limits"],
      "ticket_wallet/work_schema.sql":["eshop.ticket_wallet_work"],
      'cancellation_settlement/schema.sql':['policies','contracts','cnb_rates','cases',
        'revisions','movement_allocations','contract_addenda','payment_instructions',
        'refund_links','cnb_fetches','external_receipts','review_drafts',
        'policy_drafts','receipt_review'].map(name=>'eshop.cancellation_'+name),
      'cancellation_settlement/fakturoid.sql':['eshop.cancellation_invoice_preparations'],
      'cancellation_settlement/profile_name.sql':['eshop.cancellation_policy_names'],
      "inventory/room_capacity.sql":["eshop.ticket_room_preferences"],
      "ticket_resales/schema.sql":["eshop.ticket_transfers"],
      "ticket_resales/finance_schema.sql":["eshop.ticket_resale_finances","eshop.ticket_resale_bank_facts"],
      "ticket_wallet/collections_schema.sql":["eshop.ticket_wallet_collections"],
      "ticket_wallet/apple_updates_schema.sql":["eshop.apple_ticket_wallet_passes", "eshop.apple_ticket_wallet_devices"],
      "ticket_wallet/worker.sql":["eshop.ticket_wallet_worker"],
      "payment_providers/operations_schema.sql":["eshop.refund_requests", "eshop.refund_settlements", "eshop.payment_operation_events", "eshop.order_deletion_fences"],
      "payment_providers/template_policy.sql":["eshop.payment_template_reviews", "eshop.payment_template_epochs"],

      'payment_providers/schema.sql':['eshop.payment_providers'],
      'eshop_barion/schema.sql':['barion_connections','barion_attempts','barion_movements','barion_capabilities','barion_sources','barion_observations'].map(n=>'eshop.'+n),
      'eshop_gopay/schema.sql':['gopay_connections','gopay_attempts','gopay_movements','gopay_capabilities','gopay_sources','gopay_observations'].map(n=>'eshop.'+n),
      'eshop_discounts/schema.sql':['eshop.discount_codes','eshop.order_discounts','eshop.discount_code_audit'],
      'customer_order_changes/policy_schema.sql':['eshop.customer_order_change_policies'],
      'customer_order_changes/delivery_schema.sql':['eshop.customer_order_change_delivery_results'],
      'presale_content/archive.sql':['public.form_presale_content_archive'],
      'eshop_forms/form_pages.sql':['public.form_pages'],
      'eshop_forms/newsletter_consent.sql':['public.form_newsletter_consents','public.newsletter_optouts'],
      'newsletter/schema.sql':['delivery_activation','campaigns','unsubscribe_tokens','token_secret','runs','recipients'].map(name=>'public.newsletter_'+name),
      'newsletter/external_contacts.sql':['public.newsletter_external_contacts'],
      'newsletter/activity_tracking.sql':['public.newsletter_activity_optouts'],
      'organizer_email/schema.sql':['public.organizer_email_senders','public.organizer_email_sender_defaults'],
      'notification_center/prepared_schema.sql':['projection_scopes','view_members','member_subjects','batch_summaries','summary_scopes','group_repairs','views','view_rows'].map(n=>'public.notification_center_'+n),
    };
    for(const [source,relations] of Object.entries(reviewedPrivateSources)){
      const sql=await readFile(new URL('../../../database/functions/'+source,import.meta.url),'utf8');
      const declared=[...sql.matchAll(/CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?((?:public|eshop)\.\w+)/gi)].map(m=>m[1]);
      assert.deepEqual(declared.toSorted(),relations.toSorted(),source+' reviewed private relations');
      forwardPrivateTables.push(...relations.map(relation=>relation.split('.')));
    }
    // Runtime DDL was retired by the cancellation cutover. These retained
    // private tables originate in the immutable foundation migration; verify
    // its complete declaration inventory and still compare every live ACL.
    const customerFoundation=await readFile(new URL('../../../supabase/migrations/20261115130000_customer_order_policy_foundation.sql',import.meta.url),'utf8');
    const customerTables=['capabilities','sources','attempts','limits','requests','events']
      .map(name=>'eshop.customer_order_change_'+name);
    const customerDeclarations=[...customerFoundation.matchAll(/CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?((?:public|eshop)\.\w+)/gi)].map(m=>m[1]);
    assert.deepEqual(customerDeclarations.toSorted(),[...customerTables,'eshop.customer_order_change_policies'].toSorted(),
      'customer foundation reviewed private relations');
    forwardPrivateTables.push(...customerTables.map(relation=>relation.split('.')));
    const expectedTables=approvedPrivateTables.flatMap(table_name=>ownerTables.map(g=>({...g,table_name})));
    // The ticketing profile migration grants only SELECT for service-side
    // seat/area projection. Every other table privilege remains exact.
    const serviceBindingTables=['blueprint_seat_bindings','blueprint_area_bindings'];
    expectedTables.push(...serviceBindingTables.flatMap(table_name=>ownerTables.filter(g=>g.privilege_type==='SELECT').map(g=>({...g,table_name,grantee:'service_role',is_grantable:'NO'}))));
    expectedTables.push(...notificationTables.flatMap(table_name=>ownerTables.map(g=>({...g,table_schema:'public',table_name}))));

    expectedTables.push(...forwardPrivateTables.flatMap(([table_schema,table_name])=>ownerTables.map(g=>({...g,table_schema,table_name}))));
    // Both security-invoker assignment views are owned by the migration role.
    // Only that role and postgres retain grants after the API-role revokes.
    const passkeyViewGrants=(grants)=>['effective_passkey_assignments','manager_passkey_assignments']
      .flatMap(table_name=>['supabase_admin','postgres'].flatMap(grantee=>grants.map(g=>({
        ...g,table_schema:'public',table_name,
        grantor:'supabase_admin',grantee,is_grantable:grantee==='supabase_admin'?'YES':'NO',
      }))));
    expectedTables.push(...passkeyViewGrants(ownerTables));
    const expectedTableGrants=sorted([...before.tableGrants.filter(g=>!removedDirectDelete(g)),...expectedTables]);
    const actualTableGrants=sorted(after.tableGrants);
    assert.deepEqual({extra:actualTableGrants.filter(g=>!expectedTableGrants.includes(g)),missing:expectedTableGrants.filter(g=>!actualTableGrants.includes(g))},{extra:[],missing:[]},
        'Only reviewed table grants differ from the historical catalog');
    const privateColumns=(await db.query("select table_name,column_name from information_schema.columns where table_schema='eshop' and table_name=any($1)",[approvedPrivateTables])).rows;
    assert.deepEqual([...new Set(privateColumns.map(c=>c.table_name))].sort(),[...approvedPrivateTables].sort());
    const expectedColumns=privateColumns.flatMap(({table_name,column_name})=>ownerColumns.map(g=>({...g,table_name,column_name})));
    expectedColumns.push(...['user_id','organization','assigned_at'].flatMap(column_name=>
      passkeyViewGrants(ownerColumns).map(g=>({...g,column_name}))));
    expectedColumns.push(...passkeyViewGrants(ownerColumns)
      .filter(g=>g.table_name==='manager_passkey_assignments')
      .map(g=>({...g,column_name:'unit'})));
    const bindingColumns=(await db.query("select table_name,column_name from information_schema.columns where table_schema='eshop' and table_name=any($1)",[serviceBindingTables])).rows;
    expectedColumns.push(...bindingColumns.flatMap(({table_name,column_name})=>ownerColumns.filter(g=>g.privilege_type==='SELECT').map(g=>({...g,table_name,column_name,grantee:'service_role',is_grantable:'NO'}))));
    const notificationColumns=(await db.query("select table_name,column_name from information_schema.columns where table_schema='public' and table_name=any($1)",[notificationTables])).rows;
    assert.deepEqual([...new Set(notificationColumns.map(c=>c.table_name))].sort(),[...notificationTables].sort());
    expectedColumns.push(...notificationColumns.flatMap(({table_name,column_name})=>ownerColumns.map(g=>({...g,table_schema:'public',table_name,column_name}))));

    for(const [table_schema,table_name] of forwardPrivateTables){
      const columns=(await db.query('select column_name from information_schema.columns where table_schema=$1 and table_name=$2',[table_schema,table_name])).rows;
      assert(columns.length>0,table_schema+'.'+table_name+' exists');
      expectedColumns.push(...columns.flatMap(({column_name})=>ownerColumns.map(g=>({...g,table_schema,table_name,column_name}))));
      if(table_name==='form_seating_transitions') expectedColumns.push(...columns.map(({column_name})=>({...ownerColumns.find(g=>g.privilege_type==='SELECT'),table_schema,table_name,column_name,grantee:'service_role',is_grantable:'NO'})));
    }
    before.columnGrants=before.columnGrants.filter(g=>!(g.table_schema==='eshop'&&g.table_name==='bank_sync_health'&&g.column_name==='notified_at'));
    const emailColumnTemplate=before.columnGrants.filter(g=>g.table_schema==='public'&&g.table_name==='email_messages'&&g.column_name==='message_id');
    assert.equal(emailColumnTemplate.length,8);
    assert.deepEqual([...new Set(emailColumnTemplate.map(g=>g.grantee))].sort(),['postgres','service_role']);
    for(const column_name of ['notification_dispatch_id','buyer_email_batch_id','admission_pending','delivery_state_at']) {
      expectedColumns.push(...emailColumnTemplate.map(g=>({...g,column_name})));
    }
    const attemptColumnTemplate=before.columnGrants.filter(g=>g.table_schema==='public'&&g.table_name==='email_attempts'&&g.column_name==='attempt_id');
    assert.equal(attemptColumnTemplate.length,8);
    for(const column_name of ['submitted_from','sender_resolution']) expectedColumns.push(...attemptColumnTemplate.map(g=>({...g,column_name})));
    const bankColumnTemplate=before.columnGrants.filter(g=>g.table_schema==='eshop'&&g.table_name==='bank_sync_connections'&&g.column_name==='bank_account_id');
    for(const column_name of ['failure_observed_at','failure_since','observation_id','refund_rf_verified']) expectedColumns.push(...bankColumnTemplate.map(g=>({...g,column_name})));
    const bankInboxColumnTemplate=before.columnGrants.filter(g=>g.table_schema==='eshop'&&g.table_name==='bank_sync_inbox'&&g.column_name==='resolution');
    assert.equal(bankInboxColumnTemplate.length,8);
    expectedColumns.push(...bankInboxColumnTemplate.map(g=>({...g,column_name:'diagnostics'})));
    // The exact Stripe/Barion payment_info columns inherit its unchanged table ACL.
    // API access to any other new column or any approved private-table column still fails.
    // Discount sale snapshots inherit exactly the existing line table ACL.
    const linePriceColumnTemplate=before.columnGrants.filter(g=>g.table_schema==='eshop'&&g.table_name==='order_product_ticket'&&g.column_name==='id');
    assert.equal(linePriceColumnTemplate.length,10);
    for(const column_name of ['base_price','discount_amount','net_price'])expectedColumns.push(...linePriceColumnTemplate.map(g=>({...g,column_name})));
    for(const [table_name,columns,count] of [
      ['occasions',['customer_self_service_epoch'],7],
      ['form_fields',['page_id'],10],
    ]) {
      const inherited=before.columnGrants.filter(g=>g.table_schema==='public'&&g.table_name===table_name&&g.column_name==='id');
      assert.equal(inherited.length,count);
      for(const column_name of columns)expectedColumns.push(...inherited.map(g=>({...g,column_name})));
    }
    const externalLoginColumnTemplate=before.columnGrants.filter(g=>g.table_schema==='public'&&g.table_name==='external_login_clients'&&g.column_name==='client_id');
    assert.equal(externalLoginColumnTemplate.length,8);
    expectedColumns.push(...externalLoginColumnTemplate.map(g=>({...g,column_name:'native_google_android_client_id'})));
    assert.deepEqual((await db.query("select column_name from information_schema.columns where table_schema='public' and table_name='forms' and column_name=any($1)",[['term_start_at','term_end_at']])).rows,[],
      'retired form term columns have no remaining grants');
    const paymentColumnTemplate=before.columnGrants.filter(g=>g.table_schema==='eshop'&&g.table_name==='payment_info'&&g.column_name==='id');
    for(const column_name of ['payment_method','stripe_connection_id','barion_connection_id','gopay_connection_id'])expectedColumns.push(...paymentColumnTemplate.map(g=>({...g,column_name})));
    // Product configuration inherits the existing catalog ACL. Sold answers
    // are stored on order snapshots and are outside this catalog projection.
    const productColumnTemplate=before.columnGrants.filter(g=>g.table_schema==='eshop'&&g.table_name==='products'&&g.column_name==='maximum');
    assert(productColumnTemplate.length > 0, 'Existing product ACL supplies the inherited catalog grants');
    for(const column_name of ['buyer_fields','max_per_participant'])expectedColumns.push(...productColumnTemplate.map(g=>({...g,column_name})));
    assert.deepEqual(sorted(after.columnGrants),sorted([...before.columnGrants,...expectedColumns]),
        'Every old column grant remains exact; additions match the reviewed ownership and inheritance');
    const old=new Map(before.functions.map(f=>[f.signature,f]));
    const configuration=JSON.parse(await readFile(new URL('../../../automation/canonical-source-contract.json',import.meta.url),'utf8'));
    const retired=new Set(configuration.retiredSignatures.map(s=>s.replace(/^public\./,'')));
    // 20261023110000 replaces these exact signatures with locale-aware
    // commands whose default locale preserves existing positional calls.
    retired.add('duplicate_form_to_occasion_client_sync_v1(bigint,text,uuid)');
    retired.add('duplicate_form_to_occasion_internal_v1(bigint,text)');
    for(const s of ['set_claim(uuid,text,jsonb)','delete_claim(uuid,text)','get_claims(uuid)','get_claim(uuid,text)','get_my_claims()','get_my_claim(text)','is_claims_admin()']) retired.add(s);
    retired.add('record_bank_sync_health(bigint,bigint,timestamp with time zone,text,boolean,boolean,boolean)');
    retired.add('record_bank_sync_pull(bigint,timestamp with time zone,text)');
    retired.add('update_bank_sync_connection_metadata(bigint,text,timestamp with time zone,text,text)');
    retired.add('enqueue_bank_sync_health_alerts(bigint)');
    retired.add('enqueue_occasion_setup_invitation(uuid,text,text,jsonb,text,text)');
    const present=new Set(after.functions.map(f=>f.signature));
    for(const f of before.functions) if(!present.has(f.signature)) assert(retired.has(f.signature),'Unreviewed removed function: '+f.signature);

    // bootstrap_local_db.sh aligns all non-extension public functions to the
    // production owner postgres. Normalize only the historical owner's own
    // ACL and grantor; every API principal and privilege is still compared.
    for(const f of after.functions){
        const original=old.get(f.signature);
        if(!original?.grants.some(g=>g.grantee==='supabase_admin'&&g.grantor==='supabase_admin'))continue;
        assert(original.grants.every(g=>g.grantor==='supabase_admin'),f.signature+' has one historical owner');
        assert.equal(f.owner,'postgres',f.signature+' matches the canonical bootstrap owner');
        old.set(f.signature,{...original,grants:original.grants.filter(g=>g.grantee!=='supabase_admin').map(g=>({...g,grantor:'postgres'}))});
    }
    const changes=after.functions.filter(f=>old.has(f.signature)&&JSON.stringify(sorted(f.grants))!==JSON.stringify(sorted(old.get(f.signature).grants)));
    // 240210 replaces ambient PUBLIC execution with exact named role grants.
    const publicRevocations=[
      "get_form_by_link(text)",
      "check_is_admin_of_organization(bigint)",
      "delete_occasion_email_template(bigint,text)",
      "get_all_occasions_for_edit(bigint)",
      "get_all_occasions_for_edit_v182(bigint)",
      "get_all_occasions_for_edit_v212(bigint)",
      "get_available_occasions(bigint,bigint)",
      "get_blueprint(uuid,uuid,bigint)",
      "get_blueprint_for_edit(text)",
      "get_is_editor_on_occasion(bigint)",
      "get_is_editor_on_unit(bigint)",
      "get_is_editor_order_on_occasion(bigint)",
      "get_is_editor_order_view_on_occasion(bigint)",
      "get_is_editor_view_on_occasion(bigint)",
      "get_is_manager_on_occasion(bigint)",
      "get_is_manager_on_unit(bigint)",
      "get_public_occasions(bigint,bigint)",
      "get_unit_for_edit(bigint)",
      "scan_ticket_v2(text,text)"
];
    const advisorRevocations = [
      ['get_speakers(bigint,boolean)', ['PUBLIC']],
      ...[
        'get_scan_code(text)','get_speakers_for_edit(bigint)','check_upload_permission(bigint,bigint)',
        'get_last_sign_in_at_for_users(uuid[],bigint)','reset_user_password(uuid,text)',
        'update_organization_admin(bigint,text,jsonb,text[])','update_order_and_tickets_to_paid_ws(bigint)',
        'update_order_and_tickets_to_sent_ws(bigint,bigint[])','update_order_and_tickets_to_storno_with_security(bigint)',
        'update_order_note_hidden(bigint,text)','update_ticket_note_hidden(bigint,text)'
      ].map(signature=>[signature,['PUBLIC','anon']]),
      ...[
        'generate_schema_ddl(text)','generate_schema_policies_ddl(text)','generate_schema_rls_enable_ddl(text)',
        'generate_schema_triggers_ddl(text)','setup_crons(text)'
      ].map(signature=>[signature,['PUBLIC','anon','authenticated']])
    ];
    assert.deepEqual(changes.map(f=>f.signature).sort(),[
        ...advisorRevocations.map(([signature])=>signature),
        ...publicRevocations,
        'accept_occasion_team_invitation(text,text)',
        'create_occasion_user_client_sync_v1(bigint,uuid,jsonb)',
        'get_my_admin_bank_accounts()',
        'get_occasion_team_invitation(text)',
        'get_order_details_for_email(bigint)',
        'get_waitlist_email_tone_substitutions_internal(bigint)',
        'begin_client_mutation_v1(uuid,text,bigint,uuid,text)',
        'delete_unit_user_internal_v1(uuid,bigint)',
        'get_form_for_edit(text)',
        'get_effective_form_data(bigint)',
        'get_occasion_seo_data(text)',
        'get_unit_edit_data(bigint)',
        'storno_tickets_client_sync_v1(bigint[],uuid)',
        'update_bank_account(bigint,text,text,text,text[],text,bigint,text)',
        'update_bank_account_user(bigint,text,boolean,boolean)',
        'update_order_responses(bigint,jsonb)',
        'update_scan_code(text,text)',
        'update_unit_user(jsonb)',
    ].sort());
    // Approved scope tightening: unit dashboard 20261021230000 and public SEO
    // 20261022225500 remove ambient grants, without adding any new principal.
    // Later reviewed cuts: explicit application ACLs (240210), ticket
    // cancellation (240240), participant authoring (271500), and the private
    // measurement metadata reader (20261106115500).
    for(const [signature,removed] of [['update_order_responses(bigint,jsonb)',['PUBLIC','anon','service_role']],['accept_occasion_team_invitation(text,text)',['service_role']],['create_occasion_user_client_sync_v1(bigint,uuid,jsonb)',['service_role']],['get_my_admin_bank_accounts()',['service_role']],['get_occasion_team_invitation(text)',['service_role']],['get_order_details_for_email(bigint)',['PUBLIC','anon','authenticated']],['get_waitlist_email_tone_substitutions_internal(bigint)',['service_role']],['get_occasion_seo_data(text)',['PUBLIC']],['get_unit_edit_data(bigint)',['PUBLIC','anon']],['get_form_for_edit(text)',['PUBLIC']],['get_effective_form_data(bigint)',['service_role']],['storno_tickets_client_sync_v1(bigint[],uuid)',['service_role']],['update_unit_user(jsonb)',['PUBLIC','anon']]])
        assert.deepEqual(sorted(changes.find(f=>f.signature===signature).grants),sorted(old.get(signature).grants.filter(g=>!removed.includes(g.grantee))),signature+' has only its reviewed revocations');
    for(const [signature,removed] of advisorRevocations) {
        assert.deepEqual(sorted(changes.find(f=>f.signature===signature).grants),
            sorted(old.get(signature).grants.filter(g=>!removed.includes(g.grantee))),
            signature+' has only its reviewed advisor revocations');
    }
    for(const signature of publicRevocations) assert.deepEqual(sorted(changes.find(f=>f.signature===signature).grants),sorted(old.get(signature).grants.filter(g=>g.grantee!=='PUBLIC')),signature+' removes only PUBLIC execution');
    assert.deepEqual(sorted(changes.find(f=>f.signature==='begin_client_mutation_v1(uuid,text,bigint,uuid,text)').grants),sorted(old.get('begin_client_mutation_v1(uuid,text,bigint,uuid,text)').grants.filter(g=>g.grantee!=='service_role')));
    const metadataReader=after.functions.find(f=>f.signature==='get_effective_form_data(bigint)');
    const metadataSource=await readFile(new URL('../../../database/functions/eshop_forms/get_effective_form_data.sql',import.meta.url),'utf8');
    const metadataBody=metadataSource.match(/CREATE OR REPLACE FUNCTION public\.get_effective_form_data\([\s\S]*?AS \$\$([\s\S]*?)\$\$/i)?.[1];
    assert(metadataBody,'canonical metadata reader definition');
    assert.equal(metadataReader.bodyMd5,createHash('md5').update(metadataBody).digest('hex'));
    assert.equal(metadataReader.owner,'postgres');assert.equal(metadataReader.definer,false);
    assert.deepEqual(metadataReader.settings,['search_path=public, extensions']);
    assert.deepEqual(metadataReader.execute,{anon:false,authenticated:false,service_role:false});
    const grants=sig=>changes.find(f=>f.signature===sig).grants.map(g=>g.grantee).sort();
    assert.deepEqual(grants('delete_unit_user_internal_v1(uuid,bigint)'),['postgres']);
    assert.deepEqual(grants('update_bank_account(bigint,text,text,text,text[],text,bigint,text)'),['authenticated','postgres','service_role']);
    assert.deepEqual(grants('update_bank_account_user(bigint,text,boolean,boolean)'),['authenticated','postgres','service_role']);
    // 232300 grants the scanner command to authenticated without ambient access.
    assert.deepEqual(grants('update_scan_code(text,text)'),['authenticated','postgres','service_role']);
},{administrative:true}));


test('API roles have no effective direct table-write bypass around canonical commands',options,async t=>within(t,async(db,f)=>{
    for(const role of ['anon','authenticated']) {
        const reachable=(await db.query(`select c.oid::regclass::text relation,privilege
          from pg_class c join pg_namespace n on n.oid=c.relnamespace
          cross join unnest(array['INSERT','UPDATE','DELETE']) privilege
          where n.nspname in ('public','eshop','storage') and c.relkind in ('r','p','v')
          and (has_table_privilege($1,c.oid,privilege) or case when privilege='DELETE' then false else
            exists(select 1 from pg_attribute a where a.attrelid=c.oid and a.attnum>0 and not a.attisdropped
              and has_column_privilege($1,c.oid,a.attnum,privilege)) end)
          and (not c.relrowsecurity or exists(select 1 from pg_policy p where p.polrelid=c.oid
            and p.polpermissive and p.polcmd in ('*',(case privilege when 'INSERT' then 'a' when 'UPDATE' then 'w' else 'd' end)::"char")
            and exists(select 1 from unnest(p.polroles) permitted where case when permitted=0 then true else pg_has_role($1,permitted,'MEMBER') end)))`,[role])).rows;
        assert.deepEqual(reachable,[],role+' cannot bypass RPC ownership, scope and receipt invariants');
        await identity(db,f,role);
        await forbidden(db,'delete from public.images where occasion=$1',[f.occasion]);
        await forbidden(db,'delete from public.log_notifications where occasion=$1',[f.occasion]);
        await db.query('RESET ROLE');
    }
}));

test('every fact-based authorization expression is private and immutable',options,async t=>within(t,async(db)=>{
    const source=await readFile(new URL('../../../database/functions/user_permissions/operation_rules.sql',import.meta.url),'utf8');
    const names=[...source.matchAll(/CREATE OR REPLACE FUNCTION public\.([a-z0-9_]+)/g)].map(m=>m[1]);
    names.push('bank_account_write_rule');
    const rows=(await db.query(`select p.proname,p.provolatile,p.prosecdef,p.prosrc,
        p.prorettype='boolean'::regtype boolean_result,
        has_function_privilege('anon',p.oid,'EXECUTE') anon,
        has_function_privilege('authenticated',p.oid,'EXECUTE') authenticated,
        has_function_privilege('service_role',p.oid,'EXECUTE') service
        from pg_proc p where p.pronamespace='public'::regnamespace and p.proname=ANY($1)`,[names])).rows;
    assert.equal(rows.length,names.length);
    for(const p of rows) {
        assert.equal(p.provolatile,'i',p.proname);
        assert.equal(p.prosecdef,false,p.proname);
        assert.equal(p.boolean_result,true,p.proname);
        assert.equal(p.anon||p.authenticated||p.service,false,p.proname+' cannot accept caller-invented role facts');
        assert.doesNotMatch(p.prosrc,/(^|[^a-z_])(FROM|JOIN|EXECUTE|INSERT|UPDATE|DELETE)([^a-z_]|$)|auth\.uid/i,p.proname);
    }
}));


test('organization administration projection remains scoped in unit-only context',options,async t=>within(t,async(db,f)=>{
    await db.query('insert into organization_users(organization,"user",is_admin) values($1,$2,true)',[f.org,f.actor]);
    await identity(db,f);
    const get=async()=> (await db.query('select get_app_config_v218($1::jsonb) c',[JSON.stringify({organization:f.org,unit_id:f.unit,platform:{platform:'web'}})])).rows[0].c;
    const c=await get();
    assert.equal(c.is_admin,false,'existing occasion-admin envelope is preserved');
    assert.equal(c.capabilities['organization.settings.write'],true,'tenant settings have a distinct live scope');
    await forbidden(db,'select organization_context_capabilities(true)',[]);
    await db.query('RESET ROLE');
    await db.query('update organization_users set is_admin=false where organization=$1 and "user"=$2',[f.org,f.actor]);
    await identity(db,f);
    assert.equal((await get()).capabilities['organization.settings.write'],false);
}));


test('legacy bank transaction pull lists only actual scoped accounts with both live roles',options,async t=>within(t,async(db,f)=>{
    const bank=Number((await db.query("insert into eshop.bank_accounts(account_number,title,type) values($1,'Pull authority','FIO') returning id",['authz-'+randomUUID()])).rows[0].id);
    await db.query('insert into eshop.bank_account_users(bank_account,"user",is_admin) values($1,$2,true)',[bank,f.actor]);
    await db.query('insert into eshop.unit_bank_accounts(bank_account,unit,priority) values($1,$2,0)',[bank,f.unit]);
    const connection=(await db.query(`insert into eshop.bank_sync_connections(instance_id,consumer_app_id,remote_bank_account_id,
        bank_account_id,physical_account,provider,mode,state,manifest_sha256,legacy_blocked_at)
        values($1,'festapp','777',$2,$3,'FIO','api','connected',$4,now()) returning id`,['authz-'+randomUUID(),bank,'authz-'+randomUUID(),'a'.repeat(64)])).rows[0].id;
    for(const manager of [false,true]) for(const admin of [false,true]) {
        await db.query('RESET ROLE');
        await db.query('update unit_users set is_manager=$3 where unit=$1 and "user"=$2',[f.unit,f.actor,manager]);
        await db.query('update eshop.bank_account_users set is_admin=$3 where bank_account=$1 and "user"=$2',[bank,f.actor,admin]);
        await identity(db,f);
        if(!manager) await forbidden(db,'select * from get_bank_sync_connections_for_occasion($1)',[f.link]);
        else {
            const rows=(await db.query('select * from get_bank_sync_connections_for_occasion($1)',[f.link])).rows;
            assert.deepEqual(rows,admin?[{connection_id:connection,remote_bank_account_id:'777'}]:[]);
        }
    }
    await db.query('RESET ROLE');
    const demo=(await db.query('select occasion,bank_account from demo_occasions order by occasion limit 1')).rows[0];
    await db.query('update demo_occasions set bank_account=$1 where occasion=$2',[bank,demo.occasion]);
    await identity(db,f);
    assert.deepEqual((await db.query('select * from get_bank_sync_connections_for_occasion($1)',[f.link])).rows,[],'demo bank remains read-only even when linked to a normal managed unit');
    await db.query('RESET ROLE');
    await db.query('update demo_occasions set bank_account=$1 where occasion=$2',[demo.bank_account,demo.occasion]);
    await db.query('delete from eshop.unit_bank_accounts where bank_account=$1 and unit=$2',[bank,f.unit]);
    await identity(db,f);
    assert.deepEqual((await db.query('select * from get_bank_sync_connections_for_occasion($1)',[f.link])).rows,[],'a stale account-admin grant does not preserve the removed unit link');
    await forbidden(db,'select * from get_bank_sync_connections_for_occasion($1)',['missing-'+randomUUID()]);
    await identity(db,f,'service_role');
    await forbidden(db,'select * from get_bank_sync_connections_for_occasion($1)',[f.link]);
}));


test('crew navigation preserves actual crew assignment independently of editor oversight',options,async t=>within(t,async(db,f)=>{
    for(let bits=0;bits<8;bits++) {
        const crew=Boolean(bits&1),editor=Boolean(bits&2),approver=Boolean(bits&4);
        await db.query('RESET ROLE');
        await db.query('update occasion_users set is_cleaning_crew=$1,is_editor=$2,is_approver=$3 where occasion=$4 and "user"=$5',[crew,editor,approver,f.occasion,f.actor]);
        await identity(db,f);
        const c=(await db.query('select get_app_config_v218($1::jsonb) c',[JSON.stringify({organization:f.org,link:f.link,platform:{platform:'web'}})])).rows[0].c;
        assert.equal(c.capabilities['navigation.cleaning_crew'],crew);
        assert.equal(c.capabilities['navigation.schedule_entry_check'],approver);
    }
}));
