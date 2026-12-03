CREATE OR REPLACE FUNCTION public.get_room_setup(p_pool bigint, p_after_ticket bigint DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
    v_occasion bigint;
BEGIN
    SELECT occasion INTO v_occasion FROM public.inventory_pools WHERE id = p_pool;
    IF v_occasion IS NULL OR public.can_read_orders(v_occasion) IS NOT TRUE THEN
        RAISE insufficient_privilege USING MESSAGE = 'order reader required';
    END IF;

    RETURN jsonb_build_object('people', (
        SELECT coalesce(jsonb_agg(row_data ORDER BY ticket), '[]')
        FROM (
            SELECT t.id AS ticket, jsonb_build_object(
                'id', t.id, 'symbol', t.ticket_symbol, 'orderSymbol', o.order_symbol,
                'contexts', jsonb_agg(DISTINCT coalesce(c.title,c.block_date::text))
            ) AS row_data
            FROM public.inventory_contexts c
            JOIN eshop.spots s ON s.inventory_context = c.id
            JOIN eshop.order_product_ticket opt ON opt.id = s.order_product_ticket
            JOIN eshop.tickets t ON t.id = opt.ticket
            JOIN eshop.orders o ON o.id = opt."order"
            LEFT JOIN eshop.ticket_room_preferences pref ON pref.ticket = t.id
            LEFT JOIN public.resource_slots rs ON rs.id = s.resource_slot
            LEFT JOIN public.resources r ON r.id = coalesce(rs.resource,s.resource)
            WHERE c.inventory_pool = p_pool AND t.id > p_after_ticket AND pref.ticket IS NULL
              AND public.room_ticket_answer_internal(o.form,t.data) IS NULL
              AND (r.booking_rules->>'room_occupancy_mode') IS DISTINCT FROM 'mixed'
            GROUP BY t.id,t.ticket_symbol,o.id,o.order_symbol
            ORDER BY t.id LIMIT 40
        ) missing
    ), 'forms', (
        SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'title',title,'link',link) ORDER BY id),'[]')
        FROM public.forms source_form
        WHERE EXISTS (
            SELECT 1 FROM public.inventory_contexts c
            JOIN eshop.product_inventory_contexts pic ON pic.inventory_context = c.id
            JOIN eshop.products p ON p.id = pic.product AND NOT p.is_hidden
            JOIN public.form_fields f ON f.product_type = p.product_type AND NOT f.is_hidden
            WHERE c.inventory_pool = p_pool AND f.form = source_form.id)
          AND (SELECT count(*) FROM public.form_fields
               WHERE form = source_form.id AND type = 'sex' AND is_ticket_field AND NOT is_hidden) <> 1
    ));
END $$;

CREATE OR REPLACE FUNCTION public.save_room_ticket_sex(p_pool bigint, p_ticket bigint, p_sex text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
    v_order bigint;
    v_occasion bigint;
BEGIN
    IF p_sex IS NULL OR p_sex NOT IN ('male','female') THEN
        RAISE invalid_parameter_value USING MESSAGE = 'invalid room sex';
    END IF;
    SELECT occasion INTO v_occasion FROM public.inventory_pools WHERE id = p_pool;
    IF v_occasion IS NULL OR public.can_write_orders(v_occasion) IS NOT TRUE THEN
        RAISE insufficient_privilege USING MESSAGE = 'order editor required';
    END IF;
    SELECT min(opt."order") INTO v_order FROM eshop.order_product_ticket opt
    JOIN eshop.spots s ON s.order_product_ticket = opt.id
    JOIN public.inventory_contexts c ON c.id = s.inventory_context
    WHERE opt.ticket = p_ticket AND c.inventory_pool = p_pool AND s.occasion = v_occasion;
    IF v_order IS NULL THEN
        RAISE insufficient_privilege USING MESSAGE = 'ticket outside the inventory pool';
    END IF;

    PERFORM public.lock_ticket_order_products_internal(v_order);
    PERFORM 1 FROM eshop.tickets t WHERE id = p_ticket AND occasion = v_occasion FOR UPDATE;
    IF NOT FOUND OR NOT EXISTS (
        SELECT 1 FROM eshop.order_product_ticket opt
        JOIN eshop.spots s ON s.order_product_ticket = opt.id
        JOIN public.inventory_contexts c ON c.id = s.inventory_context
        WHERE opt.ticket = p_ticket AND opt."order" = v_order AND c.inventory_pool = p_pool
    ) THEN
        RAISE serialization_failure USING MESSAGE = 'ticket assignment changed';
    END IF;
    INSERT INTO eshop.ticket_room_preferences(ticket,sex) VALUES(p_ticket,p_sex)
    ON CONFLICT(ticket) DO UPDATE SET sex=excluded.sex;
    PERFORM public.assert_room_context_internal(affected.id)
    FROM (SELECT DISTINCT s.inventory_context AS id
          FROM eshop.spots s JOIN eshop.order_product_ticket opt ON opt.id = s.order_product_ticket
          WHERE opt.ticket = p_ticket AND s.inventory_context IS NOT NULL) affected
    ORDER BY affected.id;
END $$;

REVOKE ALL ON FUNCTION public.get_room_setup(bigint,bigint), public.save_room_ticket_sex(bigint,bigint,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_room_setup(bigint,bigint), public.save_room_ticket_sex(bigint,bigint,text) TO authenticated;
