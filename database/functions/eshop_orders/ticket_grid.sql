-- Only get_orders calls this projection, after resolving and authorizing the
-- occasion. The ticket grid uses the payment deadline to display expired rows.
CREATE OR REPLACE FUNCTION public.ticket_grid_orders_internal(p_occasion_id bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
WITH selected_orders AS MATERIALIZED (
    SELECT id, order_symbol, order_sequence, created_at, state, currency_code, payment_info, data
    FROM eshop.orders WHERE occasion = p_occasion_id
), items AS MATERIALIZED (
    SELECT x.id, x."order", x.ticket, x.product
    FROM eshop.order_product_ticket x JOIN selected_orders o ON o.id = x."order"
    WHERE x.ticket IS NOT NULL
), allocations AS MATERIALIZED (
    -- Match order_tickets_with_seating_bulk_internal precedence without
    -- expanding seated blueprint nodes or generating printable seat labels.
    SELECT x."order", x.ticket, x.product,
        CASE WHEN s.blueprint IS NOT NULL THEN false
             WHEN public.order_standing_spot_metadata_internal(s.id) IS NOT NULL THEN true
        END AS standing
    FROM items x JOIN eshop.spots s ON s.order_product_ticket = x.id
    WHERE s.occasion = p_occasion_id
), assignments AS (
    SELECT "order", ticket, product, bool_and(standing) AS standing
    FROM allocations GROUP BY "order", ticket, product
), snapshots AS MATERIALIZED (
    SELECT o.id AS order_id, t.ordinal, (t.value->>'id')::bigint AS ticket_id,
        t.value->'products' AS products
    FROM selected_orders o
    CROSS JOIN LATERAL jsonb_array_elements(o.data->'tickets') WITH ORDINALITY t(value, ordinal)
), ticket_rows AS (
    SELECT t.order_id, t.ordinal, jsonb_build_object(
        'id', t.ticket_id,
        'products', coalesce(jsonb_agg(jsonb_build_object(
            'price', p.value->'price',
            'is_standing', coalesce(a.standing, p.value->'is_standing' = 'true'::jsonb, false)
        ) ORDER BY p.ordinal) FILTER (WHERE p.ordinal IS NOT NULL), '[]')
    ) AS snapshot
    FROM snapshots t
    LEFT JOIN LATERAL jsonb_array_elements(t.products) WITH ORDINALITY p(value, ordinal) ON true
    LEFT JOIN assignments a ON a."order" = t.order_id AND a.ticket = t.ticket_id
        AND a.product = (p.value->>'id')::bigint
    GROUP BY t.order_id, t.ordinal, t.ticket_id
), sold AS (
    SELECT order_id, jsonb_agg(snapshot ORDER BY ordinal) AS tickets
    FROM ticket_rows GROUP BY order_id
)
SELECT jsonb_build_object(
    'orders', coalesce((SELECT jsonb_agg(jsonb_build_object(
        'id', o.id, 'order_symbol', o.order_symbol, 'order_sequence', o.order_sequence,
        'created_at', o.created_at, 'state', o.state, 'currency_code', o.currency_code,
        'payment_info', o.payment_info,
        'data', jsonb_build_object('name', o.data->'name', 'surname', o.data->'surname',
            'email', o.data->'email', 'tickets', coalesce(s.tickets, '[]'))
    )) FROM selected_orders o LEFT JOIN sold s ON s.order_id = o.id), '[]'),
    'order_product_ticket', coalesce((SELECT jsonb_agg(to_jsonb(x)) FROM items x), '[]'),
    'payment_info', coalesce((SELECT jsonb_agg(jsonb_build_object('id', pi.id, 'deadline', pi.deadline))
        FROM eshop.payment_info pi WHERE pi.id IN (SELECT payment_info FROM selected_orders)), '[]')
);
$$;
REVOKE ALL ON FUNCTION public.ticket_grid_orders_internal(bigint) FROM PUBLIC, anon, authenticated, service_role;
