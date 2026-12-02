-- The open deposit and the remaining balance have independent deadlines.
CREATE OR REPLACE FUNCTION public.payment_due_at_internal(
 p_net numeric,p_deposit_amount numeric,p_deposit_deadline timestamptz,p_final_deadline timestamptz)
RETURNS timestamptz LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN p_deposit_amount>p_net THEN p_deposit_deadline ELSE p_final_deadline END;
$$;
REVOKE ALL ON FUNCTION public.payment_due_at_internal(numeric,numeric,timestamptz,timestamptz)
 FROM PUBLIC,anon,authenticated,service_role;
