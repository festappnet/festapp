CREATE OR REPLACE FUNCTION public.provision_event_webhook_worker_internal(p_key_hash text)
RETURNS uuid LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE result uuid;
BEGIN
 IF p_key_hash IS NULL OR p_key_hash !~ '^[a-f0-9]{64}$' THEN RAISE invalid_parameter_value USING MESSAGE='invalid worker key hash'; END IF;
 LOCK TABLE public.event_webhook_worker_keys IN EXCLUSIVE MODE;
 SELECT key_id INTO result FROM public.event_webhook_worker_keys WHERE key_hash=p_key_hash AND revoked_at IS NULL;
 IF FOUND THEN RETURN result; END IF;
 IF (SELECT count(*) FROM public.event_webhook_worker_keys WHERE revoked_at IS NULL)>=2 THEN
  RAISE program_limit_exceeded USING MESSAGE='worker key capacity exhausted'; END IF;
 INSERT INTO public.event_webhook_worker_keys(key_hash) VALUES(p_key_hash) RETURNING key_id INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.provision_event_webhook_worker_internal(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.provision_event_webhook_worker_internal(text) TO postgres;

CREATE OR REPLACE FUNCTION public.revoke_event_webhook_worker_internal(p_key_id uuid)
RETURNS void LANGUAGE sql SECURITY INVOKER SET search_path=public,extensions AS $$
 UPDATE public.event_webhook_worker_keys SET revoked_at=clock_timestamp() WHERE key_id=p_key_id AND revoked_at IS NULL;
$$;
REVOKE ALL ON FUNCTION public.revoke_event_webhook_worker_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.revoke_event_webhook_worker_internal(uuid) TO postgres;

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
