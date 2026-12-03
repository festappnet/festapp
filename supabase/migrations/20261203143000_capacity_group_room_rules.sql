-- Add optional room occupancy rules to capacity groups.

-- SOURCE: inventory/room_capacity.sql
CREATE TABLE IF NOT EXISTS eshop.ticket_room_preferences (
    ticket bigint PRIMARY KEY REFERENCES eshop.tickets(id) ON DELETE CASCADE,
    sex text NOT NULL CHECK (sex IN ('male', 'female'))
);
ALTER TABLE eshop.ticket_room_preferences ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.ticket_room_preferences FROM PUBLIC, anon, authenticated, service_role;

-- Keep capacity reads scoped to the requested dates on a shared database.
CREATE INDEX IF NOT EXISTS spots_inventory_context_idx
    ON eshop.spots(inventory_context) WHERE inventory_context IS NOT NULL;

CREATE OR REPLACE FUNCTION public.room_rules_feature_enabled_internal(p_features jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = public, extensions AS $$
    SELECT coalesce(jsonb_path_exists(p_features,
        '$[*] ? (@.code == "services" && @.is_enabled == true && @.services_mode == "capacity_groups" && @.room_rules_enabled == true)'), false)
$$;

CREATE OR REPLACE FUNCTION public.room_rules_apply_to_pool_internal(p_pool bigint)
RETURNS boolean LANGUAGE sql STABLE SET search_path = public, extensions AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.inventory_pools p
        JOIN public.occasions o ON o.id = p.occasion
        WHERE p.id = p_pool AND coalesce(p.type, 'other') = 'other'
          AND public.room_rules_feature_enabled_internal(o.features)
          AND EXISTS (
              SELECT 1 FROM public.resources r WHERE r.inventory_pool = p.id
                AND r.booking_rules ? 'room_occupancy_mode'
          )
    )
$$;

-- An exclusive room contributes its entire capacity to one category in this
-- context. Reachable sums retain all possible ways to make that decision.
CREATE OR REPLACE FUNCTION public.room_capacity_fits_internal(
    p_men bigint, p_women bigint, p_men_beds bigint, p_women_beds bigint,
    p_mixed_beds bigint, p_exclusive_rooms integer[])
RETURNS boolean LANGUAGE plpgsql IMMUTABLE SET search_path = public, extensions AS $$
DECLARE
    v_total bigint;
    v_smallest integer;
    v_largest integer;
    v_bits bit varying;
    v_width integer;
    v_first_bit integer;
    v_low bigint;
    v_high bigint;
    v_room integer;
    v_remaining bigint;
    v_reachable bigint[] := ARRAY[0::bigint];
BEGIN
    SELECT coalesce(sum(capacity), 0), min(capacity), max(capacity)
    INTO v_total, v_smallest, v_largest
    FROM unnest(p_exclusive_rooms) AS rooms(capacity)
    WHERE capacity > 0;
    v_low := greatest(0, p_men - p_men_beds - p_mixed_beds);
    v_high := least(v_total, v_total + p_women_beds + p_mixed_beds - p_women);
    IF v_high < v_low OR greatest(0, p_men - p_men_beds) + greatest(0, p_women - p_women_beds) > v_total + p_mixed_beds THEN
        RETURN false;
    END IF;
    IF v_low = 0 OR v_high = v_total THEN
        RETURN true;
    END IF;

    -- Equal rooms can only produce multiples of their size.
    IF v_smallest = v_largest THEN
        RETURN ((v_low + v_smallest - 1) / v_smallest) * v_smallest <= v_high;
    END IF;

    -- Each bit represents a reachable number of beds. Shifting once for a
    -- room adds that room to every previously reachable sum at the same time.
    -- Cap the dense representation at 16 KiB for very large, sparse inputs.
    IF v_high < 131072 THEN
        v_width := v_high::integer + 1;
        v_first_bit := v_low::integer + 1;
        v_bits := set_bit(repeat('0', v_width)::bit varying, 0, 1);
        FOREACH v_room IN ARRAY p_exclusive_rooms LOOP
            IF v_room BETWEEN 1 AND v_high THEN
                v_bits := v_bits | (v_bits >> v_room);
                IF position(B'1' IN substring(v_bits FROM v_first_bit)) > 0 THEN
                    RETURN true;
                END IF;
            END IF;
        END LOOP;
        RETURN false;
    END IF;

    v_remaining := v_total;
    FOREACH v_room IN ARRAY p_exclusive_rooms LOOP
        v_remaining := v_remaining - v_room;
        SELECT array_agg(DISTINCT candidate.beds) INTO v_reachable
        FROM unnest(v_reachable) AS existing(beds)
        CROSS JOIN LATERAL (VALUES (existing.beds), (existing.beds + v_room)) AS candidate(beds)
        WHERE candidate.beds BETWEEN greatest(0, v_low - v_remaining) AND v_high;
        IF v_reachable IS NULL THEN
            RETURN false;
        END IF;
        IF EXISTS (SELECT 1 FROM unnest(v_reachable) AS attainable(beds) WHERE beds >= v_low) THEN
            RETURN true;
        END IF;
    END LOOP;
    RETURN false;
END $$;

CREATE OR REPLACE FUNCTION public.room_ticket_answer_internal(p_form bigint, p_ticket jsonb)
RETURNS text LANGUAGE sql STABLE SET search_path = public, extensions AS $$
    SELECT CASE WHEN count(*) = 1 AND min(answer.value) IN ('male', 'female') THEN min(answer.value) END
    FROM jsonb_array_elements(coalesce(p_ticket->'fields', '[]')) AS fields(field)
    CROSS JOIN LATERAL jsonb_each_text(fields.field) AS answer(id, value)
    JOIN public.form_fields f ON f.id::text = answer.id
    WHERE f.form = p_form AND f.is_ticket_field AND f.type = 'sex'
$$;

-- Aggregate occupied and free spots together. A historical answer is only
-- needed when the ticket has no normalized room preference.
CREATE OR REPLACE FUNCTION public.room_context_capacities_internal(p_contexts bigint[])
RETURNS TABLE(
    context_id bigint, physical bigint, booked bigint, sellable bigint,
    men_waiting bigint, women_waiting bigint, men_beds bigint, women_beds bigint,
    mixed_beds bigint, exclusive_rooms integer[], missing boolean, conflicting boolean)
LANGUAGE sql STABLE SET search_path = public, extensions AS $$
    WITH contexts AS MATERIALIZED (
        SELECT c.id, c.inventory_pool, p.sellable_capacity
        FROM public.inventory_contexts c
        JOIN public.inventory_pools p ON p.id = c.inventory_pool
        WHERE c.id = ANY(p_contexts)
    ), spots AS (
        SELECT s.inventory_context AS context_id,
               s.order_product_ticket IS NOT NULL OR
                   coalesce(s.secret IS NOT NULL AND s.secret_expiration_time > statement_timestamp(), false) AS consumed,
               coalesce(rs.resource, s.resource) AS room,
               CASE WHEN pref.sex IS NOT NULL THEN pref.sex
                    WHEN opt.ticket IS NOT NULL THEN (
                        SELECT public.room_ticket_answer_internal(o.form, t.data)
                        FROM eshop.tickets t, eshop.orders o
                        WHERE t.id = opt.ticket AND o.id = opt."order"
                    )
               END AS sex
        FROM eshop.spots s
        LEFT JOIN public.resource_slots rs ON rs.id = s.resource_slot
        LEFT JOIN eshop.order_product_ticket opt ON opt.id = s.order_product_ticket
        LEFT JOIN eshop.ticket_room_preferences pref ON pref.ticket = opt.ticket
        WHERE s.inventory_context = ANY(p_contexts)
    ), occupancy AS MATERIALIZED (
        SELECT s.context_id, CASE WHEN s.consumed THEN s.room END AS room,
               count(*) AS physical, count(*) FILTER (WHERE s.consumed) AS booked,
               count(*) FILTER (WHERE s.consumed AND s.sex = 'male') AS men,
               count(*) FILTER (WHERE s.consumed AND s.sex = 'female') AS women,
               count(*) FILTER (WHERE s.consumed AND s.sex IS NULL) AS unknown
        FROM spots s GROUP BY s.context_id, CASE WHEN s.consumed THEN s.room END
    ), stock AS (
        SELECT o.context_id, sum(o.physical)::bigint AS physical, sum(o.booked)::bigint AS booked,
               sum(o.men) FILTER (WHERE o.room IS NULL)::bigint AS men_waiting,
               sum(o.women) FILTER (WHERE o.room IS NULL)::bigint AS women_waiting,
               bool_or(o.unknown > 0) FILTER (WHERE o.room IS NULL) AS missing,
               bool_or(o.room IS NOT NULL AND r.id IS NULL) AS orphaned
        FROM occupancy o JOIN contexts c ON c.id = o.context_id
        LEFT JOIN public.resources r ON r.id = o.room AND r.inventory_pool = c.inventory_pool
        GROUP BY o.context_id
    ), rooms AS (
        SELECT c.id AS context_id, coalesce(r.booking_rules->>'room_occupancy_mode', 'exclusive') AS mode,
               r.capacity - coalesce(o.booked, 0) AS remaining,
               coalesce(o.men, 0) AS men, coalesce(o.women, 0) AS women,
               coalesce(o.unknown, 0) AS unknown
        FROM contexts c JOIN public.resources r ON r.inventory_pool = c.inventory_pool
        LEFT JOIN occupancy o ON o.context_id = c.id AND o.room = r.id
    ), room_supply AS (
        SELECT r.context_id,
            sum(r.remaining) FILTER (WHERE r.mode = 'men_only' OR (r.mode = 'exclusive' AND r.men > 0))::bigint AS men_beds,
            sum(r.remaining) FILTER (WHERE r.mode = 'women_only' OR (r.mode = 'exclusive' AND r.women > 0))::bigint AS women_beds,
            sum(r.remaining) FILTER (WHERE r.mode = 'mixed')::bigint AS mixed_beds,
            array_agg(r.remaining::integer ORDER BY r.remaining DESC)
                FILTER (WHERE r.mode = 'exclusive' AND r.men = 0 AND r.women = 0 AND r.remaining > 0) AS exclusive_rooms,
            bool_or(r.unknown > 0 AND r.mode <> 'mixed') AS missing,
            bool_or(r.remaining < 0 OR (r.mode = 'men_only' AND r.women > 0) OR (r.mode = 'women_only' AND r.men > 0)
                   OR (r.mode = 'exclusive' AND r.men > 0 AND r.women > 0)) AS conflicting
        FROM rooms r GROUP BY r.context_id
    )
    SELECT c.id, coalesce(s.physical, 0), coalesce(s.booked, 0), c.sellable_capacity,
           coalesce(s.men_waiting, 0), coalesce(s.women_waiting, 0),
           coalesce(r.men_beds, 0), coalesce(r.women_beds, 0), coalesce(r.mixed_beds, 0),
           coalesce(r.exclusive_rooms, '{}'),
           coalesce(s.missing, false) OR coalesce(r.missing, false),
           coalesce(s.orphaned, false) OR coalesce(r.conflicting, false)
    FROM contexts c
    LEFT JOIN stock s ON s.context_id = c.id
    LEFT JOIN room_supply r ON r.context_id = c.id
$$;

CREATE OR REPLACE FUNCTION public.room_context_error_internal(
    p_context bigint, p_extra_men bigint DEFAULT 0, p_extra_women bigint DEFAULT 0)
RETURNS text LANGUAGE plpgsql STABLE SET search_path = public, extensions AS $$
DECLARE
    v_pool bigint;
    v_capacity record;
BEGIN
    SELECT inventory_pool INTO v_pool FROM public.inventory_contexts WHERE id = p_context;
    IF NOT public.room_rules_apply_to_pool_internal(v_pool) THEN
        RETURN NULL;
    END IF;
    SELECT * INTO v_capacity FROM public.room_context_capacities_internal(ARRAY[p_context]);
    IF v_capacity.missing THEN
        RETURN 'ROOM_SEX_REQUIRED';
    END IF;
    IF v_capacity.conflicting OR NOT public.room_capacity_fits_internal(
        v_capacity.men_waiting + p_extra_men, v_capacity.women_waiting + p_extra_women,
        v_capacity.men_beds, v_capacity.women_beds, v_capacity.mixed_beds, v_capacity.exclusive_rooms)
    THEN
        RETURN 'ROOM_CAPACITY_EXCEEDED';
    END IF;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION public.assert_room_context_internal(p_context bigint)
RETURNS void LANGUAGE plpgsql SET search_path = public, extensions AS $$
DECLARE
    v_error text := public.room_context_error_internal(p_context);
BEGIN
    IF v_error IS NOT NULL THEN
        RAISE object_not_in_prerequisite_state USING MESSAGE = jsonb_build_object(
            'code', 1017, 'errorCode', v_error, 'inventoryContextId', p_context)::text;
    END IF;
END $$;

REVOKE ALL ON FUNCTION public.room_rules_feature_enabled_internal(jsonb),
    public.room_rules_apply_to_pool_internal(bigint),
    public.room_capacity_fits_internal(bigint,bigint,bigint,bigint,bigint,integer[]),
    public.room_ticket_answer_internal(bigint,jsonb),
    public.room_context_capacities_internal(bigint[]),
    public.room_context_error_internal(bigint,bigint,bigint),
    public.assert_room_context_internal(bigint) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.room_product_requires_answer_internal(p_product bigint)
RETURNS boolean LANGUAGE sql STABLE SET search_path = public, extensions AS $$
    SELECT EXISTS (
        SELECT 1 FROM eshop.product_inventory_contexts pic
        JOIN public.inventory_contexts c ON c.id = pic.inventory_context
        WHERE pic.product = p_product AND pic.quantity > 0 AND public.room_rules_apply_to_pool_internal(c.inventory_pool)
    )
$$;

CREATE OR REPLACE FUNCTION public.assert_room_form_internal(p_form bigint)
RETURNS void LANGUAGE plpgsql SET search_path = public, extensions AS $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM public.form_fields f
        JOIN eshop.products p ON p.product_type = f.product_type AND NOT p.is_hidden
        WHERE f.form = p_form AND NOT f.is_hidden AND public.room_product_requires_answer_internal(p.id)
    ) AND (SELECT count(*) FROM public.form_fields
           WHERE form = p_form AND type = 'sex' AND is_ticket_field AND NOT is_hidden) <> 1
    THEN
        RAISE object_not_in_prerequisite_state USING MESSAGE = jsonb_build_object(
            'code', 1017, 'errorCode', 'ROOM_FORM_SEX_FIELD_REQUIRED', 'formId', p_form)::text;
    END IF;
END $$;

CREATE OR REPLACE FUNCTION public.assert_room_pool_setup_internal(p_pool bigint)
RETURNS void LANGUAGE plpgsql SET search_path = public, extensions AS $$
BEGIN
    IF NOT public.room_rules_apply_to_pool_internal(p_pool) THEN
        RETURN;
    END IF;
    PERFORM public.assert_room_form_internal(affected.form)
    FROM (SELECT DISTINCT f.form FROM public.inventory_contexts c
          JOIN eshop.product_inventory_contexts pic ON pic.inventory_context = c.id
          JOIN eshop.products p ON p.id = pic.product AND NOT p.is_hidden
          JOIN public.form_fields f ON f.product_type = p.product_type AND NOT f.is_hidden
          WHERE c.inventory_pool = p_pool) affected;

    IF EXISTS (
        SELECT 1 FROM eshop.product_inventory_contexts pic
        JOIN public.inventory_contexts c ON c.id = pic.inventory_context
        WHERE c.inventory_pool = p_pool AND pic.quantity > 1
    ) THEN
        RAISE object_not_in_prerequisite_state USING MESSAGE = 'ROOM_PRODUCT_QUANTITY_EXCEEDS_ONE';
    END IF;

    IF EXISTS (SELECT 1 FROM public.inventory_contexts c
        JOIN eshop.spots s ON s.inventory_context = c.id
        WHERE c.inventory_pool = p_pool AND (s.blueprint IS NOT NULL OR EXISTS (
            SELECT 1 FROM eshop.blueprint_seat_bindings b WHERE b.spot = s.id)))
    THEN
        RAISE object_not_in_prerequisite_state USING MESSAGE = 'ROOM_POOL_HAS_BLUEPRINT_SEATS';
    END IF;

    INSERT INTO eshop.ticket_room_preferences(ticket, sex)
    SELECT DISTINCT t.id, historical.sex
    FROM public.inventory_contexts c
    JOIN eshop.spots s ON s.inventory_context = c.id
    JOIN eshop.order_product_ticket opt ON opt.id = s.order_product_ticket
    JOIN eshop.orders o ON o.id = opt."order"
    JOIN eshop.tickets t ON t.id = opt.ticket
    LEFT JOIN eshop.ticket_room_preferences pref ON pref.ticket = t.id
    CROSS JOIN LATERAL (SELECT public.room_ticket_answer_internal(o.form,t.data) AS sex) historical
    WHERE c.inventory_pool = p_pool AND pref.ticket IS NULL AND historical.sex IS NOT NULL
    ON CONFLICT(ticket) DO NOTHING;

    PERFORM public.assert_room_context_internal(c.id)
    FROM public.inventory_contexts c WHERE c.inventory_pool = p_pool ORDER BY c.id;
END $$;

REVOKE ALL ON FUNCTION public.room_product_requires_answer_internal(bigint),
    public.assert_room_form_internal(bigint), public.assert_room_pool_setup_internal(bigint)
    FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.room_product_can_fit_internal(p_product bigint)
RETURNS boolean LANGUAGE sql STABLE SET search_path = public, extensions AS $$
    WITH room_contexts AS MATERIALIZED (
        SELECT c.id, pic.quantity FROM eshop.product_inventory_contexts pic
        JOIN public.inventory_contexts c ON c.id = pic.inventory_context
        WHERE pic.product = p_product AND pic.quantity > 0 AND public.room_rules_apply_to_pool_internal(c.inventory_pool)
    )
    SELECT coalesce(bool_and(NOT c.missing AND NOT c.conflicting AND public.room_capacity_fits_internal(
               c.men_waiting + r.quantity, c.women_waiting,
               c.men_beds, c.women_beds, c.mixed_beds, c.exclusive_rooms)), true)
           OR coalesce(bool_and(NOT c.missing AND NOT c.conflicting AND public.room_capacity_fits_internal(
               c.men_waiting, c.women_waiting + r.quantity,
               c.men_beds, c.women_beds, c.mixed_beds, c.exclusive_rooms)), true)
    FROM public.room_context_capacities_internal(ARRAY(SELECT id FROM room_contexts)) c
    JOIN room_contexts r ON r.id = c.context_id
$$;

REVOKE ALL ON FUNCTION public.room_product_can_fit_internal(bigint)
    FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: inventory/room_setup.sql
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

-- SOURCE: eshop_forms/check_form_room_capacity.sql
CREATE OR REPLACE FUNCTION public.check_form_room_capacity(p_form_key uuid, p_people jsonb, p_offer_id uuid DEFAULT NULL, p_offer_token text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
    v_form public.forms;
    v_context record;
    v_demands jsonb;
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

    WITH person_contexts AS (
        SELECT c.id, person.idx, person.data->>'sex' AS sex, sum(pic.quantity) AS quantity
        FROM jsonb_array_elements(p_people) WITH ORDINALITY AS person(data, idx)
        CROSS JOIN LATERAL jsonb_array_elements_text(person.data->'products') AS selected(id)
        JOIN eshop.product_inventory_contexts pic ON pic.product = selected.id::bigint
        JOIN public.inventory_contexts c ON c.id = pic.inventory_context
        WHERE pic.quantity > 0 AND public.room_rules_apply_to_pool_internal(c.inventory_pool)
        GROUP BY c.id, person.idx, person.data->>'sex'
    ), demands AS (
        SELECT id, sum(quantity)::bigint AS quantity,
            coalesce(sum(quantity) FILTER (WHERE sex = 'male'), 0)::bigint AS men,
            coalesce(sum(quantity) FILTER (WHERE sex = 'female'), 0)::bigint AS women,
            min(idx) FILTER (WHERE coalesce(sex, '') NOT IN ('male', 'female')) AS missing,
            bool_or(quantity > 1) AS multiple_beds
        FROM person_contexts GROUP BY id
    )
    SELECT jsonb_agg(to_jsonb(demands)) INTO v_demands FROM demands;

    IF v_demands IS NULL THEN
        RETURN jsonb_build_object('available', true);
    END IF;
    SELECT d.multiple_beds, d.missing INTO v_context
    FROM jsonb_to_recordset(v_demands) AS d(id bigint, multiple_beds boolean, missing bigint)
    WHERE d.multiple_beds OR d.missing IS NOT NULL
    ORDER BY d.multiple_beds DESC, d.id LIMIT 1;
    IF FOUND THEN
        IF v_context.multiple_beds THEN
            RETURN jsonb_build_object('errorCode', 'ROOM_TOO_MANY_BEDS');
        END IF;
        RETURN jsonb_build_object('errorCode', 'ROOM_SEX_REQUIRED', 'personIndex', v_context.missing - 1);
    END IF;

    IF EXISTS (
        WITH demands AS MATERIALIZED (
            SELECT * FROM jsonb_to_recordset(v_demands) AS d(id bigint, quantity bigint, men bigint, women bigint)
        )
        SELECT 1
        FROM public.room_context_capacities_internal(ARRAY(SELECT id FROM demands)) c
        JOIN demands d ON d.id = c.context_id
        WHERE c.booked + d.quantity > least(c.physical, c.sellable) OR c.missing OR c.conflicting
           OR NOT public.room_capacity_fits_internal(
               c.men_waiting+d.men, c.women_waiting+d.women,
               c.men_beds,c.women_beds,c.mixed_beds,c.exclusive_rooms)
    ) THEN
        RETURN jsonb_build_object('errorCode', 'ROOM_CAPACITY_EXCEEDED');
    END IF;
    RETURN jsonb_build_object('available', true);
END $$;

REVOKE ALL ON FUNCTION public.check_form_room_capacity(uuid,jsonb,uuid,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.check_form_room_capacity(uuid,jsonb,uuid,text) TO anon, authenticated;

-- SOURCE: inventory/apply_allocations.sql
CREATE OR REPLACE FUNCTION apply_allocations(p_order_id bigint)
RETURNS void
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
    v_order_state TEXT;
    v_item_to_allocate RECORD;
    v_existing_spot_count INT;
    v_spots_to_claim INT;
    v_available_spot_id BIGINT;
    v_occasion_id BIGINT;
    v_spots_to_disallocate BIGINT[];
    v_occasion_features JSONB;
    v_is_blueprint_enabled BOOLEAN;
    v_room_context bigint;
    v_room_rules boolean;
BEGIN
    PERFORM public.lock_ticket_order_products_internal(p_order_id);
    -- Initial check for the order's state.
    SELECT state, occasion INTO v_order_state, v_occasion_id
    FROM eshop.orders
    WHERE id = p_order_id;

    SELECT features INTO v_occasion_features FROM public.occasions WHERE id = v_occasion_id;
    v_is_blueprint_enabled := jsonb_path_exists(v_occasion_features, '$[*] ? (@.code == "blueprint" && @.is_enabled == true)');

    -- If the order is not found, raise a structured exception.
    IF NOT FOUND THEN
        RAISE EXCEPTION '%', jsonb_build_object('code', 'A001', 'message', 'Order with ID ' || p_order_id || ' not found.')::text;
    END IF;

    -- If the order state is 'storno', disallocate all spots and exit.
    IF v_order_state = 'storno' THEN
        UPDATE eshop.spots
        SET order_product_ticket = NULL, state = NULL, resource = CASE WHEN blueprint IS NULL THEN NULL ELSE resource END, updated_at = now()
        WHERE order_product_ticket IN (SELECT id FROM eshop.order_product_ticket WHERE "order" = p_order_id);
        RETURN;
    END IF;

    -- Disallocate spots that are no longer required by the order.
    WITH required_spots AS (
        SELECT opt.id as order_product_ticket_id, pic.inventory_context as inventory_context_id, generate_series(1, pic.quantity)
        FROM eshop.order_product_ticket opt
        JOIN eshop.products p ON opt.product = p.id
        JOIN eshop.product_inventory_contexts pic ON p.id = pic.product
        WHERE opt."order" = p_order_id
    ),
    current_spots AS (
        SELECT s.id, s.order_product_ticket, s.inventory_context, s.blueprint
        FROM eshop.spots s
        WHERE s.order_product_ticket IN (SELECT id FROM eshop.order_product_ticket WHERE "order" = p_order_id)
    )
    SELECT array_agg(cs.id)
    INTO v_spots_to_disallocate
    FROM current_spots cs
    LEFT JOIN required_spots rs ON cs.order_product_ticket = rs.order_product_ticket_id AND cs.inventory_context = rs.inventory_context_id
    JOIN eshop.order_product_ticket opt ON cs.order_product_ticket = opt.id
    JOIN eshop.products p ON opt.product = p.id
    JOIN eshop.product_types pt ON p.product_type = pt.id
    WHERE rs.order_product_ticket_id IS NULL
      -- Retained legacy plans also own explicit placements before conversion.
      AND cs.blueprint IS NULL
      AND NOT EXISTS (SELECT 1 FROM eshop.blueprint_seat_bindings sb WHERE sb.spot=cs.id);

    IF v_spots_to_disallocate IS NOT NULL AND array_length(v_spots_to_disallocate, 1) > 0 THEN
        UPDATE eshop.spots
        SET order_product_ticket = NULL, state = NULL, resource = CASE WHEN blueprint IS NULL THEN NULL ELSE resource END, updated_at = now()
        WHERE id = ANY(v_spots_to_disallocate);
    END IF;

    -- Loop through each product in the order that requires an inventory spot to allocate new spots.
    FOR v_item_to_allocate IN
        SELECT
            opt.id AS order_product_ticket_id,
            opt.product AS product_id,
            opt.ticket AS ticket_id,
            pic.inventory_context AS inventory_context_id,
            pic.quantity AS required_quantity
        FROM eshop.orders o
        JOIN eshop.order_product_ticket opt ON o.id = opt."order"
        JOIN eshop.products p ON opt.product = p.id
        JOIN eshop.product_inventory_contexts pic ON p.id = pic.product
        WHERE o.id = p_order_id
    LOOP
        -- Check for existing spots for this specific order item AND inventory context.
        SELECT COUNT(*)
        INTO v_existing_spot_count
        FROM eshop.spots s
        WHERE s.order_product_ticket = v_item_to_allocate.order_product_ticket_id
          AND s.inventory_context = v_item_to_allocate.inventory_context_id;

        -- Calculate exactly how many spots are missing.
        v_spots_to_claim := v_item_to_allocate.required_quantity - v_existing_spot_count;

        IF v_spots_to_claim <= 0 THEN
            CONTINUE;
        END IF;

        SELECT public.room_rules_apply_to_pool_internal(c.inventory_pool) INTO v_room_rules
        FROM public.inventory_contexts c WHERE c.id = v_item_to_allocate.inventory_context_id;
        IF v_room_rules AND NOT EXISTS (
            SELECT 1 FROM eshop.order_product_ticket opt
            JOIN eshop.orders o ON o.id = opt."order"
            JOIN eshop.tickets t ON t.id = opt.ticket
            LEFT JOIN eshop.ticket_room_preferences pref ON pref.ticket = t.id
            WHERE opt.id = v_item_to_allocate.order_product_ticket_id
              AND coalesce(pref.sex, public.room_ticket_answer_internal(o.form, t.data)) IS NOT NULL
        ) THEN
            RAISE object_not_in_prerequisite_state USING MESSAGE = jsonb_build_object(
                'code', 1017, 'errorCode', 'ROOM_SEX_REQUIRED',
                'productId', v_item_to_allocate.product_id)::text;
        END IF;

        IF EXISTS(SELECT 1 FROM public.inventory_contexts ic JOIN public.inventory_pools ip ON ip.id=ic.inventory_pool
          WHERE ic.id=v_item_to_allocate.inventory_context_id AND ip.sellable_capacity IS NOT NULL AND
          (SELECT count(*) FROM eshop.spots s WHERE s.inventory_context=ic.id AND (s.order_product_ticket IS NOT NULL OR
            (s.secret IS NOT NULL AND s.secret_expiration_time>clock_timestamp())))+v_spots_to_claim>ip.sellable_capacity) THEN
          RAISE EXCEPTION '%',jsonb_build_object('code',1017,'errorCode','PRODUCT_CAPACITY_EXCEEDED','productId',v_item_to_allocate.product_id)::text;
        END IF;
        -- This loop runs precisely the number of times needed to claim the required spots.
        FOR i IN 1..v_spots_to_claim LOOP
            v_available_spot_id := NULL;

            -- Find an available spot. A spot is available only if it's unassigned.
            WITH available_spot_cte AS (
                SELECT s.id
                FROM eshop.spots s
                WHERE s.inventory_context = v_item_to_allocate.inventory_context_id
                  AND s.order_product_ticket IS NULL
                  AND s.blueprint IS NULL
                  AND NOT EXISTS(SELECT 1 FROM eshop.blueprint_seat_bindings sb WHERE sb.spot=s.id)
                  AND (s.secret IS NULL OR s.secret_expiration_time IS NULL OR s.secret_expiration_time<=clock_timestamp())
                LIMIT 1
                FOR UPDATE SKIP LOCKED
            )
            SELECT id INTO v_available_spot_id FROM available_spot_cte;

            -- If no available spot is found, we must fail with a structured error.
            IF v_available_spot_id IS NULL THEN
                 DECLARE
                    product_data RECORD;
                 BEGIN
                    -- Fetch the details of the product that could not be allocated.
                    SELECT
                        p.id,
                        p.title,
                        p.description,
                        p.price,
                        pt.type,
                        pt.title as type_title,
                        p.currency_code
                    INTO product_data
                    FROM eshop.products p
                    LEFT JOIN eshop.product_types pt ON p.product_type = pt.id
                    WHERE p.id = v_item_to_allocate.product_id;

                    -- Raise the specific overbooked exception with product details.
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT(
                        'code', 1017,
                        'message', 'Product is overbooked',
                        'product', jsonb_strip_nulls(JSONB_BUILD_OBJECT(
                            'id', product_data.id,
                            'title', product_data.title,
                            'description', product_data.description,
                            'price', product_data.price,
                            'type', product_data.type,
                            'type_title', product_data.type_title,
                            'currency_code', product_data.currency_code
                        ))
                    )::TEXT;
                 END;
            END IF;

            -- Claim the found spot.
            UPDATE eshop.spots
            SET
                order_product_ticket = v_item_to_allocate.order_product_ticket_id,
                occasion = v_occasion_id,
                state = 'ordered',
                resource = CASE WHEN v_room_rules THEN NULL ELSE resource END,
                resource_slot = CASE WHEN v_room_rules THEN NULL ELSE resource_slot END,
                secret = NULL,
                secret_expiration_time = NULL,
                updated_at = now()
            WHERE id = v_available_spot_id;

            -- After claiming the spot, check if it should be automatically assigned to a resource.
            DECLARE
                v_is_auto_assign BOOLEAN;
            BEGIN
                -- Get the auto-assignment setting from the pool associated with the context.
                SELECT (ip.data->>'is_auto_resource_assignment')::boolean
                INTO v_is_auto_assign
                FROM public.inventory_contexts ic
                JOIN public.inventory_pools ip ON ic.inventory_pool = ip.id
                WHERE ic.id = v_item_to_allocate.inventory_context_id;

                -- If auto-assignment is enabled for this pool, call the assignment function.
                IF v_is_auto_assign IS TRUE AND NOT v_room_rules THEN
                    PERFORM assign_spot_to_resource(v_available_spot_id, v_item_to_allocate.inventory_context_id);
                END IF;
            END;

        END LOOP;
    END LOOP;
    FOR v_room_context IN
        SELECT DISTINCT s.inventory_context FROM eshop.spots s
        JOIN eshop.order_product_ticket opt ON opt.id = s.order_product_ticket
        WHERE opt."order" = p_order_id AND s.inventory_context IS NOT NULL
        ORDER BY s.inventory_context
    LOOP
        IF public.room_rules_apply_to_pool_internal(
            (SELECT inventory_pool FROM public.inventory_contexts WHERE id = v_room_context))
            AND EXISTS (
                SELECT 1 FROM eshop.spots s JOIN eshop.order_product_ticket opt ON opt.id = s.order_product_ticket
                WHERE s.inventory_context = v_room_context AND opt."order" = p_order_id
                GROUP BY opt.ticket HAVING count(*) > 1
            )
        THEN
            RAISE object_not_in_prerequisite_state USING MESSAGE = jsonb_build_object(
                'code', 1017, 'errorCode', 'ROOM_TOO_MANY_BEDS')::text;
        END IF;
        PERFORM public.assert_room_context_internal(v_room_context);
    END LOOP;
    PERFORM public.notification_center_order_capacity_internal(p_order_id);
END;
$$;

-- SOURCE: inventory/adjust_spot_capacity_for_pool.sql
CREATE OR REPLACE FUNCTION public.adjust_spot_capacity_for_pool(p_inventory_pool_id bigint)
RETURNS integer
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
    v_context RECORD;
    v_resource RECORD;
    v_spots_to_create BIGINT;
    v_spots_to_delete BIGINT;
    v_booked_spots_count BIGINT;
    v_total_spots_count BIGINT;
    v_deletable_spot_ids BIGINT[];
    v_net_change INTEGER := 0;
    v_pool_occasion_id BIGINT;
    v_total_pool_capacity BIGINT;
BEGIN
    PERFORM 1 FROM public.inventory_pools WHERE id=p_inventory_pool_id FOR UPDATE;
    PERFORM 1 FROM public.inventory_contexts WHERE inventory_pool=p_inventory_pool_id ORDER BY id FOR UPDATE;
    PERFORM 1 FROM eshop.spots WHERE inventory_context IN(SELECT id FROM public.inventory_contexts WHERE inventory_pool=p_inventory_pool_id) ORDER BY id FOR UPDATE;
    -- Step 0: Validate input and get occasion ID.
    SELECT occasion INTO v_pool_occasion_id FROM public.inventory_pools WHERE id = p_inventory_pool_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION '%', jsonb_build_object('code', 'P001', 'message', 'Inventory pool with ID ' || p_inventory_pool_id || ' not found.')::text;
    END IF;

    -- Calculate the total capacity for the entire pool once. This is the target for the generic pool.
    SELECT COALESCE(SUM(capacity), 0) INTO v_total_pool_capacity
    FROM public.resources
    WHERE inventory_pool = p_inventory_pool_id;

    -- =================================================================
    -- Main Synchronization Loop (per context)
    -- =================================================================
    FOR v_context IN
        SELECT id FROM public.inventory_contexts WHERE inventory_pool = p_inventory_pool_id
    LOOP
        -- =============================================================
        -- Part A: Cleanup of RESOURCE-SPECIFIC Spots for this context
        -- =============================================================
        FOR v_resource IN
            SELECT id, capacity FROM public.resources WHERE inventory_pool = p_inventory_pool_id
        LOOP
            -- Count spots for the current resource WITHIN the current context.
            SELECT count(*) INTO v_total_spots_count FROM eshop.spots WHERE inventory_context = v_context.id AND resource = v_resource.id;
            SELECT count(*) INTO v_booked_spots_count FROM eshop.spots WHERE inventory_context = v_context.id AND resource = v_resource.id AND (order_product_ticket IS NOT NULL OR (secret IS NOT NULL AND secret_expiration_time>clock_timestamp()));

            IF v_booked_spots_count > v_resource.capacity THEN
                RAISE EXCEPTION '%', jsonb_build_object(
                    'code', 'S001',
                    'message', 'Overbooking detected for specific resource. Manual intervention required.',
                    'details', jsonb_build_object(
                        'contextId', v_context.id,
                        'resourceId', v_resource.id,
                        'bookedSpots', v_booked_spots_count,
                        'capacity', v_resource.capacity
                    )
                )::text;
            END IF;

            IF v_total_spots_count > v_resource.capacity THEN
                v_spots_to_delete := v_total_spots_count - v_resource.capacity;
                SELECT array_agg(id) INTO v_deletable_spot_ids FROM (
                    SELECT id FROM eshop.spots
                    WHERE inventory_context = v_context.id AND resource = v_resource.id AND order_product_ticket IS NULL AND (secret IS NULL OR secret_expiration_time<=clock_timestamp())
                    ORDER BY created_at DESC
                    LIMIT v_spots_to_delete
                ) AS sub;

                IF coalesce(cardinality(v_deletable_spot_ids),0) < v_spots_to_delete THEN
                     RAISE EXCEPTION '%', jsonb_build_object(
                        'code', 'S002',
                        'message', 'Cannot delete excess resource-specific spots. Deletion would require removing a booked spot.',
                        'details', jsonb_build_object(
                            'contextId', v_context.id,
                            'resourceId', v_resource.id
                        )
                    )::text;
                END IF;

                DELETE FROM eshop.spots WHERE id = ANY(v_deletable_spot_ids);
                v_net_change := v_net_change - v_spots_to_delete;
            END IF;
        END LOOP;

        -- =============================================================
        -- Part B: Management of GENERIC Spot Pool for this context
        -- =============================================================
        -- Count total and booked spots for the GENERIC pool (resource IS NULL) within the current context.
        SELECT count(*) INTO v_total_spots_count FROM eshop.spots WHERE inventory_context = v_context.id;
        SELECT count(*) INTO v_booked_spots_count FROM eshop.spots WHERE inventory_context = v_context.id AND (order_product_ticket IS NOT NULL OR (secret IS NOT NULL AND secret_expiration_time>clock_timestamp()));

        IF v_booked_spots_count > v_total_pool_capacity THEN
            RAISE EXCEPTION '%', jsonb_build_object(
                'code', 'S003',
                'message', 'Overbooking detected for generic pool. Manual intervention required.',
                'details', jsonb_build_object(
                    'contextId', v_context.id,
                    'bookedSpots', v_booked_spots_count,
                    'capacity', v_total_pool_capacity
                )
            )::text;
        END IF;

        -- DELETION of generic spots
        IF v_total_spots_count > v_total_pool_capacity THEN
            v_spots_to_delete := v_total_spots_count - v_total_pool_capacity;
            SELECT array_agg(id) INTO v_deletable_spot_ids FROM (
                SELECT id FROM eshop.spots
                WHERE inventory_context = v_context.id AND resource IS NULL AND order_product_ticket IS NULL AND (secret IS NULL OR secret_expiration_time<=clock_timestamp())
                ORDER BY created_at DESC
                LIMIT v_spots_to_delete
            ) AS sub;

            IF coalesce(cardinality(v_deletable_spot_ids),0) < v_spots_to_delete THEN
                 RAISE EXCEPTION '%', jsonb_build_object(
                    'code', 'S004',
                    'message', 'Cannot delete excess generic spots. Deletion would require removing a booked spot.',
                    'details', jsonb_build_object(
                        'contextId', v_context.id
                    )
                )::text;
            END IF;

            DELETE FROM eshop.spots WHERE id = ANY(v_deletable_spot_ids);
            v_net_change := v_net_change - v_spots_to_delete;
        END IF;

        -- CREATION of generic spots
        -- Recount after potential deletion to get the current number.
        SELECT count(*) INTO v_total_spots_count FROM eshop.spots WHERE inventory_context = v_context.id;

        IF v_total_spots_count < v_total_pool_capacity THEN
            v_spots_to_create := v_total_pool_capacity - v_total_spots_count;

            -- Insert the required number of new generic spots.
            -- Per instructions, ONLY occasion and inventory_context are set.
            INSERT INTO eshop.spots (occasion, inventory_context)
            SELECT
                v_pool_occasion_id,
                v_context.id
            FROM generate_series(1, v_spots_to_create);

            v_net_change := v_net_change + v_spots_to_create;
        END IF;
    END LOOP;

    PERFORM public.assert_room_pool_setup_internal(p_inventory_pool_id);
    PERFORM public.notification_center_inventory_capacity_internal(id) FROM public.inventory_contexts WHERE inventory_pool=p_inventory_pool_id;
    RETURN v_net_change;

END;
$$;
REVOKE ALL ON FUNCTION public.adjust_spot_capacity_for_pool(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: inventory/save_inventory_resource_internal.sql
-- Resource rules, versions, allocation/capacity and lock order have one owner.
-- No receipt or sync publication here: a caller owns the complete intention.
CREATE OR REPLACE FUNCTION public.save_inventory_resource_internal(p_occasion bigint,p_expected_version bigint,p_resource jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE v_actor uuid:=auth.uid(); v_id bigint:=(p_resource->>'id')::bigint;
 v_pool bigint:=(p_resource->>'inventory_pool')::bigint; v_version bigint; v_origin_pool bigint;
 v_current jsonb; v_entity jsonb;
BEGIN
  -- No booking rules and an empty rule document have the same domain meaning.
  IF p_resource->'booking_rules'='null'::jsonb THEN
    p_resource:=jsonb_set(p_resource,'{booking_rules}','{}'); END IF;
  IF v_actor IS NULL OR NOT public.can_write_orders(p_occasion) THEN
    RAISE insufficient_privilege USING MESSAGE='occasion order editor required'; END IF;
  IF p_resource IS NULL OR jsonb_typeof(p_resource)<>'object'
    OR octet_length(p_resource::text)>131072
    OR EXISTS (SELECT 1 FROM jsonb_object_keys(p_resource) key WHERE key NOT IN
      ('id','title','capacity','booking_rules','inventory_pool'))
    OR v_pool IS NULL OR length(btrim(COALESCE(p_resource->>'title',''))) NOT BETWEEN 1 AND 500
    OR coalesce((p_resource->>'capacity')::integer,-1) NOT BETWEEN 0 AND 1000000
    OR jsonb_typeof(COALESCE(p_resource->'booking_rules','{}'))<>'object' THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid resource aggregate'; END IF;
  IF p_resource#>'{booking_rules,room_occupancy_mode}' IS NOT NULL
    AND coalesce(p_resource#>>'{booking_rules,room_occupancy_mode}', '') NOT IN ('exclusive','mixed','men_only','women_only') THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid room occupancy mode'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.inventory_pools WHERE id=v_pool AND occasion=p_occasion) THEN
    RAISE invalid_parameter_value USING MESSAGE='inventory pool is outside occasion'; END IF;
  IF v_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.resources WHERE id=v_id AND occasion=p_occasion) THEN
    RETURN jsonb_build_object('status','rejected','code',404,'data',jsonb_build_object('version',0,'resource',NULL)); END IF;
  v_origin_pool:=public.lock_resource_pools_internal_v1(v_id,v_pool);
  PERFORM 1 FROM public.inventory_pools ip WHERE ip.id=v_pool
    AND ip.occasion=p_occasion FOR UPDATE;
  IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='inventory pool is outside occasion'; END IF;
  IF v_id IS NOT NULL THEN
    SELECT to_jsonb(r) INTO v_current FROM public.resources r WHERE r.id=v_id
      AND r.occasion=p_occasion FOR UPDATE;
    IF v_current IS NULL THEN RETURN jsonb_build_object('status','rejected','code',404,'data',jsonb_build_object('version',0,'resource',NULL)); END IF;
    INSERT INTO public.client_aggregate_versions
      (aggregate_type,scope_type,scope_id,aggregate_id,version)
    VALUES ('resource','occasion',p_occasion,v_id::text,0) ON CONFLICT DO NOTHING;
    SELECT version INTO v_version FROM public.client_aggregate_versions
      WHERE aggregate_type='resource' AND scope_type='occasion'
        AND scope_id=p_occasion AND aggregate_id=v_id::text FOR UPDATE;
    IF p_expected_version IS DISTINCT FROM v_version THEN
      RETURN jsonb_build_object('status','conflict','code',409,'data',jsonb_build_object('version',v_version,'resource',v_current||
          jsonb_build_object('aggregate_version',v_version))); END IF;
    IF v_current#>'{booking_rules,room_occupancy_mode}' IS NOT NULL
      AND p_resource#>'{booking_rules,room_occupancy_mode}' IS NULL THEN
      p_resource:=p_resource || jsonb_build_object('booking_rules',
        coalesce(p_resource->'booking_rules','{}') || jsonb_build_object('room_occupancy_mode',v_current#>'{booking_rules,room_occupancy_mode}'));
    END IF;
    IF jsonb_build_object('title',v_current->>'title','capacity',(v_current->>'capacity')::integer,
      'booking_rules',COALESCE(v_current->'booking_rules','{}'),
      'inventory_pool',(v_current->>'inventory_pool')::bigint)=jsonb_build_object(
      'title',p_resource->>'title','capacity',(p_resource->>'capacity')::integer,
      'booking_rules',COALESCE(p_resource->'booking_rules','{}'),
      'inventory_pool',v_pool) THEN RETURN jsonb_build_object('status','unchanged','code',200,'data',jsonb_build_object('version',v_version,
          'resource',v_current||jsonb_build_object('aggregate_version',v_version))); END IF;
    PERFORM 1 FROM eshop.spots WHERE resource=v_id OR resource_slot IN(SELECT id FROM public.resource_slots WHERE resource=v_id) ORDER BY id FOR UPDATE;
    IF (v_origin_pool IS DISTINCT FROM v_pool AND EXISTS(SELECT 1 FROM eshop.spots
      WHERE (resource=v_id OR resource_slot IN(SELECT id FROM public.resource_slots WHERE resource=v_id))
      AND (order_product_ticket IS NOT NULL OR (secret IS NOT NULL AND secret_expiration_time>clock_timestamp()))))
      OR EXISTS(SELECT 1 FROM eshop.spots WHERE (resource=v_id OR resource_slot IN(SELECT id FROM public.resource_slots WHERE resource=v_id))
        AND (order_product_ticket IS NOT NULL OR (secret IS NOT NULL AND secret_expiration_time>clock_timestamp()))
        GROUP BY inventory_context HAVING count(*)>(p_resource->>'capacity')::integer) THEN
      RETURN jsonb_build_object('status','rejected','code',409,'data',jsonb_build_object('version',v_version,'resourceId',v_id,'message','resource capacity or move conflicts with reserved spots')); END IF;
    PERFORM public.check_batch_ticket_print_immutable_internal(ARRAY(SELECT x.ticket FROM eshop.spots s
      JOIN eshop.order_product_ticket x ON x.id=s.order_product_ticket WHERE s.resource=v_id
      OR s.resource_slot IN(SELECT id FROM public.resource_slots WHERE resource=v_id)));
    IF v_origin_pool IS DISTINCT FROM v_pool THEN
      DELETE FROM eshop.spots WHERE resource=v_id OR resource_slot IN(SELECT id FROM public.resource_slots WHERE resource=v_id);
    END IF;
    UPDATE public.resources SET title=p_resource->>'title',
      capacity=(p_resource->>'capacity')::integer,
      booking_rules=COALESCE(p_resource->'booking_rules','{}'),inventory_pool=v_pool,
      updated_at=clock_timestamp() WHERE id=v_id;
    UPDATE public.client_aggregate_versions SET version=version+1,
      updated_at=clock_timestamp() WHERE aggregate_type='resource'
      AND scope_type='occasion' AND scope_id=p_occasion AND aggregate_id=v_id::text
      RETURNING version INTO v_version;
  ELSE
    IF p_expected_version IS NOT NULL THEN
      RAISE invalid_parameter_value USING MESSAGE='new resource must not have expected version'; END IF;
    INSERT INTO public.resources(occasion,inventory_pool,title,capacity,booking_rules)
    VALUES (p_occasion,v_pool,p_resource->>'title',(p_resource->>'capacity')::integer,
      COALESCE(p_resource->'booking_rules','{}')) RETURNING id INTO v_id;
    v_version:=1;
    INSERT INTO public.client_aggregate_versions
      (aggregate_type,scope_type,scope_id,aggregate_id,version)
    VALUES ('resource','occasion',p_occasion,v_id::text,v_version);
  END IF;
  IF v_origin_pool IS NOT NULL AND v_origin_pool IS DISTINCT FROM v_pool THEN
    PERFORM public.adjust_spot_capacity_for_pool(v_origin_pool);
  END IF;
  PERFORM public.adjust_spot_capacity_for_pool(v_pool);
  PERFORM public.advance_ticketing_authoring_version_internal_v1('inventory_pool',p_occasion,v_pool);
  IF v_origin_pool IS NOT NULL AND v_origin_pool IS DISTINCT FROM v_pool THEN
    PERFORM public.advance_ticketing_authoring_version_internal_v1('inventory_pool',p_occasion,v_origin_pool);
  END IF;
  SELECT to_jsonb(r)||jsonb_build_object('aggregate_version',v_version)
    INTO v_entity FROM public.resources r WHERE r.id=v_id;
  RETURN jsonb_build_object('status','applied','code',200,'data',jsonb_build_object('version',v_version,'resource',v_entity));
END $$;
REVOKE ALL ON FUNCTION public.save_inventory_resource_internal(bigint,bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: inventory/update_spots_assignments.sql
CREATE OR REPLACE FUNCTION public.update_spot_assignments_internal_v1(p_changes jsonb)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE change jsonb; oc bigint; resource_id bigint; slot_id bigint; context_id bigint; old_id bigint; new_id bigint;
 spot_ids bigint[]; resource_ids bigint[];
BEGIN
 IF p_changes IS NULL OR jsonb_typeof(p_changes)<>'array' OR jsonb_array_length(p_changes) NOT BETWEEN 1 AND 1000 THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid spot assignment batch'; END IF;
 SELECT ARRAY(SELECT DISTINCT e.value::bigint FROM jsonb_array_elements(p_changes) c CROSS JOIN LATERAL jsonb_each_text(c) e
  WHERE e.key IN('old_spot_id','new_spot_id') AND nullif(e.value,'') IS NOT NULL),
  ARRAY(SELECT DISTINCT (c->>'resource_id')::bigint FROM jsonb_array_elements(p_changes) c) INTO spot_ids,resource_ids;
 PERFORM public.lock_spot_assignment_scope_internal_v1(spot_ids,resource_ids);
 SELECT min(occasion) INTO oc FROM public.resources WHERE id=ANY(resource_ids);
 IF oc IS NULL OR public.can_write_orders(oc) IS NOT TRUE THEN RAISE insufficient_privilege USING MESSAGE='inventory editor required'; END IF;
 IF EXISTS(SELECT 1 FROM public.resources WHERE id=ANY(resource_ids) AND occasion<>oc)
 OR (SELECT count(*) FROM public.resources WHERE id=ANY(resource_ids))<>cardinality(resource_ids)
 OR (SELECT count(*) FROM eshop.spots WHERE id=ANY(spot_ids) AND occasion=oc)<>cardinality(spot_ids) THEN
  RAISE invalid_parameter_value USING MESSAGE='assignment outside occasion'; END IF;
 -- Validate every change before writing the first one. Old IDs are the editor's
 -- original assignment, not a fresh baseline fetched immediately before save.
 FOR change IN SELECT value FROM jsonb_array_elements(p_changes) LOOP
  resource_id:=(change->>'resource_id')::bigint;slot_id:=(change->>'resource_slot_id')::bigint;
  context_id:=(change->>'inventory_context_id')::bigint;old_id:=(change->>'old_spot_id')::bigint;new_id:=(change->>'new_spot_id')::bigint;
  IF resource_id IS NULL OR (old_id IS NULL AND new_id IS NULL)
  OR (slot_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.resource_slots WHERE id=slot_id AND resource=resource_id))
  OR EXISTS(SELECT 1 FROM eshop.spots s LEFT JOIN public.inventory_contexts c ON c.id=s.inventory_context
    JOIN public.resources r ON r.id=resource_id WHERE s.id=ANY(ARRAY[old_id,new_id])
    AND (c.inventory_pool IS DISTINCT FROM r.inventory_pool OR (context_id IS NOT NULL AND s.inventory_context IS DISTINCT FROM context_id))) THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid resource, slot or inventory context'; END IF;
  IF old_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.spots WHERE id=old_id AND resource=resource_id AND resource_slot IS NOT DISTINCT FROM slot_id) THEN
   RAISE serialization_failure USING MESSAGE='original spot assignment changed; reload editor'; END IF;
  IF EXISTS(SELECT 1 FROM eshop.spots WHERE id=ANY(ARRAY[old_id,new_id]) AND secret IS NOT NULL AND secret_expiration_time>clock_timestamp()) THEN
   RAISE object_not_in_prerequisite_state USING MESSAGE='SPOT_HELD'; END IF;
 END LOOP;
 FOR change IN SELECT value FROM jsonb_array_elements(p_changes) LOOP
  UPDATE eshop.spots SET resource=NULL,resource_slot=NULL,updated_at=now() WHERE id=(change->>'old_spot_id')::bigint;
  UPDATE eshop.spots SET resource=(change->>'resource_id')::bigint,resource_slot=(change->>'resource_slot_id')::bigint,updated_at=now() WHERE id=(change->>'new_spot_id')::bigint;
 END LOOP;
 IF EXISTS(SELECT 1 FROM eshop.spots s JOIN public.resources r ON r.id=s.resource WHERE r.id=ANY(resource_ids)
  GROUP BY r.id,r.capacity,s.inventory_context HAVING count(*)>r.capacity)
 OR EXISTS(SELECT 1 FROM eshop.spots WHERE resource=ANY(resource_ids) AND resource_slot IS NOT NULL GROUP BY resource_slot,inventory_context HAVING count(*)>1) THEN
  RAISE object_not_in_prerequisite_state USING MESSAGE='RESOURCE_CAPACITY_EXCEEDED'; END IF;
 FOR context_id IN SELECT DISTINCT inventory_context FROM eshop.spots
  WHERE id=ANY(spot_ids) AND inventory_context IS NOT NULL ORDER BY inventory_context LOOP
  PERFORM public.assert_room_context_internal(context_id);
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.update_spot_assignments_internal_v1(jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- Installed Flutter versions use the void-returning shape.
CREATE OR REPLACE FUNCTION public.update_spot_assignments(p_changes jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN PERFORM public.update_spot_assignments_client_sync_v1(p_changes,extensions.gen_random_uuid()); END $$;
REVOKE ALL ON FUNCTION public.update_spot_assignments(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.update_spot_assignments(jsonb) TO authenticated;

-- SOURCE: inventory/update_product_inventory_contexts.sql
CREATE OR REPLACE FUNCTION public.update_product_inventory_contexts_internal_v1(p_product_id bigint, p_contexts jsonb)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_occasion_id BIGINT;
  v_order_id BIGINT;
BEGIN
    -- Get the occasion ID from the product that is being modified.
    SELECT pt.occasion INTO v_occasion_id
    FROM eshop.products p
    JOIN eshop.product_types pt ON p.product_type = pt.id
    WHERE p.id = p_product_id;

    -- If the product is not found, raise an error.
    IF NOT FOUND THEN
        RAISE EXCEPTION '%', jsonb_build_object(
            'code', 'PI404',
            'message', 'Product with ID ' || p_product_id || ' not found.'
        )::text;
    END IF;

    -- Permission check. This function is expected to throw on failure.
    PERFORM public.check_is_editor_order_on_occasion(v_occasion_id);

    -- Every caller, including aggregate saves, uses this validation owner.
    IF p_contexts IS NULL OR jsonb_typeof(p_contexts) IS DISTINCT FROM 'array'
      OR jsonb_array_length(p_contexts)>1000 OR octet_length(p_contexts::text)>1048576
      OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_contexts) c
        LEFT JOIN public.inventory_contexts ic ON ic.id=(c->>'inventory_context_id')::bigint
        LEFT JOIN public.inventory_pools pool ON pool.id=ic.inventory_pool
        WHERE pool.occasion IS DISTINCT FROM v_occasion_id OR (c->>'quantity')::integer IS NULL
          OR (c->>'quantity')::integer<0
          OR EXISTS(SELECT 1 FROM jsonb_object_keys(c) k WHERE k NOT IN ('inventory_context_id','quantity')))
      OR (SELECT count(*) FROM jsonb_array_elements(p_contexts))<>
        (SELECT count(DISTINCT (c->>'inventory_context_id')::bigint) FROM jsonb_array_elements(p_contexts) c)
    THEN RAISE invalid_parameter_value USING MESSAGE='invalid or foreign inventory contexts'; END IF;
    PERFORM public.lock_product_order_dependencies_internal_v1(p_product_id);
    PERFORM 1 FROM eshop.products WHERE id=p_product_id FOR UPDATE;
    PERFORM 1 FROM public.inventory_pools WHERE id IN(SELECT inventory_pool FROM public.inventory_contexts WHERE id IN
      (SELECT inventory_context FROM eshop.product_inventory_contexts WHERE product=p_product_id UNION SELECT (x->>'inventory_context_id')::bigint FROM jsonb_array_elements(p_contexts) x)) ORDER BY id FOR UPDATE;
    PERFORM 1 FROM public.inventory_contexts WHERE id IN
      (SELECT inventory_context FROM eshop.product_inventory_contexts WHERE product=p_product_id UNION SELECT (x->>'inventory_context_id')::bigint FROM jsonb_array_elements(p_contexts) x) ORDER BY id FOR UPDATE;
    IF coalesce((SELECT jsonb_agg(jsonb_build_object('inventory_context_id',inventory_context,'quantity',quantity) ORDER BY inventory_context)
      FROM eshop.product_inventory_contexts WHERE product=p_product_id),'[]') =
      coalesce((SELECT jsonb_agg(x ORDER BY (x->>'inventory_context_id')::bigint) FROM jsonb_array_elements(p_contexts) x),'[]') THEN RETURN; END IF;
    PERFORM public.check_batch_product_allocation_immutable_internal(ARRAY[p_product_id]);
    -- If permission check passes, proceed with the update.
    -- First, remove all existing inventory context associations.
    DELETE FROM eshop.product_inventory_contexts
    WHERE product = p_product_id;

    -- Then, insert the new associations from the provided JSON array.
    IF jsonb_array_length(p_contexts) > 0 THEN
      INSERT INTO eshop.product_inventory_contexts (product, inventory_context, quantity)
      SELECT
        p_product_id,
        (context ->> 'inventory_context_id')::bigint,
        (context ->> 'quantity')::integer
      FROM jsonb_array_elements(p_contexts) AS context;
    END IF;


    PERFORM public.assert_room_pool_setup_internal(affected.inventory_pool)
    FROM (SELECT DISTINCT c.inventory_pool FROM eshop.product_inventory_contexts pic
          JOIN public.inventory_contexts c ON c.id = pic.inventory_context
          WHERE pic.product = p_product_id) affected ORDER BY affected.inventory_pool;

    -- After updating the product's context associations, re-run allocations
    -- for all orders that contain this product.
    FOR v_order_id IN
      SELECT DISTINCT opt."order"
      FROM eshop.order_product_ticket opt
      WHERE opt.product = p_product_id ORDER BY opt."order"
    LOOP
      -- This will re-evaluate spot allocations for each affected order.
      PERFORM apply_allocations(v_order_id);
    END LOOP;

    PERFORM public.advance_ticketing_authoring_version_internal_v1('product',v_occasion_id,p_product_id);

END;
$$;
REVOKE ALL ON FUNCTION public.update_product_inventory_contexts_internal_v1(bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.update_product_inventory_contexts(p_product_id bigint,p_contexts jsonb)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.update_product_inventory_contexts_client_sync_v1(p_product_id,p_contexts,extensions.gen_random_uuid());
END $$;
REVOKE ALL ON FUNCTION public.update_product_inventory_contexts(bigint,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.update_product_inventory_contexts(bigint,jsonb) TO authenticated;

-- SOURCE: occasion_setup/sale_status.sql
-- Read-only summary inside the already authorized unit catalogue. Checkout and
-- waitlist commands remain the owners of availability and reservations.
CREATE OR REPLACE FUNCTION public.get_occasion_sale_forms_internal(p_occasion bigint,p_at timestamptz DEFAULT statement_timestamp())
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 -- LATERAL aliases can be expanded once for every JSON field/CASE reference.
 -- Keep each form's configuration and capacity mode as one request-local value.
 WITH form_data AS MATERIALIZED (
  SELECT f.*,public.get_effective_form_data(f.id) AS effective_data
  FROM public.forms f WHERE f.occasion=p_occasion
 ), form_modes AS MATERIALIZED (
  SELECT f.*,public.get_form_registration_mode_internal(f.id,
   greatest(p_at,nullif(coalesce(f.effective_data#>>'{schedule,start_time}',
    f.effective_data->>'start_time'),'')::timestamptz)) AS registration_mode
  FROM form_data f
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object(
  'id',f.id,'is_open',f.is_open,
  'has_tickets',public.uses_ticket_terminology_internal((SELECT features FROM public.occasions WHERE id=p_occasion)),
  'is_preparation',coalesce((f.effective_data#>>'{schedule,sale_preparation}')::boolean,false),
  'start_time',nullif(coalesce(f.effective_data#>>'{schedule,start_time}',f.effective_data->>'start_time'),''),
  'end_time',nullif(coalesce(f.effective_data#>>'{schedule,end_time}',f.effective_data->>'end_time'),''),
  'enable_countdown',coalesce((coalesce(f.effective_data#>>'{schedule,enable_countdown}',f.effective_data->>'enable_countdown'))::boolean,false),
  'registration_mode',f.registration_mode,
  'has_availability',CASE
   WHEN f.registration_mode='blueprint' THEN EXISTS (
    -- Resolve the form's small offer before running expensive inventory checks.
    -- Without this boundary a hash join can evaluate every system product.
    WITH offered_products AS MATERIALIZED (
     SELECT p.id,offered.has_capacity
     FROM public.blueprint_form_products_internal(f.id) offered
     JOIN eshop.products p ON p.id=offered.product
     WHERE NOT p.is_hidden
    )
    SELECT 1 FROM offered_products p
    WHERE public.is_product_dynamically_available(p.id)
        AND public.room_product_can_fit_internal(p.id)
    AND (public.blueprint_product_availability_internal(p.id)->>'available')::bigint>0
    AND (p.has_capacity OR EXISTS (
     SELECT 1 FROM eshop.blueprint_seat_bindings sb JOIN eshop.spots s ON s.id=sb.spot
     WHERE sb.blueprint=f.blueprint AND s.product=p.id AND NOT sb.blocked
      AND NOT EXISTS (
       SELECT 1 FROM unnest(public.blueprint_selection_unit_spots_internal(s.id)) member(id)
       JOIN eshop.spots occupied ON occupied.id=member.id
       WHERE occupied.order_product_ticket IS NOT NULL OR occupied.state='black'
        OR (occupied.secret IS NOT NULL AND occupied.secret_expiration_time>p_at))
    )))
   WHEN f.registration_mode='regular' THEN NOT EXISTS (
    WITH required_fields AS MATERIALIZED (
     SELECT ff.product_type FROM public.form_fields ff
     JOIN eshop.product_types pt ON pt.id=ff.product_type
     WHERE ff.form=f.id AND NOT coalesce(ff.is_hidden,false)
     AND (pt.type='spot' OR ff.is_required)
    )
    SELECT 1 FROM required_fields ff WHERE NOT EXISTS (
      WITH field_products AS MATERIALIZED (
       SELECT p.id FROM eshop.products p
       WHERE p.product_type=ff.product_type AND NOT p.is_hidden
      )
      SELECT 1 FROM field_products p WHERE public.is_product_dynamically_available(p.id)
        AND public.room_product_can_fit_internal(p.id)
      AND (public.blueprint_product_availability_internal(p.id)->>'available')::bigint>0))
   ELSE f.registration_mode='waitlist' END
 ) ORDER BY f.id),'[]'::jsonb)
 FROM form_modes f;
$$;
REVOKE ALL ON FUNCTION public.get_occasion_sale_forms_internal(bigint,timestamptz) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: others/duplicate_occasion.sql
CREATE OR REPLACE FUNCTION public.duplicate_occasion_internal_v1(oc bigint, p_target_unit bigint, p_locale text)
RETURNS bigint
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  new_occ         bigint;
  rec             record;
  new_info_id     bigint;
  v_new_id        bigint;
  new_place_id    bigint;
  new_event_id    bigint;
  new_bp_id       bigint;
  new_pt_id       bigint;
  new_product_id  bigint;
  new_form_id     bigint;
  v_source_unit bigint;
  v_target_unit bigint;
  v_organization bigint;
  v_demo boolean;
  v_layout_ids jsonb; v_copied_layout jsonb; v_resource_copy jsonb;
BEGIN
  SELECT unit, organization INTO v_source_unit, v_organization
  FROM public.occasions WHERE id = oc;
  v_target_unit := COALESCE(p_target_unit, v_source_unit);
  v_demo := public.is_demo_occasion(oc);
  IF auth.uid() IS NULL OR v_source_unit IS NULL OR v_target_unit IS NULL
     OR NOT public.can_copy_occasion_source(oc)
     OR public.is_demo_unit(v_target_unit)
     OR NOT public.can_copy_occasion_target(v_target_unit)
     OR NOT EXISTS (SELECT 1 FROM public.units
       WHERE id = v_target_unit AND organization = v_organization) THEN
    RAISE insufficient_privilege USING MESSAGE = 'source and target unit manager required within one organization';
  END IF;

  PERFORM public.notification_center_initialized_internal(v_organization);
  ------------------------------------------------------------------
  -- 1. Duplicate the main occasion record.
  --    Modify the link to ensure uniqueness by appending a unique suffix.
  ------------------------------------------------------------------
  INSERT INTO public.occasions
    (created_at, updated_at, data, is_hidden, is_open, is_promoted, start_time, end_time, link, title, organization, services, unit, features, occasion_hidden, description)
  SELECT now(), now(), data, CASE WHEN v_demo THEN true ELSE is_hidden END,
         CASE WHEN v_demo THEN false ELSE is_open END, CASE WHEN v_demo THEN false ELSE is_promoted END, start_time, end_time,
         '' AS link,
         public.copy_occasion_title_internal(title,p_locale), v_organization, services, v_target_unit,
         (SELECT jsonb_agg(CASE WHEN f.item->>'code' = 'services'
                           THEN f.item - 'room_rules_enabled' ELSE f.item END ORDER BY f.position)
          FROM jsonb_array_elements(features) WITH ORDINALITY AS f(item, position)),
         NULL, description
  FROM public.occasions
  WHERE id = oc
  RETURNING id INTO new_occ;

  UPDATE public.occasions SET link=public.reserve_public_link_internal('occasion',new_occ,NULL,true) WHERE id=new_occ;

  ------------------------------------------------------------------
  -- 2. Create temporary mapping tables (old id → new id)
  ------------------------------------------------------------------
  CREATE TEMP TABLE tmp_places (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_events (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_exclusive_groups (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_blueprints (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_blueprint_layout_ids (blueprint bigint,old_id uuid,new_id uuid,PRIMARY KEY(blueprint,old_id)) ON COMMIT DROP;
  PERFORM 1 FROM public.occasions WHERE id=oc FOR UPDATE;
  CREATE TEMP TABLE tmp_product_types (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_products (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_spots (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_inventory_pools (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_inventory_contexts (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_resources (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_resource_slots (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_scanner_fields (old_id bigint,new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_forms (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_information_hidden (old_id bigint, new_id bigint) ON COMMIT DROP;

  ------------------------------------------------------------------
  -- 3. Duplicate tables that reference the occasion directly
  ------------------------------------------------------------------

  -- 3a. Email Templates
  INSERT INTO public.email_templates (html, occasion, unit, subject, organization, code, title)
  SELECT DISTINCT ON (code) html, new_occ, v_target_unit, subject, v_organization, code, title
  FROM public.email_templates
  WHERE occasion = oc
  ORDER BY code, (unit IS NOT DISTINCT FROM v_source_unit) DESC,
    (organization IS NOT DISTINCT FROM v_organization) DESC, id DESC;

  -- 3b. Duplicate information_hidden rows using a loop and record mapping.
  FOR rec IN
    SELECT id, data
    FROM public.information_hidden
    WHERE occasion = oc AND NOT v_demo
  LOOP
    INSERT INTO public.information_hidden (created_at, data, occasion)
    VALUES (now(), rec.data, new_occ)
    RETURNING id INTO new_info_id;

    INSERT INTO tmp_information_hidden (old_id, new_id)
    VALUES (rec.id, new_info_id);
  END LOOP;

  -- 3c. Information – update its foreign key to information_hidden using the mapping.
  INSERT INTO public.information
    (created_at, title, description, is_hidden, "order", updated_at, type, occasion, data, information_hidden, unit)
  SELECT now(), title, description, is_hidden, "order", now(), type, new_occ, data,
         CASE WHEN information_hidden IS NOT NULL
              THEN (SELECT tih.new_id FROM tmp_information_hidden AS tih WHERE tih.old_id = information_hidden)
              ELSE NULL END,
         v_target_unit
  FROM public.information
  WHERE occasion = oc;

  -- 3d. Role Info
  INSERT INTO public.role_info (title, occasion)
  SELECT title, new_occ
  FROM public.role_info
  WHERE occasion = oc;

  ------------------------------------------------------------------
  -- 4. Duplicate tables with additional foreign keys (using loops)
  ------------------------------------------------------------------

  -- 4a. Places
  FOR rec IN
    SELECT id, title, description, type, created_at, coordinates, is_hidden, "order", icon, unit
    FROM public.places
    WHERE occasion = oc
  LOOP
    INSERT INTO public.places
      (title, description, type, created_at, coordinates, is_hidden, updated_at, occasion, "order", icon, unit)
    VALUES (rec.title, rec.description, rec.type, rec.created_at, rec.coordinates, rec.is_hidden, now(), new_occ, rec."order", rec.icon, v_target_unit)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_places (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 4b. Exclusive Groups
  FOR rec IN
    SELECT id, title
    FROM public.exclusive_groups
    WHERE occasion = oc
  LOOP
    INSERT INTO public.exclusive_groups (title, occasion)
    VALUES (rec.title, new_occ)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_exclusive_groups (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 4c. Events – adjust the "place" foreign key using tmp_places.
  FOR rec IN
    SELECT id, title, start_time, end_time, max_participants, description, place, split_for_men_women, is_group_event, is_hidden, type
    FROM public.events
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_place_id
      FROM tmp_places AS t
      WHERE t.old_id = rec.place;

    INSERT INTO public.events
      (created_at, title, start_time, end_time, max_participants, description, place, split_for_men_women, is_group_event, updated_at, is_hidden, occasion, type)
    VALUES (now(), rec.title, rec.start_time, rec.end_time, rec.max_participants, rec.description,
            COALESCE(new_place_id, rec.place), rec.split_for_men_women, rec.is_group_event, now(), rec.is_hidden, new_occ, rec.type)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_events (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 4d. Event Groups – update both parent and child using the event mapping.
  INSERT INTO public.event_groups (event_parent, event_child)
  SELECT
    (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = eg.event_parent),
    (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = eg.event_child)
  FROM public.event_groups eg
  WHERE eg.event_parent IN (SELECT old_id FROM tmp_events)
    AND eg.event_child IN (SELECT old_id FROM tmp_events);

  -- 4e. Event Roles – update event using mapping.
  INSERT INTO public.event_roles (event, role)
  SELECT (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = er.event), er.role
  FROM public.event_roles er
  WHERE er.event IN (SELECT old_id FROM tmp_events);

  -- 4f. Exclusive Events – update both event and group using mappings.
  INSERT INTO public.exclusive_events (event, "group")
  SELECT
    (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = ee.event),
    (SELECT teg.new_id FROM tmp_exclusive_groups AS teg WHERE teg.old_id = ee."group")
  FROM public.exclusive_events ee
  WHERE ee.event IN (SELECT old_id FROM tmp_events)
    AND ee."group" IN (SELECT old_id FROM tmp_exclusive_groups);

  ------------------------------------------------------------------
  -- 5. Duplicate ESHOP tables (using loops)
  ------------------------------------------------------------------

  -- 5a. Blueprints
  FOR rec IN
    SELECT id, data, title, organization, layout
    FROM eshop.blueprints
    WHERE occasion = oc
  LOOP
    PERFORM public.copy_blueprint_image_resources_internal(oc,new_occ,rec.layout);
    v_layout_ids:='{}';v_copied_layout:=rec.layout;
      -- Collect every declared record UUID, including nested preset documents.
      WITH RECURSIVE records(value) AS (
        SELECT rec.layout UNION ALL SELECT child.value FROM records CROSS JOIN LATERAL (
          SELECT item.value FROM jsonb_each(CASE WHEN jsonb_typeof(records.value)='object' THEN records.value ELSE '{}'::jsonb END) item
          UNION ALL SELECT item.value FROM jsonb_array_elements(CASE WHEN jsonb_typeof(records.value)='array' THEN records.value ELSE '[]'::jsonb END) item
        ) child
      )
      INSERT INTO tmp_blueprint_layout_ids(blueprint,old_id,new_id)
      SELECT rec.id,(value->>'id')::uuid,extensions.gen_random_uuid() FROM records WHERE jsonb_typeof(value)='object' AND value ? 'id'
      ON CONFLICT(blueprint,old_id) DO NOTHING;
      SELECT coalesce(jsonb_object_agg(old_id::text,new_id),'{}') INTO v_layout_ids FROM tmp_blueprint_layout_ids WHERE blueprint=rec.id;
      v_copied_layout:=public.remap_blueprint_layout_ids_internal(rec.layout,v_layout_ids);
      PERFORM public.validate_blueprint_layout_internal(v_copied_layout);
       PERFORM public.copy_blueprint_text_resources_internal(oc,NULL,new_occ,v_copied_layout);
       PERFORM public.check_blueprint_text_resources_internal(v_copied_layout,new_occ);
      PERFORM public.check_blueprint_image_resource_internal(v_copied_layout,new_occ);
    INSERT INTO eshop.blueprints
      (created_at, data, title, organization, occasion, updated_at,layout,layout_revision,layout_text_resource_ids)
    VALUES (now(), rec.data, rec.title, v_organization, new_occ, now(),v_copied_layout,0,public.blueprint_text_resource_ids_internal(v_copied_layout,new_occ))
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_blueprints (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 5b. Product Types
  FOR rec IN
    SELECT id, title, description, type, data
    FROM eshop.product_types
    WHERE occasion = oc
  LOOP
    INSERT INTO eshop.product_types
      (created_at, updated_at, title, description, type, data, occasion)
    VALUES (now(), now(), rec.title, rec.description, rec.type, rec.data, new_occ)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_product_types (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 5c. Products – adjust product_type via mapping.
  FOR rec IN
    SELECT id, title, description, price, data, product_type, is_hidden, currency_code, "order", maximum
    FROM eshop.products
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_pt_id
      FROM tmp_product_types AS t
      WHERE t.old_id = rec.product_type;

    INSERT INTO eshop.products
      (created_at, updated_at, title, description, price, data, product_type, occasion, is_hidden, currency_code, "order", maximum)
    VALUES (now(), now(), rec.title, rec.description, rec.price, rec.data,
            COALESCE(new_pt_id, rec.product_type), new_occ, rec.is_hidden, rec.currency_code, rec."order", rec.maximum)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_products (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- Inventory configuration is copied, never its allocations or reservations.
  FOR rec IN SELECT * FROM public.inventory_pools WHERE occasion=oc LOOP
    INSERT INTO public.inventory_pools(title,description,type,data,sellable_capacity,occasion)
    VALUES(rec.title,rec.description,rec.type,rec.data,rec.sellable_capacity,new_occ)
    RETURNING id INTO v_new_id;
    INSERT INTO tmp_inventory_pools VALUES(rec.id,v_new_id);
  END LOOP;
  FOR rec IN SELECT c.* FROM public.inventory_contexts c
    JOIN tmp_inventory_pools m ON m.old_id=c.inventory_pool LOOP
    INSERT INTO public.inventory_contexts(inventory_pool,block_date,title,"order",data)
    VALUES((SELECT new_id FROM tmp_inventory_pools WHERE old_id=rec.inventory_pool),
      rec.block_date,rec.title,rec."order",rec.data) RETURNING id INTO v_new_id;
    INSERT INTO tmp_inventory_contexts VALUES(rec.id,v_new_id);
  END LOOP;
  FOR rec IN SELECT r.* FROM public.resources r
    JOIN tmp_inventory_pools m ON m.old_id=r.inventory_pool LOOP
    v_resource_copy:=public.copy_inventory_resource_configuration_internal(rec.id,
      (SELECT new_id FROM tmp_inventory_pools WHERE old_id=rec.inventory_pool),
      (SELECT new_id FROM tmp_places WHERE old_id=rec.place));
    INSERT INTO tmp_resources VALUES(rec.id,(v_resource_copy->>'resourceId')::bigint);
    INSERT INTO tmp_resource_slots(old_id,new_id)
      SELECT key::bigint,value::text::bigint FROM jsonb_each(v_resource_copy->'slotMap');
  END LOOP;
  INSERT INTO eshop.product_inventory_contexts(product,inventory_context,quantity)
    SELECT p.new_id,c.new_id,x.quantity FROM eshop.product_inventory_contexts x
    JOIN tmp_products p ON p.old_id=x.product
    JOIN tmp_inventory_contexts c ON c.old_id=x.inventory_context;

  -- 5d. Spots – adjust foreign keys for product and blueprint.
  FOR rec IN
    SELECT id, product, secret, secret_expiration_time, title, order_product_ticket, blueprint, inventory_context, resource, resource_slot
    FROM eshop.spots
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_product_id
      FROM tmp_products AS t
      WHERE t.old_id = rec.product;

    SELECT t.new_id INTO new_bp_id
      FROM tmp_blueprints AS t
      WHERE t.old_id = rec.blueprint;

    v_new_id:=public.copy_empty_inventory_spot_internal(rec.id,new_occ,COALESCE(new_product_id, rec.product),COALESCE(new_bp_id, rec.blueprint),
      (SELECT new_id FROM tmp_inventory_contexts WHERE old_id=rec.inventory_context),
      (SELECT new_id FROM tmp_resources WHERE old_id=rec.resource),
      (SELECT new_id FROM tmp_resource_slots WHERE old_id=rec.resource_slot));

    INSERT INTO tmp_spots (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  ------------------------------------------------------------------
  -- Copied geometry and commercial state share the same new UUID mapping.
  -- Holds/orders are deliberately absent and numeric spots/products remap too.
  INSERT INTO eshop.blueprint_seat_bindings(blueprint,node_id,spot,selection_unit,group_node,blocked,product_assignment_mode)
  SELECT bp.new_id,node_map.new_id,sp.new_id,unit_map.new_id,group_map.new_id,sb.blocked,sb.product_assignment_mode
  FROM eshop.blueprint_seat_bindings sb JOIN tmp_blueprints bp ON bp.old_id=sb.blueprint JOIN tmp_spots sp ON sp.old_id=sb.spot
  JOIN tmp_blueprint_layout_ids node_map ON node_map.blueprint=sb.blueprint AND node_map.old_id=sb.node_id
  LEFT JOIN tmp_blueprint_layout_ids unit_map ON unit_map.blueprint=sb.blueprint AND unit_map.old_id=sb.selection_unit
  LEFT JOIN tmp_blueprint_layout_ids group_map ON group_map.blueprint=sb.blueprint AND group_map.old_id=sb.group_node;
  INSERT INTO eshop.blueprint_group_products(blueprint,group_node,product)
  SELECT bp.new_id,node_map.new_id,p.new_id FROM eshop.blueprint_group_products gp
  JOIN tmp_blueprints bp ON bp.old_id=gp.blueprint JOIN tmp_products p ON p.old_id=gp.product
  JOIN tmp_blueprint_layout_ids node_map ON node_map.blueprint=gp.blueprint AND node_map.old_id=gp.group_node;
  INSERT INTO eshop.blueprint_area_bindings(blueprint,node_id,inventory_context,product)
  SELECT bp.new_id,node_map.new_id,c.new_id,p.new_id FROM eshop.blueprint_area_bindings ab JOIN tmp_blueprints bp ON bp.old_id=ab.blueprint
  JOIN tmp_inventory_contexts c ON c.old_id=ab.inventory_context JOIN tmp_products p ON p.old_id=ab.product
  JOIN tmp_blueprint_layout_ids node_map ON node_map.blueprint=ab.blueprint AND node_map.old_id=ab.node_id;

  -- 7. Duplicate Forms and Form Fields
  ------------------------------------------------------------------

  -- 7a. Forms – adjust the blueprint foreign key via mapping and update the link to be unique.
  FOR rec IN
    SELECT id, data, key, type, bank_account, deadline_duration_seconds, is_open, link, blueprint, header, header_off, title, participant_capacity, waitlist_enabled, show_remaining_capacity, waitlist_offer_duration_seconds
    FROM public.forms
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_bp_id
      FROM tmp_blueprints AS t
      WHERE t.old_id = rec.blueprint;

    INSERT INTO public.forms
      (created_at, data, key, occasion, type, bank_account, deadline_duration_seconds, is_open, link, blueprint, header, header_off, updated_at, title, participant_capacity, waitlist_enabled, show_remaining_capacity, waitlist_offer_duration_seconds)
    VALUES (now(), public.normalize_form_metadata_internal(rec.data)-'sale_opening_notifications'-'analytics', uuid_generate_v4(), new_occ, rec.type,
            CASE WHEN v_demo THEN NULL WHEN v_source_unit = v_target_unit OR EXISTS (
              SELECT 1 FROM eshop.unit_bank_accounts uba
              WHERE uba.unit = v_target_unit AND uba.bank_account = rec.bank_account)
              THEN rec.bank_account ELSE NULL END,
            rec.deadline_duration_seconds,
            CASE WHEN v_demo THEN false WHEN v_source_unit <> v_target_unit AND rec.bank_account IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM eshop.unit_bank_accounts uba
                WHERE uba.unit = v_target_unit AND uba.bank_account = rec.bank_account)
              THEN false ELSE rec.is_open END,
            NULL,
            new_bp_id, rec.header, rec.header_off, now(), rec.title, rec.participant_capacity, rec.waitlist_enabled, rec.show_remaining_capacity, rec.waitlist_offer_duration_seconds)
    RETURNING id INTO v_new_id;

    UPDATE public.forms SET link=public.reserve_public_link_internal('form',v_new_id,NULL,true) WHERE id=v_new_id;

    INSERT INTO tmp_forms (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 7b. Form Fields – update the "form" foreign key and product_type via mapping tables.
  FOR rec IN SELECT ff.* FROM public.form_fields ff WHERE ff.form IN (SELECT old_id FROM tmp_forms)
    AND NOT (ff.type='product_type' AND ff.is_ticket_field AND ff.is_hidden AND EXISTS(SELECT 1 FROM eshop.product_types pt WHERE pt.id=ff.product_type AND pt.type='spot')
      AND NOT EXISTS(SELECT 1 FROM eshop.products p WHERE p.product_type=ff.product_type)) LOOP
    INSERT INTO public.form_fields(created_at,title,description,data,type,is_required,form,is_hidden,"order",product_type,is_ticket_field)
    VALUES(now(),rec.title,rec.description,rec.data,rec.type,rec.is_required,
      (SELECT new_id FROM tmp_forms WHERE old_id=rec.form),
      CASE WHEN rec.type='product_type' AND rec.is_ticket_field AND EXISTS(SELECT 1 FROM eshop.product_types pt WHERE pt.id=rec.product_type AND pt.type='spot')
        THEN false ELSE rec.is_hidden END,rec."order",
      (SELECT new_id FROM tmp_product_types WHERE old_id=rec.product_type),rec.is_ticket_field) RETURNING id INTO v_new_id;
    INSERT INTO tmp_scanner_fields VALUES(rec.id,v_new_id);
  END LOOP;
  INSERT INTO public.scanner_settings(occasion_id,config)
  SELECT new_occ,jsonb_set(jsonb_set(config,'{products}',jsonb_build_object('mode',config#>>'{products,mode}',
    'ids',coalesce((SELECT jsonb_agg(m.new_id ORDER BY n) FROM jsonb_array_elements(config#>'{products,ids}') WITH ORDINALITY x(p,n) JOIN tmp_products m ON m.old_id=p::text::bigint),'[]'::jsonb),
    'order',coalesce((SELECT jsonb_agg(m.new_id ORDER BY n) FROM jsonb_array_elements(config#>'{products,order}') WITH ORDINALITY x(p,n) JOIN tmp_products m ON m.old_id=p::text::bigint),'[]'::jsonb))),
    '{fields}',coalesce((SELECT jsonb_agg(CASE WHEN f->>'source'='builtin' THEN f ELSE
      f||jsonb_build_object('form_id',fm.new_id,'field_id',ff.new_id,'key',(CASE WHEN f->>'source'='ticket_field' THEN 'ticket' ELSE 'order' END)||':'||fm.new_id||':'||ff.new_id) END ORDER BY n)
      FROM jsonb_array_elements(config->'fields') WITH ORDINALITY x(f,n)
      LEFT JOIN tmp_forms fm ON fm.old_id=(f->>'form_id')::bigint LEFT JOIN tmp_scanner_fields ff ON ff.old_id=(f->>'field_id')::bigint
      WHERE f->>'source'='builtin' OR (fm.new_id IS NOT NULL AND ff.new_id IS NOT NULL)),'[]'::jsonb))
  FROM public.scanner_settings WHERE occasion_id=oc;


  ------------------------------------------------------------------
  -- 8. Return the new occasion id
  ------------------------------------------------------------------
  -- References are remapped only after the complete type map exists.
  UPDATE public.occasions o SET features=(SELECT jsonb_agg(CASE WHEN f->>'code'='ticket' AND f ? 'layout'
    THEN jsonb_set(f,'{layout,templates}',(SELECT jsonb_object_agg(t.key,jsonb_set(t.value,'{elements}',
      (SELECT jsonb_agg(CASE WHEN e->>'binding'='productType' THEN jsonb_set(e,'{productTypeId}',
        to_jsonb((SELECT m.new_id FROM tmp_product_types m WHERE m.old_id=(e->>'productTypeId')::bigint))) ELSE e END ORDER BY n)
       FROM jsonb_array_elements(t.value->'elements') WITH ORDINALITY x(e,n)))) FROM jsonb_each(f->'layout'->'templates') t)) ELSE f END ORDER BY n)
    FROM jsonb_array_elements(o.features) WITH ORDINALITY x(f,n)) WHERE o.id=new_occ;
  PERFORM public.validate_ticket_layout_references(new_occ,f->'layout') FROM public.occasions o CROSS JOIN LATERAL jsonb_array_elements(o.features) f WHERE o.id=new_occ AND f->>'code'='ticket' AND f ? 'layout';
  DROP TABLE tmp_places, tmp_events, tmp_exclusive_groups, tmp_blueprints,tmp_blueprint_layout_ids,
    tmp_product_types, tmp_products, tmp_spots, tmp_forms, tmp_information_hidden,
    tmp_inventory_pools,tmp_inventory_contexts,tmp_resources,tmp_resource_slots,tmp_scanner_fields;
  PERFORM public.assert_form_primary_products_internal(id) FROM public.forms WHERE occasion=new_occ;
  PERFORM public.notification_center_form_created_internal(id) FROM public.forms WHERE occasion=new_occ;
  RETURN new_occ;
END;
$$ LANGUAGE plpgsql;
REVOKE ALL ON FUNCTION public.duplicate_occasion_internal_v1(bigint,bigint)
  FROM PUBLIC, anon, authenticated, service_role;

-- Existing internal callers retain same-unit semantics.
CREATE OR REPLACE FUNCTION public.duplicate_occasion_internal_v1(oc bigint)
RETURNS bigint LANGUAGE sql VOLATILE SECURITY DEFINER
SET search_path = public, extensions AS $$
  SELECT public.duplicate_occasion_internal_v1(oc, NULL);
$$;
REVOKE ALL ON FUNCTION public.duplicate_occasion_internal_v1(bigint)
  FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.duplicate_occasion_internal_v1(bigint,bigint,text) FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.duplicate_occasion_internal_v1(oc bigint,p_target_unit bigint)
RETURNS bigint LANGUAGE sql SECURITY DEFINER SET search_path = public, extensions AS $$
 SELECT public.duplicate_occasion_internal_v1(oc,p_target_unit,'en');
$$;
REVOKE ALL ON FUNCTION public.duplicate_occasion_internal_v1(bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: others/configuration_settings_contract.sql
-- Generated from packages/festapp_contracts/configuration-settings.json.
CREATE OR REPLACE FUNCTION public.configuration_settings_contract_internal_v1() RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $contract$
 SELECT $json${"occasion":{"place_name":{"type":"string","nullable":true,"maxLength":8192},"reply_to":{"type":"email","nullable":true},"timezone":{"type":"timezone","nullable":true},"image":{"type":"string","nullable":true,"maxLength":8192}},"unit":{"reply_to":{"type":"email","nullable":true},"communication_tone":{"type":"string","enum":["formal","informal"],"nullable":true},"timezone":{"type":"timezone","nullable":true},"measurement_enabled":{"type":"boolean"},"measurement_consent_layout":{"type":"string","enum":["bar","modal"],"nullable":true},"measurement_consent_title":{"type":"string","nullable":true,"maxLength":80},"measurement_consent_text":{"type":"string","nullable":true,"maxLength":500},"measurement_gtm_container":{"type":"string","nullable":true,"maxLength":36,"pattern":"^GTM-[A-Z0-9]{4,32}$"},"measurement_scripts":{"type":"string","nullable":true,"maxLength":5000},"measurement_privacy_url":{"type":"string","nullable":true,"maxLength":2048,"pattern":"^(https://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:([0-9]{1,4}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?([/?#][^\\s\\\\]*)?)?$"},"measurement_consent_version":{"type":"integer","minimum":1,"maximum":2147483647},"measurement_consent_bridge":{"type":"boolean"},"measurement_websites":{"type":"array","maxItems":10,"items":{"type":"string","maxLength":2048,"pattern":"^https://[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:([0-9]{1,4}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?$","allOf":[{"type":"string","pattern":"^https://(?:(?!(?:[a-z0-9-]+\\.)*(?:[0-9]+|0x[0-9a-f]+)(?::[0-9]+)?$)[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*|(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])(?:\\.(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])){3})(?::(?!443$)(?:0|[1-9][0-9]{0,3}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?$"}]}}},"features":{"ticket":{"is_enabled":{"type":"boolean"},"can_scan_manually":{"type":"boolean"},"show_hidden_note":{"type":"boolean"}},"form":{"is_enabled":{"type":"boolean"},"external_form_link":{"type":"string","nullable":true,"maxLength":8192},"external_price":{"type":"string","nullable":true,"maxLength":8192},"reserve_button_title":{"type":"string","nullable":true,"maxLength":8192},"use_external_form":{"type":"boolean"},"reminder_is_enabled":{"type":"boolean","nullable":true},"reminder_interval_seconds":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000},"deadline_duration_seconds":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000}},"songbook":{"is_enabled":{"type":"boolean"}},"game":{"is_enabled":{"type":"boolean"}},"user_groups":{"is_enabled":{"type":"boolean"}},"my_schedule":{"is_enabled":{"type":"boolean"}},"services":{"is_enabled":{"type":"boolean"},"services_mode":{"type":"string","enum":["stay","capacity_groups"]},"allow_accommodation":{"type":"boolean"},"allow_food":{"type":"boolean"}},"entry_code":{"is_enabled":{"type":"boolean"}},"companions":{"is_enabled":{"type":"boolean"},"max_companions":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000},"allow_user_create":{"type":"boolean"},"allow_admin_assign":{"type":"boolean"}},"blueprint":{"is_enabled":{"type":"boolean"}},"timetable":{"is_enabled":{"type":"boolean"}},"map":{"is_enabled":{"type":"boolean"},"defaultMapZoom":{"type":"number","minimum":0,"maximum":24},"defaultMapLocation":{"type":"object","properties":{"lat":{"type":"number","minimum":-90,"maximum":90},"lng":{"type":"number","minimum":-180,"maximum":180}},"required":["lat","lng"]},"map_layer":{"type":"object","properties":{"logo":{"type":"string","nullable":true,"maxLength":8192},"text":{"type":"string","nullable":true,"maxLength":8192},"logo_link":{"type":"string","nullable":true,"maxLength":8192},"text_link":{"type":"string","nullable":true,"maxLength":8192},"layer_link":{"type":"string","nullable":true,"maxLength":8192},"offlineMapBundleManifestURL":{"type":"string","nullable":true,"maxLength":8192},"forceOfflineMap":{"type":"boolean"}}},"map_layer_offline":{"type":"object","properties":{"logo":{"type":"string","nullable":true,"maxLength":8192},"text":{"type":"string","nullable":true,"maxLength":8192},"logo_link":{"type":"string","nullable":true,"maxLength":8192},"text_link":{"type":"string","nullable":true,"maxLength":8192},"layer_link":{"type":"string","nullable":true,"maxLength":8192},"offlineMapBundleManifestURL":{"type":"string","nullable":true,"maxLength":8192},"forceOfflineMap":{"type":"boolean"}}}},"quotes":{"is_enabled":{"type":"boolean"}},"workshops":{"is_enabled":{"type":"boolean"},"start_time":{"type":"datetime","nullable":true},"registration_not_open_message":{"type":"string","nullable":true,"maxLength":8192}},"volunteers":{"is_enabled":{"type":"boolean"}},"schedule":{"is_enabled":{"type":"boolean"},"schedule_type":{"type":"string","nullable":true,"enum":["basic","advanced","light"]},"enable_children":{"type":"boolean"},"break_definition":{"type":"string","enum":["time","place"]},"afternoon_break_time":{"type":"string","pattern":"^([01][0-9]|2[0-3]):[0-5][0-9]$"},"evening_break_time":{"type":"string","pattern":"^([01][0-9]|2[0-3]):[0-5][0-9]$"},"event_types":{"type":"array","maxItems":100,"items":{"type":"object","properties":{"code":{"type":"string","maxLength":512},"title":{"type":"string","maxLength":512},"colorDefinition":{"type":"string","maxLength":512}},"required":["code","title","colorDefinition"]}}},"contract":{"is_enabled":{"type":"boolean"},"transport":{"type":"string","nullable":true,"maxLength":8192},"departure_point":{"type":"string","nullable":true,"maxLength":8192},"place_of_stay":{"type":"string","nullable":true,"maxLength":8192},"tour_name":{"type":"string","nullable":true,"maxLength":8192},"tour_date":{"type":"string","nullable":true,"maxLength":8192},"notes":{"type":"string","nullable":true,"maxLength":8192},"number_of_days":{"type":"string","nullable":true,"maxLength":8192},"payment_info":{"type":"string","nullable":true,"maxLength":8192}},"deposit":{"is_enabled":{"type":"boolean"},"deposit_mode":{"type":"string","enum":["real","virtual"]},"deposit_deadline":{"type":"string","nullable":true,"maxLength":8192},"deposit_deadline_days":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000},"meta_surcharge_description":{"type":"string","nullable":true,"maxLength":8192}},"import":{"is_enabled":{"type":"boolean"},"import_from_csv":{"type":"boolean"},"import_from_tickets":{"type":"boolean"},"auto_import":{"type":"boolean"}},"global_search":{"is_enabled":{"type":"boolean"}},"event_feedback":{"is_enabled":{"type":"boolean"}},"program_notifications":{"is_enabled":{"type":"boolean"}},"counseling":{"is_enabled":{"type":"boolean"},"counseling_event_type":{"type":"string","nullable":true,"maxLength":8192},"registration_start_time":{"type":"datetime","nullable":true},"max_active_bookings":{"type":"integer","nullable":true,"minimum":0,"maximum":31536000}},"cleaning":{"is_enabled":{"type":"boolean"}},"reception":{"is_enabled":{"type":"boolean"}}},"nativeFeatures":{"services":{"room_rules_enabled":{"type":"boolean"}}},"appOnly":["workshops","map","songbook","game","my_schedule","user_groups","entry_code","timetable","volunteers","companions","schedule","import","global_search","event_feedback","program_notifications","counseling","cleaning","reception"]}$json$::jsonb;
$contract$;
REVOKE ALL ON FUNCTION public.configuration_settings_contract_internal_v1() FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: others/configuration_settings.sql
-- Narrow authoring intent, shared by UI and MCP. Never a caller-selected JSON path.
CREATE OR REPLACE FUNCTION public.validate_configuration_value_internal_v1(value jsonb, rule jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE k text; item jsonb; kind text:=rule->>'type';
BEGIN
 IF value='null'::jsonb AND COALESCE((rule->>'nullable')::boolean,false) THEN RETURN; END IF;
 IF kind IN ('string','datetime','email','timezone') THEN
  IF jsonb_typeof(value)<>'string' OR length(value#>>'{}')>COALESCE((rule->>'maxLength')::int,8192) THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid settings text'; END IF;
  IF kind='email' AND (value#>>'{}') !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$' THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid Reply-To'; END IF;
  IF kind='timezone' AND NOT EXISTS(SELECT FROM pg_timezone_names WHERE name=value#>>'{}') THEN
   RAISE invalid_parameter_value USING MESSAGE='unknown timezone'; END IF;
  IF kind='datetime' THEN
   IF (value#>>'{}') !~ '(Z|[+-][0-9]{2}:[0-9]{2})$' THEN RAISE invalid_parameter_value USING MESSAGE='explicit timestamp offset required'; END IF;
   PERFORM (value#>>'{}')::timestamptz;
  END IF;
 ELSIF kind IN ('integer','number') THEN
  IF jsonb_typeof(value)<>'number' THEN RAISE invalid_parameter_value USING MESSAGE='invalid settings number'; END IF;
  IF (kind='integer' AND (value#>>'{}')::numeric<>trunc((value#>>'{}')::numeric))
   OR (rule ? 'minimum' AND (value#>>'{}')::numeric<(rule->>'minimum')::numeric)
   OR (rule ? 'maximum' AND (value#>>'{}')::numeric>(rule->>'maximum')::numeric) THEN
   RAISE invalid_parameter_value USING MESSAGE='settings number out of range'; END IF;
 ELSIF kind='boolean' THEN
  IF jsonb_typeof(value)<>'boolean' THEN RAISE invalid_parameter_value USING MESSAGE='invalid settings boolean'; END IF;
 ELSIF kind='object' THEN
  IF jsonb_typeof(value)<>'object' THEN RAISE invalid_parameter_value USING MESSAGE='invalid settings object'; END IF;
  IF EXISTS(SELECT FROM jsonb_array_elements_text(COALESCE(rule->'required','[]')) AS required_keys(required_key) WHERE NOT value ? required_key) THEN
   RAISE invalid_parameter_value USING MESSAGE='incomplete settings object'; END IF;
  FOR k,item IN SELECT * FROM jsonb_each(value) LOOP
   IF NOT (rule->'properties' ? k) THEN RAISE invalid_parameter_value USING MESSAGE='unsupported settings field'; END IF;
   PERFORM public.validate_configuration_value_internal_v1(item,rule->'properties'->k);
  END LOOP;
 ELSIF kind='array' THEN
  IF jsonb_typeof(value)<>'array' OR jsonb_array_length(value)>COALESCE((rule->>'maxItems')::int,100) THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid settings array'; END IF;
  FOR item IN SELECT * FROM jsonb_array_elements(value) LOOP
   PERFORM public.validate_configuration_value_internal_v1(item,rule->'items');
  END LOOP;
 ELSE RAISE invalid_parameter_value USING MESSAGE='unsupported settings type'; END IF;
 -- Standard intersections express stricter authoring rules while retaining
 -- the released lexical constraint in existing API response schemas.
 FOR item IN SELECT * FROM jsonb_array_elements(coalesce(rule->'allOf','[]'::jsonb)) LOOP
  PERFORM public.validate_configuration_value_internal_v1(value,item);
 END LOOP;
 IF rule ? 'enum' AND NOT (rule->'enum' @> jsonb_build_array(value)) THEN RAISE invalid_parameter_value USING MESSAGE='invalid settings choice'; END IF;
 IF rule ? 'pattern' AND (value#>>'{}') !~ (rule->>'pattern') THEN RAISE invalid_parameter_value USING MESSAGE='invalid settings format'; END IF;
END $$;
REVOKE ALL ON FUNCTION public.validate_configuration_value_internal_v1(jsonb,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.merge_configuration_settings_internal_v1(current_data jsonb, settings jsonb, scope text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE k text; value jsonb; result jsonb:=COALESCE(NULLIF(current_data,'null'::jsonb),'{}');
BEGIN
 PERFORM public.validate_configuration_value_internal_v1(settings,jsonb_build_object('type','object','properties',public.configuration_settings_contract_internal_v1()->scope));
 FOR k,value IN SELECT * FROM jsonb_each(settings) LOOP
  result:=CASE WHEN value='null'::jsonb THEN result-k ELSE jsonb_set(result,ARRAY[k],value,true) END;
 END LOOP;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.merge_configuration_settings_internal_v1(jsonb,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.apply_occasion_settings_intent_internal_v1(p_occasion bigint, intent jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE current_row public.occasions%ROWTYPE; result jsonb:=intent; f jsonb; old_f jsonb;
 features jsonb; patch jsonb; code text; k text; rule jsonb; supported boolean;
 spec jsonb:=public.configuration_settings_contract_internal_v1();
BEGIN
 SELECT * INTO STRICT current_row FROM public.occasions WHERE id=p_occasion;
 SELECT COALESCE((data->>'IS_APP_SUPPORTED')::boolean,false) INTO supported FROM public.organizations WHERE id=current_row.organization;
 IF intent ? 'settings' THEN
  IF intent ? 'data' THEN RAISE invalid_parameter_value USING MESSAGE='choose settings intent or legacy data'; END IF;
  result:=(result-'settings')||jsonb_build_object('data',public.merge_configuration_settings_internal_v1(current_row.data,intent->'settings','occasion'));
 ELSIF intent ? 'data' THEN
  -- Released full-snapshot clients retain their boundary; known fields share validation.
  IF jsonb_typeof(intent->'data')<>'object' THEN RAISE invalid_parameter_value USING MESSAGE='invalid occasion metadata'; END IF;
  FOR k,rule IN SELECT * FROM jsonb_each(spec->'occasion') LOOP
   IF intent->'data' ? k THEN PERFORM public.validate_configuration_value_internal_v1(intent->'data'->k,rule); END IF;
  END LOOP;
 END IF;
 IF result#>>'{data,image}' IS DISTINCT FROM current_row.data->>'image' AND result#>>'{data,image}' IS NOT NULL
  AND NOT EXISTS(SELECT FROM public.images WHERE link=result#>>'{data,image}' AND (occasion=p_occasion OR unit=current_row.unit)) THEN
  RAISE invalid_parameter_value USING MESSAGE='image must belong to the occasion or its organizer'; END IF;
 IF result ? 'data' THEN result:=jsonb_set(result,'{data}',jsonb_set(result->'data','{client_sync_v1}',COALESCE(current_row.data->'client_sync_v1','false'),true)); END IF;
 IF intent ? 'feature_changes' THEN
  IF intent ? 'features' OR jsonb_typeof(intent->'feature_changes')<>'array' OR jsonb_array_length(intent->'feature_changes')>25 THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid feature settings intent'; END IF;
  features:=COALESCE(current_row.features,'[]');
  IF (SELECT count(*)<>count(DISTINCT x->>'code') FROM jsonb_array_elements(intent->'feature_changes') x) THEN
   RAISE invalid_parameter_value USING MESSAGE='duplicate feature'; END IF;
  FOR patch IN SELECT * FROM jsonb_array_elements(intent->'feature_changes') LOOP
   code:=patch->>'code';
   IF NOT (spec->'features' ? code) THEN RAISE invalid_parameter_value USING MESSAGE='unsupported feature'; END IF;
   PERFORM public.validate_configuration_value_internal_v1(patch-'code',jsonb_build_object('type','object','properties',spec->'features'->code));
   SELECT value INTO old_f FROM jsonb_array_elements(features) WHERE value->>'code'=code;
   f:=COALESCE(old_f,jsonb_build_object('code',code,'is_enabled',false))||patch;
   SELECT COALESCE(jsonb_agg(value),'[]') INTO features FROM jsonb_array_elements(features) WHERE value->>'code'<>code;
   features:=features||jsonb_build_array(f);
  END LOOP;
  result:=(result-'feature_changes')||jsonb_build_object('features',features);
 ELSIF NOT (intent ? 'features') THEN
  result:=result||jsonb_build_object('features',COALESCE(current_row.features,'[]'));
 END IF;
 -- Validate shared known settings on both current intent and released snapshots.
 IF jsonb_typeof(result->'features')<>'array' THEN RAISE invalid_parameter_value USING MESSAGE='invalid features'; END IF;
 FOR f IN SELECT * FROM jsonb_array_elements(result->'features') LOOP
  code:=f->>'code';
  SELECT value INTO old_f FROM jsonb_array_elements(COALESCE(current_row.features,'[]')) WHERE value->>'code'=code;
  IF f IS DISTINCT FROM old_f AND spec->'features' ? code THEN
   IF code='map' THEN
    FOR patch IN SELECT * FROM jsonb_array_elements(jsonb_build_array(f->'map_layer',f->'map_layer_offline')) LOOP
     IF COALESCE((patch->>'forceOfflineMap')::boolean,false) AND NULLIF(btrim(patch->>'offlineMapBundleManifestURL'),'') IS NULL THEN
      RAISE invalid_parameter_value USING MESSAGE='MapLibre requires a bundle manifest'; END IF;
    END LOOP;
   END IF;
   FOR k,rule IN SELECT * FROM jsonb_each(
     (spec->'features'->code) || coalesce(spec#>ARRAY['nativeFeatures',code],'{}'::jsonb)
   ) LOOP
    IF f ? k THEN PERFORM public.validate_configuration_value_internal_v1(f->k,rule); END IF;
   END LOOP;
  END IF;
  IF code='program_notifications' AND COALESCE((f->>'is_enabled')::boolean,false) THEN RAISE invalid_parameter_value USING MESSAGE='program notifications delivery is not implemented'; END IF;
  IF NOT supported AND spec->'appOnly' ? code AND COALESCE((f->>'is_enabled')::boolean,false)
   AND NOT COALESCE((old_f->>'is_enabled')::boolean,false) THEN RAISE invalid_parameter_value USING MESSAGE='feature requires app-supported tenant'; END IF;
  IF NOT supported AND code='form' AND NOT COALESCE((f->>'is_enabled')::boolean,false) THEN
   RAISE invalid_parameter_value USING MESSAGE='form is required for this tenant'; END IF;
 END LOOP;
 IF intent ? 'title' AND intent->'title'<>'null'::jsonb AND (jsonb_typeof(intent->'title')<>'string' OR nullif(btrim(intent->>'title'),'') IS NULL OR length(intent->>'title')>512) THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid occasion title'; END IF;
 IF COALESCE((intent->>'start_time')::timestamptz,current_row.start_time)>COALESCE((intent->>'end_time')::timestamptz,current_row.end_time) THEN
  RAISE invalid_parameter_value USING MESSAGE='occasion start must precede end'; END IF;
 IF COALESCE((intent->>'is_promoted')::boolean,current_row.is_promoted) AND NULLIF(COALESCE(result->'data',current_row.data)->>'image','') IS NULL THEN
  RAISE invalid_parameter_value USING MESSAGE='promotion requires an occasion image'; END IF;
 IF COALESCE((current_row.data->>'client_sync_v1')::boolean,false) AND NOT current_row.is_hidden AND COALESCE((intent->>'is_hidden')::boolean,false) THEN
  RAISE object_not_in_prerequisite_state USING MESSAGE='disable client_sync_v1 before hiding occasion'; END IF;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.apply_occasion_settings_intent_internal_v1(bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: others/get_ticket_layout_write_contract_v1.sql
-- Generated by automation/generate_ticket_layout_write_contract.py.
-- A readiness probe, not a write dispatcher or a grant to any new executor.
CREATE OR REPLACE FUNCTION public.get_ticket_layout_write_contract_v1()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE ready boolean;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.user_info WHERE id=auth.uid()) THEN
  RAISE insufficient_privilege USING MESSAGE='authenticated user required'; END IF;
 SELECT coalesce(bool_and(p.oid IS NOT NULL AND md5(btrim(p.prosrc,E' \n\r\t'))=expected.body_md5
  AND p.prosecdef=expected.definer AND (EXISTS(SELECT 1 FROM unnest(p.proconfig) setting
   WHERE regexp_replace(setting,'[[:space:]]','','g')='search_path=public,extensions')=expected.needs_path)),false)
 INTO ready FROM (VALUES
  ('public.active_membership(boolean,boolean)','2dd31a8b531c745b2ed16af90e0260ea',false,false),
  ('public.administration_navigation_rule(boolean,boolean,boolean,boolean,boolean)','7a9559975e19ae53e8b15a23a4b8b68a',false,false),
  ('public.blueprint_write_rule(boolean,boolean)','0c68680b6879b48966f2bf3bc0210d37',false,false),
  ('public.can_create_occasion(bigint)','f13b39c68d18a53dbb79125c23d7dc23',true,true),
  ('public.can_delete_orders(bigint)','8db8081db5e65a6948f4cefe1b109f93',true,true),
  ('public.can_edit_occasion(bigint,bigint)','af8850fc3a3bed9a06274880669c340d',true,true),
  ('public.can_edit_ticket_layout(bigint)','bb45fdb1e72cd16860e9719c8f9ab84f',true,true),
  ('public.can_edit_ticket_layout_as_actor_internal_v1(uuid,bigint)','f6ee7e318387522f6146e13b3c4854f7',true,true),
  ('public.can_manage_occasion_participants(bigint)','8cb3dd4327ae5c9302da134994dd5d07',true,true),
  ('public.can_manage_unit_users(bigint)','700c32f30396d2bc5bb21553c2f42ca8',true,true),
  ('public.can_preview_ticket_readonly(bigint)','48efb47c1529b5106cbab4edf641fd0a',true,true),
  ('public.can_read_information_editor_bundle(bigint)','ba203be730cbf9acca46c0b3e63363ad',true,true),
  ('public.can_read_map_editor_bundle(bigint)','02c9fbcfcd61c8598e88407a9f3070fa',true,true),
  ('public.can_read_orders(bigint)','795b29c048acb37bc949683bfc586f43',true,true),
  ('public.can_read_ticket_layout(bigint)','50105a20a0ff5d89389f80e5dd9f891c',true,true),
  ('public.can_read_unit_users(bigint)','76b08038f169406ba1ba56652e44608e',true,true),
  ('public.can_write_orders(bigint)','680cbd3862cc0f6abc89d7d2497c7fb1',true,true),
  ('public.can_write_orders_as_actor_internal(uuid,bigint)','064d9d9fe95cfbb62ccbe39efa120a62',false,false),
  ('public.cleaning_crew_navigation_rule(boolean)','30e845096d248f7112e1d570bb489e6a',false,false),
  ('public.client_activity_read_rule(boolean,boolean,boolean)','002ce7bce477126bcdab9e94db022734',false,false),
  ('public.client_commit_read_rule(boolean,boolean,boolean)','229306cbca2f8a160f4d66b2598fc127',false,false),
  ('public.closed_occasion_enrolment_rule(boolean,boolean,boolean,boolean)','9f7f53c36711c06eb5a130dc339b325b',false,false),
  ('public.companion_assignment_rule(boolean,boolean)','7d53e2d7e2196b118c29f85cc90d0ab2',false,false),
  ('public.context_private_access_rule(boolean,boolean,boolean)','a187283398f1802a1b79b46963ff98b6',false,false),
  ('public.demo_own_work_rule(boolean,boolean,boolean,boolean)','3dd99e356714a2005743f678f09f7ae9',false,false),
  ('public.email_template_read_rule(boolean,boolean)','6501d868e3a245da411c8685a6c39406',false,false),
  ('public.email_template_write_rule(boolean,boolean)','ace7a31980f690d9f854ab8c0474ae25',false,false),
  ('public.event_attendance_read_rule(boolean,boolean)','e85f194d54fb7db63b079e5d689de085',false,false),
  ('public.form_authoring_rule(boolean,boolean)','378d42348079d8d5df8ed0d914f5d007',false,false),
  ('public.form_catalog_read_rule(boolean,boolean,boolean)','7a7263f988a28c0272c14f0234b12563',false,false),
  ('public.form_copy_source_rule(boolean,boolean)','0fff049746a86488382290a67c8c9838',false,false),
  ('public.group_assignments_write_rule(boolean,boolean,boolean,boolean)','0221c1b7823f38a4d5afa4abe5e0912f',false,false),
  ('public.group_data_read_rule(boolean,boolean)','a5a4e0f5924790a0c9e68e79bc606a1e',false,false),
  ('public.group_editor_read_rule(boolean,boolean,boolean)','c1fd67eb4de0001ed5aaffb65d36b437',false,false),
  ('public.group_members_read_rule(boolean,boolean,boolean)','c8e7fdf47b08fac95a18ed026d4d07bc',false,false),
  ('public.group_members_write_rule(boolean,boolean)','46f6cef5344290b2caf0182185c3ce4e',false,false),
  ('public.group_places_read_rule(boolean,boolean,boolean,boolean,boolean,boolean)','937805bab351b685970512e7f5e6f285',false,false),
  ('public.group_write_rule(boolean,boolean,boolean)','3dd26a325ee3dd2e391136570cbc5f60',false,false),
  ('public.inventory_copy_target_rule(boolean,boolean)','604bd24712dc418a35616de6d38e0578',false,false),
  ('public.map_editor_read_rule(boolean,boolean)','3f4dc9022d50562b6a48d6e46b0c5928',false,false),
  ('public.merge_ticket_appearance_internal_v1(bigint,jsonb,jsonb)','90f400969c6f3faa1c01cda12c36d96b',false,true),
  ('public.merge_ticket_layout_features(jsonb,jsonb,jsonb,boolean)','d8c6d2e6a64880af2fa1e5553dbf85f5',false,true),
  ('public.news_data_read_rule(boolean,boolean,boolean,boolean,boolean,boolean)','f68f00938a5a8efee47af7edc0062f94',false,false),
  ('public.occasion_commit_read_rule(boolean,boolean)','f85d72057735264187b467f21764e2d9',false,false),
  ('public.occasion_context_read_rule(boolean,boolean,boolean)','b54f8cf02bc1580acba23e2497d1cc9f',false,false),
  ('public.occasion_create_rule(boolean,boolean)','faa2f799767b4c9edb52c58944b4a66b',false,false),
  ('public.occasion_directory_read_rule(boolean,boolean)','d4937332739a00292987baae5b876b2b',false,false),
  ('public.occasion_edit_rule(boolean,boolean)','1d4987935db34cc6011f633ef3f6f291',false,false),
  ('public.occasion_editor_read_rule(boolean,boolean,boolean)','1702aa0f9d1003c29f02ef70a017dee6',false,false),
  ('public.occasion_list_read_rule(boolean,boolean)','7ecb040f0c43bb540a15e2ab868ac31e',false,false),
  ('public.occasion_media_upload_rule(boolean,boolean)','ace7a31980f690d9f854ab8c0474ae25',false,false),
  ('public.occasion_staff_navigation_rule(boolean,boolean,boolean,boolean,boolean)','6c7cfeabfb173e0283543f575272d4d8',false,false),
  ('public.occasion_users_write_rule(boolean,boolean,boolean)','2a1ee1bc8a910030a6010ff778df7bc4',false,false),
  ('public.operator_occasion_discovery_rule(boolean,boolean,boolean,boolean,boolean,boolean,boolean)','939699b1b32832f4e2ad0c3af5f22210',false,false),
  ('public.order_delete_rule(boolean,boolean,boolean)','6fdbd70c92f774e10d2be6e0e30eb219',false,false),
  ('public.order_editor_membership_as_actor_internal(uuid,bigint)','aa05414eef3f73d8792cdaaa22023c39',false,false),
  ('public.order_read_rule(boolean,boolean,boolean)','d8acd43d69e2797bbd63063512eb4e69',false,false),
  ('public.order_write_rule(boolean,boolean)','4dd2fa01cd16e5c36983aa7aeb280d3f',false,false),
  ('public.participant_contacts_read_rule(boolean,boolean,boolean)','c371f5c035213b1fd9c8a5f15ba3c6e3',false,false),
  ('public.participant_manage_rule(boolean,boolean)','2ddebfa1df2bdd7becf910d5b619a3c0',false,false),
  ('public.place_move_rule(boolean,boolean,boolean,boolean)','73f870eaea9c56088435b4d80cbf5315',false,false),
  ('public.public_publication_actor_rule(boolean,boolean,boolean)','47ad63e39013d34b5a4105a18f04457d',false,false),
  ('public.readable_membership(boolean,boolean,boolean)','057c3a891e1c41c9b77dc8af67983e20',false,false),
  ('public.reception_enabled(jsonb)','0844ea35e4e7bfad821b8f09f81e8fbb',false,false),
  ('public.reception_use_rule(boolean,boolean,boolean,boolean)','99350a72fb204f5160cb72714b85882c',false,false),
  ('public.reviewed_blueprint_write_rule(boolean,boolean,boolean,boolean)','53eb537fe636ad48274e61bafb683e4a',false,false),
  ('public.save_occasion_client_sync_v1(bigint,uuid,bigint,jsonb)','56bf52d069b80a2ffa254509afdaa5a1',true,true),
  ('public.save_occasion_domain_command_internal_v1(bigint,uuid,bigint,jsonb)','2787b20708effd629dbfa16f72b03517',true,true),
  ('public.save_occasion_legacy_facade_internal_v1(jsonb)','eda19f32835616334b3adc0f4d2cd2f6',true,true),
  ('public.scanner_settings_rule(boolean,boolean,boolean)','2b1717b65933cede78c39b44f5d6230d',false,false),
  ('public.schedule_entry_navigation_rule(boolean)','f0258b7a3cc8e3a024dee1a96d34d407',false,false),
  ('public.schedule_feedback_read_rule(boolean,boolean)','a546bbfc24dce06e231e832a11ddb4b4',false,false),
  ('public.schedule_participants_read_rule(boolean,boolean,boolean)','7f6977ddb21f0e2044e154b4428275d1',false,false),
  ('public.ticket_delivery_mode(jsonb)','c2590b2701840fc3cba0df9e8d0359cd',false,true),
  ('public.ticket_layout_rule(boolean,boolean)','8bc8e0cd6a5a45d10d57f79cec655768',false,false),
  ('public.ticket_layout_uses_product_type(bigint,bigint)','dddc7962230734dd5835601b455d8bb4',false,true),
  ('public.ticket_wallet_enabled(jsonb)','ccbb73fd52b030315763e2be50b8e7a7',false,true),
  ('public.ticket_wallet_fingerprint(bigint)','e5418eafc472dc4076cf366b2e82df82',true,true),
  ('public.ticket_wallet_ready(bigint)','25dc8cba98b32f00f8f0980b207fa197',true,true),
  ('public.unit_abuse_policy_read_rule(boolean,boolean)','42fc89183ec978eccce36173bc6c3a50',false,false),
  ('public.unit_discovery_rule(boolean,boolean,boolean)','d49526989a25babf6f7ca9ba34b3061c',false,false),
  ('public.unit_landing_read_rule(boolean,boolean,boolean,boolean)','14e7808464b1206a6842240b8db567ff',false,false),
  ('public.unit_legal_profile_read_rule(boolean,boolean)','f85d72057735264187b467f21764e2d9',false,false),
  ('public.unit_template_read_rule(boolean,boolean,boolean)','a22a3f456bfac47bcc58b72c2ec5f75f',false,false),
  ('public.unit_users_read_rule(boolean,boolean,boolean)','a7131760aa20a35fa57d63f718037a34',false,false),
  ('public.unit_workspace_navigation_rule(boolean,boolean,boolean,boolean)','5ba3417d0406073b8ce9421770304558',false,false),
  ('public.update_occasion(jsonb)','0425e6f46c20d2c30a2ffd054619b2b0',true,true),
  ('public.update_occasion_182(jsonb)','bdcda71506ac0abb50a466bb18eb1cc7',true,true),
  ('public.update_occasion_203(jsonb)','916b23b47758d87e478b3b7d84a50ee2',true,true),
  ('public.update_occasion_internal_v1(jsonb)','9eed5b5a62da0f900d44e7f2e16a52d8',true,true),
  ('public.validate_ticket_layout(jsonb)','a69c5ebb2b3e7dcf241202182c4dfa4a',false,true),
  ('public.validate_ticket_layout_references(bigint,jsonb)','aad01d93c9f0a7035efa243caa3d5a20',false,true),
  ('public.validate_ticket_wallet_appearance(jsonb)','bdcc55cb2a986056fbae005acee1990c',false,true)
 ) expected(signature,body_md5,definer,needs_path)
 LEFT JOIN pg_proc p ON p.oid=to_regprocedure(expected.signature);
 ready:=ready AND NOT EXISTS(
  SELECT 1 FROM (VALUES('authenticated'),('anon')) actor(role_name)
  WHERE has_table_privilege(actor.role_name,'public.occasions','INSERT,UPDATE,DELETE,TRUNCATE')
   OR has_any_column_privilege(actor.role_name,'public.occasions','INSERT,UPDATE'))
 AND NOT EXISTS(SELECT 1 FROM (VALUES
  ('public.update_occasion_internal_v1(jsonb)'),
  ('public.save_occasion_domain_command_internal_v1(bigint,uuid,bigint,jsonb)'),
  ('public.save_occasion_legacy_facade_internal_v1(jsonb)')
 ) private(signature) WHERE has_function_privilege('authenticated',to_regprocedure(private.signature),'EXECUTE'))
 AND NOT EXISTS(SELECT 1 FROM (VALUES
  ('public.update_occasion(jsonb)'),('public.update_occasion_203(jsonb)'),('public.update_occasion_182(jsonb)'),
  ('public.save_occasion_client_sync_v1(bigint,uuid,bigint,jsonb)')
 ) boundary(signature) WHERE NOT has_function_privilege('authenticated',to_regprocedure(boundary.signature),'EXECUTE')
 OR has_function_privilege('anon',to_regprocedure(boundary.signature),'EXECUTE'));
 RETURN jsonb_build_object('family','ticket_layouts','contractVersion',1,'ready',coalesce(ready,false));
END $$;
REVOKE ALL ON FUNCTION public.get_ticket_layout_write_contract_v1() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_ticket_layout_write_contract_v1() TO authenticated;

-- SOURCE: others/update_occasion.sql
CREATE OR REPLACE FUNCTION public.update_occasion_internal_v1(input_data JSONB)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
SET search_path = public, extensions
 AS $$
 DECLARE
     updated_occ public.occasions;
     occ_id BIGINT;
     now TIMESTAMPTZ := NOW();
     final_unit BIGINT;

     -- Variable for the determined support flag
     is_app_supported BOOLEAN;

     -- Variable to help find the organization to check settings
     v_org_id BIGINT;

     -- Variables for feature handling
     new_blueprint_id BIGINT;
     v_form_id BIGINT;
     v_form_blueprint BIGINT;
     v_form_settings JSONB;
     v_form_link TEXT;
     v_reminder_interval_seconds BIGINT;
     v_email_order record;

     input_features JSONB;
     old_features JSONB;
     old_sync_enabled boolean := false;
     processed_features JSONB;
     feature JSONB;
     form_feature_found BOOLEAN;
 BEGIN
     -- Validate input data. Raise an exception if it's missing or empty.
     IF input_data IS NULL OR input_data = '{}'::jsonb THEN
         RAISE EXCEPTION 'Input data is missing or empty';
     END IF;

     -- 1. Identify the Organization ID
     IF (input_data->>'id') IS NOT NULL THEN
         -- Case A: UPDATE - Get organization from the existing occasion
         SELECT organization INTO v_org_id
         FROM public.occasions
         WHERE id = (input_data->>'id')::BIGINT;
     ELSE
         -- Case B: INSERT - Try to get organization from input
         v_org_id := (input_data->>'organization')::BIGINT;

         -- Case C: INSERT fallback - If org is missing, try to get it via the Unit
         IF v_org_id IS NULL AND (input_data->>'unit') IS NOT NULL THEN
            SELECT organization INTO v_org_id
            FROM public.units
            WHERE id = (input_data->>'unit')::BIGINT;
         END IF;
     END IF;

     -- 2. Fetch the setting from public.organizations.data
     -- Defaults to TRUE if the organization or the key is not found to ensure backward compatibility
     IF v_org_id IS NOT NULL THEN
         SELECT COALESCE((data->>'IS_APP_SUPPORTED')::BOOLEAN, false)
         INTO is_app_supported
         FROM public.organizations
         WHERE id = v_org_id;
     ELSE
         is_app_supported := false;
     END IF;

     -- Ensure is_app_supported is not null (redundant safety check)
     is_app_supported := COALESCE(is_app_supported, false);

     --
     -- Prepare features based on is_app_supported flag
     --
     input_features := COALESCE(input_data->'features', '[]'::jsonb);
     processed_features := '[]'::jsonb;

     IF NOT is_app_supported THEN
         -- If the app is not supported, we must enable the 'form' feature.
         form_feature_found := false;
         -- Loop through existing features to find and enable the form feature
         FOR feature IN SELECT * FROM jsonb_array_elements(input_features)
         LOOP
             IF feature->>'code' = 'form' THEN
                 -- If form feature exists, ensure it is enabled
                 feature := feature || '{"is_enabled": true}';
                 form_feature_found := true;
             END IF;
             processed_features := processed_features || feature;
         END LOOP;

         -- If the form feature was not found in the original array, add it.
         IF NOT form_feature_found THEN
             processed_features := processed_features || '{"code": "form", "is_enabled": true}';
         END IF;
     ELSE
         -- If app is supported, use features as they were provided.
         processed_features := input_features;
     END IF;

     -- Determine if this is an UPDATE or INSERT based on the presence of an 'id'
     occ_id := (input_data->>'id')::BIGINT;

     IF occ_id IS NOT NULL THEN
         PERFORM public.lock_blueprint_scope_internal(ARRAY[occ_id]);
         PERFORM public.check_occasion_writable(occ_id);
         -- This is an UPDATE operation

         -- Check for the existence of the occasion and get its current unit
         SELECT unit, features, is_order_synchronization_enabled INTO final_unit, old_features, old_sync_enabled FROM public.occasions WHERE id = occ_id FOR UPDATE;
         IF NOT FOUND THEN
             RAISE EXCEPTION 'Occasion with ID % not found', occ_id;
         END IF;

         processed_features := public.merge_ticket_layout_features(old_features, processed_features, input_data->'ticket_layout_change');
         IF public.room_rules_feature_enabled_internal(old_features) THEN
           SELECT coalesce(jsonb_agg(CASE
             WHEN item->>'code' = 'services' AND item->>'services_mode' = 'capacity_groups'
                  AND NOT item ? 'room_rules_enabled'
             THEN item || '{"room_rules_enabled":true}' ELSE item END ORDER BY position), '[]')
           INTO processed_features FROM jsonb_array_elements(processed_features) WITH ORDINALITY AS config(item,position);
         END IF;
         PERFORM public.validate_ticket_layout_references(occ_id, f->'layout') FROM jsonb_array_elements(processed_features) f WHERE f->>'code'='ticket' AND f ? 'layout';

         -- Determine the final unit, allowing it to be updated.
         final_unit := COALESCE((input_data->>'unit')::BIGINT, final_unit);

         -- Security check: ensure the current user has editor rights on the target unit.
         IF NOT public.can_edit_occasion(occ_id,final_unit) THEN
             RAISE insufficient_privilege USING MESSAGE = 'unit editor required';
         END IF;

         IF (input_data ? 'organization' AND (input_data->>'organization')::bigint IS DISTINCT FROM v_org_id)
           OR NOT EXISTS(SELECT 1 FROM public.units WHERE id=final_unit AND organization=v_org_id) THEN
           RAISE insufficient_privilege USING MESSAGE='Occasion tenant cannot change'; END IF;

         IF jsonb_path_exists(coalesce(old_features,'[]'), '$[*] ? (@.code == "blueprint" && @.is_enabled == true)')
           AND NOT jsonb_path_exists(processed_features, '$[*] ? (@.code == "blueprint" && @.is_enabled == true)') THEN
           IF EXISTS(SELECT 1 FROM public.forms WHERE occasion=occ_id AND blueprint IS NOT NULL)
             OR EXISTS(SELECT 1 FROM eshop.spots WHERE occasion=occ_id AND blueprint IS NOT NULL AND
               (order_product_ticket IS NOT NULL OR (secret IS NOT NULL AND secret_expiration_time>clock_timestamp()))) THEN
             RAISE EXCEPTION 'ASSIGNMENTS_EXIST'; END IF;
         END IF;

         UPDATE public.occasions
            SET customer_self_service_epoch=customer_self_service_epoch+CASE
                  WHEN (SELECT coalesce(jsonb_agg(f ORDER BY f::text),'[]'::jsonb) FROM jsonb_array_elements(coalesce(old_features,'[]')) f WHERE f->>'code'='customer_self_service')
                    IS DISTINCT FROM
                    (SELECT coalesce(jsonb_agg(f ORDER BY f::text),'[]'::jsonb) FROM jsonb_array_elements(processed_features) f WHERE f->>'code'='customer_self_service')
                  THEN 1 ELSE 0 END,
                updated_at  = now,
                title       = COALESCE(input_data->>'title', title),
                description = COALESCE(input_data->>'description', description),
                link        = public.reserve_public_link_internal('occasion',occ_id,input_data->>'link',false),
                data        = COALESCE(input_data->'data', data),
                is_hidden   = COALESCE((input_data->>'is_hidden')::BOOLEAN, is_hidden),
                is_open     = COALESCE((input_data->>'is_open')::BOOLEAN, is_open),
                is_promoted = COALESCE((input_data->>'is_promoted')::BOOLEAN, is_promoted),
                start_time  = COALESCE((input_data->>'start_time')::TIMESTAMPTZ, start_time),
                end_time    = COALESCE((input_data->>'end_time')::TIMESTAMPTZ, end_time),
                organization = COALESCE((input_data->>'organization')::BIGINT, organization),
                services    = COALESCE(input_data->'services', services),
                unit        = final_unit,
                is_order_synchronization_enabled=COALESCE((input_data->>'is_order_synchronization_enabled')::boolean,is_order_synchronization_enabled),
                features    = processed_features -- Use the processed features
          WHERE id = occ_id
          RETURNING * INTO updated_occ;

         IF public.room_rules_feature_enabled_internal(processed_features)
            IS DISTINCT FROM public.room_rules_feature_enabled_internal(old_features) THEN
           PERFORM 1 FROM public.inventory_pools WHERE occasion=occ_id ORDER BY id FOR UPDATE;
           PERFORM public.assert_room_pool_setup_internal(id)
             FROM public.inventory_pools WHERE occasion=occ_id ORDER BY id;
         END IF;

     ELSE
         -- This is an INSERT operation

         -- For new occasions, the 'unit' field is mandatory.
         final_unit := (input_data->>'unit')::BIGINT;
         IF final_unit IS NULL THEN
             RAISE EXCEPTION 'The "unit" field is required for new occasions';
         END IF;

         -- Security check for the new occasion's unit.
         IF NOT public.can_create_occasion(final_unit) THEN
             RAISE insufficient_privilege USING MESSAGE = 'unit editor required';
         END IF;

         -- We still need to default 'reminder_is_enabled' for the 'form' feature if not specified.
         -- We do this on the already processed_features array.
         input_features := processed_features; -- Use the result from the is_app_supported logic
         processed_features := '[]'::jsonb;
         FOR feature IN SELECT * FROM jsonb_array_elements(input_features)
         LOOP
             -- If the current feature is the 'form' feature
             IF feature->>'code' = 'form' THEN
                 -- And if 'reminder_is_enabled' is NOT specified, default it to true.
                 IF NOT (feature ? 'reminder_is_enabled') THEN
                     feature := feature || '{"reminder_is_enabled": true}';
                 END IF;
             END IF;
             processed_features := processed_features || feature::jsonb;
         END LOOP;

         processed_features := public.merge_ticket_layout_features('[]', processed_features, input_data->'ticket_layout_change', true);

         INSERT INTO public.occasions(
             created_at, updated_at, title, description, link, data,
             is_hidden, is_open, is_promoted, start_time, end_time, organization,
             services, unit, features
         )
         VALUES(
             now, now,
             COALESCE(input_data->>'title', ''),
             COALESCE(input_data->>'description', ''),
             '',
             COALESCE(input_data->'data', '{}'::jsonb),
             COALESCE((input_data->>'is_hidden')::BOOLEAN, false),
             COALESCE((input_data->>'is_open')::BOOLEAN, true),
             COALESCE((input_data->>'is_promoted')::BOOLEAN, false),
             (input_data->>'start_time')::TIMESTAMPTZ,
             (input_data->>'end_time')::TIMESTAMPTZ,
             (input_data->>'organization')::BIGINT,
             COALESCE(input_data->'services', '{}'::jsonb),
             final_unit,
             processed_features
         )
         RETURNING * INTO updated_occ;

         -- Set the occ_id from the newly created record for subsequent logic
         occ_id := updated_occ.id;
         UPDATE public.occasions SET link=public.reserve_public_link_internal('occasion',occ_id,input_data->>'link',true) WHERE id=occ_id RETURNING * INTO updated_occ;
     END IF;

     PERFORM public.validate_ticket_layout_references(occ_id, f->'layout') FROM jsonb_array_elements(processed_features) f WHERE f->>'code'='ticket' AND f ? 'layout';
     --
     -- Post-update/insert feature handling
     --

     -- Check if form feature is enabled and handle related logic.
     -- This will now be triggered if is_app_supported was false (based on organization settings).
     IF jsonb_path_exists(updated_occ.features, '$[*] ? (@.code == "form" && @.is_enabled == true)') THEN
         -- Extract the settings for the 'form' feature from the newly saved data
         SELECT elem INTO v_form_settings
         FROM jsonb_array_elements(updated_occ.features) AS elem
         WHERE elem->>'code' = 'form';

         -- Create a default form if one doesn't exist for the occasion
         IF NOT EXISTS (SELECT 1 FROM public.forms WHERE occasion = occ_id) THEN
             v_form_link := NULLIF(btrim(input_data->>'form_link'), '');
             IF input_data->>'id' IS NULL THEN
               PERFORM public.create_initial_occasion_form_internal_v1(occ_id,v_form_link,'Registration');
             ELSE
               PERFORM public.create_form(occ_id,v_form_link,'Registration');
             END IF;
         END IF;

         -- Check if reminders are enabled within the form feature
         IF (v_form_settings->>'reminder_is_enabled')::boolean IS TRUE THEN
             -- Get the reminder interval, defaulting to 1 day (86400 seconds) if not specified
             v_reminder_interval_seconds := COALESCE(
                 (v_form_settings->>'reminder_interval_seconds')::bigint,
                 86400
             );
             -- Call the function to queue payment reminders for all relevant orders

         END IF;
     END IF;

     -- Revalidate in-flight reminders after every relevant occasion update.
     PERFORM public.queue_payment_reminders(occ_id,coalesce(v_reminder_interval_seconds,86400));
     IF updated_occ.is_order_synchronization_enabled AND (
       NOT coalesce(old_sync_enabled,false) OR (
        NOT jsonb_path_exists(coalesce(old_features,'[]'), '$[*] ? (@.code == "ticket" && @.is_enabled == true)')
        AND jsonb_path_exists(updated_occ.features, '$[*] ? (@.code == "ticket" && @.is_enabled == true)'))) THEN
       FOR v_email_order IN SELECT id FROM eshop.orders WHERE occasion=occ_id AND state='paid' LOOP
         PERFORM public.enqueue_paid_order_tickets(v_email_order.id);
       END LOOP;
     END IF;
     PERFORM public.enqueue_wallet_scope_internal(occ_id);
     -- Check if the blueprint feature is enabled in the final, saved state
     IF jsonb_path_exists(updated_occ.features, '$[*] ? (@.code == "blueprint" && @.is_enabled == true)') THEN
         -- Prepare a plan even when all forms use capacity/waitlisting.
         SELECT id INTO new_blueprint_id FROM eshop.blueprints
          WHERE occasion=occ_id AND (SELECT count(*) FROM eshop.blueprints WHERE occasion=occ_id)=1;
         IF new_blueprint_id IS NULL AND NOT EXISTS(SELECT 1 FROM eshop.blueprints WHERE occasion=occ_id) THEN
             INSERT INTO eshop.blueprints(occasion, organization, created_at, updated_at,layout)
             VALUES (occ_id, COALESCE(updated_occ.organization, 1), now, now,
              '{"schemaVersion":2,"symbolSetVersion":1,"canvas":{"x":0,"y":0,"width":1120,"height":2080,"fill":"#ffffffff"},"styles":{},"seatingDefaults":{},"textPolicy":{"language":"und","direction":"auto"},"nodes":[],"selectionUnits":[],"attachments":[],"sections":[],"presets":[]}'::jsonb)
             RETURNING id INTO new_blueprint_id;
         END IF;

         -- Saved seat selectors use the plan immediately. Ordinary forms keep
         -- their product choices, capacity and waitlist until that selector is enabled.
         PERFORM public.sync_form_blueprint_internal(id) FROM public.forms WHERE occasion=occ_id ORDER BY id;
     END IF;
 END;
 $$;

-- SOURCE: eshop_forms/get_form_by_link.sql
CREATE OR REPLACE FUNCTION public.get_form_bundle_internal(p_form_id bigint,p_allow_closed boolean DEFAULT false)
RETURNS JSON LANGUAGE plpgsql SECURITY INVOKER
SET search_path = public, extensions AS $$
DECLARE
    allData JSON;
    generated_secret UUID := gen_random_uuid();
    form_exists BOOLEAN;
    is_editor_view BOOLEAN := false;
    occ_id BIGINT;
BEGIN
    -- Check if the form exists
    SELECT EXISTS (
        SELECT 1
        FROM public.forms
        WHERE id = p_form_id
    ) INTO form_exists;

    IF NOT form_exists THEN
        RETURN jsonb_build_object(
            'code', 404,
            'message', 'Form does not exist.'
        );
    END IF;

    SELECT occasion INTO occ_id FROM public.forms WHERE id = p_form_id;
    IF public.is_demo_occasion(occ_id) AND NOT public.can_read_demo_occasion(occ_id) THEN
        RETURN jsonb_build_object('code',404,'message','Form does not exist.');
    END IF;
    is_editor_view := public.can_read_orders(occ_id);


    IF NOT p_allow_closed AND NOT is_editor_view AND NOT EXISTS (
        SELECT 1
        FROM public.forms
        WHERE id = p_form_id AND is_open = true
    ) THEN
        -- If the form is closed, retrieve only the 'header_off' message
        SELECT jsonb_build_object(
            'code', 400,
            'data', jsonb_build_object(
                'organizationIdentity', (SELECT CASE WHEN o.organization=u.organization THEN public.get_verified_unit_identity_internal(u.id) END FROM public.occasions o JOIN public.units u ON u.id=o.unit WHERE o.id=f.occasion),
                'header_off', f.header_off,
                'seo', public.get_occasion_seo_data(f.link, 'form'),
                'is_open', f.is_open
            )
        )
        INTO allData
        FROM public.forms f
        WHERE f.id = p_form_id;

        RETURN allData;
    END IF;

    -- If the form is open, retrieve the full form data including dynamic product availability
    SELECT jsonb_build_object(
        'code', 200,
        'data', jsonb_build_object(
            'demo_simulation', public.is_demo_occasion(f.occasion),
            'organizationIdentity', CASE WHEN o.organization=(SELECT organization FROM public.units WHERE id=o.unit) THEN public.get_verified_unit_identity_internal(o.unit) END,
            'payments',public.form_payment_availability_internal(f.id),
            'capacity', public.get_form_capacity_snapshot_internal(f.id),
            'registrationMode',public.get_form_registration_mode_internal(f.id),
            'saleOpeningNotification',public.get_sale_opening_projection_internal(f.id),
            'participant_capacity',f.participant_capacity,'waitlist_enabled',f.waitlist_enabled,
            'show_remaining_capacity',f.show_remaining_capacity,'waitlist_offer_duration_seconds',f.waitlist_offer_duration_seconds,
            'id', f.id,
            'link', f.link,
            'key', f.key,
            'created_at', f.created_at,
            'data', public.get_effective_form_data(f.id),
            'type', f.type,
            'title', f.title,
            'seo', public.get_occasion_seo_data(f.link, 'form'),
            'is_open', f.is_open,
            'header', f.header,
            'header_off', f.header_off,
            'occasion', jsonb_build_object(
                'id', o.id,
                'title', o.title,
                'features', o.features,
                'start_time', o.start_time
            ),
            'blueprint', CASE WHEN jsonb_path_exists(o.features,
                '$[*] ? (@.code == "blueprint" && @.is_enabled == true)') THEN f.blueprint END,
            'deadline_duration_seconds', f.deadline_duration_seconds,
            'account_number', ba.account_number,
            'secret', generated_secret,
            'fields', (
                SELECT jsonb_agg(
                    jsonb_build_object(
                        'id', ff.id,
                        'title', ff.title,
                        'description', ff.description,
                        'data', ff.data,
                        'type', ff.type,
                        'is_required', ff.is_required,
                        'is_hidden', ff.is_hidden,
                        'is_ticket_field', ff.is_ticket_field,
                        'order', ff."order",
                        'product_type_data', (
                            CASE
                                WHEN ff.product_type IS NOT NULL THEN
                                    jsonb_build_object(
                                        'id', pt.id,
                                        'title', pt.title,
                                        'description', pt.description,
                                        'type', pt.type,
                                        'data', pt.data,
                                        'occasion', pt.occasion,
                                        'products', (
                                            SELECT jsonb_agg(
                                                jsonb_build_object(
                                                    'id', p.id,
                                                    'title', p.title,
                                                    'description', p.description,
                                                    'price', p.price,
                                                    'currency_code', p.currency_code,
                                                    'data', p.data,
                                                    'order', p."order",
                                                    'ordered_count', (
                                                        SELECT count(*)
                                                        FROM eshop.order_product_ticket opt
                                                        WHERE opt.product = p.id
                                                    ),
                                                    'maximum', p.maximum,
                                                    'requires_room_sex', CASE WHEN public.room_rules_feature_enabled_internal(o.features)
                                                       THEN public.room_product_requires_answer_internal(p.id) ELSE false END,
                                                    'is_dynamically_available', CASE
                                                        WHEN NOT is_product_dynamically_available(p.id) THEN false
                                                        WHEN NOT public.room_rules_feature_enabled_internal(o.features) THEN true
                                                        ELSE public.room_product_can_fit_internal(p.id) END
                                                ) ORDER BY COALESCE(p."order", 0)
                                            )
                                            FROM eshop.products p
                                            WHERE p.product_type = pt.id
                                              AND NOT p.is_hidden
                                        )
                                    )
                                ELSE NULL
                            END
                        )
                    ) ORDER BY COALESCE(ff."order", 0)
                )
                FROM public.form_fields ff
                LEFT JOIN eshop.product_types pt ON ff.product_type = pt.id
                -- For the structural ticket field, is_hidden disables ticket
                -- issuance, not the application and its nested price choices.
                WHERE ff.form = f.id AND (ff.is_hidden = false OR ff.type = 'ticket')
            )
        )
    )
    INTO allData
    FROM public.forms f
    LEFT JOIN eshop.bank_accounts ba ON f.bank_account = ba.id
    LEFT JOIN public.occasions o ON f.occasion = o.id
    WHERE f.id = p_form_id;

    RETURN allData;
END;
$$;

REVOKE ALL ON FUNCTION public.get_form_bundle_internal(bigint,boolean) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.get_form_by_link(input_data jsonb)
RETURNS json LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE f bigint; policy jsonb; method text;
BEGIN
 f:=public.resolve_form_link_internal(input_data->>'form_link');
 IF f IS NOT NULL THEN
  SELECT CASE WHEN data#>'{payments,cashEnabled}'='true'::jsonb THEN 'cash' ELSE 'bank' END INTO method FROM public.forms WHERE id=f;
  policy:=public.resolve_form_payment_policy_internal(f,method);
  PERFORM public.check_payment_client_capabilities_internal(policy,method,input_data->'client_capabilities');
 END IF;
 RETURN public.get_form_bundle_internal(f,false);
EXCEPTION WHEN raise_exception THEN
 IF left(SQLERRM,1)='{' THEN RETURN SQLERRM::json; END IF; RAISE;
END $$;
CREATE OR REPLACE FUNCTION public.get_form_by_link(form_link text)
RETURNS json LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.get_form_by_link(jsonb_build_object('form_link',form_link));
$$;
REVOKE ALL ON FUNCTION public.get_form_by_link(jsonb),public.get_form_by_link(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_form_by_link(jsonb),public.get_form_by_link(text) TO anon,authenticated,service_role;

-- SOURCE: eshop_forms/update_form.sql
CREATE OR REPLACE FUNCTION public.update_form_internal_v1(input_data JSONB)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    ----------------------------------------------------------------------------
    -- Declarations
    ----------------------------------------------------------------------------
    result JSONB;
    availability_at timestamptz;
    form_metadata jsonb;
    previous_form_metadata jsonb;
    analytics_write_requested boolean;
    availability_new boolean;
    deleted_fields BIGINT[];
    deleted_products BIGINT[];
    deletion_reason TEXT;
    deletion_row RECORD;
    protected_primary_types bigint[];

    form_id          BIGINT;               -- ID of the form being created/updated
    occasion_id      BIGINT;               -- ID of the occasion to which the form belongs
    now_ts           TIMESTAMPTZ := NOW(); -- Current timestamp for record updates

    link_param           TEXT;         -- Unique link for the form, must not conflict within the same org
    occasion_org         BIGINT;       -- Organization stored in the occasions table
    occasion_unit        BIGINT;       -- The 'unit' that must match for bank accounts
    conflict_check       INT;          -- Used for verifying uniqueness constraints
    deadline_val         BIGINT;       -- Field for validating form deadlines
    price_val            NUMERIC;      -- Field for validating product price

    bank_account_val     BIGINT;       -- Bank account from input_data
    bank_account_unit    BIGINT;       -- Unit of the bank account, must match occasion_unit

    v_seconds_before_deadline BIGINT; -- For calling the reminder queue function

    ----------------------------------------------------------------------------
    -- Since product_type data is now inside form_fields, we no longer read from
    -- a top-level product_types array. Instead, we will parse product_type objects
    -- directly from each form_field (if present).
    ----------------------------------------------------------------------------

    product_type_data    JSONB;        -- The JSONB data for product_type within a form_field
    product_type_id      BIGINT;       -- ID (new or existing) of the product_type
    product_type_occ     BIGINT;       -- For checking product_type's occasion

    products_data        JSONB;        -- JSONB array of products inside a product_type
    product_array_data   JSONB;        -- Rebuilt array of products
    product_data         JSONB;        -- Each product object from the products array
    product_id           BIGINT;       -- ID for a product (new or existing)
    product_occ          BIGINT;       -- Occasion check for an existing product

    ----------------------------------------------------------------------------
    -- form_fields data
    ----------------------------------------------------------------------------
    form_fields_data     JSONB := '[]'::JSONB; -- Final array of form_fields for the response
    field_data           JSONB;                -- Each form_field from input
    field_id             BIGINT;               -- ID for a form_field (new or existing)
    field_product_type   BIGINT;               -- Will store the final product_type.id for the form_field
    field_occ            BIGINT;               -- Verify product_type's occasion if referenced
BEGIN
    BEGIN
        /* All logic is inside this sub-block so we can catch exceptions similarly
           to how it's done in create_ticket_order, with a single EXCEPTION WHEN OTHERS THEN.
           We raise exceptions in JSON form, and if it's JSON, we return it as-is; otherwise,
           we build a default JSON error response. */

        ----------------------------------------------------------------------------
        -- Begin main logic


        ----------------------------------------------------------------------------

        -- Validate that input_data and essential fields exist
        IF input_data IS NULL THEN
            RAISE EXCEPTION '%',
                JSONB_BUILD_OBJECT('code', 4001, 'message', 'Input data is missing')::TEXT;
        END IF;

        IF input_data->>'occasion' IS NULL THEN
            RAISE EXCEPTION '%',
                JSONB_BUILD_OBJECT('code', 4002, 'message', 'Missing occasion ID in input data')::TEXT;
        END IF;

        occasion_id := (input_data->>'occasion')::BIGINT;
        IF occasion_id IS NULL THEN
            RAISE EXCEPTION '%',
                JSONB_BUILD_OBJECT('code', 4002, 'message', 'Invalid or missing occasion ID')::TEXT;
        END IF;

        -- Retrieve the occasion's organization and unit
        SELECT o.organization, o.unit
          INTO occasion_org, occasion_unit
          FROM public.occasions o
         WHERE o.id = occasion_id
         LIMIT 1;

        IF occasion_org IS NULL OR occasion_unit IS NULL THEN
            RAISE EXCEPTION '%',
                JSONB_BUILD_OBJECT('code', 4017, 'message', 'Occasion not found or missing required fields')::TEXT;
        END IF;

        IF NOT public.is_service_role() AND NOT public.can_author_forms(occasion_id) THEN RAISE insufficient_privilege USING MESSAGE='form editor required'; END IF;
        PERFORM public.notification_center_initialized_internal(occasion_org);
        PERFORM public.lock_blueprint_scope_internal(ARRAY[occasion_id]);
        availability_at:=clock_timestamp();
        form_id := NULLIF(input_data->>'id','')::bigint;
        availability_new:=form_id IS NULL;
        IF form_id IS NOT NULL THEN
          IF NOT EXISTS(SELECT 1 FROM public.forms WHERE id=form_id AND occasion=occasion_id) THEN RAISE invalid_parameter_value USING MESSAGE='Form does not match occasion'; END IF;
          PERFORM 1 FROM public.forms WHERE id=form_id AND occasion=occasion_id FOR UPDATE;
          PERFORM public.notification_center_form_availability_internal(form_id,availability_at);
        END IF;
        IF form_id IS NULL THEN
          INSERT INTO public.forms(created_at,occasion) VALUES(now_ts,occasion_id) RETURNING id INTO form_id;
          link_param := public.reserve_public_link_internal('form',form_id,input_data->>'link',true);
        ELSE
          IF NOT EXISTS (SELECT 1 FROM public.forms WHERE id=form_id AND occasion=occasion_id) THEN
            RAISE invalid_parameter_value USING MESSAGE='Form does not match occasion'; END IF;
          link_param := public.reserve_public_link_internal('form',form_id,input_data->>'link',false);
        END IF;

        IF input_data ? 'settings' AND input_data ? 'data' THEN
          RAISE invalid_parameter_value USING MESSAGE='choose settings patch or released metadata, not both'; END IF;
        SELECT data INTO form_metadata FROM public.forms WHERE id=form_id;
        previous_form_metadata:=form_metadata;
        -- Preserve explicit reset intent before legacy presale ingress turns a
        -- settings patch into a full metadata candidate with removed keys.
        analytics_write_requested:=CASE WHEN input_data ? 'settings' THEN
          coalesce((input_data->'settings') ? 'analytics',false) ELSE
          public.normalize_form_metadata_internal(input_data->'data') ? 'analytics' END;
        PERFORM public.guard_form_payment_write_internal(form_metadata,form_metadata,input_data);
        input_data:=public.guard_form_presale_write_internal(form_metadata,input_data);
        IF input_data ? 'settings' THEN
          form_metadata:=public.apply_form_settings_internal(form_metadata,input_data->'settings');
        ELSIF input_data ? 'data' THEN
          -- Released full-metadata boundary, same settings owner/validation.
          form_metadata:=public.normalize_form_metadata_internal(input_data->'data')
            ||CASE WHEN NOT public.normalize_form_metadata_internal(input_data->'data') ? 'sale_opening_notifications'
              AND public.normalize_form_metadata_internal(form_metadata) ? 'sale_opening_notifications'
              THEN jsonb_build_object('sale_opening_notifications',public.normalize_form_metadata_internal(form_metadata)->'sale_opening_notifications') ELSE '{}'::jsonb END;
          -- Released clients predate embed_inherit_style. Omission in their full
          -- metadata is not a request to reset a newer setting. An explicit null
          -- or boolean still goes through the one settings validator below.
          IF jsonb_typeof(coalesce(nullif(form_metadata->'design','null'::jsonb),'{}'::jsonb))='object'
            AND NOT coalesce(form_metadata->'design','{}'::jsonb) ? 'embed_inherit_style'
            AND public.normalize_form_metadata_internal(previous_form_metadata)#>'{design,embed_inherit_style}' IS NOT NULL THEN
            form_metadata:=jsonb_set(form_metadata,'{design}',
              coalesce(nullif(form_metadata->'design','null'::jsonb),'{}'::jsonb) ||
              jsonb_build_object('embed_inherit_style',public.normalize_form_metadata_internal(previous_form_metadata)#>'{design,embed_inherit_style}'));
          END IF;
          IF NOT analytics_write_requested AND NOT form_metadata ? 'analytics'
            AND public.normalize_form_metadata_internal(previous_form_metadata) ? 'analytics' THEN
            form_metadata:=form_metadata||jsonb_build_object('analytics',public.normalize_form_metadata_internal(previous_form_metadata)->'analytics');
          END IF;
          IF jsonb_typeof(form_metadata->'analytics')='object' THEN
            form_metadata:=jsonb_set(form_metadata,'{analytics}',
              coalesce(nullif(public.normalize_form_metadata_internal(previous_form_metadata)->'analytics','null'::jsonb),'{}'::jsonb) || (form_metadata->'analytics'));
          END IF;
          -- Full metadata from released clients owns only its bank/Stripe part.
          form_metadata:=jsonb_set(form_metadata,'{payments}',public.merge_form_payments_internal(
            previous_form_metadata->'payments',public.normalize_form_metadata_internal(input_data->'data')->'payments'));
          form_metadata:=public.apply_form_settings_internal(form_metadata,
            public.form_settings_from_metadata_internal(form_metadata));
        END IF;

        form_metadata:=public.guard_form_payment_write_internal(previous_form_metadata,form_metadata,input_data);
        IF form_metadata#>>'{payment_deadline,mode}' IN ('inherit','none') AND
          (coalesce(input_data->'settings',input_data->'data','{}'::jsonb) ? 'payment_deadline'
            OR form_metadata#>'{payments,cashEnabled}'='true'::jsonb) THEN
          input_data:=input_data||'{"deadline_duration_seconds":null}'::jsonb;
        END IF;

        -- Form writers can change only the boolean intent, never Unit destination code.
        -- Bind permission to the stored form/occasion after normalization.
        IF form_metadata->'analytics' IS DISTINCT FROM public.normalize_form_metadata_internal(previous_form_metadata)->'analytics'
          AND NOT public.can_manage_form_measurement(occasion_id) THEN
          RAISE insufficient_privilege USING MESSAGE='form author required to change measurement intent'; END IF;

        -- Explicit removals are part of this save transaction, never inferred from
        -- omitted fields in partial/older-client payloads. Exceptions roll back the save.
        SELECT coalesce(array_agg(DISTINCT pt.id),'{}'::bigint[]) INTO protected_primary_types
        FROM public.form_fields ff JOIN eshop.product_types pt ON pt.id=ff.product_type
        WHERE ff.form=form_id AND pt.type='spot';
        SELECT COALESCE(array_agg(value::bigint), '{}'::bigint[]) INTO deleted_fields
        FROM jsonb_array_elements_text(COALESCE(input_data->'deleted_field_ids', '[]'::jsonb));
        SELECT COALESCE(array_agg(value::bigint), '{}'::bigint[]) INTO deleted_products
        FROM jsonb_array_elements_text(COALESCE(input_data->'deleted_product_ids', '[]'::jsonb));

        IF EXISTS (SELECT 1 FROM unnest(deleted_fields) AS removed(id) WHERE NOT EXISTS (
            SELECT 1 FROM public.form_fields ff WHERE ff.id = removed.id AND ff.form = form_id))
          OR EXISTS (SELECT 1 FROM unnest(deleted_products) AS removed(id) WHERE NOT EXISTS (
            SELECT 1 FROM eshop.products p JOIN public.form_fields ff ON ff.product_type = p.product_type
            WHERE p.id = removed.id AND ff.form = form_id)) THEN
            RAISE EXCEPTION 'FORM_DELETE_changed';
        END IF;

        -- Removing the ticket container also removes its nested fields.
        IF EXISTS (SELECT 1 FROM public.form_fields ff WHERE ff.id = ANY(deleted_fields) AND ff.type = 'ticket') THEN
            SELECT deleted_fields || COALESCE(array_agg(ff.id), '{}'::bigint[]) INTO deleted_fields
            FROM public.form_fields ff WHERE ff.form = form_id AND ff.is_ticket_field;
        END IF;

        -- Serialize product-type references and product FK insertions before checking
        -- usage, including ON DELETE CASCADE inventory links.
        PERFORM 1 FROM eshop.product_types pt WHERE pt.id IN (
            SELECT ff.product_type FROM public.form_fields ff WHERE ff.id = ANY(deleted_fields)
            UNION SELECT p.product_type FROM eshop.products p WHERE p.id = ANY(deleted_products)
        ) ORDER BY pt.id FOR UPDATE;
        SELECT deleted_products || COALESCE(array_agg(p.id), '{}'::bigint[]) INTO deleted_products
        FROM eshop.products p JOIN public.form_fields ff ON ff.product_type = p.product_type
        WHERE ff.id = ANY(deleted_fields);
        PERFORM 1 FROM eshop.products p WHERE p.id = ANY(deleted_products) ORDER BY p.id FOR UPDATE;

        FOR deletion_row IN SELECT ff.* FROM public.form_fields ff WHERE ff.id = ANY(deleted_fields)
        LOOP
            SELECT CASE WHEN EXISTS (
          SELECT 1 FROM (
            SELECT current_order.id, current_order.form, current_order.data FROM eshop.orders current_order WHERE current_order.form = ff.form
          ) o
          WHERE o.form = ff.form AND (
            EXISTS (SELECT 1 FROM jsonb_array_elements(CASE WHEN jsonb_typeof(o.data->'fields') = 'array' THEN o.data->'fields' ELSE '[]'::jsonb END) answer
              WHERE answer ? ff.id::text AND answer->(ff.id::text) NOT IN ('null'::jsonb, '""'::jsonb, '[]'::jsonb, '{}'::jsonb))
            OR (ff.type = 'ticket' AND jsonb_path_exists(o.data, '$.tickets[*]'))
            OR (ff.type = 'note' AND ff.is_ticket_field AND jsonb_path_exists(o.data, '$.tickets[*] ? (@.note != null && @.note != "")'))
            OR (ff.type = 'ticket' AND EXISTS (SELECT 1 FROM eshop.order_product_ticket opt WHERE opt."order" = o.id AND opt.ticket IS NOT NULL))
            OR (ff.type = 'note' AND ff.is_ticket_field AND EXISTS (
              SELECT 1 FROM eshop.order_product_ticket opt JOIN eshop.tickets t ON t.id = opt.ticket
              WHERE opt."order" = o.id AND NULLIF(t.note, '') IS NOT NULL))
          )) OR EXISTS(SELECT 1 FROM eshop.tickets person CROSS JOIN LATERAL jsonb_array_elements(
            CASE WHEN jsonb_typeof(person.data->'fields')='array' THEN person.data->'fields' ELSE '[]' END) answer
            WHERE EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.orders q ON q.id=x."order" WHERE x.ticket=person.id AND q.form=ff.form) AND answer ? ff.id::text AND answer->(ff.id::text) NOT IN ('null'::jsonb,'""'::jsonb,'[]'::jsonb,'{}'::jsonb))
           OR (ff.type='ticket' AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.orders q ON q.id=x."order" WHERE x.ticket IS NOT NULL AND q.form=ff.form)) THEN 'responses'
        ELSE (
          SELECT reason FROM public.form_fields member
          JOIN eshop.products p ON p.product_type = member.product_type
          CROSS JOIN LATERAL (SELECT CASE
          WHEN EXISTS (SELECT 1 FROM eshop.order_product_ticket opt WHERE opt.product = p.id)
            OR EXISTS (SELECT 1 FROM eshop.orders o WHERE o.occasion = p.occasion
              AND jsonb_path_exists(o.data, '$.tickets[*].products[*] ? (@.id == $id)', jsonb_build_object('id', p.id))) THEN 'orders'
          WHEN EXISTS (SELECT 1 FROM eshop.spots s WHERE s.product = p.id) THEN 'blueprint'
          WHEN EXISTS (SELECT 1 FROM eshop.product_inventory_contexts pic WHERE pic.product = p.id) THEN 'inventory'
          WHEN (SELECT count(*) FROM public.form_fields ref WHERE ref.product_type = p.product_type) > 1 THEN 'shared'
        END AS reason) usage
          WHERE (member.id = ff.id OR (ff.type = 'ticket' AND member.form = ff.form AND member.is_ticket_field))
            AND reason IS NOT NULL
          ORDER BY p.id LIMIT 1
        ) END INTO deletion_reason
            FROM public.form_fields ff WHERE ff.id = deletion_row.id;
            IF deletion_reason IS NOT NULL THEN
                RAISE EXCEPTION 'FORM_DELETE_%', deletion_reason;
            END IF;
        END LOOP;
        FOR deletion_row IN SELECT p.* FROM eshop.products p WHERE p.id = ANY(deleted_products)
        LOOP
            SELECT CASE
          WHEN EXISTS (SELECT 1 FROM eshop.order_product_ticket opt WHERE opt.product = p.id)
            OR EXISTS (SELECT 1 FROM eshop.orders o WHERE o.occasion = p.occasion
              AND jsonb_path_exists(o.data, '$.tickets[*].products[*] ? (@.id == $id)', jsonb_build_object('id', p.id))) THEN 'orders'
          WHEN EXISTS (SELECT 1 FROM eshop.spots s WHERE s.product = p.id) THEN 'blueprint'
          WHEN EXISTS (SELECT 1 FROM eshop.product_inventory_contexts pic WHERE pic.product = p.id) THEN 'inventory'
          WHEN (SELECT count(*) FROM public.form_fields ref WHERE ref.product_type = p.product_type) > 1 THEN 'shared'
        END INTO deletion_reason
            FROM eshop.products p WHERE p.id = deletion_row.id;
            IF deletion_reason IS NOT NULL THEN
                RAISE EXCEPTION 'FORM_DELETE_%', deletion_reason;
            END IF;
        END LOOP;
        IF EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(input_data->'form_fields', '[]'::jsonb)) f
            WHERE (f->>'id')::bigint = ANY(deleted_fields))
          OR EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(input_data->'form_fields', '[]'::jsonb)) f,
            jsonb_array_elements(COALESCE(NULLIF(f->'product_type'->'products', 'null'::jsonb), '[]'::jsonb)) p
            WHERE (p->>'id')::bigint = ANY(deleted_products)) THEN
            RAISE EXCEPTION 'FORM_DELETE_changed';
        END IF;
        DELETE FROM public.form_fields ff WHERE ff.id = ANY(deleted_fields);
        DELETE FROM eshop.planned_changes WHERE subject_id=ANY(deleted_products) AND change_type IN('products.price','products.is_hidden') AND NOT applied;
        DELETE FROM eshop.products p WHERE p.id = ANY(deleted_products);
        DELETE FROM public.client_aggregate_versions WHERE aggregate_type='product' AND scope_type='occasion'
          AND scope_id=occasion_id AND aggregate_id=ANY(ARRAY(SELECT id::text FROM unnest(deleted_products) id));

        ----------------------------------------------------------------------------
        -- Process form_fields array from input_data if present
        -- Each form_field may contain a product_type object. If so, we insert/update
        -- the product_type and its products, then set the resulting product_type.id
        -- in the form_field.
        ----------------------------------------------------------------------------
        IF (input_data->'form_fields') IS NOT NULL THEN
            form_fields_data := '[]'::JSONB;

            FOR field_data IN SELECT * FROM JSONB_ARRAY_ELEMENTS(input_data->'form_fields')
            LOOP
                IF field_data->>'type' IN ('select_one','select_many') THEN
                    IF jsonb_typeof(field_data#>'{data,options}') IS DISTINCT FROM 'array' THEN
                        RAISE EXCEPTION '%', jsonb_build_object('code', 422,
                            'message', 'FORM_SELECTION_OPTIONS_REQUIRED', 'fieldId', field_data->'id')::text;
                    END IF;
                    IF jsonb_array_length(field_data#>'{data,options}') = 0
                       OR EXISTS (SELECT 1 FROM jsonb_array_elements(field_data#>'{data,options}') option
                           WHERE jsonb_typeof(option->'value') IS DISTINCT FROM 'string'
                              OR btrim(option->>'value') = '') THEN
                        RAISE EXCEPTION '%', jsonb_build_object('code', 422,
                            'message', 'FORM_SELECTION_OPTIONS_REQUIRED', 'fieldId', field_data->'id')::text;
                    END IF;
                END IF;
                field_id := NULLIF(field_data->>'id', '')::BIGINT;
                IF field_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.form_fields WHERE id=field_id AND form=form_id) THEN
                  RAISE invalid_parameter_value USING MESSAGE='Foreign form field'; END IF;

                ----------------------------------------------------------------------------
                -- product_type logic now lives here, inside each form_field
                ----------------------------------------------------------------------------
                product_type_data := field_data->'product_type';  -- This is JSONB (could be null)
                IF field_data->>'type' = 'ticket' AND field_data#>>'{data,max_tickets}' IS NOT NULL THEN
                    IF (field_data#>>'{data,max_tickets}')::numeric < 1 OR
                       (field_data#>>'{data,max_tickets}')::numeric > public.ticket_order_limit() OR
                       trunc((field_data#>>'{data,max_tickets}')::numeric) <> (field_data#>>'{data,max_tickets}')::numeric THEN
                        RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 400,
                            'message', 'Invalid maximum tickets per order',
                            'limit', public.ticket_order_limit())::TEXT;
                    END IF;
                END IF;
                field_product_type := NULL;                        -- We'll store numeric ID here if we have a product_type

                IF field_data ? 'product_type_id' THEN
                    field_product_type := (field_data->>'product_type_id')::bigint;
                    IF field_product_type IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.product_types
                      WHERE id=field_product_type AND occasion=occasion_id) THEN
                      RAISE invalid_parameter_value USING MESSAGE='Foreign product type'; END IF;
                ELSIF product_type_data IS NOT NULL AND product_type_data::TEXT <> 'null' THEN
                    -- Attempt to parse the product_type.id if it exists
                    product_type_id := NULLIF(product_type_data->>'id', '')::BIGINT;

                    IF product_type_id IS NULL THEN
                        ----------------------------------------------------------------------------
                        -- New product_type
                        ----------------------------------------------------------------------------
                        INSERT INTO eshop.product_types (
                            created_at,
                            updated_at,
                            occasion,
                            title,
                            description,
                            type,
                            data
                        )
                        VALUES (
                            now_ts,
                            now_ts,
                            occasion_id,
                            product_type_data->>'title',
                            product_type_data->>'description',
                            product_type_data->>'type',
                            product_type_data->'data'
                        )
                        RETURNING id INTO product_type_id;

                        product_type_data := jsonb_set(
                            product_type_data,
                            '{id}',
                            TO_JSONB(product_type_id)
                        );
                    ELSE
                        ----------------------------------------------------------------------------
                        -- Existing product_type: check existence and occasion
                        ----------------------------------------------------------------------------
                        SELECT pt.occasion
                          INTO product_type_occ
                          FROM eshop.product_types pt
                         WHERE pt.id = product_type_id
                         LIMIT 1;

                        IF NOT FOUND THEN
                            RAISE EXCEPTION '%',
                                JSONB_BUILD_OBJECT(
                                    'code', 4006,
                                    'message', 'Product type not found',
                                    'details', product_type_data
                                )::TEXT;
                        END IF;

                        IF product_type_occ <> occasion_id THEN
                            RAISE EXCEPTION '%',
                                JSONB_BUILD_OBJECT(
                                    'code', 4007,
                                    'message', 'product_type occasion does not match form occasion',
                                    'product_type_occasion', product_type_occ,
                                    'form_occasion', occasion_id,
                                    'details', product_type_data
                                )::TEXT;
                        END IF;

                        PERFORM 1 FROM public.occasions WHERE id=occasion_id FOR UPDATE;
                        UPDATE eshop.product_types
                           SET
                               updated_at = now_ts,
                               title = product_type_data->>'title',
                               description = product_type_data->>'description',
                               type = product_type_data->>'type',
                               data = product_type_data->'data'
                         WHERE id = product_type_id;
                    END IF;

                    ----------------------------------------------------------------------------
                    -- Process products within this product_type, if any
                    ----------------------------------------------------------------------------
                    PERFORM public.advance_ticketing_authoring_version_internal_v1('product_type',occasion_id,product_type_id);
                    products_data := product_type_data->'products';
                    IF products_data IS NOT NULL AND products_data::TEXT <> 'null' THEN
                        product_array_data := '[]'::JSONB;

                        FOR product_data IN SELECT * FROM JSONB_ARRAY_ELEMENTS(products_data)
                        LOOP
                            product_id := NULLIF(product_data->>'id', '')::BIGINT;

                            -- Validate product price must be > 0
                            price_val := COALESCE(NULLIF(product_data->>'price',''), '0')::NUMERIC;
                            IF price_val < 0 THEN
                                RAISE EXCEPTION '%',
                                    JSONB_BUILD_OBJECT(
                                        'code', 4015,
                                        'message', 'Product price must be greater or equal to zero',
                                        'details', product_data
                                    )::TEXT;
                            END IF;

                            IF product_id IS NULL THEN
                                ----------------------------------------------------------------------------
                                -- New product
                                ----------------------------------------------------------------------------
                                PERFORM public.validate_product_price(price_val,product_data->'data',left(product_data->>'currency_code',3));
                                INSERT INTO eshop.products (
                                    created_at,
                                    updated_at,
                                    product_type,
                                    occasion,
                                    title,
                                    description,
                                    price,
                                    currency_code,
                                    data,
                                    is_hidden,
                                    "order",
                                    maximum
                                )
                                VALUES (
                                    now_ts,
                                    now_ts,
                                    product_type_id,
                                    occasion_id,
                                    product_data->>'title',
                                    product_data->>'description',
                                    price_val,
                                    left(product_data->>'currency_code', 3),
                                    product_data->'data',
                                    COALESCE((product_data->>'is_hidden')::BOOLEAN, false),
                                    NULLIF(product_data->>'order','')::BIGINT,
                                    NULLIF(product_data->>'maximum','')::BIGINT
                                )
                                RETURNING id INTO product_id;

                                product_data := jsonb_set(product_data, '{id}', TO_JSONB(product_id));
                            ELSE
                                ----------------------------------------------------------------------------
                                -- Existing product: must match the same occasion and product_type
                                ----------------------------------------------------------------------------
                                SELECT p.occasion
                                  INTO product_occ
                                  FROM eshop.products p
                                 WHERE p.id = product_id
                                   AND p.product_type = product_type_id
                                 LIMIT 1;

                                IF NOT FOUND THEN
                                    RAISE EXCEPTION '%',
                                        JSONB_BUILD_OBJECT(
                                            'code', 4008,
                                            'message', 'Product not found or does not match product_type',
                                            'details', product_data
                                        )::TEXT;
                                END IF;

                                IF product_occ <> occasion_id THEN
                                    RAISE EXCEPTION '%',
                                        JSONB_BUILD_OBJECT(
                                            'code', 4009,
                                            'message', 'Product occasion does not match form occasion',
                                            'product_occasion', product_occ,
                                            'form_occasion', occasion_id,
                                            'details', product_data
                                        )::TEXT;
                                END IF;

                                PERFORM public.validate_product_price_update(product_id,price_val,product_data->'data',left(product_data->>'currency_code',3));
                                UPDATE eshop.products
                                   SET
                                       updated_at = now_ts,
                                       title = product_data->>'title',
                                       description = product_data->>'description',
                                       price = price_val,
                                       currency_code = left(product_data->>'currency_code', 3),
                                       data = product_data->'data',
                                       is_hidden = COALESCE((product_data->>'is_hidden')::BOOLEAN, false),
                                       "order" = NULLIF(product_data->>'order','')::BIGINT,
                                       maximum = NULLIF(product_data->>'maximum','')::BIGINT
                                 WHERE id = product_id
                                   AND product_type = product_type_id;
                            END IF;

                            PERFORM public.advance_ticketing_authoring_version_internal_v1('product',occasion_id,product_id);
                            product_array_data := product_array_data || product_data;
                        END LOOP;

                        product_type_data := jsonb_set(
                            product_type_data,
                            '{products}',
                            product_array_data
                        );
                    END IF;

                    ----------------------------------------------------------------------------
                    -- Store product_type_id in field_product_type for the form_fields table
                    ----------------------------------------------------------------------------
                    field_product_type := product_type_id;

                    ----------------------------------------------------------------------------
                    -- Merge updated product_type_data back into the field_data
                    ----------------------------------------------------------------------------
                    field_data := jsonb_set(field_data, '{product_type}', product_type_data);
                END IF;

                ----------------------------------------------------------------------------
                -- Insert or update the form_field itself
                ----------------------------------------------------------------------------
                IF field_id IS NOT NULL THEN
                    -- Update existing form_field
                    UPDATE public.form_fields
                       SET
                           title = field_data->>'title',
                           description = field_data->>'description',
                           data = CASE WHEN field_data ? 'data' THEN field_data->'data' ELSE data END,
                           type = field_data->>'type',
                           is_required = COALESCE((field_data->>'is_required')::BOOLEAN, false),
                           is_hidden = COALESCE((field_data->>'is_hidden')::BOOLEAN, false),
                           "order" = NULLIF(field_data->>'order','')::BIGINT,
                           product_type = CASE WHEN field_data ? 'product_type' OR field_data ? 'product_type_id' THEN field_product_type ELSE product_type END,
                           is_ticket_field = COALESCE((field_data->>'is_ticket_field')::BOOLEAN, false),
                           form = form_id
                     WHERE id = field_id
                       AND form = form_id;

                    IF NOT FOUND THEN
                        RAISE EXCEPTION '%',
                            JSONB_BUILD_OBJECT(
                                'code', 4012,
                                'message', 'No matching form_field found to update (or does not belong to this form)',
                                'details', field_data
                            )::TEXT;
                    END IF;
                ELSE
                    -- Insert new form_field
                    INSERT INTO public.form_fields (
                        created_at,
                        title,
                        description,
                        data,
                        type,
                        is_required,
                        form,
                        is_hidden,
                        "order",
                        product_type,
                        is_ticket_field
                    )
                    VALUES (
                        now_ts,
                        field_data->>'title',
                        field_data->>'description',
                        field_data->'data',
                        field_data->>'type',
                        COALESCE((field_data->>'is_required')::BOOLEAN, false),
                        form_id,
                        COALESCE((field_data->>'is_hidden')::BOOLEAN, false),
                        NULLIF(field_data->>'order','')::BIGINT,
                        field_product_type,
                        COALESCE((field_data->>'is_ticket_field')::BOOLEAN, false)
                    )
                    RETURNING id INTO field_id;

                    field_data := jsonb_set(field_data, '{id}', TO_JSONB(field_id));
                END IF;

                form_fields_data := form_fields_data || field_data;
            END LOOP;
        END IF;

        ----------------------------------------------------------------------------
        -- Validate that deadline_duration_seconds is zero, positive, or null
        ----------------------------------------------------------------------------
        deadline_val := NULLIF(input_data->>'deadline_duration_seconds','')::BIGINT;
        IF deadline_val IS NOT NULL AND deadline_val < 0 THEN
            RAISE EXCEPTION '%',
                JSONB_BUILD_OBJECT(
                    'code', 4016,
                    'message', 'deadline_duration_seconds must be zero or higher or null'
                )::TEXT;
        END IF;

        ----------------------------------------------------------------------------
        -- Validate bank_account belongs to the same unit as the occasion, if provided
        ----------------------------------------------------------------------------
        bank_account_val := NULLIF(input_data->>'bank_account','')::BIGINT;
        IF bank_account_val IS NOT NULL THEN
            SELECT ba.unit
              INTO bank_account_unit
              FROM eshop.unit_bank_accounts ba
             WHERE ba.bank_account = bank_account_val
               AND ba.unit = occasion_unit
             LIMIT 1;

            IF NOT FOUND THEN
                RAISE EXCEPTION '%',
                    JSONB_BUILD_OBJECT(
                        'code', 4020,
                        'message', 'Bank account not found',
                        'bank_account', bank_account_val
                    )::TEXT;
            END IF;

            IF bank_account_unit <> occasion_unit THEN
                RAISE EXCEPTION '%',
                    JSONB_BUILD_OBJECT(
                        'code', 4021,
                        'message', 'Bank account does not belong to the same unit as the occasion',
                        'bank_account_unit', bank_account_unit,
                        'occasion_unit', occasion_unit
                    )::TEXT;
            END IF;
        END IF;

        ----------------------------------------------------------------------------
        -- Update the main form record with all validated fields
        ----------------------------------------------------------------------------
        IF input_data->>'blueprint' IS NOT NULL AND NOT EXISTS(
          SELECT 1 FROM eshop.blueprints WHERE id=(input_data->>'blueprint')::bigint AND occasion=occasion_id) THEN
          RAISE EXCEPTION '%',jsonb_build_object('code',403,'message','Foreign blueprint')::text; END IF;
        PERFORM public.check_form_capacity_settings_internal(form_id,input_data);
        UPDATE public.forms
           SET
               participant_capacity = CASE WHEN input_data ? 'participant_capacity' THEN (input_data->>'participant_capacity')::integer ELSE participant_capacity END,
               waitlist_enabled = CASE WHEN input_data ? 'waitlist_enabled' THEN (input_data->>'waitlist_enabled')::boolean ELSE waitlist_enabled END,
               show_remaining_capacity = CASE WHEN input_data ? 'show_remaining_capacity' THEN (input_data->>'show_remaining_capacity')::boolean ELSE show_remaining_capacity END,
               waitlist_offer_duration_seconds = CASE WHEN input_data ? 'waitlist_offer_duration_seconds' THEN (input_data->>'waitlist_offer_duration_seconds')::integer ELSE waitlist_offer_duration_seconds END,
               capacity_revision = capacity_revision+1,
               title = CASE WHEN input_data ? 'title' THEN input_data->>'title' ELSE title END,
               -- Opening the real form ends its initial preparation phase.
               -- Later closing it is a pause, irrespective of test orders.
               data = CASE WHEN coalesce((input_data->>'is_open')::boolean,is_open) THEN
                 jsonb_set(coalesce(form_metadata,'{}'::jsonb),'{schedule}',
                  coalesce((form_metadata)->'schedule','{}'::jsonb)
                   ||'{"sale_preparation":false}'::jsonb)
                 ELSE form_metadata END,
               header = CASE WHEN input_data ? 'header' THEN input_data->>'header' ELSE header END,
               header_off = CASE WHEN input_data ? 'header_off' THEN input_data->>'header_off' ELSE header_off END,
               link = link_param,
               blueprint = CASE WHEN input_data ? 'blueprint' THEN NULLIF(input_data->>'blueprint','')::BIGINT ELSE blueprint END,
               bank_account = CASE WHEN input_data ? 'bank_account' THEN bank_account_val ELSE bank_account END,
               deadline_duration_seconds = CASE WHEN input_data ? 'deadline_duration_seconds' THEN deadline_val ELSE deadline_duration_seconds END,
               is_open = CASE WHEN input_data ? 'is_open' THEN (input_data->>'is_open')::boolean ELSE is_open END
         WHERE id = form_id;

        IF input_data ? 'form_fields' OR cardinality(deleted_fields)>0 OR cardinality(deleted_products)>0 THEN
          PERFORM public.assert_form_primary_products_internal(form_id,protected_primary_types);
        END IF;
        PERFORM public.validate_form_payment_configuration_internal(form_id);
        PERFORM 1 FROM public.inventory_pools pool
        WHERE public.room_rules_feature_enabled_internal(
                (SELECT features FROM public.occasions WHERE id = occasion_id))
          AND pool.id IN (
            SELECT c.inventory_pool FROM public.form_fields f
            JOIN eshop.products p ON p.product_type = f.product_type
            JOIN eshop.product_inventory_contexts pic ON pic.product = p.id
            JOIN public.inventory_contexts c ON c.id = pic.inventory_context
            WHERE f.form = form_id
          )
        ORDER BY pool.id FOR UPDATE;
        PERFORM public.assert_room_form_internal(form_id);

        ----------------------------------------------------------------------------
        -- After updating the form, requeue payment reminders for the whole occasion
        -- as the form's settings (e.g., is_reminder_enabled) might have changed.
        ----------------------------------------------------------------------------
        -- First, find the 'seconds_before_deadline' setting from the occasion's 'form' feature.
        SELECT (elem->>'reminder_interval_seconds')::BIGINT
          INTO v_seconds_before_deadline
          FROM public.occasions, jsonb_array_elements(features) AS elem
         WHERE id = occasion_id
           AND elem->>'code' = 'form'
         LIMIT 1;

        -- If the setting is found, call the function to rebuild the reminder queue.
        PERFORM public.queue_payment_reminders(occasion_id, COALESCE(v_seconds_before_deadline,86400));

        ----------------------------------------------------------------------------
        -- Prepare a success response
        ----------------------------------------------------------------------------
        PERFORM public.sync_form_blueprint_internal(form_id);
        PERFORM public.assert_form_seating_source_internal(form_id);
        result := JSONB_BUILD_OBJECT(
            'code', 200,
            'message', 'Form updated successfully',
            'form_id', form_id,
            'link', link_param,
            'form_fields', form_fields_data
        );

        PERFORM public.sync_sale_opening_settings_internal(form_id,previous_form_metadata);

        IF availability_new THEN
          PERFORM public.notification_center_form_created_internal(form_id);
        ELSE
          PERFORM public.notification_center_form_availability_internal(form_id,availability_at);
        END IF;
        PERFORM public.notification_center_form_capacity_internal(form_id);
    EXCEPTION WHEN raise_exception THEN
        -- Catch any exception and attempt to parse it as JSON; if not JSON, wrap it in our own JSON.
        result := CASE
            WHEN left(SQLERRM, 1) = '{' THEN SQLERRM::JSONB
            ELSE JSONB_BUILD_OBJECT('code', 5001, 'message', SQLERRM)
        END;
    END;

    RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.update_form_internal_v1(jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop/finalize_ticket_order.sql
CREATE OR REPLACE FUNCTION public.finalize_ticket_order_internal_v1(p_target_order bigint,input_data JSONB,p_offer boolean DEFAULT false)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, extensions
AS $$
<<checkout>>
DECLARE
    result JSONB;
    admission_detail text;
    selected_payment_options jsonb;
    order_id BIGINT;
    assigned_order_symbol TEXT;
    assigned_order_sequence BIGINT;
    allocation_attempt INTEGER;
    ticket_data JSONB;
    spot_data RECORD;
    spot_id BIGINT;
    spot_product RECORD;
    now TIMESTAMPTZ := NOW();
    calculated_price NUMERIC(10,2) := 0;
    spot_secret UUID;
    product_id BIGINT;
    ordered_count BIGINT;
    used_spots JSONB := '[]'::JSONB;
    occasion_id BIGINT;
    organization_id BIGINT;
    unit_id BIGINT;
    occasion_title TEXT;
    occasion_features JSONB;
    account_number TEXT;
    account_number_human_readable TEXT;
    creditor_name TEXT;
    generated_creditor_reference TEXT;
    ticket_details JSONB := '[]'::JSONB;
    product_data RECORD;
    ticket_id BIGINT;
    order_product_ticket_id BIGINT;
    v_ticket_symbol TEXT;
    ticket_products JSONB := '[]'::JSONB;
    payment_info_id BIGINT;
    generated_variable_symbol BIGINT;
    bank_account_id BIGINT;
    form_key UUID;
    deadline TIMESTAMPTZ;
    form_deadline_duration BIGINT;
    form_data JSONB;
    currency_code TEXT;
    first_currency_code TEXT := NULL;
    field_item JSONB;
    products_array BIGINT[] := '{}';
    form_id BIGINT;
    form_blueprint BIGINT;
    selected_spots BIGINT[];
    field_type TEXT;
    key_val RECORD;
    order_data JSONB;
    order_note TEXT;
    ticket_note TEXT;
    v_room_sex text;
    reply_to TEXT;
    is_open_val BOOLEAN;
    is_editor BOOLEAN;
    v_product_deposit NUMERIC;
    v_total_deposit NUMERIC := 0;
    v_payment_method text;
    v_payment_instructions jsonb;
    v_provider_payment jsonb;
    v_payment_policy jsonb;
    v_discount jsonb;
BEGIN
    PERFORM public.lock_blueprint_scope_internal(ARRAY[(SELECT occasion FROM public.forms WHERE key=(input_data->>'form')::uuid)]);
    PERFORM public.check_occasion_writable((SELECT occasion FROM public.forms WHERE key=(input_data->>'form')::uuid));
    -- Wrap the entirelogic in a subtransaction block
    BEGIN
        PERFORM public.check_blueprint_selection_units_internal(ARRAY(SELECT (t->>'spot')::bigint FROM jsonb_array_elements(coalesce(input_data->'ticket','[]')) t WHERE t->>'spot' IS NOT NULL));
        -- Validate input_data and extract form key and email
        IF input_data IS NULL OR input_data->'form' IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1001, 'message', 'Missing form key in input data')::TEXT;
        END IF;

        IF input_data ?| ARRAY['order_symbol','orderSymbol','order_sequence','orderSequence']
            OR COALESCE(input_data->'data', '{}'::jsonb) ?| ARRAY['order_symbol','orderSymbol','order_sequence','orderSequence'] THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1001, 'message', 'Order symbol is server assigned')::TEXT;
        END IF;

        IF jsonb_typeof(input_data->'ticket') = 'array' AND
            jsonb_array_length(input_data->'ticket') > public.ticket_order_limit() THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1023,
                'message', 'Maximum number of tickets per order exceeded',
                'limit', public.ticket_order_limit())::TEXT;
        END IF;

        form_key := (input_data->>'form')::UUID;
        PERFORM public.payment_policy_fence_internal(oc.organization) FROM public.forms f
          JOIN public.occasions oc ON oc.id=f.occasion WHERE f.key=form_key;
        SELECT id, occasion, bank_account, deadline_duration_seconds, data, is_open, blueprint
        INTO form_id, occasion_id, bank_account_id, form_deadline_duration, form_data, is_open_val, form_blueprint
        FROM public.forms
        WHERE key = form_key FOR UPDATE;

        now:=clock_timestamp();
        IF occasion_id IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1003, 'message', 'Form is not linked to any occasion')::TEXT;
        END IF;


        -- The order payload captures the effective tone for its confirmation email.
        form_data := public.get_effective_form_data(form_id);

        is_editor := public.can_write_orders(occasion_id);

        -- Fetch organization, unit, and occasion title from the occasion
        SELECT organization, unit, title, features
        INTO organization_id, unit_id, occasion_title, occasion_features
        FROM public.occasions
        WHERE id = occasion_id;

        IF organization_id IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1005, 'message', 'No organization found for the occasion')::TEXT;
        END IF;

        IF unit_id IS NULL THEN RAISE EXCEPTION 'PAYMENT_POLICY_SCOPE_MISMATCH'; END IF;
        PERFORM public.resolve_payment_method_policy_internal(organization_id,unit_id);

        IF input_data ? 'fields' THEN
            DECLARE
                valid_fields JSONB := '[]'::JSONB;
                elem JSONB;
                field_key TEXT;
            BEGIN
                FOR elem IN SELECT * FROM jsonb_array_elements(input_data->'fields')
                LOOP
                    field_key := (SELECT key FROM jsonb_object_keys(elem) AS key);

                    IF field_key IS NULL THEN
                        CONTINUE;
                    END IF;

                    -- Validate the field against the form_fields table
                    SELECT ff.type INTO field_type
                    FROM public.form_fields ff
                    WHERE ff.id = field_key::BIGINT AND ff.form = form_id AND ff.is_hidden = false;

                    IF FOUND THEN
                        valid_fields := valid_fields || elem;

                        IF field_type IN ('email', 'name', 'surname', 'phone', 'note') THEN
                            input_data := jsonb_set(input_data, ARRAY[field_type], elem->field_key, true);
                        END IF;
                    END IF;
                END LOOP;

                input_data := jsonb_set(input_data, '{fields}', valid_fields);
            END;
        END IF;

        IF input_data->>'email' IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1002, 'message', 'Missing email in input data')::TEXT;
        END IF;

        input_data:=jsonb_set(input_data,'{ticket}',public.normalize_form_ticket_answers_internal(form_id,input_data->'ticket'));

        SELECT id,order_symbol,order_sequence INTO order_id,assigned_order_symbol,assigned_order_sequence
        FROM eshop.orders WHERE id=p_target_order AND form=form_id FOR UPDATE;
        IF order_id IS NULL OR EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE "order"=order_id AND (NOT p_offer OR product IS NOT NULL)) THEN
          RAISE EXCEPTION 'Invalid finalization target'; END IF;
        IF NOT p_offer AND (SELECT participant_capacity IS NOT NULL FROM public.forms WHERE id=form_id)
           AND jsonb_array_length(input_data->'ticket') >
           (public.get_form_capacity_snapshot_internal(form_id)->>'remainingPublic')::bigint THEN
          RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','FORM_CAPACITY_EXCEEDED',
            'capacity',public.get_form_capacity_snapshot_internal(form_id))::text; END IF;
        PERFORM public.lock_ticket_order_products_internal(order_id,input_data);
        SELECT coalesce(array_agg((t->>'spot')::bigint),'{}') INTO selected_spots
        FROM jsonb_array_elements(input_data->'ticket') t WHERE t->>'spot' IS NOT NULL;
        IF cardinality(selected_spots)<>(SELECT count(DISTINCT id) FROM unnest(selected_spots) id) THEN
          RAISE EXCEPTION '%',jsonb_build_object('code',1007,'message','Duplicate spot')::text; END IF;
        -- Admission locks product/inventory parents before any seat row. The
        -- occasion scope is acquired by every caller before form/order parents.
        PERFORM 1 FROM eshop.spots WHERE id=ANY(selected_spots) ORDER BY id FOR UPDATE;
        now:=clock_timestamp();
        IF NOT is_editor AND NOT p_offer THEN
            IF is_open_val IS NOT TRUE THEN
                 RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1021, 'message', 'Form is closed')::TEXT;
            END IF;

            -- Check for start_time and end_time constraints only if not editor
            IF COALESCE(form_data->'schedule'->>'start_time', form_data->>'start_time') IS NOT NULL THEN
                IF now < (COALESCE(form_data->'schedule'->>'start_time', form_data->>'start_time'))::TIMESTAMPTZ THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1019, 'message', 'Form is not yet open')::TEXT;
                END IF;
            END IF;

            IF COALESCE(form_data->'schedule'->>'end_time', form_data->>'end_time') IS NOT NULL THEN
                IF now > (COALESCE(form_data->'schedule'->>'end_time', form_data->>'end_time'))::TIMESTAMPTZ THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1020, 'message', 'Form is closed')::TEXT;
                END IF;
            END IF;
        END IF;

        UPDATE eshop.orders SET state='ordered' WHERE id=order_id;

        PERFORM public.validate_waitlist_answers_internal(form_id,input_data,input_data->'ticket',false);
        -- Identity is explicit: offers reuse the waiting ticket; checkout creates it.
        FOR ticket_data IN SELECT * FROM jsonb_array_elements(input_data->'ticket') LOOP
            SELECT value->>'note' INTO ticket_note FROM jsonb_array_elements(coalesce(ticket_data->'fields','[]'))
              WHERE value ? 'note' LIMIT 1;
            v_ticket_symbol := generate_ticket_symbol(organization_id, occasion_id);
            IF p_offer THEN
              ticket_id:=(ticket_data->>'ticketId')::bigint;
              UPDATE eshop.tickets t SET state='ordered',ticket_symbol=v_ticket_symbol,
                note=ticket_note,data=public.extract_ticket_answers_internal(form_id,ticket_data),updated_at=now
              WHERE t.id=ticket_id AND t.state='waitlisted' AND t.ticket_symbol IS NULL
                AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=t.id AND x."order"=order_id AND x.product IS NULL)
                AND EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots x WHERE x.ticket_id=t.id AND x.outcome='accepted');
              IF NOT FOUND THEN RAISE EXCEPTION 'Invalid waiting ticket finalization'; END IF;
              DELETE FROM eshop.order_product_ticket WHERE "order"=order_id AND ticket=ticket_id AND product IS NULL;
            ELSE
              IF ticket_data ? 'ticketId' THEN RAISE EXCEPTION 'Ticket identity is server assigned'; END IF;
              INSERT INTO eshop.tickets (state,occasion,ticket_symbol,note,data,created_at,updated_at)
              VALUES('ordered',occasion_id,v_ticket_symbol,ticket_note,public.extract_ticket_answers_internal(form_id,ticket_data),now,now) RETURNING id INTO ticket_id;
            END IF;
            result:=public.materialize_ticket_products_internal_v1(order_id,form_id,ticket_id,ticket_data,(input_data->>'secret')::uuid);
            IF EXISTS (
                SELECT 1 FROM eshop.order_product_ticket opt
                JOIN eshop.product_inventory_contexts pic ON pic.product = opt.product
                JOIN public.inventory_contexts c ON c.id = pic.inventory_context
                WHERE opt.ticket = ticket_id AND opt."order" = order_id
                  AND pic.quantity > 0 AND public.room_rules_apply_to_pool_internal(c.inventory_pool)
            ) THEN
                v_room_sex := public.room_ticket_answer_internal(form_id, ticket_data);
                IF v_room_sex IS NULL THEN
                    RAISE object_not_in_prerequisite_state USING MESSAGE = jsonb_build_object(
                        'code', 1017, 'errorCode', 'ROOM_SEX_REQUIRED')::text;
                END IF;
                INSERT INTO eshop.ticket_room_preferences(ticket, sex) VALUES (ticket_id, v_room_sex)
                ON CONFLICT (ticket) DO UPDATE SET sex = excluded.sex;
            END IF;
            IF first_currency_code IS NULL THEN first_currency_code:=result->>'currency_code';
            ELSIF first_currency_code IS DISTINCT FROM result->>'currency_code' THEN
              RAISE EXCEPTION '%',jsonb_build_object('code',1014,'message','Products in the order must have the same currency',
                'expected_currency',first_currency_code,'actual_currency',result->>'currency_code')::text;
            END IF;
            calculated_price:=calculated_price+(result->>'price')::numeric;
            v_total_deposit:=v_total_deposit+(result->>'deposit')::numeric;
            IF result->>'spot' IS NOT NULL THEN used_spots:=used_spots||jsonb_build_array((result->>'spot')::bigint); END IF;
            ticket_details:=ticket_details||jsonb_build_object('id',ticket_id,'ticket_symbol',v_ticket_symbol,
              'note',ticket_note,'products',result->'products');
        END LOOP;

        IF input_data ? 'discount' THEN
          v_discount:=public.apply_order_discount_internal(order_id,input_data,ticket_details);
          calculated_price:=(v_discount->>'price')::numeric;
          ticket_details:=v_discount->'tickets';
        END IF;

        -- Persist the same canonical placement snapshot in the order and its creation history.
        ticket_details := public.order_tickets_with_seating_internal(order_id, ticket_details);
        order_data := public.strip_payment_sources_internal(input_data) - ARRAY['ticket','discount','discount_command_id'] || JSONB_BUILD_OBJECT('tickets', ticket_details);

        IF v_discount IS NOT NULL THEN order_data:=order_data||jsonb_build_object('discount',v_discount->'discount'); END IF;

        v_payment_method:=input_data->>'payment_method';
        IF v_payment_method IS NULL THEN
          IF calculated_price=0 THEN
            -- Released no-money registration rows retain their bank-shaped storage
            -- identity only. No bank service, account, reference or action is issued.
            v_payment_method:=CASE WHEN form_data#>'{payments,cashEnabled}'='true'::jsonb THEN 'cash' ELSE 'bank' END;
          ELSE
            selected_payment_options:=public.form_payment_availability_internal(form_id)->'available';
            IF jsonb_array_length(selected_payment_options)<>1 THEN RAISE EXCEPTION 'PAYMENT_METHOD_REQUIRED'; END IF;
            v_payment_method:=selected_payment_options->>0;
          END IF;
        END IF;
        IF NOT public.payment_method_registered_internal(v_payment_method) THEN RAISE EXCEPTION 'PAYMENT_METHOD_INVALID'; END IF;
        -- Selection exclusivity applies to free orders too; repricing must retain
        -- a method that the form actually offered. Online readiness and recipient
        -- changes remain owned by the provider's locked initialization below.
        IF coalesce(form_data#>'{payments,cashEnabled}'='true'::jsonb,false)
             IS DISTINCT FROM (v_payment_method='cash') THEN
          RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
        v_payment_policy:=public.resolve_form_payment_policy_internal(form_id,v_payment_method);
        PERFORM public.check_payment_client_capabilities_internal(v_payment_policy,v_payment_method,input_data->'client_capabilities');
        IF calculated_price>0 AND NOT public.payment_method_is_online_internal(v_payment_method)
          AND NOT (public.form_payment_availability_internal(form_id)->'available' ? v_payment_method) THEN
          RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
        IF v_payment_method='cash' THEN v_total_deposit:=0; END IF;
        IF calculated_price=0 THEN
          IF public.payment_method_is_online_internal(v_payment_method) THEN
            IF public.payment_provider_connection_internal(form_data->'payments',v_payment_method) IS NULL THEN RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
            -- A selected hosted method still needs no provider identity for a
            -- no-money registration. Reuse the bounded released storage shape.
            v_payment_method:='bank';
          END IF;
          bank_account_id:=NULL;
          INSERT INTO eshop.payment_info(amount,currency_code,created_at,payment_method) VALUES(0,first_currency_code,now,v_payment_method) RETURNING id INTO payment_info_id;
        ELSE
          v_provider_payment:=public.payment_provider_call_internal(v_payment_method,'initialize_payment',jsonb_build_object(
            'formId',form_id,'input',input_data,'amount',calculated_price,'currency',first_currency_code,'deposit',v_total_deposit,'createdAt',now));
          payment_info_id:=(v_provider_payment->>'paymentInfoId')::bigint;
          IF payment_info_id IS NULL OR NOT EXISTS(SELECT 1 FROM eshop.payment_info provider_payment
            WHERE provider_payment.id=payment_info_id AND provider_payment.payment_method=v_payment_method
              AND provider_payment.amount=calculated_price AND provider_payment.currency_code=first_currency_code) THEN
            RAISE EXCEPTION 'PAYMENT_PROVIDER_PREPARATION_INVALID'; END IF;
          bank_account_id:=NULL;
        END IF;

        -- The locked connector first validates its original recipient identity,
        -- preserving the released stale-recipient rejection. Full configuration
        -- validation still runs before the order/attempt commits; failure rolls
        -- back the local preparation and never dispatches a remote request.
        PERFORM public.validate_form_payment_configuration_internal(form_id);

        UPDATE eshop.payment_info SET data=coalesce(data,'{}')||jsonb_build_object('no_money_registration',calculated_price=0,'payment_policy',v_payment_policy-'durationSeconds') WHERE id=payment_info_id;
        PERFORM public.notification_center_prepared_invalidate_order(order_id);
        -- persist all of the non‐state fields
        UPDATE eshop.orders
        SET
          price         = calculated_price,
          currency_code = first_currency_code,
          payment_info  = payment_info_id,
          data          = order_data,
          updated_at    = now
        WHERE id = order_id;

        v_payment_instructions:=public.ensure_order_payment_instructions_internal(order_id);
        bank_account_id:=(v_payment_instructions->>'bank_account')::bigint;
        generated_variable_symbol:=(v_payment_instructions->>'variable_symbol')::bigint;
        generated_creditor_reference:=v_payment_instructions->>'creditor_reference';
        account_number:=v_payment_instructions->>'account_number';
        account_number_human_readable:=v_payment_instructions->>'account_number_human_readable';
        creditor_name:=v_payment_instructions->>'creditor_name';

        -- Apply inventory allocations. This will raise an overbooking error if spots are unavailable.
        PERFORM apply_allocations(order_id);

        -- Always mark as 'ordered' initially to satisfy state requirements
        IF calculated_price = 0 THEN
          PERFORM update_order_and_tickets_to_paid(order_id);
        ELSE
          UPDATE eshop.orders
          SET state      = 'ordered'
          WHERE id = order_id;

          IF public.payment_method_is_online_internal(v_payment_method) THEN
              v_provider_payment:=public.payment_provider_call_internal(v_payment_method,'create_attempt',jsonb_build_object('orderId',order_id));
              deadline:=(v_provider_payment->>'expiresAt')::timestamptz;
              IF deadline IS NULL THEN RAISE EXCEPTION 'PAYMENT_PROVIDER_DEADLINE_INVALID'; END IF;
          ELSIF v_payment_policy->>'mode'='custom' THEN
              deadline:=now+make_interval(secs=>(v_payment_policy->>'durationSeconds')::bigint);
              UPDATE eshop.payment_info SET deadline=checkout.deadline WHERE id=payment_info_id;
              PERFORM public.queue_payment_reminders_internal(occasion_id,payment_info_id);
          END IF;
        END IF;

        -- Check via Unified Helper if order is already paid (e.g. price is 0)
        PERFORM public.recalculate_order_payment_status(order_id);

        -- Queue deposit reminder if deposit exists and deadline is days-based (not "on site")
        IF v_total_deposit > 0 AND v_payment_policy->>'mode'<>'none' THEN
            DECLARE
                v_occ_start_time TIMESTAMPTZ;
                v_deposit_deadline_days INT;
                v_deposit_deadline TEXT;
                v_deposit_deadline_ts TIMESTAMPTZ;
                v_deposit_feature JSONB;
            BEGIN
                -- Read occasion start_time
                SELECT start_time INTO v_occ_start_time
                FROM public.occasions WHERE id = occasion_id;

                -- Get deposit feature config from features JSONB
                SELECT elem INTO v_deposit_feature
                FROM jsonb_array_elements(occasion_features) elem
                WHERE elem->>'code' = 'deposit';

                v_deposit_deadline_days := (v_deposit_feature->>'deposit_deadline_days')::int;
                v_deposit_deadline := v_deposit_feature->>'deposit_deadline';

                -- Store deposit deadline on payment_info and queue reminder
                IF v_deposit_deadline IS DISTINCT FROM 'on_site' AND v_deposit_deadline_days IS NOT NULL THEN
                    v_deposit_deadline_ts := v_occ_start_time - make_interval(days => v_deposit_deadline_days);

                    -- Store the calculated deposit deadline on the payment_info record
                    UPDATE eshop.payment_info
                    SET deposit_deadline = v_deposit_deadline_ts
                    WHERE id = payment_info_id;

                    -- One queue boundary resolves form and occasion reminder settings.
                    PERFORM public.queue_payment_reminders_internal(occasion_id,payment_info_id);
                END IF;
                -- Note: if deposit_deadline = 'on_site', deposit_deadline stays NULL → means "Na místě"
            END;
        END IF;

        -- Log the order to orders_history with details
        INSERT INTO eshop.orders_history (created_at, data, "order", state, price, currency_code)
        VALUES (
            now,
            JSONB_BUILD_OBJECT('input_data', input_data-ARRAY['discount','discount_command_id'], 'discount',v_discount->'discount', 'tickets', ticket_details,'payment_policy',v_payment_policy-'durationSeconds'),
            order_id,
            'ordered',
            calculated_price,
            first_currency_code
        );

        UPDATE public.forms SET capacity_revision=capacity_revision+1 WHERE id=form_id;
        -- Get the reply-to email for the order
        reply_to := get_reply_to_email_for_order(order_id);

        -- Check features and auto-import users if enabled
        PERFORM public.process_occasion_auto_import(occasion_id);

        -- Prepare the success response JSON
        result := JSONB_BUILD_OBJECT(
            'code', 200,
            'payment',public.customer_order_payment_internal(order_id),
            'order', JSONB_BUILD_OBJECT(
                'id', order_id,
                'order_symbol', assigned_order_symbol,
                'data', order_data,
                'form', JSONB_BUILD_OBJECT(
                    'id', form_id,
                    'data', form_data
                ),
                'payment_info', JSONB_BUILD_OBJECT(
                    'id', payment_info_id,
                    'payment_method',v_payment_method,
                    'data',jsonb_build_object('payment_policy',v_payment_policy-'durationSeconds'),
                    'variable_symbol', generated_variable_symbol,
                    'creditor_reference', generated_creditor_reference,
                    'creditor_name', creditor_name,
                    'amount', calculated_price,
                    'deposit_amount', NULLIF(v_total_deposit, 0),
                    'deposit_deadline', (SELECT deposit_deadline FROM eshop.payment_info WHERE id = payment_info_id),
                    'deadline', deadline,
                    'account_number', account_number,
                    'account_number_human_readable', account_number_human_readable,
                    'currency_code', first_currency_code
                ),
                'occasion', JSONB_BUILD_OBJECT(
                    'id', occasion_id,
                    'organization', organization_id,
                    'unit', unit_id,
                    'title', occasion_title,
                    'features', occasion_features,
                    'data', (SELECT data FROM public.occasions WHERE id = occasion_id)
                ),
                'reply_to', reply_to
            )
        );

        IF v_discount IS NOT NULL THEN result:=result||jsonb_build_object('paymentPreparationPolicy','leased_keep_pending'); END IF;

    EXCEPTION WHEN SQLSTATE 'PT429' THEN
        -- Keep admission failures recognizable through checkout and waitlist
        -- receipts. This block has already rolled back payment and seat writes.
        GET STACKED DIAGNOSTICS admission_detail = PG_EXCEPTION_DETAIL;
        RAISE LOG 'checkout_admission_limited %', jsonb_build_object(
            'ruleKey',admission_detail::jsonb->'ruleKey',
            'retryAfterSeconds',admission_detail::jsonb->'retryAfterSeconds');
        result := jsonb_build_object('code',429,'errorCode','ABUSE_LIMIT_EXCEEDED',
            'message','Capacity is temporarily limited. Try again later.',
            'retryAfterSeconds',admission_detail::jsonb->'retryAfterSeconds',
            'needsPolicyChange',admission_detail::jsonb->'needsPolicyChange');
    WHEN OTHERS THEN
        IF SQLERRM='DISCOUNT_INVALID' THEN RETURN jsonb_build_object('code',400,'errorCode','DISCOUNT_INVALID'); END IF;
        -- In case of any error, the inner block is rolled back and we capture the error message.
        result := CASE
            WHEN SQLERRM = 'STRIPE_RECIPIENT_CHANGED' THEN
                JSONB_BUILD_OBJECT('code',409,'errorCode','STRIPE_RECIPIENT_CHANGED',
                    'message','The payment recipient changed. Review the current form.')
            WHEN left(SQLERRM, 1) = '{' THEN SQLERRM::JSONB
            ELSE JSONB_BUILD_OBJECT('code', 1013, 'message', SQLERRM)
        END;
    END;

    PERFORM public.notification_center_order_capacity_internal(order_id);
    RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.finalize_ticket_order_internal_v1(bigint,jsonb,boolean) FROM PUBLIC,anon,authenticated;

-- SOURCE: eshop_waitlist/accept_offer.sql
CREATE OR REPLACE FUNCTION public.validate_waitlist_answers_internal(p_form bigint,p_input jsonb,p_people jsonb,p_waitlist boolean)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE f public.form_fields; person jsonb; values jsonb; k text; max_people integer; email text;
BEGIN
 IF nullif(p_input->>'email','') IS NOT NULL AND NOT public.email_address_is_valid(p_input->>'email') THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','INVALID_EMAIL')::text; END IF;
 FOR f IN SELECT * FROM public.form_fields WHERE form=p_form AND type='email' AND NOT is_hidden
 AND (NOT p_waitlist OR product_type IS NULL) LOOP
  k:=f.id::text;
  FOR email IN
   SELECT answer->>k FROM jsonb_array_elements(coalesce(p_input->'fields','[]')) answer WHERE NOT f.is_ticket_field AND answer ? k
   UNION ALL
   SELECT answer->>k FROM jsonb_array_elements(coalesce(p_people,'[]')) participant(value),
    LATERAL jsonb_array_elements(coalesce(participant.value->'fields','[]')) answer WHERE f.is_ticket_field AND answer ? k
  LOOP
   IF nullif(email,'') IS NOT NULL AND NOT public.email_address_is_valid(email) THEN
    RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','INVALID_EMAIL','fieldId',f.id)::text; END IF;
  END LOOP;
 END LOOP;
 IF jsonb_typeof(p_people)<>'array' OR jsonb_array_length(p_people)<1 OR jsonb_array_length(p_people)>public.ticket_order_limit() THEN
  RAISE EXCEPTION 'Invalid participant count'; END IF;
 SELECT min((data->>'max_tickets')::integer) INTO max_people FROM public.form_fields WHERE form=p_form AND type='ticket';
 IF jsonb_array_length(p_people)>coalesce(max_people,public.ticket_order_limit()) THEN RAISE EXCEPTION 'Maximum participants exceeded'; END IF;
 FOR f IN SELECT * FROM public.form_fields WHERE form=p_form AND is_required AND NOT is_hidden
 AND type NOT IN ('ticket','html','product_type') AND (NOT p_waitlist OR product_type IS NULL) LOOP
  k:=f.id::text;
  IF f.is_ticket_field THEN
   FOR person IN SELECT * FROM jsonb_array_elements(p_people) LOOP
    -- Selected seats use the ticket's top-level spot transport. The finalizer
    -- checks occasion ownership, availability and reservation secret afterward.
    IF f.type='spot' AND (p_waitlist OR nullif(person->>'spot','') IS NOT NULL OR EXISTS(
     SELECT 1 FROM jsonb_array_elements(coalesce(person->'fields','[]')) a
     JOIN public.forms form ON form.id=p_form
     JOIN eshop.blueprint_area_bindings area ON area.blueprint=form.blueprint AND area.product::text=a->>'product_type'
     JOIN eshop.product_inventory_contexts pic ON pic.product=area.product AND pic.inventory_context=area.inventory_context
     WHERE pic.quantity>0
    )) THEN
     CONTINUE;
    END IF;
    IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(coalesce(person->'fields','[]')) answer WHERE answer ? k AND nullif(answer->>k,'') IS NOT NULL) THEN
     RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','REQUIRED_FIELD_MISSING','fieldId',f.id)::text; END IF;
   END LOOP;
  ELSE
   IF nullif(p_input->>f.type,'') IS NULL AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(coalesce(p_input->'fields','[]')) answer WHERE answer ? k AND nullif(answer->>k,'') IS NOT NULL) THEN
    RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','REQUIRED_FIELD_MISSING','fieldId',f.id)::text; END IF;
  END IF;
 END LOOP;
END $$;
CREATE OR REPLACE FUNCTION public.accept_waitlist_offer_internal(p_payload jsonb,p_command uuid,p_actor uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE w eshop.waitlist_offers; o eshop.orders; fid bigint; target bigint; ids bigint[]; selected_slots uuid[];
 n integer; remaining integer; result jsonb; input jsonb; old_tickets jsonb; old_slots jsonb; old_links jsonb; conversion text;
 original_group jsonb; remaining_group jsonb; accepted_group jsonb; history_snapshot jsonb;
BEGIN
 SELECT * INTO STRICT w FROM eshop.waitlist_offers WHERE id=(p_payload->>'offerId')::uuid;
 fid:=public.check_waitlist_scope_internal(w.order_id,w.id,p_payload->>'token',p_actor,'accept');
 PERFORM public.lock_blueprint_scope_internal(ARRAY[(SELECT occasion FROM eshop.orders WHERE id=w.order_id)]);
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[w.order_id]);
 SELECT * INTO STRICT w FROM eshop.waitlist_offers WHERE id=w.id FOR UPDATE;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=w.order_id;
 PERFORM public.expire_waitlist_form_internal(fid);
 IF w.expires_at<=clock_timestamp() THEN RAISE EXCEPTION 'OFFER_EXPIRED'; END IF;
 IF o.state<>'waitlisted' THEN RAISE EXCEPTION 'OFFER_SLOT_ALREADY_RESOLVED'; END IF;
 SELECT array_agg(x::bigint) INTO ids FROM jsonb_array_elements_text(p_payload->'ticketIds') x;
 n:=coalesce(cardinality(ids),0);
 IF n<1 OR n<>(SELECT count(DISTINCT x) FROM unnest(ids) x) THEN RAISE EXCEPTION 'Invalid selected persons'; END IF;
 PERFORM 1 FROM eshop.tickets WHERE id IN(SELECT ticket FROM eshop.order_product_ticket WHERE "order"=o.id) ORDER BY id FOR UPDATE;
 original_group:=public.snapshot_waitlist_tickets_internal(o.id);
 IF n<>(SELECT count(*) FROM public.get_order_tickets_internal(o.id) p WHERE p.id=ANY(ids) AND state='waitlisted'
 AND NOT EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots s WHERE s.ticket_id=p.id AND s.outcome='pending' AND s.offer_id<>w.id)) THEN
  RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
 -- Preserve slots already attached to selected people, then exchange only the necessary unused bindings.
 SELECT array_agg(id ORDER BY CASE WHEN ticket_id=ANY(ids) THEN 0 ELSE 1 END,id) INTO selected_slots
 FROM (SELECT * FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND outcome='pending'
 ORDER BY CASE WHEN ticket_id=ANY(ids) THEN 0 ELSE 1 END,id LIMIT n FOR UPDATE) s;
 IF coalesce(cardinality(selected_slots),0)<>n THEN RAISE EXCEPTION 'OFFER_SLOT_ALREADY_RESOLVED'; END IF;
 -- Journal the exact pre-swap bindings, including displaced offered people.
 SELECT jsonb_agg(to_jsonb(p) || jsonb_build_object('room_sex',pref.sex)) INTO old_tickets FROM eshop.tickets p
 LEFT JOIN eshop.ticket_room_preferences pref ON pref.ticket=p.id
 WHERE p.id=ANY(ids) OR p.id IN(SELECT ticket_id FROM eshop.waitlist_offer_slots WHERE id=ANY(selected_slots));
 SELECT jsonb_agg(to_jsonb(s)) INTO old_slots FROM eshop.waitlist_offer_slots s WHERE id=ANY(selected_slots);
 SELECT coalesce(jsonb_agg(to_jsonb(x)),'[]') INTO old_links FROM eshop.order_product_ticket x WHERE x."order"=o.id AND x.ticket=ANY(ids);
 -- Release temporary bindings using a terminal outcome so the pending uniqueness invariant never needs deferral.
 UPDATE eshop.waitlist_offer_slots SET outcome='accepted' WHERE id=ANY(selected_slots);
 WITH persons AS(SELECT id,row_number() OVER(ORDER BY id) n FROM unnest(ids) id), slots AS(SELECT id,row_number() OVER(ORDER BY id) n FROM unnest(selected_slots) id)
 UPDATE eshop.waitlist_offer_slots s SET ticket_id=p.id FROM persons p JOIN slots x USING(n) WHERE s.id=x.id;
 SELECT count(*) INTO remaining FROM public.get_order_tickets_internal(o.id) WHERE state='waitlisted';
 conversion:=CASE WHEN remaining=n THEN 'in_place' ELSE 'split' END;
 target:=CASE WHEN conversion='in_place' THEN o.id ELSE public.allocate_ticket_order_identity_internal(fid) END;
 IF conversion='split' THEN UPDATE eshop.orders SET source_waitlist_order_id=o.id WHERE id=target; END IF;
 input:=p_payload->'orderDetails';
 input:=jsonb_set(input,'{ticket}',public.normalize_form_ticket_answers_internal(fid,input->'ticket'));
 IF (input->>'form')::uuid IS DISTINCT FROM (SELECT key FROM public.forms WHERE id=fid) THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
 IF jsonb_array_length(input->'ticket')<>n THEN RAISE EXCEPTION 'Selected people and tickets differ'; END IF;
 -- Each selected person must explicitly bind their stable ID to their submitted ticket.
 IF n<>(SELECT count(DISTINCT (t->>'ticketId')::bigint) FROM jsonb_array_elements(input->'ticket') t WHERE (t->>'ticketId')::bigint=ANY(ids)) THEN
  RAISE EXCEPTION 'Invalid participant ticket binding'; END IF;
 PERFORM public.validate_waitlist_answers_internal(fid,input,input->'ticket',false);
 UPDATE eshop.order_product_ticket SET "order"=target WHERE "order"=o.id AND ticket=ANY(ids);
 result:=public.finalize_ticket_order_internal_v1(target,(public.strip_payment_sources_internal(input)-'discount_command_id')||jsonb_build_object('discount_command_id',p_command),true);
 IF coalesce((result->>'code')::integer,500)<>200 THEN RAISE EXCEPTION '%',result::text; END IF;
 UPDATE eshop.waitlist_offer_slots SET outcome='accepted',resulting_order_id=target,updated_at=clock_timestamp() WHERE id=ANY(selected_slots);
 PERFORM public.attach_provider_order_source_internal(target,p_command,input);
 PERFORM public.enqueue_ticket_order_confirmation_v1(p_command,o.occasion,result,input->>'lang');
 IF (SELECT state='preparing_payment' FROM eshop.orders WHERE id=target) THEN
  INSERT INTO eshop.waitlist_acceptance_attempts(command_id,source_order_id,target_order_id,offer_id,conversion,ticket_ids,slot_ids,previous_order_data,previous_tickets,previous_links,previous_slots)
  VALUES(p_command,o.id,target,w.id,conversion,ids,selected_slots,to_jsonb(o),old_tickets,old_links,old_slots);
 ELSE
  UPDATE eshop.waitlist_capabilities SET revoked_at=clock_timestamp() WHERE offer_id=w.id
   AND NOT EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND outcome='pending');
 END IF;
 remaining_group:=CASE WHEN conversion='split' THEN public.snapshot_waitlist_tickets_internal(o.id) ELSE '[]'::jsonb END;
 accepted_group:=public.snapshot_waitlist_tickets_internal(target);
 history_snapshot:=jsonb_build_object('action','waitlist_accept','commandId',p_command,'sourceOrderId',o.id,
  'targetOrderId',target,'ticketIds',ids,'conversion',conversion,'ticketsBefore',original_group,
  'ticketsAfter',remaining_group,'acceptedTickets',accepted_group);
 INSERT INTO eshop.orders_history("order",state,data) VALUES(o.id,(SELECT state FROM eshop.orders WHERE id=o.id),history_snapshot);
 IF conversion='split' THEN
  INSERT INTO eshop.orders_history("order",state,data) VALUES(target,(SELECT state FROM eshop.orders WHERE id=target),history_snapshot);
 END IF;
 RETURN result||jsonb_build_object('sourceOrderId',o.id,'conversion',conversion,'waitlistSummary',public.get_waitlist_summary_internal(o.id));
END $$;
REVOKE ALL ON FUNCTION public.validate_waitlist_answers_internal(bigint,jsonb,jsonb,boolean),public.accept_waitlist_offer_internal(jsonb,uuid,uuid) FROM PUBLIC,anon,authenticated;

-- SOURCE: eshop_waitlist/fakturoid_recovery.sql
CREATE OR REPLACE FUNCTION public.abort_waitlist_acceptance_internal(p_order bigint,p_command uuid)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE a eshop.waitlist_acceptance_attempts; s jsonb; p jsonb; expiry timestamptz;
 original_ticket eshop.tickets; restored_outcome text; original_id bigint;
BEGIN
 SELECT * INTO a FROM eshop.waitlist_acceptance_attempts WHERE command_id=p_command AND target_order_id=p_order;
 IF a.command_id IS NULL THEN RETURN false; END IF;
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[a.source_order_id,a.target_order_id]);
 SELECT * INTO STRICT a FROM eshop.waitlist_acceptance_attempts WHERE command_id=p_command FOR UPDATE;
 IF a.state='aborted' THEN RETURN true; END IF;
 IF a.state<>'preparing' THEN RAISE EXCEPTION 'Acceptance attempt already completed'; END IF;
 SELECT expires_at INTO expiry FROM eshop.waitlist_offers WHERE id=a.offer_id FOR UPDATE;
 PERFORM public.cancel_order_email_intents(p_order);
 PERFORM public.internal_storno_tickets_221(a.ticket_ids);
 DELETE FROM eshop.order_product_ticket WHERE "order"=a.target_order_id AND ticket=ANY(a.ticket_ids);
 IF a.conversion='in_place' THEN
  -- The restored order may be accepted again with a new confirmation payload.
  -- Keep the cancelled attempt immutable and allocate a new email identity once.
  UPDATE eshop.orders SET state='waitlisted',price=NULL,payment_info=NULL,data=a.previous_order_data->'data',
   email_payment_version=email_payment_version+1,updated_at=clock_timestamp() WHERE id=a.target_order_id;
 ELSE
  UPDATE eshop.orders SET state='storno',price=0,payment_info=NULL,updated_at=clock_timestamp() WHERE id=a.target_order_id;
 END IF;
 -- Only the selected tickets are fenced by the preparing target. Never restore
 -- unselected/displaced answers or resurrect a concurrently withdrawn remainder.
 FOR p IN SELECT * FROM jsonb_array_elements(a.previous_tickets) LOOP
  IF NOT (p->>'id')::bigint=ANY(a.ticket_ids) THEN CONTINUE; END IF;
  UPDATE eshop.tickets SET state=p->>'state',ticket_symbol=p->>'ticket_symbol',data=p->'data',note=p->>'note',
   note_hidden=p->>'note_hidden',waitlist_queue_at=(p->>'waitlist_queue_at')::timestamptz,updated_at=clock_timestamp() WHERE id=(p->>'id')::bigint;
  IF p->>'room_sex' IS NULL THEN
   DELETE FROM eshop.ticket_room_preferences WHERE ticket=(p->>'id')::bigint;
  ELSE
   INSERT INTO eshop.ticket_room_preferences(ticket,sex) VALUES ((p->>'id')::bigint,p->>'room_sex')
   ON CONFLICT(ticket) DO UPDATE SET sex=excluded.sex;
  END IF;
 END LOOP;
 INSERT INTO eshop.order_product_ticket SELECT * FROM jsonb_populate_recordset(NULL::eshop.order_product_ticket,a.previous_links);
 UPDATE eshop.waitlist_offer_slots SET outcome='accepted' WHERE id=ANY(a.slot_ids);
 FOR s IN SELECT * FROM jsonb_array_elements(a.previous_slots) LOOP
  original_id:=(s->>'ticket_id')::bigint;
  SELECT * INTO STRICT original_ticket FROM eshop.tickets WHERE id=original_id FOR UPDATE;
  restored_outcome:=CASE
   WHEN original_ticket.state<>'waitlisted' OR NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=original_id AND x."order"=a.source_order_id)
    OR EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots other WHERE other.ticket_id=original_id AND other.outcome='pending' AND NOT other.id=ANY(a.slot_ids)) THEN 'cancelled'
   WHEN EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots other JOIN eshop.waitlist_offers ow ON ow.id=other.offer_id
     WHERE other.ticket_id=original_id AND other.outcome IN ('declined','cancelled')
     AND ow.created_at>(SELECT created_at FROM eshop.waitlist_offers WHERE id=a.offer_id)) THEN 'cancelled'
   WHEN expiry<=clock_timestamp() THEN 'expired' ELSE 'pending' END;
  UPDATE eshop.waitlist_offer_slots SET ticket_id=original_id,outcome=restored_outcome,resulting_order_id=NULL,updated_at=clock_timestamp() WHERE id=(s->>'id')::uuid;
  IF restored_outcome='expired' AND original_ticket.state='waitlisted' THEN
   UPDATE eshop.tickets SET waitlist_queue_at=clock_timestamp(),updated_at=clock_timestamp() WHERE id=original_id;
  END IF;
 END LOOP;
 UPDATE eshop.waitlist_acceptance_attempts SET state='aborted',updated_at=clock_timestamp() WHERE command_id=p_command;
 UPDATE public.forms SET capacity_revision=capacity_revision+1 WHERE id=(SELECT form FROM eshop.orders WHERE id=a.source_order_id);
 INSERT INTO eshop.orders_history("order",state,data) VALUES(a.source_order_id,'waitlisted',jsonb_build_object('action','acceptance_aborted','commandId',p_command,'targetOrderId',a.target_order_id));
 PERFORM public.notification_center_order_capacity_internal(a.source_order_id);
 PERFORM public.notification_center_order_state_internal(p_order);
 RETURN true;
END $$;
CREATE OR REPLACE FUNCTION public.expire_waitlist_offers(p_batch_size integer DEFAULT 100)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE f bigint; affected integer:=0; n integer; occ bigint; impacts jsonb;
BEGIN
 PERFORM public.require_client_sync_service_role_v1();
 PERFORM public.cleanup_order_overview_sources_internal(p_batch_size);
 IF p_batch_size NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'Invalid expiry batch'; END IF;
 FOR f IN SELECT DISTINCT form_id FROM eshop.waitlist_offers w WHERE expires_at<=clock_timestamp() AND EXISTS
  (SELECT 1 FROM eshop.waitlist_offer_slots s WHERE s.offer_id=w.id AND outcome='pending') ORDER BY form_id LIMIT p_batch_size LOOP
  PERFORM 1 FROM public.forms WHERE id=f FOR UPDATE;
  PERFORM 1 FROM eshop.orders WHERE form=f ORDER BY id FOR UPDATE;
  n:=public.expire_waitlist_form_internal(f,clock_timestamp(),p_batch_size-affected); affected:=affected+n;
  IF n>0 THEN
   SELECT occasion INTO occ FROM public.forms WHERE id=f;
   SELECT coalesce(jsonb_agg(jsonb_build_object('component',component,'userId',ou."user")),'[]') INTO impacts
    FROM public.occasion_users ou CROSS JOIN unnest(ARRAY['private_profile','private_inventory']) component WHERE ou.occasion=occ;
   PERFORM public.record_client_sync_commit_v1(occ,'inventory.waitlist.expire','inventory',
    jsonb_build_array(jsonb_build_object('entityType','form','entityId',f,'operation','update','safeLabel','Offer expiry',
    'changedFields',jsonb_build_array('capacity','waitlistSummary'))),'{}',impacts,'[]','service',NULL);
  END IF;
  EXIT WHEN affected>=p_batch_size;
 END LOOP;
 RETURN jsonb_build_object('expiredSlots',affected);
END $$;
REVOKE ALL ON FUNCTION public.abort_waitlist_acceptance_internal(bigint,uuid),public.expire_waitlist_offers(integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.expire_waitlist_offers(integer) TO service_role;
