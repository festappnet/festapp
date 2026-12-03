-- Authorize and read in the same transaction. An order holder never gets the
-- recipient's QR even if a transfer commits during a PDF request.
CREATE OR REPLACE FUNCTION public.get_customer_ticket_document_data_v1(
 p_token text,p_order_id bigint,p_ticket bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_overview jsonb;
BEGIN
 PERFORM public.require_service_role();
 IF p_token IS NULL OR p_token !~ '^[a-f0-9]{64}$' THEN RETURN NULL; END IF;
 PERFORM 1 FROM eshop.tickets WHERE id=p_ticket AND state IN ('paid','sent','used') FOR SHARE;
 IF NOT FOUND OR public.ticket_transfer_completed_internal(p_ticket) THEN RETURN NULL; END IF;
 v_overview:=public.get_customer_order_overview(p_token,p_order_id);
 IF v_overview->>'code' IS DISTINCT FROM '200' OR v_overview#>>'{root,hasTickets}' IS DISTINCT FROM 'true'
  OR NOT EXISTS(
   SELECT 1 FROM jsonb_array_elements(v_overview->'orders') o
   CROSS JOIN LATERAL jsonb_array_elements(o->'tickets') t
   WHERE o->>'state' IN ('paid','sent','used') AND t->>'id'=p_ticket::text
    AND t->>'rawState' IN ('paid','sent','used')
  ) THEN RETURN NULL; END IF;
 RETURN public.get_ticket_document_data_v1(p_ticket);
END $$;
REVOKE ALL ON FUNCTION public.get_customer_ticket_document_data_v1(text,bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_customer_ticket_document_data_v1(text,bigint,bigint) TO service_role;

-- Called exclusively after the transfer gateway verifies the buyer's token.
CREATE OR REPLACE FUNCTION public.ticket_transfer_buyer_document_internal(p_transfer uuid)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE v_transfer eshop.ticket_transfers; v_document jsonb;
BEGIN
 SELECT * INTO v_transfer FROM eshop.ticket_transfers WHERE id=p_transfer AND state='completed';
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM 1 FROM eshop.tickets t JOIN eshop.orders o ON o.id=v_transfer.order_id
 WHERE t.id=v_transfer.ticket_id AND t.occasion=v_transfer.occasion_id AND o.occasion=t.occasion
  AND t.state IN ('paid','sent','used') AND t.ticket_symbol IS NOT NULL AND o.state IN ('paid','sent')
  AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=t.id AND x."order"=o.id)
  AND public.provider_ticket_admission_allowed_internal(t.id) FOR SHARE OF t;
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM public.admit_ticket_document_internal_v1(v_transfer.occasion_id);
 v_document:=public.get_ticket_details_for_generating(v_transfer.ticket_id);
 IF v_document->'ticket' IS NULL OR v_document->'ticket'='null'::jsonb THEN RETURN NULL; END IF;
 -- Keep seat and product metadata. The recipient only needs their own price
 -- and the event details, so the original buyer's name never enters the PDF.
 v_document:=v_document||jsonb_build_object('order_data','{}'::jsonb,
  'ticket',(v_document->'ticket')||jsonb_build_object('price',v_transfer.gross,'currency_code',v_transfer.currency));
 RETURN public.bound_document_data_v1(v_document);
END $$;
REVOKE ALL ON FUNCTION public.ticket_transfer_buyer_document_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.ticket_transfer_buyer_document_internal(uuid) TO postgres;

-- Only the original order mailer needs this filtered document selection.
CREATE OR REPLACE FUNCTION public.get_order_delivery_tickets_v1(p_order_id bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 -- Lock in the same order as transfer completion before reading the QR set.
 PERFORM 1 FROM eshop.orders WHERE id=p_order_id FOR SHARE;
 RETURN (SELECT coalesce(jsonb_agg(t ORDER BY ord),'[]'::jsonb)
  FROM jsonb_array_elements(public.get_tickets_with_details(p_order_id)) WITH ORDINALITY AS item(t,ord)
  WHERE NOT public.ticket_transfer_completed_internal((t->>'id')::bigint));
END $$;
REVOKE ALL ON FUNCTION public.get_order_delivery_tickets_v1(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_order_delivery_tickets_v1(bigint) TO service_role;
