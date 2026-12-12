-- The provisioning worker calls this after checking the exact DNS proof and SES identity.
CREATE OR REPLACE FUNCTION public.verify_organizer_email_sender(p_sender uuid,p_challenge text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE s public.organizer_email_senders;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO s FROM public.organizer_email_senders WHERE id=p_sender FOR UPDATE;
 IF NOT FOUND OR s.challenge IS DISTINCT FROM p_challenge OR s.disabled_at IS NOT NULL THEN RETURN false; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('newsletter-sender:'||s.domain,0));
 IF EXISTS(SELECT 1 FROM public.organizer_email_senders d
   WHERE d.domain=s.domain AND d.unit_id<>s.unit_id AND d.verified_at IS NOT NULL AND d.disabled_at IS NULL) THEN
  RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_sender_domain_in_use';
 END IF;
 IF public.get_verified_unit_identity_internal(s.unit_id) IS NULL THEN RETURN false; END IF;
 UPDATE public.organizer_email_senders SET verified_at=clock_timestamp() WHERE id=s.id;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.verify_organizer_email_sender(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.verify_organizer_email_sender(uuid,text) TO service_role;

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
