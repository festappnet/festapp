CREATE OR REPLACE FUNCTION public.organizer_order_sender_internal(p_unit bigint,p_organization bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',s.id,'address',s.address,'challenge',s.challenge,
  'verifiedAt',s.verified_at,'organizerRevision',identity.value->'revision')
 FROM public.organizer_email_sender_defaults prefs
 JOIN public.units u ON u.id=prefs.unit_id AND u.organization=p_organization
 JOIN public.organizer_email_senders s ON s.id=prefs.order_sender_id AND s.unit_id=u.id
 CROSS JOIN LATERAL (SELECT public.get_verified_unit_identity_internal(u.id) value OFFSET 0) identity
 WHERE prefs.unit_id=p_unit AND s.disabled_at IS NULL AND s.verified_at IS NOT NULL AND identity.value IS NOT NULL
   AND NOT public.is_demo_unit(u.id);
$$;
REVOKE ALL ON FUNCTION public.organizer_order_sender_internal(bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_organizer_order_email_sender(p_message uuid,p_token uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN (
  SELECT jsonb_build_object('sender',public.organizer_order_sender_internal(m.unit,m.organization))
  FROM public.email_messages m
  WHERE m.message_id=p_message AND m.lease_token=p_token AND m.lease_until>now()
   AND m.workflow_state IN ('preparing','sending') AND m.message_kind='webmail_unread_digest'
   AND CASE WHEN m.message_kind='webmail_unread_digest' THEN public.webmail_digest_valid_internal(m) ELSE false END
  UNION ALL
  SELECT jsonb_build_object('sender',public.organizer_order_sender_internal(o.unit,m.organization),
    'priorResolution',(SELECT a.sender_resolution FROM public.email_attempts a
      WHERE a.message_id=m.message_id AND a.lease_token IS DISTINCT FROM p_token AND a.sender_resolution IS NOT NULL
      ORDER BY a.began_at DESC,a.attempt_id DESC LIMIT 1))
  FROM public.email_messages m
  JOIN public.occasions o ON o.id=m.occasion AND o.unit=m.unit AND o.organization=m.organization
  JOIN eshop.orders ord ON ord.id=m.order_id AND ord.occasion=o.id
  WHERE m.message_id=p_message AND m.lease_token=p_token AND m.lease_until>now()
   AND m.workflow_state IN ('preparing','sending') AND NOT public.is_demo_occasion(o.id)
   AND m.message_kind IN ('order_confirmation','order_reminder','order_payment_notice','order_update','order_storno','order_tickets')
 );
END $$;
REVOKE ALL ON FUNCTION public.get_organizer_order_email_sender(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_organizer_order_email_sender(uuid,uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.record_organizer_order_sender_attempt(p_attempt uuid,p_token uuid,p_address text,p_resolution text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF public.email_address_is_valid(p_address) IS NOT TRUE OR p_resolution NOT IN ('organizer','platform_fallback') THEN
  RETURN false;
 END IF;
 UPDATE public.email_attempts a SET submitted_from=p_address,sender_resolution=p_resolution
 FROM public.email_messages m WHERE a.attempt_id=p_attempt AND a.lease_token=p_token AND a.state='sending'
   AND a.submitted_from IS NULL AND m.message_id=a.message_id AND m.lease_token=p_token
   AND m.lease_until>now() AND (
    (m.message_kind='webmail_unread_digest' AND p_resolution='organizer'
     AND public.organizer_order_sender_internal(m.unit,m.organization)->>'address'=p_address
     AND CASE WHEN m.message_kind='webmail_unread_digest' THEN public.webmail_digest_valid_internal(m) ELSE false END)
    OR (m.order_id IS NOT NULL
   AND m.message_kind IN ('order_confirmation','order_reminder','order_payment_notice','order_update','order_storno','order_tickets')));
 RETURN FOUND;
END $$;
REVOKE ALL ON FUNCTION public.record_organizer_order_sender_attempt(uuid,uuid,text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.record_organizer_order_sender_attempt(uuid,uuid,text,text) TO service_role;
