CREATE OR REPLACE FUNCTION public.check_form_room_capacity(p_form_key uuid, p_people jsonb, p_offer_id uuid DEFAULT NULL, p_offer_token text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
    v_form public.forms;
    v_context record;
    v_error text;
BEGIN
    SELECT f.* INTO v_form FROM public.forms f WHERE f.key = p_form_key;
    IF NOT FOUND OR (NOT v_form.is_open AND p_offer_id IS NULL) OR
       (public.is_demo_occasion(v_form.occasion) AND NOT public.can_read_demo_occasion(v_form.occasion))
    THEN
        RETURN jsonb_build_object('errorCode', 'ROOM_CHECK_UNAVAILABLE');
    END IF;
    IF p_offer_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM eshop.waitlist_offers w
        WHERE w.id = p_offer_id AND w.expires_at > statement_timestamp()
          AND public.check_waitlist_scope_internal(w.order_id,w.id,p_offer_token,auth.uid(),'read') = v_form.id
          AND EXISTS (SELECT 1 FROM eshop.waitlist_offer_slots s WHERE s.offer_id = w.id AND s.outcome = 'pending')
    ) THEN
        RETURN jsonb_build_object('errorCode', 'ROOM_CHECK_UNAVAILABLE');
    END IF;
    IF jsonb_typeof(p_people) IS DISTINCT FROM 'array'
       OR jsonb_array_length(p_people) > public.ticket_order_limit()
       OR octet_length(p_people::text) > 32768
    THEN
        RAISE invalid_parameter_value USING MESSAGE = 'invalid room capacity request';
    END IF;
    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_people) AS person(data)
        WHERE jsonb_typeof(person.data) <> 'object'
           OR jsonb_typeof(person.data->'products') IS DISTINCT FROM 'array'
    ) THEN
        RAISE invalid_parameter_value USING MESSAGE = 'invalid room capacity selections';
    END IF;

    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_people) AS person(data)
        CROSS JOIN LATERAL jsonb_array_elements_text(person.data->'products') AS selected(id)
        WHERE coalesce(selected.id, '') !~ '^[1-9][0-9]{0,17}$' OR NOT EXISTS (
            SELECT 1 FROM eshop.products p JOIN public.form_fields f ON f.product_type = p.product_type
            WHERE p.id = CASE WHEN selected.id ~ '^[1-9][0-9]{0,17}$' THEN selected.id::bigint END AND NOT p.is_hidden
              AND f.form = v_form.id AND f.is_ticket_field AND NOT f.is_hidden
        )
    ) THEN
        RETURN jsonb_build_object('errorCode', 'ROOM_CHECK_UNAVAILABLE');
    END IF;

    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_people) AS person(data)
        CROSS JOIN LATERAL jsonb_array_elements_text(person.data->'products') AS selected(id)
        JOIN eshop.products p ON p.id=selected.id::bigint
        WHERE p.maximum > 0
        GROUP BY p.id,p.maximum
        HAVING count(*) + (SELECT count(*) FROM eshop.order_product_ticket opt WHERE opt.product=p.id) > p.maximum
    ) THEN
        RETURN jsonb_build_object('errorCode', 'ROOM_CAPACITY_EXCEEDED');
    END IF;

    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_people) WITH ORDINALITY AS person(data, idx)
        CROSS JOIN LATERAL jsonb_array_elements_text(person.data->'products') AS selected(id)
        JOIN eshop.product_inventory_contexts pic ON pic.product = selected.id::bigint
        JOIN public.inventory_contexts c ON c.id = pic.inventory_context
        WHERE pic.quantity > 0 AND public.room_rules_apply_to_pool_internal(c.inventory_pool)
        GROUP BY person.idx,c.id HAVING sum(pic.quantity) > 1
    ) THEN
        RETURN jsonb_build_object('errorCode', 'ROOM_TOO_MANY_BEDS');
    END IF;

    FOR v_context IN
        SELECT c.id, c.inventory_pool, sum(pic.quantity) AS quantity,
            sum(pic.quantity) FILTER (WHERE person.data->>'sex' = 'male') AS men,
            sum(pic.quantity) FILTER (WHERE person.data->>'sex' = 'female') AS women,
            min(person.idx) FILTER (WHERE coalesce(person.data->>'sex', '') NOT IN ('male', 'female')) AS missing
        FROM jsonb_array_elements(p_people) WITH ORDINALITY AS person(data, idx)
        CROSS JOIN LATERAL jsonb_array_elements_text(person.data->'products') AS selected(id)
        JOIN eshop.product_inventory_contexts pic ON pic.product = selected.id::bigint
        JOIN public.inventory_contexts c ON c.id = pic.inventory_context
        WHERE pic.quantity > 0 AND public.room_rules_apply_to_pool_internal(c.inventory_pool)
        GROUP BY c.id, c.inventory_pool ORDER BY c.id
    LOOP
        IF v_context.missing IS NOT NULL THEN
            RETURN jsonb_build_object('errorCode', 'ROOM_SEX_REQUIRED', 'personIndex', v_context.missing - 1);
        END IF;
        IF EXISTS (
            SELECT 1 FROM eshop.spots s
            JOIN public.inventory_pools pool ON pool.id = v_context.inventory_pool
            WHERE s.inventory_context = v_context.id
            GROUP BY pool.sellable_capacity
            HAVING count(*) FILTER (WHERE s.order_product_ticket IS NOT NULL
                      OR (s.secret IS NOT NULL AND s.secret_expiration_time > statement_timestamp()))
                   + v_context.quantity > least(count(*), pool.sellable_capacity)
        ) THEN
            RETURN jsonb_build_object('errorCode', 'ROOM_CAPACITY_EXCEEDED');
        END IF;
        v_error := public.room_context_error_internal(v_context.id, coalesce(v_context.men, 0)::bigint, coalesce(v_context.women, 0)::bigint);
        IF v_error IS NOT NULL THEN
            RETURN jsonb_build_object('errorCode', 'ROOM_CAPACITY_EXCEEDED');
        END IF;
    END LOOP;
    RETURN jsonb_build_object('available', true);
END $$;

REVOKE ALL ON FUNCTION public.check_form_room_capacity(uuid,jsonb,uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.check_form_room_capacity(uuid,jsonb,uuid,text) TO anon, authenticated;
