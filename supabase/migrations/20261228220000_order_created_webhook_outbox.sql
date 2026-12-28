-- Route order-created events through the shared deferred webhook outbox.
SET LOCAL lock_timeout='2s';
SET LOCAL statement_timeout='15s';
LOCK TABLE public.integration_webhook_subscriptions,public.integration_webhook_events IN ACCESS EXCLUSIVE MODE NOWAIT;
ALTER TABLE public.integration_webhook_subscriptions ADD COLUMN route_key uuid;
ALTER TABLE public.integration_webhook_subscriptions ALTER COLUMN route_key SET DEFAULT gen_random_uuid();
CREATE UNIQUE INDEX integration_webhook_subscription_route
 ON public.integration_webhook_subscriptions(coalesce(route_key,id));
ALTER TABLE public.integration_webhook_events RENAME COLUMN payment_recipients TO pending_recipients;
ALTER INDEX public.integration_webhook_payment_recipients RENAME TO integration_webhook_pending_recipients;
DROP FUNCTION public.materialize_webhook_payment_internal(public.integration_webhook_subscriptions,timestamptz);

-- SOURCE: integration_webhooks/webhooks.sql
CREATE OR REPLACE FUNCTION public.emit_order_webhook_internal(p_order bigint)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders%ROWTYPE; org bigint; ev uuid:=gen_random_uuid(); payload jsonb; body_text text;
 recipients uuid[]; typ constant text:='net.festapp.order.created.v1';
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='webhook order missing'; END IF;
 SELECT organization INTO org FROM public.occasions WHERE id=o.occasion;
 SELECT array_agg(coalesce(s.route_key,s.id)) INTO recipients FROM public.integration_webhook_subscriptions s
 WHERE s.occasion=o.occasion AND s.organization=org AND s.owner='grant'
   AND (s.form IS NULL OR s.form=o.form) AND typ=ANY(s.event_types) AND s.state='active' AND s.expires_at>clock_timestamp();
 IF recipients IS NULL THEN RETURN; END IF;
 IF EXISTS(SELECT 1 FROM public.integration_webhook_events WHERE event_type=typ AND order_id=p_order AND payment_movement='') THEN RETURN; END IF;
 payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||org,
   'type','net.festapp.order.created.v1','subject','orders/'||o.id,'time',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
   'datacontenttype','application/json','data',jsonb_build_object('orderId',o.id,'occasionId',o.occasion,'formId',o.form,
   'customer',jsonb_build_object('name',o.data->>'name','surname',o.data->>'surname','email',o.data->>'email','phone',o.data->>'phone'),
   'responses',coalesce(o.data->'fields','[]'::jsonb),
   'formFields',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',f.id,'title',f.title,'type',f.type) ORDER BY f.id),'[]') FROM public.form_fields f WHERE f.form=o.form AND NOT f.is_hidden),
   'tickets',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'responses',public.extract_ticket_answers_internal(o.form,jsonb_build_object('fields',t.data->'fields'))->'fields') ORDER BY t.id),'[]')
     FROM eshop.tickets t WHERE t.id IN(SELECT ticket FROM eshop.order_product_ticket WHERE "order"=o.id))));
 body_text:=payload::text;
 -- An empty body marks an oversized snapshot without storing buyer data. The
 -- worker records a terminal outcome for each recipient without an HTTP attempt.
 IF octet_length(body_text)>262144 THEN body_text:=''; END IF;
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,body,pending_recipients)
 VALUES(ev,org,o.occasion,o.id,o.form,typ,body_text,recipients)
 ON CONFLICT(event_type,order_id,payment_movement) DO NOTHING;
END $$;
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
   FROM next_event WHERE e.id=next_event.id RETURNING e.id,e.created_at,e.body='' AS oversized
 )
 INSERT INTO public.integration_webhook_deliveries(subscription,event,next_due,state,error_category)
 SELECT s.id,id,created_at,CASE WHEN oversized THEN 'exhausted' ELSE 'pending' END,
   CASE WHEN oversized THEN 'payload_too_large' END
 FROM routed ON CONFLICT(subscription,event) DO NOTHING RETURNING * INTO delivery;
 RETURN delivery;
END $$;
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
   IF receipt.body IS NULL OR receipt.created_at<=n-interval '7 days' OR d.first_attempt_at<=n-interval '72 hours'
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
    payload:=CASE WHEN receipt.event_type='net.festapp.order.payment_received.v1' THEN
     jsonb_set(receipt.body::jsonb,'{data,customer}','{"name":null,"surname":null,"email":null,"phone":null}')::text ELSE receipt.body END;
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
   SELECT s.id,e.id,'exhausted',CASE WHEN e.body='' THEN 'payload_too_large' ELSE 'expired' END
   FROM expiring e CROSS JOIN LATERAL unnest(e.pending_recipients) recipient(id)
   JOIN public.integration_webhook_subscriptions s ON coalesce(s.route_key,s.id)=recipient.id
     AND s.organization=e.organization AND s.occasion=e.occasion AND (s.form IS NULL OR e.form=s.form)
     AND e.event_type=ANY(s.event_types) AND s.state<>'deleted'
   ON CONFLICT(subscription,event) DO NOTHING
 )
 UPDATE public.integration_webhook_events SET body=NULL,pending_recipients=NULL WHERE id IN(SELECT id FROM expiring);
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
REVOKE ALL ON FUNCTION public.emit_order_webhook_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.materialize_webhook_delivery_internal(public.integration_webhook_subscriptions,timestamptz,boolean,timestamptz) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.webhook_delivery_internal(text,uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.integration_webhook_api_v1(bigint,bigint,bigint,text,text,jsonb) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.integration_webhook_api_v1(bigint,bigint,bigint,text,text,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.purge_integration_webhooks_internal() FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: integration_webhooks/payment_received.sql
CREATE OR REPLACE FUNCTION public.emit_payment_received_webhook_internal(
 p_order bigint,p_movement text,p_method text,p_amount numeric,p_currency text,p_paid_at timestamptz,
 p_late boolean,p_awaiting_decision boolean)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; org bigint; ev uuid:=gen_random_uuid(); total numeric; balance numeric;
 purchase_id text; recipients uuid[]; has_grant boolean; customer jsonb; payload text; typ constant text:='net.festapp.order.payment_received.v1';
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
 SELECT array_agg(coalesce(s.route_key,s.id)),bool_or(s.owner='grant') INTO recipients,has_grant FROM public.integration_webhook_subscriptions s
 WHERE s.organization=org AND s.occasion=o.occasion AND (s.form IS NULL OR s.form=o.form)
 AND typ=ANY(s.event_types) AND s.state='active'
 AND (s.owner='occasion' OR (s.owner='grant' AND s.expires_at>clock_timestamp()));
 IF recipients IS NULL THEN RETURN; END IF;

 SELECT net_received INTO STRICT total FROM public.payment_financial_totals_internal(o.payment_info);
 balance:=greatest(o.price-total,0);
 purchase_id:=public.form_purchase_datalayer_internal(p_order)#>>'{ecommerce,transaction_id}';
 -- Order edits may contain arbitrary text. Bound each optional contact before
 -- encoding the receipt so legacy data cannot exceed the outbox body limit.
 SELECT jsonb_object_agg(field,CASE WHEN has_grant AND octet_length(o.data->>field)<=4096 THEN o.data->>field END)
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
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,payment_movement,body,pending_recipients)
 VALUES(ev,org,o.occasion,o.id,o.form,typ,p_movement,payload,recipients)
 ON CONFLICT(event_type,order_id,payment_movement) DO NOTHING;
END $$;
REVOKE ALL ON FUNCTION public.emit_payment_received_webhook_internal(bigint,text,text,numeric,text,timestamptz,boolean,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: integration_webhooks/event_webhook_admin.sql
CREATE OR REPLACE FUNCTION public.event_webhook_queued_internal(p_id uuid)
RETURNS bigint LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT count(*) FROM public.integration_webhook_events e JOIN public.integration_webhook_subscriptions s ON s.id=p_id
 WHERE e.pending_recipients @> ARRAY[coalesce(s.route_key,s.id)] AND e.body IS NOT NULL AND e.created_at>statement_timestamp()-interval '7 days'
  AND e.occasion=s.occasion AND e.organization=s.organization AND (s.form IS NULL OR e.form=s.form)
  AND NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d WHERE d.subscription=p_id AND d.event=e.id);
$$;
REVOKE ALL ON FUNCTION public.event_webhook_queued_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: integration_webhooks/event_webhook_worker.sql
CREATE OR REPLACE FUNCTION public.event_webhook_worker_v1(p_key text,p_action text,p_input jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE worker uuid; s public.integration_webhook_subscriptions; n timestamptz:=clock_timestamp();
BEGIN
 SELECT key_id INTO worker FROM public.event_webhook_worker_keys
 WHERE p_key ~ '^[A-Za-z0-9_-]{43}$' AND key_hash=encode(extensions.digest(convert_to(p_key,'UTF8'),'sha256'),'hex') AND revoked_at IS NULL;
 IF worker IS NULL THEN RAISE insufficient_privilege USING MESSAGE='webhook worker unavailable'; END IF;
 WITH heartbeat AS (SELECT key_id FROM public.event_webhook_worker_keys WHERE key_id=worker AND revoked_at IS NULL
  AND (last_seen_at IS NULL OR last_seen_at<n-interval '60 seconds') FOR UPDATE SKIP LOCKED)
 UPDATE public.event_webhook_worker_keys k SET last_seen_at=n FROM heartbeat h WHERE k.key_id=h.key_id;
 IF p_action IS NULL OR p_action NOT IN ('claim','authorize','complete') OR jsonb_typeof(p_input) IS DISTINCT FROM 'object'
  OR octet_length(p_input::text)>4096 THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook worker operation'; END IF;
 IF p_action='claim' THEN
  SELECT x.* INTO s FROM public.integration_webhook_subscriptions x
  WHERE x.owner='occasion' AND x.state='active'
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
