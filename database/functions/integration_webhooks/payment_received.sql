-- Canonical payment writers hold the order/payment locks and supply a financial fact.
CREATE OR REPLACE FUNCTION public.emit_payment_received_webhook_internal(
 p_order bigint,p_movement text,p_method text,p_amount numeric,p_currency text,p_paid_at timestamptz,
 p_late boolean,p_awaiting_decision boolean)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; org bigint; ev uuid:=gen_random_uuid(); total numeric; balance numeric;
 purchase_id text; recipients uuid[]; has_grant boolean; customer jsonb; payload text; typ constant text:='net.festapp.order.payment_received.v1';
BEGIN
 IF p_amount::text IN ('NaN','Infinity','-Infinity') THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid payment webhook amount'; END IF;
 IF p_amount IS NOT NULL AND p_amount*100<>trunc(p_amount*100) THEN
  RAISE invalid_parameter_value USING MESSAGE='payment webhook amount requires whole cents'; END IF;
 IF p_amount IS NULL OR p_amount<=0 THEN RETURN; END IF;
 p_currency:=upper(trim(p_currency));
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 IF coalesce(o.price,0)<=0 THEN RETURN; END IF;
 SELECT organization INTO STRICT org FROM public.occasions WHERE id=o.occasion;
 SELECT array_agg(coalesce(s.route_key,s.id)),bool_or(s.owner='grant') INTO recipients,has_grant FROM public.integration_webhook_subscriptions s
 WHERE s.organization=org AND s.occasion=o.occasion AND (s.form IS NULL OR s.form=o.form)
 AND typ=ANY(s.event_types) AND s.state='active'
 AND (s.owner='occasion' OR (s.owner='grant' AND s.expires_at>clock_timestamp()));
 IF recipients IS NULL THEN RETURN; END IF;

 SELECT net_received INTO STRICT total FROM public.payment_financial_totals_internal(o.payment_info);
 balance:=greatest(o.price-total,0);
 purchase_id:=public.form_purchase_datalayer_internal(p_order)#>>'{ecommerce,transaction_id}';
 -- Order edits may contain arbitrary text. Bound each optional contact before
 -- encoding the receipt so legacy data cannot exceed the outbox body limit.
 SELECT jsonb_object_agg(field,CASE WHEN has_grant AND octet_length(o.data->>field)<=4096 THEN o.data->>field END)
 INTO customer FROM unnest(ARRAY['name','surname','email','phone']) fields(field);
 payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||org,
  'type',typ,'subject','orders/'||o.id,'time',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'datacontenttype','application/json','data',jsonb_build_object(
   'orderId',o.id,'occasionId',o.occasion,'formId',o.form,'paymentId',encode(extensions.digest(convert_to(jsonb_build_array(org,o.id,p_movement)::text,'UTF8'),'sha256'),'hex'),
   'method',p_method,'amount',round(p_amount,2)::text,'currency',p_currency,'paidTotal',round(total,2)::text,'orderPrice',round(o.price,2)::text,
   'remaining',round(balance,2)::text,'fullyPaid',balance=0,'late',p_late,'awaitingDecision',p_awaiting_decision,
   'paidAt',to_char(p_paid_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'transactionId',purchase_id,
   'customer',customer))::text;
 -- Routing is frozen with the fact. The authorized worker materializes deliveries
 -- independently, so endpoint capacity never delays the financial transaction.
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,payment_movement,body,pending_recipients)
 VALUES(ev,org,o.occasion,o.id,o.form,typ,p_movement,payload,recipients)
 ON CONFLICT(event_type,order_id,payment_movement) DO NOTHING;
END $$;
REVOKE ALL ON FUNCTION public.emit_payment_received_webhook_internal(bigint,text,text,numeric,text,timestamptz,boolean,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- Only connector ingest calls this owner, with the identities just inserted in
-- its ledger transaction. Reconciliation of historical movements never backfills.
CREATE OR REPLACE FUNCTION public.publish_new_provider_payment_webhooks_internal(
 p_provider text,p_attempt uuid,p_movement_ids text[])
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE args jsonb:=jsonb_build_object('attemptId',p_attempt); context jsonb; fact jsonb; received_at timestamptz;
BEGIN
 IF cardinality(p_movement_ids)=0 THEN RETURN; END IF;
 context:=public.payment_provider_call_internal(p_provider,'effect_context',args);
 IF context->'livemode' IS DISTINCT FROM 'true'::jsonb THEN RETURN; END IF;
 FOR fact IN SELECT value FROM jsonb_array_elements(public.payment_provider_call_internal(p_provider,'notification_facts',args))
  WHERE value->>'identity'=ANY(p_movement_ids)
 LOOP
  received_at:=(fact->>'occurredAt')::timestamptz;
  PERFORM public.emit_payment_received_webhook_internal((context->>'orderId')::bigint,p_provider||':'||(fact->>'identity'),'card',
   (fact->>'amount')::numeric,fact->>'currency',received_at,received_at>(context->>'reservationExpiresAt')::timestamptz,
   CASE WHEN context->'incomplete' IS DISTINCT FROM 'false'::jsonb THEN NULL
    ELSE context->'decisions' ? 'late_payment' AND context->>'state'='action_required' END);
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.publish_new_provider_payment_webhooks_internal(text,uuid,text[])
 FROM PUBLIC,anon,authenticated,service_role;
