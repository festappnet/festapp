-- Only an identified sold unit can be corrected; the product's sale-time
-- schema remains authoritative even if today's organizer changed its catalog.
CREATE OR REPLACE FUNCTION public.update_order_product_buyer_answers_internal(
 p_order bigint,p_ticket bigint,p_order_item bigint,p_customization jsonb,p_actor uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; item record; product bigint; answers jsonb;
BEGIN
 PERFORM public.check_ticket_is_mutable(p_ticket);
 PERFORM public.check_batch_ticket_print_immutable_internal(ARRAY[p_ticket]);
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order FOR UPDATE;
 SELECT i.product INTO STRICT product FROM eshop.order_product_ticket i
  WHERE i.id=p_order_item AND i."order"=p_order AND i.ticket=p_ticket FOR UPDATE;
 SELECT ARRAY['tickets',(tn-1)::text,'products',(pn-1)::text] AS path,p AS snapshot INTO STRICT item
 FROM jsonb_array_elements(o.data->'tickets') WITH ORDINALITY t(ticket,tn)
 CROSS JOIN LATERAL jsonb_array_elements(ticket->'products') WITH ORDINALITY products(p,pn)
 WHERE ticket->>'id'=p_ticket::text AND p->>'order_product_ticket_id'=p_order_item::text
 AND p->>'id'=product::text AND jsonb_array_length(p->'buyer_fields')>0;
 IF p_customization IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='PRODUCT_BUYER_CUSTOMIZATION_INVALID'; END IF;
 answers:=public.product_buyer_answers_internal(product,item.snapshot->'buyer_fields',p_customization);
 IF answers=coalesce(item.snapshot->'buyer_answers','[]') THEN RETURN false; END IF;
 UPDATE eshop.orders SET data=jsonb_set(o.data,item.path,
  CASE WHEN answers='[]' THEN item.snapshot-'buyer_answers' ELSE item.snapshot||jsonb_build_object('buyer_answers',answers) END),
  updated_at=clock_timestamp() WHERE id=p_order RETURNING * INTO o;
 INSERT INTO eshop.orders_history("order",data,state,price,currency_code,created_by)
 VALUES(o.id,o.data,o.state,o.price,o.currency_code,p_actor);
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.update_order_product_buyer_answers_internal(bigint,bigint,bigint,jsonb,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.update_order_product_buyer_answers_client_sync_v1(
 p_order bigint,p_ticket bigint,p_order_item bigint,p_expected_revision text,p_customization jsonb,p_command_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE occasion_id bigint; actor uuid:=auth.uid(); receipt jsonb; hash text; changed boolean; users uuid[]; result jsonb;
BEGIN
 SELECT o.occasion INTO occasion_id FROM eshop.orders o JOIN eshop.order_product_ticket i ON i."order"=o.id
 JOIN eshop.tickets t ON t.id=i.ticket AND t.occasion=o.occasion
 WHERE o.id=p_order AND i.id=p_order_item AND i.ticket=p_ticket;
 IF actor IS NULL OR occasion_id IS NULL OR public.can_write_orders(occasion_id) IS DISTINCT FROM true THEN
  RAISE insufficient_privilege USING MESSAGE='Order item unavailable'; END IF;
 IF p_expected_revision IS NULL OR p_expected_revision !~ '^[a-f0-9]{64}$' OR p_command_id IS NULL
 OR p_customization IS NULL OR jsonb_typeof(p_customization)<>'object' OR octet_length(p_customization::text)>8192 THEN
  RAISE invalid_parameter_value USING MESSAGE='Invalid order item correction'; END IF;
 hash:=encode(extensions.digest(jsonb_build_array(p_order,p_ticket,p_order_item,p_expected_revision,p_customization)::text,'sha256'),'hex');
 PERFORM public.lock_blueprint_scope_internal(ARRAY[occasion_id]);
 receipt:=public.begin_client_mutation_v1(p_command_id,'inventory.order.product_answers',occasion_id,actor,hash);
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[p_order]);
 PERFORM 1 FROM eshop.orders WHERE id=p_order FOR UPDATE;
 IF public.can_write_orders(occasion_id) IS DISTINCT FROM true THEN
  RAISE insufficient_privilege USING MESSAGE='Order item unavailable'; END IF;
 IF receipt->>'disposition'='replay' THEN RETURN receipt->'response'; END IF;
 IF public.operator_order_revision_internal_v1(p_order) IS DISTINCT FROM p_expected_revision THEN
  RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,jsonb_build_object('reason','ORDER_CHANGED_RELOAD_REQUIRED')); END IF;
 BEGIN
  changed:=public.update_order_product_buyer_answers_internal(p_order,p_ticket,p_order_item,p_customization,actor);
 EXCEPTION WHEN raise_exception THEN
  IF left(SQLERRM,1)<>'{' THEN RAISE; END IF;
  RETURN public.complete_client_mutation_outcome_v1(p_command_id,'rejected',400,SQLERRM::jsonb);
 END;
 result:=jsonb_build_object('orderId',p_order,'orderItemId',p_order_item,'revision',public.operator_order_revision_internal_v1(p_order));
 IF NOT changed THEN RETURN public.complete_client_mutation_outcome_v1(p_command_id,'unchanged',200,result); END IF;
 SELECT coalesce(array_agg(DISTINCT "user"),'{}') INTO users FROM public.occasion_users WHERE occasion=occasion_id;
 RETURN public.complete_private_inventory_mutation_v1(p_command_id,occasion_id,'inventory.order.product_answers',
  jsonb_build_array(jsonb_build_object('entityType','order','entityId',p_order,'operation','update',
  'safeLabel','Order product answers','changedFields',jsonb_build_array('buyer_answers'))),users,result);
END $$;
REVOKE ALL ON FUNCTION public.update_order_product_buyer_answers_client_sync_v1(bigint,bigint,bigint,text,jsonb,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.update_order_product_buyer_answers_client_sync_v1(bigint,bigint,bigint,text,jsonb,uuid) TO authenticated;
ALTER FUNCTION public.update_order_product_buyer_answers_internal(bigint,bigint,bigint,jsonb,uuid) OWNER TO postgres;
ALTER FUNCTION public.update_order_product_buyer_answers_client_sync_v1(bigint,bigint,bigint,text,jsonb,uuid) OWNER TO postgres;
