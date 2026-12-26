-- SOURCE: public_links/reserved_paths.sql
-- Shared roots must never become occasion slugs.
DO $$ BEGIN
 IF EXISTS(SELECT 1 FROM public.occasion_link_reservations WHERE slug IN ('stripe','payments','wallet','shifts') AND occasion IS NOT NULL)
  OR EXISTS(SELECT 1 FROM public.legacy_occasion_link_bindings WHERE slug IN ('stripe','payments','wallet','shifts') AND occasion IS NOT NULL)
  OR EXISTS(SELECT 1 FROM public.occasions WHERE link IN ('stripe','payments','wallet','shifts')) THEN
  RAISE EXCEPTION 'Private route conflicts with an existing occasion slug';
 END IF;
END $$;
CREATE OR REPLACE FUNCTION public.occasion_reserved_public_paths_internal()
RETURNS text[] LANGUAGE sql IMMUTABLE SET search_path = public, extensions AS $$
 SELECT ARRAY['resetPassword','forgotPassword','reset-password','forgot-password','login','signup','settings','install','unit','admin','form','order','scan','transfer','app','privacy','terms','support','delete-account','google-auth','stripe','payments','wallet','shifts','assets','icons','flutter','index.html','flutter.html','favicon.ico','manifest.json','robots.txt','version.json','backend-activation.json'];
$$;

REVOKE ALL ON FUNCTION public.occasion_reserved_public_paths_internal() FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: activities/volunteer_signup.sql
CREATE TABLE public.volunteer_signup_settings (
 occasion_id bigint PRIMARY KEY REFERENCES public.occasions(id) ON DELETE CASCADE,
 is_open boolean NOT NULL DEFAULT false,
 target_points integer CHECK (target_points BETWEEN 1 AND 1000)
);
CREATE TABLE public.volunteer_shift_offers (
 id uuid PRIMARY KEY,
 occasion_id bigint NOT NULL REFERENCES public.occasions(id) ON DELETE CASCADE,
 activity_id uuid NOT NULL,
 place_id bigint REFERENCES public.places(id),
 title text NOT NULL,
 activity_type text,
 description text NOT NULL,
 starts_at timestamptz NOT NULL,
 ends_at timestamptz NOT NULL CHECK (ends_at > starts_at),
 difficulty text NOT NULL CHECK (difficulty IN ('light','hard')),
 capacity integer NOT NULL CHECK (capacity BETWEEN 1 AND 10000),
 active boolean NOT NULL DEFAULT true,
 UNIQUE (occasion_id,id),
 CHECK (NOT active OR place_id IS NOT NULL)
);
CREATE INDEX volunteer_offers_occasion_time ON public.volunteer_shift_offers(occasion_id,starts_at,id) WHERE active;
CREATE TABLE public.volunteer_shift_registrations (
 id uuid PRIMARY KEY DEFAULT extensions.gen_random_uuid(),
 occasion_id bigint NOT NULL,
 shift_id uuid NOT NULL,
 user_id uuid NOT NULL,
 points integer NOT NULL CHECK (points IN (1,2)),
 registered_at timestamptz NOT NULL DEFAULT now(),
 cancelled_at timestamptz,
 UNIQUE (shift_id,user_id),
 FOREIGN KEY (occasion_id,shift_id) REFERENCES public.volunteer_shift_offers(occasion_id,id) ON DELETE CASCADE,
 FOREIGN KEY (occasion_id,user_id) REFERENCES public.occasion_users(occasion,"user") ON DELETE CASCADE
);
CREATE INDEX volunteer_registrations_member ON public.volunteer_shift_registrations(occasion_id,user_id);
CREATE INDEX volunteer_registrations_capacity ON public.volunteer_shift_registrations(shift_id) WHERE cancelled_at IS NULL;
ALTER TABLE public.volunteer_signup_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.volunteer_shift_offers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.volunteer_shift_registrations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.volunteer_signup_settings,public.volunteer_shift_offers,public.volunteer_shift_registrations FROM PUBLIC,anon,authenticated,service_role;

-- Eligibility updates already hold the membership row. Booking takes a shared
-- lock on that row after the occasion lock; this trigger never takes the occasion lock.
CREATE OR REPLACE FUNCTION public.cancel_revoked_volunteer_shifts_internal()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 UPDATE public.volunteer_shift_registrations SET cancelled_at=now()
 WHERE occasion_id=NEW.occasion AND user_id=NEW."user" AND cancelled_at IS NULL;
 IF FOUND THEN
   INSERT INTO public.client_sync_private_scopes(component,occasion,user_id,source_revision)
   VALUES('private_activity',NEW.occasion,NEW."user",1)
   ON CONFLICT(component,occasion,user_id) DO UPDATE SET
     source_revision=public.client_sync_private_scopes.source_revision+1,updated_at=clock_timestamp();
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.cancel_revoked_volunteer_shifts_internal() FROM PUBLIC,anon,authenticated,service_role;

CREATE TRIGGER cancel_revoked_volunteer_shifts
AFTER UPDATE OF is_approved,data ON public.occasion_users
FOR EACH ROW WHEN (
 OLD.is_approved IS TRUE AND OLD.data->'is_volunteer'='true'::jsonb AND
 (NEW.is_approved IS NOT TRUE OR NEW.data->'is_volunteer' IS DISTINCT FROM 'true'::jsonb)
) EXECUTE FUNCTION public.cancel_revoked_volunteer_shifts_internal();

CREATE OR REPLACE FUNCTION public.can_book_volunteer_shift(p_occasion bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM public.occasion_users ou JOIN public.occasions o ON o.id=ou.occasion
 JOIN public.user_info u ON u.id=ou."user" AND u.organization=o.organization
 JOIN auth.users account ON account.id=u.id AND account.deleted_at IS NULL
   AND NOT account.is_anonymous AND (account.banned_until IS NULL OR account.banned_until<=now())
 WHERE ou.occasion=p_occasion AND ou."user"=auth.uid() AND ou.is_approved IS TRUE
   AND ou.data->'is_volunteer'='true'::jsonb);
$$;

CREATE OR REPLACE FUNCTION public.volunteer_offers_from_plan_internal(p_occasion bigint,p_graph jsonb)
RETURNS SETOF public.volunteer_shift_offers LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT (s->>'id')::uuid,p_occasion,(a->>'id')::uuid,(config->>'placeId')::bigint,
   a->>'title',a->>'type',coalesce(config->>'description',''),
   (s->>'startUtc')::timestamptz,(s->>'endUtc')::timestamptz,
   s->>'difficulty',(s->>'capacity')::int,true
 FROM jsonb_array_elements(p_graph) a
 CROSS JOIN LATERAL (SELECT a#>'{data,volunteerSignup}' AS config) settings
 CROSS JOIN LATERAL jsonb_array_elements(config->'shifts') s
 WHERE NOT coalesce((a->>'is_hidden')::boolean,false);
$$;

CREATE OR REPLACE FUNCTION public.sync_volunteer_offers_internal(p_occasion bigint,p_graph jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE proposed jsonb; written integer; offending_shift uuid;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(p_graph) a WHERE a->'data' ? 'volunteerSignup')
    AND NOT EXISTS(SELECT 1 FROM public.volunteer_shift_offers WHERE occasion_id=p_occasion AND active) THEN RETURN; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_graph) a
   CROSS JOIN LATERAL (SELECT a#>'{data,volunteerSignup}' AS c) d
   WHERE a->'data' ? 'volunteerSignup' AND
     (jsonb_typeof(c) IS DISTINCT FROM 'object' OR c->'version' IS DISTINCT FROM '1'::jsonb
      OR jsonb_typeof(c->'shifts') IS DISTINCT FROM 'array'
      OR coalesce(length(c->>'description'),0)>2000)
 ) THEN RAISE invalid_parameter_value USING MESSAGE='invalid_volunteer_offer'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_graph) a
   CROSS JOIN LATERAL jsonb_array_elements(a#>'{data,volunteerSignup,shifts}') s
   WHERE jsonb_array_length(a#>'{data,volunteerSignup,shifts}')>100 OR
   (s->>'startUtc') IS NULL OR (s->>'endUtc') IS NULL OR
   s->>'startUtc' !~ '(Z|[+-][0-9]{2}:[0-9]{2})$' OR s->>'endUtc' !~ '(Z|[+-][0-9]{2}:[0-9]{2})$'
 ) THEN RAISE invalid_parameter_value USING MESSAGE='invalid_volunteer_offer'; END IF;
 SELECT coalesce(jsonb_agg(n),'[]') INTO proposed FROM public.volunteer_offers_from_plan_internal(p_occasion,p_graph) n;
 IF EXISTS(SELECT 1 FROM jsonb_populate_recordset(NULL::public.volunteer_shift_offers,proposed) n
   LEFT JOIN public.places p ON p.id=n.place_id AND p.occasion=p_occasion AND p.is_hidden IS NOT TRUE
   LEFT JOIN public.volunteer_shift_offers previous ON previous.id=n.id
   WHERE p.id IS NULL OR n.id IS NULL OR n.title IS NULL OR btrim(n.title)='' OR
     n.starts_at IS NULL OR n.ends_at IS NULL OR n.ends_at<=n.starts_at OR
     n.capacity IS NULL OR n.capacity NOT BETWEEN 1 AND 10000 OR
     n.difficulty IS NULL OR n.difficulty NOT IN ('light','hard') OR
     (previous.id IS NOT NULL AND (previous.occasion_id,previous.activity_id) IS DISTINCT FROM (n.occasion_id,n.activity_id))
 ) OR EXISTS (SELECT 1 FROM jsonb_populate_recordset(NULL::public.volunteer_shift_offers,proposed) n GROUP BY n.id HAVING count(*)>1)
 THEN RAISE invalid_parameter_value USING MESSAGE='invalid_volunteer_offer'; END IF;

 SELECT o.id INTO offending_shift FROM public.volunteer_shift_offers o
   JOIN (SELECT shift_id,count(*) AS occupied FROM public.volunteer_shift_registrations
         WHERE occasion_id=p_occasion AND cancelled_at IS NULL GROUP BY shift_id) r ON r.shift_id=o.id
   LEFT JOIN jsonb_populate_recordset(NULL::public.volunteer_shift_offers,proposed) n ON n.id=o.id
   WHERE o.occasion_id=p_occasion AND
      (n.id IS NULL OR n.capacity<r.occupied OR
       (n.starts_at,n.ends_at,n.place_id,n.difficulty) IS DISTINCT FROM (o.starts_at,o.ends_at,o.place_id,o.difficulty))
 ORDER BY o.starts_at,o.id LIMIT 1;
 IF FOUND THEN RAISE invalid_parameter_value USING
   MESSAGE='occupied_volunteer_offer', DETAIL=offending_shift::text; END IF;

 WITH assignments AS MATERIALIZED (
     SELECT (s->>'user')::uuid AS user_id,
       (s->>'start_time')::timestamptz AS starts_at,(s->>'end_time')::timestamptz AS ends_at
     FROM jsonb_array_elements(p_graph) a CROSS JOIN LATERAL jsonb_array_elements(a->'assignments') s
   ) SELECT o.id INTO offending_shift FROM public.volunteer_shift_registrations r
   JOIN public.volunteer_shift_offers o ON o.id=r.shift_id
   JOIN assignments a ON a.user_id=r.user_id AND a.starts_at<o.ends_at AND a.ends_at>o.starts_at
   WHERE r.occasion_id=p_occasion AND r.cancelled_at IS NULL
 ORDER BY o.starts_at,o.id LIMIT 1;
 IF FOUND THEN RAISE invalid_parameter_value USING
   MESSAGE='volunteer_shift_overlap', DETAIL=offending_shift::text; END IF;

 INSERT INTO public.volunteer_shift_offers
 SELECT n.* FROM jsonb_populate_recordset(NULL::public.volunteer_shift_offers,proposed) n
 ON CONFLICT(id) DO UPDATE SET place_id=excluded.place_id,title=excluded.title,
   activity_type=excluded.activity_type,description=excluded.description,starts_at=excluded.starts_at,
   ends_at=excluded.ends_at,difficulty=excluded.difficulty,capacity=excluded.capacity,active=true
 WHERE public.volunteer_shift_offers.occasion_id=excluded.occasion_id
   AND public.volunteer_shift_offers.activity_id=excluded.activity_id;
 GET DIAGNOSTICS written=ROW_COUNT;
 IF written<>jsonb_array_length(proposed) THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid_volunteer_offer';
 END IF;
 UPDATE public.volunteer_shift_offers o SET active=false,place_id=NULL
 WHERE o.occasion_id=p_occasion AND o.active AND NOT EXISTS(SELECT 1 FROM jsonb_to_recordset(proposed) AS n(id uuid) WHERE n.id=o.id);
END $$;

CREATE OR REPLACE FUNCTION public.get_volunteer_signup_admin(p_occasion bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT CASE WHEN public.can_read_activity_editor(p_occasion) IS NOT TRUE THEN NULL ELSE jsonb_build_object(
   'link',o.link,'open',coalesce(c.is_open,false),'target',c.target_points,
   'publishedAt',(SELECT h.created_at FROM public.activity_history h
     WHERE h.occasion_id=o.id AND h.history_type='PUBLISH' ORDER BY h.id DESC LIMIT 1),
   'volunteers',coalesce((
     WITH points AS (SELECT user_id,sum(points) AS total FROM public.volunteer_shift_registrations
       WHERE occasion_id=o.id AND cancelled_at IS NULL GROUP BY user_id)
     SELECT jsonb_agg(jsonb_build_object('name',concat_ws(' ',u.name,u.surname),
       'points',coalesce(p.total,0)) ORDER BY u.surname,u.name,u.id)
     FROM public.occasion_users ou JOIN public.user_info u ON u.id=ou."user"
     LEFT JOIN points p ON p.user_id=u.id
     WHERE ou.occasion=o.id AND ou.is_approved IS TRUE AND ou.data->'is_volunteer'='true'::jsonb
   ),'[]'),
   'shifts',coalesce((SELECT jsonb_agg(jsonb_build_object('id',s.id,'title',s.title,'startsAt',s.starts_at,'capacity',s.capacity,
     'participants',coalesce((SELECT jsonb_agg(jsonb_build_object(
       'id',r.id,'name',concat_ws(' ',u.name,u.surname),'user',r.user_id,'points',r.points)
       ORDER BY u.surname,u.name,r.id) FROM public.volunteer_shift_registrations r
       JOIN public.user_info u ON u.id=r.user_id WHERE r.shift_id=s.id AND r.cancelled_at IS NULL),'[]')))
     FROM public.volunteer_shift_offers s WHERE s.occasion_id=o.id AND s.active),'[]')
 ) END
 FROM public.occasions o LEFT JOIN public.volunteer_signup_settings c ON c.occasion_id=o.id
 WHERE o.id=p_occasion;
$$;

CREATE OR REPLACE FUNCTION public.set_volunteer_signup_settings(p_occasion bigint,p_open boolean,p_target integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.check_occasion_writable(p_occasion);
 PERFORM public.lock_activity_editor_internal_v1(p_occasion);
 IF public.can_write_activity_plan(p_occasion) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 IF p_open AND NOT EXISTS(SELECT 1 FROM public.volunteer_shift_offers
      WHERE occasion_id=p_occasion AND active AND starts_at>now()) THEN
   RAISE invalid_parameter_value USING MESSAGE='publish_volunteer_offers_first';
 END IF;
 INSERT INTO public.volunteer_signup_settings VALUES(p_occasion,p_open,p_target)
 ON CONFLICT(occasion_id) DO UPDATE SET is_open=excluded.is_open,target_points=excluded.target_points;
 RETURN public.get_volunteer_signup_admin(p_occasion);
END $$;

CREATE OR REPLACE FUNCTION public.get_public_volunteer_signup(p_organization bigint,p_link text,p_preview boolean DEFAULT false)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object(
   'title',o.title,'timezone',coalesce(o.data->>'timezone','Europe/Prague'),
   'open',coalesce(c.is_open,false),'target',c.target_points,'eligible',public.can_book_volunteer_shift(o.id),
   'shifts',coalesce((
     WITH roster AS (
       SELECT shift_id,count(*) AS occupied,bool_or(user_id=auth.uid()) AS mine
       FROM public.volunteer_shift_registrations WHERE occasion_id=o.id AND cancelled_at IS NULL GROUP BY shift_id
     )
     SELECT jsonb_agg(jsonb_build_object(
       'id',s.id,'title',s.title,'type',s.activity_type,'description',s.description,'place',p.title,
       'start',s.starts_at,'end',s.ends_at,'difficulty',s.difficulty,'points',CASE s.difficulty WHEN 'hard' THEN 2 ELSE 1 END,
       'available',s.capacity-coalesce(r.occupied,0),'mine',coalesce(r.mine,false),
       'started',s.starts_at<=now()
     ) ORDER BY s.starts_at,s.id)
     FROM public.volunteer_shift_offers s JOIN public.places p ON p.id=s.place_id
     LEFT JOIN roster r ON r.shift_id=s.id
     WHERE s.occasion_id=o.id AND s.active AND
       (((c.is_open OR p_preview) AND s.starts_at>now() AND p.is_hidden IS NOT TRUE) OR r.mine)
   ),'[]')
 )
 FROM public.occasions o LEFT JOIN public.volunteer_signup_settings c ON c.occasion_id=o.id
 WHERE o.organization=p_organization AND o.id=public.resolve_occasion_link_internal(p_link,p_organization)
   AND o.is_hidden IS NOT TRUE AND
   (CASE WHEN p_preview THEN public.can_read_activity_editor(o.id) IS TRUE
         ELSE c.occasion_id IS NOT NULL END);
$$;

CREATE OR REPLACE FUNCTION public.change_volunteer_signup(
 p_organization bigint,p_link text,p_shift uuid,p_command_id uuid,p_join boolean,p_registration uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE actor uuid:=auth.uid(); member uuid; o public.volunteer_shift_offers%rowtype;
        r public.volunteer_shift_registrations%rowtype; b jsonb; command text; reason text;
BEGIN
 IF actor IS NULL OR p_join IS NULL THEN RAISE insufficient_privilege; END IF;
 SELECT s.* INTO o FROM public.volunteer_shift_offers s JOIN public.occasions event ON event.id=s.occasion_id
 WHERE s.id=p_shift AND event.organization=p_organization AND event.is_hidden IS NOT TRUE
   AND event.id=public.resolve_occasion_link_internal(p_link,p_organization);
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 PERFORM public.check_occasion_writable(o.occasion_id);
 IF p_registration IS NOT NULL THEN
   IF p_join OR public.can_write_activity_plan(o.occasion_id) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
   SELECT user_id INTO member FROM public.volunteer_shift_registrations
   WHERE shift_id=p_shift AND id=p_registration;
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 ELSE
   IF NOT public.can_book_volunteer_shift(o.occasion_id) THEN RAISE insufficient_privilege; END IF;
   member:=actor;
 END IF;
 command:=CASE WHEN p_join THEN 'volunteers.signup.join' ELSE 'volunteers.signup.cancel' END;
 b:=public.begin_client_mutation_v1(p_command_id,command,o.occasion_id,actor,encode(extensions.digest(
   jsonb_build_array(o.occasion_id,p_shift,p_join,p_registration)::text,'sha256'),'hex'));
 PERFORM public.lock_activity_aggregate_internal_v1(o.occasion_id);
 IF NOT EXISTS(SELECT 1 FROM public.occasions event WHERE event.id=o.occasion_id
   AND event.organization=p_organization AND event.is_hidden IS NOT TRUE
   AND event.id=public.resolve_occasion_link_internal(p_link,p_organization))
 THEN RAISE insufficient_privilege; END IF;
 IF p_registration IS NULL THEN
   PERFORM 1 FROM public.occasion_users ou WHERE ou.occasion=o.occasion_id AND ou."user"=actor FOR SHARE;
   IF NOT FOUND OR NOT public.can_book_volunteer_shift(o.occasion_id) THEN RAISE insufficient_privilege; END IF;
 ELSIF public.can_write_activity_plan(o.occasion_id) IS NOT TRUE THEN RAISE insufficient_privilege;
 END IF;
 IF b->>'disposition'='replay' THEN RETURN b->'response'; END IF;
 SELECT * INTO STRICT o FROM public.volunteer_shift_offers WHERE id=p_shift;
 SELECT * INTO r FROM public.volunteer_shift_registrations WHERE shift_id=p_shift AND user_id=member;
 IF p_join AND r.id IS NOT NULL AND r.cancelled_at IS NULL THEN
   RETURN public.complete_client_mutation_outcome_v1(p_command_id,'unchanged',200,jsonb_build_object('registrationId',r.id));
 ELSIF NOT p_join AND (r.id IS NULL OR r.cancelled_at IS NOT NULL) THEN
   RETURN public.complete_client_mutation_outcome_v1(p_command_id,'unchanged',200,'{}');
 END IF;
 IF p_join THEN
   IF NOT o.active OR o.starts_at<=now()
      OR NOT EXISTS(SELECT 1 FROM public.places p WHERE p.id=o.place_id AND p.is_hidden IS NOT TRUE)
      OR NOT coalesce((SELECT is_open FROM public.volunteer_signup_settings WHERE occasion_id=o.occasion_id),false) THEN
     reason:='closed';
   ELSIF (SELECT count(*) FROM public.volunteer_shift_registrations WHERE shift_id=p_shift AND cancelled_at IS NULL)>=o.capacity THEN
     reason:='full';
   ELSIF EXISTS(SELECT 1 FROM public.volunteer_shift_registrations r2 JOIN public.volunteer_shift_offers s ON s.id=r2.shift_id
      WHERE r2.occasion_id=o.occasion_id AND r2.user_id=member AND r2.cancelled_at IS NULL
        AND s.starts_at<o.ends_at AND s.ends_at>o.starts_at)
      OR EXISTS(SELECT 1 FROM public.activity_assignments a JOIN public.activities activity ON activity.id=a.activity_id
      WHERE activity.occasion=o.occasion_id AND a."user"=member AND a.start_time<o.ends_at AND a.end_time>o.starts_at) THEN
     reason:='overlap';
   END IF;
 ELSIF p_registration IS NULL AND o.starts_at<=now() THEN reason:='started';
 END IF;
 IF reason IS NOT NULL THEN
   RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,jsonb_build_object('reason',reason));
 END IF;
 IF p_join THEN
   INSERT INTO public.volunteer_shift_registrations(occasion_id,shift_id,user_id,points)
   VALUES(o.occasion_id,p_shift,member,CASE o.difficulty WHEN 'hard' THEN 2 ELSE 1 END)
   ON CONFLICT(shift_id,user_id) DO UPDATE SET cancelled_at=NULL,points=excluded.points,registered_at=now()
   RETURNING * INTO r;
 ELSE
   UPDATE public.volunteer_shift_registrations SET cancelled_at=now() WHERE id=r.id RETURNING * INTO r;
 END IF;
 RETURN public.complete_client_mutation_applied_v1(p_command_id,o.occasion_id,command,'volunteer_signup',
   jsonb_build_array(jsonb_build_object('entityType','volunteer_signup','entityId',r.id,'operation',CASE WHEN p_join THEN 'insert' ELSE 'delete' END,'changedFields',jsonb_build_array('registration'))),
   '{}',jsonb_build_array(jsonb_build_object('component','private_activity','userId',member)),'[]',
   jsonb_build_object('registrationId',r.id));
END $$;

CREATE OR REPLACE FUNCTION public.get_confirmed_volunteer_shifts_internal(p_occasion bigint,p_user uuid)
RETURNS TABLE(id uuid,activity_id uuid,place_id bigint,starts_at timestamptz,ends_at timestamptz,title text,description text)
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT r.id,o.activity_id,o.place_id,o.starts_at,o.ends_at,o.title,o.description
 FROM public.volunteer_shift_registrations r JOIN public.volunteer_shift_offers o ON o.id=r.shift_id
 WHERE r.occasion_id=p_occasion AND r.user_id=p_user AND r.cancelled_at IS NULL AND o.active;
$$;
REVOKE ALL ON FUNCTION public.get_confirmed_volunteer_shifts_internal(bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;

REVOKE ALL ON FUNCTION public.can_book_volunteer_shift(bigint),
 public.volunteer_offers_from_plan_internal(bigint,jsonb),public.sync_volunteer_offers_internal(bigint,jsonb),
 public.get_volunteer_signup_admin(bigint),public.set_volunteer_signup_settings(bigint,boolean,integer),
 public.get_public_volunteer_signup(bigint,text,boolean),public.change_volunteer_signup(bigint,text,uuid,uuid,boolean,uuid)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_volunteer_signup_admin(bigint),public.set_volunteer_signup_settings(bigint,boolean,integer),
 public.change_volunteer_signup(bigint,text,uuid,uuid,boolean,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_public_volunteer_signup(bigint,text,boolean) TO anon,authenticated;

-- SOURCE: events/get_my_events_and_activities.sql
CREATE OR REPLACE FUNCTION get_my_events_and_activities(
    p_occasion            BIGINT,
    p_include_description BOOLEAN
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    current_user_id        UUID := auth.uid();
    event_ids_to_use       BIGINT[];
    eventsData             JSONB;
    eventUsersData         JSONB;
    eventUsersSavedData    JSONB;
    placesData             JSONB;
    eventGroupsData        JSONB;
    activitiesData         JSONB;
    assignmentsData        JSONB;
    assignmentEventsData   JSONB;
    assignmentPlacesData   JSONB;
BEGIN
    -- Select IDs of all events relevant to the user first
    SELECT array_agg(e.id)
    INTO event_ids_to_use
    FROM public.events e
    WHERE e.occasion   = p_occasion
      AND e.is_hidden  = FALSE
      AND (
        EXISTS (
          SELECT 1
          FROM public.event_users eu
          WHERE eu.event = e.id
            AND eu."user" = current_user_id
        )
        OR EXISTS (
          SELECT 1
          FROM public.event_users_saved eus
          WHERE eus.event = e.id
            AND eus."user" = current_user_id
        )
        OR EXISTS (
          SELECT 1
          FROM public.activity_assignment_events aae
          JOIN public.activity_assignments aa
            ON aa.id = aae.assignment_id
          JOIN public.activities a
            ON a.id = aa.activity_id
          WHERE aae.event_id = e.id
            AND aa."user"    = current_user_id
            AND a.occasion   = p_occasion
        )
        OR EXISTS (
          SELECT 1
            FROM public.activity_assignments aa
            JOIN public.activity_assignment_places aap ON aa.id = aap.assignment_id
            JOIN public.activities a ON a.id = aa.activity_id
           WHERE aa."user" = current_user_id
             AND a.occasion = p_occasion
             AND aap.place_id = e.place
             AND ( (aa.start_time <= e.start_time AND e.start_time < aa.end_time) OR (e.start_time <= aa.start_time AND aa.start_time < e.end_time) )
        )
        OR EXISTS (
          SELECT 1 FROM public.get_confirmed_volunteer_shifts_internal(p_occasion,current_user_id) s
          WHERE s.place_id=e.place AND s.starts_at<e.end_time AND s.ends_at>e.start_time
        )
      );

    -- (a) Events related to the current user, using the pre-selected IDs
    SELECT jsonb_agg(jsonb_build_object(
        'id',                   e.id,
        'created_at',           e.created_at,
        'title',                e.title,
        'start_time',           e.start_time,
        'end_time',             e.end_time,
        'max_participants',     e.max_participants,
        'type',                 e.type,
        'data',                 e.data,
        'description',          CASE WHEN p_include_description THEN e.description ELSE NULL END,
        'place',                e.place,
        'split_for_men_women',  e.split_for_men_women,
        'is_group_event',       e.is_group_event,
        'updated_at',           e.updated_at,
        'is_hidden',            e.is_hidden,
        'occasion',             e.occasion,
        'isSignedIn',           (current_user_id IS NOT NULL
                                   AND EXISTS (
                                     SELECT 1
                                       FROM public.event_users eu
                                      WHERE eu.event = e.id
                                        AND eu."user" = current_user_id
                                   )
                                ),
        'isEventInMyProgram',   (current_user_id IS NOT NULL
                                   AND EXISTS (
                                     SELECT 1
                                       FROM public.event_users_saved eus
                                      WHERE eus.event = e.id
                                        AND eus."user" = current_user_id
                                   )
                                )
    ))
    INTO eventsData
    FROM public.events e
    WHERE e.id = ANY(COALESCE(event_ids_to_use, '{}'));

    -- (b) Counts of users signed in for these events
    WITH user_counts AS (
      SELECT eu.event AS event, COUNT(*) AS cnt
      FROM public.event_users eu
      JOIN public.events e ON eu.event = e.id
      WHERE e.occasion   = p_occasion
        AND e.is_hidden = FALSE
      GROUP BY eu.event
    )
    SELECT jsonb_agg(jsonb_build_object('event', uc.event, 'count', uc.cnt))
      INTO eventUsersData
    FROM user_counts uc;

    -- (c) Counts of users who saved these events
    WITH saved_counts AS (
      SELECT eus.event AS event, COUNT(*) AS cnt
      FROM public.event_users_saved eus
      JOIN public.events e ON eus.event = e.id
      WHERE e.occasion   = p_occasion
        AND e.is_hidden = FALSE
      GROUP BY eus.event
    )
    SELECT jsonb_agg(jsonb_build_object('event', sc.event, 'count', sc.cnt))
      INTO eventUsersSavedData
    FROM saved_counts sc;

    -- (d) Places: from events and from activity assignments
    WITH place_ids AS (
      SELECT e.place AS place_id
      FROM public.events e
      WHERE e.id = ANY(COALESCE(event_ids_to_use, '{}')) AND e.place IS NOT NULL
      UNION
      SELECT ap.place_id
      FROM public.activity_assignment_places ap
      JOIN public.activity_assignments aa ON aa.id = ap.assignment_id
      JOIN public.activities a            ON a.id = aa.activity_id
      WHERE aa."user"  = current_user_id
        AND a.occasion = p_occasion
      UNION
      SELECT s.place_id FROM public.get_confirmed_volunteer_shifts_internal(p_occasion,current_user_id) s
    )
    SELECT jsonb_agg(jsonb_build_object(
        'id',           p.id,
        'title',        p.title,
        'description',  p.description,
        'type',         p.type,
        'created_at',   p.created_at,
        'coordinates',  p.coordinates,
        'is_hidden',    p.is_hidden,
        'updated_at',   p.updated_at,
        'occasion',     p.occasion
    ))
    INTO placesData
    FROM public.places p
    WHERE p.id IN (SELECT place_id FROM place_ids);

    -- (NEW SECTION i for event_groups) Event groups where either parent or child is a user-related, non-hidden event for the occasion
    SELECT jsonb_agg(jsonb_build_object(
        'event_parent', eg.event_parent,
        'event_child',  eg.event_child
    ))
    INTO eventGroupsData
    FROM public.event_groups eg
    JOIN public.events e1 ON eg.event_parent = e1.id
    JOIN public.events e2 ON eg.event_child  = e2.id
    WHERE e1.occasion   = p_occasion
      AND e1.is_hidden  = FALSE
      AND e2.occasion   = p_occasion
      AND e2.is_hidden  = FALSE
      AND (e1.id = ANY(COALESCE(event_ids_to_use, '{}')) OR e2.id = ANY(COALESCE(event_ids_to_use, '{}')));

    -- (e) Activities the user is assigned to
    SELECT jsonb_agg(jsonb_build_object(
        'id',           a.id,
        'created_at',   a.created_at,
        'title',        a.title,
        'description',  CASE WHEN p_include_description THEN a.description ELSE NULL END,
        'data',         CASE WHEN jsonb_typeof(a.data)='object' THEN a.data - 'volunteerSignup' ELSE a.data END,
        'type',         a.type,
        'occasion',     a.occasion,
        'unit',         a.unit,
        'is_hidden',    a.is_hidden,
        'order',        a."order",
        'updated_at',   a.updated_at
    ))
    INTO activitiesData
    FROM public.activities a
    WHERE a.occasion=p_occasion AND a.is_hidden=FALSE
      AND (EXISTS(SELECT 1 FROM public.activity_assignments aa
        WHERE aa.activity_id=a.id AND aa."user"=current_user_id)
        OR EXISTS(SELECT 1 FROM public.get_confirmed_volunteer_shifts_internal(p_occasion,current_user_id) s
          WHERE s.activity_id=a.id));

    -- (f) User's activity assignments
    SELECT jsonb_agg(jsonb_build_object(
        'id',           aa.id,
        'activity_id',  aa.activity_id,
        'start_time',   aa.start_time,
        'end_time',     aa.end_time,
        'title',        aa.title,
        'description',  CASE WHEN p_include_description THEN aa.description ELSE NULL END,
        'data',         aa.data
    ))
    INTO assignmentsData
    FROM public.activity_assignments aa
    JOIN public.activities a ON a.id = aa.activity_id
    WHERE aa."user"    = current_user_id
      AND a.occasion   = p_occasion;

    assignmentsData := coalesce(assignmentsData,'[]') || coalesce((
      SELECT jsonb_agg(jsonb_build_object('id',s.id,'activity_id',s.activity_id,
        'start_time',s.starts_at,'end_time',s.ends_at,'title',s.title,
        'description',CASE WHEN p_include_description THEN s.description ELSE NULL END,'data',NULL))
      FROM public.get_confirmed_volunteer_shifts_internal(p_occasion,current_user_id) s
    ),'[]');

    -- (g) Assignment ↔ Event links
    SELECT jsonb_agg(jsonb_build_object(
        'assignment_id', aae.assignment_id,
        'event_id',      aae.event_id
    ))
    INTO assignmentEventsData
    FROM public.activity_assignment_events aae
    JOIN public.activity_assignments aa ON aa.id = aae.assignment_id
    JOIN public.activities a            ON a.id = aa.activity_id
    WHERE aa."user"  = current_user_id
      AND a.occasion = p_occasion;

    -- (h) Assignment ↔ Place links
    SELECT jsonb_agg(jsonb_build_object(
        'assignment_id', ap.assignment_id,
        'place_id',      ap.place_id
    ))
    INTO assignmentPlacesData
    FROM public.activity_assignment_places ap
    JOIN public.activity_assignments aa ON aa.id = ap.assignment_id
    JOIN public.activities a            ON a.id = aa.activity_id
    WHERE aa."user"  = current_user_id
      AND a.occasion = p_occasion;

    assignmentPlacesData := coalesce(assignmentPlacesData,'[]') || coalesce((
      SELECT jsonb_agg(jsonb_build_object('assignment_id',s.id,'place_id',s.place_id))
      FROM public.get_confirmed_volunteer_shifts_internal(p_occasion,current_user_id) s
    ),'[]');

    -- Final assembly
    RETURN jsonb_build_object(
      'code', 200,
      'data', jsonb_build_object(
        'events',               COALESCE(eventsData,           '[]'::jsonb),
        'event_users',          COALESCE(eventUsersData,       '[]'::jsonb),
        'event_users_saved',    COALESCE(eventUsersSavedData,  '[]'::jsonb),
        'places',               COALESCE(placesData,           '[]'::jsonb),
        'event_groups',         COALESCE(eventGroupsData,      '[]'::jsonb),
        'activities',           COALESCE(activitiesData,       '[]'::jsonb),
        'activity_assignments', COALESCE(assignmentsData,      '[]'::jsonb),
        'assignment_events',    COALESCE(assignmentEventsData, '[]'::jsonb),
        'assignment_places',    COALESCE(assignmentPlacesData, '[]'::jsonb)
      )
    );
END;
$$;

-- SOURCE: activities/canonical_activity_lifecycle_neighbors.sql
CREATE OR REPLACE FUNCTION public.remove_user_activity_internal_v1(p_occasion bigint,p_users uuid[])
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE impacted uuid[]; n int; impacts jsonb;
BEGIN
 PERFORM public.lock_activity_aggregate_internal_v1(p_occasion);
 UPDATE public.volunteer_shift_registrations SET cancelled_at=now()
 WHERE occasion_id=p_occasion AND user_id=ANY(p_users) AND cancelled_at IS NULL;
 SELECT ARRAY(SELECT DISTINCT aa."user" FROM public.activity_assignments aa JOIN public.activities a ON a.id=aa.activity_id WHERE a.occasion=p_occasion) INTO impacted;
 DELETE FROM public.activity_assignments aa USING public.activities a WHERE a.id=aa.activity_id AND a.occasion=p_occasion AND aa."user"=ANY(p_users);
 GET DIAGNOSTICS n=ROW_COUNT;
 IF n=0 THEN RETURN '[]'; END IF;
 UPDATE public.client_aggregate_versions SET version=version+1,updated_at=clock_timestamp() WHERE aggregate_type='activities' AND scope_type='occasion' AND scope_id=p_occasion AND aggregate_id=p_occasion::text;
 SELECT COALESCE(jsonb_agg(jsonb_build_object('component','private_activity','userId',id) ORDER BY id),'[]') INTO impacts FROM unnest(impacted) id JOIN public.occasion_users ou ON ou.occasion=p_occasion AND ou."user"=id WHERE NOT id=ANY(p_users);
 RETURN impacts;
END $$;
REVOKE ALL ON FUNCTION public.remove_user_activity_internal_v1(bigint,uuid[]) FROM PUBLIC,anon,authenticated;

-- SOURCE: activities/canonical_activity_lifecycle.sql
CREATE OR REPLACE FUNCTION public.publish_activities_client_sync_v1(p_occasion bigint,p_command_id uuid,p_expected_version bigint,p_activities_data jsonb,p_history_data jsonb,p_parent_history_id bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE actor uuid:=auth.uid(); b jsonb; v bigint; latest bigint; graph jsonb; history jsonb; old_graph jsonb; previous_history jsonb; hid bigint; live_changed boolean; deleted int; impacts jsonb; replacements jsonb:='[]'; users uuid[]; shift_detail text;
BEGIN
 PERFORM public.assert_canonical_mutation_write_release_internal_v1(p_occasion);
 IF actor IS NULL OR NOT public.can_write_activity_plan(p_occasion) THEN RAISE insufficient_privilege USING MESSAGE='occasion editor required'; END IF;
 IF p_activities_data IS NULL OR jsonb_typeof(p_activities_data)<>'array' OR p_history_data IS NULL OR jsonb_typeof(p_history_data)<>'object' OR octet_length(p_activities_data::text)>2097152 OR octet_length(p_history_data::text)>2097152 THEN RAISE invalid_parameter_value USING MESSAGE='invalid activities aggregate'; END IF;
 b:=public.begin_client_mutation_v1(p_command_id,'activities.publish',p_occasion,actor,encode(extensions.digest(jsonb_build_object('occasion',p_occasion,'expectedVersion',p_expected_version,'activities',p_activities_data,'history',p_history_data,'parentHistoryId',p_parent_history_id)::text,'sha256'),'hex'));
 v:=public.lock_activity_editor_internal_v1(p_occasion);
 IF b->>'disposition'='replay' THEN RETURN b->'response'; END IF;
 SELECT id,activities_data INTO latest,previous_history FROM public.activity_history WHERE occasion_id=p_occasion AND history_type='PUBLISH' ORDER BY id DESC LIMIT 1;
 IF p_expected_version IS DISTINCT FROM v OR p_parent_history_id IS DISTINCT FROM latest THEN RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,jsonb_build_object('version',v,'latestPublishId',latest,'historyId',latest)); END IF;
 graph:=public.normalize_activity_graph_internal_v1(p_occasion,p_activities_data,true);
 IF graph IS DISTINCT FROM public.activity_history_graph_internal_v1(p_occasion,p_history_data-'_consume_autosave') THEN RETURN public.complete_client_mutation_outcome_v1(p_command_id,'rejected',400,jsonb_build_object('version',v,'latestPublishId',latest,'reason','graph_history_mismatch')); END IF;
 history:=public.activity_graph_history_internal_v1(graph); old_graph:=public.current_activity_graph_internal_v1(p_occasion);
 live_changed:=graph IS DISTINCT FROM old_graph OR latest IS NULL;
 IF NOT live_changed AND public.activity_history_graph_internal_v1(p_occasion,previous_history)=graph THEN
  deleted:=public.consume_selected_activity_draft_internal_v1(p_occasion,actor,latest,p_history_data->'_consume_autosave',graph);
  IF deleted=0 THEN RETURN public.complete_client_mutation_outcome_v1(p_command_id,'unchanged',200,jsonb_build_object('version',v,'historyId',latest,'latestPublishId',latest,'draftId',(SELECT id FROM public.activity_history WHERE occasion_id=p_occasion AND user_id=actor AND history_type='AUTOSAVE' ORDER BY id DESC LIMIT 1),'draftConsumed',false)); END IF;
  RETURN public.complete_client_mutation_applied_v1(p_command_id,p_occasion,'activities.publish','activities',jsonb_build_array(jsonb_build_object('entityType','activity_draft','entityId',NULL,'operation','delete','changedFields',jsonb_build_array('draft'))),'{}','[]','[]',jsonb_build_object('version',v,'historyId',latest,'latestPublishId',latest,'draftId',NULL,'draftConsumed',true));
 END IF;
 SELECT ARRAY(SELECT DISTINCT (x->>'user')::uuid FROM jsonb_array_elements(old_graph||graph) a,LATERAL jsonb_array_elements(a->'assignments') x WHERE x->>'user' IS NOT NULL UNION SELECT actor
  UNION SELECT user_id FROM public.volunteer_shift_registrations WHERE occasion_id=p_occasion AND cancelled_at IS NULL) INTO users;
 BEGIN
  PERFORM public.sync_volunteer_offers_internal(p_occasion,graph);
 EXCEPTION WHEN invalid_parameter_value OR check_violation OR invalid_text_representation
  OR invalid_datetime_format OR datetime_field_overflow OR numeric_value_out_of_range THEN
  IF SQLERRM IN ('occupied_volunteer_offer','volunteer_shift_overlap') THEN
    GET STACKED DIAGNOSTICS shift_detail=PG_EXCEPTION_DETAIL;
  END IF;
  RETURN public.complete_client_mutation_outcome_v1(p_command_id,'rejected',400,
    jsonb_build_object('version',v,'latestPublishId',latest,'shiftId',shift_detail,'reason',
      CASE WHEN shift_detail IS NOT NULL THEN SQLERRM ELSE 'invalid_volunteer_offer' END));
 END;
 PERFORM public.replace_activities_graph_internal_v1(p_occasion,graph);
 hid:=public.write_activity_history_internal_v1(p_occasion,actor,history,'PUBLISH',latest,'Published via application');
 deleted:=public.consume_selected_activity_draft_internal_v1(p_occasion,actor,latest,p_history_data->'_consume_autosave',graph);
 UPDATE public.client_aggregate_versions SET version=version+1,updated_at=clock_timestamp() WHERE aggregate_type='activities' AND scope_type='occasion' AND scope_id=p_occasion AND aggregate_id=p_occasion::text RETURNING version INTO v;
 SELECT COALESCE(jsonb_agg(jsonb_build_object('component','private_activity','userId',u) ORDER BY u),'[]') INTO impacts FROM unnest(users) u JOIN public.occasion_users ou ON ou.occasion=p_occasion AND ou."user"=u;
 replacements:=jsonb_build_array(jsonb_build_object('component','private_activity','userId',actor,'payload',(public.get_my_events_and_activities(p_occasion,true)->'data')));
 PERFORM public.retain_activity_history_internal_v1(p_occasion);
 RETURN public.complete_client_mutation_applied_v1(p_command_id,p_occasion,'activities.publish','activities',jsonb_build_array(jsonb_build_object('entityType','activities','entityId',p_occasion,'operation','publish','changedFields',jsonb_build_array('graph','history'))),'{}',impacts,'[]',jsonb_build_object('version',v,'historyId',hid,'latestPublishId',hid,'draftId',(SELECT id FROM public.activity_history WHERE occasion_id=p_occasion AND user_id=actor AND history_type='AUTOSAVE' ORDER BY id DESC LIMIT 1),'draftConsumed',deleted>0,'activities',graph),'{}','[]','user',NULL,replacements);
END $$;
