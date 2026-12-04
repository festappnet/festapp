-- Product buyer fields, per-participant quantities and purchased unit corrections. Existing function owners are preserved; new functions explicitly use postgres.

-- SOURCE: eshop/product_buyer_fields.sql
-- Catalog configuration is independent of generic product metadata so older
-- product/form editors preserve it when they submit an unrelated change.
CREATE OR REPLACE FUNCTION public.product_buyer_fields_valid_internal(p_fields jsonb)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE STRICT SECURITY INVOKER SET search_path=pg_catalog AS $$
DECLARE field jsonb; choice jsonb; ids text[]:='{}'; choices text[]; text_seen boolean:=false;
BEGIN
 IF jsonb_typeof(p_fields)<>'array' OR octet_length(p_fields::text)>131072 THEN RETURN false; END IF;
 IF jsonb_array_length(p_fields)>8 THEN RETURN false; END IF;
 FOR field IN SELECT value FROM jsonb_array_elements(p_fields) LOOP
  IF jsonb_typeof(field)<>'object' OR NOT (field ?& ARRAY['id','type','label','required'])
   OR field-ARRAY['id','type','label','required','options']<>'{}' THEN RETURN false; END IF;
  IF jsonb_typeof(field->'id')<>'string' OR (field->>'id') COLLATE "C" !~ '^[A-Za-z0-9_-]{1,64}$'
   OR (field->>'id')=ANY(ids) OR jsonb_typeof(field->'label')<>'string'
   OR length(btrim(field->>'label')) NOT BETWEEN 1 AND 120 OR btrim(field->>'label')<>field->>'label'
   OR jsonb_typeof(field->'required')<>'boolean' THEN RETURN false; END IF;
  ids:=array_append(ids,field->>'id');
  IF field->>'type'='text' THEN
   IF text_seen OR field ? 'options' THEN RETURN false; END IF;
   text_seen:=true;
  ELSIF field->>'type' IN ('select','select_many') THEN
   IF jsonb_typeof(field->'options') IS DISTINCT FROM 'array' THEN RETURN false; END IF;
   IF jsonb_array_length(field->'options') NOT BETWEEN 1 AND 32 THEN RETURN false; END IF;
   choices:='{}';
   FOR choice IN SELECT value FROM jsonb_array_elements(field->'options') LOOP
    IF jsonb_typeof(choice)<>'object' OR NOT (choice ?& ARRAY['id','label'])
      OR choice-ARRAY['id','label']<>'{}' THEN RETURN false; END IF;
    IF jsonb_typeof(choice->'id')<>'string' OR (choice->>'id') COLLATE "C" !~ '^[A-Za-z0-9_-]{1,64}$'
      OR (choice->>'id')=ANY(choices) OR jsonb_typeof(choice->'label')<>'string'
      OR length(btrim(choice->>'label')) NOT BETWEEN 1 AND 120 OR btrim(choice->>'label')<>choice->>'label'
      THEN RETURN false; END IF;
    choices:=array_append(choices,choice->>'id');
   END LOOP;
  ELSE RETURN false;
  END IF;
 END LOOP;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.product_buyer_fields_valid_internal(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.product_buyer_fields_valid_internal(jsonb) TO authenticated,service_role;

ALTER TABLE eshop.products ADD COLUMN IF NOT EXISTS buyer_fields jsonb;
ALTER TABLE eshop.products ADD CONSTRAINT "PRODUCT_BUYER_FIELDS_INVALID"
 CHECK (public.product_buyer_fields_valid_internal(buyer_fields));

CREATE OR REPLACE FUNCTION public.product_buyer_answers_internal(p_product bigint,p_fields jsonb,p_answers jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path=pg_catalog AS $$
DECLARE field jsonb; choice jsonb; value_text text; picked jsonb; selected_ids jsonb; selected_labels jsonb;
 answers jsonb:='[]';
BEGIN
 IF jsonb_typeof(coalesce(p_answers,'{}'))<>'object' OR octet_length(p_answers::text)>8192 THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_CUSTOMIZATION_INVALID','productId',p_product)::text;
 END IF;
 IF EXISTS(SELECT 1 FROM jsonb_object_keys(p_answers) a WHERE NOT EXISTS(
  SELECT 1 FROM jsonb_array_elements(p_fields) f WHERE f->>'id'=a)) THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_ANSWER_INVALID','productId',p_product)::text;
 END IF;
 FOR field IN SELECT value FROM jsonb_array_elements(p_fields) LOOP
  picked:=p_answers->(field->>'id');
  IF field->>'type'='select_many' THEN
   IF picked IS NOT NULL AND jsonb_typeof(picked)<>'array' THEN
    RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_ANSWER_INVALID','productId',p_product,'fieldId',field->'id')::text;
   END IF;
   IF jsonb_array_length(coalesce(picked,'[]'))=0 THEN
    IF field->'required'='true' THEN
     RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_ANSWER_REQUIRED','productId',p_product,'fieldId',field->'id')::text;
    END IF;
    CONTINUE;
   END IF;
   SELECT jsonb_agg(opt->'id' ORDER BY n), jsonb_agg(opt->'label' ORDER BY n)
     INTO selected_ids, selected_labels
     FROM jsonb_array_elements(field->'options') WITH ORDINALITY AS options(opt,n)
     WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(picked) v WHERE v=opt->'id');
   IF jsonb_array_length(coalesce(selected_ids,'[]'))<>jsonb_array_length(picked) THEN
    RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_ANSWER_INVALID','productId',p_product,'fieldId',field->'id')::text;
   END IF;
   answers:=answers||jsonb_build_array((field-ARRAY['required','options'])||
    jsonb_build_object('value',selected_ids,'optionLabels',selected_labels));
   CONTINUE;
  END IF;
  IF picked IS NOT NULL AND jsonb_typeof(picked)<>'string' THEN
   RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_ANSWER_INVALID','productId',p_product,'fieldId',field->'id')::text;
  END IF;
  value_text:=regexp_replace(picked#>>'{}','^[[:space:]]+|[[:space:]]+$','','g');
  IF nullif(value_text,'') IS NULL THEN
   IF field->'required'='true' THEN
    RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_ANSWER_REQUIRED','productId',p_product,'fieldId',field->'id')::text;
   END IF;
   CONTINUE;
  END IF;
  choice:=NULL;
  IF field->>'type'='select' THEN
   SELECT opt INTO choice FROM jsonb_array_elements(field->'options') opt WHERE opt->>'id'=value_text;
  END IF;
  IF length(value_text)>500 OR (field->>'type'='select' AND choice IS NULL) THEN
   RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_ANSWER_INVALID','productId',p_product,'fieldId',field->'id')::text;
  END IF;
  answers:=answers||jsonb_build_array((field-ARRAY['required','options'])||jsonb_strip_nulls(jsonb_build_object('value',value_text,'optionLabel',choice->'label')));
 END LOOP;
 RETURN answers;
END $$;
REVOKE ALL ON FUNCTION public.product_buyer_answers_internal(bigint,jsonb,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- Explicitly remove the personal transport from diagnostic copies and from
-- price-only fingerprints. Preserve previously accepted payloads byte for byte.
CREATE OR REPLACE FUNCTION public.without_product_customization_internal(p_tickets jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE STRICT SECURITY INVOKER SET search_path=pg_catalog AS $$
 SELECT coalesce(jsonb_agg(CASE WHEN t ? 'fields' THEN jsonb_set(t-'spot_customization','{fields}',(
  SELECT coalesce(jsonb_agg(v-'customization' ORDER BY i),'[]'::jsonb)
  FROM jsonb_array_elements(t->'fields') WITH ORDINALITY a(v,i))) ELSE t-'spot_customization' END ORDER BY n),'[]'::jsonb)
 FROM jsonb_array_elements(p_tickets) WITH ORDINALITY ts(t,n)
$$;
REVOKE ALL ON FUNCTION public.without_product_customization_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;

ALTER TABLE eshop.products ADD COLUMN IF NOT EXISTS max_per_participant integer NOT NULL DEFAULT 1
 CONSTRAINT "PRODUCT_QUANTITY_INVALID" CHECK(max_per_participant BETWEEN 1 AND 20);

CREATE INDEX IF NOT EXISTS products_buyer_configuration_idx ON eshop.products(product_type,id)
 WHERE NOT is_hidden AND (buyer_fields<>'[]'::jsonb OR max_per_participant>1);

CREATE OR REPLACE FUNCTION public.product_quantity_limit_internal(p_value jsonb)
RETURNS integer LANGUAGE plpgsql IMMUTABLE STRICT SECURITY INVOKER SET search_path=pg_catalog AS $$
BEGIN
 IF jsonb_typeof(p_value)<>'number' OR p_value::text !~ '^([1-9]|1[0-9]|20)$' THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_QUANTITY_INVALID')::text;
 END IF;
 RETURN p_value::text::integer;
END $$;
REVOKE ALL ON FUNCTION public.product_quantity_limit_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;
ALTER FUNCTION public.product_quantity_limit_internal(jsonb) OWNER TO postgres;

CREATE OR REPLACE FUNCTION public.product_allows_quantity_internal(p_id bigint,p_type bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM eshop.product_types WHERE id=p_type AND type IS DISTINCT FROM 'spot')
 AND NOT EXISTS(SELECT 1 FROM eshop.blueprint_area_bindings WHERE product=p_id)
 AND NOT EXISTS(SELECT 1 FROM eshop.blueprint_seat_bindings b JOIN eshop.spots s ON s.id=b.spot WHERE s.product=p_id)
 AND NOT public.room_product_requires_answer_internal(p_id)
$$;
REVOKE ALL ON FUNCTION public.product_allows_quantity_internal(bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Bindings can change after authoring. Sale and catalog reads use the same
-- effective limit while the original configured limit remains editable.
CREATE OR REPLACE FUNCTION public.effective_product_quantity_limit_internal(p_id bigint,p_type bigint,p_limit integer)
RETURNS integer LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN p_limit>1 THEN CASE WHEN public.product_allows_quantity_internal(p_id,p_type) THEN p_limit ELSE 1 END ELSE 1 END
$$;
REVOKE ALL ON FUNCTION public.effective_product_quantity_limit_internal(bigint,bigint,integer) FROM PUBLIC,anon,authenticated,service_role;
ALTER FUNCTION public.effective_product_quantity_limit_internal(bigint,bigint,integer) OWNER TO postgres;

CREATE OR REPLACE FUNCTION public.checked_product_quantity_internal(p_product bigint,p_quantity jsonb)
RETURNS integer LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE n integer; product eshop.products;
BEGIN
 IF p_quantity IS NULL THEN RETURN 1; END IF;
 IF jsonb_typeof(p_quantity)='number' AND (p_quantity#>>'{}') ~ '^([1-9]|1[0-9]|20)$' THEN
  n:=(p_quantity#>>'{}')::integer;
  IF n=1 THEN RETURN n; END IF;
  SELECT * INTO product FROM eshop.products WHERE id=p_product;
  IF n<=public.effective_product_quantity_limit_internal(product.id,product.product_type,product.max_per_participant) THEN RETURN n; END IF;
 END IF;
 RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_QUANTITY_INVALID','productId',p_product)::text;
END $$;
REVOKE ALL ON FUNCTION public.checked_product_quantity_internal(bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- Both quote and sale expand unit rows in selection order, after normalization
-- has fenced duplicates and bounded total additional units across participants.
CREATE OR REPLACE FUNCTION public.product_selection_units_internal(p_ticket jsonb)
RETURNS TABLE(product_id bigint,customization jsonb,selection_index bigint,unit_index integer)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT (f->>'product_type')::bigint,f->'customization',n,unit
 FROM jsonb_array_elements(p_ticket->'fields') WITH ORDINALITY a(f,n)
 CROSS JOIN LATERAL generate_series(1,public.checked_product_quantity_internal((f->>'product_type')::bigint,f->'quantity')) unit
 WHERE f ? 'product_type' ORDER BY n,unit
$$;
REVOKE ALL ON FUNCTION public.product_selection_units_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.form_buyer_product_config_internal(p_form bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT jsonb_agg(jsonb_build_array(p.id,p.buyer_fields,public.effective_product_quantity_limit_internal(p.id,p.product_type,p.max_per_participant)) ORDER BY p.id)
 FROM eshop.products p WHERE NOT p.is_hidden AND (p.buyer_fields<>'[]' OR p.max_per_participant>1)
 AND (EXISTS(SELECT 1 FROM public.form_fields f WHERE f.form=p_form AND f.product_type=p.product_type AND NOT f.is_hidden)
  OR EXISTS(SELECT 1 FROM public.blueprint_form_products_internal(p_form) b WHERE b.product=p.id))
$$;
REVOKE ALL ON FUNCTION public.form_buyer_product_config_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.assert_product_quantity_config_internal(p_product bigint)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM eshop.products p WHERE p.id=p_product AND p.max_per_participant>1
   AND NOT public.product_allows_quantity_internal(p.id,p.product_type)) THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_QUANTITY_INVALID','productId',p_product)::text; END IF;
END $$;
REVOKE ALL ON FUNCTION public.assert_product_quantity_config_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Order emails and invoice workers consume financial snapshots, not the
-- recipient's private product instructions. Strip only the new reserved keys.
CREATE OR REPLACE FUNCTION public.redact_product_buyer_data_internal(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE STRICT SECURITY INVOKER SET search_path=public,pg_catalog AS $$
BEGIN
 IF NOT jsonb_path_exists(p_data,'$.**.buyer_answers') AND NOT jsonb_path_exists(p_data,'$.**.buyer_fields') THEN RETURN p_data; END IF;
 CASE jsonb_typeof(p_data)
 WHEN 'array' THEN RETURN (SELECT coalesce(jsonb_agg(public.redact_product_buyer_data_internal(v) ORDER BY i),'[]'::jsonb)
   FROM jsonb_array_elements(p_data) WITH ORDINALITY a(v,i));
 WHEN 'object' THEN RETURN (SELECT coalesce(jsonb_object_agg(k,public.redact_product_buyer_data_internal(v)),'{}'::jsonb)
   FROM jsonb_each(p_data-ARRAY['buyer_answers','buyer_fields']) a(k,v));
 ELSE RETURN p_data;
 END CASE;
END $$;
REVOKE ALL ON FUNCTION public.redact_product_buyer_data_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;
ALTER FUNCTION public.product_buyer_fields_valid_internal(jsonb) OWNER TO postgres;
ALTER FUNCTION public.product_buyer_answers_internal(bigint,jsonb,jsonb) OWNER TO postgres;
ALTER FUNCTION public.without_product_customization_internal(jsonb) OWNER TO postgres;
ALTER FUNCTION public.product_allows_quantity_internal(bigint,bigint) OWNER TO postgres;
ALTER FUNCTION public.checked_product_quantity_internal(bigint,jsonb) OWNER TO postgres;
ALTER FUNCTION public.product_selection_units_internal(jsonb) OWNER TO postgres;
ALTER FUNCTION public.form_buyer_product_config_internal(bigint) OWNER TO postgres;
ALTER FUNCTION public.assert_product_quantity_config_internal(bigint) OWNER TO postgres;
ALTER FUNCTION public.redact_product_buyer_data_internal(jsonb) OWNER TO postgres;

-- SOURCE: blueprint/availability.sql
CREATE OR REPLACE FUNCTION public.blueprint_form_product_catalog_internal(p_form bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',p.id,'title',p.title,'type_title',pt.title,'price',p.price,
  'currency_code',p.currency_code,'maximum',p.maximum,'buyer_fields',coalesce(p.buyer_fields,'[]'),'max_per_participant',public.effective_product_quantity_limit_internal(p.id,p.product_type,p.max_per_participant),
  'ordered_count',(SELECT count(*) FROM eshop.order_product_ticket opt WHERE opt.product=p.id),
  'is_dynamically_available',public.is_product_dynamically_available(p.id),
  'isAvailable',(availability.value->>'available')::bigint>0 AND public.is_product_dynamically_available(p.id)
 ) ORDER BY p.id),'[]'::jsonb)
 FROM public.blueprint_form_products_internal(p_form) offered JOIN eshop.products p ON p.id=offered.product
 LEFT JOIN eshop.product_types pt ON pt.id=p.product_type
 CROSS JOIN LATERAL (SELECT public.blueprint_product_availability_internal(p.id) AS value) availability
 WHERE NOT p.is_hidden
$$;

-- SOURCE: emails/fakturoid_email_gate.sql
CREATE OR REPLACE FUNCTION public.enqueue_ticket_order_confirmation_v1(
  p_command_id uuid, p_occasion bigint, p_order_payload jsonb, p_language text
) RETURNS void LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_organization bigint;
  v_unit bigint;
  v_order_id bigint := (p_order_payload#>>'{order,id}')::bigint;
  v_await_fakturoid boolean;
BEGIN
  SELECT o.organization, o.unit INTO v_organization, v_unit
  FROM public.occasions o WHERE o.id = p_occasion;
  IF v_organization IS NULL OR p_command_id IS NULL OR v_order_id IS NULL
     OR p_order_payload IS NULL THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid ticket order effect';
  END IF;
  SELECT (coalesce((p_order_payload#>>'{order,payment_info,amount}')::numeric,0)>0)
    AND EXISTS (SELECT 1 FROM eshop.external_services es
                WHERE es.unit=v_unit AND es.type='FAKTUROID')
  INTO v_await_fakturoid;
  IF v_await_fakturoid THEN
    UPDATE eshop.orders SET state='preparing_payment', updated_at=now()
    WHERE id=v_order_id AND occasion=p_occasion AND state='ordered';
    IF NOT FOUND THEN
      RAISE check_violation USING MESSAGE='Fakturoid order is not ready for preparation';
    END IF;
  END IF;
  PERFORM public.enqueue_order_email('TICKET_ORDER_CONFIRMATION',jsonb_build_object(
    'systemOrderDelivery','checkout','command_id',p_command_id,'ticket_order',public.redact_product_buyer_data_internal(p_order_payload),'lang',coalesce(nullif(p_language,''),(SELECT CASE WHEN data->>'DEFAULT_LANGUAGE'='en' THEN 'en' ELSE 'cs' END FROM public.organizations WHERE id=v_organization),'cs'),
    'fakturoid_pending',v_await_fakturoid),v_organization,p_occasion,v_unit,
    CASE WHEN v_await_fakturoid THEN 'infinity'::timestamptz ELSE now() END);

END;
$$;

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
            IF first_currency_code IS NULL THEN first_currency_code:=result->>'currency_code';
            ELSIF first_currency_code IS DISTINCT FROM result->>'currency_code' THEN
              RAISE EXCEPTION '%',jsonb_build_object('code',1014,'message','Products in the order must have the same currency',
                'expected_currency',first_currency_code,'actual_currency',result->>'currency_code')::text;
            END IF;
            calculated_price:=calculated_price+(result->>'price')::numeric;
            v_total_deposit:=v_total_deposit+(result->>'deposit')::numeric;
            IF result->>'spot' IS NOT NULL THEN used_spots:=used_spots||jsonb_build_array((result->>'spot')::bigint); END IF;
            ticket_details:=ticket_details||jsonb_build_object('id',ticket_id,'ticket_symbol',v_ticket_symbol,
              'note',ticket_note,'products',result->'products');
        END LOOP;

        IF input_data ? 'discount' THEN
          v_discount:=public.apply_order_discount_internal(order_id,input_data,ticket_details);
          calculated_price:=(v_discount->>'price')::numeric;
          ticket_details:=v_discount->'tickets';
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
        IF v_total_deposit > 0 AND v_payment_policy->>'mode'<>'none' THEN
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
                    'deposit_amount', NULLIF(v_total_deposit, 0),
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

-- SOURCE: eshop/get_order_details_for_email.sql
CREATE OR REPLACE FUNCTION public.get_order_details_for_email(p_order_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
    result_data jsonb;
    v_changes jsonb;
    form_fields_data jsonb;
    form_data jsonb;
    form_key uuid;
    latest_history_id bigint;
    v_reply_to_email TEXT;
BEGIN
    -- Retrieve the order, occasion, payment info, and bank account as separate objects
    SELECT jsonb_build_object(
        'order', to_jsonb(o.*) || jsonb_build_object('data', o.data || jsonb_build_object(
          'tickets', public.order_tickets_with_seating_internal(o.id,o.data->'tickets'))),
        'occasion', to_jsonb(occ)||jsonb_build_object('locale',coalesce((SELECT data->>'DEFAULT_LANGUAGE' FROM public.organizations WHERE id=occ.organization),'cs')),
        -- Same statement snapshot as the ticket feature used by delivery.
        'wallet', jsonb_build_object(
          'feature',(SELECT f FROM jsonb_array_elements(occ.features) f WHERE f->>'code'='ticket'),
          'fingerprint',public.ticket_wallet_fingerprint(occ.id)),
        'payment_info', to_jsonb(pi.*)||jsonb_build_object('collectionAction',public.payment_collection_action_internal(o.id),'providerPayment',CASE WHEN public.payment_method_is_online_internal(pi.payment_method) THEN public.provider_order_payment_projection_internal(o.id) END),
        'bank_account', CASE
            WHEN upper(o.currency_code) = 'EUR'
              AND ba.id IS NOT NULL
              AND nullif(trim(ba.creditor_name), '') IS NULL
            THEN jsonb_set(
              to_jsonb(ba.*),
              '{creditor_name}',
              to_jsonb(left(trim(regexp_replace(org.title, '[[:space:][:cntrl:]]+', ' ', 'g')), 70))
            )
            ELSE to_jsonb(ba.*)
        END
    )
    INTO result_data
    FROM eshop.orders AS o
    LEFT JOIN public.occasions AS occ ON o.occasion = occ.id
    LEFT JOIN public.organizations AS org ON occ.organization = org.id
    LEFT JOIN eshop.payment_info AS pi ON o.payment_info = pi.id
    LEFT JOIN eshop.bank_accounts AS ba ON pi.bank_account = ba.id
    WHERE o.id = p_order_id;

    -- Check if the order was found
    IF result_data IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Order not found.');
    END IF;

    -- Call the function you provided to get the email
    SELECT get_reply_to_email_for_order(p_order_id) INTO v_reply_to_email;

    -- Add the email to the result data. jsonb_build_object handles NULLs gracefully.
    result_data := result_data || jsonb_build_object('reply_to', v_reply_to_email);


    v_changes := public.get_order_change_summary_v1(p_order_id);
    latest_history_id := (v_changes->>'latestHistoryId')::bigint;
    result_data := result_data || jsonb_build_object(
      'latest_history_id', latest_history_id,
      'reference_history', v_changes#>'{referenceOrder,data}',
      'order_changes', v_changes);

    -- Extract the form's unique key from the order's data
    form_key := (result_data->'order'->'data'->>'form')::uuid;

    -- If a form key exists, fetch all associated form fields
    IF form_key IS NOT NULL THEN
        -- 2. Modified query to fetch both form_fields and form_data at the same time
        SELECT
            jsonb_object_agg(ff.id, to_jsonb(ff.*)), -- All fields
            public.effective_form_metadata_internal(f.data, u.data) -- Communication metadata without analytics policy
        INTO
            form_fields_data,
            form_data
        FROM
            public.form_fields AS ff
        JOIN
            public.forms AS f ON ff.form = f.id
        JOIN public.occasions form_occasion ON form_occasion.id = f.occasion
        JOIN public.units u ON u.id = form_occasion.unit
        WHERE
            f.key = form_key
        GROUP BY
            f.id, u.data; -- Group by the form used for effective data

        -- If form fields were found, add them to the result data
        IF form_fields_data IS NOT NULL THEN
            result_data := result_data || jsonb_build_object('form_fields', form_fields_data);
        END IF;

        -- 3. Added this block to merge the form_data
        IF form_data IS NOT NULL THEN
            result_data := result_data || jsonb_build_object('form_data', form_data);
        END IF;
    END IF;

    -- Return a success response with the collected data
    RETURN jsonb_build_object('code', 200, 'data', public.redact_product_buyer_data_internal(result_data));

END;
$$;
-- The worker is the external consumer. Already-authorized definer commands
-- (contact repair) share this read owner without granting it to clients.
REVOKE ALL ON FUNCTION public.get_order_details_for_email(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_order_details_for_email(bigint) TO service_role;

-- SOURCE: eshop/get_product_for_authoring_v1.sql
CREATE OR REPLACE FUNCTION public.get_product_for_authoring_v1(p_product bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE oc bigint;
BEGIN
 SELECT occasion INTO oc FROM eshop.products WHERE id=p_product;
 IF auth.uid() IS NULL OR oc IS NULL OR public.can_read_orders(oc) IS NOT TRUE THEN
  RAISE insufficient_privilege USING MESSAGE='order editor view required'; END IF;
 RETURN (SELECT jsonb_build_object('id',p.id,'occasion',p.occasion,'product_type',p.product_type,
  'title',p.title,'description',p.description,'price',p.price,'currency_code',p.currency_code,'data',p.data,'buyer_fields',coalesce(p.buyer_fields,'[]'),'max_per_participant',p.max_per_participant,'allows_quantity',public.product_allows_quantity_internal(p.id,p.product_type),
  'is_hidden',p.is_hidden,'order',p."order",'maximum',p.maximum,'aggregate_version',coalesce(v.version,0),
  'inventory_contexts',coalesce((SELECT jsonb_agg(jsonb_build_object('inventory_context_id',pic.inventory_context,'quantity',pic.quantity) ORDER BY pic.inventory_context)
    FROM eshop.product_inventory_contexts pic WHERE pic.product=p.id),'[]'))
 FROM eshop.products p LEFT JOIN public.client_aggregate_versions v ON v.aggregate_type='product' AND v.scope_type='occasion'
 AND v.scope_id=p.occasion AND v.aggregate_id=p.id::text WHERE p.id=p_product);
END $$;
REVOKE ALL ON FUNCTION public.get_product_for_authoring_v1(bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_product_for_authoring_v1(bigint) TO authenticated;

-- SOURCE: eshop/get_products_and_types.sql
CREATE OR REPLACE FUNCTION public.get_products_and_types(p_occasion_id bigint)
RETURNS json
SET search_path = public, extensions AS $$
DECLARE
  product_types json;
  products json;
  offered_type_ids bigint[];
  referenced_type_ids bigint[];
  form_metadata jsonb;
BEGIN
  SELECT array_agg(DISTINCT ff.product_type) FILTER(WHERE NOT COALESCE(ff.is_hidden,false)),array_agg(DISTINCT ff.product_type) INTO offered_type_ids,referenced_type_ids FROM public.form_fields ff JOIN public.forms f ON f.id=ff.form WHERE f.occasion=p_occasion_id;
  SELECT jsonb_object_agg(type_id,refs) INTO form_metadata FROM (SELECT ff.product_type type_id,jsonb_agg(jsonb_build_object('title',COALESCE(f.title,ff.title),'fieldTitle',ff.title,'hidden',COALESCE(ff.is_hidden,false)) ORDER BY ff.id) refs FROM public.form_fields ff JOIN public.forms f ON f.id=ff.form WHERE f.occasion=p_occasion_id AND ff.product_type IS NOT NULL GROUP BY ff.product_type) metadata;
  -- Fetch product types filtered by occasion.
  SELECT json_agg(
           json_build_object(
             'id', pt.id,
             'type', pt.type,
             'title',pt.title,
             'occasion',pt.occasion,
             'admission',EXISTS(SELECT 1 FROM eshop.products ap JOIN eshop.spots asp ON asp.product=ap.id WHERE ap.product_type=pt.id),
             'forms',COALESCE(form_metadata->pt.id::text,'[]'::jsonb),
             'referenced',COALESCE(pt.id=ANY(referenced_type_ids),false),
             'offered',COALESCE(pt.id=ANY(offered_type_ids),false)
           )
         )
    INTO product_types
  FROM eshop.product_types pt
  WHERE pt.occasion = p_occasion_id;

  -- Fetch products whose product_type is in the filtered product types.
  SELECT json_agg(
           json_build_object(
             'id', p.id,
             'title', p.title,
             'short_title', p.data->>'short_title',
             'product_type', p.product_type,
             'data', p.data,'buyer_fields',coalesce(p.buyer_fields,'[]'),'max_per_participant',p.max_per_participant,
             'price', p.price,
             'currency_code', p.currency_code,
             'is_hidden', p.is_hidden,
             'order',p."order"
           )
         )
    INTO products
  FROM eshop.products p
  WHERE p.product_type IN (
    SELECT pt.id
    FROM eshop.product_types pt
    WHERE pt.occasion = p_occasion_id
  );

  RETURN json_build_object(
    'product_types', COALESCE(product_types, '[]'::json),
    'products', COALESCE(products, '[]'::json)
  );
END;
$$ LANGUAGE plpgsql;

-- SOURCE: eshop/get_products_and_types_for_occasion.sql
CREATE OR REPLACE FUNCTION public.get_product_catalog_data_internal(
 p_occasion bigint,p_after bigint DEFAULT NULL,p_limit integer DEFAULT NULL)
RETURNS json LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = public, extensions AS $$
DECLARE
  product_types json;
  products json;
  inventory_pools_data json;
  inventory_contexts_data json;
  product_inventory_contexts_data json;
  forms_data json;
  occ_id bigint := p_occasion;
  selected_ids bigint[];
  next_id bigint;
BEGIN
  IF p_limit IS NOT NULL AND (p_limit<1 OR p_limit>100) OR p_after IS NOT NULL AND p_after<1 THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid catalog page';
  END IF;
  SELECT coalesce(array_agg(id ORDER BY id),'{}'::bigint[]) INTO selected_ids
  FROM (SELECT p.id FROM eshop.products p JOIN eshop.product_types pt ON pt.id=p.product_type
        WHERE pt.occasion=occ_id AND p.occasion=occ_id AND (p_after IS NULL OR p.id>p_after)
        ORDER BY p.id LIMIT CASE WHEN p_limit IS NULL THEN NULL ELSE p_limit+1 END) selected;
  IF cardinality(selected_ids)>p_limit THEN
    selected_ids:=selected_ids[1:p_limit];
    next_id:=selected_ids[p_limit];
  END IF;
  -- A page must never silently truncate inventory assignments. The existing
  -- product DTO supports up to 1000 assignments per product.
  IF p_limit IS NOT NULL AND EXISTS(SELECT 1 FROM eshop.product_inventory_contexts
       WHERE product=ANY(selected_ids) GROUP BY product HAVING count(*)>1000) THEN
    RAISE program_limit_exceeded USING MESSAGE='product inventory assignments exceed catalog page contract';
  END IF;

  product_types:=public.get_product_type_rows_internal(occ_id,
    CASE WHEN p_limit IS NULL THEN NULL ELSE ARRAY(SELECT product_type FROM eshop.products WHERE id=ANY(selected_ids)) END)::json;

  -- Fetch all products for the given occasion, including form IDs
  SELECT json_agg(
           json_build_object(
             'id', p.id,
            'aggregate_version',coalesce((SELECT version FROM public.client_aggregate_versions WHERE aggregate_type='product' AND scope_type='occasion' AND scope_id=p.occasion AND aggregate_id=p.id::text),0),
             'title', p.title,
             'description', p.description,
             'short_title', p.data->>'short_title',
             'product_type', p.product_type,
             'data', p.data,'buyer_fields',coalesce(p.buyer_fields,'[]'),'max_per_participant',p.max_per_participant,'allows_quantity',public.product_allows_quantity_internal(p.id,p.product_type),
             'price', p.price,
             'price_changes', (SELECT COALESCE(json_agg(pc ORDER BY pc.change_time,pc.id),'[]'::json)
               FROM eshop.planned_changes pc WHERE pc.subject_id=p.id AND pc.change_type='products.price' AND NOT pc.applied),
             'visibility_changes', (SELECT COALESCE(json_agg(pc ORDER BY pc.change_time,pc.id),'[]'::json)
               FROM eshop.planned_changes pc WHERE pc.subject_id=p.id AND pc.change_type='products.is_hidden' AND NOT pc.applied),
             'currency_code', p.currency_code,
             'is_hidden', p.is_hidden,
             'is_used_in_blueprint', EXISTS (SELECT 1 FROM eshop.spots s WHERE s.product=p.id AND s.occasion=occ_id),
             'order', p."order",
             'maximum', p.maximum,
             'form_ids', (
               SELECT COALESCE(json_agg(DISTINCT ff.form ORDER BY ff.form), '[]'::json)
               FROM public.form_fields ff JOIN public.forms f ON f.id=ff.form
               WHERE ff.product_type = p.product_type AND f.occasion=occ_id
             ),
             -- These are product-ticket relationship rows, never unique people
             -- or order counts. Preserve historical all-state ordered_count.
             'ordered_count', sales.ordered_count,
             'paid_count', sales.paid_count,
             'sent_count', sales.sent_count,
             'purchased_count', sales.purchased_count
           ) ORDER BY p.id
         )
    INTO products
  FROM eshop.products p
  CROSS JOIN LATERAL (
    SELECT count(*) ordered_count,
      count(*) FILTER(WHERE o.state='paid') paid_count,
      count(*) FILTER(WHERE o.state='sent') sent_count,
      count(*) FILTER(WHERE o.state IN ('paid','sent')) purchased_count
    FROM eshop.order_product_ticket opt LEFT JOIN eshop.orders o ON o.id=opt."order"
    WHERE opt.product=p.id
  ) sales
  WHERE p.id=ANY(selected_ids);

  -- Fetch all inventory pools for the occasion
  SELECT json_agg(ip.*)
  INTO inventory_pools_data
  FROM public.inventory_pools ip
  WHERE ip.occasion = occ_id AND p_limit IS NULL;

  inventory_contexts_data:=public.get_product_context_rows_internal(occ_id,
    CASE WHEN p_limit IS NULL THEN NULL ELSE ARRAY(SELECT inventory_context FROM eshop.product_inventory_contexts WHERE product=ANY(selected_ids)) END,
    p_limit IS NULL)::json;

  -- Fetch all links between products and inventory contexts for the occasion
  SELECT json_agg(pic.*)
  INTO product_inventory_contexts_data
  FROM eshop.product_inventory_contexts pic
  JOIN eshop.products p ON pic.product = p.id
  JOIN eshop.product_types pt ON p.product_type = pt.id
  WHERE pt.occasion = occ_id AND p.id=ANY(selected_ids);

  -- Fetch only the id, title, and link for each form associated with the occasion
  SELECT json_agg(
           json_build_object(
             'id', f.id,
             'title', f.title
           )::jsonb || CASE WHEN p_limit IS NULL THEN jsonb_build_object('link',f.link) ELSE '{}'::jsonb END
         )
    INTO forms_data
  FROM public.forms f
  WHERE f.occasion = occ_id AND (p_limit IS NULL OR EXISTS(
    SELECT 1 FROM public.form_fields ff JOIN eshop.products p ON p.product_type=ff.product_type
    WHERE ff.form=f.id AND p.id=ANY(selected_ids)));
  IF p_limit IS NOT NULL AND json_array_length(coalesce(forms_data,'[]'::json))>1000 THEN
    RAISE program_limit_exceeded USING MESSAGE='form references exceed catalog page contract';
  END IF;

  RETURN json_build_object(
    'server_time', clock_timestamp(),
    'nextCursor',next_id,
    'price_waves', CASE WHEN p_limit IS NULL THEN public.get_product_price_waves_internal(occ_id)->'waves' ELSE '[]'::jsonb END,
    'product_types', COALESCE(product_types, '[]'::json),
    'products', COALESCE(products, '[]'::json),
    'inventory_pools', COALESCE(inventory_pools_data, '[]'::json),
    'inventory_contexts', COALESCE(inventory_contexts_data, '[]'::json),
    'product_inventory_contexts', COALESCE(product_inventory_contexts_data, '[]'::json),
    'forms', COALESCE(forms_data, '[]'::json)
  );
END;
$$;

-- SOURCE: eshop/materialize_ticket_products_internal_v1.sql
-- Private product materializer. Callers normalize selection, lock capacity/products,
-- and determine ticket identity first. It never creates an order or a ticket.
CREATE OR REPLACE FUNCTION public.materialize_ticket_products_internal_v1(
 order_id bigint,form_id bigint,ticket_id bigint,ticket_data jsonb,spot_secret uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 is_editor boolean; occasion_id bigint; spot_data record; spot_product record; spot_id bigint;
 spot_product_id bigint;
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

            BEGIN
                PERFORM public.assert_single_ticket_admission_internal(products_array);
            EXCEPTION WHEN raise_exception THEN
                IF SQLERRM<>'ADMISSION_MULTIPLE_PRODUCTS' THEN RAISE; END IF;
                RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode',SQLERRM)::text;
            END;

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

-- SOURCE: eshop/swap_spot_tickets.sql
CREATE OR REPLACE FUNCTION public._swap_spots_update_ticket(
    p_opt_id BIGINT,
    p_new_product_id BIGINT,
    p_new_spot_id BIGINT
)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
    opt RECORD;
    ord RECORD;
    original_product_id BIGINT;
    original_product_json JSONB;
    original_price NUMERIC;

    new_product_json JSONB;
    new_price NUMERIC;
    new_data JSONB;
    new_order_price NUMERIC;

    price_delta NUMERIC;
    now_time TIMESTAMP WITH TIME ZONE := NOW();
BEGIN
    -- 1. Get current ticket and order data
    SELECT * INTO opt FROM eshop.order_product_ticket WHERE id = p_opt_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Order Product Ticket % not found', p_opt_id; END IF;

    PERFORM public.check_ticket_is_mutable(opt.ticket);
    PERFORM public.check_batch_ticket_print_immutable_internal(ARRAY[opt.ticket]);
    SELECT * INTO ord FROM eshop.orders WHERE id = opt."order" FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Order % not found', opt."order"; END IF;

    PERFORM public.assert_order_discount_unchanged_internal(ord.id);
    IF public.ticket_admission_integrity_internal(ord.id,opt.ticket)->>'reason' IS NOT NULL
       OR NOT EXISTS(SELECT 1 FROM eshop.products p JOIN eshop.product_types pt ON pt.id=p.product_type
         WHERE p.id=p_new_product_id AND p.occasion=ord.occasion AND pt.occasion=ord.occasion AND pt.type='spot')
       OR NOT EXISTS(SELECT 1 FROM eshop.products p JOIN eshop.product_types pt ON pt.id=p.product_type
         WHERE p.id=opt.product AND pt.type='spot') THEN
        RAISE EXCEPTION 'ADMISSION_DATA_AMBIGUOUS';
    END IF;
    IF ord.form IS NOT NULL THEN
        IF p_new_spot_id IS NULL OR EXISTS(SELECT 1 FROM eshop.blueprint_seat_bindings WHERE spot=p_new_spot_id) THEN
            PERFORM public.assert_admission_seating_internal(ord.form,p_new_product_id,p_new_spot_id);
        ELSIF EXISTS(SELECT 1 FROM eshop.spots target
          JOIN eshop.spots source ON source.order_product_ticket=opt.id AND source.blueprint IS NOT NULL
          WHERE target.id=p_new_spot_id AND target.blueprint IS DISTINCT FROM source.blueprint) THEN
            RAISE EXCEPTION 'ADMISSION_SOURCE_REQUIRES_SEATING';
        END IF;
        PERFORM public.assert_ticket_required_products_internal(ord.form, ARRAY(
          SELECT product FROM eshop.order_product_ticket WHERE "order"=ord.id AND ticket=opt.ticket AND id<>opt.id AND product IS NOT NULL
          UNION ALL SELECT p_new_product_id));
    END IF;
    original_product_id := opt.product;

    -- 2. Find the *original* product JSON and price from the order_ids.data
    SELECT prod, (prod->>'price')::numeric
    INTO original_product_json, original_price
    FROM jsonb_array_elements(ord.data->'tickets') tckt,
         jsonb_array_elements(tckt->'products') prod
    WHERE (tckt->>'id')::bigint = opt.ticket
      AND (prod->>'id')::bigint = original_product_id;

    IF original_price IS NULL THEN
        RAISE EXCEPTION 'Could not find original price for product % on ticket %', original_product_id, opt.ticket;
    END IF;

    -- 3. Generate the *new* product JSON
    new_product_json := public._swap_spots_generate_product_json(p_new_product_id, p_new_spot_id)
      || jsonb_build_object('order_product_ticket_id',opt.id,'base_price',
        (SELECT price FROM eshop.products WHERE id=p_new_product_id),'discount_amount',0);
    IF original_product_id=p_new_product_id THEN
        new_product_json:=new_product_json||jsonb_strip_nulls(jsonb_build_object(
            'buyer_fields',original_product_json->'buyer_fields','buyer_answers',original_product_json->'buyer_answers'));
    ELSE
        -- A move can retain a configured admission, but cannot supply another
        -- buyer's choices when exchanging it for a different configured item.
        PERFORM public.product_buyer_answers_internal(p.id,p.buyer_fields,NULL)
         FROM eshop.products p WHERE p.id=p_new_product_id;
        new_product_json:=new_product_json||jsonb_strip_nulls(jsonb_build_object('buyer_fields',
         (SELECT nullif(buyer_fields,'[]') FROM eshop.products WHERE id=p_new_product_id)));
    END IF;
    new_price := (new_product_json->>'price')::numeric;
    IF new_product_json->>'currency_code' IS DISTINCT FROM ord.currency_code THEN
      RAISE EXCEPTION 'BLUEPRINT_CURRENCY_MISMATCH'; END IF;

    -- 4. Check if an update is even needed.
    -- If the new JSON is identical to the old, nothing needs to be done.
    IF original_product_json = new_product_json THEN
        RETURN;
    END IF;

    -- 5. Calculate the final price delta
    price_delta := new_price - original_price;
    new_order_price := COALESCE(ord.price, 0) + price_delta;

    -- 6. Build the new order_ids.data JSON
    new_data := jsonb_set(
        ord.data,
        '{tickets}',
        (SELECT jsonb_agg(
            -- Find the matching ticket
            CASE WHEN (tckt->>'id')::bigint = opt.ticket
            THEN jsonb_set(
                tckt,
                '{products}',
                (SELECT jsonb_agg(
                    -- Find the matching product and replace it
                    CASE
                        WHEN (prod->>'id')::bigint = original_product_id
                        THEN new_product_json -- Swap in the new product JSON
                        ELSE prod
                    END
                ) FROM jsonb_array_elements(tckt->'products') prod)
            )
            ELSE tckt
            END
        ) FROM jsonb_array_elements(ord.data->'tickets') tckt)
    );

    -- 7. Perform all database updates

    -- Update payment info
    IF price_delta <> 0 THEN
        IF EXISTS(SELECT 1 FROM eshop.payment_info WHERE id=ord.payment_info AND public.payment_method_is_online_internal(payment_method)) THEN
            RAISE EXCEPTION 'STRIPE_ORDER_PRICE_IMMUTABLE'; END IF;
        UPDATE eshop.payment_info SET amount = amount + price_delta WHERE id = ord.payment_info;
    END IF;

    -- Update the order itself
    UPDATE eshop.orders
    SET
        price = new_order_price,
        data = new_data,
        updated_at = now_time
    WHERE id = ord.id;

    -- Update the link table
    UPDATE eshop.order_product_ticket
    SET
        product = p_new_product_id, base_price=new_price, net_price=new_price
    WHERE id = p_opt_id;

    -- The aggregate swap reconciles each affected order once, after all seat
    -- pairs have their final products and totals, and appends one final snapshot.

END;
$$;

-- SOURCE: eshop/update_product.sql
CREATE OR REPLACE FUNCTION public.update_product_internal_v1(p_input JSONB)
RETURNS BIGINT LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_product_id BIGINT;
  v_occasion_id BIGINT;
  v_product_type_id BIGINT;
  v_existing_price NUMERIC;
  v_input_price NUMERIC;
  v_effective_price NUMERIC;
  v_input_deposit NUMERIC;
  v_existing_hidden boolean;
  v_existing_type bigint;
  v_primary_forms bigint[];
  v_primary_form bigint;
BEGIN
  -- Extract product id from the input JSON
  v_product_id := (p_input->>'id')::BIGINT;

  -- Try to find the product to determine if we are updating or creating.
  -- This also gets the *current* occasion for the permission check on UPDATE.
  IF v_product_id IS NOT NULL THEN
    SELECT pt.occasion, p.price, p.is_hidden, p.product_type
    INTO v_occasion_id, v_existing_price, v_existing_hidden, v_existing_type
    FROM eshop.products p
    JOIN eshop.product_types pt ON p.product_type = pt.id
    WHERE p.id = v_product_id FOR UPDATE OF p;
  END IF;

  -- CASE 1: Product was found (v_product_id was not null and existed)
  IF FOUND THEN
    -- We are UPDATING.

    -- Ensure the caller has permission to edit this product's *current* occasion.
    -- This function is expected to raise an exception on failure.
    PERFORM public.check_is_editor_order_on_occasion(v_occasion_id);

    SELECT coalesce(array_agg(DISTINCT ff.form),'{}'::bigint[]) INTO v_primary_forms
    FROM public.form_fields ff JOIN eshop.product_types pt ON pt.id=ff.product_type
    JOIN eshop.products p ON p.product_type=pt.id
    WHERE p.id=v_product_id AND pt.type='spot';

    -- VALIDATION: deposit amount must be less than effective price (input price overrides existing)
    v_input_price := NULLIF(p_input->>'price', '')::NUMERIC;
    v_effective_price := COALESCE(v_input_price, v_existing_price);
    v_input_deposit := NULLIF(p_input->'data'->'deposit'->>'amount', '')::NUMERIC;
    IF v_input_deposit IS NOT NULL AND v_input_deposit > 0
       AND v_effective_price IS NOT NULL AND v_input_deposit >= v_effective_price THEN
      RAISE EXCEPTION '%', jsonb_build_object(
          'code', 'DEPOSIT_AMOUNT_TOO_HIGH',
          'message', 'Deposit amount (' || v_input_deposit || ') must be less than price (' || v_effective_price || ').'
      )::text;
    END IF;

    PERFORM public.validate_product_price_update(v_product_id,v_effective_price,
      COALESCE(p_input->'data',(SELECT data FROM eshop.products WHERE id=v_product_id)),
      COALESCE(p_input->>'currency_code',(SELECT currency_code FROM eshop.products WHERE id=v_product_id)));
    -- A product with schedules cannot silently move to another occasion/type.
    IF EXISTS (SELECT 1 FROM eshop.planned_changes WHERE subject_id=v_product_id
      AND change_type IN('products.price','products.is_hidden') AND NOT applied) AND (
      NULLIF(p_input->>'occasion','')::bigint IS DISTINCT FROM v_occasion_id AND p_input->>'occasion' IS NOT NULL
      OR NULLIF(p_input->>'product_type','')::bigint IS DISTINCT FROM
        (SELECT product_type FROM eshop.products WHERE id=v_product_id) AND p_input->>'product_type' IS NOT NULL
    ) THEN RAISE EXCEPTION 'CANCEL_PRICE_CHANGES_BEFORE_PRODUCT_MOVE'; END IF;

    IF p_input->>'product_type' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.product_types WHERE id=(p_input->>'product_type')::bigint AND occasion=v_occasion_id) THEN RAISE EXCEPTION 'Product type occasion mismatch'; END IF;
    IF p_input->>'occasion' IS NOT NULL AND (p_input->>'occasion')::bigint<>v_occasion_id THEN RAISE EXCEPTION 'Product occasion cannot change'; END IF;
    -- Update only the fields that are provided in the input JSON.
    -- COALESCE is used to keep the existing value if a new one isn't provided.
    -- NULLIF is added to safely handle empty strings '' during casting.
    PERFORM 1 FROM public.occasions WHERE id=v_occasion_id FOR UPDATE;
    IF p_input ? 'product_type' AND NULLIF(p_input->>'product_type','')::bigint IS DISTINCT FROM (SELECT product_type FROM eshop.products WHERE id=v_product_id)
      AND EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE product=v_product_id)
    THEN RAISE EXCEPTION 'Purchased product type cannot change'; END IF;
    IF nullif(p_input->>'maximum','')::integer>0 AND
      nullif(p_input->>'maximum','')::integer<(SELECT count(*) FROM eshop.order_product_ticket WHERE product=v_product_id) THEN
      RAISE EXCEPTION 'PRODUCT_CAPACITY_BELOW_COMMITTED'; END IF;
    UPDATE eshop.products p
    SET
      occasion      = COALESCE(NULLIF(p_input->>'occasion', '')::BIGINT, p.occasion),
      title         = COALESCE(p_input->>'title',         p.title),
      description   = COALESCE(p_input->>'description',   p.description),
      price         = COALESCE(NULLIF(p_input->>'price', '')::NUMERIC, p.price),
      currency_code = COALESCE(p_input->>'currency_code', p.currency_code),
      buyer_fields  = COALESCE(p_input->'buyer_fields',p.buyer_fields),
      max_per_participant = COALESCE(public.product_quantity_limit_internal(p_input->'max_per_participant'),p.max_per_participant),
      data          = COALESCE(p_input->'data',           p.data),
      product_type  = COALESCE(NULLIF(p_input->>'product_type', '')::BIGINT, p.product_type),
      "order"       = COALESCE(NULLIF(p_input->>'order', '')::INT,  p."order"),
      maximum       = COALESCE(NULLIF(p_input->>'maximum', '')::INT, p.maximum),
      is_hidden     = COALESCE(NULLIF(p_input->>'is_hidden', '')::BOOLEAN, p.is_hidden),
      updated_at    = NOW()
    WHERE p.id = v_product_id;

    -- Catalog details do not change form structure. Older seated forms may
    -- retain a hidden catalog field; only visibility/type edits can remove
    -- their primary offer and need the structural guard.
    IF COALESCE(NULLIF(p_input->>'is_hidden','')::boolean,v_existing_hidden)
         IS DISTINCT FROM v_existing_hidden
      OR COALESCE(NULLIF(p_input->>'product_type','')::bigint,v_existing_type)
         IS DISTINCT FROM v_existing_type THEN
      FOREACH v_primary_form IN ARRAY v_primary_forms LOOP
        PERFORM public.assert_form_primary_products_internal(v_primary_form);
      END LOOP;
    END IF;

    -- Return the ID of the updated product on success.
    IF p_input ? 'inventory_contexts' THEN
      PERFORM public.update_product_inventory_contexts_internal_v1(v_product_id,p_input->'inventory_contexts');
    END IF;
    IF NOT (p_input ? 'inventory_contexts') THEN
      PERFORM public.advance_ticketing_authoring_version_internal_v1('product',v_occasion_id,v_product_id);
    END IF;
    PERFORM public.notification_center_product_capacity_internal(v_product_id);
    PERFORM public.enqueue_wallet_scope_internal(v_occasion_id);
    PERFORM public.assert_product_quantity_config_internal(v_product_id);
    RETURN v_product_id;

  -- CASE 2: Product was NOT found (v_product_id was NULL or was an ID that doesn't exist)
  ELSE
    -- We are CREATING, as per the request.

    -- 1. Get the product_type from the JSON.
    v_product_type_id := (p_input->>'product_type')::BIGINT;

    -- 2. Validate product_type is provided (it's required for creation).
    IF v_product_type_id IS NULL THEN
      RAISE EXCEPTION '%', jsonb_build_object(
          'code', 'PRD422',
          'message', 'Field "product_type" is required when creating a new product.'
      )::text;
    END IF;

    -- 3. Find the occasion for the *new* product_type to check permissions.
    SELECT occasion
    INTO v_occasion_id
    FROM eshop.product_types
    WHERE id = v_product_type_id;

    -- 4. Handle invalid product_type.
    IF NOT FOUND THEN
      RAISE EXCEPTION '%', jsonb_build_object(
          'code', 'PTY404',
          'message', 'Product type with ID ' || v_product_type_id || ' not found.'
      )::text;
    END IF;

    -- 5. Ensure the caller has permission to create a product on this occasion.
    PERFORM public.check_is_editor_order_on_occasion(v_occasion_id);

    -- 6. VALIDATION: deposit amount must be less than price (both from input on CREATE)
    v_input_price := NULLIF(p_input->>'price', '')::NUMERIC;
    v_input_deposit := NULLIF(p_input->'data'->'deposit'->>'amount', '')::NUMERIC;
    IF v_input_deposit IS NOT NULL AND v_input_deposit > 0
       AND v_input_price IS NOT NULL AND v_input_deposit >= v_input_price THEN
      RAISE EXCEPTION '%', jsonb_build_object(
          'code', 'DEPOSIT_AMOUNT_TOO_HIGH',
          'message', 'Deposit amount (' || v_input_deposit || ') must be less than price (' || v_input_price || ').'
      )::text;
    END IF;

    PERFORM public.validate_product_price(v_input_price,p_input->'data',p_input->>'currency_code');

    -- 7. Insert the new product.
    -- We ignore the `id` from the JSON (v_product_id) and let the sequence generate a new one.
    -- We use NULLIF to safely cast potentially empty strings.
    INSERT INTO eshop.products (
      occasion,
      title,
      description,
      price,
      currency_code,
      data, buyer_fields, max_per_participant,
      product_type,
      "order",
      maximum,
      is_hidden
      -- created_at and updated_at are assumed to have defaults (e.g., NOW())
    )
    VALUES (
      v_occasion_id,
      p_input->>'title',
      p_input->>'description',
      NULLIF(p_input->>'price', '')::NUMERIC,
      p_input->>'currency_code',
      p_input->'data', p_input->'buyer_fields',coalesce(public.product_quantity_limit_internal(p_input->'max_per_participant'),1),
      v_product_type_id, -- We already extracted and validated this
      NULLIF(p_input->>'order', '')::INT,
      NULLIF(p_input->>'maximum', '')::INT,
      -- Default to 'false' if is_hidden is not provided on create
      COALESCE(NULLIF(p_input->>'is_hidden', '')::BOOLEAN, false)
    )
    RETURNING id INTO v_product_id; -- Get the newly created ID

    -- Return the ID of the newly created product.
    IF p_input ? 'inventory_contexts' THEN
      PERFORM public.update_product_inventory_contexts_internal_v1(v_product_id,p_input->'inventory_contexts');
    END IF;
    IF NOT (p_input ? 'inventory_contexts') THEN
      PERFORM public.advance_ticketing_authoring_version_internal_v1('product',v_occasion_id,v_product_id);
    END IF;
    PERFORM public.notification_center_product_capacity_internal(v_product_id);
    PERFORM public.enqueue_wallet_scope_internal(v_occasion_id);
    PERFORM public.assert_product_quantity_config_internal(v_product_id);
    RETURN v_product_id;

  END IF;
END;
$$;

-- SOURCE: eshop_discounts/quote.sql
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
 RETURN result||jsonb_build_object('fingerprint',encode(extensions.digest(convert_to(jsonb_build_object('quote',result,'policy',policy,'form',f.id,'selection',public.without_product_customization_internal(p_input->'ticket'))::text,'UTF8'),'sha256'),'hex'));
END $$;

-- SOURCE: eshop_forms/admin_form_orders.sql
CREATE OR REPLACE FUNCTION public.preview_form_order_internal(p_form bigint,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE result jsonb; quote jsonb; facts jsonb; snap jsonb;
BEGIN
 -- Both entry points hold the catalog locks. Bind the administrative quote
 -- to the current sale configuration, including blueprint-only products.
 facts:=public.form_order_facts_internal(p_form)||jsonb_build_object(
   'formRevision',public.get_customer_form_revision_internal(p_form,'sale'));
 BEGIN
  result:=public.create_ticket_order_command_internal(public.form_order_input_internal(p_form,p_input),extensions.gen_random_uuid(),extensions.gen_random_uuid(),jsonb_build_object('form',p_form,'actor',auth.uid()));
  IF (result->>'code')::int=200 THEN quote:=public.form_order_quote_internal((result#>>'{data,order,id}')::bigint); END IF;
  RAISE SQLSTATE 'P0F90' USING MESSAGE='rollback administrative order quote';
 EXCEPTION WHEN SQLSTATE 'P0F90' THEN NULL; END;
 IF (result->>'code')::int<>200 THEN RETURN jsonb_build_object('code',422,'reason','ORDER_NOT_CREATABLE'); END IF;
 RETURN jsonb_build_object('code',200,'quote',quote,'confirmationHash',encode(extensions.digest(
  jsonb_build_object('actor',auth.uid(),'form',p_form,'input',p_input,'facts',facts,'quote',quote)::text,'sha256'),'hex'));
END $$;

-- SOURCE: eshop_forms/duplicate_form_to_occasion.sql
CREATE OR REPLACE FUNCTION public.duplicate_form_to_occasion_internal_v1(
    source_form_id BIGINT,
    target_occasion_link TEXT,
    p_locale TEXT DEFAULT 'en'
)
RETURNS BIGINT -- Returns the ID of the new form
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    user_id UUID := auth.uid();
    target_occasion_id BIGINT;
    target_organization_id BIGINT;
    source_occasion_id BIGINT;
    source_unit_id BIGINT;
    has_source_permission BOOLEAN;
    has_target_permission BOOLEAN;
    new_form_id BIGINT;
    page_map jsonb;
    v_new_form_link TEXT;
    form_field_record RECORD;
    new_product_type_id BIGINT;
    product_record RECORD;
BEGIN
    -- Step 1: Resolve the target occasion ID and its organization ID from its link.
    SELECT id, organization INTO target_occasion_id, target_organization_id
    FROM public.occasions WHERE id = public.resolve_occasion_link_internal(target_occasion_link);
    IF target_occasion_id IS NULL THEN
        RAISE EXCEPTION 'Target occasion not found for link: %', target_occasion_link;
    END IF;

    PERFORM public.check_occasion_writable(target_occasion_id);

    PERFORM public.notification_center_initialized_internal(target_organization_id);
    -- Step 2: Get the source occasion and unit IDs for permission checking.
    SELECT f.occasion, o.unit
    INTO source_occasion_id, source_unit_id
    FROM public.forms f
    JOIN public.occasions o ON f.occasion = o.id
    WHERE f.id = source_form_id;

    IF source_occasion_id IS NULL THEN
        RAISE EXCEPTION 'Source form not found.';
    END IF;

    -- Step 3: Check if the user has editor_view rights on the source occasion or its unit.
    SELECT public.can_copy_form_source(source_occasion_id)
    INTO has_source_permission;

    IF NOT has_source_permission THEN
        RAISE EXCEPTION 'Insufficient permissions to view the source form.';
    END IF;

    -- Step 4: Check if the user has editor rights on the target occasion.
    SELECT public.can_copy_form_target(target_occasion_id)
    INTO has_target_permission;

    IF NOT has_target_permission THEN
        RAISE EXCEPTION 'Insufficient permissions to create a form in the target occasion.';
    END IF;

    -- Step 6: Copy the main form record to the target occasion.
    INSERT INTO public.forms (title, data, occasion, type, bank_account, deadline_duration_seconds, is_open, link, blueprint, header, header_off,participant_capacity,waitlist_enabled,show_remaining_capacity,waitlist_offer_duration_seconds)
    SELECT
        public.copy_occasion_title_internal(title,p_locale),
        CASE WHEN source_unit_id IS DISTINCT FROM (SELECT unit FROM public.occasions WHERE id=target_occasion_id)
          THEN public.strip_form_payment_connections_internal(public.normalize_form_metadata_internal(data)) ELSE public.normalize_form_metadata_internal(data) END - 'sale_opening_notifications' - 'analytics',
        target_occasion_id,
        type,
        bank_account,
        deadline_duration_seconds,
        CASE WHEN source_unit_id IS DISTINCT FROM (SELECT unit FROM public.occasions WHERE id=target_occasion_id)
          AND data#>'{payments,bankEnabled}'='false'::jsonb THEN false ELSE is_open END,
        NULL,
        (SELECT b.id FROM eshop.blueprints b
          WHERE b.id = forms.blueprint
            AND b.occasion = target_occasion_id
            AND b.organization = target_organization_id),
        header,
        header_off,participant_capacity,waitlist_enabled,show_remaining_capacity,waitlist_offer_duration_seconds
    FROM public.forms
    WHERE id = source_form_id
    RETURNING id INTO new_form_id;

    UPDATE public.forms SET link=public.reserve_public_link_internal('form',new_form_id,NULL,true) WHERE id=new_form_id;

    -- Step 7: Loop through each field of the source form and perform a deep copy.
    page_map:=public.copy_form_pages_internal(source_form_id,new_form_id);
    FOR form_field_record IN
        SELECT ff.* FROM public.form_fields ff WHERE ff.form = source_form_id
          -- Empty hidden primary selectors are obsolete presentation fields.
          AND NOT (ff.type='product_type' AND ff.is_ticket_field AND ff.is_hidden AND EXISTS(SELECT 1 FROM eshop.product_types pt
            WHERE pt.id=ff.product_type AND pt.type='spot')
            AND NOT EXISTS(SELECT 1 FROM eshop.products p WHERE p.product_type=ff.product_type))
    LOOP
        -- Check if the field is linked to a product type.
        IF form_field_record.product_type IS NOT NULL THEN
            -- A) If yes, perform a deep copy of the product type and its products.
            INSERT INTO eshop.product_types (title, description, type, data, occasion, maximum)
            SELECT title, description, type, data, target_occasion_id, maximum
            FROM eshop.product_types
            WHERE id = form_field_record.product_type
            RETURNING id INTO new_product_type_id;

            FOR product_record IN
                SELECT * FROM eshop.products WHERE product_type = form_field_record.product_type
            LOOP
                INSERT INTO eshop.products (title, description, price, data, product_type, occasion, is_hidden, currency_code, "order", maximum,buyer_fields,max_per_participant)
                VALUES (
                    product_record.title, product_record.description, product_record.price, product_record.data,
                    new_product_type_id, target_occasion_id, product_record.is_hidden, product_record.currency_code,
                    product_record.order, product_record.maximum,product_record.buyer_fields,product_record.max_per_participant
                );
            END LOOP;

            INSERT INTO public.form_fields (title, description, data, type, is_required, form, is_hidden, "order", product_type, is_ticket_field, page_id)
            VALUES (
                form_field_record.title, form_field_record.description, form_field_record.data, form_field_record.type,
                form_field_record.is_required, new_form_id,
                CASE WHEN form_field_record.type='product_type' AND form_field_record.is_ticket_field AND EXISTS(SELECT 1 FROM eshop.product_types pt WHERE pt.id=form_field_record.product_type AND pt.type='spot')
                  THEN false ELSE form_field_record.is_hidden END, form_field_record.order,
                new_product_type_id, form_field_record.is_ticket_field, (page_map->>form_field_record.page_id::text)::uuid
            );
        ELSE
            -- B) If not, perform a simple copy of the form field.
            INSERT INTO public.form_fields (title, description, data, type, is_required, form, is_hidden, "order", product_type, is_ticket_field, page_id)
            VALUES (
                form_field_record.title, form_field_record.description, form_field_record.data, form_field_record.type,
                form_field_record.is_required, new_form_id, form_field_record.is_hidden, form_field_record.order,
                NULL, form_field_record.is_ticket_field, (page_map->>form_field_record.page_id::text)::uuid
            );
        END IF;
    END LOOP;

    -- Step 8: Return the ID of the newly created form.
    PERFORM public.notification_center_form_created_internal(new_form_id);
    PERFORM public.assert_form_seating_source_internal(new_form_id);
    PERFORM public.assert_form_primary_products_internal(new_form_id);
    RETURN new_form_id;
END;
$$;

-- SOURCE: eshop_forms/form_pages.sql
CREATE OR REPLACE FUNCTION public.check_customer_form_revision_internal(p_form bigint,p_mode text,p_input jsonb)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE revision text:=p_input->>'form_revision';
BEGIN
 IF p_mode<>'waitlist' AND public.form_buyer_product_config_internal(p_form) IS NOT NULL THEN
  IF NOT coalesce(p_input->'client_capabilities' ? 'product_buyer_fields_v1',false) THEN
   RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','PRODUCT_BUYER_FIELDS_CLIENT_UPDATE_REQUIRED')::text;
  ELSIF revision IS NULL THEN RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','FORM_DEFINITION_CHANGED')::text; END IF;
 END IF;
 IF revision IS NULL AND EXISTS(SELECT 1 FROM public.form_pages WHERE form=p_form) THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode',
   CASE WHEN coalesce(p_input->'client_capabilities' ? 'form_pages_v1',false)
   THEN 'FORM_DEFINITION_CHANGED' ELSE 'FORM_PAGES_CLIENT_UPDATE_REQUIRED' END);
 END IF;
 IF revision IS NOT NULL AND revision IS DISTINCT FROM public.get_customer_form_revision_internal(p_form,p_mode) THEN
  RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','FORM_DEFINITION_CHANGED');
 END IF;
END;
$$;
CREATE OR REPLACE FUNCTION public.get_customer_form_revision_internal(p_form bigint,p_mode text)
RETURNS text LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT encode(extensions.digest((jsonb_build_array(p_form,CASE WHEN p_mode IN ('offer','waitlist') THEN p_mode ELSE 'sale' END,public.get_form_pages_internal(p_form),
   f.blueprint,coalesce((
    SELECT jsonb_agg(jsonb_build_array(ff.id,ff.page_id,ff."order",ff.type,ff.is_required,
     ff.is_hidden,ff.is_ticket_field,ff.product_type,ff.data,
     (SELECT jsonb_agg(product.id ORDER BY product."order",product.id)
      FROM eshop.products product WHERE product.product_type=ff.product_type AND NOT product.is_hidden)) ORDER BY ff."order",ff.id)
    FROM public.form_fields ff WHERE ff.form=p_form AND (NOT ff.is_hidden OR ff.type='ticket')
      AND (p_mode<>'waitlist' OR (ff.type NOT IN ('spot','product_type') AND ff.product_type IS NULL
        AND coalesce(ff.data->'product_dependent','false')<>'true'))
   ),'[]')) || CASE WHEN p_mode='waitlist' OR config.value IS NULL THEN '[]'::jsonb
    ELSE jsonb_build_array(config.value) END)::text,'sha256'),'hex')
 FROM public.forms f CROSS JOIN LATERAL (SELECT public.form_buyer_product_config_internal(f.id) value) config WHERE f.id=p_form;
$$;

-- SOURCE: eshop_forms/get_form_by_link.sql
CREATE OR REPLACE FUNCTION public.get_form_bundle_internal(p_form_id bigint,p_allow_closed boolean DEFAULT false)
RETURNS JSON LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = public, extensions AS $$
DECLARE
    allData JSON;
    generated_secret UUID := gen_random_uuid();
    form_exists BOOLEAN;
    is_editor_view BOOLEAN := false;
    occ_id BIGINT;
BEGIN
    -- Check if the form exists
    SELECT EXISTS (
        SELECT 1
        FROM public.forms
        WHERE id = p_form_id
    ) INTO form_exists;

    IF NOT form_exists THEN
        RETURN jsonb_build_object(
            'code', 404,
            'message', 'Form does not exist.'
        );
    END IF;

    SELECT occasion INTO occ_id FROM public.forms WHERE id = p_form_id;
    IF public.is_demo_occasion(occ_id) AND NOT public.can_read_demo_occasion(occ_id) THEN
        RETURN jsonb_build_object('code',404,'message','Form does not exist.');
    END IF;
    is_editor_view := public.can_read_orders(occ_id);


    IF NOT p_allow_closed AND NOT is_editor_view AND NOT EXISTS (
        SELECT 1
        FROM public.forms
        WHERE id = p_form_id AND is_open = true
    ) THEN
        -- If the form is closed, retrieve only the 'header_off' message
        SELECT jsonb_build_object(
            'code', 400,
            'data', jsonb_build_object(
                'organizationIdentity', (SELECT CASE WHEN o.organization=u.organization THEN public.get_verified_unit_identity_internal(u.id) END FROM public.occasions o JOIN public.units u ON u.id=o.unit WHERE o.id=f.occasion),
                'header_off', f.header_off,
                'seo', public.get_occasion_seo_data(f.link, 'form'),
                'is_open', f.is_open
            )
        )
        INTO allData
        FROM public.forms f
        WHERE f.id = p_form_id;

        RETURN allData;
    END IF;

    -- If the form is open, retrieve the full form data including dynamic product availability
    SELECT jsonb_build_object(
        'code', 200,
        'data', jsonb_build_object(
            'demo_simulation', public.is_demo_occasion(f.occasion),
            'organizationIdentity', CASE WHEN o.organization=(SELECT organization FROM public.units WHERE id=o.unit) THEN public.get_verified_unit_identity_internal(o.unit) END,
            'payments',public.form_payment_availability_internal(f.id),
            'capacity', public.get_form_capacity_snapshot_internal(f.id),
            'registrationMode',public.get_form_registration_mode_internal(f.id),
            'saleOpeningNotification',public.get_sale_opening_projection_internal(f.id),
            'participant_capacity',f.participant_capacity,'waitlist_enabled',f.waitlist_enabled,
            'show_remaining_capacity',f.show_remaining_capacity,'waitlist_offer_duration_seconds',f.waitlist_offer_duration_seconds,
            'id', f.id,
            'link', f.link,
            'key', f.key,
            'created_at', f.created_at,
            'data', public.get_effective_form_data(f.id),
            'type', f.type,
            'title', f.title,
            'seo', public.get_occasion_seo_data(f.link, 'form'),
            'is_open', f.is_open,
            'header', f.header,
            'header_off', f.header_off,
            'occasion', jsonb_build_object(
                'id', o.id,
                'title', o.title,
                'features', o.features,
                'start_time', o.start_time
            ),
            'blueprint', CASE WHEN jsonb_path_exists(o.features,
                '$[*] ? (@.code == "blueprint" && @.is_enabled == true)') THEN f.blueprint END,
            'deadline_duration_seconds', f.deadline_duration_seconds,
            'account_number', ba.account_number,
            'secret', generated_secret,
            'fields', (
                SELECT jsonb_agg(
                    jsonb_build_object(
                        'id', ff.id,
                        'page_id', ff.page_id,
                        'title', ff.title,
                        'description', ff.description,
                        'data', ff.data,
                        'type', ff.type,
                        'is_required', ff.is_required,
                        'is_hidden', ff.is_hidden,
                        'is_ticket_field', ff.is_ticket_field,
                        'order', ff."order",
                        'product_type_data', (
                            CASE
                                WHEN ff.product_type IS NOT NULL THEN
                                    jsonb_build_object(
                                        'id', pt.id,
                                        'title', pt.title,
                                        'description', pt.description,
                                        'type', pt.type,
                                        'data', pt.data,
                                        'occasion', pt.occasion,
                                        'products', (
                                            SELECT jsonb_agg(
                                                jsonb_build_object(
                                                    'id', p.id,
                                                    'title', p.title,
                                                    'description', p.description,
                                                    'price', p.price,
                                                    'currency_code', p.currency_code,
                                                    'data', p.data,'buyer_fields',coalesce(p.buyer_fields,'[]'),'max_per_participant',public.effective_product_quantity_limit_internal(p.id,p.product_type,p.max_per_participant),
                                                    'order', p."order",
                                                    'ordered_count', (
                                                        SELECT count(*)
                                                        FROM eshop.order_product_ticket opt
                                                        WHERE opt.product = p.id
                                                    ),
                                                    'maximum', p.maximum,
                                                    'requires_room_sex', CASE WHEN public.room_rules_feature_enabled_internal(o.features)
                                                       THEN public.room_product_requires_answer_internal(p.id) ELSE false END,
                                                    'is_dynamically_available', CASE
                                                        WHEN NOT is_product_dynamically_available(p.id) THEN false
                                                        WHEN NOT public.room_rules_feature_enabled_internal(o.features) THEN true
                                                        ELSE public.room_product_can_fit_internal(p.id) END
                                                ) ORDER BY COALESCE(p."order", 0)
                                            )
                                            FROM eshop.products p
                                            WHERE p.product_type = pt.id
                                              AND NOT p.is_hidden
                                        )
                                    )
                                ELSE NULL
                            END
                        )
                    ) ORDER BY COALESCE(ff."order", 0),ff.id
                )
                FROM public.form_fields ff
                LEFT JOIN eshop.product_types pt ON ff.product_type = pt.id
                -- For the structural ticket field, is_hidden disables ticket
                -- issuance, not the application and its nested price choices.
                WHERE ff.form = f.id AND (ff.is_hidden = false OR ff.type = 'ticket')
            )
        )
    )
    INTO allData
    FROM public.forms f
    LEFT JOIN eshop.bank_accounts ba ON f.bank_account = ba.id
    LEFT JOIN public.occasions o ON f.occasion = o.id
    WHERE f.id = p_form_id;

    RETURN jsonb_set(allData::jsonb,'{data}',(allData::jsonb->'data')||jsonb_build_object(
        'pages',public.get_form_pages_internal(p_form_id,coalesce(nullif(allData::jsonb#>'{data,fields}','null'),'[]')),
        'form_revision',public.get_customer_form_revision_internal(p_form_id,allData::jsonb#>>'{data,registrationMode}')
    ));
END;
$$;
CREATE OR REPLACE FUNCTION public.get_form_by_link(input_data jsonb)
RETURNS json LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE f bigint; policy jsonb; method text; bundle jsonb;
BEGIN
 f:=public.resolve_form_link_internal(input_data->>'form_link');
 bundle:=public.get_form_bundle_internal(f,false);
 IF bundle->>'code'='200' THEN
  IF coalesce(bundle#>>'{data,registrationMode}','regular')<>'waitlist'
   AND NOT coalesce(input_data->'client_capabilities' ? 'product_buyer_fields_v1',false)
   AND public.form_buyer_product_config_internal(f) IS NOT NULL THEN
   RETURN jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_FIELDS_CLIENT_UPDATE_REQUIRED',
    'data',jsonb_build_object('is_open',false,'header_off',
     '<p>Otevřete formulář na aktuálním webu Festappu nebo aktualizujte aplikaci.</p><p>Open the form on the current Festapp website or update the app.</p>'));
  END IF;
  IF NOT coalesce(input_data->'client_capabilities' ? 'form_pages_v1',false)
     AND EXISTS(SELECT 1 FROM public.form_pages WHERE form=f) THEN
   RETURN jsonb_build_object('code',400,'errorCode','FORM_PAGES_CLIENT_UPDATE_REQUIRED',
    'data',jsonb_build_object('is_open',false,'header_off',
     '<p>Otevřete formulář na aktuálním webu Festappu nebo aktualizujte aplikaci.</p><p>Open the form on the current Festapp website or update the app.</p>'));
  END IF;
  SELECT CASE WHEN data#>'{payments,cashEnabled}'='true'::jsonb THEN 'cash' ELSE 'bank' END INTO method FROM public.forms WHERE id=f;
  policy:=public.resolve_form_payment_policy_internal(f,method);
  PERFORM public.check_payment_client_capabilities_internal(policy,method,input_data->'client_capabilities');
 END IF;
 RETURN bundle;
EXCEPTION WHEN raise_exception THEN
 IF left(SQLERRM,1)='{' THEN RETURN SQLERRM::json; END IF; RAISE;
END $$;

-- SOURCE: eshop_forms/get_form_for_edit.sql
CREATE OR REPLACE FUNCTION public.get_form_editor_bundle_internal(p_form_id bigint,p_related_only boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql STABLE
 SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_form_id BIGINT;
    v_occasion_id BIGINT;
    v_unit_id BIGINT;
    formData JSONB;
    formFieldsData JSONB;
    productTypesData JSONB;
    productsData JSONB;
    availableBankAccountsData JSONB;
    canDelete BOOLEAN;
BEGIN
    SELECT
        f.id,
        f.occasion,
        o.unit
    INTO
        v_form_id,
        v_occasion_id,
        v_unit_id
    FROM public.forms f
    JOIN public.occasions o ON f.occasion = o.id
    WHERE f.id = p_form_id;

    IF v_form_id IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Form not found for the provided link.');
    END IF;

    -- Private projection; the checked public reader/command owns authorization.

    -- Use the same reference guard as deletion, including retained history.
    canDelete := (public.get_form_usage_internal(v_form_id)->>'blocking_orders')::bigint=0;

    SELECT jsonb_build_object(
        'aggregate_version',coalesce((SELECT version FROM public.client_aggregate_versions WHERE aggregate_type='form' AND scope_type='occasion' AND scope_id=f.occasion AND aggregate_id=f.id::text),0),
        'id', f.id,'participant_capacity',f.participant_capacity,'waitlist_enabled',f.waitlist_enabled,
        'show_remaining_capacity',f.show_remaining_capacity,'waitlist_offer_duration_seconds',f.waitlist_offer_duration_seconds,
        'organizationIdentity',(SELECT CASE WHEN o.organization=u.organization THEN public.get_verified_unit_identity_internal(u.id) END FROM public.occasions o JOIN public.units u ON u.id=o.unit WHERE o.id=f.occasion),
        'capacity',public.get_form_capacity_snapshot_internal(f.id),'registrationMode',public.get_form_registration_mode_internal(f.id),
        'key', f.key,
        'is_open', f.is_open,
        'created_at', f.created_at,
        'data', public.normalize_form_metadata_internal(f.data),
        'measurement_status', public.form_measurement_status_internal(f.id),
        'customer_self_service',public.customer_order_policy_internal(f.id)||jsonb_build_object(
            'canEnableAutomaticRefund',public.can_manage_customer_order_policy(f.id,true),
            'payoutBankAccounts',CASE WHEN p_related_only THEN '[]'::jsonb ELSE (
                SELECT coalesce(jsonb_agg(jsonb_build_object('id',ba.id,'title',ba.title,
                    'account_number_human_readable',coalesce(ba.account_number_human_readable,ba.account_number),
                    'supported_currencies',ba.supported_currencies) ORDER BY link.priority,ba.id),'[]'::jsonb)
                FROM eshop.unit_bank_accounts link
                JOIN eshop.bank_accounts ba ON ba.id=link.bank_account
                WHERE link.unit=v_unit_id AND ba.type IS DISTINCT FROM 'CASH'
                    AND NOT public.is_demo_bank_account(ba.id)
                    AND public.get_is_admin_on_bank_account(ba.id)
            ) END),
        'type', f.type,
        'title', f.title,
        'header', f.header,
        'header_off', f.header_off,
        'occasion', f.occasion,
        'occasion_end_time', (SELECT o.end_time FROM public.occasions o WHERE o.id=f.occasion),
        'blueprint', f.blueprint,
        'link', f.link,
        'bank_account', f.bank_account,
        'deadline_duration_seconds', f.deadline_duration_seconds,
        'can_delete', canDelete -- Added field
    )
    INTO formData
    FROM public.forms f
    WHERE f.id = v_form_id;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', pt.id,
            'aggregate_version',coalesce((SELECT version FROM public.client_aggregate_versions WHERE aggregate_type='product_type' AND scope_type='occasion' AND scope_id=pt.occasion AND aggregate_id=pt.id::text),0),
            'title', pt.title,
            'description', pt.description,
            'type', pt.type,
            'data', pt.data,
            'occasion', pt.occasion
        ) ORDER BY pt.title
    ), '[]'::jsonb)
    INTO productTypesData
    FROM eshop.product_types pt
    WHERE pt.occasion = v_occasion_id
      AND (NOT p_related_only OR pt.id IN (SELECT product_type FROM public.form_fields WHERE form=v_form_id));

    -- Materialize occasion history once rather than scanning it for every
    -- product and every field. Only current orders and current references determine eligibility.
    WITH occasion_orders AS MATERIALIZED (
      SELECT id, data FROM eshop.orders WHERE occasion = v_occasion_id
    ), snapshots AS MATERIALIZED (
      SELECT data FROM occasion_orders
    ), used_products AS MATERIALIZED (
      SELECT opt.product::text AS product FROM eshop.order_product_ticket opt
      JOIN eshop.products p ON p.id = opt.product WHERE p.occasion = v_occasion_id
      UNION
      SELECT value #>> '{}' FROM snapshots s
      CROSS JOIN LATERAL jsonb_path_query(s.data, '$.tickets[*].products[*].id') ids(value)
    )
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', p.id,
            'aggregate_version',coalesce((SELECT version FROM public.client_aggregate_versions WHERE aggregate_type='product' AND scope_type='occasion' AND scope_id=p.occasion AND aggregate_id=p.id::text),0),
            'can_delete', usage.reason IS NULL,
            'delete_blocked_reason', usage.reason,
            'occasion', p.occasion,
            'title', p.title,
            'description', p.description,
            'price', p.price,
            'currency_code', p.currency_code,
            'is_hidden', p.is_hidden,
            'order', p."order",
            'product_type', p.product_type,
            'ordered_count', (
                SELECT count(*)
                FROM eshop.order_product_ticket opt
                JOIN eshop.orders o ON opt."order" = o.id
                WHERE opt.product = p.id AND o.state <> 'storno'
            ),
            'maximum', p.maximum,
            'data', p.data,'buyer_fields',coalesce(p.buyer_fields,'[]'),'max_per_participant',p.max_per_participant,'allows_quantity',public.product_allows_quantity_internal(p.id,p.product_type)
        ) ORDER BY COALESCE(p."order", 0)
    ), '[]'::jsonb)
    INTO productsData
    FROM eshop.products p
    CROSS JOIN LATERAL (SELECT CASE
      WHEN public.primary_product_delete_blocked_internal(p.id) THEN 'primary_product'
      WHEN EXISTS (SELECT 1 FROM used_products u WHERE u.product = p.id::text) THEN 'orders'
      WHEN EXISTS (SELECT 1 FROM eshop.spots s WHERE s.product = p.id) THEN 'blueprint'
      WHEN EXISTS (SELECT 1 FROM eshop.product_inventory_contexts pic WHERE pic.product = p.id) THEN 'inventory'
      WHEN (SELECT count(*) FROM public.form_fields ref WHERE ref.product_type = p.product_type) > 1 THEN 'shared'
    END AS reason) usage
    WHERE p.occasion=v_occasion_id AND p.product_type IN (SELECT id FROM eshop.product_types WHERE occasion = v_occasion_id)
      AND (NOT p_related_only OR p.product_type IN (SELECT product_type FROM public.form_fields WHERE form=v_form_id));

    WITH form_orders AS MATERIALIZED (
      SELECT id, data FROM eshop.orders WHERE form = v_form_id
    ), form_snapshots AS MATERIALIZED (
      SELECT data FROM form_orders
    ), form_tickets AS MATERIALIZED (
      SELECT t.note FROM eshop.order_product_ticket opt
      JOIN form_orders o ON o.id = opt."order"
      JOIN eshop.tickets t ON t.id = opt.ticket
    )
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', ff.id,
            'page_id', ff.page_id,
            'can_delete', usage.reason IS NULL,
            'delete_blocked_reason', usage.reason,
            'form', ff.form,
            'title', ff.title,
            'description', ff.description,
            'data', ff.data,
            'type', ff.type,
            'is_required', ff.is_required,
            'is_hidden', ff.is_hidden,
            'is_ticket_field', ff.is_ticket_field,
            'order', ff."order",
            'product_type', ff.product_type
        ) ORDER BY COALESCE(ff."order", 0)
    ), '[]'::jsonb)
    INTO formFieldsData
    FROM public.form_fields ff
    CROSS JOIN LATERAL (SELECT CASE
      WHEN EXISTS(SELECT 1 FROM eshop.product_types pt WHERE pt.id=ff.product_type AND pt.type='spot')
        OR (ff.type='ticket' AND EXISTS(SELECT 1 FROM public.form_fields child
          JOIN eshop.product_types pt ON pt.id=child.product_type
          WHERE child.form=ff.form AND child.is_ticket_field AND pt.type='spot')) THEN 'primary_product'
      WHEN EXISTS (
      SELECT 1 FROM form_snapshots s WHERE
        EXISTS (SELECT 1 FROM jsonb_array_elements(
          CASE WHEN jsonb_typeof(s.data->'fields') = 'array' THEN s.data->'fields' ELSE '[]'::jsonb END) answer
          WHERE answer ? ff.id::text AND answer->(ff.id::text) NOT IN ('null'::jsonb, '""'::jsonb, '[]'::jsonb, '{}'::jsonb))
        OR (ff.type = 'ticket' AND jsonb_path_exists(s.data, '$.tickets[*]'))
        OR (ff.type = 'note' AND ff.is_ticket_field AND jsonb_path_exists(s.data, '$.tickets[*] ? (@.note != null && @.note != "")'))
    ) OR (ff.type = 'ticket' AND EXISTS (SELECT 1 FROM form_tickets))
      OR (ff.type = 'note' AND ff.is_ticket_field AND EXISTS (SELECT 1 FROM form_tickets WHERE NULLIF(note, '') IS NOT NULL))
      OR EXISTS(SELECT 1 FROM eshop.tickets person CROSS JOIN LATERAL jsonb_array_elements(
        CASE WHEN jsonb_typeof(person.data->'fields')='array' THEN person.data->'fields' ELSE '[]' END) answer
        WHERE EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.orders q ON q.id=x."order" WHERE x.ticket=person.id AND q.form=ff.form) AND answer ? ff.id::text AND answer->(ff.id::text) NOT IN ('null'::jsonb,'""'::jsonb,'[]'::jsonb,'{}'::jsonb))
      OR (ff.type='ticket' AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.orders q ON q.id=x."order" WHERE x.ticket IS NOT NULL AND q.form=ff.form))
    THEN 'responses' ELSE (
      SELECT p->>'delete_blocked_reason' FROM public.form_fields member
      JOIN jsonb_array_elements(productsData) p ON (p->>'product_type')::bigint = member.product_type
      WHERE (member.id = ff.id OR (ff.type = 'ticket' AND member.form = ff.form AND member.is_ticket_field))
        AND p->>'delete_blocked_reason' IS NOT NULL
      ORDER BY (p->>'id')::bigint LIMIT 1
    ) END AS reason) usage
    WHERE ff.form = v_form_id;

    availableBankAccountsData:=CASE WHEN p_related_only THEN '[]'::jsonb
        ELSE public.get_form_bank_accounts_internal(v_unit_id) END;

    RETURN jsonb_build_object(
        'code', 200,
        'data', jsonb_build_object(
            'form', formData,
            'pages', public.get_form_pages_internal(v_form_id),
            'form_fields', formFieldsData,
            'product_types', productTypesData,
            'products', productsData,
            'payment_method_policy',public.resolve_payment_method_policy_internal((SELECT organization FROM public.units WHERE id=v_unit_id),v_unit_id),
            'available_bank_accounts', availableBankAccountsData
        )
    );
END;
$$;

-- SOURCE: eshop_forms/update_form.sql
CREATE OR REPLACE FUNCTION public.update_form_internal_v1(input_data JSONB)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    ----------------------------------------------------------------------------
    -- Declarations
    ----------------------------------------------------------------------------
    result JSONB;
    availability_at timestamptz;
    form_metadata jsonb;
    previous_form_metadata jsonb;
    analytics_write_requested boolean;
    availability_new boolean;
    deleted_fields BIGINT[];
    deleted_products BIGINT[];
    deletion_reason TEXT;
    deletion_row RECORD;
    protected_primary_types bigint[];

    form_id          BIGINT;               -- ID of the form being created/updated
    occasion_id      BIGINT;               -- ID of the occasion to which the form belongs
    now_ts           TIMESTAMPTZ := NOW(); -- Current timestamp for record updates

    link_param           TEXT;         -- Unique link for the form, must not conflict within the same org
    occasion_org         BIGINT;       -- Organization stored in the occasions table
    occasion_unit        BIGINT;       -- The 'unit' that must match for bank accounts
    conflict_check       INT;          -- Used for verifying uniqueness constraints
    deadline_val         BIGINT;       -- Field for validating form deadlines
    price_val            NUMERIC;      -- Field for validating product price

    bank_account_val     BIGINT;       -- Bank account from input_data
    bank_account_unit    BIGINT;       -- Unit of the bank account, must match occasion_unit

    v_seconds_before_deadline BIGINT; -- For calling the reminder queue function

    ----------------------------------------------------------------------------
    -- Since product_type data is now inside form_fields, we no longer read from
    -- a top-level product_types array. Instead, we will parse product_type objects
    -- directly from each form_field (if present).
    ----------------------------------------------------------------------------

    product_type_data    JSONB;        -- The JSONB data for product_type within a form_field
    product_type_id      BIGINT;       -- ID (new or existing) of the product_type
    product_type_occ     BIGINT;       -- For checking product_type's occasion

    products_data        JSONB;        -- JSONB array of products inside a product_type
    product_array_data   JSONB;        -- Rebuilt array of products
    product_data         JSONB;        -- Each product object from the products array
    product_id           BIGINT;       -- ID for a product (new or existing)
    product_occ          BIGINT;       -- Occasion check for an existing product

    ----------------------------------------------------------------------------
    -- form_fields data
    ----------------------------------------------------------------------------
    form_fields_data     JSONB := '[]'::JSONB; -- Final array of form_fields for the response
    field_data           JSONB;                -- Each form_field from input
    field_page_id        UUID;
    field_id             BIGINT;               -- ID for a form_field (new or existing)
    field_product_type   BIGINT;               -- Will store the final product_type.id for the form_field
    field_occ            BIGINT;               -- Verify product_type's occasion if referenced
BEGIN
    BEGIN
        /* All logic is inside this sub-block so we can catch exceptions similarly
           to how it's done in create_ticket_order, with a single EXCEPTION WHEN OTHERS THEN.
           We raise exceptions in JSON form, and if it's JSON, we return it as-is; otherwise,
           we build a default JSON error response. */

        ----------------------------------------------------------------------------
        -- Begin main logic


        ----------------------------------------------------------------------------

        -- Validate that input_data and essential fields exist
        IF input_data IS NULL THEN
            RAISE EXCEPTION '%',
                JSONB_BUILD_OBJECT('code', 4001, 'message', 'Input data is missing')::TEXT;
        END IF;

        IF input_data->>'occasion' IS NULL THEN
            RAISE EXCEPTION '%',
                JSONB_BUILD_OBJECT('code', 4002, 'message', 'Missing occasion ID in input data')::TEXT;
        END IF;

        occasion_id := (input_data->>'occasion')::BIGINT;
        IF occasion_id IS NULL THEN
            RAISE EXCEPTION '%',
                JSONB_BUILD_OBJECT('code', 4002, 'message', 'Invalid or missing occasion ID')::TEXT;
        END IF;

        -- Retrieve the occasion's organization and unit
        SELECT o.organization, o.unit
          INTO occasion_org, occasion_unit
          FROM public.occasions o
         WHERE o.id = occasion_id
         LIMIT 1;

        IF occasion_org IS NULL OR occasion_unit IS NULL THEN
            RAISE EXCEPTION '%',
                JSONB_BUILD_OBJECT('code', 4017, 'message', 'Occasion not found or missing required fields')::TEXT;
        END IF;

        IF NOT public.is_service_role() AND NOT public.can_author_forms(occasion_id) THEN RAISE insufficient_privilege USING MESSAGE='form editor required'; END IF;
        PERFORM public.notification_center_initialized_internal(occasion_org);
        PERFORM public.lock_blueprint_scope_internal(ARRAY[occasion_id]);
        availability_at:=clock_timestamp();
        form_id := NULLIF(input_data->>'id','')::bigint;
        availability_new:=form_id IS NULL;
        IF form_id IS NOT NULL THEN
          IF NOT EXISTS(SELECT 1 FROM public.forms WHERE id=form_id AND occasion=occasion_id) THEN RAISE invalid_parameter_value USING MESSAGE='Form does not match occasion'; END IF;
          PERFORM 1 FROM public.forms WHERE id=form_id AND occasion=occasion_id FOR UPDATE;
          PERFORM public.notification_center_form_availability_internal(form_id,availability_at);
        END IF;
        IF form_id IS NULL THEN
          INSERT INTO public.forms(created_at,occasion) VALUES(now_ts,occasion_id) RETURNING id INTO form_id;
          link_param := public.reserve_public_link_internal('form',form_id,input_data->>'link',true);
        ELSE
          IF NOT EXISTS (SELECT 1 FROM public.forms WHERE id=form_id AND occasion=occasion_id) THEN
            RAISE invalid_parameter_value USING MESSAGE='Form does not match occasion'; END IF;
          link_param := public.reserve_public_link_internal('form',form_id,input_data->>'link',false);
        END IF;

        IF input_data ? 'settings' AND input_data ? 'data' THEN
          RAISE invalid_parameter_value USING MESSAGE='choose settings patch or released metadata, not both'; END IF;
        SELECT data INTO form_metadata FROM public.forms WHERE id=form_id;
        previous_form_metadata:=form_metadata;
        -- Preserve explicit reset intent before legacy presale ingress turns a
        -- settings patch into a full metadata candidate with removed keys.
        analytics_write_requested:=CASE WHEN input_data ? 'settings' THEN
          coalesce((input_data->'settings') ? 'analytics',false) ELSE
          public.normalize_form_metadata_internal(input_data->'data') ? 'analytics' END;
        PERFORM public.guard_form_payment_write_internal(form_metadata,form_metadata,input_data);
        input_data:=public.guard_form_presale_write_internal(form_metadata,input_data);
        IF input_data ? 'settings' THEN
          form_metadata:=public.apply_form_settings_internal(form_metadata,input_data->'settings');
        ELSIF input_data ? 'data' THEN
          -- Released full-metadata boundary, same settings owner/validation.
          form_metadata:=public.normalize_form_metadata_internal(input_data->'data')
            ||CASE WHEN NOT public.normalize_form_metadata_internal(input_data->'data') ? 'sale_opening_notifications'
              AND public.normalize_form_metadata_internal(form_metadata) ? 'sale_opening_notifications'
              THEN jsonb_build_object('sale_opening_notifications',public.normalize_form_metadata_internal(form_metadata)->'sale_opening_notifications') ELSE '{}'::jsonb END;
          -- Released clients predate embed_inherit_style. Omission in their full
          -- metadata is not a request to reset a newer setting. An explicit null
          -- or boolean still goes through the one settings validator below.
          IF jsonb_typeof(coalesce(nullif(form_metadata->'design','null'::jsonb),'{}'::jsonb))='object'
            AND NOT coalesce(form_metadata->'design','{}'::jsonb) ? 'embed_inherit_style'
            AND public.normalize_form_metadata_internal(previous_form_metadata)#>'{design,embed_inherit_style}' IS NOT NULL THEN
            form_metadata:=jsonb_set(form_metadata,'{design}',
              coalesce(nullif(form_metadata->'design','null'::jsonb),'{}'::jsonb) ||
              jsonb_build_object('embed_inherit_style',public.normalize_form_metadata_internal(previous_form_metadata)#>'{design,embed_inherit_style}'));
          END IF;
          IF NOT analytics_write_requested AND NOT form_metadata ? 'analytics'
            AND public.normalize_form_metadata_internal(previous_form_metadata) ? 'analytics' THEN
            form_metadata:=form_metadata||jsonb_build_object('analytics',public.normalize_form_metadata_internal(previous_form_metadata)->'analytics');
          END IF;
          IF jsonb_typeof(form_metadata->'analytics')='object' THEN
            form_metadata:=jsonb_set(form_metadata,'{analytics}',
              coalesce(nullif(public.normalize_form_metadata_internal(previous_form_metadata)->'analytics','null'::jsonb),'{}'::jsonb) || (form_metadata->'analytics'));
          END IF;
          -- Full metadata from released clients owns only its bank/Stripe part.
          form_metadata:=jsonb_set(form_metadata,'{payments}',public.merge_form_payments_internal(
            previous_form_metadata->'payments',public.normalize_form_metadata_internal(input_data->'data')->'payments'));
          form_metadata:=public.apply_form_settings_internal(form_metadata,
            public.form_settings_from_metadata_internal(form_metadata));
        END IF;

        form_metadata:=public.guard_form_payment_write_internal(previous_form_metadata,form_metadata,input_data);
        IF form_metadata#>>'{payment_deadline,mode}' IN ('inherit','none') AND
          (coalesce(input_data->'settings',input_data->'data','{}'::jsonb) ? 'payment_deadline'
            OR form_metadata#>'{payments,cashEnabled}'='true'::jsonb) THEN
          input_data:=input_data||'{"deadline_duration_seconds":null}'::jsonb;
        END IF;

        -- Form writers can change only the boolean intent, never Unit destination code.
        -- Bind permission to the stored form/occasion after normalization.
        IF form_metadata->'analytics' IS DISTINCT FROM public.normalize_form_metadata_internal(previous_form_metadata)->'analytics'
          AND NOT public.can_manage_form_measurement(occasion_id) THEN
          RAISE insufficient_privilege USING MESSAGE='form author required to change measurement intent'; END IF;

        -- Explicit removals are part of this save transaction, never inferred from
        -- omitted fields in partial/older-client payloads. Exceptions roll back the save.
        PERFORM public.prepare_form_pages_internal(form_id,input_data);
        SELECT coalesce(array_agg(DISTINCT pt.id),'{}'::bigint[]) INTO protected_primary_types
        FROM public.form_fields ff JOIN eshop.product_types pt ON pt.id=ff.product_type
        WHERE ff.form=form_id AND pt.type='spot';
        SELECT COALESCE(array_agg(value::bigint), '{}'::bigint[]) INTO deleted_fields
        FROM jsonb_array_elements_text(COALESCE(input_data->'deleted_field_ids', '[]'::jsonb));
        SELECT COALESCE(array_agg(value::bigint), '{}'::bigint[]) INTO deleted_products
        FROM jsonb_array_elements_text(COALESCE(input_data->'deleted_product_ids', '[]'::jsonb));

        IF EXISTS (SELECT 1 FROM unnest(deleted_fields) AS removed(id) WHERE NOT EXISTS (
            SELECT 1 FROM public.form_fields ff WHERE ff.id = removed.id AND ff.form = form_id))
          OR EXISTS (SELECT 1 FROM unnest(deleted_products) AS removed(id) WHERE NOT EXISTS (
            SELECT 1 FROM eshop.products p JOIN public.form_fields ff ON ff.product_type = p.product_type
            WHERE p.id = removed.id AND ff.form = form_id)) THEN
            RAISE EXCEPTION 'FORM_DELETE_changed';
        END IF;

        -- Removing the ticket container also removes its nested fields.
        IF EXISTS (SELECT 1 FROM public.form_fields ff WHERE ff.id = ANY(deleted_fields) AND ff.type = 'ticket') THEN
            SELECT deleted_fields || COALESCE(array_agg(ff.id), '{}'::bigint[]) INTO deleted_fields
            FROM public.form_fields ff WHERE ff.form = form_id AND ff.is_ticket_field;
        END IF;

        -- Serialize product-type references and product FK insertions before checking
        -- usage, including ON DELETE CASCADE inventory links.
        PERFORM 1 FROM eshop.product_types pt WHERE pt.id IN (
            SELECT ff.product_type FROM public.form_fields ff WHERE ff.id = ANY(deleted_fields)
            UNION SELECT p.product_type FROM eshop.products p WHERE p.id = ANY(deleted_products)
        ) ORDER BY pt.id FOR UPDATE;
        SELECT deleted_products || COALESCE(array_agg(p.id), '{}'::bigint[]) INTO deleted_products
        FROM eshop.products p JOIN public.form_fields ff ON ff.product_type = p.product_type
        WHERE ff.id = ANY(deleted_fields);
        PERFORM 1 FROM eshop.products p WHERE p.id = ANY(deleted_products) ORDER BY p.id FOR UPDATE;

        FOR deletion_row IN SELECT ff.* FROM public.form_fields ff WHERE ff.id = ANY(deleted_fields)
        LOOP
            SELECT CASE WHEN EXISTS (
          SELECT 1 FROM (
            SELECT current_order.id, current_order.form, current_order.data FROM eshop.orders current_order WHERE current_order.form = ff.form
          ) o
          WHERE o.form = ff.form AND (
            EXISTS (SELECT 1 FROM jsonb_array_elements(CASE WHEN jsonb_typeof(o.data->'fields') = 'array' THEN o.data->'fields' ELSE '[]'::jsonb END) answer
              WHERE answer ? ff.id::text AND answer->(ff.id::text) NOT IN ('null'::jsonb, '""'::jsonb, '[]'::jsonb, '{}'::jsonb))
            OR (ff.type = 'ticket' AND jsonb_path_exists(o.data, '$.tickets[*]'))
            OR (ff.type = 'note' AND ff.is_ticket_field AND jsonb_path_exists(o.data, '$.tickets[*] ? (@.note != null && @.note != "")'))
            OR (ff.type = 'ticket' AND EXISTS (SELECT 1 FROM eshop.order_product_ticket opt WHERE opt."order" = o.id AND opt.ticket IS NOT NULL))
            OR (ff.type = 'note' AND ff.is_ticket_field AND EXISTS (
              SELECT 1 FROM eshop.order_product_ticket opt JOIN eshop.tickets t ON t.id = opt.ticket
              WHERE opt."order" = o.id AND NULLIF(t.note, '') IS NOT NULL))
          )) OR EXISTS(SELECT 1 FROM eshop.tickets person CROSS JOIN LATERAL jsonb_array_elements(
            CASE WHEN jsonb_typeof(person.data->'fields')='array' THEN person.data->'fields' ELSE '[]' END) answer
            WHERE EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.orders q ON q.id=x."order" WHERE x.ticket=person.id AND q.form=ff.form) AND answer ? ff.id::text AND answer->(ff.id::text) NOT IN ('null'::jsonb,'""'::jsonb,'[]'::jsonb,'{}'::jsonb))
           OR (ff.type='ticket' AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.orders q ON q.id=x."order" WHERE x.ticket IS NOT NULL AND q.form=ff.form)) THEN 'responses'
        ELSE (
          SELECT reason FROM public.form_fields member
          JOIN eshop.products p ON p.product_type = member.product_type
          CROSS JOIN LATERAL (SELECT CASE
          WHEN EXISTS (SELECT 1 FROM eshop.order_product_ticket opt WHERE opt.product = p.id)
            OR EXISTS (SELECT 1 FROM eshop.orders o WHERE o.occasion = p.occasion
              AND jsonb_path_exists(o.data, '$.tickets[*].products[*] ? (@.id == $id)', jsonb_build_object('id', p.id))) THEN 'orders'
          WHEN EXISTS (SELECT 1 FROM eshop.spots s WHERE s.product = p.id) THEN 'blueprint'
          WHEN EXISTS (SELECT 1 FROM eshop.product_inventory_contexts pic WHERE pic.product = p.id) THEN 'inventory'
          WHEN (SELECT count(*) FROM public.form_fields ref WHERE ref.product_type = p.product_type) > 1 THEN 'shared'
        END AS reason) usage
          WHERE (member.id = ff.id OR (ff.type = 'ticket' AND member.form = ff.form AND member.is_ticket_field))
            AND reason IS NOT NULL
          ORDER BY p.id LIMIT 1
        ) END INTO deletion_reason
            FROM public.form_fields ff WHERE ff.id = deletion_row.id;
            IF deletion_reason IS NOT NULL THEN
                RAISE EXCEPTION 'FORM_DELETE_%', deletion_reason;
            END IF;
        END LOOP;
        FOR deletion_row IN SELECT p.* FROM eshop.products p WHERE p.id = ANY(deleted_products)
        LOOP
            SELECT CASE
          WHEN EXISTS (SELECT 1 FROM eshop.order_product_ticket opt WHERE opt.product = p.id)
            OR EXISTS (SELECT 1 FROM eshop.orders o WHERE o.occasion = p.occasion
              AND jsonb_path_exists(o.data, '$.tickets[*].products[*] ? (@.id == $id)', jsonb_build_object('id', p.id))) THEN 'orders'
          WHEN EXISTS (SELECT 1 FROM eshop.spots s WHERE s.product = p.id) THEN 'blueprint'
          WHEN EXISTS (SELECT 1 FROM eshop.product_inventory_contexts pic WHERE pic.product = p.id) THEN 'inventory'
          WHEN (SELECT count(*) FROM public.form_fields ref WHERE ref.product_type = p.product_type) > 1 THEN 'shared'
        END INTO deletion_reason
            FROM eshop.products p WHERE p.id = deletion_row.id;
            IF deletion_reason IS NOT NULL THEN
                RAISE EXCEPTION 'FORM_DELETE_%', deletion_reason;
            END IF;
        END LOOP;
        IF EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(input_data->'form_fields', '[]'::jsonb)) f
            WHERE (f->>'id')::bigint = ANY(deleted_fields))
          OR EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(input_data->'form_fields', '[]'::jsonb)) f,
            jsonb_array_elements(COALESCE(NULLIF(f->'product_type'->'products', 'null'::jsonb), '[]'::jsonb)) p
            WHERE (p->>'id')::bigint = ANY(deleted_products)) THEN
            RAISE EXCEPTION 'FORM_DELETE_changed';
        END IF;
        DELETE FROM public.form_fields ff WHERE ff.id = ANY(deleted_fields);
        DELETE FROM eshop.planned_changes WHERE subject_id=ANY(deleted_products) AND change_type IN('products.price','products.is_hidden') AND NOT applied;
        DELETE FROM eshop.products p WHERE p.id = ANY(deleted_products);
        DELETE FROM public.client_aggregate_versions WHERE aggregate_type='product' AND scope_type='occasion'
          AND scope_id=occasion_id AND aggregate_id=ANY(ARRAY(SELECT id::text FROM unnest(deleted_products) id));

        ----------------------------------------------------------------------------
        -- Process form_fields array from input_data if present
        -- Each form_field may contain a product_type object. If so, we insert/update
        -- the product_type and its products, then set the resulting product_type.id
        -- in the form_field.
        ----------------------------------------------------------------------------
        IF (input_data->'form_fields') IS NOT NULL THEN
            form_fields_data := '[]'::JSONB;

            FOR field_data IN SELECT * FROM JSONB_ARRAY_ELEMENTS(input_data->'form_fields')
            LOOP
                IF input_data->'pages'='[]'::jsonb THEN
                    field_data:=field_data||'{"page_id":null}'::jsonb;
                END IF;
                BEGIN
                    field_page_id := (field_data->>'page_id')::uuid;
                EXCEPTION WHEN invalid_text_representation THEN
                    RAISE EXCEPTION '%',jsonb_build_object('code',422,'errorCode','INVALID_FORM_PAGE_MEMBERSHIP');
                END;
                IF field_page_id IS NOT NULL AND (
                    coalesce((field_data->>'is_ticket_field')::boolean,false) OR NOT EXISTS(
                      SELECT 1 FROM public.form_pages p WHERE p.form=form_id AND p.id=field_page_id)
                ) THEN
                    RAISE EXCEPTION '%',jsonb_build_object('code',422,'errorCode','INVALID_FORM_PAGE_MEMBERSHIP');
                END IF;
                IF field_data->>'type' IN ('select_one','select_many') THEN
                    IF jsonb_typeof(field_data#>'{data,options}') IS DISTINCT FROM 'array' THEN
                        RAISE EXCEPTION '%', jsonb_build_object('code', 422,
                            'message', 'FORM_SELECTION_OPTIONS_REQUIRED', 'fieldId', field_data->'id')::text;
                    END IF;
                    IF jsonb_array_length(field_data#>'{data,options}') = 0
                       OR EXISTS (SELECT 1 FROM jsonb_array_elements(field_data#>'{data,options}') option
                           WHERE jsonb_typeof(option->'value') IS DISTINCT FROM 'string'
                              OR btrim(option->>'value') = '') THEN
                        RAISE EXCEPTION '%', jsonb_build_object('code', 422,
                            'message', 'FORM_SELECTION_OPTIONS_REQUIRED', 'fieldId', field_data->'id')::text;
                    END IF;
                END IF;
                field_id := NULLIF(field_data->>'id', '')::BIGINT;
                IF field_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.form_fields WHERE id=field_id AND form=form_id) THEN
                  RAISE invalid_parameter_value USING MESSAGE='Foreign form field'; END IF;

                ----------------------------------------------------------------------------
                -- product_type logic now lives here, inside each form_field
                ----------------------------------------------------------------------------
                product_type_data := field_data->'product_type';  -- This is JSONB (could be null)
                IF field_data->>'type' = 'ticket' AND field_data#>>'{data,max_tickets}' IS NOT NULL THEN
                    IF (field_data#>>'{data,max_tickets}')::numeric < 1 OR
                       (field_data#>>'{data,max_tickets}')::numeric > public.ticket_order_limit() OR
                       trunc((field_data#>>'{data,max_tickets}')::numeric) <> (field_data#>>'{data,max_tickets}')::numeric THEN
                        RAISE EXCEPTION '%', JSONB_BUILD_OBJECT('code', 400,
                            'message', 'Invalid maximum tickets per order',
                            'limit', public.ticket_order_limit())::TEXT;
                    END IF;
                END IF;
                field_product_type := NULL;                        -- We'll store numeric ID here if we have a product_type

                IF field_data ? 'product_type_id' THEN
                    field_product_type := (field_data->>'product_type_id')::bigint;
                    IF field_product_type IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.product_types
                      WHERE id=field_product_type AND occasion=occasion_id) THEN
                      RAISE invalid_parameter_value USING MESSAGE='Foreign product type'; END IF;
                ELSIF product_type_data IS NOT NULL AND product_type_data::TEXT <> 'null' THEN
                    -- Attempt to parse the product_type.id if it exists
                    product_type_id := NULLIF(product_type_data->>'id', '')::BIGINT;

                    IF product_type_id IS NULL THEN
                        ----------------------------------------------------------------------------
                        -- New product_type
                        ----------------------------------------------------------------------------
                        INSERT INTO eshop.product_types (
                            created_at,
                            updated_at,
                            occasion,
                            title,
                            description,
                            type,
                            data
                        )
                        VALUES (
                            now_ts,
                            now_ts,
                            occasion_id,
                            product_type_data->>'title',
                            product_type_data->>'description',
                            product_type_data->>'type',
                            product_type_data->'data'
                        )
                        RETURNING id INTO product_type_id;

                        product_type_data := jsonb_set(
                            product_type_data,
                            '{id}',
                            TO_JSONB(product_type_id)
                        );
                    ELSE
                        ----------------------------------------------------------------------------
                        -- Existing product_type: check existence and occasion
                        ----------------------------------------------------------------------------
                        SELECT pt.occasion
                          INTO product_type_occ
                          FROM eshop.product_types pt
                         WHERE pt.id = product_type_id
                         LIMIT 1;

                        IF NOT FOUND THEN
                            RAISE EXCEPTION '%',
                                JSONB_BUILD_OBJECT(
                                    'code', 4006,
                                    'message', 'Product type not found',
                                    'details', product_type_data
                                )::TEXT;
                        END IF;

                        IF product_type_occ <> occasion_id THEN
                            RAISE EXCEPTION '%',
                                JSONB_BUILD_OBJECT(
                                    'code', 4007,
                                    'message', 'product_type occasion does not match form occasion',
                                    'product_type_occasion', product_type_occ,
                                    'form_occasion', occasion_id,
                                    'details', product_type_data
                                )::TEXT;
                        END IF;

                        PERFORM 1 FROM public.occasions WHERE id=occasion_id FOR UPDATE;
                        UPDATE eshop.product_types
                           SET
                               updated_at = now_ts,
                               title = product_type_data->>'title',
                               description = product_type_data->>'description',
                               type = product_type_data->>'type',
                               data = product_type_data->'data'
                         WHERE id = product_type_id;
                    END IF;

                    ----------------------------------------------------------------------------
                    -- Process products within this product_type, if any
                    ----------------------------------------------------------------------------
                    PERFORM public.advance_ticketing_authoring_version_internal_v1('product_type',occasion_id,product_type_id);
                    products_data := product_type_data->'products';
                    IF products_data IS NOT NULL AND products_data::TEXT <> 'null' THEN
                        product_array_data := '[]'::JSONB;

                        FOR product_data IN SELECT * FROM JSONB_ARRAY_ELEMENTS(products_data)
                        LOOP
                            product_id := NULLIF(product_data->>'id', '')::BIGINT;

                            -- Validate product price must be > 0
                            price_val := COALESCE(NULLIF(product_data->>'price',''), '0')::NUMERIC;
                            IF price_val < 0 THEN
                                RAISE EXCEPTION '%',
                                    JSONB_BUILD_OBJECT(
                                        'code', 4015,
                                        'message', 'Product price must be greater or equal to zero',
                                        'details', product_data
                                    )::TEXT;
                            END IF;

                            IF product_id IS NULL THEN
                                ----------------------------------------------------------------------------
                                -- New product
                                ----------------------------------------------------------------------------
                                PERFORM public.validate_product_price(price_val,product_data->'data',left(product_data->>'currency_code',3));
                                INSERT INTO eshop.products (
                                    created_at,
                                    updated_at,
                                    product_type,
                                    occasion,
                                    title,
                                    description,
                                    price,
                                    currency_code,
                                    data,
                                    is_hidden,
                                    "order",
                                    maximum, buyer_fields, max_per_participant
                                )
                                VALUES (
                                    now_ts,
                                    now_ts,
                                    product_type_id,
                                    occasion_id,
                                    product_data->>'title',
                                    product_data->>'description',
                                    price_val,
                                    left(product_data->>'currency_code', 3),
                                    product_data->'data',
                                    COALESCE((product_data->>'is_hidden')::BOOLEAN, false),
                                    NULLIF(product_data->>'order','')::BIGINT,
                                    NULLIF(product_data->>'maximum','')::BIGINT, product_data->'buyer_fields',coalesce(public.product_quantity_limit_internal(product_data->'max_per_participant'),1)
                                )
                                RETURNING id INTO product_id;

                                product_data := jsonb_set(product_data, '{id}', TO_JSONB(product_id));
                            ELSE
                                ----------------------------------------------------------------------------
                                -- Existing product: must match the same occasion and product_type
                                ----------------------------------------------------------------------------
                                SELECT p.occasion
                                  INTO product_occ
                                  FROM eshop.products p
                                 WHERE p.id = product_id
                                   AND p.product_type = product_type_id
                                 LIMIT 1;

                                IF NOT FOUND THEN
                                    RAISE EXCEPTION '%',
                                        JSONB_BUILD_OBJECT(
                                            'code', 4008,
                                            'message', 'Product not found or does not match product_type',
                                            'details', product_data
                                        )::TEXT;
                                END IF;

                                IF product_occ <> occasion_id THEN
                                    RAISE EXCEPTION '%',
                                        JSONB_BUILD_OBJECT(
                                            'code', 4009,
                                            'message', 'Product occasion does not match form occasion',
                                            'product_occasion', product_occ,
                                            'form_occasion', occasion_id,
                                            'details', product_data
                                        )::TEXT;
                                END IF;

                                PERFORM public.validate_product_price_update(product_id,price_val,product_data->'data',left(product_data->>'currency_code',3));
                                UPDATE eshop.products
                                   SET
                                       updated_at = now_ts,
                                       title = product_data->>'title',
                                       description = product_data->>'description',
                                       price = price_val,
                                       currency_code = left(product_data->>'currency_code', 3),
                                       data = product_data->'data',
                                       is_hidden = COALESCE((product_data->>'is_hidden')::BOOLEAN, false),
                                       "order" = NULLIF(product_data->>'order','')::BIGINT,
                                       buyer_fields = coalesce(product_data->'buyer_fields',buyer_fields),
                                       max_per_participant = coalesce(public.product_quantity_limit_internal(product_data->'max_per_participant'),max_per_participant),
                                       maximum = NULLIF(product_data->>'maximum','')::BIGINT
                                 WHERE id = product_id
                                   AND product_type = product_type_id;
                            END IF;

                            PERFORM public.advance_ticketing_authoring_version_internal_v1('product',occasion_id,product_id);
                            PERFORM public.assert_product_quantity_config_internal(product_id);
                            product_array_data := product_array_data || product_data;
                        END LOOP;

                        product_type_data := jsonb_set(
                            product_type_data,
                            '{products}',
                            product_array_data
                        );
                    END IF;

                    ----------------------------------------------------------------------------
                    -- Store product_type_id in field_product_type for the form_fields table
                    ----------------------------------------------------------------------------
                    field_product_type := product_type_id;

                    ----------------------------------------------------------------------------
                    -- Merge updated product_type_data back into the field_data
                    ----------------------------------------------------------------------------
                    field_data := jsonb_set(field_data, '{product_type}', product_type_data);
                END IF;

                ----------------------------------------------------------------------------
                -- Insert or update the form_field itself
                ----------------------------------------------------------------------------
                IF field_id IS NOT NULL THEN
                    -- Update existing form_field
                    UPDATE public.form_fields
                       SET
                           title = field_data->>'title',
                           description = field_data->>'description',
                           data = CASE WHEN field_data ? 'data' THEN field_data->'data' ELSE data END,
                           type = field_data->>'type',
                           is_required = COALESCE((field_data->>'is_required')::BOOLEAN, false),
                           is_hidden = COALESCE((field_data->>'is_hidden')::BOOLEAN, false),
                           "order" = NULLIF(field_data->>'order','')::BIGINT,
                           product_type = CASE WHEN field_data ? 'product_type' OR field_data ? 'product_type_id' THEN field_product_type ELSE product_type END,
                           is_ticket_field = COALESCE((field_data->>'is_ticket_field')::BOOLEAN, false),
                           page_id = CASE WHEN field_data ? 'page_id' THEN field_page_id ELSE page_id END,
                           form = form_id
                     WHERE id = field_id
                       AND form = form_id;

                    IF NOT FOUND THEN
                        RAISE EXCEPTION '%',
                            JSONB_BUILD_OBJECT(
                                'code', 4012,
                                'message', 'No matching form_field found to update (or does not belong to this form)',
                                'details', field_data
                            )::TEXT;
                    END IF;
                ELSE
                    -- Insert new form_field
                    INSERT INTO public.form_fields (
                        created_at,
                        title,
                        description,
                        data,
                        type,
                        is_required,
                        form,
                        is_hidden,
                        "order",
                        product_type,
                        page_id,
                        is_ticket_field
                    )
                    VALUES (
                        now_ts,
                        field_data->>'title',
                        field_data->>'description',
                        field_data->'data',
                        field_data->>'type',
                        COALESCE((field_data->>'is_required')::BOOLEAN, false),
                        form_id,
                        COALESCE((field_data->>'is_hidden')::BOOLEAN, false),
                        NULLIF(field_data->>'order','')::BIGINT,
                        field_product_type,
                        field_page_id,
                        COALESCE((field_data->>'is_ticket_field')::BOOLEAN, false)
                    )
                    RETURNING id INTO field_id;

                    field_data := jsonb_set(field_data, '{id}', TO_JSONB(field_id));
                END IF;

                field_data:=field_data||jsonb_build_object('page_id',(SELECT page_id FROM public.form_fields WHERE id=field_id));
                form_fields_data := form_fields_data || field_data;
            END LOOP;
        END IF;

        ----------------------------------------------------------------------------
        -- Validate that deadline_duration_seconds is zero, positive, or null
        ----------------------------------------------------------------------------
        deadline_val := NULLIF(input_data->>'deadline_duration_seconds','')::BIGINT;
        IF deadline_val IS NOT NULL AND deadline_val < 0 THEN
            RAISE EXCEPTION '%',
                JSONB_BUILD_OBJECT(
                    'code', 4016,
                    'message', 'deadline_duration_seconds must be zero or higher or null'
                )::TEXT;
        END IF;

        ----------------------------------------------------------------------------
        -- Validate bank_account belongs to the same unit as the occasion, if provided
        ----------------------------------------------------------------------------
        bank_account_val := NULLIF(input_data->>'bank_account','')::BIGINT;
        IF bank_account_val IS NOT NULL THEN
            SELECT ba.unit
              INTO bank_account_unit
              FROM eshop.unit_bank_accounts ba
             WHERE ba.bank_account = bank_account_val
               AND ba.unit = occasion_unit
             LIMIT 1;

            IF NOT FOUND THEN
                RAISE EXCEPTION '%',
                    JSONB_BUILD_OBJECT(
                        'code', 4020,
                        'message', 'Bank account not found',
                        'bank_account', bank_account_val
                    )::TEXT;
            END IF;

            IF bank_account_unit <> occasion_unit THEN
                RAISE EXCEPTION '%',
                    JSONB_BUILD_OBJECT(
                        'code', 4021,
                        'message', 'Bank account does not belong to the same unit as the occasion',
                        'bank_account_unit', bank_account_unit,
                        'occasion_unit', occasion_unit
                    )::TEXT;
            END IF;
        END IF;

        ----------------------------------------------------------------------------
        -- Update the main form record with all validated fields
        ----------------------------------------------------------------------------
        IF input_data->>'blueprint' IS NOT NULL AND NOT EXISTS(
          SELECT 1 FROM eshop.blueprints WHERE id=(input_data->>'blueprint')::bigint AND occasion=occasion_id) THEN
          RAISE EXCEPTION '%',jsonb_build_object('code',403,'message','Foreign blueprint')::text; END IF;
        PERFORM public.check_form_capacity_settings_internal(form_id,input_data);
        UPDATE public.forms
           SET
               participant_capacity = CASE WHEN input_data ? 'participant_capacity' THEN (input_data->>'participant_capacity')::integer ELSE participant_capacity END,
               waitlist_enabled = CASE WHEN input_data ? 'waitlist_enabled' THEN (input_data->>'waitlist_enabled')::boolean ELSE waitlist_enabled END,
               show_remaining_capacity = CASE WHEN input_data ? 'show_remaining_capacity' THEN (input_data->>'show_remaining_capacity')::boolean ELSE show_remaining_capacity END,
               waitlist_offer_duration_seconds = CASE WHEN input_data ? 'waitlist_offer_duration_seconds' THEN (input_data->>'waitlist_offer_duration_seconds')::integer ELSE waitlist_offer_duration_seconds END,
               capacity_revision = capacity_revision+1,
               title = CASE WHEN input_data ? 'title' THEN input_data->>'title' ELSE title END,
               -- Opening the real form ends its initial preparation phase.
               -- Later closing it is a pause, irrespective of test orders.
               data = CASE WHEN coalesce((input_data->>'is_open')::boolean,is_open) THEN
                 jsonb_set(coalesce(form_metadata,'{}'::jsonb),'{schedule}',
                  coalesce((form_metadata)->'schedule','{}'::jsonb)
                   ||'{"sale_preparation":false}'::jsonb)
                 ELSE form_metadata END,
               header = CASE WHEN input_data ? 'header' THEN input_data->>'header' ELSE header END,
               header_off = CASE WHEN input_data ? 'header_off' THEN input_data->>'header_off' ELSE header_off END,
               link = link_param,
               blueprint = CASE WHEN input_data ? 'blueprint' THEN NULLIF(input_data->>'blueprint','')::BIGINT ELSE blueprint END,
               bank_account = CASE WHEN input_data ? 'bank_account' THEN bank_account_val ELSE bank_account END,
               deadline_duration_seconds = CASE WHEN input_data ? 'deadline_duration_seconds' THEN deadline_val ELSE deadline_duration_seconds END,
               is_open = CASE WHEN input_data ? 'is_open' THEN (input_data->>'is_open')::boolean ELSE is_open END
         WHERE id = form_id;

        IF input_data ? 'form_fields' OR cardinality(deleted_fields)>0 OR cardinality(deleted_products)>0 THEN
          PERFORM public.assert_form_primary_products_internal(form_id,protected_primary_types);
        END IF;
        PERFORM public.validate_form_payment_configuration_internal(form_id);
        PERFORM 1 FROM public.inventory_pools pool
        WHERE public.room_rules_feature_enabled_internal(
                (SELECT features FROM public.occasions WHERE id = occasion_id))
          AND pool.id IN (
            SELECT c.inventory_pool FROM public.form_fields f
            JOIN eshop.products p ON p.product_type = f.product_type
            JOIN eshop.product_inventory_contexts pic ON pic.product = p.id
            JOIN public.inventory_contexts c ON c.id = pic.inventory_context
            WHERE f.form = form_id
          )
        ORDER BY pool.id FOR UPDATE;
        PERFORM public.assert_room_form_internal(form_id);

        ----------------------------------------------------------------------------
        -- After updating the form, requeue payment reminders for the whole occasion
        -- as the form's settings (e.g., is_reminder_enabled) might have changed.
        ----------------------------------------------------------------------------
        -- First, find the 'seconds_before_deadline' setting from the occasion's 'form' feature.
        SELECT (elem->>'reminder_interval_seconds')::BIGINT
          INTO v_seconds_before_deadline
          FROM public.occasions, jsonb_array_elements(features) AS elem
         WHERE id = occasion_id
           AND elem->>'code' = 'form'
         LIMIT 1;

        -- If the setting is found, call the function to rebuild the reminder queue.
        PERFORM public.queue_payment_reminders(occasion_id, COALESCE(v_seconds_before_deadline,86400));

        ----------------------------------------------------------------------------
        -- Prepare a success response
        ----------------------------------------------------------------------------
        PERFORM public.finish_form_pages_internal(form_id,input_data->'pages');
        PERFORM public.sync_form_blueprint_internal(form_id);
        PERFORM public.assert_form_seating_source_internal(form_id);
        result := JSONB_BUILD_OBJECT(
            'code', 200,
            'message', 'Form updated successfully',
            'form_id', form_id,
            'link', link_param,
            'pages', public.get_form_pages_internal(form_id),
            'form_fields', form_fields_data
        );

        PERFORM public.sync_sale_opening_settings_internal(form_id,previous_form_metadata);

        IF availability_new THEN
          PERFORM public.notification_center_form_created_internal(form_id);
        ELSE
          PERFORM public.notification_center_form_availability_internal(form_id,availability_at);
        END IF;
        PERFORM public.notification_center_form_capacity_internal(form_id);
    EXCEPTION WHEN raise_exception THEN
        -- Catch any exception and attempt to parse it as JSON; if not JSON, wrap it in our own JSON.
        result := CASE
            WHEN left(SQLERRM, 1) = '{' THEN SQLERRM::JSONB
            ELSE JSONB_BUILD_OBJECT('code', 5001, 'message', SQLERRM)
        END;
    END;

    RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.update_form_internal_v1(jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_orders/get_all_tickets_for_scan.sql
CREATE OR REPLACE FUNCTION public.get_all_tickets_for_scan(scan_code text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    occasion_id_val bigint;
    result jsonb; policy jsonb; max_items bigint; max_bytes bigint; found_items bigint;
BEGIN
    IF NOT public.check_scan_attempt_budget_v1(NULL) THEN
        RETURN jsonb_build_object('code',429,'message','abuse_limit_exceeded');
    END IF;
    SELECT o.id
    INTO occasion_id_val
    FROM public.get_scanner_occasion_for_scan_code_internal(scan_code) o;

    IF occasion_id_val IS NULL THEN
         PERFORM public.admit_scan_access_v1(NULL,false);
         RETURN jsonb_build_object('code',401,'message','invalid_scan_code');
    END IF;

    IF NOT public.admit_scan_access_v1(occasion_id_val,true) THEN
        RETURN jsonb_build_object('code',429,'message','abuse_limit_exceeded');
    END IF;
    policy:=public.abuse_effective_rules_v1('scan.export',(SELECT unit FROM public.occasions WHERE id=occasion_id_val),(SELECT organization FROM public.occasions WHERE id=occasion_id_val));
    SELECT (r->>'base_limit')::bigint INTO max_items FROM jsonb_array_elements(policy->'rules') r WHERE r->>'rule_key'='scan.export.items';
    SELECT (r->>'base_limit')::bigint INTO max_bytes FROM jsonb_array_elements(policy->'rules') r WHERE r->>'rule_key'='scan.export.bytes';
    IF max_items IS NULL OR max_bytes IS NULL THEN RAISE configuration_limit_exceeded USING MESSAGE='abuse_policy_missing'; END IF;
    SELECT count(*) INTO found_items FROM (SELECT id FROM eshop.tickets WHERE occasion=occasion_id_val LIMIT max_items+1) bounded;
    IF found_items>max_items THEN RETURN jsonb_build_object('code',429,'message','abuse_limit_exceeded'); END IF;

    SELECT jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'ticket_symbol', t.ticket_symbol,
            'state', t.state,
            'batch', (SELECT jsonb_build_object('title',b.title) FROM eshop.ticket_batch_items i JOIN eshop.ticket_batches b ON b.id=i.batch_id WHERE i.ticket_id=t.id AND b.occasion=occasion_id_val),
            'related_order', jsonb_build_object(
                 'data', public.redact_product_buyer_data_internal(t.data)
            )
        )
    )
    INTO result
    FROM (
        SELECT DISTINCT ON (t.id) t.id, t.ticket_symbol, t.state, o.data
        FROM eshop.tickets t
        JOIN eshop.order_product_ticket opt ON t.id = opt.ticket
        JOIN eshop.orders o ON opt."order" = o.id
        WHERE o.occasion = occasion_id_val
          AND t.state IS DISTINCT FROM 'storno' AND t.state IS DISTINCT FROM 'waitlisted'
          AND t.ticket_symbol IS NOT NULL AND o.state IS DISTINCT FROM 'waitlisted'
          AND NOT public.provider_ticket_requires_online_internal(t.id)
        ORDER BY t.id
    ) t;

    IF octet_length(result::text)>max_bytes THEN RETURN jsonb_build_object('code',429,'message','abuse_limit_exceeded'); END IF;
    RETURN COALESCE(result, '[]'::jsonb);
END;
$$;

-- SOURCE: eshop_orders/get_order_admin_detail.sql
CREATE OR REPLACE FUNCTION public.get_order_admin_detail(p_order bigint,p_occasion bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; places jsonb; tickets jsonb; plans jsonb; actions jsonb; placement jsonb;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF o.id IS NULL OR o.occasion IS DISTINCT FROM p_occasion OR public.can_read_orders(o.occasion) IS NOT TRUE THEN
  RETURN jsonb_build_object('code',404,'message','Order unavailable'); END IF;
 placement:=public.order_admin_placement_internal(o.id);
 places:=placement->'places';tickets:=placement->'tickets';plans:=placement->'plans';
 actions:=public.get_order_allowed_actions_internal_v1(o.id);
 RETURN jsonb_build_object('code',200,'data',jsonb_build_object(
  'orderRevision',public.operator_order_revision_internal_v1(o.id),'order',jsonb_build_object('id',o.id,'occasion',o.occasion,'form_id',o.form,'order_symbol',o.order_symbol,'order_sequence',o.order_sequence,
   'created_at',o.created_at,'updated_at',o.updated_at,'state',o.state,'price',o.price,'currency_code',o.currency_code,
   'data',o.data,'note_hidden',o.note_hidden,'allowedActions',actions,
   'canAddAdmission',public.can_write_orders(o.occasion) IS TRUE AND public.order_admission_blocker_internal(o.id,NULL) IS NULL
     AND EXISTS(SELECT 1 FROM public.order_admission_targets_internal(o.form)),
   'email_payment_version',o.email_payment_version,
   'email_payment_fingerprint',public.order_email_payment_fingerprint(o.id),
   'payment_method',(SELECT payment_method FROM eshop.payment_info WHERE id=o.payment_info)),
  'capabilities',jsonb_build_object('write',coalesce(public.can_write_orders(o.occasion),false),'allowedActions',actions),
  'payment',public.customer_order_payment_internal(o.id)-'transactions',
  'paymentOperations',public.payment_method_context_internal(o.id),
  'customerRequests',public.customer_order_change_requests_internal(o.id,public.can_write_orders(o.occasion)),
  -- Authorized admin metadata stays readable after payment. Never issue or
  -- regenerate instructions as a side effect of viewing an order.
  'bankPaymentDetails',(SELECT jsonb_build_object(
    'account',coalesce(b.account_number_human_readable,b.account_number),
    'iban',b.account_number,'creditorName',b.creditor_name,
    'referenceKind',CASE WHEN o.currency_code='EUR' THEN 'RF' ELSE 'VS' END,
    'reference',CASE WHEN o.currency_code='EUR' THEN pi.creditor_reference ELSE pi.variable_symbol::text END)
    FROM eshop.payment_info pi JOIN eshop.bank_accounts b ON b.id=pi.bank_account
    WHERE pi.id=o.payment_info AND pi.payment_method='bank'
      AND pi.currency_code=o.currency_code),
  'waitlistSummary',CASE WHEN o.state='waitlisted' OR o.source_waitlist_order_id IS NOT NULL THEN public.get_waitlist_summary_internal(o.id) END,
  'tickets',tickets,'places',places,'placesComplete',true,'plans',plans,
  'placementFingerprint',placement->>'placementFingerprint',
  'form',(SELECT jsonb_build_object('id',f.id,'title',f.title,'blueprint',f.blueprint) FROM public.forms f WHERE f.id=o.form AND f.occasion=o.occasion),
  'fields',(SELECT coalesce(jsonb_agg(to_jsonb(ff)||jsonb_build_object('product_type_data',
    CASE WHEN pt.id IS NOT NULL THEN jsonb_build_object('id',pt.id,'title',pt.title,'description',pt.description,'type',pt.type) END)
    ORDER BY ff."order",ff.id),'[]') FROM public.form_fields ff
    LEFT JOIN eshop.product_types pt ON pt.id=ff.product_type AND pt.occasion=o.occasion WHERE ff.form=o.form),
  'productCategories',(SELECT coalesce(jsonb_object_agg(p.id::text,p.product_type),'{}') FROM eshop.products p
    WHERE p.occasion=o.occasion AND EXISTS(SELECT 1 FROM jsonb_array_elements(tickets) t
      CROSS JOIN LATERAL jsonb_array_elements(coalesce(t#>'{snapshot,products}','[]')) pr WHERE pr->>'id'=p.id::text)),
  'answers',coalesce(o.data->'fields','[]'),
  'emailSummary',public.get_order_email_summary(o.id)
 ));
END $$;
CREATE OR REPLACE FUNCTION public.order_admin_placement_internal(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; places jsonb; tickets jsonb; plans jsonb; tr bigint;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF o.id IS NULL THEN RETURN NULL; END IF;
 places:=public.order_admin_places_internal(o.id);
 SELECT min(b.id) INTO tr FROM eshop.blueprints b CROSS JOIN LATERAL public.blueprint_seating_sources_internal(b.id) source WHERE b.occasion=o.occasion AND source.form_id=o.form HAVING count(*)=1;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'ticket_symbol',t.ticket_symbol,'state',t.state,
  'note',t.note,'note_hidden',t.note_hidden,'data',t.data,
  'snapshot',public.order_ticket_admission_snapshot_internal(coalesce((SELECT v FROM jsonb_array_elements(coalesce(o.data->'tickets','[]')) v WHERE v->>'id'=t.id::text),
    (SELECT v FROM eshop.orders_history h CROSS JOIN LATERAL jsonb_array_elements(coalesce(h.data->'tickets','[]')) v
     WHERE h."order"=o.id AND v->>'id'=t.id::text ORDER BY h.created_at DESC,h.id DESC LIMIT 1)),o.occasion),
  'items',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',x.id,'productId',x.product,
    'canEditBuyerAnswers',coalesce(public.can_write_orders(o.occasion),false)
    AND o.state NOT IN ('stock','waitlisted','preparing_payment','storno') AND t.state NOT IN ('waitlisted','storno')
    AND NOT EXISTS(SELECT 1 FROM eshop.ticket_batch_items b WHERE b.ticket_id=t.id)
    AND EXISTS(SELECT 1 FROM jsonb_array_elements(o.data->'tickets') snap
     CROSS JOIN LATERAL jsonb_array_elements(snap->'products') p WHERE snap->>'id'=t.id::text
      AND p->>'order_product_ticket_id'=x.id::text AND p->>'id'=x.product::text AND jsonb_array_length(p->'buyer_fields')>0)) ORDER BY x.id),'[]') FROM eshop.order_product_ticket x WHERE x."order"=o.id AND x.ticket=t.id),
  'admission',coalesce((SELECT jsonb_strip_nulls(jsonb_build_object('category',a.category,'reason',a.reason))
    FROM public.seating_admissions_internal(tr) a WHERE a.order_id=o.id AND a.ticket_id=t.id),'{}')
    || jsonb_strip_nulls(public.ticket_admission_integrity_internal(o.id,t.id)-'productIds'),
  'canMoveAdmission',public.can_write_orders(o.occasion) IS TRUE AND public.order_admission_blocker_internal(o.id,t.id) IS NULL,
  'batch',(SELECT jsonb_build_object('id',i.batch_id,'title',b.title,'ordinal',i.ordinal) FROM eshop.ticket_batch_items i JOIN eshop.ticket_batches b ON b.id=i.batch_id WHERE i.ticket_id=t.id)
 ) ORDER BY t.id),'[]') INTO tickets FROM eshop.tickets t
 WHERE t.occasion=o.occasion AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=t.id AND x."order"=o.id);
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',b.id,'title',b.title,'layoutRevision',b.layout_revision) ORDER BY b.id),'[]') INTO plans
 FROM eshop.blueprints b WHERE b.occasion=o.occasion AND EXISTS(SELECT 1 FROM jsonb_array_elements(places) v WHERE v->>'blueprintId'=b.id::text);
 RETURN jsonb_build_object('places',places,'tickets',tickets,'plans',plans,'placementFingerprint',md5(jsonb_build_object('order',o.id,'state',o.state,'form',o.form,'transition',tr,'places',places,'tickets',tickets)::text));
END $$;

-- SOURCE: eshop_orders/get_products_for_ticket.sql
CREATE OR REPLACE FUNCTION public.get_products_for_ticket(
  ticket_id bigint
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_occasion_id bigint;
  v_order_json jsonb;
  v_payment_info_json jsonb;
  v_ticket jsonb;
  v_latest_sent_at timestamptz;
  v_is_newer_available boolean := FALSE;
  v_order_id bigint;
  v_changes jsonb;
  v_admission jsonb;
  v_ticket_state text;
  v_batch boolean;
  v_actions jsonb;
  reference_history_data jsonb;
BEGIN
  -- Find the order containing the ticket and LEFT JOIN its associated payment_info.
  SELECT
    o.id,
    o.occasion,
    to_jsonb(o),
    to_jsonb(pi)
  INTO
    v_order_id,
    v_occasion_id,
    v_order_json,
    v_payment_info_json
  FROM eshop.orders AS o
  LEFT JOIN eshop.payment_info AS pi ON o.payment_info = pi.id
  WHERE EXISTS (
    SELECT 1
    FROM   jsonb_array_elements(o.data->'tickets') AS t
    WHERE  (t->>'id')::bigint = ticket_id
  );

  -- Check if the order was found.
  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'code',    404,
      'message', 'Ticket not found'
    );
  END IF;

  -- Permission check.
  IF public.can_read_orders(v_occasion_id) IS NOT TRUE THEN
    RETURN jsonb_build_object(
      'code',    403,
      'message', 'Not authorized to view this ticket'
    );
  END IF;

  -- Extract the full JSON object for the specified ticket from the order's data.
  SELECT t
  INTO   v_ticket
  FROM   jsonb_array_elements(v_order_json->'data'->'tickets') AS t
  WHERE  (t->>'id')::bigint = ticket_id;

  -- Older snapshots can predate the join ID. Enrich only when both sides
  -- contain exactly one unit of the product on this ticket.
  IF EXISTS(SELECT FROM jsonb_array_elements(v_ticket->'products') p WHERE NOT p ? 'order_product_ticket_id') THEN
    v_ticket := jsonb_set(v_ticket,'{products}',(
      SELECT jsonb_agg(CASE WHEN NOT item ? 'order_product_ticket_id' AND copies=1 AND links.id IS NOT NULL
                      THEN item||jsonb_build_object('order_product_ticket_id',links.id) ELSE item END ORDER BY n)
      FROM (SELECT p AS item,n,count(*) OVER(PARTITION BY p->>'id') AS copies
            FROM jsonb_array_elements(v_ticket->'products') WITH ORDINALITY a(p,n)) items
      LEFT JOIN LATERAL (SELECT min(x.id) AS id FROM eshop.order_product_ticket x
        WHERE x."order"=v_order_id AND x.ticket=ticket_id AND x.product=(item->>'id')::bigint HAVING count(*)=1) links ON true));
  END IF;

  v_admission := public.ticket_admission_integrity_internal(v_order_id,ticket_id)-'productIds';
  v_admission := v_admission||jsonb_build_object('recordedPlaces',coalesce((
    SELECT jsonb_agg(DISTINCT concat_ws(' · ',place->>'groupTitle',place->>'title'))
    FROM jsonb_array_elements(public.order_admin_places_internal(v_order_id)) place
    WHERE place->>'ticketId'=ticket_id::text),'[]'));
  v_actions := CASE WHEN public.can_write_orders(v_occasion_id) IS TRUE
    THEN public.get_order_allowed_actions_internal_v1(v_order_id) ELSE '["view"]'::jsonb END;
  SELECT t.state, EXISTS(SELECT 1 FROM eshop.ticket_batch_items bi WHERE bi.ticket_id=t.id)
  INTO v_ticket_state,v_batch FROM eshop.tickets t WHERE t.id=ticket_id;
  v_ticket := public.order_ticket_admission_snapshot_internal(v_ticket,v_occasion_id)
    || jsonb_build_object('state',v_ticket_state,'batch',CASE WHEN v_batch THEN '{}'::jsonb END);
  v_order_json := v_order_json || jsonb_build_object('allowedActions',v_actions,'payment_method',v_payment_info_json->'payment_method');

  v_changes := public.get_order_change_summary_v1(v_order_id);
  reference_history_data := v_changes->'referenceOrder';
  v_latest_sent_at := (v_changes->>'latestSentAt')::timestamptz;
  v_is_newer_available := (v_changes->>'hasChanges')::boolean;

  -- Build the simplified and comprehensive JSONB response object.
  RETURN jsonb_build_object(
    'code', 200,
    'data', jsonb_build_object(
      'ticket', v_ticket,
      'admission', v_admission,
      'canEdit', public.can_write_orders(v_occasion_id) IS TRUE AND v_actions ? 'edit'
        AND v_ticket_state NOT IN ('used','storno','waitlisted') AND NOT v_batch
        AND v_admission->>'reason' IS NULL
        AND NOT public.payment_method_is_online_internal(v_payment_info_json->>'payment_method')
        AND NOT EXISTS(SELECT 1 FROM eshop.order_discounts d WHERE d.order_id=v_order_id),
      'order', v_order_json,
      'payment_info', v_payment_info_json,
      'order_history', jsonb_build_object(
          'latest_sent_at', v_latest_sent_at,
          'is_newer_version_available', v_is_newer_available
      ),
      'reference_order_data', reference_history_data,
      'order_changes', v_changes
    )
  );
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object(
    'code',    500,
    'message', SQLERRM
  );
END;
$$;

-- SOURCE: eshop_orders/get_products_for_ticket_all_available.sql
CREATE OR REPLACE FUNCTION public.get_products_for_ticket_all_available(
  ticket_id bigint
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_occasion_id bigint;
  v_available   jsonb;
BEGIN
  -- find the ticket’s occasion
  SELECT occasion
  INTO   v_occasion_id
  FROM   eshop.tickets
  WHERE  id = ticket_id;

  IF NOT FOUND OR v_occasion_id IS NULL THEN
    RETURN jsonb_build_object(
      'code',    404,
      'message', 'Ticket not found'
    );
  END IF;

  IF public.can_read_orders(v_occasion_id) IS NOT TRUE THEN
    RETURN jsonb_build_object(
      'code',    403,
      'message', 'Not authorized'
    );
  END IF;

  -- aggregate all products for that occasion
  SELECT jsonb_agg(
           jsonb_build_object(
             'id',            p.id,
             'title',         p.title,
             'price',         p.price,
             'currency_code', p.currency_code,
             'type_title',    pt.title,
             'type',          pt.type,
             'buyer_fields', coalesce(p.buyer_fields,'[]'),
             'max_per_participant', public.effective_product_quantity_limit_internal(p.id,p.product_type,p.max_per_participant),
             'product_type',  pt.id
           )
         )
  INTO   v_available
  FROM   eshop.products p
  JOIN eshop.product_types pt
    ON pt.id = p.product_type
  WHERE p.occasion=v_occasion_id AND pt.occasion=v_occasion_id AND pt.type IS DISTINCT FROM 'spot';

  RETURN jsonb_build_object(
    'code', 200,
    'data', COALESCE(v_available, '[]'::jsonb)
  );
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object(
    'code',    500,
    'message', SQLERRM
  );
END;
$$;

-- SOURCE: eshop_orders/operator_orders.sql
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
CREATE OR REPLACE FUNCTION public.operator_order_snapshot_internal_v1(p_order bigint,p_detail boolean DEFAULT false)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT public.operator_order_facts_internal_v1(o.id) || jsonb_build_object(
   'createdAt',o.created_at,'updatedAt',o.updated_at,'revision',public.operator_order_revision_internal_v1(o.id),
   'customer',jsonb_build_object('name',o.data->>'name','surname',o.data->>'surname','email',o.data->>'email'),
   'payment',CASE WHEN p.id IS NULL THEN NULL ELSE jsonb_build_object('method',p.payment_method,'amount',p.amount::text,'paid',p.paid::text,'returned',p.returned::text,'net',(coalesce(p.paid,0)-coalesce(p.returned,0))::text,'pending',(SELECT coalesce(sum(r.amount),0)::text FROM eshop.refund_requests r WHERE r.payment_info=p.id AND r.status IN ('pending','processing','unknown')),'policy',p.data->'payment_policy','variableSymbol',p.variable_symbol::text,'deadline',p.deadline) END)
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

-- SOURCE: eshop_orders/order_admission_change.sql
CREATE OR REPLACE FUNCTION public.order_admission_rejection_internal(p_message text)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE error_data jsonb:='{}'; reason text;
BEGIN
 IF left(p_message,1)='{' THEN error_data:=p_message::jsonb; END IF;
 reason:=coalesce(error_data->>'errorCode',p_message);
 IF reason<>ALL(ARRAY['ADMISSION_DATA_AMBIGUOUS','ADMISSION_MULTIPLE_PRODUCTS','ADMISSION_TARGET_UNAVAILABLE',
   'ORDER_ADMISSION_UNAVAILABLE','ORDER_ADMISSION_DEPOSIT_UNSUPPORTED','ORDER_CHANGED_RELOAD_REQUIRED',
   'ADMISSION_SOURCE_REQUIRES_SEATING','PRODUCT_SCOPE_MISMATCH','PRODUCT_NOT_IN_FORM','PRODUCT_HIDDEN','PRODUCT_CAPACITY_EXCEEDED','FORM_CAPACITY_EXCEEDED',
   'USED_TICKET_PROTECTED','BATCH_TICKET_PRINT_IMMUTABLE','STRIPE_ORDER_PRICE_IMMUTABLE','DISCOUNTED_ORDER_PRICE_IMMUTABLE',
   'REQUIRED_FIELD_MISSING','INVALID_EMAIL','FORM_FIELD_AMBIGUOUS','FORM_FIELD_SCOPE_MISMATCH',
   'FORM_FIELD_TYPE_MISMATCH','FORM_FIELD_VALUE_CONFLICT','BLUEPRINT_CURRENCY_MISMATCH','INVENTORY_CONFLICT',
   'BLUEPRINT_INCOMPLETE_SELECTION_UNIT','BLUEPRINT_SEAT_UNAVAILABLE','BLUEPRINT_SEAT_PROTECTED',
   'BLUEPRINT_LAYOUT_MIGRATION_REQUIRED','ATOMIC_UNIT_INCOMPLETE','PRODUCT_MISMATCH','MODE_CHANGED',
   'PLACEMENT_MODE_AMBIGUOUS','ADMISSION_ASSIGNED_ELSEWHERE','CONTEXT_CHANGED','BLUEPRINT_SWAP_REJECTED',
   'BLUEPRINT_SWAP_MONEY_UNAVAILABLE','BLUEPRINT_UNIT_SIZE_MISMATCH','SEAT_UNAVAILABLE','HOLD_ACTIVE','PAYMENT_METHOD_POLICY_DISABLED',
   'PAYMENT_ACCOUNT_NOT_CONFIGURED','PRODUCT_BUYER_ANSWER_REQUIRED','PRODUCT_BUYER_ANSWER_INVALID',
   'PRODUCT_BUYER_CUSTOMIZATION_INVALID','PRODUCT_QUANTITY_INVALID','ORDER_PRODUCT_QUANTITY_LIMIT']) THEN
   RAISE EXCEPTION '%',p_message;
 END IF;
 RETURN jsonb_strip_nulls(jsonb_build_object('reason',reason,'fieldId',error_data->'fieldId'));
END $$;
CREATE OR REPLACE FUNCTION public.prepare_order_admission_change_internal(
 p_order bigint,p_ticket bigint,p_target jsonb,p_answers jsonb
)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; f public.forms; pi eshop.payment_info; src eshop.order_product_ticket;
 src_product jsonb; src_spot bigint; source_spots bigint[]:='{}'; source_tickets bigint[]:='{}';
 source_title text; all_same_product boolean; any_same_product boolean; target record; dst bigint; dst_spot bigint; quantity integer;
 ids bigint[]; selections jsonb:='[]'; people jsonb; person jsonb; fields jsonb; spot bigint;
 n integer:=0; delta numeric:=0; subtotal numeric; deposit numeric; currency_ok boolean; count_before integer;
 quote jsonb; facts jsonb; mapping jsonb; assignment jsonb; swap jsonb; capacity jsonb; blocker text;
BEGIN
 IF jsonb_typeof(p_target) IS DISTINCT FROM 'object' OR p_target-ARRAY['spotId','productId']<>'{}'
    OR coalesce(p_target->>'productId','')!~'^[1-9][0-9]{0,17}$'
    OR (p_target->>'spotId' IS NOT NULL AND p_target->>'spotId'!~'^[1-9][0-9]{0,17}$')
    OR jsonb_typeof(p_answers) IS DISTINCT FROM 'array' OR octet_length(p_answers::text)>131072 THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid admission selection';
 END IF;
 dst:=(p_target->>'productId')::bigint;
 dst_spot:=(p_target->>'spotId')::bigint;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 PERFORM public.lock_blueprint_scope_internal(ARRAY[o.occasion]);
 PERFORM public.payment_policy_fence_internal(oc.organization) FROM public.occasions oc WHERE oc.id=o.occasion;
 -- Only lock in-scope target rows. Target availability is rechecked below.
 SELECT * INTO f FROM public.forms WHERE id=o.form AND occasion=o.occasion;
 SELECT * INTO target FROM public.order_admission_targets_internal(f.id)
   WHERE product_id=dst AND spot_id IS NOT DISTINCT FROM dst_spot;
 IF NOT FOUND THEN RAISE EXCEPTION 'ADMISSION_TARGET_UNAVAILABLE'; END IF;
 IF EXISTS(SELECT 1 FROM eshop.spots WHERE id=ANY(target.spots) AND order_product_ticket IS NOT NULL) THEN
   RAISE EXCEPTION 'BLUEPRINT_SEAT_UNAVAILABLE';
 END IF;
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[o.id]);
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT f FROM public.forms WHERE id=o.form AND occasion=o.occasion;
 blocker:=public.order_admission_blocker_internal(o.id,p_ticket);
 IF blocker IS NOT NULL THEN RAISE EXCEPTION '%',blocker; END IF;
 PERFORM public.check_order_is_mutable(o.id);
 SELECT * INTO STRICT pi FROM eshop.payment_info WHERE id=o.payment_info;

 IF p_ticket IS NOT NULL THEN
   SELECT x.* INTO STRICT src FROM eshop.order_product_ticket x
   JOIN eshop.products p ON p.id=x.product JOIN eshop.product_types pt ON pt.id=p.product_type AND pt.type='spot'
   WHERE x.ticket=p_ticket AND x."order"=o.id;
   SELECT item INTO STRICT src_product FROM jsonb_array_elements(o.data->'tickets') t
   CROSS JOIN LATERAL jsonb_array_elements(t->'products') item
   WHERE t->>'id'=p_ticket::text AND item->>'id'=src.product::text;
   SELECT id INTO src_spot FROM eshop.spots WHERE order_product_ticket=src.id AND blueprint IS NOT NULL;
   IF src_spot IS NOT NULL THEN
     source_spots:=public.blueprint_selection_unit_spots_internal(src_spot);
   END IF;
   IF greatest(1,cardinality(target.spots))<>greatest(1,cardinality(source_spots)) OR p_answers<>'[]'::jsonb THEN
     RAISE EXCEPTION 'BLUEPRINT_INCOMPLETE_SELECTION_UNIT';
   END IF;
   IF (src.product=dst AND src_spot IS NOT DISTINCT FROM dst_spot) OR target.spots && source_spots THEN
     RAISE EXCEPTION 'ADMISSION_TARGET_UNAVAILABLE';
   END IF;
 END IF;

 quantity:=greatest(1,cardinality(target.spots));
 SELECT count(*) INTO count_before FROM public.get_order_tickets_internal(o.id) t WHERE t.state NOT IN ('storno','waitlisted');
 IF p_ticket IS NULL THEN
   IF count_before+quantity>least(public.ticket_order_limit(),coalesce((SELECT min((data->>'max_tickets')::integer)
       FROM public.form_fields WHERE form=f.id AND type='ticket'),public.ticket_order_limit()))
      OR (f.participant_capacity IS NOT NULL AND quantity>(public.get_form_capacity_snapshot_internal(f.id)->>'remainingPublic')::bigint) THEN
     RAISE EXCEPTION 'FORM_CAPACITY_EXCEEDED';
   END IF;
   people:=CASE WHEN quantity=1 THEN jsonb_build_array(p_answers) ELSE p_answers END;
   IF jsonb_array_length(people)<>quantity OR EXISTS(SELECT 1 FROM jsonb_array_elements(people) AS entry(value)
        WHERE jsonb_typeof(entry.value)<>'array') THEN RAISE EXCEPTION 'BLUEPRINT_INCOMPLETE_SELECTION_UNIT'; END IF;
   FOR person IN SELECT value FROM jsonb_array_elements(people) LOOP
     n:=n+1;
     spot:=target.spots[n];
     fields:=person;
     -- The target selector already owns the admission choice. Supply its exact
     -- form field when configured, so required products use the checkout owner.
     IF EXISTS(SELECT 1 FROM jsonb_array_elements(fields) a WHERE jsonb_typeof(a)<>'object'
       OR coalesce(a->>'_subFieldId','')!~'^[1-9][0-9]{0,17}$') THEN
       RAISE EXCEPTION 'FORM_FIELD_SCOPE_MISMATCH';
     END IF;
     IF spot IS NULL THEN
       fields:=fields||jsonb_build_array(jsonb_build_object('product_type',dst));
     END IF;
     selections:=selections||jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('spot',spot,'fields',fields)));
   END LOOP;
   selections:=public.normalize_form_ticket_answers_internal(f.id,selections);
   PERFORM public.validate_waitlist_answers_internal(f.id,o.data,selections,false);
 ELSE
   selections:=jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('spot',dst_spot,
     'fields',jsonb_build_array(jsonb_build_object('product_type',dst)))));
 END IF;

 -- Includes all existing order products, seat group members and inventory
 -- parents; a late hold or purchase is observed again under the same locks.
 SELECT ARRAY(SELECT DISTINCT (x->>'product_type')::bigint FROM jsonb_array_elements(selections) t
   CROSS JOIN LATERAL jsonb_array_elements(t->'fields') x WHERE x ? 'product_type'
   UNION SELECT s.product FROM eshop.spots s WHERE s.id=ANY(target.spots)) INTO ids;
 PERFORM public.lock_spot_assignment_scope_internal(
   ARRAY(SELECT s.id FROM eshop.spots s WHERE s.id=ANY(target.spots||source_spots) OR s.order_product_ticket=src.id ORDER BY s.id),
   '{}',true,ids,false,ARRAY[o.id],ARRAY[src.id]);
 IF public.order_admission_blocker_internal(o.id,p_ticket) IS NOT NULL THEN
   RAISE EXCEPTION '%',public.order_admission_blocker_internal(o.id,p_ticket);
 END IF;
 SELECT * INTO STRICT pi FROM eshop.payment_info WHERE id=o.payment_info;
 PERFORM public.check_blueprint_selection_units_internal(target.spots);
 IF EXISTS(SELECT 1 FROM eshop.spots s LEFT JOIN eshop.blueprint_seat_bindings sb ON sb.spot=s.id
   WHERE s.id=ANY(target.spots) AND (s.order_product_ticket IS NOT NULL OR sb.blocked OR s.product IS NULL
      OR s.secret IS NOT NULL AND s.secret_expiration_time>clock_timestamp())) THEN
   RAISE EXCEPTION 'BLUEPRINT_SEAT_UNAVAILABLE';
 END IF;
 IF src_spot IS NOT NULL AND EXISTS(SELECT 1 FROM eshop.spots s LEFT JOIN eshop.blueprint_seat_bindings sb ON sb.spot=s.id
   WHERE s.id=ANY(source_spots) AND (sb.spot IS NULL OR sb.blocked OR s.secret IS NOT NULL AND s.secret_expiration_time>clock_timestamp())) THEN
   RAISE EXCEPTION 'BLUEPRINT_SEAT_PROTECTED';
 END IF;

 IF p_ticket IS NOT NULL AND quantity>1 THEN
   SELECT array_agg(x.ticket ORDER BY a.n),string_agg(s.title,', ' ORDER BY a.n),
     bool_and(x.product=move_to.product),bool_or(x.product=move_to.product),
     jsonb_agg(jsonb_build_object('ticketId',x.ticket,'admissionItemId',x.id,
       'expectedSpotId',s.id,'targetSpotId',move_to.id) ORDER BY a.n)
   INTO source_tickets,source_title,all_same_product,any_same_product,mapping
   FROM unnest(source_spots) WITH ORDINALITY a(spot,n)
   JOIN eshop.spots s ON s.id=a.spot JOIN eshop.order_product_ticket x ON x.id=s.order_product_ticket
   JOIN eshop.spots move_to ON move_to.id=target.spots[a.n];
   IF all_same_product THEN
     assignment:=public.preview_ticket_seat_assignment(f.blueprint,mapping)->'data';
     IF jsonb_array_length(assignment->'blockers')>0 THEN
       RAISE EXCEPTION '%',assignment#>>'{blockers,0,reason}';
     END IF;
   ELSE
     -- A mixed group could reprice a member whose product did not change.
     -- The seat swap owner supports complete units with entirely new pricing.
     IF any_same_product OR EXISTS(SELECT 1 FROM eshop.spots s JOIN eshop.product_inventory_contexts pic ON pic.product=s.product
       WHERE s.id=ANY(source_spots||target.spots)) THEN RAISE EXCEPTION 'BLUEPRINT_INCOMPLETE_SELECTION_UNIT'; END IF;
     mapping:=NULL;
     SELECT public.preview_blueprint_seat_swap(o.occasion,oc.organization,oc.unit,f.blueprint,src_spot,dst_spot,true)
       INTO swap FROM public.occasions oc WHERE oc.id=o.occasion;
     IF swap->>'code' IS DISTINCT FROM '200' THEN RAISE EXCEPTION '%',swap->>'reason'; END IF;
     delta:=(swap#>>'{orders,0,delta}')::numeric;
     IF EXISTS(SELECT 1 FROM eshop.spots s JOIN eshop.products p ON p.id=s.product
       WHERE s.id=ANY(target.spots) AND coalesce((p.data#>>'{deposit,amount}')::numeric,0)<>0) THEN
       RAISE EXCEPTION 'ORDER_ADMISSION_DEPOSIT_UNSUPPORTED';
     END IF;
   END IF;
 ELSE
   source_tickets:=CASE WHEN p_ticket IS NULL THEN '{}' ELSE ARRAY[p_ticket] END;
   source_title:=concat_ws(' · ',src_product->>'title',(SELECT s.title FROM eshop.spots s WHERE s.id=src_spot));
   FOR person IN SELECT value FROM jsonb_array_elements(selections) LOOP
     spot:=(person->>'spot')::bigint;
     IF p_ticket IS NULL THEN
       SELECT ARRAY(SELECT product_id FROM public.product_selection_units_internal(person)
         UNION ALL SELECT s.product FROM eshop.spots s WHERE s.id=spot) INTO ids;
       PERFORM public.assert_single_ticket_admission_internal(ids);
       PERFORM public.product_buyer_answers_internal(p.id,p.buyer_fields,u.customization)
        FROM public.product_selection_units_internal(person) u JOIN eshop.products p ON p.id=u.product_id;
       PERFORM public.product_buyer_answers_internal(p.id,p.buyer_fields,person->'spot_customization')
        FROM eshop.spots s JOIN eshop.products p ON p.id=s.product WHERE s.id=spot;
       IF EXISTS(SELECT 1 FROM jsonb_array_elements(person->'fields') a
         WHERE a ? 'product_type' AND NOT a ? '_subFieldId' AND (spot IS NOT NULL OR a->>'product_type'<>dst::text)) THEN
         RAISE EXCEPTION 'PRODUCT_SCOPE_MISMATCH';
       END IF;
     ELSE
       SELECT array_agg(product) INTO ids FROM (
         SELECT x.product FROM eshop.order_product_ticket x WHERE x."order"=o.id AND x.ticket=p_ticket AND x.id<>src.id
         UNION ALL SELECT dst
       ) items;
     END IF;
     PERFORM public.assert_ticket_required_products_internal(f.id,ids);
     IF p_ticket IS NOT NULL THEN ids:=ARRAY[dst]; END IF;
     IF EXISTS(
       SELECT 1 FROM unnest(ids) i LEFT JOIN eshop.products p ON p.id=i AND p.occasion=o.occasion
       LEFT JOIN eshop.product_types pt ON pt.id=p.product_type AND pt.occasion=o.occasion
       WHERE p.id IS NULL OR pt.id IS NULL OR p.is_hidden OR p.price IS NULL OR p.price<0
     ) THEN RAISE EXCEPTION 'PRODUCT_SCOPE_MISMATCH'; END IF;
     PERFORM public.assert_admission_seating_internal(f.id,i,spot) FROM unnest(ids) i;
     SELECT coalesce(sum(p.price),0),coalesce(sum((p.data#>>'{deposit,amount}')::numeric),0),
       bool_and(p.currency_code=o.currency_code) INTO STRICT subtotal,deposit,currency_ok
     FROM unnest(ids) selected(product) JOIN eshop.products p ON p.id=selected.product;
     IF currency_ok IS NOT TRUE THEN RAISE EXCEPTION 'BLUEPRINT_CURRENCY_MISMATCH'; END IF;
     IF deposit<>0 AND (p_ticket IS NULL OR src.product<>dst) THEN RAISE EXCEPTION 'ORDER_ADMISSION_DEPOSIT_UNSUPPORTED'; END IF;
     -- Sum the same catalog prices that the materializer saves.
     delta:=delta+subtotal;
   END LOOP;
   IF p_ticket IS NOT NULL THEN
     IF src_product->>'price' IS NULL THEN RAISE EXCEPTION 'ADMISSION_DATA_AMBIGUOUS'; END IF;
     delta:=CASE WHEN src.product=dst THEN 0 ELSE delta-(src_product->>'price')::numeric END;
   END IF;
   IF p_ticket IS NOT NULL AND src.product=dst AND dst_spot IS NOT NULL THEN
     mapping:=jsonb_build_array(jsonb_build_object('ticketId',p_ticket,'admissionItemId',src.id,
       'expectedSpotId',src_spot,'targetSpotId',dst_spot));
     assignment:=public.preview_ticket_seat_assignment(f.blueprint,mapping)->'data';
     IF jsonb_array_length(assignment->'blockers')>0 THEN RAISE EXCEPTION '%',assignment#>>'{blockers,0,reason}'; END IF;
   ELSIF src_spot IS NOT NULL AND dst_spot IS NOT NULL AND NOT EXISTS(
     SELECT 1 FROM eshop.product_inventory_contexts WHERE product IN(src.product,dst)
   ) THEN
     SELECT public.preview_blueprint_seat_swap(o.occasion,oc.organization,oc.unit,f.blueprint,src_spot,dst_spot,true)
     INTO swap FROM public.occasions oc WHERE oc.id=o.occasion;
     IF swap->>'code'<>'200' THEN RAISE EXCEPTION '%',swap->>'reason'; END IF;
   END IF;

 END IF; -- individual move or additions

 IF delta<>0 AND coalesce(pi.deposit_amount,0)<>0 THEN RAISE EXCEPTION 'ORDER_ADMISSION_DEPOSIT_UNSUPPORTED'; END IF;
 IF delta<>0 AND public.payment_method_is_online_internal(pi.payment_method) THEN
   RAISE EXCEPTION 'STRIPE_ORDER_PRICE_IMMUTABLE';
 END IF;

 -- New addressed admissions use the same hold/capacity preflight as checkout.
 -- Assignment of the existing product does not consume another admission.
 IF dst_spot IS NOT NULL AND (p_ticket IS NULL OR mapping IS NULL) THEN
   capacity:=public.blueprint_hold_admission_internal(f.id,target.spots,NULL);
   IF capacity->>'code'<>'200' THEN RAISE EXCEPTION '%',capacity->>'reason'; END IF;
 END IF;

 -- Count product demand across a whole selection unit before showing the quote.
 IF p_ticket IS NULL THEN
   SELECT ARRAY(SELECT u.product_id FROM jsonb_array_elements(selections) t
     CROSS JOIN LATERAL public.product_selection_units_internal(t) u
     UNION ALL SELECT s.product FROM eshop.spots s WHERE s.id=ANY(target.spots)) INTO ids;
 ELSIF quantity=1 THEN ids:=CASE WHEN src.product=dst THEN '{}' ELSE ARRAY[dst] END;
 ELSE SELECT ARRAY(SELECT s.product FROM eshop.spots s WHERE s.id=ANY(target.spots) AND mapping IS NULL) INTO ids;
 END IF;
 IF EXISTS(SELECT 1 FROM unnest(ids) product JOIN eshop.products p ON p.id=product
   GROUP BY p.id,p.maximum HAVING coalesce(p.maximum,0)>0 AND count(*)+
     (SELECT count(*) FROM eshop.order_product_ticket x WHERE x.product=p.id)>p.maximum) THEN
   RAISE EXCEPTION 'PRODUCT_CAPACITY_EXCEEDED';
 END IF;
 -- For unaddressed products, the canonical availability owner includes
 -- standing holds. Allocation rechecks exact resources at confirmation.
 IF EXISTS(
   SELECT 1 FROM unnest(ids) AS chosen(id)
   WHERE NOT EXISTS(SELECT 1 FROM eshop.spots s WHERE s.id=ANY(target.spots) AND s.product=chosen.id)
   GROUP BY chosen.id
   HAVING count(*)>(public.blueprint_product_availability_internal(chosen.id)->>'available')::bigint
 ) THEN RAISE EXCEPTION 'PRODUCT_CAPACITY_EXCEEDED'; END IF;

 quote:=jsonb_build_object('sourceTitle',source_title,'targetTitle',target.title,
   'quantity',quantity,'ticketCount',count_before+CASE WHEN p_ticket IS NULL THEN quantity ELSE 0 END,
   'priceDelta',delta,'total',o.price+delta,'balance',o.price+delta-coalesce(pi.paid,0)+coalesce(pi.returned,0),
   'currencyCode',o.currency_code);
 facts:=jsonb_build_object('revision',public.operator_order_revision_internal_v1(o.id),'payment',to_jsonb(pi),
   'form',to_jsonb(f),'selections',selections,'quote',quote,'sourceSpot',src_spot,'target',p_target,
   'layoutRevision',(SELECT layout_revision FROM eshop.blueprints WHERE id=f.blueprint),
   'assignment',assignment->'fingerprint','swap',swap->'confirmationHash');
 RETURN jsonb_build_object('quote',quote||jsonb_build_object('fingerprint',encode(extensions.digest(facts::text,'sha256'),'hex')),
   'formId',f.id,'selection',selections,'sourceItemId',src.id,'sourceSpotId',src_spot,'sourceTicketIds',source_tickets,'mapping',mapping,
   'assignmentFingerprint',assignment->'fingerprint','swap',swap,'blueprintId',f.blueprint);
END $$;

-- SOURCE: eshop_orders/product_buyer_answers.sql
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

-- SOURCE: eshop_orders/scan_ticket.sql
CREATE OR REPLACE FUNCTION public.scan_ticket(scanned_id TEXT, scanned_code TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    ticket_row RECORD;
    order_json JSONB;
    products_json JSONB;
    spot_json JSONB;
    groups_json JSONB; -- New variable for groups
    order_id BIGINT;
    occasion_id BIGINT;
    hide_price BOOLEAN := FALSE;
    target_user_id UUID; -- New variable to store the resolved User ID
    expected_scan_code TEXT;
    is_uuid BOOLEAN;
    -- Deposit info variables
    v_deposit_amount NUMERIC;
    v_paid NUMERIC;
    v_amount NUMERIC;
    v_deposit_deadline_days INT;
    v_deposit_deadline TEXT;
    v_occ_start_time TIMESTAMPTZ;
    v_occ_features JSONB;
    v_deposit_feature JSONB;
    v_deposit_info JSONB;
BEGIN
    IF NOT public.check_scan_attempt_budget_v1((SELECT occasion FROM eshop.tickets WHERE ticket_symbol=scanned_id LIMIT 1)) THEN
        RETURN jsonb_build_object('code',429,'message','abuse_limit_exceeded');
    END IF;
    -----------------------------------------------------
    -- 1. Attempt to find ticket by Ticket Symbol
    -----------------------------------------------------
    SELECT *
      INTO ticket_row
    FROM eshop.tickets
    WHERE ticket_symbol = scanned_id
    LIMIT 1;

    -----------------------------------------------------
    -- 1.a. Fallback: Scan by User ID if Ticket Symbol not found
    -----------------------------------------------------
    IF ticket_row IS NULL THEN
        -- Check if the scanned_id is a valid UUID format
        is_uuid := scanned_id ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$';

        IF is_uuid THEN
            -- If scanned by UUID, we know the user immediately
            target_user_id := scanned_id::UUID;

            SELECT t.*
              INTO ticket_row
            FROM public.occasion_users ou
            JOIN public.occasions o ON ou.occasion = o.id
            JOIN public.occasions_hidden oh ON o.occasion_hidden = oh.id
            JOIN eshop.tickets t ON ou.ticket = t.id
            WHERE ou.user = target_user_id
              AND oh.secret = scanned_code
              AND NOT public.ticket_transfer_completed_internal(t.id)
            LIMIT 1;
        END IF;
    END IF;

    -----------------------------------------------------
    -- 1.b. Final Check if Ticket is still missing
    -----------------------------------------------------
    IF ticket_row IS NULL OR ticket_row.state='waitlisted' OR ticket_row.ticket_symbol IS NULL THEN
        PERFORM public.admit_scan_access_v1(NULL,false);
        RETURN jsonb_build_object('code', 404, 'message', 'Ticket or User with valid ticket not found');
    END IF;

    -----------------------------------------------------
    -- 2. Retrieve the associated order ID
    -----------------------------------------------------
    SELECT opt."order" INTO order_id
    FROM eshop.order_product_ticket opt
    WHERE opt.ticket = ticket_row.id
    LIMIT 1;

    IF order_id IS NULL THEN
        PERFORM public.admit_scan_access_v1(NULL,false);
        RETURN jsonb_build_object('code', 404, 'message', 'Order for ticket not found');
    END IF;

    -----------------------------------------------------
    -- 3. Retrieve the occasion ID from the order
    -----------------------------------------------------
    SELECT o.occasion, NOT coalesce((ss.config#>>'{sensitive,price}')::boolean,true)
      INTO occasion_id, hide_price
    FROM eshop.orders o
    JOIN public.occasions occ ON occ.id = o.occasion
    LEFT JOIN public.scanner_settings ss ON ss.occasion_id=occ.id
    WHERE o.id = order_id
    LIMIT 1;

    PERFORM public.check_occasion_writable(occasion_id);
    IF occasion_id IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Occasion for order not found');
    END IF;

    -----------------------------------------------------
    -- 3.b. Resolve User ID if not already found via UUID scan
    -----------------------------------------------------
    -- If we found the ticket via Symbol (Step 1), we need to find who holds it
    IF target_user_id IS NULL THEN
        SELECT "user" INTO target_user_id
        FROM public.occasion_users
        WHERE ticket = ticket_row.id
          AND occasion = occasion_id
        LIMIT 1;
    END IF;

    -----------------------------------------------------
    -- 4. Retrieve the expected scan_code
    -----------------------------------------------------
    SELECT oh.secret
      INTO expected_scan_code
    FROM public.occasions_hidden oh
    JOIN public.occasions o ON o.occasion_hidden = oh.id
    WHERE o.id = occasion_id
    LIMIT 1;

    IF expected_scan_code IS NULL THEN
        PERFORM public.admit_scan_access_v1(occasion_id,false);
        RETURN jsonb_build_object('code', 400, 'message', 'Scan code not defined for this occasion');
    END IF;

    -----------------------------------------------------
    -- 5. Validate the scanned_code
    -----------------------------------------------------
    IF scanned_code IS DISTINCT FROM expected_scan_code OR NOT EXISTS (
        SELECT 1 FROM public.get_scanner_occasion_for_scan_code_internal(scanned_code) proof
        WHERE proof.id=occasion_id
    ) THEN
        PERFORM public.admit_scan_access_v1(occasion_id,false);
        RETURN jsonb_build_object('code', 401, 'message', 'Scan code is not correct');
    END IF;

    -----------------------------------------------------
    -- 6. Fetch order, products, spot, AND GROUPS
    -----------------------------------------------------

    IF NOT public.admit_scan_access_v1(occasion_id,true) THEN
        RETURN jsonb_build_object('code',429,'message','abuse_limit_exceeded');
    END IF;
    IF NOT public.provider_ticket_admission_allowed_internal(ticket_row.id) THEN
        RETURN jsonb_build_object('code',403,'message','stripe_admission_hold');
    END IF;

    -- A. Fetch Order
    SELECT CASE
             WHEN hide_price THEN
               (to_jsonb(o) - 'price') || jsonb_build_object(
                 'data',
                 CASE
                   WHEN jsonb_typeof(o.data->'tickets') = 'array' THEN
                     jsonb_set(
                       o.data,
                       '{tickets}',
                       COALESCE(
                         (
                           SELECT jsonb_agg(
                             CASE
                               WHEN jsonb_typeof(ticket->'products') = 'array' THEN
                                 jsonb_set(
                                   ticket,
                                   '{products}',
                                   COALESCE(
                                     (
                                       SELECT jsonb_agg(product - 'price')
                                       FROM jsonb_array_elements(ticket->'products') AS product
                                     ),
                                     '[]'::jsonb
                                   ),
                                   FALSE
                                 )
                               ELSE ticket
                             END
                           )
                           FROM jsonb_array_elements(o.data->'tickets') AS ticket
                         ),
                         '[]'::jsonb
                       ),
                       FALSE
                     )
                   ELSE o.data
                 END
               )
             ELSE to_jsonb(o)
           END
      INTO order_json
    FROM eshop.orders o
    WHERE o.id = order_id;

    -- B. Fetch Products
    SELECT jsonb_agg(
             CASE
               WHEN hide_price THEN
                 jsonb_build_object(
                   'id', p.id,
                   'title', p.title,
                   'order', p."order",
                   'description', p.description,
                   'currency_code', p.currency_code
                 )
               ELSE
                 jsonb_build_object(
                   'id', p.id,
                   'title', p.title,
                   'price', p.price,
                   'order', p."order",
                   'description', p.description,
                   'currency_code', p.currency_code
                 )
             END
           )
      INTO products_json
    FROM eshop.products p
    WHERE p.id IN (
        SELECT opt.product
          FROM eshop.order_product_ticket opt
         WHERE opt.ticket = ticket_row.id
    );

    -- C. Fetch Spot
    SELECT row_to_json(s) INTO spot_json
    FROM eshop.spots s
    WHERE s.order_product_ticket IN (
        SELECT opt.id
          FROM eshop.order_product_ticket opt
         WHERE opt.ticket = ticket_row.id
    )
    LIMIT 1;

    -- D. Fetch User Groups (New Logic)
    IF target_user_id IS NOT NULL THEN
        -- We construct a JSON object compatible with UserGroupInfoModel
        -- We join user_groups -> user_group_info -> places to get full context
        SELECT jsonb_agg(
                 to_jsonb(ugi) ||
                 jsonb_build_object(
                    'place_object', row_to_json(p)
                 )
               )
        INTO groups_json
        FROM public.user_groups ug
        JOIN public.user_group_info ugi ON ug."group" = ugi.id
        LEFT JOIN public.places p ON ugi.place = p.id
        WHERE ug."user" = target_user_id
          AND ugi.occasion = occasion_id;
    END IF;

    -----------------------------------------------------
    -- 6E. Fetch deposit info for deposit orders
    -----------------------------------------------------
    SELECT pi.deposit_amount, coalesce(pi.paid,0)-coalesce(pi.returned,0), pi.amount
    INTO v_deposit_amount, v_paid, v_amount
    FROM eshop.payment_info pi
    JOIN eshop.orders o ON o.payment_info = pi.id
    WHERE o.id = order_id;

    IF v_deposit_amount IS NOT NULL THEN
        -- Get occasion features and start_time for deposit deadline
        SELECT occ.features, occ.start_time
        INTO v_occ_features, v_occ_start_time
        FROM public.occasions occ
        WHERE occ.id = occasion_id;

        -- Read deposit deadline from deposit feature in features JSONB
        SELECT elem INTO v_deposit_feature
        FROM jsonb_array_elements(v_occ_features) elem
        WHERE elem->>'code' = 'deposit';

        v_deposit_deadline_days := (v_deposit_feature->>'deposit_deadline_days')::int;
        v_deposit_deadline := v_deposit_feature->>'deposit_deadline';

        v_deposit_info := jsonb_build_object(
            'remaining_amount', GREATEST(0, COALESCE(v_amount, 0) - COALESCE(v_paid, 0)),
            'is_fully_paid', COALESCE(v_paid, 0) >= COALESCE(v_amount, 0),
            'deadline_type', CASE
                WHEN v_deposit_deadline = 'on_site' THEN 'on_site'
                WHEN v_deposit_deadline_days IS NOT NULL THEN 'date'
                ELSE NULL
            END,
            'deadline_date', CASE
                WHEN v_deposit_deadline_days IS NOT NULL AND v_deposit_deadline IS DISTINCT FROM 'on_site'
                THEN (v_occ_start_time - make_interval(days => v_deposit_deadline_days))::text
                ELSE NULL
            END,
            'deposit_amount', v_deposit_amount,
            'total_amount', v_amount,
            'paid_amount', COALESCE(v_paid, 0)
        );
    END IF;

    -----------------------------------------------------
    -- 7. Return the compiled JSONB response
    -----------------------------------------------------
    RETURN jsonb_build_object(
        'code', 200,
        'ticket', to_jsonb(ticket_row)||jsonb_build_object('online_required',(public.provider_ticket_requires_online_internal(ticket_row.id) OR public.ticket_transfer_admission_online_only_internal(ticket_row.id)),'batch',(SELECT jsonb_build_object('title',b.title) FROM eshop.ticket_batch_items i JOIN eshop.ticket_batches b ON b.id=i.batch_id WHERE i.ticket_id=ticket_row.id AND b.occasion=occasion_id)),
        'order', public.redact_product_buyer_data_internal(order_json),
        'products', products_json,
        'spot', spot_json,
        'groups', COALESCE(groups_json, '[]'::jsonb),
        'deposit_info', v_deposit_info
    );

EXCEPTION
    WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'code', 500,
            'message', 'An unexpected error occurred: ' || SQLERRM
        );
END;
$$;

-- SOURCE: eshop_orders/update_ticket_products_client_sync_v1.sql
CREATE OR REPLACE FUNCTION public.update_ticket_products_client_sync_v1(p_ticket bigint, p_products jsonb, p_command_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = public,extensions
AS $function$
DECLARE v_actor uuid:=auth.uid(); v_occasion bigint; v_begin jsonb; v_hash text;
  v_users uuid[]; v_result jsonb;
BEGIN
  SELECT t.occasion INTO v_occasion FROM eshop.tickets t WHERE t.id=p_ticket;
  IF v_actor IS NULL OR v_occasion IS NULL OR p_products IS NULL
    OR jsonb_typeof(p_products)<>'array' OR jsonb_array_length(p_products)>1000
    OR octet_length(p_products::text)>1048576
    OR NOT public.can_write_orders(v_occasion) THEN
    RAISE insufficient_privilege USING MESSAGE='order editor required'; END IF;
  v_hash:=encode(extensions.digest(convert_to(jsonb_build_object(
    'ticket',p_ticket,'products',p_products)::text,'UTF8'),'sha256'),'hex');
  PERFORM public.lock_blueprint_scope_internal(ARRAY[v_occasion]);
  v_begin:=public.begin_client_mutation_v1(p_command_id,
    'inventory.ticket.products',v_occasion,v_actor,v_hash);
  IF public.can_write_orders(v_occasion) IS NOT TRUE THEN
    RAISE insufficient_privilege USING MESSAGE='order editor required';
  END IF;
  IF v_begin->>'disposition'='replay' THEN RETURN v_begin->'response'; END IF;
  SELECT COALESCE(array_agg(ou."user"),'{}'::uuid[]) INTO v_users
    FROM public.occasion_users ou
    WHERE ou.occasion=v_occasion AND ou.ticket=p_ticket;
  BEGIN
    v_result:=public.update_ticket_products_internal_v1(p_ticket,p_products);
  EXCEPTION WHEN raise_exception THEN
    IF left(SQLERRM,1)='{' AND (SQLERRM::jsonb->>'errorCode') IN (
      'PRODUCT_BUYER_ANSWER_REQUIRED','PRODUCT_BUYER_ANSWER_INVALID','PRODUCT_BUYER_CUSTOMIZATION_INVALID','PRODUCT_QUANTITY_INVALID') THEN
      RETURN public.complete_client_mutation_outcome_v1(p_command_id,'rejected',400,SQLERRM::jsonb);
    END IF;
    IF SQLERRM NOT IN ('ADMISSION_CHANGE_REQUIRES_COMMAND','ADMISSION_DATA_AMBIGUOUS',
      'ORDER_PRODUCT_UNIT_ID_REQUIRED','ORDER_PRODUCT_UNIT_MISMATCH','PRODUCT_QUANTITY_INVALID','ORDER_PRODUCT_QUANTITY_LIMIT') THEN RAISE; END IF;
    RETURN public.complete_client_mutation_outcome_v1(p_command_id,'conflict',409,jsonb_build_object('reason',SQLERRM));
  END;
  RETURN public.complete_private_inventory_mutation_v1(p_command_id,v_occasion,
    'inventory.ticket.products',jsonb_build_array(jsonb_build_object(
      'entityType','ticket_products','entityId',p_ticket,'operation','update',
      'safeLabel','Ticket products','changedFields',jsonb_build_array(
        'products','allocations'))),v_users,v_result);
END; $function$
;
REVOKE ALL ON FUNCTION public.update_ticket_products_client_sync_v1(bigint,jsonb,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.update_ticket_products_client_sync_v1(bigint,jsonb,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.update_ticket_products_client_sync_v1(bigint,jsonb,uuid) TO authenticated;

-- SOURCE: eshop_orders/update_ticket_products_ws.sql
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

-- SOURCE: eshop_ticket_batches/policy.sql
CREATE OR REPLACE FUNCTION public.ticket_batch_selection_summary_internal(p_form bigint,p_selection jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE fid bigint; oc bigint; invalid boolean; currency text; total numeric; item record; capacity jsonb;
BEGIN
 SELECT occasion INTO STRICT oc FROM public.forms WHERE id=p_form;
 IF (SELECT count(*) FROM jsonb_array_elements(p_selection) t WHERE t->>'spot' IS NOT NULL)<>
  (SELECT count(DISTINCT t->>'spot') FROM jsonb_array_elements(p_selection) t WHERE t->>'spot' IS NOT NULL) THEN
  RAISE EXCEPTION 'BATCH_DUPLICATE_SPOT'; END IF;
 PERFORM public.assert_single_ticket_admission_internal(ARRAY(
   SELECT (field->>'product_type')::bigint FROM jsonb_array_elements(t->'fields') field
   UNION ALL SELECT s.product FROM eshop.spots s WHERE s.id=(t->>'spot')::bigint))
 FROM jsonb_array_elements(p_selection) t;
 FOR item IN
  WITH choices AS (
   SELECT n,(a->>'product_type')::bigint product,false seated FROM jsonb_array_elements(p_selection) WITH ORDINALITY t(v,n)
    CROSS JOIN LATERAL jsonb_array_elements(coalesce(v->'fields','[]')) a
   UNION ALL SELECT n,s.product,true FROM jsonb_array_elements(p_selection) WITH ORDINALITY t(v,n)
    LEFT JOIN eshop.spots s ON s.id=(v->>'spot')::bigint WHERE v->>'spot' IS NOT NULL)
  SELECT c.*,p.price,p.currency_code,p.maximum,p.is_hidden,p.occasion,pt.type,pt.occasion type_occasion,p.product_type,
   EXISTS(SELECT 1 FROM public.form_fields ff WHERE ff.form=p_form AND ff.product_type=p.product_type AND NOT ff.is_hidden) offered,
   (SELECT count(*) FROM eshop.order_product_ticket x WHERE x.product=p.id) occupied,
   count(*) OVER(PARTITION BY c.product) selected
  FROM choices c LEFT JOIN eshop.products p ON p.id=c.product LEFT JOIN eshop.product_types pt ON pt.id=p.product_type
 LOOP
  IF item.occasion IS DISTINCT FROM oc OR item.type_occasion IS DISTINCT FROM oc OR item.is_hidden
   OR item.price IS NULL OR item.price<0 OR (NOT item.seated AND NOT item.offered) THEN RAISE EXCEPTION 'BATCH_PRODUCT_UNAVAILABLE'; END IF;
  IF EXISTS(SELECT 1 FROM eshop.products p WHERE p.id=item.product AND jsonb_array_length(p.buyer_fields)>0) THEN
    RAISE EXCEPTION 'BATCH_PRODUCT_BUYER_FIELDS_UNSUPPORTED'; END IF;
  IF item.maximum>0 AND item.occupied+item.selected>item.maximum THEN RAISE EXCEPTION 'PRODUCT_CAPACITY_EXCEEDED'; END IF;
  IF currency IS NULL THEN currency:=item.currency_code;
  ELSIF currency IS DISTINCT FROM item.currency_code THEN RAISE EXCEPTION 'BATCH_CURRENCY_MISMATCH'; END IF;
  total:=coalesce(total,0)+item.price;
 END LOOP;
 IF total IS NULL OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_selection) t WHERE t->>'spot' IS NULL AND NOT EXISTS(
  SELECT 1 FROM jsonb_array_elements(coalesce(t->'fields','[]')) a JOIN eshop.products p ON p.id=(a->>'product_type')::bigint
  JOIN eshop.product_types pt ON pt.id=p.product_type WHERE pt.type='spot')) THEN RAISE EXCEPTION 'BATCH_ADMISSION_PRODUCT_REQUIRED'; END IF;
 capacity:=public.get_form_capacity_snapshot_internal(p_form);
 IF (capacity->>'enabled')::boolean AND jsonb_array_length(p_selection)>(capacity->>'remainingPublic')::bigint THEN RAISE EXCEPTION 'FORM_CAPACITY_EXCEEDED'; END IF;
 RETURN jsonb_build_object('count',jsonb_array_length(p_selection),'prices',jsonb_build_array(jsonb_build_object('currency_code',currency,'amount',total)),'capacity',capacity);
END $$;

-- SOURCE: eshop_waitlist/capabilities.sql
CREATE OR REPLACE FUNCTION public.get_waitlist_offer_form(p_token text,p_offer_id uuid,p_order_id bigint,p_client_capabilities jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE oid bigint; fid bigint; bundle jsonb; w eshop.waitlist_offers;
BEGIN
 PERFORM set_config('response.headers','[{"Cache-Control":"no-store"},{"Referrer-Policy":"no-referrer"}]',true);
 SELECT * INTO w FROM eshop.waitlist_offers WHERE id=p_offer_id;
 oid:=coalesce(w.order_id,p_order_id);
 fid:=public.check_waitlist_scope_internal(oid,p_offer_id,p_token,auth.uid(),CASE WHEN p_offer_id IS NULL THEN 'withdraw' ELSE 'read' END);
 -- Terminal links explain their own outcome without exposing form answers,
 -- contact data, products, or payment details after capability revocation.
 IF p_offer_id IS NOT NULL AND (w.expires_at<=clock_timestamp() OR NOT EXISTS(
  SELECT 1 FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND outcome='pending')) THEN
  RETURN jsonb_build_object('code',200,'registrationMode','offer',
   'occasionTitle',(SELECT title FROM public.occasions WHERE id=(SELECT occasion FROM eshop.orders WHERE id=oid)),
   'orderSymbol',(SELECT order_symbol FROM eshop.orders WHERE id=oid),
   'timeZone',public.get_waitlist_form_timezone_internal(fid),
   'communicationTone',public.get_effective_form_data(fid)->>'communication_tone',
   'form',NULL,'formLink',(SELECT link FROM public.forms WHERE id=fid),
   'organizationIdentity',(SELECT CASE WHEN o.organization=u.organization THEN public.get_verified_unit_identity_internal(u.id) END FROM public.forms f JOIN public.occasions o ON o.id=f.occasion JOIN public.units u ON u.id=o.unit WHERE f.id=fid),
   'offerId',w.id,'pendingCount',0,'expiresAt',w.expires_at,'serverTime',clock_timestamp(),
   'offerStatus',CASE
    WHEN EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND outcome='declined') THEN 'declined'
    WHEN EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND outcome='cancelled') THEN 'cancelled'
    WHEN EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND (outcome='expired' OR outcome='pending' AND w.expires_at<=clock_timestamp())) THEN 'expired'
    ELSE 'accepted' END,'tickets','[]'::jsonb,'slots','[]'::jsonb);
 END IF;
 -- A revoked token can explain a terminal outcome above, never reopen live data.
 IF p_token IS NOT NULL AND EXISTS(SELECT 1 FROM eshop.waitlist_capabilities
  WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex') AND revoked_at IS NOT NULL) THEN
  RAISE EXCEPTION 'INVALID_CAPABILITY';
 END IF;
 IF p_offer_id IS NOT NULL AND NOT coalesce(p_client_capabilities ? 'product_buyer_fields_v1',false)
 AND public.form_buyer_product_config_internal(fid) IS NOT NULL THEN
  RETURN jsonb_build_object('code',426,'errorCode','PRODUCT_BUYER_FIELDS_CLIENT_UPDATE_REQUIRED'); END IF;
 IF p_offer_id IS NOT NULL AND NOT coalesce(p_client_capabilities ? 'form_pages_v1',false)
    AND EXISTS(SELECT 1 FROM public.form_pages WHERE form=fid) THEN
  RETURN jsonb_build_object('code',426,'errorCode','FORM_PAGES_CLIENT_UPDATE_REQUIRED');
 END IF;
 bundle:=public.get_form_bundle_internal(fid,true)::jsonb;
 bundle:=jsonb_set(bundle,'{data,form_revision}',to_jsonb(public.get_customer_form_revision_internal(fid,
   CASE WHEN p_offer_id IS NOT NULL THEN 'offer' ELSE 'waitlist' END)),true);
 bundle:=jsonb_set(bundle,'{data,registrationMode}',to_jsonb(CASE WHEN p_offer_id IS NOT NULL THEN 'offer'::text ELSE 'waitlist' END),true);
 RETURN jsonb_build_object('code',200,'form',bundle->'data','registrationMode',CASE WHEN p_offer_id IS NOT NULL THEN 'offer' ELSE 'waitlist' END,
  'timeZone',public.get_waitlist_form_timezone_internal(fid),
  'orderSymbol',(SELECT order_symbol FROM eshop.orders WHERE id=oid),
  'occasionTitle',(SELECT occ.title FROM public.occasions occ JOIN eshop.orders source ON source.occasion=occ.id WHERE source.id=oid),
  'orderData',(SELECT data FROM eshop.orders WHERE id=oid),'pendingCount',(SELECT count(*) FROM eshop.waitlist_offer_slots WHERE offer_id=p_offer_id AND outcome='pending' AND w.expires_at>clock_timestamp()),
  'orderId',oid,'offerId',p_offer_id,'serverTime',clock_timestamp(),'expiresAt',w.expires_at,
  'tickets',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'displayName',public.get_waitlist_ticket_display_name_internal(fid,data,CASE WHEN (SELECT count(*) FROM public.get_order_tickets_internal(oid))=1 THEN (SELECT source.data FROM eshop.orders source WHERE source.id=oid) ELSE '{}'::jsonb END),'answers',public.extract_ticket_answers_internal(fid,data),'lifecycle',public.get_effective_waitlist_ticket_lifecycle_internal(id)) ORDER BY created_at,id),'[]')
   FROM public.get_order_tickets_internal(oid)),
  'slots',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'ticketId',ticket_id,'outcome',CASE WHEN outcome='pending' AND w.expires_at<=clock_timestamp() THEN 'expired' ELSE outcome END)),'[]')
   FROM eshop.waitlist_offer_slots WHERE offer_id=p_offer_id),'waitlistSummary',public.get_waitlist_summary_internal(oid));
EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('code',403,'errorCode','INVALID_CAPABILITY');
END $$;

-- SOURCE: eshop_waitlist/order_overview.sql
CREATE OR REPLACE FUNCTION public.get_customer_order_overview_internal(p_token text,p_order_id bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE root eshop.orders; cap eshop.waitlist_capabilities; occ public.occasions; f public.forms;
 ids bigint[]; result jsonb;
BEGIN
 PERFORM set_config('response.headers','[{"Cache-Control":"no-store"},{"Referrer-Policy":"no-referrer"}]',true);
 SELECT * INTO root FROM eshop.orders WHERE id=p_order_id AND source_waitlist_order_id IS NULL;
 SELECT * INTO occ FROM public.occasions WHERE id=root.occasion;
 SELECT * INTO f FROM public.forms WHERE id=root.form AND occasion=occ.id;
 SELECT * INTO cap FROM eshop.waitlist_capabilities WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex')
 AND kind='order_view' AND order_id=root.id AND form_id=f.id AND organization_id=occ.organization
 AND revoked_at IS NULL AND expires_at>statement_timestamp();
 IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' OR cap.token_hash IS NULL THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
 SELECT array_agg(id) INTO ids FROM eshop.orders WHERE id=root.id OR (source_waitlist_order_id=root.id AND NOT (
  NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE "order"=eshop.orders.id)
  AND EXISTS(SELECT 1 FROM eshop.waitlist_acceptance_attempts WHERE target_order_id=eshop.orders.id AND source_order_id=root.id AND state='aborted')));
 -- Reject malformed provenance rather than expanding an apparently related scope.
 IF EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=ANY(ids) AND (o.form IS DISTINCT FROM f.id OR o.occasion IS DISTINCT FROM occ.id))
 OR EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.tickets t ON t.id=x.ticket WHERE x."order"=ANY(ids)
  AND (t.occasion<>occ.id OR EXISTS(SELECT 1 FROM eshop.order_product_ticket y WHERE y.ticket=t.id AND y."order" IS DISTINCT FROM x."order")))
 OR EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=ANY(ids) AND o.source_waitlist_order_id=root.id AND NOT EXISTS(
  SELECT 1 FROM eshop.waitlist_offer_slots s JOIN eshop.waitlist_offers w ON w.id=s.offer_id
  JOIN eshop.order_product_ticket x ON x.ticket=s.ticket_id AND x."order"=o.id
  WHERE w.order_id=root.id AND w.form_id=f.id AND s.form_id=f.id AND s.outcome='accepted' AND s.resulting_order_id=o.id))
 OR EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x."order"=ANY(ids) AND x."order"<>root.id AND NOT EXISTS(
  SELECT 1 FROM eshop.waitlist_offer_slots s JOIN eshop.waitlist_offers w ON w.id=s.offer_id
  WHERE s.ticket_id=x.ticket AND s.resulting_order_id=x."order" AND s.outcome='accepted' AND w.order_id=root.id AND w.form_id=f.id))
 THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
 SELECT jsonb_build_object('code',200,'root',jsonb_build_object('id',root.id,'symbol',root.order_symbol,'createdAt',root.created_at,'state',root.state,'title',occ.title,'formLink',f.link,'communicationTone',public.effective_form_metadata_internal(f.data,(SELECT data FROM public.units WHERE id=occ.unit))->>'communication_tone','hasTickets',public.uses_ticket_terminology_internal(occ.features)),
 'timeline',(SELECT coalesce(jsonb_agg(event ORDER BY happened,sort_key),'[]') FROM (
  SELECT root.created_at happened,'0' sort_key,jsonb_build_object('kind',CASE WHEN root.state='waitlisted' THEN 'waitlist_entered' ELSE 'order_ordered' END,'at',root.created_at,'symbol',root.order_symbol) event
  WHERE root.state='waitlisted' OR NOT EXISTS(SELECT 1 FROM eshop.orders_history WHERE "order"=root.id AND state='ordered')
  UNION ALL
  SELECT w.created_at,'1'||w.id::text,jsonb_build_object('kind','places_offered','at',w.created_at)
  FROM eshop.waitlist_offers w WHERE w.order_id=root.id AND w.form_id=f.id
  UNION ALL
  SELECT s.updated_at,'2'||s.id::text,jsonb_build_object('kind','offer_'||s.outcome,'at',s.updated_at)
  FROM eshop.waitlist_offer_slots s JOIN eshop.waitlist_offers w ON w.id=s.offer_id
  WHERE w.order_id=root.id AND w.form_id=f.id AND s.form_id=f.id AND s.outcome IN ('accepted','declined','cancelled','expired')
  UNION ALL
  SELECT t.created_at,'4'||t.id::text,jsonb_build_object('kind',CASE WHEN m.voided THEN 'payment_adjustment_voided' WHEN m.is_refund THEN 'refund' WHEN t.amount>0 THEN 'payment_received' ELSE 'payment_adjustment' END,
   'at',t.created_at,'timeKind','recorded','amount',t.amount,'currency',trim(t.currency),'symbol',o.order_symbol,
   'paymentMethod',CASE WHEN b.type='CASH' THEN 'cash' WHEN nullif(trim(b.account_number),'') IS NOT NULL THEN 'bank' END,
   'recipientAccount',CASE WHEN b.type<>'CASH' THEN coalesce(nullif(trim(b.account_number_human_readable),''),nullif(trim(b.account_number),'')) END)
  FROM eshop.orders o JOIN eshop.transactions t ON t.payment_info=o.payment_info JOIN LATERAL public.payment_transaction_movements_internal(o.payment_info) m ON m.transaction_id=t.id LEFT JOIN eshop.bank_accounts b ON b.id=t.bank_account_id WHERE o.id=ANY(ids) AND t.created_at IS NOT NULL
  UNION ALL
  SELECT h.created_at,'3'||h.id::text,jsonb_build_object(
   'kind',CASE WHEN h.state IS DISTINCT FROM h.previous_state THEN 'order_'||h.state ELSE 'order_changed' END,
   'at',h.created_at,'symbol',h.order_symbol,'previousState',h.previous_state,'state',h.state,
   'previousTotal',CASE WHEN h.price IS DISTINCT FROM h.previous_price AND h.previous_state IS NOT NULL THEN h.previous_price END,
   'total',h.price,'currency',h.currency_code,
   'itemsChanged',h.previous_state IS NOT NULL AND h.items IS DISTINCT FROM h.previous_items,
   'itemsBefore',CASE WHEN h.previous_state IS NOT NULL AND h.items IS DISTINCT FROM h.previous_items THEN
     (SELECT jsonb_agg(i-'_answerFields' ORDER BY n) FROM jsonb_array_elements(h.previous_items) WITH ORDINALITY a(i,n)) END,
   'itemsAfter',CASE WHEN h.previous_state IS NOT NULL AND h.items IS DISTINCT FROM h.previous_items THEN
     (SELECT jsonb_agg((i-'_answerFields')||CASE WHEN changes.labels IS NOT NULL
       THEN jsonb_build_object('buyerAnswersChanged',true,'changedBuyerFieldLabels',changes.labels)
       ELSE '{}'::jsonb END ORDER BY n)
      FROM jsonb_array_elements(h.items) WITH ORDINALITY a(i,n)
      LEFT JOIN LATERAL (
        SELECT jsonb_agg(field->'label' ORDER BY pos) labels
        FROM jsonb_array_elements(h.previous_items) prev,
          LATERAL jsonb_array_elements(i->'_answerFields') WITH ORDINALITY fields(field,pos)
        WHERE prev->>'orderItemId'=i->>'orderItemId' AND field->'value' IS DISTINCT FROM (
          SELECT old->'value' FROM jsonb_array_elements(prev->'_answerFields') old WHERE old->'id'=field->'id')
      ) changes ON true) END,
   'detailsChanged',h.previous_state IS NOT NULL AND h.details IS DISTINCT FROM h.previous_details)
  FROM (SELECT snapshots.*,lag(state) OVER w previous_state,lag(price) OVER w previous_price,
   lag(items) OVER w previous_items,lag(details) OVER w previous_details FROM (
    SELECT h.id,h.created_at,h."order",h.state,h.price,coalesce(h.currency_code,o.currency_code) currency_code,o.order_symbol,
     (SELECT coalesce(jsonb_agg(jsonb_build_object('id',p->'id','orderItemId',p->'order_product_ticket_id','ticketId',t->'id',
      '_answerFields',CASE WHEN p ? 'buyer_fields' AND t->>'id' ~ '^[0-9]{1,18}$'
       AND NOT public.ticket_transfer_completed_internal((t->>'id')::bigint)
       THEN (SELECT jsonb_agg(jsonb_build_object('id',field->'id','label',field->'label','value',(
          SELECT answer->'value' FROM jsonb_array_elements(p->'buyer_answers') answer WHERE answer->'id'=field->'id')) ORDER BY pos)
          FROM jsonb_array_elements(p->'buyer_fields') WITH ORDINALITY fields(field,pos))
       ELSE '[]'::jsonb END,'ticketSymbol',CASE WHEN NOT public.ticket_transfer_completed_internal(
      CASE WHEN t->>'id' ~ '^[0-9]{1,18}$' THEN (t->>'id')::bigint END) THEN t->>'ticket_symbol' END,'title',p->>'title','price',p->'price') ORDER BY t->>'id',p->>'id',p->>'order_product_ticket_id'),'[]')
      FROM jsonb_array_elements(coalesce(h.data->'tickets','[]')) t
      CROSS JOIN LATERAL jsonb_array_elements(coalesce(t->'products','[]')) p) items,
     jsonb_build_object('fields',coalesce(h.data->'fields',h.data#>'{input_data,fields}'),'tickets',
      (SELECT jsonb_agg(jsonb_build_object('id',t->'id','fields',t->'fields') ORDER BY t->>'id') FROM jsonb_array_elements(coalesce(h.data->'tickets','[]')) t)) details
    FROM eshop.orders_history h JOIN eshop.orders o ON o.id=h."order" WHERE h."order"=ANY(ids)
      AND h.state IN ('ordered','paid','sent','storno') AND (h.price IS NOT NULL OR h.data ? 'tickets')
   ) snapshots WINDOW w AS (PARTITION BY "order" ORDER BY created_at,id)) h
  WHERE h.state IS DISTINCT FROM h.previous_state OR h.price IS DISTINCT FROM h.previous_price
   OR h.items IS DISTINCT FROM h.previous_items OR h.details IS DISTINCT FROM h.previous_details
 ) events),
 'organizationIdentity',CASE WHEN occ.organization=(SELECT organization FROM public.units WHERE id=occ.unit) THEN public.get_verified_unit_identity_internal(occ.unit) END,
 'allowedActions',public.customer_order_actions_internal(root.id),'changeRequests',public.customer_order_change_requests_internal(root.id),
 'ticketTransfers',public.ticket_transfer_overview_internal(root.id),
 'serverTime',statement_timestamp(),'accessExpiresAt',cap.expires_at,'actions',jsonb_build_array('refresh'),
 'people',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'label',public.customer_ticket_label_internal(t.id,f.id),'symbol',CASE WHEN NOT public.ticket_transfer_completed_internal(t.id) THEN t.ticket_symbol END,
  'answers',public.customer_order_answers_internal(f.id,t.data,true),'effectiveLifecycle',CASE WHEN (SELECT state FROM eshop.orders WHERE id=x."order")='preparing_payment' THEN 'preparing' ELSE public.get_effective_waitlist_ticket_lifecycle_internal(t.id) END,'currentOrderId',x."order") ORDER BY t.id),'[]')
  FROM (SELECT DISTINCT "order",ticket FROM eshop.order_product_ticket WHERE "order"=ANY(ids)) x JOIN eshop.tickets t ON t.id=x.ticket),
 'offers',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',w.id,'expiresAt',w.expires_at,
  'pendingPlaces',(SELECT count(*) FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND outcome='pending' AND w.expires_at>statement_timestamp()),
  'effectiveStatus',CASE WHEN w.expires_at<=statement_timestamp() THEN 'expired'
   WHEN EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND outcome='pending') THEN 'pending'
   WHEN EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND outcome IN ('declined','cancelled')) THEN 'cancelled' ELSE 'accepted' END)
  ORDER BY w.created_at,w.id),'[]') FROM eshop.waitlist_offers w WHERE w.order_id=root.id AND w.form_id=f.id),
 'orders',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',o.id,'symbol',o.order_symbol,'state',o.state,'total',o.price,'currency',o.currency_code,
  'discount',o.data->'discount',
  'metaAnalytics',public.form_meta_purchase_datalayer_internal(o.id),
  'analytics',CASE WHEN public.form_order_purchase_timing_internal(o.id)='paid'
   THEN public.form_purchase_datalayer_internal(o.id) ELSE public.form_card_purchase_datalayer_internal(o.id) END,
  'payment',public.customer_order_payment_internal(o.id),
  'answers',public.customer_order_answers_internal(f.id,o.data,false),
  'ticketIds',(SELECT coalesce(jsonb_agg(t.id ORDER BY t.id),'[]') FROM public.get_order_tickets_internal(o.id) t),
  'items',CASE WHEN o.state='preparing_payment' THEN '[]'::jsonb ELSE (SELECT coalesce(jsonb_agg(jsonb_build_object(
   'ticketId',t->'id','id',p->'id','orderItemId',p->'order_product_ticket_id',
   'buyerAnswers',CASE WHEN NOT public.ticket_transfer_completed_internal((t->>'id')::bigint) THEN p->'buyer_answers' END,'title',p->>'title','spotTitle',p->>'spot_title','spotGroupTitle',p->>'spot_group_title','spotGroupKind',p->>'spot_group_kind','placement',p->'placement','isStanding',coalesce((p->>'is_standing')::boolean,false),'standingAreaTitle',p->>'standing_area_title','price',p->'price','basePrice',p->'base_price','discountAmount',p->'discount_amount','currency',p->>'currency_code') ORDER BY (t->>'id')::bigint,
    (SELECT min(coalesce(ff."order",0)) FROM public.form_fields ff WHERE ff.form=f.id AND ff.product_type=product.product_type) NULLS LAST,
    coalesce(product."order",0),product.id),'[]')
   FROM jsonb_array_elements(public.order_tickets_with_seating_internal(o.id,o.data->'tickets')) t CROSS JOIN LATERAL jsonb_array_elements(coalesce(t->'products','[]')) p
   JOIN eshop.products product ON product.id=(p->>'id')::bigint
   WHERE EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x."order"=o.id AND x.ticket=(t->>'id')::bigint AND x.product=(p->>'id')::bigint)) END,
  'tickets',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'label',public.customer_ticket_label_internal(t.id,f.id),'rawState',t.state,
   'displayStatus',CASE t.state WHEN 'ordered' THEN 'awaiting_payment' WHEN 'paid' THEN 'unused' WHEN 'sent' THEN 'unused' WHEN 'used' THEN 'used' WHEN 'storno' THEN 'cancelled' ELSE 'unknown' END,
   'usageStatus',CASE t.state WHEN 'ordered' THEN 'unused' WHEN 'paid' THEN 'unused' WHEN 'sent' THEN 'unused' WHEN 'used' THEN 'used' WHEN 'storno' THEN 'cancelled' ELSE 'unknown' END) ORDER BY t.id),'[]')
   FROM public.get_order_tickets_internal(o.id) t WHERE NOT public.ticket_transfer_completed_internal(t.id))) ORDER BY o.id),'[]')
  FROM eshop.orders o WHERE o.id=ANY(ids) AND o.state IS DISTINCT FROM 'waitlisted')) INTO result;
 result:=result||jsonb_build_object('measurementFormLink',f.link);
 IF EXISTS(SELECT FROM analytics.meta_purchase_deliveries d
   WHERE d.order_id=ANY(ids) AND d.revoked_at IS NULL AND d.status IN ('pending','sent')) THEN
  result:=result||'{"metaPurchaseConsent":true}'::jsonb;
 END IF;
 RETURN result;
EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('code',403,'errorCode','INVALID_CAPABILITY');
END $$;

-- SOURCE: eshop_waitlist/tickets.sql
CREATE OR REPLACE FUNCTION public.normalize_form_ticket_answers_internal(p_form bigint,p_tickets jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE tickets jsonb:='[]'; ticket jsonb; answer jsonb; fields jsonb; field_id bigint; numeric_keys text[];
 definition public.form_fields; value jsonb; seen bigint[]; product_choices text[]; product_choice text;
 selected_ids bigint[]; selected bigint; extra_units integer:=0;
BEGIN
 IF jsonb_typeof(p_tickets) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Invalid ticket answers'; END IF;
 FOR ticket IN SELECT * FROM jsonb_array_elements(p_tickets) LOOP
  fields:='[]'; seen:='{}'; product_choices:='{}'; selected_ids:='{}';
  IF ticket ? 'quantity' THEN RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_QUANTITY_INVALID')::text; END IF;
  IF ticket ? 'spot_customization' AND ticket->>'spot' IS NULL THEN
   RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_CUSTOMIZATION_INVALID')::text;
  END IF;
  IF ticket ? 'fields' AND jsonb_typeof(ticket->'fields') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Invalid ticket fields'; END IF;
  FOR answer IN SELECT * FROM jsonb_array_elements(coalesce(ticket->'fields','[]')) LOOP
   IF jsonb_typeof(answer) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Invalid ticket field'; END IF;
   SELECT coalesce(array_agg(key),'{}') INTO numeric_keys FROM jsonb_object_keys(answer) key WHERE key ~ '^[0-9]+$';
   IF cardinality(numeric_keys)>1 THEN RAISE EXCEPTION 'FORM_FIELD_AMBIGUOUS'; END IF;
   field_id:=NULL;
   IF answer ? '_subFieldId' THEN
    IF coalesce(answer->>'_subFieldId','') !~ '^[1-9][0-9]{0,17}$' THEN RAISE EXCEPTION 'FORM_FIELD_SCOPE_MISMATCH'; END IF;
    field_id:=(answer->>'_subFieldId')::bigint;
    IF cardinality(numeric_keys)=1 AND numeric_keys[1]<>field_id::text THEN RAISE EXCEPTION 'FORM_FIELD_SCOPE_MISMATCH'; END IF;
   ELSIF cardinality(numeric_keys)=1 THEN
    IF numeric_keys[1] !~ '^[1-9][0-9]{0,17}$' THEN RAISE EXCEPTION 'FORM_FIELD_SCOPE_MISMATCH'; END IF;
    field_id:=numeric_keys[1]::bigint;
   END IF;
   IF field_id IS NOT NULL THEN
    SELECT * INTO definition FROM public.form_fields WHERE id=field_id AND form=p_form AND is_ticket_field AND NOT is_hidden;
    IF NOT FOUND THEN RAISE EXCEPTION 'FORM_FIELD_SCOPE_MISMATCH'; END IF;
    IF NOT answer ? field_id::text AND NOT answer ? definition.type THEN RAISE EXCEPTION 'FORM_FIELD_TYPE_MISMATCH'; END IF;
    IF answer ? field_id::text AND answer ? definition.type AND answer->(field_id::text) IS DISTINCT FROM answer->definition.type THEN
     RAISE EXCEPTION 'FORM_FIELD_VALUE_CONFLICT'; END IF;
    -- A typed name cannot stand in for another field type with the same ID.
    IF EXISTS(SELECT 1 FROM jsonb_object_keys(answer) key WHERE key<>field_id::text AND key<>definition.type
     AND key NOT IN ('_subFieldId','currency_code','price') AND NOT (definition.type='product_type' AND key IN ('customization','quantity'))) THEN
      RAISE EXCEPTION 'FORM_FIELD_TYPE_MISMATCH'; END IF;
    value:=coalesce(answer->(field_id::text),answer->definition.type);
    IF field_id=ANY(seen) AND NOT (definition.type='product_type' AND coalesce(definition.data->>'selection_type','')='select_many') THEN
     RAISE EXCEPTION 'FORM_FIELD_AMBIGUOUS'; END IF;
    seen:=seen||field_id;
    IF definition.type='product_type' THEN
     product_choice:=field_id::text||':'||((value#>>'{}')::bigint)::text;
     IF product_choice=ANY(product_choices) THEN RAISE EXCEPTION 'FORM_FIELD_AMBIGUOUS'; END IF;
     product_choices:=product_choices||product_choice;
     IF NOT EXISTS(SELECT 1 FROM eshop.products product WHERE product.id=(value#>>'{}')::bigint
       AND product.product_type=definition.product_type) THEN RAISE EXCEPTION 'PRODUCT_SCOPE_MISMATCH'; END IF;
    END IF;
    -- Existing product and personal-choice transports carry UI price hints.
    -- They never determine payment; the finalizer prices actual products only.
    answer:=answer-'price';
    answer:=answer||jsonb_build_object(field_id::text,value,definition.type,value,'_subFieldId',field_id);
   END IF;
   IF answer ? 'customization' AND answer->>'product_type' IS NULL THEN
    RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_CUSTOMIZATION_INVALID')::text;
   END IF;
   IF answer ? 'quantity' AND answer->>'product_type' IS NULL THEN
    RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_QUANTITY_INVALID')::text;
   END IF;
   IF answer ? 'product_type' THEN
    selected:=(answer->>'product_type')::bigint;
    IF selected=ANY(selected_ids) THEN
     IF EXISTS(SELECT 1 FROM eshop.products p JOIN eshop.product_types pt ON pt.id=p.product_type
       WHERE p.id=selected AND pt.type='spot') THEN
      RAISE EXCEPTION '%',jsonb_build_object('code',409,'errorCode','ADMISSION_MULTIPLE_PRODUCTS')::text;
     END IF;
     RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','PRODUCT_QUANTITY_INVALID','productId',selected)::text;
    END IF;
    selected_ids:=array_append(selected_ids,selected);
    IF answer ? 'quantity' THEN
     extra_units:=extra_units+public.checked_product_quantity_internal(selected,answer->'quantity')-1;
     IF extra_units>20 THEN RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','ORDER_PRODUCT_QUANTITY_LIMIT')::text; END IF;
    END IF;
   END IF;
   fields:=fields||jsonb_build_array(answer);
  END LOOP;
  tickets:=tickets||jsonb_build_array(jsonb_set(ticket,'{fields}',fields,true));
 END LOOP;
 RETURN tickets;
END $$;

-- SOURCE: others/duplicate_occasion.sql
CREATE OR REPLACE FUNCTION public.duplicate_occasion_internal_v1(oc bigint, p_target_unit bigint, p_locale text)
RETURNS bigint
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  new_occ         bigint;
  rec             record;
  new_info_id     bigint;
  v_new_id        bigint;
  new_place_id    bigint;
  new_event_id    bigint;
  new_bp_id       bigint;
  new_pt_id       bigint;
  new_product_id  bigint;
  new_form_id     bigint;
  form_page_maps jsonb:='{}';
  v_source_unit bigint;
  v_target_unit bigint;
  v_organization bigint;
  v_demo boolean;
  v_layout_ids jsonb; v_copied_layout jsonb; v_resource_copy jsonb;
BEGIN
  SELECT unit, organization INTO v_source_unit, v_organization
  FROM public.occasions WHERE id = oc;
  v_target_unit := COALESCE(p_target_unit, v_source_unit);
  v_demo := public.is_demo_occasion(oc);
  IF auth.uid() IS NULL OR v_source_unit IS NULL OR v_target_unit IS NULL
     OR NOT public.can_copy_occasion_source(oc)
     OR public.is_demo_unit(v_target_unit)
     OR NOT public.can_copy_occasion_target(v_target_unit)
     OR NOT EXISTS (SELECT 1 FROM public.units
       WHERE id = v_target_unit AND organization = v_organization) THEN
    RAISE insufficient_privilege USING MESSAGE = 'source and target unit manager required within one organization';
  END IF;

  PERFORM public.notification_center_initialized_internal(v_organization);
  ------------------------------------------------------------------
  -- 1. Duplicate the main occasion record.
  --    Modify the link to ensure uniqueness by appending a unique suffix.
  ------------------------------------------------------------------
  INSERT INTO public.occasions
    (created_at, updated_at, data, is_hidden, is_open, is_promoted, start_time, end_time, link, title, organization, services, unit, features, occasion_hidden, description)
  SELECT now(), now(), data, CASE WHEN v_demo THEN true ELSE is_hidden END,
         CASE WHEN v_demo THEN false ELSE is_open END, CASE WHEN v_demo THEN false ELSE is_promoted END, start_time, end_time,
         '' AS link,
         public.copy_occasion_title_internal(title,p_locale), v_organization, services, v_target_unit,
         (SELECT jsonb_agg(CASE WHEN f.item->>'code' = 'services'
                           THEN f.item - 'room_rules_enabled' ELSE f.item END ORDER BY f.position)
          FROM jsonb_array_elements(features) WITH ORDINALITY AS f(item, position)),
         NULL, description
  FROM public.occasions
  WHERE id = oc
  RETURNING id INTO new_occ;

  UPDATE public.occasions SET link=public.reserve_public_link_internal('occasion',new_occ,NULL,true) WHERE id=new_occ;

  ------------------------------------------------------------------
  -- 2. Create temporary mapping tables (old id → new id)
  ------------------------------------------------------------------
  CREATE TEMP TABLE tmp_places (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_events (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_exclusive_groups (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_blueprints (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_blueprint_layout_ids (blueprint bigint,old_id uuid,new_id uuid,PRIMARY KEY(blueprint,old_id)) ON COMMIT DROP;
  PERFORM 1 FROM public.occasions WHERE id=oc FOR UPDATE;
  CREATE TEMP TABLE tmp_product_types (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_products (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_spots (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_inventory_pools (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_inventory_contexts (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_resources (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_resource_slots (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_scanner_fields (old_id bigint,new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_forms (old_id bigint, new_id bigint) ON COMMIT DROP;
  CREATE TEMP TABLE tmp_information_hidden (old_id bigint, new_id bigint) ON COMMIT DROP;

  ------------------------------------------------------------------
  -- 3. Duplicate tables that reference the occasion directly
  ------------------------------------------------------------------

  -- 3a. Email Templates
  INSERT INTO public.email_templates (html, occasion, unit, subject, organization, code, title)
  SELECT DISTINCT ON (code) html, new_occ, v_target_unit, subject, v_organization, code, title
  FROM public.email_templates
  WHERE occasion = oc
  ORDER BY code, (unit IS NOT DISTINCT FROM v_source_unit) DESC,
    (organization IS NOT DISTINCT FROM v_organization) DESC, id DESC;

  -- 3b. Duplicate information_hidden rows using a loop and record mapping.
  FOR rec IN
    SELECT id, data
    FROM public.information_hidden
    WHERE occasion = oc AND NOT v_demo
  LOOP
    INSERT INTO public.information_hidden (created_at, data, occasion)
    VALUES (now(), rec.data, new_occ)
    RETURNING id INTO new_info_id;

    INSERT INTO tmp_information_hidden (old_id, new_id)
    VALUES (rec.id, new_info_id);
  END LOOP;

  -- 3c. Information – update its foreign key to information_hidden using the mapping.
  INSERT INTO public.information
    (created_at, title, description, is_hidden, "order", updated_at, type, occasion, data, information_hidden, unit)
  SELECT now(), title, description, is_hidden, "order", now(), type, new_occ, data,
         CASE WHEN information_hidden IS NOT NULL
              THEN (SELECT tih.new_id FROM tmp_information_hidden AS tih WHERE tih.old_id = information_hidden)
              ELSE NULL END,
         v_target_unit
  FROM public.information
  WHERE occasion = oc;

  -- 3d. Role Info
  INSERT INTO public.role_info (title, occasion)
  SELECT title, new_occ
  FROM public.role_info
  WHERE occasion = oc;

  ------------------------------------------------------------------
  -- 4. Duplicate tables with additional foreign keys (using loops)
  ------------------------------------------------------------------

  -- 4a. Places
  FOR rec IN
    SELECT id, title, description, type, created_at, coordinates, is_hidden, "order", icon, unit
    FROM public.places
    WHERE occasion = oc
  LOOP
    INSERT INTO public.places
      (title, description, type, created_at, coordinates, is_hidden, updated_at, occasion, "order", icon, unit)
    VALUES (rec.title, rec.description, rec.type, rec.created_at, rec.coordinates, rec.is_hidden, now(), new_occ, rec."order", rec.icon, v_target_unit)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_places (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 4b. Exclusive Groups
  FOR rec IN
    SELECT id, title
    FROM public.exclusive_groups
    WHERE occasion = oc
  LOOP
    INSERT INTO public.exclusive_groups (title, occasion)
    VALUES (rec.title, new_occ)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_exclusive_groups (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 4c. Events – adjust the "place" foreign key using tmp_places.
  FOR rec IN
    SELECT id, title, start_time, end_time, max_participants, description, place, split_for_men_women, is_group_event, is_hidden, type
    FROM public.events
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_place_id
      FROM tmp_places AS t
      WHERE t.old_id = rec.place;

    INSERT INTO public.events
      (created_at, title, start_time, end_time, max_participants, description, place, split_for_men_women, is_group_event, updated_at, is_hidden, occasion, type)
    VALUES (now(), rec.title, rec.start_time, rec.end_time, rec.max_participants, rec.description,
            COALESCE(new_place_id, rec.place), rec.split_for_men_women, rec.is_group_event, now(), rec.is_hidden, new_occ, rec.type)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_events (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 4d. Event Groups – update both parent and child using the event mapping.
  INSERT INTO public.event_groups (event_parent, event_child)
  SELECT
    (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = eg.event_parent),
    (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = eg.event_child)
  FROM public.event_groups eg
  WHERE eg.event_parent IN (SELECT old_id FROM tmp_events)
    AND eg.event_child IN (SELECT old_id FROM tmp_events);

  -- 4e. Event Roles – update event using mapping.
  INSERT INTO public.event_roles (event, role)
  SELECT (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = er.event), er.role
  FROM public.event_roles er
  WHERE er.event IN (SELECT old_id FROM tmp_events);

  -- 4f. Exclusive Events – update both event and group using mappings.
  INSERT INTO public.exclusive_events (event, "group")
  SELECT
    (SELECT te.new_id FROM tmp_events AS te WHERE te.old_id = ee.event),
    (SELECT teg.new_id FROM tmp_exclusive_groups AS teg WHERE teg.old_id = ee."group")
  FROM public.exclusive_events ee
  WHERE ee.event IN (SELECT old_id FROM tmp_events)
    AND ee."group" IN (SELECT old_id FROM tmp_exclusive_groups);

  ------------------------------------------------------------------
  -- 5. Duplicate ESHOP tables (using loops)
  ------------------------------------------------------------------

  -- 5a. Blueprints
  FOR rec IN
    SELECT id, data, title, organization, layout
    FROM eshop.blueprints
    WHERE occasion = oc
  LOOP
    PERFORM public.copy_blueprint_image_resources_internal(oc,new_occ,rec.layout);
    v_layout_ids:='{}';v_copied_layout:=rec.layout;
      -- Collect every declared record UUID, including nested preset documents.
      WITH RECURSIVE records(value) AS (
        SELECT rec.layout UNION ALL SELECT child.value FROM records CROSS JOIN LATERAL (
          SELECT item.value FROM jsonb_each(CASE WHEN jsonb_typeof(records.value)='object' THEN records.value ELSE '{}'::jsonb END) item
          UNION ALL SELECT item.value FROM jsonb_array_elements(CASE WHEN jsonb_typeof(records.value)='array' THEN records.value ELSE '[]'::jsonb END) item
        ) child
      )
      INSERT INTO tmp_blueprint_layout_ids(blueprint,old_id,new_id)
      SELECT rec.id,(value->>'id')::uuid,extensions.gen_random_uuid() FROM records WHERE jsonb_typeof(value)='object' AND value ? 'id'
      ON CONFLICT(blueprint,old_id) DO NOTHING;
      SELECT coalesce(jsonb_object_agg(old_id::text,new_id),'{}') INTO v_layout_ids FROM tmp_blueprint_layout_ids WHERE blueprint=rec.id;
      v_copied_layout:=public.remap_blueprint_layout_ids_internal(rec.layout,v_layout_ids);
      PERFORM public.validate_blueprint_layout_internal(v_copied_layout);
       PERFORM public.copy_blueprint_text_resources_internal(oc,NULL,new_occ,v_copied_layout);
       PERFORM public.check_blueprint_text_resources_internal(v_copied_layout,new_occ);
      PERFORM public.check_blueprint_image_resource_internal(v_copied_layout,new_occ);
    INSERT INTO eshop.blueprints
      (created_at, data, title, organization, occasion, updated_at,layout,layout_revision,layout_text_resource_ids)
    VALUES (now(), rec.data, rec.title, v_organization, new_occ, now(),v_copied_layout,0,public.blueprint_text_resource_ids_internal(v_copied_layout,new_occ))
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_blueprints (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 5b. Product Types
  FOR rec IN
    SELECT id, title, description, type, data
    FROM eshop.product_types
    WHERE occasion = oc
  LOOP
    INSERT INTO eshop.product_types
      (created_at, updated_at, title, description, type, data, occasion)
    VALUES (now(), now(), rec.title, rec.description, rec.type, rec.data, new_occ)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_product_types (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 5c. Products – adjust product_type via mapping.
  FOR rec IN
    SELECT id, title, description, price, data, product_type, is_hidden, currency_code, "order", maximum,buyer_fields,max_per_participant
    FROM eshop.products
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_pt_id
      FROM tmp_product_types AS t
      WHERE t.old_id = rec.product_type;

    INSERT INTO eshop.products
      (created_at, updated_at, title, description, price, data, product_type, occasion, is_hidden, currency_code, "order", maximum,buyer_fields,max_per_participant)
    VALUES (now(), now(), rec.title, rec.description, rec.price, rec.data,
            COALESCE(new_pt_id, rec.product_type), new_occ, rec.is_hidden, rec.currency_code, rec."order", rec.maximum,rec.buyer_fields,rec.max_per_participant)
    RETURNING id INTO v_new_id;

    INSERT INTO tmp_products (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- Inventory configuration is copied, never its allocations or reservations.
  FOR rec IN SELECT * FROM public.inventory_pools WHERE occasion=oc LOOP
    INSERT INTO public.inventory_pools(title,description,type,data,sellable_capacity,occasion)
    VALUES(rec.title,rec.description,rec.type,rec.data,rec.sellable_capacity,new_occ)
    RETURNING id INTO v_new_id;
    INSERT INTO tmp_inventory_pools VALUES(rec.id,v_new_id);
  END LOOP;
  FOR rec IN SELECT c.* FROM public.inventory_contexts c
    JOIN tmp_inventory_pools m ON m.old_id=c.inventory_pool LOOP
    INSERT INTO public.inventory_contexts(inventory_pool,block_date,title,"order",data)
    VALUES((SELECT new_id FROM tmp_inventory_pools WHERE old_id=rec.inventory_pool),
      rec.block_date,rec.title,rec."order",rec.data) RETURNING id INTO v_new_id;
    INSERT INTO tmp_inventory_contexts VALUES(rec.id,v_new_id);
  END LOOP;
  FOR rec IN SELECT r.* FROM public.resources r
    JOIN tmp_inventory_pools m ON m.old_id=r.inventory_pool LOOP
    v_resource_copy:=public.copy_inventory_resource_configuration_internal(rec.id,
      (SELECT new_id FROM tmp_inventory_pools WHERE old_id=rec.inventory_pool),
      (SELECT new_id FROM tmp_places WHERE old_id=rec.place));
    INSERT INTO tmp_resources VALUES(rec.id,(v_resource_copy->>'resourceId')::bigint);
    INSERT INTO tmp_resource_slots(old_id,new_id)
      SELECT key::bigint,value::text::bigint FROM jsonb_each(v_resource_copy->'slotMap');
  END LOOP;
  INSERT INTO eshop.product_inventory_contexts(product,inventory_context,quantity)
    SELECT p.new_id,c.new_id,x.quantity FROM eshop.product_inventory_contexts x
    JOIN tmp_products p ON p.old_id=x.product
    JOIN tmp_inventory_contexts c ON c.old_id=x.inventory_context;

  -- 5d. Spots – adjust foreign keys for product and blueprint.
  FOR rec IN
    SELECT id, product, secret, secret_expiration_time, title, order_product_ticket, blueprint, inventory_context, resource, resource_slot
    FROM eshop.spots
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_product_id
      FROM tmp_products AS t
      WHERE t.old_id = rec.product;

    SELECT t.new_id INTO new_bp_id
      FROM tmp_blueprints AS t
      WHERE t.old_id = rec.blueprint;

    v_new_id:=public.copy_empty_inventory_spot_internal(rec.id,new_occ,COALESCE(new_product_id, rec.product),COALESCE(new_bp_id, rec.blueprint),
      (SELECT new_id FROM tmp_inventory_contexts WHERE old_id=rec.inventory_context),
      (SELECT new_id FROM tmp_resources WHERE old_id=rec.resource),
      (SELECT new_id FROM tmp_resource_slots WHERE old_id=rec.resource_slot));

    INSERT INTO tmp_spots (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  ------------------------------------------------------------------
  -- Copied geometry and commercial state share the same new UUID mapping.
  -- Holds/orders are deliberately absent and numeric spots/products remap too.
  INSERT INTO eshop.blueprint_seat_bindings(blueprint,node_id,spot,selection_unit,group_node,blocked,product_assignment_mode)
  SELECT bp.new_id,node_map.new_id,sp.new_id,unit_map.new_id,group_map.new_id,sb.blocked,sb.product_assignment_mode
  FROM eshop.blueprint_seat_bindings sb JOIN tmp_blueprints bp ON bp.old_id=sb.blueprint JOIN tmp_spots sp ON sp.old_id=sb.spot
  JOIN tmp_blueprint_layout_ids node_map ON node_map.blueprint=sb.blueprint AND node_map.old_id=sb.node_id
  LEFT JOIN tmp_blueprint_layout_ids unit_map ON unit_map.blueprint=sb.blueprint AND unit_map.old_id=sb.selection_unit
  LEFT JOIN tmp_blueprint_layout_ids group_map ON group_map.blueprint=sb.blueprint AND group_map.old_id=sb.group_node;
  INSERT INTO eshop.blueprint_group_products(blueprint,group_node,product)
  SELECT bp.new_id,node_map.new_id,p.new_id FROM eshop.blueprint_group_products gp
  JOIN tmp_blueprints bp ON bp.old_id=gp.blueprint JOIN tmp_products p ON p.old_id=gp.product
  JOIN tmp_blueprint_layout_ids node_map ON node_map.blueprint=gp.blueprint AND node_map.old_id=gp.group_node;
  INSERT INTO eshop.blueprint_area_bindings(blueprint,node_id,inventory_context,product)
  SELECT bp.new_id,node_map.new_id,c.new_id,p.new_id FROM eshop.blueprint_area_bindings ab JOIN tmp_blueprints bp ON bp.old_id=ab.blueprint
  JOIN tmp_inventory_contexts c ON c.old_id=ab.inventory_context JOIN tmp_products p ON p.old_id=ab.product
  JOIN tmp_blueprint_layout_ids node_map ON node_map.blueprint=ab.blueprint AND node_map.old_id=ab.node_id;

  -- 7. Duplicate Forms and Form Fields
  ------------------------------------------------------------------

  -- 7a. Forms – adjust the blueprint foreign key via mapping and update the link to be unique.
  FOR rec IN
    SELECT id, data, key, type, bank_account, deadline_duration_seconds, is_open, link, blueprint, header, header_off, title, participant_capacity, waitlist_enabled, show_remaining_capacity, waitlist_offer_duration_seconds
    FROM public.forms
    WHERE occasion = oc
  LOOP
    SELECT t.new_id INTO new_bp_id
      FROM tmp_blueprints AS t
      WHERE t.old_id = rec.blueprint;

    INSERT INTO public.forms
      (created_at, data, key, occasion, type, bank_account, deadline_duration_seconds, is_open, link, blueprint, header, header_off, updated_at, title, participant_capacity, waitlist_enabled, show_remaining_capacity, waitlist_offer_duration_seconds)
    VALUES (now(), public.normalize_form_metadata_internal(rec.data)-'sale_opening_notifications'-'analytics', uuid_generate_v4(), new_occ, rec.type,
            CASE WHEN v_demo THEN NULL WHEN v_source_unit = v_target_unit OR EXISTS (
              SELECT 1 FROM eshop.unit_bank_accounts uba
              WHERE uba.unit = v_target_unit AND uba.bank_account = rec.bank_account)
              THEN rec.bank_account ELSE NULL END,
            rec.deadline_duration_seconds,
            CASE WHEN v_demo THEN false WHEN v_source_unit <> v_target_unit AND rec.bank_account IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM eshop.unit_bank_accounts uba
                WHERE uba.unit = v_target_unit AND uba.bank_account = rec.bank_account)
              THEN false ELSE rec.is_open END,
            NULL,
            new_bp_id, rec.header, rec.header_off, now(), rec.title, rec.participant_capacity, rec.waitlist_enabled, rec.show_remaining_capacity, rec.waitlist_offer_duration_seconds)
    RETURNING id INTO v_new_id;

    UPDATE public.forms SET link=public.reserve_public_link_internal('form',v_new_id,NULL,true) WHERE id=v_new_id;

    form_page_maps:=form_page_maps||jsonb_build_object(rec.id,public.copy_form_pages_internal(rec.id,v_new_id));
    INSERT INTO tmp_forms (old_id, new_id)
    VALUES (rec.id, v_new_id);
  END LOOP;

  -- 7b. Form Fields – update the "form" foreign key and product_type via mapping tables.
  FOR rec IN SELECT ff.* FROM public.form_fields ff WHERE ff.form IN (SELECT old_id FROM tmp_forms)
    AND NOT (ff.type='product_type' AND ff.is_ticket_field AND ff.is_hidden AND EXISTS(SELECT 1 FROM eshop.product_types pt WHERE pt.id=ff.product_type AND pt.type='spot')
      AND NOT EXISTS(SELECT 1 FROM eshop.products p WHERE p.product_type=ff.product_type)) LOOP
    INSERT INTO public.form_fields(created_at,title,description,data,type,is_required,form,is_hidden,"order",product_type,is_ticket_field,page_id)
    VALUES(now(),rec.title,rec.description,rec.data,rec.type,rec.is_required,
      (SELECT new_id FROM tmp_forms WHERE old_id=rec.form),
      CASE WHEN rec.type='product_type' AND rec.is_ticket_field AND EXISTS(SELECT 1 FROM eshop.product_types pt WHERE pt.id=rec.product_type AND pt.type='spot')
        THEN false ELSE rec.is_hidden END,rec."order",
      (SELECT new_id FROM tmp_product_types WHERE old_id=rec.product_type),rec.is_ticket_field,
      (form_page_maps->rec.form::text->>rec.page_id::text)::uuid) RETURNING id INTO v_new_id;
    INSERT INTO tmp_scanner_fields VALUES(rec.id,v_new_id);
  END LOOP;
  INSERT INTO public.scanner_settings(occasion_id,config)
  SELECT new_occ,jsonb_set(jsonb_set(config,'{products}',jsonb_build_object('mode',config#>>'{products,mode}',
    'ids',coalesce((SELECT jsonb_agg(m.new_id ORDER BY n) FROM jsonb_array_elements(config#>'{products,ids}') WITH ORDINALITY x(p,n) JOIN tmp_products m ON m.old_id=p::text::bigint),'[]'::jsonb),
    'order',coalesce((SELECT jsonb_agg(m.new_id ORDER BY n) FROM jsonb_array_elements(config#>'{products,order}') WITH ORDINALITY x(p,n) JOIN tmp_products m ON m.old_id=p::text::bigint),'[]'::jsonb))),
    '{fields}',coalesce((SELECT jsonb_agg(CASE WHEN f->>'source'='builtin' THEN f ELSE
      f||jsonb_build_object('form_id',fm.new_id,'field_id',ff.new_id,'key',(CASE WHEN f->>'source'='ticket_field' THEN 'ticket' ELSE 'order' END)||':'||fm.new_id||':'||ff.new_id) END ORDER BY n)
      FROM jsonb_array_elements(config->'fields') WITH ORDINALITY x(f,n)
      LEFT JOIN tmp_forms fm ON fm.old_id=(f->>'form_id')::bigint LEFT JOIN tmp_scanner_fields ff ON ff.old_id=(f->>'field_id')::bigint
      WHERE f->>'source'='builtin' OR (fm.new_id IS NOT NULL AND ff.new_id IS NOT NULL)),'[]'::jsonb))
  FROM public.scanner_settings WHERE occasion_id=oc;


  ------------------------------------------------------------------
  -- 8. Return the new occasion id
  ------------------------------------------------------------------
  -- References are remapped only after the complete type map exists.
  UPDATE public.occasions o SET features=(SELECT jsonb_agg(CASE WHEN f->>'code'='ticket' AND f ? 'layout'
    THEN jsonb_set(f,'{layout,templates}',(SELECT jsonb_object_agg(t.key,jsonb_set(t.value,'{elements}',
      (SELECT jsonb_agg(CASE WHEN e->>'binding'='productType' THEN jsonb_set(e,'{productTypeId}',
        to_jsonb((SELECT m.new_id FROM tmp_product_types m WHERE m.old_id=(e->>'productTypeId')::bigint))) ELSE e END ORDER BY n)
       FROM jsonb_array_elements(t.value->'elements') WITH ORDINALITY x(e,n)))) FROM jsonb_each(f->'layout'->'templates') t)) ELSE f END ORDER BY n)
    FROM jsonb_array_elements(o.features) WITH ORDINALITY x(f,n)) WHERE o.id=new_occ;
  PERFORM public.validate_ticket_layout_references(new_occ,f->'layout') FROM public.occasions o CROSS JOIN LATERAL jsonb_array_elements(o.features) f WHERE o.id=new_occ AND f->>'code'='ticket' AND f ? 'layout';
  DROP TABLE tmp_places, tmp_events, tmp_exclusive_groups, tmp_blueprints,tmp_blueprint_layout_ids,
    tmp_product_types, tmp_products, tmp_spots, tmp_forms, tmp_information_hidden,
    tmp_inventory_pools,tmp_inventory_contexts,tmp_resources,tmp_resource_slots,tmp_scanner_fields;
  PERFORM public.assert_form_primary_products_internal(id) FROM public.forms WHERE occasion=new_occ;
  PERFORM public.notification_center_form_created_internal(id) FROM public.forms WHERE occasion=new_occ;
  RETURN new_occ;
END;
$$ LANGUAGE plpgsql;
REVOKE ALL ON FUNCTION public.duplicate_occasion_internal_v1(bigint,bigint)
  FROM PUBLIC, anon, authenticated, service_role;

-- Existing internal callers retain same-unit semantics.
CREATE OR REPLACE FUNCTION public.duplicate_occasion_internal_v1(oc bigint)
RETURNS bigint LANGUAGE sql VOLATILE SECURITY DEFINER
SET search_path = public, extensions AS $$
  SELECT public.duplicate_occasion_internal_v1(oc, NULL);
$$;

-- SOURCE: scanning/legacy_scan_ticket_v2.sql
-- Retained scan_ticket_v2 response contract; technical authentication delegates
-- to the same live proof resolver as session bootstrap and participant lookup.
CREATE OR REPLACE FUNCTION public.scan_ticket_v2(scanned_id text, scanned_code text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
DECLARE
    ticket_row RECORD;
    order_json JSONB;
    products_json JSONB;
    spot_json JSONB;
    inventory_json JSONB; -- New variable for the inventory bundle
    order_id BIGINT;
    occasion_id BIGINT;
    expected_scan_code TEXT;
BEGIN
    -- 1. Check if the ticket exists
    SELECT *
      INTO ticket_row
    FROM eshop.tickets
    WHERE ticket_symbol = scanned_id
    LIMIT 1;

    IF ticket_row IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Ticket not found');
    END IF;

    -- 2. Retrieve the associated order ID
    SELECT opt."order" INTO order_id
    FROM eshop.order_product_ticket opt
    WHERE opt.ticket = ticket_row.id
    LIMIT 1;

    IF order_id IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Order for ticket not found');
    END IF;

    -- 3. Retrieve the occasion ID from the order
    SELECT o.occasion INTO occasion_id
    FROM eshop.orders o
    WHERE o.id = order_id
    LIMIT 1;

    IF occasion_id IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Occasion for order not found');
    END IF;

    -- 4. Retrieve the expected scan_code
    SELECT oh.secret
      INTO expected_scan_code
    FROM public.occasions_hidden oh
    JOIN public.occasions o ON o.occasion_hidden = oh.id
    WHERE o.id = occasion_id
    LIMIT 1;

    IF expected_scan_code IS NULL THEN
        RETURN jsonb_build_object(
            'code', 400,
            'message', 'Scan code not defined for this occasion'
        );
    END IF;

    -- 5. Validate the scanned_code
    IF NOT EXISTS(SELECT 1 FROM public.get_scanner_occasion_for_scan_code_internal(scanned_code) proof
      WHERE proof.id=occasion_id) THEN
        RETURN jsonb_build_object(
            'code', 401,
            'message', 'Scan code is not correct'
        );
    END IF;

    -- 6. Proceed with fetching all required details

    -- Fetch the order details as JSON
    SELECT public.redact_product_buyer_data_internal(to_jsonb(o))
      INTO order_json
    FROM eshop.orders o
    WHERE o.id = order_id;

    -- Fetch the associated spot as JSON
    SELECT row_to_json(s)
      INTO spot_json
    FROM eshop.spots s
    WHERE s.order_product_ticket IN (
        SELECT opt.id
          FROM eshop.order_product_ticket opt
         WHERE opt.ticket = ticket_row.id
    )
    LIMIT 1;

    -- =================================================================
    -- NEW: Fetch the full inventory bundle associated with the ticket
    -- =================================================================
    WITH scanned_ticket_products AS (
        SELECT
            opt.id AS order_product_ticket_id,
            opt.product AS product_id
        FROM eshop.order_product_ticket opt
        WHERE opt.ticket = ticket_row.id
          AND opt.product IS NOT NULL
    ),
    scanned_ticket_inventory AS (
        SELECT
            s.id AS id,
            s.title AS title,
            s.state AS state,
            s.resource_slot AS resource_slot,
            s.resource AS resource,
            s.inventory_context AS inventory_context,
            ic.inventory_pool AS inventory_pool,
            stp.product_id
        FROM eshop.spots s
        JOIN scanned_ticket_products stp ON s.order_product_ticket = stp.order_product_ticket_id
        JOIN public.inventory_contexts ic ON s.inventory_context = ic.id
    ),
    products_data AS (
        SELECT
            jsonb_object_agg(p.id, jsonb_build_object(
                'id', p.id, 'title', p.title, 'description', p.description, 'price', p.price, 'data', p.data,
                'product_type', p.product_type, 'occasion', p.occasion, 'is_hidden', p.is_hidden,
                'currency_code', p.currency_code, 'title_short', p.title_short, 'order', p."order",
                'maximum', p.maximum, 'is_dynamically_available', is_product_dynamically_available(p.id)
            )) AS data
        FROM eshop.products p
        WHERE p.id IN (SELECT DISTINCT product_id FROM scanned_ticket_products)
    ),
    product_inventory_contexts_data AS (
        SELECT jsonb_object_agg(pic.id, to_jsonb(pic)) AS data
        FROM eshop.product_inventory_contexts pic
        WHERE (pic.inventory_context, pic.product) IN (
            SELECT DISTINCT inventory_context, product_id FROM scanned_ticket_inventory
        )
    ),
    contexts_data AS (
        SELECT
            jsonb_object_agg(ic.id, jsonb_build_object(
                'id', ic.id, 'order', ic."order", 'block_date', ic.block_date, 'title', ic.title,
                'data', ic.data, 'inventory_pool', ic.inventory_pool,
                'spots', (
                    SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY t.id), '[]'::jsonb)
                    FROM (
                        SELECT sti.id, sti.title, sti.state, sti.resource_slot, sti.resource, sti.product_id
                        FROM scanned_ticket_inventory sti
                        WHERE sti.inventory_context = ic.id
                    ) t
                )
            )) AS data
        FROM public.inventory_contexts ic
        WHERE ic.id IN (SELECT DISTINCT inventory_context FROM scanned_ticket_inventory)
    ),
    pools_data AS (
        SELECT jsonb_object_agg(p.id, jsonb_strip_nulls(jsonb_build_object(
            'id', p.id, 'data', p.data, 'title', p.title, 'description', p.description,
            'type', p.type, 'sellable_capacity', p.sellable_capacity, 'occasion', p.occasion
        ))) AS data
        FROM public.inventory_pools p
        WHERE p.id IN (SELECT DISTINCT inventory_pool FROM scanned_ticket_inventory)
    ),
    places_data AS (
        SELECT jsonb_object_agg(pl.id, to_jsonb(pl)) AS data
        FROM public.places pl
        JOIN (
            SELECT DISTINCT (ip.data->>'place_id')::bigint AS id
            FROM public.inventory_pools ip
            WHERE ip.id IN (SELECT DISTINCT inventory_pool FROM scanned_ticket_inventory)
              AND ip.data ? 'place_id' AND ip.data->>'place_id' IS NOT NULL
        ) AS place_ids ON pl.id = place_ids.id
    ),
    resources_data AS (
        SELECT jsonb_object_agg(r.id, to_jsonb(r)) AS data
        FROM public.resources r
        WHERE r.id IN (SELECT DISTINCT resource FROM scanned_ticket_inventory WHERE resource IS NOT NULL)
    )
    SELECT jsonb_build_object(
        'inventory_contexts', COALESCE((SELECT data FROM contexts_data), '{}'::jsonb),
        'inventory_pools', COALESCE((SELECT data FROM pools_data), '{}'::jsonb),
        'resources', COALESCE((SELECT data FROM resources_data), '{}'::jsonb),
        'products', COALESCE((SELECT data FROM products_data), '{}'::jsonb),
        'product_inventory_contexts', COALESCE((SELECT data FROM product_inventory_contexts_data), '{}'::jsonb),
        'places', COALESCE((SELECT data FROM places_data), '{}'::jsonb)
    )
    INTO inventory_json;

    -- This overwrites the simple products_json from before with the richer one from the bundle
    SELECT inventory_json->'products' INTO products_json;

    -- 7. Return the compiled JSONB response
    RETURN jsonb_build_object(
        'code', 200,
        'ticket', row_to_json(ticket_row),
        'order', order_json,
        'products', products_json,
        'spot', spot_json,
        'inventory', inventory_json -- Added the full inventory bundle
    );

EXCEPTION
    WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'code', 500,
            'message', 'An unexpected error occurred: ' || SQLERRM
        );
END;
$function$
;
REVOKE ALL ON FUNCTION public.scan_ticket_v2(text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.scan_ticket_v2(text,text) TO anon,authenticated,service_role;
