CREATE TABLE IF NOT EXISTS eshop.ticket_room_preferences (
    ticket bigint PRIMARY KEY REFERENCES eshop.tickets(id) ON DELETE CASCADE,
    sex text NOT NULL CHECK (sex IN ('male', 'female'))
);
ALTER TABLE eshop.ticket_room_preferences ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.ticket_room_preferences FROM PUBLIC, anon, authenticated, service_role;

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

-- Read-only evaluation against the current context. Fixed spots consume a
-- bed immediately. Every other occupied spot contributes to pending demand.
CREATE OR REPLACE FUNCTION public.room_context_error_internal(
    p_context bigint, p_extra_men bigint DEFAULT 0, p_extra_women bigint DEFAULT 0)
RETURNS text LANGUAGE plpgsql STABLE SET search_path = public, extensions AS $$
DECLARE
    v_pool bigint;
    v_men bigint;
    v_women bigint;
    v_men_beds bigint;
    v_women_beds bigint;
    v_mixed_beds bigint;
    v_exclusive integer[];
    v_missing boolean;
    v_conflict boolean;
BEGIN
    SELECT inventory_pool INTO v_pool FROM public.inventory_contexts WHERE id = p_context;
    IF NOT public.room_rules_apply_to_pool_internal(v_pool) THEN
        RETURN NULL;
    END IF;

    WITH occupied AS MATERIALIZED (
        SELECT coalesce(rs.resource, s.resource) AS room,
               coalesce(pref.sex, public.room_ticket_answer_internal(o.form, t.data)) AS sex
        FROM eshop.spots s
        LEFT JOIN public.resource_slots rs ON rs.id = s.resource_slot
        LEFT JOIN eshop.order_product_ticket opt ON opt.id = s.order_product_ticket
        LEFT JOIN eshop.orders o ON o.id = opt."order"
        LEFT JOIN eshop.tickets t ON t.id = opt.ticket
        LEFT JOIN eshop.ticket_room_preferences pref ON pref.ticket = opt.ticket
        WHERE s.inventory_context = p_context
          AND (s.order_product_ticket IS NOT NULL OR
               (s.secret IS NOT NULL AND s.secret_expiration_time > statement_timestamp()))
    ), occupancy AS (
        SELECT room, count(*) AS used,
               count(*) FILTER (WHERE sex = 'male') AS men,
               count(*) FILTER (WHERE sex = 'female') AS women,
               count(*) FILTER (WHERE sex IS NULL) AS unknown
        FROM occupied GROUP BY room
    ), rooms AS (
        SELECT r.id, coalesce(r.booking_rules->>'room_occupancy_mode', 'exclusive') AS mode,
               r.capacity - coalesce(o.used, 0) AS remaining,
               coalesce(o.men, 0) AS men, coalesce(o.women, 0) AS women,
               coalesce(o.unknown, 0) AS unknown
        FROM public.resources r LEFT JOIN occupancy o ON o.room = r.id
        WHERE r.inventory_pool = v_pool
    )
    SELECT
        (SELECT coalesce(sum(o.men), 0) FROM occupancy o WHERE o.room IS NULL) + p_extra_men,
        (SELECT coalesce(sum(o.women), 0) FROM occupancy o WHERE o.room IS NULL) + p_extra_women,
        coalesce(sum(remaining) FILTER (WHERE mode = 'men_only' OR (mode = 'exclusive' AND men > 0)), 0),
        coalesce(sum(remaining) FILTER (WHERE mode = 'women_only' OR (mode = 'exclusive' AND women > 0)), 0),
        coalesce(sum(remaining) FILTER (WHERE mode = 'mixed'), 0),
        coalesce(array_agg(remaining::integer ORDER BY remaining DESC)
            FILTER (WHERE mode = 'exclusive' AND men = 0 AND women = 0 AND remaining > 0), '{}'),
        coalesce(bool_or(unknown > 0 AND mode <> 'mixed'), false)
            OR EXISTS (SELECT 1 FROM occupancy WHERE room IS NULL AND unknown > 0),
        coalesce(bool_or(remaining < 0 OR (mode = 'men_only' AND women > 0) OR (mode = 'women_only' AND men > 0)
                    OR (mode = 'exclusive' AND men > 0 AND women > 0)), false)
            OR EXISTS (SELECT 1 FROM occupancy o WHERE o.room IS NOT NULL AND NOT EXISTS (SELECT 1 FROM rooms r WHERE r.id = o.room))
    INTO v_men, v_women, v_men_beds, v_women_beds, v_mixed_beds, v_exclusive, v_missing, v_conflict
    FROM rooms;

    IF v_missing THEN
        RETURN 'ROOM_SEX_REQUIRED';
    END IF;
    IF v_conflict OR NOT public.room_capacity_fits_internal(
        v_men, v_women, v_men_beds, v_women_beds, v_mixed_beds, v_exclusive)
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
    SELECT NOT EXISTS (SELECT 1 FROM room_contexts WHERE public.room_context_error_internal(id, quantity, 0) IS NOT NULL)
        OR NOT EXISTS (SELECT 1 FROM room_contexts WHERE public.room_context_error_internal(id, 0, quantity) IS NOT NULL)
$$;

REVOKE ALL ON FUNCTION public.room_product_can_fit_internal(bigint)
    FROM PUBLIC, anon, authenticated, service_role;
