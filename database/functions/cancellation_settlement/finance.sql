-- Participation payments retain their original facts. The projection removes
-- the part applied to a cancellation case, and restores case-owned debits.
CREATE OR REPLACE FUNCTION public.cancellation_has_pending_allocation_internal(p_payment bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(
  SELECT 1 FROM eshop.orders o JOIN eshop.cancellation_receipt_review r ON r.order_id=o.id
  WHERE o.payment_info=p_payment AND r.reviewed_at IS NULL
 );
$$;
REVOKE ALL ON FUNCTION public.cancellation_has_pending_allocation_internal(bigint)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.cancellation_participation_delta_internal(p_payment bigint)
RETURNS numeric LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN p_payment IS NULL OR NOT EXISTS(
  SELECT 1 FROM eshop.orders o JOIN eshop.cancellation_cases c ON c.order_id=o.id
  WHERE o.payment_info=p_payment
 ) THEN 0 ELSE (
  SELECT coalesce(sum(CASE WHEN m.is_refund THEN abs(m.amount) ELSE 0 END)
   FILTER(WHERE refunds.case_id IS NOT NULL),0)
      -coalesce(sum(CASE WHEN m.is_refund THEN -a.amount ELSE a.amount END),0)
      -coalesce(sum(greatest(0,m.amount-coalesce(a.amount,0)))
        FILTER(WHERE review.transaction_id IS NOT NULL AND NOT m.is_refund),0)
  FROM public.payment_transaction_movements_internal(p_payment) m
  LEFT JOIN LATERAL (
   SELECT sum(amount) amount FROM eshop.cancellation_movement_allocations WHERE transaction_id=m.transaction_id
  ) a ON true
  LEFT JOIN eshop.cancellation_receipt_review review ON review.transaction_id=m.transaction_id AND review.reviewed_at IS NULL
  LEFT JOIN eshop.refund_settlements s ON s.transaction_id=m.transaction_id
  LEFT JOIN eshop.cancellation_refund_links refunds ON refunds.request_id=s.request_id
  WHERE NOT m.voided AND (a.amount IS NOT NULL OR refunds.case_id IS NOT NULL OR review.transaction_id IS NOT NULL)
 ) END;
$$;

CREATE OR REPLACE FUNCTION public.cancellation_case_balance_internal(p_case uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; facts jsonb; target text;
 rate numeric; v_paid numeric; v_returned numeric; reserved numeric; balance numeric; v_unmatched boolean;
 v_source_available numeric; v_source_reserved numeric; v_source_payment bigint;
BEGIN
 SELECT * INTO STRICT c FROM eshop.cancellation_cases WHERE id=p_case;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case ORDER BY revision DESC LIMIT 1;
 target:=r.calculation->>'currency';
 rate:=coalesce((r.calculation#>>'{fx,rate}')::numeric/(r.calculation#>>'{fx,units}')::numeric,1);
 facts:=public.cancellation_movements_internal(c.order_id,c.id,
  coalesce((r.calculation->>'automaticAllocation')::boolean,false),'{}');
 WITH m AS (
  SELECT j->>'kind' kind,coalesce(CASE WHEN j->>'valuationCurrency'=target THEN (j->>'valuation')::numeric END,public.cancellation_fx_internal((j->>'amount')::numeric,j->>'currency',target,rate)) amount
  FROM jsonb_array_elements(facts->'movements') j
 )
 SELECT round(coalesce(sum(amount) FILTER(WHERE kind='income'),0),2),
  round(coalesce(sum(amount) FILTER(WHERE kind='refund'),0),2)
 INTO v_paid,v_returned FROM m;
 SELECT round(coalesce(sum(public.cancellation_fx_internal(rr.amount,trim(rr.currency),target,rate)),0),2)
 INTO reserved FROM eshop.refund_requests rr LEFT JOIN eshop.cancellation_refund_links l ON l.request_id=rr.id
 WHERE rr.order_id=c.order_id AND (l.case_id=c.id OR l.case_id IS NULL)
 AND rr.status IN ('pending','processing','unknown')
 AND rr.payload->'additionalRefund' IS DISTINCT FROM 'true'::jsonb;
 SELECT payment_info INTO v_source_payment FROM eshop.orders WHERE id=c.order_id;
 SELECT coalesce(sum(CASE WHEN j->>'kind'='refund' THEN -(j->>'amount')::numeric ELSE (j->>'amount')::numeric END),0)
 INTO v_source_available FROM jsonb_array_elements(facts->'movements') j
 JOIN eshop.transactions t ON t.id=(j->>'id')::bigint AND t.payment_info=v_source_payment;
 SELECT coalesce(sum(rr.amount),0) INTO v_source_reserved
 FROM eshop.refund_requests rr LEFT JOIN eshop.cancellation_refund_links link ON link.request_id=rr.id
 WHERE rr.payment_info=v_source_payment AND (link.case_id=c.id OR link.case_id IS NULL)
 AND rr.status IN ('pending','processing','unknown')
 AND rr.payload->'additionalRefund' IS DISTINCT FROM 'true'::jsonb;
 balance:=r.confirmed_fee-v_paid+v_returned;
 v_unmatched:=coalesce(r.calculation->'observedAllocationCandidates',r.calculation->'allocationCandidates')
  IS DISTINCT FROM facts->'candidates';
 RETURN jsonb_build_object('fee',r.confirmed_fee,'balance',balance,'pending',reserved,'paid',v_paid,'returned',v_returned,
  'availableRefund',greatest(0,-balance-reserved),'currency',target,
  'sourceRefundAmount', greatest(0,least(v_source_available-v_source_reserved,trunc(public.cancellation_fx_internal(
   least(greatest(-r.confirmed_balance,0),greatest(0,-balance-reserved)),target,facts->>'paymentCurrency',rate),2))),
  'canRefund',public.can_prepare_order_bank_refund(c.order_id) OR public.can_record_order_cash(c.order_id),
  'needsReview',v_unmatched OR (balance IS DISTINCT FROM r.confirmed_balance AND balance<>0),
  'directionBlocked',coalesce(balance>0 AND reserved>0,false));
END $$;

-- A discretionary refund uses the payment ledger and leaves confirmed
-- cancellation obligations available for their own linked payouts.
CREATE OR REPLACE FUNCTION public.cancellation_additional_refund_limit_internal(p_order bigint)
RETURNS numeric LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN o.state='storno' AND NOT public.payment_method_is_online_internal(pi.payment_method)
  THEN greatest(0,coalesce((public.payment_method_context_internal(o.id)->>'available')::numeric,0)
   -coalesce((SELECT sum((public.cancellation_case_balance_internal(c.id)->>'sourceRefundAmount')::numeric)
      FROM eshop.cancellation_cases c WHERE c.order_id=o.id),0))
  ELSE 0 END
 FROM eshop.orders o LEFT JOIN eshop.payment_info pi ON pi.id=o.payment_info
 WHERE o.id=p_order;
$$;
REVOKE ALL ON FUNCTION public.cancellation_additional_refund_limit_internal(bigint)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.check_cancellation_refund_internal(p_order bigint,p_amount numeric,p_input jsonb)
RETURNS eshop.cancellation_revisions LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; v_balance jsonb; v_max numeric;
BEGIN
 IF p_input->'additionalRefund'='true'::jsonb THEN
  IF p_input ? 'cancellationCase' OR p_input ? 'cancellationRevision'
   OR p_input->>'method' IS NULL OR p_input->>'method' NOT IN ('cash','bank')
   OR p_amount>coalesce(public.cancellation_additional_refund_limit_internal(p_order),0)
  THEN RAISE EXCEPTION 'CANCELLATION_REFUND_LIMIT' USING ERRCODE='PT409'; END IF;
  RETURN NULL;
 END IF;
 IF NOT (p_input ? 'cancellationCase') THEN
  IF EXISTS(SELECT 1 FROM eshop.cancellation_cases WHERE order_id=p_order) THEN
   RAISE EXCEPTION 'CANCELLATION_REFUND_CASE_REQUIRED' USING ERRCODE='PT409';
  END IF;
  RETURN NULL;
 END IF;
 SELECT * INTO STRICT c FROM eshop.cancellation_cases
  WHERE id=(p_input->>'cancellationCase')::uuid AND order_id=p_order;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=c.id ORDER BY revision DESC LIMIT 1;
 IF r.revision IS DISTINCT FROM (p_input->>'cancellationRevision')::int THEN
  RAISE serialization_failure USING MESSAGE='CANCELLATION_PREVIEW_CHANGED';
 END IF;
 v_balance:=public.cancellation_case_balance_internal(c.id);
 -- A change to the obligation requires a reviewed revision. A reservation or
 -- confirmation of an already authorized refund merely reduces what can go out.
 v_max:=(v_balance->>'sourceRefundAmount')::numeric;
 IF r.confirmed_balance IS NULL OR v_max<=0 OR v_balance->'directionBlocked'='true'::jsonb
  OR p_amount>v_max
 THEN RAISE EXCEPTION 'CANCELLATION_REFUND_LIMIT' USING ERRCODE='PT409'; END IF;
 RETURN r;
END $$;

REVOKE ALL ON FUNCTION public.cancellation_participation_delta_internal(bigint),
 public.cancellation_case_balance_internal(uuid),
 public.check_cancellation_refund_internal(bigint,numeric,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.notify_cancellation_payment_review_internal(p_order bigint,p_transaction bigint)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c record;
BEGIN
 FOR c IN SELECT id FROM eshop.cancellation_cases WHERE order_id=p_order AND admission_xid IS NULL LOOP
  IF public.cancellation_case_balance_internal(c.id)->'needsReview'='true'::jsonb THEN
   PERFORM public.notification_center_order_internal(p_order,'payment_problem',
    'cancellation:'||c.id||':transaction:'||p_transaction,NULL,
    jsonb_build_object('reason','cancellation_settlement_needs_review','cancellationCase',c.id));
  END IF;
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.notify_cancellation_payment_review_internal(bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;
