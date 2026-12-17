DO $$
DECLARE signature text:='public.request_cancellation_invoice_reconciliation(text)';
BEGIN
 ASSERT NOT has_function_privilege('anon',signature,'EXECUTE');
 ASSERT NOT has_function_privilege('authenticated',signature,'EXECUTE');
 ASSERT has_function_privilege('service_role',signature,'EXECUTE');
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 BEGIN
  PERFORM public.request_cancellation_invoice_reconciliation('https://example.invalid');
  RAISE EXCEPTION 'A user JWT must not wake the invoice worker';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 BEGIN
  PERFORM public.request_cancellation_invoice_reconciliation('https://example.invalid/path');
  RAISE EXCEPTION 'Expected an HTTPS origin without a path';
 EXCEPTION WHEN raise_exception THEN ASSERT SQLERRM='PAYMENT_RECOVERY_ORIGIN_INVALID'; END;
 ASSERT NOT public.request_cancellation_invoice_reconciliation('https://example.invalid');
 PERFORM set_config('request.jwt.claim.role','',true);
END $$;

UPDATE public.email_capacity SET paused=true,worker_url=NULL;
DO $$
DECLARE actor uuid; other_actor uuid; org bigint; other_org bigint; un bigint; sibling_unit bigint; other_unit bigint; oc bigint;
 ord bigint; v_command uuid:=gen_random_uuid(); payment bigint; rules jsonb; second jsonb;
 candidate jsonb; invalid_bands jsonb; profile text; form_id bigint; new_link text;
 p jsonb; result jsonb; input jsonb; start_at timestamptz;
 backfill_from date; backfill_order bigint; backfill_ticket bigint; backfill_product bigint;
 legacy_orders bigint[]:='{}'; fixture_index int; booking_time timestamptz; unit_profile uuid;
 invoice_order bigint; invoice_payment bigint; checkout uuid; case_id uuid; job jsonb;
BEGIN
 PERFORM public.create_user_for_test('settlement-manager','settlement-manager@example.invalid');
 actor:=public.get_user_id('settlement-manager');
 PERFORM public.create_user_for_test('settlement-other','settlement-other@example.invalid');
 other_actor:=public.get_user_id('settlement-other');
 INSERT INTO public.organizations(title) VALUES('Hvězda Mořská') RETURNING id INTO org;
 INSERT INTO public.organizations(title) VALUES('Studio keramiky') RETURNING id INTO other_org;
 UPDATE public.user_info SET organization=org WHERE id=actor;
 UPDATE public.user_info SET organization=other_org WHERE id=other_actor;
 INSERT INTO public.units(title,organization) VALUES('Hvězda Mořská',org) RETURNING id INTO un;
 INSERT INTO public.units(title,organization) VALUES('Druhý turnus',org) RETURNING id INTO sibling_unit;
 INSERT INTO public.units(title,organization) VALUES('Studio keramiky',other_org) RETURNING id INTO other_unit;
 INSERT INTO public.unit_users(unit,"user",is_manager,is_editor) VALUES(un,actor,true,true),(sibling_unit,actor,true,true),(other_unit,other_actor,true,true);
 INSERT INTO public.organization_users(organization,"user",is_admin) VALUES(org,actor,true);
 start_at:=((now() AT TIME ZONE 'Europe/Prague')::date + interval '30 days 18 hours') AT TIME ZONE 'Europe/Prague';
 INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time)
 VALUES('Silvestrovská pouť',org,un,gen_random_uuid()::text,start_at,start_at+interval '1 day') RETURNING id INTO oc;
 INSERT INTO public.occasion_users(occasion,"user",is_editor_order,is_editor_order_view) VALUES(oc,actor,true,true);
 INSERT INTO eshop.payment_info(amount,payment_method,currency_code) VALUES(4500,'bank','CZK') RETURNING id INTO payment;
 INSERT INTO eshop.orders(order_sequence,order_symbol,occasion,state,price,currency_code,data,payment_info)
 VALUES(public.next_order_sequence(oc),public.generate_order_symbol(),oc,'ordered',4500,'CZK','{"email":"buyer@example.invalid"}',payment)
 RETURNING id INTO ord;

 rules:='{"name":"Podmínky zájezdů","timezone":"Europe/Prague","scope":"unit","formIds":[],"basis":"gross",
 "currency":"CZK","startSource":"occasion","dueDays":14,"fallbackDays":3,
 "reasons":{"withdrawal":"bands","cancelled_by_organizer":"zero","no_show":"review","transport":"review"},"reasonLabels":{"transport":"Změna dopravy"},
 "bands":[{"from":31,"to":60,"method":"percent","value":20},{"from":15,"to":30,"method":"percent","value":50},
 {"from":0,"to":14,"method":"percent","value":100}]}';
 second:='{"name":"Workshop","timezone":"Europe/Prague","scope":"unit","formIds":[],"basis":"net",
 "currency":"EUR","startSource":"occasion","dueDays":7,"fallbackDays":0,
 "reasons":{"withdrawal":"bands"},
 "bands":[{"from":7,"to":1000,"method":"zero"},{"from":0,"to":6,"method":"fixed","value":15,"currency":"EUR","per":"ticket"}]}';
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 SET LOCAL ROLE authenticated;
 BEGIN
  PERFORM public.publish_cancellation_policy(NULL,0,now(),rules);
  RAISE EXCEPTION 'policy without a unit was allowed';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 ASSERT public.save_cancellation_policy_draft(un,0,now(),rules,0)->>'draftVersion'='1';
 ASSERT public.get_cancellation_policy(un)->'rules'='null';
 PERFORM public.rename_cancellation_policy(un,'00000000-0000-0000-0000-000000000000','Podmínky poutí');
 ASSERT public.get_cancellation_policy(un)->>'displayName'='Podmínky poutí';
 ASSERT public.get_cancellation_policy(un)->>'draftVersion'='1';
 ASSERT public.get_cancellation_policy(sibling_unit)->>'draftVersion'='0';
 ASSERT public.publish_cancellation_policy(un,0,now(),rules,1)->>'version'='1';
 ASSERT public.get_cancellation_policy(un)->>'draftVersion'='0';
 ASSERT public.get_cancellation_policy(sibling_unit)->>'version'='0';
 ASSERT public.publish_cancellation_policy(sibling_unit,0,now(),second)->>'version'='1';
 ASSERT public.get_cancellation_policy(sibling_unit)->'rules'->>'name'='Workshop';
 ASSERT public.get_cancellation_policy(un)->'rules'->>'name'='Podmínky zájezdů';
 unit_profile:=(public.get_cancellation_policy(un)->>'profile')::uuid;
 ASSERT public.get_cancellation_policy(un)->>'displayName'='Podmínky poutí';
 PERFORM public.rename_cancellation_policy(un,unit_profile,'Storno poutí');
 ASSERT public.get_cancellation_policy(un)->>'displayName'='Storno poutí';
 ASSERT public.get_cancellation_policy(un)->'profiles'->0->>'name'='Storno poutí';
 ASSERT public.get_cancellation_policy(un)->>'version'='1';
 ASSERT public.get_cancellation_policy(un)->>'draftVersion'='0';
 ASSERT public.get_cancellation_policy(un)->'rules'->>'name'='Podmínky zájezdů';
 BEGIN
  PERFORM public.rename_cancellation_policy(other_unit,unit_profile,'Cizí podmínky');
  RAISE EXCEPTION 'cross-tenant rename allowed';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
  PERFORM public.publish_cancellation_policy(other_unit,0,now(),rules);
  RAISE EXCEPTION 'cross-tenant publish allowed';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 PERFORM set_config('request.jwt.claim.sub',other_actor::text,true);
 ASSERT public.publish_cancellation_policy(other_unit,0,now(),second)->>'version'='1';
 p:=public.simulate_cancellation_policy(other_unit,second,start_at,start_at-interval '6 days','withdrawal',
  ARRAY[1,2]::bigint[],'[{"currency":"EUR","gross":40,"net":40}]','[]');
 ASSERT (p->>'fee')::numeric=30,p::text;
 p:=public.simulate_cancellation_policy(other_unit,second,start_at,start_at-interval '7 days','withdrawal',
  ARRAY[1,2]::bigint[],'[{"currency":"EUR","gross":40,"net":40}]','[]');
 ASSERT (p->>'fee')::numeric=0,p::text;
 RESET ROLE;
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 INSERT INTO eshop.cancellation_contracts(order_id,policy_id,starts_at,lines,evidence)
 SELECT ord,id,start_at,'[]','fixture' FROM eshop.cancellation_policies WHERE unit_id=un;

 -- The mode comes from the order's booked policy, and model-only previews
 -- may display a calculation even when a staff member supplies an override.
 UPDATE eshop.cancellation_policies cp SET rules=cp.rules || '{"simulationOnly":true}'::jsonb
 WHERE id=(SELECT ct.policy_id FROM eshop.cancellation_contracts ct WHERE ct.order_id=ord);
 SET LOCAL ROLE authenticated;
 ASSERT public.get_cancellation_context(ord)->'simulationOnly'='true'::jsonb;
 input:=jsonb_build_object('reason','withdrawal','effectiveAt',now(),'fee',50);
 p:=public.preview_cancellation_settlement(ord,input);
 ASSERT p->>'status'='review' AND p->'confirmedFee'='null'::jsonb,p::text;

 RESET ROLE;
 UPDATE eshop.cancellation_policies cp SET rules=cp.rules-'simulationOnly'
 WHERE id=(SELECT ct.policy_id FROM eshop.cancellation_contracts ct WHERE ct.order_id=ord);
 SET LOCAL ROLE authenticated;
 ASSERT public.get_cancellation_context(ord)->'simulationOnly'='false'::jsonb;
 BEGIN
  PERFORM public.storno_order_client_sync_v1(ord,gen_random_uuid());
  RAISE EXCEPTION 'legacy cancellation bypassed the settlement';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL; END;
 input:=jsonb_build_object('reason','withdrawal','effectiveAt',now(),'fee',50);
 p:=public.preview_cancellation_settlement(ord,input);
 ASSERT (p->>'confirmedFee')::numeric=50,p::text;
 result:=public.confirm_cancellation_settlement(ord,input,p->>'fingerprint',v_command);
 ASSERT (result->>'balance')::numeric=50,result::text;
 ASSERT (public.confirm_cancellation_settlement(ord,input,p->>'fingerprint',v_command)->>'replayed')::boolean;
 RESET ROLE;
 ASSERT (SELECT state='storno' FROM eshop.orders WHERE id=ord);
 ASSERT (SELECT count(*)=1 FROM public.email_messages WHERE order_id=ord AND message_kind='order_storno');
 ASSERT (SELECT (data#>>'{cancellationSettlement,balance}')::numeric=50 FROM public.email_messages WHERE order_id=ord);
 ASSERT (SELECT note IS NULL AND (calculation->>'balance')::numeric=0 AND confirmed_fee=50
         FROM eshop.cancellation_revisions WHERE command_id=v_command);

 -- A full unpaid Fakturoid cancellation waits for verified retirement before customer delivery.
 UPDATE eshop.cancellation_policies cp SET rules=cp.rules||'{"unpaidReservationFree":true}'
 WHERE unit_id=un;
 INSERT INTO eshop.external_services(unit,type,data) VALUES(un,'FAKTUROID','{"slug":"fixture","subject_id":1,"cancellation_collection_enabled":true}');
 FOR fixture_index IN 1..4 LOOP
  IF fixture_index=4 THEN
   UPDATE eshop.external_services SET data=data-'cancellation_collection_enabled' WHERE unit=un AND type='FAKTUROID';
  END IF;
  checkout:=gen_random_uuid();
  case_id:=gen_random_uuid();
  INSERT INTO eshop.payment_info(amount,payment_method,currency_code,variable_symbol,deadline)
   VALUES(1000,'bank','CZK',70000+fixture_index,now()-interval '1 hour') RETURNING id INTO invoice_payment;
  INSERT INTO eshop.orders(order_sequence,order_symbol,occasion,state,price,currency_code,data,payment_info)
   VALUES(public.next_order_sequence(oc),public.generate_order_symbol(),oc,'ordered',1000,'CZK',
    '{"email":"invoice-test@example.invalid"}',invoice_payment) RETURNING id INTO invoice_order;
  INSERT INTO eshop.cancellation_contracts(order_id,policy_id,starts_at,lines,evidence)
   SELECT invoice_order,id,start_at,'[]','fixture' FROM eshop.cancellation_policies WHERE unit_id=un;
  IF fixture_index<3 THEN
   INSERT INTO public.email_messages(target_time,code,organization,occasion,unit,order_id,message_kind,dedupe_key,input_hash,recipient,data)
   VALUES(now(),'TICKET_ORDER_CONFIRMATION',org,oc,un,invoice_order,'order_confirmation',
    checkout::text,checkout::text,'invoice-test@example.invalid',jsonb_build_object('command_id',checkout));
  END IF;
  PERFORM set_config('request.jwt.claim.role','authenticated',true);
  SET LOCAL ROLE authenticated;
  input:=jsonb_build_object('reason','withdrawal','effectiveAt',now());
  IF fixture_index=1 THEN
   RESET ROLE;
   UPDATE eshop.payment_info SET paid=100 WHERE id=invoice_payment;
   SET LOCAL ROLE authenticated;
   p:=public.preview_cancellation_settlement(invoice_order,input);
   ASSERT p->'unpaidReservation' IS NULL,p::text;
   RESET ROLE;
   UPDATE eshop.payment_info SET paid=0 WHERE id=invoice_payment;
   SET LOCAL ROLE authenticated;
  ELSE
   input:=input||jsonb_build_object('fee',CASE WHEN fixture_index>=3 THEN 50 ELSE 0 END);
  END IF;
  p:=public.preview_cancellation_settlement(invoice_order,input);
  IF fixture_index=1 THEN
   ASSERT p->'unpaidReservation'='true' AND (p->>'confirmedFee')::numeric=0
     AND p->'collectionAmount'='null',p::text;
  END IF;
  ASSERT (p->>'prepareInvoice')::boolean=(fixture_index<3),p::text;
  result:=public.confirm_cancellation_settlement(invoice_order,input,p->>'fingerprint',case_id);
  IF fixture_index=4 THEN
   ASSERT p->>'invoiceWaitsForAccounting'='false' AND result#>>'{email,message_id}' IS NOT NULL,result::text;
   RESET ROLE;
   ASSERT NOT EXISTS(SELECT 1 FROM eshop.cancellation_invoice_preparations i WHERE i.case_id=(result->>'caseId')::uuid);
   CONTINUE;
  END IF;
  ASSERT result#>>'{email,reason}'='invoice_preparation',result::text;
  ASSERT (public.confirm_cancellation_settlement(invoice_order,input,p->>'fingerprint',case_id)->>'replayed')::boolean;
  RESET ROLE;
  ASSERT NOT EXISTS(SELECT 1 FROM public.email_messages WHERE order_id=invoice_order AND message_kind='order_storno');
  PERFORM set_config('request.jwt.claim.role','service_role',true);
  job:=public.claim_cancellation_invoice_preparation();
  -- Either the only preparation is leased or it waits for accounting.
  ASSERT NOT public.request_cancellation_invoice_reconciliation('https://example.invalid');
  IF fixture_index=3 THEN
   ASSERT job IS NULL,'Accounting confirmation must precede provider work';
  ELSE
   ASSERT job->>'caseId'=case_id::text AND job->>'checkoutCommand'=checkout::text,job::text;
   ASSERT public.claim_cancellation_invoice_preparation() IS NULL;
   ASSERT NOT public.advance_cancellation_invoice_preparation(case_id,1,gen_random_uuid(),'cancel',20);
   IF fixture_index=2 THEN UPDATE eshop.payment_info SET paid=100 WHERE id=invoice_payment; END IF;
   ASSERT public.advance_cancellation_invoice_preparation(case_id,1,(job->>'token')::uuid,'cancel',20)=(fixture_index=1);
   IF fixture_index=1 THEN
    ASSERT NOT public.advance_cancellation_invoice_preparation(case_id,1,(job->>'token')::uuid,'cancel',20);
    ASSERT public.advance_cancellation_invoice_preparation(case_id,1,(job->>'token')::uuid,'ready');
    ASSERT (SELECT count(*)=1 FROM public.email_messages WHERE order_id=invoice_order AND message_kind='order_storno');
   ELSE
    ASSERT NOT EXISTS(SELECT 1 FROM public.email_messages WHERE order_id=invoice_order AND message_kind='order_storno');
    ASSERT EXISTS(SELECT 1 FROM eshop.cancellation_invoice_preparations i WHERE i.case_id=(job->>'caseId')::uuid AND i.reason='payment_received');
   END IF;
  END IF;
 END LOOP;
 UPDATE eshop.cancellation_policies cp SET rules=cp.rules-'unpaidReservationFree' WHERE unit_id=un;
 DELETE FROM eshop.external_services WHERE unit=un AND type='FAKTUROID';
 PERFORM set_config('request.jwt.claim.role','authenticated',true);

 -- Published, draft and scheduled profiles have independent identities.
 INSERT INTO public.forms(occasion,title,link) VALUES(oc,'Registrace',gen_random_uuid()::text)
 RETURNING id INTO form_id;
 SET LOCAL ROLE authenticated;
 p:=public.get_cancellation_policy(un);
 ASSERT p#>>'{forms,0,formLabel}'='Registrace' AND (p#>>'{forms,0,occasionId}')::bigint=oc;
 ASSERT (p#>>'{forms,0,startsAt}')::timestamptz=start_at AND (p#>>'{forms,0,canOpenEditor}')::boolean;
 ASSERT p#>>ARRAY['currentByForm',form_id::text,'scope']='unit';
 ASSERT public.get_cancellation_policy(sibling_unit)->'forms'='[]'::jsonb;
 ASSERT public.get_cancellation_context(ord)#>>'{reasonLabels,transport}'='Změna dopravy';
 candidate:=rules||jsonb_build_object('profileId','00000000-0000-0000-0000-000000000000',
   'name','Silvestrovská pouť','scope','forms','formIds',jsonb_build_array(form_id),
   'bands',rules->'bands'||'[{"from":61,"to":null,"method":"zero"}]'::jsonb);
 BEGIN
  PERFORM public.preview_cancellation_policy_publication(other_unit,now(),candidate);
  RAISE EXCEPTION 'cross-tenant preview allowed';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
  PERFORM public.preview_cancellation_policy_publication(sibling_unit,now(),candidate);
  RAISE EXCEPTION 'foreign form accepted';
 EXCEPTION WHEN invalid_parameter_value THEN ASSERT SQLERRM='CANCELLATION_SCOPE_INVALID'; END;
 FOR invalid_bands IN SELECT value FROM jsonb_array_elements('[
  [{"from":15,"to":30,"method":"review"},{"from":30,"to":null,"method":"zero"}],
  [{"from":0,"to":null,"method":"zero"},{"from":61,"to":null,"method":"review"}],
  [{"from":0,"to":14,"method":"zero"},{"from":14,"to":30,"method":"review"}]
 ]') LOOP
  BEGIN
   PERFORM public.save_cancellation_policy_draft(un,1,now(),candidate||jsonb_build_object('bands',invalid_bands),0);
   RAISE EXCEPTION 'overlapping draft accepted';
  EXCEPTION WHEN invalid_parameter_value THEN ASSERT SQLERRM='CANCELLATION_BANDS_OVERLAP'; END;
  BEGIN
   PERFORM public.publish_cancellation_policy(un,1,now(),candidate||jsonb_build_object('bands',invalid_bands));
   RAISE EXCEPTION 'overlapping publication accepted';
  EXCEPTION WHEN invalid_parameter_value THEN ASSERT SQLERRM='CANCELLATION_BANDS_OVERLAP'; END;
 END LOOP;
 BEGIN
  PERFORM public.save_cancellation_policy_draft(un,1,now(),candidate||'{"bands":[{"from":0,"method":"zero"}]}',0);
  RAISE EXCEPTION 'missing upper bound accepted as explicit null';
 EXCEPTION WHEN invalid_parameter_value THEN ASSERT SQLERRM='CANCELLATION_BAND_INVALID'; END;
 p:=public.simulate_cancellation_policy(un,candidate,start_at,start_at-interval '100000 days','withdrawal',
  ARRAY[1]::bigint[],'[{"currency":"CZK","gross":100,"net":85}]','[]');
 ASSERT (p->>'fee')::numeric=0,p::text;
 p:=public.simulate_cancellation_policy(un,jsonb_set(candidate,'{bands,3,to}','99999'),start_at,
  start_at-interval '100000 days','withdrawal',ARRAY[1]::bigint[],'[{"currency":"CZK","gross":100,"net":85}]','[]');
 ASSERT p->>'status'='review',p::text;
 p:=public.preview_cancellation_policy_publication(un,now(),candidate);
 ASSERT p->>'confirmation' IS NULL AND p#>>'{assignments,0,before,scope}'='unit'
   AND p#>>'{assignments,0,after,name}'='Silvestrovská pouť';
 p:=public.publish_cancellation_policy(un,1,now(),candidate);
 profile:=p->>'profile';
 ASSERT p#>>ARRAY['currentByForm',form_id::text,'profile']=profile;
 p:=public.publish_cancellation_policy(un,2,now()+interval '2 days',candidate||
   jsonb_build_object('profileId',profile,'name','Od středy'));
 ASSERT p->>'effectiveVersion'='2' AND p->>'profileVersion'='3' AND p#>>'{scheduled,0,version}'='3';
 ASSERT p#>>'{effectiveRules,name}'='Silvestrovská pouť' AND p#>>ARRAY['currentByForm',form_id::text,'version']='2';
 candidate:=candidate||'{"name":"Jiná pravidla"}';
 p:=public.save_cancellation_policy_draft(un,3,now(),candidate,0);
 ASSERT p->>'draftVersion'='1' AND p->>'effectiveVersion' IS NULL;
 ASSERT EXISTS(SELECT 1 FROM jsonb_array_elements(p->'profiles') pr WHERE pr->>'draftVersion'='1');
 p:=public.preview_cancellation_policy_publication(un,now(),candidate);
 ASSERT p#>>'{assignments,0,before,version}'='2' AND p#>>'{assignments,0,transitionAt}' IS NULL;
 ASSERT p#>>'{assignments,1,before,version}'='3' AND p#>>'{assignments,1,conflict}'='true';
 ASSERT (p#>>'{assignments,1,transitionAt}')::timestamptz=now()+interval '2 days';
 p:=public.preview_cancellation_policy_publication(un,now()+interval '3 days',candidate);
 ASSERT p#>>'{assignments,0,before,version}'='3' AND p#>>'{assignments,0,conflict}'='true';
 ASSERT p->>'confirmation' IS NOT NULL;
 BEGIN
  PERFORM public.publish_cancellation_policy(un,3,now()+interval '3 days',candidate,1);
  RAISE EXCEPTION 'takeover without approval';
 EXCEPTION WHEN invalid_parameter_value THEN ASSERT SQLERRM='CANCELLATION_ASSIGNMENT_CONFLICT'; END;
 candidate:=candidate||jsonb_build_object('assignmentConfirmation',p->>'confirmation');
 BEGIN
  PERFORM public.publish_cancellation_policy(un,3,now(),candidate,1);
  RAISE EXCEPTION 'stale assignment confirmation reused for earlier effective date';
 EXCEPTION WHEN invalid_parameter_value THEN ASSERT SQLERRM='CANCELLATION_ASSIGNMENT_CONFLICT'; END;
 p:=public.publish_cancellation_policy(un,3,now()+interval '3 days',candidate,1);
 ASSERT p->>'profileVersion'='4' AND NOT (p->'rules' ? 'assignmentConfirmation');
 BEGIN
  PERFORM public.publish_cancellation_policy(un,3,now()+interval '3 days',candidate,1);
  RAISE EXCEPTION 'concurrent publishing conflict not caught';
 EXCEPTION WHEN serialization_failure THEN ASSERT SQLERRM='CANCELLATION_POLICY_CHANGED'; END;
 -- The current owner has no immediate conflict, but would displace a scheduled takeover.
 candidate:=(candidate-'assignmentConfirmation')||jsonb_build_object('profileId',profile);
 p:=public.preview_cancellation_policy_publication(un,now(),candidate);
 ASSERT p#>>'{assignments,0,conflict}'='false' AND p#>>'{assignments,2,conflict}'='true';
 ASSERT p#>>'{assignments,2,before,version}'='4' AND p->>'confirmation' IS NOT NULL;
 BEGIN
  PERFORM public.publish_cancellation_policy(un,4,now(),candidate);
  RAISE EXCEPTION 'scheduled takeover silently displaced';
 EXCEPTION WHEN invalid_parameter_value THEN ASSERT SQLERRM='CANCELLATION_ASSIGNMENT_CONFLICT'; END;
 RESET ROLE;
 ASSERT (public.resolve_cancellation_policy_internal(un,form_id,now()+interval '3 days')).version=4;
 ASSERT (SELECT cp.version=1 FROM eshop.cancellation_contracts ct JOIN eshop.cancellation_policies cp
          ON cp.id=ct.policy_id WHERE ct.order_id=ord);
 UPDATE public.occasions SET start_time=start_at+interval '1 hour',link=gen_random_uuid()::text WHERE id=oc;
 UPDATE public.forms SET link=gen_random_uuid()::text WHERE id=form_id RETURNING link INTO new_link;
 SET LOCAL ROLE authenticated;
 p:=public.get_cancellation_policy(un);
 ASSERT p#>>'{forms,0,formLink}'=new_link AND (p#>>'{forms,0,startsAt}')::timestamptz=start_at+interval '1 hour';
 RESET ROLE;
 ASSERT (SELECT starts_at=start_at FROM eshop.cancellation_contracts WHERE order_id=ord);

 backfill_from:=(now() AT TIME ZONE 'Europe/Prague')::date-10;
 booking_time:=backfill_from::timestamp AT TIME ZONE 'Europe/Prague';
 INSERT INTO eshop.products(occasion,title,price,currency_code)
 VALUES(oc,'Historická rezervace',1000,'CZK') RETURNING id INTO backfill_product;
 SELECT profile_id INTO unit_profile FROM eshop.cancellation_policies WHERE unit_id=un AND version=1;
 FOR fixture_index IN 1..5 LOOP
  INSERT INTO eshop.orders(order_sequence,order_symbol,occasion,form,state,price,currency_code,created_at,data)
  VALUES(public.next_order_sequence(oc),public.generate_order_symbol(),oc,
   CASE WHEN fixture_index<>5 THEN form_id END,CASE WHEN fixture_index=3 THEN 'storno' ELSE 'ordered' END,1000,'CZK',
   CASE WHEN fixture_index=4 THEN booking_time-interval '1 second' ELSE booking_time END,'{}')
  RETURNING id INTO backfill_order;
  legacy_orders:=array_append(legacy_orders,backfill_order);
  INSERT INTO eshop.tickets(occasion,state)
  VALUES(oc,CASE WHEN fixture_index=3 THEN 'storno' ELSE 'ordered' END)
  RETURNING id INTO backfill_ticket;
  INSERT INTO eshop.order_product_ticket("order",ticket,product,base_price,net_price)
  VALUES(backfill_order,backfill_ticket,backfill_product,
   CASE WHEN fixture_index=2 THEN NULL ELSE 1000 END,1000);
 END LOOP;

 SET LOCAL ROLE authenticated;
 BEGIN
  PERFORM public.preview_cancellation_policy_backfill(other_unit,profile::uuid,2,backfill_from);
  RAISE EXCEPTION 'cross-tenant backfill preview allowed';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 p:=public.preview_cancellation_policy_backfill(un,profile::uuid,2,backfill_from);
 ASSERT p->>'eligible'='2' AND p->>'needsReview'='1' AND p->>'skipped'='1',p::text;
 BEGIN
  PERFORM public.apply_cancellation_policy_backfill(un,profile::uuid,2,backfill_from,
   'Doložená verze podmínek',repeat('0',64));
  RAISE EXCEPTION 'backfill accepted a stale preview';
 EXCEPTION WHEN serialization_failure THEN ASSERT SQLERRM='CANCELLATION_BACKFILL_CHANGED'; END;
 result:=public.apply_cancellation_policy_backfill(un,profile::uuid,2,backfill_from,
   'Doložená verze podmínek',p->>'confirmation');
 ASSERT result->>'applied'='2' AND result->>'needsReview'='1',result::text;
 ASSERT public.get_cancellation_context(legacy_orders[1])->>'configured'='true';
 ASSERT public.get_cancellation_context(legacy_orders[1])->>'contractEvidenceNeeded'='false';
 ASSERT public.get_cancellation_context(legacy_orders[2])->>'contractEvidenceNeeded'='true';
 ASSERT public.get_cancellation_context(legacy_orders[2])->'contractDocuments' @>
   '[{"source":"backfill","reference":"Doložená verze podmínek","version":2}]'::jsonb;
 ASSERT public.get_cancellation_context(legacy_orders[4])->>'contractEvidenceNeeded'='false';
 ASSERT public.get_cancellation_context(legacy_orders[4])->'contractDocuments'='[]'::jsonb;
 BEGIN
  PERFORM public.record_cancellation_contract_document(legacy_orders[2],0,start_at,'[]','missing');
  RAISE EXCEPTION 'accepted an unavailable contract document';
 EXCEPTION WHEN invalid_parameter_value THEN ASSERT SQLERRM='CANCELLATION_CONTRACT_DOCUMENT_UNAVAILABLE'; END;
 PERFORM public.record_cancellation_contract_document(legacy_orders[2],0,start_at,
   jsonb_build_array(jsonb_build_object('ticket',(public.get_cancellation_context(legacy_orders[2])#>>'{contractTickets,0,id}')::bigint,
     'gross',1000,'net',1000,'currency','CZK','discounts','[]'::jsonb)),'backfill');
 ASSERT public.get_cancellation_context(legacy_orders[2])->>'contractEvidenceNeeded'='false';
 p:=public.preview_cancellation_policy_backfill(un,profile::uuid,2,backfill_from);
 ASSERT p->>'eligible'='0' AND p->>'skipped'='3',p::text;
 p:=public.preview_cancellation_policy_backfill(un,unit_profile,1,backfill_from);
 ASSERT p->>'eligible'='1' AND p->>'needsReview'='0',p::text;
 RESET ROLE;
 ASSERT (SELECT cp.version=2 AND NOT ct.incomplete
   AND ct.evidence::jsonb->>'source'='existing_agreed_terms'
   AND ct.evidence::jsonb->>'author'=actor::text
   FROM eshop.cancellation_contracts ct JOIN eshop.cancellation_policies cp ON cp.id=ct.policy_id
   WHERE ct.order_id=legacy_orders[1]);
 ASSERT (SELECT ct.incomplete FROM eshop.cancellation_contracts ct WHERE ct.order_id=legacy_orders[2]);
 ASSERT NOT EXISTS(SELECT 1 FROM eshop.cancellation_contracts WHERE order_id=ANY(legacy_orders[3:4]));
 ASSERT NOT EXISTS(SELECT 1 FROM eshop.cancellation_cases WHERE order_id=ANY(legacy_orders));
 ASSERT NOT EXISTS(SELECT 1 FROM public.email_messages WHERE order_id=ANY(legacy_orders));

 -- Context assignments retain their parent dynamically, including for future forms.
 DECLARE event_rules jsonb; form_rules jsonb; new_form bigint; new_order bigint;
         another_oc bigint; another_form bigint; legacy_count int;
 BEGIN
  INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time)
  VALUES('Víkendový pobyt',org,un,gen_random_uuid()::text,start_at,start_at+interval '1 day') RETURNING id INTO another_oc;
  INSERT INTO public.forms(occasion,title,link) VALUES(another_oc,'Přihláška',gen_random_uuid()::text) RETURNING id INTO another_form;
  SET LOCAL ROLE authenticated;
  legacy_count:=jsonb_array_length(public.get_cancellation_policy(un)->'profiles');
  BEGIN
   PERFORM public.get_cancellation_policy_context(sibling_unit,oc);
   RAISE EXCEPTION 'mismatched Unit allowed';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN
   PERFORM public.get_cancellation_policy_context(un,oc,another_form);
   RAISE EXCEPTION 'mismatched form allowed';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM set_config('request.jwt.claim.sub',other_actor::text,true);
  BEGIN
   PERFORM public.get_cancellation_policy_context(NULL,oc);
   RAISE EXCEPTION 'foreign user allowed';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM set_config('request.jwt.claim.sub',actor::text,true);
  p:=public.get_cancellation_policy_context(NULL,oc);
  ASSERT p->>'mode'='inherit' AND p#>>'{current,source}'='unit' AND p->'profiles'='[]'::jsonb;
  ASSERT jsonb_array_length(p->'forms')=1 AND (p->>'unit')::bigint=un;
  event_rules:=rules||jsonb_build_object('profileId',p->>'profile','scope','occasion','occasionId',oc,'name','Podmínky pouti');
  p:=public.save_cancellation_policy_draft(un,4,now(),event_rules,0);
  ASSERT p->>'draftVersion'='1' AND p->>'mode'='inherit';
  ASSERT public.get_cancellation_policy_context(un,another_oc)->>'draftVersion'='0';
  ASSERT public.get_cancellation_policy_context(un,oc,form_id)->>'draftVersion'='0';
  ASSERT jsonb_array_length(public.get_cancellation_policy(un)->'profiles')=legacy_count;
  BEGIN
   PERFORM public.publish_cancellation_policy(un,4,now(),event_rules||jsonb_build_object('occasionId',another_oc),1);
   RAISE EXCEPTION 'profile retargeted to sibling occasion';
  EXCEPTION WHEN invalid_parameter_value THEN ASSERT SQLERRM='CANCELLATION_SCOPE_INVALID'; END;
  p:=public.publish_cancellation_policy(un,4,now(),event_rules,1);
  ASSERT p->>'mode'='own' AND p#>>'{current,source}'='occasion' AND p#>>'{inherited,source}'='unit';
  ASSERT public.get_cancellation_policy(un)->>'profileVersion'='4';
  ASSERT public.get_cancellation_policy(un,(p->>'profile')::uuid)->>'profileVersion' IS NULL;
  ASSERT public.get_cancellation_policy_context(un,another_oc,another_form)#>>'{current,source}'='unit';
  p:=public.preview_cancellation_policy_backfill(un,(event_rules->>'profileId')::uuid,5,backfill_from);
  ASSERT p->>'eligible'='1',p::text;
  p:=public.preview_cancellation_policy_backfill(un,unit_profile,1,backfill_from);
  ASSERT p->>'eligible'='0',p::text;
  p:=public.get_cancellation_policy_context(un,oc,form_id);
  ASSERT p->>'mode'='own' AND p#>>'{current,version}'='2' AND p#>>'{inherited,version}'='5';
  ASSERT p#>>'{transitions,0,current,version}'='3' AND NOT (p->'currentRules' ? 'formIds');
  RESET ROLE;
  INSERT INTO public.forms(occasion,title,link) VALUES(oc,'Dobrovolníci',gen_random_uuid()::text) RETURNING id INTO new_form;
  INSERT INTO eshop.orders(order_sequence,order_symbol,occasion,state,price,currency_code,data)
  VALUES(public.next_order_sequence(oc),public.generate_order_symbol(),oc,'ordered',0,'CZK','{}') RETURNING id INTO new_order;
  PERFORM public.capture_cancellation_contract_internal(new_order,now());
  ASSERT (SELECT cp.version=5 FROM eshop.cancellation_contracts ct JOIN eshop.cancellation_policies cp
          ON cp.id=ct.policy_id WHERE ct.order_id=new_order);
  SET LOCAL ROLE authenticated;
  p:=public.get_cancellation_policy_context(un,oc,new_form);
  ASSERT p->>'mode'='inherit' AND p#>>'{current,source}'='occasion' AND jsonb_array_length(p->'forms')=1;
  form_rules:=rules||jsonb_build_object('profileId',p->>'profile','scope','disabled','occasionId',oc,'formIds',jsonb_build_array(new_form));
  p:=public.preview_cancellation_policy_publication(un,now(),form_rules);
  ASSERT jsonb_array_length(p->'assignments')=1 AND p#>>'{assignments,0,after,scope}'='disabled';
  p:=public.publish_cancellation_policy(un,5,now(),form_rules);
  ASSERT p->>'mode'='disabled' AND p#>>'{current,source}'='form';
  RESET ROLE;
  ASSERT (public.resolve_cancellation_policy_internal(un,new_form,now())).id IS NULL;
  SET LOCAL ROLE authenticated;
  p:=public.publish_cancellation_policy(un,6,now(),form_rules||'{"scope":"forms"}');
  ASSERT p->>'mode'='own' AND p#>>'{current,version}'='7';
  p:=public.publish_cancellation_policy(un,7,now(),form_rules||'{"scope":"inherit"}');
  ASSERT p->>'mode'='inherit' AND p#>>'{current,version}'='5';
  p:=public.publish_cancellation_policy(un,8,now(),event_rules||'{"scope":"disabled"}');
  ASSERT p->>'mode'='disabled' AND p#>>'{current,source}'='occasion';
  ASSERT public.get_cancellation_policy_context(un,oc,new_form)#>>'{current,scope}'='disabled';
  ASSERT public.get_cancellation_policy_context(un,another_oc,another_form)#>>'{current,scope}'='unit';
  p:=public.publish_cancellation_policy(un,9,now()+interval '1 day',event_rules||'{"scope":"inherit"}');
  ASSERT p->>'mode'='disabled' AND p#>>'{transitions,0,current,source}'='unit';
  p:=public.get_cancellation_policy_context(un,oc,form_id);
  form_rules:=form_rules||jsonb_build_object('profileId',p->>'profile','scope','inherit','formIds',jsonb_build_array(form_id));
  p:=public.preview_cancellation_policy_publication(un,now(),form_rules);
  ASSERT p->>'confirmation' IS NOT NULL AND p#>>'{assignments,0,after,source}'='occasion';
  p:=public.publish_cancellation_policy(un,10,now(),form_rules||jsonb_build_object('assignmentConfirmation',p->>'confirmation'));
  ASSERT p->>'mode'='inherit' AND p#>>'{current,scope}'='disabled';
  ASSERT p#>>'{organizer,source}'='unit';
  BEGIN
   PERFORM public.preview_cancellation_policy_publication(un,now(),event_rules||'{"scope":"inherit","inheritFrom":"unit"}');
   RAISE EXCEPTION 'event accepted form-only organizer inheritance';
  EXCEPTION WHEN invalid_parameter_value THEN ASSERT SQLERRM='CANCELLATION_RULES_INVALID'; END;

  form_rules:=form_rules||'{"inheritFrom":"unit"}';
  p:=public.preview_cancellation_policy_publication(un,now(),form_rules);
  ASSERT p#>>'{assignments,0,before,scope}'='disabled' AND p#>>'{assignments,0,after,source}'='unit';
  p:=public.publish_cancellation_policy(un,11,now(),form_rules);
  ASSERT p->>'mode'='inherit' AND p#>>'{effectiveRules,inheritFrom}'='unit';
  ASSERT p#>>'{current,source}'='unit' AND p#>>'{inherited,scope}'='disabled';
  ASSERT public.get_cancellation_policy_context(un,oc,new_form)#>>'{current,scope}'='disabled';
  RESET ROLE;
  ASSERT (public.resolve_cancellation_policy_internal(un,form_id,now()+interval '4 days')).version=1;
  PERFORM public.capture_cancellation_contract_internal(new_order,now()+interval '4 days');
  ASSERT (SELECT cp.version=5 FROM eshop.cancellation_contracts ct JOIN eshop.cancellation_policies cp
          ON cp.id=ct.policy_id WHERE ct.order_id=new_order);
 END;
END $$;

DO $$
DECLARE rules jsonb; lines jsonb; moves jsonb; p jsonb; boundary record;
 starts constant timestamptz:='2026-04-06 18:00+02'; effective timestamptz;
BEGIN
 rules:='{"timezone":"Europe/Prague","basis":"gross","currency":"CZK","fallbackDays":3,
  "reasons":{"withdrawal":"bands"},"bands":[{"from":31,"to":60,"method":"percent","value":20},
  {"from":15,"to":30,"method":"percent","value":50},{"from":0,"to":14,"method":"percent","value":100}]}';
 lines:='[{"currency":"CZK","gross":4500,"net":4500},{"currency":"EUR","gross":170,"net":170}]';
 moves:='[{"currency":"CZK","amount":4500,"kind":"income"}]';
 FOR boundary IN SELECT * FROM (VALUES (60,1750),(31,1750),(30,4375),(15,4375),(14,8750),(0,8750)) a(days,fee) LOOP
  effective:=((starts AT TIME ZONE 'Europe/Prague')-make_interval(days=>boundary.days,hours=>1)) AT TIME ZONE 'Europe/Prague';
  INSERT INTO eshop.cancellation_cnb_rates(requested_on,fixing_on,units,rate,source)
  SELECT effective::date,effective::date,1,25,'CNB_API' ON CONFLICT DO NOTHING;
  p:=public.calculate_cancellation_internal(rules,starts,effective,'withdrawal',ARRAY[1]::bigint[],lines,moves,'[]',now());
  ASSERT (p->>'days')::int=boundary.days AND (p->>'fee')::numeric=boundary.fee,p::text;
 END LOOP;
 p:=public.calculate_cancellation_internal(rules,starts,starts-interval '61 days','withdrawal',ARRAY[1]::bigint[],
  '[{"currency":"CZK","gross":4500,"net":4500}]',moves,'[]',now());
 ASSERT p->>'status'='review',p::text;
 p:=public.calculate_cancellation_internal(rules,starts,starts,'withdrawal',ARRAY[1]::bigint[],
  '[{"currency":"CZK","gross":4500,"net":4500}]',moves,'[]',now());
 ASSERT p->>'status'='review',p::text;
 INSERT INTO eshop.cancellation_cnb_rates(requested_on,fixing_on,units,rate,source)
 VALUES('2026-04-12','2026-04-10',1,25,'CNB_TXT') ON CONFLICT DO NOTHING;
 ASSERT public.resolve_cancellation_fx_internal('2026-04-12',0,'2026-04-12 15:00+02')->>'mode'='exact';
 ASSERT public.resolve_cancellation_fx_internal('2026-04-13',0,'2026-04-13 12:00+02')->>'mode'='previous';
 ASSERT public.resolve_cancellation_fx_internal('2026-04-13',0,'2026-04-13 12:00+02')->>'fixingOn'='2026-04-10';
 ASSERT public.resolve_cancellation_fx_internal('2026-04-13',3,'2026-04-13 17:00+02')->>'mode'='fallback';
 ASSERT public.resolve_cancellation_fx_internal('2026-04-14',3,'2026-04-14 17:00+02')->>'mode'='missing';
 INSERT INTO eshop.cancellation_cnb_fetches
  (requested_on,attempted_at,publication_pending_checked_at)
 VALUES('2026-04-13','2026-04-13 14:35+02','2026-04-13 14:35+02');
 ASSERT NOT EXISTS(SELECT 1 FROM eshop.cancellation_cnb_rates WHERE requested_on='2026-04-13');
 ASSERT public.resolve_cancellation_fx_internal('2026-04-13',0,'2026-04-13 14:40+02')->>'mode'='previous';
 ASSERT public.resolve_cancellation_fx_internal('2026-04-13',0,'2026-04-13 14:46+02')->>'mode'='missing';
 ASSERT public.resolve_cancellation_fx_internal('2026-04-13',3,'2026-04-13 14:46+02')->>'mode'='fallback';
 p:=public.calculate_cancellation_internal(rules||'{"fallbackDays":0}',
  '2026-04-20 18:00+02','2026-04-13 12:00+02','withdrawal',
  ARRAY[1]::bigint[],lines,moves,'[]','2026-04-13 14:40+02');
 ASSERT p->>'status'='calculated' AND p#>>'{fx,mode}'='previous'
  AND (p->>'balance')::numeric=4250,p::text;
 p:=public.calculate_cancellation_internal(rules||'{"fxMode":"historical","fixingDate":"2026-04-13"}',
  '2026-04-20 18:00+02','2026-04-13 12:00+02','withdrawal',
  ARRAY[1]::bigint[],lines,moves,'[]','2026-04-13 14:40+02');
 ASSERT p->>'status'='waiting_rate',p::text;

 p:=public.calculate_cancellation_internal(rules||'{"basis":"net"}',starts,starts-interval '20 days','withdrawal',
  ARRAY[1]::bigint[],'[{"ticket":1,"currency":"CZK","gross":2000,"net":1500,
  "discounts":[{"type":"price","amount":200},{"type":"code","amount":300}]}]',
  '[{"currency":"CZK","amount":1500,"kind":"income"}]','[]',now());
 ASSERT (p->>'balance')::numeric=-750,p::text;
 p:=public.calculate_cancellation_internal(rules,starts,starts-interval '30 days','withdrawal',ARRAY[1]::bigint[],
  lines,moves||'[{"currency":"CZK","amount":1000,"kind":"income"},{"currency":"CZK","amount":125,"kind":"pending"}]',
  '[]',now());
 ASSERT (p->>'balance')::numeric=-1125 AND (p->>'availableRefund')::numeric=1000,p::text;
 p:=public.calculate_cancellation_internal(rules||'{"fxMode":"contract","fixingDate":"2026-03-01",
  "fixedRate":27,"fixingEvidence":"Doložený smluvní kurz","refundDueDays":7}',
  starts,starts-interval '30 days','withdrawal',ARRAY[1]::bigint[],lines,moves,'[]',now());
 ASSERT (p->>'balance')::numeric=45 AND p#>>'{fx,mode}'='contract',p::text;
 p:=public.calculate_cancellation_internal(rules||'{"fxMode":"historical","fixingDate":"2026-03-07"}',
  starts,starts-interval '30 days','withdrawal',ARRAY[1]::bigint[],lines,moves,'[]',now());
 ASSERT (p->>'balance')::numeric=-125 AND p#>>'{fx,mode}'='historical',p::text;
END $$;

DO $$
DECLARE day date:=(clock_timestamp() AT TIME ZONE 'Europe/Prague')::date;
BEGIN
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 DELETE FROM eshop.cancellation_cnb_rates WHERE requested_on IN (day-1,day);
 DELETE FROM eshop.cancellation_cnb_fetches WHERE requested_on=day;
 PERFORM public.store_cancellation_cnb_pending_rate(day,day-1,1,24.7,'CNB_API');
 ASSERT NOT EXISTS(SELECT 1 FROM eshop.cancellation_cnb_rates WHERE requested_on=day);
 ASSERT (SELECT fixing_on=day-1 AND rate=24.7
   FROM eshop.cancellation_cnb_rates WHERE requested_on=day-1);
 ASSERT (SELECT publication_pending_checked_at IS NOT NULL
   FROM eshop.cancellation_cnb_fetches WHERE requested_on=day);
 ASSERT public.claim_cancellation_cnb_date(day)='busy';
 UPDATE eshop.cancellation_cnb_fetches SET attempted_at=clock_timestamp()-interval '3 minutes'
  WHERE requested_on=day;
 ASSERT public.claim_cancellation_cnb_date(day)='fetch';
 PERFORM public.store_cancellation_cnb_rate(day,day,1,25,'CNB_API');
 PERFORM public.store_cancellation_cnb_pending_rate(day,day-1,1,24.7,'CNB_API');
 ASSERT (SELECT fixing_on=day AND rate=25
   FROM eshop.cancellation_cnb_rates WHERE requested_on=day);
 ASSERT public.claim_cancellation_cnb_date(day)='cached';
 ASSERT public.resolve_cancellation_fx_internal(day,0,clock_timestamp())->>'mode'='exact';
END $$;
