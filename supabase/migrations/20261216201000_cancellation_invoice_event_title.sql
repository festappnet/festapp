-- Include the event title and verify buyer name repair for cancellation invoices.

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
   'occasionTitle',(SELECT oc.title FROM public.occasions oc WHERE oc.id=o.occasion),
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
 WHEN 'repair_buyer_name' THEN
  RETURN job.create_dispatched AND (job.mode<>'replace_unpaid' OR job.cancel_dispatched)
    AND p_document IS NOT NULL AND p_document>0 AND p_document IS DISTINCT FROM job.original_id
    AND EXISTS(SELECT 1 FROM eshop.cancellation_payment_instructions i WHERE i.case_id=p_case AND i.revision=p_revision);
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
