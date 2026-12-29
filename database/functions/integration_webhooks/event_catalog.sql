-- Organizer subscriptions only. The OAuth contract is versioned independently.
-- Order here is the display order. A test delivery is never a subscription.
CREATE OR REPLACE FUNCTION public.event_webhook_catalog_internal()
RETURNS jsonb LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT '[
  {"id":"net.festapp.order.payment_received.v1","defaultSelected":true,
   "labels":{"cs":"Přijetí platby","sk":"Prijatie platby","en":"Payment received","de":"Zahlung eingegangen","es":"Pago recibido","pl":"Otrzymanie płatności","uk":"Отримання оплати"}},
  {"id":"net.festapp.order.created.v1",
   "labels":{"cs":"Vytvoření objednávky","sk":"Vytvorenie objednávky","en":"Order created","de":"Bestellung erstellt","es":"Pedido creado","pl":"Utworzenie zamówienia","uk":"Створення замовлення"}},
  {"id":"net.festapp.order.cancelled.v1",
   "labels":{"cs":"Storno objednávky","sk":"Storno objednávky","en":"Order cancelled","de":"Bestellung storniert","es":"Pedido cancelado","pl":"Anulowanie zamówienia","uk":"Скасування замовлення"}},
  {"id":"net.festapp.ticket.checked_in.v1",
   "labels":{"cs":"Odbavení vstupenky","sk":"Odbavenie vstupenky","en":"Ticket checked in","de":"Ticket entwertet","es":"Entrada validada","pl":"Sprawdzenie biletu przy wejściu","uk":"Перевірка квитка на вході"}}
 ]'::jsonb;
$$;
REVOKE ALL ON FUNCTION public.event_webhook_catalog_internal() FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.event_webhook_types_internal()
RETURNS text[] LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT ARRAY(SELECT item->>'id' FROM jsonb_array_elements(public.event_webhook_catalog_internal()) item);
$$;
REVOKE ALL ON FUNCTION public.event_webhook_types_internal() FROM PUBLIC,anon,authenticated,service_role;

ALTER TABLE public.event_webhook_worker_keys ADD COLUMN advertised_types text[], ADD COLUMN advertised_at timestamptz;
ALTER TABLE public.integration_webhook_events ADD COLUMN ticket_id bigint;
ALTER TABLE public.integration_webhook_subscriptions DROP CONSTRAINT integration_webhook_selected_types;
ALTER TABLE public.integration_webhook_subscriptions ADD CONSTRAINT integration_webhook_selected_types CHECK(
 cardinality(event_types)>0 AND array_position(event_types,NULL) IS NULL
 AND event_types <@ CASE WHEN owner='occasion' THEN public.event_webhook_types_internal()
  ELSE ARRAY['net.festapp.order.created.v1','net.festapp.order.payment_received.v1']::text[] END);

-- Use one worker's complete set. A combination that no single worker can
-- lease must not become selectable. Old workers only support their legacy set.
CREATE OR REPLACE FUNCTION public.event_webhook_supported_types_internal()
RETURNS text[] LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT coalesce((
  SELECT supported FROM (
   SELECT CASE WHEN advertised_at>statement_timestamp()-interval '5 minutes' THEN advertised_types
    WHEN order_created_seen_at>statement_timestamp()-interval '5 minutes'
     THEN ARRAY['net.festapp.order.payment_received.v1','net.festapp.order.created.v1']
    ELSE ARRAY['net.festapp.order.payment_received.v1'] END AS supported,key_id
   FROM public.event_webhook_worker_keys WHERE revoked_at IS NULL AND last_seen_at>statement_timestamp()-interval '5 minutes'
  ) live ORDER BY cardinality(supported) DESC,key_id LIMIT 1
 ),'{}'::text[]);
$$;
REVOKE ALL ON FUNCTION public.event_webhook_supported_types_internal() FROM PUBLIC,anon,authenticated,service_role;
