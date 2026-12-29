-- Personal volunteer links share the ordinary signup transaction.
SET LOCAL lock_timeout='2s';

-- SOURCE: activities/volunteer_personal_link_schema.sql
ALTER TABLE public.volunteer_signup_settings
 ADD COLUMN personal_links_only boolean NOT NULL DEFAULT false;

CREATE TABLE public.volunteer_signup_links (
 id uuid PRIMARY KEY DEFAULT extensions.gen_random_uuid(),
 occasion_id bigint NOT NULL,
 user_id uuid NOT NULL,
 token_hash bytea NOT NULL UNIQUE,
 expires_at timestamptz NOT NULL,
 UNIQUE (occasion_id,user_id),
 FOREIGN KEY (occasion_id,user_id) REFERENCES public.occasion_users(occasion,"user") ON DELETE CASCADE
);

ALTER TABLE public.volunteer_signup_links ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.volunteer_signup_links FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: activities/volunteer_signup.sql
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
REVOKE ALL ON FUNCTION public.volunteer_member_eligible_internal(bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.volunteer_signup_page_internal(bigint,uuid,boolean) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.mutate_volunteer_signup_internal(uuid,uuid,uuid,boolean,boolean,text,text) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: activities/volunteer_personal_links.sql
CREATE OR REPLACE FUNCTION public.get_volunteer_signup_links(p_occasion bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object(
   'personalOnly',coalesce(c.personal_links_only,false),
   'volunteers',coalesce((
     SELECT jsonb_agg(jsonb_build_object(
       'id',u.id,'name',concat_ws(' ',u.name,u.surname),
       'eligible',public.volunteer_member_eligible_internal(o.id,u.id),
       'linkId',l.id,'expiresAt',l.expires_at) ORDER BY u.surname,u.name,u.id)
     FROM public.occasion_users m JOIN public.user_info u ON u.id=m."user"
     LEFT JOIN public.volunteer_signup_links l ON l.occasion_id=m.occasion AND l.user_id=m."user"
     WHERE m.occasion=o.id AND m.data->'is_volunteer'='true'::jsonb
       AND (l.id IS NOT NULL OR public.volunteer_member_eligible_internal(o.id,u.id))
   ),'[]')
 )
 FROM public.occasions o LEFT JOIN public.volunteer_signup_settings c ON c.occasion_id=o.id
 WHERE o.id=p_occasion AND public.can_write_activity_plan(o.id) IS TRUE;
$$;

CREATE OR REPLACE FUNCTION public.set_volunteer_signup_link_mode(p_occasion bigint,p_personal_only boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.check_occasion_writable(p_occasion);
 PERFORM public.lock_activity_aggregate_internal_v1(p_occasion);
 IF p_personal_only IS NULL OR public.can_write_activity_plan(p_occasion) IS NOT TRUE THEN
   RAISE insufficient_privilege;
 END IF;
 INSERT INTO public.volunteer_signup_settings(occasion_id,personal_links_only)
 VALUES(p_occasion,p_personal_only)
 ON CONFLICT(occasion_id) DO UPDATE SET personal_links_only=excluded.personal_links_only;
END $$;

CREATE OR REPLACE FUNCTION public.set_volunteer_signup_link(p_occasion bigint,p_member uuid,p_issue boolean,p_expected_link uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE token text; expiry timestamptz; current_link uuid; new_link uuid;
BEGIN
 PERFORM public.check_occasion_writable(p_occasion);
 PERFORM public.lock_activity_aggregate_internal_v1(p_occasion);
 IF p_issue IS NULL OR public.can_write_activity_plan(p_occasion) IS NOT TRUE THEN
   RAISE insufficient_privilege;
 END IF;
 SELECT id INTO current_link FROM public.volunteer_signup_links
 WHERE occasion_id=p_occasion AND user_id=p_member;
 IF current_link IS DISTINCT FROM p_expected_link THEN
   RAISE serialization_failure USING MESSAGE='volunteer personal link changed';
 END IF;
 IF NOT p_issue THEN
   DELETE FROM public.volunteer_signup_links WHERE occasion_id=p_occasion AND user_id=p_member;
   RETURN jsonb_build_object('expiresAt',NULL);
 END IF;

 PERFORM 1 FROM public.occasion_users m WHERE m.occasion=p_occasion AND m."user"=p_member FOR SHARE;
 IF NOT FOUND OR NOT public.volunteer_member_eligible_internal(p_occasion,p_member) THEN
   RAISE insufficient_privilege;
 END IF;
 SELECT coalesce(end_time,clock_timestamp()+interval '1 year') INTO expiry
 FROM public.occasions WHERE id=p_occasion;
 IF expiry<=clock_timestamp() THEN RAISE invalid_parameter_value USING MESSAGE='occasion has ended'; END IF;

 token:=encode(extensions.gen_random_bytes(32),'hex');
 INSERT INTO public.volunteer_signup_links(occasion_id,user_id,token_hash,expires_at)
 VALUES(p_occasion,p_member,extensions.digest(token,'sha256'),expiry)
 ON CONFLICT(occasion_id,user_id) DO UPDATE SET
   id=excluded.id,token_hash=excluded.token_hash,expires_at=excluded.expires_at
 RETURNING id INTO new_link;
 RETURN jsonb_build_object('linkId',new_link,'token',token,'expiresAt',expiry);
END $$;

CREATE OR REPLACE FUNCTION public.resolve_volunteer_signup_link_internal(
 p_organization bigint,p_link text,p_token text)
RETURNS public.volunteer_signup_links LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT l.*
 FROM public.volunteer_signup_links l JOIN public.occasions o ON o.id=l.occasion_id
 WHERE length(p_token)=64 AND l.token_hash=extensions.digest(p_token,'sha256')
   AND o.organization=p_organization AND o.is_hidden IS NOT TRUE
   AND o.id=public.resolve_occasion_link_internal(p_link,p_organization)
   AND l.expires_at>statement_timestamp() AND (o.end_time IS NULL OR o.end_time>statement_timestamp())
   AND public.volunteer_member_eligible_internal(o.id,l.user_id);
$$;

CREATE OR REPLACE FUNCTION public.get_volunteer_signup_by_link(p_organization bigint,p_link text,p_token text)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.volunteer_signup_page_internal(l.occasion_id,l.user_id,false)
   || jsonb_build_object('linkId',l.id)
 FROM public.resolve_volunteer_signup_link_internal(p_organization,p_link,p_token) l
 WHERE l.id IS NOT NULL;
$$;

CREATE OR REPLACE FUNCTION public.change_volunteer_signup_by_link(
 p_organization bigint,p_link text,p_token text,p_shift uuid,p_command_id uuid,p_join boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE link public.volunteer_signup_links; receipt jsonb; command text;
BEGIN
 IF auth.uid() IS NOT NULL OR p_join IS NULL THEN RAISE insufficient_privilege; END IF;
 link:=public.resolve_volunteer_signup_link_internal(p_organization,p_link,p_token);
 IF link.id IS NULL OR NOT EXISTS(
   SELECT 1 FROM public.volunteer_shift_offers WHERE id=p_shift AND occasion_id=link.occasion_id
 ) THEN RAISE insufficient_privilege; END IF;
 command:=CASE WHEN p_join THEN 'volunteers.link.join' ELSE 'volunteers.link.cancel' END;
 receipt:=public.begin_anonymous_client_mutation_v1(p_command_id,command,link.occasion_id,link.id,
   encode(extensions.digest(jsonb_build_array(p_shift,p_join)::text,'sha256'),'hex'));

 PERFORM public.lock_activity_aggregate_internal_v1(link.occasion_id);
 PERFORM 1 FROM public.occasion_users m
 WHERE m.occasion=link.occasion_id AND m."user"=link.user_id FOR SHARE;
 IF NOT FOUND OR link.expires_at<=clock_timestamp()
   OR (public.resolve_volunteer_signup_link_internal(p_organization,p_link,p_token)).id
   IS DISTINCT FROM link.id THEN RAISE insufficient_privilege; END IF;
 IF receipt->>'disposition'='replay' THEN RETURN receipt->'response'; END IF;
 RETURN public.mutate_volunteer_signup_internal(p_shift,link.user_id,p_command_id,p_join,false,command,'unknown');
END $$;

REVOKE ALL ON FUNCTION public.get_volunteer_signup_links(bigint) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.set_volunteer_signup_link_mode(bigint,boolean) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.set_volunteer_signup_link(bigint,uuid,boolean,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.resolve_volunteer_signup_link_internal(bigint,text,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.get_volunteer_signup_by_link(bigint,text,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.change_volunteer_signup_by_link(bigint,text,text,uuid,uuid,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_volunteer_signup_links(bigint) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_volunteer_signup_link_mode(bigint,boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_volunteer_signup_link(bigint,uuid,boolean,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_volunteer_signup_by_link(bigint,text,text) TO anon;
GRANT EXECUTE ON FUNCTION public.change_volunteer_signup_by_link(bigint,text,text,uuid,uuid,boolean) TO anon;
