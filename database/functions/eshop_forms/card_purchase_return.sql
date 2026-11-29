-- Both authorized buyer surfaces replay the same recent, still-eligible card fact.
CREATE OR REPLACE FUNCTION public.form_card_purchase_datalayer_internal(p_order bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.form_purchase_datalayer_internal(p_order)
 WHERE public.form_order_purchase_timing_internal(p_order)='card_paid'
 AND public.provider_order_payment_projection_internal(p_order)->>'status'='paid'
 AND EXISTS(SELECT FROM analytics.conversion_facts pf
  WHERE pf."order"=p_order AND pf.kind=public.form_measurement_subscription_kind_internal('web_paid_purchase')
   AND pf.created_at>statement_timestamp()-interval '47 hours');
$$;
REVOKE ALL ON FUNCTION public.form_card_purchase_datalayer_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Called only after a provider accepts its own read-only return capability.
-- No customer fields, order credentials, or other orders enter this projection.
CREATE OR REPLACE FUNCTION public.form_payment_return_measurement_internal(p_order bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT coalesce((SELECT jsonb_build_object('returnMeasurement',jsonb_build_object('formLink',f.link,'purchase',a.payload-ARRAY['purchase_timing','capi_required','user_data']))
  FROM eshop.orders o JOIN public.forms f ON f.id=o.form
  CROSS JOIN LATERAL (SELECT public.form_card_purchase_datalayer_internal(o.id) AS payload) a
  WHERE o.id=p_order AND f.link IS NOT NULL AND a.payload IS NOT NULL),'{}'::jsonb);
$$;
REVOKE ALL ON FUNCTION public.form_payment_return_measurement_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
