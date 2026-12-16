ALTER TABLE mail.webmail_settings ADD COLUMN paid_participant_allowlist boolean NOT NULL DEFAULT false;

-- The index stays current when an order is paid, cancelled or its contact is corrected.
CREATE INDEX webmail_paid_order_email ON eshop.orders(lower(btrim(data->>'email')),occasion)
 WHERE state IN ('paid','sent') AND price>0;

-- Keep the existing transport call for unauthenticated senders and older Workers.
-- The Worker supplies this additional argument only after aligned DMARC passes.
CREATE OR REPLACE FUNCTION public.webmail_reserve_classification(
 p_mailbox uuid,p_recipient text,p_digest text,p_authenticated_from text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE sender_email text:=lower(btrim(p_authenticated_from)); org bigint;
BEGIN
 PERFORM public.require_service_role();
 IF length(sender_email) BETWEEN 3 AND 254 AND sender_email ~ '^[^@[:space:]]+@[^@[:space:]]+$' THEN
  SELECT s.organization INTO org
  FROM mail.webmail_addresses a JOIN mail.webmail_settings s USING(organization)
  JOIN mail.webmail_domains d ON d.domain=a.domain AND d.organization=s.organization
  WHERE a.address=lower(btrim(p_recipient)) AND a.mailbox=p_mailbox
   AND s.enabled AND s.receive AND d.receive AND s.paid_participant_allowlist;
  IF org IS NOT NULL AND EXISTS(
   SELECT 1 FROM eshop.orders o JOIN public.occasions c ON c.id=o.occasion
   WHERE o.state IN ('paid','sent') AND o.price>0 AND lower(btrim(o.data->>'email'))=sender_email AND c.organization=org
  ) THEN RETURN '{"allowed":false,"paidParticipant":true}'; END IF;
 END IF;
 RETURN public.webmail_reserve_classification(p_mailbox,p_recipient,p_digest);
END $$;
REVOKE ALL ON FUNCTION public.webmail_reserve_classification(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_reserve_classification(uuid,text,text,text) TO service_role;
