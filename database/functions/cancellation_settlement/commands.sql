-- The mail worker only needs to know whether a settlement owns the notice.
CREATE OR REPLACE FUNCTION public.order_has_cancellation_settlement_internal(p_order bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=p_order);
$$;
REVOKE ALL ON FUNCTION public.order_has_cancellation_settlement_internal(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.order_has_cancellation_settlement_internal(bigint) TO service_role;

-- Only a private command may stage an admission change. Bind it to the
-- transaction and exact stored selection so legacy and bulk RPCs cannot bypass it.
CREATE OR REPLACE FUNCTION public.assert_cancellation_settlement_internal(p_order bigint,p_tickets bigint[])
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM eshop.cancellation_contracts WHERE order_id=p_order AND policy_id IS NOT NULL)
   AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_cases c
     WHERE c.order_id=p_order AND c.admission_xid=pg_current_xact_id_if_assigned()
       AND c.tickets=p_tickets)
 THEN RAISE EXCEPTION 'CANCELLATION_SETTLEMENT_PREVIEW_REQUIRED' USING ERRCODE='PT409'; END IF;
END $$;

CREATE OR REPLACE FUNCTION public.enqueue_cancellation_settlement_internal(p_case uuid,p_revision int,p_resend uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; o eshop.orders; oc public.occasions;
 v_payment jsonb; v_snapshot jsonb; v_recipient text; invoice_job eshop.cancellation_invoice_preparations;
BEGIN
 SELECT * INTO STRICT c FROM eshop.cancellation_cases WHERE id=p_case;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case AND revision=p_revision;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=c.order_id;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 SELECT * INTO invoice_job FROM eshop.cancellation_invoice_preparations
 WHERE case_id=p_case AND revision=p_revision;
 IF invoice_job.state<>'ready' THEN
  RETURN jsonb_build_object('state','blocked','reason','invoice_preparation','invoiceState',invoice_job.state);
 END IF;
 SELECT details INTO v_payment FROM eshop.cancellation_payment_instructions WHERE case_id=p_case AND revision=p_revision;
 v_recipient:=public.normalize_order_email_contact(o.data->>'email');
 IF v_recipient IS NULL OR position('@' in v_recipient)=0 THEN RETURN '{"state":"skipped","reason":"no_recipient"}'; END IF;
 v_snapshot:=public.cancellation_email_snapshot_internal(
  CASE WHEN invoice_job.mode='replace_unpaid' THEN r.calculation ELSE r.calculation-'invoiceCheckout' END,
  p_case,o.currency_code,v_payment);
 RETURN public.enqueue_email('order_storno',jsonb_build_object('organization',oc.organization,'occasion',oc.id,'unit',oc.unit),
  v_recipient,jsonb_build_object('order_id',o.id,'cancellationSettlement',v_snapshot)||
   CASE WHEN invoice_job.replacement_id IS NOT NULL AND v_payment IS NOT NULL THEN
    jsonb_build_object('cancellationInvoice',jsonb_build_object('id',invoice_job.replacement_id,
     'serviceId',invoice_job.service_id,'commandId',r.command_id))
   ELSE '{}'::jsonb END,
  'settlement:'||p_case||':'||p_revision||coalesce(':resend:'||p_resend,''),'TICKET_ORDER_STORNO',
  now(),NULL,o.id,o.email_payment_version);
END $$;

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

CREATE OR REPLACE FUNCTION public.resend_cancellation_settlement(p_order bigint,p_case uuid,p_revision int,p_request uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE result jsonb;
BEGIN
 IF auth.uid() IS NULL OR p_request IS NULL
  OR NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND public.can_write_orders(occasion)) THEN RAISE insufficient_privilege; END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 IF NOT EXISTS(SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=p_order AND c.id=p_case)
  OR NOT EXISTS(SELECT 1 FROM eshop.cancellation_revisions WHERE case_id=p_case GROUP BY case_id HAVING max(revision)=p_revision)
  OR EXISTS(SELECT 1 FROM public.email_messages WHERE order_id=p_order
      AND data#>>'{cancellationSettlement,caseId}'=p_case::text AND workflow_state IN ('sending','unknown'))
 THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_EMAIL_UNAVAILABLE'; END IF;
 result:=public.enqueue_cancellation_settlement_internal(p_case,p_revision,p_request);
 PERFORM public.wake_email_worker();
 RETURN result;
END $$;

REVOKE ALL ON FUNCTION public.assert_cancellation_settlement_internal(bigint,bigint[]),
  public.enqueue_cancellation_settlement_internal(uuid,int,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.confirm_cancellation_settlement(bigint,jsonb,text,uuid,uuid),
 public.resend_cancellation_settlement(bigint,uuid,int,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.confirm_cancellation_settlement(bigint,jsonb,text,uuid,uuid),
 public.resend_cancellation_settlement(bigint,uuid,int,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.save_cancellation_review(p_order bigint,p_input jsonb,p_fingerprint text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE preview jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND public.can_write_orders(occasion)) THEN
  RAISE insufficient_privilege;
 END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 IF NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND public.can_write_orders(occasion)) THEN
  RAISE insufficient_privilege;
 END IF;
 IF p_input ?| ARRAY['fee','balance','allocations','surcharges','allocationConfirmed','manualFxRate','refundDueOn'] AND public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN
  RAISE insufficient_privilege;
 END IF;
 preview:=public.preview_cancellation_internal(p_order,p_input);
 IF encode(extensions.digest(preview::text,'sha256'),'hex') IS DISTINCT FROM p_fingerprint THEN
  RAISE serialization_failure USING MESSAGE='CANCELLATION_PREVIEW_CHANGED'; END IF;
 INSERT INTO eshop.cancellation_review_drafts(order_id,input,fingerprint,assigned_to)
 VALUES(p_order,p_input,p_fingerprint,auth.uid())
 ON CONFLICT(order_id) DO UPDATE SET input=excluded.input,fingerprint=excluded.fingerprint,
  updated_at=clock_timestamp(),assigned_to=excluded.assigned_to;
END $$;

REVOKE ALL ON FUNCTION public.save_cancellation_review(bigint,jsonb,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.save_cancellation_review(bigint,jsonb,text) TO authenticated;
