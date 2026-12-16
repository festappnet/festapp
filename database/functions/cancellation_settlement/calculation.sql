CREATE OR REPLACE FUNCTION public.cancellation_fx_internal(p_amount numeric,p_from text,p_to text,p_czk_per_eur numeric)
RETURNS numeric LANGUAGE sql IMMUTABLE STRICT SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN p_from=p_to THEN p_amount
  WHEN p_from='EUR' AND p_to='CZK' THEN p_amount*p_czk_per_eur
  WHEN p_from='CZK' AND p_to='EUR' THEN p_amount/p_czk_per_eur END;
$$;

CREATE OR REPLACE FUNCTION public.store_cancellation_cnb_rate(p_requested date,p_fixing date,p_units integer,p_rate numeric,p_source text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF p_requested>(clock_timestamp() AT TIME ZONE 'Europe/Prague')::date
   OR p_requested-p_fixing NOT BETWEEN 0 AND 7 THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_FIXING_INVALID'; END IF;
 INSERT INTO eshop.cancellation_cnb_rates AS saved
  (requested_on,fixing_on,units,rate,source)
 VALUES(p_requested,p_fixing,p_units,p_rate,p_source)
 ON CONFLICT(requested_on) DO UPDATE SET
  fixing_on=excluded.fixing_on,units=excluded.units,rate=excluded.rate,
  source=excluded.source,verified_at=excluded.verified_at,publication_pending=false
 WHERE saved.publication_pending;
END $$;
REVOKE ALL ON FUNCTION public.store_cancellation_cnb_rate(date,date,integer,numeric,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.store_cancellation_cnb_rate(date,date,integer,numeric,text) TO service_role;

CREATE OR REPLACE FUNCTION public.resolve_cancellation_fx_internal(p_day date,p_fallback_days integer,p_now timestamptz)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE rate eshop.cancellation_cnb_rates; mode text:='exact';
 local_now timestamp:=p_now AT TIME ZONE 'Europe/Prague';
 today date:=local_now::date;
 awaiting_daily_fixing boolean:=p_day=today AND extract(isodow FROM p_day)<6
   AND local_now::time<time '14:30';
BEGIN
 SELECT * INTO rate FROM eshop.cancellation_cnb_rates WHERE requested_on=p_day;
 IF rate.publication_pending AND p_day=today
   AND (awaiting_daily_fixing OR rate.verified_at BETWEEN p_now-interval '10 minutes' AND p_now) THEN
  mode:='previous';
 ELSIF rate.requested_on IS NULL OR rate.publication_pending THEN
  IF awaiting_daily_fixing THEN
   SELECT * INTO rate FROM eshop.cancellation_cnb_rates
    WHERE requested_on=p_day-1 AND NOT publication_pending;
  ELSE
   rate:=NULL;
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

-- The same pure calculation serves the simulator and persisted previews.
-- Positive balance is due from the buyer; negative is due back to the buyer.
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

CREATE OR REPLACE FUNCTION public.simulate_cancellation_policy(
 p_unit bigint,p_rules jsonb,p_starts_at timestamptz,p_effective_at timestamptz,
 p_reason text,p_tickets bigint[],p_lines jsonb,p_movements jsonb,p_surcharges jsonb DEFAULT '[]'
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 IF auth.uid() IS NULL OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
  RAISE insufficient_privilege;
 END IF;
 PERFORM public.validate_cancellation_rules_internal(p_rules);
 RETURN public.calculate_cancellation_internal(
  p_rules,p_starts_at,p_effective_at,p_reason,p_tickets,p_lines,p_movements,p_surcharges,now());
END $$;

REVOKE ALL ON FUNCTION public.cancellation_fx_internal(numeric,text,text,numeric),
 public.resolve_cancellation_fx_internal(date,integer,timestamptz),
 public.calculate_cancellation_internal(jsonb,timestamptz,timestamptz,text,bigint[],jsonb,jsonb,jsonb,timestamptz,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.simulate_cancellation_policy(bigint,jsonb,timestamptz,timestamptz,text,bigint[],jsonb,jsonb,jsonb)
 FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.simulate_cancellation_policy(bigint,jsonb,timestamptz,timestamptz,text,bigint[],jsonb,jsonb,jsonb)
 TO authenticated;

CREATE OR REPLACE FUNCTION public.claim_cancellation_cnb_date(p_day date)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_now timestamptz:=clock_timestamp();
BEGIN
 PERFORM public.require_service_role();
 IF p_day NOT BETWEEN date '1999-01-01' AND (v_now AT TIME ZONE 'Europe/Prague')::date THEN
  RAISE invalid_parameter_value;
 END IF;
 IF EXISTS(SELECT 1 FROM eshop.cancellation_cnb_rates WHERE requested_on=p_day AND NOT publication_pending) THEN RETURN 'cached'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('cancellation_cnb_fetch',0));
 IF EXISTS(SELECT 1 FROM eshop.cancellation_cnb_rates WHERE requested_on=p_day AND NOT publication_pending) THEN RETURN 'cached'; END IF;
 IF (SELECT count(*) FROM eshop.cancellation_cnb_fetches WHERE attempted_at>=v_now-interval '1 minute')>=12 THEN
  RETURN 'busy';
 END IF;
 INSERT INTO eshop.cancellation_cnb_fetches(requested_on,attempted_at)
 VALUES(p_day,v_now) ON CONFLICT(requested_on) DO UPDATE SET attempted_at=excluded.attempted_at
 WHERE eshop.cancellation_cnb_fetches.attempted_at<v_now-interval '2 minutes';
 IF NOT FOUND THEN RETURN 'busy'; END IF;
 RETURN 'fetch';
END $$;
REVOKE ALL ON FUNCTION public.claim_cancellation_cnb_date(date) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.claim_cancellation_cnb_date(date) TO service_role;

-- Configured by the canonical runtime setup during an authorized deployment.
-- The job remains idle until a unit has published usable cancellation terms.
CREATE OR REPLACE FUNCTION public.configure_cancellation_cnb_refresh(p_project_url text)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF to_regnamespace('cron') IS NULL OR to_regnamespace('net') IS NULL THEN RETURN; END IF;
 IF p_project_url IS NULL OR p_project_url !~ '^https?://[[:alnum:].:_/-]+$' THEN
  RAISE invalid_parameter_value;
 END IF;
 PERFORM cron.schedule('festapp_cancellation_cnb_daily','40 12,13,14 * * *',format($job$
  SELECT net.http_post(
   url:=%L||'/functions/v1/report-exchange-rates?date='||
     to_char(now() AT TIME ZONE 'Europe/Prague','YYYY-MM-DD'),
   headers:=jsonb_build_object('X-Cancellation-Refresh',public.generate_request_secret(120)),
   body:='{}',timeout_milliseconds:=20000)
  WHERE (now() AT TIME ZONE 'Europe/Prague')::time>=time '14:35'
    AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_cnb_rates
                   WHERE requested_on=(now() AT TIME ZONE 'Europe/Prague')::date)
    AND EXISTS(SELECT 1 FROM eshop.cancellation_policies p WHERE p.effective_at<=now() AND p.rules->>'scope'<>'disabled');
 $job$,rtrim(p_project_url,'/')));
END $$;
REVOKE ALL ON FUNCTION public.configure_cancellation_cnb_refresh(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.configure_cancellation_cnb_refresh(text) TO service_role;
