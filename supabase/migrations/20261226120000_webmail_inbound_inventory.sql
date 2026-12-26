-- Reconcile durable inbound receipts and private mail storage without modifying either.

-- SOURCE: webmail/inbound_inventory.sql
-- Service-only, read-only snapshot for reconciling D1 and private R2 objects.
-- A receipt can outlive a purged item or point to another delivery's original.
CREATE OR REPLACE FUNCTION public.webmail_inbound_inventory(p_ids text[])
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF coalesce(cardinality(p_ids),0) NOT BETWEEN 1 AND 10
  OR EXISTS(SELECT FROM unnest(p_ids) AS id WHERE id IS NULL OR id !~ '^[0-9a-f]{64}$')
 THEN RAISE EXCEPTION 'webmail_invalid_receipts'; END IF;
 RETURN coalesce((SELECT jsonb_agg(jsonb_build_object(
   'id',r.result->>'id','deliveryId',r.delivery_id,'mailboxId',r.mailbox,'rawHash',r.raw_hash,
   'duplicate',r.result->'duplicate','rawKey',i.raw_key,
   'itemState',CASE WHEN i.id IS NULL THEN 'missing' WHEN i.purged_at IS NOT NULL THEN 'purged'
     WHEN i.deleted_at IS NOT NULL THEN 'deleted' ELSE 'present' END,
   'attachments',coalesce(jsonb_array_length(i.content->'attachments'),0),'bytes',i.incoming_bytes))
  FROM mail.webmail_inbound_receipts r LEFT JOIN mail.webmail_items i
   ON (i.mailbox,i.id)=(r.mailbox,(r.result->>'id')::uuid) WHERE r.delivery_id=ANY(p_ids)),'[]'::jsonb);
END $$;
REVOKE ALL ON FUNCTION public.webmail_inbound_inventory(text[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_inbound_inventory(text[]) TO service_role;
