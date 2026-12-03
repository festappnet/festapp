-- The stored instructions and preview use the same normalized bank recipient.
CREATE OR REPLACE FUNCTION public.bank_transfer_recipient_internal(
 p_iban text,p_name text,p_currency text)
RETURNS TABLE(iban text,recipient_name text)
LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 iban:=public.canonical_payment_reference_account_internal(p_iban);
 recipient_name:=trim(p_name);
 IF recipient_name IS NULL OR length(recipient_name) NOT BETWEEN 1 AND 70
    OR recipient_name ~ '[[:cntrl:]]' THEN
  RAISE EXCEPTION 'REFUND_RECIPIENT_INVALID';
 END IF;
 IF p_currency='CZK' AND iban NOT LIKE 'CZ%' THEN
  RAISE EXCEPTION 'SPD_DOMESTIC_ACCOUNT_REQUIRED';
 END IF;
 RETURN NEXT;
END $$;
REVOKE ALL ON FUNCTION public.bank_transfer_recipient_internal(text,text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.bank_transfer_recipient_internal(text,text,text) TO postgres;
