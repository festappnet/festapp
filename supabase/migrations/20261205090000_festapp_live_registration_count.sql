-- Count active applications by order for events without ticketing.
SET LOCAL ROLE postgres;

-- SOURCE: eshop_orders/registration_products.sql
-- Only the ticket holder's own visible checkout fields can identify the registration.
CREATE OR REPLACE FUNCTION public.registration_ticket_display_name_internal(
    p_form bigint, p_answers jsonb, p_name_style text
) RETURNS text LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
    SELECT CASE p_name_style
        WHEN 'fullName' THEN public.get_waitlist_ticket_display_name_internal(p_form,p_answers,'{}')
        ELSE (
            SELECT string_agg(
                CASE WHEN p_name_style='initials' THEN upper(left(btrim(a.value#>>'{}'),1))||'.'
                     ELSE btrim(a.value#>>'{}') END,
                ' ' ORDER BY CASE f.type WHEN 'name' THEN 0 ELSE 1 END,f."order" NULLS LAST,f.id)
            FROM jsonb_array_elements(public.extract_ticket_answers_internal(p_form,p_answers)->'fields') field
            CROSS JOIN LATERAL jsonb_each(field) a
            JOIN public.form_fields f ON f.id::text=a.key
            WHERE (p_name_style='givenName' AND f.type='name'
                OR p_name_style='initials' AND f.type IN ('name','surname'))
              AND jsonb_typeof(a.value)='string' AND btrim(a.value#>>'{}')<>''
        )
    END;
$$;
REVOKE ALL ON FUNCTION public.registration_ticket_display_name_internal(bigint,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;

-- Checkout registrations, optionally annotated with an exact product match.
CREATE OR REPLACE FUNCTION public.get_operator_registration_products_v1(
    p_occasion bigint, p_organization bigint, p_unit bigint DEFAULT NULL,
    p_product bigint DEFAULT NULL, p_after bigint DEFAULT NULL, p_limit integer DEFAULT 100,
    p_registrations boolean DEFAULT false, p_name_style text DEFAULT 'hidden'
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
    page jsonb;
    next_cursor bigint;
    has_tickets boolean;
    list_registrations boolean := p_product IS NOT NULL OR coalesce(p_registrations,false);
BEGIN
    PERFORM public.check_operator_order_scope_internal_v1(p_occasion,p_organization,p_unit);
    IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_after < 1
        OR p_name_style IS NULL OR p_name_style NOT IN ('hidden','givenName','initials','fullName') THEN
        RAISE invalid_parameter_value USING MESSAGE='invalid registration product page';
    END IF;
    SELECT public.uses_ticket_terminology_internal(o.features) INTO STRICT has_tickets
    FROM public.occasions o WHERE o.id=p_occasion;
    IF NOT list_registrations THEN
        SELECT coalesce(jsonb_agg(to_jsonb(row_data) ORDER BY id),'[]') INTO page
        FROM (
            SELECT p.id, coalesce(nullif(btrim(p.title),''),'#'||p.id::text) AS title
            FROM eshop.products p
            WHERE p.occasion=p_occasion AND (p_after IS NULL OR p.id>p_after)
            ORDER BY p.id LIMIT p_limit+1
        ) row_data;
    ELSE
        IF p_product IS NOT NULL AND NOT EXISTS (SELECT 1 FROM eshop.products WHERE id=p_product AND occasion=p_occasion) THEN
            RAISE insufficient_privilege USING MESSAGE='product unavailable';
        END IF;
        IF p_registrations AND NOT has_tickets THEN
            WITH admitted AS MATERIALIZED (
                SELECT o.id,o.form
                FROM eshop.orders o
                WHERE o.occasion=p_occasion
                  AND coalesce(o.state,'') NOT IN ('stock','storno','waitlisted')
                  AND (p_after IS NULL OR o.id>p_after)
                ORDER BY o.id LIMIT p_limit+1
            ), active AS (
                SELECT i."order" AS order_id,bool_or(i.product=p_product) AS matched,
                    CASE WHEN p_name_style<>'hidden' THEN coalesce(
                        min(t.id) FILTER (WHERE i.product=p_product),min(t.id)
                    ) END AS name_ticket
                FROM admitted a
                JOIN eshop.order_product_ticket i ON i."order"=a.id
                JOIN eshop.tickets t ON t.id=i.ticket
                WHERE t.occasion=p_occasion AND coalesce(t.state,'') NOT IN ('stock','storno','waitlisted')
                  AND (p_product IS NOT NULL OR p_name_style<>'hidden')
                GROUP BY i."order"
            )
            SELECT coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
                'id',a.id,'selectedProduct',coalesce(active.matched,false),
                'displayName',CASE WHEN p_name_style<>'hidden' THEN (
                    SELECT public.registration_ticket_display_name_internal(a.form,t.data,p_name_style)
                    FROM eshop.tickets t WHERE t.id=active.name_ticket
                ) END
            )) ORDER BY a.id),'[]') INTO page
            FROM admitted a
            LEFT JOIN active ON active.order_id=a.id;
        ELSE
            WITH admitted AS MATERIALIZED (
                SELECT t.id, bool_or(i.product=p_product) AS matched,
                    CASE WHEN min(o.form)=max(o.form) THEN min(o.form) END AS form
                FROM eshop.order_product_ticket i
                JOIN eshop.tickets t ON t.id=i.ticket
                JOIN eshop.orders o ON o.id=i."order"
                WHERE (p_registrations OR p_product IS NULL OR i.product=p_product)
                  AND t.occasion=p_occasion AND o.occasion=p_occasion
                  AND coalesce(t.state,'') NOT IN ('stock','storno','waitlisted')
                  AND coalesce(o.state,'') NOT IN ('stock','storno','waitlisted')
                  AND (p_after IS NULL OR t.id>p_after)
                GROUP BY t.id ORDER BY t.id LIMIT p_limit+1
            )
            SELECT coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
                'id',a.id,'selectedProduct',CASE WHEN p_registrations THEN coalesce(a.matched,false) END,
                'displayName',CASE WHEN p_name_style<>'hidden' THEN (
                    SELECT public.registration_ticket_display_name_internal(a.form,t.data,p_name_style)
                    FROM eshop.tickets t WHERE t.id=a.id
                ) END
            )) ORDER BY a.id),'[]') INTO page FROM admitted a;
        END IF;
    END IF;
    IF jsonb_array_length(page)>p_limit THEN
        page:=page-p_limit;
        next_cursor:=(page->-1->>'id')::bigint;
    END IF;
    RETURN jsonb_build_object('occasionId',p_occasion,'hasTickets',has_tickets,'nextCursor',next_cursor,
        'products',CASE WHEN NOT list_registrations THEN page ELSE '[]'::jsonb END,
        'selections',CASE WHEN list_registrations THEN page ELSE '[]'::jsonb END);
END $$;
REVOKE ALL ON FUNCTION public.get_operator_registration_products_v1(bigint,bigint,bigint,bigint,bigint,integer,boolean,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_operator_registration_products_v1(bigint,bigint,bigint,bigint,bigint,integer,boolean,text) TO authenticated;
