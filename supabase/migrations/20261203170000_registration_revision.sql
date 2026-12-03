-- Read the committed change revision for a single authorized occasion.
SET LOCAL ROLE postgres;

-- SOURCE: eshop_orders/registration_revision.sql
-- Compare the current, committed registration view without reading customer rows.
CREATE OR REPLACE FUNCTION public.get_operator_registration_revision_v1(
    p_occasion bigint, p_organization bigint, p_unit bigint
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
    ticket_mode boolean;
    orders_allowed boolean;
    people_allowed boolean;
    forms_allowed boolean;
    commit_ids jsonb;
    form_revisions jsonb;
BEGIN
    SELECT public.uses_ticket_terminology_internal(o.features) INTO ticket_mode
    FROM public.occasions o
    JOIN public.user_info ui ON ui.id=auth.uid() AND ui.organization=o.organization
    WHERE o.id=p_occasion AND o.organization=p_organization AND (p_unit IS NULL OR o.unit=p_unit);
    IF NOT FOUND THEN
        RAISE insufficient_privilege USING MESSAGE='registration context unavailable';
    END IF;

    orders_allowed:=coalesce(public.can_read_orders(p_occasion),false);
    people_allowed:=coalesce(public.can_manage_occasion_participants(p_occasion),false);
    forms_allowed:=coalesce(public.can_read_form_catalog(p_occasion),false);
    IF NOT (orders_allowed OR people_allowed OR forms_allowed) THEN
        RAISE insufficient_privilege USING MESSAGE='registration context unavailable';
    END IF;

    -- The existing keyset index bounds this lookup even for long-lived events.
    -- More than one commit is retained here to catch transactions finishing out of order.
    WITH recent AS MATERIALIZED (
        SELECT c.commit_id,c.occurred_at
        FROM public.client_commits c
        WHERE c.occasion=p_occasion
        ORDER BY c.occurred_at DESC,c.commit_id DESC
        LIMIT 32
    )
    SELECT coalesce(jsonb_agg(c.commit_id ORDER BY c.occurred_at,c.commit_id),'[]') INTO commit_ids
    FROM recent c
    WHERE EXISTS (
        SELECT 1 FROM public.client_commit_items i WHERE i.commit_id=c.commit_id AND (
            (orders_allowed AND i.entity_type IN ('order','ticket','ticket_products','product','product_type','form'))
            OR (people_allowed AND i.entity_type IN ('occasion_user','ticket','order'))
            OR (forms_allowed AND i.entity_type IN ('form','inventory_pool','inventory_resource'))
        )
    );

    IF forms_allowed THEN
        SELECT coalesce(jsonb_agg(jsonb_build_array(f.id,f.capacity_revision) ORDER BY f.id),'[]') INTO form_revisions
        FROM public.forms f WHERE f.occasion=p_occasion;
    END IF;

    RETURN jsonb_build_object('occasionId',p_occasion,'revision',encode(extensions.digest(
        jsonb_build_array(p_occasion,ticket_mode,orders_allowed,people_allowed,forms_allowed,commit_ids,form_revisions)::text,
        'sha256'),'hex'));
END $$;
REVOKE ALL ON FUNCTION public.get_operator_registration_revision_v1(bigint,bigint,bigint) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_operator_registration_revision_v1(bigint,bigint,bigint) TO authenticated;
