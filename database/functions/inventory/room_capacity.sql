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
        '$[*] ? (@.code == "services" && @.is_enabled == true && @.room_rules_enabled == true &&
            (@.services_mode == "capacity_groups" || !exists(@.allow_accommodation) || @.allow_accommodation == null || @.allow_accommodation == true))'), false)
$$;

CREATE OR REPLACE FUNCTION public.room_rules_apply_to_pool_internal(p_pool bigint)
RETURNS boolean LANGUAGE sql STABLE SET search_path = public, extensions AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.inventory_pools p
        JOIN public.occasions o ON o.id = p.occasion
        WHERE p.id = p_pool
          AND public.room_rules_feature_enabled_internal(o.features)
          AND (p.type = 'accommodation' OR (coalesce(p.type, 'other') = 'other'
              AND jsonb_path_exists(o.features,
                '$[*] ? (@.code == "services" && @.services_mode == "capacity_groups")')))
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
        WITH linked_pools AS MATERIALIZED (
            SELECT DISTINCT c.inventory_pool
            FROM public.form_fields f
            JOIN eshop.products p ON p.product_type = f.product_type AND NOT p.is_hidden
            JOIN eshop.product_inventory_contexts pic ON pic.product = p.id AND pic.quantity > 0
            JOIN public.inventory_contexts c ON c.id = pic.inventory_context
            WHERE f.form = p_form AND NOT f.is_hidden
        )
        SELECT 1 FROM linked_pools WHERE public.room_rules_apply_to_pool_internal(inventory_pool)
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
