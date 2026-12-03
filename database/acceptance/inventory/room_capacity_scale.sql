-- Run only against an isolated Festapp database.
-- Example: psql -v ON_ERROR_STOP=1 -v rooms=500 -v min_beds=6 -v dates=5 -f database/acceptance/inventory/room_capacity_scale.sql
-- Each profile warms up for five rounds and then samples each outcome 60 times.
BEGIN;
SELECT set_config('festapp.local_room_count', :'rooms', true),
       set_config('festapp.local_room_min', :'min_beds', true),
       set_config('festapp.local_room_dates', :'dates', true);
DO $$
DECLARE
    n_rooms int := current_setting('festapp.local_room_count')::int;
    min_beds int := current_setting('festapp.local_room_min')::int;
    n_dates int := current_setting('festapp.local_room_dates')::int;
    org bigint; un bigint; occ bigint; fid bigint; pt bigint; product bigint;
    pool bigint; oid bigint; fkey uuid := gen_random_uuid();
    beds int; datasets text; attempt int; started timestamptz;
    accepted jsonb; blocked jsonb; result jsonb;
    accepted_ms double precision[] := '{}';
    rejected_ms double precision[] := '{}';
BEGIN
    INSERT INTO public.organizations(title) VALUES('Local capacity scale') RETURNING id INTO org;
    INSERT INTO public.units(title,organization) VALUES('Local capacity scale',org) RETURNING id INTO un;
    INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time,features)
    VALUES('Local capacity scale',org,un,gen_random_uuid()::text,now(),now()+interval '1 day',
        '[{"code":"services","is_enabled":true,"services_mode":"capacity_groups","room_rules_enabled":true}]')
    RETURNING id INTO occ;
    INSERT INTO public.forms(occasion,key,link,is_open) VALUES(occ,fkey,gen_random_uuid()::text,true) RETURNING id INTO fid;
    INSERT INTO eshop.product_types(title,type,occasion) VALUES('Lodging','other',occ) RETURNING id INTO pt;
    INSERT INTO public.form_fields(form,type,is_ticket_field,product_type,is_hidden)
    VALUES(fid,'product_type',true,pt,false),(fid,'sex',true,NULL,false);
    INSERT INTO eshop.products(title,price,currency_code,occasion,product_type,is_hidden)
    VALUES('Lodging',0,'CZK',occ,pt,false) RETURNING id INTO product;
    INSERT INTO public.inventory_pools(title,occasion) VALUES('Rooms',occ) RETURNING id INTO pool;
    CREATE TEMP TABLE scale_rooms ON COMMIT DROP AS
    WITH source AS (
        SELECT room, min_beds + room % 5 AS size,
            CASE WHEN room % 7 = 0 THEN 'mixed'
                 WHEN room % 11 = 0 THEN 'men_only'
                 WHEN room % 13 = 0 THEN 'women_only' ELSE 'exclusive' END AS mode
        FROM generate_series(1,n_rooms) AS rooms(room)
    ), inserted AS (
        INSERT INTO public.resources(title,occasion,inventory_pool,capacity,booking_rules)
        SELECT room::text,occ,pool,size,jsonb_build_object('room_occupancy_mode',mode)
        FROM source ORDER BY room RETURNING id,title,capacity,booking_rules
    )
    SELECT id, title::int AS room, capacity AS size, booking_rules->>'room_occupancy_mode' AS mode FROM inserted;
    INSERT INTO public.inventory_contexts(title,inventory_pool)
    SELECT 'Night '||n,pool FROM generate_series(1,n_dates) dates(n);
    INSERT INTO eshop.product_inventory_contexts(product,inventory_context,quantity)
    SELECT product,c.id,1 FROM public.inventory_contexts c WHERE c.inventory_pool=pool;
    PERFORM public.adjust_spot_capacity_for_pool(pool);
    SELECT sum(size) INTO beds FROM scale_rooms;
    SELECT string_agg(mode||'='||n,', ' ORDER BY mode) INTO datasets
    FROM (SELECT mode,count(*) n FROM scale_rooms GROUP BY mode) modes;
    CREATE TEMP TABLE scale_beds ON COMMIT DROP AS
    WITH all_beds AS (
        SELECT r.id AS resource,r.room,r.mode,s.bed,
               CASE WHEN r.mode='men_only' OR (r.mode='exclusive' AND r.room%2=0)
                       OR (r.mode='mixed' AND s.bed%2=0) THEN 'male'
                    ELSE 'female' END AS sex
        FROM scale_rooms r CROSS JOIN LATERAL generate_series(1,r.size) s(bed)
    ), vacancies AS (
        SELECT resource,bed FROM all_beds WHERE sex='female' AND mode<>'mixed' AND bed>1
        ORDER BY room DESC,bed DESC LIMIT 10
    )
    SELECT row_number() OVER (ORDER BY room,b.bed) AS seq,b.*,
           (v.resource IS NOT NULL) AS vacant,
           (b.mode='mixed' OR b.bed=1) AS fixed
    FROM all_beds b LEFT JOIN vacancies v USING(resource,bed);
    INSERT INTO eshop.orders(occasion,form,order_sequence,order_symbol,state)
    VALUES(occ,fid,public.next_order_sequence(occ),public.generate_order_symbol(),'ordered') RETURNING id INTO oid;
    CREATE TEMP TABLE scale_bookings ON COMMIT DROP AS
    WITH tickets AS (
        INSERT INTO eshop.tickets(occasion,state)
        SELECT occ,'ordered' FROM scale_beds WHERE NOT vacant ORDER BY seq
        RETURNING id
    ), numbered AS (
        SELECT id,row_number() OVER (ORDER BY id) n FROM tickets
    ), items AS (
        INSERT INTO eshop.order_product_ticket("order",ticket,product)
        SELECT oid,id,product FROM numbered RETURNING id,ticket
    ), assigned_beds AS (
        SELECT *,row_number() OVER (ORDER BY seq) n FROM scale_beds WHERE NOT vacant
    )
    SELECT b.*,i.id AS item,i.ticket FROM assigned_beds b JOIN numbered t USING(n) JOIN items i ON i.ticket=t.id;
    INSERT INTO eshop.ticket_room_preferences(ticket,sex) SELECT ticket,sex FROM scale_bookings;
    WITH slots AS (
        SELECT s.id,row_number() OVER(PARTITION BY s.inventory_context ORDER BY s.id) AS seq
        FROM eshop.spots s JOIN public.inventory_contexts c ON c.id=s.inventory_context WHERE c.inventory_pool=pool
    )
    UPDATE eshop.spots s SET order_product_ticket=b.item,resource=CASE WHEN b.fixed THEN b.resource END
    FROM slots slot JOIN scale_bookings b USING(seq) WHERE s.id=slot.id;
    ANALYZE eshop.spots;
    ANALYZE eshop.ticket_room_preferences;
    ANALYZE eshop.order_product_ticket;

    SELECT jsonb_agg(jsonb_build_object('sex','female','products',jsonb_build_array(product)))
    INTO accepted FROM generate_series(1,10);
    blocked := jsonb_build_array(jsonb_build_object('sex','male','products',jsonb_build_array(product)));
    FOR attempt IN 1..65 LOOP
        started := clock_timestamp();
        result := public.check_form_room_capacity(fkey,accepted);
        IF attempt > 5 THEN
            accepted_ms := accepted_ms || (1000*extract(epoch FROM clock_timestamp()-started))::double precision;
        END IF;
        ASSERT result->>'available'='true', result::text;

        started := clock_timestamp();
        result := public.check_form_room_capacity(fkey,blocked);
        IF attempt > 5 THEN
            rejected_ms := rejected_ms || (1000*extract(epoch FROM clock_timestamp()-started))::double precision;
        END IF;
        ASSERT result->>'errorCode'='ROOM_CAPACITY_EXCEEDED', result::text;
    END LOOP;
    RAISE NOTICE 'rooms %, beds % per date, dates %, room types [%], fixed % per date',n_rooms,beds,n_dates,datasets,
        (SELECT count(*) FROM scale_bookings WHERE fixed);
    RAISE NOTICE 'checkout allowed ms p50/p95 %', (SELECT percentile_cont(ARRAY[0.5,0.95]) WITHIN GROUP (ORDER BY x) FROM unnest(accepted_ms) x);
    RAISE NOTICE 'checkout denied ms p50/p95 %', (SELECT percentile_cont(ARRAY[0.5,0.95]) WITHIN GROUP (ORDER BY x) FROM unnest(rejected_ms) x);
END $$;
ROLLBACK;
