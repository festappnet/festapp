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
REVOKE ALL ON FUNCTION public.product_buyer_fields_valid_internal(jsonb) FROM PUBLIC,anon;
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
