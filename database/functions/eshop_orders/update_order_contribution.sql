-- An order-level amount is editable independently of ticket products. The
-- shared payment reconciliation owns payment state and queued delivery.
CREATE OR REPLACE FUNCTION public.can_edit_order_contribution_internal(p_order bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT coalesce((
  SELECT o.state IN ('created','ordered','expired','paid','sent')
   AND jsonb_typeof(o.data->'contribution')='object'
   AND jsonb_typeof(o.data#>'{contribution,amount}')='number'
   AND o.data#>>'{contribution,currency}'=trim(o.currency_code)
   AND pi.payment_method IN ('bank','cash')
   AND o.price IS NOT NULL AND pi.amount=o.price AND pi.currency_code=o.currency_code
   AND NOT EXISTS(SELECT 1 FROM eshop.orders other WHERE other.payment_info=pi.id AND other.id<>o.id)
   AND NOT EXISTS(SELECT 1 FROM eshop.order_deletion_fences f WHERE f.order_id=o.id)
   AND NOT EXISTS(SELECT 1 FROM eshop.refund_requests r WHERE r.payment_info=pi.id AND r.status IN ('pending','processing','unknown'))
   AND NOT EXISTS(SELECT 1 FROM public.get_order_tickets_internal(o.id) t
    WHERE t.state='used' OR EXISTS(SELECT 1 FROM eshop.ticket_batch_items b WHERE b.ticket_id=t.id))
   AND NOT (o.data ?| ARRAY['fakturoid_invoice_id','invoice_id'])
   AND NOT EXISTS(SELECT 1 FROM eshop.external_services s WHERE s.unit=oc.unit AND s.type='FAKTUROID')
   AND NOT EXISTS(SELECT 1 FROM eshop.replacement_invoice_preparations i WHERE i.order_id=o.id AND i.state NOT IN ('failed','cancelled'))
  FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info
  JOIN public.occasions oc ON oc.id=o.occasion
  WHERE o.id=p_order),false);
$$;
REVOKE ALL ON FUNCTION public.can_edit_order_contribution_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.update_order_contribution_client_sync_v1(
 p_order bigint,p_expected_revision text,p_amount numeric,p_command_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 v_actor uuid:=auth.uid(); v_occasion bigint; v_org bigint;
 v_begin jsonb; v_hash text; o eshop.orders; v_payment bigint;
 v_old_amount numeric; v_price numeric; v_data jsonb; v_fields jsonb;
 v_field text; v_result jsonb; v_users uuid[];
BEGIN
 SELECT o1.occasion,oc.organization INTO v_occasion,v_org FROM eshop.orders o1
 JOIN public.occasions oc ON oc.id=o1.occasion WHERE o1.id=p_order;
 IF v_actor IS NULL OR v_occasion IS NULL OR public.can_write_orders(v_occasion) IS DISTINCT FROM true THEN
  RAISE insufficient_privilege USING MESSAGE='Order unavailable'; END IF;
 IF p_expected_revision IS NULL OR p_expected_revision !~ '^[a-f0-9]{64}$' OR p_command_id IS NULL
  OR p_amount IS NULL OR p_amount NOT BETWEEN 0 AND 1000000 OR p_amount<>round(p_amount,2) THEN
  RAISE invalid_parameter_value USING MESSAGE='Invalid contribution amount'; END IF;

 PERFORM public.lock_blueprint_scope_internal(ARRAY[v_occasion]);
 PERFORM public.payment_policy_fence_internal(v_org);
 v_hash:=encode(extensions.digest(jsonb_build_array(p_order,p_expected_revision,trim_scale(p_amount))::text,'sha256'),'hex');
 v_begin:=public.begin_client_mutation_v1(p_command_id,'orders.contribution.update',v_occasion,v_actor,v_hash);
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[p_order]);
 SELECT * INTO o FROM eshop.orders WHERE id=p_order AND occasion=v_occasion FOR UPDATE;
 IF o.id IS NULL OR public.can_write_orders(v_occasion) IS DISTINCT FROM true THEN
  RAISE insufficient_privilege USING MESSAGE='Order unavailable'; END IF;
 IF v_begin->>'disposition'='replay' THEN RETURN jsonb_set(v_begin->'response','{mutation,replayed}','true'::jsonb); END IF;
 SELECT id INTO v_payment FROM eshop.payment_info WHERE id=o.payment_info FOR UPDATE;
 IF public.operator_order_revision_internal_v1(p_order) IS DISTINCT FROM p_expected_revision THEN
  RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,
   jsonb_build_object('reason','ORDER_CHANGED_RELOAD_REQUIRED')); END IF;
 IF NOT public.can_edit_order_contribution_internal(p_order) THEN
  RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,
   jsonb_build_object('reason','CONTRIBUTION_EDIT_UNAVAILABLE')); END IF;
 IF trim(o.currency_code)='CZK' AND p_amount<>trunc(p_amount) THEN
  RAISE invalid_parameter_value USING MESSAGE='CZK contributions must be whole korunas'; END IF;
 v_old_amount:=(o.data#>>'{contribution,amount}')::numeric;
 v_price:=o.price-v_old_amount+p_amount;
 IF v_old_amount<=0 OR o.price<v_old_amount OR v_price<0 THEN
  RAISE check_violation USING MESSAGE='Order contribution does not match the order total'; END IF;
 IF p_amount=v_old_amount THEN
  RETURN public.complete_client_mutation_outcome_v1(p_command_id,'unchanged',200,
   jsonb_build_object('orderId',p_order,'revision',p_expected_revision)); END IF;

 PERFORM public.check_order_is_mutable(p_order);
 v_field:=o.data#>>'{contribution,fieldId}';
 v_data:=CASE WHEN p_amount=0 THEN o.data-'contribution'
  ELSE jsonb_set(o.data,'{contribution,amount}',to_jsonb(p_amount)) END;
 -- Keep the visible snapshot and any stored answer consistent after correction.
 IF v_field IS NOT NULL AND jsonb_typeof(v_data->'fields')='array'
    AND EXISTS(SELECT 1 FROM jsonb_array_elements(v_data->'fields') entry WHERE entry ? v_field) THEN
  SELECT coalesce(jsonb_agg(answer ORDER BY position) FILTER(WHERE answer<>'{}'::jsonb),'[]') INTO v_fields
  FROM (
   SELECT position,CASE WHEN NOT entry ? v_field THEN entry
    WHEN p_amount=0 THEN entry-v_field
    ELSE jsonb_set(entry,ARRAY[v_field],to_jsonb(p_amount)) END AS answer
   FROM jsonb_array_elements(v_data->'fields') WITH ORDINALITY AS fields(entry,position)
  ) AS corrected;
  v_data:=jsonb_set(v_data,'{fields}',v_fields);
 END IF;

 UPDATE eshop.payment_info SET amount=v_price WHERE id=v_payment;
 UPDATE eshop.orders SET data=v_data,price=v_price,updated_at=clock_timestamp() WHERE id=p_order;
 PERFORM public.reconcile_order_payment_internal_v1(p_order,'product_edit');
 PERFORM public.refresh_order_payment_deadline_internal(p_order);
 INSERT INTO eshop.orders_history("order",data,state,price,currency_code,created_by)
 SELECT id,data,state,price,currency_code,v_actor FROM eshop.orders WHERE id=p_order;

 v_result:=jsonb_build_object('orderId',p_order,'revision',public.operator_order_revision_internal_v1(p_order));
 SELECT coalesce(array_agg(DISTINCT "user"),'{}') INTO v_users FROM public.occasion_users WHERE occasion=v_occasion;
 RETURN public.complete_private_inventory_mutation_v1(p_command_id,v_occasion,'orders.contribution.update',
  jsonb_build_array(jsonb_build_object('entityType','order','entityId',p_order,'operation','update',
    'safeLabel','Order contribution','changedFields',jsonb_build_array('contribution','price'))),v_users,v_result);
END $$;
REVOKE ALL ON FUNCTION public.update_order_contribution_client_sync_v1(bigint,text,numeric,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.update_order_contribution_client_sync_v1(bigint,text,numeric,uuid) TO authenticated;
