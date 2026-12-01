-- Private money-owner boundary. Callers hold the canonical order/payment locks;
-- no measurement eligibility, browser consent or order-state predicate gates money.
CREATE OR REPLACE FUNCTION public.emit_payment_received_webhook_internal(
 p_order bigint,p_movement text,p_method text,p_amount numeric,p_currency text,p_paid_at timestamptz,
 p_late boolean,p_awaiting_decision boolean)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; org bigint; ev uuid:=gen_random_uuid(); total numeric; balance numeric;
 transaction_id text; recipients uuid[]; payload text; typ constant text:='net.festapp.order.payment_received.v1';
BEGIN
 IF p_amount::text IN ('NaN','Infinity','-Infinity') THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid payment webhook amount'; END IF;
 IF p_amount IS NOT NULL AND p_amount*100<>trunc(p_amount*100) THEN
  RAISE invalid_parameter_value USING MESSAGE='payment webhook amount requires whole cents'; END IF;
 IF p_amount IS NULL OR p_amount<=0 THEN RETURN; END IF;
 p_currency:=upper(trim(p_currency));
 IF nullif(p_movement,'') IS NULL
  OR p_method IS NULL OR p_method NOT IN ('card','bank_transfer','cash') OR p_currency IS NULL
  OR p_currency !~ '^[A-Z]{3}$' OR p_paid_at IS NULL OR p_late IS NULL OR p_awaiting_decision IS NULL THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid payment webhook fact'; END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 IF coalesce(o.price,0)<=0 THEN RETURN; END IF;
 SELECT organization INTO STRICT org FROM public.occasions WHERE id=o.occasion;
 PERFORM pg_advisory_xact_lock(hashtextextended('integration-webhooks:'||org,0));
 IF EXISTS(SELECT 1 FROM public.integration_webhook_events WHERE event_type=typ AND order_id=p_order AND payment_movement=p_movement) THEN RETURN; END IF;
 SELECT array_agg(s.id) INTO recipients FROM public.integration_webhook_subscriptions s
 WHERE s.organization=org AND s.occasion=o.occasion AND (s.form IS NULL OR s.form=o.form)
 AND typ=ANY(s.event_types) AND s.state='active' AND s.expires_at>clock_timestamp();
 IF cardinality(recipients)>0 AND (SELECT count(*) FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_subscriptions s ON s.id=d.subscription
  WHERE s.organization=org AND d.state IN ('pending','leased'))+coalesce(cardinality(recipients),0)>100000 THEN
  RAISE program_limit_exceeded USING MESSAGE='webhook backlog capacity exhausted'; END IF;
 IF cardinality(recipients)>0 THEN
  SELECT net_received INTO STRICT total FROM public.payment_financial_totals_internal(o.payment_info);
  balance:=greatest(o.price-total,0);
  -- Same immutable cohort/event identity as form_purchase_datalayer_internal,
  -- without coupling financial delivery to current analytics eligibility.
  SELECT CASE
   WHEN coalesce(snapshot.payload->>'purchase_timing','order')='order' THEN snapshot.event_id::text
   WHEN snapshot.payload->>'purchase_timing' IN ('paid','card_paid') AND paid.event_id IS NOT NULL
    AND snapshot.payload#>'{ecommerce,value}'=paid.payload->'value'
    AND snapshot.payload#>'{ecommerce,currency}'=paid.payload->'currency'
   THEN CASE WHEN snapshot.payload->>'purchase_timing'='card_paid' THEN snapshot.event_id::text ELSE paid.event_id::text END
   END INTO transaction_id
  FROM analytics.conversion_facts snapshot LEFT JOIN analytics.conversion_facts paid ON paid."order"=snapshot."order"
   AND paid.kind=public.form_measurement_subscription_kind_internal('web_paid_purchase')
  WHERE snapshot."order"=p_order AND snapshot.kind=public.form_measurement_subscription_kind_internal('web_purchase_snapshot')
   AND jsonb_typeof(snapshot.payload->'ecommerce')='object';
  payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||org,
   'type',typ,'subject','orders/'||o.id,'time',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
   'datacontenttype','application/json','data',jsonb_build_object(
    'orderId',o.id,'occasionId',o.occasion,'formId',o.form,'paymentId',p_movement||':order:'||o.id,
    'method',p_method,'amount',round(p_amount,2)::text,'currency',p_currency,'paidTotal',round(total,2)::text,'orderPrice',round(o.price,2)::text,
    'remaining',round(balance,2)::text,'fullyPaid',balance=0,'late',p_late,'awaitingDecision',p_awaiting_decision,
    'paidAt',to_char(p_paid_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'transactionId',transaction_id,
    'customer',jsonb_build_object('name',o.data->>'name','surname',o.data->>'surname','email',o.data->>'email','phone',o.data->>'phone')))::text;
 END IF;
 -- A body-free tombstone also records facts with no subscribers. A later
 -- provider replay or re-pair must never backfill a previously observed fact.
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,payment_movement,body)
 VALUES(ev,org,o.occasion,o.id,o.form,typ,p_movement,payload);
 INSERT INTO public.integration_webhook_deliveries(subscription,event) SELECT unnest(recipients),ev;
END $$;
REVOKE ALL ON FUNCTION public.emit_payment_received_webhook_internal(bigint,text,text,numeric,text,timestamptz,boolean,boolean)
 FROM PUBLIC,anon,authenticated,service_role;
