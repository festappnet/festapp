-- Attach previously agreed cancellation policy versions to eligible existing bookings.

-- SOURCE: cancellation_settlement/backfill.sql
-- Existing terms are attested by the operator. Applying the batch captures
-- contracts only. Settlement, order state and customer email still use their
-- ordinary confirmation commands.
CREATE OR REPLACE FUNCTION public.cancellation_backfill_plan_internal(
  p_unit bigint, p_profile uuid, p_version int, p_from date, p_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
  chosen eshop.cancellation_policies;
  from_instant timestamptz;
  candidates jsonb;
  skipped_count bigint;
BEGIN
  IF auth.uid() IS NULL OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
    RAISE insufficient_privilege;
  END IF;

  SELECT * INTO chosen
  FROM eshop.cancellation_policies
  WHERE unit_id=p_unit AND profile_id=p_profile AND effective_at<=p_at
  ORDER BY version DESC LIMIT 1;
  IF chosen.id IS NULL OR chosen.version IS DISTINCT FROM p_version
    OR chosen.rules->>'scope' IN ('disabled','inherit') THEN
    RAISE serialization_failure USING MESSAGE='CANCELLATION_POLICY_CHANGED';
  END IF;
  IF p_from IS NULL OR NOT isfinite(p_from)
    OR p_from>(p_at AT TIME ZONE (chosen.rules->>'timezone'))::date THEN
    RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_BACKFILL_DATE_INVALID';
  END IF;
  from_instant:=p_from::timestamp AT TIME ZONE (chosen.rules->>'timezone');

  WITH scoped_occasions AS MATERIALIZED (
    SELECT oc.id,oc.start_time,chosen.rules->>'scope' IN ('unit','occasion')
      AND (public.cancellation_assignment_at_internal(p_unit,oc.id,NULL,p_at,NULL)).id=chosen.id
      AS includes_orders_without_form
    FROM public.occasions oc
    WHERE oc.unit=p_unit AND public.can_write_orders(oc.id)
      AND NOT public.is_demo_occasion(oc.id)
  ), scoped_forms AS MATERIALIZED (
    SELECT f.id,f.occasion FROM public.forms f JOIN scoped_occasions oc ON oc.id=f.occasion
    WHERE (public.resolve_cancellation_policy_internal(p_unit,f.id,p_at)).id=chosen.id
  ), scoped_orders AS MATERIALIZED (
    SELECT o.id,o.state,o.email_payment_version,o.price,o.currency_code,oc.start_time,
      o.state IN ('ordered','paid','sent')
        AND NOT EXISTS (SELECT 1 FROM eshop.cancellation_contracts c WHERE c.order_id=o.id)
        AND NOT EXISTS (SELECT 1 FROM eshop.cancellation_cases c WHERE c.order_id=o.id)
        AND NOT EXISTS (SELECT 1 FROM eshop.cancellation_review_drafts d WHERE d.order_id=o.id)
        AND isfinite(oc.start_time)
        AND cardinality(public.cancellation_active_tickets_internal(o.id))>0
        AND NOT EXISTS (
          SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.tickets t ON t.id=x.ticket
          WHERE x."order"=o.id AND t.state='storno'
        ) AS eligible
    FROM eshop.orders o JOIN scoped_occasions oc ON oc.id=o.occasion
    LEFT JOIN scoped_forms f ON f.id=o.form AND f.occasion=o.occasion
    WHERE o.created_at>=from_instant AND o.created_at<=p_at
      AND (f.id IS NOT NULL OR (o.form IS NULL AND oc.includes_orders_without_form))
  ), priced AS (
    SELECT o.*,
      chosen.rules->>'startSource'='first_service' OR o.start_time IS NULL
        OR o.currency_code IS NULL OR o.currency_code NOT IN ('CZK','EUR')
        OR line_stats.count=0 OR line_stats.incomplete
        OR line_stats.net IS DISTINCT FROM o.price AS needs_review,
      line_stats.lines
    FROM scoped_orders o
    CROSS JOIN LATERAL (
      SELECT count(*) AS count,
        coalesce(bool_or(x.base_price IS NULL OR x.net_price IS NULL OR x.ticket IS NULL
          OR x.base_price<0 OR x.net_price<0 OR x.base_price-x.net_price<>x.discount_amount
          OR (x.discount_amount>0 AND d.code_id IS NULL)),false) AS incomplete,
        sum(x.net_price) AS net,
        jsonb_agg(jsonb_build_object('line',x.id,'ticket',x.ticket,'currency',o.currency_code,
          'gross',coalesce(x.base_price,x.net_price),'net',x.net_price,
          'discounts',CASE WHEN x.discount_amount>0 THEN jsonb_build_array(jsonb_build_object(
            'type','code','source',d.code_id,'amount',x.discount_amount)) ELSE '[]'::jsonb END)
          ORDER BY x.id) AS lines
      FROM eshop.order_product_ticket x LEFT JOIN eshop.order_discounts d ON d.order_id=x."order"
      WHERE x."order"=o.id AND x.product IS NOT NULL
    ) line_stats
    WHERE o.eligible
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'state',state,
    'orderVersion',email_payment_version,'price',price,'currency',currency_code,
    'start',start_time,'needsReview',needs_review,'lines',lines) ORDER BY id),'[]'::jsonb),
    (SELECT count(*) FROM scoped_orders WHERE eligible IS NOT TRUE)
  INTO candidates,skipped_count
  FROM priced;

  RETURN jsonb_build_object('policy',chosen.id,'orders',candidates,'skipped',skipped_count,
    'confirmation',encode(extensions.digest(jsonb_build_array(auth.uid(),p_unit,p_profile,
      p_version,p_from,candidates,skipped_count)::text,'sha256'),'hex'));
END $$;

CREATE OR REPLACE FUNCTION public.preview_cancellation_policy_backfill(
  p_unit bigint, p_profile uuid, p_version int, p_from date
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE plan jsonb;
BEGIN
  IF auth.uid() IS NULL OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
    RAISE insufficient_privilege;
  END IF;
  plan:=public.cancellation_backfill_plan_internal(p_unit,p_profile,p_version,p_from,now());
  RETURN jsonb_build_object('eligible',jsonb_array_length(plan->'orders'),
    'needsReview',(SELECT count(*) FROM jsonb_array_elements(plan->'orders') AS item(value)
      WHERE item.value->'needsReview'='true'::jsonb),
    'skipped',plan->'skipped','confirmation',plan->'confirmation');
END $$;

CREATE OR REPLACE FUNCTION public.apply_cancellation_policy_backfill(
  p_unit bigint, p_profile uuid, p_version int, p_from date,
  p_evidence text, p_confirmation text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
  plan jsonb;
  use_policy bigint;
  review_count int:=0;
  captured_count int:=0;
  evidence_value text;
BEGIN
  IF auth.uid() IS NULL OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
    RAISE insufficient_privilege;
  END IF;
  IF length(btrim(coalesce(p_evidence,''))) NOT BETWEEN 1 AND 2000
    OR p_evidence !~ '[^[:space:]]' THEN
    RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_BACKFILL_EVIDENCE_REQUIRED';
  END IF;

  PERFORM 1 FROM public.units WHERE id=p_unit FOR UPDATE;
  plan:=public.cancellation_backfill_plan_internal(p_unit,p_profile,p_version,p_from,now());
  IF plan->>'confirmation' IS DISTINCT FROM p_confirmation THEN
    RAISE serialization_failure USING MESSAGE='CANCELLATION_BACKFILL_CHANGED';
  END IF;
  -- Order changes also acquire the order row lock before touching its data.
  -- We never write forms, products, prices, payments, or ticket state here.
  PERFORM 1 FROM eshop.orders o
  JOIN jsonb_to_recordset(plan->'orders') AS candidate(id bigint) ON candidate.id=o.id
  ORDER BY o.id FOR UPDATE OF o;
  plan:=public.cancellation_backfill_plan_internal(p_unit,p_profile,p_version,p_from,now());
  IF plan->>'confirmation' IS DISTINCT FROM p_confirmation THEN
    RAISE serialization_failure USING MESSAGE='CANCELLATION_BACKFILL_CHANGED';
  END IF;
  use_policy:=(plan->>'policy')::bigint;
  evidence_value:=jsonb_build_object('source','existing_agreed_terms','author',auth.uid(),
    'from',p_from,'evidence',btrim(p_evidence))::text;

  WITH captured AS (
    INSERT INTO eshop.cancellation_contracts(order_id,policy_id,starts_at,lines,evidence,incomplete)
    SELECT candidate.id,use_policy,candidate.start,coalesce(candidate.lines,'[]'::jsonb),
      evidence_value,candidate."needsReview"
    FROM jsonb_to_recordset(plan->'orders') AS candidate(
      id bigint,start timestamptz,lines jsonb,"needsReview" boolean
    )
    ON CONFLICT(order_id) DO NOTHING
    RETURNING incomplete
  )
  SELECT count(*),count(*) FILTER (WHERE incomplete)
  INTO captured_count,review_count
  FROM captured;
  IF captured_count<>jsonb_array_length(plan->'orders') THEN
    RAISE serialization_failure USING MESSAGE='CANCELLATION_BACKFILL_CHANGED';
  END IF;
  RETURN jsonb_build_object('applied',captured_count,'needsReview',review_count);
END $$;

REVOKE ALL ON FUNCTION public.cancellation_backfill_plan_internal(bigint,uuid,int,date,timestamptz)
  FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.preview_cancellation_policy_backfill(bigint,uuid,int,date),
  public.apply_cancellation_policy_backfill(bigint,uuid,int,date,text,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.preview_cancellation_policy_backfill(bigint,uuid,int,date),
  public.apply_cancellation_policy_backfill(bigint,uuid,int,date,text,text) TO authenticated;
