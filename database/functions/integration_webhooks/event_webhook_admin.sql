CREATE OR REPLACE FUNCTION public.event_webhook_url_host_internal(p_url text)
RETURNS text LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE authority text; host text;
BEGIN
 IF p_url IS NULL OR length(p_url)>2048 OR octet_length(p_url)<>length(p_url) OR p_url ~ '[^!-~]' OR p_url !~* '^https://' OR position('#' IN p_url)>0
  OR position(chr(92) IN p_url)>0 THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook destination'; END IF;
 authority:=split_part(regexp_replace(p_url,'^https://','','i'),'/',1);
 authority:=split_part(authority,'?',1);
 IF authority ~ '[@%]' THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook destination'; END IF;
 host:=lower(regexp_replace(authority,':443$',''));
 IF host !~ '^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$' OR position('.' IN host)=0 OR host ~ '(^|\.)(localhost|local|internal)$'
  OR host ~ '(^|\.)([0-9]+|0x[0-9a-f]+)$' THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook destination'; END IF;
 RETURN host;
END $$;
REVOKE ALL ON FUNCTION public.event_webhook_url_host_internal(text) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.event_webhook_vault_internal(p_action text,p_id uuid,p_value jsonb,p_name text)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE result jsonb; secret_id uuid;
BEGIN
 IF p_action='read' THEN
  SELECT decrypted_secret::jsonb INTO STRICT result FROM vault.decrypted_secrets WHERE id=p_id;
 ELSIF p_action='write' THEN
  IF p_id IS NULL THEN
   SELECT vault.create_secret(p_value::text,p_name) INTO secret_id; result:=to_jsonb(secret_id);
  ELSE PERFORM vault.update_secret(p_id,p_value::text); result:=to_jsonb(p_id); END IF;
 ELSIF p_action='delete' THEN DELETE FROM vault.secrets WHERE id=p_id;
 ELSE RAISE EXCEPTION 'invalid vault operation'; END IF;
 RETURN result;
EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='webhook delivery unavailable';
END $$;
REVOKE ALL ON FUNCTION public.event_webhook_vault_internal(text,uuid,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.event_webhook_ready_internal()
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM public.event_webhook_worker_keys WHERE revoked_at IS NULL AND last_seen_at>statement_timestamp()-interval '5 minutes');
$$;
REVOKE ALL ON FUNCTION public.event_webhook_ready_internal() FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.event_webhook_order_created_ready_internal()
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM public.event_webhook_worker_keys
  WHERE revoked_at IS NULL AND order_created_seen_at>statement_timestamp()-interval '5 minutes');
$$;
REVOKE ALL ON FUNCTION public.event_webhook_order_created_ready_internal() FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.event_webhook_queued_internal(p_id uuid)
RETURNS bigint LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT count(*) FROM public.integration_webhook_events e JOIN public.integration_webhook_subscriptions s ON s.id=p_id
 WHERE e.pending_recipients @> ARRAY[coalesce(s.route_key,s.id)] AND e.body IS NOT NULL AND e.created_at>statement_timestamp()-interval '7 days'
  AND e.occasion=s.occasion AND e.organization=s.organization AND (s.form IS NULL OR e.form=s.form)
  AND NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d WHERE d.subscription=p_id AND d.event=e.id);
$$;
REVOKE ALL ON FUNCTION public.event_webhook_queued_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.event_webhook_dto_internal(p_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',s.id,'label',s.label,'destinationHost',s.destination_host,'formId',s.form,'formTitle',CASE WHEN f.id IS NOT NULL THEN coalesce(nullif(trim(f.title),''),'#'||f.id) END,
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
REVOKE ALL ON FUNCTION public.event_webhook_dto_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_event_webhooks(p_occasion bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 IF public.can_manage_event_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 RETURN jsonb_build_object('ready',public.event_webhook_ready_internal(),'limit',10,
  'supportedEventTypes',CASE WHEN public.event_webhook_order_created_ready_internal()
    THEN ARRAY['net.festapp.order.payment_received.v1','net.festapp.order.created.v1']
    ELSE ARRAY['net.festapp.order.payment_received.v1'] END,
  'forms',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'title',coalesce(nullif(trim(title),''),'#'||id)) ORDER BY id),'[]') FROM public.forms WHERE occasion=p_occasion),
  'webhooks',(SELECT coalesce(jsonb_agg(public.event_webhook_dto_internal(id) ORDER BY created_at,id),'[]')
   FROM public.integration_webhook_subscriptions WHERE owner='occasion' AND occasion=p_occasion AND organization=(SELECT organization FROM public.occasions WHERE id=p_occasion) AND state<>'deleted'));
END $$;
REVOKE ALL ON FUNCTION public.get_event_webhooks(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_event_webhooks(bigint) TO authenticated;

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
  IF jsonb_array_length(selected_types) NOT BETWEEN 1 AND 2
   OR (SELECT count(DISTINCT v.value) FROM jsonb_array_elements(selected_types) v)<>jsonb_array_length(selected_types)
   OR EXISTS(SELECT 1 FROM jsonb_array_elements(selected_types) v
     WHERE jsonb_typeof(v)<>'string' OR v#>>'{}' NOT IN ('net.festapp.order.created.v1','net.festapp.order.payment_received.v1')) THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid webhook event types'; END IF;
  IF selected_types ? 'net.festapp.order.created.v1' AND NOT public.event_webhook_order_created_ready_internal() THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='webhook delivery unavailable'; END IF;
  event_types:=ARRAY(SELECT jsonb_array_elements_text(selected_types));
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
   IF NOT public.event_webhook_ready_internal() THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='webhook delivery unavailable'; END IF;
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
REVOKE ALL ON FUNCTION public.event_webhook_command_internal(bigint,uuid,uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.create_event_webhook(p_occasion bigint,p_command uuid,p_id uuid,p_label text,p_url text,p_form bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_command_internal(p_occasion,p_command,p_id,'created',jsonb_build_object('label',p_label,'url',p_url,'form',p_form));
$$;
REVOKE ALL ON FUNCTION public.create_event_webhook(bigint,uuid,uuid,text,text,bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.create_event_webhook(bigint,uuid,uuid,text,text,bigint) TO authenticated;

CREATE OR REPLACE FUNCTION public.create_event_webhook_v2(p_occasion bigint,p_command uuid,p_id uuid,p_label text,p_url text,p_form bigint,p_event_types text[])
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_command_internal(p_occasion,p_command,p_id,'created',jsonb_build_object(
  'label',p_label,'url',p_url,'form',p_form,'eventTypes',p_event_types));
$$;
REVOKE ALL ON FUNCTION public.create_event_webhook_v2(bigint,uuid,uuid,text,text,bigint,text[]) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.create_event_webhook_v2(bigint,uuid,uuid,text,text,bigint,text[]) TO authenticated;

CREATE OR REPLACE FUNCTION public.set_event_webhook_state(p_occasion bigint,p_command uuid,p_id uuid,p_expected_version int,p_state text)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_command_internal(p_occasion,p_command,p_id,CASE WHEN p_state='paused' THEN 'paused' WHEN p_state='active' THEN 'resumed' ELSE NULL END,jsonb_build_object('version',p_expected_version,'state',p_state));
$$;
REVOKE ALL ON FUNCTION public.set_event_webhook_state(bigint,uuid,uuid,integer,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.set_event_webhook_state(bigint,uuid,uuid,integer,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.rotate_event_webhook_secret(p_occasion bigint,p_command uuid,p_id uuid,p_expected_version int)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_command_internal(p_occasion,p_command,p_id,'secret_rotated',jsonb_build_object('version',p_expected_version));
$$;
REVOKE ALL ON FUNCTION public.rotate_event_webhook_secret(bigint,uuid,uuid,integer) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.rotate_event_webhook_secret(bigint,uuid,uuid,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.delete_event_webhook(p_occasion bigint,p_command uuid,p_id uuid,p_expected_version int)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_command_internal(p_occasion,p_command,p_id,'deleted',jsonb_build_object('version',p_expected_version));
$$;
REVOKE ALL ON FUNCTION public.delete_event_webhook(bigint,uuid,uuid,integer) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.delete_event_webhook(bigint,uuid,uuid,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.test_event_webhook(p_occasion bigint,p_command uuid,p_id uuid)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_command_internal(p_occasion,p_command,p_id,'tested','{}'::jsonb);
$$;
REVOKE ALL ON FUNCTION public.test_event_webhook(bigint,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.test_event_webhook(bigint,uuid,uuid) TO authenticated;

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
  WHEN 'net.festapp.order.created.v1' THEN 'orderCreated' ELSE 'payment' END,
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
REVOKE ALL ON FUNCTION public.get_event_webhook_activity(bigint,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_event_webhook_activity(bigint,uuid,jsonb) TO authenticated;
