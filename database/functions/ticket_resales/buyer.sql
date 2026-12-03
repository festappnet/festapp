CREATE OR REPLACE FUNCTION public.ticket_transfer_buyer_gateway(p_action text,p_token text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE r eshop.ticket_transfers; oc public.occasions; f public.forms; status text; instructions jsonb; ticket_label text;
BEGIN
 PERFORM public.require_client_sync_service_role_v1();
 IF p_action IS NULL OR p_action NOT IN ('status','accept','download') OR p_token IS NULL OR p_token!~'^[a-f0-9]{64}$' THEN
  RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_INPUT_INVALID';
 END IF;
 SELECT * INTO r FROM eshop.ticket_transfers WHERE buyer_token_hash=encode(extensions.digest(p_token,'sha256'),'hex');
 IF r.id IS NULL THEN RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_UNAVAILABLE'; END IF;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=r.occasion_id;
 SELECT * INTO STRICT f FROM public.forms WHERE id=r.form_id AND occasion=oc.id;
 IF oc.end_time IS NULL OR oc.end_time+interval '7 days'<=clock_timestamp() THEN
  RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_UNAVAILABLE';
 END IF;

 IF p_action='download' THEN
  IF r.state<>'completed' THEN RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_UNAVAILABLE'; END IF;
  RETURN public.ticket_transfer_buyer_document_internal(r.id);
 END IF;

 IF p_action='accept' THEN
  PERFORM public.lock_customer_order_change_internal(r.order_id);
  SELECT * INTO STRICT r FROM eshop.ticket_transfers WHERE id=r.id FOR UPDATE;
  IF r.state='offered' THEN
   IF r.expires_at<=clock_timestamp() THEN
    UPDATE eshop.ticket_transfers SET state='expired' WHERE id=r.id;
   ELSE
    IF NOT public.customer_order_operation_enabled_internal(r.form_id,'transfer')
     OR NOT public.ticket_transfer_ticket_eligible_internal(r.order_id,r.ticket_id)
    THEN RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_UNAVAILABLE'; END IF;
    UPDATE eshop.ticket_transfers SET accepted_at=clock_timestamp(),
     state=CASE WHEN r.method='free' THEN 'offered' ELSE 'awaiting_payment' END WHERE id=r.id;
    IF r.method='free' AND NOT public.complete_ticket_transfer_internal(r.id) THEN
     RAISE serialization_failure USING MESSAGE='TICKET_TRANSFER_CONFLICT';
    END IF;
   END IF;
  END IF;
  SELECT * INTO STRICT r FROM eshop.ticket_transfers WHERE id=r.id;
 END IF;

 status:=CASE WHEN r.state IN ('offered','awaiting_payment') AND NOT public.ticket_transfer_reservation_active_internal(r.id)
  THEN 'expired' WHEN r.state='completed' AND NOT public.provider_ticket_admission_allowed_internal(r.ticket_id)
  THEN 'needs_review' ELSE r.state END;
 IF r.method='bank' AND status='awaiting_payment' AND r.expires_at>clock_timestamp() THEN
  instructions:=public.ticket_resale_bank_instructions_internal(r.id);
 END IF;
 -- Show what is being transferred, without repeating the original attendee's
 -- submitted name in a link issued to somebody else.
 SELECT string_agg(items.label, ' · ' ORDER BY items.label) INTO ticket_label
 FROM (
  SELECT DISTINCT nullif(concat_ws(' / ', nullif(btrim(p.title),''),
    nullif(btrim(s.title),'')), '') label
  FROM eshop.order_product_ticket opt
  LEFT JOIN eshop.products p ON p.id=opt.product AND p.occasion=r.occasion_id
  LEFT JOIN eshop.spots s ON s.order_product_ticket=opt.id AND s.occasion=r.occasion_id
  WHERE opt.ticket=r.ticket_id AND opt."order"=r.order_id
 ) items;
 RETURN jsonb_build_object('code',200,'transferId',r.id,'status',status,'method',r.method,
  'eventTitle',oc.title,'ticketLabel',ticket_label,
  'gross',r.gross::text,'fee',r.fee::text,'sellerNet',(r.gross-r.fee)::text,'currency',r.currency,
  'bankInstructions',instructions,'expiresAt',r.expires_at,
  'walletOrigin',CASE WHEN status='completed' THEN public.ticket_transfer_buyer_wallet_internal(r.id) END,
  'formLink',f.link,'webLink',(SELECT data->>'DEFAULT_URL' FROM public.organizations WHERE id=r.organization_id));
END $$;

REVOKE ALL ON FUNCTION public.ticket_transfer_buyer_gateway(text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.ticket_transfer_buyer_gateway(text,text) TO service_role;
