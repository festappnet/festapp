-- Restrict the internal product catalog validator despite production default privileges.

-- SOURCE: eshop/product_buyer_fields.sql
REVOKE ALL ON FUNCTION public.product_buyer_fields_valid_internal(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.product_buyer_fields_valid_internal(jsonb) TO authenticated,service_role;
