-- Explicit event-owned subscriptions. Preserve every existing route and queued delivery.
SET LOCAL lock_timeout='2s';
SET LOCAL statement_timeout='15s';
LOCK TABLE public.integration_webhook_subscriptions,public.integration_webhook_events,public.event_webhook_worker_keys IN ACCESS EXCLUSIVE MODE NOWAIT;

-- SOURCE: integration_webhooks/event_catalog.sql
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

-- SOURCE: integration_webhooks/admission_events.sql
-- Called only by locked admission transitions. No user-supplied payload,
-- receiver configuration, delivery locks or network work on the writer path.
CREATE OR REPLACE FUNCTION public.emit_admission_webhook_internal(p_order bigint,p_ticket bigint)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 typ text; oid bigint; oc bigint; org bigint; f bigint; occurred timestamptz;
 ev uuid:=gen_random_uuid(); recipients uuid[]; payload text; data jsonb; subject text; occurrence text:='';
BEGIN
 IF p_ticket IS NULL THEN
  typ:='net.festapp.order.cancelled.v1';
  SELECT o.id,o.occasion,o.form,c.organization,clock_timestamp() INTO oid,oc,f,org,occurred
   FROM eshop.orders o JOIN public.occasions c ON c.id=o.occasion WHERE o.id=p_order AND o.state='storno';
  subject:='orders/'||oid;
 ELSE
  typ:='net.festapp.ticket.checked_in.v1';
  -- Match the scanner projection's parent and require the stored occasion.
  SELECT o.id,t.occasion,o.form,c.organization,t.updated_at INTO oid,oc,f,org,occurred
   FROM eshop.tickets t JOIN public.occasions c ON c.id=t.occasion
   JOIN eshop.orders o ON o.id=(SELECT min(x."order") FROM eshop.order_product_ticket x WHERE x.ticket=t.id)
    AND o.occasion=t.occasion
   WHERE t.id=p_ticket AND t.state='used';
  subject:='tickets/'||p_ticket;
  -- The existing outbox discriminator distinguishes repeat admissions after
  -- an undo. A retry of the same accepted scan keeps its original receipt.
  occurrence:='check-in:'||p_ticket||':'||extract(epoch FROM occurred);
 END IF;
 IF oid IS NULL THEN RETURN; END IF;
 SELECT array_agg(coalesce(s.route_key,s.id)) INTO recipients
 FROM public.integration_webhook_subscriptions s
 WHERE s.owner='occasion' AND s.organization=org AND s.occasion=oc AND (s.form IS NULL OR s.form=f)
  AND s.state='active' AND typ=ANY(s.event_types);
 IF recipients IS NULL THEN RETURN; END IF;
 data:=jsonb_build_object('orderId',oid,'occasionId',oc,'formId',f);
 IF p_ticket IS NOT NULL THEN data:=data||jsonb_build_object('ticketId',p_ticket); END IF;
 payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||org,
  'type',typ,'subject',subject,'time',to_char(occurred AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'datacontenttype','application/json','data',data)::text;
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,ticket_id,payment_movement,body,pending_recipients)
 VALUES(ev,org,oc,oid,f,typ,p_ticket,occurrence,payload,recipients)
 ON CONFLICT(event_type,order_id,payment_movement) DO NOTHING;
END $$;
REVOKE ALL ON FUNCTION public.emit_admission_webhook_internal(bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: integration_webhooks/webhooks.sql
CREATE OR REPLACE FUNCTION public.webhook_delivery_internal(p_owner text,sid uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE s public.integration_webhook_subscriptions; d public.integration_webhook_deliveries; receipt public.integration_webhook_events;
 routed public.integration_webhook_deliveries; n timestamptz; payload text; v_state text; secrets jsonb; valid_scope boolean;
BEGIN
 SELECT * INTO s FROM public.integration_webhook_subscriptions WHERE id=sid AND owner=p_owner FOR NO KEY UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 n:=clock_timestamp();
 IF p_owner='grant' AND s.expires_at<=n THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 IF p_owner='occasion' THEN
  IF p_action='claim_typed' THEN
   IF s.state<>'active' OR NOT EXISTS(SELECT 1 FROM public.occasions o WHERE o.id=s.occasion AND o.organization=s.organization)
    OR EXISTS(SELECT 1 FROM public.integration_webhook_deliveries WHERE subscription=sid AND state='leased' AND lease_until>n) THEN RETURN '{}'; END IF;
   SELECT * INTO d FROM public.integration_webhook_deliveries WHERE subscription=sid
    AND ((state='pending' AND next_due<=n) OR (state='leased' AND lease_until<=n))
    ORDER BY next_due,id LIMIT 1 FOR UPDATE SKIP LOCKED;
   routed:=public.materialize_webhook_delivery_internal(s,n,true,d.next_due);
   IF routed.state='pending' THEN d:=routed; END IF;
   IF d.id IS NULL THEN
    RETURN CASE WHEN routed.id IS NULL THEN '{}'::jsonb ELSE '{"skipped":true}'::jsonb END;
   END IF;
  ELSE
   SELECT * INTO d FROM public.integration_webhook_deliveries WHERE id=(p_input->>'deliveryId')::uuid AND subscription=sid
    AND state='leased' AND lease=(p_input->>'lease')::uuid FOR UPDATE;
   IF NOT FOUND THEN
    RETURN CASE WHEN p_action='complete' THEN '{"completed":false}'::jsonb ELSE '{"authorized":false}'::jsonb END;
   END IF;
  END IF;
  IF p_action='complete' AND d.lease_until<=n THEN RETURN '{"completed":false}'; END IF;
  IF p_action='complete' THEN
   IF NOT d.lease_authorized OR s.state='deleted' THEN RETURN '{"completed":false}'; END IF;
   -- The worker sends a relative delay, so its clock cannot move a retry.
   p_input:=(p_input-'nextDue')||jsonb_build_object('nextDue',n+(p_input->>'retryInMs')::bigint*interval '1 millisecond');
  ELSE
   -- Every claimed candidate uses its turn, including one that cannot be sent.
   IF p_action='claim_typed' THEN UPDATE public.integration_webhook_subscriptions SET last_served_at=n WHERE id=sid; END IF;
   SELECT * INTO receipt FROM public.integration_webhook_events WHERE id=d.event;
   valid_scope:=receipt.occasion=s.occasion AND receipt.organization=s.organization AND (s.form IS NULL OR receipt.form=s.form)
    AND (receipt.event_type='net.festapp.webhook.test.v1' OR receipt.event_type=ANY(s.event_types))
    AND EXISTS(SELECT 1 FROM public.occasions o WHERE o.id=s.occasion AND o.organization=s.organization)
    AND (s.form IS NULL OR EXISTS(SELECT 1 FROM public.forms f WHERE f.id=s.form AND f.occasion=s.occasion))
    AND (receipt.ticket_id IS NULL OR EXISTS(SELECT 1 FROM eshop.tickets t JOIN eshop.order_product_ticket x ON x.ticket=t.id
     WHERE t.id=receipt.ticket_id AND t.occasion=receipt.occasion AND x."order"=receipt.order_id))
    AND (receipt.order_id IS NULL OR EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=receipt.order_id AND o.occasion=receipt.occasion AND o.form IS NOT DISTINCT FROM receipt.form));
   IF s.state='deleted' OR valid_scope IS DISTINCT FROM TRUE THEN
    UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL,lease_authorized=false,error_category='revoked' WHERE id=d.id;
    RETURN CASE WHEN p_action='claim_typed' THEN '{"skipped":true}'::jsonb ELSE '{"authorized":false}'::jsonb END;
   END IF;
   IF receipt.body IS NULL OR (receipt.event_type='net.festapp.order.created.v1' AND receipt.occasion_body IS NULL)
    OR receipt.created_at<=n-interval '7 days' OR d.first_attempt_at<=n-interval '72 hours'
    OR (d.attempts>=16 AND NOT d.lease_authorized) THEN
    UPDATE public.integration_webhook_deliveries SET state='exhausted',lease=NULL,lease_until=NULL,lease_authorized=false,error_category='expired' WHERE id=d.id;
    RETURN CASE WHEN p_action='claim_typed' THEN '{"skipped":true}'::jsonb ELSE '{"authorized":false}'::jsonb END;
   END IF;
   IF p_action='claim_typed' THEN
    BEGIN
     secrets:=public.event_webhook_vault_internal('read',s.vault_secret,NULL,NULL);
    EXCEPTION WHEN object_not_in_prerequisite_state THEN
     -- One unreadable destination must not stop delivery for other events.
     UPDATE public.integration_webhook_deliveries SET state='pending',lease=NULL,lease_until=NULL,lease_authorized=false,
      next_due=n+interval '5 minutes',error_category='destination' WHERE id=d.id;
     RETURN '{"skipped":true}';
    END;
    UPDATE public.integration_webhook_deliveries SET state='leased',lease=gen_random_uuid(),lease_until=n+interval '30 seconds',lease_authorized=false
     WHERE id=d.id RETURNING * INTO d;
    payload:=CASE receipt.event_type
     WHEN 'net.festapp.order.created.v1' THEN receipt.occasion_body
     WHEN 'net.festapp.order.payment_received.v1' THEN jsonb_set(receipt.body::jsonb,'{data,customer}','{"name":null,"surname":null,"email":null,"phone":null}')::text ELSE receipt.body END;
    RETURN jsonb_build_object('id',d.id,'eventId',d.event,'lease',d.lease,'version',s.version,'occasionId',s.occasion,
     'organizationId',s.organization,'url',secrets->>'url','destinationHost',s.destination_host,'body',payload);
   END IF;
   IF d.lease_until<=n OR s.state<>'active' OR s.version IS DISTINCT FROM (p_input->>'version')::integer THEN
    UPDATE public.integration_webhook_deliveries SET state='pending',lease=NULL,lease_until=NULL,lease_authorized=false,next_due=n WHERE id=d.id;
    RETURN '{"authorized":false}';
   END IF;
   IF NOT d.lease_authorized THEN
    UPDATE public.integration_webhook_deliveries SET attempts=attempts+1,first_attempt_at=coalesce(first_attempt_at,n),lease_authorized=true,
     lease_until=n+interval '30 seconds' WHERE id=d.id RETURNING * INTO d;
   END IF;
   secrets:=public.event_webhook_vault_internal('read',s.vault_secret,NULL,NULL);
   RETURN jsonb_build_object('authorized',true,'keys',(SELECT jsonb_agg(k) FROM jsonb_array_elements(secrets->'keys') k
    WHERE k->>'expiresAt' IS NULL OR (k->>'expiresAt')::timestamptz>n),'attempt',d.attempts,'firstAttemptAt',d.first_attempt_at,'now',n);
  END IF;
 END IF;
 IF p_action IN ('claim','claim_typed') THEN
   IF s.state<>'active' THEN RETURN '{}'::jsonb; END IF;
   IF EXISTS(SELECT 1 FROM public.integration_webhook_deliveries WHERE subscription=sid AND state='leased' AND lease_until>n) THEN RETURN '{}'::jsonb; END IF;
   SELECT q.* INTO d FROM public.integration_webhook_deliveries q
   WHERE q.subscription=sid AND ((q.state='pending' AND q.next_due<=n) OR (q.state='leased' AND q.lease_until<=n))
     AND (p_action='claim_typed' OR EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=q.event AND e.payment_movement=''))
   ORDER BY q.next_due,q.id LIMIT 1 FOR UPDATE OF q SKIP LOCKED;
   -- An unmaterialized receipt is eligible from capture time. Compare it
   -- with existing due work so later tests and retries cannot starve it.
   routed:=public.materialize_webhook_delivery_internal(s,n,p_action='claim_typed',d.next_due);
   IF routed.state='pending' THEN d:=routed; END IF;
   IF d.id IS NULL THEN RETURN '{}'; END IF;
   IF d.attempts>=16 OR d.first_attempt_at<=n-interval '72 hours' OR NOT EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=d.event AND e.body<>'' AND e.created_at>n-interval '7 days') THEN
     UPDATE public.integration_webhook_deliveries SET state='exhausted',lease=NULL,lease_until=NULL WHERE id=d.id;
     RETURN '{}'::jsonb;
   END IF;
   IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=d.event AND e.occasion=s.occasion AND e.organization=s.organization AND (s.form IS NULL OR e.form=s.form)
     AND (e.event_type='net.festapp.webhook.test.v1' OR e.event_type=ANY(s.event_types))
     AND (e.order_id IS NULL OR EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=e.order_id AND o.occasion=e.occasion AND o.form IS NOT DISTINCT FROM e.form))) THEN
     UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL WHERE id=d.id;
     RETURN '{}'::jsonb;
   END IF;
   UPDATE public.integration_webhook_deliveries SET state='leased',lease=gen_random_uuid(),lease_until=n+interval '30 seconds',
     attempts=attempts+1,first_attempt_at=coalesce(first_attempt_at,n) WHERE id=d.id RETURNING * INTO d;
   SELECT body INTO payload FROM public.integration_webhook_events WHERE id=d.event;
   RETURN jsonb_build_object('id',d.id,'eventId',d.event,'lease',d.lease,'attempt',d.attempts,'firstAttemptAt',d.first_attempt_at,'body',payload,'version',s.version);
 ELSIF p_action='authorize' THEN
   IF s.state<>'active' OR s.version IS DISTINCT FROM (p_input->>'expectedVersion')::integer THEN RAISE insufficient_privilege USING MESSAGE='dispatch binding changed'; END IF;
   IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries q JOIN public.integration_webhook_events e ON e.id=q.event
     WHERE q.id=(p_input->>'deliveryId')::uuid AND q.subscription=sid AND q.lease=(p_input->>'lease')::uuid AND q.state='leased' AND q.lease_until>n
     AND e.body<>'' AND e.created_at>n-interval '7 days' AND e.occasion=s.occasion AND e.organization=s.organization AND (s.form IS NULL OR e.form=s.form)
     AND (e.event_type='net.festapp.webhook.test.v1' OR e.event_type=ANY(s.event_types))
     AND (e.order_id IS NULL OR EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=e.order_id AND o.occasion=e.occasion AND o.form IS NOT DISTINCT FROM e.form))) THEN
     RAISE insufficient_privilege USING MESSAGE='dispatch lease expired'; END IF;
   RETURN jsonb_build_object('authorized',true);
 ELSIF p_action='complete' THEN
   v_state:=p_input->>'state';
   IF v_state IS NULL OR v_state NOT IN ('succeeded','pending','exhausted','blocked') OR (p_input->>'httpStatus')::integer NOT BETWEEN 200 AND 599
      OR (p_input->>'errorCategory') IS NOT NULL AND p_input->>'errorCategory' NOT IN ('network','timeout','destination','http','revoked') THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid completion'; END IF;
   IF v_state='pending' AND ((p_input->>'nextDue')::timestamptz IS NULL OR (p_input->>'nextDue')::timestamptz<n OR (p_input->>'nextDue')::timestamptz>n+interval '72 hours') THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid retry deadline'; END IF;
   UPDATE public.integration_webhook_deliveries x SET state=v_state,lease=NULL,lease_until=NULL,
     next_due=coalesce((p_input->>'nextDue')::timestamptz,n),http_status=(p_input->>'httpStatus')::integer,error_category=p_input->>'errorCategory',
     history=(SELECT coalesce(jsonb_agg(value ORDER BY ord),'[]') FROM jsonb_array_elements(x.history||jsonb_build_array(jsonb_build_object('at',n,'series',x.series,'attempt',x.attempts,'status',p_input->'httpStatus','error',p_input->'errorCategory'))) WITH ORDINALITY v(value,ord) WHERE ord>jsonb_array_length(x.history)-14)
   WHERE x.id=(p_input->>'deliveryId')::uuid AND x.subscription=sid AND x.state='leased' AND x.lease=(p_input->>'lease')::uuid AND x.lease_until>n;
   IF NOT FOUND THEN RETURN jsonb_build_object('completed',false); END IF;
   IF (p_input->>'httpStatus')::integer=410 THEN
    UPDATE public.integration_webhook_subscriptions SET state='disabled',version=version+1 WHERE id=sid;
    IF p_owner='occasion' THEN
     INSERT INTO public.integration_webhook_audit(occasion,subscription,action) VALUES(s.occasion,sid,'disabled_by_receiver');
    END IF;
   END IF;
   RETURN jsonb_build_object('completed',true);

 END IF;
 RETURN '{}';
END $$;
REVOKE ALL ON FUNCTION public.webhook_delivery_internal(text,uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: integration_webhooks/event_webhook_admin.sql
CREATE OR REPLACE FUNCTION public.event_webhook_ready_internal()
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT cardinality(public.event_webhook_supported_types_internal())>0;
$$;
CREATE OR REPLACE FUNCTION public.event_webhook_order_created_ready_internal()
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT 'net.festapp.order.created.v1'=ANY(public.event_webhook_supported_types_internal());
$$;
CREATE OR REPLACE FUNCTION public.event_webhook_dto_internal(p_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',s.id,'label',s.label,'destinationHost',s.destination_host,'formId',s.form,'formTitle',CASE WHEN f.id IS NOT NULL THEN coalesce(nullif(trim(f.title),''),'#'||f.id) END,
  'deliveryReady',s.event_types <@ public.event_webhook_supported_types_internal(),
  'eventTypes',s.event_types,'state',s.state,'version',s.version,'createdAt',s.created_at,
  'previousKeyExpiresAt',(SELECT a.detail->'previousKeyExpiresAt' FROM public.integration_webhook_audit a
    WHERE a.occasion=s.occasion AND a.subscription=s.id AND a.action='secret_rotated'
     AND (a.detail->>'previousKeyExpiresAt')::timestamptz>statement_timestamp() ORDER BY a.at DESC,a.id DESC LIMIT 1),
  'queued',(SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=s.id AND state IN ('pending','leased'))+public.event_webhook_queued_internal(s.id),
  'succeeded',(SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=s.id AND state='succeeded' AND created_at>statement_timestamp()-interval '30 days'),
  'failed',(SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=s.id AND state IN ('blocked','exhausted') AND created_at>statement_timestamp()-interval '30 days'),
  'lastAttemptAt',last_attempt.at,'lastStatus',last_attempt.status,'lastError',last_attempt.error)
 FROM public.integration_webhook_subscriptions s LEFT JOIN public.forms f ON f.id=s.form
 LEFT JOIN LATERAL (SELECT h->>'at' AS at,h->'status' AS status,h->'error' AS error FROM public.integration_webhook_deliveries d,
   LATERAL jsonb_array_elements(d.history) h WHERE d.subscription=s.id ORDER BY (h->>'at')::timestamptz DESC LIMIT 1) last_attempt ON true
 WHERE s.id=p_id AND s.owner='occasion';
$$;
CREATE OR REPLACE FUNCTION public.get_event_webhooks(p_occasion bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 IF public.can_manage_event_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 RETURN jsonb_build_object('ready',public.event_webhook_ready_internal(),'limit',10,
  'eventCatalog',public.event_webhook_catalog_internal(),
  'supportedEventTypes',public.event_webhook_supported_types_internal(),
  'forms',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'title',coalesce(nullif(trim(title),''),'#'||id)) ORDER BY id),'[]') FROM public.forms WHERE occasion=p_occasion),
  'webhooks',(SELECT coalesce(jsonb_agg(public.event_webhook_dto_internal(id) ORDER BY created_at,id),'[]')
   FROM public.integration_webhook_subscriptions WHERE owner='occasion' AND occasion=p_occasion AND organization=(SELECT organization FROM public.occasions WHERE id=p_occasion) AND state<>'deleted'));
END $$;
CREATE OR REPLACE FUNCTION public.event_webhook_command_internal(p_occasion bigint,p_command uuid,p_id uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE s public.integration_webhook_subscriptions; receipt public.integration_webhook_audit; org bigint; form_id bigint;
 event_types text[]; selected_types jsonb; n timestamptz; h text; result jsonb; secret text; value jsonb; vault_id uuid; host text; ev uuid; delivery_id uuid; overlap timestamptz;
BEGIN
 IF public.can_manage_event_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('created','paused','resumed','secret_rotated','tested','deleted') THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook command'; END IF;
 IF p_command IS NULL OR p_id IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='webhook command identity required'; END IF;
 -- Match event settings and form deletion: form, occasion, then subscription.
 IF p_action='created' THEN form_id:=(p_input->>'form')::bigint;
 ELSE SELECT form INTO form_id FROM public.integration_webhook_subscriptions WHERE id=p_id AND owner='occasion' AND occasion=p_occasion; END IF;
 IF form_id IS NOT NULL THEN
  PERFORM 1 FROM public.forms WHERE id=form_id AND occasion=p_occasion FOR KEY SHARE;
  IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='webhook form unavailable'; END IF;
 END IF;
 SELECT organization INTO org FROM public.occasions WHERE id=p_occasion FOR KEY SHARE;
 IF NOT FOUND THEN RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 IF p_action IN ('created','tested') THEN PERFORM pg_advisory_xact_lock(hashtextextended('event-webhooks:'||p_occasion,0)); END IF;
 SELECT * INTO s FROM public.integration_webhook_subscriptions WHERE id=p_id AND owner='occasion' AND occasion=p_occasion FOR NO KEY UPDATE;
 IF public.can_manage_event_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 IF s.id IS NOT NULL AND s.organization<>org THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 n:=clock_timestamp();
 h:=encode(extensions.digest(convert_to(jsonb_build_array(p_action,p_id,p_input)::text,'UTF8'),'sha256'),'hex');
 SELECT * INTO receipt FROM public.integration_webhook_audit WHERE occasion=p_occasion AND command=p_command;
 IF FOUND THEN
  IF receipt.actor IS DISTINCT FROM auth.uid() OR receipt.action<>p_action OR receipt.subscription<>p_id OR receipt.detail->>'hash'<>h THEN
   RAISE invalid_parameter_value USING MESSAGE='webhook command changed'; END IF;
  IF p_action='deleted' THEN RETURN '{"deleted":true,"replayed":true}'; END IF;
  IF s.id IS NULL OR s.state='deleted' THEN RAISE invalid_parameter_value USING MESSAGE='webhook command expired'; END IF;
  IF p_action IN ('created','secret_rotated') THEN
   IF s.version IS DISTINCT FROM (receipt.detail->>'version')::integer OR receipt.at<=n-interval '15 minutes' THEN
    RAISE invalid_parameter_value USING MESSAGE='webhook command expired'; END IF;
   value:=public.event_webhook_vault_internal('read',s.vault_secret,NULL,NULL);
   RETURN jsonb_build_object('webhook',public.event_webhook_dto_internal(s.id),'signingSecret',value#>>'{keys,0,key}','replayed',true);
  END IF;
  IF p_action='tested' THEN RETURN jsonb_build_object('deliveryId',receipt.detail->'deliveryId','replayed',true); END IF;
  RETURN jsonb_build_object('webhook',public.event_webhook_dto_internal(s.id),'replayed',true);
 END IF;
 IF p_action='created' THEN
  IF s.id IS NOT NULL OR EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE id=p_id) THEN RAISE invalid_parameter_value USING MESSAGE='webhook identity reused'; END IF;
  IF NOT public.event_webhook_ready_internal() THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='webhook delivery unavailable'; END IF;
  IF p_input->>'label' IS NULL OR length(trim(p_input->>'label')) NOT BETWEEN 1 AND 100 OR p_input->>'label' ~ '[[:cntrl:]]' THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid webhook label'; END IF;
  selected_types:=coalesce(p_input->'eventTypes','["net.festapp.order.payment_received.v1"]'::jsonb);
  IF jsonb_typeof(selected_types) IS DISTINCT FROM 'array' THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid webhook event types'; END IF;
  event_types:=ARRAY(SELECT jsonb_array_elements_text(selected_types));
  IF cardinality(event_types)=0 OR NOT event_types <@ public.event_webhook_types_internal()
   OR (SELECT count(DISTINCT v) FROM unnest(event_types) v)<>cardinality(event_types) THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid webhook event types'; END IF;
  IF NOT event_types <@ public.event_webhook_supported_types_internal() THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='webhook delivery unavailable'; END IF;
  host:=public.event_webhook_url_host_internal(p_input->>'url');
  IF (SELECT count(*) FROM public.integration_webhook_subscriptions WHERE owner='occasion' AND occasion=p_occasion AND state<>'deleted')>=10 THEN
   RAISE program_limit_exceeded USING MESSAGE='webhook capacity exhausted'; END IF;
  secret:='whsec_'||encode(extensions.gen_random_bytes(32),'base64');
  value:=jsonb_build_object('url',p_input->>'url','keys',jsonb_build_array(jsonb_build_object('key',secret)));
  vault_id:=gen_random_uuid();
  INSERT INTO public.integration_webhook_subscriptions(id,owner,organization,occasion,form,event_types,label,destination_host,vault_secret)
  VALUES(p_id,'occasion',org,p_occasion,form_id,event_types,trim(p_input->>'label'),host,vault_id);
  vault_id:=(public.event_webhook_vault_internal('write',NULL,value,'event_webhook:'||p_id)#>>'{}')::uuid;
  UPDATE public.integration_webhook_subscriptions SET vault_secret=vault_id WHERE id=p_id RETURNING * INTO s;
 ELSE
  IF s.id IS NULL OR s.organization<>org THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
  IF s.state='deleted' OR (p_action<>'tested' AND s.version IS DISTINCT FROM (p_input->>'version')::integer) THEN
   RAISE EXCEPTION USING ERRCODE='PT409',MESSAGE='webhook version changed'; END IF;
  IF p_action IN ('paused','resumed') THEN
   UPDATE public.integration_webhook_subscriptions SET state=CASE WHEN p_action='paused' THEN 'paused' ELSE 'active' END,version=version+1 WHERE id=p_id RETURNING * INTO s;
  ELSIF p_action='secret_rotated' THEN
   value:=public.event_webhook_vault_internal('read',s.vault_secret,NULL,NULL);
   IF (value#>>'{keys,1,expiresAt}')::timestamptz>n THEN RAISE EXCEPTION USING ERRCODE='PT409',MESSAGE='webhook secret rotation in progress'; END IF;
   secret:='whsec_'||encode(extensions.gen_random_bytes(32),'base64'); overlap:=n+interval '1 hour';
   value:=jsonb_set(value,'{keys}',jsonb_build_array(jsonb_build_object('key',secret),jsonb_build_object('key',value#>>'{keys,0,key}','expiresAt',overlap)));
   PERFORM public.event_webhook_vault_internal('write',s.vault_secret,value,NULL);
   UPDATE public.integration_webhook_subscriptions SET version=version+1 WHERE id=p_id RETURNING * INTO s;
  ELSIF p_action='deleted' THEN
   vault_id:=s.vault_secret;
   UPDATE public.integration_webhook_subscriptions SET state='deleted',expires_at=n,vault_secret=NULL,version=version+1 WHERE id=p_id RETURNING * INTO s;
   UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL,lease_authorized=false WHERE subscription=p_id AND state IN ('pending','leased');
   PERFORM public.event_webhook_vault_internal('delete',vault_id,NULL,NULL);
  ELSIF p_action='tested' THEN
   IF NOT s.event_types <@ public.event_webhook_supported_types_internal() THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='webhook delivery unavailable'; END IF;
   IF s.state<>'active' THEN RAISE EXCEPTION USING ERRCODE='PT409',MESSAGE='webhook subscription inactive'; END IF;
   IF EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_events e ON e.id=d.event
     WHERE d.subscription=p_id AND e.event_type='net.festapp.webhook.test.v1' AND d.state IN ('pending','leased'))
    OR (SELECT count(*) FROM public.integration_webhook_audit WHERE occasion=p_occasion AND subscription=p_id AND action='tested' AND at>n-interval '1 hour')>=10
    OR (SELECT count(*) FROM public.integration_webhook_audit WHERE occasion=p_occasion AND action='tested' AND at>n-interval '1 hour')>=100 THEN
    RAISE program_limit_exceeded USING MESSAGE='webhook test capacity exhausted'; END IF;
   ev:=gen_random_uuid();
   INSERT INTO public.integration_webhook_events(id,organization,occasion,form,event_type,body)
   VALUES(ev,org,p_occasion,s.form,'net.festapp.webhook.test.v1',jsonb_build_object('specversion','1.0','id',ev,
    'source','https://api.festapp.net/integrations/organizations/'||org,'type','net.festapp.webhook.test.v1','subject','webhooks/test',
    'time',to_char(n AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'datacontenttype','application/json',
    'data',jsonb_build_object('test',true,'occasionId',p_occasion))::text);
   INSERT INTO public.integration_webhook_deliveries(subscription,event) VALUES(p_id,ev) RETURNING id INTO delivery_id;
  ELSE RAISE invalid_parameter_value USING MESSAGE='invalid webhook command'; END IF;
 END IF;
 -- Keep an event-scoped reference through account erasure without retaining the name.
 INSERT INTO public.integration_webhook_audit(occasion,subscription,actor,actor_reference,action,command,detail)
 VALUES(p_occasion,p_id,auth.uid(),encode(extensions.digest(convert_to(jsonb_build_array('event-webhook-audit',p_occasion,auth.uid())::text,'UTF8'),'sha256'),'hex'),
  p_action,p_command,jsonb_strip_nulls(jsonb_build_object('hash',h,'version',s.version,'deliveryId',delivery_id,'previousKeyExpiresAt',overlap)));
 IF p_action='deleted' THEN RETURN '{"deleted":true,"replayed":false}'; END IF;
 IF p_action='tested' THEN RETURN jsonb_build_object('deliveryId',delivery_id,'replayed',false); END IF;
 result:=jsonb_build_object('webhook',public.event_webhook_dto_internal(p_id),'replayed',false);
 IF secret IS NOT NULL THEN result:=result||jsonb_build_object('signingSecret',secret); END IF;
 RETURN result;
EXCEPTION WHEN unique_violation THEN RAISE invalid_parameter_value USING MESSAGE='webhook command changed';
END $$;
CREATE OR REPLACE FUNCTION public.get_event_webhook_activity(p_occasion bigint,p_id uuid,p_before jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE rows jsonb; cursor jsonb;
BEGIN
 IF public.can_manage_event_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE id=p_id AND owner='occasion' AND occasion=p_occasion AND organization=(SELECT organization FROM public.occasions WHERE id=p_occasion) AND state<>'deleted') THEN
  RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 IF p_before IS NOT NULL AND (jsonb_typeof(p_before) IS DISTINCT FROM 'object' OR p_before->>'createdAt' IS NULL OR p_before->>'id' IS NULL) THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid webhook activity cursor'; END IF;
 WITH page AS MATERIALIZED(SELECT d.*,e.order_id,e.event_type FROM public.integration_webhook_deliveries d
  JOIN public.integration_webhook_events e ON e.id=d.event WHERE d.subscription=p_id
   AND (p_before IS NULL OR (d.created_at,d.id)<((p_before->>'createdAt')::timestamptz,(p_before->>'id')::uuid))
  ORDER BY d.created_at DESC,d.id DESC LIMIT 26), visible AS(SELECT * FROM page ORDER BY created_at DESC,id DESC LIMIT 25)
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'type',CASE event_type WHEN 'net.festapp.webhook.test.v1' THEN 'test'
  WHEN 'net.festapp.order.created.v1' THEN 'orderCreated' WHEN 'net.festapp.order.payment_received.v1' THEN 'payment' ELSE event_type END,
  'eventType',event_type,
  'orderId',order_id,'state',state,'attempts',attempts,'httpStatus',http_status,'error',error_category,'createdAt',created_at,
  'nextDue',CASE WHEN state='pending' THEN next_due END,'history',(SELECT coalesce(jsonb_agg(h-'series'),'[]') FROM jsonb_array_elements(history) h))
  ORDER BY created_at DESC,id DESC),'[]'),
  CASE WHEN (SELECT count(*) FROM page)>25 THEN (SELECT jsonb_build_object('createdAt',created_at,'id',id) FROM visible ORDER BY created_at,id LIMIT 1) END
 INTO rows,cursor FROM visible;
 RETURN jsonb_build_object('queuedWithoutDelivery',public.event_webhook_queued_internal(p_id),'deliveries',rows,'next',cursor,
  'changes',CASE WHEN p_before IS NOT NULL THEN '[]'::jsonb ELSE (SELECT coalesce(jsonb_agg(jsonb_build_object('action',action,'at',at,'actorName',actor_name,'actorReference',left(actor_reference,16)) ORDER BY at DESC,id DESC),'[]')
   FROM (SELECT a.*,nullif(trim(concat_ws(' ',u.name,u.surname)),'') actor_name FROM public.integration_webhook_audit a
    LEFT JOIN public.user_info u ON u.id=a.actor WHERE a.occasion=p_occasion AND a.subscription=p_id ORDER BY a.at DESC,a.id DESC LIMIT 20) changes) END);
EXCEPTION WHEN data_exception THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook activity cursor';
END $$;
REVOKE ALL ON FUNCTION public.event_webhook_ready_internal() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.event_webhook_order_created_ready_internal() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.event_webhook_dto_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.get_event_webhooks(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_event_webhooks(bigint) TO authenticated;
REVOKE ALL ON FUNCTION public.event_webhook_command_internal(bigint,uuid,uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.get_event_webhook_activity(bigint,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_event_webhook_activity(bigint,uuid,jsonb) TO authenticated;

-- SOURCE: integration_webhooks/event_webhook_worker.sql
CREATE OR REPLACE FUNCTION public.event_webhook_worker_v1(p_key text,p_action text,p_input jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE worker uuid; s public.integration_webhook_subscriptions; n timestamptz:=clock_timestamp();
 supported text[]; advertised boolean:=p_action='claim' AND jsonb_typeof(p_input->'eventTypes')='array';
 supports_order_created boolean:=p_action='claim' AND coalesce(p_input->'orderCreated'='true'::jsonb,false);
BEGIN
 SELECT key_id INTO worker FROM public.event_webhook_worker_keys
 WHERE p_key ~ '^[A-Za-z0-9_-]{43}$' AND key_hash=encode(extensions.digest(convert_to(p_key,'UTF8'),'sha256'),'hex') AND revoked_at IS NULL;
 IF worker IS NULL THEN RAISE insufficient_privilege USING MESSAGE='webhook worker unavailable'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('claim','authorize','complete') OR jsonb_typeof(p_input) IS DISTINCT FROM 'object'
  OR octet_length(p_input::text)>4096 THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook worker operation'; END IF;
 IF advertised THEN
  supported:=ARRAY(SELECT t FROM unnest(public.event_webhook_types_internal()) t WHERE p_input->'eventTypes' ? t);
  supports_order_created:='net.festapp.order.created.v1'=ANY(supported);
 ELSIF supports_order_created THEN
  supported:=ARRAY['net.festapp.order.payment_received.v1','net.festapp.order.created.v1'];
 ELSE
  supported:=ARRAY['net.festapp.order.payment_received.v1'];
 END IF;
 WITH heartbeat AS (SELECT key_id FROM public.event_webhook_worker_keys WHERE key_id=worker AND revoked_at IS NULL
  AND (last_seen_at IS NULL OR last_seen_at<n-interval '60 seconds'
   OR (advertised AND (advertised_types IS DISTINCT FROM supported OR advertised_at IS NULL OR advertised_at<n-interval '60 seconds'))
   OR (supports_order_created AND (order_created_seen_at IS NULL OR order_created_seen_at<n-interval '60 seconds')))
  FOR UPDATE SKIP LOCKED)
 UPDATE public.event_webhook_worker_keys k SET last_seen_at=n,
  advertised_types=CASE WHEN advertised THEN supported ELSE k.advertised_types END,
  advertised_at=CASE WHEN advertised THEN n ELSE k.advertised_at END,
  order_created_seen_at=CASE WHEN supports_order_created THEN n ELSE k.order_created_seen_at END
 FROM heartbeat h WHERE k.key_id=h.key_id;
 IF p_action='claim' THEN
  SELECT x.* INTO s FROM public.integration_webhook_subscriptions x
  WHERE x.owner='occasion' AND x.state='active'
   AND x.event_types <@ supported
   AND EXISTS(SELECT 1 FROM public.occasions o WHERE o.id=x.occasion AND o.organization=x.organization)
   AND NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d WHERE d.subscription=x.id AND d.state='leased' AND d.lease_until>n)
   AND (EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d WHERE d.subscription=x.id
     AND ((d.state='pending' AND d.next_due<=n) OR (d.state='leased' AND d.lease_until<=n)))
    OR EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.pending_recipients @> ARRAY[coalesce(x.route_key,x.id)]
     AND e.body IS NOT NULL AND e.created_at>n-interval '7 days' AND e.organization=x.organization AND e.occasion=x.occasion
     AND (x.form IS NULL OR e.form=x.form)))
  ORDER BY x.last_served_at NULLS FIRST,x.id LIMIT 1 FOR NO KEY UPDATE OF x SKIP LOCKED;
  IF NOT FOUND THEN RETURN '{}'; END IF;
  RETURN public.webhook_delivery_internal('occasion',s.id,'claim_typed',p_input);
 END IF;
 SELECT x.* INTO s FROM public.integration_webhook_subscriptions x JOIN public.integration_webhook_deliveries d ON d.subscription=x.id
  WHERE x.owner='occasion' AND d.id=(p_input->>'deliveryId')::uuid;
 IF NOT FOUND THEN RETURN CASE WHEN p_action='complete' THEN '{"completed":false}'::jsonb ELSE '{"authorized":false}'::jsonb END; END IF;
 -- Match event settings and form deletion: form, occasion (audit FK), subscription.
 IF s.form IS NOT NULL THEN PERFORM 1 FROM public.forms WHERE id=s.form FOR KEY SHARE; END IF;
 PERFORM 1 FROM public.occasions WHERE id=s.occasion FOR KEY SHARE;
 IF NOT FOUND THEN RETURN CASE WHEN p_action='complete' THEN '{"completed":false}'::jsonb ELSE '{"authorized":false}'::jsonb END; END IF;
 RETURN public.webhook_delivery_internal('occasion',s.id,p_action,p_input);
EXCEPTION WHEN data_exception THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook worker operation';
END $$;
REVOKE ALL ON FUNCTION public.event_webhook_worker_v1(text,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.event_webhook_worker_v1(text,text,jsonb) TO anon,authenticated;

-- SOURCE: eshop_orders/update_order_and_tickets_to_storno.sql
CREATE OR REPLACE FUNCTION public.cancel_order_domain_internal_v1(order_id BIGINT,p_notify boolean)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
    ticket_ids BIGINT[];
    updated_order_data jsonb;
    v_order eshop.orders;
    v_occasion public.occasions;
    v_notice jsonb;
BEGIN
    PERFORM public.lock_blueprint_scope_internal(ARRAY[(SELECT occasion FROM eshop.orders WHERE id=order_id)]);
    PERFORM public.lock_order_capacity_scope_internal(ARRAY[order_id]);
    SELECT * INTO v_order FROM eshop.orders WHERE id=order_id FOR UPDATE;
    IF v_order.id IS NULL THEN RAISE EXCEPTION 'Order not found'; END IF;
    IF v_order.state='storno' THEN RETURN; END IF;
    IF NOT (p_notify IS FALSE AND EXISTS(SELECT 1 FROM public.email_messages m
     WHERE m.order_id=v_order.id AND m.data->>'fakturoid_pending'='true' AND m.last_error='fakturoid_aborted')) THEN
      PERFORM public.assert_cancellation_settlement_internal(order_id,public.cancellation_active_tickets_internal(order_id));
    END IF;
    PERFORM public.check_order_is_mutable(order_id);
    -- Card finances and admission are resolved by provider facts and the
    -- audited refund decision, never by resetting an order's original price.
    IF EXISTS(SELECT 1 FROM eshop.payment_info pi
      WHERE pi.id=v_order.payment_info AND public.payment_method_is_online_internal(pi.payment_method)) THEN
        RAISE EXCEPTION 'STRIPE_USE_REFUND_ADMISSION_DECISION';
    END IF;
    PERFORM public.cancel_order_email_intents(order_id);
    -- Retrieve all ticket ids associated with the order
    SELECT ARRAY_AGG(t.id) INTO ticket_ids
    FROM eshop.tickets t
    JOIN eshop.order_product_ticket opt ON opt.ticket = t.id
    WHERE opt."order" = order_id;

    -- Check if the order exists and has associated tickets
    IF ticket_ids IS NULL THEN
        -- This is not an error, just an order with no tickets yet.
        -- But we can still storno the order itself.
        RAISE NOTICE 'No tickets found for order %, proceeding to storno order shell.', order_id;
    END IF;

    -- Call the helper to storno all tickets and their relations
    -- The helper function gracefully handles an empty/NULL array
    PERFORM internal_storno_tickets_221(ticket_ids);

    -- Set the order state to 'storno', price to 0, and update the data field
    UPDATE eshop.orders
    SET state = 'storno',
        price = 0,
        data = COALESCE(data, '{}'::jsonb) || jsonb_build_object('tickets', '[]'::jsonb),
        updated_at = NOW()
    WHERE id = order_id
    RETURNING data INTO updated_order_data;
    PERFORM public.notification_center_order_state_internal(order_id);
    PERFORM public.emit_admission_webhook_internal(order_id,NULL);

    -- Finish the original email recovery task in the same cancellation transaction.
    -- Keep provider messages and delivery history intact.
    UPDATE public.notification_center_events e SET status='recovered'
    FROM public.email_messages m
    WHERE m.order_id=v_order.id AND m.occasion=v_order.occasion
      AND m.message_kind<>'order_storno' AND e.organization=m.organization
      AND e.kind='email_problem' AND e.source_key='email:'||m.message_id;


    -- Save the change to orders_history by inserting the updated order row
    INSERT INTO eshop.orders_history (
        "order",
        state,
        price,
        data,
        created_at
    )
    VALUES (
        order_id,
        'storno',
        0,
        updated_order_data,
        NOW()
    );

    -- The full transition owns the durable automatic commitment for every caller.
    SELECT * INTO v_occasion FROM public.occasions WHERE id=v_order.occasion;
    IF p_notify AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_cases c
      WHERE c.order_id=v_order.id AND c.admission_xid=pg_current_xact_id_if_assigned())
      AND position('@' in v_order.data->>'email')>0
      AND length(v_order.data->>'email')<=320 THEN
      v_notice:=public.enqueue_order_email('TICKET_ORDER_STORNO',
        jsonb_build_object('order_id',order_id),v_occasion.organization,
        v_occasion.id,v_occasion.unit);
    END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.cancel_order_domain_internal_v1(bigint,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: payment_providers/effects.sql
CREATE OR REPLACE FUNCTION public.cancel_online_order_admission_internal(p_order bigint,p_state text)
RETURNS bigint[] LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; cancelled bigint[];
BEGIN
 IF p_state IS NULL OR p_state NOT IN ('storno','expired') THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid admission cancellation state'; END IF;
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[p_order]);
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order FOR UPDATE;
 IF NOT EXISTS(SELECT 1 FROM eshop.payment_info pi WHERE pi.id=o.payment_info
  AND public.payment_method_is_online_internal(pi.payment_method)) THEN
  RAISE EXCEPTION 'ONLINE_ADMISSION_SOURCE_REQUIRED'; END IF;
 IF o.state=p_state THEN RETURN '{}'::bigint[]; END IF;
 SELECT array_agg(t.id ORDER BY t.id) INTO cancelled FROM public.get_order_tickets_internal(o.id) t
 WHERE coalesce(t.state,'') NOT IN ('used','storno');
 PERFORM public.internal_storno_tickets_221(cancelled);
 UPDATE eshop.orders SET state=p_state,email_payment_version=email_payment_version+1,
  updated_at=clock_timestamp() WHERE id=o.id;
 PERFORM public.cancel_order_email_intents(o.id);
 IF p_state='storno' THEN PERFORM public.emit_admission_webhook_internal(o.id,NULL); END IF;
 RETURN coalesce(cancelled,'{}');
END $$;
REVOKE ALL ON FUNCTION public.cancel_online_order_admission_internal(bigint,text)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: scanning/admission.sql
CREATE OR REPLACE FUNCTION public.scanner_admit_ticket_internal(p_ticket bigint)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.check_ticket_is_mutable(p_ticket);
 IF NOT public.provider_ticket_admission_allowed_internal(p_ticket) THEN RAISE EXCEPTION 'stripe_admission_hold'; END IF;
 IF EXISTS(SELECT 1 FROM eshop.tickets WHERE id=p_ticket AND state='used') THEN RAISE EXCEPTION 'already_used'; END IF;
 UPDATE eshop.tickets SET state='used',updated_at=clock_timestamp() WHERE id=p_ticket;
 PERFORM public.enqueue_ticket_wallet_internal(ARRAY[p_ticket]);
 PERFORM public.emit_admission_webhook_internal(NULL,p_ticket);
END $$;
