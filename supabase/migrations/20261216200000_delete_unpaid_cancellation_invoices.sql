-- Delete unpaid cancellation documents through the existing fenced order deletion.

-- SOURCE: eshop_orders/cancellation_invoice_deletion_schema.sql
ALTER TABLE eshop.order_deletion_fences
 ADD COLUMN cancellation_document_refs jsonb NOT NULL DEFAULT '{}',
 ADD COLUMN cancellation_invoices_deleted boolean NOT NULL DEFAULT false;

-- SOURCE: eshop_transactions/payment_totals.sql
CREATE OR REPLACE FUNCTION public.check_order_delete_money_internal(p_order bigint)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM eshop.cancellation_external_receipts WHERE order_id=p_order)
 OR EXISTS(
  SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=p_order AND (
   EXISTS(SELECT 1 FROM eshop.cancellation_movement_allocations a WHERE a.case_id=c.id)
   OR EXISTS(SELECT 1 FROM eshop.cancellation_refund_links r WHERE r.case_id=c.id)
   OR EXISTS(
    SELECT 1 FROM eshop.cancellation_payment_instructions i
    JOIN eshop.payment_info p ON p.id=i.payment_info_id WHERE i.case_id=c.id AND (
      coalesce(p.paid,0)<>0 OR coalesce(p.returned,0)<>0 OR coalesce(p.paid_externally,0)<>0
      OR EXISTS(SELECT 1 FROM eshop.transactions tx WHERE tx.payment_info=p.id)
      OR EXISTS(SELECT 1 FROM eshop.refund_requests rr WHERE rr.payment_info=p.id)
    )
   )
  )
 ) THEN
  RAISE EXCEPTION 'ORDER_HAS_CANCELLATION_SETTLEMENT_HISTORY';
 END IF;
 IF EXISTS(SELECT 1 FROM eshop.refund_requests WHERE order_id=p_order)
 OR EXISTS(SELECT 1 FROM eshop.orders o JOIN eshop.transactions t ON t.payment_info=o.payment_info
   JOIN eshop.refund_settlements s ON s.transaction_id=t.id WHERE o.id=p_order) THEN
  RAISE EXCEPTION 'ORDER_HAS_REFUND_HISTORY';
 END IF;
END $$;
CREATE OR REPLACE FUNCTION public.check_order_refund_delete_internal(p_order bigint)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.check_order_delete_money_internal(p_order);
 IF EXISTS(SELECT 1 FROM eshop.cancellation_invoice_preparations i
   JOIN eshop.cancellation_cases c ON c.id=i.case_id WHERE c.order_id=p_order)
 AND NOT EXISTS(SELECT 1 FROM eshop.order_deletion_fences
   WHERE order_id=p_order AND cancellation_invoices_deleted) THEN
  RAISE EXCEPTION 'ORDER_HAS_CANCELLATION_SETTLEMENT_HISTORY';
 END IF;
END $$;

-- SOURCE: eshop_orders/get_order_deletion_context_v1.sql
CREATE OR REPLACE FUNCTION public.get_order_deletion_context_v1(
  p_order bigint, p_command_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_occasion bigint; v_unit bigint; v_state text; v_vs bigint;
  v_command text; v_response jsonb; v_invoices jsonb; v_refs jsonb;
  v_requires_invoice boolean;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE insufficient_privilege USING MESSAGE='unit manager, editor or organization admin required';
  END IF;
  -- Deletion removes the order, so a lost response is recovered from its receipt.
  IF p_command_id IS NOT NULL THEN
    SELECT CASE WHEN r.status='expired' THEN public.expired_client_mutation_response_v1(r)
      ELSE r.response END INTO v_response FROM public.client_mutation_receipts r
    JOIN public.occasions oc ON oc.id=r.occasion
    WHERE r.command_id=p_command_id AND r.actor_id=auth.uid()
      AND r.command_name='inventory.order.delete' AND r.status IN ('completed','expired')
      AND r.request_sha256=encode(extensions.digest(convert_to(
        jsonb_build_object('order',p_order)::text,'UTF8'),'sha256'),'hex')
      AND public.can_delete_orders(oc.id);
    IF FOUND THEN RETURN jsonb_build_object('response',v_response); END IF;
    IF EXISTS(SELECT 1 FROM public.client_mutation_receipts WHERE command_id=p_command_id) THEN
      RAISE insufficient_privilege USING MESSAGE='command id unavailable';
    END IF;
  END IF;
  SELECT o.occasion,oc.unit,o.state,pi.variable_symbol
    INTO v_occasion,v_unit,v_state,v_vs
  FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion
    LEFT JOIN eshop.payment_info pi ON pi.id=o.payment_info WHERE o.id=p_order;
  IF v_occasion IS NULL OR NOT public.can_delete_orders(v_occasion) THEN
    RAISE insufficient_privilege USING MESSAGE='unit manager, editor or organization admin required';
  END IF;
  PERFORM public.check_occasion_writable(v_occasion);
  IF v_state IN ('waitlisted','preparing_payment')
    OR EXISTS(SELECT 1 FROM eshop.waitlist_offers WHERE order_id=p_order)
    OR EXISTS(SELECT 1 FROM eshop.orders WHERE source_waitlist_order_id=p_order)
    OR EXISTS(SELECT 1 FROM eshop.waitlist_acceptance_attempts
      WHERE target_order_id=p_order OR source_order_id=p_order) THEN
    -- Admin screens query invoice eligibility before offering direct deletion.
    -- Waitlist history rules out invoice deletion, not that metadata read.
    IF p_command_id IS NULL AND v_state IS DISTINCT FROM 'preparing_payment' THEN
      RETURN jsonb_build_object('hasFakturoid',false);
    END IF;
    RAISE EXCEPTION 'ORDER_HAS_WAITLIST_HISTORY';
  END IF;
  IF p_command_id IS NOT NULL THEN
    -- A committed fence survives the gap between this RPC and external invoice
    -- deletion. Financial commands check it under the same order lock.
    PERFORM 1 FROM public.email_capacity FOR UPDATE;
    PERFORM public.lock_order_capacity_scope_internal(ARRAY[p_order]);
    SELECT o.occasion,oc.unit,o.state,pi.variable_symbol INTO v_occasion,v_unit,v_state,v_vs
    FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion
    LEFT JOIN eshop.payment_info pi ON pi.id=o.payment_info WHERE o.id=p_order;
    IF v_occasion IS NULL OR NOT public.can_delete_orders(v_occasion) THEN
      RAISE insufficient_privilege USING MESSAGE='unit manager, editor or organization admin required';
    END IF;
  END IF;
  PERFORM public.check_order_delete_money_internal(p_order);
  SELECT EXISTS(SELECT 1 FROM eshop.cancellation_invoice_preparations i
    JOIN eshop.cancellation_cases c ON c.id=i.case_id WHERE c.order_id=p_order)
    INTO v_requires_invoice;
  IF v_requires_invoice THEN
    IF public.cancellation_invoice_has_new_payment_internal(p_order) OR EXISTS (
      SELECT 1 FROM eshop.cancellation_invoice_preparations i
      JOIN eshop.cancellation_cases c ON c.id=i.case_id
      LEFT JOIN eshop.external_services s ON s.id=i.service_id AND s.unit=v_unit AND s.type='FAKTUROID'
      WHERE c.order_id=p_order AND (i.mode<>'replace_unpaid' OR i.checkout_command IS NULL
       OR public.cancellation_fakturoid_scope_internal(s.data) IS DISTINCT FROM i.account_scope)
    ) THEN RAISE EXCEPTION 'ORDER_HAS_CANCELLATION_SETTLEMENT_HISTORY'; END IF;
    IF p_command_id IS NULL THEN
      RETURN jsonb_build_object('hasFakturoid',true,'requiresFakturoid',true);
    END IF;
    -- Serialize with the worker's claim before recording the durable fence.
    PERFORM 1 FROM eshop.cancellation_invoice_preparations i
    JOIN eshop.cancellation_cases c ON c.id=i.case_id WHERE c.order_id=p_order
    ORDER BY i.case_id,i.revision FOR UPDATE OF i;
    IF EXISTS(SELECT 1 FROM eshop.cancellation_invoice_preparations i
      JOIN eshop.cancellation_cases c ON c.id=i.case_id
      WHERE c.order_id=p_order AND i.lease_until>clock_timestamp()) THEN
      RAISE EXCEPTION 'CANCELLATION_INVOICE_IN_PROGRESS';
    END IF;
    SELECT jsonb_agg(jsonb_build_object(
      'serviceId',i.service_id,'accountScope',i.account_scope,
      'original',jsonb_build_object('commandId',i.checkout_command,'documentId',i.original_id,
        'variableSymbol',pi.variable_symbol,'currency',trim(pi.currency_code),'amount',pi.amount),
      'replacement',CASE WHEN payment.payment_info_id IS NOT NULL THEN jsonb_build_object(
        'commandId',r.command_id,'documentId',i.replacement_id,'variableSymbol',payment.details->'variableSymbol',
        'currency',payment.details->'currency','amount',payment.details->'amount','dispatched',i.create_dispatched)
      END
    ) ORDER BY i.case_id,i.revision) INTO v_invoices
    FROM eshop.cancellation_invoice_preparations i
    JOIN eshop.cancellation_cases c ON c.id=i.case_id
    JOIN eshop.cancellation_revisions r ON r.case_id=i.case_id AND r.revision=i.revision
    JOIN eshop.orders o ON o.id=c.order_id
    JOIN eshop.payment_info pi ON pi.id=o.payment_info
    LEFT JOIN eshop.cancellation_payment_instructions payment ON payment.case_id=i.case_id AND payment.revision=i.revision
    WHERE c.order_id=p_order;
  ELSIF EXISTS(SELECT 1 FROM eshop.cancellation_cases WHERE order_id=p_order) AND NOT EXISTS (
    SELECT 1 FROM eshop.external_services WHERE unit=v_unit AND type='FAKTUROID'
  ) THEN
    IF p_command_id IS NULL THEN RETURN jsonb_build_object('hasFakturoid',false); END IF;
    RAISE EXCEPTION 'ORDER_HAS_CANCELLATION_SETTLEMENT_HISTORY';
  END IF;
  IF p_command_id IS NOT NULL THEN
    INSERT INTO eshop.order_deletion_fences(order_id,command_id,created_by)
    VALUES(p_order,p_command_id,auth.uid()) ON CONFLICT(order_id) DO NOTHING;
    IF NOT EXISTS(SELECT 1 FROM eshop.order_deletion_fences WHERE order_id=p_order
      AND command_id=p_command_id AND created_by=auth.uid()) THEN
      RAISE EXCEPTION 'ORDER_DELETION_IN_PROGRESS';
    END IF;
  END IF;
  -- Metadata reads do not charge. External deletion attempts share the order
  -- mutation burst budget before credentials/provider work; final SQL charges
  -- its own mutation and item count through the existing command boundary.
  IF p_command_id IS NOT NULL THEN
    PERFORM public.admit_order_mutation_v1(v_occasion,0);
  END IF;
  SELECT m.data->>'command_id' INTO v_command FROM public.email_messages m
    WHERE m.order_id=p_order AND m.code='TICKET_ORDER_CONFIRMATION'
    ORDER BY m.id DESC LIMIT 1;
  IF v_requires_invoice THEN
    SELECT cancellation_document_refs INTO v_refs FROM eshop.order_deletion_fences WHERE order_id=p_order;
    RETURN jsonb_build_object('hasFakturoid',true,'requiresFakturoid',true,
      'cancellationInvoices',v_invoices,'documentRefs',v_refs);
  END IF;
  RETURN jsonb_build_object('hasFakturoid',EXISTS(
    SELECT 1 FROM eshop.external_services WHERE unit=v_unit AND type='FAKTUROID'),
    'commandId',v_command,'variableSymbol',v_vs);
END; $$;
CREATE OR REPLACE FUNCTION public.record_cancellation_invoice_deletion(
  p_order bigint, p_command_id uuid, p_reference uuid DEFAULT NULL, p_document bigint DEFAULT NULL
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[p_order]);
 PERFORM public.check_order_delete_money_internal(p_order);
 IF p_reference IS NULL AND p_document IS NULL THEN
   UPDATE eshop.order_deletion_fences SET cancellation_invoices_deleted=true
   WHERE order_id=p_order AND command_id=p_command_id;
 ELSIF p_reference IS NOT NULL AND p_document>0 AND EXISTS (
   SELECT 1 FROM eshop.cancellation_cases c
   JOIN eshop.cancellation_invoice_preparations i ON i.case_id=c.id
   JOIN eshop.cancellation_revisions r ON r.case_id=i.case_id AND r.revision=i.revision
   WHERE c.order_id=p_order AND p_reference IN (i.checkout_command,r.command_id)
 ) THEN
   UPDATE eshop.order_deletion_fences
   SET cancellation_document_refs=cancellation_document_refs||jsonb_build_object(p_reference::text,p_document)
   WHERE order_id=p_order AND command_id=p_command_id
     AND (cancellation_document_refs->p_reference::text IS NULL
          OR cancellation_document_refs->p_reference::text=to_jsonb(p_document));
 ELSE RAISE invalid_parameter_value;
 END IF;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
END $$;

-- SOURCE: eshop_orders/delete_order.sql
CREATE OR REPLACE FUNCTION public.delete_order_internal_v1(order_id BIGINT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  payment_info_id BIGINT;
  order_product_ticket_ids BIGINT[];
  ticket_ids BIGINT[];
  order_oc BIGINT;
  ou_record RECORD;
  form_id BIGINT;
  related_orders BIGINT[];
  offer_ids UUID[];
  v_activity_impacts jsonb := '[]'::jsonb;
BEGIN
  -- Retrieve the order's occasion and payment_info.
  SELECT occasion, payment_info, form
    INTO order_oc, payment_info_id, form_id
    FROM eshop.orders
   WHERE id = delete_order_internal_v1.order_id;

  IF order_oc IS NULL THEN
    RAISE EXCEPTION 'Order not found.';
  END IF;

  -- Deletion belongs to scoped unit managers/editors and organization admins.
  IF auth.uid() IS NULL OR NOT public.can_delete_orders(order_oc) THEN
    RAISE insufficient_privilege USING MESSAGE='unit manager, editor or organization admin required';
  END IF;
  -- The queue send gate locks global capacity before an order. Deletion must
  -- acquire that outer lock before the form/order helper to avoid inversion.
  PERFORM 1 FROM public.email_capacity FOR UPDATE;
  -- Form serialization fences offer issuance, acceptance, expiry and recovery.
  -- Lock every directly related order in ID order before changing any links.
  PERFORM 1 FROM public.forms WHERE id=form_id FOR UPDATE;
  SELECT array_agg(DISTINCT id ORDER BY id) INTO related_orders FROM (
    SELECT o.id FROM eshop.orders o WHERE o.id=delete_order_internal_v1.order_id OR o.source_waitlist_order_id=delete_order_internal_v1.order_id
      OR o.id=(SELECT source_waitlist_order_id FROM eshop.orders WHERE id=delete_order_internal_v1.order_id)
    UNION SELECT a.source_order_id FROM eshop.waitlist_acceptance_attempts a WHERE a.source_order_id=delete_order_internal_v1.order_id OR a.target_order_id=delete_order_internal_v1.order_id
    UNION SELECT a.target_order_id FROM eshop.waitlist_acceptance_attempts a WHERE a.source_order_id=delete_order_internal_v1.order_id OR a.target_order_id=delete_order_internal_v1.order_id
  ) related;
  IF EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=ANY(related_orders)
      AND (o.occasion<>order_oc OR o.form IS DISTINCT FROM form_id)) THEN
    RAISE EXCEPTION 'ORDER_WAITLIST_SCOPE_MISMATCH'; END IF;
  PERFORM public.check_batch_order_delete_internal(order_id);
  PERFORM public.lock_order_capacity_scope_internal(related_orders);
  IF EXISTS(SELECT 1 FROM eshop.orders WHERE id=delete_order_internal_v1.order_id AND state='preparing_payment')
    OR EXISTS(SELECT 1 FROM eshop.waitlist_acceptance_attempts a
      WHERE (a.target_order_id=delete_order_internal_v1.order_id OR a.source_order_id=delete_order_internal_v1.order_id) AND a.state='preparing') THEN
    RAISE EXCEPTION 'WAITLIST_ACCEPTANCE_IN_PROGRESS'; END IF;
  UPDATE public.forms SET capacity_revision=capacity_revision+1 WHERE id IN(SELECT form FROM eshop.orders WHERE id=delete_order_internal_v1.order_id);
  -- Match occasion configuration/deletion: forms precede the occasion row.
  -- The group/activity advisory lock does not fence an occasion's unit move.
  PERFORM 1 FROM public.occasions WHERE id=order_oc FOR SHARE;
  PERFORM public.lock_activity_aggregate_internal_v1(order_oc);
  IF auth.uid() IS NULL OR NOT public.can_delete_orders(order_oc) THEN
    RAISE insufficient_privilege USING MESSAGE='unit manager, editor or organization admin required';
  END IF;

  -- After authorization, match the worker lock order (capacity, order,
  -- attempts, message). Recheck the order after locking against concurrent edits.
  PERFORM 1 FROM public.email_capacity FOR UPDATE;
  SELECT o.payment_info INTO payment_info_id
    FROM eshop.orders o
   WHERE o.id = delete_order_internal_v1.order_id AND o.occasion = order_oc
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order not found or occasion changed.';
  END IF;

  PERFORM public.check_order_refund_delete_internal(order_id);

  -- Delete attention while message identities still exist. Cascading recipients
  -- and deliveries make every overview, count and badge agree immediately.
  PERFORM public.notification_center_prepared_delete_events(ARRAY(SELECT * FROM public.notification_center_prepared_order_events(delete_order_internal_v1.order_id)));
  DELETE FROM public.notification_center_events WHERE id=ANY(ARRAY(SELECT * FROM public.notification_center_prepared_order_events(delete_order_internal_v1.order_id)));
  DELETE FROM public.notification_center_source_state s
  USING public.email_messages m
  WHERE m.order_id=delete_order_internal_v1.order_id
    AND s.organization=m.organization AND s.source_key='email:'||m.message_id;

  -- Remove every queued/reminder/provider record for this order. log_emails
  -- and address suppressions are independent audit/safety records and remain.
  DELETE FROM public.email_delivery_events e
   WHERE e.message_id IN (SELECT m.message_id FROM public.email_messages m
                           WHERE m.order_id = delete_order_internal_v1.order_id)
      OR e.attempt_id IN (SELECT a.attempt_id FROM public.email_attempts a
                          JOIN public.email_messages m USING (message_id)
                         WHERE m.order_id = delete_order_internal_v1.order_id)
      OR e.provider_message_id IN (
           SELECT m.provider_message_id FROM public.email_messages m
            WHERE m.order_id = delete_order_internal_v1.order_id
           UNION
           SELECT a.provider_message_id FROM public.email_attempts a
           JOIN public.email_messages m USING (message_id)
            WHERE m.order_id = delete_order_internal_v1.order_id);

  DELETE FROM public.email_confirmation_receipts r
   WHERE r.message_id IN (SELECT m.message_id FROM public.email_messages m
                          WHERE m.order_id = delete_order_internal_v1.order_id);
  DELETE FROM public.email_attempts a
   WHERE a.message_id IN (SELECT m.message_id FROM public.email_messages m
                          WHERE m.order_id = delete_order_internal_v1.order_id);
  DELETE FROM public.email_messages m
   WHERE m.order_id = delete_order_internal_v1.order_id;

  -- Collect all order_product_ticket IDs for the order.
  SELECT ARRAY(SELECT id FROM eshop.order_product_ticket WHERE "order" = delete_order_internal_v1.order_id)
    INTO order_product_ticket_ids;

  -- Collect all ticket IDs from the order_product_ticket rows.
  SELECT ARRAY(SELECT ticket
                 FROM eshop.order_product_ticket
                WHERE "order" = delete_order_internal_v1.order_id
                  AND ticket IS NOT NULL)
    INTO ticket_ids;

  IF EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=ANY(ticket_ids) AND x."order"<>delete_order_internal_v1.order_id) THEN
    RAISE EXCEPTION 'TICKET_LINKED_TO_ANOTHER_ORDER'; END IF;

  -- Remove only this order's capability/offer evidence. Accepted children are
  -- independent orders: detach their source FK, never their tickets or finance.
  SELECT coalesce(array_agg(w.id),'{}') INTO offer_ids FROM eshop.waitlist_offers w WHERE w.order_id=delete_order_internal_v1.order_id;
  PERFORM 1 FROM eshop.waitlist_acceptance_attempts a
    WHERE a.source_order_id=delete_order_internal_v1.order_id OR a.target_order_id=delete_order_internal_v1.order_id ORDER BY a.command_id FOR UPDATE;
  PERFORM 1 FROM eshop.waitlist_offers w WHERE w.id=ANY(offer_ids) ORDER BY w.id FOR UPDATE;
  PERFORM 1 FROM eshop.waitlist_offer_slots x
    WHERE x.offer_id=ANY(offer_ids) OR x.ticket_id=ANY(ticket_ids) OR x.resulting_order_id=delete_order_internal_v1.order_id ORDER BY x.id FOR UPDATE;
  DELETE FROM eshop.waitlist_capabilities c WHERE c.order_id=delete_order_internal_v1.order_id OR c.offer_id=ANY(offer_ids);
  DELETE FROM eshop.waitlist_acceptance_attempts a WHERE a.source_order_id=delete_order_internal_v1.order_id OR a.target_order_id=delete_order_internal_v1.order_id;
  UPDATE eshop.waitlist_offer_slots x SET resulting_order_id=NULL,updated_at=clock_timestamp() WHERE x.resulting_order_id=delete_order_internal_v1.order_id;
  DELETE FROM eshop.waitlist_offer_slots x WHERE x.offer_id=ANY(offer_ids) OR x.ticket_id=ANY(ticket_ids);
  DELETE FROM eshop.waitlist_offers w WHERE w.id=ANY(offer_ids);
  UPDATE eshop.orders o SET source_waitlist_order_id=NULL,updated_at=clock_timestamp() WHERE o.source_waitlist_order_id=delete_order_internal_v1.order_id;

  -- Free any spots that reference these order_product_ticket rows:
  -- set order_product_ticket, secret, and secret_expiration_time to NULL.
  UPDATE eshop.spots
     SET order_product_ticket      = NULL,
         secret                  = NULL,
         secret_expiration_time  = NULL,
         updated_at              = NOW()
   WHERE order_product_ticket = ANY(order_product_ticket_ids);

  -- Delete the related order_product_ticket entries.
  DELETE FROM eshop.order_product_ticket WHERE "order" = delete_order_internal_v1.order_id;

  -- Ticket-bound membership teardown has one domain owner, independent of
  -- the retired public RPC. Authorization remains the order's manager boundary.
  IF EXISTS(SELECT 1 FROM public.occasion_users WHERE ticket=ANY(ticket_ids) AND occasion<>order_oc) THEN
    RAISE invalid_parameter_value USING MESSAGE='ticket membership belongs to another occasion';
  END IF;
  FOR ou_record IN SELECT "user",occasion FROM public.occasion_users
    WHERE ticket=ANY(ticket_ids) AND occasion=order_oc ORDER BY "user"
  LOOP
    v_activity_impacts:=v_activity_impacts || public.remove_occasion_user_domain_internal_v1(order_oc,ou_record."user");
  END LOOP;
  -- The canonical order facade already invalidates profiles for remaining members.
  -- Teardown must also invalidate affected activity projections in sorted order.
  INSERT INTO public.client_sync_private_scopes(component,occasion,user_id,source_revision)
  SELECT DISTINCT x->>'component',order_oc,(x->>'userId')::uuid,1
  FROM jsonb_array_elements(v_activity_impacts) x
  JOIN public.occasion_users ou ON ou.occasion=order_oc AND ou."user"=(x->>'userId')::uuid
  WHERE x->>'component'='private_activity' ORDER BY 1,3
  ON CONFLICT(component,occasion,user_id) DO UPDATE
    SET source_revision=public.client_sync_private_scopes.source_revision+1,updated_at=clock_timestamp();

  -- Delete the related tickets.
  -- This is now safe, as any occasion_users foreign key constraints
  -- should be resolved by the loop above.
  PERFORM public.enqueue_ticket_wallet_internal(ticket_ids);
  DELETE FROM eshop.tickets WHERE id = ANY(ticket_ids);

  -- Delete order history rows.
  DELETE FROM eshop.orders_history WHERE "order" = delete_order_internal_v1.order_id;

  -- Order-specific bank requests must not keep the order alive through their FK.
  DELETE FROM eshop.bank_account_requests WHERE "order" = delete_order_internal_v1.order_id;

  -- If a payment_info row exists, first free it from the order reference, then delete it.
  IF payment_info_id IS NOT NULL THEN
    UPDATE eshop.orders
       SET payment_info = NULL
     WHERE id = delete_order_internal_v1.order_id;

    -- Retain imported/manual bank transactions while removing their payment link.
    UPDATE eshop.transactions
       SET payment_info = NULL
     WHERE payment_info = payment_info_id;

    DELETE FROM eshop.payment_info WHERE id = payment_info_id;
  END IF;

  -- The locked guard rules out transfers and requires remote invoice cleanup.
  -- Keep bank reference reservations and detach their now-defunct payment target.
  WITH removed AS (
    DELETE FROM eshop.cancellation_payment_instructions i
    USING eshop.cancellation_cases c
    WHERE i.case_id=c.id AND c.order_id=delete_order_internal_v1.order_id
    RETURNING i.payment_info_id
  )
  DELETE FROM eshop.payment_info p USING removed WHERE p.id=removed.payment_info_id;
  DELETE FROM eshop.cancellation_revisions r
  USING eshop.cancellation_cases c
  WHERE r.case_id=c.id AND c.order_id=delete_order_internal_v1.order_id;
  DELETE FROM eshop.cancellation_cases c WHERE c.order_id=delete_order_internal_v1.order_id;

  -- Finally, delete the order record.
  DELETE FROM eshop.orders WHERE id = delete_order_internal_v1.order_id;

END;
$$;

-- SOURCE: cancellation_settlement/fakturoid.sql
CREATE OR REPLACE FUNCTION public.claim_cancellation_invoice_preparation()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE job eshop.cancellation_invoice_preparations; r eshop.cancellation_revisions;
 o eshop.orders; p eshop.payment_info; payment jsonb; token uuid:=gen_random_uuid();
BEGIN
 PERFORM public.require_service_role();
 SELECT i.* INTO job FROM eshop.cancellation_invoice_preparations i
 JOIN eshop.cancellation_cases c ON c.id=i.case_id
 WHERE i.state='pending' AND i.retry_at<=clock_timestamp()
   AND (i.lease_until IS NULL OR i.lease_until<=clock_timestamp())
   AND NOT EXISTS(SELECT 1 FROM eshop.order_deletion_fences f WHERE f.order_id=c.order_id)
 ORDER BY i.retry_at,i.case_id,i.revision LIMIT 1 FOR UPDATE OF i SKIP LOCKED;
 IF NOT FOUND THEN RETURN NULL; END IF;
 UPDATE eshop.cancellation_invoice_preparations SET lease_token=token,
   lease_until=clock_timestamp()+interval '3 minutes',attempts=attempts+1
 WHERE case_id=job.case_id AND revision=job.revision;
 SELECT ord.* INTO STRICT o FROM eshop.cancellation_cases c JOIN eshop.orders ord ON ord.id=c.order_id WHERE c.id=job.case_id;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=job.case_id AND revision=job.revision;
 SELECT * INTO STRICT p FROM eshop.payment_info WHERE id=o.payment_info;
 SELECT i.details || jsonb_build_object('accountNumberHumanReadable',b.account_number_human_readable) INTO payment
 FROM eshop.cancellation_payment_instructions i JOIN eshop.payment_info pi ON pi.id=i.payment_info_id
 JOIN eshop.bank_accounts b ON b.id=pi.bank_account WHERE i.case_id=job.case_id AND i.revision=job.revision;
 RETURN jsonb_build_object('caseId',job.case_id,'revision',job.revision,'token',token,'order',o.id,
   'mode',job.mode,'checkoutCommand',job.checkout_command,'serviceId',job.service_id,'originalId',job.original_id,'expectedSymbol',p.variable_symbol,
   'expectedCurrency',trim(p.currency_code),'expectedAmount',p.amount,'cancelDispatched',job.cancel_dispatched,
   'createDispatched',job.create_dispatched,'commandId',r.command_id,'payment',payment,
   'buyer',jsonb_strip_nulls(jsonb_build_object(
     'client_name',nullif(btrim(concat_ws(' ',o.data->>'name',o.data->>'surname')),''),
     'client_street',nullif(o.data->>'street',''),'client_city',nullif(o.data->>'city',''),
     'client_zip',nullif(o.data->>'zip',''),'client_country',nullif(o.data->>'country',''))));
END $$;
CREATE OR REPLACE FUNCTION public.advance_cancellation_invoice_preparation(
 p_case uuid,p_revision int,p_token uuid,p_action text,p_document bigint DEFAULT NULL)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE job eshop.cancellation_invoice_preparations; v_order_id bigint;
BEGIN
 PERFORM public.require_service_role();
 SELECT c.order_id INTO STRICT v_order_id FROM eshop.cancellation_cases c WHERE c.id=p_case;
 PERFORM public.lock_customer_order_change_internal(v_order_id);
 IF EXISTS(SELECT 1 FROM eshop.order_deletion_fences f WHERE f.order_id=v_order_id)
 THEN RETURN false; END IF;
 SELECT * INTO STRICT job FROM eshop.cancellation_invoice_preparations WHERE case_id=p_case AND revision=p_revision FOR UPDATE;
 IF job.state<>'pending' OR job.lease_token IS DISTINCT FROM p_token OR job.lease_until<=clock_timestamp() THEN RETURN false; END IF;
 IF (job.mode='replace_unpaid' AND public.cancellation_invoice_has_new_payment_internal(v_order_id))
  OR (job.mode='collect_after_accounting' AND NOT EXISTS (
   SELECT 1 FROM eshop.cancellation_revisions r WHERE r.case_id=p_case AND r.revision=p_revision
   AND (public.cancellation_case_balance_internal(p_case)->>'balance')::numeric=r.confirmed_balance
  )) THEN
  p_action:='payment_received';
 ELSIF NOT EXISTS (
   SELECT 1 FROM eshop.external_services s JOIN public.occasions oc ON oc.unit=s.unit
   JOIN eshop.orders o ON o.occasion=oc.id
   WHERE o.id=v_order_id AND s.id=job.service_id AND s.type='FAKTUROID'
     AND public.cancellation_fakturoid_scope_internal(s.data)=job.account_scope
 ) OR EXISTS (
   SELECT 1 FROM eshop.cancellation_payment_instructions i
   JOIN eshop.payment_info p ON p.id=i.payment_info_id
   WHERE i.case_id=p_case AND i.revision=p_revision AND
   p.bank_account IS DISTINCT FROM (public.cancellation_receiving_account_internal(v_order_id,trim(p.currency_code))).id
 ) THEN
  p_action:='document_changed';
 END IF;
 CASE p_action
 WHEN 'cancel' THEN
  IF job.mode<>'replace_unpaid' OR job.cancel_dispatched OR p_document IS NULL OR p_document<=0 THEN RETURN false; END IF;
  UPDATE eshop.cancellation_invoice_preparations SET original_id=p_document,cancel_dispatched=true
  WHERE case_id=p_case AND revision=p_revision;
 WHEN 'create' THEN
  IF job.create_dispatched
    OR (job.mode='replace_unpaid' AND NOT job.cancel_dispatched)
    OR job.original_id IS DISTINCT FROM p_document
    OR NOT EXISTS(SELECT 1 FROM eshop.cancellation_payment_instructions i WHERE i.case_id=p_case AND i.revision=p_revision)
  THEN RETURN false; END IF;
  UPDATE eshop.cancellation_invoice_preparations SET create_dispatched=true
  WHERE case_id=p_case AND revision=p_revision;
 WHEN 'ready' THEN
  IF (job.mode='replace_unpaid' AND NOT job.cancel_dispatched) OR EXISTS(
    SELECT 1 FROM eshop.cancellation_payment_instructions i WHERE i.case_id=p_case AND i.revision=p_revision
  ) IS DISTINCT FROM (job.create_dispatched AND p_document IS NOT NULL AND p_document>0)
   OR (NOT job.create_dispatched AND p_document IS NOT NULL)
  THEN RETURN false; END IF;
  UPDATE eshop.cancellation_invoice_preparations SET state='ready',replacement_id=p_document,lease_token=NULL,lease_until=NULL
  WHERE case_id=p_case AND revision=p_revision;
  PERFORM public.enqueue_cancellation_settlement_internal(p_case,p_revision);
  PERFORM public.wake_email_worker();
 WHEN 'retry' THEN
  IF job.attempts<8 THEN
   UPDATE eshop.cancellation_invoice_preparations SET lease_token=NULL,lease_until=NULL,
     retry_at=clock_timestamp()+make_interval(secs=>least(1800,30*power(2,attempts)::int))
   WHERE case_id=p_case AND revision=p_revision;
   RETURN true;
  END IF;
 WHEN 'create_rejected' THEN
  IF NOT job.create_dispatched THEN RETURN false; END IF;
  UPDATE eshop.cancellation_invoice_preparations SET create_dispatched=false
  WHERE case_id=p_case AND revision=p_revision;
 WHEN 'document_missing', 'accounting_document', 'document_changed', 'payment_received', 'replacement_uncertain' THEN
  NULL;
 ELSE
  RAISE invalid_parameter_value;
 END CASE;
 IF p_action IN ('cancel','create','ready') THEN RETURN true; END IF;
 UPDATE eshop.cancellation_invoice_preparations SET state='attention',
  reason=CASE WHEN p_action='retry' AND job.create_dispatched THEN 'replacement_uncertain'
              WHEN p_action='retry' THEN 'provider_unavailable' ELSE p_action END,
  lease_token=NULL,lease_until=NULL
 WHERE case_id=p_case AND revision=p_revision;
 PERFORM public.notification_center_order_internal(v_order_id,'payment_problem',
  'cancellation:'||p_case||':invoice:'||p_revision,NULL,
  jsonb_build_object('reason','cancellation_invoice_preparation_attention','cancellationCase',p_case));
 RETURN false;
END $$;
CREATE OR REPLACE FUNCTION public.confirm_cancellation_invoice_accounting(p_order bigint,p_case uuid,p_revision int)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE job eshop.cancellation_invoice_preparations; r eshop.cancellation_revisions; instruction jsonb;
BEGIN
 IF auth.uid() IS NULL OR public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 IF EXISTS(SELECT 1 FROM eshop.order_deletion_fences WHERE order_id=p_order)
 THEN RAISE EXCEPTION 'ORDER_DELETION_IN_PROGRESS'; END IF;
 IF public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE
  OR NOT EXISTS(SELECT 1 FROM eshop.cancellation_cases c WHERE c.id=p_case AND c.order_id=p_order)
 THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case ORDER BY revision DESC LIMIT 1;
 SELECT * INTO STRICT job FROM eshop.cancellation_invoice_preparations WHERE case_id=p_case AND revision=p_revision FOR UPDATE;
 IF r.revision<>p_revision THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_PREVIEW_CHANGED'; END IF;
 IF job.state IN ('pending','ready') AND job.accounting_confirmed_at IS NOT NULL THEN
  RETURN jsonb_build_object('state',job.state);
 END IF;
 IF job.state NOT IN ('accounting','attention') OR job.create_dispatched OR r.confirmed_balance<=0
  OR (public.cancellation_case_balance_internal(p_case)->>'balance')::numeric IS DISTINCT FROM r.confirmed_balance
 THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_INVOICE_ACCOUNTING_CHANGED'; END IF;
 UPDATE eshop.cancellation_invoice_preparations SET mode='collect_after_accounting',state='pending',
   accounting_confirmed_by=auth.uid(),accounting_confirmed_at=clock_timestamp(),
   retry_at=clock_timestamp(),attempts=0,reason=NULL
 WHERE case_id=p_case AND revision=p_revision;
 SELECT i.details INTO instruction FROM eshop.cancellation_payment_instructions i WHERE i.case_id=p_case AND i.revision=p_revision;
 IF instruction IS NULL THEN instruction:=public.issue_cancellation_payment_internal(p_case,p_revision); END IF;
 IF instruction IS NULL THEN RAISE EXCEPTION 'CANCELLATION_INVOICE_NO_ACCOUNT' USING ERRCODE='PT409'; END IF;
 RETURN '{"state":"pending"}';
END $$;

-- SOURCE: cancellation_settlement/commands.sql
CREATE OR REPLACE FUNCTION public.confirm_cancellation_settlement(
 p_order bigint,p_input jsonb,p_fingerprint text,p_command_id uuid,p_case uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; v_case_id uuid:=coalesce(p_case,p_command_id); preview jsonb; saved eshop.cancellation_revisions;
 request jsonb; response jsonb; notice jsonb; v_tickets bigint[]; v_revision int; instruction jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND public.can_write_orders(occasion)) THEN
  RAISE insufficient_privilege;
 END IF;
 IF p_command_id IS NULL OR p_fingerprint IS NULL THEN RAISE invalid_parameter_value; END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 IF EXISTS(SELECT 1 FROM eshop.order_deletion_fences WHERE order_id=p_order)
 THEN RAISE EXCEPTION 'ORDER_DELETION_IN_PROGRESS'; END IF;
 IF NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND public.can_write_orders(occasion)) THEN RAISE insufficient_privilege; END IF;
 IF (p_case IS NOT NULL OR p_input ?| ARRAY['fee','balance','allocations','surcharges','allocationConfirmed','manualFxRate','refundDueOn'])
  AND public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 request:=jsonb_build_object('order',p_order,'case',p_case,'preview',p_fingerprint,'input',p_input);
 SELECT * INTO saved FROM eshop.cancellation_revisions WHERE command_id=p_command_id;
 IF saved.command_id IS NOT NULL THEN
  IF saved.command_payload IS DISTINCT FROM request OR saved.author IS DISTINCT FROM auth.uid()
  THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_COMMAND_REUSED'; END IF;
  RETURN saved.receipt||jsonb_build_object('replayed',true);
 END IF;

 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 IF p_case IS NOT NULL AND EXISTS(
  SELECT 1 FROM eshop.cancellation_invoice_preparations doc
  WHERE doc.case_id=p_case AND (doc.state='pending' OR doc.create_dispatched)
 ) THEN
  RAISE EXCEPTION 'CANCELLATION_INVOICE_ACCOUNTING_REQUIRED' USING ERRCODE='PT409';
 END IF;
 preview:=public.preview_cancellation_internal(p_order,p_input,p_case);
 IF encode(extensions.digest(preview::text,'sha256'),'hex') IS DISTINCT FROM p_fingerprint THEN
  RAISE serialization_failure USING MESSAGE='CANCELLATION_PREVIEW_CHANGED';
 END IF;
 IF preview->>'status'<>'calculated' AND p_input->'defer' IS DISTINCT FROM 'true'::jsonb THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_DEFER_CONFIRMATION_REQUIRED'; END IF;
 IF preview->>'status'='calculated' AND preview#>>'{fx,mode}'='fallback'
   AND p_input->'acceptFallback' IS DISTINCT FROM 'true'::jsonb
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_FALLBACK_CONFIRMATION_REQUIRED'; END IF;
 IF p_case IS NULL AND p_input->'defer'='true'::jsonb AND preview->>'status'='calculated' THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_DEFER_REQUIRES_REVIEW';
 END IF;

 v_tickets:=ARRAY(SELECT value::bigint FROM jsonb_array_elements_text(preview->'ticketIds'));
 IF p_case IS NULL THEN
  IF EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE ticket=ANY(v_tickets) AND "order"<>p_order) THEN
   RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_TICKET_SCOPE_CHANGED';
  END IF;
  INSERT INTO eshop.cancellation_cases(id,order_id,policy_id,tickets,requested_at,effective_at,reason,recorded_by,admission_xid)
  VALUES(v_case_id,p_order,(preview->>'policyId')::bigint,v_tickets,now(),(preview->>'effectiveAt')::timestamptz,
    preview->>'reason',auth.uid(),pg_current_xact_id());
 ELSE
  -- Same order lock also fences preparation and sending of the replaced notice.
  IF EXISTS(SELECT 1 FROM public.email_messages m WHERE m.order_id=o.id
    AND m.data#>>'{cancellationSettlement,caseId}'=v_case_id::text AND m.workflow_state IN ('sending','unknown')) THEN
   RAISE serialization_failure USING MESSAGE='CANCELLATION_EMAIL_OUTCOME_UNKNOWN';
  END IF;
  UPDATE public.email_messages SET workflow_state='cancelled',last_error='settlement_revised',lease_token=NULL,lease_until=NULL
  WHERE order_id=o.id AND data#>>'{cancellationSettlement,caseId}'=v_case_id::text
    AND workflow_state IN ('pending','preparing','retry_wait','blocked');
 END IF;

 INSERT INTO eshop.cancellation_movement_allocations(case_id,transaction_id,amount,author,evidence)
 SELECT v_case_id,key::bigint,value::numeric,auth.uid(),p_input->>'allocationEvidence'
 FROM jsonb_each_text(preview->'allocations')
 ON CONFLICT ON CONSTRAINT cancellation_movement_allocations_pkey DO UPDATE
  SET amount=eshop.cancellation_movement_allocations.amount+EXCLUDED.amount,
      evidence=EXCLUDED.evidence,author=EXCLUDED.author;

 IF p_input->'allocationConfirmed'='true' THEN
  UPDATE eshop.cancellation_receipt_review SET reviewed_by=auth.uid(),reviewed_at=clock_timestamp()
  WHERE order_id=p_order AND reviewed_at IS NULL;
 ELSIF p_case IS NULL AND preview->'full'='false' AND preview->>'status'='review_allocation' THEN
  INSERT INTO eshop.cancellation_receipt_review(transaction_id,order_id)
  SELECT t.id,p_order FROM jsonb_array_elements(preview->'allocationCandidates') info
  JOIN eshop.transactions t ON t.id=(info->>'id')::bigint
  WHERE info->>'kind'='income' AND t.amount>0 AND t.payment_info=o.payment_info
  ON CONFLICT(transaction_id) DO NOTHING;
 END IF;

 IF p_case IS NULL THEN
  IF preview->'full'='true'::jsonb THEN
   response:=public.storno_order_client_sync_v1(p_order,p_command_id);
  ELSE
   response:=public.storno_tickets_client_sync_v1(v_tickets,p_command_id);
  END IF;
  IF EXISTS(SELECT 1 FROM eshop.tickets WHERE id=ANY(v_tickets) AND state IS DISTINCT FROM 'storno')
     OR (preview->'full'='true'::jsonb AND (SELECT state FROM eshop.orders WHERE id=p_order)<>'storno')
  THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_ADMISSION_CHANGED'; END IF;
  UPDATE eshop.cancellation_cases SET admission_xid=NULL WHERE id=v_case_id;
  DELETE FROM eshop.cancellation_review_drafts WHERE order_id=p_order;
 ELSIF (preview->'allocations'<>'{}' OR p_input->'allocationConfirmed'='true') AND o.state<>'storno' THEN
  PERFORM public.reconcile_order_payment_internal_v1(p_order,'payment_fact');
 END IF;

 v_revision:=(preview->>'revision')::int;
 INSERT INTO eshop.cancellation_revisions(case_id,revision,command_id,command_payload,author,calculation,confirmed_fee,
  confirmed_balance,note,fallback_accepted)
 VALUES(v_case_id,v_revision,p_command_id,request,auth.uid(),preview||jsonb_build_object('observedAllocationCandidates',public.cancellation_movements_internal(p_order,v_case_id,
     (preview->>'automaticAllocation')::boolean,'{}')->'candidates'),
   (preview->>'confirmedFee')::numeric,(preview->>'confirmedBalance')::numeric,preview->>'note',
   coalesce(p_input->'acceptFallback'='true',false));
 instruction:=public.issue_cancellation_payment_internal(v_case_id,v_revision);
 IF preview->>'invoiceCheckout' IS NOT NULL OR (preview->>'invoiceScope' IS NOT NULL AND (preview->>'confirmedBalance')::numeric>0) THEN
  IF preview->>'invoiceCheckout' IS NOT NULL AND (preview->>'confirmedBalance')::numeric>0 AND instruction IS NULL THEN
   RAISE serialization_failure USING MESSAGE='CANCELLATION_PREVIEW_CHANGED';
  END IF;
  INSERT INTO eshop.cancellation_invoice_preparations(case_id,revision,mode,checkout_command,service_id,account_scope,state)
  VALUES(v_case_id,v_revision,
    CASE WHEN preview->>'invoiceCheckout' IS NOT NULL THEN 'replace_unpaid' ELSE 'collect_after_accounting' END,
    (preview->>'invoiceCheckout')::uuid,(preview->>'invoiceService')::bigint,preview->>'invoiceScope',
    CASE WHEN preview->>'invoiceCheckout' IS NOT NULL THEN 'pending' ELSE 'accounting' END);
  -- The reserved bank reference becomes customer-visible after provider verification.
  instruction:=NULL;
 END IF;
  UPDATE public.notification_center_events e SET status='resolved'
 FROM public.occasions oc WHERE oc.id=o.occasion AND e.organization=oc.organization AND e.occasion=oc.id
  AND e.kind='payment_problem' AND e.data->>'cancellationCase'=v_case_id::text AND e.status<>'resolved';
 notice:=public.enqueue_cancellation_settlement_internal(v_case_id,v_revision);
 PERFORM public.wake_email_worker();
 response:=coalesce(response,'{}')||jsonb_build_object('caseId',v_case_id,'revision',v_revision,'payment',instruction,
   'balance',preview->'confirmedBalance','email',notice);
 UPDATE eshop.cancellation_revisions SET receipt=response WHERE case_id=v_case_id AND revision=v_revision;
 RETURN response;
END $$;

-- SOURCE: emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.email_intent_valid(p_message public.email_messages) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_order eshop.orders; v_pi eshop.payment_info; v_occ public.occasions; v_form public.forms; v_feature jsonb; v_deposit jsonb; v_template_epoch bigint; template_audit jsonb; bank_enabled boolean;
BEGIN
 IF p_message.message_kind='webmail_unread_digest' THEN
  PERFORM public.require_service_role();
  RETURN public.webmail_digest_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='webmail' THEN
  PERFORM public.require_service_role();
  RETURN public.webmail_intent_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='newsletter' THEN
  PERFORM public.require_service_role();
  RETURN public.newsletter_intent_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='buyer_notice' THEN
  PERFORM public.require_service_role();
  RETURN public.buyer_email_intent_valid_internal(p_message,clock_timestamp());
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='MEASUREMENT_APPROVAL_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM analytics.unit_measurement_request q JOIN public.units u ON u.id=q.unit
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE q.unit=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND q.revision=coalesce((p_message.data->>'request_revision')::integer,1)
    AND public.unit_measurement_approval_internal(u.id)->'approved'='false'::jsonb
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 -- Messages queued by older releases expire without notifying anyone.
 IF p_message.message_kind='custom' AND p_message.code='META_CAPI_APPROVAL_REQUEST' THEN
  RETURN false;
 END IF;
 IF p_message.message_kind='admin_notification_digest' THEN
  RETURN p_message.recipient IS NOT DISTINCT FROM public.get_user_delivery_email(p_message.recipient_user)
   AND coalesce(jsonb_array_length(public.notification_center_email_context_internal(p_message.notification_dispatch_id,p_message.recipient_user)->'items'),0)>0;
 END IF;

 PERFORM public.require_service_role();
 IF public.is_demo_occasion(p_message.occasion) THEN RETURN false; END IF;
 IF p_message.expires_at<=now() THEN RETURN false; END IF;
 IF p_message.message_kind='sign_in' AND EXISTS(SELECT 1 FROM public.occasion_users ou
   WHERE ou.occasion=p_message.occasion AND ou."user"=p_message.recipient_user AND (ou.is_editor OR ou.is_editor_view OR ou.is_manager)) THEN
  RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_INVITATION' THEN
  RETURN EXISTS(SELECT 1 FROM public.access_invitations i WHERE i.message_id=p_message.message_id
   AND i.accepted_at IS NULL AND public.access_invitation_valid_internal_v1(i)
   AND i.email=p_message.recipient AND i.occasion IS NOT DISTINCT FROM p_message.occasion AND i.unit=p_message.unit AND i.organization=p_message.organization);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_ACCESS_NOTICE' THEN
  RETURN public.can_manage_member_access_as_actor_internal_v1(p_message.producer_actor,
   CASE WHEN p_message.occasion IS NULL THEN 'unit' ELSE 'occasion' END,coalesce(p_message.occasion,p_message.unit))
   AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
   AND CASE WHEN p_message.occasion IS NULL THEN EXISTS(SELECT 1 FROM public.unit_users WHERE unit=p_message.unit AND "user"=p_message.recipient_user)
    ELSE EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=p_message.occasion AND "user"=p_message.recipient_user) END;
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND p.status='pending'
    AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_APPROVED' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organizations o ON o.id=u.organization
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND o.data->'UNIT_VERIFICATION_APPROVAL_EMAIL'='true'::jsonb
    AND p.status='verified' AND p.reviewed_organization_id=u.organization AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
    AND ((p.reviewed_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.organization_users ou
     WHERE ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin))
    OR (p.submitted_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.unit_users uu
     WHERE uu.unit=u.id AND uu."user"=p_message.recipient_user AND uu.is_manager))));
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_confirmation' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_opened' THEN
  RETURN public.sale_opening_intent_valid_internal(p_message);
 END IF;
 IF p_message.order_id IS NULL THEN
  IF p_message.recipient_user IS NOT NULL AND p_message.message_kind<>'deletion_complete' THEN
   IF p_message.message_kind<>'gotrue' AND public.get_user_delivery_email(p_message.recipient_user) IS DISTINCT FROM p_message.recipient THEN RETURN false; END IF;
   IF p_message.data ? 'sign_in_code_version' AND NOT EXISTS(SELECT 1 FROM public.sign_in_codes WHERE user_id=p_message.recipient_user AND version::text=p_message.data->>'sign_in_code_version' AND expires_at>now() AND consumed_at IS NULL AND attempts<5) THEN RETURN false; END IF;
   IF p_message.data ? 'password_version' AND NOT EXISTS(SELECT 1 FROM auth.users WHERE id=p_message.recipient_user AND encode(extensions.digest(encrypted_password,'sha256'),'hex')=p_message.data->>'password_version') THEN RETURN false; END IF;
   IF p_message.data ? 'reset_hash' AND NOT EXISTS(SELECT 1 FROM public.user_reset_token WHERE "user"=p_message.recipient_user AND encode(extensions.digest(token::text,'sha256'),'hex')=p_message.data->>'reset_hash') THEN RETURN false; END IF;
  END IF;
  IF p_message.data ? 'deletion_request' AND NOT EXISTS(SELECT 1 FROM public.account_deletion_requests WHERE id=(p_message.data->>'deletion_request')::uuid AND status IN ('email_pending','email_sent') AND expires_at>now()) THEN RETURN false; END IF;
  IF p_message.data ? 'google_attempt' AND NOT EXISTS(SELECT 1 FROM public.external_login_attempts WHERE id=(p_message.data->>'google_attempt')::uuid AND mailbox_hash=p_message.data->>'mailbox_hash' AND expires_at>now() AND NOT mailbox_verified) THEN RETURN false; END IF;
  RETURN true;
 END IF;
 SELECT * INTO v_order FROM eshop.orders WHERE id=p_message.order_id;
 IF v_order.id IS NULL OR v_order.occasion<>p_message.occasion THEN RETURN false; END IF;
 IF p_message.data->>'repair_payment_fingerprint' IS NOT NULL AND p_message.data->>'repair_payment_fingerprint' IS DISTINCT FROM public.order_email_payment_fingerprint(v_order.id) THEN RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN
  RETURN v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.order_overview_sources s JOIN eshop.waitlist_capabilities c USING(token_hash)
   WHERE s.command_id=(p_message.data->>'order_overview_command')::uuid AND c.kind='order_view'
   AND c.order_id=v_order.id AND c.form_id=v_order.form AND c.organization_id=p_message.organization
   AND c.revoked_at IS NULL AND c.expires_at>now() AND s.expires_at=c.expires_at);
 END IF;
 IF p_message.message_kind='waitlist_confirmation' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='waitlist_offer' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.waitlist_offers w JOIN eshop.waitlist_offer_slots s ON s.offer_id=w.id
   WHERE w.id=(p_message.data->>'offer_id')::uuid AND w.order_id=v_order.id AND w.expires_at>clock_timestamp() AND s.outcome='pending');
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  v_template_epoch:=coalesce((SELECT e.revision FROM eshop.payment_template_epochs e WHERE e.occasion_id=v_order.occasion),0);
  bank_enabled:=coalesce(public.payment_method_policy_enabled_internal(v_occ.unit,'bank'),false);
  IF p_message.data ? 'paymentTemplateEpoch' THEN
   IF (p_message.data->>'paymentTemplateEpoch')::bigint IS DISTINCT FROM v_template_epoch THEN RETURN false; END IF;
  ELSIF p_message.prepared IS NOT NULL AND (NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method)) THEN
   -- An encrypted legacy snapshot has no attestation for the current template.
   -- Preserve it as audit; a new authorized preparation must replace the intent.
   RETURN false;
  END IF;
  IF NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method) THEN
   template_audit:=public.payment_template_audit_internal(v_order.occasion);
   IF template_audit->'compatible' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  END IF;
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice') THEN
  IF p_message.data#>>'{collectionAction,policyRevision}' IS NULL THEN RETURN false; END IF;
  IF public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}' THEN RETURN false; END IF;
 END IF;
 IF p_message.data#>'{collectionAction,allowed}'='true'::jsonb THEN
 IF (
  public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb OR
  public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}') THEN RETURN false; END IF;
 END IF;
 IF p_message.message_kind='order_storno' THEN
  IF EXISTS(SELECT 1 FROM eshop.order_deletion_fences WHERE order_id=v_order.id) THEN RETURN false; END IF;
  IF NOT p_message.data ? 'cancellationSettlement' THEN RETURN true; END IF;
  RETURN public.normalize_order_email_contact(v_order.data->>'email')=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.cancellation_cases c JOIN eshop.cancellation_revisions r ON r.case_id=c.id
   LEFT JOIN eshop.cancellation_payment_instructions i ON i.case_id=r.case_id AND i.revision=r.revision
   WHERE c.order_id=v_order.id AND c.id::text=p_message.data#>>'{cancellationSettlement,caseId}'
    AND r.revision::text=p_message.data#>>'{cancellationSettlement,revision}'
    AND r.revision=(SELECT max(newer.revision) FROM eshop.cancellation_revisions newer WHERE newer.case_id=c.id)
    AND coalesce(i.details,'null'::jsonb)=p_message.data#>'{cancellationSettlement,payment}'
    AND (r.confirmed_balance IS NULL OR (public.cancellation_case_balance_internal(c.id)->>'balance')::numeric=r.confirmed_balance)
  );
 END IF;
 IF v_order.state IN ('storno','expired','preparing_payment') THEN RETURN false; END IF;
 IF p_message.message_kind='order_tickets'
  AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x."order"=v_order.id AND public.ticket_transfer_completed_internal(x.ticket))
  AND NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.tickets t ON t.id=x.ticket
    WHERE x."order"=v_order.id AND t.state IN ('paid','sent','used') AND NOT public.ticket_transfer_completed_internal(t.id)) THEN
  RETURN false;
 END IF;
 IF p_message.message_kind IN ('order_payment_notice','order_tickets') THEN
  IF EXISTS(SELECT 1 FROM eshop.payment_info WHERE id=v_order.payment_info AND public.payment_method_is_online_internal(payment_method))
   AND public.provider_order_payment_projection_internal(v_order.id)->>'admissionState' IS DISTINCT FROM 'valid' THEN RETURN false; END IF;
  RETURN v_order.state IN ('paid','sent') AND v_order.email_payment_version=p_message.source_version
   AND (p_message.data->>'manual'='true' OR v_order.data->>'email'=p_message.recipient);
 END IF;
 IF p_message.message_kind='order_confirmation' THEN
  RETURN public.order_checkout_email_kind_internal(v_order.id)='order_confirmation'
   AND v_order.state IN ('ordered','paid') AND v_order.email_payment_version=p_message.source_version
   AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='order_reminder' THEN
  IF public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  IF v_pi.payment_method<>'bank' OR v_pi.data#>>'{payment_policy,mode}'='none' THEN RETURN false; END IF;
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_form FROM public.forms WHERE id=v_order.form;
  SELECT x INTO v_feature FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='form';
  SELECT x INTO v_deposit FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='deposit';
  IF p_message.target_time<now()-interval '7 days' OR p_message.source_version IS DISTINCT FROM v_pi.email_reminder_version
   OR coalesce((v_feature->>'is_enabled')::boolean,false)=false
   OR coalesce((v_form.data->>'is_reminder_enabled')::boolean,(v_feature->>'reminder_is_enabled')::boolean,true)=false THEN RETURN false; END IF;
  IF (p_message.data->>'is_deposit_reminder')::boolean IS TRUE THEN
   RETURN v_order.state IN ('paid','sent') AND v_pi.deposit_amount IS NOT NULL AND coalesce(v_pi.paid,0)-coalesce(v_pi.returned,0)+public.cancellation_participation_delta_internal(v_pi.id)<v_pi.amount
    AND (v_deposit->>'is_enabled')::boolean IS TRUE AND v_deposit->>'deposit_deadline' IS DISTINCT FROM 'on_site';
  END IF;
  RETURN v_order.state='ordered' AND v_pi.deadline IS NOT NULL AND coalesce((v_pi.data->>'current_version_reminded')::boolean,false)=false;
 END IF;
 RETURN true;
END $$;
