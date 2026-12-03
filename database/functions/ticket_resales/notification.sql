CREATE OR REPLACE FUNCTION public.publish_ticket_resale_payout_internal(p_transfer uuid)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE sale eshop.ticket_transfers;
BEGIN
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=p_transfer AND state='completed';
 PERFORM public.notification_center_publish_internal(sale.organization_id,sale.occasion_id,
  'ticket_resale_payout','ticket-resale-payout:'||sale.id,
  jsonb_build_object('bankAccountId',sale.payout_bank_account_id,'transferId',sale.id));
END $$;
REVOKE ALL ON FUNCTION public.publish_ticket_resale_payout_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.publish_ticket_resale_payout_internal(uuid) TO postgres;
