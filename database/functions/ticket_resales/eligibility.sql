CREATE OR REPLACE FUNCTION public.ticket_transfer_completed_internal(p_ticket bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM eshop.ticket_transfers WHERE ticket_id=p_ticket AND state='completed')
$$;

-- An active offer freezes offline admission. A resolved transfer remains
-- online-only so captured identity never outruns the revocation.
CREATE OR REPLACE FUNCTION public.ticket_transfer_admission_online_only_internal(p_ticket bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM eshop.ticket_transfers WHERE ticket_id=p_ticket
  AND public.ticket_transfer_reservation_active_internal(id))
$$;

CREATE OR REPLACE FUNCTION public.ticket_transfer_ticket_eligible_internal(p_order bigint,p_ticket bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(
  SELECT 1 FROM eshop.orders o JOIN eshop.tickets t ON t.id=p_ticket AND t.occasion=o.occasion
  WHERE o.id=p_order AND o.state IN ('paid','sent') AND t.state IN ('paid','sent') AND t.ticket_symbol IS NOT NULL
   AND o.source_waitlist_order_id IS NULL AND NOT EXISTS(SELECT 1 FROM eshop.orders child WHERE child.source_waitlist_order_id=o.id)
   AND NOT EXISTS(SELECT 1 FROM eshop.order_deletion_fences d WHERE d.order_id=o.id)
   AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=t.id AND x."order"=o.id)
   AND NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=t.id AND x."order"<>o.id)
   AND public.provider_ticket_admission_allowed_internal(t.id)
 )
$$;

CREATE OR REPLACE FUNCTION public.ticket_transfer_rule_methods_internal(p_form bigint,p_rule jsonb,p_currency text)
RETURNS text[] LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE methods text[]:=ARRAY['free']; bank_id bigint; scope_unit bigint; stripe jsonb;
BEGIN
 IF p_rule->'enabled' IS DISTINCT FROM 'true'::jsonb THEN RETURN '{}'::text[]; END IF;
 IF NOT (p_rule ? 'payout_bank_account') THEN RETURN methods; END IF;
 bank_id:=(p_rule->>'payout_bank_account')::bigint;
 SELECT oc.unit INTO scope_unit FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion WHERE f.id=p_form;
 IF NOT EXISTS(SELECT 1 FROM eshop.unit_bank_accounts link JOIN eshop.bank_accounts b ON b.id=link.bank_account
  JOIN eshop.bank_sync_connections c ON c.bank_account_id=b.id
     OR EXISTS(SELECT 1 FROM eshop.bank_sync_account_aliases a WHERE a.bank_account_id=b.id AND a.connection_id=c.id)
  WHERE link.unit=scope_unit AND b.id=bank_id AND c.state IN ('connected','degraded')
   AND p_currency IN ('CZK','EUR') AND p_currency=ANY(b.supported_currencies)
   AND c.mode='api' AND c.legacy_blocked_at IS NOT NULL
   AND (p_currency<>'EUR' OR c.refund_rf_verified)
   AND NOT public.is_demo_bank_account(b.id)
   AND EXISTS(SELECT 1 FROM eshop.bank_account_users a WHERE a.bank_account=b.id
    AND a.is_admin AND public.notification_center_bank_admin(b.id,a."user")))
 THEN RETURN methods; END IF;
 IF p_rule->'bank'='true'::jsonb AND public.payment_method_policy_enabled_internal(scope_unit,'bank') THEN
  methods:=array_append(methods,'bank');
 END IF;
 IF p_rule ? 'stripe_fee' THEN
  stripe:=public.stripe_form_payment_availability_internal(p_form);
  IF stripe->'available' ? 'stripe' THEN methods:=array_append(methods,'stripe'); END IF;
 END IF;
 RETURN methods;
END $$;

CREATE OR REPLACE FUNCTION public.ticket_transfer_max_price_internal(p_order bigint,p_ticket bigint)
RETURNS numeric LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN original.amount>0 AND o.price>0 THEN
  least(99999999.99,trunc(least(o.price,original.amount)*3,2)) END
 FROM eshop.orders o
 CROSS JOIN LATERAL (
  SELECT sum((product->>'price')::numeric) amount
  FROM jsonb_array_elements(coalesce(o.data->'tickets','[]')) sale_ticket
  CROSS JOIN LATERAL jsonb_array_elements(coalesce(sale_ticket->'products','[]')) product
  WHERE sale_ticket->>'id'=p_ticket::text
 ) original
 WHERE o.id=p_order AND NOT (o.data ? 'discount')
$$;

CREATE OR REPLACE FUNCTION public.ticket_transfer_overview_internal(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; rule jsonb; methods text[]:='{}'; eligible jsonb:='[]'; price_limits jsonb:='{}'; offers jsonb;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 rule:=public.customer_order_policy_internal(o.form)#>'{policy,transfer}';
 IF public.customer_order_operation_enabled_internal(o.form,'transfer') THEN
  methods:=public.ticket_transfer_rule_methods_internal(o.form,rule,trim(o.currency_code));
  SELECT coalesce(jsonb_agg(t.id ORDER BY t.id),'[]') INTO eligible
  FROM public.get_order_tickets_internal(o.id) t
  WHERE public.ticket_transfer_ticket_eligible_internal(o.id,t.id)
   AND NOT public.ticket_transfer_admission_online_only_internal(t.id);
  IF methods && ARRAY['bank','stripe'] THEN
   SELECT coalesce(jsonb_object_agg(ticket_id,jsonb_build_object('maximum',price::text,'currency',trim(o.currency_code))), '{}')
   INTO price_limits
   FROM (SELECT id AS ticket_id,public.ticket_transfer_max_price_internal(o.id,id::bigint) AS price
    FROM jsonb_array_elements_text(eligible) AS ticket(id)) limits
   WHERE price>0;
  END IF;
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.id,'ticketId',r.ticket_id,'method',r.method,
  'status',CASE WHEN r.state IN ('offered','awaiting_payment') AND NOT public.ticket_transfer_reservation_active_internal(r.id)
    THEN 'expired' ELSE r.state END,
  'canWithdraw',r.state='offered' AND r.accepted_at IS NULL AND r.expires_at>statement_timestamp(),
  'gross',r.gross::text,'fee',r.fee::text,'sellerNet',(r.gross-r.fee)::text,'currency',r.currency,'expiresAt',r.expires_at)
  ORDER BY r.created_at DESC),'[]') INTO offers
 FROM eshop.ticket_transfers r WHERE r.order_id=o.id;
 RETURN jsonb_build_object('eligibleTicketIds',eligible,'priceLimits',price_limits,'methods',to_jsonb(methods),'offers',offers,
  'stripeFee',CASE WHEN 'stripe'=ANY(methods) THEN jsonb_build_object('rateBps',rule#>'{stripe_fee,bps}','fixed',rule#>>'{stripe_fee,fixed}') END);
END $$;

REVOKE ALL ON FUNCTION public.ticket_transfer_completed_internal(bigint),
 public.ticket_transfer_admission_online_only_internal(bigint),
 public.ticket_transfer_ticket_eligible_internal(bigint,bigint),
 public.ticket_transfer_rule_methods_internal(bigint,jsonb,text),
 public.ticket_transfer_max_price_internal(bigint,bigint),
 public.ticket_transfer_overview_internal(bigint)
FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.ticket_transfer_completed_internal(bigint),
 public.ticket_transfer_admission_online_only_internal(bigint),
 public.ticket_transfer_ticket_eligible_internal(bigint,bigint),
 public.ticket_transfer_rule_methods_internal(bigint,jsonb,text),
 public.ticket_transfer_max_price_internal(bigint,bigint),
 public.ticket_transfer_overview_internal(bigint) TO postgres;
