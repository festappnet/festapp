CREATE OR REPLACE FUNCTION public.can_read_public_program_scope_internal(p_occasion bigint)
RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = public, extensions
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.occasions o
        WHERE o.id = p_occasion
          AND (NOT public.is_demo_occasion(o.id) OR public.can_read_demo_occasion(o.id) IS TRUE)
          AND (
              (o.is_open IS TRUE AND o.is_hidden IS FALSE)
              OR public.can_read_occasion_editor_data(o.id) IS TRUE
              OR EXISTS (
                  SELECT 1 FROM public.occasion_users member
                  WHERE member.occasion = o.id AND member."user" = auth.uid()
              )
          )
    );
$$;
REVOKE ALL ON FUNCTION public.can_read_public_program_scope_internal(bigint)
FROM PUBLIC, anon, authenticated, service_role;

DROP POLICY IF EXISTS "Enable select for all" ON public.speakers;
DROP POLICY IF EXISTS "Enable select for all" ON public.speaker_topics;
DROP POLICY IF EXISTS "Enable select for all" ON public.speaker_topic_links;
DROP POLICY IF EXISTS "Enable select for all" ON public.event_speakers;

REVOKE SELECT ON TABLE public.speakers, public.speaker_topics,
    public.speaker_topic_links, public.event_speakers FROM PUBLIC, anon, authenticated;
