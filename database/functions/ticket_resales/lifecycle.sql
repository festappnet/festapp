CREATE OR REPLACE FUNCTION public.preview_ticket_transfer_internal(p_order bigint,p_payload jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; t eshop.tickets; oc public.occasions; config jsonb; rule jsonb;
 method text:=p_payload->>'method'; buyer text:=lower(btrim(p_payload->>'buyerEmail'));
 amount numeric; max_price numeric; quote jsonb; snapshot jsonb; existing eshop.ticket_transfers;
BEGIN
 IF p_payload ? 'withdrawTransferId' THEN
  IF p_payload-'withdrawTransferId'<>'{}'::jsonb OR
     coalesce(p_payload->>'withdrawTransferId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' THEN
   RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_INPUT_INVALID';
  END IF;
  SELECT * INTO STRICT existing FROM eshop.ticket_transfers WHERE id=(p_payload->>'withdrawTransferId')::uuid AND order_id=p_order;
  config:=public.customer_order_policy_internal(existing.form_id);
  IF existing.state<>'offered' OR existing.accepted_at IS NOT NULL OR existing.expires_at<=statement_timestamp() OR
     NOT public.customer_order_operation_enabled_internal(existing.form_id,'transfer') THEN
   RAISE serialization_failure USING MESSAGE='TICKET_TRANSFER_CONFLICT';
  END IF;
  RETURN jsonb_build_object('code',200,'operation','transfer','effect','transfer_withdraw',
   'ticketId',existing.ticket_id,'ticketLabel',public.customer_ticket_label_internal(existing.ticket_id,existing.form_id),
   'policyRevision',config->'revision','expiresAt',statement_timestamp()+interval '5 minutes',
   'fingerprint',encode(extensions.digest(jsonb_build_array(existing.id,existing.state,config->'revision')::text,'sha256'),'hex'));
 END IF;
 IF jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
  OR p_payload-ARRAY['ticketId','buyerEmail','method','amount','sellerIban','sellerName']<>'{}'::jsonb
  OR jsonb_typeof(p_payload->'ticketId') IS DISTINCT FROM 'number' OR p_payload->>'ticketId' !~ '^[1-9][0-9]{0,17}$'
  OR jsonb_typeof(p_payload->'buyerEmail') IS DISTINCT FROM 'string' OR length(buyer)>254
  OR public.email_address_is_valid(buyer) IS NOT TRUE
  OR method IS NULL OR method NOT IN ('free','bank','stripe')
 THEN RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_INPUT_INVALID'; END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 SELECT * INTO STRICT t FROM eshop.tickets WHERE id=(p_payload->>'ticketId')::bigint;
 config:=public.customer_order_policy_internal(o.form);
 rule:=config#>'{policy,transfer}';
 IF NOT public.customer_order_operation_enabled_internal(o.form,'transfer') OR oc.start_time IS NULL
  OR NOT method=ANY(public.ticket_transfer_rule_methods_internal(o.form,rule,trim(o.currency_code)))
  OR lower(btrim(o.data->>'email')) IS NOT DISTINCT FROM buyer
  OR NOT public.ticket_transfer_ticket_eligible_internal(o.id,t.id)
 THEN RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_UNAVAILABLE'; END IF;
 IF public.ticket_transfer_admission_online_only_internal(t.id) THEN
  RAISE serialization_failure USING MESSAGE='TICKET_TRANSFER_ALREADY_EXISTS';
 END IF;
 PERFORM public.check_batch_ticket_print_immutable_internal(ARRAY[t.id]);
 PERFORM public.check_blueprint_selection_units_internal(ARRAY(
  SELECT s.id FROM eshop.spots s JOIN eshop.order_product_ticket x ON x.id=s.order_product_ticket WHERE x.ticket=t.id));
 IF method='free' THEN
  IF p_payload ?| ARRAY['amount','sellerIban','sellerName'] THEN RAISE invalid_parameter_value; END IF;
  amount:=0;
 ELSE
  IF jsonb_typeof(p_payload->'amount') IS DISTINCT FROM 'string' OR p_payload->>'amount' !~ '^[0-9]{1,8}(\.[0-9]{1,2})?$'
   OR jsonb_typeof(p_payload->'sellerIban') IS DISTINCT FROM 'string' OR length(p_payload->>'sellerIban')>64
   OR jsonb_typeof(p_payload->'sellerName') IS DISTINCT FROM 'string'
  THEN RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_AMOUNT_INVALID'; END IF;
  amount:=(p_payload->>'amount')::numeric;
  max_price:=public.ticket_transfer_max_price_internal(o.id,t.id);
  IF amount<=0 OR max_price IS NULL OR amount>max_price
  THEN RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_AMOUNT_INVALID'; END IF;
  PERFORM 1 FROM public.bank_transfer_recipient_internal(p_payload->>'sellerIban',p_payload->>'sellerName',trim(o.currency_code));
 END IF;
 quote:=public.ticket_transfer_quote_internal(o.form,method,amount,trim(o.currency_code),rule->'stripe_fee');
 snapshot:=jsonb_build_object('order',o.id,'form',o.form,'ticket',t.id,'ticketUpdatedAt',t.updated_at,
  'policyRevision',config->'revision','epoch',oc.customer_self_service_epoch,'payload',p_payload,'quote',quote,
  'start',oc.start_time);
 RETURN quote||jsonb_build_object('code',200,'operation','transfer','effect','transfer_offer',
  'method',method,'sellerNet',quote->>'net','ticketId',t.id,'ticketLabel',public.customer_ticket_label_internal(t.id,o.form),
  'policyRevision',config->'revision','expiresAt',statement_timestamp()+interval '5 minutes',
  'fingerprint',encode(extensions.digest(snapshot::text,'sha256'),'hex'));
END $$;

CREATE OR REPLACE FUNCTION public.create_ticket_transfer_internal(p_order bigint,p_payload jsonb,p_preview jsonb,p_id uuid,p_delivery jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; t eshop.ticket_transfers; rule jsonb;
 selected_ticket_id bigint:=(p_preview->>'ticketId')::bigint;
 method text:=p_preview->>'method'; buyer text:=lower(btrim(p_payload->>'buyerEmail'));
 iban text; holder text; old_id uuid;
BEGIN
 IF p_preview->>'effect'='transfer_withdraw' THEN
  old_id:=(p_payload->>'withdrawTransferId')::uuid;
  IF public.release_ticket_transfer_internal(old_id,true)<>'cancelled' THEN
   RAISE serialization_failure USING MESSAGE='TICKET_TRANSFER_CONFLICT';
  END IF;
  INSERT INTO eshop.customer_order_change_events(command_id,order_id,operation,outcome)
   VALUES(p_id,p_order,'transfer','transfer_withdraw');
  RETURN jsonb_build_object('code',200,'effect','transfer_withdraw','orderId',p_order,'transferId',old_id);
 END IF;
 IF p_delivery->>'tokenHash' IS NULL OR p_delivery->>'tokenHash'!~'^[a-f0-9]{64}$'
  OR p_delivery->>'recipient' IS DISTINCT FROM buyer
  OR p_delivery->>'contentHash' IS NULL OR p_delivery->>'contentHash'!~'^[a-f0-9]{64}$'
  OR jsonb_typeof(p_delivery->'email') IS DISTINCT FROM 'object'
 THEN RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_EMAIL_INVALID'; END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 rule:=public.customer_order_policy_internal(o.form)#>'{policy,transfer}';
 PERFORM public.ticket_transfer_assert_offline_safe_internal(selected_ticket_id);
 FOR old_id IN SELECT r.id FROM eshop.ticket_transfers r WHERE r.ticket_id=selected_ticket_id
  AND r.state IN ('offered','awaiting_payment') AND r.expires_at<=clock_timestamp()
 LOOP
  PERFORM public.release_ticket_transfer_internal(old_id,false);
 END LOOP;
 IF method<>'free' THEN
  SELECT recipient.iban,recipient.recipient_name INTO STRICT iban,holder
  FROM public.bank_transfer_recipient_internal(p_payload->>'sellerIban',p_payload->>'sellerName',trim(o.currency_code)) recipient;
 END IF;
 INSERT INTO eshop.ticket_transfers(id,ticket_id,order_id,form_id,organization_id,occasion_id,method,state,
  buyer_email,seller_iban,seller_name,payout_bank_account_id,gross,fee,currency,expires_at,buyer_token_hash)
 VALUES(p_id,selected_ticket_id,o.id,o.form,oc.organization,oc.id,method,'offered',buyer,iban,holder,
  CASE WHEN method<>'free' THEN (rule->>'payout_bank_account')::bigint END,
  (p_preview->>'gross')::numeric,(p_preview->>'fee')::numeric,trim(o.currency_code),
  least(oc.start_time,clock_timestamp()+interval '24 hours'),p_delivery->>'tokenHash')
 RETURNING * INTO t;
 IF method<>'free' THEN PERFORM public.prepare_ticket_resale_finance_internal(t.id); END IF;
 PERFORM public.enqueue_prepared_email('custom',
  jsonb_build_object('organization',oc.organization,'occasion',oc.id,'unit',oc.unit,'tracking_policy','none'),
  buyer,p_delivery->'email','ticket-transfer:'||t.id,p_delivery->>'contentHash','CUSTOMER_ORDER_CHANGE',t.expires_at);
 INSERT INTO eshop.customer_order_change_events(command_id,order_id,operation,outcome)
 VALUES(p_id,o.id,'transfer','transfer_offer');
 RETURN jsonb_build_object('code',200,'effect','transfer_offer','orderId',o.id,'transferId',p_id);
END $$;

CREATE OR REPLACE FUNCTION public.complete_ticket_transfer_internal(p_transfer uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE r eshop.ticket_transfers; old_symbol text; new_symbol text;
BEGIN
 SELECT * INTO STRICT r FROM eshop.ticket_transfers WHERE id=p_transfer;
 PERFORM public.lock_customer_order_change_internal(r.order_id);
 SELECT * INTO STRICT r FROM eshop.ticket_transfers WHERE id=p_transfer FOR UPDATE;
 IF r.state='completed' THEN RETURN true; END IF;
 IF r.state NOT IN ('offered','awaiting_payment')
  OR r.accepted_at IS NULL OR r.expires_at<=clock_timestamp()
  OR NOT public.ticket_transfer_ticket_eligible_internal(r.order_id,r.ticket_id)
 THEN
  IF r.method<>'free' THEN UPDATE eshop.ticket_transfers SET state='needs_review' WHERE id=r.id; END IF;
  RETURN false;
 END IF;
 BEGIN
  PERFORM public.check_batch_ticket_print_immutable_internal(ARRAY[r.ticket_id]);
  PERFORM public.check_blueprint_selection_units_internal(ARRAY(
   SELECT s.id FROM eshop.spots s JOIN eshop.order_product_ticket x ON x.id=s.order_product_ticket WHERE x.ticket=r.ticket_id));
  PERFORM public.ticket_transfer_assert_offline_safe_internal(r.ticket_id);
 EXCEPTION WHEN SQLSTATE '55000' OR check_violation OR invalid_parameter_value THEN
  IF r.method<>'free' THEN UPDATE eshop.ticket_transfers SET state='needs_review' WHERE id=r.id; END IF;
  RETURN false;
 END;
 SELECT ticket_symbol INTO STRICT old_symbol FROM eshop.tickets WHERE id=r.ticket_id;
 new_symbol:=public.generate_ticket_symbol(r.organization_id,r.occasion_id);
 IF new_symbol IS NULL OR new_symbol=old_symbol THEN RAISE serialization_failure USING MESSAGE='TICKET_TRANSFER_QR_COLLISION'; END IF;
 UPDATE eshop.tickets SET ticket_symbol=new_symbol,updated_at=clock_timestamp() WHERE id=r.ticket_id;
 UPDATE eshop.ticket_transfers SET state='completed',completed_at=clock_timestamp() WHERE id=r.id;
 PERFORM public.ticket_transfer_revoke_wallet_internal(r.ticket_id);
 PERFORM public.prepare_ticket_transfer_wallet_internal(r.id);
 IF r.method<>'free' THEN
  PERFORM public.activate_ticket_resale_payout_internal(r.id);
  PERFORM public.publish_ticket_resale_payout_internal(r.id);
 END IF;
 RETURN true;
END $$;

REVOKE ALL ON FUNCTION public.preview_ticket_transfer_internal(bigint,jsonb),
 public.create_ticket_transfer_internal(bigint,jsonb,jsonb,uuid,jsonb),
 public.complete_ticket_transfer_internal(uuid)
FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.preview_ticket_transfer_internal(bigint,jsonb),
 public.create_ticket_transfer_internal(bigint,jsonb,jsonb,uuid,jsonb),
 public.complete_ticket_transfer_internal(uuid) TO postgres;
