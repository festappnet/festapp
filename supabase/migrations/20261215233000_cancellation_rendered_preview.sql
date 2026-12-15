-- Preview a cancellation email from the same calculation and delivery template as confirmation.

-- SOURCE: cancellation_settlement/contracts.sql
CREATE OR REPLACE FUNCTION public.cancellation_capture_onsite_internal(p_lines jsonb,p_order_data jsonb,p_features jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH sold AS (
  SELECT ticket->>'id' ticket_id,product->>'order_product_ticket_id' line_id,
   product#>>'{data,meta_surcharge,amount}' amount,
   coalesce(nullif(product#>>'{data,meta_surcharge,currency}',''),'EUR') currency
  FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_order_data->'tickets')='array'
    THEN p_order_data->'tickets' ELSE '[]' END) AS t(ticket)
  CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(ticket->'products')='array'
    THEN ticket->'products' ELSE '[]' END) AS p(product)
  WHERE p_features @> '[{"code":"deposit","is_enabled":true,"deposit_mode":"virtual"}]'::jsonb
 )
 SELECT coalesce(jsonb_agg(CASE WHEN line ? 'onSite' THEN line ELSE line || jsonb_build_object(
   'onSite',(SELECT jsonb_build_object('amount',s.amount::numeric,'currency',s.currency)
    FROM sold s WHERE s.line_id=line->>'line' AND s.ticket_id=line->>'ticket'
      AND s.amount ~ '^-?[0-9]{1,9}(\.[0-9]{1,2})?$'
      AND s.currency IN ('CZK','EUR'))) END ORDER BY n),'[]'::jsonb)
 FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS l(line,n);
$$;
REVOKE ALL ON FUNCTION public.cancellation_capture_onsite_internal(jsonb,jsonb,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: cancellation_settlement/policy.sql
CREATE OR REPLACE FUNCTION public.capture_cancellation_contract_internal(p_order bigint,p_at timestamptz)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; policy eshop.cancellation_policies; lines jsonb; incomplete boolean;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 policy:=public.cancellation_assignment_at_internal(oc.unit,oc.id,o.form,p_at,NULL);
 IF policy.id IS NULL OR policy.rules->>'scope'='disabled' THEN RETURN; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('ticket',x.ticket,'line',x.id,'currency',o.currency_code,
   'gross',coalesce(x.base_price,x.net_price),'net',x.net_price,
   'discounts',CASE WHEN x.discount_amount>0 THEN jsonb_build_array(jsonb_build_object(
      'type','code','source',d.code_id,'amount',x.discount_amount)) ELSE '[]'::jsonb END)
   ORDER BY x.id),'[]'::jsonb),
   coalesce(bool_or(x.base_price IS NULL OR x.net_price IS NULL OR x.base_price<0 OR x.net_price<0),false)
 INTO lines,incomplete
 FROM eshop.order_product_ticket x LEFT JOIN eshop.order_discounts d ON d.order_id=x."order"
 WHERE x."order"=p_order AND x.product IS NOT NULL;
 INSERT INTO eshop.cancellation_contracts(order_id,policy_id,starts_at,lines,evidence,incomplete)
 VALUES (p_order,policy.id,oc.start_time,
  public.cancellation_capture_onsite_internal(lines,o.data,oc.features),'checkout',
  incomplete OR policy.rules->>'startSource'='first_service' OR o.currency_code NOT IN ('CZK','EUR'))
 ON CONFLICT(order_id) DO NOTHING;
END $$;

-- SOURCE: cancellation_settlement/backfill.sql
CREATE OR REPLACE FUNCTION public.cancellation_backfill_plan_internal(
  p_unit bigint, p_profile uuid, p_version int, p_from date, p_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
  chosen eshop.cancellation_policies;
  from_instant timestamptz;
  candidates jsonb;
  skipped_count bigint;
BEGIN
  IF auth.uid() IS NULL OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
    RAISE insufficient_privilege;
  END IF;

  SELECT * INTO chosen
  FROM eshop.cancellation_policies
  WHERE unit_id=p_unit AND profile_id=p_profile AND effective_at<=p_at
  ORDER BY version DESC LIMIT 1;
  IF chosen.id IS NULL OR chosen.version IS DISTINCT FROM p_version
    OR chosen.rules->>'scope' IN ('disabled','inherit') THEN
    RAISE serialization_failure USING MESSAGE='CANCELLATION_POLICY_CHANGED';
  END IF;
  IF p_from IS NULL OR NOT isfinite(p_from)
    OR p_from>(p_at AT TIME ZONE (chosen.rules->>'timezone'))::date THEN
    RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_BACKFILL_DATE_INVALID';
  END IF;
  from_instant:=p_from::timestamp AT TIME ZONE (chosen.rules->>'timezone');

  WITH scoped_occasions AS MATERIALIZED (
    SELECT oc.id,oc.start_time,oc.features,chosen.rules->>'scope' IN ('unit','occasion')
      AND (public.cancellation_assignment_at_internal(p_unit,oc.id,NULL,p_at,NULL)).id=chosen.id
      AS includes_orders_without_form
    FROM public.occasions oc
    WHERE oc.unit=p_unit AND public.can_write_orders(oc.id)
      AND NOT public.is_demo_occasion(oc.id)
  ), scoped_forms AS MATERIALIZED (
    SELECT f.id,f.occasion FROM public.forms f JOIN scoped_occasions oc ON oc.id=f.occasion
    WHERE (public.resolve_cancellation_policy_internal(p_unit,f.id,p_at)).id=chosen.id
  ), scoped_orders AS MATERIALIZED (
    SELECT o.id,o.state,o.email_payment_version,o.price,o.currency_code,o.data,oc.features,oc.start_time,
      o.state IN ('ordered','paid','sent')
        AND NOT EXISTS (SELECT 1 FROM eshop.cancellation_contracts c WHERE c.order_id=o.id)
        AND NOT EXISTS (SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=o.id)
        AND NOT EXISTS (SELECT 1 FROM eshop.cancellation_review_drafts d WHERE d.order_id=o.id)
        AND isfinite(oc.start_time)
        AND cardinality(public.cancellation_active_tickets_internal(o.id))>0
        AND NOT EXISTS (
          SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.tickets t ON t.id=x.ticket
          WHERE x."order"=o.id AND t.state='storno'
        ) AS eligible
    FROM eshop.orders o JOIN scoped_occasions oc ON oc.id=o.occasion
    LEFT JOIN scoped_forms f ON f.id=o.form AND f.occasion=o.occasion
    WHERE o.created_at>=from_instant AND o.created_at<=p_at
      AND (f.id IS NOT NULL OR (o.form IS NULL AND oc.includes_orders_without_form))
  ), priced AS (
    SELECT o.*,
      chosen.rules->>'startSource'='first_service' OR o.start_time IS NULL
        OR o.currency_code IS NULL OR o.currency_code NOT IN ('CZK','EUR')
        OR line_stats.count=0 OR line_stats.incomplete
        OR line_stats.net IS DISTINCT FROM o.price AS needs_review,
      public.cancellation_capture_onsite_internal(line_stats.lines,o.data,o.features) AS lines
    FROM scoped_orders o
    CROSS JOIN LATERAL (
      SELECT count(*) AS count,
        coalesce(bool_or(x.base_price IS NULL OR x.net_price IS NULL OR x.ticket IS NULL
          OR x.base_price<0 OR x.net_price<0 OR x.base_price-x.net_price<>x.discount_amount
          OR (x.discount_amount>0 AND d.code_id IS NULL)),false) AS incomplete,
        sum(x.net_price) AS net,
        jsonb_agg(jsonb_build_object('line',x.id,'ticket',x.ticket,'currency',o.currency_code,
          'gross',coalesce(x.base_price,x.net_price),'net',x.net_price,
          'discounts',CASE WHEN x.discount_amount>0 THEN jsonb_build_array(jsonb_build_object(
            'type','code','source',d.code_id,'amount',x.discount_amount)) ELSE '[]'::jsonb END)
          ORDER BY x.id) AS lines
      FROM eshop.order_product_ticket x LEFT JOIN eshop.order_discounts d ON d.order_id=x."order"
      WHERE x."order"=o.id AND x.product IS NOT NULL
    ) line_stats
    WHERE o.eligible
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'state',state,
    'orderVersion',email_payment_version,'price',price,'currency',currency_code,
    'start',start_time,'needsReview',needs_review,'lines',lines) ORDER BY id),'[]'::jsonb),
    (SELECT count(*) FROM scoped_orders WHERE eligible IS NOT TRUE)
  INTO candidates,skipped_count
  FROM priced;

  RETURN jsonb_build_object('policy',chosen.id,'orders',candidates,'skipped',skipped_count,
    'confirmation',encode(extensions.digest(jsonb_build_array(auth.uid(),p_unit,p_profile,
      p_version,p_from,candidates,skipped_count)::text,'sha256'),'hex'));
END $$;

-- SOURCE: cancellation_settlement/calculation.sql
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
    IF v_fx->>'mode'='exact' THEN v_fx:=v_fx||'{"mode":"historical"}'::jsonb; END IF;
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
 IF v_fx IS NULL OR v_fx->>'mode' IN ('exact','fallback','contract','historical','manual') THEN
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

-- SOURCE: cancellation_settlement/instructions.sql
CREATE OR REPLACE FUNCTION public.cancellation_creditor_internal(p_occasion bigint,p_name text)
RETURNS text LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT coalesce(nullif(btrim(p_name),''),(
  SELECT left(trim(regexp_replace(org.title,'[[:space:][:cntrl:]]+',' ','g')),70)
  FROM public.occasions oc JOIN public.organizations org ON org.id=oc.organization WHERE oc.id=p_occasion));
$$;
CREATE OR REPLACE FUNCTION public.issue_cancellation_payment_internal(p_case uuid,p_revision int)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; o eshop.orders; account eshop.bank_accounts;
 v_currency text; v_payment bigint; v_symbol bigint; v_reference text; v_creditor text; v_details jsonb; v_amount numeric; v_rate numeric;
BEGIN
 SELECT * INTO STRICT c FROM eshop.cancellation_cases WHERE id=p_case;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case AND revision=p_revision;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=c.order_id;
 IF coalesce(r.confirmed_balance,0)<=0 OR r.calculation->'directionBlocked'='true'::jsonb
   OR r.calculation->'invoiceReview'='true'::jsonb THEN RETURN NULL; END IF;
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
REVOKE ALL ON FUNCTION public.cancellation_creditor_internal(bigint,text) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: cancellation_settlement/finance.sql
CREATE OR REPLACE FUNCTION public.cancellation_case_balance_internal(p_case uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; facts jsonb; target text;
 rate numeric; v_paid numeric; v_returned numeric; reserved numeric; balance numeric; v_unmatched boolean;
 v_source_available numeric; v_source_reserved numeric; v_source_payment bigint;
BEGIN
 SELECT * INTO STRICT c FROM eshop.cancellation_cases WHERE id=p_case;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case ORDER BY revision DESC LIMIT 1;
 target:=r.calculation->>'currency';
 rate:=coalesce((r.calculation#>>'{fx,rate}')::numeric/(r.calculation#>>'{fx,units}')::numeric,1);
 facts:=public.cancellation_movements_internal(c.order_id,c.id,
  coalesce((r.calculation->>'automaticAllocation')::boolean,false),'{}');
 WITH m AS (
  SELECT j->>'kind' kind,coalesce(CASE WHEN j->>'valuationCurrency'=target THEN (j->>'valuation')::numeric END,public.cancellation_fx_internal((j->>'amount')::numeric,j->>'currency',target,rate)) amount
  FROM jsonb_array_elements(facts->'movements') j
 )
 SELECT round(coalesce(sum(amount) FILTER(WHERE kind='income'),0),2),
  round(coalesce(sum(amount) FILTER(WHERE kind='refund'),0),2)
 INTO v_paid,v_returned FROM m;
 SELECT round(coalesce(sum(public.cancellation_fx_internal(rr.amount,trim(rr.currency),target,rate)),0),2)
 INTO reserved FROM eshop.refund_requests rr LEFT JOIN eshop.cancellation_refund_links l ON l.request_id=rr.id
 WHERE rr.order_id=c.order_id AND (l.case_id=c.id OR l.case_id IS NULL)
 AND rr.status IN ('pending','processing','unknown')
 AND rr.payload->'additionalRefund' IS DISTINCT FROM 'true'::jsonb;
 SELECT payment_info INTO v_source_payment FROM eshop.orders WHERE id=c.order_id;
 SELECT coalesce(sum(CASE WHEN j->>'kind'='refund' THEN -(j->>'amount')::numeric ELSE (j->>'amount')::numeric END),0)
 INTO v_source_available FROM jsonb_array_elements(facts->'movements') j
 JOIN eshop.transactions t ON t.id=(j->>'id')::bigint AND t.payment_info=v_source_payment;
 SELECT coalesce(sum(rr.amount),0) INTO v_source_reserved
 FROM eshop.refund_requests rr LEFT JOIN eshop.cancellation_refund_links link ON link.request_id=rr.id
 WHERE rr.payment_info=v_source_payment AND (link.case_id=c.id OR link.case_id IS NULL)
 AND rr.status IN ('pending','processing','unknown')
 AND rr.payload->'additionalRefund' IS DISTINCT FROM 'true'::jsonb;
 balance:=r.confirmed_fee-v_paid+v_returned;
 v_unmatched:=coalesce(r.calculation->'observedAllocationCandidates',r.calculation->'allocationCandidates')
  IS DISTINCT FROM facts->'candidates';
 RETURN jsonb_build_object('fee',r.confirmed_fee,'balance',balance,'pending',reserved,'paid',v_paid,'returned',v_returned,
  'availableRefund',greatest(0,-balance-reserved),'currency',target,
  'sourceRefundAmount', greatest(0,least(v_source_available-v_source_reserved,trunc(public.cancellation_fx_internal(
   least(greatest(-r.confirmed_balance,0),greatest(0,-balance-reserved)),target,facts->>'paymentCurrency',rate),2))),
  'canRefund',public.can_prepare_order_bank_refund(c.order_id) OR public.can_record_order_cash(c.order_id),
  'needsReview',v_unmatched OR (balance IS DISTINCT FROM r.confirmed_balance AND balance<>0),
  'directionBlocked',coalesce(balance>0 AND reserved>0,false));
END $$;
CREATE OR REPLACE FUNCTION public.cancellation_additional_refund_limit_internal(p_order bigint)
RETURNS numeric LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN o.state='storno' AND NOT public.payment_method_is_online_internal(pi.payment_method)
  THEN greatest(0,coalesce((public.payment_method_context_internal(o.id)->>'available')::numeric,0)
   -coalesce((SELECT sum((public.cancellation_case_balance_internal(c.id)->>'sourceRefundAmount')::numeric)
      FROM eshop.cancellation_cases c WHERE c.order_id=o.id),0))
  ELSE 0 END
 FROM eshop.orders o LEFT JOIN eshop.payment_info pi ON pi.id=o.payment_info
 WHERE o.id=p_order;
$$;
CREATE OR REPLACE FUNCTION public.check_cancellation_refund_internal(p_order bigint,p_amount numeric,p_input jsonb)
RETURNS eshop.cancellation_revisions LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; v_balance jsonb; v_max numeric;
BEGIN
 IF p_input->'additionalRefund'='true'::jsonb THEN
  IF p_input ? 'cancellationCase' OR p_input ? 'cancellationRevision'
   OR p_input->>'method' IS NULL OR p_input->>'method' NOT IN ('cash','bank')
   OR p_amount>coalesce(public.cancellation_additional_refund_limit_internal(p_order),0)
  THEN RAISE EXCEPTION 'CANCELLATION_REFUND_LIMIT' USING ERRCODE='PT409'; END IF;
  RETURN NULL;
 END IF;
 IF NOT (p_input ? 'cancellationCase') THEN
  IF EXISTS(SELECT 1 FROM eshop.cancellation_cases WHERE order_id=p_order) THEN
   RAISE EXCEPTION 'CANCELLATION_REFUND_CASE_REQUIRED' USING ERRCODE='PT409';
  END IF;
  RETURN NULL;
 END IF;
 SELECT * INTO STRICT c FROM eshop.cancellation_cases
  WHERE id=(p_input->>'cancellationCase')::uuid AND order_id=p_order;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=c.id ORDER BY revision DESC LIMIT 1;
 IF r.revision IS DISTINCT FROM (p_input->>'cancellationRevision')::int THEN
  RAISE serialization_failure USING MESSAGE='CANCELLATION_PREVIEW_CHANGED';
 END IF;
 v_balance:=public.cancellation_case_balance_internal(c.id);
 -- A change to the obligation requires a reviewed revision. A reservation or
 -- confirmation of an already authorized refund merely reduces what can go out.
 v_max:=(v_balance->>'sourceRefundAmount')::numeric;
 IF r.confirmed_balance IS NULL OR v_max<=0 OR v_balance->'directionBlocked'='true'::jsonb
  OR p_amount>v_max
 THEN RAISE EXCEPTION 'CANCELLATION_REFUND_LIMIT' USING ERRCODE='PT409'; END IF;
 RETURN r;
END $$;
REVOKE ALL ON FUNCTION public.cancellation_additional_refund_limit_internal(bigint)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: cancellation_settlement/preview.sql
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
CREATE OR REPLACE FUNCTION public.preview_cancellation_internal(p_order bigint,p_input jsonb,p_case uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; policy eshop.cancellation_policies;
 contract eshop.cancellation_contracts; addendum eshop.cancellation_contract_addenda;
 settlement eshop.cancellation_cases; prior eshop.cancellation_revisions;
 active bigint[]; chosen bigint[]; v_full boolean; v_auto boolean; effective timestamptz;
 rules jsonb; lines jsonb; amounts jsonb; money jsonb; pending jsonb; surcharge jsonb;
 allocations jsonb:=coalesce(p_input->'allocations','{}'); v_result jsonb; v_note text;
 adjusted numeric; fee numeric; balance numeric; v_currency text; v_collection_currency text; account eshop.bank_accounts; reason text; v_status text; invoice_review boolean;
 manual_fx jsonb; manual_rate text;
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
 v_result:=public.calculate_cancellation_internal(rules,
  coalesce(CASE WHEN prior.confirmed_fee IS NOT NULL AND p_input->'recalculate' IS DISTINCT FROM 'true'
   THEN (prior.calculation->>'startsAt')::timestamptz END,addendum.starts_at,contract.starts_at,oc.start_time),
  effective,reason,chosen,lines,amounts,surcharge,now(),
  coalesce(manual_fx,CASE WHEN prior.confirmed_fee IS NOT NULL AND p_input->'recalculate' IS DISTINCT FROM 'true'
   THEN prior.calculation->'fx' END));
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
    'rate',p_calculation#>'{fx,rate}','units',p_calculation#>'{fx,units}','mode',p_calculation#>'{fx,mode}') END,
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
    AND v_preview->'directionBlocked'='false' AND v_preview->'invoiceReview'='false'
    AND (v_preview->>'collectionCurrency'<>'EUR' OR length(v_preview->>'collectionCreditor') BETWEEN 1 AND 70) THEN
  v_payment:=jsonb_build_object('amount',v_preview->'collectionAmount','currency',v_preview->'collectionCurrency',
   'dueOn',v_preview->'dueOn','account',v_preview->'collectionAccount','creditor',v_preview->'collectionCreditor');
 END IF;
 RETURN (v_preview-ARRAY['contractLines','movementFacts'])||jsonb_build_object(
  'emailSnapshot',public.cancellation_email_snapshot_internal(v_preview,p_case,o.currency_code,v_payment),
  'emailRecipient',public.normalize_order_email_contact(o.data->>'email'),
  'emailSender',CASE WHEN NOT public.is_demo_occasion(oc.id) THEN public.organizer_order_sender_internal(oc.unit,oc.organization)->>'address' END,
  'fingerprint',
  encode(extensions.digest(v_preview::text,'sha256'),'hex'));
END $$;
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
           'rate',r.calculation#>'{fx,rate}','units',r.calculation#>'{fx,units}','mode',r.calculation#>'{fx,mode}') END,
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
REVOKE ALL ON FUNCTION public.cancellation_refund_accounts_internal(bigint,uuid,text,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.cancellation_email_snapshot_internal(jsonb,uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: cancellation_settlement/commands.sql
CREATE OR REPLACE FUNCTION public.enqueue_cancellation_settlement_internal(p_case uuid,p_revision int,p_resend uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; o eshop.orders; oc public.occasions;
 v_payment jsonb; v_snapshot jsonb; v_recipient text;
BEGIN
 SELECT * INTO STRICT c FROM eshop.cancellation_cases WHERE id=p_case;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case AND revision=p_revision;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=c.order_id;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 SELECT details INTO v_payment FROM eshop.cancellation_payment_instructions WHERE case_id=p_case AND revision=p_revision;
 v_recipient:=public.normalize_order_email_contact(o.data->>'email');
 IF v_recipient IS NULL OR position('@' in v_recipient)=0 THEN RETURN '{"state":"skipped","reason":"no_recipient"}'; END IF;
 v_snapshot:=public.cancellation_email_snapshot_internal(r.calculation,p_case,o.currency_code,v_payment);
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

-- SOURCE: payment_providers/operation_contexts.sql
CREATE OR REPLACE FUNCTION public.payment_method_contexts_internal(p_orders bigint[])
RETURNS TABLE(order_id bigint,context jsonb)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE selected_orders bigint[]; payments bigint[]; financials jsonb; permissions jsonb; refunds jsonb;
 providers eshop.payment_providers[]; online_methods text[]; fences bigint[]; entry record;
 o eshop.orders; pi eshop.payment_info; r eshop.payment_providers; fin jsonb; permission jsonb;
 refund_data jsonb; policy_data jsonb; policy jsonb; caps jsonb; methods jsonb; requests jsonb; pending numeric; is_online boolean;
BEGIN
 SELECT array_agg(ord.id),array_agg(DISTINCT pay.id) INTO selected_orders,payments
 FROM eshop.orders ord JOIN eshop.payment_info pay ON pay.id=ord.payment_info WHERE ord.id=ANY(p_orders);
 IF selected_orders IS NULL THEN RETURN; END IF;
 SELECT jsonb_object_agg(s.id,public.resolve_payment_method_policy_internal(s.organization,s.id)) INTO policy_data
 FROM (SELECT DISTINCT u.id,u.organization FROM public.units u JOIN public.occasions oc ON oc.unit=u.id JOIN eshop.orders ord ON ord.occasion=oc.id WHERE ord.id=ANY(selected_orders)) s;

 SELECT jsonb_object_agg(f.payment_id,to_jsonb(f)) INTO financials
 FROM public.payment_financial_totals_bulk_internal(payments) f;
 SELECT jsonb_object_agg(p.order_id,to_jsonb(p)) INTO permissions
 FROM public.payment_operation_permissions_internal(selected_orders) p;
 SELECT array_agg(p ORDER BY p.provider_key),array_agg(p.provider_key) FILTER(WHERE p.hosted_checkout)
 INTO providers,online_methods FROM eshop.payment_providers p;
 SELECT coalesce(array_agg(f.order_id),'{}') INTO fences FROM eshop.order_deletion_fences f WHERE f.order_id=ANY(selected_orders);

 -- Load requests and their settlement facts once, including reservations that
 -- have not changed the actual ledger. Instructions remain permission-filtered.
 SELECT jsonb_object_agg(summary.payment_info,summary.data) INTO refunds FROM (
  SELECT rr.payment_info,jsonb_build_object(
   'pending',coalesce(sum(rr.amount) FILTER(WHERE rr.status IN ('pending','processing','unknown')),0),
   'review',coalesce(bool_or(rr.result->'deviation'='true'::jsonb),false),
   'requests',jsonb_agg(to_jsonb(rr)||jsonb_build_object('verification',p.verification,'cancellationCase',link.case_id,
    'hasSettlement',EXISTS(SELECT 1 FROM eshop.refund_settlements s WHERE s.request_id=rr.id AND s.voided_at IS NULL),
    'transactionId',(SELECT s.transaction_id FROM eshop.refund_settlements s WHERE s.request_id=rr.id LIMIT 1)) ORDER BY rr.created_at)
  ) data
  FROM eshop.refund_requests rr JOIN eshop.payment_providers p ON p.provider_key=rr.method
  LEFT JOIN eshop.cancellation_refund_links link ON link.request_id=rr.id
  WHERE rr.payment_info=ANY(payments) GROUP BY rr.payment_info
 ) summary;

 FOR entry IN SELECT ord AS order_row,pay AS payment_row FROM eshop.orders ord
  JOIN eshop.payment_info pay ON pay.id=ord.payment_info WHERE ord.id=ANY(selected_orders)
 LOOP
  o:=entry.order_row; pi:=entry.payment_row;
  fin:=financials->pi.id::text;
  SELECT policy_data->oc.unit::text INTO policy FROM public.occasions oc WHERE oc.id=o.occasion;
  permission:=coalesce(permissions->o.id::text,
   '{"can_record_cash":false,"can_refund_bank":false,"can_refund_provider":false}'::jsonb);
  refund_data:=refunds->pi.id::text; pending:=coalesce((refund_data->>'pending')::numeric,0);
  methods:='[]'; is_online:=coalesce(pi.payment_method=ANY(online_methods),false);
  FOREACH r IN ARRAY providers LOOP
   IF NOT ((NOT is_online AND NOT r.hosted_checkout) OR r.provider_key=pi.payment_method) THEN CONTINUE; END IF;
   caps:=public.payment_provider_call_internal(r.provider_key,'operation_capabilities',
    jsonb_build_object('orderId',o.id,'permissions',permission));
   IF NOT r.refund_write_supported THEN caps:=caps||jsonb_build_object('refund',false,'reason','unsupported_operation');
   ELSIF NOT r.refund_write_enabled THEN caps:=caps||jsonb_build_object('refund',false,'reason','connector_write_disabled'); END IF;
   caps:=caps||jsonb_build_object('refundWriteSupported',r.refund_write_supported,'partialRefundSupported',r.partial_refund_supported,'refundObservationSupported',r.refund_observation_supported);
   IF NOT r.hosted_checkout AND policy#>ARRAY['methods',r.provider_key,'policyEnabled'] IS DISTINCT FROM 'true'::jsonb THEN
    caps:=caps||jsonb_build_object('refund',false,'record',false,'instructions',false,'visible',false,'reason',policy#>>ARRAY['methods',r.provider_key,'reason']);
   END IF;
   caps:=caps||jsonb_build_object('method',r.provider_key,'purpose',CASE WHEN r.verification='bank_event' THEN 'bank_refund_instruction' ELSE 'refund' END,
    'policyRevision',policy->'revision');
   IF NOT r.partial_refund_supported AND greatest((fin->>'available')::numeric-pending,0)<(fin->>'net_received')::numeric THEN caps:=caps||jsonb_build_object('refund',false,'reason','full_refund_amount_unavailable'); END IF;
   IF r.hosted_checkout AND NOT (permission->>'can_refund_provider')::boolean THEN caps:=caps||jsonb_build_object('refund',false); END IF;
   IF caps->>'id' IS DISTINCT FROM r.provider_key THEN RAISE EXCEPTION 'PAYMENT_CAPABILITY_IDENTITY_MISMATCH'; END IF;
   IF o.id=ANY(fences) THEN caps:=caps||jsonb_build_object('refund',false,'record',false,'instructions',false,'reason','order_deletion_in_progress'); END IF;
   IF refund_data->'review'='true'::jsonb THEN caps:=caps||jsonb_build_object('refund',false,'instructions',false,'reason','refund_requires_review'); END IF;
   IF o.state NOT IN ('created','ordered','paid','sent','storno','expired') OR (fin->>'invalid_identity')::boolean OR (fin->>'net_received')::numeric<0 THEN
    caps:=caps||jsonb_build_object('refund',false,'instructions',false,'reason','payment_identity_or_state_unavailable'); END IF;
   IF o.state IN ('storno','expired','waiting','preparing') THEN caps:=caps||jsonb_build_object('record',false); END IF;
   methods:=methods||jsonb_build_array(caps);
  END LOOP;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',req->'id','method',req->'method','verification',req->'verification',
   'amount',req->>'amount','currency',req->'currency','status',req->'status','createdAt',req->'created_at',
   'cancellationCase',req->'cancellationCase',
   'instructions',CASE WHEN req->>'verification'='bank_event' AND req->>'status'='pending' AND req->'hasSettlement'='false'::jsonb AND NOT is_online AND policy#>'{methods,bank,policyEnabled}'='true'::jsonb AND (permission->>'can_refund_bank')::boolean THEN req#>'{payload,instructions}' END,
   'purpose',CASE WHEN req->>'verification'='bank_event' THEN 'bank_refund_instruction' ELSE 'refund' END,
   'sourceOrderId',o.id,'sourcePaymentId',pi.id,'sourceMethod',pi.payment_method,
   'instructionAllowed',req->>'verification'='bank_event' AND req->>'status'='pending' AND req->'hasSettlement'='false'::jsonb AND NOT is_online AND policy#>'{methods,bank,policyEnabled}'='true'::jsonb AND (permission->>'can_refund_bank')::boolean,
   'canReopen',CASE WHEN req->>'verification'='bank_event' THEN req->>'status'='pending' AND req->'hasSettlement'='false'::jsonb AND NOT is_online AND policy#>'{methods,bank,policyEnabled}'='true'::jsonb AND (permission->>'can_refund_bank')::boolean ELSE (permission->>'can_refund_provider')::boolean END,
   'canCancel',req->>'verification'='bank_event' AND req->>'status'='pending' AND (permission->>'can_refund_bank')::boolean,
   'canCorrect',NOT is_online AND (permission->>'can_record_cash')::boolean AND req->>'verification'='local_commit' AND req->>'status'='succeeded' AND (req->>'hasSettlement')::boolean,
   'transactionId',req->'transactionId') ORDER BY ordinal),'[]') INTO requests
  FROM jsonb_array_elements(coalesce(refund_data->'requests','[]')) WITH ORDINALITY items(req,ordinal);
  order_id:=o.id;
  context:=jsonb_build_object('sourceOrderId',o.id,'sourcePaymentId',pi.id,'sourceMethod',pi.payment_method,'gross',fin->>'gross_received','refunded',fin->>'refunded','net',fin->>'net_received',
   'pending',pending::text,'available',greatest((fin->>'available')::numeric-pending,0)::text,'currency',trim(pi.currency_code),
   'methods',methods,'requests',requests,'invalidIdentity',(fin->>'invalid_identity')::boolean,
   'due',greatest(coalesce(o.price,0)-(fin->>'net_received')::numeric,0)::text,'deposit',pi.deposit_amount);
  RETURN NEXT;
 END LOOP;
END;
$$;

-- SOURCE: payment_providers/operations.sql
CREATE OR REPLACE FUNCTION public.preview_payment_operation(input_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; pi eshop.payment_info; c jsonb; cap jsonb; amount numeric; threshold numeric; available numeric; revision eshop.cancellation_revisions;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=(input_data->>'orderId')::bigint;
 IF NOT public.can_read_orders(o.occasion) THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT pi FROM eshop.payment_info WHERE id=o.payment_info;
 c:=public.payment_method_context_internal(o.id);
 SELECT value INTO cap FROM jsonb_array_elements(c->'methods') WHERE value->>'id'=input_data->>'method';
 IF cap->'refund' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'PAYMENT_REFUND_UNAVAILABLE'; END IF;
 IF jsonb_typeof(input_data->'amount') IS DISTINCT FROM 'string' OR input_data->>'amount' !~ '^[0-9]{1,8}(\.[0-9]{1,2})?$' THEN RAISE EXCEPTION 'PAYMENT_AMOUNT_INVALID'; END IF;
 amount:=(input_data->>'amount')::numeric;
 revision:=public.check_cancellation_refund_internal(o.id,amount,input_data);
 available:=(c->>'available')::numeric;
 IF revision.case_id IS NOT NULL THEN
  available:=least(available,(public.cancellation_case_balance_internal(revision.case_id)->>'sourceRefundAmount')::numeric);
 ELSIF input_data->'additionalRefund'='true'::jsonb THEN
  available:=least(available,public.cancellation_additional_refund_limit_internal(o.id));
 END IF;
 IF EXISTS(SELECT 1 FROM eshop.payment_providers WHERE provider_key=input_data->>'method' AND NOT partial_refund_supported) AND amount IS DISTINCT FROM (c->>'net')::numeric THEN RAISE EXCEPTION 'PAYMENT_PARTIAL_REFUND_UNSUPPORTED'; END IF;
 IF amount<=0 OR amount>available THEN RAISE EXCEPTION 'REFUND_AVAILABLE_EXCEEDED'; END IF;
 threshold:=least(coalesce(pi.deposit_amount,o.price),o.price);
 RETURN jsonb_build_object('code',200,'preview',jsonb_build_object('netAfter',((c->>'net')::numeric-amount)::text,
  'availableAfter',(available-amount)::text,'paidThreshold',threshold::text,
  'eligibleAfter',(c->>'net')::numeric-amount>=threshold,'lifecyclePreserved',o.state IN ('storno','expired') OR public.payment_method_is_online_internal(pi.payment_method),
  'currency',trim(pi.currency_code)));
END $$;
