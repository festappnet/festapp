-- Keep one verified Fakturoid payment request per confirmed cancellation revision.

-- SOURCE: cancellation_settlement/fakturoid.sql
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
 SELECT * INTO job FROM eshop.cancellation_invoice_preparations
 WHERE state='pending' AND retry_at<=clock_timestamp()
   AND (lease_until IS NULL OR lease_until<=clock_timestamp())
 ORDER BY retry_at,case_id,revision LIMIT 1 FOR UPDATE SKIP LOCKED;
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

-- Fence external effects with the same order lock as confirmation and the bank matcher.
-- The worker can only record a new dispatch once for this revision.
CREATE OR REPLACE FUNCTION public.advance_cancellation_invoice_preparation(
 p_case uuid,p_revision int,p_token uuid,p_action text,p_document bigint DEFAULT NULL)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE job eshop.cancellation_invoice_preparations; order_id bigint;
BEGIN
 PERFORM public.require_service_role();
 SELECT c.order_id INTO STRICT order_id FROM eshop.cancellation_cases c WHERE c.id=p_case;
 PERFORM public.lock_customer_order_change_internal(order_id);
 SELECT * INTO STRICT job FROM eshop.cancellation_invoice_preparations WHERE case_id=p_case AND revision=p_revision FOR UPDATE;
 IF job.state<>'pending' OR job.lease_token IS DISTINCT FROM p_token OR job.lease_until<=clock_timestamp() THEN RETURN false; END IF;
 IF (job.mode='replace_unpaid' AND public.cancellation_invoice_has_new_payment_internal(order_id))
  OR (job.mode='collect_after_accounting' AND NOT EXISTS (
   SELECT 1 FROM eshop.cancellation_revisions r WHERE r.case_id=p_case AND r.revision=p_revision
   AND (public.cancellation_case_balance_internal(p_case)->>'balance')::numeric=r.confirmed_balance
  )) THEN
  p_action:='payment_received';
 ELSIF NOT EXISTS (
   SELECT 1 FROM eshop.external_services s JOIN public.occasions oc ON oc.unit=s.unit
   JOIN eshop.orders o ON o.occasion=oc.id
   WHERE o.id=order_id AND s.id=job.service_id AND s.type='FAKTUROID'
     AND public.cancellation_fakturoid_scope_internal(s.data)=job.account_scope
 ) OR EXISTS (
   SELECT 1 FROM eshop.cancellation_payment_instructions i
   JOIN eshop.payment_info p ON p.id=i.payment_info_id
   WHERE i.case_id=p_case AND i.revision=p_revision AND
   p.bank_account IS DISTINCT FROM (public.cancellation_receiving_account_internal(order_id,trim(p.currency_code))).id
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
 PERFORM public.notification_center_order_internal(order_id,'payment_problem',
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

-- SOURCE: cancellation_settlement/contract_documents.sql
CREATE OR REPLACE FUNCTION public.cancellation_contract_documents_internal(p_order bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT coalesce(jsonb_agg(jsonb_build_object('source',d.source,'reference',d.reference,
   'policy',p.id,'version',p.version,'name',p.rules->>'name','effectiveAt',p.effective_at) ORDER BY d.priority),'[]'::jsonb)
 FROM eshop.cancellation_contracts c
 JOIN eshop.cancellation_policies p ON p.id=c.policy_id
 CROSS JOIN LATERAL (SELECT CASE WHEN left(c.evidence,1)='{' THEN c.evidence::jsonb END AS backfill) e
 CROSS JOIN LATERAL (VALUES
   ('terms',nullif(btrim(p.rules->>'terms'),''),1),
   ('backfill',CASE WHEN e.backfill->>'source'='existing_agreed_terms'
     AND nullif(btrim(e.backfill->>'evidence'),'') IS DISTINCT FROM nullif(btrim(p.rules->>'terms'),'')
     THEN nullif(btrim(e.backfill->>'evidence'),'') END,2)
 ) d(source,reference,priority)
 WHERE c.order_id=p_order AND d.reference IS NOT NULL;
$$;

CREATE OR REPLACE FUNCTION public.record_cancellation_contract_document(
 p_order bigint,p_expected_version int,p_starts_at timestamptz,p_lines jsonb,p_document text
) RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE document jsonb;
BEGIN
 IF auth.uid() IS NULL OR public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 SELECT d INTO document FROM jsonb_array_elements(public.cancellation_contract_documents_internal(p_order)) d
 WHERE d->>'source'=p_document;
 IF document IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_DOCUMENT_UNAVAILABLE'; END IF;
 RETURN public.record_cancellation_contract_addendum(p_order,p_expected_version,p_starts_at,p_lines,
  jsonb_build_object('kind','contract_document','source',document->'source',
    'policy',document->'policy','version',document->'version')::text);
END $$;
REVOKE ALL ON FUNCTION public.cancellation_contract_documents_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.record_cancellation_contract_document(bigint,int,timestamptz,jsonb,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.record_cancellation_contract_document(bigint,int,timestamptz,jsonb,text) TO authenticated;

-- SOURCE: cancellation_settlement/instructions.sql
CREATE OR REPLACE FUNCTION public.issue_cancellation_payment_internal(p_case uuid,p_revision int)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; o eshop.orders; account eshop.bank_accounts;
 v_currency text; v_payment bigint; v_symbol bigint; v_reference text; v_creditor text; v_details jsonb; v_amount numeric; v_rate numeric;
BEGIN
 SELECT * INTO STRICT c FROM eshop.cancellation_cases WHERE id=p_case;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case AND revision=p_revision;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=c.order_id;
 IF coalesce(r.confirmed_balance,0)<=0 OR r.calculation->'directionBlocked'='true'::jsonb
   OR (r.calculation->'invoiceReview'='true'::jsonb AND r.calculation->>'invoiceCheckout' IS NULL AND NOT EXISTS (
      SELECT 1 FROM eshop.cancellation_invoice_preparations doc WHERE doc.case_id=p_case AND doc.revision=p_revision
       AND doc.state='pending' AND doc.accounting_confirmed_at IS NOT NULL))
 THEN RETURN NULL; END IF;
 v_currency:=coalesce(r.calculation->>'collectionCurrency',r.calculation->>'currency');
 v_rate:=coalesce((r.calculation#>>'{fx,rate}')::numeric/(r.calculation#>>'{fx,units}')::numeric,1);
 v_amount:=round(public.cancellation_fx_internal(r.confirmed_balance,r.calculation->>'currency',v_currency,v_rate),2);
 IF v_amount<=0 THEN RETURN NULL; END IF;
 account:=public.cancellation_receiving_account_internal(o.id,v_currency);
 IF account.id IS DISTINCT FROM (r.calculation->>'collectionAccountId')::bigint THEN
  RAISE serialization_failure USING MESSAGE='CANCELLATION_PREVIEW_CHANGED';
 END IF;
 IF account.id IS NULL THEN RETURN NULL; END IF;
 v_creditor:=public.cancellation_creditor_internal(o.occasion,account.creditor_name);
 IF v_currency='EUR' AND (v_creditor IS NULL OR length(v_creditor) NOT BETWEEN 1 AND 70) THEN RETURN NULL; END IF;
 INSERT INTO eshop.payment_info(amount,currency_code,bank_account,payment_method,created_at)
 VALUES(v_amount,v_currency,account.id,'bank',now()) RETURNING id INTO v_payment;
 -- Register scope before invoking the single account-scoped reference allocator.
 INSERT INTO eshop.cancellation_payment_instructions(case_id,revision,payment_info_id,details)
 VALUES(p_case,p_revision,v_payment,'{}');
 IF public.payment_reference_scope_enabled_internal(o.form) THEN
  v_symbol:=public.reserve_order_payment_reference_internal(v_payment,o.form);
 ELSE
  v_symbol:=public.generate_payment_variable_symbol(account.id,o.form);
 END IF;
 IF v_currency='EUR' THEN v_reference:=public.generate_creditor_reference(v_symbol); END IF;
 UPDATE eshop.payment_info SET variable_symbol=v_symbol,creditor_reference=v_reference WHERE id=v_payment;
 v_details:=jsonb_build_object('amount',v_amount,'currency',v_currency,'dueOn',r.calculation->>'dueOn',
   'account',account.account_number,'creditor',v_creditor,'variableSymbol',v_symbol,'creditorReference',v_reference);
 UPDATE eshop.cancellation_payment_instructions SET details=v_details WHERE case_id=p_case AND revision=p_revision;
 RETURN v_details;
END $$;

-- SOURCE: cancellation_settlement/preview.sql
CREATE OR REPLACE FUNCTION public.preview_cancellation_internal(p_order bigint,p_input jsonb,p_case uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; policy eshop.cancellation_policies;
 contract eshop.cancellation_contracts; addendum eshop.cancellation_contract_addenda;
 settlement eshop.cancellation_cases; prior eshop.cancellation_revisions;
 active bigint[]; chosen bigint[]; v_full boolean; v_auto boolean; effective timestamptz;
 rules jsonb; lines jsonb; amounts jsonb; money jsonb; pending jsonb; surcharge jsonb;
 allocations jsonb:=coalesce(p_input->'allocations','{}'); v_result jsonb; v_note text;
 adjusted numeric; fee numeric; balance numeric; v_currency text; v_collection_currency text; account eshop.bank_accounts; reason text; v_status text; invoice_review boolean;
 manual_fx jsonb; frozen_fx jsonb; manual_rate text;
 v_effective_day date; v_due_on date; v_refund_due_override date; invoice_checkout uuid; invoice_service bigint; invoice_scope text;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 SELECT * INTO contract FROM eshop.cancellation_contracts WHERE order_id=o.id;
 SELECT * INTO addendum FROM eshop.cancellation_contract_addenda WHERE order_id=o.id ORDER BY version DESC LIMIT 1;
 SELECT * INTO policy FROM eshop.cancellation_policies WHERE id=contract.policy_id;
 IF p_case IS NOT NULL THEN
  SELECT * INTO STRICT settlement FROM eshop.cancellation_cases WHERE id=p_case AND order_id=p_order;
  SELECT * INTO STRICT prior FROM eshop.cancellation_revisions WHERE case_id=p_case ORDER BY revision DESC LIMIT 1;
 END IF;
 IF p_input ? 'manualFxRate' THEN
  IF public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
  manual_rate:=p_input->>'manualFxRate';
  IF coalesce(manual_rate,'') !~ '^[0-9]{1,7}(\.[0-9]{1,6})?$' THEN
   RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_MANUAL_RATE_INVALID'; END IF;
  IF manual_rate::numeric<=0 THEN
   RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_MANUAL_RATE_INVALID'; END IF;
  manual_fx:=jsonb_build_object('mode','manual','source','manual','units',1,
   'rate',manual_rate::numeric,'pair','EUR/CZK','rounding','half_away_from_zero_2');
 END IF;
 reason:=coalesce(settlement.reason,nullif(trim(p_input->>'reason'),''),'withdrawal');
 effective:=coalesce(settlement.effective_at,(p_input->>'effectiveAt')::timestamptz);
 IF effective IS NULL OR NOT isfinite(effective) OR effective>now()+interval '5 minutes'
  OR length(reason)>100 OR jsonb_typeof(allocations) IS DISTINCT FROM 'object'
  OR EXISTS(SELECT 1 FROM jsonb_each_text(allocations) a WHERE a.key !~ '^[1-9][0-9]{0,17}$'
            OR coalesce(a.value,'') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$' OR a.value::numeric=0)
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_PREVIEW_INPUT_INVALID'; END IF;

 active:=public.cancellation_active_tickets_internal(p_order);
 IF p_case IS NULL THEN
  IF o.state IN ('storno','expired','stock','waitlisted','preparing_payment') THEN
   RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_ORDER_UNAVAILABLE'; END IF;
  chosen:=CASE WHEN p_input ? 'tickets' THEN
   ARRAY(SELECT DISTINCT value::bigint FROM jsonb_array_elements_text(p_input->'tickets') ORDER BY 1)
   ELSE active END;
  IF NOT chosen <@ active OR array_position(chosen,NULL::bigint) IS NOT NULL
     OR (p_input ? 'tickets' AND cardinality(chosen)=0)
  THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_TICKET_SCOPE_CHANGED'; END IF;
  v_full:=chosen=active;
 ELSE
  chosen:=settlement.tickets;
  v_full:=coalesce((prior.calculation->>'full')::boolean,false);
 END IF;
 v_auto:=v_full AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_cases c
  WHERE c.order_id=o.id AND c.id IS DISTINCT FROM p_case)
  AND (p_case IS NULL OR coalesce((prior.calculation->>'automaticAllocation')::boolean,false));
 IF v_auto AND allocations<>'{}' THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_ALLOCATION_UNNEEDED'; END IF;
 IF NOT v_auto AND allocations<>'{}' AND length(btrim(coalesce(p_input->>'allocationEvidence',''))) NOT BETWEEN 1 AND 1000 THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_ALLOCATION_EVIDENCE_REQUIRED';
 END IF;
 money:=public.cancellation_movements_internal(p_order,p_case,v_auto,allocations);
 IF money->'valid' IS DISTINCT FROM 'true' THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_ALLOCATION_UNAVAILABLE'; END IF;
 IF public.payment_method_is_online_internal(money->>'paymentMethod') THEN
  RAISE invalid_parameter_value USING MESSAGE='STRIPE_USE_REFUND_ADMISSION_DECISION';
 END IF;

 SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.id,'currency',trim(r.currency),'amount',r.amount,'kind','pending')
         ORDER BY r.id),'[]'::jsonb)
 INTO pending FROM eshop.refund_requests r LEFT JOIN eshop.cancellation_refund_links link ON link.request_id=r.id
 WHERE r.order_id=p_order AND r.status IN ('pending','processing','unknown')
   AND r.payload->'additionalRefund' IS DISTINCT FROM 'true'::jsonb
   AND (link.case_id=p_case OR link.case_id IS NULL);
 amounts:=(money->'movements')||pending;
 surcharge:=coalesce(p_input->'surcharges',prior.calculation->'surcharges','[]');
 IF jsonb_typeof(surcharge) IS DISTINCT FROM 'array' OR jsonb_array_length(surcharge)>30
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(surcharge) x
   WHERE coalesce(x->>'amount','') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$'
      OR coalesce(x->>'currency','') NOT IN ('CZK','EUR')
      OR length(btrim(coalesce(x->>'evidence',''))) NOT BETWEEN 1 AND 500)
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_SURCHARGE_INVALID'; END IF;

 rules:=coalesce(policy.rules,jsonb_build_object('timezone','Europe/Prague','currency',trim(o.currency_code),
  'basis','net','dueDays',14,'reasons','{}'::jsonb,'bands','[]'::jsonb));
 -- A sale's currency governs every new settlement and payment instruction.
 -- The policy still controls rates, bands and the basis across currencies.
 v_currency:=trim(o.currency_code);
 v_collection_currency:=v_currency;
 rules:=rules||jsonb_build_object('currency',v_currency,'collectionCurrency',v_currency,
  'previousCurrency',prior.calculation->>'currency');
 IF v_currency IS NULL OR v_currency NOT IN ('CZK','EUR') THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CURRENCY_UNSUPPORTED'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(amounts) m WHERE m->>'currency' NOT IN ('CZK','EUR')) THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CURRENCY_UNSUPPORTED';
 END IF;
 IF p_case IS NULL OR (prior.confirmed_fee IS NULL AND addendum.version IS DISTINCT FROM
    (prior.calculation->>'contractVersion')::int) OR p_input->'recalculate'='true' THEN
  SELECT coalesce(jsonb_agg(j ORDER BY n),'[]'::jsonb) INTO lines
  FROM jsonb_array_elements(coalesce(addendum.lines,contract.lines,'[]')) WITH ORDINALITY l(j,n)
  WHERE (j->>'ticket')::bigint=ANY(chosen);
 ELSE
  lines:=prior.calculation->'contractLines';
 END IF;
 -- An addendum already states the complete agreed base. Existing automatic
 -- contracts can recover the amount from the original sale snapshot.
 IF addendum.version IS NULL AND (p_case IS NULL OR prior.confirmed_fee IS NULL OR p_input->'recalculate'='true')
   AND EXISTS(SELECT 1 FROM jsonb_array_elements(lines) j WHERE NOT (j ? 'onSite')) THEN
  lines:=public.cancellation_capture_onsite_internal(lines,coalesce((
   SELECT h.data FROM eshop.orders_history h WHERE h."order"=p_order AND h.state='ordered'
    AND jsonb_typeof(h.data->'tickets')='array' ORDER BY h.created_at,h.id LIMIT 1
  ),o.data),oc.features);
 END IF;
 frozen_fx:=CASE WHEN prior.confirmed_fee IS NOT NULL
   AND p_input->'recalculate' IS DISTINCT FROM 'true'::jsonb
  THEN nullif(prior.calculation->'fx','null'::jsonb) END;
 v_result:=public.calculate_cancellation_internal(rules,
  coalesce(CASE WHEN prior.confirmed_fee IS NOT NULL AND p_input->'recalculate' IS DISTINCT FROM 'true'
   THEN (prior.calculation->>'startsAt')::timestamptz END,addendum.starts_at,contract.starts_at,oc.start_time),
  effective,reason,chosen,lines,amounts,surcharge,now(),
  coalesce(manual_fx,frozen_fx));
 IF manual_fx IS NOT NULL AND v_result->'fx'='null'::jsonb THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_RATE_NOT_NEEDED'; END IF;
 v_status:=v_result->>'status';
 IF v_status='calculated' AND ((addendum.version IS NULL AND coalesce(contract.incomplete,true)
       AND v_result#>>'{band,method}'<>'zero') OR policy.rules->'simulationOnly'='true'::jsonb)
 THEN v_status:='review'; END IF;
 IF (money->>'external')::numeric<>0 THEN v_status:='review_external'; END IF;
 IF NOT v_auto AND jsonb_array_length(money->'candidates')>0 AND p_input->'allocationConfirmed' IS DISTINCT FROM 'true'::jsonb
 THEN v_status:='review_allocation'; END IF;
 v_note:=nullif(btrim(coalesce(p_input->>'note','')),'');
 IF length(v_note)>2000 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_NOTE_INVALID'; END IF;
 fee:=(v_result->>'fee')::numeric;
 balance:=(v_result->>'balance')::numeric;
 IF p_case IS NOT NULL AND prior.confirmed_fee IS NOT NULL AND p_input->'recalculate' IS DISTINCT FROM 'true'::jsonb
   AND (manual_fx IS NULL OR prior.confirmed_fee IS DISTINCT FROM (prior.calculation->>'fee')::numeric)
   AND v_status<>'waiting_rate' THEN
  fee:=round(public.cancellation_fx_internal(prior.confirmed_fee,prior.calculation->>'currency',v_currency,
   coalesce((prior.calculation#>>'{fx,rate}')::numeric/nullif((prior.calculation#>>'{fx,units}')::numeric,0),
            (v_result#>>'{fx,rate}')::numeric/nullif((v_result#>>'{fx,units}')::numeric,0),1)),2);
  balance:=fee-(v_result->>'paid')::numeric+(v_result->>'returned')::numeric;
 END IF;
 IF (p_input ? 'fee') AND (p_input ? 'balance') THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_OVERRIDE_AMBIGUOUS'; END IF;
 IF p_input ? 'fee' OR p_input ? 'balance' THEN
  IF public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
  adjusted:=coalesce(p_input->>'fee',p_input->>'balance');
  IF adjusted IS NULL OR abs(adjusted)>999999999 OR round(adjusted,2)<>adjusted THEN
   RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_OVERRIDE_INVALID';
  END IF;
  IF v_status IN ('review','calculated') AND (v_result->>'paid') IS NOT NULL
   AND policy.rules->'simulationOnly' IS DISTINCT FROM 'true'::jsonb THEN
   fee:=CASE WHEN p_input ? 'fee' THEN adjusted ELSE adjusted+(v_result->>'paid')::numeric-(v_result->>'returned')::numeric END;
   balance:=fee-(v_result->>'paid')::numeric+(v_result->>'returned')::numeric;
   IF fee<0 OR (balance<0 AND -balance>(v_result->>'paid')::numeric-(v_result->>'returned')::numeric) THEN
    RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_OVERRIDE_OUT_OF_RANGE';
   END IF;
   v_status:='calculated';
  END IF;
 END IF;
 IF v_status<>'calculated' THEN fee:=NULL; balance:=NULL; END IF;
 v_effective_day:=(effective AT TIME ZONE (rules->>'timezone'))::date;
 IF p_input ? 'refundDueOn' THEN
  IF public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
  IF p_input->'refundDueOn'<>'null'::jsonb THEN
   IF coalesce(p_input->>'refundDueOn','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
    RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_REFUND_DATE_INVALID'; END IF;
   BEGIN
    v_refund_due_override:=(p_input->>'refundDueOn')::date;
   EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_REFUND_DATE_INVALID';
   END;
   IF v_refund_due_override<v_effective_day THEN
    RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_REFUND_DATE_INVALID'; END IF;
  END IF;
 ELSIF balance<0 THEN
  v_refund_due_override:=(prior.calculation->>'refundDueOnOverride')::date;
 END IF;
 IF balance IS NULL OR balance>=0 THEN v_refund_due_override:=NULL; END IF;
 v_due_on:=coalesce(v_refund_due_override,v_effective_day+
   coalesce((CASE WHEN balance<0 THEN rules->>'refundDueDays' END)::int,(rules->>'dueDays')::int,14));

 -- Keep the confirmed settlement and the outstanding billing-document work
 -- distinct. The sale may already have an externally issued payment demand.
 invoice_review:=coalesce(o.data ?| ARRAY['fakturoid_invoice_id','invoice_id'],false)
  OR EXISTS(SELECT 1 FROM eshop.external_services WHERE unit=oc.unit AND type='FAKTUROID')
  OR EXISTS(SELECT 1 FROM eshop.replacement_invoice_preparations WHERE order_id=o.id);
 IF invoice_review AND balance>=0 THEN
  SELECT min(id), min(public.cancellation_fakturoid_scope_internal(data))
    INTO invoice_service,invoice_scope FROM eshop.external_services
    WHERE unit=oc.unit AND type='FAKTUROID' HAVING count(*)=1;
  IF invoice_scope IS NOT NULL AND p_case IS NULL AND v_auto
   AND NOT public.cancellation_invoice_has_new_payment_internal(p_order)
   AND NOT EXISTS(SELECT 1 FROM eshop.replacement_invoice_preparations WHERE order_id=o.id AND state NOT IN ('failed','cancelled'))
  THEN
   invoice_checkout:=public.cancellation_invoice_checkout_internal(p_order);
  END IF;
 END IF;
 IF balance>0 AND (NOT invoice_review OR invoice_scope IS NOT NULL) THEN
  account:=public.cancellation_receiving_account_internal(p_order,v_collection_currency);
  IF invoice_checkout IS NOT NULL AND (account.id IS NULL OR NOT public.is_valid_iban(account.account_number)
    OR v_due_on<(now() AT TIME ZONE coalesce(rules->>'timezone','Europe/Prague'))::date) THEN
   invoice_checkout:=NULL;
   account:=NULL;
  END IF;
 END IF;
 RETURN v_result||jsonb_build_object(
  'showBreakdown',coalesce(rules->'showBreakdown','false'::jsonb),
  'fxFrozen',manual_fx IS NULL AND frozen_fx IS NOT NULL,
  'dueOn',v_due_on,'effectiveDay',v_effective_day,'refundDueOnOverride',v_refund_due_override,
  'status',v_status,'enabled',policy.id IS NOT NULL,'collectionCurrency',v_collection_currency,
  'collectionAmount',CASE WHEN balance>0 THEN nullif(round(public.cancellation_fx_internal(balance,v_currency,v_collection_currency,
    coalesce((v_result#>>'{fx,rate}')::numeric/(v_result#>>'{fx,units}')::numeric,1)),2),0) END,
  'originalPrice',coalesce((prior.calculation->>'originalPrice')::numeric,o.price),
  'collectionCreditor',CASE WHEN account.id IS NOT NULL THEN public.cancellation_creditor_internal(o.occasion,account.creditor_name) END,
  'invoiceReview',invoice_review,'invoiceCheckout',invoice_checkout,
  'invoiceService',CASE WHEN invoice_scope IS NOT NULL THEN invoice_service END,
  'invoiceScope',invoice_scope,'collectionAccount',account.account_number,'collectionAccountId',account.id,'policyId',policy.id,'policyVersion',policy.version,
  'order',p_order,'orderState',o.state,'orderVersion',o.email_payment_version,'case',p_case,
  'revision',coalesce(prior.revision,0)+1,'ticketIds',chosen,'full',v_full,'reason',reason,
  'reasons',coalesce(rules->'reasons','{}'),'effectiveAt',effective,
  'startsAt',coalesce(CASE WHEN prior.confirmed_fee IS NOT NULL AND p_input->'recalculate' IS DISTINCT FROM 'true'
   THEN (prior.calculation->>'startsAt')::timestamptz END,addendum.starts_at,contract.starts_at,oc.start_time),
  'contractVersion',addendum.version,'contractLines',lines,'surcharges',surcharge,
  'automaticAllocation',v_auto,'allocationCandidates',money->'candidates','allocations',allocations,
  'movementFacts',amounts,'confirmedFee',fee,'confirmedBalance',balance,
  'paymentMethod',money->'paymentMethod',
  'availableRefund',greatest(0,-balance-(v_result->>'pending')::numeric),
  'refundRouting',CASE WHEN balance<0 THEN
   public.cancellation_refund_accounts_internal(p_order,p_case,v_currency,money->'movements') END,
  'directionBlocked',coalesce(balance>0 AND (v_result->>'pending')::numeric>0,false),
  'canAdjust',public.can_adjust_cancellation_settlement(p_order),'note',v_note);
END $$;
CREATE OR REPLACE FUNCTION public.cancellation_email_snapshot_internal(
 p_calculation jsonb,p_case uuid,p_currency text,p_payment jsonb
) RETURNS jsonb LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('caseId',p_case,'revision',p_calculation->'revision','full',p_calculation->'full',
  'ticketCount',jsonb_array_length(p_calculation->'ticketIds'),'currency',p_calculation->>'currency','balance',p_calculation->'confirmedBalance',
  'fee',p_calculation->'confirmedFee','paid',p_calculation->'paid','returned',p_calculation->'returned',
  'priceSummary',p_calculation->'prices','basis',p_calculation->'basis',
  'band',p_calculation->'band','days',p_calculation->'days','calculatedFee',p_calculation->'fee',
  'surchargeTotal',p_calculation->'surchargeTotal','calculationBasisAmount',p_calculation->'calculationBasisAmount',
  'fx',CASE WHEN p_calculation#>>'{fx,rate}' IS NOT NULL THEN jsonb_build_object(
    'rate',p_calculation#>'{fx,rate}','units',p_calculation#>'{fx,units}','mode',p_calculation#>'{fx,mode}',
    'fixingOn',p_calculation#>'{fx,fixingOn}') END,
  'fxConversions',p_calculation->'fxConversions',
  'onSiteCharges',p_calculation->'onSiteCharges',
  'refundRouting',CASE WHEN (p_calculation->>'confirmedBalance')::numeric<0 THEN
   jsonb_build_object('state',p_calculation#>>'{refundRouting,state}',
    'paymentMethod',p_calculation->>'paymentMethod',
    'bankName',p_calculation#>>'{refundRouting,bankName}',
    'destinationLabel',CASE WHEN p_calculation#>>'{refundRouting,state}' IN ('in_progress','suggested')
       THEN p_calculation#>>'{refundRouting,destinationLabel}' END,
    'destinationEnding',right(p_calculation#>>'{refundRouting,destination}',4),
    'originalEndings',coalesce((SELECT jsonb_agg(right(account,4) ORDER BY account)
     FROM jsonb_array_elements_text(coalesce(p_calculation#>'{refundRouting,originalAccounts}','[]')) account),'[]')) END,
  'showBreakdown',p_calculation->'showBreakdown','invoiceReview',
  CASE WHEN p_payment IS NOT NULL THEN false
       ELSE (p_calculation->>'invoiceReview')::boolean END,
  'invoiceReplaced',p_calculation->>'invoiceCheckout' IS NOT NULL AND p_payment IS NOT NULL,
  'dueOn',p_calculation->>'dueOn','payment',p_payment,'collectionAmount',p_calculation->'collectionAmount',
  'collectionCurrency',p_calculation->'collectionCurrency','directionBlocked',p_calculation->'directionBlocked',
  'pending',p_calculation->'pending','originalPrice',p_calculation->'originalPrice','originalCurrency',p_currency);
$$;
CREATE OR REPLACE FUNCTION public.preview_cancellation_settlement(p_order bigint,p_input jsonb,p_case uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_preview jsonb; v_payment jsonb; o eshop.orders; oc public.occasions;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM eshop.orders target WHERE target.id=p_order AND public.can_write_orders(target.occasion)) THEN
  RAISE insufficient_privilege;
 END IF;
 v_preview:=public.preview_cancellation_internal(p_order,p_input,p_case);
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 -- A draft never allocates a payment, reference or QR. The allocator runs only at confirmation.
 IF (v_preview->>'collectionAmount')::numeric>0 AND v_preview->>'collectionAccount' IS NOT NULL
    AND v_preview->'directionBlocked'='false'
    AND (v_preview->>'collectionCurrency'<>'EUR' OR length(v_preview->>'collectionCreditor') BETWEEN 1 AND 70) THEN
  v_payment:=jsonb_build_object('amount',v_preview->'collectionAmount','currency',v_preview->'collectionCurrency',
   'dueOn',v_preview->'dueOn','account',v_preview->'collectionAccount','creditor',v_preview->'collectionCreditor');
 END IF;
 RETURN (v_preview-ARRAY['contractLines','movementFacts','invoiceCheckout','invoiceService','invoiceScope'])||jsonb_build_object(
  'prepareInvoice',v_preview->>'invoiceCheckout' IS NOT NULL,
  'invoiceWaitsForAccounting',v_preview->>'invoiceScope' IS NOT NULL AND v_preview->>'invoiceCheckout' IS NULL
    AND (v_preview->>'confirmedBalance')::numeric>0,
  'emailSnapshot',public.cancellation_email_snapshot_internal(v_preview,p_case,o.currency_code,v_payment),
  'emailRecipient',public.normalize_order_email_contact(o.data->>'email'),
  'emailSender',CASE WHEN NOT public.is_demo_occasion(oc.id) THEN public.organizer_order_sender_internal(oc.unit,oc.organization)->>'address' END,
  'fingerprint',
  encode(extensions.digest(v_preview::text,'sha256'),'hex'));
END $$;
CREATE OR REPLACE FUNCTION public.get_cancellation_context(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; result jsonb; documents jsonb;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF auth.uid() IS NULL OR o.id IS NULL OR public.can_read_orders(o.occasion) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 documents:=CASE WHEN public.can_adjust_cancellation_settlement(o.id)
   THEN public.cancellation_contract_documents_internal(o.id) ELSE '[]' END;
 SELECT jsonb_build_object('configured',p.id IS NOT NULL,'canCancel',public.can_write_orders(o.occasion),
   'canAdjust',public.can_adjust_cancellation_settlement(p_order),'reasons',coalesce(p.rules->'reasons','{}'),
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

-- SOURCE: cancellation_settlement/commands.sql
CREATE OR REPLACE FUNCTION public.enqueue_cancellation_settlement_internal(p_case uuid,p_revision int,p_resend uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; o eshop.orders; oc public.occasions;
 v_payment jsonb; v_snapshot jsonb; v_recipient text; invoice_mode text; invoice_state text;
BEGIN
 SELECT * INTO STRICT c FROM eshop.cancellation_cases WHERE id=p_case;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case AND revision=p_revision;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=c.order_id;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 SELECT mode,state INTO invoice_mode,invoice_state FROM eshop.cancellation_invoice_preparations
 WHERE case_id=p_case AND revision=p_revision;
 IF invoice_state<>'ready' THEN
  RETURN jsonb_build_object('state','blocked','reason','invoice_preparation','invoiceState',invoice_state);
 END IF;
 SELECT details INTO v_payment FROM eshop.cancellation_payment_instructions WHERE case_id=p_case AND revision=p_revision;
 v_recipient:=public.normalize_order_email_contact(o.data->>'email');
 IF v_recipient IS NULL OR position('@' in v_recipient)=0 THEN RETURN '{"state":"skipped","reason":"no_recipient"}'; END IF;
 v_snapshot:=public.cancellation_email_snapshot_internal(
  CASE WHEN invoice_mode='replace_unpaid' THEN r.calculation ELSE r.calculation-'invoiceCheckout' END,
  p_case,o.currency_code,v_payment);
 RETURN public.enqueue_email('order_storno',jsonb_build_object('organization',oc.organization,'occasion',oc.id,'unit',oc.unit),
  v_recipient,jsonb_build_object('order_id',o.id,'cancellationSettlement',v_snapshot),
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
