-- test-setup: database/tests/blueprint/fixtures.sql
BEGIN;
DO $$
<<form_pages_test>>
DECLARE
 org bigint; un bigint; oc bigint; f bigint; actor uuid;
 slug text; fields jsonb; pages jsonb; saved jsonb; r jsonb; patch jsonb;
 id_a uuid:=gen_random_uuid(); id_b uuid:=gen_random_uuid(); id_c uuid:=gen_random_uuid();
 field_a bigint; field_b bigint; field_c bigint; ticket_field bigint; pt bigint; prod bigint;
 copy_id bigint; duplicate_occ bigint;
 cmd uuid:=gen_random_uuid(); client uuid:=gen_random_uuid(); key uuid;
 start_revision text; published_revision text; checkout jsonb; order_id bigint;
 waiting bigint; person bigint; offer_id uuid; token text:=repeat('b',64); proposal jsonb;
 registration jsonb; delivery jsonb; acceptance jsonb; accept_cmd uuid:=gen_random_uuid();
BEGIN
 PERFORM create_user_for_test('page_editor','page_editor@test.local');
 actor:=get_user_id('page_editor');
 INSERT INTO public.organizations(title) VALUES('Pages') RETURNING id INTO org;
 UPDATE public.user_info SET organization=org WHERE id=actor;
 INSERT INTO public.units(organization,title) VALUES(org,'Unit') RETURNING id INTO un;
 INSERT INTO public.unit_users(unit,"user",is_manager,is_editor) VALUES(un,actor,true,true);
 INSERT INTO public.occasions(organization,unit,title,link,start_time,end_time)
 VALUES(org,un,'Registration','pages-'||cmd,now(),now()+interval '1 day') RETURNING id INTO oc;
 INSERT INTO public.occasion_users(occasion,"user",is_manager,is_editor,is_editor_view,is_editor_order,is_editor_order_view) VALUES(oc,actor,true,true,true,true,true);
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 PERFORM reserve_public_link_internal('occasion',oc,'pages-'||cmd,true);
 PERFORM set_config('festapp.email_wake','scheduled',true);
 INSERT INTO public.forms(occasion,title,is_open) VALUES(oc,'Join us',true) RETURNING id,forms.key INTO f,key;
 slug:=public.reserve_public_link_internal('form',f,NULL,true);
 UPDATE public.forms SET link=slug WHERE id=f;
 INSERT INTO public.form_fields(form,type,title,is_required,"order") VALUES(f,'email','Email',true,0) RETURNING id INTO field_a;
 INSERT INTO public.form_fields(form,type,title,is_required,"order") VALUES(f,'text','Date',true,1) RETURNING id INTO field_b;
 INSERT INTO public.form_fields(form,type,is_required,"order") VALUES(f,'ticket',true,3) RETURNING id INTO ticket_field;
 INSERT INTO eshop.product_types(occasion,title,type) VALUES(oc,'Admission','spot') RETURNING id INTO pt;
 INSERT INTO eshop.products(occasion,product_type,title,price,currency_code) VALUES(oc,pt,'Free admission',0,'CZK') RETURNING id INTO prod;
 INSERT INTO public.form_fields(form,type,is_ticket_field,product_type,"order") VALUES(f,'product_type',true,pt,4);
 r:=public.get_form_by_link(slug)::jsonb;
 PERFORM assert_eq(r->>'code','200','released reader can load implicit form');
 PERFORM assert_eq(r#>'{data,pages}','[]'::jsonb,'empty page layout');
 start_revision:=r#>>'{data,form_revision}';
 pages:=jsonb_build_array(
  jsonb_build_object('id',id_a,'order',0,'title','Contact'),
  jsonb_build_object('id',id_b,'order',1,'title','Date'),
  jsonb_build_object('id',id_c,'order',2,'title','Message','description','A plain text description.'));
 fields:=jsonb_build_array(
  jsonb_build_object('id',field_a,'page_id',id_a,'type','email','title','Email','is_required',true,'order',0),
  jsonb_build_object('id',field_b,'page_id',id_b,'type','text','title','Date','is_required',true,'order',1),
  jsonb_build_object('page_id',id_c,'type','text','title','Message','is_required',true,'order',2),
  jsonb_build_object('id',ticket_field,'page_id',id_c,'type','ticket','is_required',true,'order',3));
 patch:=jsonb_build_object('id',f,'expected_aggregate_version',0,
  'expected_product_versions','{}'::jsonb,'expected_product_type_versions','{}'::jsonb,
  'client_capabilities','["form_pages_v1"]'::jsonb,'pages',pages,'form_fields',fields);
 saved:=public.manage_form(oc,org,un,'save',patch,cmd);
 PERFORM assert_eq(saved->>'code','200','command saves form and pages together');
 PERFORM assert_eq(saved,public.manage_form(oc,org,un,'save',patch,cmd),'save replay');
 field_c:=(saved#>>'{data,authoring,fields,2,id}')::bigint;
 PERFORM assert_true(field_c IS NOT NULL,'new question receives a stable ID');
 PERFORM assert_eq(public.manage_form(oc,org,un,'save',patch,gen_random_uuid())->>'code','409','stale concurrent revision');
 PERFORM assert_eq(public.get_form_for_edit(slug)::jsonb#>>'{data,form_fields,0,id}',field_a::text,'first question keeps ID');
 PERFORM assert_eq(public.get_form_for_edit(slug)::jsonb#>>'{data,form_fields,2,page_id}',id_c::text,'new question on new page');
 PERFORM assert_eq(public.get_form_by_link(slug)::jsonb->>'errorCode','FORM_PAGES_CLIENT_UPDATE_REQUIRED','legacy public read asks for upgrade');
 r:=public.get_form_by_link(jsonb_build_object('form_link',slug,'client_capabilities','["form_pages_v1"]'::jsonb))::jsonb;
 PERFORM assert_eq(jsonb_array_length(r#>'{data,pages}'),3,'compatible public load');
 published_revision:=r#>>'{data,form_revision}';
 PERFORM assert_true(published_revision<>start_revision,'implicit and explicit definitions differ');

 r:=public.update_form_client_sync_v1(jsonb_build_object('id',f,'occasion',oc,'title','Join today'),gen_random_uuid());
 PERFORM assert_eq(r->>'code','200','released settings-only save');
 r:=public.update_form_client_sync_v1(jsonb_build_object('id',f,'occasion',oc,'form_fields',fields),gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,errorCode}','FORM_PAGES_CLIENT_UPDATE_REQUIRED','released structural save rejected');
 INSERT INTO public.forms(occasion,title) VALUES(oc,'Foreign layout') RETURNING id INTO copy_id;
 INSERT INTO public.form_pages(id,form,"order",title) VALUES(gen_random_uuid(),copy_id,0,'Foreign');
 r:=public.update_form_client_sync_v1((patch||jsonb_build_object('occasion',oc,'expected_aggregate_version',2))||
  jsonb_build_object('pages',jsonb_set(pages,'{0,title}','"Must roll back"'),
  'form_fields',jsonb_set(fields,'{1,page_id}',to_jsonb((SELECT id FROM public.form_pages WHERE form=copy_id)))),gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,errorCode}','INVALID_FORM_PAGE_MEMBERSHIP','foreign page rejected');
 r:=public.update_form_client_sync_v1((patch||jsonb_build_object('occasion',oc,'expected_aggregate_version',2))||
  jsonb_build_object('pages',jsonb_set(pages,'{0,id}','"bad-uuid"')),gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,errorCode}','INVALID_FORM_PAGES','malformed page identity returns an editable rejection');
 r:=public.update_form_client_sync_v1((patch||jsonb_build_object('occasion',oc,'expected_aggregate_version',2))||
  jsonb_build_object('form_fields',jsonb_set(fields,'{1,page_id}','"bad-uuid"')),gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,errorCode}','INVALID_FORM_PAGE_MEMBERSHIP','malformed field membership returns an editable rejection');
 PERFORM assert_eq((SELECT title FROM public.form_pages WHERE id=id_a),'Contact','page rename rolled back');
 PERFORM assert_eq((SELECT count(*) FROM public.form_fields WHERE form=f),5::bigint,'field insert rolled back');
 DELETE FROM public.forms WHERE id=copy_id;

 copy_id:=public.duplicate_form_to_occasion(f,'pages-'||cmd);
 PERFORM assert_eq((SELECT count(*) FROM public.form_fields ff JOIN public.form_pages p ON (p.form,p.id)=(ff.form,ff.page_id)
  WHERE ff.form=copy_id),4::bigint,'form copy maps all field ownership');
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.form_pages WHERE form=copy_id AND id IN (id_a,id_b,id_c)),'form copy uses new page IDs');
 duplicate_occ:=public.duplicate_occasion(oc);
 PERFORM assert_true(EXISTS(SELECT 1 FROM public.forms f2 JOIN public.form_pages p ON p.form=f2.id
  JOIN public.form_fields ff ON (p.form,p.id)=(ff.form,ff.page_id) WHERE f2.occasion=duplicate_occ AND ff.title='Message'
  AND p.title='Message' AND p.id<>id_c),'occasion copy remaps the page');
 PERFORM assert_true(NOT has_table_privilege('authenticated','public.form_pages','INSERT')
  AND NOT has_table_privilege('anon','public.form_pages','SELECT'),'page table is private');

 checkout:=jsonb_build_object('form',key,'email','visitor@example.test','ticket',jsonb_build_array(jsonb_build_object('fields',jsonb_build_array(jsonb_build_object('product_type',prod)))),
  'fields',jsonb_build_array(jsonb_build_object(field_a,'visitor@example.test'),
    jsonb_build_object(field_b,'Saturday'),jsonb_build_object(field_c,'Balcony')),
  'form_revision',start_revision,'client_capabilities','["form_pages_v1"]'::jsonb);
 PERFORM set_config('request.jwt.claim.sub','',true);
 r:=public.create_ticket_order_client_sync_v1(checkout,gen_random_uuid(),client);
 PERFORM assert_eq(r#>>'{data,errorCode}','FORM_DEFINITION_CHANGED','stale checkout rejected');
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders WHERE form=f),0::bigint,'stale checkout creates no order');
 checkout:=checkout||jsonb_build_object('form_revision',published_revision);
 r:=public.create_ticket_order_client_sync_v1(jsonb_set(checkout,'{fields}',(checkout->'fields')-2),gen_random_uuid(),client);
 PERFORM assert_eq(r#>>'{data,errorCode}','REQUIRED_FIELD_MISSING','all pages validated by stable ID');
 cmd:=gen_random_uuid();
 r:=public.create_ticket_order_client_sync_v1(checkout,cmd,client);
 PERFORM assert_eq(r->>'code','200','ordinary multipage registration');
 order_id:=(r#>>'{data,order,id}')::bigint;
 PERFORM assert_true((SELECT data->'fields' @> jsonb_build_array(jsonb_build_object(field_c,'Balcony'))
   FROM eshop.orders WHERE id=order_id),'order stores original answer key');

 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 r:=public.update_form_client_sync_v1(jsonb_build_object('id',f,'occasion',oc,'expected_aggregate_version',2,
  'client_capabilities','["form_pages_v1"]'::jsonb,'pages','[]'::jsonb),gen_random_uuid());
 PERFORM assert_eq(r->>'code','200','explicit merge');
 PERFORM assert_eq((SELECT count(*) FROM public.form_fields WHERE form=f AND page_id IS NULL),5::bigint,'merge keeps all questions');
 PERFORM set_config('request.jwt.claim.sub','',true);
 r:=public.create_ticket_order_client_sync_v1(checkout,cmd,client);
 PERFORM assert_eq(r#>>'{data,order,id}',order_id::text,'confirmed retry survives definition change');
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders WHERE form=f),1::bigint,'retry creates no second order');

 -- Re-publish the layout over existing answers, then exercise the public queue
 -- and the personal offer without replacing the waitlisted ticket identity.
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 r:=public.update_form_client_sync_v1(patch||jsonb_build_object('occasion',oc,'expected_aggregate_version',3,
  'form_fields',jsonb_set(fields,'{2,id}',to_jsonb(field_c)),
  'participant_capacity',1,'waitlist_enabled',true,'waitlist_offer_duration_seconds',3600),gen_random_uuid());
 PERFORM assert_eq(r->>'code','200','published pages on the existing registration');
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('request.jwt.claim.sub','',true);
 registration:=(checkout-ARRAY['ticket','form_revision'])||jsonb_build_object('tickets','[{"fields":[]}]'::jsonb);
 delivery:=jsonb_build_object('recipient',registration->>'email','templateCode','waitlist_confirmation',
  'tokenHash',encode(extensions.digest(repeat('a',64),'sha256'),'hex'),
  'contentHash',repeat('f',64),'sealed',jsonb_build_object('ciphertext','sealed-test-double'));
 r:=public.execute_waitlist_command_client_sync_v1('register',registration||jsonb_build_object('form_revision',start_revision),
  gen_random_uuid(),client,NULL,jsonb_build_array(delivery));
 PERFORM assert_eq(r#>>'{data,errorCode}','FORM_DEFINITION_CHANGED','stale waitlist request rejected');
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders WHERE form=f),1::bigint,'no waiting order from stale request');
 r:=public.get_form_by_link(jsonb_build_object('form_link',slug,'client_capabilities','["form_pages_v1"]'::jsonb))::jsonb;
 PERFORM assert_eq(r#>>'{data,registrationMode}','waitlist','public capacity switches to waitlist');
 registration:=registration||jsonb_build_object('form_revision',r#>>'{data,form_revision}');
 r:=public.execute_waitlist_command_client_sync_v1('register',registration,gen_random_uuid(),client,NULL,jsonb_build_array(delivery));
 PERFORM assert_eq(r->>'code','200','current waitlist registration '||r::text);
 waiting:=(r#>>'{data,order,id}')::bigint;
 SELECT ticket INTO person FROM eshop.order_product_ticket WHERE "order"=waiting;
 PERFORM public.update_order_and_tickets_to_storno_221(order_id);
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 proposal:=public.get_waitlist_offer_proposal(f);
 delivery:=jsonb_build_object('orderId',waiting,'recipient',registration->>'email','templateCode','waitlist_offer',
  'tokenHash',encode(extensions.digest(token,'sha256'),'hex'),
  'contentHash',repeat('f',64),'sealed',jsonb_build_object('ciphertext','sealed-test-double'));
 r:=public.execute_waitlist_command_client_sync_v1('send',jsonb_build_object('formId',f,'revision',proposal->'revision',
  'expiresAt',clock_timestamp()+interval '1 hour','recipients',jsonb_build_array(jsonb_build_object('orderId',waiting,'count',1))),
  gen_random_uuid(),client,actor,jsonb_build_array(delivery));
 PERFORM assert_eq(r->>'code','200','offer issued '||r::text);
 offer_id:=(r#>>'{data,offers,0,offerId}')::uuid;
 PERFORM set_config('request.jwt.claim.sub','',true);
 PERFORM assert_eq(public.get_waitlist_offer_form(repeat('z',64),offer_id,waiting)->>'errorCode','INVALID_CAPABILITY','scope before capability check');
 PERFORM assert_eq(public.get_waitlist_offer_form(token,offer_id,waiting)->>'code','426','old offer client gets update response');
 r:=public.get_waitlist_offer_form(token,offer_id,waiting,'["form_pages_v1"]');
 PERFORM assert_eq(r#>>'{form,registrationMode}','offer','active customer offer');
 PERFORM assert_eq(jsonb_array_length(r#>'{form,pages}'),3,'offer carries pages');
 acceptance:=jsonb_build_object('token',token,'offerId',offer_id,'ticketIds',jsonb_build_array(person),
  'orderDetails',jsonb_set(checkout,'{ticket,0,ticketId}',to_jsonb(person))||
   jsonb_build_object('form_revision',r#>>'{form,form_revision}'));
 r:=public.execute_waitlist_command_client_sync_v1('accept',jsonb_set(acceptance,'{orderDetails,form_revision}',to_jsonb(start_revision)),
  gen_random_uuid(),client,NULL);
 PERFORM assert_eq(r#>>'{data,errorCode}','FORM_DEFINITION_CHANGED','stale offer rejected');
 PERFORM assert_eq((SELECT s.outcome FROM eshop.waitlist_offer_slots s WHERE s.offer_id=form_pages_test.offer_id),'pending','stale offer leaves slots untouched');
 r:=public.execute_waitlist_command_client_sync_v1('accept',acceptance,accept_cmd,client,NULL);
 PERFORM assert_eq(r->>'code','200','accepted offer '||r::text);
 PERFORM assert_eq(r#>>'{data,order,id}',waiting::text,'accepted offer keeps order identity');
 PERFORM assert_true(EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE "order"=waiting AND ticket=person AND product=prod),'same waiting person now admitted');
 PERFORM assert_eq(public.execute_waitlist_command_client_sync_v1('accept',acceptance,accept_cmd,client,NULL)#>>'{data,order,id}',
  waiting::text,'accepted offer replay returns same order');
 PERFORM assert_eq(public.get_waitlist_offer_form(token,offer_id,waiting)->>'offerStatus','accepted','terminal offer still renders in released client');

 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 r:=public.update_form_client_sync_v1(jsonb_build_object('id',f,'occasion',oc,'expected_aggregate_version',4,
  'client_capabilities','["form_pages_v1"]'::jsonb,'pages',jsonb_build_array(
  (pages->2)||'{"order":0.0}',(pages->0)||'{"order":1.0}',(pages->1)||'{"order":2.0}')),gen_random_uuid());
 PERFORM assert_eq(r->>'code','200','swap stored page order in one save');
 SET CONSTRAINTS ALL IMMEDIATE;
 PERFORM assert_eq(r#>>'{data,authoring,pages,0,id}',id_c::text,'receipt exposes new order');
 PERFORM assert_eq((SELECT page_id FROM public.form_fields WHERE id=field_c),id_c,'reordering keeps the question on its original page');

END $$;
DO $$
DECLARE
 f jsonb:=public.blueprint_test_fixture_internal(); r jsonb; layout jsonb; patch jsonb;
 contact uuid:=gen_random_uuid(); seats uuid:=gen_random_uuid(); hold uuid:=gen_random_uuid();
 second_hold uuid:=gen_random_uuid(); client uuid:=gen_random_uuid(); secret uuid; form_key uuid:=(f->>'formKey')::uuid;
 fid bigint:=(f->>'form')::bigint; occ bigint:=(f->>'occasion')::bigint;
 org bigint; un bigint; bank bigint; sid bigint; email_field bigint; checkout jsonb; revision text;
BEGIN
 PERFORM set_config('request.jwt.claim.sub',f->>'actor',true);
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 SELECT organization,unit INTO org,un FROM public.occasions WHERE id=occ;
 INSERT INTO eshop.organization_payment_method_policies(organization_id,method,enabled) VALUES(org,'bank',true);
 INSERT INTO eshop.bank_accounts(title,account_number,type,supported_currencies)
 VALUES('Reservation fixture','123/0100','FIO',ARRAY['CZK']) RETURNING id INTO bank;
 INSERT INTO eshop.unit_bank_accounts(unit,bank_account,priority) VALUES(un,bank,1);
 UPDATE public.forms SET bank_account=bank,data='{"payments":{"bankEnabled":true}}' WHERE id=fid;
 r:=public.update_blueprint_client_sync_v1(f->'request',gen_random_uuid());
 PERFORM assert_eq(r->>'status','applied','seat plan prepared');
 SELECT spot INTO sid FROM eshop.blueprint_seat_bindings WHERE blueprint=(f->>'blueprint')::bigint ORDER BY spot LIMIT 1;
 layout:=jsonb_build_array(jsonb_build_object('id',contact,'order',0,'title','Contact'),
  jsonb_build_object('id',seats,'order',1,'title','Seats'));
 patch:=jsonb_build_object('id',fid,'occasion',occ,'expected_aggregate_version',0,
  'client_capabilities','["form_pages_v1"]'::jsonb,'pages',layout,'form_fields',jsonb_build_array(
   jsonb_build_object('page_id',contact,'order',0,'type','email','is_required',true),
   jsonb_build_object('page_id',seats,'order',1,'type','ticket','is_required',true)));
 r:=public.update_form_client_sync_v1(patch,gen_random_uuid());
 PERFORM assert_eq(r->>'code','200','seat block assigned to a page '||r::text);
 SELECT id INTO email_field FROM public.form_fields WHERE form=fid AND type='email';
 revision:=public.get_customer_form_revision_internal(fid,'blueprint');
 PERFORM set_config('request.jwt.claim.sub','',true);
 PERFORM set_config('request.jwt.claim.role','anon',true);
 r:=public.select_spot(form_key,hold,sid,true)::jsonb;
 PERFORM assert_eq(r->>'code','200','buyer can reserve on last page');
 SELECT s.secret INTO secret FROM eshop.spots s WHERE s.id=sid;
 PERFORM assert_eq(secret,hold,'reservation issued for same checkout identity');
 checkout:=jsonb_build_object('form',form_key,'secret',hold,'payment_method','bank',
  'fields',jsonb_build_array(jsonb_build_object(email_field,'seating@example.test')),
  'ticket',jsonb_build_array(jsonb_build_object('spot',sid)),
  'client_capabilities','["form_pages_v1"]'::jsonb,'form_revision',revision);
 -- Reservation state is dynamic and excluded from the revision.
 UPDATE eshop.spots SET secret_expiration_time=clock_timestamp()-interval '1 second' WHERE id=sid;
 r:=public.create_ticket_order_client_sync_v1(checkout,gen_random_uuid(),client);
 PERFORM assert_true(r->>'code'<>'200' AND coalesce(r#>>'{data,errorCode}','')<>'FORM_DEFINITION_CHANGED','expiry remains owned by seating');
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders WHERE form=fid),0::bigint,'expired hold creates no order');
 r:=public.select_spot(form_key,second_hold,sid,true)::jsonb;
 PERFORM assert_eq(r->>'code','200','buyer starts a fresh reservation');
 PERFORM assert_eq(public.get_customer_form_revision_internal(fid,'blueprint'),revision,'seats and expiry do not change form revision');
 checkout:=checkout||jsonb_build_object('secret',second_hold);
 r:=public.create_ticket_order_client_sync_v1(checkout,gen_random_uuid(),client);
 PERFORM assert_eq(r->>'code','200','valid reserved paid checkout '||r::text);
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=(r#>>'{data,order,id}')::bigint),100::numeric,'price still owned by checkout');
 PERFORM assert_true((SELECT s.order_product_ticket IS NOT NULL AND s.secret IS NULL FROM eshop.spots s WHERE s.id=sid),
  'canonical finalizer consumes reserved seat once');
END $$;
ROLLBACK;
