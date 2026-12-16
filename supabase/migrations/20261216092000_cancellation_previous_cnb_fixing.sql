-- Use the preceding verified CNB fixing during the daily publication window.

-- SOURCE: cancellation_settlement/cnb_publication.sql
ALTER TABLE eshop.cancellation_cnb_fetches
  ADD COLUMN publication_pending_checked_at timestamptz;

CREATE OR REPLACE FUNCTION public.store_cancellation_cnb_pending_rate(
 p_requested date,p_fixing date,p_units integer,p_rate numeric,p_source text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE checked_at timestamptz:=clock_timestamp();
BEGIN
 PERFORM public.require_service_role();
 IF p_requested IS DISTINCT FROM (checked_at AT TIME ZONE 'Europe/Prague')::date
   OR p_requested-p_fixing NOT BETWEEN 1 AND 7 THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_FIXING_INVALID'; END IF;
 -- This rate covers yesterday, even when the fixing itself is from before a
 -- holiday. Leave today's exact cache empty so its scheduled refresh still runs.
 PERFORM public.store_cancellation_cnb_rate(p_requested-1,p_fixing,p_units,p_rate,p_source);
 IF NOT EXISTS(SELECT 1 FROM eshop.cancellation_cnb_rates r
   WHERE r.requested_on=p_requested-1 AND r.fixing_on=p_fixing
    AND r.units=p_units AND r.rate=p_rate) THEN
  RAISE data_exception USING MESSAGE='CANCELLATION_FIXING_CONFLICT'; END IF;
 INSERT INTO eshop.cancellation_cnb_fetches AS saved
  (requested_on,attempted_at,publication_pending_checked_at)
 VALUES(p_requested,checked_at,checked_at)
 ON CONFLICT(requested_on) DO UPDATE SET publication_pending_checked_at=
  greatest(saved.publication_pending_checked_at,excluded.publication_pending_checked_at);
END $$;
REVOKE ALL ON FUNCTION public.store_cancellation_cnb_pending_rate(date,date,integer,numeric,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.store_cancellation_cnb_pending_rate(date,date,integer,numeric,text) TO service_role;

-- SOURCE: cancellation_settlement/calculation.sql
CREATE OR REPLACE FUNCTION public.resolve_cancellation_fx_internal(p_day date,p_fallback_days integer,p_now timestamptz)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE rate eshop.cancellation_cnb_rates; mode text:='exact';
 local_now timestamp:=p_now AT TIME ZONE 'Europe/Prague';
 today date:=local_now::date;
 awaiting_daily_fixing boolean:=p_day=today AND extract(isodow FROM p_day)<6
   AND local_now::time<time '14:30';
BEGIN
 SELECT * INTO rate FROM eshop.cancellation_cnb_rates WHERE requested_on=p_day;
 IF rate.requested_on IS NULL THEN
  IF p_day=today AND (awaiting_daily_fixing OR EXISTS(
   SELECT 1 FROM eshop.cancellation_cnb_fetches f WHERE f.requested_on=p_day
    AND f.publication_pending_checked_at BETWEEN p_now-interval '10 minutes' AND p_now
  )) THEN
   SELECT * INTO rate FROM eshop.cancellation_cnb_rates WHERE requested_on=p_day-1;
  END IF;
  IF rate.requested_on IS NOT NULL THEN
   mode:='previous';
  ELSE
   SELECT * INTO rate FROM eshop.cancellation_cnb_rates
    WHERE fixing_on<=p_day
    ORDER BY fixing_on DESC,requested_on DESC LIMIT 1;
   mode:=CASE
    WHEN p_day>today OR awaiting_daily_fixing THEN 'unpublished'
    WHEN rate.fixing_on IS NULL OR p_fallback_days=0 OR p_day-rate.fixing_on>p_fallback_days
      THEN 'missing'
    ELSE 'fallback' END;
  END IF;
 END IF;
 RETURN jsonb_build_object('mode',mode,'requestedOn',p_day,'fixingOn',rate.fixing_on,
  'ageDays',p_day-rate.fixing_on,'source',rate.source,'units',rate.units,'rate',rate.rate,
  'pair','EUR/CZK','rounding','half_away_from_zero_2');
END $$;
CREATE OR REPLACE FUNCTION public.calculate_cancellation_internal(
 p_rules jsonb,p_starts_at timestamptz,p_effective_at timestamptz,p_reason text,
 p_tickets bigint[],p_lines jsonb,p_movements jsonb,p_surcharges jsonb,p_now timestamptz,p_frozen_fx jsonb DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 v_zone text:=p_rules->>'timezone'; v_currency text:=p_rules->>'currency';
 v_day date:=(p_effective_at AT TIME ZONE v_zone)::date;
 v_days int:=(p_starts_at AT TIME ZONE v_zone)::date-v_day;
 v_branch text:=p_rules#>>ARRAY['reasons',p_reason]; v_band jsonb;
 v_fx jsonb; v_rate numeric:=1; v_status text:='calculated'; v_fixed numeric; v_fixing_on date;
 v_gross numeric; v_net numeric; v_paid numeric; v_returned numeric; v_pending numeric;
 v_fee numeric; v_balance numeric; v_surcharge numeric; v_breakdown jsonb;
 v_conversions jsonb:='[]'; v_basis text:=p_rules->>'basis';
 v_onsite jsonb:='[]'; v_onsite_total numeric;
BEGIN
 IF v_branch='zero' THEN v_band:='{"method":"zero"}';
 ELSIF v_branch='bands' AND p_effective_at<p_starts_at THEN
  SELECT value INTO v_band FROM jsonb_array_elements(p_rules->'bands')
   WHERE v_days <@ int4range((value->>'from')::int,(value->>'to')::int,'[]');
 END IF;
 IF v_band IS NULL OR v_band->>'method'='review' THEN v_status:='review'; END IF;

 -- On-site amounts use the same fixing, enter both bases at face value,
 -- and never enter the payment ledger or a fixed/waived fee.
 IF v_band->>'method'='percent' THEN
  SELECT coalesce(jsonb_agg(jsonb_build_object('amount',amount,'currency',currency)
    ORDER BY currency),'[]'::jsonb) INTO v_onsite
  FROM (SELECT sum((j#>>'{onSite,amount}')::numeric) amount,j#>>'{onSite,currency}' currency
    FROM jsonb_array_elements(p_lines) j WHERE jsonb_typeof(j->'onSite')='object' GROUP BY 2) charges
  WHERE amount<>0;
 END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_lines||p_movements||p_surcharges||v_onsite) j
  WHERE j->>'currency' IS DISTINCT FROM v_currency)
  OR coalesce(p_rules->>'collectionCurrency',v_currency)<>v_currency
  OR coalesce(p_rules->>'previousCurrency',v_currency)<>v_currency
  OR (v_band->>'method'='fixed' AND v_band->>'currency'<>v_currency) THEN
  IF nullif(p_frozen_fx,'null'::jsonb) IS NOT NULL THEN
   v_fx:=p_frozen_fx;
  ELSIF p_rules->>'fxMode' IN ('historical','contract') THEN
   v_fixing_on:=(p_rules->>'fixingDate')::date;
   IF v_fixing_on>v_day THEN
    v_fx:=jsonb_build_object('mode','missing','requestedOn',v_fixing_on);
   ELSIF p_rules->>'fxMode'='contract' THEN
    v_fx:=jsonb_build_object('mode','contract','requestedOn',v_day,'fixingOn',v_fixing_on,
     'ageDays',v_day-v_fixing_on,'source',p_rules->>'fixingEvidence','units',1,'rate',(p_rules->>'fixedRate')::numeric,
     'pair','EUR/CZK','rounding','half_away_from_zero_2');
   ELSE
    v_fx:=public.resolve_cancellation_fx_internal(v_fixing_on,0,p_now);
    CASE v_fx->>'mode'
     WHEN 'exact' THEN v_fx:=v_fx||'{"mode":"historical"}'::jsonb;
     WHEN 'previous' THEN v_fx:=v_fx||'{"mode":"unpublished"}'::jsonb;
     ELSE NULL;
    END CASE;
   END IF;
  ELSE
   v_fx:=public.resolve_cancellation_fx_internal(v_day,coalesce((p_rules->>'fallbackDays')::int,0),p_now);
  END IF;
  v_rate:=(v_fx->>'rate')::numeric/(v_fx->>'units')::numeric;
  IF v_fx->>'mode' IN ('unpublished','missing') THEN v_status:='waiting_rate'; END IF;
 END IF;

 WITH sums AS (
  SELECT j->>'currency' currency, sum((j->>'gross')::numeric) gross,sum((j->>'net')::numeric) net
  FROM jsonb_array_elements(p_lines) j GROUP BY 1
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('currency',currency,'gross',gross,'net',net,'discount',gross-net)
  ORDER BY currency),'[]'::jsonb) INTO v_breakdown FROM sums;
 IF v_fx IS NULL OR v_fx->>'mode' IN ('exact','previous','fallback','contract','historical','manual') THEN
  IF v_fx IS NOT NULL THEN
   SELECT coalesce(jsonb_agg(jsonb_build_object('fromCurrency',j->>'currency',
     'fromAmount',(j->>v_basis)::numeric,'toCurrency',v_currency,
     'toAmount',round(public.cancellation_fx_internal((j->>v_basis)::numeric,j->>'currency',v_currency,v_rate),2))
     ORDER BY j->>'currency'),'[]'::jsonb) INTO v_conversions
   FROM jsonb_array_elements(v_breakdown) j WHERE j->>'currency'<>v_currency;
  END IF;
  SELECT coalesce(sum(public.cancellation_fx_internal((j->>'gross')::numeric,j->>'currency',v_currency,v_rate)),0),
   coalesce(sum(public.cancellation_fx_internal((j->>'net')::numeric,j->>'currency',v_currency,v_rate)),0)
   INTO v_gross,v_net FROM jsonb_array_elements(p_lines) j;
  SELECT coalesce(sum(converted),0),coalesce(jsonb_agg(charge||jsonb_build_object('convertedAmount',round(converted,2))
    ORDER BY charge->>'currency'),'[]'::jsonb)
  INTO v_onsite_total,v_onsite
  FROM (SELECT charge,public.cancellation_fx_internal((charge->>'amount')::numeric,
    charge->>'currency',v_currency,v_rate) converted FROM jsonb_array_elements(v_onsite) charge) amounts;
  IF v_band->>'method'='percent' THEN
   v_gross:=greatest(0,v_gross+v_onsite_total);
   v_net:=greatest(0,v_net+v_onsite_total);
  END IF;
  SELECT round(coalesce(sum(amount) FILTER(WHERE kind='income'),0),2),
   round(coalesce(sum(amount) FILTER(WHERE kind='refund'),0),2),
   round(coalesce(sum(amount) FILTER(WHERE kind='pending'),0),2)
   INTO v_paid,v_returned,v_pending FROM (
    SELECT coalesce(CASE WHEN j->>'valuationCurrency'=v_currency THEN (j->>'valuation')::numeric END,public.cancellation_fx_internal((j->>'amount')::numeric,j->>'currency',v_currency,v_rate)) amount,j->>'kind' kind
    FROM jsonb_array_elements(p_movements) j
   ) values_in_currency;
  SELECT coalesce(sum(public.cancellation_fx_internal((j->>'amount')::numeric,j->>'currency',v_currency,v_rate)),0)
   INTO v_surcharge FROM jsonb_array_elements(p_surcharges) j;
  CASE v_band->>'method'
   WHEN 'zero' THEN v_fee:=0;
   WHEN 'percent' THEN v_fee:=(CASE WHEN p_rules->>'basis'='gross' THEN v_gross ELSE v_net END)*(v_band->>'value')::numeric/100;
   WHEN 'fixed' THEN
    v_fixed:=public.cancellation_fx_internal((v_band->>'value')::numeric,v_band->>'currency',v_currency,v_rate);
    v_fee:=v_fixed*CASE WHEN v_band->>'per'='ticket' THEN cardinality(p_tickets) ELSE 1 END;
   ELSE NULL;
  END CASE;
  v_fee:=round(v_fee+v_surcharge,2);
  v_balance:=v_fee-v_paid+v_returned;
 END IF;
 RETURN jsonb_build_object('status',v_status,'days',v_days,'basis',p_rules->>'basis',
  'currency',v_currency,'band',v_band,'fx',v_fx,'prices',v_breakdown,'fee',v_fee,
  'surchargeTotal',v_surcharge,'fxConversions',v_conversions,'onSiteCharges',v_onsite,
  'calculationBasisAmount',CASE WHEN p_rules->>'basis'='gross' THEN v_gross ELSE v_net END,
  'paid',v_paid,'returned',v_returned,'pending',v_pending,'balance',v_balance,
  'availableRefund',greatest(0,-v_balance-v_pending),
  'directionBlocked',coalesce(v_balance>0 AND v_pending>0,false),
  'dueOn',v_day+coalesce((CASE WHEN v_balance<0 THEN p_rules->>'refundDueDays' END)::int,
   (p_rules->>'dueDays')::int,14));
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
 v_effective_day date; v_due_on date; v_refund_due_override date;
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
 IF balance>0 AND NOT invoice_review THEN
  account:=public.cancellation_receiving_account_internal(p_order,v_collection_currency);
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
  'invoiceReview',invoice_review,'collectionAccount',account.account_number,'collectionAccountId',account.id,'policyId',policy.id,'policyVersion',policy.version,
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
  'showBreakdown',p_calculation->'showBreakdown','invoiceReview',p_calculation->'invoiceReview',
  'dueOn',p_calculation->>'dueOn','payment',p_payment,'collectionAmount',p_calculation->'collectionAmount',
  'collectionCurrency',p_calculation->'collectionCurrency','directionBlocked',p_calculation->'directionBlocked',
  'pending',p_calculation->'pending','originalPrice',p_calculation->'originalPrice','originalCurrency',p_currency);
$$;
CREATE OR REPLACE FUNCTION public.get_cancellation_context(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; result jsonb;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF auth.uid() IS NULL OR o.id IS NULL OR public.can_read_orders(o.occasion) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 SELECT jsonb_build_object('configured',p.id IS NOT NULL,'canCancel',public.can_write_orders(o.occasion),
   'canAdjust',public.can_adjust_cancellation_settlement(p_order),'reasons',coalesce(p.rules->'reasons','{}'),
   'reasonLabels',coalesce(p.rules->'reasonLabels','{}'),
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
         'payment',i.details) ORDER BY r.revision)
       FROM eshop.cancellation_revisions r LEFT JOIN eshop.cancellation_payment_instructions i
         ON i.case_id=r.case_id AND i.revision=r.revision WHERE r.case_id=c.id))
     ORDER BY c.recorded_at,c.id)
    FROM eshop.cancellation_cases c WHERE c.order_id=o.id
   ),'[]'))
 INTO result FROM eshop.orders target
 LEFT JOIN eshop.cancellation_contracts ct ON ct.order_id=target.id
 LEFT JOIN eshop.cancellation_policies p ON p.id=ct.policy_id WHERE target.id=p_order;
 RETURN result;
END $$;
