-- Expose the booked policy mode without changing settlement previews or fingerprints.

-- SOURCE: cancellation_settlement/preview.sql
CREATE OR REPLACE FUNCTION public.get_cancellation_context(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; result jsonb; documents jsonb;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF auth.uid() IS NULL OR o.id IS NULL OR public.can_read_orders(o.occasion) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 documents:=CASE WHEN public.can_adjust_cancellation_settlement(o.id)
   THEN public.cancellation_contract_documents_internal(o.id) ELSE '[]' END;
 SELECT jsonb_build_object('configured',p.id IS NOT NULL,'canCancel',public.can_write_orders(o.occasion),
   'canAdjust',public.can_adjust_cancellation_settlement(p_order),
   'simulationOnly',p.rules->'simulationOnly' IS NOT DISTINCT FROM 'true'::jsonb,
   'reasons',coalesce(p.rules->'reasons','{}'),
   'reasonLabels',coalesce(p.rules->'reasonLabels','{}'),
   'contractDocuments',documents,
   'contractEvidenceNeeded',coalesce(ct.incomplete,true)
     AND documents<>'[]'::jsonb
     AND (p.id IS NOT NULL OR EXISTS(SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=o.id))
     AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_contract_addenda a WHERE a.order_id=o.id)
     AND o.state NOT IN ('waitlisted','stock','preparing_payment')
     AND cardinality(public.cancellation_active_tickets_internal(o.id))>0
     AND public.can_adjust_cancellation_settlement(o.id),
   'contractVersion',coalesce((SELECT max(version) FROM eshop.cancellation_contract_addenda WHERE order_id=o.id),0),
   'startsAt',coalesce((SELECT a.starts_at FROM eshop.cancellation_contract_addenda a WHERE a.order_id=o.id
    ORDER BY a.version DESC LIMIT 1),ct.starts_at,(SELECT oc.start_time FROM public.occasions oc WHERE oc.id=o.occasion)),
   'unit',(SELECT unit FROM public.occasions WHERE id=o.occasion),
   'additionalRefundAvailable',CASE WHEN o.state='storno' AND (public.can_prepare_order_bank_refund(o.id) OR public.can_record_order_cash(o.id))
     AND EXISTS(SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=o.id)
     THEN public.cancellation_additional_refund_limit_internal(o.id) ELSE 0 END,
   'contractInputs',CASE WHEN public.can_adjust_cancellation_settlement(o.id) THEN
     coalesce((SELECT a.lines FROM eshop.cancellation_contract_addenda a WHERE a.order_id=o.id
       ORDER BY a.version DESC LIMIT 1),ct.lines,'[]') ELSE '[]' END,
   'contractTickets',coalesce((
    SELECT jsonb_agg(jsonb_build_object('id',t.id,'label',public.customer_ticket_label_internal(t.id,o.form)) ORDER BY t.id)
    FROM eshop.tickets t WHERE t.id IN (
      SELECT unnest(public.cancellation_active_tickets_internal(o.id))
      UNION SELECT unnest(c.tickets) FROM eshop.cancellation_cases c WHERE c.order_id=o.id
    )
   ),'[]'),
   'reviewDraft',(SELECT d.input FROM eshop.cancellation_review_drafts d WHERE d.order_id=o.id
    AND public.can_write_orders(o.occasion)),
   'cases',coalesce((
    SELECT jsonb_agg(jsonb_build_object('caseId',c.id,'tickets',c.tickets,'effectiveAt',c.effective_at,'live',public.cancellation_case_balance_internal(c.id),
      'revisions',(SELECT jsonb_agg(jsonb_build_object('revision',r.revision,'actor',r.author,'at',r.created_at,
         'proposal',r.calculation->'balance','status',r.calculation->'status','note',r.note,
         'currency',r.calculation->'currency','fee',r.confirmed_fee,'balance',r.confirmed_balance,
         'refundDueOn',CASE WHEN r.confirmed_balance<0 THEN r.calculation->'dueOn' END,
         'fx',CASE WHEN r.calculation#>>'{fx,rate}' IS NOT NULL THEN jsonb_build_object(
           'rate',r.calculation#>'{fx,rate}','units',r.calculation#>'{fx,units}','mode',r.calculation#>'{fx,mode}',
           'fixingOn',r.calculation#>'{fx,fixingOn}') END,
         'invoiceReview',r.calculation->'invoiceReview',
         'invoiceState',doc.state,'invoiceReason',doc.reason,
         'invoiceDocument',doc.replacement_id,
         'invoiceCanConfirm',doc.state IN ('accounting','attention') AND NOT doc.create_dispatched AND r.confirmed_balance>0,
         'invoiceCanRevise',doc.state IS DISTINCT FROM 'pending' AND NOT coalesce(doc.create_dispatched,false),
         'payment',CASE WHEN doc.state IS NULL OR doc.state='ready' THEN i.details END) ORDER BY r.revision)
       FROM eshop.cancellation_revisions r LEFT JOIN eshop.cancellation_payment_instructions i
         ON i.case_id=r.case_id AND i.revision=r.revision
       LEFT JOIN eshop.cancellation_invoice_preparations doc ON doc.case_id=r.case_id AND doc.revision=r.revision
       WHERE r.case_id=c.id))
     ORDER BY c.recorded_at,c.id)
    FROM eshop.cancellation_cases c WHERE c.order_id=o.id
   ),'[]'))
 INTO result FROM eshop.orders target
 LEFT JOIN eshop.cancellation_contracts ct ON ct.order_id=target.id
 LEFT JOIN eshop.cancellation_policies p ON p.id=ct.policy_id WHERE target.id=p_order;
 RETURN result;
END $$;
