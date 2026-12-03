-- Only the persisted, verified bank feed reaches this function. Keep unrelated
-- transactions available to the existing order/refund matcher.
CREATE OR REPLACE FUNCTION public.observe_ticket_resale_bank_internal(p_transaction bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 movement eshop.transactions; sale eshop.ticket_transfers; finance eshop.ticket_resale_finances;
 existing eshop.ticket_resale_bank_facts; matches uuid[]; movement_refs text[]; purpose text;
 recipient text; reason text:='verified'; order_id bigint; completed boolean;
BEGIN
 SELECT * INTO movement FROM eshop.transactions WHERE id=p_transaction FOR UPDATE;
 IF NOT FOUND OR movement.ingest_source IS DISTINCT FROM 'banksync_api'
  OR public.is_demo_bank_account(movement.bank_account_id) THEN RETURN jsonb_build_object('matched',false); END IF;
 SELECT * INTO existing FROM eshop.ticket_resale_bank_facts WHERE transaction_id=movement.id;
 IF FOUND THEN RETURN jsonb_build_object('matched',true,'status',existing.result,'transferId',existing.transfer_id); END IF;
 SELECT array_agg(value) INTO movement_refs FROM public.bank_transaction_signals_internal(movement.vs,
  movement.payer_reference,movement.message_for_recipient,movement.user_identification,movement.comment) WHERE kind='rf';
 IF movement_refs IS NULL THEN RETURN jsonb_build_object('matched',false); END IF;
 SELECT array_agg(f.transfer_id) INTO matches FROM eshop.ticket_resale_finances f
 JOIN eshop.ticket_transfers t ON t.id=f.transfer_id
 WHERE (f.collection_reference=ANY(movement_refs) OR f.payout_reference=ANY(movement_refs))
  AND (t.payout_bank_account_id=movement.bank_account_id OR public.bank_sync_accounts_match(movement.id,t.payout_bank_account_id));
 IF matches IS NULL THEN RETURN jsonb_build_object('matched',false); END IF;
 IF cardinality(matches)<>1 OR cardinality(movement_refs)<>1 THEN RETURN jsonb_build_object('matched',true,'status','ambiguous_reference'); END IF;
 SELECT t.order_id INTO STRICT order_id FROM eshop.ticket_transfers t WHERE t.id=matches[1];
 PERFORM public.lock_customer_order_change_internal(order_id);
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=matches[1] FOR UPDATE;
 SELECT * INTO STRICT finance FROM eshop.ticket_resale_finances WHERE transfer_id=sale.id FOR UPDATE;
 purpose:=CASE WHEN movement_refs[1]=finance.collection_reference THEN 'collection' ELSE 'payout' END;
 IF EXISTS(SELECT 1 FROM public.bank_sync_api_review_row_internal(movement.id) r WHERE r.delivery_id IS NOT NULL
    AND r.resolution->>'action' IS DISTINCT FROM 'api_distinct') THEN
  -- A later review-resolution replay can match this same bank fact.
  RETURN jsonb_build_object('matched',true,'status','duplicate_review_required','transferId',sale.id);
 END IF;
 IF NOT EXISTS(SELECT 1 FROM eshop.bank_transaction_identities i JOIN eshop.bank_sync_connections c
  ON c.instance_id=i.instance_id AND c.provider=i.provider AND c.physical_account=i.physical_account
  WHERE i.transaction_id=movement.id AND i.identity_kind='movement' AND c.id=finance.bank_sync_connection_id) THEN
  reason:='bank_identity_mismatch';
 ELSIF EXISTS(SELECT 1 FROM public.bank_transaction_reference_candidates_internal(movement) candidates
  WHERE cardinality(candidates.payment_ids)>0) THEN reason:='conflicting_order_reference';
 ELSIF movement.payment_info IS NOT NULL OR EXISTS(SELECT 1 FROM eshop.refund_settlements WHERE transaction_id=movement.id) THEN
  reason:='already_allocated';
 ELSIF upper(trim(movement.currency::text)) IS DISTINCT FROM sale.currency THEN reason:='currency_mismatch';
 ELSIF purpose='collection' THEN
  IF sale.method<>'bank' OR movement.amount IS DISTINCT FROM sale.gross THEN reason:='amount_or_method_mismatch';
  ELSIF finance.buyer_verified_at IS NOT NULL THEN reason:='duplicate_payment';
  ELSIF sale.state<>'awaiting_payment' OR sale.accepted_at IS NULL OR sale.expires_at<=clock_timestamp()
      OR movement.date IS NULL OR movement.date::date<(sale.accepted_at AT TIME ZONE 'UTC')::date THEN reason:='outside_payment_window'; END IF;
 ELSE
  recipient:=public.try_payment_reference_account_internal(CASE WHEN movement.counter_account LIKE '%/%'
   OR movement.counter_account ~ '^[A-Za-z]{2}' THEN movement.counter_account ELSE movement.counter_account||'/'||movement.bank_code END);
  IF finance.payout_due_at IS NULL OR sale.state<>'completed' OR movement.date IS NULL
   OR movement.date::date<(finance.payout_due_at AT TIME ZONE 'UTC')::date THEN reason:='payout_not_due';
  ELSIF finance.payout_settled_at IS NOT NULL THEN reason:='duplicate_payout';
  ELSIF movement.amount IS DISTINCT FROM -(sale.gross-sale.fee) THEN reason:='amount_mismatch';
  ELSIF recipient IS DISTINCT FROM public.canonical_payment_reference_account_internal(sale.seller_iban) THEN reason:='recipient_mismatch'; END IF;
 END IF;
 INSERT INTO eshop.ticket_resale_bank_facts(transaction_id,transfer_id,purpose,result,reason)
 VALUES(movement.id,sale.id,purpose,CASE WHEN reason='verified' THEN 'verified' ELSE 'review' END,reason);
 IF reason='verified' AND purpose='collection' THEN
  UPDATE eshop.ticket_resale_finances SET buyer_verified_at=clock_timestamp() WHERE transfer_id=sale.id;
  completed:=public.complete_ticket_transfer_internal(sale.id);
 ELSIF reason='verified' THEN
  UPDATE eshop.ticket_resale_finances SET payout_settled_at=clock_timestamp() WHERE transfer_id=sale.id;
 END IF;
 RETURN jsonb_build_object('matched',true,'status',CASE WHEN completed IS FALSE THEN 'needs_review' ELSE reason END,'transferId',sale.id);
END $$;
REVOKE ALL ON FUNCTION public.observe_ticket_resale_bank_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_ticket_resale_payouts(p_bank_account bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE entries jsonb;
BEGIN
 IF public.can_manage_bank_account(p_bank_account) IS NOT TRUE OR public.get_is_admin_on_bank_account(p_bank_account) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 SELECT coalesce(jsonb_agg(row_data ORDER BY due_at DESC),'[]'::jsonb) INTO entries FROM (
  SELECT f.payout_due_at due_at,jsonb_build_object('transferId',t.id,'orderId',t.order_id,'ticketId',t.ticket_id,
   'recipientIban',public.canonical_payment_reference_account_internal(t.seller_iban),'recipientName',t.seller_name,
   'amount',(t.gross-t.fee)::text,'currency',t.currency,'reference',f.payout_reference,
   'dueAt',f.payout_due_at,'settledAt',f.payout_settled_at,
   'status',CASE WHEN f.payout_settled_at IS NOT NULL THEN 'settled'
    WHEN EXISTS(SELECT 1 FROM eshop.ticket_resale_bank_facts b WHERE b.transfer_id=t.id AND b.purpose='payout' AND b.result='review')
     THEN 'review' ELSE 'pending' END) row_data
  FROM eshop.ticket_transfers t JOIN eshop.ticket_resale_finances f ON f.transfer_id=t.id
  WHERE t.payout_bank_account_id=p_bank_account AND f.payout_due_at IS NOT NULL
   AND (f.payout_settled_at IS NOT NULL OR (f.stripe_refund_observed_at IS NULL AND f.stripe_dispute_observed_at IS NULL))
 ) payouts;
 RETURN entries;
END $$;
REVOKE ALL ON FUNCTION public.get_ticket_resale_payouts(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_ticket_resale_payouts(bigint) TO authenticated;
