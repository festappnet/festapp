-- Renew the ordinary bank payment deadline when an order is changed.

-- SOURCE: payment_providers/payment_policy.sql
CREATE OR REPLACE FUNCTION public.refresh_order_payment_deadline_internal(p_order bigint)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; pi eshop.payment_info; policy jsonb; event_feature jsonb;
 net_received numeric; next_deadline timestamptz; renewal_xid text;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO pi FROM eshop.payment_info WHERE id=o.payment_info FOR UPDATE;
 IF pi.id IS NULL OR public.payment_method_is_online_internal(pi.payment_method) THEN RETURN; END IF;
 IF pi.data#>>'{payment_policy,mode}'='none' THEN
  UPDATE eshop.payment_info SET deadline=NULL,deposit_deadline=NULL WHERE id=pi.id
    AND (deadline IS NOT NULL OR deposit_deadline IS NOT NULL);
  RETURN;
 END IF;
 IF pi.payment_method IS DISTINCT FROM 'bank' OR o.state NOT IN ('created','ordered','paid','sent')
    OR pi.amount<=0 OR public.cancellation_has_pending_allocation_internal(pi.id) THEN RETURN; END IF;
 -- Several ticket changes can be saved as one order update.
 renewal_xid:=pg_current_xact_id()::text;
 IF pi.data->>'deadline_renewed_xid'=renewal_xid THEN RETURN; END IF;
 SELECT coalesce(fin.net_received,0)+public.cancellation_participation_delta_internal(pi.id)
 INTO net_received FROM public.payment_financial_totals_bulk_internal(ARRAY[pi.id]) fin
 WHERE NOT coalesce(fin.invalid_identity,true) AND coalesce(fin.disputed,0)=0;
 IF NOT FOUND OR pi.amount<=net_received
    OR (pi.deposit_amount IS NOT NULL AND net_received>=pi.deposit_amount) THEN RETURN; END IF;

 IF o.form IS NOT NULL THEN
  policy:=public.resolve_form_payment_policy_internal(o.form,'bank');
 END IF;
 IF policy->>'mode'='none' AND pi.deadline IS NULL THEN RETURN; END IF;
 IF policy->>'durationSeconds' IS NULL THEN
  -- A previously issued timed payment can outlive a form's switch to no deadline.
  SELECT jsonb_path_query_first(features,'$[*] ? (@.code == "form")') INTO event_feature
  FROM public.occasions WHERE id=o.occasion;
  policy:=public.resolve_payment_policy_internal('{}',NULL,event_feature,'bank');
 END IF;
 IF policy->>'mode'='none' AND pi.deadline IS NULL THEN RETURN; END IF;

 next_deadline:=greatest(pi.deadline,now())+make_interval(secs=>coalesce((policy->>'durationSeconds')::bigint,604800));
 UPDATE eshop.payment_info SET deadline=next_deadline,
   data=coalesce(data,'{}')||jsonb_build_object('current_version_reminded',false,'deadline_renewed_xid',renewal_xid)
 WHERE id=pi.id AND deadline IS DISTINCT FROM next_deadline;
END $$;

-- SOURCE: eshop_orders/recalculate_order_payment_status.sql
CREATE OR REPLACE FUNCTION public.reconcile_order_payment_internal_v1(p_order_id bigint, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY INVOKER
SET search_path = public, extensions
AS $$
DECLARE
    v_order eshop.orders;
    v_payment eshop.payment_info;
    v_eligible boolean;
    v_was_eligible boolean;
    v_transition jsonb;
    v_final_state text;
    v_final_version bigint;
    v_promote boolean;
BEGIN
    IF p_reason IS NULL OR p_reason NOT IN ('payment_fact','product_edit','refund_fact') THEN
        RAISE EXCEPTION 'INVALID_PAYMENT_RECONCILIATION_REASON';
    END IF;
    PERFORM public.lock_order_capacity_scope_internal(ARRAY[p_order_id]);
    SELECT * INTO v_order FROM eshop.orders WHERE id=p_order_id FOR UPDATE;
    SELECT * INTO v_payment FROM eshop.payment_info WHERE id=v_order.payment_info FOR UPDATE;
    v_was_eligible := coalesce(v_order.state IN ('paid','sent'),false);
    -- Online payment prices are immutable at the mutation boundary. A seat-only
    -- edit still invalidates queued content, without reinterpreting provider facts.
    IF p_reason='product_edit' AND public.payment_method_is_online_internal(v_payment.payment_method)
       AND v_order.state IN ('created','ordered','expired','paid','sent') THEN
        PERFORM public.cancel_order_email_intents(p_order_id);
        UPDATE eshop.orders SET email_payment_version=email_payment_version+1,updated_at=now()
        WHERE id=p_order_id RETURNING email_payment_version INTO v_final_version;
        PERFORM public.enqueue_paid_order_tickets(p_order_id);
        PERFORM public.enqueue_order_wallet_internal(p_order_id);
        RETURN jsonb_build_object('previous_state',v_order.state,'final_state',v_order.state,
            'eligibility_changed',false,'email_payment_version',v_final_version);
    END IF;
    -- Provider facts and non-admission shells retain their existing owners.
    IF v_payment.id IS NULL OR public.payment_method_is_online_internal(v_payment.payment_method)
       OR v_order.state NOT IN ('created','ordered','expired','paid','sent') THEN
        RETURN jsonb_build_object('previous_state',v_order.state,'final_state',v_order.state,
            'eligibility_changed',false,'email_payment_version',v_order.email_payment_version);
    END IF;

    IF p_reason='refund_fact' AND v_order.state IN ('storno','expired') THEN
        RETURN jsonb_build_object('previous_state',v_order.state,'final_state',v_order.state,
            'eligibility_changed',false,'email_payment_version',v_order.email_payment_version);
    END IF;

    IF p_reason='product_edit' THEN
        PERFORM public.ensure_order_payment_instructions_internal(p_order_id);
        SELECT * INTO v_payment FROM eshop.payment_info WHERE id=v_order.payment_info;
    END IF;

    -- The saved deposit is a commercial snapshot, capped by the current price.
    v_eligible := coalesce(v_order.price,0)<=0 OR (coalesce(v_payment.paid,0)-coalesce(v_payment.returned,0)+public.cancellation_participation_delta_internal(v_payment.id))>=
        least(coalesce(v_payment.deposit_amount,v_order.price),v_order.price);
    IF public.cancellation_has_pending_allocation_internal(v_payment.id) THEN
        v_eligible := v_was_eligible;
    END IF;
    v_promote := v_eligible AND NOT v_was_eligible;

    IF p_reason='product_edit' OR v_eligible IS DISTINCT FROM v_was_eligible THEN
        PERFORM public.cancel_order_email_intents(p_order_id);
        -- The paid primitive owns the single version bump when promoting.
        IF NOT v_promote THEN
            UPDATE eshop.orders SET email_payment_version=email_payment_version+1,updated_at=now()
            WHERE id=p_order_id;
        END IF;
    END IF;

    IF v_promote THEN
        -- Reuse the existing atomic primitive and delivery boundary. A failed
        -- receipt must abort its outer pairing or receipted product command.
        v_transition := public.update_order_and_tickets_to_paid(p_order_id);
        IF v_transition->>'code' IS DISTINCT FROM '200' THEN
            RAISE EXCEPTION 'ORDER_PAID_TRANSITION_FAILED: %',
                coalesce(v_transition->>'message','invalid transition receipt');
        END IF;
    ELSIF NOT v_eligible AND v_was_eligible THEN
        UPDATE eshop.orders SET state='ordered',updated_at=now() WHERE id=p_order_id;
        UPDATE eshop.tickets t SET state='ordered',updated_at=now()
        FROM eshop.order_product_ticket opt
        WHERE opt.ticket=t.id AND opt."order"=p_order_id AND t.state IN ('paid','sent');
    ELSIF p_reason='product_edit' THEN
        -- An eligible paid order needs the edited content at its final version.
        -- Already sent admission stays sent; used/cancelled tickets stay intact.
        PERFORM public.enqueue_paid_order_tickets(p_order_id);
    END IF;

    IF p_reason='product_edit' THEN
        PERFORM public.refresh_order_payment_deadline_internal(p_order_id);
    END IF;

    -- Cancellation above invalidates the old reminder version. Rebuild only this
    -- payment's eligible reminders, including the balance after a paid deposit.
    IF p_reason='product_edit' OR v_eligible IS DISTINCT FROM v_was_eligible THEN
        PERFORM public.queue_payment_reminders_internal(v_order.occasion,v_payment.id);
    END IF;

    PERFORM public.enqueue_order_wallet_internal(p_order_id);
    PERFORM public.notification_center_order_state_internal(p_order_id);
    SELECT state,email_payment_version INTO v_final_state,v_final_version FROM eshop.orders WHERE id=p_order_id;
    RETURN jsonb_build_object('previous_state',v_order.state,'final_state',v_final_state,
        'eligibility_changed',v_eligible IS DISTINCT FROM v_was_eligible,
        'email_payment_version',v_final_version);
END;
$$;

-- SOURCE: eshop_orders/storno_tickets_bulk.sql
CREATE OR REPLACE FUNCTION public.cancel_ticket_selection_domain_internal(p_ticket_ids BIGINT[], p_send_email BOOLEAN DEFAULT TRUE)
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, extensions
AS $$
DECLARE
    v_order_id BIGINT;
    v_occasion_id BIGINT;
    v_tickets_in_order BIGINT[];
    v_tickets_to_cancel_in_order BIGINT[];
    v_remaining_count INT;
    v_ticket_id_to_remove BIGINT;
    v_original_data JSONB;
    v_updated_tickets_json JSONB;
    v_ticket_elem JSONB;
    v_product_elem JSONB;
    v_removed_price NUMERIC(10, 2);
    v_current_price NUMERIC(10, 2);
    v_reminders_rebuilt boolean;
BEGIN
    PERFORM public.lock_blueprint_scope_internal(ARRAY(SELECT DISTINCT occasion FROM eshop.tickets WHERE id=ANY(p_ticket_ids)));
    PERFORM public.check_blueprint_selection_units_internal(ARRAY(SELECT s.id FROM eshop.spots s JOIN eshop.order_product_ticket opt ON opt.id=s.order_product_ticket WHERE opt.ticket=ANY(p_ticket_ids)));
    PERFORM public.lock_order_capacity_scope_internal(ARRAY(SELECT DISTINCT "order" FROM eshop.order_product_ticket WHERE ticket=ANY(p_ticket_ids)));
    -- 1. Identify all unique orders involved in this batch AND their occasion
    -- We need the occasion ID to perform the security check
    FOR v_order_id, v_occasion_id IN
        SELECT DISTINCT o.id, o.occasion
        FROM eshop.tickets t
        JOIN eshop.order_product_ticket opt ON t.id = opt.ticket
        JOIN eshop.orders o ON opt."order" = o.id
        WHERE t.id = ANY(p_ticket_ids)
        ORDER BY o.id
    LOOP
        -- Repeated selected tickets in an otherwise active order are a no-op.
        IF NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket opt JOIN eshop.tickets t ON t.id=opt.ticket
          WHERE opt."order"=v_order_id AND t.id=ANY(p_ticket_ids) AND t.state IS DISTINCT FROM 'storno') THEN
          CONTINUE;
        END IF;
        PERFORM public.check_order_is_mutable(v_order_id);
        IF EXISTS(SELECT 1 FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info WHERE o.id=v_order_id AND public.payment_method_is_online_internal(pi.payment_method)) THEN
            RAISE EXCEPTION 'STRIPE_USE_REFUND_ADMISSION_DECISION'; END IF;

        -- Serialize cancellations on the same order before counting survivors.
        PERFORM 1 FROM eshop.orders WHERE id = v_order_id FOR UPDATE;

        -- 3. Get all active tickets currently in this order
        SELECT ARRAY_AGG(t.id)
        INTO v_tickets_in_order
        FROM eshop.tickets t
        JOIN eshop.order_product_ticket opt ON t.id = opt.ticket
        WHERE opt."order" = v_order_id
        AND (t.state IS NULL OR t.state != 'storno');

        -- 4. Get intersection: Tickets in this order that we want to cancel
        SELECT ARRAY_AGG(id)
        INTO v_tickets_to_cancel_in_order
        FROM UNNEST(v_tickets_in_order) AS id
        WHERE id = ANY(p_ticket_ids);

        -- A replay or a selection containing only cancelled tickets has no effect.
        IF coalesce(cardinality(v_tickets_to_cancel_in_order), 0) = 0 THEN
            CONTINUE;
        END IF;

        PERFORM public.assert_cancellation_settlement_internal(v_order_id,
          ARRAY(SELECT DISTINCT x FROM unnest(v_tickets_to_cancel_in_order) x ORDER BY x));

        -- 5. Calculate how many would remain
        v_remaining_count := array_length(v_tickets_in_order, 1) - array_length(v_tickets_to_cancel_in_order, 1);

        -- -----------------------------------------------------
        -- SCENARIO A: Full Order Cancellation
        -- -----------------------------------------------------
        IF v_remaining_count <= 0 THEN
            -- Helper function to cancel the entire order
            PERFORM public.cancel_order_domain_internal_v1(v_order_id,p_send_email);

        -- -----------------------------------------------------
        -- SCENARIO B: Partial Cancellation (Modify Order)
        -- -----------------------------------------------------
        ELSE
            -- 1. Mark specific tickets as storno in DB
            PERFORM internal_storno_tickets_221(v_tickets_to_cancel_in_order);

            -- 2. Fetch Order Data
            SELECT data, price INTO v_original_data, v_current_price
            FROM eshop.orders WHERE id = v_order_id;

            v_updated_tickets_json := '[]'::JSONB;
            v_removed_price := 0;

            -- 3. Rebuild JSON data, filtering out cancelled tickets and summing price to remove
            FOR v_ticket_elem IN SELECT * FROM jsonb_array_elements(v_original_data->'tickets')
            LOOP
                v_ticket_id_to_remove := (v_ticket_elem->>'id')::BIGINT;

                -- If this ticket is one of the ones being cancelled
                IF v_ticket_id_to_remove = ANY(v_tickets_to_cancel_in_order) THEN
                    -- Sum up price to deduct
                    FOR v_product_elem IN SELECT * FROM jsonb_array_elements(v_ticket_elem->'products')
                    LOOP
                        v_removed_price := v_removed_price + COALESCE((v_product_elem->>'price')::NUMERIC, 0);
                    END LOOP;
                ELSE
                    -- Keep this ticket in the new JSON
                    v_updated_tickets_json := v_updated_tickets_json || v_ticket_elem;
                END IF;
            END LOOP;

            -- Fence unsent snapshots of the previous ticket set, and keep the
            -- payment amount aligned with the new order total.
            PERFORM public.cancel_order_email_intents(v_order_id);
            UPDATE eshop.payment_info SET amount=GREATEST(0, COALESCE(v_current_price,0)-v_removed_price),
              deposit_amount=CASE WHEN deposit_amount IS NOT NULL AND EXISTS(
                  SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=v_order_id AND c.admission_xid=pg_current_xact_id_if_assigned())
                THEN greatest(0,deposit_amount-coalesce((SELECT sum((p#>>'{data,deposit,amount}')::numeric)
                  FROM jsonb_array_elements(v_original_data->'tickets') t
                  CROSS JOIN LATERAL jsonb_array_elements(t->'products') p
                  WHERE (t->>'id')::bigint=ANY(v_tickets_to_cancel_in_order)),0))
                ELSE deposit_amount END
            WHERE id=(SELECT payment_info FROM eshop.orders WHERE id=v_order_id);

            -- 4. Update Order (Data & Price)
            UPDATE eshop.orders
            SET
                data = v_original_data || JSONB_BUILD_OBJECT('tickets', v_updated_tickets_json),
                price = GREATEST(0, COALESCE(v_current_price, 0) - v_removed_price),
                email_payment_version = email_payment_version + 1,
                updated_at = NOW()
            WHERE id = v_order_id;

            -- Preserve the existing guards for partial cancellation with a timed payment.
            PERFORM public.check_bank_account_writable(pi.bank_account),
                public.check_payment_info_is_mutable(pi.id)
            FROM eshop.payment_info pi JOIN eshop.orders o ON o.payment_info=pi.id
            WHERE o.id=v_order_id AND o.state='ordered' AND pi.deadline IS NOT NULL;
            PERFORM public.refresh_order_payment_deadline_internal(v_order_id);
            v_reminders_rebuilt := false;
            IF EXISTS(SELECT 1 FROM eshop.cancellation_cases c
             WHERE c.order_id=v_order_id AND c.admission_xid=pg_current_xact_id_if_assigned()) THEN
                v_reminders_rebuilt := (public.reconcile_order_payment_internal_v1(v_order_id,'payment_fact')
                    ->>'eligibility_changed')::boolean;
            END IF;
            IF NOT v_reminders_rebuilt THEN
                PERFORM public.queue_payment_reminders_internal(o.occasion,pi.id)
                FROM eshop.payment_info pi JOIN eshop.orders o ON o.payment_info=pi.id
                WHERE o.id=v_order_id AND o.state IN ('ordered','paid') AND pi.payment_method='bank';
            END IF;

            -- Existing delivery policy prepares the surviving tickets if their
            -- paid order has not finished sending yet; sent orders stay untouched.
            PERFORM public.enqueue_paid_order_tickets(v_order_id);

            -- 5. Insert ONE history record for this modification
            INSERT INTO eshop.orders_history (
                "order",
                data,
                state,
                price,
                created_at
            )
            VALUES (
                v_order_id,
                v_original_data || JSONB_BUILD_OBJECT('tickets', v_updated_tickets_json),
                (SELECT state FROM eshop.orders WHERE id=v_order_id),
                GREATEST(0, COALESCE(v_current_price, 0) - v_removed_price),
                NOW()
            );
        END IF;
    END LOOP;
END;
$$;

-- SOURCE: eshop_orders/update_ticket_products_ws.sql
CREATE OR REPLACE FUNCTION public.update_ticket_products_wsv2(
  p_ticket_id    bigint,
  p_products     jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions AS
$$
DECLARE
  v_order_id         bigint;
  v_occasion_id      bigint;
  v_payment_info_id  bigint;
  v_currency_code    char(3);
  v_state            text;
  v_old_data         jsonb;
  v_new_data         jsonb;
  v_sum_old          numeric := 0;
  v_sum_new          numeric := 0;
  v_diff             numeric;
  v_products_json    jsonb;
  v_old_products     jsonb;
  added_ids          bigint[]:='{}';
  kept_ids           bigint[]:='{}';
  request_item       jsonb;
  old_item           jsonb;
  new_item           jsonb;
  catalog            record;
  existing_ids       bigint[];
  item_id            bigint;
  requested_units    integer;
  unit               integer;
  extra_units        integer:=0;
  normalized_answers jsonb;
  v_price            numeric;
  v_reconciliation   jsonb;
  v_occasion_features jsonb;
  v_form_settings     jsonb;
  v_admission jsonb;
  v_requested_admission jsonb;
BEGIN
  PERFORM public.lock_blueprint_scope_internal(ARRAY(SELECT occasion FROM eshop.tickets WHERE id=p_ticket_id));
  PERFORM public.lock_order_capacity_scope_internal(ARRAY(SELECT DISTINCT "order" FROM eshop.order_product_ticket WHERE ticket=p_ticket_id));
  /* 0) Lookup & permission */
  SELECT opt."order", o.occasion, o.payment_info, o.currency_code, o.data, o.state, occ.features
    INTO v_order_id, v_occasion_id, v_payment_info_id, v_currency_code, v_old_data, v_state, v_occasion_features
  FROM eshop.order_product_ticket AS opt
  JOIN eshop.orders              AS o   ON o.id = opt."order"
  JOIN public.occasions          AS occ ON occ.id = o.occasion
  WHERE opt.ticket = p_ticket_id
  LIMIT 1 FOR UPDATE OF o;

  IF NOT FOUND THEN
    RAISE EXCEPTION '%', jsonb_build_object('code', 404, 'message', 'Ticket not linked to any order')::text;
  END IF;

  IF NOT public.can_write_orders(v_occasion_id) THEN
    RAISE EXCEPTION '%', jsonb_build_object('code', 403, 'message', 'Not authorized')::text;
  END IF;

  PERFORM public.check_ticket_is_mutable(p_ticket_id);
  IF EXISTS(SELECT 1 FROM eshop.tickets WHERE id=p_ticket_id AND state='used') THEN
    RAISE EXCEPTION 'USED_TICKET_PROTECTED';
  END IF;
  PERFORM public.assert_order_discount_unchanged_internal(v_order_id);
  PERFORM public.check_batch_ticket_print_immutable_internal(ARRAY[p_ticket_id]);
  IF EXISTS(SELECT 1 FROM eshop.payment_info WHERE id=v_payment_info_id AND public.payment_method_is_online_internal(payment_method)) THEN
    RAISE EXCEPTION 'STRIPE_ORDER_PRICE_IMMUTABLE'; END IF;

  IF jsonb_typeof(p_products) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'PRODUCT_SCOPE_MISMATCH';
  END IF;
  PERFORM public.lock_ticket_order_products_internal(v_order_id,
    jsonb_build_object('ticket',jsonb_build_array(jsonb_build_object('fields',(
      SELECT coalesce(jsonb_agg(jsonb_build_object('product_type',p.id)),'[]')
      FROM jsonb_array_elements(p_products) x
      JOIN eshop.products p ON p.id=(x->>'id')::bigint AND p.occasion=v_occasion_id
    )))));

  v_admission := public.ticket_admission_integrity_internal(v_order_id,p_ticket_id);
  IF v_admission->>'reason' IS NOT NULL THEN
    RAISE EXCEPTION 'ADMISSION_DATA_AMBIGUOUS';
  END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_products) x
    LEFT JOIN eshop.products p ON p.id=(x->>'id')::bigint AND p.occasion=v_occasion_id
    LEFT JOIN eshop.product_types pt ON pt.id=p.product_type AND pt.occasion=v_occasion_id
    WHERE p.id IS NULL OR pt.id IS NULL OR x->>'price' IS NULL
  ) THEN
    RAISE EXCEPTION 'PRODUCT_SCOPE_MISMATCH';
  END IF;
  SELECT coalesce(jsonb_agg(p.id ORDER BY p.id),'[]') INTO v_requested_admission
  FROM jsonb_array_elements(p_products) x
  JOIN eshop.products p ON p.id=(x->>'id')::bigint AND p.occasion=v_occasion_id
  JOIN eshop.product_types pt ON pt.id=p.product_type AND pt.occasion=v_occasion_id
  WHERE pt.type='spot';
  IF v_requested_admission IS DISTINCT FROM v_admission->'productIds' THEN
    RAISE EXCEPTION 'ADMISSION_CHANGE_REQUIRES_COMMAND';
  END IF;

  -- Removing every product would sever the application from its order
  -- while leaving an active contribution payable. Cancellation owns removal.
  IF p_products='[]'::jsonb AND v_old_data ? 'contribution' THEN
    RAISE EXCEPTION 'PRODUCT_QUANTITY_INVALID';
  END IF;

  /* Check for negative prices in the input */
  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_products) AS p
    WHERE (p.value->>'price')::numeric < 0
  ) THEN
    RAISE EXCEPTION '%', jsonb_build_object('code', 400, 'message', 'Product prices cannot be negative.')::text;
  END IF;

  SELECT coalesce(t->'products','[]') INTO STRICT v_old_products
   FROM jsonb_array_elements(v_old_data->'tickets') t WHERE t->>'id'=p_ticket_id::text;
  SELECT coalesce(sum((i->>'price')::numeric),0) INTO v_sum_old FROM jsonb_array_elements(v_old_products) i;
  v_products_json:='[]';

  -- Validate and retain exact old units before touching their allocations.
  -- An omitted item identity is supported only for an unambiguous legacy row.
  FOR request_item IN SELECT value FROM jsonb_array_elements(p_products) LOOP
    SELECT p.*,pt.type AS type_code,pt.title AS type_title INTO STRICT catalog FROM eshop.products p
     JOIN eshop.product_types pt ON pt.id=p.product_type WHERE p.id=(request_item->>'id')::bigint AND p.occasion=v_occasion_id;
    SELECT coalesce(array_agg(id ORDER BY id),'{}') INTO existing_ids FROM eshop.order_product_ticket
     WHERE "order"=v_order_id AND ticket=p_ticket_id AND product=catalog.id;
    item_id:=NULL;
    IF request_item ? 'order_product_ticket_id' THEN
      item_id:=(request_item->>'order_product_ticket_id')::bigint;
      IF item_id IS NULL OR NOT item_id=ANY(existing_ids) OR request_item ?| ARRAY['quantity','customization'] THEN
        RAISE EXCEPTION 'ORDER_PRODUCT_UNIT_MISMATCH'; END IF;
    ELSIF NOT (request_item ?| ARRAY['quantity','customization']) THEN
      IF cardinality(existing_ids)>1 THEN RAISE EXCEPTION 'ORDER_PRODUCT_UNIT_ID_REQUIRED'; END IF;
      item_id:=existing_ids[1];
    END IF;
    requested_units:=public.checked_product_quantity_internal(catalog.id,request_item->'quantity');
    extra_units:=extra_units+requested_units-1;
    IF extra_units>20 THEN RAISE EXCEPTION 'ORDER_PRODUCT_QUANTITY_LIMIT'; END IF;
    IF item_id IS NOT NULL THEN
      IF item_id=ANY(kept_ids) THEN RAISE EXCEPTION 'ORDER_PRODUCT_UNIT_MISMATCH'; END IF;
      SELECT value INTO STRICT old_item FROM jsonb_array_elements(v_old_products)
       WHERE value->>'id'=catalog.id::text AND (value->>'order_product_ticket_id'=item_id::text
         OR (NOT value ? 'order_product_ticket_id' AND cardinality(existing_ids)=1));
      new_item:=old_item;
    ELSE
      normalized_answers:=public.product_buyer_answers_internal(catalog.id,catalog.buyer_fields,request_item->'customization');
      old_item:='{}';
      new_item:=jsonb_strip_nulls(jsonb_build_object('id',catalog.id,'type',catalog.type_code,
       'title',catalog.title,'type_title',catalog.type_title,'currency_code',catalog.currency_code,'buyer_fields',nullif(catalog.buyer_fields,'[]'),
       'buyer_answers',nullif(normalized_answers,'[]')));
    END IF;
    new_item:=new_item||jsonb_build_object('price',(request_item->>'price')::numeric);
    IF (old_item->>'price')::numeric IS DISTINCT FROM (request_item->>'price')::numeric THEN
      new_item:=new_item||jsonb_build_object('base_price',(request_item->>'price')::numeric,'discount_amount',0);
    END IF;
    FOR unit IN 1..requested_units LOOP
      IF item_id IS NULL THEN
        INSERT INTO eshop.order_product_ticket("order",ticket,product,base_price,net_price)
          VALUES(v_order_id,p_ticket_id,catalog.id,(request_item->>'price')::numeric,(request_item->>'price')::numeric)
          RETURNING id INTO item_id;
        added_ids:=array_append(added_ids,item_id);
      END IF;
      kept_ids:=array_append(kept_ids,item_id);
      v_products_json:=v_products_json||jsonb_build_array(new_item||jsonb_build_object('order_product_ticket_id',item_id));
      v_sum_new:=v_sum_new+(request_item->>'price')::numeric;
      item_id:=NULL;
    END LOOP;
  END LOOP;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(v_products_json) i JOIN eshop.products p ON p.id=(i->>'id')::bigint
     GROUP BY p.id,p.max_per_participant,p.product_type HAVING count(*)>1 AND
       bool_or((i->>'order_product_ticket_id')::bigint=ANY(added_ids)) AND
       (count(*)>p.max_per_participant OR NOT public.product_allows_quantity_internal(p.id,p.product_type))) THEN
    RAISE EXCEPTION 'PRODUCT_QUANTITY_INVALID'; END IF;
  IF EXISTS(SELECT 1 FROM eshop.products p WHERE p.maximum>0 AND EXISTS(
      SELECT 1 FROM eshop.order_product_ticket i WHERE i.id=ANY(added_ids) AND i.product=p.id)
    AND (SELECT count(*) FROM eshop.order_product_ticket i WHERE i.product=p.id
       AND (i.ticket IS DISTINCT FROM p_ticket_id OR i.id=ANY(kept_ids)))>p.maximum) THEN
    RAISE EXCEPTION 'PRODUCT_CAPACITY_EXCEEDED'; END IF;

  IF NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE ticket=p_ticket_id AND NOT id=ANY(kept_ids))
    AND (SELECT jsonb_agg(i ORDER BY i->>'order_product_ticket_id') FROM jsonb_array_elements(v_products_json) i)
      IS NOT DISTINCT FROM (SELECT jsonb_agg(i ORDER BY i->>'order_product_ticket_id') FROM jsonb_array_elements(v_old_products) i) THEN
    RETURN jsonb_build_object('code',200,'data',v_old_data,'message','No changes detected.');
  END IF;

  /* 3) rewrite just that ticket’s products array in orders.data */
  SELECT jsonb_set(
    v_old_data,
    '{tickets}',
    (
      SELECT jsonb_agg(
        CASE WHEN (tckt->>'id')::bigint = p_ticket_id
             THEN jsonb_set(tckt, '{products}', v_products_json)
             ELSE tckt
        END
      )
      FROM jsonb_array_elements(v_old_data->'tickets') AS tckt
    )
  ) INTO v_new_data;

  UPDATE eshop.orders
     SET data = v_new_data
   WHERE id = v_order_id;

  /* Update the ticket timestamp */
  UPDATE eshop.tickets
     SET updated_at = now()
   WHERE id = p_ticket_id;

  UPDATE eshop.order_product_ticket x SET base_price=(i->>'price')::numeric, net_price=(i->>'price')::numeric
    FROM jsonb_array_elements(v_products_json) i
    WHERE x.id=(i->>'order_product_ticket_id')::bigint AND x."order"=v_order_id AND x.ticket=p_ticket_id
      AND x.net_price IS DISTINCT FROM (i->>'price')::numeric;
  UPDATE eshop.spots s SET order_product_ticket=NULL WHERE s.order_product_ticket IN (
    SELECT id FROM eshop.order_product_ticket WHERE ticket=p_ticket_id AND "order"=v_order_id AND NOT id=ANY(kept_ids));
  DELETE FROM eshop.order_product_ticket WHERE ticket=p_ticket_id AND "order"=v_order_id AND NOT id=ANY(kept_ids);

  /* 5) adjust payment_info.amount and order.price by the delta */
  v_diff := v_sum_new - v_sum_old;
  IF v_diff <> 0 THEN
      UPDATE eshop.payment_info
         SET amount = amount + v_diff
       WHERE id = v_payment_info_id;
      UPDATE eshop.orders
         SET price      = COALESCE(price,0) + v_diff,
             updated_at = now()
       WHERE id = v_order_id;
  END IF;

  /* 5a) the shared owner decides eligibility and owns one invalidation. */
  v_reconciliation := public.reconcile_order_payment_internal_v1(v_order_id,'product_edit');
  SELECT price INTO v_price FROM eshop.orders WHERE id=v_order_id;

  PERFORM public.apply_allocations(v_order_id);

  /* 6) append history */
  INSERT INTO eshop.orders_history("order", data, state, price, currency_code)
  VALUES (
    v_order_id,
    v_new_data,
    v_reconciliation->>'final_state',
    (SELECT price FROM eshop.orders WHERE id = v_order_id),
    v_currency_code
  );

  PERFORM public.enqueue_ticket_wallet_internal(ARRAY[p_ticket_id]);
  RETURN jsonb_build_object('code',200,'data',v_new_data);
END;
$$;

-- SOURCE: eshop_orders/order_admission_change.sql
CREATE OR REPLACE FUNCTION public.confirm_order_admission_change_v1(
 p_order_id bigint,p_ticket_id bigint,p_target jsonb,p_answers jsonb,p_fingerprint text,p_command_id uuid
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; command_name text; started jsonb; prepared jsonb; quote jsonb;
 delta numeric; result jsonb; person jsonb; ticket_rows jsonb:='[]'; tid bigint; symbol text; note text;
 ids bigint[]:='{}'; item bigint; source bigint; target bigint; product bigint; plan bigint; swap jsonb;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order_id;
 IF o.id IS NULL OR auth.uid() IS NULL OR public.can_write_orders(o.occasion) IS NOT TRUE OR public.can_read_orders(o.occasion) IS NOT TRUE THEN
   RAISE insufficient_privilege USING MESSAGE='order editor required';
 END IF;
 IF p_fingerprint IS NULL OR p_fingerprint!~'^[a-f0-9]{64}$' OR p_command_id IS NULL
    OR octet_length(p_answers::text)>131072 OR octet_length(p_target::text)>512 THEN
   RAISE invalid_parameter_value USING MESSAGE='confirmed admission preview required';
 END IF;
 command_name:=CASE WHEN p_ticket_id IS NULL THEN 'orders.admission.add' ELSE 'orders.admission.move' END;
 PERFORM public.lock_blueprint_scope_internal(ARRAY[o.occasion]);
 started:=public.begin_client_mutation_v1(p_command_id,command_name,o.occasion,auth.uid(),
   encode(extensions.digest(jsonb_build_array(o.id,p_ticket_id,p_target,p_answers,p_fingerprint)::text,'sha256'),'hex'));
 IF public.can_write_orders(o.occasion) IS NOT TRUE OR public.can_read_orders(o.occasion) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 IF started->>'disposition'='replay' THEN RETURN started->'response'; END IF;

 BEGIN
   prepared:=public.prepare_order_admission_change_internal(o.id,p_ticket_id,p_target,p_answers);
   quote:=prepared->'quote';
   IF quote->>'fingerprint' IS DISTINCT FROM p_fingerprint THEN
     RAISE EXCEPTION 'ORDER_CHANGED_RELOAD_REQUIRED';
   END IF;
   PERFORM public.admit_order_mutation_v1(o.occasion,(quote->>'quantity')::bigint);
   SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order_id;
   SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
   delta:=(quote->>'priceDelta')::numeric;
   IF p_ticket_id IS NULL THEN
     FOR person IN SELECT value FROM jsonb_array_elements(prepared->'selection') LOOP
       SELECT value->>'note' INTO note FROM jsonb_array_elements(person->'fields') WHERE value ? 'note' LIMIT 1;
       symbol:=public.generate_ticket_symbol(oc.organization,o.occasion);
       INSERT INTO eshop.tickets(occasion,state,ticket_symbol,note,data)
       VALUES(o.occasion,'ordered',symbol,note,public.extract_ticket_answers_internal(o.form,person)) RETURNING id INTO tid;
       result:=public.materialize_ticket_products_internal_v1(o.id,o.form,tid,person,NULL);
       ticket_rows:=ticket_rows||jsonb_build_array(jsonb_build_object('id',tid,'ticket_symbol',symbol,
         'note',note,'products',result->'products'));
       ids:=array_append(ids,tid);
     END LOOP;
     UPDATE eshop.orders SET data=jsonb_set(data,'{tickets}',coalesce(data->'tickets','[]')||ticket_rows),
       price=price+delta,updated_at=clock_timestamp() WHERE id=o.id;
     UPDATE eshop.payment_info SET amount=amount+delta WHERE id=o.payment_info AND delta<>0;
   ELSE
     ids:=ARRAY(SELECT jsonb_array_elements_text(prepared->'sourceTicketIds')::bigint);
     item:=(prepared->>'sourceItemId')::bigint;
     source:=(prepared->>'sourceSpotId')::bigint;
     target:=(p_target->>'spotId')::bigint;
     product:=(p_target->>'productId')::bigint;
     plan:=(prepared->>'blueprintId')::bigint;
     IF prepared->>'mapping' IS NOT NULL THEN
       result:=public.set_ticket_seat_assignments(plan,prepared->'mapping',prepared->>'assignmentFingerprint',
         md5(p_command_id::text||':seating')::uuid);
       IF result->>'code' IS DISTINCT FROM '200' THEN RAISE EXCEPTION 'ORDER_CHANGED_RELOAD_REQUIRED'; END IF;
     ELSIF prepared->>'swap' IS NOT NULL THEN
       swap:=prepared->'swap';
       result:=public.swap_blueprint_seats(o.occasion,oc.organization,oc.unit,plan,source,target,
         ARRAY(SELECT jsonb_array_elements_text(swap->'sourceSpotIds')::bigint),
         ARRAY(SELECT jsonb_array_elements_text(swap->'targetSpotIds')::bigint),
         (swap->>'layoutRevision')::bigint,swap->>'confirmationHash',md5(p_command_id::text||':swap')::uuid,true);
       IF result->>'code' IS DISTINCT FROM '200' THEN RAISE EXCEPTION 'ORDER_CHANGED_RELOAD_REQUIRED'; END IF;
     ELSE
       -- Keep the admission item and ticket identities. Reserve the new seat
       -- or standing capacity before releasing the old addressed seat.
       PERFORM public._swap_spots_update_ticket(item,product,target);
       IF target IS NOT NULL THEN
         UPDATE eshop.spots SET order_product_ticket=item,state='ordered',secret=NULL,
           secret_expiration_time=NULL,updated_at=clock_timestamp() WHERE id=target;
         -- The addressed seat replaces any anonymous allocation for that item.
         UPDATE eshop.spots SET order_product_ticket=NULL,state=NULL,resource=NULL,updated_at=clock_timestamp()
           WHERE order_product_ticket=item AND blueprint IS NULL;
       ELSE
         PERFORM public.apply_allocations(o.id);
       END IF;
       UPDATE eshop.spots SET order_product_ticket=NULL,state=NULL,updated_at=clock_timestamp() WHERE id=source;
     END IF;
     UPDATE eshop.tickets SET updated_at=clock_timestamp() WHERE id=ANY(ids);
   END IF;

   IF (SELECT price FROM eshop.orders WHERE id=o.id) IS DISTINCT FROM (quote->>'total')::numeric THEN
     RAISE EXCEPTION 'ORDER_CHANGED_RELOAD_REQUIRED';
   END IF;
   IF prepared->>'swap' IS NULL THEN
     PERFORM public.apply_allocations(o.id);
     UPDATE eshop.orders SET data=jsonb_set(data,'{tickets}',public.order_tickets_with_seating_internal(id,data->'tickets')),
       updated_at=clock_timestamp() WHERE id=o.id;
     IF p_ticket_id IS NULL AND o.state IN ('paid','sent') THEN
       -- Reconciliation can move the whole order back to ordered if it now
       -- has a balance. Already paid orders give the new tickets paid status.
       UPDATE eshop.tickets SET state='paid' WHERE id=ANY(ids);
     END IF;
     PERFORM public.reconcile_order_payment_internal_v1(o.id,'product_edit');
     IF p_ticket_id IS NULL AND o.state='sent' THEN
       PERFORM public.enqueue_eligible_order_tickets_internal(o.id,true);
     END IF;
     INSERT INTO eshop.orders_history("order",data,state,price,currency_code)
     SELECT id,data,state,price,currency_code FROM eshop.orders WHERE id=o.id;
   END IF;
   IF prepared->>'mapping' IS NULL THEN
     UPDATE public.forms SET capacity_revision=capacity_revision+1 WHERE id=o.form;
   END IF;
 EXCEPTION WHEN raise_exception OR check_violation THEN
   RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,
     public.order_admission_rejection_internal(SQLERRM));
 END;
 RETURN public.complete_private_inventory_mutation_v1(p_command_id,o.occasion,command_name,
   jsonb_build_array(jsonb_build_object('entityType','order','entityId',o.id,'operation','update',
     'safeLabel','Order admission','changedFields',jsonb_build_array('tickets','allocations'))),
   ARRAY(SELECT "user" FROM public.occasion_users WHERE occasion=o.occasion),
   quote||jsonb_build_object('orderId',o.id,'ticketIds',to_jsonb(ids)));
END $$;

-- SOURCE: eshop_orders/update_order_contribution.sql
CREATE OR REPLACE FUNCTION public.update_order_contribution_client_sync_v1(
 p_order bigint,p_expected_revision text,p_amount numeric,p_command_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 v_actor uuid:=auth.uid(); v_occasion bigint; v_org bigint;
 v_begin jsonb; v_hash text; o eshop.orders; v_payment bigint;
 v_old_amount numeric; v_price numeric; v_data jsonb; v_fields jsonb;
 v_field text; v_result jsonb; v_users uuid[];
BEGIN
 SELECT o1.occasion,oc.organization INTO v_occasion,v_org FROM eshop.orders o1
 JOIN public.occasions oc ON oc.id=o1.occasion WHERE o1.id=p_order;
 IF v_actor IS NULL OR v_occasion IS NULL OR public.can_write_orders(v_occasion) IS DISTINCT FROM true THEN
  RAISE insufficient_privilege USING MESSAGE='Order unavailable'; END IF;
 IF p_expected_revision IS NULL OR p_expected_revision !~ '^[a-f0-9]{64}$' OR p_command_id IS NULL
  OR p_amount IS NULL OR p_amount NOT BETWEEN 0 AND 1000000 OR p_amount<>round(p_amount,2) THEN
  RAISE invalid_parameter_value USING MESSAGE='Invalid contribution amount'; END IF;

 PERFORM public.lock_blueprint_scope_internal(ARRAY[v_occasion]);
 PERFORM public.payment_policy_fence_internal(v_org);
 v_hash:=encode(extensions.digest(jsonb_build_array(p_order,p_expected_revision,trim_scale(p_amount))::text,'sha256'),'hex');
 v_begin:=public.begin_client_mutation_v1(p_command_id,'orders.contribution.update',v_occasion,v_actor,v_hash);
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[p_order]);
 SELECT * INTO o FROM eshop.orders WHERE id=p_order AND occasion=v_occasion FOR UPDATE;
 IF o.id IS NULL OR public.can_write_orders(v_occasion) IS DISTINCT FROM true THEN
  RAISE insufficient_privilege USING MESSAGE='Order unavailable'; END IF;
 IF v_begin->>'disposition'='replay' THEN RETURN jsonb_set(v_begin->'response','{mutation,replayed}','true'::jsonb); END IF;
 SELECT id INTO v_payment FROM eshop.payment_info WHERE id=o.payment_info FOR UPDATE;
 IF public.operator_order_revision_internal_v1(p_order) IS DISTINCT FROM p_expected_revision THEN
  RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,
   jsonb_build_object('reason','ORDER_CHANGED_RELOAD_REQUIRED')); END IF;
 IF NOT public.can_edit_order_contribution_internal(p_order) THEN
  RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,
   jsonb_build_object('reason','CONTRIBUTION_EDIT_UNAVAILABLE')); END IF;
 IF trim(o.currency_code)='CZK' AND p_amount<>trunc(p_amount) THEN
  RAISE invalid_parameter_value USING MESSAGE='CZK contributions must be whole korunas'; END IF;
 v_old_amount:=(o.data#>>'{contribution,amount}')::numeric;
 v_price:=o.price-v_old_amount+p_amount;
 IF v_old_amount<=0 OR o.price<v_old_amount OR v_price<0 THEN
  RAISE check_violation USING MESSAGE='Order contribution does not match the order total'; END IF;
 IF p_amount=v_old_amount THEN
  RETURN public.complete_client_mutation_outcome_v1(p_command_id,'unchanged',200,
   jsonb_build_object('orderId',p_order,'revision',p_expected_revision)); END IF;

 PERFORM public.check_order_is_mutable(p_order);
 v_field:=o.data#>>'{contribution,fieldId}';
 v_data:=CASE WHEN p_amount=0 THEN o.data-'contribution'
  ELSE jsonb_set(o.data,'{contribution,amount}',to_jsonb(p_amount)) END;
 -- Keep the visible snapshot and any stored answer consistent after correction.
 IF v_field IS NOT NULL AND jsonb_typeof(v_data->'fields')='array'
    AND EXISTS(SELECT 1 FROM jsonb_array_elements(v_data->'fields') entry WHERE entry ? v_field) THEN
  SELECT coalesce(jsonb_agg(answer ORDER BY position) FILTER(WHERE answer<>'{}'::jsonb),'[]') INTO v_fields
  FROM (
   SELECT position,CASE WHEN NOT entry ? v_field THEN entry
    WHEN p_amount=0 THEN entry-v_field
    ELSE jsonb_set(entry,ARRAY[v_field],to_jsonb(p_amount)) END AS answer
   FROM jsonb_array_elements(v_data->'fields') WITH ORDINALITY AS fields(entry,position)
  ) AS corrected;
  v_data:=jsonb_set(v_data,'{fields}',v_fields);
 END IF;

 UPDATE eshop.payment_info SET amount=v_price WHERE id=v_payment;
 UPDATE eshop.orders SET data=v_data,price=v_price,updated_at=clock_timestamp() WHERE id=p_order;
 PERFORM public.reconcile_order_payment_internal_v1(p_order,'product_edit');
 INSERT INTO eshop.orders_history("order",data,state,price,currency_code,created_by)
 SELECT id,data,state,price,currency_code,v_actor FROM eshop.orders WHERE id=p_order;

 v_result:=jsonb_build_object('orderId',p_order,'revision',public.operator_order_revision_internal_v1(p_order));
 SELECT coalesce(array_agg(DISTINCT "user"),'{}') INTO v_users FROM public.occasion_users WHERE occasion=v_occasion;
 RETURN public.complete_private_inventory_mutation_v1(p_command_id,v_occasion,'orders.contribution.update',
  jsonb_build_array(jsonb_build_object('entityType','order','entityId',p_order,'operation','update',
    'safeLabel','Order contribution','changedFields',jsonb_build_array('contribution','price'))),v_users,v_result);
END $$;

-- SOURCE: blueprint/apply_seat_swap_internal.sql
CREATE OR REPLACE FUNCTION public.apply_blueprint_seat_swap_internal(p_first bigint,p_second bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE occ bigint; left_ids bigint[];right_ids bigint[];ids bigint[];v_order_ids bigint[];
 before_orders jsonb;sides jsonb;revisions jsonb;effects jsonb;facts jsonb;result jsonb;i integer;v_order_id bigint;
BEGIN
 SELECT min(occasion) INTO occ FROM eshop.spots WHERE id IN(p_first,p_second);
 IF p_first IS NULL OR p_second IS NULL OR p_first=p_second OR occ IS NULL
  OR (SELECT count(*) FROM eshop.spots WHERE id IN(p_first,p_second) AND occasion=occ)<>2
  OR public.can_write_orders(occ) IS NOT TRUE THEN
  RAISE insufficient_privilege USING MESSAGE='order editor required'; END IF;
 PERFORM public.check_occasion_writable(occ);
 PERFORM public.lock_blueprint_scope_internal(ARRAY[occ]);
 left_ids:=public.blueprint_selection_unit_spots_internal(p_first);
 right_ids:=public.blueprint_selection_unit_spots_internal(p_second);
 IF cardinality(left_ids)<>cardinality(right_ids) OR left_ids && right_ids THEN
  RAISE EXCEPTION 'BLUEPRINT_UNIT_SIZE_MISMATCH'; END IF;
 ids:=left_ids||right_ids;
 PERFORM public.check_blueprint_swap_scope_internal(occ,ids);
 PERFORM public.lock_spot_assignment_scope_internal(ids,'{}'::bigint[],true);
 PERFORM public.check_blueprint_swap_scope_internal(occ,ids);
 -- Ticket rows are locked before rechecking used atomic-unit members.
 PERFORM public.check_blueprint_selection_units_internal(ids);
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'revision',layout_revision) ORDER BY id),'[]')
 INTO revisions FROM eshop.blueprints WHERE id IN(SELECT blueprint FROM eshop.spots WHERE id=ANY(ids));
 SELECT array_agg(DISTINCT i."order") INTO v_order_ids FROM eshop.spots s
 JOIN eshop.order_product_ticket i ON i.id=s.order_product_ticket WHERE s.id=ANY(ids);
 IF EXISTS(SELECT 1 FROM eshop.spots s LEFT JOIN eshop.blueprint_seat_bindings b ON b.spot=s.id
  WHERE s.id=ANY(ids) AND (b.blocked OR s.product IS NULL OR (s.secret IS NOT NULL AND s.secret_expiration_time>statement_timestamp()))) THEN
  RAISE EXCEPTION 'BLUEPRINT_SEAT_PROTECTED'; END IF;
 before_orders:=public.order_payment_snapshot_internal(v_order_ids);
 WITH lifecycle AS MATERIALIZED (SELECT id,state FROM public.blueprint_spot_facts_internal(occ,ids))
 SELECT coalesce(jsonb_agg(jsonb_build_object('spotId',s.id,'title',s.title,'state',lifecycle.state,'productId',s.product,
  'productTitle',p.title,'orderId',o.id,'ticketId',i.ticket,
  'customer',jsonb_build_object('name',o.data->>'name','surname',o.data->>'surname','email',o.data->>'email')) ORDER BY s.id),'[]'),
 coalesce(jsonb_agg(jsonb_build_object('spot',s.id,'blueprint',s.blueprint,'item',i.id,'ticketState',t.state,
  'product',s.product,'price',p.price,'currency',p.currency_code) ORDER BY s.id),'[]')
 INTO sides,facts FROM eshop.spots s LEFT JOIN eshop.products p ON p.id=s.product
 LEFT JOIN eshop.order_product_ticket i ON i.id=s.order_product_ticket LEFT JOIN eshop.tickets t ON t.id=i.ticket
 LEFT JOIN eshop.orders o ON o.id=i."order" LEFT JOIN lifecycle ON lifecycle.id=s.id WHERE s.id=ANY(ids);
 FOR i IN 1..cardinality(left_ids) LOOP PERFORM public.apply_blueprint_seat_pair_locked_internal(left_ids[i],right_ids[i]); END LOOP;
 -- Seat-only edits invalidate customer content too. Reconcile final totals once
 -- per order, so swaps within one order cannot create intermediate paid emails.
 FOR v_order_id IN SELECT id FROM eshop.orders WHERE id=ANY(v_order_ids) ORDER BY id LOOP
  PERFORM public.reconcile_order_payment_internal_v1(v_order_id,'product_edit');
  INSERT INTO eshop.orders_history("order",data,state,price,currency_code)
  SELECT id,data,state,price,currency_code FROM eshop.orders WHERE id=v_order_id;
 END LOOP;
 SELECT coalesce(jsonb_agg(jsonb_build_object('orderId',id,
  'beforeAmount',(before_orders->id::text->>'amount')::numeric,'afterAmount',price,
  'delta',price-(before_orders->id::text->>'amount')::numeric,'currencyCode',currency_code,
  'beforeState',before_orders->id::text->>'state','afterState',state) ORDER BY id),'[]')
 INTO effects FROM eshop.orders WHERE id=ANY(v_order_ids);
 result:=jsonb_build_object('code',200,'spotIds',to_jsonb(ids),'sourceSpotIds',left_ids,'targetSpotIds',right_ids,
  'blueprints',revisions,'sides',sides,'orders',effects);
 RETURN result||jsonb_build_object('confirmationHash',encode(extensions.digest(convert_to(
  jsonb_build_object('first',p_first,'second',p_second,'result',result,'facts',facts,'beforeOrders',before_orders)::text,'UTF8'),'sha256'),'hex'));
END $$;

-- SOURCE: eshop_orders/operator_orders.sql
CREATE OR REPLACE FUNCTION public.manage_operator_order_v1(p_occasion bigint,p_organization bigint,p_unit bigint,
  p_order bigint,p_command_id uuid,p_expected_revision text,p_action text,p_changes jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_order eshop.orders; v_pi eshop.payment_info; v_unit bigint; v_begin jsonb; v_hash text; v_child uuid;
 v_result jsonb; v_actions jsonb; v_item jsonb; v_products jsonb; v_message jsonb; v_users uuid[]; v_data jsonb;
BEGIN
 PERFORM public.check_operator_order_scope_internal_v1(p_occasion,p_organization,p_unit,true);
 IF p_action IS NULL OR p_expected_revision IS NULL OR p_action NOT IN('update','cancel','mark_paid','record_payment','send_tickets') OR p_expected_revision !~ '^[a-f0-9]{64}$'
   OR p_changes IS NULL OR jsonb_typeof(p_changes)<>'object' OR octet_length(p_changes::text)>65536 THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid order command'; END IF;
 IF p_action NOT IN('update','record_payment') AND p_changes<>'{}'::jsonb THEN RAISE invalid_parameter_value USING MESSAGE='unexpected order changes'; END IF;
 IF NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND occasion=p_occasion) THEN RAISE insufficient_privilege USING MESSAGE='order unavailable'; END IF;
 -- The contribution command owns payment fences, its revision check and replay.
 IF p_action='update' AND p_changes ? 'contributionAmount' THEN
   IF p_changes-'contributionAmount'<>'{}'::jsonb
      OR jsonb_typeof(p_changes->'contributionAmount') IS DISTINCT FROM 'string'
      OR (p_changes->>'contributionAmount') !~ '^[0-9]{1,8}(\.[0-9]{1,2})?$' THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid order contribution change'; END IF;
   v_result:=public.update_order_contribution_client_sync_v1(
     p_order,p_expected_revision,(p_changes->>'contributionAmount')::numeric,p_command_id);
   IF (v_result->>'code')::integer=200 THEN
     v_result:=jsonb_set(v_result,'{data,occasionId}',to_jsonb(p_occasion));
   END IF;
   RETURN v_result;
 END IF;
 v_hash:=encode(extensions.digest(convert_to(jsonb_build_object('order',p_order,'occasion',p_occasion,'organization',p_organization,'unit',p_unit,'revision',p_expected_revision,'action',p_action,'changes',p_changes)::text,'UTF8'),'sha256'),'hex');
 PERFORM public.lock_blueprint_scope_internal(ARRAY[p_occasion]);
 v_begin:=public.begin_client_mutation_v1(p_command_id,'orders.operator.'||p_action,p_occasion,auth.uid(),v_hash);
 IF v_begin->>'disposition'='replay' THEN RETURN jsonb_set(v_begin->'response','{mutation,replayed}','true'); END IF;
 -- Preserve the domain lock order, including form -> order and blueprint scope.
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[p_order]);
 SELECT * INTO v_order FROM eshop.orders WHERE id=p_order AND occasion=p_occasion FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege USING MESSAGE='order unavailable'; END IF;
 SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
 SELECT unit INTO v_unit FROM public.occasions WHERE id=p_occasion;
 IF public.operator_order_revision_internal_v1(p_order) IS DISTINCT FROM p_expected_revision THEN
   RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,jsonb_build_object('orderId',p_order,'reason','ORDER_CHANGED_RELOAD_REQUIRED')); END IF;
 v_actions:=public.get_order_allowed_actions_internal_v1(p_order);
 IF NOT (v_actions ? CASE p_action WHEN 'update' THEN CASE WHEN p_changes ? 'note' AND p_changes - 'note'='{}'::jsonb THEN 'note' ELSE 'edit' END WHEN 'cancel' THEN 'cancel' WHEN 'mark_paid' THEN 'paid' WHEN 'record_payment' THEN 'edit' ELSE 'send' END) THEN
   RAISE insufficient_privilege USING MESSAGE='order action unavailable'; END IF;
 v_child:=md5(p_command_id::text||':domain')::uuid;
 IF p_action='cancel' THEN
   v_result:=public.storno_order_client_sync_v1(p_order,v_child);
 ELSIF p_action='update' THEN
   IF p_changes - ARRAY['responses','note','tickets','paymentDeadline']::text[]<>'{}'::jsonb OR p_changes='{}' THEN RAISE invalid_parameter_value USING MESSAGE='invalid order changes'; END IF;
   IF p_changes ? 'responses' THEN PERFORM public.update_order_responses(p_order,p_changes->'responses'); END IF;
   IF p_changes ? 'note' THEN
     v_result:=public.update_order_note_hidden(p_order,p_changes->>'note');
     IF (v_result->>'code')::int<>200 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='order note rejected'; END IF;
   END IF;
   FOR v_item IN SELECT * FROM jsonb_array_elements(coalesce(p_changes->'tickets','[]')) LOOP
     IF NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE "order"=p_order AND ticket=(v_item->>'ticketId')::bigint) THEN RAISE insufficient_privilege USING MESSAGE='ticket unavailable'; END IF;
     SELECT coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('id',x->'productId','price',x->'price','order_product_ticket_id',x->'orderItemId'))),'[]') INTO v_products FROM jsonb_array_elements(v_item->'products') x;
     v_result:=public.update_ticket_products_client_sync_v1((v_item->>'ticketId')::bigint,v_products,md5(p_command_id::text||':ticket:'||(v_item->>'ticketId'))::uuid);
     IF v_result#>>'{data,reason}' IN ('ADMISSION_CHANGE_REQUIRES_COMMAND','ADMISSION_DATA_AMBIGUOUS','ORDER_PRODUCT_UNIT_ID_REQUIRED','ORDER_PRODUCT_UNIT_MISMATCH') THEN
       RAISE EXCEPTION '%',v_result#>>'{data,reason}';
     END IF;
     IF (v_result->>'code')::int<>200 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='ticket products rejected'; END IF;
   END LOOP;
   IF p_changes ? 'paymentDeadline' THEN
     IF v_pi.id IS NULL OR public.payment_method_is_online_internal(v_pi.payment_method)
       OR jsonb_typeof(p_changes->'paymentDeadline') NOT IN ('null','string') THEN
       RAISE invalid_parameter_value USING MESSAGE='payment deadline unavailable'; END IF;
     PERFORM public.check_order_is_mutable(p_order);
     PERFORM public.set_payment_deadline(v_pi.id,(p_changes->>'paymentDeadline')::timestamptz);
     INSERT INTO eshop.orders_history("order",data,state,price,currency_code)
     SELECT p_order,o.data||jsonb_build_object('payment',public.customer_order_payment_internal(p_order)),o.state,o.price,o.currency_code
     FROM eshop.orders o WHERE o.id=p_order;
   END IF;
 ELSIF p_action='mark_paid' THEN
   v_result:=public.update_order_and_tickets_to_paid_ws(p_order);
   IF (v_result->>'code')::int<>200 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='payment state rejected'; END IF;
   v_result:=NULL;
 ELSIF p_action='record_payment' THEN
   IF NOT (p_changes ?& ARRAY['amount','currency','receivedAt']) OR p_changes - ARRAY['amount','currency','receivedAt','note']::text[]<>'{}'::jsonb
     OR jsonb_typeof(p_changes->'amount') IS DISTINCT FROM 'string' OR jsonb_typeof(p_changes->'currency') IS DISTINCT FROM 'string' OR jsonb_typeof(p_changes->'receivedAt') IS DISTINCT FROM 'string'
     OR v_pi.id IS NULL OR public.payment_method_is_online_internal(v_pi.payment_method) OR (p_changes->>'currency') IS DISTINCT FROM trim(v_order.currency_code)
     OR (p_changes->>'amount') !~ '^[0-9]{1,8}(\.[0-9]{1,2})?$' OR (p_changes->>'amount')::numeric<=0 THEN
     RAISE invalid_parameter_value USING MESSAGE='manual payment unavailable'; END IF;
   PERFORM public.command_payment_operation(p_changes||jsonb_build_object('operation','record_payment',
     'orderId',p_order,'method','cash'),md5(p_command_id::text||':payment')::uuid);
 ELSIF p_action='send_tickets' THEN
   v_message:=public.enqueue_order_email('ORDER_TICKETS',jsonb_build_object('order_id',p_order,'requested_by',auth.uid()),p_organization,p_occasion,v_unit,now(),'operator:'||p_command_id);
 END IF;
 v_data:=jsonb_build_object('orderId',p_order,'occasionId',p_occasion,'revision',public.operator_order_revision_internal_v1(p_order))
   ||CASE WHEN v_message IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('delivery','queued','messageId',v_message->'message_id') END;
 IF v_result ? 'mutation' THEN
   IF (v_result->>'code')::int<>200 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='cancellation rejected'; END IF;
   v_result:=jsonb_set(v_result,'{data}',v_data);
   v_result:=jsonb_set(v_result,'{mutation,commandId}',to_jsonb(p_command_id));v_result:=jsonb_set(v_result,'{mutation,receiptId}',to_jsonb(p_command_id));
   RETURN public.finish_client_mutation_v1(p_command_id,v_result,(v_result#>>'{mutation,commitId}')::uuid);
 END IF;
 IF p_action='send_tickets' THEN
   RETURN public.complete_client_mutation_outcome_v1(p_command_id,'unchanged',200,v_data);
 END IF;
 SELECT coalesce(array_agg(DISTINCT "user"),'{}') INTO v_users FROM public.occasion_users WHERE occasion=p_occasion;
 RETURN public.complete_private_inventory_mutation_v1(p_command_id,p_occasion,'orders.operator.'||p_action,
   jsonb_build_array(jsonb_build_object('entityType','order','entityId',p_order,'operation','update','safeLabel','Order management','changedFields',jsonb_build_array(p_action))),v_users,v_data);
END $$;
