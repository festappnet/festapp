-- Cap a discounted item's checkout deposit at its final price.

-- SOURCE: eshop_discounts/calculation.sql
-- Pure decimal owner. The input order is the normalized ticket/product order.
CREATE OR REPLACE FUNCTION public.calculate_order_discount_internal(p_lines jsonb,p_kind text,p_value numeric,p_digits integer)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE eligible numeric; target numeric; scale numeric:=power(10,p_digits); result jsonb;
BEGIN
 IF p_digits NOT BETWEEN 0 AND 2 OR p_kind NOT IN ('percent','fixed') OR p_value IS NULL OR p_value<=0
  OR p_value::text IN ('NaN','Infinity','-Infinity') OR (p_kind='percent' AND (p_value>10000 OR p_value<>trunc(p_value)))
  OR (p_kind='fixed' AND p_value<>round(p_value,p_digits)) OR jsonb_typeof(p_lines) IS DISTINCT FROM 'array'
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_lines) l WHERE l->>'base' IS NULL OR (l->>'base')::numeric::text IN ('NaN','Infinity','-Infinity') OR (l->>'base')::numeric<0
   OR (l->>'base')::numeric<>round((l->>'base')::numeric,p_digits)) THEN RAISE EXCEPTION 'DISCOUNT_INVALID'; END IF;
 SELECT coalesce(sum((l->>'base')::numeric) FILTER(WHERE l->'eligible'='true'::jsonb),0) INTO eligible FROM jsonb_array_elements(p_lines) l;
 IF eligible<=0 THEN RAISE EXCEPTION 'DISCOUNT_PRODUCT_SCOPE'; END IF;
 target:=least(eligible,CASE WHEN p_kind='percent' THEN round(eligible*p_value/10000,p_digits) ELSE p_value END)*scale;
 IF target<=0 THEN RAISE EXCEPTION 'DISCOUNT_INVALID'; END IF;
 WITH source AS (SELECT l,n,(l->>'base')::numeric base,CASE WHEN l->'eligible'='true'::jsonb THEN (l->>'base')::numeric*target/eligible ELSE 0 END exact
  FROM jsonb_array_elements(p_lines) WITH ORDINALITY s(l,n)),
 ranked AS (SELECT *,floor(exact) units,row_number() OVER(ORDER BY exact-floor(exact) DESC,n) rank,
  target-sum(floor(exact)) OVER() remaining FROM source),
 allocated AS (SELECT *, (units+CASE WHEN rank<=remaining THEN 1 ELSE 0 END)/scale discount FROM ranked)
 SELECT jsonb_build_object('base',sum(base),'discount',sum(discount),'net',sum(base-discount),
  'deposit',sum(least(coalesce((l->>'deposit')::numeric,0),base-discount)),'lines',
  jsonb_agg(l||jsonb_build_object('discount',discount,'net',base-discount) ORDER BY n)) INTO result FROM allocated;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.calculate_order_discount_internal(jsonb,text,numeric,integer) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_discounts/quote.sql
-- Private quote and commit share scope, prices, normalization and allocation.
-- The existing occasion blueprint fence also fences every feature writer.
CREATE OR REPLACE FUNCTION public.order_discount_quote_internal(p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE f public.forms; c eshop.discount_codes; lines jsonb; result jsonb; currency text; digits integer; policy jsonb;
BEGIN
 IF p_input IS NULL OR octet_length(p_input::text)>1048576 OR jsonb_typeof(p_input->'ticket') IS DISTINCT FROM 'array'
  OR jsonb_array_length(p_input->'ticket') NOT BETWEEN 1 AND public.ticket_order_limit()
  OR coalesce(length(p_input#>>'{discount,code}'),0) NOT BETWEEN 4 AND 64
  OR coalesce(btrim(p_input#>>'{discount,code}'),'') COLLATE "C" !~ '^[A-Za-z0-9-]{4,32}$' THEN RAISE EXCEPTION 'DISCOUNT_INVALID'; END IF;
 SELECT * INTO f FROM public.forms WHERE key=(p_input->>'form')::uuid;
 IF f.id IS NULL THEN RAISE EXCEPTION 'DISCOUNT_INVALID'; END IF;
 p_input:=jsonb_set(p_input,'{ticket}',public.normalize_form_ticket_answers_internal(f.id,p_input->'ticket'));
 PERFORM public.lock_blueprint_scope_internal(ARRAY[f.occasion]);
 PERFORM public.payment_policy_fence_internal((SELECT organization FROM public.occasions WHERE id=f.occasion));
 SELECT jsonb_build_object('features',o.features,'updatedAt',o.updated_at,'aggregateVersion',(SELECT version FROM public.client_aggregate_versions v WHERE v.aggregate_type='occasion' AND v.scope_type='occasion' AND v.scope_id=o.id AND v.aggregate_id=o.id::text)) INTO policy FROM public.occasions o WHERE id=f.occasion;
 IF NOT coalesce(jsonb_path_exists(policy->'features','$[*] ? (@.code == "discount_codes" && @.is_enabled == true)'),false) THEN RAISE EXCEPTION 'DISCOUNT_FEATURE_OFF'; END IF;
 SELECT * INTO c FROM eshop.discount_codes WHERE occasion=f.occasion AND normalized_code=upper(btrim(p_input#>>'{discount,code}') COLLATE "C") FOR UPDATE;
 IF c.id IS NULL THEN RAISE EXCEPTION 'DISCOUNT_INVALID'; END IF;
 IF NOT c.is_active THEN RAISE EXCEPTION 'DISCOUNT_INACTIVE'; END IF;
 IF (c.valid_from IS NOT NULL AND clock_timestamp()<c.valid_from) OR (c.valid_until IS NOT NULL AND clock_timestamp()>=c.valid_until) THEN RAISE EXCEPTION 'DISCOUNT_OUTSIDE_VALIDITY'; END IF;
 IF cardinality(c.form_ids)>0 AND NOT f.id=ANY(c.form_ids) THEN RAISE EXCEPTION 'DISCOUNT_FORM_SCOPE'; END IF;
 IF c.usage_limit IS NOT NULL AND (SELECT count(*) FROM eshop.order_discounts WHERE code_id=c.id)>=c.usage_limit THEN RAISE EXCEPTION 'DISCOUNT_EXHAUSTED'; END IF;
 WITH tickets AS (SELECT t,n FROM jsonb_array_elements(public.normalize_form_ticket_answers_internal(f.id,p_input->'ticket')) WITH ORDINALITY s(t,n)),
 selection AS (
  SELECT n,m,unit,p.id,p.title,p.price,p.currency_code,coalesce((p.data#>>'{deposit,amount}')::numeric,0) deposit,p.product_type,p.is_hidden
  FROM tickets CROSS JOIN LATERAL public.product_selection_units_internal(t) a(selected,customization,m,unit)
   JOIN eshop.products p ON p.id=selected
  UNION ALL SELECT n,2147483647,1,p.id,p.title,p.price,p.currency_code,coalesce((p.data#>>'{deposit,amount}')::numeric,0),p.product_type,p.is_hidden
  FROM tickets JOIN eshop.spots s ON s.id=(t->>'spot')::bigint JOIN eshop.products p ON p.id=s.product
  WHERE s.blueprint=f.blueprint),
 scoped AS (SELECT s.*,p.occasion FROM selection s JOIN eshop.product_types p ON p.id=s.product_type)
 SELECT jsonb_agg(jsonb_build_object('productId',id,'title',title,'base',price,'currency',currency_code,'deposit',deposit,
  'eligible',price>0 AND (cardinality(c.product_ids)=0 OR id=ANY(c.product_ids))) ORDER BY n,m,unit),min(currency_code)
 INTO lines,currency FROM scoped WHERE occasion=f.occasion AND NOT is_hidden AND
 (EXISTS(SELECT 1 FROM public.form_fields ff WHERE ff.form=f.id AND ff.product_type=scoped.product_type AND NOT ff.is_hidden)
  OR EXISTS(SELECT 1 FROM public.blueprint_form_products_internal(f.id) b WHERE b.product=scoped.id AND b.has_capacity));
 IF lines IS NULL OR currency IS NULL OR currency COLLATE "C" !~ '^[A-Z]{3}$' OR EXISTS(SELECT 1 FROM jsonb_array_elements(lines) l WHERE l->>'currency' IS DISTINCT FROM currency)
 THEN RAISE EXCEPTION 'DISCOUNT_INVALID'; END IF;
 IF c.kind='fixed' AND c.currency_code IS DISTINCT FROM currency THEN RAISE EXCEPTION 'DISCOUNT_CURRENCY_MISMATCH'; END IF;
 digits:=CASE WHEN currency IN ('JPY','KRW','VND','CLP','ISK','BIF','DJF','GNF','KMF','PYG','RWF','UGX','VUV','XAF','XOF','XPF') THEN 0 ELSE 2 END;
 result:=public.calculate_order_discount_internal(lines,c.kind,c.value,digits)||jsonb_build_object('currency',currency,'code',c.normalized_code,'codeId',c.id,'revision',c.revision);
 -- The deposit is derived from the fingerprinted lines. Keep existing fingerprints valid.
 RETURN result||jsonb_build_object('fingerprint',encode(extensions.digest(convert_to(jsonb_build_object('quote',result-'deposit','policy',policy,'form',f.id,'selection',public.without_product_customization_internal(p_input->'ticket'))::text,'UTF8'),'sha256'),'hex'));
END $$;
-- Public analytics groups by the immutable coupon identity, without exposing
-- either the redeemable text or the internal discount table ID.
CREATE OR REPLACE FUNCTION public.order_discount_analytics_coupon_internal(p_code_id bigint)
RETURNS text LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog,extensions AS $$
 SELECT 'DISCOUNT-' || upper(left(encode(extensions.digest('festapp:discount-coupon:' || p_code_id::text,'sha256'),'hex'),32))
$$;
REVOKE ALL ON FUNCTION public.order_discount_analytics_coupon_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.quote_order_discount(p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE f public.forms; un bigint; org bigint; result jsonb;
BEGIN
 IF p_input IS NULL OR octet_length(p_input::text)>1048576 THEN RETURN jsonb_build_object('code',400,'errorCode','DISCOUNT_INVALID'); END IF;
 SELECT * INTO f FROM public.forms WHERE key=(p_input->>'form')::uuid;
 SELECT unit,organization INTO un,org FROM public.occasions WHERE id=f.occasion;
 IF f.id IS NULL THEN RETURN jsonb_build_object('code',400,'errorCode','DISCOUNT_INVALID'); END IF;
 IF NOT public.abuse_charge_v1(public.abuse_effective_rules_v1('discount.quote',un,org),jsonb_build_object('recipient',f.id,'organization',org),'{}',true) THEN
  RETURN jsonb_build_object('code',429,'errorCode','ABUSE_LIMIT_EXCEEDED'); END IF;
 BEGIN
  result:=public.order_discount_quote_internal(p_input);
  -- No IDs, availability, customers or definitions leave this boundary.
  RETURN jsonb_build_object('code',200,'quote',(result-ARRAY['codeId','lines'])||jsonb_build_object(
   'analyticsCoupon',public.order_discount_analytics_coupon_internal((result->>'codeId')::bigint),'lines',(
   SELECT jsonb_agg(jsonb_build_object('productId',l->'productId','base',l->'base','discount',l->'discount','net',l->'net','currency',l->'currency') ORDER BY n)
   FROM jsonb_array_elements(result->'lines') WITH ORDINALITY rows(l,n))));
 EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('code',400,'errorCode','DISCOUNT_INVALID')||CASE WHEN public.can_manage_discount_codes(f.occasion) AND SQLERRM ~ '^DISCOUNT_[A-Z_]+$' THEN jsonb_build_object('reason',SQLERRM) ELSE '{}'::jsonb END; END;
END $$;
REVOKE ALL ON FUNCTION public.order_discount_quote_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.quote_order_discount(jsonb) FROM PUBLIC,service_role;
GRANT EXECUTE ON FUNCTION public.quote_order_discount(jsonb) TO anon,authenticated;

-- SOURCE: eshop/finalize_ticket_order.sql
CREATE OR REPLACE FUNCTION public.finalize_ticket_order_internal_v1(p_target_order bigint,input_data JSONB,p_offer boolean DEFAULT false)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, extensions
AS $$
<<checkout>>
DECLARE
    result JSONB;
    admission_detail text;
    selected_payment_options jsonb;
    order_id BIGINT;
    assigned_order_symbol TEXT;
    assigned_order_sequence BIGINT;
    allocation_attempt INTEGER;
    ticket_data JSONB;
    spot_data RECORD;
    spot_id BIGINT;
    spot_product RECORD;
    now TIMESTAMPTZ := NOW();
    calculated_price NUMERIC(10,2) := 0;
    spot_secret UUID;
    product_id BIGINT;
    ordered_count BIGINT;
    used_spots JSONB := '[]'::JSONB;
    occasion_id BIGINT;
    organization_id BIGINT;
    unit_id BIGINT;
    occasion_title TEXT;
    occasion_features JSONB;
    account_number TEXT;
    account_number_human_readable TEXT;
    creditor_name TEXT;
    generated_creditor_reference TEXT;
    ticket_details JSONB := '[]'::JSONB;
    product_data RECORD;
    ticket_id BIGINT;
    order_product_ticket_id BIGINT;
    v_ticket_symbol TEXT;
    ticket_products JSONB := '[]'::JSONB;
    payment_info_id BIGINT;
    generated_variable_symbol BIGINT;
    bank_account_id BIGINT;
    form_key UUID;
    deadline TIMESTAMPTZ;
    form_deadline_duration BIGINT;
    form_data JSONB;
    currency_code TEXT;
    first_currency_code TEXT := NULL;
    field_item JSONB;
    products_array BIGINT[] := '{}';
    form_id BIGINT;
    form_blueprint BIGINT;
    selected_spots BIGINT[];
    field_type TEXT;
    key_val RECORD;
    order_data JSONB;
    order_note TEXT;
    ticket_note TEXT;
    v_room_sex text;
    reply_to TEXT;
    is_open_val BOOLEAN;
    is_editor BOOLEAN;
    v_product_deposit NUMERIC;
    v_total_deposit NUMERIC := 0;
    v_payment_method text;
    v_payment_instructions jsonb;
    v_provider_payment jsonb;
    v_payment_policy jsonb;
    v_discount jsonb;
    v_contribution jsonb;
    v_contribution_subtotal numeric;
BEGIN
    PERFORM public.lock_blueprint_scope_internal(ARRAY[(SELECT occasion FROM public.forms WHERE key=(input_data->>'form')::uuid)]);
    PERFORM public.check_occasion_writable((SELECT occasion FROM public.forms WHERE key=(input_data->>'form')::uuid));
    -- Wrap the entirelogic in a subtransaction block
    BEGIN
        PERFORM public.check_blueprint_selection_units_internal(ARRAY(SELECT (t->>'spot')::bigint FROM jsonb_array_elements(coalesce(input_data->'ticket','[]')) t WHERE t->>'spot' IS NOT NULL));
        -- Validate input_data and extract form key and email
        IF input_data IS NULL OR input_data->'form' IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1001, 'message', 'Missing form key in input data')::TEXT;
        END IF;

        IF input_data ?| ARRAY['order_symbol','orderSymbol','order_sequence','orderSequence']
            OR COALESCE(input_data->'data', '{}'::jsonb) ?| ARRAY['order_symbol','orderSymbol','order_sequence','orderSequence'] THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1001, 'message', 'Order symbol is server assigned')::TEXT;
        END IF;

        IF jsonb_typeof(input_data->'ticket') = 'array' AND
            jsonb_array_length(input_data->'ticket') > public.ticket_order_limit() THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1023,
                'message', 'Maximum number of tickets per order exceeded',
                'limit', public.ticket_order_limit())::TEXT;
        END IF;

        form_key := (input_data->>'form')::UUID;
        PERFORM public.payment_policy_fence_internal(oc.organization) FROM public.forms f
          JOIN public.occasions oc ON oc.id=f.occasion WHERE f.key=form_key;
        SELECT id, occasion, bank_account, deadline_duration_seconds, data, is_open, blueprint
        INTO form_id, occasion_id, bank_account_id, form_deadline_duration, form_data, is_open_val, form_blueprint
        FROM public.forms
        WHERE key = form_key FOR UPDATE;

        now:=clock_timestamp();
        IF occasion_id IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1003, 'message', 'Form is not linked to any occasion')::TEXT;
        END IF;


        -- The order payload captures the effective tone for its confirmation email.
        form_data := public.get_effective_form_data(form_id);

        is_editor := public.can_write_orders(occasion_id);

        -- Fetch organization, unit, and occasion title from the occasion
        SELECT organization, unit, title, features
        INTO organization_id, unit_id, occasion_title, occasion_features
        FROM public.occasions
        WHERE id = occasion_id;

        IF organization_id IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1005, 'message', 'No organization found for the occasion')::TEXT;
        END IF;

        IF unit_id IS NULL THEN RAISE EXCEPTION 'PAYMENT_POLICY_SCOPE_MISMATCH'; END IF;
        PERFORM public.resolve_payment_method_policy_internal(organization_id,unit_id);

        -- Never accept a buyer-supplied pricing snapshot.
        input_data:=input_data-'contribution';
        v_contribution:=public.form_contribution_internal(form_id,input_data->'fields');
        IF input_data ? 'fields' THEN
            DECLARE
                valid_fields JSONB := '[]'::JSONB;
                elem JSONB;
                field_key TEXT;
            BEGIN
                FOR elem IN SELECT * FROM jsonb_array_elements(input_data->'fields')
                LOOP
                    field_key := (SELECT key FROM jsonb_object_keys(elem) AS key);

                    IF field_key IS NULL THEN
                        CONTINUE;
                    END IF;

                    -- Validate the field against the form_fields table
                    SELECT ff.type INTO field_type
                    FROM public.form_fields ff
                    WHERE ff.id = field_key::BIGINT AND ff.form = form_id AND ff.is_hidden = false;

                    IF FOUND THEN
                        valid_fields := valid_fields || elem;

                        IF field_type IN ('email', 'name', 'surname', 'phone', 'note') THEN
                            input_data := jsonb_set(input_data, ARRAY[field_type], elem->field_key, true);
                        END IF;
                    END IF;
                END LOOP;

                input_data := jsonb_set(input_data, '{fields}', valid_fields);
            END;
        END IF;

        IF input_data->>'email' IS NULL THEN
            RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1002, 'message', 'Missing email in input data')::TEXT;
        END IF;

        input_data:=jsonb_set(input_data,'{ticket}',public.normalize_form_ticket_answers_internal(form_id,input_data->'ticket'));

        SELECT id,order_symbol,order_sequence INTO order_id,assigned_order_symbol,assigned_order_sequence
        FROM eshop.orders WHERE id=p_target_order AND form=form_id FOR UPDATE;
        IF order_id IS NULL OR EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE "order"=order_id AND (NOT p_offer OR product IS NOT NULL)) THEN
          RAISE EXCEPTION 'Invalid finalization target'; END IF;
        IF NOT p_offer AND (SELECT participant_capacity IS NOT NULL FROM public.forms WHERE id=form_id)
           AND jsonb_array_length(input_data->'ticket') >
           (public.get_form_capacity_snapshot_internal(form_id)->>'remainingPublic')::bigint THEN
          RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','FORM_CAPACITY_EXCEEDED',
            'capacity',public.get_form_capacity_snapshot_internal(form_id))::text; END IF;
        PERFORM public.lock_ticket_order_products_internal(order_id,input_data);
        SELECT coalesce(array_agg((t->>'spot')::bigint),'{}') INTO selected_spots
        FROM jsonb_array_elements(input_data->'ticket') t WHERE t->>'spot' IS NOT NULL;
        IF cardinality(selected_spots)<>(SELECT count(DISTINCT id) FROM unnest(selected_spots) id) THEN
          RAISE EXCEPTION '%',jsonb_build_object('code',1007,'message','Duplicate spot')::text; END IF;
        -- Admission locks product/inventory parents before any seat row. The
        -- occasion scope is acquired by every caller before form/order parents.
        PERFORM 1 FROM eshop.spots WHERE id=ANY(selected_spots) ORDER BY id FOR UPDATE;
        now:=clock_timestamp();
        IF NOT is_editor AND NOT p_offer THEN
            IF is_open_val IS NOT TRUE THEN
                 RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1021, 'message', 'Form is closed')::TEXT;
            END IF;

            -- Check for start_time and end_time constraints only if not editor
            IF COALESCE(form_data->'schedule'->>'start_time', form_data->>'start_time') IS NOT NULL THEN
                IF now < (COALESCE(form_data->'schedule'->>'start_time', form_data->>'start_time'))::TIMESTAMPTZ THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1019, 'message', 'Form is not yet open')::TEXT;
                END IF;
            END IF;

            IF COALESCE(form_data->'schedule'->>'end_time', form_data->>'end_time') IS NOT NULL THEN
                IF now > (COALESCE(form_data->'schedule'->>'end_time', form_data->>'end_time'))::TIMESTAMPTZ THEN
                    RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 1020, 'message', 'Form is closed')::TEXT;
                END IF;
            END IF;
        END IF;

        UPDATE eshop.orders SET state='ordered' WHERE id=order_id;

        PERFORM public.validate_waitlist_answers_internal(form_id,input_data,input_data->'ticket',false);
        -- Identity is explicit: offers reuse the waiting ticket; checkout creates it.
        FOR ticket_data IN SELECT * FROM jsonb_array_elements(input_data->'ticket') LOOP
            SELECT value->>'note' INTO ticket_note FROM jsonb_array_elements(coalesce(ticket_data->'fields','[]'))
              WHERE value ? 'note' LIMIT 1;
            v_ticket_symbol := generate_ticket_symbol(organization_id, occasion_id);
            IF p_offer THEN
              ticket_id:=(ticket_data->>'ticketId')::bigint;
              UPDATE eshop.tickets t SET state='ordered',ticket_symbol=v_ticket_symbol,
                note=ticket_note,data=public.extract_ticket_answers_internal(form_id,ticket_data),updated_at=now
              WHERE t.id=ticket_id AND t.state='waitlisted' AND t.ticket_symbol IS NULL
                AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=t.id AND x."order"=order_id AND x.product IS NULL)
                AND EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots x WHERE x.ticket_id=t.id AND x.outcome='accepted');
              IF NOT FOUND THEN RAISE EXCEPTION 'Invalid waiting ticket finalization'; END IF;
              DELETE FROM eshop.order_product_ticket WHERE "order"=order_id AND ticket=ticket_id AND product IS NULL;
            ELSE
              IF ticket_data ? 'ticketId' THEN RAISE EXCEPTION 'Ticket identity is server assigned'; END IF;
              INSERT INTO eshop.tickets (state,occasion,ticket_symbol,note,data,created_at,updated_at)
              VALUES('ordered',occasion_id,v_ticket_symbol,ticket_note,public.extract_ticket_answers_internal(form_id,ticket_data),now,now) RETURNING id INTO ticket_id;
            END IF;
            result:=public.materialize_ticket_products_internal_v1(order_id,form_id,ticket_id,ticket_data,(input_data->>'secret')::uuid);
            IF EXISTS (
                SELECT 1 FROM eshop.order_product_ticket opt
                JOIN eshop.product_inventory_contexts pic ON pic.product = opt.product
                JOIN public.inventory_contexts c ON c.id = pic.inventory_context
                WHERE opt.ticket = ticket_id AND opt."order" = order_id
                  AND pic.quantity > 0 AND public.room_rules_apply_to_pool_internal(c.inventory_pool)
            ) THEN
                v_room_sex := public.room_ticket_answer_internal(form_id, ticket_data);
                IF v_room_sex IS NULL THEN
                    RAISE object_not_in_prerequisite_state USING MESSAGE = jsonb_build_object(
                        'code', 1017, 'errorCode', 'ROOM_SEX_REQUIRED')::text;
                END IF;
                INSERT INTO eshop.ticket_room_preferences(ticket, sex) VALUES (ticket_id, v_room_sex)
                ON CONFLICT (ticket) DO UPDATE SET sex = excluded.sex;
            END IF;
            -- An application can have no catalog items. Keep its person linked
            -- to the order for capacity, cancellation and order history.
            IF v_contribution IS NOT NULL AND result->'products'='[]'::jsonb THEN
              INSERT INTO eshop.order_product_ticket("order",ticket,product) VALUES(order_id,ticket_id,NULL);
            END IF;
            IF first_currency_code IS NULL THEN first_currency_code:=result->>'currency_code';
            ELSIF first_currency_code IS DISTINCT FROM result->>'currency_code'
              AND (v_contribution IS NULL OR result->>'currency_code' IS NOT NULL) THEN
              RAISE EXCEPTION '%',jsonb_build_object('code',1014,'message','Products in the order must have the same currency',
                'expected_currency',first_currency_code,'actual_currency',result->>'currency_code')::text;
            END IF;
            calculated_price:=calculated_price+(result->>'price')::numeric;
            v_total_deposit:=v_total_deposit+(result->>'deposit')::numeric;
            IF result->>'spot' IS NOT NULL THEN used_spots:=used_spots||jsonb_build_array((result->>'spot')::bigint); END IF;
            ticket_details:=ticket_details||jsonb_build_object('id',ticket_id,'ticket_symbol',v_ticket_symbol,
              'note',ticket_note,'products',result->'products');
        END LOOP;

        v_contribution_subtotal:=calculated_price;
        IF input_data ? 'discount' THEN
          v_discount:=public.apply_order_discount_internal(order_id,input_data,ticket_details);
          calculated_price:=(v_discount->>'price')::numeric;
          v_total_deposit:=(v_discount#>>'{discount,deposit}')::numeric;
          ticket_details:=v_discount->'tickets';
        END IF;

        IF v_contribution IS NOT NULL THEN
          first_currency_code:=coalesce(first_currency_code,'CZK');
          IF first_currency_code='CZK' AND mod((v_contribution->>'amount')::numeric,1)<>0 THEN
            RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','CONTRIBUTION_WHOLE_CZK',
              'fieldId',v_contribution->'fieldId','message','CZK contributions must be whole korunas')::text;
          END IF;
          PERFORM public.validate_contribution_selection_internal(v_contribution,v_contribution_subtotal,first_currency_code);
          v_contribution:=v_contribution||jsonb_build_object('currency',first_currency_code);
          calculated_price:=calculated_price+(v_contribution->>'amount')::numeric;
          input_data:=input_data||jsonb_build_object('contribution',v_contribution);
        END IF;

        -- Persist the same canonical placement snapshot in the order and its creation history.
        ticket_details := public.order_tickets_with_seating_internal(order_id, ticket_details);
        order_data := public.strip_payment_sources_internal(input_data) - ARRAY['ticket','discount','discount_command_id','form_revision'] || JSONB_BUILD_OBJECT('tickets', ticket_details);

        IF v_discount IS NOT NULL THEN order_data:=order_data||jsonb_build_object('discount',v_discount->'discount'); END IF;

        v_payment_method:=input_data->>'payment_method';
        IF v_payment_method IS NULL THEN
          IF calculated_price=0 THEN
            -- Released no-money registration rows retain their bank-shaped storage
            -- identity only. No bank service, account, reference or action is issued.
            v_payment_method:=CASE WHEN form_data#>'{payments,cashEnabled}'='true'::jsonb THEN 'cash' ELSE 'bank' END;
          ELSE
            selected_payment_options:=public.form_payment_availability_internal(form_id)->'available';
            IF jsonb_array_length(selected_payment_options)<>1 THEN RAISE EXCEPTION 'PAYMENT_METHOD_REQUIRED'; END IF;
            v_payment_method:=selected_payment_options->>0;
          END IF;
        END IF;
        IF NOT public.payment_method_registered_internal(v_payment_method) THEN RAISE EXCEPTION 'PAYMENT_METHOD_INVALID'; END IF;
        -- Selection exclusivity applies to free orders too; repricing must retain
        -- a method that the form actually offered. Online readiness and recipient
        -- changes remain owned by the provider's locked initialization below.
        IF coalesce(form_data#>'{payments,cashEnabled}'='true'::jsonb,false)
             IS DISTINCT FROM (v_payment_method='cash') THEN
          RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
        v_payment_policy:=public.resolve_form_payment_policy_internal(form_id,v_payment_method);
        PERFORM public.check_payment_client_capabilities_internal(v_payment_policy,v_payment_method,input_data->'client_capabilities');
        IF calculated_price>0 AND NOT public.payment_method_is_online_internal(v_payment_method)
          AND NOT (public.form_payment_availability_internal(form_id)->'available' ? v_payment_method) THEN
          RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
        IF v_payment_method='cash' THEN v_total_deposit:=0; END IF;
        IF calculated_price=0 THEN
          IF public.payment_method_is_online_internal(v_payment_method) THEN
            IF public.payment_provider_connection_internal(form_data->'payments',v_payment_method) IS NULL THEN RAISE EXCEPTION 'PAYMENT_METHOD_UNAVAILABLE'; END IF;
            -- A selected hosted method still needs no provider identity for a
            -- no-money registration. Reuse the bounded released storage shape.
            v_payment_method:='bank';
          END IF;
          bank_account_id:=NULL;
          INSERT INTO eshop.payment_info(amount,currency_code,created_at,payment_method) VALUES(0,first_currency_code,now,v_payment_method) RETURNING id INTO payment_info_id;
        ELSE
          v_provider_payment:=public.payment_provider_call_internal(v_payment_method,'initialize_payment',jsonb_build_object(
            'formId',form_id,'input',input_data,'amount',calculated_price,'currency',first_currency_code,'deposit',v_total_deposit,'createdAt',now));
          payment_info_id:=(v_provider_payment->>'paymentInfoId')::bigint;
          IF payment_info_id IS NULL OR NOT EXISTS(SELECT 1 FROM eshop.payment_info provider_payment
            WHERE provider_payment.id=payment_info_id AND provider_payment.payment_method=v_payment_method
              AND provider_payment.amount=calculated_price AND provider_payment.currency_code=first_currency_code) THEN
            RAISE EXCEPTION 'PAYMENT_PROVIDER_PREPARATION_INVALID'; END IF;
          bank_account_id:=NULL;
        END IF;

        -- The locked connector first validates its original recipient identity,
        -- preserving the released stale-recipient rejection. Full configuration
        -- validation still runs before the order/attempt commits; failure rolls
        -- back the local preparation and never dispatches a remote request.
        PERFORM public.validate_form_payment_configuration_internal(form_id);

        UPDATE eshop.payment_info SET data=coalesce(data,'{}')||jsonb_build_object('no_money_registration',calculated_price=0,'payment_policy',v_payment_policy-'durationSeconds') WHERE id=payment_info_id;
        PERFORM public.notification_center_prepared_invalidate_order(order_id);
        -- persist all of the non‐state fields
        UPDATE eshop.orders
        SET
          price         = calculated_price,
          currency_code = first_currency_code,
          payment_info  = payment_info_id,
          data          = order_data,
          updated_at    = now
        WHERE id = order_id;

        v_payment_instructions:=public.ensure_order_payment_instructions_internal(order_id);
        bank_account_id:=(v_payment_instructions->>'bank_account')::bigint;
        generated_variable_symbol:=(v_payment_instructions->>'variable_symbol')::bigint;
        generated_creditor_reference:=v_payment_instructions->>'creditor_reference';
        account_number:=v_payment_instructions->>'account_number';
        account_number_human_readable:=v_payment_instructions->>'account_number_human_readable';
        creditor_name:=v_payment_instructions->>'creditor_name';

        -- Apply inventory allocations. This will raise an overbooking error if spots are unavailable.
        PERFORM apply_allocations(order_id);

        -- Always mark as 'ordered' initially to satisfy state requirements
        IF calculated_price = 0 THEN
          PERFORM update_order_and_tickets_to_paid(order_id);
        ELSE
          UPDATE eshop.orders
          SET state      = 'ordered'
          WHERE id = order_id;

          IF public.payment_method_is_online_internal(v_payment_method) THEN
              v_provider_payment:=public.payment_provider_call_internal(v_payment_method,'create_attempt',jsonb_build_object('orderId',order_id));
              deadline:=(v_provider_payment->>'expiresAt')::timestamptz;
              IF deadline IS NULL THEN RAISE EXCEPTION 'PAYMENT_PROVIDER_DEADLINE_INVALID'; END IF;
          ELSIF v_payment_policy->>'mode'='custom' THEN
              deadline:=now+make_interval(secs=>(v_payment_policy->>'durationSeconds')::bigint);
              UPDATE eshop.payment_info SET deadline=checkout.deadline WHERE id=payment_info_id;
              PERFORM public.queue_payment_reminders_internal(occasion_id,payment_info_id);
          END IF;
        END IF;

        -- Check via Unified Helper if order is already paid (e.g. price is 0)
        PERFORM public.recalculate_order_payment_status(order_id);

        -- Queue deposit reminder if deposit exists and deadline is days-based (not "on site")
        IF v_total_deposit > 0 AND v_total_deposit < calculated_price
           AND input_data->>'payment_type' IS DISTINCT FROM 'full' AND v_payment_policy->>'mode'<>'none' THEN
            DECLARE
                v_occ_start_time TIMESTAMPTZ;
                v_deposit_deadline_days INT;
                v_deposit_deadline TEXT;
                v_deposit_deadline_ts TIMESTAMPTZ;
                v_deposit_feature JSONB;
            BEGIN
                -- Read occasion start_time
                SELECT start_time INTO v_occ_start_time
                FROM public.occasions WHERE id = occasion_id;

                -- Get deposit feature config from features JSONB
                SELECT elem INTO v_deposit_feature
                FROM jsonb_array_elements(occasion_features) elem
                WHERE elem->>'code' = 'deposit';

                v_deposit_deadline_days := (v_deposit_feature->>'deposit_deadline_days')::int;
                v_deposit_deadline := v_deposit_feature->>'deposit_deadline';

                -- Store deposit deadline on payment_info and queue reminder
                IF v_deposit_deadline IS DISTINCT FROM 'on_site' AND v_deposit_deadline_days IS NOT NULL THEN
                    v_deposit_deadline_ts := v_occ_start_time - make_interval(days => v_deposit_deadline_days);

                    -- Store the calculated deposit deadline on the payment_info record
                    UPDATE eshop.payment_info
                    SET deposit_deadline = v_deposit_deadline_ts
                    WHERE id = payment_info_id;

                    -- One queue boundary resolves form and occasion reminder settings.
                    PERFORM public.queue_payment_reminders_internal(occasion_id,payment_info_id);
                END IF;
                -- Note: if deposit_deadline = 'on_site', deposit_deadline stays NULL → means "Na místě"
            END;
        END IF;

        -- Log the order to orders_history with details
        INSERT INTO eshop.orders_history (created_at, data, "order", state, price, currency_code)
        VALUES (
            now,
            JSONB_BUILD_OBJECT('input_data', jsonb_set(input_data-ARRAY['discount','discount_command_id'],'{ticket}',public.without_product_customization_internal(input_data->'ticket')), 'discount',v_discount->'discount', 'tickets', ticket_details,'payment_policy',v_payment_policy-'durationSeconds'),
            order_id,
            'ordered',
            calculated_price,
            first_currency_code
        );

        PERFORM public.capture_cancellation_contract_internal(order_id,now);

        UPDATE public.forms SET capacity_revision=capacity_revision+1 WHERE id=form_id;
        -- Get the reply-to email for the order
        reply_to := get_reply_to_email_for_order(order_id);

        -- Check features and auto-import users if enabled
        PERFORM public.process_occasion_auto_import(occasion_id);

        -- Prepare the success response JSON
        result := JSONB_BUILD_OBJECT(
            'code', 200,
            'payment',public.customer_order_payment_internal(order_id),
            'order', JSONB_BUILD_OBJECT(
                'id', order_id,
                'order_symbol', assigned_order_symbol,
                'data', order_data,
                'form', JSONB_BUILD_OBJECT(
                    'id', form_id,
                    'data', form_data
                ),
                'payment_info', JSONB_BUILD_OBJECT(
                    'id', payment_info_id,
                    'payment_method',v_payment_method,
                    'data',jsonb_build_object('payment_policy',v_payment_policy-'durationSeconds'),
                    'variable_symbol', generated_variable_symbol,
                    'creditor_reference', generated_creditor_reference,
                    'creditor_name', creditor_name,
                    'amount', calculated_price,
                    'deposit_amount', (SELECT deposit_amount FROM eshop.payment_info WHERE id = payment_info_id),
                    'deposit_deadline', (SELECT deposit_deadline FROM eshop.payment_info WHERE id = payment_info_id),
                    'deadline', deadline,
                    'account_number', account_number,
                    'account_number_human_readable', account_number_human_readable,
                    'currency_code', first_currency_code
                ),
                'occasion', JSONB_BUILD_OBJECT(
                    'id', occasion_id,
                    'organization', organization_id,
                    'unit', unit_id,
                    'title', occasion_title,
                    'features', occasion_features,
                    'data', (SELECT data FROM public.occasions WHERE id = occasion_id)
                ),
                'reply_to', reply_to
            )
        );

        IF v_discount IS NOT NULL THEN result:=result||jsonb_build_object('paymentPreparationPolicy','leased_keep_pending'); END IF;

    EXCEPTION WHEN SQLSTATE 'PT429' THEN
        -- Keep admission failures recognizable through checkout and waitlist
        -- receipts. This block has already rolled back payment and seat writes.
        GET STACKED DIAGNOSTICS admission_detail = PG_EXCEPTION_DETAIL;
        RAISE LOG 'checkout_admission_limited %', jsonb_build_object(
            'ruleKey',admission_detail::jsonb->'ruleKey',
            'retryAfterSeconds',admission_detail::jsonb->'retryAfterSeconds');
        result := jsonb_build_object('code',429,'errorCode','ABUSE_LIMIT_EXCEEDED',
            'message','Capacity is temporarily limited. Try again later.',
            'retryAfterSeconds',admission_detail::jsonb->'retryAfterSeconds',
            'needsPolicyChange',admission_detail::jsonb->'needsPolicyChange');
    WHEN OTHERS THEN
        IF SQLERRM='DISCOUNT_INVALID' THEN RETURN jsonb_build_object('code',400,'errorCode','DISCOUNT_INVALID'); END IF;
        -- In case of any error, the inner block is rolled back and we capture the error message.
        result := CASE
            WHEN SQLERRM = 'STRIPE_RECIPIENT_CHANGED' THEN
                JSONB_BUILD_OBJECT('code',409,'errorCode','STRIPE_RECIPIENT_CHANGED',
                    'message','The payment recipient changed. Review the current form.')
            WHEN left(SQLERRM, 1) = '{' THEN SQLERRM::JSONB
            ELSE JSONB_BUILD_OBJECT('code', 1013, 'message', SQLERRM)
        END;
    END;

    PERFORM public.notification_center_order_capacity_internal(order_id);
    RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.finalize_ticket_order_internal_v1(bigint,jsonb,boolean) FROM PUBLIC,anon,authenticated;
