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
