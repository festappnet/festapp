CREATE OR REPLACE FUNCTION public.cancellation_movements_internal(
 p_order bigint,p_case uuid,p_full boolean,p_allocations jsonb
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; pi eshop.payment_info; m jsonb;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO pi FROM eshop.payment_info WHERE id=o.payment_info;
 WITH ledger AS (
  SELECT x.* FROM public.payment_transaction_movements_bulk_internal(ARRAY(
   SELECT o.payment_info WHERE o.payment_info IS NOT NULL
   UNION SELECT i.payment_info_id FROM eshop.cancellation_payment_instructions i WHERE i.case_id=p_case
  )) x
  UNION ALL
  SELECT t.id,NULL::bigint,t.amount,trim(t.currency),t.date AT TIME ZONE 'UTC',false,false
  FROM eshop.cancellation_external_receipts e JOIN eshop.transactions t ON t.id=e.transaction_id
  WHERE e.order_id=p_order
 ), movements AS (
  SELECT x.*, coalesce(a.assigned,0) assigned,coalesce(a.in_case,0) in_case,
   coalesce((p_allocations->>x.transaction_id::text)::numeric,0) proposed,
   refund.case_id refund_case, collection.case_id collection_case,
   collection.valuation_multiplier,collection.valuation_currency
  FROM ledger x
  LEFT JOIN LATERAL (
   SELECT sum(amount) assigned,sum(amount) FILTER(WHERE case_id=p_case) in_case
   FROM eshop.cancellation_movement_allocations WHERE transaction_id=x.transaction_id
  ) a ON true
  LEFT JOIN eshop.refund_settlements settled ON settled.transaction_id=x.transaction_id
  LEFT JOIN eshop.refund_requests extra ON extra.id=settled.request_id AND extra.payload->'additionalRefund'='true'::jsonb
  LEFT JOIN eshop.cancellation_refund_links refund ON refund.request_id=settled.request_id
  LEFT JOIN LATERAL (
   SELECT i.case_id,r.confirmed_balance/nullif((i.details->>'amount')::numeric,0) valuation_multiplier,
    r.calculation->>'currency' valuation_currency
   FROM eshop.cancellation_payment_instructions i JOIN eshop.cancellation_revisions r
     ON r.case_id=i.case_id AND r.revision=i.revision WHERE i.payment_info_id=x.payment_info
  ) collection ON true WHERE NOT x.voided AND extra.id IS NULL
 ), applied AS (
  SELECT transaction_id,currency,is_refund,abs(amount) original, assigned,proposed,valuation_multiplier,valuation_currency,
   refund_case IS NULL AND collection_case IS NULL assignable,
   CASE WHEN refund_case=p_case OR collection_case=p_case THEN abs(amount)
    WHEN p_full THEN abs(amount)-assigned+in_case
    ELSE in_case+proposed END * CASE WHEN amount<0 AND NOT is_refund THEN -1 ELSE 1 END applied
  FROM movements
 )
 SELECT jsonb_build_object(
   'movements',coalesce(jsonb_agg(jsonb_build_object('id',transaction_id,'amount',applied,'currency',currency,
     'kind',CASE WHEN is_refund THEN 'refund' ELSE 'income' END,'valuation',applied*valuation_multiplier,'valuationCurrency',valuation_currency) ORDER BY transaction_id)
      FILTER(WHERE applied<>0),'[]'::jsonb),
   'candidates',coalesce(jsonb_agg(jsonb_build_object('id',transaction_id,'available',original-assigned,'currency',currency,
     'kind',CASE WHEN is_refund THEN 'refund' ELSE 'income' END) ORDER BY transaction_id)
      FILTER(WHERE assignable AND original>assigned),'[]'::jsonb),
   'valid',coalesce(bool_and(proposed=0 OR (assignable AND proposed>=0 AND proposed<=original-assigned)),true)
     AND (SELECT count(*) FROM applied WHERE proposed>0)=(SELECT count(*) FROM jsonb_object_keys(p_allocations))
 ) INTO m FROM applied;
 RETURN m||jsonb_build_object('external',coalesce(pi.paid_externally,0),
   'paymentMethod',pi.payment_method,'paymentCurrency',pi.currency_code);
END $$;

-- Provide information about the original transfer and any existing payout.
-- A suggested destination is not an authorization to send money.
CREATE OR REPLACE FUNCTION public.cancellation_refund_accounts_internal(
 p_order bigint,p_case uuid,p_currency text,p_movements jsonb
) RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH payers AS (
  SELECT CASE WHEN t.ingest_source IN ('banksync_api','fio_api','legacy') THEN
   public.try_payment_reference_account_internal(public.bank_sync_counter_account_internal(t.counter_account,
     CASE WHEN p_currency='CZK' THEN t.bank_code END)) END account,
   trim(t.currency) currency,nullif(btrim(t.bank_name),'') bank_name
  FROM jsonb_array_elements(p_movements) m
  JOIN eshop.transactions t ON t.id=(m->>'id')::bigint
  WHERE m->>'kind'='income' AND (m->>'amount')::numeric>0 AND t.amount>0
 ), queued AS (
  SELECT public.try_payment_reference_account_internal(r.payload#>>'{instructions,recipientIban}') account,
   r.currency
  FROM eshop.refund_requests r LEFT JOIN eshop.cancellation_refund_links link ON link.request_id=r.id
  WHERE r.order_id=p_order AND r.status IN ('pending','processing','unknown')
   AND r.payload->'additionalRefund' IS DISTINCT FROM 'true'::jsonb
   AND (link.case_id=p_case OR link.case_id IS NULL)
 ), possible AS (
  SELECT coalesce(jsonb_agg(DISTINCT account ORDER BY account) FILTER(WHERE account IS NOT NULL),'[]') accounts,
   CASE WHEN count(DISTINCT account)=1 AND bool_and(account IS NOT NULL AND currency=p_currency)
    THEN min(account) END suggestion
  FROM payers
 ), pending AS (
  SELECT count(*)>0 running,
   CASE WHEN count(DISTINCT account)=1 AND bool_and(account IS NOT NULL AND currency=p_currency)
    THEN min(account) END destination
  FROM queued
 ), destination AS (
  SELECT CASE WHEN pending.running THEN pending.destination ELSE possible.suggestion END account,
   CASE WHEN pending.running THEN 'in_progress' WHEN possible.suggestion IS NOT NULL THEN 'suggested' ELSE 'review' END state,
   possible.accounts
  FROM possible CROSS JOIN pending
 )
 SELECT jsonb_build_object('originalAccounts',d.accounts,'state',d.state,'destination',d.account,
   'bankName',coalesce(
     CASE WHEN d.account LIKE 'CZ%' THEN public.get_bank_name_from_code(substring(d.account,5,4)) END,
     (SELECT max(p.bank_name) FROM payers p WHERE p.account=d.account)),
   'destinationLabel',CASE WHEN d.account ~ '^CZ[0-9]{22}$' THEN
     concat(CASE WHEN substring(d.account,9,6)::integer<>0 THEN substring(d.account,9,6)::integer::text||'-' END,
       substring(d.account,15,10)::bigint::text,'/',substring(d.account,5,4))
     ELSE d.account END)
 FROM destination d;
$$;
REVOKE ALL ON FUNCTION public.cancellation_refund_accounts_internal(bigint,uuid,text,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.preview_cancellation_internal(p_order bigint,p_input jsonb,p_case uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; policy eshop.cancellation_policies;
 contract eshop.cancellation_contracts; addendum eshop.cancellation_contract_addenda;
 settlement eshop.cancellation_cases; prior eshop.cancellation_revisions;
 active bigint[]; chosen bigint[]; v_full boolean; v_auto boolean; unpaid_reservation boolean; effective timestamptz;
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
 -- This opt-in states that receipt of the initial bank payment activates the
 -- agreement. Any payment or refund evidence leaves the ordinary rules in force.
 unpaid_reservation:=CASE WHEN p_case IS NOT NULL THEN
  prior.calculation->'unpaidReservation' IS NOT DISTINCT FROM 'true'::jsonb
 ELSE
  policy.rules->'unpaidReservationFree' IS NOT DISTINCT FROM 'true'::jsonb
  AND v_auto AND o.state IN ('created','ordered') AND o.price>0
  AND addendum.version IS NULL AND amounts='[]'::jsonb AND money->'candidates'='[]'::jsonb
  AND money->>'paymentMethod'='bank' AND (money->>'external')::numeric=0
  AND EXISTS(SELECT 1 FROM eshop.payment_info p WHERE p.id=o.payment_info
    AND p.amount>0 AND coalesce(p.paid,0)=0 AND coalesce(p.returned,0)=0
    AND NOT EXISTS(SELECT 1 FROM eshop.transactions tx WHERE tx.payment_info=p.id)
    AND NOT EXISTS(SELECT 1 FROM eshop.refund_requests rr WHERE rr.payment_info=p.id))
  AND NOT EXISTS(SELECT 1 FROM eshop.refund_requests rr WHERE rr.order_id=o.id)
 END;
 frozen_fx:=CASE WHEN prior.confirmed_fee IS NOT NULL
   AND p_input->'recalculate' IS DISTINCT FROM 'true'::jsonb
  THEN nullif(prior.calculation->'fx','null'::jsonb) END;
 v_result:=public.calculate_cancellation_internal(
  CASE WHEN unpaid_reservation THEN jsonb_set(rules,ARRAY['reasons',reason],'"zero"') ELSE rules END,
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
  'canAdjust',public.can_adjust_cancellation_settlement(p_order),'note',v_note)
  || CASE WHEN unpaid_reservation THEN '{"unpaidReservation":true}'::jsonb ELSE '{}'::jsonb END;
END $$;

-- A draft and the immutable queued revision share the same customer-visible projection.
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
REVOKE ALL ON FUNCTION public.cancellation_email_snapshot_internal(jsonb,uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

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

REVOKE ALL ON FUNCTION public.cancellation_movements_internal(bigint,uuid,boolean,jsonb),
 public.preview_cancellation_internal(bigint,jsonb,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.preview_cancellation_settlement(bigint,jsonb,uuid),
 public.get_cancellation_context(bigint) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.preview_cancellation_settlement(bigint,jsonb,uuid),
 public.get_cancellation_context(bigint) TO authenticated;
