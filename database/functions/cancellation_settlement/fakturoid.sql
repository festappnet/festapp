-- Durable preparation of a replacement proforma for one confirmed settlement.
CREATE TABLE eshop.cancellation_invoice_preparations (
 case_id uuid NOT NULL,
 revision int NOT NULL,
 mode text NOT NULL CHECK (mode IN ('replace_unpaid','collect_after_accounting')),
 checkout_command uuid,
 service_id bigint NOT NULL,
 account_scope text NOT NULL,
 accounting_confirmed_by uuid,
 accounting_confirmed_at timestamptz,
 original_id bigint,
 cancel_dispatched boolean NOT NULL DEFAULT false,
 create_dispatched boolean NOT NULL DEFAULT false,
 replacement_id bigint,
 state text NOT NULL DEFAULT 'pending' CHECK (state IN ('accounting','pending','ready','attention')),
 reason text,
 attempts int NOT NULL DEFAULT 0,
 retry_at timestamptz NOT NULL DEFAULT now(),
 lease_token uuid,
 lease_until timestamptz,
 PRIMARY KEY (case_id,revision),
 FOREIGN KEY (case_id,revision) REFERENCES eshop.cancellation_revisions(case_id,revision) ON DELETE CASCADE
);
ALTER TABLE eshop.cancellation_invoice_preparations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_invoice_preparations FROM PUBLIC,anon,authenticated,service_role;
CREATE INDEX cancellation_invoice_pending_idx ON eshop.cancellation_invoice_preparations(retry_at)
 WHERE state='pending';

-- Checkout already links Fakturoid's custom_id to this exact confirmation.
CREATE OR REPLACE FUNCTION public.cancellation_invoice_checkout_internal(p_order bigint)
RETURNS uuid LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT min(m.data->>'command_id')::uuid
 FROM public.email_messages m
 WHERE m.order_id=p_order AND m.code='TICKET_ORDER_CONFIRMATION'
   AND m.data->>'command_id' ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
 HAVING count(DISTINCT m.data->>'command_id')=1
$$;

CREATE OR REPLACE FUNCTION public.cancellation_fakturoid_scope_internal(p_data jsonb)
RETURNS text LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT encode(extensions.digest(jsonb_build_array(p_data->>'slug',p_data->>'subject_id')::text,'sha256'),'hex')
 WHERE p_data->'cancellation_collection_enabled'='true'::jsonb
   AND nullif(p_data->>'slug','') IS NOT NULL AND p_data->>'subject_id' ~ '^[1-9][0-9]*$'
$$;

CREATE OR REPLACE FUNCTION public.cancellation_invoice_has_new_payment_internal(p_order bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT NOT EXISTS (
   SELECT 1 FROM eshop.orders o JOIN eshop.payment_info p ON p.id=o.payment_info
   WHERE o.id=p_order AND p.payment_method='bank'
     AND p.variable_symbol BETWEEN 1 AND 9999999999
     AND coalesce(p.paid,0)=0 AND coalesce(p.returned,0)=0 AND coalesce(p.paid_externally,0)=0
     AND NOT EXISTS (SELECT 1 FROM eshop.transactions tx WHERE tx.payment_info=p.id)
     AND NOT EXISTS (SELECT 1 FROM eshop.refund_requests rr WHERE rr.payment_info=p.id))
$$;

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

-- Fence external effects with the same order lock as confirmation and the bank matcher.
-- The worker can only record a new dispatch once for this revision.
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

-- The operator confirms the accounting disposition of the original document
-- before Festapp creates a new request for the remaining settlement balance.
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

REVOKE ALL ON FUNCTION public.confirm_cancellation_invoice_accounting(bigint,uuid,int) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.confirm_cancellation_invoice_accounting(bigint,uuid,int) TO authenticated;

REVOKE ALL ON FUNCTION public.cancellation_invoice_checkout_internal(bigint),
 public.cancellation_fakturoid_scope_internal(jsonb),
 public.cancellation_invoice_has_new_payment_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.claim_cancellation_invoice_preparation(),
 public.advance_cancellation_invoice_preparation(uuid,int,uuid,text,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.claim_cancellation_invoice_preparation(),
 public.advance_cancellation_invoice_preparation(uuid,int,uuid,text,bigint) TO service_role;

-- The control database installs one scoped wake-up separately from migrations.
CREATE OR REPLACE FUNCTION public.request_cancellation_invoice_reconciliation(p_project_url text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF p_project_url IS NULL OR p_project_url !~ '^https://[A-Za-z0-9.-]+(:[0-9]+)?$' THEN
  RAISE EXCEPTION 'PAYMENT_RECOVERY_ORIGIN_INVALID';
 END IF;
 IF NOT EXISTS (
  SELECT 1 FROM eshop.cancellation_invoice_preparations
  WHERE state='pending' AND retry_at<=statement_timestamp()
    AND (lease_until IS NULL OR lease_until<=statement_timestamp())
 ) THEN RETURN false; END IF;
 PERFORM net.http_post(url:=p_project_url||'/functions/v1/payment-reconcile',
  body:=jsonb_build_object('scope','cancellation_invoices','requestSecret',public.generate_request_secret(120)),
  timeout_milliseconds:=90000);
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.request_cancellation_invoice_reconciliation(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.request_cancellation_invoice_reconciliation(text) TO service_role;
