-- Recipient identity facts protect the existing team-account invitation path.
-- This selects a delivery mode; it never grants the requesting actor permission.
CREATE OR REPLACE FUNCTION public.team_access_notice_rule(p_editor boolean,p_viewer boolean,p_manager boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT coalesce(p_editor,false) OR coalesce(p_viewer,false) OR coalesce(p_manager,false);
$$;
REVOKE ALL ON FUNCTION public.team_access_notice_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.team_access_notice_rule(boolean,boolean,boolean) TO postgres;

-- App-link delivery is a participant-management mutation. Recheck the verified
-- actor and stored recipient scope at durable enqueue, including dedupe replay.
CREATE OR REPLACE FUNCTION public.enqueue_participant_notice_for_actor_v1(
 p_actor uuid,p_kind text,p_context jsonb,p_recipient text,p_sealed jsonb,p_dedupe text,
 p_content_hash text,p_code text,p_expires timestamptz DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE resource public.occasions; recipient uuid:=(p_context->>'recipient_user')::uuid;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO resource FROM public.occasions WHERE id=(p_context->>'occasion')::bigint FOR SHARE;
 IF NOT FOUND OR coalesce(p_kind='app_links' AND p_code='APP_LINKS',false) IS NOT TRUE
   OR p_actor IS NULL OR public.is_demo_occasion(resource.id)
   OR (p_context->>'organization')::bigint IS DISTINCT FROM resource.organization
   OR (p_context->>'unit')::bigint IS DISTINCT FROM resource.unit
   OR NOT public.can_manage_occasion_users_as_actor_internal_v1(p_actor,resource.id)
   OR NOT EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=resource.id AND "user"=recipient
     AND (p_code='APP_LINKS' OR public.team_access_notice_rule(is_editor,is_editor_view,is_manager))) THEN
  RAISE insufficient_privilege USING MESSAGE='app links participant management required';
 END IF;
 RETURN public.enqueue_prepared_email(p_kind,p_context||jsonb_build_object('actor_id',p_actor,
   'organization',resource.organization,'unit',resource.unit,'occasion',resource.id),
   p_recipient,p_sealed,p_dedupe,p_content_hash,p_code,p_expires);
END $$;
REVOKE ALL ON FUNCTION public.enqueue_participant_notice_for_actor_v1(uuid,text,jsonb,text,jsonb,text,text,text,timestamptz) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.enqueue_participant_notice_for_actor_v1(uuid,text,jsonb,text,jsonb,text,text,text,timestamptz) TO service_role;
