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
