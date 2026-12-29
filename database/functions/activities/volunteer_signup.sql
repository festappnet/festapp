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
 DELETE FROM public.volunteer_signup_links WHERE occasion_id=NEW.occasion AND user_id=NEW."user";
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.cancel_revoked_volunteer_shifts_internal() FROM PUBLIC,anon,authenticated,service_role;

CREATE TRIGGER cancel_revoked_volunteer_shifts
AFTER UPDATE OF is_approved,data ON public.occasion_users
FOR EACH ROW WHEN (
 OLD.is_approved IS TRUE AND OLD.data->'is_volunteer'='true'::jsonb AND
 (NEW.is_approved IS NOT TRUE OR NEW.data->'is_volunteer' IS DISTINCT FROM 'true'::jsonb)
) EXECUTE FUNCTION public.cancel_revoked_volunteer_shifts_internal();

CREATE OR REPLACE FUNCTION public.volunteer_member_eligible_internal(p_occasion bigint,p_member uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM public.occasion_users ou JOIN public.occasions o ON o.id=ou.occasion
 JOIN public.user_info u ON u.id=ou."user" AND u.organization=o.organization
 JOIN auth.users account ON account.id=u.id AND account.deleted_at IS NULL
   AND NOT account.is_anonymous AND (account.banned_until IS NULL OR account.banned_until<=now())
 WHERE ou.occasion=p_occasion AND ou."user"=p_member AND ou.is_approved IS TRUE
   AND ou.data->'is_volunteer'='true'::jsonb);
$$;

CREATE OR REPLACE FUNCTION public.can_book_volunteer_shift(p_occasion bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.volunteer_member_eligible_internal(p_occasion,auth.uid());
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
   'personalOnly',coalesce(c.personal_links_only,false),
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
   'activityParticipants',coalesce((
     WITH participation AS (
       SELECT a.id AS activity_id,x."user" AS user_id,false AS registered,true AS assigned,
         NULL::timestamptz AS starts_at,NULL::timestamptz AS ends_at
       FROM public.activities a JOIN public.activity_assignments x ON x.activity_id=a.id
       WHERE a.occasion=o.id
       UNION ALL
       SELECT s.activity_id,r.user_id,true,false,s.starts_at,s.ends_at
       FROM public.volunteer_shift_offers s JOIN public.volunteer_shift_registrations r
         ON r.occasion_id=s.occasion_id AND r.shift_id=s.id
       WHERE s.occasion_id=o.id AND s.active AND r.cancelled_at IS NULL
     ), people AS (
       SELECT activity_id,user_id,bool_or(registered) AS registered,bool_or(assigned) AS assigned,
         coalesce(jsonb_agg(DISTINCT jsonb_build_array(starts_at,ends_at))
           FILTER (WHERE registered),'[]') AS registration_times
       FROM participation GROUP BY activity_id,user_id
     ), rosters AS (
       SELECT p.activity_id,jsonb_agg(jsonb_build_object('user',p.user_id,
         'name',concat_ws(' ',u.name,u.surname),'registered',p.registered,'assigned',p.assigned,
         'registrationTimes',p.registration_times)
         ORDER BY u.surname,u.name,p.user_id) AS participants
       FROM people p JOIN public.user_info u ON u.id=p.user_id GROUP BY p.activity_id
     )
     SELECT jsonb_object_agg(activity_id,participants) FROM rosters
   ),'{}'),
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
 INSERT INTO public.volunteer_signup_settings(occasion_id,is_open,target_points) VALUES(p_occasion,p_open,p_target)
 ON CONFLICT(occasion_id) DO UPDATE SET is_open=excluded.is_open,target_points=excluded.target_points;
 RETURN public.get_volunteer_signup_admin(p_occasion);
END $$;

CREATE OR REPLACE FUNCTION public.volunteer_signup_page_internal(p_occasion bigint,p_member uuid,p_preview boolean)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object(
   'title',o.title,'timezone',coalesce(o.data->>'timezone','Europe/Prague'),
   'open',coalesce(c.is_open,false),'target',c.target_points,'eligible',public.volunteer_member_eligible_internal(o.id,p_member),
   'shifts',coalesce((
     WITH roster AS (
       SELECT shift_id,count(*) AS occupied,bool_or(user_id=p_member) AS mine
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
 WHERE o.id=p_occasion;
$$;

CREATE OR REPLACE FUNCTION public.get_public_volunteer_signup(p_organization bigint,p_link text,p_preview boolean DEFAULT false)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT CASE
   WHEN p_preview IS NOT TRUE AND c.personal_links_only AND NOT public.can_book_volunteer_shift(o.id)
     THEN jsonb_build_object('personalLinkRequired',true)
   ELSE public.volunteer_signup_page_internal(o.id,auth.uid(),p_preview IS TRUE)
 END
 FROM public.occasions o LEFT JOIN public.volunteer_signup_settings c ON c.occasion_id=o.id
 WHERE o.organization=p_organization AND o.id=public.resolve_occasion_link_internal(p_link,p_organization)
   AND o.is_hidden IS NOT TRUE
   AND (CASE WHEN p_preview THEN public.can_read_activity_editor(o.id) IS TRUE
         ELSE c.occasion_id IS NOT NULL END);
$$;

-- Both entry points hold the occasion lock and authorize the member before this write.
CREATE OR REPLACE FUNCTION public.mutate_volunteer_signup_internal(
 p_shift uuid,member uuid,p_command_id uuid,p_join boolean,p_admin_cancel boolean,command text,p_actor_kind text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE o public.volunteer_shift_offers%rowtype; r public.volunteer_shift_registrations%rowtype; reason text;
BEGIN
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
 ELSIF NOT p_admin_cancel AND o.starts_at<=now() THEN reason:='started';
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
   jsonb_build_object('registrationId',r.id),'{}','[]',p_actor_kind);
END $$;

CREATE OR REPLACE FUNCTION public.change_volunteer_signup(
 p_organization bigint,p_link text,p_shift uuid,p_command_id uuid,p_join boolean,p_registration uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE actor uuid:=auth.uid(); member uuid; o public.volunteer_shift_offers%rowtype;
        b jsonb; command text;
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
 RETURN public.mutate_volunteer_signup_internal(p_shift,member,p_command_id,p_join,p_registration IS NOT NULL,command,'user');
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

REVOKE ALL ON FUNCTION public.volunteer_member_eligible_internal(bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.volunteer_signup_page_internal(bigint,uuid,boolean) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.mutate_volunteer_signup_internal(uuid,uuid,uuid,boolean,boolean,text,text) FROM PUBLIC,anon,authenticated,service_role;
