-- test-setup: database/tests/helpers/buyer_email_fixture.sql
DO $$
DECLARE f jsonb:=pg_temp.buyer_fixture(); other jsonb:=pg_temp.buyer_fixture(); s text;
 actor uuid:=(f->>'actor')::uuid; oc bigint:=(f->>'occasion')::bigint; un bigint:=(f->>'unit')::bigint;
 org bigint:=(f->>'org')::bigint; bank bigint; draft jsonb:=jsonb_build_object('contentHash',repeat('a',64));
BEGIN
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 PERFORM assert_true(public.can_send_buyer_email(oc),'verified Unit manager with order read');
 PERFORM assert_false(public.can_send_buyer_email((other->>'occasion')::bigint),'other tenant');
 FOREACH s IN ARRAY ARRAY['unverified','pending','rejected','revoked'] LOOP
  UPDATE public.unit_legal_profiles SET status=s WHERE unit_id=un;
  PERFORM assert_false(public.can_send_buyer_email(oc),s);
  BEGIN PERFORM public.buyer_email_command(actor,oc,'preview',draft);
   RAISE EXCEPTION 'unverified preview accepted';
  EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL; END;
 END LOOP;
 UPDATE public.unit_legal_profiles SET status='verified',reviewed_organization_id=(other->>'org')::bigint WHERE unit_id=un;
 PERFORM assert_false(public.can_send_buyer_email(oc),'reviewed by another tenant');
 UPDATE public.unit_legal_profiles SET reviewed_organization_id=org WHERE unit_id=un;
 UPDATE public.occasion_users SET is_editor_order_view=false,is_editor_order=true,is_editor=true WHERE occasion=oc AND "user"=actor;
 PERFORM assert_false(public.can_send_buyer_email(oc),'order writer without explicit order read');
 UPDATE public.occasion_users SET is_editor_order_view=true WHERE occasion=oc AND "user"=actor;
 UPDATE public.unit_users SET is_manager=false WHERE unit=un AND "user"=actor;
 INSERT INTO public.organization_users(organization,"user",is_admin) VALUES(org,actor,true);
 PERFORM assert_false(public.can_send_buyer_email(oc),'tenant admin, editor and order writer are insufficient');
 UPDATE public.unit_users SET is_manager=true WHERE unit=un AND "user"=actor;
 INSERT INTO eshop.bank_accounts(title) VALUES('Isolated demo bank fixture') RETURNING id INTO bank;
 INSERT INTO public.demo_occasions(occasion,organization,demo_key,fixture_version,bank_account,sort_order,description,reference_at)
 VALUES((f->>'other')::bigint,org,'concert','buyer-email-test',bank,1,'Isolated fixture',now());
 PERFORM assert_false(public.can_send_buyer_email((f->>'other')::bigint),'demo occasion cannot send');
 PERFORM assert_false(public.can_send_buyer_email(oc),'other occasion in demo Unit cannot send');
 DELETE FROM public.demo_occasions WHERE occasion=(f->>'other')::bigint;
 -- Feature disable remains effective even for a currently verified manager.
 DELETE FROM public.buyer_email_activation WHERE organization=org;
 PERFORM assert_false(public.can_send_buyer_email(oc),'tenant disabled');
 DELETE FROM public.unit_legal_profiles WHERE unit_id=un;
 INSERT INTO public.buyer_email_activation VALUES(org);
 PERFORM assert_false(public.can_send_buyer_email(oc),'missing legal profile');
 PERFORM assert_true(to_regprocedure('public.enqueue_custom_email_for_actor_v1(uuid,text,jsonb,text,jsonb,text,text,text,timestamptz)') IS NULL,'legacy producer removed');
 PERFORM assert_true(to_regprocedure('public.can_send_custom_email(bigint)') IS NULL,'legacy checker removed');
 FOREACH s IN ARRAY ARRAY['anon','authenticated'] LOOP
  PERFORM assert_false(has_function_privilege(s,'public.buyer_email_command(uuid,bigint,text,jsonb)','EXECUTE'),'service-only command');
  PERFORM assert_false(has_function_privilege(s,'public.get_buyer_email_render_context(uuid,uuid)','EXECUTE'),'service-only renderer');
  PERFORM assert_false(has_table_privilege(s,'public.buyer_email_batches','SELECT'),'private batches');
  PERFORM assert_false(has_table_privilege(s,'public.buyer_email_sources','SELECT'),'private sources');
 END LOOP;
END $$;
