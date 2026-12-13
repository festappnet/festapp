-- Scope program reads and restrict legacy editor RPCs.

-- SOURCE: speakers/read_access.sql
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

-- SOURCE: eshop_orders/get_scan_code.sql
CREATE OR REPLACE FUNCTION public.get_scan_code(
    occasion_link TEXT
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    occasion_id BIGINT;
    current_scan_code TEXT;
BEGIN
    -- 1. Retrieve occasion_id using occasion_link
    SELECT id
    INTO occasion_id
    FROM public.occasions
    WHERE id = public.resolve_occasion_link_internal(occasion_link);

    -- 2. Check if occasion_link is valid
    IF occasion_id IS NULL THEN
        RETURN jsonb_build_object(
            'code', 404,
            'message', 'Occasion link does not exist.'
        );
    END IF;

    -- 3. Verify if the user is an editor on the occasion
    IF public.can_read_orders(occasion_id) IS NOT TRUE THEN
        RETURN jsonb_build_object(
            'code', 403,
            'message', 'User is not authorized to view scan code for this occasion.'
        );
    END IF;

    -- 4. Retrieve the scan_code from the occasions_hidden table via the foreign key
    SELECT oh.secret
    INTO current_scan_code
    FROM public.occasions_hidden oh
    JOIN public.occasions o ON o.occasion_hidden = oh.id
    WHERE o.id = occasion_id
    LIMIT 1;

    -- 4.a. Handle case where scan_code is not found
    IF current_scan_code IS NULL THEN
        RETURN jsonb_build_object(
            'code', 404,
            'message', 'Scan code not found for the specified occasion.'
        );
    END IF;

    -- 5. Return the scan_code
    RETURN jsonb_build_object(
        'code', 200,
        'message', 'Scan code retrieved successfully.',
        'scan_code', current_scan_code
    );

EXCEPTION
    WHEN OTHERS THEN
        -- Handle any unexpected exceptions
        RETURN jsonb_build_object(
            'code', 500,
            'message', 'An unexpected error occurred.'
        );
END;
$$;
REVOKE ALL ON FUNCTION public.get_scan_code(text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_scan_code(text) TO authenticated, service_role;

-- SOURCE: speakers/get_speakers.sql
CREATE OR REPLACE FUNCTION public.get_speakers(
    p_occasion            BIGINT,
    p_include_description BOOLEAN DEFAULT FALSE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    speakersData      JSONB;
    topicsData        JSONB;
    topicLinksData    JSONB;
    eventSpeakersData JSONB;
BEGIN
    IF NOT public.can_read_public_program_scope_internal(p_occasion) THEN
        RETURN jsonb_build_object('code', 404);
    END IF;

    -- (a) visible speakers, description only on request (payload size)
    SELECT jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
        'id',          s.id,
        'title',       s.title,
        'subtitle',    s.subtitle,
        'description', CASE WHEN p_include_description THEN s.description ELSE NULL END,
        'image',       s.image,
        'order',       s."order",
        'updated_at',  s.updated_at
    )) ORDER BY s."order", s.title)
    INTO speakersData
    FROM public.speakers s
    WHERE s.occasion = p_occasion
      AND s.is_hidden = FALSE;

    -- (b) visible topic catalog
    SELECT jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
        'id',    t.id,
        'title', t.title,
        'order', t."order"
    )) ORDER BY t."order", t.title)
    INTO topicsData
    FROM public.speaker_topics t
    WHERE t.occasion = p_occasion
      AND t.is_hidden = FALSE;

    -- (c) competence links restricted to visible speakers and topics
    SELECT jsonb_agg(jsonb_build_object(
        'speaker', stl.speaker,
        'topic',   stl.topic
    ))
    INTO topicLinksData
    FROM public.speaker_topic_links stl
    JOIN public.speakers s ON s.id = stl.speaker
    JOIN public.speaker_topics t ON t.id = stl.topic
    WHERE s.occasion = p_occasion AND s.is_hidden = FALSE
      AND t.occasion = p_occasion AND t.is_hidden = FALSE;

    -- (d) event links restricted to visible speakers and non-hidden events
    SELECT jsonb_agg(jsonb_build_object(
        'event',   es.event,
        'speaker', es.speaker
    ))
    INTO eventSpeakersData
    FROM public.event_speakers es
    JOIN public.speakers s ON s.id = es.speaker
    JOIN public.events e ON e.id = es.event
    WHERE s.occasion = p_occasion AND s.is_hidden = FALSE
      AND e.occasion = p_occasion AND e.is_hidden = FALSE;

    RETURN jsonb_build_object(
      'code', 200,
      'data', jsonb_build_object(
        'speakers',            COALESCE(speakersData,      '[]'::jsonb),
        'speaker_topics',      COALESCE(topicsData,        '[]'::jsonb),
        'speaker_topic_links', COALESCE(topicLinksData,    '[]'::jsonb),
        'event_speakers',      COALESCE(eventSpeakersData, '[]'::jsonb)
      )
    );
END;
$$;
REVOKE ALL ON FUNCTION public.get_speakers(bigint, boolean) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_speakers(bigint, boolean) TO anon, authenticated, service_role;

-- SOURCE: speakers/get_speakers_for_edit.sql
CREATE OR REPLACE FUNCTION public.get_speakers_for_edit(p_occasion BIGINT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_speakers JSONB;
    v_topics   JSONB;
BEGIN
    -- Admin read: all speakers and topics, including hidden.
    IF public.can_read_speakers_editor(p_occasion) IS NOT TRUE THEN
        RETURN jsonb_build_object('code', 403);
    END IF;

    -- Speakers (all columns) + competence topic ids + linked events with
    -- occupancy. Ordered by "order", title.
    SELECT COALESCE(jsonb_agg(q.sp ORDER BY q.sp_order, q.sp_title), '[]'::jsonb)
    INTO v_speakers
    FROM (
        SELECT
            to_jsonb(s) || jsonb_build_object(
                'topics', COALESCE((
                    SELECT jsonb_agg(stl.topic ORDER BY stl.topic)
                    FROM public.speaker_topic_links stl
                    JOIN public.speaker_topics t ON t.id = stl.topic AND t.occasion = s.occasion
                    WHERE stl.speaker = s.id
                ), '[]'::jsonb),
                'events', COALESCE((
                    SELECT jsonb_agg(jsonb_build_object(
                        'id',                 e.id,
                        'title',              e.title,
                        'start_time',         e.start_time,
                        'end_time',           e.end_time,
                        'max_participants',   e.max_participants,
                        'occupied',           (SELECT count(*) FROM public.event_users eu WHERE eu.event = e.id),
                        'is_counseling_slot', COALESCE((e.data->>'is_counseling_slot')::boolean, FALSE)
                    ) ORDER BY e.start_time)
                    FROM public.event_speakers es
                    JOIN public.events e ON e.id = es.event
                    WHERE es.speaker = s.id AND e.occasion = s.occasion
                ), '[]'::jsonb)
            ) AS sp,
            s."order" AS sp_order,
            s.title   AS sp_title
        FROM public.speakers s
        WHERE s.occasion = p_occasion
    ) q;

    -- Full topic catalog, including hidden.
    SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY t."order", t.title), '[]'::jsonb)
    INTO v_topics
    FROM public.speaker_topics t
    WHERE t.occasion = p_occasion;

    RETURN jsonb_build_object(
        'code', 200,
        'data', jsonb_build_object(
            'speakers',       v_speakers,
            'speaker_topics', v_topics
        )
    );
END;
$$;
REVOKE ALL ON FUNCTION public.get_speakers_for_edit(bigint) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_speakers_for_edit(bigint) TO authenticated, service_role;

-- SOURCE: speakers/get_speakers_editor_bundle_v1.sql
CREATE OR REPLACE FUNCTION public.get_speakers_editor_bundle_v1(p_occasion bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path = public, extensions
AS $function$
DECLARE v_speakers jsonb; v_topics jsonb;
BEGIN
  IF public.can_read_speakers_editor(p_occasion) IS NOT TRUE THEN
    RAISE insufficient_privilege USING MESSAGE='occasion editor view required';
  END IF;
  SELECT COALESCE(jsonb_agg(q.value ORDER BY q.sort_order,q.sort_title),'[]'::jsonb)
    INTO v_speakers FROM (
    SELECT s."order" sort_order,s.title sort_title,
      to_jsonb(s)||jsonb_build_object(
        'aggregate_version',COALESCE(v.version,0),
        'topics',COALESCE((SELECT jsonb_agg(l.topic ORDER BY l.topic)
          FROM public.speaker_topic_links l JOIN public.speaker_topics t
            ON t.id=l.topic AND t.occasion=s.occasion WHERE l.speaker=s.id),'[]'::jsonb),
        'events',COALESCE((SELECT jsonb_agg(jsonb_build_object(
          'id',e.id,'title',e.title,'start_time',e.start_time,
          'end_time',e.end_time,'max_participants',e.max_participants,
          'occupied',(SELECT count(*) FROM public.event_users eu WHERE eu.event=e.id),
          'is_counseling_slot',COALESCE((e.data->>'is_counseling_slot')::boolean,false),
          'aggregate_version',COALESCE(ev.version,0)) ORDER BY e.start_time,e.id)
          FROM public.event_speakers es JOIN public.events e ON e.id=es.event
          LEFT JOIN public.client_aggregate_versions ev ON ev.aggregate_type='event'
            AND ev.scope_type='occasion' AND ev.scope_id=p_occasion
            AND ev.aggregate_id=e.id::text WHERE es.speaker=s.id AND e.occasion=s.occasion),'[]'::jsonb)
      ) value
    FROM public.speakers s LEFT JOIN public.client_aggregate_versions v
      ON v.aggregate_type='speaker' AND v.scope_type='occasion'
      AND v.scope_id=p_occasion AND v.aggregate_id=s.id::text
    WHERE s.occasion=p_occasion
  ) q;
  SELECT COALESCE(jsonb_agg(to_jsonb(t)||jsonb_build_object(
      'aggregate_version',COALESCE(v.version,0)) ORDER BY t."order",t.title,t.id),
      '[]'::jsonb) INTO v_topics
  FROM public.speaker_topics t LEFT JOIN public.client_aggregate_versions v
    ON v.aggregate_type='speaker_topic' AND v.scope_type='occasion'
    AND v.scope_id=p_occasion AND v.aggregate_id=t.id::text
  WHERE t.occasion=p_occasion;
  RETURN jsonb_build_object('code',200,'data',jsonb_build_object(
    'speakers',v_speakers,'speaker_topics',v_topics));
END; $function$
;
REVOKE ALL ON FUNCTION public.get_speakers_editor_bundle_v1(p_occasion bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_speakers_editor_bundle_v1(p_occasion bigint) TO authenticated;
REVOKE ALL ON FUNCTION public.get_speakers_editor_bundle_v1(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_speakers_editor_bundle_v1(bigint) TO authenticated,service_role;

-- SOURCE: speakers/get_counseling_availability.sql
-- Counselors competent in a topic and their future slots. Optional [p_from,
-- p_to) window scopes the slots to the parent rozcestník event's day (the
-- client passes that event's day bounds in UTC); when both are NULL all future
-- slots are returned. Counselors with no slot in the window are omitted.
CREATE OR REPLACE FUNCTION public.get_counseling_availability(
    p_occasion BIGINT,
    p_topic    BIGINT,
    p_from     TIMESTAMPTZ DEFAULT NULL,
    p_to       TIMESTAMPTZ DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_uid        UUID := auth.uid();
    v_counselors JSONB;
BEGIN
    -- Feature gate.
    IF NOT public.can_read_public_program_scope_internal(p_occasion)
       OR NOT public.get_is_counseling_enabled_on_occasion(p_occasion) THEN
        RETURN jsonb_build_object('code', 404);
    END IF;

    -- The chosen topic must belong to the occasion and be visible.
    -- NOTE (decision R3): the topic is only a filter — it is never stored.
    IF NOT EXISTS (
        SELECT 1 FROM public.speaker_topics t
        WHERE t.id = p_topic AND t.occasion = p_occasion AND t.is_hidden = FALSE
    ) THEN
        RETURN jsonb_build_object('code', 404);
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id',       s.id,
            'title',    s.title,
            'subtitle', s.subtitle,
            'image',    s.image,
            'slots', COALESCE((
                SELECT jsonb_agg(jsonb_build_object(
                    'id',               e.id,
                    'start_time',       e.start_time,
                    'end_time',         e.end_time,
                    'place',            e.place,
                    'place_title',      (SELECT pl.title FROM public.places pl WHERE pl.id = e.place),
                    'max_participants', e.max_participants,
                    'occupied',         (SELECT count(*) FROM public.event_users eu WHERE eu.event = e.id),
                    'isSignedIn',       (v_uid IS NOT NULL AND EXISTS (
                                            SELECT 1 FROM public.event_users eu2
                                            WHERE eu2.event = e.id AND eu2."user" = v_uid))
                ) ORDER BY e.start_time)
                FROM public.event_speakers es
                JOIN public.events e ON e.id = es.event
                WHERE es.speaker = s.id
                  AND e.occasion = p_occasion
                  AND e.is_hidden IS FALSE
                  AND (e.data->>'is_counseling_slot')::boolean IS TRUE
                  AND e.end_time > (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')
                  AND (p_from IS NULL OR e.start_time >= p_from)
                  AND (p_to   IS NULL OR e.start_time <  p_to)
            ), '[]'::jsonb)
        ) ORDER BY s."order", s.title
    ), '[]'::jsonb)
    INTO v_counselors
    FROM public.speakers s
    JOIN public.speaker_topic_links stl ON stl.speaker = s.id AND stl.topic = p_topic
    WHERE s.occasion = p_occasion AND s.is_hidden = FALSE
      -- Only counselors who actually have a slot in the window.
      AND EXISTS (
          SELECT 1
          FROM public.event_speakers es
          JOIN public.events e ON e.id = es.event
          WHERE es.speaker = s.id
            AND e.occasion = p_occasion
            AND (e.data->>'is_counseling_slot')::boolean IS TRUE
            AND e.end_time > (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')
            AND (p_from IS NULL OR e.start_time >= p_from)
            AND (p_to   IS NULL OR e.start_time <  p_to)
      );

    RETURN jsonb_build_object(
        'code', 200,
        'data', jsonb_build_object('counselors', v_counselors)
    );
END;
$$;

-- SOURCE: speakers/get_counseling_topics_overview.sql
-- get_counseling_topics_overview — per-topic counseling availability for the
-- rozcestník. For each visible area it returns how many future counseling slots
-- exist and how many are still free (occupied < capacity) across the visible
-- counselors competent in that area. The optional [p_from, p_to) window scopes
-- the counts to the parent event's day (same bounds the client passes to
-- get_counseling_availability). The client uses free_future_slots to grey out
-- empty areas and to show the free count. Gated on the counseling feature.
CREATE OR REPLACE FUNCTION public.get_counseling_topics_overview(
    p_occasion BIGINT,
    p_from     TIMESTAMPTZ DEFAULT NULL,
    p_to       TIMESTAMPTZ DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_topics JSONB;
BEGIN
    IF NOT public.can_read_public_program_scope_internal(p_occasion)
       OR NOT public.get_is_counseling_enabled_on_occasion(p_occasion) THEN
        RETURN jsonb_build_object('code', 404);
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id',                 t.id,
            'title',              t.title,
            'order',              t."order",
            'total_future_slots', COALESCE(fs.total, 0),
            'free_future_slots',  COALESCE(fs.free, 0)
        ) ORDER BY t."order", t.title
    ), '[]'::jsonb)
    INTO v_topics
    FROM public.speaker_topics t
    LEFT JOIN LATERAL (
        SELECT
            count(*) AS total,
            count(*) FILTER (
                WHERE e.max_participants IS NULL
                   OR (SELECT count(*) FROM public.event_users eu WHERE eu.event = e.id) < e.max_participants
            ) AS free
        FROM public.events e
        WHERE e.occasion = p_occasion
          AND e.is_hidden IS FALSE
          AND (e.data->>'is_counseling_slot')::boolean IS TRUE
          AND e.end_time > (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')
          AND (p_from IS NULL OR e.start_time >= p_from)
          AND (p_to   IS NULL OR e.start_time <  p_to)
          AND EXISTS (
              SELECT 1
              FROM public.event_speakers es
              JOIN public.speakers s ON s.id = es.speaker
              JOIN public.speaker_topic_links stl ON stl.speaker = s.id
              WHERE es.event = e.id
                AND s.occasion = p_occasion
                AND s.is_hidden = FALSE
                AND stl.topic = t.id
          )
    ) fs ON TRUE
    WHERE t.occasion = p_occasion
      AND t.is_hidden = FALSE;

    RETURN jsonb_build_object(
        'code', 200,
        'data', jsonb_build_object('topics', v_topics)
    );
END;
$$;

-- SOURCE: others/search_occasion_content.sql
-- search_occasion_content — GlobalSearch backend across events / places /
-- information / news / speakers for an occasion.
--
-- Speakers/counselors are searchable by name, role (subtitle) and bio. Speakers
-- are a core concept (no feature gate — decision R3/R7). Apply the same
-- occasion and speaker visibility rules as the program. Their search_doc column + trigram index are added by migration
-- 20260710120000_speakers_searchable.sql.
--
-- This file is now the repo home of the function; it supersedes the verbatim
-- historical recovery copy (which was
-- recovered from the live catalog). The only functional change versus that copy
-- is in the events branch: counseling slots (data.is_counseling_slot = true)
-- are excluded from search results. Slots are ordinary, non-hidden events
-- (decision R8), so without this filter the hundreds of generated mini-events
-- would flood GlobalSearch (plan 2.1). The check is NULL-safe:
-- `... IS NOT TRUE` keeps normal events where the marker is absent/NULL.
CREATE OR REPLACE FUNCTION public.search_occasion_content(p_occasion bigint, p_query text, p_limit integer DEFAULT 50)
 RETURNS TABLE(entity_type text, entity_id bigint, title text, snippet text, rank real, start_time timestamp with time zone, parent_id bigint, extra jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE
    v_features        JSONB;
    v_norm_query      TEXT;
    v_effective_limit INT;
BEGIN
    IF NOT public.can_read_public_program_scope_internal(p_occasion) THEN
        RETURN;
    END IF;

    SELECT o.features INTO v_features
    FROM public.occasions o
    WHERE o.id = p_occasion;

    IF v_features IS NULL THEN
        v_features := '[]'::jsonb;
    END IF;

    v_norm_query := public.f_unaccent(coalesce(p_query, ''));

    IF v_norm_query IS NULL OR length(trim(v_norm_query)) = 0 THEN
        RETURN;
    END IF;

    v_effective_limit := LEAST(GREATEST(coalesce(p_limit, 50), 1), 200);

    RETURN QUERY
    SELECT 'event'::TEXT AS entity_type, e.id::BIGINT AS entity_id, e.title,
           public.f_html_snippet(e.description) AS snippet,
           GREATEST(extensions.similarity(e.search_doc, v_norm_query), 0.0)::REAL AS rank,
           e.start_time, e.place AS parent_id,
           jsonb_strip_nulls(jsonb_build_object(
             'end_time', e.end_time,
             'max_participants', e.max_participants,
             'place_title', p.title
           )) AS extra
    FROM public.events e
    LEFT JOIN public.places p ON p.id = e.place
    WHERE e.occasion = p_occasion
      AND e.is_hidden = FALSE
      AND (e.data->>'is_counseling_slot')::boolean IS NOT TRUE
      AND e.search_doc ILIKE '%' || v_norm_query || '%'

    UNION ALL

    SELECT 'place'::TEXT, p.id::BIGINT, p.title,
           public.f_html_snippet(p.description),
           GREATEST(extensions.similarity(p.search_doc, v_norm_query), 0.0)::REAL,
           NULL::TIMESTAMPTZ, NULL::BIGINT, NULL::JSONB
    FROM public.places p
    WHERE p.occasion = p_occasion
      AND p.is_hidden = FALSE
      AND p.search_doc ILIKE '%' || v_norm_query || '%'

    UNION ALL

    SELECT
      CASE
        WHEN i.type = 'song' THEN 'song'
        WHEN i.type = 'game' THEN 'game'
        ELSE 'info'
      END::TEXT,
      i.id::BIGINT, i.title,
      public.f_html_snippet(i.description),
      GREATEST(extensions.similarity(i.search_doc, v_norm_query), 0.0)::REAL,
      NULL::TIMESTAMPTZ, NULL::BIGINT, NULL::JSONB
    FROM public.information i
    WHERE i.occasion = p_occasion
      AND i.is_hidden = FALSE
      AND i.search_doc ILIKE '%' || v_norm_query || '%'
      AND (
        (i.type = 'song' AND EXISTS (
          SELECT 1 FROM jsonb_array_elements(v_features) f
          WHERE f->>'code' = 'songbook' AND (f->>'is_enabled')::boolean = TRUE
        ))
        OR
        (i.type = 'game' AND EXISTS (
          SELECT 1 FROM jsonb_array_elements(v_features) f
          WHERE f->>'code' = 'game' AND (f->>'is_enabled')::boolean = TRUE
        ))
        OR
        (i.type IS NULL OR i.type NOT IN ('song', 'game'))
      )

    UNION ALL

    SELECT 'news'::TEXT, n.id::BIGINT, NULL::TEXT,
           public.f_html_snippet(n.message),
           GREATEST(extensions.similarity(n.search_doc, v_norm_query), 0.0)::REAL,
           n.created_at, NULL::BIGINT, NULL::JSONB
    FROM public.news n
    WHERE n.occasion = p_occasion
      AND n.search_doc ILIKE '%' || v_norm_query || '%'

    UNION ALL

    -- Speakers / counselors are core: always searchable, only is_hidden filters.
    -- parent_id carries the speaker's first non-hidden, non-slot event so the
    -- client can open a page where the speaker's medallion is shown.
    SELECT 'speaker'::TEXT, s.id::BIGINT, s.title,
           public.f_html_snippet(coalesce(NULLIF(s.subtitle, ''), s.description)),
           GREATEST(extensions.similarity(s.search_doc, v_norm_query), 0.0)::REAL,
           NULL::TIMESTAMPTZ,
           (SELECT es.event
              FROM public.event_speakers es
              JOIN public.events e2 ON e2.id = es.event
             WHERE es.speaker = s.id
               AND e2.is_hidden = FALSE
               AND (e2.data->>'is_counseling_slot')::boolean IS NOT TRUE
             ORDER BY e2.start_time
             LIMIT 1)::BIGINT AS parent_id,
           NULL::JSONB
    FROM public.speakers s
    WHERE s.occasion = p_occasion
      AND s.is_hidden = FALSE
      AND s.search_doc ILIKE '%' || v_norm_query || '%'

    ORDER BY rank DESC
    LIMIT v_effective_limit;
END;
$function$;

-- SOURCE: events/get_events.sql
CREATE OR REPLACE FUNCTION get_events(
    p_occasion            BIGINT,
    p_include_description BOOLEAN
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    current_user_id        UUID;
    eventsData             JSONB;
    placesData             JSONB;
    eventGroupsData        JSONB;
    eventRolesData         JSONB;
    eventUsersData         JSONB;
    eventUsersSavedData    JSONB;
BEGIN
    IF NOT public.can_read_public_program_scope_internal(p_occasion) THEN
        RETURN jsonb_build_object('code', 404);
    END IF;

    -- grab current_user_id user after entering PL/pgSQL execution
    current_user_id := auth.uid();

    -- (a) all non-hidden events, with per-user flags and conditional fields
    SELECT jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
        'id',                   e.id,
        'title',                e.title,
        'start_time',           e.start_time,
        'end_time',             e.end_time,
        'max_participants',     e.max_participants,
        'updated_at',           e.updated_at,
        'description',          CASE WHEN p_include_description THEN e.description ELSE NULL END,
        'type',                 e.type,
        'data',                 (SELECT COALESCE(jsonb_object_agg(key, value), '{}'::jsonb)
                                   FROM jsonb_each(e.data)
                                  WHERE value <> 'false'::jsonb),
        'place',                e.place,
        'split_for_men_women',  NULLIF(e.split_for_men_women, FALSE),
        'is_group_event',       NULLIF(e.is_group_event, FALSE),
        'isSignedIn',           NULLIF((current_user_id IS NOT NULL
                                   AND EXISTS (
                                     SELECT 1
                                       FROM public.event_users eu
                                      WHERE eu.event = e.id
                                        AND eu."user" = current_user_id
                                   )
                                ), FALSE),
        'isEventInMyProgram',   NULLIF((current_user_id IS NOT NULL
                                   AND EXISTS (
                                     SELECT 1
                                       FROM public.event_users_saved eus
                                      WHERE eus.event = e.id
                                        AND eus."user" = current_user_id
                                   )
                                ), FALSE)
    )))
    INTO eventsData
    FROM public.events e
    WHERE e.occasion   = p_occasion
      AND e.is_hidden = FALSE;

    -- (b) places for this occasion (unchanged)
    SELECT jsonb_agg(jsonb_build_object(
        'id',           p.id,
        'order',        p."order",
        'title',        p.title
    ))
    INTO placesData
    FROM public.places p
    WHERE p.occasion = p_occasion;

    -- (c) event_groups only for non-hidden events (unchanged)
    SELECT jsonb_agg(jsonb_build_object(
        'event_parent', eg.event_parent,
        'event_child',  eg.event_child
    ))
    INTO eventGroupsData
    FROM public.event_groups eg
    JOIN public.events e1 ON eg.event_parent = e1.id
    JOIN public.events e2 ON eg.event_child  = e2.id
    WHERE e1.occasion   = p_occasion AND e1.is_hidden = FALSE
      AND e2.occasion   = p_occasion AND e2.is_hidden = FALSE;

    -- (d) event_roles only on non-hidden events (unchanged)
    SELECT jsonb_agg(jsonb_build_object(
        'event', er.event,
        'role',  er.role
    ))
    INTO eventRolesData
    FROM public.event_roles er
    JOIN public.events e ON er.event = e.id
    WHERE e.occasion   = p_occasion
      AND e.is_hidden = FALSE;

    -- (e) signed-in counts for non-hidden events (unchanged)
    WITH user_counts AS (
      SELECT eu.event AS event, COUNT(*) AS cnt
      FROM public.event_users eu
      JOIN public.events e ON eu.event = e.id
      WHERE e.occasion   = p_occasion
        AND e.is_hidden = FALSE
      GROUP BY eu.event
    )
    SELECT jsonb_agg(jsonb_build_object(
      'event', uc.event,
      'count', uc.cnt
    ))
    INTO eventUsersData
    FROM user_counts uc;

    -- (f) saved-for-later counts for non-hidden events (unchanged)
    WITH saved_counts AS (
      SELECT eus.event AS event, COUNT(*) AS cnt
      FROM public.event_users_saved eus
      JOIN public.events e ON eus.event = e.id
      WHERE e.occasion   = p_occasion
        AND e.is_hidden = FALSE
      GROUP BY eus.event
    )
    SELECT jsonb_agg(jsonb_build_object(
      'event', sc.event,
      'count', sc.cnt
    ))
    INTO eventUsersSavedData
    FROM saved_counts sc;

    -- (g) final assembly (unchanged)
    RETURN jsonb_build_object(
      'code', 200,
      'data', jsonb_build_object(
        'events',            COALESCE(eventsData,          '[]'::jsonb),
        'places',            COALESCE(placesData,          '[]'::jsonb),
        'event_groups',      COALESCE(eventGroupsData,     '[]'::jsonb),
        'event_roles',       COALESCE(eventRolesData,      '[]'::jsonb),
        'event_users',       COALESCE(eventUsersData,      '[]'::jsonb),
        'event_users_saved', COALESCE(eventUsersSavedData, '[]'::jsonb)
      )
    );
END;
$$;
