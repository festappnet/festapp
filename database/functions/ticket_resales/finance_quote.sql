CREATE OR REPLACE FUNCTION public.ticket_transfer_quote_internal(
 p_form bigint,p_method text,p_gross numeric,p_currency text,p_rule jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE fee numeric:=0; bps integer; fixed numeric;
BEGIN
 IF p_form IS NULL OR p_method IS NULL OR p_method NOT IN ('free','bank','stripe')
    OR p_currency IS NULL OR p_currency NOT IN ('EUR','CZK','USD','GBP','PLN')
    OR p_gross IS NULL OR NOT (p_gross BETWEEN 0 AND 9999999999.99)
    OR p_gross<>round(p_gross,2) OR ((p_method='free')<>(p_gross=0)) THEN
  RAISE EXCEPTION 'TICKET_RESALE_QUOTE_INVALID';
 END IF;
 IF p_method='stripe' THEN
  IF coalesce(p_rule->>'bps','') !~ '^[0-9]{1,5}$'
     OR coalesce(p_rule->>'fixed','') !~ '^[0-9]{1,10}([.][0-9]{1,2})?$' THEN
   RAISE EXCEPTION 'TICKET_RESALE_FEE_RULE_REQUIRED';
  END IF;
  bps:=(p_rule->>'bps')::integer;
  fixed:=(p_rule->>'fixed')::numeric;
  fee:=round(p_gross*bps/10000,2)+fixed;
  IF bps>10000 OR fee>=p_gross THEN RAISE EXCEPTION 'TICKET_RESALE_FEE_INVALID'; END IF;
 END IF;
 RETURN jsonb_build_object('gross',round(p_gross,2)::text,'fee',round(fee,2)::text,
  'net',round(p_gross-fee,2)::text,'currency',p_currency);
END $$;

CREATE OR REPLACE FUNCTION public.ticket_resale_reference_internal(p_payout boolean)
RETURNS text LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 serial text:=nextval('eshop.ticket_resale_reference_seq')::text;
 tag text:=CASE WHEN p_payout THEN 'TP' ELSE 'TC' END;
 -- ASCII letters expanded per ISO 11649, followed by RF00 (271500).
 digits text:=CASE WHEN p_payout THEN '2925' ELSE '2912' END;
BEGIN
 RETURN 'RF'||lpad((98-mod((digits||serial||'271500')::numeric,97))::text,2,'0')||tag||serial;
END $$;

CREATE OR REPLACE FUNCTION public.ticket_resale_bank_instructions_internal(p_transfer uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('iban',public.canonical_payment_reference_account_internal(c.physical_account),
  'recipientName',coalesce(nullif(b.creditor_name,''),b.title),'amount',t.gross::text,'currency',t.currency,
  'reference',f.collection_reference,'creditorReference',f.collection_reference,'message',f.collection_reference)
 FROM eshop.ticket_transfers t JOIN eshop.ticket_resale_finances f ON f.transfer_id=t.id
 JOIN eshop.bank_sync_connections c ON c.id=f.bank_sync_connection_id
 JOIN eshop.bank_accounts b ON b.id=t.payout_bank_account_id WHERE t.id=p_transfer AND t.method='bank'
$$;

CREATE OR REPLACE FUNCTION public.prepare_ticket_resale_finance_internal(p_transfer uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE t eshop.ticket_transfers; f eshop.ticket_resale_finances; bank eshop.bank_accounts; conn uuid; bank_conn bigint;
BEGIN
 SELECT * INTO STRICT t FROM eshop.ticket_transfers WHERE id=p_transfer FOR UPDATE;
 IF t.method='free' THEN RETURN '{}'::jsonb; END IF;
 SELECT * INTO STRICT bank FROM eshop.bank_accounts WHERE id=t.payout_bank_account_id
  AND type IS DISTINCT FROM 'CASH' AND NOT public.is_demo_bank_account(id)
  AND t.currency=ANY(supported_currencies)
  AND EXISTS(SELECT 1 FROM eshop.bank_account_users a WHERE a.bank_account=bank_accounts.id
   AND a.is_admin AND public.notification_center_bank_admin(bank_accounts.id,a."user"))
  AND EXISTS(SELECT 1 FROM eshop.unit_bank_accounts link JOIN public.occasions o ON o.unit=link.unit
   WHERE link.bank_account=bank_accounts.id AND o.id=t.occasion_id AND o.organization=t.organization_id);
 SELECT c.id INTO bank_conn FROM eshop.bank_sync_connections c
 WHERE (c.bank_account_id=bank.id OR EXISTS(SELECT 1 FROM eshop.bank_sync_account_aliases a WHERE a.connection_id=c.id AND a.bank_account_id=bank.id))
  AND c.mode='api' AND c.state IN ('connected','degraded') AND c.legacy_blocked_at IS NOT NULL
  AND public.try_payment_reference_account_internal(c.physical_account)=public.canonical_payment_reference_account_internal(bank.account_number)
  AND t.currency IN ('CZK','EUR') AND (t.currency<>'EUR' OR c.refund_rf_verified)
  AND NOT EXISTS(SELECT 1 FROM eshop.bank_sync_operations op WHERE op.operation='suspend' AND op.state IN ('pending','running','uncertain')
   AND (op.bank_account_id IN (bank.id,c.bank_account_id) OR EXISTS(SELECT 1 FROM eshop.bank_sync_account_aliases a
   WHERE a.connection_id=c.id AND a.bank_account_id=op.bank_account_id)));
 IF bank_conn IS NULL THEN RAISE EXCEPTION 'TICKET_RESALE_BANK_SYNC_REQUIRED'; END IF;
 PERFORM 1 FROM public.bank_transfer_recipient_internal(t.seller_iban,t.seller_name,t.currency);
 IF t.fee IS NULL OR t.gross IS NULL OR t.fee<0 OR t.gross<=t.fee OR (t.method='bank' AND t.fee<>0) THEN
  RAISE EXCEPTION 'TICKET_RESALE_QUOTE_INVALID'; END IF;
 SELECT * INTO f FROM eshop.ticket_resale_finances WHERE transfer_id=t.id;
 IF NOT FOUND THEN
  IF t.method='stripe' THEN
   SELECT public.payment_provider_connection_internal(data->'payments','stripe') INTO conn FROM public.forms WHERE id=t.form_id;
   IF conn IS NULL OR NOT (public.stripe_form_payment_availability_internal(t.form_id)->'available' ? 'stripe') THEN
    RAISE EXCEPTION 'TICKET_RESALE_STRIPE_UNAVAILABLE'; END IF;
  END IF;
  INSERT INTO eshop.ticket_resale_finances(transfer_id,bank_sync_connection_id,collection_reference,payout_reference,stripe_connection_id)
   VALUES(t.id,bank_conn,public.ticket_resale_reference_internal(false),public.ticket_resale_reference_internal(true),conn) RETURNING * INTO f;
 END IF;
 IF t.method='stripe' THEN RETURN '{}'::jsonb; END IF;
 RETURN public.ticket_resale_bank_instructions_internal(t.id);
END $$;

CREATE OR REPLACE FUNCTION public.activate_ticket_resale_payout_internal(p_transfer uuid)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 UPDATE eshop.ticket_resale_finances f SET payout_due_at=coalesce(f.payout_due_at,clock_timestamp())
 FROM eshop.ticket_transfers t WHERE t.id=p_transfer AND t.id=f.transfer_id AND t.state='completed' AND f.buyer_verified_at IS NOT NULL;
 IF NOT FOUND THEN RAISE EXCEPTION 'TICKET_RESALE_PAYOUT_UNFUNDED'; END IF;
END $$;

REVOKE ALL ON FUNCTION public.ticket_transfer_quote_internal(bigint,text,numeric,text,jsonb),
 public.ticket_resale_bank_instructions_internal(uuid),public.ticket_resale_reference_internal(boolean),public.prepare_ticket_resale_finance_internal(uuid),
 public.activate_ticket_resale_payout_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;
