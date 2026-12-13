-- Authenticated entrypoints still apply their existing actor and resource checks.
REVOKE EXECUTE ON FUNCTION
    public.check_upload_permission(bigint,bigint),
    public.get_last_sign_in_at_for_users(uuid[],bigint),
    public.reset_user_password(uuid,text),
    public.update_organization_admin(bigint,text,jsonb,text[]),
    public.update_order_and_tickets_to_paid_ws(bigint),
    public.update_order_and_tickets_to_sent_ws(bigint,bigint[]),
    public.update_order_and_tickets_to_storno_with_security(bigint),
    public.update_order_note_hidden(bigint,text),
    public.update_ticket_note_hidden(bigint,text)
FROM PUBLIC, anon;

-- Internal maintenance tools have no application client callers.
REVOKE EXECUTE ON FUNCTION
    public.generate_schema_ddl(text),
    public.generate_schema_policies_ddl(text),
    public.generate_schema_rls_enable_ddl(text),
    public.generate_schema_triggers_ddl(text),
    public.setup_crons(text)
FROM PUBLIC, anon, authenticated;

ALTER FUNCTION public.generate_schema_ddl(text) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION public.generate_schema_policies_ddl(text) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION public.generate_schema_rls_enable_ddl(text) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION public.generate_schema_triggers_ddl(text) SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION public.setup_crons(text) SET search_path = public, extensions, pg_temp;
