CREATE OR REPLACE FUNCTION public.update_ticket_products_wsv2(
  p_ticket_id    bigint,
  p_products     jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions AS
$$
DECLARE
  v_order_id         bigint;
  v_occasion_id      bigint;
  v_payment_info_id  bigint;
  v_currency_code    char(3);
  v_state            text;
  v_old_data         jsonb;
  v_new_data         jsonb;
  v_sum_old          numeric := 0;
  v_sum_new          numeric := 0;
  v_diff             numeric;
  v_products_json    jsonb;
  v_old_products     jsonb;
  added_ids          bigint[]:='{}';
  kept_ids           bigint[]:='{}';
  request_item       jsonb;
  old_item           jsonb;
  new_item           jsonb;
  catalog            record;
  existing_ids       bigint[];
  item_id            bigint;
  requested_units    integer;
  unit               integer;
  extra_units        integer:=0;
  normalized_answers jsonb;
  v_price            numeric;
  v_reconciliation   jsonb;
  v_occasion_features jsonb;
  v_form_settings     jsonb;
  v_admission jsonb;
  v_requested_admission jsonb;
BEGIN
  PERFORM public.lock_blueprint_scope_internal(ARRAY(SELECT occasion FROM eshop.tickets WHERE id=p_ticket_id));
  PERFORM public.lock_order_capacity_scope_internal(ARRAY(SELECT DISTINCT "order" FROM eshop.order_product_ticket WHERE ticket=p_ticket_id));
  /* 0) Lookup & permission */
  SELECT opt."order", o.occasion, o.payment_info, o.currency_code, o.data, o.state, occ.features
    INTO v_order_id, v_occasion_id, v_payment_info_id, v_currency_code, v_old_data, v_state, v_occasion_features
  FROM eshop.order_product_ticket AS opt
  JOIN eshop.orders              AS o   ON o.id = opt."order"
  JOIN public.occasions          AS occ ON occ.id = o.occasion
  WHERE opt.ticket = p_ticket_id
  LIMIT 1 FOR UPDATE OF o;

  IF NOT FOUND THEN
    RAISE EXCEPTION '%', jsonb_build_object('code', 404, 'message', 'Ticket not linked to any order')::text;
  END IF;

  IF NOT public.can_write_orders(v_occasion_id) THEN
    RAISE EXCEPTION '%', jsonb_build_object('code', 403, 'message', 'Not authorized')::text;
  END IF;

  PERFORM public.check_ticket_is_mutable(p_ticket_id);
  IF EXISTS(SELECT 1 FROM eshop.tickets WHERE id=p_ticket_id AND state='used') THEN
    RAISE EXCEPTION 'USED_TICKET_PROTECTED';
  END IF;
  PERFORM public.assert_order_discount_unchanged_internal(v_order_id);
  PERFORM public.check_batch_ticket_print_immutable_internal(ARRAY[p_ticket_id]);
  IF EXISTS(SELECT 1 FROM eshop.payment_info WHERE id=v_payment_info_id AND public.payment_method_is_online_internal(payment_method)) THEN
    RAISE EXCEPTION 'STRIPE_ORDER_PRICE_IMMUTABLE'; END IF;

  IF jsonb_typeof(p_products) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'PRODUCT_SCOPE_MISMATCH';
  END IF;
  PERFORM public.lock_ticket_order_products_internal(v_order_id,
    jsonb_build_object('ticket',jsonb_build_array(jsonb_build_object('fields',(
      SELECT coalesce(jsonb_agg(jsonb_build_object('product_type',p.id)),'[]')
      FROM jsonb_array_elements(p_products) x
      JOIN eshop.products p ON p.id=(x->>'id')::bigint AND p.occasion=v_occasion_id
    )))));

  v_admission := public.ticket_admission_integrity_internal(v_order_id,p_ticket_id);
  IF v_admission->>'reason' IS NOT NULL THEN
    RAISE EXCEPTION 'ADMISSION_DATA_AMBIGUOUS';
  END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_products) x
    LEFT JOIN eshop.products p ON p.id=(x->>'id')::bigint AND p.occasion=v_occasion_id
    LEFT JOIN eshop.product_types pt ON pt.id=p.product_type AND pt.occasion=v_occasion_id
    WHERE p.id IS NULL OR pt.id IS NULL OR x->>'price' IS NULL
  ) THEN
    RAISE EXCEPTION 'PRODUCT_SCOPE_MISMATCH';
  END IF;
  SELECT coalesce(jsonb_agg(p.id ORDER BY p.id),'[]') INTO v_requested_admission
  FROM jsonb_array_elements(p_products) x
  JOIN eshop.products p ON p.id=(x->>'id')::bigint AND p.occasion=v_occasion_id
  JOIN eshop.product_types pt ON pt.id=p.product_type AND pt.occasion=v_occasion_id
  WHERE pt.type='spot';
  IF v_requested_admission IS DISTINCT FROM v_admission->'productIds' THEN
    RAISE EXCEPTION 'ADMISSION_CHANGE_REQUIRES_COMMAND';
  END IF;

  -- Removing every product would sever the application from its order
  -- while leaving an active contribution payable. Cancellation owns removal.
  IF p_products='[]'::jsonb AND v_old_data ? 'contribution' THEN
    RAISE EXCEPTION 'PRODUCT_QUANTITY_INVALID';
  END IF;

  /* Check for negative prices in the input */
  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_products) AS p
    WHERE (p.value->>'price')::numeric < 0
  ) THEN
    RAISE EXCEPTION '%', jsonb_build_object('code', 400, 'message', 'Product prices cannot be negative.')::text;
  END IF;

  SELECT coalesce(t->'products','[]') INTO STRICT v_old_products
   FROM jsonb_array_elements(v_old_data->'tickets') t WHERE t->>'id'=p_ticket_id::text;
  SELECT coalesce(sum((i->>'price')::numeric),0) INTO v_sum_old FROM jsonb_array_elements(v_old_products) i;
  v_products_json:='[]';

  -- Validate and retain exact old units before touching their allocations.
  -- An omitted item identity is supported only for an unambiguous legacy row.
  FOR request_item IN SELECT value FROM jsonb_array_elements(p_products) LOOP
    SELECT p.*,pt.type AS type_code,pt.title AS type_title INTO STRICT catalog FROM eshop.products p
     JOIN eshop.product_types pt ON pt.id=p.product_type WHERE p.id=(request_item->>'id')::bigint AND p.occasion=v_occasion_id;
    SELECT coalesce(array_agg(id ORDER BY id),'{}') INTO existing_ids FROM eshop.order_product_ticket
     WHERE "order"=v_order_id AND ticket=p_ticket_id AND product=catalog.id;
    item_id:=NULL;
    IF request_item ? 'order_product_ticket_id' THEN
      item_id:=(request_item->>'order_product_ticket_id')::bigint;
      IF item_id IS NULL OR NOT item_id=ANY(existing_ids) OR request_item ?| ARRAY['quantity','customization'] THEN
        RAISE EXCEPTION 'ORDER_PRODUCT_UNIT_MISMATCH'; END IF;
    ELSIF NOT (request_item ?| ARRAY['quantity','customization']) THEN
      IF cardinality(existing_ids)>1 THEN RAISE EXCEPTION 'ORDER_PRODUCT_UNIT_ID_REQUIRED'; END IF;
      item_id:=existing_ids[1];
    END IF;
    requested_units:=public.checked_product_quantity_internal(catalog.id,request_item->'quantity');
    extra_units:=extra_units+requested_units-1;
    IF extra_units>20 THEN RAISE EXCEPTION 'ORDER_PRODUCT_QUANTITY_LIMIT'; END IF;
    IF item_id IS NOT NULL THEN
      IF item_id=ANY(kept_ids) THEN RAISE EXCEPTION 'ORDER_PRODUCT_UNIT_MISMATCH'; END IF;
      SELECT value INTO STRICT old_item FROM jsonb_array_elements(v_old_products)
       WHERE value->>'id'=catalog.id::text AND (value->>'order_product_ticket_id'=item_id::text
         OR (NOT value ? 'order_product_ticket_id' AND cardinality(existing_ids)=1));
      new_item:=old_item;
    ELSE
      normalized_answers:=public.product_buyer_answers_internal(catalog.id,catalog.buyer_fields,request_item->'customization');
      old_item:='{}';
      new_item:=jsonb_strip_nulls(jsonb_build_object('id',catalog.id,'type',catalog.type_code,
       'title',catalog.title,'type_title',catalog.type_title,'currency_code',catalog.currency_code,'buyer_fields',nullif(catalog.buyer_fields,'[]'),
       'buyer_answers',nullif(normalized_answers,'[]')));
    END IF;
    new_item:=new_item||jsonb_build_object('price',(request_item->>'price')::numeric);
    IF (old_item->>'price')::numeric IS DISTINCT FROM (request_item->>'price')::numeric THEN
      new_item:=new_item||jsonb_build_object('base_price',(request_item->>'price')::numeric,'discount_amount',0);
    END IF;
    FOR unit IN 1..requested_units LOOP
      IF item_id IS NULL THEN
        INSERT INTO eshop.order_product_ticket("order",ticket,product,base_price,net_price)
          VALUES(v_order_id,p_ticket_id,catalog.id,(request_item->>'price')::numeric,(request_item->>'price')::numeric)
          RETURNING id INTO item_id;
        added_ids:=array_append(added_ids,item_id);
      END IF;
      kept_ids:=array_append(kept_ids,item_id);
      v_products_json:=v_products_json||jsonb_build_array(new_item||jsonb_build_object('order_product_ticket_id',item_id));
      v_sum_new:=v_sum_new+(request_item->>'price')::numeric;
      item_id:=NULL;
    END LOOP;
  END LOOP;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(v_products_json) i JOIN eshop.products p ON p.id=(i->>'id')::bigint
     GROUP BY p.id,p.max_per_participant,p.product_type HAVING count(*)>1 AND
       bool_or((i->>'order_product_ticket_id')::bigint=ANY(added_ids)) AND
       (count(*)>p.max_per_participant OR NOT public.product_allows_quantity_internal(p.id,p.product_type))) THEN
    RAISE EXCEPTION 'PRODUCT_QUANTITY_INVALID'; END IF;
  IF EXISTS(SELECT 1 FROM eshop.products p WHERE p.maximum>0 AND EXISTS(
      SELECT 1 FROM eshop.order_product_ticket i WHERE i.id=ANY(added_ids) AND i.product=p.id)
    AND (SELECT count(*) FROM eshop.order_product_ticket i WHERE i.product=p.id
       AND (i.ticket IS DISTINCT FROM p_ticket_id OR i.id=ANY(kept_ids)))>p.maximum) THEN
    RAISE EXCEPTION 'PRODUCT_CAPACITY_EXCEEDED'; END IF;

  IF NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE ticket=p_ticket_id AND NOT id=ANY(kept_ids))
    AND (SELECT jsonb_agg(i ORDER BY i->>'order_product_ticket_id') FROM jsonb_array_elements(v_products_json) i)
      IS NOT DISTINCT FROM (SELECT jsonb_agg(i ORDER BY i->>'order_product_ticket_id') FROM jsonb_array_elements(v_old_products) i) THEN
    RETURN jsonb_build_object('code',200,'data',v_old_data,'message','No changes detected.');
  END IF;

  /* 3) rewrite just that ticket’s products array in orders.data */
  SELECT jsonb_set(
    v_old_data,
    '{tickets}',
    (
      SELECT jsonb_agg(
        CASE WHEN (tckt->>'id')::bigint = p_ticket_id
             THEN jsonb_set(tckt, '{products}', v_products_json)
             ELSE tckt
        END
      )
      FROM jsonb_array_elements(v_old_data->'tickets') AS tckt
    )
  ) INTO v_new_data;

  UPDATE eshop.orders
     SET data = v_new_data
   WHERE id = v_order_id;

  /* Update the ticket timestamp */
  UPDATE eshop.tickets
     SET updated_at = now()
   WHERE id = p_ticket_id;

  UPDATE eshop.order_product_ticket x SET base_price=(i->>'price')::numeric, net_price=(i->>'price')::numeric
    FROM jsonb_array_elements(v_products_json) i
    WHERE x.id=(i->>'order_product_ticket_id')::bigint AND x."order"=v_order_id AND x.ticket=p_ticket_id
      AND x.net_price IS DISTINCT FROM (i->>'price')::numeric;
  UPDATE eshop.spots s SET order_product_ticket=NULL WHERE s.order_product_ticket IN (
    SELECT id FROM eshop.order_product_ticket WHERE ticket=p_ticket_id AND "order"=v_order_id AND NOT id=ANY(kept_ids));
  DELETE FROM eshop.order_product_ticket WHERE ticket=p_ticket_id AND "order"=v_order_id AND NOT id=ANY(kept_ids);

  /* 5) adjust payment_info.amount and order.price by the delta */
  v_diff := v_sum_new - v_sum_old;
  IF v_diff <> 0 THEN
      UPDATE eshop.payment_info
         SET amount = amount + v_diff
       WHERE id = v_payment_info_id;
      UPDATE eshop.orders
         SET price      = COALESCE(price,0) + v_diff,
             updated_at = now()
       WHERE id = v_order_id;
  END IF;

  /* 5a) the shared owner decides eligibility and owns one invalidation. */
  v_reconciliation := public.reconcile_order_payment_internal_v1(v_order_id,'product_edit');
  SELECT price INTO v_price FROM eshop.orders WHERE id=v_order_id;

  PERFORM public.refresh_order_payment_deadline_internal(v_order_id);

  PERFORM public.apply_allocations(v_order_id);

  /* 6) append history */
  INSERT INTO eshop.orders_history("order", data, state, price, currency_code)
  VALUES (
    v_order_id,
    v_new_data,
    v_reconciliation->>'final_state',
    (SELECT price FROM eshop.orders WHERE id = v_order_id),
    v_currency_code
  );

  PERFORM public.enqueue_ticket_wallet_internal(ARRAY[p_ticket_id]);
  RETURN jsonb_build_object('code',200,'data',v_new_data);
END;
$$;

-- The receipted Client Sync command must use the same payment and email
-- transition as the legacy RPC, rather than its pre-email-cutover copy.
CREATE OR REPLACE FUNCTION public.update_ticket_products_internal_v1(
  p_ticket_id bigint, p_products jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, extensions AS $$
BEGIN
  RETURN public.update_ticket_products_wsv2(p_ticket_id, p_products);
END;
$$;
REVOKE ALL ON FUNCTION public.update_ticket_products_internal_v1(bigint,jsonb)
  FROM PUBLIC, anon, authenticated;
