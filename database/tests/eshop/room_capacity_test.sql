BEGIN;

DO $$
DECLARE
    rooms integer[];
    men integer;
    women integer;
    room_mixed integer;
    expected boolean;
BEGIN
    ASSERT public.room_capacity_fits_internal(250,250,0,0,0,array_fill(5,ARRAY[100]));
    ASSERT NOT public.room_capacity_fits_internal(251,249,0,0,0,array_fill(5,ARRAY[100]));
    ASSERT public.room_capacity_fits_internal(200000,130000,0,0,0,ARRAY[140000,130000,60000]);
    ASSERT NOT public.room_capacity_fits_internal(199999,130001,0,0,0,ARRAY[140000,130000,60000]);
    -- Independent exhaustive reference for every distribution of small rooms.
    FOREACH rooms SLICE 1 IN ARRAY ARRAY[[1,1,1,1],[1,2,3,4],[2,2,4,4],[1,3,3,5]] LOOP
        FOR men IN 0..14 LOOP
            FOR women IN 0..14 LOOP
                FOR room_mixed IN 0..3 LOOP
                    SELECT EXISTS (
                        SELECT 1 FROM generate_series(0,15) AS combinations(mask)
                        CROSS JOIN LATERAL (
                            SELECT coalesce(sum(capacity) FILTER (WHERE mask & (1 << (i::integer - 1)) <> 0), 0) AS men_beds,
                                   coalesce(sum(capacity) FILTER (WHERE mask & (1 << (i::integer - 1)) = 0), 0) AS women_beds
                            FROM unnest(rooms) WITH ORDINALITY AS rooms(capacity, i)
                        ) possible
                        WHERE greatest(0,men - possible.men_beds - 1)
                            + greatest(0,women - possible.women_beds - 2) <= room_mixed
                    ) INTO expected;
                    ASSERT public.room_capacity_fits_internal(men,women,1,2,room_mixed,rooms) = expected,
                        format('room capacities %s, men %s, women %s, mixed %s',rooms,men,women,room_mixed);
                END LOOP;
            END LOOP;
        END LOOP;
    END LOOP;
END $$;

DO $$
<<fixture>>
DECLARE
    org bigint; unit_id bigint; occ bigint; form_id bigint; form_key uuid := gen_random_uuid();
    type_id bigint; lodging bigint; general_product bigint; no_inventory bigint;
    rooms_pool bigint; general_pool bigint; rooms_context bigint; general_context bigint; second_context bigint;
    room_a bigint; room_b bigint; hold_id bigint;
    order_id bigint; ticket_id bigint; item_id bigint;
    i integer; result jsonb; payload jsonb;
    bank bigint; sex_field bigint; product_field bigint; regular_order bigint; late_context bigint;
    actor uuid; previous_features jsonb; legacy_ticket bigint; legacy_spot bigint; legacy_item bigint;
BEGIN
    INSERT INTO public.organizations(title) VALUES('Room capacity test') RETURNING id INTO org;
    INSERT INTO public.units(title,organization) VALUES('Room capacity test',org) RETURNING id INTO unit_id;
    INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time,features)
    VALUES('Room capacity test',org,unit_id,gen_random_uuid()::text,now(),now()+interval '1 day',
        '[{"code":"services","is_enabled":true,"services_mode":"capacity_groups","room_rules_enabled":true}]') RETURNING id INTO occ;
    INSERT INTO public.forms(occasion,key,link,is_open) VALUES(occ,form_key,gen_random_uuid()::text,true) RETURNING id INTO form_id;
    INSERT INTO eshop.product_types(title,type,occasion) VALUES('Accommodation','spot',occ) RETURNING id INTO type_id;
    INSERT INTO public.form_fields(form,type,is_ticket_field,product_type,is_hidden)
    VALUES(form_id,'product_type',true,type_id,false) RETURNING id INTO product_field;
    INSERT INTO public.form_fields(form,type,is_ticket_field,is_hidden)
    VALUES(form_id,'sex',true,false) RETURNING id INTO sex_field;
    INSERT INTO eshop.bank_accounts(title,account_number,type,supported_currencies)
    VALUES('Fixture','123/0100','FIO',ARRAY['CZK']) RETURNING id INTO bank;
    INSERT INTO eshop.unit_bank_accounts(unit,bank_account,priority) VALUES(unit_id,bank,1);
    INSERT INTO eshop.products(title,price,currency_code,occasion,product_type,is_hidden)
    VALUES('Lodging',0,'CZK',occ,type_id,false) RETURNING id INTO lodging;
    INSERT INTO eshop.products(title,price,currency_code,occasion,product_type)
    VALUES('General product',0,'CZK',occ,type_id) RETURNING id INTO general_product;
    INSERT INTO eshop.products(title,price,currency_code,occasion,product_type)
    VALUES('No inventory',0,'CZK',occ,type_id) RETURNING id INTO no_inventory;
    ASSERT public.is_product_dynamically_available(no_inventory);

    INSERT INTO public.inventory_pools(title,occasion,type,sellable_capacity)
    VALUES('General',occ,'other',3) RETURNING id INTO general_pool;
    INSERT INTO public.inventory_contexts(title,inventory_pool) VALUES('General date',general_pool) RETURNING id INTO general_context;
    INSERT INTO public.resources(title,occasion,inventory_pool,capacity) VALUES('General capacity',occ,general_pool,5);
    PERFORM public.adjust_spot_capacity_for_pool(general_pool);
    INSERT INTO eshop.product_inventory_contexts(product,inventory_context,quantity) VALUES(general_product,general_context,2);
    ASSERT public.is_product_dynamically_available(general_product);
    ASSERT NOT public.room_product_requires_answer_internal(general_product);
    UPDATE eshop.spots SET secret=gen_random_uuid(),secret_expiration_time=now()+interval '5 minutes'
    WHERE id IN (SELECT id FROM eshop.spots WHERE inventory_context=general_context ORDER BY id LIMIT 2);
    ASSERT NOT public.is_product_dynamically_available(general_product), 'temporary holds count against the commercial cap';
    SELECT min(id) INTO hold_id FROM eshop.spots WHERE inventory_context=general_context AND secret IS NOT NULL;
    UPDATE eshop.spots SET secret_expiration_time=now()-interval '1 minute' WHERE id=hold_id;
    ASSERT public.is_product_dynamically_available(general_product), 'expired holds free the capacity';
    UPDATE public.inventory_pools SET sellable_capacity=0 WHERE id=general_pool;
    ASSERT NOT public.is_product_dynamically_available(general_product), 'zero commercial capacity';
    UPDATE public.inventory_pools SET sellable_capacity=NULL WHERE id=general_pool;
    ASSERT public.is_product_dynamically_available(general_product), 'physical capacity without a commercial cap';
    INSERT INTO public.inventory_contexts(title,inventory_pool) VALUES('Second date',general_pool) RETURNING id INTO second_context;
    INSERT INTO eshop.product_inventory_contexts(product,inventory_context,quantity) VALUES(general_product,second_context,1);
    ASSERT NOT public.is_product_dynamically_available(general_product), 'all required dates need capacity';
    PERFORM public.adjust_spot_capacity_for_pool(general_pool);
    ASSERT public.is_product_dynamically_available(general_product);

    INSERT INTO public.inventory_pools(title,occasion,type)
    VALUES('Rooms',occ,'other') RETURNING id INTO rooms_pool;
    INSERT INTO public.inventory_contexts(title,inventory_pool) VALUES('Night',rooms_pool) RETURNING id INTO rooms_context;
    INSERT INTO public.resources(title,occasion,inventory_pool,capacity,booking_rules)
    VALUES('Room A',occ,rooms_pool,3,'{"room_occupancy_mode":"exclusive"}') RETURNING id INTO room_a;
    INSERT INTO public.resources(title,occasion,inventory_pool,capacity)
    VALUES('Room B',occ,rooms_pool,3) RETURNING id INTO room_b;
    INSERT INTO eshop.product_inventory_contexts(product,inventory_context,quantity) VALUES(lodging,rooms_context,1);

    ASSERT public.room_rules_apply_to_pool_internal(rooms_pool), 'generic Capacity groups use room rules';
    UPDATE public.occasions
    SET features = '[{"code":"services","is_enabled":true,"room_rules_enabled":true}]'
    WHERE id = occ;
    ASSERT NOT public.room_rules_apply_to_pool_internal(rooms_pool), 'generic pools belong to Capacity groups mode';
    UPDATE public.inventory_pools SET type = 'food' WHERE id = rooms_pool;
    ASSERT NOT public.room_rules_apply_to_pool_internal(rooms_pool), 'food is never room inventory';
    UPDATE public.inventory_pools SET type = 'accommodation' WHERE id = rooms_pool;
    ASSERT public.room_rules_apply_to_pool_internal(rooms_pool), 'legacy Stay supports room rules';
    ASSERT public.room_product_requires_answer_internal(lodging);
    UPDATE public.occasions
    SET features = '[{"code":"services","is_enabled":true,"services_mode":"stay","allow_accommodation":false,"room_rules_enabled":true}]'
    WHERE id = occ;
    ASSERT NOT public.room_rules_apply_to_pool_internal(rooms_pool), 'food-only Stay does not use room rules';
    UPDATE public.occasions
    SET features = '[{"code":"services","is_enabled":true,"services_mode":"stay","allow_accommodation":true,"room_rules_enabled":true}]'
    WHERE id = occ;

    PERFORM public.assert_room_form_internal(form_id);
    UPDATE public.form_fields SET is_hidden=true WHERE id=sex_field;
    BEGIN
        PERFORM public.assert_room_form_internal(form_id);
        RAISE EXCEPTION 'Visible lodging without a ticket sex field was accepted';
    EXCEPTION WHEN object_not_in_prerequisite_state THEN
        ASSERT SQLERRM::jsonb->>'errorCode'='ROOM_FORM_SEX_FIELD_REQUIRED', SQLERRM;
    END;
    UPDATE eshop.products SET is_hidden=true WHERE id=lodging;
    PERFORM public.assert_room_form_internal(form_id);
    UPDATE eshop.products SET is_hidden=false WHERE id=lodging;
    UPDATE public.form_fields SET is_hidden=true WHERE id=product_field;
    PERFORM public.assert_room_form_internal(form_id);
    UPDATE public.form_fields SET is_hidden=false WHERE id IN (product_field,sex_field);

    PERFORM public.adjust_spot_capacity_for_pool(rooms_pool);

    FOR i IN 1..5 LOOP
        INSERT INTO eshop.orders(occasion,form,order_sequence,order_symbol,state)
        VALUES(occ,form_id,public.next_order_sequence(occ),public.generate_order_symbol(),'ordered') RETURNING id INTO order_id;
        INSERT INTO eshop.tickets(occasion,state) VALUES(occ,'ordered') RETURNING id INTO ticket_id;
        INSERT INTO eshop.order_product_ticket("order",ticket,product)
        VALUES(order_id,ticket_id,lodging) RETURNING id INTO item_id;
        INSERT INTO eshop.ticket_room_preferences(ticket,sex)
        VALUES(ticket_id,CASE WHEN i <= 3 THEN 'male' ELSE 'female' END);
        PERFORM public.apply_allocations(order_id);
    END LOOP;
    ASSERT NOT EXISTS (SELECT 1 FROM eshop.spots WHERE inventory_context=rooms_context AND resource IS NOT NULL);
    ASSERT public.is_product_dynamically_available(lodging), 'ordinary capacity has one bed left';
    ASSERT public.room_product_can_fit_internal(lodging), 'someone can still use the remaining bed';

    result := public.check_form_room_capacity(form_key,jsonb_build_array(jsonb_build_object('sex','male','products',jsonb_build_array(lodging))));
    ASSERT result->>'errorCode'='ROOM_CAPACITY_EXCEEDED', result::text;
    result := public.check_form_room_capacity(form_key,jsonb_build_array(jsonb_build_object('sex','female','products',jsonb_build_array(lodging))));
    ASSERT result->>'available'='true', result::text;
    result := public.check_form_room_capacity(form_key,jsonb_build_array(jsonb_build_object('sex','','products',jsonb_build_array(lodging))));
    ASSERT result->>'errorCode'='ROOM_SEX_REQUIRED', result::text;

    INSERT INTO eshop.orders(occasion,form,order_sequence,order_symbol,state)
    VALUES(occ,form_id,public.next_order_sequence(occ),public.generate_order_symbol(),'ordered') RETURNING id INTO order_id;
    INSERT INTO eshop.tickets(occasion,state) VALUES(occ,'ordered') RETURNING id INTO ticket_id;
    INSERT INTO eshop.order_product_ticket("order",ticket,product)
    VALUES(order_id,ticket_id,lodging) RETURNING id INTO item_id;
    INSERT INTO eshop.ticket_room_preferences(ticket,sex) VALUES(ticket_id,'male');
    BEGIN
        PERFORM public.apply_allocations(order_id);
        RAISE EXCEPTION 'incompatible room allocation accepted';
    EXCEPTION WHEN object_not_in_prerequisite_state THEN
        ASSERT SQLERRM::jsonb->>'errorCode'='ROOM_CAPACITY_EXCEEDED', SQLERRM;
    END;
    ASSERT NOT EXISTS (SELECT 1 FROM eshop.spots WHERE order_product_ticket=item_id);
    UPDATE eshop.ticket_room_preferences SET sex='female' WHERE ticket=ticket_id;
    PERFORM public.apply_allocations(order_id);
    ASSERT NOT public.is_product_dynamically_available(lodging), 'last bed sold';
    UPDATE eshop.orders SET state='storno' WHERE id=order_id;
    PERFORM public.apply_allocations(order_id);
    ASSERT public.is_product_dynamically_available(lodging), 'storno restores availability';

    INSERT INTO public.inventory_contexts(title,inventory_pool)
    VALUES('Later night',rooms_pool) RETURNING id INTO late_context;
    INSERT INTO eshop.product_inventory_contexts(product,inventory_context,quantity)
    VALUES(lodging,late_context,1);
    PERFORM public.adjust_spot_capacity_for_pool(rooms_pool);
    SELECT min(id) INTO hold_id FROM eshop.spots WHERE inventory_context=late_context;
    UPDATE eshop.spots SET secret=gen_random_uuid(),secret_expiration_time=now()+interval '5 minutes'
    WHERE id=hold_id;
    payload := jsonb_build_array(jsonb_build_object('sex','female','products',jsonb_build_array(lodging)));
    ASSERT public.check_form_room_capacity(form_key,payload)->>'errorCode'='ROOM_CAPACITY_EXCEEDED',
        'an active hold with no compatible assignment on the later night must stop the whole cart';
    ASSERT NOT public.room_product_can_fit_internal(lodging), 'no compatible availability in the product catalog';
    UPDATE eshop.spots SET secret_expiration_time=now()-interval '1 minute' WHERE id=hold_id;
    ASSERT public.check_form_room_capacity(form_key,payload)->>'available'='true',
        'a later night becomes available after its hold expires';
    ASSERT public.room_product_can_fit_internal(lodging), 'a woman can use both nights after the hold expires';
    DELETE FROM eshop.product_inventory_contexts WHERE product=lodging AND inventory_context=late_context;


    result := public.get_form_bundle_internal(form_id,false)::jsonb;
    ASSERT result#>>'{data,fields,0,product_type_data,products,0,requires_room_sex}' = 'true'
        OR jsonb_path_exists(result, '$.data.fields[*].product_type_data.products[*] ? (@.requires_room_sex == true)'),
        'public catalog marks the room product';
    ASSERT EXISTS (SELECT 1
        FROM jsonb_path_query(result, '$.data.fields[*].product_type_data.products[*]') AS option
        WHERE option->>'id'=general_product::text AND option->>'is_dynamically_available'='true'
          AND option->>'requires_room_sex'='false'), 'ordinary product stays available in public catalog';

    payload := jsonb_build_object('form',form_key,'email','room-capacity@example.invalid',
        'ticket',jsonb_build_array(jsonb_build_object('fields',jsonb_build_array(
            jsonb_build_object('_subFieldId',product_field,'product_type',general_product)))));
    result := public.create_ticket_order_internal_v1(payload);
    ASSERT result->>'code'='200', result::text;
    regular_order := (result#>>'{order,id}')::bigint;
    ASSERT EXISTS (SELECT 1 FROM eshop.order_product_ticket WHERE "order"=regular_order AND product=general_product);

    payload := jsonb_set(payload,'{ticket,0,fields,0,product_type}',to_jsonb(lodging));
    result := public.create_ticket_order_internal_v1(payload);
    ASSERT result->>'errorCode'='ROOM_SEX_REQUIRED', result::text;
    payload := jsonb_set(payload,'{ticket,0,fields}',payload#>'{ticket,0,fields}' ||
        jsonb_build_array(jsonb_build_object('_subFieldId',sex_field,'sex','male')));
    result := public.create_ticket_order_internal_v1(payload);
    ASSERT result->>'errorCode'='ROOM_CAPACITY_EXCEEDED', result::text;
    payload := jsonb_set(payload,'{ticket,0,fields,1,sex}','"female"');
    result := public.create_ticket_order_internal_v1(payload);
    ASSERT result->>'code'='200', result::text;
    ASSERT EXISTS (SELECT 1 FROM eshop.order_product_ticket opt
        JOIN eshop.ticket_room_preferences pref ON pref.ticket=opt.ticket
        WHERE opt."order"=(result#>>'{order,id}')::bigint AND pref.sex='female');
    result := public.get_form_bundle_internal(form_id,false)::jsonb;
    ASSERT EXISTS (SELECT 1
        FROM jsonb_path_query(result, '$.data.fields[*].product_type_data.products[*]') AS option
        WHERE option->>'id'=lodging::text AND option->>'is_dynamically_available'='false'),
        'public availability changes immediately after the final compatible sale';

    -- Preparation accepts completed historical assignments in mixed rooms,
    -- and requires an explicit answer before a fixed room can be exclusive.
    PERFORM public.create_user_for_test('room-editor','room-editor@example.invalid');
    actor:=public.get_user_id('room-editor');
    UPDATE public.user_info SET organization=org WHERE id=actor;
    INSERT INTO public.occasion_users(occasion,"user",is_editor_order,is_editor_order_view) VALUES(occ,actor,true,true);
    PERFORM set_config('request.jwt.claim.sub',actor::text,true);
    PERFORM set_config('request.jwt.claim.role','authenticated',true);
    SELECT features INTO previous_features FROM public.occasions WHERE id=occ;
    UPDATE public.occasions SET features='[]' WHERE id=occ;
    -- Make room for a historical fixture by releasing the latest checkout.
    SELECT max(o.id) INTO order_id FROM eshop.orders o WHERE o.occasion=occ;
    UPDATE eshop.orders SET state='storno' WHERE id=order_id;
    PERFORM public.apply_allocations(order_id);
    INSERT INTO eshop.orders(occasion,form,order_sequence,order_symbol,state)
    VALUES(occ,form_id,public.next_order_sequence(occ),public.generate_order_symbol(),'ordered') RETURNING id INTO order_id;
    INSERT INTO eshop.tickets(occasion,state) VALUES(occ,'ordered') RETURNING id INTO legacy_ticket;
    INSERT INTO eshop.order_product_ticket("order",ticket,product)
    VALUES(order_id,legacy_ticket,lodging) RETURNING id INTO legacy_item;
    PERFORM public.apply_allocations(order_id);
    SELECT id INTO legacy_spot FROM eshop.spots WHERE order_product_ticket=legacy_item;
    result := public.get_room_setup(rooms_pool);
    ASSERT result#>>'{people,0,id}'=legacy_ticket::text AND result->'forms'='[]'::jsonb, result::text;
    UPDATE public.resources SET booking_rules='{"room_occupancy_mode":"mixed"}' WHERE id=room_b;
    PERFORM public.update_spot_assignments(jsonb_build_array(jsonb_build_object(
        'new_spot_id',legacy_spot,'resource_id',room_b,'inventory_context_id',rooms_context)));
    UPDATE public.occasions SET features=previous_features WHERE id=occ;
    PERFORM public.assert_room_pool_setup_internal(rooms_pool);
    ASSERT public.get_room_setup(rooms_pool)->'people'='[]'::jsonb;
    BEGIN
        UPDATE public.resources SET booking_rules='{"room_occupancy_mode":"exclusive"}' WHERE id=room_b;
        PERFORM public.assert_room_pool_setup_internal(rooms_pool);
        RAISE EXCEPTION 'room mode update accepted an unclassified person';
    EXCEPTION WHEN object_not_in_prerequisite_state THEN
        ASSERT SQLERRM::jsonb->>'errorCode'='ROOM_SEX_REQUIRED', SQLERRM;
    END;
    PERFORM public.save_room_ticket_sex(rooms_pool,legacy_ticket,'female');
    UPDATE public.resources SET booking_rules='{"room_occupancy_mode":"exclusive"}' WHERE id=room_b;
    PERFORM public.assert_room_pool_setup_internal(rooms_pool);
END $$;

ROLLBACK;
