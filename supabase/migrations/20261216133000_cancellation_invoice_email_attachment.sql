-- Bind the issued Fakturoid PDF to its confirmed cancellation notice.

-- SOURCE: cancellation_settlement/commands.sql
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
