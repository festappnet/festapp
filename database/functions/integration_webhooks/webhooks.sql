-- Durable routing and transactional fanout. Event-owned credentials live in Vault.
CREATE TABLE IF NOT EXISTS public.integration_webhook_subscriptions (
 id uuid PRIMARY KEY, actor uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
 organization bigint NOT NULL, occasion bigint NOT NULL REFERENCES public.occasions(id) ON DELETE CASCADE,
 unit bigint, form bigint REFERENCES public.forms(id) ON DELETE CASCADE,
 binding text NOT NULL CHECK(binding ~ '^[a-f0-9]{64}$'),
 expires_at timestamptz NOT NULL, state text NOT NULL DEFAULT 'active' CHECK(state IN ('active','paused','deleted','disabled')),
 version integer NOT NULL DEFAULT 1, created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.integration_webhook_subscriptions
 ALTER COLUMN actor DROP NOT NULL, ALTER COLUMN binding DROP NOT NULL, ALTER COLUMN expires_at DROP NOT NULL,
 ADD COLUMN IF NOT EXISTS owner text NOT NULL DEFAULT 'grant', ADD COLUMN IF NOT EXISTS label text,
 ADD COLUMN IF NOT EXISTS destination_host text, ADD COLUMN IF NOT EXISTS vault_secret uuid,
 ADD COLUMN IF NOT EXISTS last_served_at timestamptz;
-- Existing routes refer to the original subscription ID. New subscriptions
-- use a fresh internal key, even when a caller reuses a removed subscription ID.
ALTER TABLE public.integration_webhook_subscriptions ADD COLUMN IF NOT EXISTS route_key uuid;
ALTER TABLE public.integration_webhook_subscriptions ALTER COLUMN route_key SET DEFAULT gen_random_uuid();
CREATE UNIQUE INDEX IF NOT EXISTS integration_webhook_subscription_route
 ON public.integration_webhook_subscriptions(coalesce(route_key,id));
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
ALTER TABLE public.integration_webhook_events ADD COLUMN IF NOT EXISTS pending_recipients uuid[];
ALTER TABLE public.integration_webhook_events ADD COLUMN IF NOT EXISTS occasion_body text;
CREATE INDEX IF NOT EXISTS integration_webhook_pending_recipients
 ON public.integration_webhook_events USING gin(pending_recipients)
 WHERE body IS NOT NULL AND pending_recipients IS NOT NULL;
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
ALTER TABLE public.integration_webhook_deliveries ADD COLUMN IF NOT EXISTS lease_authorized boolean NOT NULL DEFAULT false;
DO $$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.integration_webhook_subscriptions'::regclass AND conname='integration_webhook_owner_shape') THEN
  ALTER TABLE public.integration_webhook_subscriptions ADD CONSTRAINT integration_webhook_owner_shape CHECK(
   (owner='grant' AND actor IS NOT NULL AND binding IS NOT NULL AND expires_at IS NOT NULL
    AND label IS NULL AND destination_host IS NULL AND vault_secret IS NULL AND last_served_at IS NULL)
   OR (owner='occasion' AND actor IS NULL AND binding IS NULL AND unit IS NULL AND label IS NOT NULL AND destination_host IS NOT NULL
    AND ((state='deleted' AND expires_at IS NOT NULL AND vault_secret IS NULL)
      OR (state<>'deleted' AND expires_at IS NULL AND vault_secret IS NOT NULL))));
 END IF;
END $$;
CREATE INDEX IF NOT EXISTS integration_webhook_occasion_claim ON public.integration_webhook_subscriptions(last_served_at NULLS FIRST,id)
 WHERE owner='occasion' AND state='active';
CREATE INDEX IF NOT EXISTS integration_webhook_activity ON public.integration_webhook_deliveries(subscription,created_at DESC,id DESC);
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

-- Snapshot the order and its recipients atomically. Delivery admission and
-- backlog processing belong to the worker, outside the order transaction.
CREATE OR REPLACE FUNCTION public.emit_order_webhook_internal(p_order bigint)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders%ROWTYPE; org bigint; ev uuid:=gen_random_uuid(); payload jsonb; body_text text;
 recipients uuid[]; has_grant boolean; has_occasion boolean; occasion_payload text; typ constant text:='net.festapp.order.created.v1';
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='webhook order missing'; END IF;
 SELECT organization INTO org FROM public.occasions WHERE id=o.occasion;
 SELECT array_agg(coalesce(s.route_key,s.id)),bool_or(s.owner='grant'),bool_or(s.owner='occasion')
 INTO recipients,has_grant,has_occasion FROM public.integration_webhook_subscriptions s
 WHERE s.occasion=o.occasion AND s.organization=org
   AND (s.form IS NULL OR s.form=o.form) AND typ=ANY(s.event_types) AND s.state='active'
   AND (s.owner='occasion' OR (s.owner='grant' AND s.expires_at>clock_timestamp()));
 IF recipients IS NULL THEN RETURN; END IF;
 IF EXISTS(SELECT 1 FROM public.integration_webhook_events WHERE event_type=typ AND order_id=p_order AND payment_movement='') THEN RETURN; END IF;
 payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||org,
   'type','net.festapp.order.created.v1','subject','orders/'||o.id,'time',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
   'datacontenttype','application/json','data',jsonb_build_object('orderId',o.id,'occasionId',o.occasion,'formId',o.form));
 IF has_occasion THEN occasion_payload:=payload::text; END IF;
 IF has_grant THEN
 payload:=jsonb_set(payload,'{data}',(payload->'data')||jsonb_build_object(
   'customer',jsonb_build_object('name',o.data->>'name','surname',o.data->>'surname','email',o.data->>'email','phone',o.data->>'phone'),
   'responses',coalesce(o.data->'fields','[]'::jsonb),
   'formFields',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',f.id,'title',f.title,'type',f.type) ORDER BY f.id),'[]') FROM public.form_fields f WHERE f.form=o.form AND NOT f.is_hidden),
   'tickets',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'responses',public.extract_ticket_answers_internal(o.form,jsonb_build_object('fields',t.data->'fields'))->'fields') ORDER BY t.id),'[]')
     FROM eshop.tickets t WHERE t.id IN(SELECT ticket FROM eshop.order_product_ticket WHERE "order"=o.id))));
 body_text:=payload::text;
 -- An empty body marks an oversized snapshot without storing buyer data. The
 -- worker records a terminal outcome for each recipient without an HTTP attempt.
 IF octet_length(body_text)>262144 THEN body_text:=''; END IF;
 ELSE
  -- Keep the receipt eligible for the shared pending index without storing buyer data.
  body_text:=occasion_payload;
 END IF;
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,body,occasion_body,pending_recipients)
 VALUES(ev,org,o.occasion,o.id,o.form,typ,body_text,occasion_payload,recipients)
 ON CONFLICT(event_type,order_id,payment_movement) DO NOTHING;
END $$;
REVOKE ALL ON FUNCTION public.emit_order_webhook_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.materialize_webhook_delivery_internal(s public.integration_webhook_subscriptions,n timestamptz,p_include_payment boolean,p_before timestamptz)
RETURNS public.integration_webhook_deliveries LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE delivery public.integration_webhook_deliveries; recipient uuid:=coalesce(s.route_key,s.id);
BEGIN
 -- A retry in backoff does not stop a newer receipt from getting its first
 -- attempt. The subscription lock serializes materialization and the unique
 -- delivery key preserves its identity for any later retry. Consuming the
 -- route removes it from the pending-recipient index in the same transaction.
 WITH next_event AS (
   SELECT e.id FROM public.integration_webhook_events e
   WHERE e.pending_recipients IS NOT NULL AND e.pending_recipients @> ARRAY[recipient] AND e.body IS NOT NULL
     AND e.created_at>n-interval '7 days' AND e.organization=s.organization AND e.occasion=s.occasion
     AND (s.form IS NULL OR e.form=s.form) AND e.event_type=ANY(s.event_types)
     AND (p_include_payment OR e.payment_movement='')
     AND (p_before IS NULL OR e.created_at<=p_before)
   ORDER BY e.created_at,e.id LIMIT 1 FOR NO KEY UPDATE SKIP LOCKED
 ), routed AS (
   UPDATE public.integration_webhook_events e
   SET pending_recipients=nullif(array_remove(e.pending_recipients,recipient),'{}'::uuid[])
   FROM next_event WHERE e.id=next_event.id RETURNING e.id,e.created_at,e.body='' AND s.owner='grant' AS oversized
 )
 INSERT INTO public.integration_webhook_deliveries(subscription,event,next_due,state,error_category)
 SELECT s.id,id,created_at,CASE WHEN oversized THEN 'exhausted' ELSE 'pending' END,
   CASE WHEN oversized THEN 'payload_too_large' END
 FROM routed ON CONFLICT(subscription,event) DO NOTHING RETURNING * INTO delivery;
 RETURN delivery;
END $$;
REVOKE ALL ON FUNCTION public.materialize_webhook_delivery_internal(public.integration_webhook_subscriptions,timestamptz,boolean,timestamptz) FROM PUBLIC,anon,authenticated,service_role;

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
     FROM public.integration_webhook_subscriptions WHERE owner='grant' AND actor=auth.uid() AND binding=p_binding AND occasion=p_occasion AND organization=p_organization AND unit IS NOT DISTINCT FROM occ_unit AND state<>'deleted' AND expires_at>n));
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
   SELECT * INTO s FROM public.integration_webhook_subscriptions WHERE owner='grant' AND id=sid AND actor=auth.uid() AND binding=p_binding
     AND occasion=p_occasion AND organization=p_organization AND unit IS NOT DISTINCT FROM occ_unit FOR NO KEY UPDATE;
   IF NOT FOUND OR s.expires_at<=n THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 END IF;
 n:=clock_timestamp();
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
     IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions x WHERE x.id=sid AND x.owner='grant' AND x.actor=auth.uid() AND x.binding=p_binding AND x.organization=p_organization AND x.occasion=p_occasion AND x.unit IS NOT DISTINCT FROM occ_unit AND x.expires_at>n AND (x.state<>'deleted' OR p_action='delete')) THEN
       RAISE insufficient_privilege USING MESSAGE='webhook receipt scope unavailable'; END IF;
     RETURN prior.response||jsonb_build_object('replayed',true);
   END IF;
 END IF;
 IF is_create THEN
   IF (p_input->>'expiresAt')::timestamptz<=n OR (p_input->>'expiresAt')::timestamptz>n+interval '366 days'
     OR p_input->>'expiresAt' IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='invalid subscription expiry'; END IF;
   IF EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE id=sid) THEN RAISE invalid_parameter_value USING MESSAGE='subscription identity reused'; END IF;
   IF (SELECT count(*) FROM public.integration_webhook_subscriptions WHERE owner='grant' AND actor=auth.uid() AND binding=p_binding AND occasion=p_occasion AND state<>'deleted' AND expires_at>n)>=10 THEN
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
     AND EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=x.event AND e.body<>'' AND e.created_at>n-interval '7 days')
   RETURNING * INTO d;
   IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='delivery not redeliverable'; END IF;
   result:=jsonb_build_object('deliveryId',d.id);
 ELSIF p_action='deliveries' THEN
   RETURN jsonb_build_object('deliveries',(SELECT coalesce(jsonb_agg(x.dto ORDER BY x.id DESC),'[]') FROM (
    SELECT q.id,q.created_at,jsonb_build_object('id',q.id,'eventId',q.event,'state',q.state,'attempts',q.attempts,'series',q.series,'httpStatus',q.http_status,'errorCategory',q.error_category,'history',q.history) dto
    FROM public.integration_webhook_deliveries q WHERE q.subscription=sid AND ((p_input->>'before') IS NULL OR q.id<(p_input->>'before')::uuid)
    ORDER BY q.id DESC LIMIT 50) x));
 ELSIF p_action IN ('claim','claim_typed','authorize','complete') THEN
   RETURN public.webhook_delivery_internal('grant',sid,p_action,p_input);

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
   SELECT id,organization,occasion,form,event_type,body,pending_recipients FROM public.integration_webhook_events
   WHERE body IS NOT NULL AND created_at<clock_timestamp()-interval '7 days'
   ORDER BY created_at,id LIMIT 10000 FOR UPDATE SKIP LOCKED
 ), expired_deliveries AS (
   INSERT INTO public.integration_webhook_deliveries(subscription,event,state,error_category)
   SELECT s.id,e.id,'exhausted',CASE WHEN e.body='' AND s.owner='grant' THEN 'payload_too_large' ELSE 'expired' END
   FROM expiring e CROSS JOIN LATERAL unnest(e.pending_recipients) recipient(id)
   JOIN public.integration_webhook_subscriptions s ON coalesce(s.route_key,s.id)=recipient.id
     AND s.organization=e.organization AND s.occasion=e.occasion AND (s.form IS NULL OR e.form=s.form)
     AND e.event_type=ANY(s.event_types) AND s.state<>'deleted'
   ON CONFLICT(subscription,event) DO NOTHING
 )
 UPDATE public.integration_webhook_events SET body=NULL,occasion_body=NULL,pending_recipients=NULL WHERE id IN(SELECT id FROM expiring);
 UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL WHERE id IN(
   SELECT d.id FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_subscriptions s ON s.id=d.subscription
   WHERE d.state IN ('pending','leased') AND (s.expires_at<=clock_timestamp() OR s.state='deleted') LIMIT 10000);
 UPDATE public.integration_webhook_deliveries SET state='exhausted',lease=NULL,lease_until=NULL WHERE id IN(
   SELECT d.id FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_events e ON e.id=d.event
   WHERE d.state IN ('pending','leased') AND (d.state='pending' OR d.lease_until<=clock_timestamp())
     AND (e.body IS NULL OR d.first_attempt_at<=clock_timestamp()-interval '72 hours') LIMIT 10000);
 DELETE FROM public.integration_webhook_deliveries WHERE id IN(SELECT id FROM public.integration_webhook_deliveries WHERE created_at<clock_timestamp()-interval '30 days' LIMIT 10000);
 DELETE FROM public.integration_webhook_events WHERE id IN(SELECT e.id FROM public.integration_webhook_events e WHERE e.body IS NULL AND e.pending_recipients IS NULL AND e.created_at<clock_timestamp()-interval '7 days' AND NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d WHERE d.event=e.id) LIMIT 10000);
 DELETE FROM vault.secrets WHERE id IN(SELECT v.id FROM vault.secrets v
  WHERE v.name ~ '^event_webhook:[a-f0-9-]{36}$'
   AND NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions s WHERE s.owner='occasion' AND s.vault_secret=v.id AND s.state<>'deleted')
  ORDER BY v.created_at,v.id LIMIT 1000);
 DELETE FROM public.integration_webhook_audit WHERE at<clock_timestamp()-interval '2 years';
 DELETE FROM public.integration_webhook_commands WHERE expires_at<=clock_timestamp();
 DELETE FROM public.integration_webhook_subscriptions WHERE expires_at<clock_timestamp()-interval '30 days';
END $$;
REVOKE ALL ON FUNCTION public.purge_integration_webhooks_internal() FROM PUBLIC,anon,authenticated,service_role;
