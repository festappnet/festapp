-- Direct DML bypasses original editor revisions. Activate only after old-DML clients upgrade.
REVOKE INSERT,UPDATE,DELETE ON eshop.products,eshop.product_types,eshop.product_inventory_contexts FROM anon,authenticated;
REVOKE INSERT,UPDATE,DELETE ON public.forms,public.form_fields,eshop.blueprints,eshop.spots FROM anon,authenticated;
REVOKE ALL ON FUNCTION public.create_form(bigint,text,text) FROM PUBLIC,anon,authenticated,service_role;
