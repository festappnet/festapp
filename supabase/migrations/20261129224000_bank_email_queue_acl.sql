-- Enforce the authenticated Unit summary and keep inbox row selection internal.

-- SOURCE: eshop_bank_sync/bank_sync_email_confirmation.sql
REVOKE ALL ON FUNCTION public.bank_sync_email_pending_rows_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.get_unit_bank_email_queue_summary_v1(bigint) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_unit_bank_email_queue_summary_v1(bigint) TO authenticated;
