-- Delegated order reads have a narrower projection than native administration.
CREATE OR REPLACE FUNCTION public.get_operator_mcp_orders_v1(
 p_occasion bigint,p_organization bigint,p_unit bigint DEFAULT NULL,
 p_limit integer DEFAULT 25,p_before bigint DEFAULT NULL,p_state text DEFAULT NULL,
 p_symbol text DEFAULT NULL,p_order bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE result jsonb;
BEGIN
 PERFORM public.check_operator_order_scope_internal_v1(p_occasion,p_organization,p_unit);
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 50
    OR (p_state IS NOT NULL AND length(p_state)>40)
    OR (p_symbol IS NOT NULL AND p_symbol !~ '^[A-Z0-9]{10}$')
    OR (p_order IS NOT NULL AND (p_before IS NOT NULL OR p_state IS NOT NULL OR p_symbol IS NOT NULL OR p_limit<>25)) THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid operational order page';
 END IF;
 IF p_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND occasion=p_occasion) THEN
  RAISE insufficient_privilege USING MESSAGE='order unavailable';
 END IF;
 WITH matches AS MATERIALIZED(
  SELECT id FROM eshop.orders WHERE occasion=p_occasion AND (p_order IS NULL OR id=p_order)
   AND (p_before IS NULL OR id<p_before) AND (p_state IS NULL OR state=p_state)
   AND (p_symbol IS NULL OR order_symbol=p_symbol)
  ORDER BY id DESC LIMIT p_limit+1
 ), page AS(
  SELECT id FROM matches ORDER BY id DESC LIMIT p_limit
 ), projections AS MATERIALIZED(
  SELECT id,public.operator_order_snapshot_internal_v1(id,p_order IS NOT NULL) AS snapshot FROM page
 )
 SELECT jsonb_build_object('occasionId',p_occasion,'orders',coalesce(jsonb_agg(
   jsonb_build_object('id',id,'occasionId',p_occasion,'symbol',snapshot->'symbol','state',snapshot->'state',
    'createdAt',snapshot->'createdAt','updatedAt',snapshot->'updatedAt','revision',snapshot->'revision',
    'ticketCount',snapshot->'ticketCount','price',snapshot->'price','currency',snapshot->'currency',
    'allowedActions',snapshot->'allowedActions',
    'payment',CASE WHEN snapshot->'payment'<>'null'::jsonb
      THEN (snapshot->'payment')-ARRAY['policy','net','pending'] ELSE 'null'::jsonb END)
   || CASE WHEN p_order IS NOT NULL THEN jsonb_build_object('tickets',snapshot->'tickets') ELSE '{}'::jsonb END
   ORDER BY id DESC),'[]'::jsonb),
   'nextCursor',CASE WHEN (SELECT count(*) FROM matches)>p_limit THEN min(id) END)
 INTO result FROM projections;
 RETURN result;
END $$;

CREATE OR REPLACE FUNCTION public.get_operator_mcp_order_data_v1(
 p_occasion bigint,p_organization bigint,p_unit bigint,p_order bigint,p_kind text,p_fields text[])
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE target eshop.orders; values_json jsonb;
BEGIN
 PERFORM public.check_operator_order_scope_internal_v1(p_occasion,p_organization,p_unit);
 IF p_kind IS NULL OR p_kind NOT IN ('contacts','responses') OR p_fields IS NULL
    OR cardinality(p_fields) NOT BETWEEN 1 AND 12 OR array_position(p_fields,NULL) IS NOT NULL THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid order data selection';
 END IF;
 SELECT * INTO target FROM eshop.orders WHERE id=p_order AND occasion=p_occasion;
 IF NOT FOUND THEN RAISE insufficient_privilege USING MESSAGE='order unavailable'; END IF;
 IF p_kind='contacts' THEN
  IF NOT p_fields <@ ARRAY['name','surname','email','phone'] THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid contact fields';
  END IF;
  SELECT coalesce(jsonb_object_agg(field,target.data->>field),'{}'::jsonb) INTO values_json
   FROM (SELECT DISTINCT unnest(p_fields) AS field) selected;
 ELSE
  IF EXISTS(SELECT 1 FROM unnest(p_fields) AS field WHERE field !~ '^[1-9][0-9]{0,15}$') THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid registration fields';
  END IF;
  SELECT coalesce(jsonb_object_agg(answer.key,answer.value),'{}'::jsonb) INTO values_json
   FROM jsonb_array_elements(coalesce(target.data->'fields','[]'::jsonb)) entry
   CROSS JOIN LATERAL jsonb_each(entry) answer
   JOIN public.form_fields f ON f.id::text=answer.key AND f.form=target.form
   WHERE answer.key=ANY(p_fields)
     AND f.type NOT IN ('name','surname','email','phone','id_document','birth_date','birth_year');
 END IF;
 IF octet_length(values_json::text)>24000 THEN
  RAISE invalid_parameter_value USING MESSAGE='order data selection too large';
 END IF;
 RETURN jsonb_build_object('occasionId',p_occasion,'orderId',target.id,'values',values_json);
END $$;

REVOKE ALL ON FUNCTION public.get_operator_mcp_orders_v1(bigint,bigint,bigint,integer,bigint,text,text,bigint),
 public.get_operator_mcp_order_data_v1(bigint,bigint,bigint,bigint,text,text[]) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_operator_mcp_orders_v1(bigint,bigint,bigint,integer,bigint,text,text,bigint),
 public.get_operator_mcp_order_data_v1(bigint,bigint,bigint,bigint,text,text[]) TO authenticated;
