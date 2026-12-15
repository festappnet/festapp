-- Include the discount granted at purchase in the authorized agreement document data.

-- SOURCE: abuse/documents.sql
CREATE OR REPLACE FUNCTION public.get_order_agreement_data_v1(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE occ bigint; details jsonb; discount jsonb;
BEGIN
 SELECT occasion INTO occ FROM eshop.orders WHERE id=p_order;
 IF occ IS NULL OR NOT (public.is_service_role() OR (auth.uid() IS NOT NULL AND public.can_write_orders(occ))) THEN
  RAISE insufficient_privilege USING MESSAGE='order document access denied'; END IF;
 PERFORM public.check_occasion_writable(occ);
 PERFORM public.admit_ticket_document_internal_v1(occ);
 details:=public.get_order_details(p_order);
 -- Use the granted discount, including its original rate, even after a code is edited.
 SELECT jsonb_strip_nulls(jsonb_build_object(
   'amount',d.discount_amount,'currency',d.currency_code,
   'basis_points',CASE WHEN d.snapshot#>>'{definition,kind}'='percent' THEN d.snapshot#>'{definition,value}' END))
 INTO discount FROM eshop.order_discounts d WHERE d.order_id=p_order;
 IF discount IS NOT NULL AND details->>'code'='200' THEN
  details:=jsonb_set(details,'{data,agreement_discount}',discount);
 END IF;
 RETURN public.bound_document_data_v1(details);
END $$;
REVOKE ALL ON FUNCTION public.get_order_agreement_data_v1(bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_order_agreement_data_v1(bigint) TO authenticated,service_role;
