-- SOURCE: database/functions/activities/volunteer_signup.sql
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
