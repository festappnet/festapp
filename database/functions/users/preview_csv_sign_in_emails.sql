-- Only occasion managers may request allocations, and the response contains
-- proposed new addresses in input order without disclosing any existing UUID.
CREATE OR REPLACE FUNCTION public.preview_csv_sign_in_emails_v1(p_occasion bigint, p_emails text[])
RETURNS text[] LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
    v_org bigint;
    v_email text;
    v_allocated text[] := '{}';
    v_input text[];
    v_index integer;
BEGIN
    IF NOT public.get_can_manage_occasion_users(p_occasion) THEN
        RAISE insufficient_privilege USING MESSAGE = 'NOT_AUTHORIZED';
    END IF;
    IF p_emails IS NULL OR cardinality(p_emails) > 10000 OR EXISTS (
        SELECT FROM unnest(p_emails) e WHERE e IS NULL OR length(e) > 254
          OR e !~ '^[^[:space:]@]+@[^[:space:]@]+$'
    ) THEN
        RAISE invalid_parameter_value USING MESSAGE = 'INVALID_EMAIL';
    END IF;
    SELECT o.organization INTO STRICT v_org FROM public.occasions o WHERE o.id = p_occasion;
    -- The allocator takes this same lock. Keep one coherent preview for the batch.
    PERFORM pg_advisory_xact_lock(hashtextextended('user-sign-in-email:' || v_org::text, 0));
    v_input := ARRAY(SELECT lower(btrim(e)) FROM unnest(p_emails) e);
    FOR v_index IN 1..cardinality(v_input) LOOP
        v_email := v_input[v_index];
        -- Exact requests for a later entry must keep priority over generated +N.
        IF public.lookup_sign_in_email_internal(v_org,v_email,v_allocated)->>'status' <> 'absent' THEN
            v_email := public.allocate_user_sign_in_email(v_org,v_email,
                v_allocated || ARRAY(SELECT e FROM unnest(v_input) e WHERE e <> v_email AND strpos(split_part(e,'@',1),'+') > 0));
        END IF;
        v_allocated := array_append(v_allocated,v_email);
    END LOOP;
    RETURN v_allocated;
END
$$;
REVOKE ALL ON FUNCTION public.preview_csv_sign_in_emails_v1(bigint,text[]) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.preview_csv_sign_in_emails_v1(bigint,text[]) TO authenticated;
