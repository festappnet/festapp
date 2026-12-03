-- Service RPCs sit behind the buyer-capability endpoint and the verified Stripe
-- provider reader. Never accept payment facts from the checkout return URL.
CREATE OR REPLACE FUNCTION public.ticket_resale_stripe_context(p_transfer uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE sale eshop.ticket_transfers; finance eshop.ticket_resale_finances; conn eshop.stripe_connections;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=p_transfer AND method='stripe';
 SELECT * INTO STRICT finance FROM eshop.ticket_resale_finances WHERE transfer_id=sale.id;
 SELECT * INTO STRICT conn FROM eshop.stripe_connections WHERE id=finance.stripe_connection_id;
 RETURN jsonb_build_object('transferId',sale.id,'accountId',conn.account_id,'livemode',conn.livemode,
  'amountMinor',(sale.gross*100)::bigint,'currency',sale.currency,'sessionId',finance.stripe_session_id,
  'expiresAt',sale.expires_at,'createdAt',sale.created_at,'state',sale.state,'canCreate',coalesce(
   sale.state='awaiting_payment' AND sale.accepted_at IS NOT NULL AND sale.expires_at>=now()+interval '31 minutes'
   AND finance.stripe_session_id IS NULL AND (public.stripe_form_payment_availability_internal(sale.form_id)->'available' ? 'stripe')
   AND conn.id=(SELECT public.payment_provider_connection_internal(data->'payments','stripe') FROM public.forms WHERE id=sale.form_id),false));
END $$;

CREATE OR REPLACE FUNCTION public.bind_ticket_resale_stripe_session(
 p_transfer uuid,p_account text,p_livemode boolean,p_session text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE context jsonb;
BEGIN
 PERFORM public.require_service_role();
 PERFORM 1 FROM eshop.ticket_resale_finances WHERE transfer_id=p_transfer FOR UPDATE;
 context:=public.ticket_resale_stripe_context(p_transfer);
 IF context->>'accountId' IS DISTINCT FROM p_account OR (context->>'livemode')::boolean IS DISTINCT FROM p_livemode
  OR coalesce(p_session,'') !~ '^cs_[A-Za-z0-9_]{1,250}$'
  OR (context->>'sessionId' IS NOT NULL AND context->>'sessionId'<>p_session) THEN
  RAISE EXCEPTION 'TICKET_RESALE_STRIPE_SESSION_CONFLICT'; END IF;
 UPDATE eshop.ticket_resale_finances SET stripe_session_id=p_session WHERE transfer_id=p_transfer;
 RETURN context||jsonb_build_object('sessionId',p_session,'canCreate',false);
END $$;

CREATE OR REPLACE FUNCTION public.record_ticket_resale_stripe_payment(
 p_transfer uuid,p_account text,p_livemode boolean,p_session text,p_intent text,p_amount_minor bigint,
 p_currency text,p_paid_at timestamptz,p_processor_fee_minor bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE sale eshop.ticket_transfers; finance eshop.ticket_resale_finances; conn eshop.stripe_connections;
 order_id bigint; completed boolean:=false;
BEGIN
 PERFORM public.require_service_role();
 SELECT t.order_id INTO STRICT order_id FROM eshop.ticket_transfers t WHERE t.id=p_transfer AND t.method='stripe';
 PERFORM public.lock_customer_order_change_internal(order_id);
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=p_transfer FOR UPDATE;
 SELECT * INTO STRICT finance FROM eshop.ticket_resale_finances WHERE transfer_id=sale.id FOR UPDATE;
 SELECT * INTO STRICT conn FROM eshop.stripe_connections WHERE id=finance.stripe_connection_id;
 IF conn.account_id IS DISTINCT FROM p_account OR conn.livemode IS DISTINCT FROM p_livemode
  OR finance.stripe_session_id IS NULL OR finance.stripe_session_id IS DISTINCT FROM p_session
  OR coalesce(p_intent,'') !~ '^pi_[A-Za-z0-9]{1,250}$' OR p_amount_minor IS DISTINCT FROM (100*sale.gross)::bigint
  OR upper(p_currency) IS DISTINCT FROM sale.currency OR p_paid_at IS NULL OR p_paid_at>clock_timestamp()+interval '1 minute'
  OR p_processor_fee_minor<0 OR (finance.stripe_intent_id IS NOT NULL AND
   (finance.stripe_intent_id<>p_intent OR (finance.stripe_paid_at IS NOT NULL AND finance.stripe_paid_at<>p_paid_at)))
  OR (finance.processor_fee_minor IS NOT NULL AND p_processor_fee_minor IS NOT NULL AND finance.processor_fee_minor<>p_processor_fee_minor)
 THEN RAISE EXCEPTION 'TICKET_RESALE_STRIPE_FACT_CONFLICT'; END IF;
 UPDATE eshop.ticket_resale_finances SET stripe_intent_id=p_intent,stripe_paid_at=p_paid_at,
  processor_fee_minor=coalesce(processor_fee_minor,p_processor_fee_minor),buyer_verified_at=coalesce(buyer_verified_at,clock_timestamp())
 WHERE transfer_id=sale.id;
 IF sale.state='completed' THEN completed:=true;
 ELSIF finance.stripe_refund_observed_at IS NULL AND finance.stripe_dispute_observed_at IS NULL
   AND sale.state='awaiting_payment' AND sale.accepted_at IS NOT NULL AND p_paid_at>=date_trunc('second',sale.accepted_at)
   AND p_paid_at<=sale.expires_at AND sale.expires_at>clock_timestamp() THEN
  completed:=public.complete_ticket_transfer_internal(sale.id);
 END IF;
 IF NOT completed THEN
  UPDATE eshop.ticket_resale_finances SET stripe_payment_review=true WHERE transfer_id=sale.id;
  IF sale.state IN ('offered','awaiting_payment') THEN
   UPDATE eshop.ticket_transfers SET state='needs_review' WHERE id=sale.id;
  END IF;
 END IF;
 RETURN jsonb_build_object('matched',true,'status',CASE WHEN completed THEN 'completed' ELSE 'needs_review' END,'transferId',sale.id);
END $$;

REVOKE ALL ON FUNCTION public.ticket_resale_stripe_context(uuid),public.bind_ticket_resale_stripe_session(uuid,text,boolean,text),
 public.record_ticket_resale_stripe_payment(uuid,text,boolean,text,text,bigint,text,timestamptz,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ticket_resale_stripe_context(uuid),public.bind_ticket_resale_stripe_session(uuid,text,boolean,text),
 public.record_ticket_resale_stripe_payment(uuid,text,boolean,text,text,bigint,text,timestamptz,bigint) TO service_role;

-- Some refund/dispute events carry only the connected account and PaymentIntent.
CREATE OR REPLACE FUNCTION public.find_ticket_resale_stripe_transfer(p_account text,p_livemode boolean,p_intent text)
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE result uuid;
BEGIN
 PERFORM public.require_service_role();
 SELECT f.transfer_id INTO result FROM eshop.ticket_resale_finances f
 JOIN eshop.stripe_connections c ON c.id=f.stripe_connection_id
 WHERE c.account_id=p_account AND c.livemode=p_livemode AND f.stripe_intent_id=p_intent;
 RETURN result;
END $$;

CREATE OR REPLACE FUNCTION public.record_ticket_resale_stripe_review(
 p_transfer uuid,p_account text,p_livemode boolean,p_intent text,p_reason text,p_session text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE sale eshop.ticket_transfers; finance eshop.ticket_resale_finances; conn eshop.stripe_connections; oid bigint;
BEGIN
 PERFORM public.require_service_role();
 SELECT t.order_id INTO STRICT oid FROM eshop.ticket_transfers t WHERE t.id=p_transfer AND method='stripe';
 PERFORM public.lock_customer_order_change_internal(oid);
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=p_transfer FOR UPDATE;
 SELECT * INTO STRICT finance FROM eshop.ticket_resale_finances WHERE transfer_id=p_transfer FOR UPDATE;
 SELECT * INTO STRICT conn FROM eshop.stripe_connections WHERE id=finance.stripe_connection_id;
 IF conn.account_id IS DISTINCT FROM p_account OR conn.livemode IS DISTINCT FROM p_livemode
  OR coalesce(p_intent,'') !~ '^pi_[A-Za-z0-9]{1,250}$' OR p_reason IS NULL OR p_reason NOT IN ('refund','dispute')
  OR finance.stripe_session_id IS NULL OR (p_session IS NOT NULL AND p_session<>finance.stripe_session_id)
  OR (finance.stripe_intent_id IS NULL AND p_session IS NULL)
  OR (finance.stripe_intent_id IS NOT NULL AND finance.stripe_intent_id<>p_intent) THEN
  RAISE EXCEPTION 'TICKET_RESALE_STRIPE_REVIEW_CONFLICT';
 END IF;
 UPDATE eshop.ticket_resale_finances SET stripe_intent_id=p_intent,
  stripe_refund_observed_at=CASE WHEN p_reason='refund' THEN coalesce(stripe_refund_observed_at,clock_timestamp()) ELSE stripe_refund_observed_at END,
  stripe_dispute_observed_at=CASE WHEN p_reason='dispute' THEN coalesce(stripe_dispute_observed_at,clock_timestamp()) ELSE stripe_dispute_observed_at END
 WHERE transfer_id=p_transfer;
 RETURN jsonb_build_object('matched',true,'status','needs_review','transferId',p_transfer);
END $$;

REVOKE ALL ON FUNCTION public.find_ticket_resale_stripe_transfer(text,boolean,text),
 public.record_ticket_resale_stripe_review(uuid,text,boolean,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.find_ticket_resale_stripe_transfer(text,boolean,text),
 public.record_ticket_resale_stripe_review(uuid,text,boolean,text,text,text) TO service_role;
