-- Honor multi-choice registration groups without allocating additional tickets or seats.

-- SOURCE: eshop/product_selection_contract.sql
CREATE OR REPLACE FUNCTION public.combinable_registration_product_type_internal(p_form bigint,p_products bigint[])
RETURNS bigint LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH admission AS (
  SELECT p.id,p.product_type,p.occasion
  FROM unnest(p_products) selected(id)
  JOIN eshop.products p ON p.id=selected.id
  JOIN eshop.product_types pt ON pt.id=p.product_type AND pt.type='spot'
 ), choice AS (
  SELECT min(product_type) AS product_type,min(occasion) AS occasion
  FROM admission
  HAVING count(*)>1 AND count(*)=count(DISTINCT id)
    AND count(DISTINCT product_type)=1 AND count(DISTINCT occasion)=1
 )
 SELECT choice.product_type FROM choice
 JOIN public.forms f ON f.id=p_form AND f.occasion=choice.occasion AND f.blueprint IS NULL
 WHERE EXISTS(SELECT 1 FROM public.form_fields ff
   WHERE ff.form=f.id AND ff.type='product_type' AND ff.product_type=choice.product_type
     AND ff.is_ticket_field AND NOT ff.is_hidden AND ff.data->>'selection_type'='select_many')
   AND NOT EXISTS(SELECT 1 FROM admission a JOIN eshop.blueprint_area_bindings b ON b.product=a.id)
   AND NOT EXISTS(SELECT 1 FROM admission a JOIN eshop.spots s ON s.product=a.id AND s.blueprint IS NOT NULL);
$$;
REVOKE ALL ON FUNCTION public.combinable_registration_product_type_internal(bigint,bigint[]) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop/materialize_ticket_products_internal_v1.sql
-- Private product materializer. Callers normalize selection, lock capacity/products,
-- and determine ticket identity first. It never creates an order or a ticket.
CREATE OR REPLACE FUNCTION public.materialize_ticket_products_internal_v1(
 order_id bigint,form_id bigint,ticket_id bigint,ticket_data jsonb,spot_secret uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 is_editor boolean; occasion_id bigint; spot_data record; spot_product record; spot_id bigint;
 spot_product_id bigint; registration_product_type bigint;
 missing_required_product_field bigint;
 ticket_note text; product_id bigint; ordered_count bigint; field_item jsonb;
 products_array bigint[] := '{}'; product_data record; ticket_products jsonb;
 unit_row record; buyer_answers jsonb; order_product_ticket_id bigint; first_currency_code text; calculated_price numeric := 0;
 v_product_deposit numeric; v_total_deposit numeric := 0; now timestamptz := clock_timestamp();
BEGIN
 SELECT occasion INTO STRICT occasion_id FROM public.forms WHERE id=form_id;
 is_editor:=coalesce(public.can_write_orders(occasion_id),false);
 IF NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=order_id AND form=form_id AND occasion=occasion_id)
 OR NOT EXISTS(SELECT 1 FROM eshop.tickets WHERE id=ticket_id AND occasion=occasion_id AND state='ordered') THEN
  RAISE EXCEPTION 'TICKET_MATERIALIZATION_SCOPE_MISMATCH'; END IF;
            spot_data := NULL;
            spot_product_id := NULL;
            spot_id := NULL;
            ticket_note := NULL;

            IF ticket_data->>'spot' IS NOT NULL THEN
                SELECT s.* INTO spot_data
                FROM eshop.spots s
                JOIN public.forms f ON f.id=form_id AND f.blueprint=s.blueprint AND f.occasion=s.occasion
                JOIN eshop.blueprint_seat_bindings sb ON sb.spot=s.id AND sb.blueprint=f.blueprint
                WHERE s.id = (ticket_data->>'spot')::BIGINT
                  AND s.occasion = occasion_id;

                IF spot_data IS NULL THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1007, 'message', 'Invalid or unrelated spot')::TEXT;
                END IF;

                IF EXISTS(SELECT 1 FROM eshop.blueprint_seat_bindings b WHERE b.spot=spot_data.id AND b.blocked) OR spot_data.product IS NULL THEN
                    RAISE EXCEPTION 'BLUEPRINT_SEAT_UNAVAILABLE'; END IF;
                IF spot_data.order_product_ticket IS NOT NULL THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1008, 'message', 'Spot is already reserved or in use')::TEXT;
                END IF;

                spot_secret := (spot_secret::text)::UUID;
                IF (NOT coalesce(is_editor,false) AND
                     (spot_secret IS NULL OR spot_data.secret IS NULL
                      OR spot_data.secret IS DISTINCT FROM spot_secret
                      OR spot_data.secret_expiration_time IS NULL
                      OR spot_data.secret_expiration_time <= clock_timestamp()))
                   OR (coalesce(is_editor,false) AND spot_data.secret IS NOT NULL
                       AND spot_data.secret_expiration_time > clock_timestamp()
                       AND spot_data.secret IS DISTINCT FROM spot_secret) THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1009, 'message', 'Invalid secret for spot')::TEXT;
                END IF;

                spot_id := spot_data.id;

                SELECT i.*, it.type, it.title as type_title, spot_data.title as spot_title
                INTO spot_product
                FROM eshop.products i
                LEFT JOIN eshop.product_types it ON i.product_type = it.id
                WHERE i.id = spot_data.product;
                spot_product_id := spot_product.id;
            END IF;

            products_array := '{}';
            IF ticket_data ? 'fields' THEN
                FOR field_item IN SELECT * FROM JSONB_ARRAY_ELEMENTS(ticket_data->'fields')
                LOOP
                    IF field_item ? 'note' THEN
                        ticket_note := field_item->>'note';
                    END IF;
                    IF field_item ? 'product_type' THEN
                        products_array := products_array || ((field_item->>'product_type')::BIGINT);
                    END IF;
                END LOOP;
            END IF;

            ticket_products := '[]'::JSONB;

            IF spot_id IS NOT NULL THEN
                IF NOT EXISTS(SELECT 1 FROM eshop.products p JOIN eshop.product_types pt ON pt.id=p.product_type
                  WHERE p.id=spot_product_id AND p.occasion=occasion_id AND pt.occasion=occasion_id AND pt.type='spot') THEN
                    RAISE EXCEPTION 'ADMISSION_SOURCE_REQUIRES_SEATING';
                END IF;
                products_array := products_array || spot_product_id;
            END IF;

            IF spot_id IS NULL THEN
                registration_product_type := public.combinable_registration_product_type_internal(form_id,products_array);
            END IF;
            IF registration_product_type IS NULL THEN
                BEGIN
                    PERFORM public.assert_single_ticket_admission_internal(products_array);
                EXCEPTION WHEN raise_exception THEN
                    IF SQLERRM<>'ADMISSION_MULTIPLE_PRODUCTS' THEN RAISE; END IF;
                    RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode',SQLERRM)::text;
                END;
            END IF;

            FOR unit_row IN
              SELECT * FROM public.product_selection_units_internal(ticket_data)
              UNION ALL SELECT spot_product_id,ticket_data->'spot_customization',9223372036854775807::bigint,1 WHERE spot_id IS NOT NULL
              ORDER BY selection_index,unit_index
            LOOP
                product_id:=unit_row.product_id;

                IF product_id IS NULL THEN
                    CONTINUE;
                END IF;

                SELECT i.*, it.type, it.title AS type_title, '' AS spot_title
                INTO product_data
                FROM eshop.products i
                LEFT JOIN eshop.product_types it ON i.product_type = it.id
                WHERE i.id = product_id
                  AND it.occasion = occasion_id;

                IF product_data.id IS NOT NULL AND product_id IS DISTINCT FROM spot_product_id AND NOT EXISTS(SELECT 1 FROM public.form_fields ff
                  WHERE ff.form=form_id AND ff.product_type=product_data.product_type AND NOT ff.is_hidden)
                  AND NOT EXISTS(SELECT 1 FROM public.blueprint_form_products_internal(form_id) offered
                    WHERE offered.product=product_data.id AND offered.has_capacity) THEN
                  RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_SCOPE_MISMATCH','productId',product_id)::text;
                END IF;
                IF product_data IS NULL THEN
                    RAISE EXCEPTION '%',
                        jsonb_build_object(
                            'code', 1011,
                            'message', 'Product not found or not part of occasion',
                            'details', product_id
                        )::text;
                END IF;

                PERFORM public.assert_admission_seating_internal(form_id,product_id,spot_id);

                IF COALESCE(product_data.maximum, 0) > 0 THEN
                    SELECT COUNT(*) INTO ordered_count
                    FROM eshop.order_product_ticket
                    WHERE product = product_id;
                    IF ordered_count + 1 > product_data.maximum THEN
                        RAISE EXCEPTION '%', JSONB_BUILD_OBJECT(
                            'code', 1017,
                            'errorCode','PRODUCT_CAPACITY_EXCEEDED',
                            'message', 'Product is overbooked',
                            'product', jsonb_strip_nulls(JSONB_BUILD_OBJECT(
                                'id', product_data.id,
                                'title', product_data.title,
                                'price', product_data.price,
                                'type', product_data.type,
                                'currency_code', product_data.currency_code
                            ))
                        )::TEXT;
                    END IF;
                END IF;

                IF product_data.type = 'spot' AND spot_product_id IS NULL THEN
                    spot_product := product_data;
                    spot_product_id := product_data.id;
                END IF;

                IF product_data.is_hidden THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT(
                        'code', 1012,
                        'message', 'Selected product is hidden and cannot be ordered',
                        'id', product_id
                    )::TEXT;
                END IF;

                IF first_currency_code IS NULL THEN
                    first_currency_code := product_data.currency_code;
                ELSE
                    IF product_data.currency_code IS DISTINCT FROM first_currency_code THEN
                        RAISE EXCEPTION '%', JSONB_BUILD_OBJECT(
                            'code', 1014,
                            'message', 'Products in the order must have the same currency',
                            'expected_currency', first_currency_code,
                            'actual_currency', product_data.currency_code
                        )::TEXT;
                    END IF;
                END IF;

                buyer_answers:=public.product_buyer_answers_internal(product_id,product_data.buyer_fields,unit_row.customization);
                INSERT INTO eshop.order_product_ticket ("order", product, ticket,base_price,net_price)
                VALUES (order_id, product_id, ticket_id,product_data.price,product_data.price)
                RETURNING id INTO order_product_ticket_id;

                -- Build the product details for the ticket
                DECLARE
                    v_spot_title TEXT := NULL;
                    v_spot_description TEXT := NULL;
                BEGIN
                    -- Safe extraction of spot details
                    IF spot_id IS NOT NULL AND spot_product_id IS NOT NULL THEN
                         -- Only access fields if we have a spot_id (implies spot_product is fully set from spot lookup)
                         -- AND product_id matches.
                         IF product_id = spot_product_id THEN
                             v_spot_title := spot_product.spot_title;
                             v_spot_description := spot_product.description;
                         END IF;
                    END IF;

                    ticket_products := ticket_products || jsonb_strip_nulls(JSONB_BUILD_OBJECT(
                        'id', product_id,
                        'order_product_ticket_id',order_product_ticket_id,
                        'buyer_fields',nullif(product_data.buyer_fields,'[]'),
                        'buyer_answers',nullif(buyer_answers,'[]'),
                        'base_price',product_data.price,'discount_amount',0,
                        'title', product_data.title,
                        'type', product_data.type,
                        'registration_combination', CASE WHEN product_data.product_type=registration_product_type THEN true END,
                        'type_title', product_data.type_title,
                        'price', product_data.price,
                        'currency_code', product_data.currency_code,
                        'spot_title', v_spot_title,
                        'description', v_spot_description,
                        'data', product_data.data
                    ));
                END;

                -- Accumulate the product price into the order total
                calculated_price := calculated_price + COALESCE(product_data.price, 0)::NUMERIC(10,2);

                -- Accumulate the product deposit into the order deposit total
                v_product_deposit := COALESCE((product_data.data->'deposit'->>'amount')::NUMERIC, 0);
                IF v_product_deposit > COALESCE(product_data.price, 0) THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT(
                        'code', 1016,
                        'message', 'Deposit amount cannot exceed product price',
                        'product_id', product_id,
                        'deposit', v_product_deposit,
                        'price', product_data.price
                    )::TEXT;
                END IF;
                v_total_deposit := v_total_deposit + v_product_deposit;

                -- For the spot product, link the generated order product ticket id to the spot record
                IF spot_id IS NOT NULL THEN
                    IF product_id = spot_product_id THEN
                        UPDATE eshop.spots
                        SET order_product_ticket = order_product_ticket_id, secret = NULL, secret_expiration_time = NULL, updated_at = now
                        WHERE id = spot_id;
                    END IF;
                END IF;
            END LOOP;

            -- Active seat sales still require an actual admission entitlement.
            -- Hiding ticket issuance cannot turn an auxiliary fee into a
            -- seatless admission behind the published/legacy seating plan.
            IF spot_product_id IS NULL AND EXISTS(
                SELECT 1 FROM public.forms f JOIN public.occasions o ON o.id=f.occasion
                WHERE f.id=form_id AND f.blueprint IS NOT NULL
                  AND jsonb_path_exists(o.features, '$[*] ? (@.code == "blueprint" && @.is_enabled == true)')
            ) THEN
                RAISE EXCEPTION '%',jsonb_build_object('code',409,
                  'errorCode','ADMISSION_SOURCE_REQUIRES_SEATING')::text;
            END IF;

            PERFORM public.assert_ticket_required_products_internal(form_id,products_array);

 RETURN jsonb_build_object('products',ticket_products,'price',calculated_price,
  'deposit',v_total_deposit,'currency_code',first_currency_code,'spot',spot_id,'note',ticket_note);
END $$;
REVOKE ALL ON FUNCTION public.materialize_ticket_products_internal_v1(bigint,bigint,bigint,jsonb,uuid)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_orders/ticket_admission_integrity.sql
CREATE OR REPLACE FUNCTION public.ticket_admission_integrity_internal(
  p_order bigint, p_ticket bigint
)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH scope AS (
   SELECT o.id, o.occasion, o.data, t.occasion AS ticket_occasion
   FROM eshop.orders o CROSS JOIN eshop.tickets t WHERE o.id=p_order AND t.id=p_ticket
 ), links AS (
   SELECT x.id, x.product, x."order", p.occasion, pt.type, pt.occasion AS type_occasion
   FROM eshop.order_product_ticket x
   LEFT JOIN eshop.products p ON p.id=x.product
   LEFT JOIN eshop.product_types pt ON pt.id=p.product_type WHERE x.ticket=p_ticket
 ), linked AS (
   SELECT coalesce(array_agg(product ORDER BY product) FILTER (WHERE type='spot'),'{}') AS ids,
     coalesce(bool_or(l."order"<>s.id OR (l.type='spot' AND
       (l.occasion IS DISTINCT FROM s.occasion OR l.type_occasion IS DISTINCT FROM s.occasion))
       OR (l.type IS DISTINCT FROM 'spot' AND EXISTS (
         SELECT 1 FROM eshop.spots sp WHERE sp.order_product_ticket=l.id AND sp.blueprint IS NOT NULL))),false) AS invalid
   FROM links l CROSS JOIN scope s
 ), ticket_snapshot AS (
   SELECT t FROM scope s CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(s.data->'tickets')='array' THEN s.data->'tickets' ELSE '[]' END) t
   WHERE t->>'id'=p_ticket::text
 ), snapshot AS (
   SELECT coalesce(array_agg(p.id ORDER BY p.id),'{}') AS ids,
     count(DISTINCT pt.id)=1 AND coalesce(bool_and(j->'registration_combination' IS NOT DISTINCT FROM 'true'::jsonb),false) AS combination,
     coalesce(bool_or(pt.type IS DISTINCT FROM 'spot' OR
       (j ? 'order_product_ticket_id' AND NOT EXISTS (
         SELECT 1 FROM links l WHERE l.product=p.id AND l.id::text=j->>'order_product_ticket_id'))),false) AS invalid
   FROM ticket_snapshot ts CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(ts.t->'products')='array' THEN ts.t->'products' ELSE '[]' END) j
   LEFT JOIN eshop.products p ON p.id::text=j->>'id'
   LEFT JOIN eshop.product_types pt ON pt.id=p.product_type
   WHERE pt.type='spot' OR j->>'type'='spot'
 ), combination AS (
   SELECT cardinality(linked.ids)>1 AND snapshot.combination
       AND linked.ids=snapshot.ids AND NOT linked.invalid AND NOT snapshot.invalid
       AND cardinality(linked.ids)=(SELECT count(DISTINCT id) FROM unnest(linked.ids) id)
       AND NOT EXISTS(SELECT 1 FROM links l JOIN eshop.spots sp ON sp.order_product_ticket=l.id WHERE sp.blueprint IS NOT NULL) AS valid
   FROM linked CROSS JOIN snapshot
 )
 SELECT jsonb_build_object('productIds',linked.ids,
   'spotCount',greatest(cardinality(linked.ids),cardinality(snapshot.ids)),
   'reason',CASE WHEN s.occasion IS DISTINCT FROM s.ticket_occasion
     OR linked.invalid OR snapshot.invalid OR (SELECT count(*) FROM ticket_snapshot)<>1
     OR linked.ids IS DISTINCT FROM snapshot.ids OR (cardinality(linked.ids)>1 AND NOT combination.valid)
     OR EXISTS(SELECT 1 FROM links l JOIN eshop.spots sp ON sp.order_product_ticket=l.id
       WHERE l.type='spot' AND sp.blueprint IS NOT NULL GROUP BY l.id
       HAVING count(*)>1 OR bool_or(sp.product IS DISTINCT FROM l.product OR sp.occasion IS DISTINCT FROM s.occasion))
     THEN 'ADMISSION_DATA_AMBIGUOUS' END)
   || CASE WHEN combination.valid THEN '{"registrationCombination":true}'::jsonb ELSE '{}'::jsonb END
 FROM scope s CROSS JOIN linked CROSS JOIN snapshot CROSS JOIN combination
$$;
REVOKE ALL ON FUNCTION public.ticket_admission_integrity_internal(bigint,bigint)
  FROM PUBLIC,anon,authenticated,service_role;
