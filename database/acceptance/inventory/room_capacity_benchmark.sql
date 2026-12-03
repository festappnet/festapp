-- Run against an isolated Festapp database with psql -v ON_ERROR_STOP=1.
-- Five warm-up runs followed by 60 samples per path.
BEGIN;
DO $$
DECLARE
 org bigint; un bigint; occ bigint; fkey uuid:=gen_random_uuid(); fid bigint; pt bigint;
 product bigint; regular bigint; room_pool bigint; general_pool bigint; oid bigint;
 ticket bigint; opt bigint; ctx bigint; i integer; pass integer;
 t timestamptz; elapsed float8; staged jsonb;
 room_ms float8[] := '{}'; plain_ms float8[] := '{}'; solver_ms float8[] := '{}';
 rooms integer[] := ARRAY(SELECT 2 + value % 7 FROM generate_series(1,100) AS numbers(value));
BEGIN
 INSERT INTO public.organizations(title) VALUES('Local room benchmark') RETURNING id INTO org;
 INSERT INTO public.units(title,organization) VALUES('Local room benchmark',org) RETURNING id INTO un;
 INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time,features)
 VALUES('Local room benchmark',org,un,gen_random_uuid()::text,now(),now()+interval '1 day',
 '[{"code":"services","is_enabled":true,"services_mode":"capacity_groups","room_rules_enabled":true}]') RETURNING id INTO occ;
 INSERT INTO public.forms(occasion,key,link,is_open) VALUES(occ,fkey,gen_random_uuid()::text,true) RETURNING id INTO fid;
 INSERT INTO eshop.product_types(title,type,occasion) VALUES('Lodging','other',occ) RETURNING id INTO pt;
 INSERT INTO public.form_fields(form,type,is_ticket_field,product_type,is_hidden)
 VALUES(fid,'product_type',true,pt,false),(fid,'sex',true,NULL,false);
 INSERT INTO eshop.products(title,price,currency_code,occasion,product_type,is_hidden)
 VALUES('Lodging',0,'CZK',occ,pt,false) RETURNING id INTO product;
 INSERT INTO eshop.products(title,price,currency_code,occasion,product_type,is_hidden)
 VALUES('General',0,'CZK',occ,pt,false) RETURNING id INTO regular;
 INSERT INTO public.inventory_pools(title,occasion) VALUES('Rooms',occ) RETURNING id INTO room_pool;
 INSERT INTO public.inventory_pools(title,occasion) VALUES('General',occ) RETURNING id INTO general_pool;
 INSERT INTO public.resources(title,occasion,inventory_pool,capacity,booking_rules)
 SELECT 'Room '||value,occ,room_pool,5,CASE WHEN value=1 THEN '{"room_occupancy_mode":"exclusive"}' ELSE '{}' END::jsonb
 FROM generate_series(1,100) AS numbers(value);
 INSERT INTO public.resources(title,occasion,inventory_pool,capacity) VALUES('General stock',occ,general_pool,500);
 FOR i IN 1..3 LOOP
  INSERT INTO public.inventory_contexts(title,inventory_pool) VALUES('Night '||i,room_pool) RETURNING id INTO ctx;
  INSERT INTO eshop.product_inventory_contexts(product,inventory_context,quantity) VALUES(product,ctx,1);
  INSERT INTO public.inventory_contexts(title,inventory_pool) VALUES('Date '||i,general_pool) RETURNING id INTO ctx;
  INSERT INTO eshop.product_inventory_contexts(product,inventory_context,quantity) VALUES(regular,ctx,1);
 END LOOP;
 PERFORM public.adjust_spot_capacity_for_pool(room_pool);
 PERFORM public.adjust_spot_capacity_for_pool(general_pool);
 INSERT INTO eshop.orders(occasion,form,order_sequence,order_symbol,state)
 VALUES(occ,fid,public.next_order_sequence(occ),public.generate_order_symbol(),'ordered') RETURNING id INTO oid;
 FOR i IN 1..400 LOOP
  INSERT INTO eshop.tickets(occasion,state) VALUES(occ,'ordered') RETURNING id INTO ticket;
  INSERT INTO eshop.order_product_ticket("order",ticket,product) VALUES(oid,ticket,product) RETURNING id INTO opt;
  INSERT INTO eshop.ticket_room_preferences(ticket,sex) VALUES(ticket,CASE WHEN i%2=0 THEN 'male' ELSE 'female' END);
  UPDATE eshop.spots SET order_product_ticket=opt
  WHERE id IN (SELECT min(s.id) FROM eshop.spots s JOIN public.inventory_contexts c ON c.id=s.inventory_context
   WHERE c.inventory_pool=room_pool AND s.order_product_ticket IS NULL GROUP BY c.id);
 END LOOP;
 UPDATE eshop.spots s SET order_product_ticket = opt
 WHERE s.id IN (SELECT id FROM (
   SELECT s1.id,row_number() OVER (PARTITION BY c.id ORDER BY s1.id) AS position
   FROM eshop.spots s1 JOIN public.inventory_contexts c ON c.id=s1.inventory_context
   WHERE c.inventory_pool=general_pool) ranked WHERE position<=400);
 SELECT jsonb_agg(jsonb_build_object('sex',CASE WHEN person%2=0 THEN 'male' ELSE 'female' END,'products',jsonb_build_array(product)))
 INTO staged FROM generate_series(1,10) person;
 FOR pass IN 1..65 LOOP
  t:=clock_timestamp();
  PERFORM public.room_capacity_fits_internal(247,249,0,0,0,rooms);
  elapsed:=extract(epoch FROM clock_timestamp()-t)*1000;
  IF pass>5 THEN solver_ms:=solver_ms||elapsed; END IF;
  t:=clock_timestamp();
  ASSERT (public.check_form_room_capacity(fkey,staged)->>'available')::boolean;
  elapsed:=extract(epoch FROM clock_timestamp()-t)*1000;
  IF pass>5 THEN room_ms:=room_ms||elapsed; END IF;
  t:=clock_timestamp();
  ASSERT public.is_product_dynamically_available(regular);
  elapsed:=extract(epoch FROM clock_timestamp()-t)*1000;
  IF pass>5 THEN plain_ms:=plain_ms||elapsed; END IF;
 END LOOP;
 RAISE NOTICE 'Room solver ms (p50/p95): %', (SELECT percentile_cont(ARRAY[0.5,0.95]) WITHIN GROUP(ORDER BY x) FROM unnest(solver_ms) x);
 RAISE NOTICE 'Room checkout read ms (p50/p95): %', (SELECT percentile_cont(ARRAY[0.5,0.95]) WITHIN GROUP(ORDER BY x) FROM unnest(room_ms) x);
 RAISE NOTICE 'Regular product read ms (p50/p95): %', (SELECT percentile_cont(ARRAY[0.5,0.95]) WITHIN GROUP(ORDER BY x) FROM unnest(plain_ms) x);
END $$;
ROLLBACK;
