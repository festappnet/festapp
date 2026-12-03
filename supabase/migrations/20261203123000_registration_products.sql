-- Read the scoped product catalogue and anonymous admitted tickets.
SET LOCAL ROLE postgres;

-- SOURCE: eshop_orders/registration_products.sql
-- Anonymous ticket membership by product, independent of price or payment method.
CREATE OR REPLACE FUNCTION public.get_operator_registration_products_v1(
    p_occasion bigint, p_organization bigint, p_unit bigint DEFAULT NULL,
    p_product bigint DEFAULT NULL, p_after bigint DEFAULT NULL, p_limit integer DEFAULT 100
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
    page jsonb;
    next_cursor bigint;
BEGIN
    PERFORM public.check_operator_order_scope_internal_v1(p_occasion,p_organization,p_unit);
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_after < 1 THEN
        RAISE invalid_parameter_value USING MESSAGE='invalid registration product page';
    END IF;
    IF p_product IS NULL THEN
        SELECT coalesce(jsonb_agg(to_jsonb(row_data) ORDER BY id),'[]') INTO page
        FROM (
            SELECT p.id, coalesce(nullif(btrim(p.title),''),'#'||p.id::text) AS title
            FROM eshop.products p
            WHERE p.occasion=p_occasion AND (p_after IS NULL OR p.id>p_after)
            ORDER BY p.id LIMIT p_limit+1
        ) row_data;
    ELSE
        IF NOT EXISTS (SELECT 1 FROM eshop.products WHERE id=p_product AND occasion=p_occasion) THEN
            RAISE insufficient_privilege USING MESSAGE='product unavailable';
        END IF;
        SELECT coalesce(jsonb_agg(to_jsonb(row_data) ORDER BY id),'[]') INTO page
        FROM (
            SELECT DISTINCT t.id FROM eshop.order_product_ticket i
            JOIN eshop.tickets t ON t.id=i.ticket
            JOIN eshop.orders o ON o.id=i."order"
            WHERE i.product=p_product AND t.occasion=p_occasion AND o.occasion=p_occasion
              AND coalesce(t.state,'') NOT IN ('stock','storno','waitlisted')
              AND coalesce(o.state,'') NOT IN ('stock','storno','waitlisted')
              AND (p_after IS NULL OR t.id>p_after)
            ORDER BY t.id LIMIT p_limit+1
        ) row_data;
    END IF;
    IF jsonb_array_length(page)>p_limit THEN
        page:=page-p_limit;
        next_cursor:=(page->-1->>'id')::bigint;
    END IF;
    RETURN jsonb_build_object('occasionId',p_occasion,'nextCursor',next_cursor,
        'products',CASE WHEN p_product IS NULL THEN page ELSE '[]'::jsonb END,
        'selections',CASE WHEN p_product IS NOT NULL THEN page ELSE '[]'::jsonb END);
END $$;
REVOKE ALL ON FUNCTION public.get_operator_registration_products_v1(bigint,bigint,bigint,bigint,bigint,integer) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_operator_registration_products_v1(bigint,bigint,bigint,bigint,bigint,integer) TO authenticated;
