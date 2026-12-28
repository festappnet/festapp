-- test-setup: database/tests/helpers/drain_prepared_notifications.sql
BEGIN;
DO $$
DECLARE org bigint;oc bigint;viewer uuid:=gen_random_uuid();other uuid:=gen_random_uuid();ev uuid;v jsonb;old jsonb;tok uuid;rev text;n integer;
BEGIN
 INSERT INTO public.organizations(title) VALUES('Prepared lifecycle') RETURNING id INTO org;
 INSERT INTO auth.users(id) VALUES(viewer),(other);
 INSERT INTO public.user_info(id,organization) VALUES(viewer,org),(other,org);
 INSERT INTO public.occasions(organization,title,link,start_time,end_time) VALUES(org,'Lifecycle',gen_random_uuid()::text,now(),now()+interval '1 day') RETURNING id INTO oc;
 INSERT INTO public.occasion_users(occasion,"user",is_editor_order_view) VALUES(oc,viewer,true),(oc,other,true);
 INSERT INTO public.notification_center_organizations(organization,initialized_at) VALUES(org,now()-interval '60 days');
 ev:=public.notification_center_publish_internal(org,oc,'order_created','lifecycle',jsonb_build_object('count',1,'formContext',jsonb_build_object('allowsMultiple',false)));
 PERFORM public.project_notification_center(500);
 PERFORM set_config('request.jwt.claim.sub',viewer::text,true);
 v:=public.get_notification_center_view(org,oc);
 PERFORM pg_temp.drain_prepared_notifications(org,false);
 v:=public.get_notification_center_view(org,oc);tok:=(v->>'viewToken')::uuid;rev:=v->>'revision';
 PERFORM assert_eq(v->>'state','ready','prepared lifecycle ready');
 old:=public.get_notification_center_view(org,oc,p_mode=>'refresh',p_view=>tok,p_revision=>rev);
 PERFORM assert_true((old->>'unchanged')::boolean,'unchanged refresh confirms live display inputs');
 UPDATE public.occasions SET title='Renamed occasion' WHERE id=oc;
 old:=public.get_notification_center_view(org,oc,p_mode=>'refresh',p_view=>tok,p_revision=>rev);
 PERFORM assert_eq(old#>>'{items,0,occasionTitle}','Renamed occasion','display fingerprint detects live source edit');
 PERFORM set_config('request.jwt.claim.sub',other::text,true);
 old:=public.get_notification_center_view(org,oc,p_mode=>'refresh',p_view=>tok);
 PERFORM assert_true(old->>'state' IN ('denied','expired'),'token cannot cross recipients');
 PERFORM set_config('request.jwt.claim.sub',viewer::text,true);
 FOR i IN 1..3 LOOP old:=public.get_notification_center_view(org,oc);END LOOP;
 old:=public.get_notification_center_view(org,oc);
 PERFORM assert_eq(old->>'state','view_limit','four live leases are enforced');
 old:=public.get_notification_center_view(org,oc,p_mode=>'close_all');
 PERFORM assert_eq((SELECT count(*) FROM public.notification_center_views WHERE organization=org AND recipient=viewer),0::bigint,'explicit close all releases only owned leases');
 v:=public.get_notification_center_view(org,oc);tok:=(v->>'viewToken')::uuid;
 UPDATE public.notification_center_views SET expires_at=clock_timestamp()-interval '1 second' WHERE token=tok;
 old:=public.get_notification_center_view(org,oc,p_mode=>'refresh',p_view=>tok);
 PERFORM assert_eq(old->>'state','expired','expired lease never silently reopens');
 v:=public.get_notification_center_view(org,oc);tok:=(v->>'viewToken')::uuid;rev:=v->>'revision';
 UPDATE public.occasion_users SET is_editor_order_view=false WHERE occasion=oc AND "user"=viewer;
 PERFORM assert_eq(public.get_notification_center_prepared_badge(org)->>'state','denied',
  'revocation blocks the badge before another open or worker run');
 old:=public.get_notification_center_view(org,oc,p_mode=>'refresh',p_view=>tok,p_revision=>rev);
 PERFORM assert_false(coalesce((old->>'unchanged')::boolean,false),'revoked role cannot reuse unchanged private rows');
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM jsonb_array_elements(coalesce(old->'items','[]')) x WHERE x->>'state'='ready'),'revocation removes private data immediately');
 UPDATE public.occasion_users SET is_editor_order_view=true WHERE occasion=oc AND "user"=viewer;
 -- A physical expiry is an indexed off-path repair, not a hot-path scan.
 PERFORM public.notification_center_prepared_invalidate(ev);
 UPDATE public.notification_center_events SET occurred_at=clock_timestamp()-interval '31 days' WHERE id=ev;
 old:=public.get_notification_center_view(org,oc,p_mode=>'refresh',p_view=>tok);
 PERFORM assert_eq(old->>'state','preparing','expiry/source debt is explicit');
 PERFORM pg_temp.drain_prepared_notifications(org);
 old:=public.get_notification_center_view(org,oc,p_mode=>'refresh',p_view=>tok);
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM jsonb_array_elements(coalesce(old->'items','[]')) x WHERE x->>'state'='ready'),'expired activity removed from retained view');
 PERFORM public.prepare_notification_center_views(100);
 PERFORM assert_false(EXISTS(SELECT 1 FROM public.notification_center_views WHERE token=(v->>'viewToken')::uuid AND expires_at<=clock_timestamp()),'bounded worker reclaims expired leases');
END $$;
DO $$
DECLARE
 org bigint;
 backfill_recipient uuid:=gen_random_uuid();
 ready_recipient uuid:=gen_random_uuid();
BEGIN
 INSERT INTO public.organizations(title) VALUES('Sparse notification sequences') RETURNING id INTO org;
 -- The allocator retains its high-water mark after the final deliveries are deleted.
 INSERT INTO public.notification_center_user_state(organization,recipient,last_delivery_sequence)
 VALUES(org,backfill_recipient,3),(org,ready_recipient,3);
 INSERT INTO public.notification_center_projection_scopes(
  organization,recipient,phase,build_revision,cursor_sequence,prepared_sequence,privacy)
 VALUES
  (org,backfill_recipient,'backfill',1,1,1,public.notification_center_prepared_privacy(org)),
  (org,ready_recipient,'ready',1,1,1,public.notification_center_prepared_privacy(org));
 PERFORM public.prepare_notification_center(100);
 PERFORM assert_eq((SELECT count(*) FROM public.notification_center_projection_scopes
  WHERE organization=org AND phase='ready' AND prepared_sequence=3 AND NOT work_requested
    AND next_check_at='infinity'::timestamptz),2::bigint,'deleted tail sequences let both projection phases settle');
END $$;
DO $$
DECLARE org bigint; oc bigint; viewer uuid:=gen_random_uuid(); ev uuid; due timestamptz;
BEGIN
 INSERT INTO public.organizations(title) VALUES('Scheduled notification expiry') RETURNING id INTO org;
 INSERT INTO public.occasions(organization,title,link,start_time,end_time)
 VALUES(org,'Concert',gen_random_uuid()::text,now(),now()+interval '1 day') RETURNING id INTO oc;
 INSERT INTO auth.users(id) VALUES(viewer);
 INSERT INTO public.user_info(id,organization) VALUES(viewer,org);
 INSERT INTO public.occasion_users(occasion,"user",is_editor_order_view) VALUES(oc,viewer,true);
 INSERT INTO public.notification_center_organizations(organization,initialized_at) VALUES(org,now()-interval '31 days');
 PERFORM set_config('request.jwt.claim.sub',viewer::text,true);
 PERFORM public.get_notification_center_prepared_badge(org);
 PERFORM pg_temp.drain_prepared_notifications(org,false);
 ev:=public.notification_center_publish_internal(org,oc,'order_created','scheduled-expiry',
  '{"count":1,"formContext":{"allowsMultiple":false}}',p_at=>now()-interval '29 days');
 PERFORM public.project_notification_center(500);
 SELECT expires_at INTO due FROM public.notification_center_view_members WHERE event_id=ev AND recipient=viewer;
 PERFORM assert_true(due>clock_timestamp(),'inline projection sets the member expiry');
 PERFORM public.prepare_notification_center(100);
 PERFORM assert_eq((SELECT next_check_at FROM public.notification_center_projection_scopes WHERE organization=org AND recipient=viewer),
  due,'completed preparation arms the scope deadline');
 -- Advance the persisted timestamps to emulate a due deadline without sleeping.
 due:=clock_timestamp()-interval '1 second';
 UPDATE public.notification_center_events SET occurred_at=due-interval '30 days' WHERE id=ev;
 UPDATE public.notification_center_view_members SET expires_at=due WHERE event_id=ev AND recipient=viewer;
 UPDATE public.notification_center_projection_scopes SET next_check_at=due,next_expiry=due
 WHERE organization=org AND recipient=viewer;
 PERFORM public.prepare_notification_center(100);
 PERFORM assert_eq((SELECT eligible FROM public.notification_center_view_members WHERE event_id=ev AND recipient=viewer),
  false,'the worker expires a notification without any open view');
 PERFORM assert_eq(public.get_notification_center_prepared_badge(org)->>'unread','false',
  'the expired item no longer contributes to the badge');
END $$;
ROLLBACK;
