-- Public metadata only. Credentials stay in the service-role external-services RPC.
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
REVOKE ALL ON FUNCTION public.get_order_deletion_context_v1(bigint,uuid)
  FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_order_deletion_context_v1(bigint,uuid)
  TO authenticated;


-- Only the provider-facing service can record verified document identities and
-- completion. Keep the durable fence intact for retries after a remote error.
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
REVOKE ALL ON FUNCTION public.record_cancellation_invoice_deletion(bigint,uuid,uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.record_cancellation_invoice_deletion(bigint,uuid,uuid,bigint) TO service_role;
