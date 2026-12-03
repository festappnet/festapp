-- An unpaid invitation releases its ticket when the hold expires. Financial
-- identities outlive the hold so a delayed bank or Stripe payment remains traceable.
CREATE OR REPLACE FUNCTION public.ticket_transfer_reservation_active_internal(p_transfer uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM eshop.ticket_transfers t
  LEFT JOIN eshop.ticket_resale_finances f ON f.transfer_id=t.id WHERE t.id=p_transfer
  AND (t.state IN ('completed','needs_review') OR (t.state IN ('offered','awaiting_payment')
   AND (t.expires_at>statement_timestamp() OR f.buyer_verified_at IS NOT NULL))))
$$;

CREATE OR REPLACE FUNCTION public.release_ticket_transfer_internal(p_transfer uuid,p_cancel boolean)
RETURNS text LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE sale eshop.ticket_transfers; oid bigint;
BEGIN
 SELECT t.order_id INTO STRICT oid FROM eshop.ticket_transfers t WHERE t.id=p_transfer;
 PERFORM public.lock_customer_order_change_internal(oid);
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=p_transfer FOR UPDATE;
 IF sale.state NOT IN ('offered','awaiting_payment') THEN RETURN sale.state; END IF;
 IF sale.expires_at>clock_timestamp() AND p_cancel IS NOT TRUE THEN RETURN sale.state; END IF;
 IF EXISTS(SELECT 1 FROM eshop.ticket_resale_finances WHERE transfer_id=p_transfer AND buyer_verified_at IS NOT NULL) THEN
  RETURN sale.state;
 END IF;
 -- A recipient who accepted still has time to send money. Explicit withdrawal
 -- is only available before acceptance; expiry uses the deadline both parties saw.
 IF p_cancel IS TRUE AND sale.accepted_at IS NOT NULL AND sale.expires_at>clock_timestamp() THEN RETURN sale.state; END IF;
 UPDATE eshop.ticket_transfers SET state=CASE WHEN expires_at<=clock_timestamp() THEN 'expired' ELSE 'cancelled' END
 WHERE id=sale.id RETURNING state INTO sale.state;
 RETURN sale.state;
END $$;

-- Distinct from the seller payout queue: these items are investigated by the
-- bank administrator. Acknowledging a discrepancy is never evidence of a refund.
CREATE OR REPLACE FUNCTION public.get_ticket_resale_finance_reviews(p_bank_account bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE entries jsonb;
BEGIN
 IF public.can_manage_bank_account(p_bank_account) IS NOT TRUE OR public.get_is_admin_on_bank_account(p_bank_account) IS NOT TRUE THEN
  RAISE insufficient_privilege; END IF;
 WITH sales AS (
  SELECT t.id,t.order_id,t.ticket_id,t.method,t.gross,t.fee,t.currency,t.state,f.collection_reference,
   f.payout_reference,f.stripe_payment_review,f.stripe_session_id,f.stripe_intent_id,f.stripe_paid_at,
   f.stripe_refund_observed_at,f.stripe_dispute_observed_at,f.payout_settled_at
  FROM eshop.ticket_transfers t JOIN eshop.ticket_resale_finances f ON f.transfer_id=t.id
  WHERE t.payout_bank_account_id=p_bank_account
 ), issues AS (
  SELECT s.id,s.order_id,s.ticket_id,s.method,s.state,b.observed_at,
   jsonb_build_object('source','bank','purpose',b.purpose,'reason',b.reason,'transactionId',b.transaction_id,
    'amount',m.amount::text,'currency',trim(m.currency),'reference',CASE WHEN b.purpose='collection' THEN s.collection_reference ELSE s.payout_reference END,
    'expectedAmount',CASE WHEN b.purpose='collection' THEN s.gross::text ELSE (s.fee-s.gross)::text END,'expectedCurrency',s.currency) details
  FROM sales s JOIN eshop.ticket_resale_bank_facts b ON b.transfer_id=s.id JOIN eshop.transactions m ON m.id=b.transaction_id
  WHERE b.result='review' OR (b.purpose='collection' AND b.result='verified' AND s.state='needs_review')
  UNION ALL
  SELECT s.id,s.order_id,s.ticket_id,s.method,s.state,s.stripe_paid_at,
   jsonb_build_object('source','stripe','purpose','collection','reason','paid_without_transfer','sessionId',s.stripe_session_id,
    'paymentIntentId',s.stripe_intent_id,'amount',s.gross::text,'currency',s.currency)
  FROM sales s WHERE s.stripe_payment_review AND s.stripe_refund_observed_at IS NULL AND s.stripe_dispute_observed_at IS NULL
  UNION ALL
  SELECT s.id,s.order_id,s.ticket_id,s.method,s.state,observed.at,
   jsonb_build_object('source','stripe','purpose','collection','reason',observed.reason,
    'paymentIntentId',s.stripe_intent_id,'saleAmount',s.gross::text,'currency',s.currency,
    'payoutSettledAt',s.payout_settled_at)
  FROM sales s CROSS JOIN LATERAL (VALUES ('stripe_refund',s.stripe_refund_observed_at),
   ('stripe_dispute',s.stripe_dispute_observed_at)) observed(reason,at) WHERE observed.at IS NOT NULL
 ) SELECT coalesce(jsonb_agg(details||jsonb_build_object('transferId',id,'orderId',order_id,'ticketId',ticket_id,
   'method',method,'state',state,'observedAt',observed_at) ORDER BY observed_at DESC,id),'[]') INTO entries FROM issues;
 RETURN entries;
END $$;

REVOKE ALL ON FUNCTION public.ticket_transfer_reservation_active_internal(uuid),public.release_ticket_transfer_internal(uuid,boolean),
 public.get_ticket_resale_finance_reviews(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_ticket_resale_finance_reviews(bigint) TO authenticated;
