-- Check each inventory pool linked to the form once during authoring.

-- SOURCE: inventory/room_capacity.sql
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
