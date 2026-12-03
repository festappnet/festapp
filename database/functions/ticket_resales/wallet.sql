-- Provider projections and reconciliation take a Wallet identity. Resolve it
-- to the existing inventory ticket only within the trusted Wallet domain.
CREATE OR REPLACE FUNCTION public.ticket_wallet_source_ticket_internal(p_wallet_ticket bigint)
RETURNS bigint LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT CASE WHEN c.transfer_id IS NULL THEN p_wallet_ticket ELSE r.ticket_id END
 FROM (SELECT p_wallet_ticket AS id) input
 LEFT JOIN eshop.ticket_wallet_capabilities c ON c.ticket_id=input.id
 LEFT JOIN eshop.ticket_transfers r ON r.id=c.transfer_id AND r.state='completed';
$$;

CREATE OR REPLACE FUNCTION public.prepare_ticket_transfer_wallet_internal(p_transfer uuid)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE r eshop.ticket_transfers; o public.occasions; f jsonb;
BEGIN
 SELECT * INTO r FROM eshop.ticket_transfers WHERE id=p_transfer AND state='completed';
 IF r.id IS NULL THEN RETURN; END IF;
 SELECT * INTO o FROM public.occasions WHERE id=r.occasion_id AND organization=r.organization_id;
 SELECT feature INTO f FROM jsonb_array_elements(o.features) feature WHERE feature->>'code'='ticket';
 IF NOT coalesce((f->>'is_enabled')::boolean,false)
  OR NOT public.ticket_wallet_enabled(f)
  OR o.start_time IS NULL OR o.end_time IS NULL OR o.end_time<=now() OR nullif(btrim(o.title),'') IS NULL
  OR NOT EXISTS(SELECT 1 FROM eshop.ticket_wallet_integrations i
    WHERE i.organization=r.organization_id AND NOT i.paused AND (i.publishing_ready OR i.apple_publishing_ready))
  OR EXISTS(SELECT 1 FROM eshop.ticket_wallet_capabilities WHERE transfer_id=r.id)
  OR EXISTS(SELECT 1 FROM eshop.ticket_wallet_audit WHERE token_hash=r.buyer_token_hash)
  OR EXISTS(SELECT 1 FROM eshop.ticket_wallet_collections WHERE token_hash=r.buyer_token_hash)
 THEN RETURN; END IF;
 -- Reserve from the same sequence so neither a previous Wallet object nor
 -- a future inventory ticket can share this provider identity.
 INSERT INTO eshop.ticket_wallet_capabilities(
  ticket_id,transfer_id,organization,occasion,order_id,token_hash,sealed,recipient,message_id,expires_at,event_end_at)
 VALUES(nextval('eshop.tickets_id_seq'),r.id,r.organization_id,r.occasion_id,r.order_id,
  r.buyer_token_hash,'{}',r.buyer_email,r.id,o.end_time+interval '7 days',o.end_time)
 ON CONFLICT DO NOTHING;
END $$;

CREATE OR REPLACE FUNCTION public.ticket_transfer_buyer_wallet_internal(p_transfer uuid)
RETURNS text LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE origin text; wallet_ticket bigint;
BEGIN
 SELECT i.web_origin,c.ticket_id INTO origin,wallet_ticket
 FROM eshop.ticket_wallet_capabilities c JOIN eshop.ticket_wallet_integrations i ON i.organization=c.organization
 WHERE c.transfer_id=p_transfer AND NOT i.paused AND (i.publishing_ready OR i.apple_publishing_ready);
 IF origin IS NOT NULL AND public.ticket_wallet_state_internal(wallet_ticket) IN ('ACTIVE','COMPLETED') THEN
  RETURN origin;
 END IF;
 RETURN NULL;
END $$;

REVOKE ALL ON FUNCTION public.ticket_wallet_source_ticket_internal(bigint),
 public.prepare_ticket_transfer_wallet_internal(uuid),public.ticket_transfer_buyer_wallet_internal(uuid)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.ticket_wallet_source_ticket_internal(bigint),
 public.prepare_ticket_transfer_wallet_internal(uuid),public.ticket_transfer_buyer_wallet_internal(uuid)
 TO postgres;
