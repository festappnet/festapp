DO $$
DECLARE o bigint; actor uuid; other uuid; activity uuid:=gen_random_uuid(); assignment uuid:=gen_random_uuid(); graph jsonb; history jsonb; r jsonb; replay jsonb; c uuid:=gen_random_uuid(); hid bigint; did bigint; rejected boolean;
BEGIN
 PERFORM create_user_for_test('canonical_activity_editor','canonical_activity_editor@test.local');
 PERFORM create_user_for_test('canonical_activity_other','canonical_activity_other@test.local');
 actor:=get_user_id('canonical_activity_editor');other:=get_user_id('canonical_activity_other');
 INSERT INTO public.occasions(organization,unit,title,link,start_time,end_time,is_open,data) SELECT organization,id,'Canonical activities',gen_random_uuid()::text,now(),now()+interval '1 day',true,'{"timezone":"Europe/Prague"}' FROM public.units LIMIT 1 RETURNING id INTO o;
 INSERT INTO public.occasion_users(occasion,"user",is_editor,is_editor_view,is_approved) VALUES(o,actor,true,true,true),(o,other,true,true,true);
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 PERFORM set_config('TimeZone','Pacific/Honolulu',true);
 graph:=jsonb_build_array(jsonb_build_object('id',activity,'title','Work','is_hidden',false,'order',1,'assignments',jsonb_build_array(jsonb_build_object('id',assignment,'user',actor,'start_time','2026-10-25T01:30:00Z','end_time','2026-10-25T02:30:00Z','linked_place_ids','[]'::jsonb,'linked_event_ids','[]'::jsonb))));
 graph:=public.normalize_activity_graph_internal_v1(o,graph,true);history:=public.activity_graph_history_internal_v1(graph);
 r:=public.save_activity_draft_client_sync_v1(o,c,0,history,NULL); replay:=r;did:=(r#>>'{data,draftId}')::bigint;
 PERFORM assert_eq(r->>'status','applied','draft is saved');
 PERFORM assert_eq((SELECT count(*) FROM public.activities WHERE occasion=o),0::bigint,'draft history only');
 PERFORM assert_eq((r#>>'{data,version}')::int,0,'draft does not advance live clock');
 PERFORM assert_eq(public.save_activity_draft_client_sync_v1(o,c,0,history,NULL),replay,'draft exact replay');
 PERFORM assert_eq(public.save_activity_draft_client_sync_v1(o,gen_random_uuid(),0,history,NULL)->>'status','unchanged','draft no-op');
 PERFORM set_config('request.jwt.claim.sub',other::text,true);
 PERFORM assert_eq(public.get_activity_history_version(did)->>'code','403','other editor cannot read draft');
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 r:=public.publish_activities_client_sync_v1(o,gen_random_uuid(),0,graph,history,NULL);hid:=(r#>>'{data,historyId}')::bigint;
 PERFORM assert_eq(r->>'status','applied','publish persists coherent graph and history');
 PERFORM assert_eq((SELECT count(*) FROM public.activity_history WHERE occasion_id=o AND history_type='AUTOSAVE'),0::bigint,'publish owns draft cleanup');
 PERFORM assert_eq((SELECT start_time FROM public.activity_assignments WHERE id=assignment),'2026-10-25T01:30:00Z'::timestamptz,'UTC/DST instant independent of session zone');
 r:=public.get_activity_editor_session_v1(o);
 PERFORM assert_eq((r->>'liveVersion')::int,1,'session live clock');
 PERFORM assert_eq((r->>'latestPublishId')::bigint,hid,'session history head');
 PERFORM assert_eq(public.publish_activities_client_sync_v1(o,gen_random_uuid(),1,graph,history,hid)->>'status','unchanged','live graph and history no-op');
 PERFORM assert_eq(public.publish_activities_client_sync_v1(o,gen_random_uuid(),0,graph,history,NULL)->>'status','conflict','stale live base');
 r:=public.publish_activities_client_sync_v1(o,gen_random_uuid(),1,graph,jsonb_set(history,'{activities,0,title}','"Mismatch"'),hid);
 PERFORM assert_eq(r->>'status','rejected','two graph representations must agree');
 rejected:=false;
 BEGIN PERFORM public.publish_activities_client_sync_v1(o,gen_random_uuid(),1,graph||graph,history,hid); EXCEPTION WHEN invalid_parameter_value THEN rejected:=true; END;
 PERFORM assert_true(rejected,'duplicate graph IDs reject entire command');
 r:=public.save_activity_draft_client_sync_v1(o,gen_random_uuid(),1,public.activity_graph_history_internal_v1('[]'),hid);did:=(r#>>'{data,draftId}')::bigint;
 PERFORM assert_eq(r->>'status','applied','empty draft is valid');
 PERFORM assert_eq(public.discard_activity_draft_client_sync_v1(o,gen_random_uuid(),NULL)->>'status','conflict','null discard expects no draft');
 PERFORM assert_eq(public.discard_activity_draft_client_sync_v1(o,gen_random_uuid(),did)->>'status','applied','exact draft discarded');
 -- Inject failure after graph replacement and before history persistence.
 ALTER TABLE public.activity_history ADD CONSTRAINT canonical_publish_failure CHECK(note IS DISTINCT FROM 'Published via application') NOT VALID;
 c:=gen_random_uuid();rejected:=false;
 BEGIN PERFORM public.publish_activities_client_sync_v1(o,c,1,'[]',public.activity_graph_history_internal_v1('[]'),hid); EXCEPTION WHEN check_violation THEN rejected:=true; END;
 PERFORM assert_true(rejected,'history failure observed');
 PERFORM assert_eq((SELECT count(*) FROM public.activity_assignments WHERE id=assignment),1::bigint,'graph rollback after history failure');
 PERFORM assert_eq((SELECT count(*) FROM public.client_mutation_receipts WHERE command_id=c),0::bigint,'receipt rollback with graph');
 ALTER TABLE public.activity_history DROP CONSTRAINT canonical_publish_failure;
 r:=public.publish_activities_client_sync_v1(o,gen_random_uuid(),1,'[]',public.activity_graph_history_internal_v1('[]'),hid);
 PERFORM assert_eq(r->>'status','applied','empty publish deletes live graph');
 PERFORM assert_eq((SELECT count(*) FROM public.activities WHERE occasion=o),0::bigint,'empty graph persisted');
 -- Match a real organizer plan size while exercising the write RPC and its history parser.
 SELECT jsonb_set(history,'{activity_assignments}',jsonb_agg(
   jsonb_build_object('id',gen_random_uuid(),'activity_id',activity,'user',actor,
     'start_time','2026-10-25T02:30:00+02:00','end_time','2026-10-25T02:30:00+01:00')
 )) INTO history FROM generate_series(1,135);
 r:=public.save_activity_draft_client_sync_v1(o,gen_random_uuid(),
   (r#>>'{data,version}')::bigint,history,(r#>>'{data,historyId}')::bigint);
 PERFORM assert_eq(r->>'status','applied','135-shift draft is saved');
 r:=public.get_activity_editor_session_v1(o);
 PERFORM assert_eq(jsonb_array_length(r#>'{draftData,activity_assignments}'),135,'large draft restores every shift');
 PERFORM assert_eq(r#>>'{draftData,activity_assignments,0,start_time}','2026-10-25T00:30:00.000000Z','explicit DST offset preserved');
 PERFORM assert_eq(r#>>'{draftData,activity_assignments,0,end_time}','2026-10-25T01:30:00.000000Z','repeated local time remains a distinct instant');
 UPDATE public.activity_history SET created_at=now()-interval '31 days' WHERE id=hid;
 PERFORM public.retain_activity_history_internal_v1(o);
 PERFORM assert_eq((SELECT count(*) FROM public.activity_history WHERE id=hid),1::bigint,'published ancestor remains protected');
 PERFORM assert_true(NOT has_function_privilege('authenticated','public.replace_activities_graph_internal_v1(bigint,jsonb)','EXECUTE'),'graph helper ungranted');
 PERFORM assert_true(NOT has_function_privilege('anon','public.save_activity_draft_client_sync_v1(bigint,uuid,bigint,jsonb,bigint)','EXECUTE'),'draft anonymous execute denied');
END $$;

DO $$ DECLARE o bigint; denied boolean; history jsonb; graph jsonb; x uuid:=gen_random_uuid(); a uuid:=gen_random_uuid(); BEGIN
 SELECT id INTO o FROM public.occasions ORDER BY id LIMIT 1;
 PERFORM assert_eq(public.activity_time_internal_v1('2026-10-25T02:30:00',o,false),'2026-10-25T01:30:00.000000Z','legacy ambiguous DST wall time follows occasion timezone');
 PERFORM assert_eq(public.activity_time_internal_v1('2026-03-29T02:30:00',o,false),'2026-03-29T01:30:00.000000Z','legacy DST gap normalization matches Dart');
 PERFORM assert_eq(public.activity_time_internal_v1('2026-10-25T02:30:00',o,true),'2026-10-25T02:30:00.000000Z','unqualified canonical UTC does not use occasion timezone');
 history:=jsonb_build_object('activities',jsonb_build_array(jsonb_build_object('id',a,'title','Task','is_hidden',false,'order',1)), 'activity_assignments','[]'::jsonb,'assignmentPlaceLinks',jsonb_build_array(jsonb_build_object('assignment_id',x,'place_id',1)));
 denied:=false;BEGIN PERFORM public.activity_history_graph_internal_v1(o,history);EXCEPTION WHEN invalid_parameter_value THEN denied:=true;END;
 PERFORM assert_true(denied,'orphan history link rejected rather than skipped');
 history:=jsonb_build_object('activities',jsonb_build_array(jsonb_build_object('id',a,'title','Task','is_hidden',false,'order',1,'activity_assignments',jsonb_build_array(jsonb_build_object('id',x)))),'activity_assignments','[]'::jsonb);
 denied:=false;BEGIN PERFORM public.activity_history_graph_internal_v1(o,history);EXCEPTION WHEN invalid_parameter_value THEN denied:=true;END;
 PERFORM assert_true(denied,'inconsistent nested legacy graph rejected');
END $$;

DO $$
DECLARE
 editor uuid; removed uuid; added uuid; org bigint; un bigint; oc bigint;
 visible_id uuid:=gen_random_uuid(); hidden_id uuid:=gen_random_uuid();
 shift_id uuid:=gen_random_uuid(); hidden_shift_id uuid:=gen_random_uuid();
 place_id bigint; event_id bigint; plan jsonb; receipt jsonb; personal jsonb;
BEGIN
 PERFORM public.create_user_for_test('poradatel-dobrovolniku','poradatel-dobrovolniku@example.invalid');
 PERFORM public.create_user_for_test('jiri-simek','jiri-simek@example.invalid');
 PERFORM public.create_user_for_test('tereza-novotna','tereza-novotna@example.invalid');
 editor:=public.get_user_id('poradatel-dobrovolniku');
 removed:=public.get_user_id('jiri-simek');
 added:=public.get_user_id('tereza-novotna');
 INSERT INTO public.organizations(title) VALUES('Spolek Na Návsi') RETURNING id INTO org;
 UPDATE public.user_info SET organization=org WHERE id IN (editor,removed,added);
 INSERT INTO public.units(title,organization) VALUES('Tým slavností',org) RETURNING id INTO un;
 INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time,data,is_open)
 VALUES('Podzimní slavnosti',org,un,gen_random_uuid()::text,'2026-10-24 12:00Z','2026-10-26 20:00Z','{"timezone":"Europe/Prague"}',true)
 RETURNING id INTO oc;
 INSERT INTO public.occasion_users(occasion,"user",is_editor,is_editor_view,is_approved,data)
 VALUES(oc,editor,true,true,true,'{}'),(oc,removed,false,false,true,'{"is_volunteer":true}'),(oc,added,false,false,true,'{"is_volunteer":true}');
 INSERT INTO public.places(title,occasion,is_hidden) VALUES('Nádvoří',oc,false) RETURNING id INTO place_id;
 INSERT INTO public.events(title,occasion,place,start_time,end_time,is_hidden)
 VALUES('Půlnoční koncert',oc,place_id,'2026-10-24 22:00Z','2026-10-24 23:00Z',false) RETURNING id INTO event_id;
 plan:=jsonb_build_array(
  jsonb_build_object('id',visible_id,'title','Noční služba','description','<p>Na nádvoří</p>','is_hidden',false,'order',0,
   'assignments',jsonb_build_array(jsonb_build_object('id',shift_id,'user',removed,
    'start_time','2026-10-24T21:50:00Z','end_time','2026-10-25T02:10:00Z',
    'linked_place_ids',jsonb_build_array(place_id),'linked_event_ids',jsonb_build_array(event_id)))),
  jsonb_build_object('id',hidden_id,'title','Příprava zázemí','is_hidden',true,'order',1,
   'assignments',jsonb_build_array(jsonb_build_object('id',hidden_shift_id,'user',added,
    'start_time','2026-10-25T10:00:00Z','end_time','2026-10-25T11:00:00Z',
    'linked_place_ids','[]'::jsonb,'linked_event_ids','[]'::jsonb))));
 plan:=public.normalize_activity_graph_internal_v1(oc,plan,true);
 PERFORM set_config('request.jwt.claim.sub',editor::text,true);
 receipt:=public.publish_activities_client_sync_v1(oc,gen_random_uuid(),0,plan,public.activity_graph_history_internal_v1(plan),NULL);
 ASSERT receipt->>'status'='applied';
 PERFORM set_config('request.jwt.claim.sub',removed::text,true);
 personal:=public.get_my_events_and_activities(oc,true)->'data';
 ASSERT personal->'activities' @> jsonb_build_array(jsonb_build_object('id',visible_id));
 ASSERT personal->'events' @> jsonb_build_array(jsonb_build_object('id',event_id));
 PERFORM set_config('request.jwt.claim.sub',added::text,true);
 personal:=public.get_my_events_and_activities(oc,true)->'data';
 ASSERT personal->'activities'='[]'::jsonb,'hidden activity is absent from personal programme before the change';
 PERFORM set_config('request.jwt.claim.sub',editor::text,true);
 SELECT jsonb_agg(CASE WHEN a->>'id'=visible_id::text
    THEN jsonb_set(a,'{assignments,0,user}',to_jsonb(added)) ELSE a END)
 INTO plan FROM jsonb_array_elements(plan) a;
 receipt:=public.publish_activities_client_sync_v1(oc,gen_random_uuid(),1,plan,public.activity_graph_history_internal_v1(plan),(receipt#>>'{data,historyId}')::bigint);
 ASSERT receipt->>'status'='applied';
 PERFORM set_config('request.jwt.claim.sub',removed::text,true);
 personal:=public.get_my_events_and_activities(oc,true)->'data';
 ASSERT personal->'activities'='[]'::jsonb AND personal->'activity_assignments'='[]'::jsonb;
 PERFORM set_config('request.jwt.claim.sub',added::text,true);
 personal:=public.get_my_events_and_activities(oc,true)->'data';
 ASSERT jsonb_array_length(personal->'activities')=1 AND personal->'activities' @> jsonb_build_array(jsonb_build_object('id',visible_id));
 ASSERT personal->'activity_assignments' @> jsonb_build_array(jsonb_build_object('id',shift_id));
 ASSERT personal->'assignment_places' @> jsonb_build_array(jsonb_build_object('assignment_id',shift_id,'place_id',place_id));
 ASSERT personal->'assignment_events' @> jsonb_build_array(jsonb_build_object('assignment_id',shift_id,'event_id',event_id));
END $$;

DO $$
DECLARE
 org bigint; un bigint; oc bigint; place_id bigint; editor uuid; member uuid; other uuid;
 shift uuid:=gen_random_uuid(); activity uuid:=gen_random_uuid(); command uuid:=gen_random_uuid();
 public_link text:=gen_random_uuid()::text; planned jsonb; graph jsonb; written jsonb; receipt jsonb;
 registration jsonb; denied boolean:=false;
BEGIN
 PERFORM public.create_user_for_test('shift-organizer','shift-organizer@example.invalid');
 PERFORM public.create_user_for_test('shift-member','shift-member@example.invalid');
 PERFORM public.create_user_for_test('shift-other','shift-other@example.invalid');
 editor:=public.get_user_id('shift-organizer'); member:=public.get_user_id('shift-member'); other:=public.get_user_id('shift-other');
 INSERT INTO public.organizations(title) VALUES('Podzimní slavnosti') RETURNING id INTO org;
 UPDATE public.user_info SET organization=org WHERE id IN (editor,member,other);
 INSERT INTO public.units(title,organization) VALUES('Spolek',org) RETURNING id INTO un;
 INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time,data,is_open,is_hidden)
 VALUES('Podzimní slavnosti',org,un,gen_random_uuid()::text,now()+interval '1 day',now()+interval '2 days','{"timezone":"Europe/Prague"}',true,false)
 RETURNING id INTO oc;
 UPDATE public.occasions SET link=public.reserve_public_link_internal('occasion',oc,public_link) WHERE id=oc;
 INSERT INTO public.occasion_users(occasion,"user",is_editor,is_editor_view,is_approved,data)
 VALUES(oc,editor,true,true,true,'{}'),(oc,member,false,false,true,'{"is_volunteer":true}'),(oc,other,false,false,true,'{"is_volunteer":true}');
 INSERT INTO public.places(title,occasion,is_hidden) VALUES('Nádvoří',oc,false) RETURNING id INTO place_id;
 planned:=jsonb_build_object('version',1,'placeId',place_id,'description','Připravíte nádvoří.','difficulty','hard',
  'shifts',jsonb_build_array(jsonb_build_object('id',shift,'startUtc',to_char(now() AT TIME ZONE 'UTC'+interval '1 day','YYYY-MM-DD"T"HH24:MI:SS"Z"'),
     'endUtc',to_char(now() AT TIME ZONE 'UTC'+interval '25 hours','YYYY-MM-DD"T"HH24:MI:SS"Z"'),'capacity',1,'difficulty','hard')));
 graph:=jsonb_build_array(jsonb_build_object('id',activity,'title','Příprava','description','Interní poznámka',
   'type','Technika','order',0,'is_hidden',false,'assignments','[]'::jsonb,
   'data',jsonb_build_object('volunteerSignup',planned)));
 PERFORM set_config('request.jwt.claim.sub',editor::text,true);
 written:=public.save_activity_draft_client_sync_v1(oc,gen_random_uuid(),0,public.activity_graph_history_internal_v1(graph),NULL);
 ASSERT written->>'status'='applied';
 ASSERT public.get_public_volunteer_signup(org,public_link) IS NULL,'draft remains private';
 receipt:=public.publish_activities_client_sync_v1(oc,gen_random_uuid(),0,graph,public.activity_graph_history_internal_v1(graph),NULL);
 ASSERT receipt->>'status'='applied',receipt::text;
 PERFORM public.set_volunteer_signup_settings(oc,true,4);
 ASSERT jsonb_array_length(public.get_public_volunteer_signup(org,public_link)->'shifts')=1;
 ASSERT public.get_public_volunteer_signup(org+1,public_link) IS NULL;
 ASSERT public.get_public_volunteer_signup(org,public_link)::text NOT LIKE '%Interní poznámka%';

 PERFORM set_config('request.jwt.claim.sub',member::text,true);
 ASSERT public.get_volunteer_signup_admin(oc) IS NULL;
 registration:=public.change_volunteer_signup(org,public_link,shift,command,true);
 ASSERT registration->>'status'='applied',registration::text;
 ASSERT public.change_volunteer_signup(org,public_link,shift,command,true)=registration;
 ASSERT (public.get_public_volunteer_signup(org,public_link)#>>'{shifts,0,points}')::int=2;
 ASSERT (public.get_public_volunteer_signup(org,public_link)#>>'{shifts,0,mine}')::boolean;
 ASSERT public.get_my_events_and_activities(oc,true)#>>'{data,activity_assignments,0,activity_id}'=activity::text;
 ASSERT public.get_my_events_and_activities(oc,true)#>>'{data,assignment_places,0,place_id}'=place_id::text;
 ASSERT NOT EXISTS(SELECT 1 FROM public.activity_assignments WHERE activity_id=activity);

 PERFORM set_config('request.jwt.claim.sub',other::text,true);
 ASSERT public.change_volunteer_signup(org,public_link,shift,gen_random_uuid(),true)#>>'{data,reason}'='full';
 BEGIN
   PERFORM public.change_volunteer_signup(org+1,public_link,shift,gen_random_uuid(),true);
 EXCEPTION WHEN insufficient_privilege THEN denied:=true; END;
 ASSERT denied;

 PERFORM set_config('request.jwt.claim.sub',editor::text,true);
 written:=public.publish_activities_client_sync_v1(oc,gen_random_uuid(),1,'[]',public.activity_graph_history_internal_v1('[]'),(receipt#>>'{data,historyId}')::bigint);
 ASSERT written#>>'{data,reason}'='occupied_volunteer_offer',written::text;
 ASSERT written#>>'{data,shiftId}'=shift::text;
 PERFORM public.set_volunteer_signup_settings(oc,false,4);
 PERFORM set_config('request.jwt.claim.sub',member::text,true);
 ASSERT public.change_volunteer_signup(org,public_link,shift,gen_random_uuid(),false)->>'status'='applied';
 ASSERT public.get_my_events_and_activities(oc,true)#>'{data,activity_assignments}'='[]';
 PERFORM set_config('request.jwt.claim.sub',other::text,true);
 ASSERT public.change_volunteer_signup(org,public_link,shift,gen_random_uuid(),true)#>>'{data,reason}'='closed';
 PERFORM set_config('request.jwt.claim.sub',editor::text,true);
 PERFORM public.set_volunteer_signup_settings(oc,true,4);
 PERFORM set_config('request.jwt.claim.sub',other::text,true);
 ASSERT public.change_volunteer_signup(org,public_link,shift,gen_random_uuid(),true)->>'status'='applied';
 ASSERT public.get_my_events_and_activities(oc,true)#>>'{data,activity_assignments,0,activity_id}'=activity::text;
 UPDATE public.occasion_users SET data=data-'is_volunteer' WHERE occasion=oc AND "user"=other;
 ASSERT public.get_my_events_and_activities(oc,true)#>'{data,activity_assignments}'='[]';
 ASSERT public.get_public_volunteer_signup(org,public_link)#>>'{shifts,0,available}'='1';
 ASSERT public.get_public_volunteer_signup(org,public_link)->>'eligible'='false';
 ASSERT (SELECT source_revision FROM public.client_sync_private_scopes
   WHERE component='private_activity' AND occasion=oc AND user_id=other)>=2;

 UPDATE public.occasion_users SET data=data||'{"is_volunteer":true}' WHERE occasion=oc AND "user"=other;
 UPDATE auth.users SET banned_until=now()+interval '1 hour' WHERE id=other;
 ASSERT public.get_public_volunteer_signup(org,public_link)->>'eligible'='false';

 -- One activity, two signups, and one person also manually assigned at another time.
 UPDATE auth.users SET banned_until=NULL WHERE id=other;
 graph:=jsonb_set(graph,'{0,data,volunteerSignup,shifts,0,capacity}','2');
 graph:=jsonb_set(graph,'{0,assignments}',jsonb_build_array(jsonb_build_object(
   'id',gen_random_uuid(),'user',member,
   'start_time',now()+interval '27 hours','end_time',now()+interval '28 hours',
   'linked_place_ids','[]'::jsonb,'linked_event_ids','[]'::jsonb)));
 PERFORM set_config('request.jwt.claim.sub',editor::text,true);
 written:=public.publish_activities_client_sync_v1(oc,gen_random_uuid(),1,graph,
   public.activity_graph_history_internal_v1(graph),(receipt#>>'{data,historyId}')::bigint);
 ASSERT written->>'status'='applied',written::text;
 ASSERT public.get_volunteer_signup_admin(oc)->'activityParticipants'->activity::text @>
   jsonb_build_array(jsonb_build_object('user',member,'assigned',true,'registered',false));

 PERFORM set_config('request.jwt.claim.sub',member::text,true);
 ASSERT public.change_volunteer_signup(org,public_link,shift,gen_random_uuid(),true)->>'status'='applied';
 PERFORM set_config('request.jwt.claim.sub',other::text,true);
 ASSERT public.change_volunteer_signup(org,public_link,shift,gen_random_uuid(),true)->>'status'='applied';
 ASSERT public.get_volunteer_signup_admin(oc) IS NULL;
 ASSERT NOT (public.get_public_volunteer_signup(org,public_link) ? 'activityParticipants');
 PERFORM set_config('request.jwt.claim.sub',editor::text,true);
 registration:=public.get_volunteer_signup_admin(oc)->'activityParticipants'->activity::text;
 ASSERT jsonb_array_length(registration)=2;
 ASSERT registration @> jsonb_build_array(
   jsonb_build_object('user',member,'assigned',true,'registered',true),
   jsonb_build_object('user',other,'assigned',false,'registered',true));
 ASSERT (SELECT person->'registrationTimes' FROM jsonb_array_elements(registration) person
   WHERE person->>'user'=member::text) =
   jsonb_build_array(jsonb_build_array(
     (planned#>>'{shifts,0,startUtc}')::timestamptz,
     (planned#>>'{shifts,0,endUtc}')::timestamptz
   ));


 PERFORM set_config('request.jwt.claim.sub',member::text,true);
 ASSERT public.change_volunteer_signup(org,public_link,shift,gen_random_uuid(),false)->>'status'='applied';
 PERFORM set_config('request.jwt.claim.sub',editor::text,true);
 registration:=public.get_volunteer_signup_admin(oc)->'activityParticipants'->activity::text;
 ASSERT jsonb_array_length(registration)=2;
 ASSERT registration @> jsonb_build_array(
   jsonb_build_object('user',member,'assigned',true,'registered',false),
   jsonb_build_object('user',other,'registered',true));

END $$;
