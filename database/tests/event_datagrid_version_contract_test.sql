BEGIN;

DO $$
DECLARE
  v_definition text;
BEGIN
  SELECT pg_get_functiondef(
    'public.get_all_events_for_datagrid(bigint)'::regprocedure
  ) INTO v_definition;

  PERFORM assert_true(
    v_definition LIKE '%client_aggregate_versions%'
      AND v_definition LIKE '%aggregate_version%',
    'event admin grid returns the optimistic-concurrency version used by event saves'
  );

  SELECT pg_get_functiondef(
    'public.save_event_domain_command_internal_v1(bigint,uuid,bigint,jsonb)'::regprocedure
  ) INTO v_definition;

  PERFORM assert_true(
    v_definition LIKE '%AS parent(parent_id)%'
      AND v_definition LIKE '%AS requested_role(role_id)%',
    'event saves qualify relation ids instead of using ambiguous aliases'
  );
END;
$$;

DO $$
DECLARE
  v_occasion bigint;
  v_event bigint;
  v_editor uuid;
  v_guest uuid;
  v_grid jsonb;
BEGIN
  PERFORM create_user_for_test('grid_editor', 'grid_editor@test.local');
  PERFORM create_user_for_test('grid_guest', 'grid_guest@test.local');
  v_editor := get_user_id('grid_editor');
  v_guest := get_user_id('grid_guest');
  INSERT INTO public.occasions(title, link, start_time, end_time)
  VALUES ('Program', gen_random_uuid()::text, now(), now() + interval '2 days')
  RETURNING id INTO v_occasion;
  INSERT INTO public.occasion_users(occasion, "user", is_editor_view)
  VALUES (v_occasion, v_editor, true), (v_occasion, v_guest, false);
  PERFORM set_config('request.jwt.claim.sub', v_editor::text, true);
  PERFORM assert_true(public.get_all_events_for_datagrid(v_occasion) = '[]'::jsonb,
    'an empty program returns an empty grid');

  INSERT INTO public.events(occasion, title, start_time, end_time)
  SELECT v_occasion, n::text, now() + n * interval '1 minute',
         now() + (n + 1) * interval '1 minute'
  FROM generate_series(1500, 1, -1) AS slots(n);
  SELECT id INTO STRICT v_event FROM public.events WHERE occasion = v_occasion AND title = '750';
  INSERT INTO public.event_users_saved(event, "user") VALUES (v_event, v_editor), (v_event, v_guest);
  INSERT INTO public.event_users(event, "user") VALUES (v_event, v_guest);

  v_grid := public.get_all_events_for_datagrid(v_occasion);
  PERFORM assert_true(jsonb_array_length(v_grid) = 1500 AND NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(v_grid) WITH ORDINALITY AS grid(item, position)
    WHERE item->>'title' IS DISTINCT FROM position::text
       OR item->'event_users_saved' IS DISTINCT FROM
          CASE WHEN position = 750 THEN '[{"count":2}]'::jsonb ELSE '[{"count":0}]'::jsonb END
       OR item->'event_users' IS DISTINCT FROM
          CASE WHEN position = 750 THEN '[{"count":1}]'::jsonb ELSE '[{"count":0}]'::jsonb END
  ), 'large program grids preserve start order and independent saved and participant counts');
END;
$$;

ROLLBACK;
