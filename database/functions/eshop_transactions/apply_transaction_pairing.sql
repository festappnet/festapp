CREATE OR REPLACE FUNCTION public.apply_transaction_pairing(
  p_transaction_id bigint,
  p_payment_info_id bigint,
  p_method text,
  p_actor_kind text DEFAULT 'system',
  p_details jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_transaction eshop.transactions%ROWTYPE;
  v_target eshop.payment_info%ROWTYPE;
  v_old_payment_info_id bigint;
  v_order_id bigint;
  v_order eshop.orders;
  v_order_ids bigint[];
  v_order_bindings jsonb;
  v_locked_order_bindings jsonb;
  v_api_review eshop.bank_sync_inbox;
  v_bank_refund boolean;
  v_payment_reason text;
  v_payment_movement record;
  v_received_at timestamptz;
  v_cancellation_orders bigint[];
BEGIN
  PERFORM public.check_bank_account_writable((SELECT bank_account_id FROM eshop.transactions WHERE id=p_transaction_id));
  PERFORM public.check_bank_account_writable((SELECT bank_account FROM eshop.payment_info WHERE id=p_payment_info_id));
  IF p_method IS NULL OR p_method !~ '^[a-z0-9_]{1,64}$' THEN
    RAISE EXCEPTION 'PAIRING_INVALID_METHOD';
  END IF;
  IF p_actor_kind NOT IN ('service', 'user', 'system') THEN
    RAISE EXCEPTION 'PAIRING_INVALID_ACTOR_KIND';
  END IF;

  SELECT * INTO v_transaction
  FROM eshop.transactions
  WHERE id = p_transaction_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'PAIRING_TRANSACTION_NOT_FOUND'; END IF;
  IF EXISTS(SELECT 1 FROM eshop.ticket_resale_bank_facts f WHERE f.transaction_id=p_transaction_id) THEN
    RAISE EXCEPTION 'TICKET_RESALE_MOVEMENT_ALREADY_CLASSIFIED';
  END IF;
  v_old_payment_info_id := v_transaction.payment_info;
  v_bank_refund := v_transaction.amount<0 AND v_transaction.ingest_source IN ('banksync_api','fio_api')
    AND v_transaction.transaction_type IS DISTINCT FROM 'manual';
  v_payment_reason := CASE WHEN v_bank_refund THEN 'refund_fact' ELSE 'payment_fact' END;

  IF p_payment_info_id IS NOT NULL AND v_transaction.ingest_source='banksync_api' THEN
    v_api_review:=public.bank_sync_api_review_row_internal(p_transaction_id);
    IF v_api_review.delivery_id IS NOT NULL AND
      v_api_review.resolution->>'action' IS DISTINCT FROM 'api_distinct' THEN
      RAISE EXCEPTION 'BANK_SYNC_API_DUPLICATE_REVIEW_REQUIRED';
    END IF;
  END IF;

  -- The transaction row stabilizes the old target (also held by ingest/matcher).
  -- Acquire every stored old/new form and order before either payment row,
  -- matching product edit and cancellation. Never trust a caller's scope list.
  SELECT coalesce(array_agg(id ORDER BY id),'{}'::bigint[]),
    coalesce(jsonb_agg(jsonb_build_array(id,form,payment_info) ORDER BY id),'[]'::jsonb)
  INTO v_order_ids,v_order_bindings
  FROM eshop.orders WHERE payment_info IN (v_old_payment_info_id,p_payment_info_id);
  SELECT array_agg(DISTINCT c.order_id) INTO v_cancellation_orders
  FROM eshop.cancellation_payment_instructions i JOIN eshop.cancellation_cases c ON c.id=i.case_id
  WHERE i.payment_info_id IN (v_old_payment_info_id,p_payment_info_id);
  PERFORM public.lock_order_capacity_scope_internal(v_order_ids||coalesce(v_cancellation_orders,'{}'));
  SELECT coalesce(jsonb_agg(jsonb_build_array(id,form,payment_info) ORDER BY id),'[]'::jsonb)
  INTO v_locked_order_bindings
  FROM eshop.orders WHERE payment_info IN (v_old_payment_info_id,p_payment_info_id);
  IF v_order_bindings IS DISTINCT FROM v_locked_order_bindings THEN
    RAISE EXCEPTION 'PAIRING_ORDER_SCOPE_CHANGED' USING ERRCODE='40001';
  END IF;
  PERFORM 1 FROM eshop.payment_info WHERE id IN (v_old_payment_info_id,p_payment_info_id)
  ORDER BY id FOR UPDATE;

  -- A settled movement is immutable through the generic attach/unlink API.
  -- Cash voids and evidenced bank reclassification have their explicit owner.
  IF EXISTS(SELECT 1 FROM eshop.refund_settlements WHERE transaction_id=p_transaction_id)
     AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id THEN
    RAISE EXCEPTION 'REFUND_SETTLEMENT_REQUIRES_EXPLICIT_CORRECTION';
  END IF;
  IF p_payment_info_id IS NOT NULL AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id AND v_transaction.amount<0
     AND NOT (v_bank_refund AND p_method IN ('automatic_reference','manual_attach'))
     AND NOT EXISTS(SELECT 1 FROM eshop.bank_accounts b WHERE b.id=v_transaction.bank_account_id
       AND upper(b.type)='CASH' AND v_transaction.transaction_type='manual'
       AND v_transaction.ingest_source='manual') THEN
    RAISE EXCEPTION 'OUTGOING_REQUIRES_REFUND_CLASSIFICATION';
  END IF;
  IF v_old_payment_info_id IS NOT NULL AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id AND NOT v_bank_refund THEN
    PERFORM public.assert_payment_refund_reservations_internal(v_old_payment_info_id,greatest(v_transaction.amount,0));
  END IF;
  IF p_payment_info_id IS NOT NULL AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id AND v_transaction.amount<0 AND NOT v_bank_refund THEN
    PERFORM public.assert_payment_refund_reservations_internal(p_payment_info_id,-v_transaction.amount);
  END IF;

  IF p_actor_kind='user' THEN
    -- The manual bank commands mutate the current and requested bindings.
    -- Authorize the stored orders and their payment accounts under their locks.
    IF v_old_payment_info_id IS NOT NULL AND p_method IN ('manual_attach','manual_unlink') THEN
      PERFORM public.check_is_admin_for_bank_account(pi.bank_account)
      FROM eshop.payment_info pi WHERE pi.id IN (v_old_payment_info_id,p_payment_info_id);
      PERFORM public.check_is_editor_order_on_occasion(o.occasion)
      FROM eshop.orders o WHERE o.payment_info IN (v_old_payment_info_id,p_payment_info_id);
    END IF;
    FOR v_order IN SELECT * FROM eshop.orders
      WHERE payment_info IN (v_old_payment_info_id,p_payment_info_id) ORDER BY id LOOP
      -- Correcting a bank link can change the ledger, but cannot undo cancellation.
      IF v_order.state='storno' AND (v_bank_refund OR
        (p_method='manual_unlink' AND p_payment_info_id IS NULL
          AND v_transaction.transaction_type IS DISTINCT FROM 'manual'
          AND EXISTS (
            SELECT FROM public.occasions oc JOIN public.units u ON u.id=oc.unit
            JOIN public.organizations org ON org.id=u.organization
            WHERE oc.id=v_order.occasion AND org.data->'CANCELLED_ORDER_BANK_UNLINK_ENABLED'='true'::jsonb
          ))) THEN
        PERFORM public.check_occasion_writable(v_order.occasion);
      ELSE
        PERFORM public.check_order_is_mutable(v_order.id);
      END IF;
    END LOOP;
  END IF;

  IF v_old_payment_info_id IS DISTINCT FROM p_payment_info_id THEN
    IF EXISTS(SELECT 1 FROM eshop.cancellation_movement_allocations a WHERE a.transaction_id=p_transaction_id)
       OR EXISTS(SELECT 1 FROM eshop.cancellation_external_receipts e WHERE e.transaction_id=p_transaction_id)
    THEN RAISE EXCEPTION 'CANCELLATION_MOVEMENT_REQUIRES_EXPLICIT_CORRECTION'; END IF;
    IF v_cancellation_orders IS NOT NULL AND p_actor_kind='user' AND EXISTS(
      SELECT 1 FROM eshop.orders o WHERE o.id=ANY(v_cancellation_orders)
      AND (public.can_adjust_cancellation_settlement(o.id) IS NOT TRUE OR
           public.can_manage_bank_account(v_transaction.bank_account_id) IS NOT TRUE))
    THEN RAISE insufficient_privilege; END IF;
  END IF;
  IF v_old_payment_info_id IS NOT DISTINCT FROM p_payment_info_id THEN
    RETURN jsonb_build_object('status', 'unchanged', 'transaction_id', p_transaction_id,
      'payment_info_id', p_payment_info_id);
  END IF;

  IF p_payment_info_id IS NOT NULL THEN
    SELECT * INTO v_target FROM eshop.payment_info WHERE id = p_payment_info_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'PAIRING_PAYMENT_INFO_NOT_FOUND'; END IF;
    IF v_bank_refund AND v_target.payment_method IS DISTINCT FROM 'bank' THEN
      RAISE EXCEPTION 'OUTGOING_REQUIRES_BANK_PAYMENT';
    END IF;
    IF public.payment_method_is_online_internal(v_target.payment_method) THEN RAISE EXCEPTION 'STRIPE_BANK_PAIRING_UNSUPPORTED'; END IF;
    IF v_target.payment_method='cash' AND NOT EXISTS(SELECT 1 FROM eshop.bank_accounts b
      WHERE b.id=v_transaction.bank_account_id AND b.type='CASH' AND v_transaction.transaction_type='manual') THEN
      RAISE EXCEPTION 'CASH_BANK_PAIRING_UNSUPPORTED'; END IF;
    IF v_transaction.transaction_type='manual' THEN
      IF NOT EXISTS(SELECT 1 FROM eshop.unit_bank_accounts link JOIN public.occasions oc ON oc.unit=link.unit
        JOIN eshop.orders o ON o.occasion=oc.id JOIN eshop.bank_accounts b ON b.id=link.bank_account
        WHERE o.payment_info=v_target.id AND b.id=v_transaction.bank_account_id ) THEN
        RAISE EXCEPTION 'CASH_ORDER_SCOPE_MISMATCH'; END IF;
    END IF;
    IF upper(trim(v_transaction.currency::text)) <> upper(trim(v_target.currency_code::text)) THEN
      RAISE EXCEPTION 'PAIRING_CURRENCY_MISMATCH';
    END IF;
    IF v_transaction.transaction_type IS DISTINCT FROM 'manual'
       AND v_transaction.bank_account_id <> v_target.bank_account
       AND NOT public.bank_sync_accounts_match(p_transaction_id,v_target.bank_account) THEN
      RAISE EXCEPTION 'PAIRING_BANK_ACCOUNT_MISMATCH';
    END IF;
  END IF;

  UPDATE eshop.transactions SET payment_info = p_payment_info_id WHERE id = p_transaction_id;
  DELETE FROM eshop.cancellation_receipt_review
  WHERE transaction_id=p_transaction_id AND reviewed_at IS NULL;
  IF v_transaction.amount>0 AND p_payment_info_id IS NOT NULL THEN
    INSERT INTO eshop.cancellation_receipt_review(transaction_id,order_id)
    SELECT p_transaction_id,o.id FROM eshop.orders o WHERE o.payment_info=p_payment_info_id
      AND o.state<>'storno' AND EXISTS(SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=o.id)
    ON CONFLICT(transaction_id) DO NOTHING;
  END IF;

  IF v_old_payment_info_id IS NOT NULL THEN
    PERFORM public.refresh_payment_info_totals_internal(v_old_payment_info_id);
    SELECT o.id INTO v_order_id FROM eshop.orders o WHERE o.payment_info = v_old_payment_info_id;
    IF v_order_id IS NOT NULL THEN
      PERFORM public.reconcile_order_payment_internal_v1(v_order_id,v_payment_reason);
      IF v_bank_refund THEN PERFORM public.record_payment_fact_sync_internal(v_order_id); END IF;
    END IF;
  END IF;

  IF p_payment_info_id IS NOT NULL THEN
    PERFORM public.refresh_payment_info_totals_internal(p_payment_info_id);
    SELECT o.id INTO v_order_id FROM eshop.orders o WHERE o.payment_info = p_payment_info_id;
    IF v_order_id IS NOT NULL THEN
      PERFORM public.reconcile_order_payment_internal_v1(v_order_id,v_payment_reason);
      IF v_bank_refund THEN PERFORM public.record_payment_fact_sync_internal(v_order_id); END IF;
      IF v_transaction.amount>0 AND v_transaction.transaction_type IS DISTINCT FROM 'manual'
        AND v_transaction.ingest_source IS DISTINCT FROM 'manual' THEN
        PERFORM public.publish_form_measurement_event_internal('order_fully_paid',v_order_id);
      END IF;
      IF v_transaction.amount>0 AND p_method<>'manual_cash_correction' AND NOT EXISTS(
        SELECT 1 FROM eshop.transaction_pairing_events e
        WHERE e.transaction_snapshot_id=p_transaction_id
          AND (p_payment_info_id IN (e.old_payment_info_id,e.new_payment_info_id) OR e.method='manual_cash_correction')
      ) AND NOT (v_transaction.transaction_type IS NOT DISTINCT FROM 'manual' AND EXISTS(
        SELECT 1 FROM eshop.transaction_pairing_events e
        WHERE e.method='exact_cash_correction' AND e.details->>'correctionTransactionId'=p_transaction_id::text
      )) THEN
        SELECT * INTO STRICT v_payment_movement
        FROM public.payment_transaction_movements_internal(p_payment_info_id) m
        WHERE m.transaction_id=p_transaction_id;
        IF NOT v_payment_movement.is_refund AND NOT v_payment_movement.voided THEN
          v_received_at:=coalesce(v_payment_movement.occurred_at,transaction_timestamp());
          PERFORM public.emit_payment_received_webhook_internal(v_order_id,'transaction:'||p_transaction_id,
            CASE WHEN EXISTS(SELECT 1 FROM eshop.bank_accounts WHERE id=v_transaction.bank_account_id AND upper(type)='CASH')
              THEN 'cash' ELSE 'bank_transfer' END,
            v_payment_movement.amount,upper(trim(v_payment_movement.currency)),v_received_at,
            coalesce(v_received_at>public.payment_due_at_internal(
              coalesce(v_target.paid,0)-coalesce(v_target.returned,0),
              v_target.deposit_amount,v_target.deposit_deadline,v_target.deadline),false),false);
        END IF;
      END IF;
    END IF;
  END IF;


  IF v_old_payment_info_id IS DISTINCT FROM p_payment_info_id THEN
    PERFORM public.notification_center_prepared_invalidate(e.id) FROM public.notification_center_events e
     JOIN eshop.orders o ON o.occasion=e.occasion AND o.id=(e.data->>'orderId')::bigint
     WHERE e.kind='order_payment_received' AND e.data->>'paymentFact'='transaction:'||p_transaction_id AND o.payment_info=v_old_payment_info_id;
    UPDATE public.notification_center_events e SET status='resolved' FROM eshop.orders o
     WHERE e.kind='order_payment_received' AND e.data->>'paymentFact'='transaction:'||p_transaction_id
      AND o.id=(e.data->>'orderId')::bigint AND o.occasion=e.occasion AND o.payment_info=v_old_payment_info_id;
    IF p_payment_info_id IS NOT NULL AND v_transaction.amount>0 THEN
      FOR v_order_id IN SELECT id FROM eshop.orders WHERE payment_info=p_payment_info_id LOOP
       PERFORM public.notification_center_payment_fact_internal(v_order_id,'transaction',p_transaction_id::text,
        v_transaction.amount,upper(trim(v_transaction.currency::text)),coalesce(v_transaction.date AT TIME ZONE 'UTC',now()),
        EXISTS(SELECT 1 FROM eshop.transaction_pairing_events WHERE transaction_id=p_transaction_id AND new_payment_info_id IS NOT NULL));
      END LOOP;
    END IF;
  END IF;
  PERFORM public.notify_cancellation_payment_review_internal(o.id,p_transaction_id)
  FROM eshop.orders o WHERE o.payment_info IN (v_old_payment_info_id,p_payment_info_id)
    OR o.id=ANY(v_cancellation_orders);

  INSERT INTO eshop.transaction_pairing_events (
    transaction_snapshot_id, transaction_id, old_payment_info_id,
    new_payment_info_id, action, method, actor_id, actor_kind, details
  ) VALUES (
    p_transaction_id, p_transaction_id, v_old_payment_info_id,
    p_payment_info_id, CASE WHEN p_payment_info_id IS NULL THEN 'unpaired' ELSE 'paired' END,
    p_method, auth.uid(), p_actor_kind, COALESCE(p_details, '{}'::jsonb)
  );

  RETURN jsonb_build_object('status', CASE WHEN p_payment_info_id IS NULL THEN 'unpaired' ELSE 'paired' END,
    'transaction_id', p_transaction_id, 'payment_info_id', p_payment_info_id);
END;
$$;

REVOKE ALL ON FUNCTION public.apply_transaction_pairing(bigint,bigint,text,text,jsonb)
  FROM PUBLIC, anon, authenticated, service_role;
