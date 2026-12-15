CREATE OR REPLACE FUNCTION public.can_adjust_cancellation_settlement(p_order bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT coalesce((SELECT public.can_write_orders(o.occasion)
  AND public.can_manage_unit_configuration(oc.unit) AND NOT public.is_demo_occasion(o.occasion)
  FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion WHERE o.id=p_order),false);
$$;
REVOKE ALL ON FUNCTION public.can_adjust_cancellation_settlement(bigint) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.can_adjust_cancellation_settlement(bigint) TO authenticated;

CREATE OR REPLACE FUNCTION public.cancellation_active_tickets_internal(p_order bigint)
RETURNS bigint[] LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT ARRAY(SELECT DISTINCT x.ticket FROM eshop.order_product_ticket x
  JOIN eshop.tickets t ON t.id=x.ticket WHERE x."order"=p_order AND t.state IS DISTINCT FROM 'storno'
  ORDER BY x.ticket);
$$;

-- Read the contracted on-site amount from the sold product snapshot, never the live catalogue.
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

CREATE OR REPLACE FUNCTION public.record_cancellation_contract_addendum(
 p_order bigint,p_expected_version int,p_starts_at timestamptz,p_lines jsonb,p_evidence text
) RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; v_version integer; v_active bigint[];
 line jsonb; gross numeric; net numeric; discounts numeric;
BEGIN
 IF auth.uid() IS NULL OR public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 IF public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 v_active:=ARRAY(
  SELECT DISTINCT ticket FROM (
   SELECT unnest(public.cancellation_active_tickets_internal(p_order)) ticket
   UNION ALL SELECT unnest(tickets) FROM eshop.cancellation_cases WHERE order_id=p_order
  ) t ORDER BY ticket
 );
 IF p_starts_at IS NULL OR NOT isfinite(p_starts_at) OR length(btrim(coalesce(p_evidence,''))) NOT BETWEEN 1 AND 2000
  OR jsonb_typeof(p_lines) IS DISTINCT FROM 'array' OR jsonb_array_length(p_lines) NOT BETWEEN 1 AND 1000
  OR v_active='{}' OR o.state IN ('waitlisted','stock','preparing_payment')
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_INVALID'; END IF;
 FOR line IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
  IF NOT coalesce((line->>'ticket')::bigint=ANY(v_active),false)
   OR coalesce(line->>'currency','') NOT IN ('CZK','EUR')
   OR coalesce(line->>'gross','') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$'
   OR coalesce(line->>'net','') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$'
   OR jsonb_typeof(line->'discounts') IS DISTINCT FROM 'array'
  THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_LINE_INVALID'; END IF;
  gross:=(line->>'gross')::numeric; net:=(line->>'net')::numeric;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(line->'discounts') d WHERE
   coalesce(d->>'type','') NOT IN ('code','price','individual')
   OR length(btrim(coalesce(d->>'source',''))) NOT BETWEEN 1 AND 250
   OR coalesce(d->>'amount','') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$')
  THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_DISCOUNT_INVALID'; END IF;
  SELECT coalesce(sum((d->>'amount')::numeric),0) INTO discounts FROM jsonb_array_elements(line->'discounts') d;
  IF gross-net<>discounts THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_DISCOUNT_MISMATCH'; END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM unnest(v_active) t WHERE NOT p_lines @> jsonb_build_array(jsonb_build_object('ticket',t))) THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_TICKET_MISSING';
 END IF;
 SELECT coalesce(max(version),0) INTO v_version FROM eshop.cancellation_contract_addenda WHERE order_id=p_order;
 IF v_version IS DISTINCT FROM p_expected_version THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_CONTRACT_CHANGED'; END IF;
 INSERT INTO eshop.cancellation_contracts(order_id,starts_at,lines,evidence,incomplete)
 VALUES(p_order,oc.start_time,'[]','legacy',true) ON CONFLICT (order_id) DO NOTHING;
 INSERT INTO eshop.cancellation_contract_addenda(order_id,version,starts_at,lines,evidence,author)
 VALUES(p_order,v_version+1,p_starts_at,p_lines,btrim(p_evidence),auth.uid());
 RETURN v_version+1;
END $$;

REVOKE ALL ON FUNCTION public.cancellation_active_tickets_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.record_cancellation_contract_addendum(bigint,int,timestamptz,jsonb,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.record_cancellation_contract_addendum(bigint,int,timestamptz,jsonb,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.record_cancellation_external_receipt(
 p_order bigint,p_command_id uuid,p_currency text,p_amount numeric,p_received_at timestamptz,p_evidence text,
 p_transaction bigint DEFAULT NULL
) RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; existing eshop.cancellation_external_receipts; tx eshop.transactions; unit_id bigint; new_id bigint;
BEGIN
 IF auth.uid() IS NULL OR public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 IF p_transaction IS NOT NULL THEN
  SELECT * INTO STRICT tx FROM eshop.transactions WHERE id=p_transaction FOR UPDATE;
  IF public.can_manage_bank_account(tx.bank_account_id) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 IF public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 IF p_command_id IS NULL OR length(btrim(coalesce(p_evidence,''))) NOT BETWEEN 1 AND 1000
   OR p_currency IS NULL OR p_currency NOT IN ('CZK','EUR') OR p_amount IS NULL OR p_amount<=0
   OR p_amount>99999999.99 OR round(p_amount,2)<>p_amount OR p_received_at IS NULL
   OR NOT isfinite(p_received_at) OR p_received_at>now()+interval '5 minutes'
 THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_EXTERNAL_RECEIPT_INVALID'; END IF;
 SELECT * INTO existing FROM eshop.cancellation_external_receipts WHERE command_id=p_command_id;
 IF existing.command_id IS NOT NULL THEN
  IF existing.order_id<>p_order OR existing.author<>auth.uid() OR existing.evidence<>btrim(p_evidence)
   OR (p_transaction IS NOT NULL AND p_transaction<>existing.transaction_id)
   OR NOT EXISTS(SELECT 1 FROM eshop.transactions t WHERE t.id=existing.transaction_id
       AND t.amount=p_amount AND trim(t.currency)=p_currency AND t.date=p_received_at AT TIME ZONE 'UTC')
  THEN RAISE serialization_failure USING MESSAGE='CANCELLATION_COMMAND_REUSED'; END IF;
  RETURN existing.transaction_id;
 END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT unit INTO STRICT unit_id FROM public.occasions WHERE id=o.occasion;
 IF p_transaction IS NULL THEN
  new_id:=public.write_cash_movement_internal(p_amount,p_currency,unit_id,NULL,p_received_at,
   btrim(p_evidence),NULL,'correction',NULL);
 ELSE
  IF tx.payment_info IS NOT NULL OR tx.amount<>p_amount OR trim(tx.currency)<>p_currency
   OR tx.date IS DISTINCT FROM p_received_at AT TIME ZONE 'UTC'
   OR EXISTS(SELECT 1 FROM eshop.refund_settlements WHERE transaction_id=tx.id)
   OR EXISTS(SELECT 1 FROM eshop.ticket_resale_bank_facts WHERE transaction_id=tx.id)
   OR NOT EXISTS(SELECT 1 FROM eshop.unit_bank_accounts WHERE unit=unit_id AND bank_account=tx.bank_account_id)
  THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_EXTERNAL_RECEIPT_SCOPE_INVALID'; END IF;
  new_id:=tx.id;
 END IF;
 INSERT INTO eshop.cancellation_external_receipts(transaction_id,order_id,command_id,evidence,author)
 VALUES(new_id,p_order,p_command_id,btrim(p_evidence),auth.uid());
 RETURN new_id;
END $$;
REVOKE ALL ON FUNCTION public.record_cancellation_external_receipt(bigint,uuid,text,numeric,timestamptz,text,bigint)
 FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.record_cancellation_external_receipt(bigint,uuid,text,numeric,timestamptz,text,bigint)
 TO authenticated;
