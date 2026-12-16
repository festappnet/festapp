CREATE OR REPLACE FUNCTION public.cancellation_receiving_account_internal(p_order bigint,p_currency text)
RETURNS eshop.bank_accounts LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT b.* FROM eshop.orders o JOIN public.forms f ON f.id=o.form
 JOIN public.occasions oc ON oc.id=o.occasion AND oc.id=f.occasion
 LEFT JOIN eshop.payment_info original ON original.id=o.payment_info AND original.payment_method='bank'
 JOIN eshop.unit_bank_accounts link ON link.unit=oc.unit JOIN eshop.bank_accounts b ON b.id=link.bank_account
 WHERE o.id=p_order AND b.type IS DISTINCT FROM 'CASH'
  AND public.try_payment_reference_account_internal(b.account_number) IS NOT NULL
  AND CASE WHEN original.bank_account IS NOT NULL AND b.id=original.bank_account THEN true
           ELSE f.bank_account IS NULL OR f.bank_account=b.id END
  AND b.supported_currencies @> ARRAY[p_currency]
  AND public.payment_method_policy_enabled_internal(oc.unit,'bank')
  AND CASE WHEN public.payment_reference_scope_enabled_internal(f.id) THEN
    EXISTS(SELECT 1 FROM eshop.payment_reference_accounts a JOIN eshop.payment_reference_namespaces n ON n.id=a.namespace_id
      WHERE a.bank_account_id=b.id AND n.allocation_enabled
        AND n.canonical_account=public.try_payment_reference_account_internal(b.account_number))
  ELSE NOT EXISTS(SELECT 1 FROM eshop.payment_reference_namespaces n
    WHERE n.canonical_account=public.try_payment_reference_account_internal(b.account_number)
      AND (n.allocation_enabled OR EXISTS(SELECT 1 FROM eshop.payment_reference_reservations r WHERE r.namespace_id=n.id)))
  END
  AND (p_currency<>'EUR' OR public.is_valid_iban(b.account_number))
 ORDER BY (b.id=original.bank_account) DESC NULLS LAST,link.priority,b.id LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.cancellation_creditor_internal(p_occasion bigint,p_name text)
RETURNS text LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT coalesce(nullif(btrim(p_name),''),(
  SELECT left(trim(regexp_replace(org.title,'[[:space:][:cntrl:]]+',' ','g')),70)
  FROM public.occasions oc JOIN public.organizations org ON org.id=oc.organization WHERE oc.id=p_occasion));
$$;
REVOKE ALL ON FUNCTION public.cancellation_creditor_internal(bigint,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.issue_cancellation_payment_internal(p_case uuid,p_revision int)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE c eshop.cancellation_cases; r eshop.cancellation_revisions; o eshop.orders; account eshop.bank_accounts;
 v_currency text; v_payment bigint; v_symbol bigint; v_reference text; v_creditor text; v_details jsonb; v_amount numeric; v_rate numeric;
BEGIN
 SELECT * INTO STRICT c FROM eshop.cancellation_cases WHERE id=p_case;
 SELECT * INTO STRICT r FROM eshop.cancellation_revisions WHERE case_id=p_case AND revision=p_revision;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=c.order_id;
 IF coalesce(r.confirmed_balance,0)<=0 OR r.calculation->'directionBlocked'='true'::jsonb
   OR (r.calculation->'invoiceReview'='true'::jsonb AND r.calculation->>'invoiceCheckout' IS NULL AND NOT EXISTS (
      SELECT 1 FROM eshop.cancellation_invoice_preparations doc WHERE doc.case_id=p_case AND doc.revision=p_revision
       AND doc.state='pending' AND doc.accounting_confirmed_at IS NOT NULL))
 THEN RETURN NULL; END IF;
 v_currency:=coalesce(r.calculation->>'collectionCurrency',r.calculation->>'currency');
 v_rate:=coalesce((r.calculation#>>'{fx,rate}')::numeric/(r.calculation#>>'{fx,units}')::numeric,1);
 v_amount:=round(public.cancellation_fx_internal(r.confirmed_balance,r.calculation->>'currency',v_currency,v_rate),2);
 IF v_amount<=0 THEN RETURN NULL; END IF;
 account:=public.cancellation_receiving_account_internal(o.id,v_currency);
 IF account.id IS DISTINCT FROM (r.calculation->>'collectionAccountId')::bigint THEN
  RAISE serialization_failure USING MESSAGE='CANCELLATION_PREVIEW_CHANGED';
 END IF;
 IF account.id IS NULL THEN RETURN NULL; END IF;
 v_creditor:=public.cancellation_creditor_internal(o.occasion,account.creditor_name);
 IF v_currency='EUR' AND (v_creditor IS NULL OR length(v_creditor) NOT BETWEEN 1 AND 70) THEN RETURN NULL; END IF;
 INSERT INTO eshop.payment_info(amount,currency_code,bank_account,payment_method,created_at)
 VALUES(v_amount,v_currency,account.id,'bank',now()) RETURNING id INTO v_payment;
 -- Register scope before invoking the single account-scoped reference allocator.
 INSERT INTO eshop.cancellation_payment_instructions(case_id,revision,payment_info_id,details)
 VALUES(p_case,p_revision,v_payment,'{}');
 IF public.payment_reference_scope_enabled_internal(o.form) THEN
  v_symbol:=public.reserve_order_payment_reference_internal(v_payment,o.form);
 ELSE
  v_symbol:=public.generate_payment_variable_symbol(account.id,o.form);
 END IF;
 IF v_currency='EUR' THEN v_reference:=public.generate_creditor_reference(v_symbol); END IF;
 UPDATE eshop.payment_info SET variable_symbol=v_symbol,creditor_reference=v_reference WHERE id=v_payment;
 v_details:=jsonb_build_object('amount',v_amount,'currency',v_currency,'dueOn',r.calculation->>'dueOn',
   'account',account.account_number,'creditor',v_creditor,'variableSymbol',v_symbol,'creditorReference',v_reference);
 UPDATE eshop.cancellation_payment_instructions SET details=v_details WHERE case_id=p_case AND revision=p_revision;
 RETURN v_details;
END $$;

REVOKE ALL ON FUNCTION public.cancellation_receiving_account_internal(bigint,text),
 public.issue_cancellation_payment_internal(uuid,int) FROM PUBLIC,anon,authenticated,service_role;
