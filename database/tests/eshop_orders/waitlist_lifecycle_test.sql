-- test-setup: database/tests/helpers/high_volume_email_fixture.sql
-- Transaction-local fixtures. All email envelopes are sealed test doubles; no provider is invoked.
BEGIN;
SELECT set_config('request.jwt.claim.role','service_role',true);
SELECT set_config('festapp.email_wake','scheduled',true);
CREATE FUNCTION pg_temp.fixture(cap integer DEFAULT 1) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE org bigint; un bigint; oc bigint; f bigint; fk uuid; pt bigint; prod bigint; bank bigint; actor uuid; suffix text:=gen_random_uuid()::text;
BEGIN
 INSERT INTO organizations(title) VALUES('Waitlist regression '||suffix) RETURNING id INTO org;
 INSERT INTO eshop.organization_payment_method_policies(organization_id,method,enabled) VALUES(org,'bank',true);
 INSERT INTO units(title,organization) VALUES('Waitlist regression',org) RETURNING id INTO un;
 INSERT INTO occasions(title,unit,organization,link,start_time,end_time) VALUES('Waitlist regression',un,org,suffix,now(),now()+interval '1 day') RETURNING id INTO oc;
 INSERT INTO forms(occasion,link,participant_capacity,waitlist_enabled,waitlist_offer_duration_seconds,data)
 VALUES(oc,suffix,cap,cap IS NOT NULL,CASE WHEN cap IS NOT NULL THEN 3600 END,'{"payments":{"bankEnabled":true}}')
 RETURNING id,key INTO f,fk;
 PERFORM public.reserve_public_link_internal('occasion',oc,suffix,true);
 PERFORM public.reserve_public_link_internal('form',f,suffix,true);
 INSERT INTO eshop.bank_accounts(title,type,supported_currencies) VALUES('Regression bank','FIO',ARRAY['CZK']) RETURNING id INTO bank;
 INSERT INTO eshop.unit_bank_accounts(unit,bank_account) VALUES(un,bank);
 INSERT INTO eshop.product_types(title,type,occasion) VALUES('spot','spot',oc) RETURNING id INTO pt;
 INSERT INTO eshop.products(title,product_type,price,currency_code,occasion) VALUES('Admission',pt,100,'CZK',oc) RETURNING id INTO prod;
 INSERT INTO form_fields(form,product_type,type) VALUES(f,pt,'product_type');
 SELECT u.id INTO actor FROM auth.users u JOIN public.user_info profile ON profile.id=u.id ORDER BY u.id LIMIT 1;
 IF actor IS NULL THEN RAISE EXCEPTION 'Bootstrap auth user with profile required'; END IF;
 INSERT INTO occasion_users(occasion,"user",is_editor_order,is_editor_order_view,is_editor) VALUES(oc,actor,true,true,true);
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 RETURN jsonb_build_object('organization',org,'unit',un,'occasion',oc,'form',f,'key',fk,'type',pt,'product',prod,'actor',actor,'link',suffix);
END $$;
CREATE FUNCTION pg_temp.checkout(x jsonb,tickets bigint[] DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('form',x->'key','email','regression@example.invalid','ticket',
 CASE WHEN tickets IS NULL THEN jsonb_build_array(jsonb_build_object('fields',jsonb_build_array(jsonb_build_object('product_type',x->'product'))))
 ELSE (SELECT jsonb_agg(jsonb_build_object('ticketId',id,'fields',jsonb_build_array(jsonb_build_object('product_type',x->'product')))) FROM unnest(tickets) id) END);
$$;
CREATE FUNCTION pg_temp.delivery(code text,token text,oid bigint DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('orderId',oid,'recipient','regression@example.invalid','templateCode',code,
 'tokenHash',encode(extensions.digest(token,'sha256'),'hex'),'contentHash',repeat('f',64),'sealed',jsonb_build_object('ciphertext','sealed-test-double'));
$$;
CREATE FUNCTION pg_temp.register(x jsonb,n integer,token text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; payload jsonb;
BEGIN
 payload:=jsonb_build_object('form',x->'key','email','regression@example.invalid','tickets',(SELECT jsonb_agg(jsonb_build_object('fields','[]'::jsonb)) FROM generate_series(1,n)));
 r:=public.execute_waitlist_command_client_sync_v1('register',payload,gen_random_uuid(),gen_random_uuid(),NULL,jsonb_build_array(pg_temp.delivery('waitlist_confirmation',coalesce(token,encode(extensions.gen_random_bytes(32),'hex')))));
 IF r#>>'{data,code}' IS DISTINCT FROM '200' THEN RAISE EXCEPTION 'Register failed %',r; END IF;
 RETURN jsonb_build_object('order',(r#>>'{data,order,id}')::bigint,'response',r,'payload',payload);
END $$;
CREATE FUNCTION pg_temp.offer(x jsonb,oid bigint,n integer,token text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; proposal jsonb;
BEGIN
 PERFORM set_config('request.jwt.claim.sub',x->>'actor',true);
 proposal:=public.get_waitlist_offer_proposal((x->>'form')::bigint);
 r:=public.execute_waitlist_command_client_sync_v1('send',jsonb_build_object('formId',x->'form','revision',proposal->'revision','expiresAt',clock_timestamp()+interval '1 hour','recipients',jsonb_build_array(jsonb_build_object('orderId',oid,'count',n))),gen_random_uuid(),gen_random_uuid(),(x->>'actor')::uuid,jsonb_build_array(pg_temp.delivery('waitlist_offer',coalesce(token,encode(extensions.gen_random_bytes(32),'hex')),oid)));
 IF r#>>'{data,code}' IS DISTINCT FROM '200' THEN RAISE EXCEPTION 'Offer failed %',r; END IF;
 RETURN jsonb_build_object('id',r#>>'{data,offers,0,offerId}','response',r);
END $$;
CREATE FUNCTION pg_temp.accept(x jsonb,w jsonb,tickets bigint[],command uuid DEFAULT gen_random_uuid(),token text DEFAULT NULL,actor uuid DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.execute_waitlist_command_client_sync_v1('accept',jsonb_build_object('offerId',w->'id','ticketIds',to_jsonb(tickets),'token',token,'orderDetails',pg_temp.checkout(x,tickets)),command,'ac000000-0000-0000-0000-000000000001'::uuid,coalesce(actor,(x->>'actor')::uuid));
$$;
-- Read-only test convenience view: every identity, answer and owner comes from
-- existing tickets/OPT/orders. Lifecycle is the public server projection.
CREATE VIEW pg_temp.ticket_rows AS
 SELECT t.*,o.id current_order_id,o.form form_id,coalesce(o.source_waitlist_order_id,o.id) origin_order_id,
 t.data answers,t.waitlist_queue_at queue_at,t.id ticket_id,
 public.get_effective_waitlist_ticket_lifecycle_internal(t.id) lifecycle
 FROM eshop.tickets t JOIN (SELECT DISTINCT "order",ticket FROM eshop.order_product_ticket) link ON link.ticket=t.id
 JOIN eshop.orders o ON o.id=link."order";
CREATE FUNCTION pg_temp.ticket_ids(p_order bigint) RETURNS bigint[] LANGUAGE sql AS $$
 SELECT coalesce(array_agg(DISTINCT ticket ORDER BY ticket),'{}'::bigint[]) FROM eshop.order_product_ticket WHERE "order"=p_order;
$$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(1); f bigint:=(x->>'form')::bigint;
 regular bigint; first_order bigint; second_order bigint; proposal jsonb; r jsonb; row jsonb;
BEGIN
 r:=public.create_ticket_order_internal_v1(pg_temp.checkout(x));
 PERFORM assert_eq(r->>'code','200'::text,'fill offer limit fixture: '||coalesce(r->>'message','no error'));
 regular:=(r#>>'{order,id}')::bigint;
 first_order:=(pg_temp.register(x,1)->>'order')::bigint;
 second_order:=(pg_temp.register(x,3)->>'order')::bigint;
 PERFORM public.update_order_and_tickets_to_storno_221(regular);
 proposal:=public.get_waitlist_offer_proposal(f);
 PERFORM assert_eq(jsonb_array_length(proposal->'recipients'),2,'include eligible unallocated recipients');
 SELECT value INTO row FROM jsonb_array_elements(proposal->'recipients') WHERE (value->>'orderId')::bigint=first_order;
 PERFORM assert_eq((row->>'count')::integer,1,'suggest first waiting person');
 PERFORM assert_eq((row->>'waitingCount')::integer,1,'singleton recipient limit');
 SELECT value INTO row FROM jsonb_array_elements(proposal->'recipients') WHERE (value->>'orderId')::bigint=second_order;
 PERFORM assert_eq((row->>'count')::integer,0,'unallocated recipient starts excluded');
 PERFORM assert_eq((row->>'waitingCount')::integer,3,'unallocated recipient retains actual waiting limit');
 PERFORM assert_eq((proposal#>>'{capacity,offerablePlaces}')::integer,1,'one free place');
 r:=public.execute_waitlist_command_client_sync_v1('send',jsonb_build_object('formId',f,'revision',proposal->'revision','expiresAt',clock_timestamp()+interval '1 hour','recipients',jsonb_build_array(jsonb_build_object('orderId',first_order,'count',2))),gen_random_uuid(),gen_random_uuid(),(x->>'actor')::uuid,'[]'::jsonb);
 PERFORM assert_eq(r#>>'{data,errorCode}','FORM_CAPACITY_EXCEEDED'::text,'reject allocation beyond capacity');
 PERFORM assert_eq((SELECT count(*) FROM eshop.waitlist_offers WHERE form_id=f),0::bigint,'capacity rejection leaves no offer');
 UPDATE public.forms SET participant_capacity=2,capacity_revision=capacity_revision+1 WHERE id=f;
 proposal:=public.get_waitlist_offer_proposal(f);
 PERFORM assert_eq((proposal#>>'{capacity,offerablePlaces}')::integer,2,'capacity allows two but singleton does not');
 r:=public.execute_waitlist_command_client_sync_v1('send',jsonb_build_object('formId',f,'revision',proposal->'revision','expiresAt',clock_timestamp()+interval '1 hour','recipients',jsonb_build_array(jsonb_build_object('orderId',first_order,'count',2))),gen_random_uuid(),gen_random_uuid(),(x->>'actor')::uuid,'[]'::jsonb);
 PERFORM assert_eq(r#>>'{data,errorCode}','OFFER_CHANGED'::text,'reject allocation beyond recipient registrations');
 PERFORM assert_eq((SELECT count(*) FROM eshop.waitlist_offers WHERE form_id=f),0::bigint,'recipient rejection leaves no offer');
 PERFORM pg_temp.offer(x,second_order,2);
 PERFORM assert_eq((SELECT count(*) FROM eshop.waitlist_offer_slots s JOIN eshop.waitlist_offers w ON w.id=s.offer_id WHERE w.form_id=f AND s.outcome='pending'),2::bigint,'manual allocation within both limits succeeds');
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(1); f bigint:=(x->>'form')::bigint; pt bigint:=(x->>'type')::bigint;
 admission_field bigint; extras_type bigint; extras_field bigint; extra bigint; alternate bigint;
 regular bigint; source bigint; person bigint; offer jsonb; details jsonb; result jsonb;
BEGIN
 UPDATE form_fields SET is_ticket_field=true,is_required=true,data='{"selection_type":"select_one"}'
 WHERE form=f AND product_type=pt RETURNING id INTO admission_field;
 INSERT INTO form_fields(form,type,data) VALUES(f,'ticket','{"max_tickets":1}');
 INSERT INTO eshop.products(title,product_type,price,currency_code,occasion)
 VALUES('Alternate admission',pt,100,'CZK',(x->>'occasion')::bigint) RETURNING id INTO alternate;
 INSERT INTO eshop.product_types(title,type,occasion)
 VALUES('Extras','other',(x->>'occasion')::bigint) RETURNING id INTO extras_type;
 INSERT INTO eshop.products(title,product_type,price,currency_code,occasion)
 VALUES('Shirt declined',extras_type,0,'CZK',(x->>'occasion')::bigint) RETURNING id INTO extra;
 INSERT INTO form_fields(form,type,product_type,is_ticket_field,is_required)
 VALUES(f,'product_type',extras_type,true,true) RETURNING id INTO extras_field;
 details:=jsonb_set(pg_temp.checkout(x),'{ticket,0,fields,1}',jsonb_build_object('_subFieldId',extras_field,'product_type',extra));
 result:=public.create_ticket_order_internal_v1(details);
 PERFORM assert_eq(result->>'code','200'::text,'regular registration with one admission and the extra');
 regular:=(result#>>'{order,id}')::bigint;
 source:=(pg_temp.register(x,1)->>'order')::bigint;
 PERFORM public.update_order_and_tickets_to_storno_221(regular);
 offer:=pg_temp.offer(x,source,1);
 person:=(pg_temp.ticket_ids(source))[1];
 details:=jsonb_set(details,'{ticket,0,ticketId}',to_jsonb(person));
 result:=public.execute_waitlist_command_client_sync_v1('accept',jsonb_build_object(
  'offerId',offer->'id','ticketIds',jsonb_build_array(person),'orderDetails',
  jsonb_set(details,'{ticket,0,fields,2}',jsonb_build_object('_subFieldId',admission_field,'product_type',alternate))),
  gen_random_uuid(),gen_random_uuid(),(x->>'actor')::uuid);
 PERFORM assert_eq(result#>>'{data,errorCode}','ADMISSION_MULTIPLE_PRODUCTS'::text,'a single-choice field rejects two registration products');
 PERFORM assert_eq((SELECT lifecycle FROM pg_temp.ticket_rows WHERE ticket_id=person),'offered'::text,'rejection retains the offer');
 UPDATE form_fields SET data='{"selection_type":"select_many"}' WHERE id=admission_field;
 result:=public.execute_waitlist_command_client_sync_v1('accept',jsonb_build_object(
  'offerId',offer->'id','ticketIds',jsonb_build_array(person),'orderDetails',
  jsonb_set(details,'{ticket,0,fields,2}',jsonb_build_object('_subFieldId',admission_field,'product_type',alternate))),
  gen_random_uuid(),gen_random_uuid(),(x->>'actor')::uuid);
 PERFORM assert_eq(result#>>'{data,code}','200'::text,'two selected registration products and the extra accept the offer');
 PERFORM assert_eq((SELECT lifecycle FROM pg_temp.ticket_rows WHERE ticket_id=person),'admitted'::text,'admit the same person');
 PERFORM assert_eq((SELECT count(*) FROM pg_temp.ticket_rows WHERE form_id=f AND lifecycle='admitted'),1::bigint,'consume one place');
 PERFORM assert_eq((SELECT array_agg(product ORDER BY product) FROM eshop.order_product_ticket WHERE ticket=person),
  ARRAY[(x->>'product')::bigint,alternate,extra],'accepted products match the selection');
 UPDATE form_fields SET data='{"selection_type":"select_one"}' WHERE id=admission_field;
 PERFORM assert_true(public.ticket_admission_integrity_internal(source,person)->>'reason' IS NULL,
  'an accepted combination remains valid after editing the field');
 PERFORM assert_eq(public.ticket_admission_integrity_internal(source,person)->>'registrationCombination','true'::text,
  'the organizer receives a valid registration combination');
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(1); f bigint:=(x->>'form')::bigint; pt bigint:=(x->>'type')::bigint;
 full_program bigint:=(x->>'product')::bigint; friday bigint; program_field bigint;
 shirt_type bigint; no_shirt bigint; shirt_field bigint;
 regular bigint; source bigint; person bigint; offer_id uuid; details jsonb; result jsonb;
 token text:=encode(extensions.gen_random_bytes(32),'hex'); bundle jsonb; capacity jsonb;
BEGIN
 UPDATE form_fields SET title='Program',is_ticket_field=true,is_required=true,data='{"selection_type":"select_many"}'
 WHERE form=f AND product_type=pt RETURNING id INTO program_field;
 UPDATE eshop.products SET title='Pouze program (na celou dobu)' WHERE id=full_program;
 INSERT INTO eshop.products(title,product_type,price,currency_code,occasion)
 VALUES('Pouze program - pátek',pt,50,'CZK',(x->>'occasion')::bigint) RETURNING id INTO friday;
 INSERT INTO form_fields(form,type,data) VALUES(f,'ticket','{"max_tickets":1}');
 INSERT INTO eshop.product_types(title,type,occasion)
 VALUES('Tričko','other',(x->>'occasion')::bigint) RETURNING id INTO shirt_type;
 INSERT INTO eshop.products(title,product_type,price,currency_code,occasion)
 VALUES('Nechci',shirt_type,0,'CZK',(x->>'occasion')::bigint) RETURNING id INTO no_shirt;
 INSERT INTO form_fields(form,title,type,product_type,is_ticket_field,is_required,data)
 VALUES(f,'Tričko','product_type',shirt_type,true,true,'{"selection_type":"select_one"}') RETURNING id INTO shirt_field;
 details:=jsonb_set(pg_temp.checkout(x),'{ticket,0,fields}',jsonb_build_array(
  jsonb_build_object('_subFieldId',program_field,'product_type',friday),
  jsonb_build_object('_subFieldId',shirt_field,'product_type',no_shirt)));
 result:=public.create_ticket_order_internal_v1(details);
 PERFORM assert_eq(result->>'code','200'::text,'ordinary registration selects Friday only');
 regular:=(result#>>'{order,id}')::bigint;
 source:=(pg_temp.register(x,1)->>'order')::bigint;
 person:=(pg_temp.ticket_ids(source))[1];
 PERFORM assert_eq(public.get_effective_waitlist_ticket_lifecycle_internal(person),'waiting'::text,'second participant is queued');
 PERFORM public.update_order_and_tickets_to_storno_221(regular);
 offer_id:=(pg_temp.offer(x,source,1,token)->>'id')::uuid;
 PERFORM set_config('request.jwt.claim.sub','',true);
 bundle:=public.get_waitlist_offer_form(token,offer_id,NULL);
 PERFORM assert_eq(bundle->>'pendingCount','1'::text,'public offer link loads one available place');
 PERFORM assert_eq(bundle#>>'{slots,0,ticketId}',person::text,'public offer targets the waiting participant');
 details:=jsonb_set(details,'{ticket,0,fields,0,product_type}',to_jsonb(full_program));
 details:=jsonb_set(details,'{ticket,0,ticketId}',to_jsonb(person));
 result:=public.execute_waitlist_command_client_sync_v1('accept',jsonb_build_object(
  'offerId',offer_id,'ticketIds',jsonb_build_array(person),'token',token,'orderDetails',details),
  gen_random_uuid(),gen_random_uuid());
 PERFORM assert_eq(result#>>'{data,code}','200'::text,'public checkout accepts the full-program option on its own: '||coalesce(result::text,'null'));
 PERFORM assert_eq((result#>>'{data,order,id}')::bigint,source,'full acceptance retains the waiting order');
 PERFORM assert_eq(pg_temp.ticket_ids((result#>>'{data,order,id}')::bigint),ARRAY[person],'accepted order retains the waiting ticket');
 PERFORM assert_eq((SELECT array_agg(product ORDER BY product) FROM eshop.order_product_ticket WHERE ticket=person AND product IS NOT NULL),
  ARRAY[full_program,no_shirt],'only the full program and shirt answer are stored');
 PERFORM assert_eq((SELECT state FROM eshop.orders WHERE id=regular),'storno','original registration remains cancelled');
 capacity:=public.get_form_capacity_snapshot_internal(f);
 PERFORM assert_eq(capacity->>'occupiedPeople','1'::text,'acceptance occupies exactly one place');
 PERFORM assert_eq(capacity->>'offeredPlaces','0'::text,'accepted offer is no longer reserved');
 PERFORM assert_eq(public.get_waitlist_offer_form(token,offer_id,NULL)->>'offerStatus','accepted'::text,'reopened public link confirms acceptance');
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(3); f bigint:=(x->>'form')::bigint;
 first_order bigint; second_order bigint; first_ids bigint[]; proposal jsonb; places jsonb; regular bigint;
BEGIN
 -- Registration rows can be interleaved after some offers expire.
 FOR i IN 1..3 LOOP PERFORM public.create_ticket_order_internal_v1(pg_temp.checkout(x)); END LOOP;
 first_order:=(pg_temp.register(x,2)->>'order')::bigint;
 second_order:=(pg_temp.register(x,1)->>'order')::bigint;
 first_ids:=pg_temp.ticket_ids(first_order);
 UPDATE eshop.tickets SET waitlist_queue_at='2026-01-01T10:00:00Z' WHERE id=first_ids[1];
 UPDATE eshop.tickets SET waitlist_queue_at='2026-01-01T12:00:00Z' WHERE id=first_ids[2];
 UPDATE eshop.tickets SET waitlist_queue_at='2026-01-01T11:00:00Z' WHERE id=ANY(pg_temp.ticket_ids(second_order));
 FOR regular IN SELECT id FROM eshop.orders WHERE form=f AND state<>'waitlisted' LOOP
   PERFORM public.update_order_and_tickets_to_storno_221(regular);
 END LOOP;
 proposal:=public.get_waitlist_offer_proposal(f);
 places:=proposal->'queuePositions';
 PERFORM assert_true(places->first_order::text='[1,3]'::jsonb,'first order keeps nonadjacent queue positions');
 PERFORM assert_true(places->second_order::text='[2]'::jsonb,'second order retains position between first order participants');
 PERFORM assert_true(NOT (public.get_waitlist_offer_proposal_internal(f,NULL,50) ? 'queuePositions'),
   'paged HTTP and MCP proposals retain their existing contract');
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(2); f bigint:=(x->>'form')::bigint; regular bigint; source bigint; child bigint; r jsonb; w jsonb; ids bigint[]; offered bigint[]; pick bigint; remaining bigint; token text:=repeat('b',64); cmd uuid:=gen_random_uuid(); seq bigint; symbol text; q timestamptz;
BEGIN
 FOR i IN 1..2 LOOP r:=public.create_ticket_order_internal_v1(pg_temp.checkout(x)); PERFORM assert_eq(r->>'code','200'::text,'fill'); END LOOP;
 source:=(pg_temp.register(x,4)->>'order')::bigint;
 SELECT order_symbol,order_sequence INTO symbol,seq FROM eshop.orders WHERE id=source;
 FOR regular IN SELECT id FROM eshop.orders WHERE form=f AND state<>'waitlisted' LOOP PERFORM public.update_order_and_tickets_to_storno_221(regular); END LOOP;
 w:=pg_temp.offer(x,source,2,token);
 SELECT array_agg(ticket_id ORDER BY id) INTO offered FROM eshop.waitlist_offer_slots WHERE offer_id=(w->>'id')::uuid;
 SELECT id INTO pick FROM pg_temp.ticket_rows WHERE current_order_id=source AND lifecycle='waiting' ORDER BY id LIMIT 1;
 r:=pg_temp.accept(x,w,ARRAY[pick],cmd); PERFORM assert_eq(r#>>'{data,code}','200'::text,'select another person');
 child:=(r#>>'{data,order,id}')::bigint;
 PERFORM assert_eq(r#>>'{data,conversion}','split'::text,'partial split');
 PERFORM assert_true(child<>source,'child identity');
 PERFORM assert_eq((SELECT source_waitlist_order_id FROM eshop.orders WHERE id=child),source,'child linked');
 PERFORM assert_true((SELECT current_order_id=child AND origin_order_id=source AND lifecycle='admitted' FROM pg_temp.ticket_rows WHERE id=pick),'stable selected person moved');
 PERFORM assert_eq((SELECT count(*) FROM pg_temp.ticket_rows WHERE current_order_id=source),3::bigint,'source shrinks');
 PERFORM assert_eq((SELECT count(*) FROM eshop.waitlist_offer_slots WHERE offer_id=(w->>'id')::uuid AND outcome='pending'),1::bigint,'other slot remains pending');
 r:=pg_temp.accept(x,w,ARRAY[pick],cmd); PERFORM assert_eq((r#>>'{data,order,id}')::bigint,child,'accept replay');
 SELECT ticket_id INTO remaining FROM eshop.waitlist_offer_slots WHERE offer_id=(w->>'id')::uuid AND outcome='pending';
 SELECT queue_at INTO q FROM pg_temp.ticket_rows WHERE id=remaining;
 r:=public.execute_waitlist_command_client_sync_v1('decline',jsonb_build_object('offerId',w->'id','ticketIds',jsonb_build_array(remaining),'token',token),gen_random_uuid(),gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,code}','200'::text,'decline selected slot');
 PERFORM assert_true((SELECT lifecycle='offer_declined' AND queue_at>q FROM pg_temp.ticket_rows WHERE id=remaining),'decline tail');
 PERFORM assert_eq((SELECT count(*) FROM pg_temp.ticket_rows WHERE current_order_id=source AND lifecycle='waiting'),2::bigint,'unoffered and swapped remainder waiting');
 r:=public.get_order_admin_detail(source,(x->>'occasion')::bigint);
 PERFORM assert_eq((SELECT t->>'waitlistLifecycle' FROM jsonb_array_elements(r#>'{data,tickets}') t
  WHERE t->>'id'=remaining::text),'offer_declined'::text,'order detail shows the declined offer on its application');
 PERFORM assert_eq((SELECT count(*) FROM jsonb_array_elements(r#>'{data,tickets}') t
  WHERE t->>'waitlistLifecycle'='waiting'),2::bigint,'other applications in the order still show waiting');
 w:=pg_temp.offer(x,source,1);
 SELECT ticket_id INTO remaining FROM eshop.waitlist_offer_slots WHERE offer_id=(w->>'id')::uuid AND outcome='pending';
 UPDATE eshop.waitlist_offers SET created_at=now()-interval '2 hours',expires_at=clock_timestamp()-interval '1 second' WHERE id=(w->>'id')::uuid;
 PERFORM assert_eq((public.get_form_capacity_snapshot_internal(f)->>'offeredPlaces')::integer,0,'expiry projection without cron');
 r:=pg_temp.accept(x,w,ARRAY[remaining]); PERFORM assert_true(r#>>'{data,code}' IS DISTINCT FROM '200','expired accept rejected');
 PERFORM public.expire_waitlist_form_internal(f);
 PERFORM assert_eq((SELECT lifecycle FROM pg_temp.ticket_rows WHERE id=remaining),'offer_expired'::text,'expiry lifecycle');
 w:=pg_temp.offer(x,source,1);
 SELECT ticket_id INTO remaining FROM eshop.waitlist_offer_slots WHERE offer_id=(w->>'id')::uuid AND outcome='pending';
 r:=public.execute_waitlist_command_client_sync_v1('cancel',jsonb_build_object('offerId',w->'id','ticketIds',jsonb_build_array(remaining)),gen_random_uuid(),gen_random_uuid(),(x->>'actor')::uuid);
 PERFORM assert_eq(r#>>'{data,code}','200'::text,'editor cancel');
 PERFORM assert_eq((SELECT lifecycle FROM pg_temp.ticket_rows WHERE id=remaining),'offer_cancelled'::text,'distinct cancelled reason');
 PERFORM assert_eq((SELECT count(*) FROM pg_temp.ticket_rows WHERE current_order_id=source AND lifecycle='waiting'),0::bigint,'only offered people deactivated');
 r:=public.get_waitlist_offer_proposal(f);
 PERFORM assert_eq(jsonb_array_length(r->'recipients'),0,'automatic proposal skips declined expired cancelled');
 PERFORM assert_eq((SELECT order_symbol FROM eshop.orders WHERE id=source),symbol,'source symbol preserved');
 PERFORM assert_eq((SELECT order_sequence FROM eshop.orders WHERE id=source),seq,'source sequence preserved');
 RAISE NOTICE 'PASS split/person swap/replay/remaining/decline tail/expiry no cron';
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(1); f bigint:=(x->>'form')::bigint; regular bigint;
 source bigint; ids bigint[]; r jsonb; w jsonb; token text:=repeat('d',64);
BEGIN
 r:=public.create_ticket_order_internal_v1(pg_temp.checkout(x));
 PERFORM assert_eq(r->>'code','200'::text,'fill one place');
 regular:=(r#>>'{order,id}')::bigint;
 source:=(pg_temp.register(x,1)->>'order')::bigint;
 ids:=pg_temp.ticket_ids(source);
 PERFORM public.update_order_and_tickets_to_storno_221(regular);
 w:=pg_temp.offer(x,source,1,token);
 r:=public.get_order_admin_detail(source,(x->>'occasion')::bigint);
 PERFORM assert_eq(r#>>'{data,tickets,0,waitlistLifecycle}','offered'::text,'admin detail shows the active offer before decline');

 r:=public.execute_waitlist_command_client_sync_v1('decline',jsonb_build_object(
   'offerId',w->'id','ticketIds',to_jsonb(ids),'token',token),gen_random_uuid(),gen_random_uuid());
 PERFORM assert_eq(r#>>'{data,code}','200'::text,'customer declines the offer');
 r:=pg_temp.accept(x,w,ids);
 PERFORM assert_eq(r#>>'{data,errorCode}','OFFER_SLOT_ALREADY_RESOLVED'::text,'admin cannot accept the declined offer');
 r:=pg_temp.accept(x,w,ids,gen_random_uuid(),token);
 PERFORM assert_true(r#>>'{data,code}' IS DISTINCT FROM '200','customer link cannot accept the declined offer');

 r:=public.get_order_admin_detail(source,(x->>'occasion')::bigint);
 PERFORM assert_eq(r#>>'{data,tickets,0,waitlistLifecycle}','offer_declined'::text,'admin detail shows the final outcome');
 PERFORM assert_eq(r#>>'{data,waitlistSummary,isActive}','false'::text,'declined-only order is inactive');
 PERFORM assert_eq(r#>>'{data,waitlistSummary,pendingPlaces}','0'::text,'declined-only order has no pending places');
 PERFORM assert_true((SELECT ticket_symbol IS NULL FROM eshop.tickets WHERE id=ids[1]),'decline does not issue an admission code');
 r:=public.get_form_capacity_snapshot_internal(f);
 PERFORM assert_eq(r->>'occupiedPeople','0'::text,'decline creates no admission');
 PERFORM assert_eq(r->>'offeredPlaces','0'::text,'decline releases the offered place');
END $$;
DO $$
DECLARE x jsonb:=pg_temp.fixture(1); registered jsonb; offer jsonb; result jsonb; ids bigint[]; oid bigint;
BEGIN
 UPDATE public.forms SET data='{"payments":{"bankEnabled":false,"cashEnabled":true,"providerConnections":{}},"payment_deadline":{"mode":"none"}}',bank_account=NULL WHERE id=(x->>'form')::bigint;
 result:=public.create_ticket_order_internal_v1(pg_temp.checkout(x)||'{"client_capabilities":["cash_reservations","no_payment_deadline"]}'::jsonb);
 PERFORM assert_eq(result->>'code','200','cash fills capacity: '||result::text);
 oid:=(result#>>'{order,id}')::bigint;
 registered:=pg_temp.register(x,1);
 PERFORM public.update_order_and_tickets_to_storno_221(oid);
 ids:=pg_temp.ticket_ids((registered->>'order')::bigint);
 offer:=pg_temp.offer(x,(registered->>'order')::bigint,1);
 result:=public.execute_waitlist_command_client_sync_v1('accept',jsonb_build_object('offerId',offer->'id','ticketIds',to_jsonb(ids),
  'orderDetails',pg_temp.checkout(x,ids)||'{"client_capabilities":["cash_reservations","no_payment_deadline"]}'::jsonb),gen_random_uuid(),gen_random_uuid(),(x->>'actor')::uuid);
 PERFORM assert_eq(result->>'code','200','cash offer uses shared finalizer: '||result::text);
 oid:=(result#>>'{data,order,id}')::bigint;
 PERFORM assert_eq(pg_temp.ticket_ids(oid),ids,'cash acceptance retains waiting ticket identity');
 PERFORM assert_eq((SELECT state FROM eshop.orders WHERE id=oid),'ordered','cash acceptance is reservation, not payment');
 PERFORM assert_true((SELECT payment_method='cash' AND bank_account IS NULL AND deadline IS NULL FROM eshop.payment_info WHERE id=(SELECT payment_info FROM eshop.orders WHERE id=oid)),'cash offer snapshot without bank/deadline');
END $$;
ROLLBACK;
