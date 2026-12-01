-- Transactional incoming payment webhooks, explicit type routing and durable movement dedupe.
-- Fence money writers before taking outbox DDL locks during this atomic migration.
DO $$ BEGIN LOCK TABLE eshop.stripe_payment_movements,eshop.barion_movements,eshop.gopay_movements,eshop.transactions,eshop.transaction_pairing_events IN SHARE MODE; END $$;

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
     WHERE s.organization=org AND d.state IN ('pending','leased'))+(SELECT count(*) FROM public.integration_webhook_subscriptions s WHERE s.occasion=o.occasion AND s.organization=org AND (s.form IS NULL OR s.form=o.form) AND 'net.festapp.order.created.v1'=ANY(s.event_types) AND s.state='active' AND s.expires_at>clock_timestamp())>100000 THEN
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
BEGIN
 -- Same live resource/actor permission fence as the existing order adapter.
 PERFORM public.check_operator_order_scope_internal_v1(p_occasion,p_organization,p_unit,false);
 IF p_action NOT IN ('list','deliveries') AND public.can_manage_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN
   RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 IF auth.uid() IS NULL OR p_binding IS NULL OR p_binding !~ '^[a-f0-9]{64}$' OR jsonb_typeof(p_input)<>'object'
   OR octet_length(p_input::text)>10240 OR p_action IS NULL OR p_action NOT IN
   ('list','create','update','delete','rotate_secret','test','deliveries','redeliver','claim','authorize','complete') THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid webhook operation'; END IF;
 SELECT unit INTO occ_unit FROM public.occasions WHERE id=p_occasion;
 IF p_action='list' THEN
   RETURN jsonb_build_object('subscriptions',(SELECT coalesce(jsonb_agg(public.webhook_subscription_dto_internal(id) ORDER BY created_at,id),'[]')
     FROM public.integration_webhook_subscriptions WHERE actor=auth.uid() AND binding=p_binding AND occasion=p_occasion AND organization=p_organization AND unit IS NOT DISTINCT FROM occ_unit AND state<>'deleted' AND expires_at>n));
 END IF;
 sid:=(p_input->>'subscriptionId')::uuid;
 IF sid IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='subscription identity required'; END IF;
 IF p_action='create' AND p_input->>'formId' IS NOT NULL THEN
   -- Acquire the FK's domain lock before the fanout fence. Checkout holds this
   -- form before emitting; reversing these locks would deadlock registration.
   PERFORM 1 FROM public.forms WHERE id=(p_input->>'formId')::bigint AND occasion=p_occasion FOR KEY SHARE;
   IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='form scope mismatch'; END IF;
 END IF;
 IF p_action IN ('create','update','delete','rotate_secret') THEN
   PERFORM pg_advisory_xact_lock(hashtextextended('integration-webhooks:'||p_organization,0));
 END IF;
 IF p_action<>'create' THEN
   SELECT * INTO s FROM public.integration_webhook_subscriptions WHERE id=sid AND actor=auth.uid() AND binding=p_binding
     AND occasion=p_occasion AND organization=p_organization AND unit IS NOT DISTINCT FROM occ_unit FOR NO KEY UPDATE;
   IF NOT FOUND OR s.expires_at<=n THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 END IF;
 IF p_action IN ('create','update','delete','rotate_secret','test','redeliver') THEN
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
 IF p_action='create' THEN
   IF (p_input->>'expiresAt')::timestamptz<=n OR (p_input->>'expiresAt')::timestamptz>n+interval '366 days'
     OR p_input->>'expiresAt' IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='invalid subscription expiry'; END IF;
   IF EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE id=sid) THEN RAISE invalid_parameter_value USING MESSAGE='subscription identity reused'; END IF;
   IF (SELECT count(*) FROM public.integration_webhook_subscriptions WHERE actor=auth.uid() AND binding=p_binding AND occasion=p_occasion AND state<>'deleted' AND expires_at>n)>=10 THEN
     RAISE program_limit_exceeded USING MESSAGE='subscription capacity exhausted'; END IF;
   IF p_input->>'formId' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.forms WHERE id=(p_input->>'formId')::bigint AND occasion=p_occasion) THEN
     RAISE invalid_parameter_value USING MESSAGE='form scope mismatch'; END IF;
   IF p_input ? 'eventTypes' AND (jsonb_typeof(p_input->'eventTypes') IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_input->'eventTypes')=0
     OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_input->'eventTypes') v WHERE jsonb_typeof(v)<>'string'
       OR v#>>'{}' NOT IN ('net.festapp.order.created.v1','net.festapp.order.payment_received.v1'))) THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid webhook event types'; END IF;
   INSERT INTO public.integration_webhook_subscriptions(id,actor,organization,occasion,unit,form,binding,expires_at,event_types)
   VALUES(sid,auth.uid(),p_organization,p_occasion,occ_unit,(p_input->>'formId')::bigint,p_binding,(p_input->>'expiresAt')::timestamptz,
    CASE WHEN p_input ? 'eventTypes' THEN ARRAY(SELECT DISTINCT jsonb_array_elements_text(p_input->'eventTypes')) ELSE ARRAY['net.festapp.order.created.v1'] END);
   result:=jsonb_build_object('subscription',public.webhook_subscription_dto_internal(sid));
 ELSIF p_action IN ('update','delete','rotate_secret') THEN
   IF s.state='deleted' OR s.version IS DISTINCT FROM (p_input->>'expectedVersion')::integer THEN RAISE EXCEPTION USING ERRCODE='PT409',MESSAGE='webhook version changed'; END IF;
   v_state:=CASE WHEN p_action='delete' THEN 'deleted' WHEN p_action='update' THEN p_input->>'state' ELSE s.state END;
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
 ELSIF p_action='claim' THEN
   IF s.state<>'active' THEN RETURN '{}'::jsonb; END IF;
   IF EXISTS(SELECT 1 FROM public.integration_webhook_deliveries WHERE subscription=sid AND state='leased' AND lease_until>n) THEN RETURN '{}'::jsonb; END IF;
   SELECT * INTO d FROM public.integration_webhook_deliveries WHERE subscription=sid AND
    ((state='pending' AND next_due<=n) OR (state='leased' AND lease_until<=n)) ORDER BY next_due,id LIMIT 1 FOR UPDATE SKIP LOCKED;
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
 INSERT INTO public.integration_webhook_commands(id,binding,actor,request_hash,response,expires_at) VALUES(cmd,p_binding,auth.uid(),h,result,CASE WHEN p_action='create' THEN (p_input->>'expiresAt')::timestamptz ELSE s.expires_at END);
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
 UPDATE public.integration_webhook_events SET body=NULL WHERE id IN(SELECT id FROM public.integration_webhook_events WHERE body IS NOT NULL AND created_at<clock_timestamp()-interval '7 days' LIMIT 10000);
 UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL WHERE id IN(
   SELECT d.id FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_subscriptions s ON s.id=d.subscription
   WHERE d.state IN ('pending','leased') AND (s.expires_at<=clock_timestamp() OR s.state='deleted') LIMIT 10000);
 UPDATE public.integration_webhook_deliveries SET state='exhausted',lease=NULL,lease_until=NULL WHERE id IN(
   SELECT d.id FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_events e ON e.id=d.event
   WHERE d.state IN ('pending','leased') AND (d.state='pending' OR d.lease_until<=clock_timestamp())
     AND (e.body IS NULL OR d.first_attempt_at<=clock_timestamp()-interval '72 hours') LIMIT 10000);
 DELETE FROM public.integration_webhook_deliveries WHERE id IN(SELECT id FROM public.integration_webhook_deliveries WHERE created_at<clock_timestamp()-interval '30 days' LIMIT 10000);
 DELETE FROM public.integration_webhook_events WHERE id IN(SELECT e.id FROM public.integration_webhook_events e WHERE e.payment_movement='' AND e.created_at<clock_timestamp()-interval '7 days' AND NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d WHERE d.event=e.id) LIMIT 10000);
 DELETE FROM public.integration_webhook_commands WHERE expires_at<=clock_timestamp();
 DELETE FROM public.integration_webhook_subscriptions WHERE expires_at<clock_timestamp()-interval '30 days';
END $$;
REVOKE ALL ON FUNCTION public.purge_integration_webhooks_internal() FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: integration_webhooks/payment_received.sql
-- Private money-owner boundary. Callers hold the canonical order/payment locks;
-- no measurement eligibility, browser consent or order-state predicate gates money.
CREATE OR REPLACE FUNCTION public.emit_payment_received_webhook_internal(
 p_order bigint,p_movement text,p_method text,p_amount numeric,p_currency text,p_paid_at timestamptz,
 p_late boolean,p_awaiting_decision boolean)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; org bigint; ev uuid:=gen_random_uuid(); total numeric; balance numeric;
 transaction_id text; recipients uuid[]; payload text; typ constant text:='net.festapp.order.payment_received.v1';
BEGIN
 IF p_amount::text IN ('NaN','Infinity','-Infinity') THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid payment webhook amount'; END IF;
 IF p_amount IS NOT NULL AND p_amount*100<>trunc(p_amount*100) THEN
  RAISE invalid_parameter_value USING MESSAGE='payment webhook amount requires whole cents'; END IF;
 IF p_amount IS NULL OR p_amount<=0 THEN RETURN; END IF;
 p_currency:=upper(trim(p_currency));
 IF nullif(p_movement,'') IS NULL
  OR p_method IS NULL OR p_method NOT IN ('card','bank_transfer','cash') OR p_currency IS NULL
  OR p_currency !~ '^[A-Z]{3}$' OR p_paid_at IS NULL OR p_late IS NULL OR p_awaiting_decision IS NULL THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid payment webhook fact'; END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 IF coalesce(o.price,0)<=0 THEN RETURN; END IF;
 SELECT organization INTO STRICT org FROM public.occasions WHERE id=o.occasion;
 PERFORM pg_advisory_xact_lock(hashtextextended('integration-webhooks:'||org,0));
 IF EXISTS(SELECT 1 FROM public.integration_webhook_events WHERE event_type=typ AND order_id=p_order AND payment_movement=p_movement) THEN RETURN; END IF;
 SELECT array_agg(s.id) INTO recipients FROM public.integration_webhook_subscriptions s
 WHERE s.organization=org AND s.occasion=o.occasion AND (s.form IS NULL OR s.form=o.form)
 AND typ=ANY(s.event_types) AND s.state='active' AND s.expires_at>clock_timestamp();
 IF cardinality(recipients)>0 AND (SELECT count(*) FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_subscriptions s ON s.id=d.subscription
  WHERE s.organization=org AND d.state IN ('pending','leased'))+coalesce(cardinality(recipients),0)>100000 THEN
  RAISE program_limit_exceeded USING MESSAGE='webhook backlog capacity exhausted'; END IF;
 IF cardinality(recipients)>0 THEN
  SELECT net_received INTO STRICT total FROM public.payment_financial_totals_internal(o.payment_info);
  balance:=greatest(o.price-total,0);
  -- Same immutable cohort/event identity as form_purchase_datalayer_internal,
  -- without coupling financial delivery to current analytics eligibility.
  SELECT CASE
   WHEN coalesce(snapshot.payload->>'purchase_timing','order')='order' THEN snapshot.event_id::text
   WHEN snapshot.payload->>'purchase_timing' IN ('paid','card_paid') AND paid.event_id IS NOT NULL
    AND snapshot.payload#>'{ecommerce,value}'=paid.payload->'value'
    AND snapshot.payload#>'{ecommerce,currency}'=paid.payload->'currency'
   THEN CASE WHEN snapshot.payload->>'purchase_timing'='card_paid' THEN snapshot.event_id::text ELSE paid.event_id::text END
   END INTO transaction_id
  FROM analytics.conversion_facts snapshot LEFT JOIN analytics.conversion_facts paid ON paid."order"=snapshot."order"
   AND paid.kind=public.form_measurement_subscription_kind_internal('web_paid_purchase')
  WHERE snapshot."order"=p_order AND snapshot.kind=public.form_measurement_subscription_kind_internal('web_purchase_snapshot')
   AND jsonb_typeof(snapshot.payload->'ecommerce')='object';
  payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||org,
   'type',typ,'subject','orders/'||o.id,'time',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
   'datacontenttype','application/json','data',jsonb_build_object(
    'orderId',o.id,'occasionId',o.occasion,'formId',o.form,'paymentId',p_movement||':order:'||o.id,
    'method',p_method,'amount',round(p_amount,2)::text,'currency',p_currency,'paidTotal',round(total,2)::text,'orderPrice',round(o.price,2)::text,
    'remaining',round(balance,2)::text,'fullyPaid',balance=0,'late',p_late,'awaitingDecision',p_awaiting_decision,
    'paidAt',to_char(p_paid_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'transactionId',transaction_id,
    'customer',jsonb_build_object('name',o.data->>'name','surname',o.data->>'surname','email',o.data->>'email','phone',o.data->>'phone')))::text;
 END IF;
 -- A body-free tombstone also records facts with no subscribers. A later
 -- provider replay or re-pair must never backfill a previously observed fact.
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,payment_movement,body)
 VALUES(ev,org,o.occasion,o.id,o.form,typ,p_movement,payload);
 INSERT INTO public.integration_webhook_deliveries(subscription,event) SELECT unnest(recipients),ev;
END $$;
REVOKE ALL ON FUNCTION public.emit_payment_received_webhook_internal(bigint,text,text,numeric,text,timestamptz,boolean,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: integration_webhooks/payment_received_activation.sql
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
      IF v_transaction.amount>0 THEN
        PERFORM public.emit_payment_received_webhook_internal(v_order_id,'transaction:'||p_transaction_id,
          CASE WHEN EXISTS(SELECT 1 FROM eshop.bank_accounts WHERE id=v_transaction.bank_account_id AND upper(type)='CASH')
            THEN 'cash' ELSE 'bank_transfer' END,
          v_transaction.amount,upper(trim(v_transaction.currency::text)),coalesce(v_transaction.date,now()),
          coalesce(v_transaction.date>CASE
            -- v_target is the locked pre-movement snapshot; a paid deposit
            -- moves subsequent receipts onto the balance deadline (NULL = on site).
            WHEN v_target.deposit_amount>0 AND coalesce(v_target.paid,0)-coalesce(v_target.returned,0)>=
              least(v_target.deposit_amount,(SELECT price FROM eshop.orders WHERE id=v_order_id))
            THEN v_target.deposit_deadline ELSE v_target.deadline END,false),false);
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
        v_transaction.amount,upper(trim(v_transaction.currency::text)),coalesce(v_transaction.date,now()),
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

-- SOURCE: payment_providers/effects.sql
-- Shared admission effect. Callers own authorization and financial interpretation.
-- This owner never manufactures a provider observation or changes original prices.
-- Lock hierarchy: payment policy fence -> capacity/forms -> order -> payment ->
-- provider attempt -> tickets. Callers that hold later locks must own the parents.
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
 RETURN coalesce(cancelled,'{}');
END $$;
REVOKE ALL ON FUNCTION public.cancel_online_order_admission_internal(bigint,text)
 FROM PUBLIC,anon,authenticated,service_role;

-- Lock order: capacity/form scope -> order -> payment -> provider attempt -> tickets.
-- All facts are read back from connector storage. No caller-supplied markPaid/amount.
CREATE OR REPLACE FUNCTION public.apply_provider_payment_effects_internal(
 p_provider text,p_attempt uuid,p_revision text,p_before jsonb,p_expired boolean DEFAULT false,
 p_unresolved boolean DEFAULT false,p_action text DEFAULT 'observe',p_tickets bigint[] DEFAULT '{}'
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE context jsonb; prior jsonb; o eshop.orders; pi eshop.payment_info; totals record; projection jsonb; transition jsonb;
 received numeric; refunded numeric; payment_time timestamptz; deadline timestamptz; cancelled bigint[];
 conflict boolean; action_required boolean; changed boolean:=false; args jsonb:=jsonb_build_object('attemptId',p_attempt); decision jsonb; fact jsonb;
BEGIN
 IF p_provider IS NULL OR p_provider='bank' OR p_attempt IS NULL OR nullif(p_revision,'') IS NULL
  OR p_action IS NULL OR p_action NOT IN ('observe','keep','cancel_selected') THEN RAISE EXCEPTION 'PAYMENT_EFFECT_INPUT_INVALID'; END IF;
 context:=public.payment_provider_call_internal(p_provider,'effect_context',args);
 IF context IS NULL OR jsonb_typeof(context)<>'object' OR NOT context ?& ARRAY['attemptId','orderId','paymentId','connectionId','organizationId','unitId','accountId','livemode','amountMinor','currency','reservationExpiresAt','state','incomplete','receivedMinor','refundedMinor','paymentTime','decisions']
  OR context->>'attemptId' IS DISTINCT FROM p_attempt::text OR nullif(context->>'accountId','') IS NULL
  OR nullif(context->>'connectionId','') IS NULL OR (context->>'connectionId')::uuid IS NULL
  OR context->>'state' IS NULL OR context->>'state' NOT IN ('preparing','open','uncertain','paid','expired','action_required')
  OR jsonb_typeof(context->'livemode') IS DISTINCT FROM 'boolean' OR jsonb_typeof(context->'incomplete') IS DISTINCT FROM 'boolean'
  OR jsonb_typeof(context->'decisions') IS DISTINCT FROM 'array'
  OR jsonb_typeof(context->'amountMinor') IS DISTINCT FROM 'number' OR jsonb_typeof(context->'receivedMinor') IS DISTINCT FROM 'number'
  OR jsonb_typeof(context->'refundedMinor') IS DISTINCT FROM 'number' THEN RAISE EXCEPTION 'PAYMENT_EFFECT_CONTEXT_INVALID'; END IF;
 prior:=context;
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[(context->>'orderId')::bigint]);
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=(context->>'orderId')::bigint FOR UPDATE;
 SELECT * INTO STRICT pi FROM eshop.payment_info WHERE id=o.payment_info FOR UPDATE;
 PERFORM public.payment_provider_call_internal(p_provider,'effect_lock',args);
 context:=public.payment_provider_call_internal(p_provider,'effect_context',args);
 IF context IS DISTINCT FROM prior OR pi.id IS DISTINCT FROM (context->>'paymentId')::bigint
  OR pi.payment_method IS DISTINCT FROM p_provider OR pi.amount*100 IS DISTINCT FROM (context->>'amountMinor')::numeric
  OR pi.currency_code::text IS DISTINCT FROM context->>'currency'
  OR NOT EXISTS(SELECT 1 FROM public.occasions WHERE id=o.occasion AND organization=(context->>'organizationId')::bigint AND unit=(context->>'unitId')::bigint)
  OR (p_before IS NOT NULL AND p_before->>'method' IS DISTINCT FROM p_provider) THEN RAISE EXCEPTION 'PAYMENT_EFFECT_SCOPE_INVALID'; END IF;
 IF (context->>'amountMinor')::numeric<=0 OR (context->>'amountMinor')::numeric<>trunc((context->>'amountMinor')::numeric) THEN RAISE EXCEPTION 'PAYMENT_EFFECT_TOTALS_INVALID'; END IF;
 received:=(context->>'receivedMinor')::numeric/100;refunded:=(context->>'refundedMinor')::numeric/100;
 deadline:=(context->>'reservationExpiresAt')::timestamptz;payment_time:=(context->>'paymentTime')::timestamptz;
 IF received<0 OR refunded<0 OR received>pi.amount OR refunded>received OR deadline IS NULL
  OR received*100<>trunc(received*100) OR refunded*100<>trunc(refunded*100)
  OR (received>0 AND payment_time IS NULL) THEN RAISE EXCEPTION 'PAYMENT_EFFECT_TOTALS_INVALID'; END IF;
 PERFORM public.refresh_payment_info_totals_internal(pi.id);
 SELECT * INTO STRICT totals FROM public.payment_financial_totals_internal(pi.id);
 conflict:=totals.gross_received>pi.amount OR totals.external_received<>0;
 action_required:=context->>'state'='action_required';
 IF p_action<>'observe' THEN
  IF auth.uid() IS NULL OR NOT public.can_write_orders(o.occasion) OR NOT EXISTS(SELECT 1 FROM public.user_info WHERE id=auth.uid() AND organization=(context->>'organizationId')::bigint)
   THEN RAISE insufficient_privilege USING MESSAGE='order editor required'; END IF;
  IF refunded<=0 OR refunded>=pi.amount OR context->>'state'<>'paid' OR o.state NOT IN ('paid','sent') OR totals.invalid_identity
   OR context->'incomplete'='true'::jsonb THEN RAISE EXCEPTION 'PAYMENT_PARTIAL_REFUND_REQUIRED'; END IF;
  IF (p_action='keep' AND cardinality(p_tickets)<>0) OR (p_action='cancel_selected' AND cardinality(p_tickets) NOT BETWEEN 1 AND 1000)
   OR EXISTS(SELECT 1 FROM unnest(p_tickets) selected(id) WHERE selected.id IS NULL OR NOT EXISTS(SELECT 1 FROM public.get_order_tickets_internal(o.id) t WHERE t.id=selected.id AND t.state IN ('paid','sent','ordered'))) THEN RAISE EXCEPTION 'PAYMENT_REFUND_TICKET_UNAVAILABLE'; END IF;
  PERFORM 1 FROM eshop.tickets WHERE id=ANY(p_tickets) ORDER BY id FOR UPDATE;
  IF p_action='cancel_selected' THEN
   PERFORM public.internal_storno_tickets_221(p_tickets);
   UPDATE eshop.orders SET email_payment_version=email_payment_version+1,updated_at=clock_timestamp() WHERE id=o.id;
   IF EXISTS(SELECT 1 FROM public.get_order_tickets_internal(o.id) WHERE state<>'storno') THEN PERFORM public.enqueue_paid_order_tickets(o.id); END IF;
  END IF;
  decision:=public.payment_provider_call_internal(p_provider,'effect_decision',args||jsonb_build_object('reason',CASE WHEN p_action='keep' THEN 'partial_refund_keep' ELSE 'partial_refund_cancel' END,'revision',p_revision,'tickets',to_jsonb(p_tickets)));
  PERFORM public.enqueue_order_wallet_internal(o.id);
  RETURN jsonb_build_object('changed',true,'decisionId',decision,'payment',public.provider_order_payment_projection_internal(o.id));
 END IF;
 IF conflict AND NOT context->'decisions' ? 'financial_conflict' THEN
  action_required:=true;
  PERFORM public.payment_provider_call_internal(p_provider,'effect_state',args||'{"state":"action_required"}');
  PERFORM public.payment_provider_call_internal(p_provider,'effect_decision',args||jsonb_build_object('reason','financial_conflict','revision',p_revision));
  UPDATE eshop.orders SET email_payment_version=email_payment_version+1 WHERE id=o.id;
  PERFORM public.cancel_order_email_intents(o.id);changed:=true;
 END IF;
 IF received>=pi.amount AND refunded<pi.amount AND NOT conflict AND context->'incomplete'='false'::jsonb THEN
  IF o.state IN ('ordered','created') AND payment_time<=deadline THEN
   transition:=public.update_order_and_tickets_to_paid(o.id);
   IF transition->>'code' IS DISTINCT FROM '200' THEN RAISE EXCEPTION 'PAYMENT_PAID_TRANSITION_FAILED'; END IF;
   changed:=true;
  ELSIF o.state NOT IN ('paid','sent') THEN
   action_required:=true;
   PERFORM public.payment_provider_call_internal(p_provider,'effect_state',args||'{"state":"action_required"}');
   IF NOT context->'decisions' ? 'late_payment' THEN PERFORM public.payment_provider_call_internal(p_provider,'effect_decision',args||jsonb_build_object('reason','late_payment','revision',p_revision)); END IF;
  END IF;
  PERFORM public.payment_provider_call_internal(p_provider,'effect_state',args||jsonb_build_object('state',CASE WHEN action_required THEN 'action_required' ELSE 'paid' END));
  IF NOT action_required THEN
   PERFORM public.publish_form_measurement_event_internal('order_fully_paid',o.id);
  END IF;
 END IF;
 IF refunded>=pi.amount AND received>0 THEN
  IF NOT context->'decisions' ? 'full_refund' THEN
   cancelled:=public.cancel_online_order_admission_internal(o.id,'storno');
   PERFORM public.payment_provider_call_internal(p_provider,'effect_decision',args||jsonb_build_object('reason','full_refund','revision',p_revision,'tickets',to_jsonb(coalesce(cancelled,'{}'))));
   changed:=true;
  END IF;
 ELSIF totals.gross_received=0 AND (p_expired OR (p_unresolved AND deadline<=clock_timestamp())) AND o.state='ordered' THEN
  cancelled:=public.cancel_online_order_admission_internal(o.id,'expired');
  -- Releasing inventory does not prove financial absence. Keep uncertain recovery alive.
  IF NOT p_unresolved THEN PERFORM public.payment_provider_call_internal(p_provider,'effect_state',args||'{"state":"expired"}'); END IF;
  changed:=true;
 END IF;
 projection:=public.provider_order_payment_projection_internal(o.id);
 IF projection->>'admissionState' IS DISTINCT FROM p_before->>'admissionState' AND
  (projection->>'status'='disputed' OR p_before->>'status'='disputed' OR projection->'reconciliationPending'='true'::jsonb OR p_before->'reconciliationPending'='true'::jsonb) THEN
  UPDATE eshop.orders SET email_payment_version=email_payment_version+1 WHERE id=o.id;
  PERFORM public.payment_provider_call_internal(p_provider,'effect_decision',args||jsonb_build_object('revision',p_revision,'reason',
   CASE WHEN projection->>'status'='disputed' THEN 'dispute_hold' WHEN p_before->>'status'='disputed' THEN 'dispute_release'
   WHEN projection->'reconciliationPending'='true'::jsonb THEN 'reconciliation_hold' ELSE 'reconciliation_release' END));
  IF projection->>'admissionState'='valid' THEN PERFORM public.enqueue_paid_order_tickets(o.id); END IF;
  changed:=true;
 END IF;

 FOR fact IN SELECT value FROM jsonb_array_elements(public.payment_provider_call_internal(p_provider,'notification_facts',args)) LOOP
  PERFORM public.notification_center_payment_fact_internal(o.id,p_provider,fact->>'identity',(fact->>'amount')::numeric,fact->>'currency',(fact->>'occurredAt')::timestamptz);
  -- Read the real decision owner again: the late decision can be created above.
  context:=public.payment_provider_call_internal(p_provider,'effect_context',args);
  PERFORM public.emit_payment_received_webhook_internal(o.id,p_provider||':'||(fact->>'identity'),'card',
   (fact->>'amount')::numeric,fact->>'currency',(fact->>'occurredAt')::timestamptz,
   (fact->>'occurredAt')::timestamptz>deadline,
   context->'decisions' ? 'late_payment' AND context->>'state'='action_required');
 END LOOP;
 PERFORM public.notification_center_payment_problem_internal(o.id,action_required OR conflict,
  CASE WHEN conflict THEN 'financial_conflict' ELSE 'action_required' END);
 PERFORM public.enqueue_order_wallet_internal(o.id);
 RETURN jsonb_build_object('changed',changed,'payment',projection);
END $$;
REVOKE ALL ON FUNCTION public.apply_provider_payment_effects_internal(text,uuid,text,jsonb,boolean,boolean,text,bigint[]) FROM PUBLIC,anon,authenticated,service_role;
