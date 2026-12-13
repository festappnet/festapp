-- Expose order contributions through the scoped operator projection and canonical mutation.

-- SOURCE: eshop_orders/update_order_contribution.sql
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

-- SOURCE: eshop_orders/operator_orders.sql
CREATE OR REPLACE FUNCTION public.operator_order_snapshot_internal_v1(p_order bigint,p_detail boolean DEFAULT false)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT public.operator_order_facts_internal_v1(o.id) || jsonb_build_object(
   'createdAt',o.created_at,'updatedAt',o.updated_at,'revision',public.operator_order_revision_internal_v1(o.id),
   'customer',jsonb_build_object('name',o.data->>'name','surname',o.data->>'surname','email',o.data->>'email'),
   'payment',CASE WHEN p.id IS NULL THEN NULL ELSE jsonb_build_object('method',p.payment_method,'amount',p.amount::text,'paid',p.paid::text,'returned',p.returned::text,'net',(coalesce(p.paid,0)-coalesce(p.returned,0))::text,'pending',(SELECT coalesce(sum(r.amount),0)::text FROM eshop.refund_requests r WHERE r.payment_info=p.id AND r.status IN ('pending','processing','unknown')),'policy',p.data->'payment_policy','variableSymbol',p.variable_symbol::text,'deadline',p.deadline)
     || CASE WHEN p_detail AND jsonb_typeof(o.data#>'{contribution,amount}')='number'
                    AND jsonb_typeof(o.data#>'{contribution,fieldId}')='number'
                    AND (o.data#>>'{contribution,currency}') ~ '^[A-Z]{3}$'
       THEN jsonb_build_object('contribution',jsonb_build_object(
           'fieldId',o.data#>'{contribution,fieldId}','title',o.data#>>'{contribution,title}',
           'amount',trim_scale((o.data#>>'{contribution,amount}')::numeric)::text,'currency',o.data#>>'{contribution,currency}'),
         'contributionEditable',public.can_write_orders(o.occasion) IS TRUE AND public.can_edit_order_contribution_internal(o.id))
       ELSE '{}'::jsonb END END)
   || CASE WHEN p_detail THEN jsonb_build_object('note',o.note_hidden,'responses',coalesce(o.data->'fields','[]'),
     'formFields',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',f.id,'title',f.title,'type',f.type) ORDER BY f.id),'[]') FROM public.form_fields f WHERE f.form=o.form),
     'tickets',public.order_tickets_with_seating_internal(o.id,(SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'state',t.state,
        'products',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',pr.id,'orderItemId',i.id,'title',pr.title,
          'price',coalesce(sold.price,i.net_price::text),'currentPrice',pr.price::text) ORDER BY i.id),'[]')
        FROM eshop.order_product_ticket i JOIN eshop.products pr ON pr.id=i.product
        LEFT JOIN LATERAL (
          SELECT item->>'price' AS price FROM jsonb_array_elements(o.data->'tickets') ts(sold_ticket),
            LATERAL jsonb_array_elements(sold_ticket->'products') items(item)
          WHERE sold_ticket->>'id'=t.id::text AND item->>'id'=pr.id::text AND (
            item->>'order_product_ticket_id'=i.id::text OR (
              NOT item ? 'order_product_ticket_id' AND NOT EXISTS (
                SELECT FROM eshop.order_product_ticket other WHERE other."order"=i."order"
                AND other.ticket=i.ticket AND other.product=i.product AND other.id<>i.id)))
          ORDER BY (item ? 'order_product_ticket_id') DESC LIMIT 1
        ) sold ON true WHERE i."order"=o.id AND i.ticket=t.id)) ORDER BY t.id),'[]')
       FROM eshop.tickets t WHERE t.id IN(SELECT ticket FROM eshop.order_product_ticket WHERE "order"=o.id)))) ELSE '{}'::jsonb END
 FROM eshop.orders o LEFT JOIN eshop.payment_info p ON p.id=o.payment_info WHERE o.id=p_order;
$$;
CREATE OR REPLACE FUNCTION public.manage_operator_order_v1(p_occasion bigint,p_organization bigint,p_unit bigint,
  p_order bigint,p_command_id uuid,p_expected_revision text,p_action text,p_changes jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_order eshop.orders; v_pi eshop.payment_info; v_unit bigint; v_begin jsonb; v_hash text; v_child uuid;
 v_result jsonb; v_actions jsonb; v_item jsonb; v_products jsonb; v_message jsonb; v_users uuid[]; v_data jsonb;
BEGIN
 PERFORM public.check_operator_order_scope_internal_v1(p_occasion,p_organization,p_unit,true);
 IF p_action IS NULL OR p_expected_revision IS NULL OR p_action NOT IN('update','cancel','mark_paid','record_payment','send_tickets') OR p_expected_revision !~ '^[a-f0-9]{64}$'
   OR p_changes IS NULL OR jsonb_typeof(p_changes)<>'object' OR octet_length(p_changes::text)>65536 THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid order command'; END IF;
 IF p_action NOT IN('update','record_payment') AND p_changes<>'{}'::jsonb THEN RAISE invalid_parameter_value USING MESSAGE='unexpected order changes'; END IF;
 IF NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND occasion=p_occasion) THEN RAISE insufficient_privilege USING MESSAGE='order unavailable'; END IF;
 -- The contribution command owns payment fences, its revision check and replay.
 IF p_action='update' AND p_changes ? 'contributionAmount' THEN
   IF p_changes-'contributionAmount'<>'{}'::jsonb
      OR jsonb_typeof(p_changes->'contributionAmount') IS DISTINCT FROM 'string'
      OR (p_changes->>'contributionAmount') !~ '^[0-9]{1,8}(\.[0-9]{1,2})?$' THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid order contribution change'; END IF;
   v_result:=public.update_order_contribution_client_sync_v1(
     p_order,p_expected_revision,(p_changes->>'contributionAmount')::numeric,p_command_id);
   IF (v_result->>'code')::integer=200 THEN
     v_result:=jsonb_set(v_result,'{data,occasionId}',to_jsonb(p_occasion));
   END IF;
   RETURN v_result;
 END IF;
 v_hash:=encode(extensions.digest(convert_to(jsonb_build_object('order',p_order,'occasion',p_occasion,'organization',p_organization,'unit',p_unit,'revision',p_expected_revision,'action',p_action,'changes',p_changes)::text,'UTF8'),'sha256'),'hex');
 PERFORM public.lock_blueprint_scope_internal(ARRAY[p_occasion]);
 v_begin:=public.begin_client_mutation_v1(p_command_id,'orders.operator.'||p_action,p_occasion,auth.uid(),v_hash);
 IF v_begin->>'disposition'='replay' THEN RETURN jsonb_set(v_begin->'response','{mutation,replayed}','true'); END IF;
 -- Preserve the domain lock order, including form -> order and blueprint scope.
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[p_order]);
 SELECT * INTO v_order FROM eshop.orders WHERE id=p_order AND occasion=p_occasion FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege USING MESSAGE='order unavailable'; END IF;
 SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
 SELECT unit INTO v_unit FROM public.occasions WHERE id=p_occasion;
 IF public.operator_order_revision_internal_v1(p_order) IS DISTINCT FROM p_expected_revision THEN
   RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,jsonb_build_object('orderId',p_order,'reason','ORDER_CHANGED_RELOAD_REQUIRED')); END IF;
 v_actions:=public.get_order_allowed_actions_internal_v1(p_order);
 IF NOT (v_actions ? CASE p_action WHEN 'update' THEN CASE WHEN p_changes ? 'note' AND p_changes - 'note'='{}'::jsonb THEN 'note' ELSE 'edit' END WHEN 'cancel' THEN 'cancel' WHEN 'mark_paid' THEN 'paid' WHEN 'record_payment' THEN 'edit' ELSE 'send' END) THEN
   RAISE insufficient_privilege USING MESSAGE='order action unavailable'; END IF;
 v_child:=md5(p_command_id::text||':domain')::uuid;
 IF p_action='cancel' THEN
   v_result:=public.storno_order_client_sync_v1(p_order,v_child);
 ELSIF p_action='update' THEN
   IF p_changes - ARRAY['responses','note','tickets','paymentDeadline']::text[]<>'{}'::jsonb OR p_changes='{}' THEN RAISE invalid_parameter_value USING MESSAGE='invalid order changes'; END IF;
   IF p_changes ? 'paymentDeadline' THEN
     IF v_pi.id IS NULL OR public.payment_method_is_online_internal(v_pi.payment_method)
       OR jsonb_typeof(p_changes->'paymentDeadline') NOT IN ('null','string') THEN
       RAISE invalid_parameter_value USING MESSAGE='payment deadline unavailable'; END IF;
     PERFORM public.check_order_is_mutable(p_order);
     PERFORM public.set_payment_deadline(v_pi.id,(p_changes->>'paymentDeadline')::timestamptz);
     INSERT INTO eshop.orders_history("order",data,state,price,currency_code)
     VALUES(p_order,v_order.data||jsonb_build_object('payment',public.customer_order_payment_internal(p_order)),v_order.state,v_order.price,v_order.currency_code);
   END IF;
   IF p_changes ? 'responses' THEN PERFORM public.update_order_responses(p_order,p_changes->'responses'); END IF;
   IF p_changes ? 'note' THEN
     v_result:=public.update_order_note_hidden(p_order,p_changes->>'note');
     IF (v_result->>'code')::int<>200 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='order note rejected'; END IF;
   END IF;
   FOR v_item IN SELECT * FROM jsonb_array_elements(coalesce(p_changes->'tickets','[]')) LOOP
     IF NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE "order"=p_order AND ticket=(v_item->>'ticketId')::bigint) THEN RAISE insufficient_privilege USING MESSAGE='ticket unavailable'; END IF;
     SELECT coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('id',x->'productId','price',x->'price','order_product_ticket_id',x->'orderItemId'))),'[]') INTO v_products FROM jsonb_array_elements(v_item->'products') x;
     v_result:=public.update_ticket_products_client_sync_v1((v_item->>'ticketId')::bigint,v_products,md5(p_command_id::text||':ticket:'||(v_item->>'ticketId'))::uuid);
     IF v_result#>>'{data,reason}' IN ('ADMISSION_CHANGE_REQUIRES_COMMAND','ADMISSION_DATA_AMBIGUOUS','ORDER_PRODUCT_UNIT_ID_REQUIRED','ORDER_PRODUCT_UNIT_MISMATCH') THEN
       RAISE EXCEPTION '%',v_result#>>'{data,reason}';
     END IF;
     IF (v_result->>'code')::int<>200 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='ticket products rejected'; END IF;
   END LOOP;
 ELSIF p_action='mark_paid' THEN
   v_result:=public.update_order_and_tickets_to_paid_ws(p_order);
   IF (v_result->>'code')::int<>200 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='payment state rejected'; END IF;
   v_result:=NULL;
 ELSIF p_action='record_payment' THEN
   IF NOT (p_changes ?& ARRAY['amount','currency','receivedAt']) OR p_changes - ARRAY['amount','currency','receivedAt','note']::text[]<>'{}'::jsonb
     OR jsonb_typeof(p_changes->'amount') IS DISTINCT FROM 'string' OR jsonb_typeof(p_changes->'currency') IS DISTINCT FROM 'string' OR jsonb_typeof(p_changes->'receivedAt') IS DISTINCT FROM 'string'
     OR v_pi.id IS NULL OR public.payment_method_is_online_internal(v_pi.payment_method) OR (p_changes->>'currency') IS DISTINCT FROM trim(v_order.currency_code)
     OR (p_changes->>'amount') !~ '^[0-9]{1,8}(\.[0-9]{1,2})?$' OR (p_changes->>'amount')::numeric<=0 THEN
     RAISE invalid_parameter_value USING MESSAGE='manual payment unavailable'; END IF;
   PERFORM public.command_payment_operation(p_changes||jsonb_build_object('operation','record_payment',
     'orderId',p_order,'method','cash'),md5(p_command_id::text||':payment')::uuid);
 ELSIF p_action='send_tickets' THEN
   v_message:=public.enqueue_order_email('ORDER_TICKETS',jsonb_build_object('order_id',p_order,'requested_by',auth.uid()),p_organization,p_occasion,v_unit,now(),'operator:'||p_command_id);
 END IF;
 v_data:=jsonb_build_object('orderId',p_order,'occasionId',p_occasion,'revision',public.operator_order_revision_internal_v1(p_order))
   ||CASE WHEN v_message IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('delivery','queued','messageId',v_message->'message_id') END;
 IF v_result ? 'mutation' THEN
   IF (v_result->>'code')::int<>200 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='cancellation rejected'; END IF;
   v_result:=jsonb_set(v_result,'{data}',v_data);
   v_result:=jsonb_set(v_result,'{mutation,commandId}',to_jsonb(p_command_id));v_result:=jsonb_set(v_result,'{mutation,receiptId}',to_jsonb(p_command_id));
   RETURN public.finish_client_mutation_v1(p_command_id,v_result,(v_result#>>'{mutation,commitId}')::uuid);
 END IF;
 IF p_action='send_tickets' THEN
   RETURN public.complete_client_mutation_outcome_v1(p_command_id,'unchanged',200,v_data);
 END IF;
 SELECT coalesce(array_agg(DISTINCT "user"),'{}') INTO v_users FROM public.occasion_users WHERE occasion=p_occasion;
 RETURN public.complete_private_inventory_mutation_v1(p_command_id,p_occasion,'orders.operator.'||p_action,
   jsonb_build_array(jsonb_build_object('entityType','order','entityId',p_order,'operation','update','safeLabel','Order management','changedFields',jsonb_build_array(p_action))),v_users,v_data);
END $$;
