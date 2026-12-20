-- Require SES sending authorization and reconcile previously verified organizer addresses.
ALTER TABLE public.organizer_email_senders ADD COLUMN sender_policy_synced_at timestamptz;
DROP INDEX public.organizer_email_senders_due_dns_idx;
CREATE INDEX organizer_email_senders_due_dns_idx ON public.organizer_email_senders(next_dns_check_at,id)
  WHERE (verified_at IS NULL OR sender_policy_synced_at IS NULL) AND disabled_at IS NULL AND dkim_records <> '[]'::jsonb;
DROP FUNCTION public.verify_organizer_email_sender(uuid,text);

-- SOURCE: organizer_email/settings.sql
CREATE OR REPLACE FUNCTION public.manage_organizer_email_senders(p_unit bigint,p_action text,p_input jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_verified boolean; v_address text; v_sender public.organizer_email_senders;
BEGIN
 IF auth.uid() IS NULL OR NOT coalesce(public.get_is_manager_on_unit(p_unit),false)
   OR public.is_demo_unit(p_unit) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_forbidden';
 END IF;
 IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' OR octet_length(p_input::text)>4096 THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_input';
 END IF;
 IF p_action<>'list' THEN
  -- Serialize address changes and defaults for this organizer.
  PERFORM 1 FROM public.units WHERE id=p_unit FOR UPDATE;
  PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=p_unit FOR SHARE;
  IF NOT coalesce(public.get_is_manager_on_unit(p_unit),false) THEN
   RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_forbidden';
  END IF;
 END IF;
 v_verified:=public.get_verified_unit_identity_internal(p_unit) IS NOT NULL;
 IF p_action='request' THEN
  IF NOT v_verified THEN RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_verification_required'; END IF;
  v_address:=lower(btrim(p_input->>'address'));
  IF public.email_address_is_valid(v_address) IS NOT TRUE OR length(v_address)>254
   OR split_part(v_address,'@',2) !~ '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.])+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
   OR split_part(v_address,'@',2) ~ '(^|[.])(festapp[.]net|vstupenky[.]online)$' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_sender';
  END IF;
  SELECT * INTO v_sender FROM public.organizer_email_senders WHERE unit_id=p_unit AND address=v_address;
  IF NOT FOUND OR v_sender.disabled_at IS NOT NULL THEN
   IF (SELECT count(*) FROM public.organizer_email_senders WHERE unit_id=p_unit AND disabled_at IS NULL)>=10 THEN
    RAISE SQLSTATE 'PT429' USING MESSAGE='organizer_email_sender_limit';
   END IF;
   INSERT INTO public.organizer_email_senders(unit_id,address,challenge)
   VALUES(p_unit,v_address,coalesce((SELECT challenge FROM public.organizer_email_senders
     WHERE unit_id=p_unit AND domain=split_part(v_address,'@',2) AND disabled_at IS NULL
     ORDER BY created_at LIMIT 1),encode(extensions.gen_random_bytes(24),'hex')))
   ON CONFLICT(unit_id,address) DO UPDATE SET challenge=excluded.challenge,verified_at=NULL,disabled_at=NULL,dkim_records='[]',next_dns_check_at=now(),sender_policy_synced_at=NULL;
  END IF;
 ELSIF p_action IN ('disable','newsletter','order_default') THEN
  IF p_input->>'senderId' IS NOT NULL THEN
   SELECT * INTO v_sender FROM public.organizer_email_senders
   WHERE id=(p_input->>'senderId')::uuid AND unit_id=p_unit AND disabled_at IS NULL FOR UPDATE;
   IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='organizer_email_sender_missing'; END IF;
  END IF;
  IF p_action='disable' AND v_sender.id IS NOT NULL THEN
   UPDATE public.organizer_email_senders SET disabled_at=clock_timestamp() WHERE id=v_sender.id;
   UPDATE public.organizer_email_sender_defaults SET order_sender_id=NULL WHERE unit_id=p_unit AND order_sender_id=v_sender.id;
  ELSIF p_action='newsletter' AND v_sender.id IS NOT NULL AND jsonb_typeof(p_input->'enabled')='boolean' THEN
   IF p_input->'enabled'='true'::jsonb AND (NOT v_verified OR v_sender.verified_at IS NULL) THEN
    RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_verification_required';
   END IF;
   UPDATE public.organizer_email_senders SET allow_newsletter=(p_input->>'enabled')::boolean WHERE id=v_sender.id;
  ELSIF p_action='order_default' THEN
   IF v_sender.id IS NOT NULL AND (NOT v_verified OR v_sender.verified_at IS NULL) THEN
    RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_verification_required';
   END IF;
   INSERT INTO public.organizer_email_sender_defaults(unit_id,order_sender_id) VALUES(p_unit,v_sender.id)
   ON CONFLICT(unit_id) DO UPDATE SET order_sender_id=excluded.order_sender_id;
  ELSE
   RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_input';
  END IF;
 ELSIF p_action<>'list' THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_input';
 END IF;
 RETURN jsonb_build_object('verified',v_verified,
  'orderSenderId',(SELECT order_sender_id FROM public.organizer_email_sender_defaults WHERE unit_id=p_unit),
  'senders',coalesce((SELECT jsonb_agg(jsonb_build_object(
    'id',d.id,'address',d.address,'verified',d.verified_at IS NOT NULL,'allowNewsletter',d.allow_newsletter,
    'dnsName','_festapp-newsletter.'||d.domain,'dnsValue',d.challenge,'dkimRecords',d.dkim_records) ORDER BY d.address)
    FROM public.organizer_email_senders d WHERE d.unit_id=p_unit AND d.disabled_at IS NULL),'[]'));
END $$;
REVOKE ALL ON FUNCTION public.manage_organizer_email_senders(bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.manage_organizer_email_senders(bigint,text,jsonb) TO authenticated;

-- SOURCE: organizer_email/provisioning.sql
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

-- SOURCE: organizer_email/dns_recovery.sql
-- Reserve staged senders before checking DNS or reconciling authorization on verified addresses.
CREATE OR REPLACE FUNCTION public.claim_organizer_sender_dns_checks()
RETURNS TABLE(id uuid, domain text, challenge text) LANGUAGE plpgsql SECURITY DEFINER
SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN QUERY
 WITH due AS (
  SELECT s.id FROM public.organizer_email_senders s
  WHERE (s.verified_at IS NULL OR s.sender_policy_synced_at IS NULL)
    AND s.disabled_at IS NULL AND s.dkim_records <> '[]'::jsonb
    AND s.next_dns_check_at<=now() AND public.get_verified_unit_identity_internal(s.unit_id) IS NOT NULL
  ORDER BY s.next_dns_check_at,s.id LIMIT 10 FOR UPDATE SKIP LOCKED
 )
 UPDATE public.organizer_email_senders s SET next_dns_check_at=now()+interval '30 minutes'
 FROM due WHERE s.id=due.id RETURNING s.id,s.domain,s.challenge;
END $$;
REVOKE ALL ON FUNCTION public.claim_organizer_sender_dns_checks() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.claim_organizer_sender_dns_checks() TO service_role;

CREATE OR REPLACE FUNCTION public.wake_organizer_sender_dns_checks()
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE worker text;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.organizer_email_senders s
  WHERE (s.verified_at IS NULL OR s.sender_policy_synced_at IS NULL)
    AND s.disabled_at IS NULL AND s.dkim_records <> '[]'::jsonb
    AND s.next_dns_check_at<=now() AND public.get_verified_unit_identity_internal(s.unit_id) IS NOT NULL)
 THEN RETURN; END IF;
 SELECT worker_url INTO worker FROM public.email_capacity WHERE NOT paused;
 IF worker !~ '/process-email-queue$' OR worker IS NULL THEN RETURN; END IF;
 PERFORM net.http_post(
  url:=regexp_replace(worker,'/process-email-queue$','/organizer-email-sender'),
  body:=jsonb_build_object('requestSecret',public.generate_request_secret(120)),
  timeout_milliseconds:=60000);
END $$;
REVOKE ALL ON FUNCTION public.wake_organizer_sender_dns_checks() FROM PUBLIC,anon,authenticated,service_role;

SELECT cron.schedule('festapp_organizer_sender_dns','*/5 * * * *','SELECT public.wake_organizer_sender_dns_checks()');
