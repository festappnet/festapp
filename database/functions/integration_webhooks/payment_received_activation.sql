-- One-time upgrade fence. Use committed ledger identities, never occurred_at:
-- newly discovered late payments must still be emitted after activation.
CREATE TABLE IF NOT EXISTS public.integration_payment_webhook_activation (
 singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton), activated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.integration_payment_webhook_activation ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.integration_payment_webhook_activation FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.initialize_payment_webhook_history_internal()
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM public.integration_payment_webhook_activation) THEN RETURN; END IF;
 -- Fence concurrent ledger writers until both history and the activation marker
 -- commit. Replay of this canonical source must never adopt newer movements.
 LOCK TABLE eshop.stripe_payment_movements,eshop.barion_movements,eshop.gopay_movements,
  eshop.transactions,eshop.transaction_pairing_events IN SHARE MODE;
 INSERT INTO public.integration_payment_webhook_activation(singleton) VALUES(true) ON CONFLICT DO NOTHING;
 IF NOT FOUND THEN RETURN; END IF;
 INSERT INTO public.integration_webhook_events(organization,occasion,order_id,form,event_type,payment_movement,body)
 SELECT oc.organization,o.occasion,o.id,o.form,'net.festapp.order.payment_received.v1',m.identity,NULL
 FROM (
  SELECT a.order_id,'stripe:'||m.connection_id::text||':'||m.provider_id||':'||m.kind identity
   FROM eshop.stripe_payment_movements m JOIN eshop.stripe_checkout_attempts a ON a.id=m.attempt_id WHERE m.kind='payment'
  UNION ALL
  SELECT a.order_id,'barion:'||m.connection_id::text||':'||m.provider_id||':'||m.kind
   FROM eshop.barion_movements m JOIN eshop.barion_attempts a ON a.id=m.attempt_id WHERE m.kind='payment'
  UNION ALL
  SELECT a.order_id,'gopay:'||m.connection_id::text||':'||m.provider_id||':'||m.kind
   FROM eshop.gopay_movements m JOIN eshop.gopay_attempts a ON a.id=m.attempt_id WHERE m.kind='payment'
  UNION ALL
  SELECT o.id,'transaction:'||t.id FROM eshop.transactions t JOIN eshop.orders o ON o.payment_info=t.payment_info
   WHERE t.amount>0
  UNION ALL
  -- A temporarily detached/reassigned movement retains every still-resolvable
  -- historical order binding. Snapshot identity survives nullable audit FKs.
  SELECT o.id,'transaction:'||t.id FROM eshop.transactions t
   JOIN eshop.transaction_pairing_events e ON e.transaction_snapshot_id=t.id
   JOIN eshop.orders o ON o.payment_info IN (e.old_payment_info_id,e.new_payment_info_id)
   WHERE t.amount>0
 ) m JOIN eshop.orders o ON o.id=m.order_id JOIN public.occasions oc ON oc.id=o.occasion
 ON CONFLICT(event_type,order_id,payment_movement) DO NOTHING;
END $$;
REVOKE ALL ON FUNCTION public.initialize_payment_webhook_history_internal() FROM PUBLIC,anon,authenticated,service_role;
SELECT public.initialize_payment_webhook_history_internal();
