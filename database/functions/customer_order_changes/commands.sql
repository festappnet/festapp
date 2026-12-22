CREATE OR REPLACE FUNCTION public.lock_customer_order_change_internal(p_order bigint)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE oc public.occasions; fid bigint;
BEGIN
 SELECT occasion,form INTO oc.id,fid FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=oc.id;
 PERFORM public.payment_policy_fence_internal(oc.organization);
 PERFORM public.lock_blueprint_scope_internal(ARRAY[oc.id]);
 PERFORM 1 FROM public.forms WHERE id=fid AND occasion=oc.id ORDER BY id FOR UPDATE;
 PERFORM 1 FROM eshop.orders WHERE id=p_order FOR UPDATE;
 -- Form saves take this same occasion fence before their product locks.
 PERFORM 1 FROM eshop.products WHERE occasion=oc.id ORDER BY id FOR UPDATE;
 PERFORM 1 FROM eshop.payment_info WHERE id=(SELECT payment_info FROM eshop.orders WHERE id=p_order) FOR UPDATE;
 PERFORM 1 FROM eshop.tickets WHERE id IN(SELECT id FROM public.get_order_tickets_internal(p_order)) ORDER BY id FOR UPDATE;
END $$;
REVOKE ALL ON FUNCTION public.lock_customer_order_change_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.publish_customer_order_request_internal(p_request uuid)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE r eshop.customer_order_change_requests; oc public.occasions;
BEGIN
 SELECT * INTO STRICT r FROM eshop.customer_order_change_requests WHERE id=p_request;
 SELECT occ.* INTO STRICT oc FROM public.occasions occ JOIN eshop.orders o ON o.occasion=occ.id WHERE o.id=r.order_id;
 -- Request reasons/answers never enter notification payloads or technical audit.
 PERFORM public.notification_center_order_internal(r.order_id,'customer_order_request','customer-request:'||r.id||':'||r.status,
  NULL,jsonb_build_object('customerRequestId',r.id,'customerRequestOperation',r.operation,'customerRequestStatus',r.status));
END $$;
REVOKE ALL ON FUNCTION public.publish_customer_order_request_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.apply_customer_order_change_internal(p_order bigint,p_operation text,p_payload jsonb,p_preview jsonb,p_command uuid,p_existing_request uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; effect text:=p_preview->>'effect'; request_id uuid:=p_existing_request;
 item record; t eshop.tickets; merged jsonb; fields jsonb; result jsonb; request_status text:='open';
BEGIN
 IF p_operation='edit' THEN RAISE insufficient_privilege USING MESSAGE='CUSTOMER_ANSWERS_READ_ONLY'; END IF;
 IF p_operation IS NULL OR p_operation NOT IN ('cancel','withdraw') THEN RAISE invalid_parameter_value USING MESSAGE='CUSTOMER_CHANGE_INPUT_INVALID'; END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order FOR UPDATE;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 IF effect IN ('request_cancel','cancel_manual_refund') OR (p_operation='cancel' AND nullif(btrim(p_payload->>'reason'),'') IS NOT NULL) THEN
  IF effect IN ('cancel_manual_refund','cancel_refund') THEN request_status:='approved'; ELSIF effect='cancel' THEN request_status:='resolved'; END IF;
  IF p_existing_request IS NULL THEN
  INSERT INTO eshop.customer_order_change_requests(order_id,organization_id,operation,reason,customer_command,status,ticket_ids)
  VALUES(o.id,oc.organization,p_operation,nullif(btrim(p_payload->>'reason'),''),p_command,request_status,CASE WHEN p_payload ? 'ticketIds' THEN ARRAY(SELECT value::bigint FROM jsonb_array_elements_text(p_payload->'ticketIds')) END)
  ON CONFLICT(order_id,operation) WHERE status='open' DO NOTHING RETURNING id INTO request_id;
  IF request_id IS NULL THEN SELECT id INTO request_id FROM eshop.customer_order_change_requests WHERE order_id=o.id AND operation=p_operation AND status='open'; END IF;
  PERFORM public.publish_customer_order_request_internal(request_id);
  END IF;
 END IF;
 IF effect IN ('cancel','cancel_refund','cancel_manual_refund') THEN
  IF effect='cancel_refund' THEN
   PERFORM public.prepare_order_refund_internal(o.id,(SELECT payment_method FROM eshop.payment_info WHERE id=o.payment_info),
    (p_preview->>'refundAmount')::numeric,p_command,'{}');
   INSERT INTO eshop.payment_operation_events(request_id,operation,actor,details) VALUES(p_command,'prepare_refund',auth.uid(),jsonb_build_object('source','customer_order_change','commandId',p_command));
  END IF;
  IF p_preview->'partial'='true'::jsonb THEN
   PERFORM public.cancel_ticket_selection_domain_internal(ARRAY(SELECT value::bigint FROM jsonb_array_elements_text(p_preview->'ticketIds')),true);
  ELSIF EXISTS(SELECT 1 FROM eshop.payment_info WHERE id=o.payment_info AND public.payment_method_is_online_internal(payment_method)) THEN
   PERFORM public.cancel_online_order_admission_internal(o.id,'storno');
   INSERT INTO eshop.orders_history("order",state,price,data,currency_code) SELECT id,state,price,data,currency_code FROM eshop.orders WHERE id=o.id;
   PERFORM public.notification_center_order_state_internal(o.id);
   PERFORM public.enqueue_order_email('TICKET_ORDER_STORNO',jsonb_build_object('order_id',o.id),oc.organization,oc.id,oc.unit);
  ELSE PERFORM public.cancel_order_domain_internal_v1(o.id,true); END IF;
  PERFORM public.enqueue_order_wallet_internal(o.id);
 ELSIF effect='withdraw' THEN
  UPDATE eshop.customer_order_change_requests SET status='withdrawn',updated_at=clock_timestamp()
   WHERE id=(p_payload->>'requestId')::uuid AND order_id=o.id AND status='open' RETURNING id INTO request_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'CUSTOMER_CHANGE_CONFLICT' USING ERRCODE='40001'; END IF;
 END IF;
 IF (effect IN ('request_cancel','withdraw') OR p_preview->'partial'='true'::jsonb) AND (SELECT state FROM eshop.orders WHERE id=o.id)<>'storno' THEN
  PERFORM public.enqueue_order_email('TICKET_ORDER_UPDATE',jsonb_build_object('order_id',o.id),oc.organization,oc.id,oc.unit,now(),'customer-change:'||p_command);
 END IF;
 INSERT INTO eshop.customer_order_change_events(command_id,order_id,operation,outcome,request_id)
 VALUES(p_command,o.id,p_operation,effect,request_id);
 RETURN jsonb_build_object('code',200,'effect',effect,'requestId',request_id,'orderId',o.id);
END $$;
REVOKE ALL ON FUNCTION public.apply_customer_order_change_internal(bigint,text,jsonb,jsonb,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;


CREATE OR REPLACE FUNCTION public.customer_order_change_gateway(p_action text,p_token text,p_order bigint DEFAULT NULL,
 p_operation text DEFAULT NULL,p_payload jsonb DEFAULT '{}',p_command uuid DEFAULT NULL,p_fingerprint text DEFAULT NULL,
 p_delivery jsonb DEFAULT NULL,p_ip_hash text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE parent eshop.waitlist_capabilities; cap eshop.customer_order_change_capabilities;
 o eshop.orders; oc public.occasions; preview jsonb; limits eshop.customer_order_change_limits; receipt jsonb; result jsonb; users uuid[];
 delivery_result eshop.customer_order_change_delivery_results; message public.email_messages;
 order_retry_at timestamptz; network_limited boolean; limit_detail text; delivery_reason text;
BEGIN
 PERFORM public.require_client_sync_service_role_v1();
 IF p_action IS NULL OR p_action NOT IN ('challenge_context','challenge','challenge_failed','challenge_status','resolve','preview','command') THEN RAISE invalid_parameter_value; END IF;
 IF p_action IN ('challenge_context','challenge','challenge_failed','challenge_status') THEN
  BEGIN
   parent:=public.customer_change_read_scope_internal(p_token,p_order);
  EXCEPTION WHEN insufficient_privilege THEN
   IF p_action='challenge_status' THEN RETURN jsonb_build_object('code',200,'state','unavailable'); END IF;
   RAISE;
  END;
  IF p_action<>'challenge_status' THEN
   PERFORM public.lock_customer_order_change_internal(parent.order_id);
   parent:=public.customer_change_read_scope_internal(p_token,p_order);
  END IF;
  SELECT * INTO STRICT o FROM eshop.orders WHERE id=parent.order_id;
  SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
  IF p_action='challenge_status' THEN
   BEGIN
    PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('customer_change.status',oc.unit,oc.organization),
     jsonb_build_object('recipient',o.id::text));
   EXCEPTION WHEN SQLSTATE 'PT429' THEN
    RETURN jsonb_build_object('code',200,'state','unavailable');
   END;
  END IF;
  IF p_command IS NOT NULL THEN
   SELECT * INTO delivery_result FROM eshop.customer_order_change_delivery_results d
   WHERE d.order_id=o.id AND d.parent_hash=parent.token_hash AND d.command_id=p_command
    AND d.organization=oc.organization AND d.occasion=oc.id AND d.unit IS NOT DISTINCT FROM oc.unit
    AND d.created_at>statement_timestamp()-interval '30 days';
  END IF;
  IF p_action='challenge_status' THEN
   IF delivery_result.command_id IS NULL THEN RETURN jsonb_build_object('code',200,'state','unavailable'); END IF;
   IF delivery_result.message_id IS NOT NULL THEN
    SELECT * INTO message FROM public.email_messages m WHERE m.message_id=delivery_result.message_id
     AND m.organization=oc.organization AND m.occasion=oc.id AND m.order_id=o.id;
    IF FOUND THEN RETURN public.customer_change_delivery_state_internal(message); END IF;
   END IF;
   RETURN jsonb_strip_nulls(jsonb_build_object('code',200,
    'state',CASE delivery_result.reason WHEN 'processing' THEN CASE
     WHEN delivery_result.created_at>statement_timestamp()-interval '1 minute' THEN 'processing' ELSE 'unavailable' END
     WHEN 'queued' THEN 'unavailable' ELSE 'not_queued' END,
    'retryAt',CASE WHEN delivery_result.reason='order_limit' THEN delivery_result.retry_at END));
  END IF;
  IF delivery_result.command_id IS NOT NULL AND
    (delivery_result.reason<>'processing' OR delivery_result.operation IS DISTINCT FROM p_operation
     OR delivery_result.proposal_hash IS DISTINCT FROM encode(extensions.digest(p_payload::text,'sha256'),'hex')) THEN
   RETURN jsonb_build_object('code',202);
  END IF;
  IF p_action='challenge_failed' THEN
   UPDATE eshop.customer_order_change_delivery_results SET reason='preparation_failed'
   WHERE order_id=o.id AND parent_hash=parent.token_hash AND command_id=delivery_result.command_id;
   RETURN jsonb_build_object('code',202);
  END IF;
  IF p_command IS NOT NULL AND delivery_result.command_id IS NULL THEN
   IF p_operation IS NULL OR p_operation NOT IN ('edit','cancel','withdraw','transfer')
    OR (SELECT count(*) FROM (SELECT 1 FROM eshop.customer_order_change_delivery_results
     WHERE order_id=o.id LIMIT 40) d)>=40
    OR (SELECT count(*) FROM (SELECT 1 FROM eshop.customer_order_change_delivery_results
     WHERE order_id=o.id AND created_at>statement_timestamp()-interval '1 minute' LIMIT 4) d)>=4
   THEN RETURN jsonb_build_object('code',202); END IF;
   INSERT INTO eshop.customer_order_change_delivery_results
    (order_id,parent_hash,command_id,proposal_hash,organization,occasion,unit,operation,reason)
   VALUES(o.id,parent.token_hash,p_command,encode(extensions.digest(p_payload::text,'sha256'),'hex'),
    oc.organization,oc.id,oc.unit,p_operation,'processing')
   ON CONFLICT DO NOTHING RETURNING * INTO delivery_result;
   IF NOT FOUND THEN RETURN jsonb_build_object('code',202); END IF;
  END IF;
  BEGIN
   preview:=public.preview_customer_order_change_internal(o.id,p_operation,p_payload);
  EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN
   IF p_command IS NULL THEN RAISE; END IF;
   UPDATE eshop.customer_order_change_delivery_results SET reason='context'
   WHERE order_id=o.id AND parent_hash=parent.token_hash AND command_id=delivery_result.command_id;
   RETURN jsonb_build_object('code',202);
  END;
  IF p_action='challenge' THEN
   IF p_ip_hash IS NULL OR p_ip_hash!~'^[a-f0-9]{64}$' OR p_delivery->>'tokenHash' IS NULL OR p_delivery->>'tokenHash'!~'^[a-f0-9]{64}$'
    OR jsonb_typeof(p_delivery->'source') IS DISTINCT FROM 'object' OR jsonb_typeof(p_delivery->'email') IS DISTINCT FROM 'object'
    OR p_delivery->>'contentHash' IS NULL OR p_delivery->>'contentHash'!~'^[a-f0-9]{64}$' THEN RAISE invalid_parameter_value; END IF;
   IF p_delivery ? 'recipient' AND public.normalize_order_email_contact(p_delivery->>'recipient')
    IS DISTINCT FROM public.normalize_order_email_contact(o.data->>'email') THEN
    UPDATE eshop.customer_order_change_delivery_results SET reason='context'
    WHERE order_id=o.id AND parent_hash=parent.token_hash AND command_id=delivery_result.command_id;
    RETURN jsonb_build_object('code',202);
   END IF;
   PERFORM pg_advisory_xact_lock(hashtextextended('customer-change-order:'||o.id,0));
   PERFORM pg_advisory_xact_lock(hashtextextended('customer-change-ip:'||p_ip_hash,0));
   SELECT * INTO STRICT limits FROM eshop.customer_order_change_limits WHERE singleton;
   SELECT greatest(max(created_at)+make_interval(secs=>limits.minimum_seconds),
     CASE WHEN count(*)>=limits.hourly_limit THEN min(created_at)+interval '1 hour' END)
    INTO order_retry_at FROM eshop.customer_order_change_attempts
    WHERE order_id=o.id AND created_at>clock_timestamp()-interval '1 hour';
   SELECT coalesce(max(created_at)>clock_timestamp()-make_interval(secs=>limits.minimum_seconds),false)
     OR count(*)>=limits.hourly_limit INTO network_limited FROM eshop.customer_order_change_attempts
    WHERE ip_hash=p_ip_hash AND created_at>clock_timestamp()-interval '1 hour';
   IF network_limited OR order_retry_at>clock_timestamp() THEN
    UPDATE eshop.customer_order_change_delivery_results SET
     reason=CASE WHEN network_limited THEN 'shared_limit' ELSE 'order_limit' END,
     retry_at=CASE WHEN NOT network_limited THEN order_retry_at END
    WHERE order_id=o.id AND parent_hash=parent.token_hash AND command_id=delivery_result.command_id;
    RETURN jsonb_build_object('code',202);
   END IF;
   BEGIN
   INSERT INTO eshop.customer_order_change_attempts(order_id,ip_hash) VALUES(o.id,p_ip_hash);
   INSERT INTO eshop.customer_order_change_capabilities(token_hash,parent_hash,organization_id,form_id,order_id,operation,proposal_hash,
    policy_revision,feature_epoch,expires_at)
   VALUES(p_delivery->>'tokenHash',parent.token_hash,oc.organization,o.form,o.id,p_operation,
    encode(extensions.digest(p_payload::text,'sha256'),'hex'),(preview->>'policyRevision')::bigint,oc.customer_self_service_epoch,clock_timestamp()+interval '10 minutes') RETURNING * INTO cap;
   INSERT INTO eshop.customer_order_change_sources VALUES(cap.id,p_delivery->'source',p_delivery->>'contentHash');
   result:=public.enqueue_prepared_email('custom',jsonb_build_object('organization',oc.organization,'occasion',oc.id,'unit',oc.unit,
    'order_id',o.id,'tracking_policy','none'),
    o.data->>'email',p_delivery->'email','customer-change:'||cap.id,p_delivery->>'contentHash','CUSTOMER_ORDER_CHANGE',cap.expires_at);
   delivery_reason:='queued';
   EXCEPTION WHEN SQLSTATE 'PT429' THEN
    GET STACKED DIAGNOSTICS limit_detail=PG_EXCEPTION_DETAIL;
    delivery_reason:=CASE WHEN nullif(limit_detail,'')::jsonb->>'ruleKey' LIKE 'email.%.recipient.%'
      THEN 'email_recipient' ELSE 'email_service' END;
   END;
   UPDATE eshop.customer_order_change_delivery_results SET reason=delivery_reason,
    message_id=CASE WHEN delivery_reason='queued' THEN (result->>'message_id')::uuid END
   WHERE order_id=o.id AND parent_hash=parent.token_hash AND command_id=delivery_result.command_id;
   RETURN jsonb_build_object('code',202);
  END IF;
  RETURN jsonb_build_object('code',200,'orderId',o.id,'recipient',o.data->>'email','organization',oc.organization,'occasion',oc.id,'unit',oc.unit,
   'webLink',(SELECT data->>'DEFAULT_URL' FROM public.organizations WHERE id=oc.organization),
   'locale',coalesce((SELECT data->>'DEFAULT_LANGUAGE' FROM public.organizations WHERE id=oc.organization),'cs'),'preview',preview);
 END IF;
 -- A customer scope is always recovered from the stored credential, never orderId.
 cap:=public.authorize_customer_change_internal(p_token,p_command);
 IF p_order IS NOT NULL AND p_order<>cap.order_id THEN RAISE insufficient_privilege USING MESSAGE='INVALID_CAPABILITY'; END IF;
 IF p_action='resolve' THEN
  RETURN jsonb_build_object('code',200,'orderId',cap.order_id,'operation',cap.operation,
    'source',(SELECT sealed FROM eshop.customer_order_change_sources WHERE capability_id=cap.id),
    'transferDelivery',CASE WHEN cap.operation='transfer' THEN
      (SELECT jsonb_build_object('webLink',org.data->>'DEFAULT_URL','formLink',f.link,
       'locale',coalesce(org.data->>'DEFAULT_LANGUAGE','cs'),'eventTitle',occasion.title)
       FROM public.forms f JOIN public.occasions occasion ON occasion.id=f.occasion
       JOIN public.organizations org ON org.id=occasion.organization WHERE f.id=cap.form_id) END);
 END IF;
 PERFORM public.lock_customer_order_change_internal(cap.order_id);
 cap:=public.authorize_customer_change_internal(p_token,p_command);
 IF p_operation IS DISTINCT FROM cap.operation OR encode(extensions.digest(p_payload::text,'sha256'),'hex') IS DISTINCT FROM cap.proposal_hash THEN
  RAISE insufficient_privilege USING MESSAGE='INVALID_CAPABILITY'; END IF;
 IF p_action='preview' THEN
  preview:=public.preview_customer_order_change_internal(cap.order_id,cap.operation,p_payload);
  UPDATE eshop.customer_order_change_capabilities SET preview_hash=preview->>'fingerprint',preview_expires_at=(preview->>'expiresAt')::timestamptz WHERE id=cap.id;
  RETURN preview;
 END IF;
 IF p_command IS NULL THEN RAISE invalid_parameter_value; END IF;
 receipt:=public.begin_anonymous_client_mutation_v1(p_command,'orders.customer.'||cap.operation,
  (SELECT occasion FROM eshop.orders WHERE id=cap.order_id),cap.id,encode(extensions.digest(jsonb_build_object('capability',cap.id,'operation',cap.operation,'payload',p_payload,'fingerprint',p_fingerprint)::text,'sha256'),'hex'));
 IF receipt->>'disposition'='replay' THEN RETURN receipt->'response'; END IF;
 preview:=public.preview_customer_order_change_internal(cap.order_id,cap.operation,p_payload);
 IF p_fingerprint IS NULL OR cap.preview_expires_at IS NULL OR cap.preview_expires_at<=clock_timestamp() OR cap.preview_hash IS DISTINCT FROM p_fingerprint OR preview->>'fingerprint' IS DISTINCT FROM p_fingerprint THEN RAISE EXCEPTION 'CUSTOMER_CHANGE_CONFLICT' USING ERRCODE='40001'; END IF;
 PERFORM public.admit_order_mutation_scope_internal((SELECT occasion FROM eshop.orders WHERE id=cap.order_id),(SELECT count(*) FROM public.get_order_tickets_internal(cap.order_id)),'customer-order:'||cap.order_id);
 SELECT coalesce(array_agg("user"),'{}') INTO users FROM public.occasion_users WHERE occasion=(SELECT occasion FROM eshop.orders WHERE id=cap.order_id);
 IF cap.operation='transfer' THEN
  result:=public.create_ticket_transfer_internal(cap.order_id,p_payload,preview,p_command,p_delivery);
 ELSE
  result:=public.apply_customer_order_change_internal(cap.order_id,cap.operation,p_payload,preview,p_command);
 END IF;
 UPDATE eshop.customer_order_change_capabilities SET consumed_by=p_command,consumed_form_id=(SELECT form FROM eshop.orders WHERE id=cap.order_id) WHERE id=cap.id;
 RETURN public.complete_profile_inventory_membership_mutation_v1(p_command,(SELECT occasion FROM eshop.orders WHERE id=cap.order_id),
  'orders.customer.'||cap.operation,jsonb_build_array(jsonb_build_object('entityType','order','entityId',cap.order_id,'operation','update',
  'changedFields',jsonb_build_array(cap.operation))),users,result,'unknown');
END $$;
REVOKE ALL ON FUNCTION public.customer_order_change_gateway(text,text,bigint,text,jsonb,uuid,text,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.customer_order_change_gateway(text,text,bigint,text,jsonb,uuid,text,jsonb,text) TO service_role;
