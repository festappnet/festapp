-- Store new incoming payment facts and defer typed delivery to the authorized worker.
-- Retry activation if an existing checkout, worker or retention transaction owns these tables.
LOCK TABLE public.integration_webhook_subscriptions,public.integration_webhook_events,public.integration_webhook_deliveries,public.integration_webhook_commands IN ACCESS EXCLUSIVE MODE NOWAIT;

-- SOURCE: integration_webhooks/webhooks.sql
-- Durable routing and transactional fanout. Secrets remain in the integration
-- runtime's encrypted credential owner, never in these tables.
CREATE TABLE IF NOT EXISTS public.integration_webhook_subscriptions (
 id uuid PRIMARY KEY, actor uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
 organization bigint NOT NULL, occasion bigint NOT NULL REFERENCES public.occasions(id) ON DELETE CASCADE,
 unit bigint, form bigint REFERENCES public.forms(id) ON DELETE CASCADE,
 binding text NOT NULL CHECK(binding ~ '^[a-f0-9]{64}$'),
 expires_at timestamptz NOT NULL, state text NOT NULL DEFAULT 'active' CHECK(state IN ('active','paused','deleted','disabled')),
 version integer NOT NULL DEFAULT 1, created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE IF NOT EXISTS public.integration_webhook_events (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization bigint NOT NULL,
 occasion bigint NOT NULL REFERENCES public.occasions(id) ON DELETE CASCADE,
 order_id bigint REFERENCES eshop.orders(id) ON DELETE CASCADE,
 form bigint REFERENCES public.forms(id) ON DELETE CASCADE,
 event_type text NOT NULL, body text, created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 UNIQUE(event_type,order_id), CHECK(body IS NULL OR octet_length(body)<=262144)
);
-- Existing subscriptions are deliberately not opted into payment events.
ALTER TABLE public.integration_webhook_subscriptions ADD COLUMN IF NOT EXISTS event_types text[] NOT NULL
 DEFAULT ARRAY['net.festapp.order.created.v1'];
DO $$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.integration_webhook_subscriptions'::regclass AND conname='integration_webhook_selected_types') THEN
  ALTER TABLE public.integration_webhook_subscriptions ADD CONSTRAINT integration_webhook_selected_types CHECK(
   cardinality(event_types)>0 AND array_position(event_types,NULL) IS NULL
   AND event_types <@ ARRAY['net.festapp.order.created.v1','net.festapp.order.payment_received.v1']::text[]);
 END IF;
END $$;
ALTER TABLE public.integration_webhook_events ADD COLUMN IF NOT EXISTS payment_movement text NOT NULL DEFAULT '';
ALTER TABLE public.integration_webhook_events ADD COLUMN IF NOT EXISTS payment_recipients uuid[];
CREATE INDEX IF NOT EXISTS integration_webhook_payment_recipients
 ON public.integration_webhook_events USING gin(payment_recipients)
 WHERE body IS NOT NULL AND payment_recipients IS NOT NULL;
ALTER TABLE public.integration_webhook_events DROP CONSTRAINT IF EXISTS integration_webhook_events_event_type_order_id_key;
DO $$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.integration_webhook_events'::regclass AND conname='integration_webhook_event_movement_key') THEN
  ALTER TABLE public.integration_webhook_events ADD CONSTRAINT integration_webhook_event_movement_key UNIQUE(event_type,order_id,payment_movement);
 END IF;
END $$;
CREATE TABLE IF NOT EXISTS public.integration_webhook_deliveries (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), subscription uuid NOT NULL REFERENCES public.integration_webhook_subscriptions(id) ON DELETE CASCADE,
 event uuid NOT NULL REFERENCES public.integration_webhook_events(id) ON DELETE CASCADE,
 state text NOT NULL DEFAULT 'pending' CHECK(state IN ('pending','leased','succeeded','exhausted','blocked')),
 attempts integer NOT NULL DEFAULT 0, series integer NOT NULL DEFAULT 1,
 first_attempt_at timestamptz, next_due timestamptz NOT NULL DEFAULT clock_timestamp(),
 lease uuid, lease_until timestamptz, http_status integer, error_category text,
 history jsonb NOT NULL DEFAULT '[]', created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 UNIQUE(subscription,event)
);
CREATE TABLE IF NOT EXISTS public.integration_webhook_commands (
 id uuid NOT NULL, binding text NOT NULL, actor uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
 request_hash text NOT NULL, response jsonb NOT NULL, expires_at timestamptz NOT NULL,
 PRIMARY KEY(actor,binding,id)
);
CREATE INDEX IF NOT EXISTS integration_webhook_routes ON public.integration_webhook_subscriptions(occasion,form) WHERE state='active';
CREATE INDEX IF NOT EXISTS integration_webhook_due ON public.integration_webhook_deliveries(subscription,next_due) WHERE state IN ('pending','leased');
CREATE INDEX IF NOT EXISTS integration_webhook_owner ON public.integration_webhook_subscriptions(actor,binding,occasion);
CREATE INDEX IF NOT EXISTS integration_webhook_organization ON public.integration_webhook_subscriptions(organization);
CREATE INDEX IF NOT EXISTS integration_webhook_retention ON public.integration_webhook_events(created_at) WHERE body IS NOT NULL;
ALTER TABLE public.integration_webhook_subscriptions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.integration_webhook_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.integration_webhook_deliveries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.integration_webhook_commands ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.integration_webhook_subscriptions,public.integration_webhook_events,public.integration_webhook_deliveries,public.integration_webhook_commands FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webhook_subscription_dto_internal(p_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',s.id,'occasionId',s.occasion,'formId',s.form,'version',s.version,'state',s.state,'expiresAt',s.expires_at)
 FROM public.integration_webhook_subscriptions s WHERE s.id=p_id;
$$;
REVOKE ALL ON FUNCTION public.webhook_subscription_dto_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Called only from the initial-order owner AFTER successful finalization. The
-- same order transaction owns both the immutable event and every recipient row.
CREATE OR REPLACE FUNCTION public.emit_order_webhook_internal(p_order bigint)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders%ROWTYPE; org bigint; ev uuid:=gen_random_uuid(); payload jsonb; body_text text;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='webhook order missing'; END IF;
 SELECT organization INTO org FROM public.occasions WHERE id=o.occasion;
 PERFORM pg_advisory_xact_lock(hashtextextended('integration-webhooks:'||org,0));
 IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions s WHERE s.occasion=o.occasion AND s.organization=org
   AND (s.form IS NULL OR s.form=o.form) AND 'net.festapp.order.created.v1'=ANY(s.event_types) AND s.state='active' AND s.expires_at>clock_timestamp()) THEN RETURN; END IF;
 IF EXISTS(SELECT 1 FROM public.integration_webhook_events WHERE event_type='net.festapp.order.created.v1' AND order_id=p_order) THEN RETURN; END IF;
 -- A bounded durable backlog never silently drops a committed occurrence.
 IF (SELECT count(*) FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_subscriptions s ON s.id=d.subscription
     WHERE s.organization=org AND d.state IN ('pending','leased')
       AND EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=d.event AND e.payment_movement=''))+(SELECT count(*) FROM public.integration_webhook_subscriptions s WHERE s.occasion=o.occasion AND s.organization=org AND (s.form IS NULL OR s.form=o.form) AND 'net.festapp.order.created.v1'=ANY(s.event_types) AND s.state='active' AND s.expires_at>clock_timestamp())>100000 THEN
   RAISE program_limit_exceeded USING MESSAGE='webhook backlog capacity exhausted'; END IF;
 payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||org,
   'type','net.festapp.order.created.v1','subject','orders/'||o.id,'time',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
   'datacontenttype','application/json','data',jsonb_build_object('orderId',o.id,'occasionId',o.occasion,'formId',o.form,
   'customer',jsonb_build_object('name',o.data->>'name','surname',o.data->>'surname','email',o.data->>'email','phone',o.data->>'phone'),
   'responses',coalesce(o.data->'fields','[]'::jsonb),
   'formFields',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',f.id,'title',f.title,'type',f.type) ORDER BY f.id),'[]') FROM public.form_fields f WHERE f.form=o.form AND NOT f.is_hidden),
   'tickets',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'responses',public.extract_ticket_answers_internal(o.form,jsonb_build_object('fields',t.data->'fields'))->'fields') ORDER BY t.id),'[]')
     FROM eshop.tickets t WHERE t.id IN(SELECT ticket FROM eshop.order_product_ticket WHERE "order"=o.id))));
 body_text:=payload::text;
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,body)
 VALUES(ev,org,o.occasion,o.id,o.form,'net.festapp.order.created.v1',body_text)
 ON CONFLICT(event_type,order_id,payment_movement) DO NOTHING;
 IF NOT FOUND THEN RETURN; END IF;
 INSERT INTO public.integration_webhook_deliveries(subscription,event)
 SELECT s.id,ev FROM public.integration_webhook_subscriptions s WHERE s.occasion=o.occasion AND s.organization=org
 AND (s.form IS NULL OR s.form=o.form) AND 'net.festapp.order.created.v1'=ANY(s.event_types) AND s.state='active' AND s.expires_at>clock_timestamp();
END $$;
REVOKE ALL ON FUNCTION public.emit_order_webhook_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.integration_webhook_api_v1(
 p_occasion bigint,p_organization bigint,p_unit bigint,p_binding text,p_action text,p_input jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE s public.integration_webhook_subscriptions%ROWTYPE; d public.integration_webhook_deliveries%ROWTYPE;
 sid uuid; cmd uuid; h text; result jsonb; prior public.integration_webhook_commands%ROWTYPE;
 occ_unit bigint; ev uuid; payload text; n timestamptz:=clock_timestamp(); v_state text;
 is_create boolean:=p_action IN ('create','create_typed');
BEGIN
 -- Same live resource/actor permission fence as the existing order adapter.
 PERFORM public.check_operator_order_scope_internal_v1(p_occasion,p_organization,p_unit,false);
 IF p_action NOT IN ('list','deliveries') AND public.can_manage_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN
   RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 IF auth.uid() IS NULL OR p_binding IS NULL OR p_binding !~ '^[a-f0-9]{64}$' OR jsonb_typeof(p_input)<>'object'
   OR octet_length(p_input::text)>10240 OR p_action IS NULL OR p_action NOT IN
   ('list','create','create_typed','update','update_typed','delete','rotate_secret','test','deliveries','redeliver','claim','claim_typed','authorize','complete') THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid webhook operation'; END IF;
 SELECT unit INTO occ_unit FROM public.occasions WHERE id=p_occasion;
 IF p_action='list' THEN
   RETURN jsonb_build_object('subscriptions',(SELECT coalesce(jsonb_agg(public.webhook_subscription_dto_internal(id) ORDER BY created_at,id),'[]')
     FROM public.integration_webhook_subscriptions WHERE actor=auth.uid() AND binding=p_binding AND occasion=p_occasion AND organization=p_organization AND unit IS NOT DISTINCT FROM occ_unit AND state<>'deleted' AND expires_at>n));
 END IF;
 sid:=(p_input->>'subscriptionId')::uuid;
 IF sid IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='subscription identity required'; END IF;
 IF is_create AND p_input->>'formId' IS NOT NULL THEN
   -- Acquire the FK's domain lock before the fanout fence. Checkout holds this
   -- form before emitting; reversing these locks would deadlock registration.
   PERFORM 1 FROM public.forms WHERE id=(p_input->>'formId')::bigint AND occasion=p_occasion FOR KEY SHARE;
   IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='form scope mismatch'; END IF;
 END IF;
 IF is_create OR p_action IN ('update','update_typed','delete','rotate_secret') THEN
   PERFORM pg_advisory_xact_lock(hashtextextended('integration-webhooks:'||p_organization,0));
 END IF;
 IF NOT is_create THEN
   SELECT * INTO s FROM public.integration_webhook_subscriptions WHERE id=sid AND actor=auth.uid() AND binding=p_binding
     AND occasion=p_occasion AND organization=p_organization AND unit IS NOT DISTINCT FROM occ_unit FOR NO KEY UPDATE;
   IF NOT FOUND OR s.expires_at<=n THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 END IF;
 IF is_create OR p_action IN ('update','update_typed','delete','rotate_secret','test','redeliver') THEN
   cmd:=(p_input->>'commandId')::uuid;
   IF cmd IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='command identity required'; END IF;
   h:=encode(extensions.digest(convert_to(jsonb_build_array(p_action,p_occasion,p_organization,p_input)::text,'UTF8'),'sha256'),'hex');
   -- Actor-wide command lock also serializes test/redeliver commands.
   PERFORM pg_advisory_xact_lock(hashtextextended('webhook-command:'||auth.uid()||':'||cmd,0));
   SELECT * INTO prior FROM public.integration_webhook_commands WHERE actor=auth.uid() AND binding=p_binding AND id=cmd;
   IF FOUND THEN
     IF prior.request_hash<>h THEN RAISE invalid_parameter_value USING MESSAGE='webhook command changed'; END IF;
     IF prior.expires_at<=n THEN RAISE invalid_parameter_value USING MESSAGE='webhook command expired'; END IF;
     IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions x WHERE x.id=sid AND x.actor=auth.uid() AND x.binding=p_binding AND x.organization=p_organization AND x.occasion=p_occasion AND x.unit IS NOT DISTINCT FROM occ_unit AND x.expires_at>n AND (x.state<>'deleted' OR p_action='delete')) THEN
       RAISE insufficient_privilege USING MESSAGE='webhook receipt scope unavailable'; END IF;
     RETURN prior.response||jsonb_build_object('replayed',true);
   END IF;
 END IF;
 IF is_create THEN
   IF (p_input->>'expiresAt')::timestamptz<=n OR (p_input->>'expiresAt')::timestamptz>n+interval '366 days'
     OR p_input->>'expiresAt' IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='invalid subscription expiry'; END IF;
   IF EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE id=sid) THEN RAISE invalid_parameter_value USING MESSAGE='subscription identity reused'; END IF;
   IF (SELECT count(*) FROM public.integration_webhook_subscriptions WHERE actor=auth.uid() AND binding=p_binding AND occasion=p_occasion AND state<>'deleted' AND expires_at>n)>=10 THEN
     RAISE program_limit_exceeded USING MESSAGE='subscription capacity exhausted'; END IF;
   IF p_input->>'formId' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.forms WHERE id=(p_input->>'formId')::bigint AND occasion=p_occasion) THEN
     RAISE invalid_parameter_value USING MESSAGE='form scope mismatch'; END IF;
   IF p_action='create_typed' THEN
     IF jsonb_typeof(p_input->'eventTypes') IS DISTINCT FROM 'array' THEN
       RAISE invalid_parameter_value USING MESSAGE='invalid webhook event types'; END IF;
     IF jsonb_array_length(p_input->'eventTypes') NOT BETWEEN 1 AND 2
       OR (SELECT count(DISTINCT value) FROM jsonb_array_elements(p_input->'eventTypes'))<>jsonb_array_length(p_input->'eventTypes')
       OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_input->'eventTypes') v
         WHERE jsonb_typeof(v)<>'string' OR v#>>'{}' NOT IN ('net.festapp.order.created.v1','net.festapp.order.payment_received.v1'))
       OR NOT (p_input->'eventTypes' ? 'net.festapp.order.payment_received.v1') THEN
       RAISE invalid_parameter_value USING MESSAGE='invalid webhook event types'; END IF;
   ELSIF p_input ? 'eventTypes' THEN
     RAISE invalid_parameter_value USING MESSAGE='use typed webhook create';
   END IF;
   INSERT INTO public.integration_webhook_subscriptions(id,actor,organization,occasion,unit,form,binding,expires_at,event_types)
   VALUES(sid,auth.uid(),p_organization,p_occasion,occ_unit,(p_input->>'formId')::bigint,p_binding,(p_input->>'expiresAt')::timestamptz,
    CASE WHEN p_action='create_typed' THEN ARRAY(SELECT jsonb_array_elements_text(p_input->'eventTypes')) ELSE ARRAY['net.festapp.order.created.v1'] END)
   RETURNING * INTO s;
   result:=jsonb_build_object('subscription',public.webhook_subscription_dto_internal(sid));
   IF p_action='create_typed' THEN result:=result||jsonb_build_object('eventTypes',s.event_types); END IF;
 ELSIF p_action IN ('update','update_typed','delete','rotate_secret') THEN
   IF s.state='deleted' OR s.version IS DISTINCT FROM (p_input->>'expectedVersion')::integer THEN RAISE EXCEPTION USING ERRCODE='PT409',MESSAGE='webhook version changed'; END IF;
   IF (p_action='update' AND 'net.festapp.order.payment_received.v1'=ANY(s.event_types))
    OR (p_action='update_typed' AND ('net.festapp.order.payment_received.v1'<>ALL(s.event_types) OR p_input ? 'url')) THEN
     RAISE invalid_parameter_value USING MESSAGE='payment subscriptions require typed state updates';
   END IF;
   v_state:=CASE WHEN p_action='delete' THEN 'deleted' WHEN p_action IN ('update','update_typed') THEN p_input->>'state' ELSE s.state END;
   IF v_state IS NULL OR v_state NOT IN ('active','paused','deleted') THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook state'; END IF;
   UPDATE public.integration_webhook_subscriptions SET state=v_state,version=version+1 WHERE id=sid;
   IF v_state='deleted' THEN UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL WHERE subscription=sid AND state IN ('pending','leased'); END IF;
   result:=jsonb_build_object('subscription',public.webhook_subscription_dto_internal(sid));
 ELSIF p_action='test' THEN
   IF s.state<>'active' THEN RAISE invalid_parameter_value USING MESSAGE='subscription inactive'; END IF;
   ev:=gen_random_uuid();
   payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||p_organization,
    'type','net.festapp.webhook.test.v1','subject','webhooks/test','time',to_char(n AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'datacontenttype','application/json','data',jsonb_build_object('test',true,'occasionId',p_occasion))::text;
   INSERT INTO public.integration_webhook_events(id,organization,occasion,form,event_type,body) VALUES(ev,p_organization,p_occasion,s.form,'net.festapp.webhook.test.v1',payload);
   INSERT INTO public.integration_webhook_deliveries(subscription,event) VALUES(sid,ev) RETURNING * INTO d;
   result:=jsonb_build_object('deliveryId',d.id);
 ELSIF p_action='redeliver' THEN
   IF s.state<>'active' THEN RAISE invalid_parameter_value USING MESSAGE='subscription inactive'; END IF;
   UPDATE public.integration_webhook_deliveries x SET state='pending',attempts=0,series=series+1,first_attempt_at=NULL,next_due=n,lease=NULL,lease_until=NULL
   WHERE x.id=(p_input->>'deliveryId')::uuid AND x.subscription=sid AND x.state IN ('succeeded','exhausted')
     AND EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=x.event AND e.body IS NOT NULL AND e.created_at>n-interval '7 days')
   RETURNING * INTO d;
   IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='delivery not redeliverable'; END IF;
   result:=jsonb_build_object('deliveryId',d.id);
 ELSIF p_action='deliveries' THEN
   RETURN jsonb_build_object('deliveries',(SELECT coalesce(jsonb_agg(x.dto ORDER BY x.id DESC),'[]') FROM (
    SELECT q.id,q.created_at,jsonb_build_object('id',q.id,'eventId',q.event,'state',q.state,'attempts',q.attempts,'series',q.series,'httpStatus',q.http_status,'errorCategory',q.error_category,'history',q.history) dto
    FROM public.integration_webhook_deliveries q WHERE q.subscription=sid AND ((p_input->>'before') IS NULL OR q.id<(p_input->>'before')::uuid)
    ORDER BY q.id DESC LIMIT 50) x));
 ELSIF p_action IN ('claim','claim_typed') THEN
   IF s.state<>'active' THEN RETURN '{}'::jsonb; END IF;
   IF EXISTS(SELECT 1 FROM public.integration_webhook_deliveries WHERE subscription=sid AND state='leased' AND lease_until>n) THEN RETURN '{}'::jsonb; END IF;
   IF p_action='claim_typed' AND 'net.festapp.order.payment_received.v1'=ANY(s.event_types) AND NOT EXISTS(
     SELECT 1 FROM public.integration_webhook_deliveries q JOIN public.integration_webhook_events e ON e.id=q.event
     WHERE q.subscription=sid AND e.payment_movement<>''
       AND ((q.state='pending' AND q.next_due<=n) OR (q.state='leased' AND q.lease_until<=n))
   ) THEN
     -- A retry in backoff does not stop a newer receipt from getting its first
     -- attempt. The subscription lock serializes materialization and the unique
     -- delivery key preserves its identity for any later retry. Consuming the
     -- route removes it from the pending-recipient index in the same transaction.
     WITH next_event AS (
       SELECT e.id FROM public.integration_webhook_events e
       WHERE e.payment_recipients IS NOT NULL AND e.payment_recipients @> ARRAY[sid] AND e.body IS NOT NULL
         AND e.created_at>n-interval '7 days' AND e.organization=s.organization AND e.occasion=s.occasion
         AND (s.form IS NULL OR e.form=s.form)
       ORDER BY e.created_at,e.id LIMIT 1 FOR NO KEY UPDATE SKIP LOCKED
     ), routed AS (
       UPDATE public.integration_webhook_events e
       SET payment_recipients=nullif(array_remove(e.payment_recipients,sid),'{}'::uuid[])
       FROM next_event WHERE e.id=next_event.id RETURNING e.id
     )
     INSERT INTO public.integration_webhook_deliveries(subscription,event,next_due)
     SELECT sid,id,n FROM routed ON CONFLICT(subscription,event) DO NOTHING;
   END IF;
   SELECT q.* INTO d FROM public.integration_webhook_deliveries q
   WHERE q.subscription=sid AND ((q.state='pending' AND q.next_due<=n) OR (q.state='leased' AND q.lease_until<=n))
     AND (p_action='claim_typed' OR EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=q.event AND e.payment_movement=''))
   ORDER BY q.next_due,q.id LIMIT 1 FOR UPDATE OF q SKIP LOCKED;
   IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
   IF d.attempts>=16 OR d.first_attempt_at<=n-interval '72 hours' OR NOT EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=d.event AND e.body IS NOT NULL AND e.created_at>n-interval '7 days') THEN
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
     AND e.body IS NOT NULL AND e.created_at>n-interval '7 days' AND e.occasion=s.occasion AND e.organization=s.organization AND (s.form IS NULL OR e.form=s.form)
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
   IF (p_input->>'httpStatus')::integer=410 THEN UPDATE public.integration_webhook_subscriptions SET state='disabled',version=version+1 WHERE id=sid; END IF;
   RETURN jsonb_build_object('completed',true);

 END IF;
 result:=result||jsonb_build_object('commandId',cmd,'replayed',false);
 INSERT INTO public.integration_webhook_commands(id,binding,actor,request_hash,response,expires_at) VALUES(cmd,p_binding,auth.uid(),h,result,CASE WHEN is_create THEN (p_input->>'expiresAt')::timestamptz ELSE s.expires_at END);
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.integration_webhook_api_v1(bigint,bigint,bigint,text,text,jsonb) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.integration_webhook_api_v1(bigint,bigint,bigint,text,text,jsonb) TO authenticated;

-- Retention is scheduled from the canonical control database by
-- automation/hetzner-supabase/runtime/install-integration-webhook-retention.sh.
-- This deletion-only owner exposes no data and sends no HTTP.
CREATE OR REPLACE FUNCTION public.purge_integration_webhooks_internal()
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 -- Preserve delivery diagnostics for receipts that expired before the worker
 -- could claim them. A body past retention can never be dispatched or recovered.
 WITH expiring AS MATERIALIZED (
   SELECT id,payment_recipients FROM public.integration_webhook_events
   WHERE body IS NOT NULL AND created_at<clock_timestamp()-interval '7 days'
   ORDER BY created_at,id LIMIT 10000 FOR UPDATE SKIP LOCKED
 ), expired_deliveries AS (
   INSERT INTO public.integration_webhook_deliveries(subscription,event,state,error_category)
   SELECT s.id,e.id,'exhausted','expired'
   FROM expiring e CROSS JOIN LATERAL unnest(e.payment_recipients) recipient(id)
   JOIN public.integration_webhook_subscriptions s ON s.id=recipient.id AND s.state<>'deleted'
   ON CONFLICT(subscription,event) DO NOTHING
 )
 UPDATE public.integration_webhook_events SET body=NULL,payment_recipients=NULL WHERE id IN(SELECT id FROM expiring);
 UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL WHERE id IN(
   SELECT d.id FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_subscriptions s ON s.id=d.subscription
   WHERE d.state IN ('pending','leased') AND (s.expires_at<=clock_timestamp() OR s.state='deleted') LIMIT 10000);
 UPDATE public.integration_webhook_deliveries SET state='exhausted',lease=NULL,lease_until=NULL WHERE id IN(
   SELECT d.id FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_events e ON e.id=d.event
   WHERE d.state IN ('pending','leased') AND (d.state='pending' OR d.lease_until<=clock_timestamp())
     AND (e.body IS NULL OR d.first_attempt_at<=clock_timestamp()-interval '72 hours') LIMIT 10000);
 DELETE FROM public.integration_webhook_deliveries WHERE id IN(SELECT id FROM public.integration_webhook_deliveries WHERE created_at<clock_timestamp()-interval '30 days' LIMIT 10000);
 DELETE FROM public.integration_webhook_events WHERE id IN(SELECT e.id FROM public.integration_webhook_events e WHERE e.body IS NULL AND e.payment_recipients IS NULL AND e.created_at<clock_timestamp()-interval '7 days' AND NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d WHERE d.event=e.id) LIMIT 10000);
 DELETE FROM public.integration_webhook_commands WHERE expires_at<=clock_timestamp();
 DELETE FROM public.integration_webhook_subscriptions WHERE expires_at<clock_timestamp()-interval '30 days';
END $$;
REVOKE ALL ON FUNCTION public.purge_integration_webhooks_internal() FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: integration_webhooks/payment_received.sql
-- Canonical payment writers hold the order/payment locks and supply a financial fact.
CREATE OR REPLACE FUNCTION public.emit_payment_received_webhook_internal(
 p_order bigint,p_movement text,p_method text,p_amount numeric,p_currency text,p_paid_at timestamptz,
 p_late boolean,p_awaiting_decision boolean)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; org bigint; ev uuid:=gen_random_uuid(); total numeric; balance numeric;
 purchase_id text; recipients uuid[]; customer jsonb; payload text; typ constant text:='net.festapp.order.payment_received.v1';
BEGIN
 IF p_amount::text IN ('NaN','Infinity','-Infinity') THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid payment webhook amount'; END IF;
 IF p_amount IS NOT NULL AND p_amount*100<>trunc(p_amount*100) THEN
  RAISE invalid_parameter_value USING MESSAGE='payment webhook amount requires whole cents'; END IF;
 IF p_amount IS NULL OR p_amount<=0 THEN RETURN; END IF;
 p_currency:=upper(trim(p_currency));
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 IF coalesce(o.price,0)<=0 THEN RETURN; END IF;
 SELECT organization INTO STRICT org FROM public.occasions WHERE id=o.occasion;
 SELECT array_agg(s.id) INTO recipients FROM public.integration_webhook_subscriptions s
 WHERE s.organization=org AND s.occasion=o.occasion AND (s.form IS NULL OR s.form=o.form)
 AND typ=ANY(s.event_types) AND s.state='active' AND s.expires_at>clock_timestamp();
 IF recipients IS NULL THEN RETURN; END IF;

 SELECT net_received INTO STRICT total FROM public.payment_financial_totals_internal(o.payment_info);
 balance:=greatest(o.price-total,0);
 purchase_id:=public.form_purchase_datalayer_internal(p_order)#>>'{ecommerce,transaction_id}';
 -- Order edits may contain arbitrary text. Bound each optional contact before
 -- encoding the receipt so legacy data cannot exceed the outbox body limit.
 SELECT jsonb_object_agg(field,CASE WHEN octet_length(o.data->>field)<=4096 THEN o.data->>field END)
 INTO customer FROM unnest(ARRAY['name','surname','email','phone']) fields(field);
 payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||org,
  'type',typ,'subject','orders/'||o.id,'time',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'datacontenttype','application/json','data',jsonb_build_object(
   'orderId',o.id,'occasionId',o.occasion,'formId',o.form,'paymentId',encode(extensions.digest(convert_to(jsonb_build_array(org,o.id,p_movement)::text,'UTF8'),'sha256'),'hex'),
   'method',p_method,'amount',round(p_amount,2)::text,'currency',p_currency,'paidTotal',round(total,2)::text,'orderPrice',round(o.price,2)::text,
   'remaining',round(balance,2)::text,'fullyPaid',balance=0,'late',p_late,'awaitingDecision',p_awaiting_decision,
   'paidAt',to_char(p_paid_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'transactionId',purchase_id,
   'customer',customer))::text;
 -- Routing is frozen with the fact. The authorized worker materializes deliveries
 -- independently, so endpoint capacity never delays the financial transaction.
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,payment_movement,body,payment_recipients)
 VALUES(ev,org,o.occasion,o.id,o.form,typ,p_movement,payload,recipients)
 ON CONFLICT(event_type,order_id,payment_movement) DO NOTHING;
END $$;
REVOKE ALL ON FUNCTION public.emit_payment_received_webhook_internal(bigint,text,text,numeric,text,timestamptz,boolean,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- Only connector ingest calls this owner, with the identities just inserted in
-- its ledger transaction. Reconciliation of historical movements never backfills.
CREATE OR REPLACE FUNCTION public.publish_new_provider_payment_webhooks_internal(
 p_provider text,p_attempt uuid,p_movement_ids text[])
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE args jsonb:=jsonb_build_object('attemptId',p_attempt); context jsonb; fact jsonb; received_at timestamptz;
BEGIN
 IF cardinality(p_movement_ids)=0 THEN RETURN; END IF;
 context:=public.payment_provider_call_internal(p_provider,'effect_context',args);
 IF context->'livemode' IS DISTINCT FROM 'true'::jsonb THEN RETURN; END IF;
 FOR fact IN SELECT value FROM jsonb_array_elements(public.payment_provider_call_internal(p_provider,'notification_facts',args))
  WHERE value->>'identity'=ANY(p_movement_ids)
 LOOP
  received_at:=(fact->>'occurredAt')::timestamptz;
  PERFORM public.emit_payment_received_webhook_internal((context->>'orderId')::bigint,p_provider||':'||(fact->>'identity'),'card',
   (fact->>'amount')::numeric,fact->>'currency',received_at,received_at>(context->>'reservationExpiresAt')::timestamptz,
   CASE WHEN context->'incomplete' IS DISTINCT FROM 'false'::jsonb THEN NULL
    ELSE context->'decisions' ? 'late_payment' AND context->>'state'='action_required' END);
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.publish_new_provider_payment_webhooks_internal(text,uuid,text[])
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: payment_providers/payment_due_at.sql
-- The open deposit and the remaining balance have independent deadlines.
CREATE OR REPLACE FUNCTION public.payment_due_at_internal(
 p_net numeric,p_deposit_amount numeric,p_deposit_deadline timestamptz,p_final_deadline timestamptz)
RETURNS timestamptz LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN p_deposit_amount>p_net THEN p_deposit_deadline ELSE p_final_deadline END;
$$;
REVOKE ALL ON FUNCTION public.payment_due_at_internal(numeric,numeric,timestamptz,timestamptz)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_waitlist/order_overview.sql
CREATE OR REPLACE FUNCTION public.customer_order_payment_internal(p_order bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH facts AS (
 SELECT o.*,public.payment_collection_action_internal(o.id) collection_action,p.payment_method,p.amount,coalesce(p.paid,0) received,coalesce(p.returned,0) returned,
 coalesce(p.paid,0)-coalesce(p.returned,0) net,
 (SELECT coalesce(sum(r.amount),0) FROM eshop.refund_requests r WHERE r.payment_info=p.id AND r.status IN ('pending','processing','unknown')) pending,
 p.data->'payment_policy' payment_policy,p.deposit_amount,p.deposit_deadline,p.deadline,p.variable_symbol,p.creditor_reference,
 b.account_number,b.account_number_human_readable,
 coalesce(nullif(trim(b.creditor_name),''),(SELECT left(trim(regexp_replace(org.title,'[[:space:][:cntrl:]]+',' ','g')),70) FROM public.occasions occ JOIN public.organizations org ON org.id=occ.organization WHERE occ.id=o.occasion)) creditor_name,
 CASE WHEN o.state='preparing_payment' THEN 'preparing'
 WHEN o.state='storno' THEN 'cancelled'
 WHEN o.state='expired' THEN 'expired'
 WHEN o.state='waitlisted' AND p.id IS NULL THEN 'not_required_yet'
 WHEN o.price=0 THEN 'free'
 WHEN p.id IS NULL OR p.currency_code IS DISTINCT FROM o.currency_code OR p.amount IS NULL OR p.amount<0 OR coalesce(p.paid,0)<0 OR coalesce(p.paid_externally,0)<>0
  OR (o.state IN ('paid','sent') AND o.price>0 AND coalesce(p.paid,0)=0) THEN 'unknown'
 WHEN coalesce(p.paid,0)-coalesce(p.returned,0)>=p.amount THEN 'fully_paid'
 WHEN coalesce(p.paid,0)-coalesce(p.returned,0)<=0 THEN 'unpaid'
 WHEN p.deposit_amount>0 AND coalesce(p.paid,0)-coalesce(p.returned,0)>=p.deposit_amount THEN 'deposit_paid'
 ELSE 'partially_paid' END status
 FROM eshop.orders o LEFT JOIN eshop.payment_info p ON p.id=o.payment_info
 LEFT JOIN eshop.bank_accounts b ON b.id=p.bank_account WHERE o.id=p_order),
 due AS (SELECT *,greatest(amount-net,0) outstanding,
 CASE WHEN deposit_amount>net THEN greatest(deposit_amount-net,0) ELSE greatest(amount-net,0) END due_now,
 public.payment_due_at_internal(net,deposit_amount,deposit_deadline,deadline) due_at FROM facts)
 SELECT CASE WHEN public.payment_method_is_online_internal(payment_method) THEN public.provider_order_payment_projection_internal(p_order)||jsonb_build_object('allowedActions',CASE WHEN collection_action->'allowed'='true'::jsonb THEN public.provider_order_payment_projection_internal(p_order)->'allowedActions' ELSE '["refresh"]'::jsonb END,'net',net,'pending',pending,'totalOutstanding',outstanding,'overpaid',greatest(net-amount,0)) ELSE jsonb_build_object('method',payment_method,'deadlinePolicy',payment_policy->>'mode','instructions',jsonb_build_object('cashInstructions',payment_policy->>'cashInstructions'),'currency',trim(currency_code),'paid',received,'remaining',outstanding,'status',status,'amount',amount,'received',received,'returned',returned,'net',net,'pending',pending,
 'totalOutstanding',outstanding,'overpaid',greatest(net-amount,0),'depositAmount',deposit_amount,
 'depositDeadline',deposit_deadline,'finalDeadline',deadline,
 'dueNow',CASE WHEN status IN ('unpaid','partially_paid','deposit_paid') THEN due_now ELSE 0 END,
 'dueAt',due_at,'overdue',coalesce(due_at<statement_timestamp() AND due_now>0,false),
 'instructionsAvailable',collection_action->'allowed'='true'::jsonb AND status IN ('unpaid','partially_paid','deposit_paid') AND (payment_method='cash' OR account_number IS NOT NULL)
  AND (payment_method='cash' OR CASE WHEN currency_code='EUR' THEN creditor_reference IS NOT NULL ELSE variable_symbol IS NOT NULL END),
 'reference',CASE WHEN collection_action->'allowed'='true'::jsonb AND status IN ('unpaid','partially_paid','deposit_paid') THEN
  CASE WHEN currency_code='EUR' THEN creditor_reference ELSE variable_symbol::text END END,
 'qrPayment',CASE WHEN collection_action->'allowed'='true'::jsonb AND payment_method='bank' AND status IN ('unpaid','partially_paid','deposit_paid') AND due_now>0 AND account_number IS NOT NULL
  AND CASE WHEN currency_code='EUR' THEN creditor_reference IS NOT NULL ELSE variable_symbol IS NOT NULL END
 THEN jsonb_build_object('amount',due_now,'currency_code',trim(currency_code),'account_number',account_number,
  'account_number_human_readable',account_number_human_readable,'creditor_name',creditor_name,
  'variable_symbol',variable_symbol,'creditor_reference',creditor_reference) END,
 'referenceKind',CASE WHEN currency_code='EUR' THEN 'RF' ELSE 'VS' END,
 'transactions',(SELECT coalesce(jsonb_agg(jsonb_build_object(
  'date',t.date::date,'recordedAt',t.created_at,'amount',t.amount,'currency',trim(t.currency),
  'kind',CASE WHEN m.voided THEN 'payment_adjustment_voided' WHEN m.is_refund THEN 'refund' WHEN t.amount>0 THEN 'payment_received' ELSE 'payment_adjustment' END)
  ORDER BY t.created_at NULLS LAST,t.id),'[]') FROM eshop.transactions t JOIN LATERAL public.payment_transaction_movements_internal(due.payment_info) m ON m.transaction_id=t.id WHERE t.payment_info=due.payment_info),
 'publicAccount',CASE WHEN collection_action->'allowed'='true'::jsonb AND payment_method='bank' AND status IN ('unpaid','partially_paid','deposit_paid') THEN coalesce(account_number_human_readable,account_number) END)
 END FROM due;
$$;

-- SOURCE: eshop_transactions/payment_totals.sql
CREATE OR REPLACE FUNCTION public.payment_transaction_movements_bulk_internal(p_payments bigint[])
RETURNS TABLE(transaction_id bigint,payment_info bigint,amount numeric,currency text,
 occurred_at timestamptz,is_refund boolean,voided boolean)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 RETURN QUERY
 SELECT t.id::bigint,t.payment_info::bigint,t.amount,t.currency::text,t.date AT TIME ZONE 'UTC',
  coalesce(t.transaction_type='return',false) OR s.transaction_id IS NOT NULL
   -- Linked bank debits are returned money even when historical pairing
   -- predates refund requests. Keep signed manual corrections as receipts.
   OR coalesce(t.amount<0 AND t.ingest_source IN ('banksync_api','fio_api','legacy_api','legacy')
       AND t.transaction_type IS DISTINCT FROM 'manual',false),
  s.voided_at IS NOT NULL
 FROM (
  SELECT tx.* FROM eshop.transactions tx WHERE p_payments IS NULL
  UNION ALL
  SELECT tx.* FROM eshop.transactions tx WHERE p_payments IS NOT NULL AND tx.payment_info=ANY(p_payments)
 ) t LEFT JOIN eshop.refund_settlements s ON s.transaction_id=t.id;
END;
$$;
REVOKE ALL ON FUNCTION public.payment_transaction_movements_bulk_internal(bigint[]) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.payment_financial_totals_bulk_internal(p_payments bigint[])
RETURNS TABLE(payment_id bigint,gross_received numeric,refunded numeric,external_received numeric,
 disputed numeric,net_received numeric,available numeric,invalid_identity boolean)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 RETURN QUERY
 WITH payments AS MATERIALIZED (
  SELECT pi.* FROM eshop.payment_info pi WHERE pi.id=ANY(p_payments)
 ), bank AS MATERIALIZED (
  SELECT t.payment_info,
   coalesce(sum(t.amount) FILTER(WHERE NOT t.is_refund AND NOT t.voided),0) received,
   abs(coalesce(sum(t.amount) FILTER(WHERE t.is_refund AND NOT t.voided),0)) returned,
   coalesce(bool_or(t.currency IS DISTINCT FROM p.currency_code),false) invalid
  FROM public.payment_transaction_movements_bulk_internal(p_payments) t
  JOIN payments p ON p.id=t.payment_info GROUP BY t.payment_info
 ), provider_raw AS MATERIALIZED (
  SELECT p.id,CASE WHEN coalesce(r.hosted_checkout,false)
   THEN public.provider_financial_totals_internal(p.payment_method,p.id) ELSE '{}'::jsonb END facts
  FROM payments p LEFT JOIN eshop.payment_providers r ON r.provider_key=p.payment_method
 ), totals AS (
  SELECT p.id,
   coalesce(b.received,0)+coalesce((v.facts->>'received')::numeric,0) gross,
   coalesce(b.returned,0)+coalesce((v.facts->>'returned')::numeric,0) returned,
   coalesce(p.paid_externally,0) external,coalesce((v.facts->>'held')::numeric,0) held,
   coalesce(b.invalid,false) OR coalesce((v.facts->>'invalid')::boolean,false) invalid
  FROM payments p LEFT JOIN bank b ON b.payment_info=p.id JOIN provider_raw v ON v.id=p.id
 )
 SELECT t.id::bigint,t.gross,t.returned,t.external,t.held,t.gross-t.returned,
  greatest(t.gross-t.returned-t.held,0),t.invalid FROM totals t;
END;
$$;
REVOKE ALL ON FUNCTION public.payment_financial_totals_bulk_internal(bigint[]) FROM PUBLIC,anon,authenticated,service_role;

-- Actual bank/cash movements have one classification owner. A bank refund
-- retains its raw type; only the settlement classifies it as a return. Historical
-- signed manual corrections remain signed receipts. A voided cash refund stays
-- auditable in the ledger and is excluded from every financial projection.
CREATE OR REPLACE FUNCTION public.payment_transaction_movements_internal(p_payment bigint DEFAULT NULL)
RETURNS TABLE(transaction_id bigint,payment_info bigint,amount numeric,currency text,
 occurred_at timestamptz,is_refund boolean,voided boolean)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 RETURN QUERY SELECT * FROM public.payment_transaction_movements_bulk_internal(
  CASE WHEN p_payment IS NULL THEN NULL::bigint[] ELSE ARRAY[p_payment] END);
END;
$$;
REVOKE ALL ON FUNCTION public.payment_transaction_movements_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- One financial projection over actual ledgers. External/manual settlement is
-- retained as its own fact; disputes are an availability hold, never a refund.
CREATE OR REPLACE FUNCTION public.payment_financial_totals_internal(p_payment bigint)
RETURNS TABLE(gross_received numeric,refunded numeric,external_received numeric,
 disputed numeric,net_received numeric,available numeric,invalid_identity boolean)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 RETURN QUERY SELECT f.gross_received,f.refunded,f.external_received,f.disputed,
  f.net_received,f.available,f.invalid_identity
 FROM public.payment_financial_totals_bulk_internal(ARRAY[p_payment]) f;
END;
$$;
REVOKE ALL ON FUNCTION public.payment_financial_totals_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.refresh_payment_info_totals_internal(p_payment bigint)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE totals record;
BEGIN
 PERFORM 1 FROM eshop.payment_info WHERE id=p_payment FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'PAYMENT_INFO_NOT_FOUND'; END IF;
 SELECT * INTO STRICT totals FROM public.payment_financial_totals_internal(p_payment);
 IF totals.invalid_identity THEN RAISE EXCEPTION 'PAYMENT_FACT_IDENTITY_MISMATCH'; END IF;
 UPDATE eshop.payment_info SET paid=totals.gross_received,returned=totals.refunded WHERE id=p_payment;
 -- paid_externally is deliberately not rewritten or converted into a bank movement.
END $$;
REVOKE ALL ON FUNCTION public.refresh_payment_info_totals_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Call only while holding the canonical order/payment locks. Corrections and
-- unpairing may not consume funds already promised by an issued instruction.
CREATE OR REPLACE FUNCTION public.assert_payment_refund_reservations_internal(p_payment bigint,p_removed numeric DEFAULT 0)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE reserved numeric; facts record;
BEGIN
 SELECT coalesce(sum(amount),0) INTO reserved FROM eshop.refund_requests
 WHERE payment_info=p_payment AND status IN ('pending','processing','unknown');
 IF reserved=0 THEN RETURN; END IF;
 SELECT * INTO STRICT facts FROM public.payment_financial_totals_internal(p_payment);
 IF facts.invalid_identity OR facts.net_received-facts.disputed-p_removed<reserved THEN
  RAISE EXCEPTION 'PAYMENT_REFUND_RESERVATION_CONFLICT';
 END IF;
END $$;
REVOKE ALL ON FUNCTION public.assert_payment_refund_reservations_internal(bigint,numeric) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.check_order_refund_delete_internal(p_order bigint)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM eshop.refund_requests WHERE order_id=p_order)
 OR EXISTS(SELECT 1 FROM eshop.orders o JOIN eshop.transactions t ON t.payment_info=o.payment_info
   JOIN eshop.refund_settlements s ON s.transaction_id=t.id WHERE o.id=p_order) THEN
  RAISE EXCEPTION 'ORDER_HAS_REFUND_HISTORY';
 END IF;
END $$;
REVOKE ALL ON FUNCTION public.check_order_refund_delete_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_transactions/apply_transaction_pairing.sql
CREATE OR REPLACE FUNCTION public.apply_transaction_pairing(
  p_transaction_id bigint,
  p_payment_info_id bigint,
  p_method text,
  p_actor_kind text DEFAULT 'system',
  p_details jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_transaction eshop.transactions%ROWTYPE;
  v_target eshop.payment_info%ROWTYPE;
  v_old_payment_info_id bigint;
  v_order_id bigint;
  v_order eshop.orders;
  v_order_ids bigint[];
  v_order_bindings jsonb;
  v_locked_order_bindings jsonb;
  v_api_review eshop.bank_sync_inbox;
  v_bank_refund boolean;
  v_payment_reason text;
  v_payment_movement record;
  v_received_at timestamptz;
BEGIN
  PERFORM public.check_bank_account_writable((SELECT bank_account_id FROM eshop.transactions WHERE id=p_transaction_id));
  PERFORM public.check_bank_account_writable((SELECT bank_account FROM eshop.payment_info WHERE id=p_payment_info_id));
  IF p_method IS NULL OR p_method !~ '^[a-z0-9_]{1,64}$' THEN
    RAISE EXCEPTION 'PAIRING_INVALID_METHOD';
  END IF;
  IF p_actor_kind NOT IN ('service', 'user', 'system') THEN
    RAISE EXCEPTION 'PAIRING_INVALID_ACTOR_KIND';
  END IF;

  SELECT * INTO v_transaction
  FROM eshop.transactions
  WHERE id = p_transaction_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'PAIRING_TRANSACTION_NOT_FOUND'; END IF;
  v_old_payment_info_id := v_transaction.payment_info;
  v_bank_refund := v_transaction.amount<0 AND v_transaction.ingest_source IN ('banksync_api','fio_api')
    AND v_transaction.transaction_type IS DISTINCT FROM 'manual';
  v_payment_reason := CASE WHEN v_bank_refund THEN 'refund_fact' ELSE 'payment_fact' END;

  IF p_payment_info_id IS NOT NULL AND v_transaction.ingest_source='banksync_api' THEN
    v_api_review:=public.bank_sync_api_review_row_internal(p_transaction_id);
    IF v_api_review.delivery_id IS NOT NULL AND
      v_api_review.resolution->>'action' IS DISTINCT FROM 'api_distinct' THEN
      RAISE EXCEPTION 'BANK_SYNC_API_DUPLICATE_REVIEW_REQUIRED';
    END IF;
  END IF;

  -- The transaction row stabilizes the old target (also held by ingest/matcher).
  -- Acquire every stored old/new form and order before either payment row,
  -- matching product edit and cancellation. Never trust a caller's scope list.
  SELECT coalesce(array_agg(id ORDER BY id),'{}'::bigint[]),
    coalesce(jsonb_agg(jsonb_build_array(id,form,payment_info) ORDER BY id),'[]'::jsonb)
  INTO v_order_ids,v_order_bindings
  FROM eshop.orders WHERE payment_info IN (v_old_payment_info_id,p_payment_info_id);
  PERFORM public.lock_order_capacity_scope_internal(v_order_ids);
  SELECT coalesce(jsonb_agg(jsonb_build_array(id,form,payment_info) ORDER BY id),'[]'::jsonb)
  INTO v_locked_order_bindings
  FROM eshop.orders WHERE payment_info IN (v_old_payment_info_id,p_payment_info_id);
  IF v_order_bindings IS DISTINCT FROM v_locked_order_bindings THEN
    RAISE EXCEPTION 'PAIRING_ORDER_SCOPE_CHANGED' USING ERRCODE='40001';
  END IF;
  PERFORM 1 FROM eshop.payment_info WHERE id IN (v_old_payment_info_id,p_payment_info_id)
  ORDER BY id FOR UPDATE;

  -- A settled movement is immutable through the generic attach/unlink API.
  -- Cash voids and evidenced bank reclassification have their explicit owner.
  IF EXISTS(SELECT 1 FROM eshop.refund_settlements WHERE transaction_id=p_transaction_id)
     AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id THEN
    RAISE EXCEPTION 'REFUND_SETTLEMENT_REQUIRES_EXPLICIT_CORRECTION';
  END IF;
  IF p_payment_info_id IS NOT NULL AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id AND v_transaction.amount<0
     AND NOT (v_bank_refund AND p_method IN ('automatic_reference','manual_attach'))
     AND NOT EXISTS(SELECT 1 FROM eshop.bank_accounts b WHERE b.id=v_transaction.bank_account_id
       AND upper(b.type)='CASH' AND v_transaction.transaction_type='manual'
       AND v_transaction.ingest_source='manual') THEN
    RAISE EXCEPTION 'OUTGOING_REQUIRES_REFUND_CLASSIFICATION';
  END IF;
  IF v_old_payment_info_id IS NOT NULL AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id AND NOT v_bank_refund THEN
    PERFORM public.assert_payment_refund_reservations_internal(v_old_payment_info_id,greatest(v_transaction.amount,0));
  END IF;
  IF p_payment_info_id IS NOT NULL AND v_old_payment_info_id IS DISTINCT FROM p_payment_info_id AND v_transaction.amount<0 AND NOT v_bank_refund THEN
    PERFORM public.assert_payment_refund_reservations_internal(p_payment_info_id,-v_transaction.amount);
  END IF;

  IF p_actor_kind='user' THEN
    -- The manual bank commands mutate the current and requested bindings.
    -- Authorize the stored orders and their payment accounts under their locks.
    IF v_old_payment_info_id IS NOT NULL AND p_method IN ('manual_attach','manual_unlink') THEN
      PERFORM public.check_is_admin_for_bank_account(pi.bank_account)
      FROM eshop.payment_info pi WHERE pi.id IN (v_old_payment_info_id,p_payment_info_id);
      PERFORM public.check_is_editor_order_on_occasion(o.occasion)
      FROM eshop.orders o WHERE o.payment_info IN (v_old_payment_info_id,p_payment_info_id);
    END IF;
    FOR v_order IN SELECT * FROM eshop.orders
      WHERE payment_info IN (v_old_payment_info_id,p_payment_info_id) ORDER BY id LOOP
      IF v_bank_refund AND v_order.state='storno' THEN
        PERFORM public.check_occasion_writable(v_order.occasion);
      ELSE
        PERFORM public.check_order_is_mutable(v_order.id);
      END IF;
    END LOOP;
  END IF;

  IF v_old_payment_info_id IS NOT DISTINCT FROM p_payment_info_id THEN
    RETURN jsonb_build_object('status', 'unchanged', 'transaction_id', p_transaction_id,
      'payment_info_id', p_payment_info_id);
  END IF;

  IF p_payment_info_id IS NOT NULL THEN
    SELECT * INTO v_target FROM eshop.payment_info WHERE id = p_payment_info_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'PAIRING_PAYMENT_INFO_NOT_FOUND'; END IF;
    IF v_bank_refund AND v_target.payment_method IS DISTINCT FROM 'bank' THEN
      RAISE EXCEPTION 'OUTGOING_REQUIRES_BANK_PAYMENT';
    END IF;
    IF public.payment_method_is_online_internal(v_target.payment_method) THEN RAISE EXCEPTION 'STRIPE_BANK_PAIRING_UNSUPPORTED'; END IF;
    IF v_target.payment_method='cash' AND NOT EXISTS(SELECT 1 FROM eshop.bank_accounts b
      WHERE b.id=v_transaction.bank_account_id AND b.type='CASH' AND v_transaction.transaction_type='manual') THEN
      RAISE EXCEPTION 'CASH_BANK_PAIRING_UNSUPPORTED'; END IF;
    IF v_transaction.transaction_type='manual' THEN
      IF NOT EXISTS(SELECT 1 FROM eshop.unit_bank_accounts link JOIN public.occasions oc ON oc.unit=link.unit
        JOIN eshop.orders o ON o.occasion=oc.id JOIN eshop.bank_accounts b ON b.id=link.bank_account
        WHERE o.payment_info=v_target.id AND b.id=v_transaction.bank_account_id ) THEN
        RAISE EXCEPTION 'CASH_ORDER_SCOPE_MISMATCH'; END IF;
    END IF;
    IF upper(trim(v_transaction.currency::text)) <> upper(trim(v_target.currency_code::text)) THEN
      RAISE EXCEPTION 'PAIRING_CURRENCY_MISMATCH';
    END IF;
    IF v_transaction.transaction_type IS DISTINCT FROM 'manual'
       AND v_transaction.bank_account_id <> v_target.bank_account
       AND NOT public.bank_sync_accounts_match(p_transaction_id,v_target.bank_account) THEN
      RAISE EXCEPTION 'PAIRING_BANK_ACCOUNT_MISMATCH';
    END IF;
  END IF;

  UPDATE eshop.transactions SET payment_info = p_payment_info_id WHERE id = p_transaction_id;

  IF v_old_payment_info_id IS NOT NULL THEN
    PERFORM public.refresh_payment_info_totals_internal(v_old_payment_info_id);
    SELECT o.id INTO v_order_id FROM eshop.orders o WHERE o.payment_info = v_old_payment_info_id;
    IF v_order_id IS NOT NULL THEN
      PERFORM public.reconcile_order_payment_internal_v1(v_order_id,v_payment_reason);
      IF v_bank_refund THEN PERFORM public.record_payment_fact_sync_internal(v_order_id); END IF;
    END IF;
  END IF;

  IF p_payment_info_id IS NOT NULL THEN
    PERFORM public.refresh_payment_info_totals_internal(p_payment_info_id);
    SELECT o.id INTO v_order_id FROM eshop.orders o WHERE o.payment_info = p_payment_info_id;
    IF v_order_id IS NOT NULL THEN
      PERFORM public.reconcile_order_payment_internal_v1(v_order_id,v_payment_reason);
      IF v_bank_refund THEN PERFORM public.record_payment_fact_sync_internal(v_order_id); END IF;
      IF v_transaction.amount>0 AND v_transaction.transaction_type IS DISTINCT FROM 'manual'
        AND v_transaction.ingest_source IS DISTINCT FROM 'manual' THEN
        PERFORM public.publish_form_measurement_event_internal('order_fully_paid',v_order_id);
      END IF;
      IF v_transaction.amount>0 AND p_method<>'manual_cash_correction' AND NOT EXISTS(
        SELECT 1 FROM eshop.transaction_pairing_events e
        WHERE e.transaction_snapshot_id=p_transaction_id
          AND (p_payment_info_id IN (e.old_payment_info_id,e.new_payment_info_id) OR e.method='manual_cash_correction')
      ) AND NOT (v_transaction.transaction_type IS NOT DISTINCT FROM 'manual' AND EXISTS(
        SELECT 1 FROM eshop.transaction_pairing_events e
        WHERE e.method='exact_cash_correction' AND e.details->>'correctionTransactionId'=p_transaction_id::text
      )) THEN
        SELECT * INTO STRICT v_payment_movement
        FROM public.payment_transaction_movements_internal(p_payment_info_id) m
        WHERE m.transaction_id=p_transaction_id;
        IF NOT v_payment_movement.is_refund AND NOT v_payment_movement.voided THEN
          v_received_at:=coalesce(v_payment_movement.occurred_at,transaction_timestamp());
          PERFORM public.emit_payment_received_webhook_internal(v_order_id,'transaction:'||p_transaction_id,
            CASE WHEN EXISTS(SELECT 1 FROM eshop.bank_accounts WHERE id=v_transaction.bank_account_id AND upper(type)='CASH')
              THEN 'cash' ELSE 'bank_transfer' END,
            v_payment_movement.amount,upper(trim(v_payment_movement.currency)),v_received_at,
            coalesce(v_received_at>public.payment_due_at_internal(
              coalesce(v_target.paid,0)-coalesce(v_target.returned,0),
              v_target.deposit_amount,v_target.deposit_deadline,v_target.deadline),false),false);
        END IF;
      END IF;
    END IF;
  END IF;


  IF v_old_payment_info_id IS DISTINCT FROM p_payment_info_id THEN
    PERFORM public.notification_center_prepared_invalidate(e.id) FROM public.notification_center_events e
     JOIN eshop.orders o ON o.occasion=e.occasion AND o.id=(e.data->>'orderId')::bigint
     WHERE e.kind='order_payment_received' AND e.data->>'paymentFact'='transaction:'||p_transaction_id AND o.payment_info=v_old_payment_info_id;
    UPDATE public.notification_center_events e SET status='resolved' FROM eshop.orders o
     WHERE e.kind='order_payment_received' AND e.data->>'paymentFact'='transaction:'||p_transaction_id
      AND o.id=(e.data->>'orderId')::bigint AND o.occasion=e.occasion AND o.payment_info=v_old_payment_info_id;
    IF p_payment_info_id IS NOT NULL AND v_transaction.amount>0 THEN
      FOR v_order_id IN SELECT id FROM eshop.orders WHERE payment_info=p_payment_info_id LOOP
       PERFORM public.notification_center_payment_fact_internal(v_order_id,'transaction',p_transaction_id::text,
        v_transaction.amount,upper(trim(v_transaction.currency::text)),coalesce(v_transaction.date AT TIME ZONE 'UTC',now()),
        EXISTS(SELECT 1 FROM eshop.transaction_pairing_events WHERE transaction_id=p_transaction_id AND new_payment_info_id IS NOT NULL));
      END LOOP;
    END IF;
  END IF;
  INSERT INTO eshop.transaction_pairing_events (
    transaction_snapshot_id, transaction_id, old_payment_info_id,
    new_payment_info_id, action, method, actor_id, actor_kind, details
  ) VALUES (
    p_transaction_id, p_transaction_id, v_old_payment_info_id,
    p_payment_info_id, CASE WHEN p_payment_info_id IS NULL THEN 'unpaired' ELSE 'paired' END,
    p_method, auth.uid(), p_actor_kind, COALESCE(p_details, '{}'::jsonb)
  );

  RETURN jsonb_build_object('status', CASE WHEN p_payment_info_id IS NULL THEN 'unpaired' ELSE 'paired' END,
    'transaction_id', p_transaction_id, 'payment_info_id', p_payment_info_id);
END;
$$;

REVOKE ALL ON FUNCTION public.apply_transaction_pairing(bigint,bigint,text,text,jsonb)
  FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: eshop_transactions/insert_manual_transaction_internal_v1.sql
-- One owner for exact cash movements, account serialization and existing pairing.
CREATE OR REPLACE FUNCTION public.write_cash_movement_internal(
 p_amount numeric,p_currency text,p_unit_id bigint,p_variable_symbol text,p_date timestamptz,
 p_note text,p_payment_info_id bigint,p_purpose text,p_request uuid)
RETURNS bigint LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
    v_account_id bigint;
    v_new_transaction_id bigint;
    v_payment_info_id bigint;
    v_candidate_ids bigint[];
    v_order eshop.orders;
    v_unit bigint;
BEGIN
    PERFORM public.payment_policy_fence_internal(u.organization) FROM public.units u WHERE u.id=p_unit_id;
    IF p_purpose<>'correct_record' AND NOT coalesce(public.payment_method_policy_enabled_internal(p_unit_id,'cash'),false) THEN RAISE EXCEPTION 'PAYMENT_METHOD_POLICY_DISABLED'; END IF;
    IF p_payment_info_id IS NOT NULL AND EXISTS(SELECT 1 FROM eshop.payment_info pi WHERE pi.id=p_payment_info_id AND public.payment_method_is_online_internal(pi.payment_method)) THEN RAISE EXCEPTION 'PAYMENT_SOURCE_MISMATCH'; END IF;
    -- Check permissions (must be Unit Manager)
    PERFORM public.check_is_manager_on_unit(p_unit_id);
    IF p_amount IS NULL OR p_amount=0 OR p_amount::text IN ('NaN','Infinity','-Infinity') OR p_amount*100<>trunc(p_amount*100)
       OR p_currency IS NULL OR p_currency NOT IN ('CZK','EUR','PLN','USD','GBP') OR p_date IS NULL THEN
      RAISE EXCEPTION 'CASH_AMOUNT_INVALID'; END IF;
    IF p_payment_info_id IS NULL AND p_variable_symbol ~ '^[0-9]{1,10}$' THEN
      SELECT array_agg(pi.id ORDER BY pi.id) INTO v_candidate_ids FROM eshop.payment_info pi
      JOIN eshop.orders o ON o.payment_info=pi.id JOIN public.occasions oc ON oc.id=o.occasion
      WHERE pi.variable_symbol=p_variable_symbol::bigint AND trim(pi.currency_code)=p_currency AND oc.unit=p_unit_id;
      IF cardinality(v_candidate_ids)=1 THEN
        RETURN public.write_cash_movement_internal(p_amount,p_currency,p_unit_id,p_variable_symbol,p_date,p_note,v_candidate_ids[1],p_purpose,p_request);
      END IF;
    END IF;
    IF p_payment_info_id IS NOT NULL THEN
      SELECT * INTO STRICT v_order FROM eshop.orders WHERE payment_info=p_payment_info_id;
      PERFORM public.lock_order_capacity_scope_internal(ARRAY[v_order.id]);
      SELECT unit INTO v_unit FROM public.occasions WHERE id=v_order.occasion;
      IF v_unit IS DISTINCT FROM p_unit_id OR trim(v_order.currency_code) IS DISTINCT FROM p_currency THEN
        RAISE EXCEPTION 'CASH_ORDER_SCOPE_MISMATCH'; END IF;
      IF p_purpose<>'refund' THEN PERFORM public.check_order_is_mutable(v_order.id); END IF;
      PERFORM 1 FROM eshop.payment_info WHERE id=p_payment_info_id FOR UPDATE;
      IF EXISTS(SELECT 1 FROM eshop.order_deletion_fences WHERE order_id=v_order.id) THEN RAISE EXCEPTION 'ORDER_DELETION_IN_PROGRESS'; END IF;
      IF p_amount<0 AND p_purpose<>'refund' THEN
        PERFORM public.assert_payment_refund_reservations_internal(p_payment_info_id,-p_amount);
      END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('cash-account:'||p_unit_id||':'||p_currency,79103));

    -- 1. Find or Create CASH account
    SELECT ba.id INTO v_account_id
    FROM eshop.bank_accounts ba
    JOIN eshop.unit_bank_accounts uba ON ba.id = uba.bank_account
    WHERE uba.unit = p_unit_id
      AND ba.type = 'CASH'
      AND p_currency = ANY(ba.supported_currencies)
    ORDER BY ba.id LIMIT 1;

    IF v_account_id IS NULL THEN
        INSERT INTO eshop.bank_accounts (
            title, type, supported_currencies, account_number, account_number_human_readable
        ) VALUES (
            'Cash Account (' || p_currency || ')', 'CASH', ARRAY[p_currency], '', ''
        )
        RETURNING id INTO v_account_id;

        INSERT INTO eshop.unit_bank_accounts (unit, bank_account, priority)
        VALUES (p_unit_id, v_account_id, 0);
    END IF;

    -- 2. Insert Transaction
    INSERT INTO eshop.transactions (
        bank_account_id,
        amount,
        currency,
        date,
        vs,
        message_for_recipient,
        transaction_type,
        created_by,
        ingest_source
    ) VALUES (
        v_account_id,
        p_amount,
        p_currency,
        p_date AT TIME ZONE 'UTC',
        p_variable_symbol,
        p_note,
        CASE WHEN p_purpose='refund' THEN 'return' ELSE 'manual' END,
        auth.uid(),
        'manual'
    )
    RETURNING id INTO v_new_transaction_id;

    -- 3. Link to Payment Info & Update Order State
    IF p_payment_info_id IS NOT NULL THEN
         v_payment_info_id := p_payment_info_id;

    END IF;

    IF v_payment_info_id IS NOT NULL THEN
        IF p_purpose='refund' THEN
          IF p_amount>=0 OR p_request IS NULL THEN RAISE EXCEPTION 'REFUND_CASH_INVALID'; END IF;
          UPDATE eshop.transactions SET payment_info=v_payment_info_id WHERE id=v_new_transaction_id;
          INSERT INTO eshop.refund_settlements(transaction_id,request_id,actor) VALUES(v_new_transaction_id,p_request,auth.uid());
          PERFORM public.refresh_payment_info_totals_internal(v_payment_info_id);
          PERFORM public.reconcile_order_payment_internal_v1(v_order.id,'refund_fact');
        ELSE
          PERFORM public.apply_transaction_pairing(v_new_transaction_id,v_payment_info_id,
            CASE WHEN p_purpose='correct_record' THEN 'manual_cash_correction' ELSE 'manual_insert' END,'user');
        END IF;
    END IF;
    RETURN v_new_transaction_id;
END;
$$;

REVOKE ALL ON FUNCTION public.write_cash_movement_internal(numeric,text,bigint,text,timestamptz,text,bigint,text,uuid)
 FROM PUBLIC,anon,authenticated,service_role;
-- Released cash APIs and prepaid cash sales retain one ledger writer.
CREATE OR REPLACE FUNCTION public.insert_manual_transaction_internal_v1(
 p_amount numeric,p_currency text,p_unit_id bigint,p_variable_symbol text,p_date timestamptz,
 p_note text DEFAULT NULL,p_payment_info_id bigint DEFAULT NULL)
RETURNS bigint LANGUAGE sql SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT public.write_cash_movement_internal(p_amount,p_currency,p_unit_id,p_variable_symbol,p_date,p_note,p_payment_info_id,'correction',NULL);
$$;
REVOKE ALL ON FUNCTION public.insert_manual_transaction_internal_v1(numeric,text,bigint,text,timestamptz,text,bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_transactions/delete_manual_transaction_ws.sql
CREATE OR REPLACE FUNCTION public.delete_manual_transaction_ws(
  p_transaction_id bigint,
  p_payment_info_id bigint
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE source eshop.transactions; oid bigint;
BEGIN
  SELECT * INTO source FROM eshop.transactions WHERE id=p_transaction_id AND payment_info=p_payment_info_id;
  SELECT id INTO oid FROM eshop.orders WHERE payment_info=p_payment_info_id;
  IF source.id IS NULL OR oid IS NULL THEN RAISE EXCEPTION 'MANUAL_TRANSACTION_PAIRING_MISMATCH'; END IF;
  PERFORM public.check_order_is_mutable(oid);
  -- Released void RPC delegates to the same exact-source command. Preserve the
  -- original cash fact and reverse it once, instead of deleting financial history.
  PERFORM public.command_payment_operation(jsonb_build_object('operation','correct_record','method','cash','orderId',oid,
    'transactionId',source.id,'amount',(-source.amount)::text,'currency',trim(source.currency),
    'receivedAt',source.date AT TIME ZONE 'UTC','reason','Oprava původního hotovostního záznamu'),
    md5('legacy-manual-correction:'||source.id)::uuid);
END;
$$;

REVOKE ALL ON FUNCTION public.delete_manual_transaction_ws(bigint,bigint)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.delete_manual_transaction_ws(bigint,bigint)
  TO authenticated;

-- SOURCE: eshop_stripe/ingest.sql
-- Sole provider-to-domain write boundary. Raw signature verification and current
-- account-scoped provider reads happen in Edge; every effect below commits once.
CREATE OR REPLACE FUNCTION public.ingest_stripe_payment_internal(
 p_attempt uuid,p_lease uuid,p_event jsonb,p_facts jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE a eshop.stripe_checkout_attempts; c eshop.stripe_connections; o eshop.orders; pi eshop.payment_info;
 new_payment_ids text[]:='{}'; existing eshop.stripe_event_inbox; movement eshop.stripe_payment_movements; d eshop.stripe_disputes;
 fact jsonb; totals record; before_projection jsonb; projection jsonb; v_receipt jsonb; transition jsonb;
 command uuid; input_hash text; mutation_claim jsonb; before_users uuid[]; cancelled bigint[]; payment_time timestamptz;
 card_received numeric; card_refunded numeric; financial_conflict boolean;
 changed boolean:=false; observed timestamptz:=(p_facts->>'observedAt')::timestamptz;
 no_session boolean:=coalesce(p_facts->'noSessionVerified'='true'::jsonb,false);
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO STRICT a FROM eshop.stripe_checkout_attempts WHERE id=p_attempt;
 SELECT * INTO STRICT c FROM eshop.stripe_connections WHERE id=a.connection_id;
 IF p_event->>'id' IS NULL OR p_event->>'id' !~ '^evt_[A-Za-z0-9]+$'
  OR p_event->>'bodyHash' IS NULL OR p_event->>'bodyHash' !~ '^[a-f0-9]{64}$'
  OR p_event->>'accountId' IS DISTINCT FROM c.account_id OR (p_event->>'livemode')::boolean IS DISTINCT FROM a.livemode
  OR nullif(p_event->>'type','') IS NULL OR length(p_event->>'type')>100 THEN RAISE EXCEPTION 'STRIPE_EVENT_IDENTITY_INVALID'; END IF;
 SELECT * INTO existing FROM eshop.stripe_event_inbox WHERE connection_id=c.id AND event_id=p_event->>'id';
 IF FOUND THEN
  IF existing.body_sha256<>p_event->>'bodyHash' OR existing.receipt IS NULL THEN RAISE EXCEPTION 'STRIPE_EVENT_RECEIPT_INVALID'; END IF;
  RETURN existing.receipt;
 END IF;
 command:=(substr(encode(extensions.digest(c.id::text||':'||(p_event->>'id'),'sha256'),'hex'),1,32))::uuid;
 -- Event body identity is immutable; a replay may have newer provider reads.
 input_hash:=encode(extensions.digest(p_event::text,'sha256'),'hex');
 mutation_claim:=public.begin_anonymous_client_mutation_v1(command,'inventory.order.stripe_sync',
  (SELECT occasion FROM eshop.orders WHERE id=a.order_id),command,input_hash);
 IF mutation_claim->>'disposition'='replay' THEN RETURN mutation_claim->'response'; END IF;
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[a.order_id]);
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=a.order_id FOR UPDATE;
 SELECT * INTO STRICT pi FROM eshop.payment_info WHERE id=a.payment_info_id FOR UPDATE;
 SELECT * INTO STRICT a FROM eshop.stripe_checkout_attempts WHERE id=p_attempt FOR UPDATE;
 IF p_lease IS NULL OR a.lease_token IS NULL OR a.lease_expires_at IS NULL OR a.lease_token IS DISTINCT FROM p_lease OR a.lease_expires_at<=clock_timestamp()
  OR observed IS NULL OR observed>clock_timestamp()+interval '1 minute'
  OR observed<coalesce(a.last_synced_at,'-infinity') THEN RAISE EXCEPTION 'STRIPE_SYNC_LEASE_INVALID'; END IF;
 IF pi.id<>o.payment_info OR pi.payment_method<>'stripe' OR pi.stripe_connection_id<>c.id
  OR pi.amount*100<>a.amount_minor OR pi.currency_code<>a.currency
  OR NOT EXISTS(SELECT 1 FROM public.occasions WHERE id=o.occasion AND organization=a.organization_id AND unit=a.unit_id)
  OR (NOT no_session AND (p_facts->>'sessionId' IS NULL OR p_facts->>'sessionId' !~ '^cs_[A-Za-z0-9_]+$'))
  OR (no_session AND (a.session_id IS NOT NULL OR a.session_lookup_found IS NOT NULL OR p_facts->>'sessionId' IS NOT NULL
   OR p_facts->>'paymentIntentId' IS NOT NULL OR p_facts->>'sessionStatus' IS DISTINCT FROM 'expired'
   OR a.reservation_expires_at>clock_timestamp()
   OR p_event->>'type' IS DISTINCT FROM 'festapp.reconcile' OR p_facts->'movements'<>'[]'::jsonb OR p_facts->'disputes'<>'[]'::jsonb))
  OR (a.session_id IS NOT NULL AND a.session_id<>p_facts->>'sessionId')
  OR (a.payment_intent_id IS NOT NULL AND a.payment_intent_id IS DISTINCT FROM p_facts->>'paymentIntentId')
  OR p_facts->>'sessionStatus' IS NULL OR p_facts->>'sessionStatus' NOT IN ('open','complete','expired')
  OR jsonb_typeof(p_facts->'movements') IS DISTINCT FROM 'array' OR jsonb_array_length(p_facts->'movements')>501
  OR jsonb_typeof(p_facts->'disputes') IS DISTINCT FROM 'array' OR jsonb_array_length(p_facts->'disputes')>100 THEN
  RAISE EXCEPTION 'STRIPE_FACT_IDENTITY_INVALID'; END IF;
 IF p_facts->>'refundCursor' IS NOT NULL AND (p_facts->>'refundCursor' !~ '^re_[A-Za-z0-9]+$'
  OR p_facts->>'refundCursor'=a.refund_cursor) THEN RAISE EXCEPTION 'STRIPE_REFUND_CURSOR_INVALID'; END IF;
 before_projection:=public.stripe_order_payment_projection_internal(o.id);
 SELECT coalesce(array_agg(ou."user"),'{}'::uuid[]) INTO before_users FROM public.occasion_users ou WHERE ou.occasion=o.occasion;
 INSERT INTO eshop.stripe_event_inbox(connection_id,event_id,body_sha256,event_type,provider_created_at)
 VALUES(c.id,p_event->>'id',p_event->>'bodyHash',p_event->>'type',to_timestamp((p_event->>'created')::bigint));
 FOR fact IN SELECT value FROM jsonb_array_elements(p_facts->'movements') LOOP
  IF fact->>'kind' IS NULL OR fact->>'kind' NOT IN ('payment','refund') OR fact->>'currency' IS DISTINCT FROM a.currency
   OR (fact->>'amountMinor')::numeric IS NULL OR (fact->>'amountMinor')::numeric<>trunc((fact->>'amountMinor')::numeric)
   OR (fact->>'amountMinor')::bigint NOT BETWEEN 1 AND a.amount_minor
   OR (fact->>'kind'='payment' AND (fact->>'providerId' IS DISTINCT FROM p_facts->>'paymentIntentId' OR fact->>'providerId' !~ '^pi_[A-Za-z0-9]+$' OR (fact->>'amountMinor')::bigint<>a.amount_minor))
   OR (fact->>'kind'='refund' AND (fact->>'providerId' IS NULL OR fact->>'providerId' !~ '^re_[A-Za-z0-9]+$'))
   OR (fact->>'occurredAt')::bigint IS NULL OR (fact->>'occurredAt')::bigint<0 THEN RAISE EXCEPTION 'STRIPE_MOVEMENT_INVALID'; END IF;
  SELECT * INTO movement FROM eshop.stripe_payment_movements WHERE connection_id=c.id AND provider_id=fact->>'providerId' AND kind=fact->>'kind';
  IF FOUND THEN
   IF movement.attempt_id<>a.id OR movement.amount_minor<>(fact->>'amountMinor')::bigint OR movement.currency<>a.currency
    OR movement.occurred_at<>to_timestamp((fact->>'occurredAt')::bigint) THEN RAISE EXCEPTION 'STRIPE_MOVEMENT_CHANGED'; END IF;
  ELSE
   INSERT INTO eshop.stripe_payment_movements(connection_id,provider_id,attempt_id,kind,amount_minor,currency,occurred_at)
   VALUES(c.id,fact->>'providerId',a.id,fact->>'kind',(fact->>'amountMinor')::bigint,a.currency,to_timestamp((fact->>'occurredAt')::bigint));
   IF fact->>'kind'='payment' THEN
    new_payment_ids:=array_append(new_payment_ids,c.id::text||':'||(fact->>'providerId')||':payment');
   END IF;
   changed:=true;
  END IF;
 END LOOP;
 FOR fact IN SELECT value FROM jsonb_array_elements(p_facts->'disputes') LOOP
  IF fact->>'providerId' IS NULL OR fact->>'providerId' !~ '^(dp|du)_[A-Za-z0-9]+$'
   OR (fact->>'amountMinor') IS NULL OR (fact->>'amountMinor')::numeric<>trunc((fact->>'amountMinor')::numeric) OR (fact->>'amountMinor')::bigint NOT BETWEEN 1 AND a.amount_minor OR fact->>'currency' IS DISTINCT FROM a.currency
   OR fact->>'status' IS NULL OR fact->>'status' NOT IN ('warning_needs_response','warning_under_review','warning_closed','needs_response','under_review','won','lost') THEN
   RAISE EXCEPTION 'STRIPE_DISPUTE_INVALID'; END IF;
  SELECT * INTO d FROM eshop.stripe_disputes WHERE connection_id=c.id AND provider_id=fact->>'providerId';
  IF FOUND AND (d.attempt_id<>a.id OR d.amount_minor<>(fact->>'amountMinor')::bigint) THEN RAISE EXCEPTION 'STRIPE_DISPUTE_CHANGED'; END IF;
  IF d.status IS DISTINCT FROM fact->>'status' THEN changed:=true; END IF;
  INSERT INTO eshop.stripe_disputes(connection_id,provider_id,attempt_id,amount_minor,status,observed_at)
  VALUES(c.id,fact->>'providerId',a.id,(fact->>'amountMinor')::bigint,fact->>'status',observed)
  ON CONFLICT(connection_id,provider_id) DO UPDATE SET status=excluded.status,observed_at=excluded.observed_at;
 END LOOP;
 UPDATE eshop.stripe_checkout_attempts SET session_id=p_facts->>'sessionId',payment_intent_id=p_facts->>'paymentIntentId',refund_cursor=p_facts->>'refundCursor',
  session_lookup_cursor=NULL,session_lookup_found=NULL WHERE id=a.id;
 BEGIN
  transition:=public.apply_provider_payment_effects_internal('stripe',a.id,p_event->>'id',before_projection,p_facts->>'sessionStatus'='expired');
  PERFORM public.publish_new_provider_payment_webhooks_internal('stripe',a.id,new_payment_ids);
 EXCEPTION WHEN raise_exception THEN
  -- Retained service RPC diagnostic; domain behavior still has one owner.
  IF SQLERRM='PAYMENT_PAID_TRANSITION_FAILED' THEN RAISE EXCEPTION 'STRIPE_PAID_TRANSITION_FAILED'; END IF;
  RAISE;
 END;
 projection:=transition->'payment';changed:=changed OR (transition->>'changed')::boolean;
 UPDATE eshop.stripe_checkout_attempts SET last_synced_at=observed,lease_token=NULL,lease_expires_at=NULL,reconcile_failures=0,
  next_reconcile_at=clock_timestamp()+CASE WHEN refund_cursor IS NOT NULL THEN interval '10 seconds' WHEN state IN ('paid','action_required') THEN interval '1 day' ELSE interval '2 minutes' END WHERE id=a.id;
 v_receipt:=public.complete_profile_inventory_membership_mutation_v1(command,o.occasion,'inventory.order.stripe_sync',
  CASE WHEN changed THEN jsonb_build_array(jsonb_build_object('entityType','order','entityId',o.id,'operation','update',
   'safeLabel','Card payment update','changedFields',jsonb_build_array('payment','state','tickets','admission','allocations'))) ELSE '[]'::jsonb END,
  before_users,jsonb_build_object('committed',true,'payment',projection),'service');
 UPDATE eshop.stripe_event_inbox SET committed_at=clock_timestamp(),receipt=v_receipt WHERE connection_id=c.id AND event_id=p_event->>'id';
 PERFORM public.notification_center_order_state_internal(o.id);
 PERFORM public.notification_center_order_capacity_internal(o.id);
 RETURN v_receipt;
END $$;
REVOKE ALL ON FUNCTION public.ingest_stripe_payment_internal(uuid,uuid,jsonb,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ingest_stripe_payment_internal(uuid,uuid,jsonb,jsonb) TO service_role;

-- SOURCE: eshop_barion/runtime.sql
-- Single service boundary. Every operation checks service role; browser tokens
-- are independently scoped/hashed and never treated as account credentials.
CREATE OR REPLACE FUNCTION public.barion_runtime_internal(p_operation text,p_args jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE a eshop.barion_attempts; c eshop.barion_connections; cap eshop.barion_capabilities;
 new_payment_ids text[]:='{}'; lease uuid; facts jsonb; tx jsonb; existing eshop.barion_movements; before_projection jsonb; source jsonb;
 result jsonb; digest text; seconds integer; total bigint; refunded bigint; held boolean:=false; stamp timestamptz:=clock_timestamp();
BEGIN
 PERFORM public.require_service_role();
 IF p_operation='recoverable' THEN
  RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object('attemptId',q.id,'accountId',q.account_id)),'[]') FROM (
   SELECT a.id,c.account_id FROM eshop.barion_attempts a JOIN eshop.barion_connections c ON c.id=a.connection_id
   WHERE a.next_reconcile_at<=stamp AND (a.lease_expires_at IS NULL OR a.lease_expires_at<=stamp)
   ORDER BY a.next_reconcile_at,a.id LIMIT 10) q);
 ELSIF p_operation='callback_schedule' THEN
  IF p_args->>'paymentId' IS NULL OR p_args->>'paymentId' !~ '^[a-f0-9]{32}$' THEN RAISE EXCEPTION 'BARION_CALLBACK_INVALID'; END IF;
  -- Coalesce bursts; callback cannot cause a remote create or overwrite facts.
  UPDATE eshop.barion_attempts SET next_reconcile_at=least(next_reconcile_at,greatest(stamp,coalesce(last_synced_at,'-infinity')+interval '6 seconds')) WHERE remote_id=p_args->>'paymentId';
  RETURN NULL;
 ELSIF p_operation='purge' THEN
  WITH selected AS (SELECT s.attempt_id FROM eshop.barion_sources s JOIN eshop.barion_capabilities c USING(token_hash) WHERE c.expires_at<=stamp ORDER BY c.expires_at LIMIT 100),
   removed AS (DELETE FROM eshop.barion_sources WHERE attempt_id IN(SELECT attempt_id FROM selected) RETURNING 1) SELECT count(*) INTO total FROM removed;
  RETURN to_jsonb(total);
 END IF;
 IF p_operation IN ('claim_checkout','read','handoff') THEN
  IF p_args->>'token' IS NULL OR p_args->>'token' !~ '^[a-f0-9]{64}$' THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
  SELECT * INTO cap FROM eshop.barion_capabilities WHERE token_hash=encode(extensions.digest(p_args->>'token','sha256'),'hex')
   AND scope=CASE p_operation WHEN 'claim_checkout' THEN 'order_pay' WHEN 'handoff' THEN 'handoff' ELSE p_args->>'scope' END AND expires_at>stamp;
  IF cap.token_hash IS NULL OR (p_operation='read' AND p_args->>'scope' NOT IN ('order_pay','return_read')) THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
  SELECT * INTO STRICT a FROM eshop.barion_attempts WHERE id=cap.attempt_id;
 ELSIF p_operation IN ('source','attach_handoff') THEN SELECT * INTO STRICT a FROM eshop.barion_attempts WHERE order_id=(p_args->>'orderId')::bigint;
 ELSE SELECT * INTO STRICT a FROM eshop.barion_attempts WHERE id=(p_args->>'attemptId')::uuid; END IF;
 SELECT * INTO STRICT c FROM eshop.barion_connections WHERE id=a.connection_id;
 IF p_operation='read' THEN RETURN public.provider_order_payment_projection_internal(a.order_id)
   ||CASE WHEN cap.scope='return_read' THEN public.form_payment_return_measurement_internal(a.order_id) ELSE '{}'::jsonb END;
 ELSIF p_operation='source' THEN
  SELECT jsonb_build_object('sealed',s.sealed,'contentHash',s.content_hash,'tokenHash',s.token_hash,
   'payBaseUrl',regexp_replace(a.return_base_url,'/payments/barion/return$','/payments/barion/pay'),'payment',public.provider_order_payment_projection_internal(a.order_id)) INTO result
  FROM eshop.barion_sources s JOIN eshop.barion_capabilities pc USING(token_hash)
   WHERE s.attempt_id=a.id AND s.command_id=(p_args->>'commandId')::uuid AND pc.scope='order_pay' AND pc.expires_at>stamp;
  IF result IS NULL THEN RETURN jsonb_build_object('payment',public.provider_order_payment_projection_internal(a.order_id)); END IF;
  RETURN result;
 ELSIF p_operation='attach_handoff' THEN
  IF p_args->>'tokenHash' IS NULL OR p_args->>'tokenHash' !~ '^[a-f0-9]{64}$' OR NOT EXISTS(SELECT 1 FROM eshop.barion_sources WHERE attempt_id=a.id AND command_id=(p_args->>'commandId')::uuid) THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
  INSERT INTO eshop.barion_capabilities(token_hash,attempt_id,scope,expires_at) VALUES(p_args->>'tokenHash',a.id,'handoff',least(a.reservation_expires_at,stamp+interval '30 minutes')) ON CONFLICT DO NOTHING;
  RETURN NULL;
 END IF;
 IF p_operation='claim_checkout' THEN PERFORM public.payment_policy_fence_internal(a.organization_id); END IF;
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[a.order_id]);
 PERFORM 1 FROM eshop.orders WHERE id=a.order_id FOR UPDATE;
 PERFORM 1 FROM eshop.payment_info WHERE id=a.payment_info_id FOR UPDATE;
 SELECT * INTO STRICT a FROM eshop.barion_attempts WHERE id=a.id FOR UPDATE;
 IF NOT EXISTS(SELECT 1 FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info JOIN public.occasions oc ON oc.id=o.occasion
  WHERE o.id=a.order_id AND pi.id=a.payment_info_id AND pi.payment_method='barion' AND pi.barion_connection_id=a.connection_id
   AND pi.amount*100=a.amount_minor AND pi.currency_code=a.currency AND oc.organization=a.organization_id AND oc.unit=a.unit_id) THEN RAISE EXCEPTION 'BARION_SCOPE_INVALID'; END IF;
 before_projection:=public.provider_order_payment_projection_internal(a.order_id);
 IF p_operation='handoff' THEN
  IF p_args->'consume'='true'::jsonb THEN
   UPDATE eshop.barion_capabilities SET consumed_at=stamp WHERE token_hash=cap.token_hash AND consumed_at IS NULL AND expires_at>stamp;
   IF NOT FOUND THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
   SELECT jsonb_build_object('sealed',sealed,'contentHash',content_hash,'tokenHash',token_hash) INTO source FROM eshop.barion_sources WHERE attempt_id=a.id;
   RETURN jsonb_build_object('source',source);
  END IF;
  RETURN jsonb_build_object('payment',before_projection);
 ELSIF p_operation IN ('claim_checkout','claim_sync') THEN
  IF p_operation='claim_checkout' AND public.payment_collection_action_internal(a.order_id)->'allowed' IS DISTINCT FROM 'true'::jsonb THEN RETURN jsonb_build_object('providerId','barion','disposition','read','payment',before_projection); END IF;
  IF p_operation='claim_sync' AND p_args->>'accountId' IS DISTINCT FROM c.account_id THEN RAISE EXCEPTION 'BARION_SCOPE_INVALID'; END IF;
  IF a.lease_expires_at>stamp OR coalesce(a.last_synced_at,'-infinity')>stamp-interval '6 seconds' THEN
   RETURN jsonb_build_object('providerId','barion','disposition','busy','payment',before_projection); END IF;
  IF p_operation='claim_checkout' AND (a.reservation_expires_at<=stamp OR before_projection->>'status' NOT IN ('open','preparing')) THEN
   RETURN jsonb_build_object('providerId','barion','disposition','read','payment',before_projection); END IF;
  SELECT jsonb_build_object('sealed',sealed,'contentHash',content_hash,'tokenHash',token_hash) INTO source FROM eshop.barion_sources WHERE attempt_id=a.id;
  IF p_operation='claim_checkout' AND a.remote_id IS NULL AND (a.dispatched_at IS NOT NULL OR source IS NULL OR NOT c.enabled) THEN
   RETURN jsonb_build_object('providerId','barion','disposition','busy','payment',before_projection); END IF;
  IF p_operation='claim_checkout' THEN
   PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('barion.checkout',a.unit_id,a.organization_id),
    jsonb_build_object('actor',cap.token_hash,'unit',a.unit_id,'organization',a.organization_id));
  END IF;
  lease:=extensions.gen_random_uuid();
  UPDATE eshop.barion_attempts SET lease_token=lease,lease_expires_at=stamp+interval '120 seconds',
   dispatched_at=CASE WHEN p_operation='claim_checkout' AND remote_id IS NULL THEN coalesce(dispatched_at,stamp) ELSE dispatched_at END,
   state=CASE WHEN p_operation='claim_checkout' AND remote_id IS NULL THEN 'uncertain' ELSE state END WHERE id=a.id;
  RETURN jsonb_build_object('providerId','barion','disposition','dispatch','lease',lease,'checkoutId',a.remote_id,'connectorState','{}'::jsonb,'source',source,'returnBaseUrl',a.return_base_url,
   'snapshot',jsonb_build_object('attemptId',a.id,'accountId',c.account_id,'livemode',false,'amountMinor',a.amount_minor,'currency',a.currency,
    'orderReference','Order '||(SELECT order_symbol FROM eshop.orders WHERE id=a.order_id),'createdAt',extract(epoch FROM a.created_at)::bigint,
    'expiresAt',extract(epoch FROM a.reservation_expires_at)::bigint,'idempotencyKey',a.id,'locale',a.locale));
 END IF;
 IF p_args->>'lease' IS NULL OR a.lease_token IS NULL OR a.lease_token IS DISTINCT FROM (p_args->>'lease')::uuid OR a.lease_expires_at<=stamp THEN RAISE EXCEPTION 'BARION_LEASE_LOST'; END IF;
 IF p_operation='commit_checkout' THEN
  facts:=p_args->'checkout';
  IF facts->>'id' IS NULL OR facts->>'id' !~ '^[a-f0-9]{32}$' OR (a.remote_id IS NOT NULL AND a.remote_id<>facts->>'id')
   OR facts->>'url' IS DISTINCT FROM ('https://secure.test.barion.com/Pay?Id='||(facts->>'id'))
   OR (facts->>'expiresAt')::bigint IS DISTINCT FROM extract(epoch FROM a.reservation_expires_at)::bigint THEN RAISE EXCEPTION 'BARION_CHECKOUT_INVALID'; END IF;
  UPDATE eshop.barion_attempts SET remote_id=facts->>'id',checkout_url=facts->>'url',reconcile_failures=0,state=CASE WHEN state IN ('preparing','uncertain') THEN 'open' ELSE state END,
   lease_token=NULL,lease_expires_at=NULL,next_reconcile_at=stamp+interval '6 seconds' WHERE id=a.id;
 ELSIF p_operation IN ('fail','defer') THEN
  seconds:=CASE WHEN p_operation='fail' THEN 60 ELSE (p_args->>'seconds')::integer END;
  IF seconds IS NULL OR seconds NOT BETWEEN 1 AND 3600 THEN RAISE EXCEPTION 'BARION_RECOVERY_INVALID'; END IF;
  IF p_operation='defer' THEN
   PERFORM public.apply_provider_payment_effects_internal('barion',a.id,'unresolved:'||a.id,before_projection,false,true);
  END IF;
  UPDATE eshop.barion_attempts SET lease_token=NULL,lease_expires_at=NULL,reconcile_failures=reconcile_failures+1,next_reconcile_at=stamp+make_interval(secs=>seconds) WHERE id=a.id;
 ELSIF p_operation='ingest' THEN
  facts:=p_args->'facts';
  IF facts->>'checkoutId' IS NULL OR facts->>'checkoutId' !~ '^[a-f0-9]{32}$' OR facts->>'paymentId' IS DISTINCT FROM facts->>'checkoutId'
   OR (a.remote_id IS NOT NULL AND a.remote_id<>facts->>'checkoutId')
   OR facts->>'checkoutStatus' IS NULL OR facts->>'checkoutStatus' NOT IN ('open','complete','expired')
   OR jsonb_typeof(facts->'movements') IS DISTINCT FROM 'array' OR jsonb_array_length(facts->'movements')>100
   OR jsonb_typeof(facts->'disputes') IS DISTINCT FROM 'array' OR jsonb_array_length(facts->'disputes')>1
   OR facts ? 'noCheckoutVerified' THEN RAISE EXCEPTION 'BARION_FACTS_INVALID'; END IF;
  -- An incomplete or changed history never subtracts a previously proved fact.
  held:=a.financial_hold OR jsonb_array_length(facts->'disputes')>0 OR EXISTS(
   SELECT 1 FROM eshop.barion_movements m WHERE m.attempt_id=a.id AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(facts->'movements') x WHERE x->>'providerId'=m.provider_id));
  FOR tx IN SELECT * FROM jsonb_array_elements(facts->'movements') LOOP
   IF tx->>'providerId' IS NULL OR tx->>'providerId' !~ '^[a-f0-9]{32}$' OR tx->>'kind' IS NULL OR tx->>'kind' NOT IN ('payment','refund')
    OR jsonb_typeof(tx->'amountMinor') IS DISTINCT FROM 'number' OR (tx->>'amountMinor')::numeric<>trunc((tx->>'amountMinor')::numeric)
    OR (tx->>'amountMinor')::numeric NOT BETWEEN 1 AND a.amount_minor OR tx->>'currency' IS DISTINCT FROM a.currency
    OR jsonb_typeof(tx->'occurredAt') IS DISTINCT FROM 'number' OR (tx->>'occurredAt')::numeric<>trunc((tx->>'occurredAt')::numeric)
    OR (tx->>'occurredAt')::bigint<extract(epoch FROM a.created_at)::bigint OR (tx->>'occurredAt')::bigint>extract(epoch FROM stamp+interval '1 minute')::bigint
    THEN RAISE EXCEPTION 'BARION_MOVEMENT_INVALID'; END IF;
   SELECT * INTO existing FROM eshop.barion_movements WHERE connection_id=c.id AND provider_id=tx->>'providerId';
   IF FOUND THEN
    IF existing.attempt_id<>a.id OR existing.kind<>tx->>'kind' OR existing.amount_minor<>(tx->>'amountMinor')::bigint OR existing.currency<>tx->>'currency'
      OR existing.occurred_at<>to_timestamp((tx->>'occurredAt')::bigint) THEN RAISE EXCEPTION 'BARION_MOVEMENT_CONFLICT'; END IF;
   ELSE
    INSERT INTO eshop.barion_movements VALUES(a.id,c.id,tx->>'providerId',tx->>'kind',(tx->>'amountMinor')::bigint,a.currency,to_timestamp((tx->>'occurredAt')::bigint));
    IF tx->>'kind'='payment' THEN
     new_payment_ids:=array_append(new_payment_ids,c.id::text||':'||(tx->>'providerId')||':payment');
    END IF;
   END IF;
  END LOOP;
  SELECT coalesce(sum(amount_minor) FILTER(WHERE kind='payment'),0),coalesce(sum(amount_minor) FILTER(WHERE kind='refund'),0) INTO total,refunded FROM eshop.barion_movements WHERE attempt_id=a.id;
  IF total NOT IN (0,a.amount_minor) OR refunded>total THEN RAISE EXCEPTION 'BARION_TOTALS_INVALID'; END IF;
  digest:=encode(extensions.digest(facts::text,'sha256'),'hex');
  INSERT INTO eshop.barion_observations(attempt_id,digest,facts) VALUES(a.id,digest,facts) ON CONFLICT DO NOTHING;
  UPDATE eshop.barion_attempts SET remote_id=facts->>'checkoutId',financial_hold=held,last_synced_at=stamp,reconcile_failures=0,
   state=CASE WHEN state IN ('preparing','uncertain') THEN 'open' ELSE state END WHERE id=a.id;
  PERFORM public.apply_provider_payment_effects_internal('barion',a.id,digest,before_projection,facts->>'checkoutStatus'='expired',false);
  PERFORM public.publish_new_provider_payment_webhooks_internal('barion',a.id,new_payment_ids);
  UPDATE eshop.barion_attempts SET lease_token=NULL,lease_expires_at=NULL,next_reconcile_at=stamp+CASE WHEN total>0 THEN interval '15 minutes' ELSE interval '1 minute' END WHERE id=a.id;
 ELSE RAISE EXCEPTION 'BARION_RUNTIME_OPERATION_UNSUPPORTED';
 END IF;
 PERFORM public.notification_center_provider_connection_internal('barion',a.connection_id);
 RETURN jsonb_build_object('committed',true,'payment',public.provider_order_payment_projection_internal(a.order_id));
END $$;
REVOKE ALL ON FUNCTION public.barion_runtime_internal(text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.barion_runtime_internal(text,jsonb) TO service_role;

-- SOURCE: eshop_gopay/runtime.sql
-- Single service boundary. Every operation checks service role; browser tokens
-- are independently scoped/hashed and never treated as account credentials.
CREATE OR REPLACE FUNCTION public.gopay_runtime_internal(p_operation text,p_args jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE a eshop.gopay_attempts; c eshop.gopay_connections; cap eshop.gopay_capabilities;
 new_payment_ids text[]:='{}'; lease uuid; facts jsonb; tx jsonb; existing eshop.gopay_movements; before_projection jsonb; source jsonb;
 result jsonb; digest text; seconds integer; total bigint; refunded bigint; held boolean:=false; stamp timestamptz:=clock_timestamp();
BEGIN
 PERFORM public.require_service_role();
 IF p_operation='recoverable' THEN
  RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object('attemptId',q.id,'accountId',q.account_id)),'[]') FROM (
   SELECT attempt_row.id,connection_row.account_id
   FROM eshop.gopay_attempts attempt_row
   JOIN eshop.gopay_connections connection_row ON connection_row.id=attempt_row.connection_id
   WHERE attempt_row.next_reconcile_at<=stamp AND (attempt_row.lease_expires_at IS NULL OR attempt_row.lease_expires_at<=stamp)
   ORDER BY attempt_row.next_reconcile_at,attempt_row.id LIMIT 10) q);
 ELSIF p_operation='callback_schedule' THEN
  IF p_args->>'paymentId' IS NULL OR p_args->>'paymentId' !~ '^[1-9][0-9]{0,15}$' THEN RAISE EXCEPTION 'GOPAY_CALLBACK_INVALID'; END IF;
  -- Coalesce bursts; callback cannot cause a remote create or overwrite facts.
  UPDATE eshop.gopay_attempts SET next_reconcile_at=least(next_reconcile_at,greatest(stamp,coalesce(last_synced_at,'-infinity')+interval '6 seconds')) WHERE remote_id=p_args->>'paymentId';
  RETURN NULL;
 ELSIF p_operation='purge' THEN
  WITH selected AS (
   SELECT source_row.attempt_id FROM eshop.gopay_sources source_row
   JOIN eshop.gopay_capabilities capability_row USING(token_hash)
   WHERE capability_row.expires_at<=stamp ORDER BY capability_row.expires_at LIMIT 100),
   removed AS (DELETE FROM eshop.gopay_sources WHERE attempt_id IN(SELECT attempt_id FROM selected) RETURNING 1) SELECT count(*) INTO total FROM removed;
  RETURN to_jsonb(total);
 END IF;
 IF p_operation IN ('claim_checkout','read','handoff') THEN
  IF p_args->>'token' IS NULL OR p_args->>'token' !~ '^[a-f0-9]{64}$' THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
  SELECT * INTO cap FROM eshop.gopay_capabilities WHERE token_hash=encode(extensions.digest(p_args->>'token','sha256'),'hex')
   AND scope=CASE p_operation WHEN 'claim_checkout' THEN 'order_pay' WHEN 'handoff' THEN 'handoff' ELSE p_args->>'scope' END AND expires_at>stamp;
  IF cap.token_hash IS NULL OR (p_operation='read' AND p_args->>'scope' NOT IN ('order_pay','return_read')) THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
  SELECT * INTO STRICT a FROM eshop.gopay_attempts WHERE id=cap.attempt_id;
 ELSIF p_operation IN ('source','attach_handoff') THEN SELECT * INTO STRICT a FROM eshop.gopay_attempts WHERE order_id=(p_args->>'orderId')::bigint;
 ELSE SELECT * INTO STRICT a FROM eshop.gopay_attempts WHERE id=(p_args->>'attemptId')::uuid; END IF;
 SELECT * INTO STRICT c FROM eshop.gopay_connections WHERE id=a.connection_id;
 IF p_operation='read' THEN
  IF cap.scope='return_read' AND a.remote_id IS NOT NULL THEN
   UPDATE eshop.gopay_capabilities SET consumed_at=stamp WHERE token_hash=cap.token_hash AND consumed_at IS NULL;
   IF FOUND THEN
    UPDATE eshop.gopay_attempts SET next_reconcile_at=least(next_reconcile_at,greatest(stamp,coalesce(last_synced_at,'-infinity')+interval '6 seconds')) WHERE id=a.id;
   END IF;
  END IF;
  RETURN public.provider_order_payment_projection_internal(a.order_id)
   ||CASE WHEN cap.scope='return_read' THEN public.form_payment_return_measurement_internal(a.order_id) ELSE '{}'::jsonb END;
 ELSIF p_operation='source' THEN
  SELECT jsonb_build_object('sealed',s.sealed,'contentHash',s.content_hash,'tokenHash',s.token_hash,
   'payBaseUrl',regexp_replace(a.return_base_url,'/payments/gopay/return$','/payments/gopay/pay'),'payment',public.provider_order_payment_projection_internal(a.order_id)) INTO result
  FROM eshop.gopay_sources s JOIN eshop.gopay_capabilities pc USING(token_hash)
   WHERE s.attempt_id=a.id AND s.command_id=(p_args->>'commandId')::uuid AND pc.scope='order_pay' AND pc.expires_at>stamp;
  IF result IS NULL THEN RETURN jsonb_build_object('payment',public.provider_order_payment_projection_internal(a.order_id)); END IF;
  RETURN result;
 ELSIF p_operation='attach_handoff' THEN
  IF p_args->>'tokenHash' IS NULL OR p_args->>'tokenHash' !~ '^[a-f0-9]{64}$' OR NOT EXISTS(SELECT 1 FROM eshop.gopay_sources WHERE attempt_id=a.id AND command_id=(p_args->>'commandId')::uuid) THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
  INSERT INTO eshop.gopay_capabilities(token_hash,attempt_id,scope,expires_at) VALUES(p_args->>'tokenHash',a.id,'handoff',least(a.reservation_expires_at,stamp+interval '30 minutes')) ON CONFLICT DO NOTHING;
  RETURN NULL;
 END IF;
 IF p_operation='claim_checkout' THEN PERFORM public.payment_policy_fence_internal(a.organization_id); END IF;
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[a.order_id]);
 PERFORM 1 FROM eshop.orders WHERE id=a.order_id FOR UPDATE;
 PERFORM 1 FROM eshop.payment_info WHERE id=a.payment_info_id FOR UPDATE;
 SELECT * INTO STRICT a FROM eshop.gopay_attempts WHERE id=a.id FOR UPDATE;
 IF NOT EXISTS(SELECT 1 FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info JOIN public.occasions oc ON oc.id=o.occasion
  WHERE o.id=a.order_id AND pi.id=a.payment_info_id AND pi.payment_method='gopay' AND pi.gopay_connection_id=a.connection_id
   AND pi.amount*100=a.amount_minor AND pi.currency_code=a.currency AND oc.organization=a.organization_id AND oc.unit=a.unit_id) THEN RAISE EXCEPTION 'GOPAY_SCOPE_INVALID'; END IF;
 before_projection:=public.provider_order_payment_projection_internal(a.order_id);
 IF p_operation='handoff' THEN
  IF p_args->'consume'='true'::jsonb THEN
   UPDATE eshop.gopay_capabilities SET consumed_at=stamp WHERE token_hash=cap.token_hash AND consumed_at IS NULL AND expires_at>stamp;
   IF NOT FOUND THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
   SELECT jsonb_build_object('sealed',sealed,'contentHash',content_hash,'tokenHash',token_hash) INTO source FROM eshop.gopay_sources WHERE attempt_id=a.id;
   RETURN jsonb_build_object('source',source);
  END IF;
  RETURN jsonb_build_object('payment',before_projection);
 ELSIF p_operation IN ('claim_checkout','claim_sync') THEN
  IF p_operation='claim_checkout' AND public.payment_collection_action_internal(a.order_id)->'allowed' IS DISTINCT FROM 'true'::jsonb THEN RETURN jsonb_build_object('providerId','gopay','disposition','read','payment',before_projection); END IF;
  IF p_operation='claim_sync' AND p_args->>'accountId' IS DISTINCT FROM c.account_id THEN RAISE EXCEPTION 'GOPAY_SCOPE_INVALID'; END IF;
  IF a.lease_expires_at>stamp OR coalesce(a.last_synced_at,'-infinity')>stamp-interval '6 seconds' THEN
   RETURN jsonb_build_object('providerId','gopay','disposition','busy','payment',before_projection); END IF;
  IF p_operation='claim_checkout' AND (a.reservation_expires_at<=stamp OR before_projection->>'status' NOT IN ('open','preparing')) THEN
   RETURN jsonb_build_object('providerId','gopay','disposition','read','payment',before_projection); END IF;
  SELECT jsonb_build_object('sealed',sealed,'contentHash',content_hash,'tokenHash',token_hash) INTO source FROM eshop.gopay_sources WHERE attempt_id=a.id;
  IF p_operation='claim_checkout' AND a.remote_id IS NULL AND (a.dispatched_at IS NOT NULL OR source IS NULL OR NOT c.enabled) THEN
   RETURN jsonb_build_object('providerId','gopay','disposition','busy','payment',before_projection); END IF;
  IF p_operation='claim_checkout' THEN
   PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('gopay.checkout',a.unit_id,a.organization_id),
    jsonb_build_object('actor',cap.token_hash,'unit',a.unit_id,'organization',a.organization_id));
  END IF;
  lease:=extensions.gen_random_uuid();
  UPDATE eshop.gopay_attempts SET lease_token=lease,lease_expires_at=stamp+interval '120 seconds',
   dispatched_at=CASE WHEN p_operation='claim_checkout' AND remote_id IS NULL THEN coalesce(dispatched_at,stamp) ELSE dispatched_at END,
   next_reconcile_at=stamp+interval '120 seconds',
   state=CASE WHEN p_operation='claim_checkout' AND remote_id IS NULL THEN 'uncertain' ELSE state END WHERE id=a.id;
  RETURN jsonb_build_object('providerId','gopay','disposition','dispatch','lease',lease,'checkoutId',a.remote_id,'connectorState',jsonb_build_object('paidObservedAt',(
    SELECT extract(epoch FROM occurred_at)::bigint::text FROM eshop.gopay_movements WHERE attempt_id=a.id AND kind='payment'
   )),'source',source,'returnBaseUrl',a.return_base_url,
   'snapshot',jsonb_build_object('attemptId',a.id,'accountId',c.account_id,'livemode',false,'amountMinor',a.amount_minor,'currency',a.currency,
    'orderReference','Order '||(SELECT order_symbol FROM eshop.orders WHERE id=a.order_id),'createdAt',extract(epoch FROM a.created_at)::bigint,
    'expiresAt',extract(epoch FROM a.reservation_expires_at)::bigint,'idempotencyKey',a.id,'locale',a.locale));
 END IF;
 IF p_args->>'lease' IS NULL OR a.lease_token IS NULL OR a.lease_token IS DISTINCT FROM (p_args->>'lease')::uuid OR a.lease_expires_at<=stamp THEN RAISE EXCEPTION 'GOPAY_LEASE_LOST'; END IF;
 IF p_operation='commit_checkout' THEN
  facts:=p_args->'checkout';
  IF facts->>'id' IS NULL OR facts->>'id' !~ '^[1-9][0-9]{0,15}$' OR (a.remote_id IS NOT NULL AND a.remote_id<>facts->>'id')
   OR (facts->>'url' IS NULL OR facts->>'url' !~ '^https://gw\.sandbox\.gopay\.com/(gw|gw-ui/rest)/v3/[A-Za-z0-9_-]+$')
   OR (facts->>'expiresAt')::bigint IS DISTINCT FROM extract(epoch FROM a.reservation_expires_at)::bigint THEN RAISE EXCEPTION 'GOPAY_CHECKOUT_INVALID'; END IF;
  UPDATE eshop.gopay_attempts SET remote_id=facts->>'id',checkout_url=facts->>'url',reconcile_failures=0,state=CASE WHEN state IN ('preparing','uncertain') THEN 'open' ELSE state END,
   lease_token=NULL,lease_expires_at=NULL,next_reconcile_at=least(a.reservation_expires_at,
    CASE WHEN next_reconcile_at<a.lease_expires_at THEN next_reconcile_at ELSE 'infinity' END) WHERE id=a.id;
 ELSIF p_operation IN ('fail','defer') THEN
  seconds:=CASE WHEN p_operation='fail' THEN 60 ELSE (p_args->>'seconds')::integer END;
  IF seconds IS NULL OR seconds NOT BETWEEN 1 AND 3600 THEN RAISE EXCEPTION 'GOPAY_RECOVERY_INVALID'; END IF;
  IF p_operation='defer' THEN
   PERFORM public.apply_provider_payment_effects_internal('gopay',a.id,'unresolved:'||a.id,before_projection,false,true);
  END IF;
  UPDATE eshop.gopay_attempts SET lease_token=NULL,lease_expires_at=NULL,reconcile_failures=reconcile_failures+1,next_reconcile_at=stamp+make_interval(secs=>seconds) WHERE id=a.id;
 ELSIF p_operation='ingest' THEN
  facts:=p_args->'facts';
  IF facts->>'checkoutId' IS NULL OR facts->>'checkoutId' !~ '^[1-9][0-9]{0,15}$' OR facts->>'paymentId' IS DISTINCT FROM facts->>'checkoutId'
   OR a.remote_id IS DISTINCT FROM facts->>'checkoutId'
   OR facts->>'checkoutStatus' IS NULL OR facts->>'checkoutStatus' NOT IN ('open','complete','expired')
   OR jsonb_typeof(facts->'movements') IS DISTINCT FROM 'array' OR jsonb_array_length(facts->'movements')>100
   OR jsonb_typeof(facts->'disputes') IS DISTINCT FROM 'array' OR jsonb_array_length(facts->'disputes')>1
   OR coalesce(facts#>>'{connectorState,goPayState}','') NOT IN ('CREATED','PAYMENT_METHOD_CHOSEN','PAID','CANCELED','TIMEOUTED','PARTIALLY_REFUNDED','REFUNDED')
   OR facts ? 'noCheckoutVerified' THEN RAISE EXCEPTION 'GOPAY_FACTS_INVALID'; END IF;
  -- An incomplete or changed history never subtracts a previously proved fact.
  held:=a.financial_hold OR jsonb_array_length(facts->'disputes')>0 OR EXISTS(
   SELECT 1 FROM eshop.gopay_movements m WHERE m.attempt_id=a.id AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(facts->'movements') x WHERE x->>'providerId'=m.provider_id));
  FOR tx IN SELECT * FROM jsonb_array_elements(facts->'movements') LOOP
   IF tx->>'providerId' IS NULL OR tx->>'providerId' !~ '^[1-9][0-9]{0,15}$' OR tx->>'kind' IS NULL OR tx->>'kind' NOT IN ('payment','refund')
    OR jsonb_typeof(tx->'amountMinor') IS DISTINCT FROM 'number' OR (tx->>'amountMinor')::numeric<>trunc((tx->>'amountMinor')::numeric)
    OR (tx->>'amountMinor')::numeric NOT BETWEEN 1 AND a.amount_minor OR tx->>'currency' IS DISTINCT FROM a.currency
    OR jsonb_typeof(tx->'occurredAt') IS DISTINCT FROM 'number' OR (tx->>'occurredAt')::numeric<>trunc((tx->>'occurredAt')::numeric)
    OR (tx->>'occurredAt')::bigint<extract(epoch FROM a.created_at)::bigint OR (tx->>'occurredAt')::bigint>extract(epoch FROM stamp+interval '1 minute')::bigint
    THEN RAISE EXCEPTION 'GOPAY_MOVEMENT_INVALID'; END IF;
   SELECT * INTO existing FROM eshop.gopay_movements WHERE connection_id=c.id AND provider_id=tx->>'providerId';
   IF FOUND THEN
    IF existing.attempt_id<>a.id OR existing.kind<>tx->>'kind' OR existing.amount_minor<>(tx->>'amountMinor')::bigint OR existing.currency<>tx->>'currency'
      OR existing.occurred_at<>to_timestamp((tx->>'occurredAt')::bigint) THEN RAISE EXCEPTION 'GOPAY_MOVEMENT_CONFLICT'; END IF;
   ELSE
    INSERT INTO eshop.gopay_movements VALUES(a.id,c.id,tx->>'providerId',tx->>'kind',(tx->>'amountMinor')::bigint,a.currency,to_timestamp((tx->>'occurredAt')::bigint));
    IF tx->>'kind'='payment' THEN
     new_payment_ids:=array_append(new_payment_ids,c.id::text||':'||(tx->>'providerId')||':payment');
    END IF;
   END IF;
  END LOOP;
  SELECT coalesce(sum(amount_minor) FILTER(WHERE kind='payment'),0),coalesce(sum(amount_minor) FILTER(WHERE kind='refund'),0) INTO total,refunded FROM eshop.gopay_movements WHERE attempt_id=a.id;
  IF total NOT IN (0,a.amount_minor) OR refunded>total THEN RAISE EXCEPTION 'GOPAY_TOTALS_INVALID'; END IF;
  digest:=encode(extensions.digest(facts::text,'sha256'),'hex');
  INSERT INTO eshop.gopay_observations(attempt_id,digest,facts) VALUES(a.id,digest,facts) ON CONFLICT DO NOTHING;
  UPDATE eshop.gopay_attempts SET remote_id=facts->>'checkoutId',financial_hold=held,last_synced_at=stamp,reconcile_failures=0,
   awaiting_authorization=(facts#>>'{connectorState,goPayState}'='PAYMENT_METHOD_CHOSEN'),
   state=CASE WHEN state IN ('preparing','uncertain') THEN 'open' ELSE state END WHERE id=a.id;
  PERFORM public.apply_provider_payment_effects_internal('gopay',a.id,digest,before_projection,facts->>'checkoutStatus'='expired',false);
  PERFORM public.publish_new_provider_payment_webhooks_internal('gopay',a.id,new_payment_ids);
  UPDATE eshop.gopay_attempts SET lease_token=NULL,lease_expires_at=NULL,next_reconcile_at=least(
    CASE WHEN next_reconcile_at<a.lease_expires_at THEN next_reconcile_at ELSE 'infinity' END,
    CASE WHEN total=0 AND facts->>'checkoutStatus'<>'expired' AND a.reservation_expires_at>stamp THEN a.reservation_expires_at ELSE 'infinity' END
   ) WHERE id=a.id;
 ELSE RAISE EXCEPTION 'GOPAY_RUNTIME_OPERATION_UNSUPPORTED';
 END IF;
 PERFORM public.notification_center_provider_connection_internal('gopay',a.connection_id);
 RETURN jsonb_build_object('committed',true,'payment',public.provider_order_payment_projection_internal(a.order_id));
END $$;
REVOKE ALL ON FUNCTION public.gopay_runtime_internal(text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.gopay_runtime_internal(text,jsonb) TO service_role;
