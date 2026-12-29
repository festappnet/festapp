CREATE OR REPLACE FUNCTION public.provision_registration_organizer_unit_v1(
    p_user uuid, p_organization bigint, p_email text, p_title text
)
RETURNS void
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
    v_unit bigint;
BEGIN
    IF NOT EXISTS (
        SELECT FROM public.organizations
        WHERE id = p_organization
          AND data->'IS_REGISTRATION_UNIT_CREATION_ENABLED' = 'true'::jsonb
          AND data->>'IS_UNIT_CREATION_ENABLED' = 'true'
    ) THEN
        RETURN;
    END IF;

    PERFORM public.admit_unit_creation_v1(p_user, p_organization);

    INSERT INTO public.units (title, organization, data)
    VALUES (
        coalesce(nullif(btrim(p_title), ''), 'Moje akce'),
        p_organization,
        jsonb_build_object('reply_to', lower(btrim(p_email)), 'timezone', 'Europe/Prague')
    )
    RETURNING id INTO v_unit;

    INSERT INTO public.unit_users (unit, "user", is_manager, is_editor, is_editor_view)
    VALUES (v_unit, p_user, true, true, true);
END;
$$;

REVOKE ALL ON FUNCTION public.provision_registration_organizer_unit_v1(uuid,bigint,text,text)
    FROM PUBLIC, anon, authenticated, service_role;
