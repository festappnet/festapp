CREATE FUNCTION pg_temp.checked_order_seating(p_order bigint,p_tickets jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $checked$
DECLARE actual jsonb; batch jsonb; reference jsonb; foreign_order bigint:=-p_order;
BEGIN
 actual:=public.order_tickets_with_seating_internal(p_order,p_tickets);
 reference:=actual;
 batch:=public.order_tickets_with_seating_bulk_internal(jsonb_build_object(p_order::text,coalesce(p_tickets,'[]'),foreign_order::text,coalesce(p_tickets,'[]')));
 PERFORM assert_eq(batch->p_order::text,reference,'bulk seating projection matches existing single-order reader');
 PERFORM assert_eq(batch->foreign_order::text,public.order_tickets_with_seating_internal(foreign_order,p_tickets),'bulk seating never borrows another order assignment');
 RETURN actual;
END;
$checked$;
SELECT assert_eq(public.order_seating_placement_internal('table','Stůl 4'),
 '{"labelKey":"table","value":"4"}'::jsonb,'Use a localized table heading once');
SELECT assert_eq(public.order_seating_placement_internal('couch','Couch 2'),
 '{"labelKey":"couch","value":"2"}'::jsonb,'Use the physical couch kind');
SELECT assert_eq(public.order_seating_placement_internal('standing','Parket VIP'),
 '{"labelKey":"standingPlace","value":"Parket VIP","separator":": "}'::jsonb,'Label purchased standing area');
SELECT assert_eq(public.order_seating_placement_internal(NULL,'4'),
 '{"labelKey":"group","value":"4"}'::jsonb,'Unknown numeric group stays neutral');
SELECT assert_eq(public.order_seating_placement_internal(NULL,'Terasa'),
 '{"value":"Terasa"}'::jsonb,'Keep a custom name for unspecified legacy groups');

DO $$
DECLARE reader uuid; occasion_link text; grid jsonb; grid_order jsonb;
 grid_options jsonb := '{"ticket_grid":true,"include_spots":true,"include_full_order_data":true}';
 org bigint; unit_id bigint; occ bigint; bp bigint; unrelated_bp bigint; ord bigint; other_ord bigint; typ bigint; prod bigint; ticket bigint; opt bigint; seat bigint; original jsonb; result jsonb; pool_id bigint; context_id bigint; fid bigint; area_id uuid:=gen_random_uuid(); overview jsonb; group_node uuid:=gen_random_uuid(); seat_node uuid:=gen_random_uuid(); physical_node uuid:=gen_random_uuid(); view_token text:=encode(extensions.gen_random_bytes(32),'hex');
BEGIN
 INSERT INTO public.organizations(title) VALUES('Seating test') RETURNING id INTO org;
 INSERT INTO public.units(title,organization) VALUES('Unit',org) RETURNING id INTO unit_id;
 INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time) VALUES('Seats',org,unit_id,'seat-test-'||gen_random_uuid(),now(),now()+interval '1 day') RETURNING id INTO occ;
 INSERT INTO eshop.product_types(occasion,title,type) VALUES(occ,'Místo','spot') RETURNING id INTO typ;
 INSERT INTO eshop.products(product_type,title,price,currency_code) VALUES(typ,'Místo',450,'CZK') RETURNING id INTO prod;
 INSERT INTO eshop.orders(occasion,order_sequence,order_symbol,state,data) VALUES(occ,public.next_order_sequence(occ),public.generate_order_symbol(),'paid','{}') RETURNING id INTO ord;
 INSERT INTO eshop.orders(occasion,order_sequence,order_symbol,state,data) VALUES(occ,public.next_order_sequence(occ),public.generate_order_symbol(),'paid','{}') RETURNING id INTO other_ord;
 INSERT INTO eshop.tickets(occasion,ticket_symbol,state) VALUES(occ,'SEAT-TEST','paid') RETURNING id INTO ticket;
 INSERT INTO eshop.order_product_ticket("order",product,ticket) VALUES(ord,prod,ticket) RETURNING id INTO opt;
 INSERT INTO eshop.blueprints(organization,occasion,title) VALUES(org,occ,'Hall') RETURNING id INTO bp;
 INSERT INTO eshop.spots(occasion,title,blueprint,order_product_ticket) VALUES(occ,'3',bp,opt) RETURNING id INTO seat;
 UPDATE eshop.blueprints SET layout=jsonb_set(layout,'{nodes}',jsonb_build_array(
  jsonb_build_object('id',group_node,'kind','group','label','7','width',1,'height',1,'transform',jsonb_build_object('x',0,'y',0,'rotation',0)),
  jsonb_build_object('id',seat_node,'kind','seat','parentId',group_node,'width',40,'height',40,'transform',jsonb_build_object('x',60,'y',60,'rotation',0)))) WHERE id=bp;
 INSERT INTO eshop.blueprint_seat_bindings(blueprint,node_id,spot,group_node) VALUES(bp,seat_node,seat,group_node);
 original:=jsonb_build_array(jsonb_build_object('id',ticket,'products',jsonb_build_array(jsonb_build_object('id',prod,'title','Místo','price',450))));
 result:=pg_temp.checked_order_seating(ord,original);
 PERFORM assert_eq(public._swap_spots_generate_product_json(prod,seat)->>'spot_group_title','7','Seat swaps preserve table metadata');
 PERFORM assert_eq(result#>>'{0,products,0,spot_title}','3','Existing order resolves seat');
 PERFORM assert_eq(result#>>'{0,products,0,spot_group_title}','7','Existing order resolves table');
 PERFORM assert_eq(result#>>'{0,products,0,price}','450','Price preserved');
 PERFORM assert_eq(pg_temp.checked_order_seating(other_ord,original),original,'Foreign order cannot enrich from another order');
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,'[]'),'[]'::jsonb,'Empty admissions preserved');
 -- A current seat overrides standing in an older purchase snapshot.
 UPDATE eshop.orders SET data=jsonb_build_object('tickets',
   jsonb_set(original,'{0,products,0,is_standing}','true')) WHERE id=ord;
 SELECT value INTO grid_order FROM jsonb_array_elements(public.ticket_grid_orders_internal(occ)->'orders')
 WHERE (value->>'id')::bigint=ord;
 PERFORM assert_eq(grid_order#>>'{data,tickets,0,products,0,is_standing}','false','Seat supersedes old standing flag');
 UPDATE eshop.spots SET title='4' WHERE id=seat;
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,result)#>>'{0,products,0,spot_title}','4','Current assignment takes precedence');
 UPDATE eshop.blueprints SET layout=jsonb_set(layout,'{nodes,0,label}','"B12"'::jsonb) WHERE id=bp;
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,result)#>>'{0,products,0,spot_group_title}','B12','Saved canonical table label is used');
 PERFORM assert_eq(public.get_tickets_with_details(ord)#>>'{0,order_product_ticket,0,spot_group_title}','B12','Email ticket delivery resolves saved canonical table names');
 UPDATE eshop.blueprints SET layout=jsonb_set(layout,'{nodes,0,kind}','"table"') WHERE id=bp;
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,original)#>>'{0,products,0,spot_group_kind}','table','A table is classified from the layout');
 PERFORM assert_eq(public.get_tickets_with_details(ord)#>>'{0,order_product_ticket,0,spot_group_kind}','table','Wallet and ticket delivery receive the physical kind');
 UPDATE eshop.blueprints SET layout=jsonb_set(layout,'{nodes,0}',(layout#>'{nodes,0}')||'{"kind":"furniture","furniture":"couch"}') WHERE id=bp;
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,original)#>>'{0,products,0,spot_group_kind}','couch','Couch remains distinct from a table');
 PERFORM assert_eq(public.get_ticket_details_for_generating(ticket)#>>'{ticket,order_product_ticket,0,spot_group_kind}','couch','PDF receives the couch category');
 UPDATE eshop.blueprints SET layout=jsonb_set(layout,'{nodes}',
   jsonb_build_array((layout#>'{nodes,0}')||'{"kind":"group"}',
     (layout#>'{nodes,1}')||jsonb_build_object('parentId',physical_node),
     jsonb_build_object('id',physical_node,'kind','table','parentId',group_node,'label','4'))) WHERE id=bp;
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,original)#>>'{0,products,0,spot_group_kind}','table',
   'Physical table is detected inside the named commercial group');
 UPDATE eshop.blueprints SET layout=jsonb_set(layout,'{nodes,0,label}','""') WHERE id=bp;
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,original)#>>'{0,products,0,spot_group_title}','4',
   'A physical assembly supplies its name when the commercial group is unnamed');
 UPDATE eshop.blueprints SET layout=jsonb_set(layout,'{nodes,1}',(layout#>'{nodes,1}')-'parentId') WHERE id=bp;
 UPDATE eshop.blueprint_seat_bindings SET group_node=NULL WHERE spot=seat;
 PERFORM assert_true(pg_temp.checked_order_seating(ord,result)#>>'{0,products,0,spot_group_title}' IS NULL,'Ungrouped assignment clears stale table');
 UPDATE eshop.spots SET order_product_ticket=NULL WHERE id=seat;
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,result),result,'Released seats retain historical snapshot');
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,original),original,'Absent historical metadata is not invented');
 -- Standing is identified by the actual allocated inventory context and the
 -- order form's blueprint, never by the generic product name.
 INSERT INTO public.inventory_pools(occasion,title,type,sellable_capacity) VALUES(occ,'Standing','generic',2) RETURNING id INTO pool_id;
 INSERT INTO public.inventory_contexts(inventory_pool,title) VALUES(pool_id,'Standing') RETURNING id INTO context_id;
 INSERT INTO public.forms(occasion,blueprint,title,link,is_open,type) VALUES(occ,bp,'Standing test','standing-test-'||gen_random_uuid(),true,'ticket') RETURNING id INTO fid;
 UPDATE eshop.orders SET form=fid WHERE id=ord;
 UPDATE eshop.blueprints SET layout=layout||jsonb_build_object('nodes',jsonb_build_array(jsonb_build_object('id',area_id,'kind','capacityArea','label','Parket VIP'))) WHERE id=bp;
 INSERT INTO eshop.blueprint_area_bindings(blueprint,node_id,inventory_context,product) VALUES(bp,area_id,context_id,prod);
 UPDATE eshop.spots SET blueprint=NULL,title=NULL,inventory_context=context_id,order_product_ticket=opt WHERE id=seat;
 result:=pg_temp.checked_order_seating(ord,original);
 PERFORM assert_eq(result#>>'{0,products,0,standing_area_title}','Parket VIP','Allocated standing resolves its actual area name');
 PERFORM assert_eq(result#>>'{0,products,0,is_standing}','true','Standing classification is explicit');
 PERFORM assert_eq(public.get_tickets_with_details(ord)#>>'{0,order_product_ticket,0,standing_area_title}','Parket VIP','Standing area reaches Wallet and ticket delivery');
 PERFORM assert_eq(public.get_ticket_details_for_generating(ticket)#>>'{ticket,order_product_ticket,0,is_standing}','true','Standing admission stays present on the PDF');
 PERFORM assert_true(result#>>'{0,products,0,spot_title}' IS NULL,'Standing must not invent a seat number');
 PERFORM assert_eq(result#>>'{0,products,0,title}','Místo','Product title is preserved');
 PERFORM assert_eq(result#>>'{0,products,0,price}','450','Standing price is preserved');
 UPDATE eshop.orders SET data=jsonb_build_object('tickets',original) WHERE id=ord;
 INSERT INTO eshop.waitlist_capabilities(token_hash,organization_id,form_id,order_id,kind,expires_at)
 VALUES(encode(extensions.digest(view_token,'sha256'),'hex'),org,fid,ord,'order_view',now()+interval '1 day');
 overview:=public.get_customer_order_overview(view_token,ord);
 PERFORM assert_eq(overview->>'code','200','Standing order view retains capability access');
 PERFORM assert_eq(overview#>>'{orders,0,items,0,standingAreaTitle}','Parket VIP','Public order projection includes area name');
 PERFORM assert_eq(overview#>>'{orders,0,items,0,isStanding}','true','Public order projection classifies standing');
 PERFORM assert_eq(public.get_customer_order_overview(repeat('0',64),ord)->>'code','403','Invalid capability still denied');
 PERFORM assert_eq(pg_temp.checked_order_seating(other_ord,original),original,'Foreign order cannot resolve standing metadata');
 UPDATE eshop.products SET price=900 WHERE id=prod;
 UPDATE eshop.orders SET data=data||'{"email":"buyer@example.invalid","note":"omit"}'::jsonb WHERE id=ord;
 PERFORM pg_temp.adopt_public_link_fixtures();
 SELECT link INTO occasion_link FROM public.occasions WHERE id=occ;
 PERFORM public.create_user_for_test('ticket_grid_reader','grid-reader@example.invalid');
 reader:=public.get_user_id('ticket_grid_reader');
 UPDATE public.user_info SET organization=org WHERE id=reader;
 PERFORM set_config('request.jwt.claim.sub',reader::text,true);
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 SET LOCAL ROLE authenticated;
 PERFORM assert_eq(public.get_orders(occasion_link,NULL,grid_options)->>'code','403','Ticket grid requires order access');
 PERFORM assert_true(NOT has_function_privilege(current_user,'public.ticket_grid_orders_internal(bigint)','EXECUTE'),
   'Ticket projection cannot bypass order permissions');
 RESET ROLE;
 INSERT INTO public.occasion_users(occasion,"user",is_editor_order_view) VALUES(occ,reader,true);
 SET LOCAL ROLE authenticated;
 grid:=public.get_orders(occasion_link,NULL,grid_options);
 RESET ROLE;
 PERFORM assert_eq(grid->>'code','200','Order readers can load the ticket grid');
 PERFORM assert_eq(grid#>'{data,forms}','[]'::jsonb,'Ticket grid skips form capacity and definitions');
 PERFORM assert_eq(grid#>>'{data,spots,0,order_product_ticket}',opt::text,'Spot remains linked by allocation');
 SELECT value INTO grid_order FROM jsonb_array_elements(grid#>'{data,orders}') WHERE (value->>'id')::bigint=ord;
 PERFORM assert_eq(grid_order#>>'{data,email}','buyer@example.invalid','Ticket grid keeps buyer identity');
 PERFORM assert_true(NOT (grid_order->'data' ? 'note'),'Ticket grid excludes unrelated responses');
 PERFORM assert_eq(grid_order#>'{data,tickets,0,products,0}','{"price":450,"is_standing":true}'::jsonb,
   'Ticket grid uses the sold price and the current standing allocation');
 UPDATE public.forms SET blueprint=NULL WHERE id=fid;
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,original)#>>'{0,products,0,standing_area_title}','Parket VIP','Unique allocated inventory context resolves historical unbound forms');
 INSERT INTO eshop.blueprints(organization,occasion,title) VALUES(org,occ,'Other hall') RETURNING id INTO unrelated_bp;
 UPDATE public.forms SET blueprint=unrelated_bp WHERE id=fid;
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,original),original,'Unrelated form blueprint cannot identify standing');
 UPDATE public.forms SET blueprint=bp WHERE id=fid;
 UPDATE eshop.spots SET order_product_ticket=NULL WHERE id=seat;
 PERFORM assert_eq(pg_temp.checked_order_seating(ord,result),result,'Released standing preserves its historical name when present');
 UPDATE eshop.orders SET data=jsonb_build_object('tickets',result) WHERE id=ord;
 SELECT value INTO grid_order FROM jsonb_array_elements(public.ticket_grid_orders_internal(occ)->'orders')
 WHERE (value->>'id')::bigint=ord;
 PERFORM assert_eq(grid_order#>>'{data,tickets,0,products,0,is_standing}','true','Released standing keeps historical flag');
END $$;
