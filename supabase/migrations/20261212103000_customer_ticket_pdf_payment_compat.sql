-- Keep ticket document authorization independent of payment UI compatibility.

-- SOURCE: database/functions/eshop_waitlist/order_overview.sql
CREATE OR REPLACE FUNCTION public.get_customer_order_overview(p_token text,p_order_id bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 -- Ticket document authorization uses order membership, independent of payment UI support.
 SELECT CASE WHEN auth.role() = 'service_role'
  THEN public.get_customer_order_overview_internal(p_token,p_order_id)
  ELSE public.get_customer_order_overview(jsonb_build_object('token',p_token,'order_id',p_order_id))
 END;
$$;
