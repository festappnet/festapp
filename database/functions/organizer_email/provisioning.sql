-- The worker calls this after checking DNS, SES verification and sending authorization.
CREATE OR REPLACE FUNCTION public.verify_organizer_email_sender(p_sender uuid,p_challenge text,p_policy_name text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 s public.organizer_email_senders;
 identity jsonb;
 organization_id bigint;
 recipient text;
 locale text;
 verified_time timestamptz;
 message jsonb;
BEGIN
 PERFORM public.require_service_role();
 IF p_policy_name IS DISTINCT FROM 'FestappOrganizerGateway' THEN RETURN false; END IF;
 SELECT unit_id INTO s.unit_id FROM public.organizer_email_senders WHERE id=p_sender;
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT organization INTO organization_id FROM public.units WHERE id=s.unit_id FOR UPDATE;
 PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=s.unit_id FOR SHARE;
 SELECT * INTO s FROM public.organizer_email_senders WHERE id=p_sender FOR UPDATE;
 IF NOT FOUND OR s.challenge IS DISTINCT FROM p_challenge OR s.disabled_at IS NOT NULL THEN RETURN false; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('newsletter-sender:'||s.domain,0));
 IF EXISTS(SELECT 1 FROM public.organizer_email_senders d
   WHERE d.domain=s.domain AND d.unit_id<>s.unit_id AND d.verified_at IS NOT NULL AND d.disabled_at IS NULL) THEN
  RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_sender_domain_in_use';
 END IF;
 identity:=public.get_verified_unit_identity_internal(s.unit_id);
 IF identity IS NULL THEN RETURN false; END IF;
 IF jsonb_array_length(s.dkim_records)<>3 THEN RETURN false; END IF;
 IF s.verified_at IS NOT NULL THEN
  UPDATE public.organizer_email_senders SET sender_policy_synced_at=clock_timestamp()
  WHERE id=s.id AND sender_policy_synced_at IS NULL;
  RETURN true;
 END IF;
 verified_time:=clock_timestamp();
 UPDATE public.organizer_email_senders SET verified_at=verified_time,sender_policy_synced_at=verified_time WHERE id=s.id;

 -- Send from the platform to the current verified organizer's contact address.
 recipient:=public.normalize_order_email_contact(identity->>'contactEmail');
 IF public.email_address_is_valid(recipient) IS TRUE THEN
  SELECT data->>'DEFAULT_LANGUAGE' INTO locale FROM public.organizations WHERE id=organization_id;
  message:=public.enqueue_email('custom',jsonb_build_object('organization',organization_id,'unit',s.unit_id),
   recipient,jsonb_build_object('senderId',s.id,'address',s.address,'verifiedAt',verified_time,'lang',locale),
   'organizer-sender-verified:'||s.id||':'||extract(epoch FROM verified_time),
   'ORGANIZER_SENDER_VERIFIED',now(),now()+interval '30 days');
  UPDATE public.email_messages SET tracking_policy='disabled' WHERE message_id=(message->>'message_id')::uuid;
 END IF;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.verify_organizer_email_sender(uuid,text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.verify_organizer_email_sender(uuid,text,text) TO service_role;

CREATE OR REPLACE FUNCTION public.stage_organizer_email_sender_dkim(p_sender uuid,p_challenge text,p_records jsonb)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE s public.organizer_email_senders; value jsonb; token text;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO s FROM public.organizer_email_senders WHERE id=p_sender FOR UPDATE;
 IF NOT FOUND OR s.challenge IS DISTINCT FROM p_challenge OR s.disabled_at IS NOT NULL THEN RETURN false; END IF;
 IF jsonb_typeof(p_records) IS DISTINCT FROM 'array' OR jsonb_array_length(p_records)<>3 THEN RETURN false; END IF;
 FOR value IN SELECT element FROM jsonb_array_elements(p_records) element LOOP
   token:=split_part(value->>'name','.',1);
   IF token IS NULL OR token !~ '^[a-z0-9]{20,64}$'
     OR (value->>'name') IS DISTINCT FROM token||'._domainkey.'||s.domain
     OR (value->>'value') !~ ('^'||token||'[.]dkim([.][a-z0-9-]+)*[.]amazonses[.]com$')
     OR (value->>'value') IS NULL THEN RETURN false; END IF;
 END LOOP;
 UPDATE public.organizer_email_senders SET dkim_records=p_records WHERE id=s.id;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.stage_organizer_email_sender_dkim(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.stage_organizer_email_sender_dkim(uuid,text,jsonb) TO service_role;
