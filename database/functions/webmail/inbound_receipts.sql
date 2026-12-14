-- Receipts survive message deletion, so ambiguous acknowledgements cannot
-- recreate a deleted item or repeat the original notification.
CREATE TABLE IF NOT EXISTS mail.webmail_inbound_receipts (
 delivery_id text PRIMARY KEY CHECK (delivery_id ~ '^[0-9a-f]{64}$'),
 mailbox uuid NOT NULL,
 raw_hash text NOT NULL CHECK (raw_hash ~ '^[0-9a-f]{64}$'),
 result jsonb NOT NULL,
 received_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE mail.webmail_inbound_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_inbound_receipts FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_inbound_receipts(p_ids text[])
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF coalesce(cardinality(p_ids),0)>50
  OR EXISTS(SELECT 1 FROM unnest(p_ids) AS id WHERE id IS NULL OR id !~ '^[0-9a-f]{64}$')
 THEN RAISE EXCEPTION 'webmail_invalid_receipt_ids'; END IF;
 RETURN coalesce((SELECT jsonb_agg(r.result||jsonb_build_object('deliveryId',r.delivery_id,'rawHash',r.raw_hash))
  FROM mail.webmail_inbound_receipts r WHERE r.delivery_id=ANY(p_ids)),'[]'::jsonb);
END $$;
REVOKE ALL ON FUNCTION public.webmail_inbound_receipts(text[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_inbound_receipts(text[]) TO service_role;
