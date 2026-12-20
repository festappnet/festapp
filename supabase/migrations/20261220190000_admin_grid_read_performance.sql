-- Reduce the work and payload needed by the organizer order, ticket, and program grids.

CREATE INDEX IF NOT EXISTS event_users_saved_event_idx ON public.event_users_saved (event);

-- SOURCE: payment_providers/builtin.sql
CREATE OR REPLACE FUNCTION public.bank_payment_provider_internal(p_operation text,p_args jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE ready jsonb; r eshop.refund_requests; iban text; name text; pi_id bigint; cfg jsonb; bank boolean; p_form bigint; resale jsonb;
BEGIN
 IF p_operation IN ('observe_payment','observe_refund') THEN
  resale:=public.observe_ticket_resale_bank_internal((p_args->>'transactionId')::bigint);
  IF resale->'matched'='true'::jsonb THEN
   IF p_operation='observe_payment' THEN
    RETURN jsonb_build_object('verdict',CASE WHEN resale->>'status'='verified' THEN 'paired' ELSE 'unmatched' END,'ticketResale',resale);
   END IF;
   RETURN resale;
  END IF;
  IF p_operation='observe_payment' THEN
   RETURN public.match_bank_transaction((p_args->>'transactionId')::bigint);
  END IF;
  RETURN public.observe_bank_refund_internal((p_args->>'transactionId')::bigint);
 ELSIF p_operation='initialize_payment' THEN
  INSERT INTO eshop.payment_info(amount,deposit_amount,currency_code,created_at,payment_method)
   VALUES((p_args->>'amount')::numeric,CASE WHEN p_args#>>'{input,payment_type}'='full' THEN NULL ELSE nullif((p_args->>'deposit')::numeric,0) END,
    p_args->>'currency',(p_args->>'createdAt')::timestamptz,'bank') RETURNING id INTO pi_id;
  RETURN jsonb_build_object('paymentInfoId',pi_id);
 ELSIF p_operation='form_availability' THEN
  p_form:=(p_args->>'formId')::bigint;
  SELECT data->'payments' INTO cfg FROM public.forms WHERE id=p_form;
  bank:=FOUND AND coalesce(cfg->'bankEnabled','false')='true'::jsonb;
  bank:=bank AND EXISTS(SELECT 1 FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion
   JOIN eshop.unit_bank_accounts link ON link.unit=oc.unit JOIN eshop.bank_accounts b ON b.id=link.bank_account
   WHERE f.id=p_form AND (f.bank_account IS NULL OR f.bank_account=b.id) AND b.type IS DISTINCT FROM 'CASH');
  -- Checkout selects a receiving account for the order's currency. Different
  -- currencies may be covered by different accounts linked to the same unit.
  bank:=bank AND NOT EXISTS(SELECT 1 FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion
   JOIN public.form_fields ff ON ff.form=f.id JOIN eshop.products p ON p.product_type=ff.product_type
   WHERE f.id=p_form AND NOT coalesce(ff.is_hidden,false) AND NOT coalesce(p.is_hidden,false) AND p.price>0
   AND NOT EXISTS(SELECT 1 FROM eshop.unit_bank_accounts link JOIN eshop.bank_accounts b ON b.id=link.bank_account
    WHERE link.unit=oc.unit AND (f.bank_account IS NULL OR f.bank_account=b.id) AND b.type IS DISTINCT FROM 'CASH'
    AND coalesce(b.supported_currencies,'{}'::text[]) @> ARRAY[trim(p.currency_code)]));
  RETURN jsonb_build_object('providerId','bank','configured',bank,'available',bank,'supportedSurfaces','[]'::jsonb);
 ELSIF p_operation='operation_capabilities' THEN
  -- The grid offers read-only bank instructions. Only detail/command
  -- contexts need the legacy bank write readiness and its account checks.
  IF p_args->'paymentGrid' IS DISTINCT FROM 'true'::jsonb THEN
   ready:=public.bank_refund_readiness_internal((p_args->>'orderId')::bigint);
  END IF;
  RETURN jsonb_build_object('id','bank','displayName','Bank transfer','record',false,
   'instructions',EXISTS(SELECT 1 FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info
    WHERE o.id=(p_args->>'orderId')::bigint AND pi.payment_method='bank'
    AND CASE WHEN p_args->'paymentGrid'='true'::jsonb THEN p_args->'canReadOrders'='true'::jsonb
             ELSE public.can_read_orders(o.occasion) END
    AND ((trim(pi.currency_code)='CZK' AND pi.variable_symbol IS NOT NULL)
     OR (trim(pi.currency_code)='EUR' AND public.is_valid_creditor_reference(pi.creditor_reference)))),
   'refund',(CASE WHEN p_args ? 'permissions' THEN coalesce((p_args#>>'{permissions,can_refund_bank}')::boolean,false)
    ELSE public.can_prepare_order_bank_refund((p_args->>'orderId')::bigint) END) AND ready IS NOT NULL,
   'reason',CASE WHEN ready IS NULL THEN 'original_reference_or_bank_sync_unavailable' END,'verification','bank_event');
 ELSIF p_operation='prepare_refund' THEN
  SELECT * INTO STRICT r FROM eshop.refund_requests WHERE id=(p_args->>'requestId')::uuid;
  ready:=public.bank_refund_readiness_internal(r.order_id);
  IF ready IS NULL THEN RAISE EXCEPTION 'BANK_REFUND_NOT_READY'; END IF;
  SELECT recipient.iban,recipient.recipient_name INTO STRICT iban,name
  FROM public.bank_transfer_recipient_internal(p_args->>'recipientIban',p_args->>'recipientName',r.currency) recipient;
  UPDATE eshop.refund_requests SET payload=payload||jsonb_build_object('instructions',ready||jsonb_build_object(
    'recipientIban',iban,'recipientName',name,'amount',r.amount::text,'currency',r.currency)),
   source_account=(SELECT bank_account FROM eshop.payment_info WHERE id=r.payment_info),reference_namespace=ready->>'namespace',
   variable_symbol=(ready->>'variableSymbol')::bigint,creditor_reference=ready->>'creditorReference'
   WHERE id=r.id;
  RETURN jsonb_build_object('nextAction','show_bank_instructions');
 END IF;
 RAISE EXCEPTION 'PAYMENT_OPERATION_UNAVAILABLE';
END $$;

-- SOURCE: payment_providers/operation_contexts.sql
-- Private read assembly. Prepared permissions never come from a client or live
-- beyond this invocation; mutation entrypoints re-authorize stored scopes.
CREATE OR REPLACE FUNCTION public.payment_method_contexts_internal(p_orders bigint[],p_grid boolean)
RETURNS TABLE(order_id bigint,context jsonb)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE read_access jsonb; selected_orders bigint[]; payments bigint[]; financials jsonb; permissions jsonb; refunds jsonb;
 providers eshop.payment_providers[]; online_methods text[]; fences bigint[]; entry record;
 o eshop.orders; pi eshop.payment_info; r eshop.payment_providers; fin jsonb; permission jsonb;
 pairing_account bigint; pairing_key text; pairing_access jsonb:='{}'; recovery_key text; recovery_candidates jsonb:='{}';
 refund_data jsonb; policy_data jsonb; policy jsonb; caps jsonb; methods jsonb; requests jsonb; pending numeric; is_online boolean;
BEGIN
 SELECT array_agg(ord.id),array_agg(DISTINCT pay.id) INTO selected_orders,payments
 FROM eshop.orders ord JOIN eshop.payment_info pay ON pay.id=ord.payment_info WHERE ord.id=ANY(p_orders);
 IF selected_orders IS NULL THEN RETURN; END IF;
 SELECT jsonb_object_agg(s.id,public.resolve_payment_method_policy_internal(s.organization,s.id)) INTO policy_data
 FROM (SELECT DISTINCT u.id,u.organization FROM public.units u JOIN public.occasions oc ON oc.unit=u.id JOIN eshop.orders ord ON ord.occasion=oc.id WHERE ord.id=ANY(selected_orders)) s;

 IF p_grid THEN
  SELECT jsonb_object_agg(s.occasion,public.can_read_orders(s.occasion)) INTO read_access
  FROM (SELECT DISTINCT ord.occasion FROM eshop.orders ord WHERE ord.id=ANY(selected_orders)) s;
 END IF;
 SELECT jsonb_object_agg(f.payment_id,to_jsonb(f)) INTO financials
 FROM public.payment_financial_totals_bulk_internal(payments) f;
 SELECT jsonb_object_agg(p.order_id,to_jsonb(p)) INTO permissions
 FROM public.payment_operation_permissions_internal(selected_orders) p;
 SELECT array_agg(p ORDER BY p.provider_key),array_agg(p.provider_key) FILTER(WHERE p.hosted_checkout)
 INTO providers,online_methods FROM eshop.payment_providers p;
 SELECT coalesce(array_agg(f.order_id),'{}') INTO fences FROM eshop.order_deletion_fences f WHERE f.order_id=ANY(selected_orders);

 -- Load requests and their settlement facts once, including reservations that
 -- have not changed the actual ledger. Instructions remain permission-filtered.
 SELECT jsonb_object_agg(summary.payment_info,summary.data) INTO refunds FROM (
  SELECT rr.payment_info,jsonb_build_object(
   'pending',coalesce(sum(rr.amount) FILTER(WHERE rr.status IN ('pending','processing','unknown')),0),
   'review',coalesce(bool_or(rr.result->'deviation'='true'::jsonb),false),
   'requests',jsonb_agg((CASE WHEN p_grid THEN jsonb_build_object('status',rr.status)
      ELSE to_jsonb(rr)||jsonb_build_object('cancellationCase',link.case_id,
       'transactionId',(SELECT s.transaction_id FROM eshop.refund_settlements s WHERE s.request_id=rr.id LIMIT 1)) END)
     ||jsonb_build_object('verification',p.verification,
    'hasSettlement',EXISTS(SELECT 1 FROM eshop.refund_settlements s WHERE s.request_id=rr.id AND s.voided_at IS NULL)) ORDER BY rr.created_at)
  ) data
  FROM eshop.refund_requests rr JOIN eshop.payment_providers p ON p.provider_key=rr.method
  LEFT JOIN eshop.cancellation_refund_links link ON link.request_id=rr.id
  WHERE rr.payment_info=ANY(payments) GROUP BY rr.payment_info
 ) summary;

 FOR entry IN SELECT ord AS order_row,pay AS payment_row,oc.unit FROM eshop.orders ord
  JOIN public.occasions oc ON oc.id=ord.occasion
  JOIN eshop.payment_info pay ON pay.id=ord.payment_info WHERE ord.id=ANY(selected_orders)
 LOOP
  o:=entry.order_row; pi:=entry.payment_row;
  fin:=financials->pi.id::text;
  policy:=policy_data->entry.unit::text;
  pairing_account:=NULL;
  IF pi.payment_method='bank' AND o.state IN ('created','ordered','paid','sent','storno','expired') THEN
   pairing_key:=jsonb_build_array(o.occasion,pi.bank_account)::text;
   IF NOT pairing_access ? pairing_key THEN
    pairing_access:=pairing_access||jsonb_build_object(pairing_key,
     public.can_manage_bank_account(pi.bank_account) AND public.can_write_orders(o.occasion));
   END IF;
   IF pairing_access->pairing_key='true'::jsonb THEN
    IF policy#>'{methods,bank,policyEnabled}'='true'::jsonb AND o.state<>'expired' THEN
     pairing_account:=pi.bank_account;
    ELSIF o.state<>'storno' THEN
     -- Recovery depends on the stored unit, account and currency.
     recovery_key:=jsonb_build_array(entry.unit,pi.bank_account,upper(trim(pi.currency_code)))::text;
     IF NOT recovery_candidates ? recovery_key THEN
      recovery_candidates:=recovery_candidates||jsonb_build_object(recovery_key,
       public.bank_sync_recovery_account_internal(pi.bank_account,entry.unit)
       AND EXISTS(SELECT FROM public.bank_sync_pairing_candidates_internal(pi.bank_account,true) c
        WHERE upper(trim((c.movement).currency))=upper(trim(pi.currency_code))));
     END IF;
     IF recovery_candidates->recovery_key='true'::jsonb THEN
      pairing_account:=pi.bank_account;
     END IF;
    END IF;
   END IF;
  END IF;
  permission:=coalesce(permissions->o.id::text,
   '{"can_record_cash":false,"can_refund_bank":false,"can_refund_provider":false}'::jsonb);
  refund_data:=refunds->pi.id::text; pending:=coalesce((refund_data->>'pending')::numeric,0);
  methods:='[]'; is_online:=coalesce(pi.payment_method=ANY(online_methods),false);
  FOREACH r IN ARRAY providers LOOP
   IF NOT ((NOT is_online AND NOT r.hosted_checkout) OR r.provider_key=pi.payment_method) THEN CONTINUE; END IF;
   caps:=public.payment_provider_call_internal(r.provider_key,'operation_capabilities',
    jsonb_build_object('orderId',o.id,'permissions',permission) ||
    CASE WHEN p_grid THEN jsonb_build_object('paymentGrid',true,'canReadOrders',read_access->o.occasion::text) ELSE '{}'::jsonb END);
   IF NOT r.refund_write_supported THEN caps:=caps||jsonb_build_object('refund',false,'reason','unsupported_operation');
   ELSIF NOT r.refund_write_enabled THEN caps:=caps||jsonb_build_object('refund',false,'reason','connector_write_disabled'); END IF;
   IF NOT p_grid THEN caps:=caps||jsonb_build_object('refundWriteSupported',r.refund_write_supported,'partialRefundSupported',r.partial_refund_supported,'refundObservationSupported',r.refund_observation_supported); END IF;
   IF NOT r.hosted_checkout AND policy#>ARRAY['methods',r.provider_key,'policyEnabled'] IS DISTINCT FROM 'true'::jsonb THEN
    caps:=caps||jsonb_build_object('refund',false,'record',false,'instructions',false,'visible',false,'reason',policy#>>ARRAY['methods',r.provider_key,'reason']);
   END IF;
   IF NOT p_grid THEN caps:=caps||jsonb_build_object('method',r.provider_key,'purpose',CASE WHEN r.verification='bank_event' THEN 'bank_refund_instruction' ELSE 'refund' END,
    'policyRevision',policy->'revision'); END IF;
   IF NOT r.partial_refund_supported AND greatest((fin->>'available')::numeric-pending,0)<(fin->>'net_received')::numeric THEN caps:=caps||jsonb_build_object('refund',false,'reason','full_refund_amount_unavailable'); END IF;
   IF r.hosted_checkout AND NOT (permission->>'can_refund_provider')::boolean THEN caps:=caps||jsonb_build_object('refund',false); END IF;
   IF caps->>'id' IS DISTINCT FROM r.provider_key THEN RAISE EXCEPTION 'PAYMENT_CAPABILITY_IDENTITY_MISMATCH'; END IF;
   IF o.id=ANY(fences) THEN caps:=caps||jsonb_build_object('refund',false,'record',false,'instructions',false,'reason','order_deletion_in_progress'); END IF;
   IF refund_data->'review'='true'::jsonb THEN caps:=caps||jsonb_build_object('refund',false,'instructions',false,'reason','refund_requires_review'); END IF;
   IF o.state NOT IN ('created','ordered','paid','sent','storno','expired') OR (fin->>'invalid_identity')::boolean OR (fin->>'net_received')::numeric<0 THEN
    caps:=caps||jsonb_build_object('refund',false,'instructions',false,'reason','payment_identity_or_state_unavailable'); END IF;
   IF o.state IN ('storno','expired','waiting','preparing') THEN caps:=caps||jsonb_build_object('record',false); END IF;
   IF p_grid THEN
    IF caps->'visible'='false'::jsonb THEN CONTINUE; END IF;
    caps:=jsonb_build_object('id',r.provider_key,'verification',caps->'verification',
     'record',caps->'record','refund',caps->'refund','instructions',caps->'instructions');
   END IF;
   methods:=methods||jsonb_build_array(caps);
  END LOOP;
  IF refund_data IS NULL THEN
   requests:='[]';
  ELSE
   SELECT coalesce(jsonb_agg((CASE WHEN p_grid THEN '{}'::jsonb ELSE jsonb_build_object('id',req->'id','method',req->'method','verification',req->'verification',
   'amount',req->>'amount','currency',req->'currency','createdAt',req->'created_at',
   'cancellationCase',req->'cancellationCase',
   'instructions',CASE WHEN req->>'verification'='bank_event' AND req->>'status'='pending' AND req->'hasSettlement'='false'::jsonb AND NOT is_online AND policy#>'{methods,bank,policyEnabled}'='true'::jsonb AND (permission->>'can_refund_bank')::boolean THEN req#>'{payload,instructions}' END,
   'purpose',CASE WHEN req->>'verification'='bank_event' THEN 'bank_refund_instruction' ELSE 'refund' END,
   'sourceOrderId',o.id,'sourcePaymentId',pi.id,'sourceMethod',pi.payment_method,
   'instructionAllowed',req->>'verification'='bank_event' AND req->>'status'='pending' AND req->'hasSettlement'='false'::jsonb AND NOT is_online AND policy#>'{methods,bank,policyEnabled}'='true'::jsonb AND (permission->>'can_refund_bank')::boolean,
   'canCancel',req->>'verification'='bank_event' AND req->>'status'='pending' AND (permission->>'can_refund_bank')::boolean,
   'transactionId',req->'transactionId') END) || jsonb_build_object(
   'status',req->'status',
   'canReopen',CASE WHEN req->>'verification'='bank_event' THEN req->>'status'='pending' AND req->'hasSettlement'='false'::jsonb AND NOT is_online AND policy#>'{methods,bank,policyEnabled}'='true'::jsonb AND (permission->>'can_refund_bank')::boolean ELSE (permission->>'can_refund_provider')::boolean END,
   'canCorrect',NOT is_online AND (permission->>'can_record_cash')::boolean AND req->>'verification'='local_commit' AND req->>'status'='succeeded' AND (req->>'hasSettlement')::boolean) ORDER BY ordinal),'[]') INTO requests
   FROM jsonb_array_elements(refund_data->'requests') WITH ORDINALITY items(req,ordinal);
  END IF;
  order_id:=o.id;
  IF p_grid THEN
   context:=jsonb_build_object('pending',pending::text,'available',greatest((fin->>'available')::numeric-pending,0)::text,
    'methods',methods,'requests',requests,'pairingAccountId',pairing_account,
    'invalidIdentity',(fin->>'invalid_identity')::boolean);
   RETURN NEXT;
   CONTINUE;
  END IF;
  context:=jsonb_build_object('sourceOrderId',o.id,'sourcePaymentId',pi.id,'sourceMethod',pi.payment_method,'gross',fin->>'gross_received','refunded',fin->>'refunded','net',fin->>'net_received',
   'pending',pending::text,'available',greatest((fin->>'available')::numeric-pending,0)::text,'currency',trim(pi.currency_code),
   'methods',methods,'requests',requests,'pairingAccountId',pairing_account,'invalidIdentity',(fin->>'invalid_identity')::boolean,
   'due',greatest(coalesce(o.price,0)-(fin->>'net_received')::numeric,0)::text,'deposit',pi.deposit_amount);
  RETURN NEXT;
 END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION public.payment_method_contexts_internal(bigint[],boolean) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.payment_method_contexts_internal(p_orders bigint[])
RETURNS TABLE(order_id bigint,context jsonb)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT * FROM public.payment_method_contexts_internal(p_orders,false);
$$;
REVOKE ALL ON FUNCTION public.payment_method_contexts_internal(bigint[]) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: emails/email_reporting.sql
CREATE OR REPLACE FUNCTION public.order_email_current_issues_bulk(p_orders bigint[])
RETURNS TABLE(order_id bigint,issues jsonb)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 RETURN QUERY

 WITH RECURSIVE selected_orders AS MATERIALIZED (
  SELECT o.* FROM eshop.orders o WHERE o.id=ANY(p_orders) AND o.state<>'storno'
 ), scoped_messages AS MATERIALIZED (
  SELECT m.* FROM public.email_messages m JOIN selected_orders o ON o.id=m.order_id AND o.occasion=m.occasion
  JOIN public.occasions oc ON oc.id=o.occasion AND oc.organization=m.organization
 ), event_times AS MATERIALIZED (
  SELECT e.message_id,max(e.provider_time) FILTER(WHERE e.event_type='bounce') bounce,
   max(e.provider_time) FILTER(WHERE e.event_type='delivery') delivery,
   max(e.provider_time) FILTER(WHERE e.event_type IN ('bounce','complaint','reject','rendering_failure')) failure
  FROM public.email_delivery_events e JOIN scoped_messages m ON m.message_id=e.message_id GROUP BY e.message_id
 ), messages AS MATERIALIZED (
  SELECT m.*,CASE WHEN m.complained_at IS NULL AND m.last_error IS DISTINCT FROM 'post_action_failed'
   AND coalesce(m.provider_failure,'') NOT IN ('reject','rendering_failure')
   AND greatest(m.bounced_at,events.bounce) IS NOT NULL
   AND greatest(m.delivered_at,events.delivery)>greatest(m.bounced_at,events.bounce)
   THEN 'delivery' ELSE public.email_reporting_state(m::public.email_messages) END rs,events.failure FROM scoped_messages m
  LEFT JOIN event_times events ON events.message_id=m.message_id),
 -- Unrepaired messages are their own leaves. Follow actual repair links
 -- only, carrying the root identity and the current leaf's reporting fields.
 -- Choose the deepest branch before filtering by its accumulated issue flag.
 nodes AS MATERIALIZED (
  SELECT m.order_id,m.message_id,m.message_kind,m.data->>'repair_source_message_id' parent_id,
   m.recipient,m.rs,m.last_error,m.workflow_state,m.delivered_at,m.source_version,m.data->>'repair_payment_fingerprint' fingerprint,m.created_at,m.bounced_at,m.complained_at,m.failure,
   m.rs IN ('bounce','complaint','reject','rendering_failure','dead','suppressed','unknown','retry_wait','delay','blocked','sending','post_action_failed')
    OR (m.message_kind IN ('order_confirmation','order_tickets') AND m.workflow_state IN ('pending','preparing') AND m.target_time<=now()) problem,
   bool_or(m.data->>'repair_source_message_id' IS NOT NULL) OVER (PARTITION BY m.order_id,m.message_kind) has_repairs
  FROM messages m
 ), repairs AS MATERIALIZED (
  SELECT n.* FROM nodes n WHERE n.parent_id IS NOT NULL
 ), chain AS (
  SELECT n.order_id,n.message_id root,n.message_id leaf,ARRAY[n.message_id] path,n.message_kind,n.recipient original_recipient,n.problem,
   n.recipient,n.rs,n.last_error,n.workflow_state,n.delivered_at,n.source_version,n.fingerprint,n.created_at,n.bounced_at,n.complained_at,n.failure
  FROM nodes n WHERE (n.problem OR n.has_repairs) AND (n.parent_id IS NULL OR NOT EXISTS(
   SELECT 1 FROM nodes parent WHERE parent.message_id::text=n.parent_id AND parent.message_kind=n.message_kind AND parent.order_id=n.order_id))
  UNION ALL
  SELECT c.order_id,c.root,m.message_id,c.path||m.message_id,c.message_kind,c.original_recipient,c.problem OR m.problem,
   m.recipient,m.rs,m.last_error,m.workflow_state,m.delivered_at,m.source_version,m.fingerprint,m.created_at,m.bounced_at,m.complained_at,m.failure
  FROM chain c JOIN repairs m ON m.parent_id=c.leaf::text AND m.message_kind=c.message_kind AND m.order_id=c.order_id
  WHERE NOT m.message_id=ANY(c.path)),
 delivered_tickets AS MATERIALIZED (
  SELECT m.order_id,m.recipient,m.source_version,m.data->>'repair_payment_fingerprint' fingerprint,m.delivered_at FROM messages m
  WHERE m.message_kind='order_tickets' AND m.rs IN ('delivery','open','click') AND m.delivered_at IS NOT NULL
 ),
 leaves AS (SELECT DISTINCT ON (c.order_id,c.root) * FROM chain c ORDER BY c.order_id,c.root,cardinality(c.path) DESC,c.leaf),
 issues AS (
  SELECT c.order_id,c.root source_message_id,c.leaf message_id,c.message_kind kind,c.original_recipient,
   c.recipient,c.rs state,
   coalesce(c.last_error,CASE WHEN c.workflow_state IN ('pending','preparing','blocked') THEN
    (SELECT CASE WHEN paused THEN 'queue_paused' WHEN daily_quota<=provider_sent_24h THEN 'queue_limit' END FROM public.email_capacity) END) reason,
   (SELECT reason FROM public.email_suppressions WHERE recipient=lower(c.recipient)) suppression_reason,
   CASE WHEN o.state='storno' THEN 'cancelled'
    WHEN c.rs IN ('delivery','open','click') AND c.delivered_at IS NOT NULL
     AND (c.recipient IS DISTINCT FROM o.data->>'email' OR c.source_version IS DISTINCT FROM o.email_payment_version
      OR (c.fingerprint IS NOT NULL AND c.fingerprint IS DISTINCT FROM public.order_email_payment_fingerprint(o.id))) THEN 'stale_delivery'
    WHEN c.leaf<>c.root AND c.rs IN ('pending','preparing','accepted','open','click','sending','blocked') THEN 'waiting_repair'
    ELSE c.rs END resolution,
   (c.message_kind<>public.order_checkout_email_kind_internal(o.id)) obsolete
  FROM leaves c
  JOIN eshop.orders o ON o.id=c.order_id
  WHERE c.problem
   -- Current ticket delivery resolves an obsolete confirmation or a ticket
   -- recipient failure on a previous address, including an independent resend.
   AND NOT (o.state IN ('paid','sent')
    AND (c.message_kind='order_confirmation'
     OR (c.message_kind='order_tickets'
      AND lower(btrim(c.recipient))<>lower(btrim(o.data->>'email'))
      AND (c.rs='bounce' OR (c.rs='suppressed' AND EXISTS(
       SELECT 1 FROM public.email_suppressions s WHERE s.recipient=lower(c.recipient) AND s.reason='hard_bounce')))))
    AND EXISTS(SELECT 1 FROM delivered_tickets tickets WHERE tickets.order_id=c.order_id
     AND tickets.recipient=o.data->>'email' AND tickets.source_version=o.email_payment_version
     AND (tickets.fingerprint IS NULL
      OR tickets.fingerprint=public.order_email_payment_fingerprint(o.id))
     AND tickets.delivered_at>greatest(c.created_at,c.bounced_at,c.complained_at,
      c.failure)))
   AND NOT (c.delivered_at IS NOT NULL AND c.rs IN ('delivery','open','click')
    AND c.recipient=o.data->>'email' AND c.source_version=o.email_payment_version
    AND (c.fingerprint IS NULL OR c.fingerprint=public.order_email_payment_fingerprint(o.id))))
 SELECT o.id::bigint,coalesce(jsonb_agg(to_jsonb(i)-'order_id' ORDER BY i.source_message_id)
  FILTER(WHERE i.source_message_id IS NOT NULL),'[]'::jsonb)
 FROM eshop.orders o LEFT JOIN issues i ON i.order_id=o.id WHERE o.id=ANY(p_orders) GROUP BY o.id;

END;
$$;

-- SOURCE: eshop_orders/ticket_grid.sql
-- Only get_orders calls this projection, after resolving and authorizing the
-- occasion. The ticket grid uses the payment deadline to display expired rows.
CREATE OR REPLACE FUNCTION public.ticket_grid_orders_internal(p_occasion_id bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, extensions AS $$
WITH selected_orders AS MATERIALIZED (
    SELECT id, order_symbol, order_sequence, created_at, state, currency_code, payment_info, data
    FROM eshop.orders WHERE occasion = p_occasion_id
), items AS MATERIALIZED (
    SELECT x.id, x."order", x.ticket, x.product
    FROM eshop.order_product_ticket x JOIN selected_orders o ON o.id = x."order"
    WHERE x.ticket IS NOT NULL
), allocations AS MATERIALIZED (
    -- Match order_tickets_with_seating_bulk_internal precedence without
    -- expanding seated blueprint nodes or generating printable seat labels.
    SELECT x."order", x.ticket, x.product,
        CASE WHEN s.blueprint IS NOT NULL THEN false
             WHEN public.order_standing_spot_metadata_internal(s.id) IS NOT NULL THEN true
        END AS standing
    FROM items x JOIN eshop.spots s ON s.order_product_ticket = x.id
    WHERE s.occasion = p_occasion_id
), assignments AS (
    SELECT "order", ticket, product, bool_and(standing) AS standing
    FROM allocations GROUP BY "order", ticket, product
), snapshots AS MATERIALIZED (
    SELECT o.id AS order_id, t.ordinal, (t.value->>'id')::bigint AS ticket_id,
        t.value->'products' AS products
    FROM selected_orders o
    CROSS JOIN LATERAL jsonb_array_elements(o.data->'tickets') WITH ORDINALITY t(value, ordinal)
), ticket_rows AS (
    SELECT t.order_id, t.ordinal, jsonb_build_object(
        'id', t.ticket_id,
        'products', coalesce(jsonb_agg(jsonb_build_object(
            'price', p.value->'price',
            'is_standing', coalesce(a.standing, p.value->'is_standing' = 'true'::jsonb, false)
        ) ORDER BY p.ordinal) FILTER (WHERE p.ordinal IS NOT NULL), '[]')
    ) AS snapshot
    FROM snapshots t
    LEFT JOIN LATERAL jsonb_array_elements(t.products) WITH ORDINALITY p(value, ordinal) ON true
    LEFT JOIN assignments a ON a."order" = t.order_id AND a.ticket = t.ticket_id
        AND a.product = (p.value->>'id')::bigint
    GROUP BY t.order_id, t.ordinal, t.ticket_id
), sold AS (
    SELECT order_id, jsonb_agg(snapshot ORDER BY ordinal) AS tickets
    FROM ticket_rows GROUP BY order_id
)
SELECT jsonb_build_object(
    'orders', coalesce((SELECT jsonb_agg(jsonb_build_object(
        'id', o.id, 'order_symbol', o.order_symbol, 'order_sequence', o.order_sequence,
        'created_at', o.created_at, 'state', o.state, 'currency_code', o.currency_code,
        'payment_info', o.payment_info,
        'data', jsonb_build_object('name', o.data->'name', 'surname', o.data->'surname',
            'email', o.data->'email', 'tickets', coalesce(s.tickets, '[]'))
    )) FROM selected_orders o LEFT JOIN sold s ON s.order_id = o.id), '[]'),
    'order_product_ticket', coalesce((SELECT jsonb_agg(to_jsonb(x)) FROM items x), '[]'),
    'payment_info', coalesce((SELECT jsonb_agg(jsonb_build_object('id', pi.id, 'deadline', pi.deadline))
        FROM eshop.payment_info pi WHERE pi.id IN (SELECT payment_info FROM selected_orders)), '[]')
);
$$;
REVOKE ALL ON FUNCTION public.ticket_grid_orders_internal(bigint) FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: eshop_orders/get_orders.sql
CREATE OR REPLACE FUNCTION public.get_orders(
    p_occasion_link TEXT,
    p_form_link TEXT DEFAULT NULL,
    p_options JSONB DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_occasion_id BIGINT;
    v_form_id BIGINT;
    v_orders_grid BOOLEAN := coalesce((p_options->>'orders_grid')::boolean, false);
    spotsData JSONB;
    productsData JSONB;
    productTypesData JSONB;
    ticketsData JSONB;
    ordersData JSONB;
    ordersHistoryData JSONB;
    orderProductTicketsData JSONB;
    paymentInfoData JSONB;
    formsData JSONB;
    usersData JSONB; -- ADDED: Variable for user info data
BEGIN
    -- This function retrieves order and reservation details for a given occasion.
    -- It can conditionally include related data like spots, history, and users.
    --
    -- 'include_orders_history': If true, it fetches 'orders_history' and the
    --                           associated 'users' who created those history records.

    -- 1. Input Validation: Ensure at least one link is provided.
    IF p_occasion_link IS NULL AND p_form_link IS NULL THEN
        RETURN jsonb_build_object('code', 400, 'message', 'Either occasion_link or form_link must be provided');
    END IF;

    -- 2. Determine occasion_id based on the provided link.
    IF p_occasion_link IS NOT NULL THEN
        SELECT id
        INTO v_occasion_id
        FROM public.occasions
        WHERE id = public.resolve_occasion_link_internal(p_occasion_link)
          AND organization = (SELECT ui.organization FROM public.user_info ui WHERE ui.id = auth.uid());
    ELSE
        SELECT occasion, id
        INTO v_occasion_id, v_form_id
        FROM public.forms
        WHERE id = public.resolve_form_link_internal(p_form_link)
          AND occasion IN (SELECT o.id FROM public.occasions o WHERE o.organization = (SELECT ui.organization FROM public.user_info ui WHERE ui.id = auth.uid()));
    END IF;

    -- 3. Check if a valid occasion was found.
    IF v_occasion_id IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'The provided link is invalid or not linked to any occasion');
    END IF;

    -- 4. Authorization check.
    IF public.can_read_orders(v_occasion_id) IS NOT TRUE THEN
        RETURN jsonb_build_object('code', 403, 'message', 'User is not authorized to access this occasion');
    END IF;

    -- Conditionally fetch spots based on p_options for optimization
    IF (p_options->>'include_spots')::BOOLEAN = TRUE THEN
        SELECT jsonb_agg(jsonb_build_object(
            'id', s.id,
            'title', s.title,
            'product', s.product,
            'order_product_ticket', s.order_product_ticket,
            'state', CASE
                WHEN s.order_product_ticket IS NOT NULL THEN 'ordered'
                WHEN s.secret IS NOT NULL AND s.secret_expiration_time > now() THEN 'selected'
                ELSE 'available'
            END
        ))
        INTO spotsData
        FROM eshop.spots s
        WHERE s.occasion = v_occasion_id
          AND s.order_product_ticket IS NOT NULL;
    END IF;

    -- Fetch all products linked to the occasion
    SELECT jsonb_agg(jsonb_build_object(
        'id', p.id,
        'title', p.title,
        'price', p.price,
        'currency_code', p.currency_code,
        'type', pt.type
    ))
    INTO productsData
    FROM eshop.products p
    JOIN eshop.product_types pt ON pt.id = p.product_type
    WHERE pt.occasion = v_occasion_id;

    -- Fetch product types for the occasion
    SELECT jsonb_agg(jsonb_build_object(
        'id', pt.id,
        'type', pt.type,
        'title', pt.title,
        'description', pt.description
    ))
    INTO productTypesData
    FROM eshop.product_types pt
    WHERE pt.occasion = v_occasion_id;

    -- Fetch tickets linked to the occasion
    SELECT jsonb_agg(jsonb_build_object(
        'id', t.id,
        'created_at', t.created_at,
        'updated_at', t.updated_at,
        'ticket_symbol', t.ticket_symbol,
        'state', t.state,
        'note', t.note,
        'note_hidden', t.note_hidden,
        'batch', (SELECT jsonb_build_object('id',i.batch_id,'title',b.title,'ordinal',i.ordinal,'saleOrderId',i.sale_order_id) FROM eshop.ticket_batch_items i JOIN eshop.ticket_batches b ON b.id=i.batch_id WHERE i.ticket_id=t.id),
        'allowedActions',CASE WHEN EXISTS(SELECT 1 FROM eshop.ticket_batch_items i WHERE i.ticket_id=t.id) THEN
          jsonb_build_array('view') || CASE WHEN EXISTS(SELECT 1 FROM eshop.ticket_batch_document_parts d WHERE d.kind='single' AND d.ticket_ids=ARRAY[t.id] AND d.state='ready') THEN jsonb_build_array('download') ELSE '[]'::jsonb END ||
          CASE WHEN public.can_write_orders(t.occasion) THEN jsonb_build_array('note') ||
            CASE WHEN t.state<>'storno' AND EXISTS(SELECT 1 FROM eshop.ticket_batch_items i WHERE i.ticket_id=t.id AND i.sale_order_id IS NOT NULL)
              THEN jsonb_build_array('use','reset','cancel') ELSE '[]'::jsonb END ELSE '[]'::jsonb END END,
        'data', t.data
    ))
    INTO ticketsData
    FROM eshop.tickets t
    WHERE t.occasion = v_occasion_id;

    -- The ticket list needs buyer identity, historical prices and allocated
    -- places, but it does not need financial controls or whole order snapshots.
    IF (p_options->>'ticket_grid')::boolean IS TRUE
      AND p_occasion_link IS NOT NULL AND p_form_link IS NULL THEN
        RETURN jsonb_build_object(
            'code', 200, 'occasion_id', v_occasion_id,
            'data', public.ticket_grid_orders_internal(v_occasion_id) || jsonb_build_object(
                'spots', COALESCE(spotsData, '[]'::jsonb),
                'products', COALESCE(productsData, '[]'::jsonb),
                'product_types', '[]'::jsonb,
                'tickets', COALESCE(ticketsData, '[]'::jsonb),
                'forms', '[]'::jsonb, 'orders_history', '[]'::jsonb, 'users', '[]'::jsonb
            )
        );
    END IF;

    -- The orders tab supplies its own form list with field definitions.
    IF NOT v_orders_grid THEN
        SELECT jsonb_agg(jsonb_build_object(
            'id', f.id,
            'data', f.data,
            'key', f.key,
            'occasion', f.occasion,
            'type', f.type,
            'deadline_duration_seconds', f.deadline_duration_seconds,
            'participant_capacity',f.participant_capacity,
            'waitlist_enabled',f.waitlist_enabled,
            'show_remaining_capacity',f.show_remaining_capacity,
            'waitlist_offer_duration_seconds',f.waitlist_offer_duration_seconds,
            'capacity',public.get_form_capacity_snapshot_internal(f.id),
            'registrationMode',public.get_form_registration_mode_internal(f.id),
            'is_open', f.is_open,
            'link', f.link,
            'blueprint', f.blueprint,
            'title', f.title
        ))
        INTO formsData
        FROM public.forms f
        WHERE f.occasion = v_occasion_id;
    END IF;

    -- Ordinary orders need only activity/actions. Resolve ticket/offer lifecycles
    -- once only for orders that expose a full waitlist summary.
    WITH selected_orders AS MATERIALIZED (
        SELECT o.*, CASE WHEN o.state='waitlisted' OR o.source_waitlist_order_id IS NOT NULL
          OR EXISTS(SELECT 1 FROM eshop.waitlist_offers WHERE order_id=o.id)
          THEN public.get_waitlist_summary_internal(o.id)
          ELSE public.get_order_action_summary_internal(o.state)
        END AS waitlist_summary
        FROM eshop.orders o
        WHERE o.occasion = v_occasion_id
          AND (v_form_id IS NULL OR o.form = v_form_id)
    ), seating_data AS MATERIALIZED (
        SELECT CASE WHEN (p_options->>'include_full_order_data')::boolean = TRUE
            THEN public.order_tickets_with_seating_bulk_internal(coalesce(jsonb_object_agg(o.id,coalesce(o.data->'tickets','[]')),'{}')) END snapshots
        FROM selected_orders o WHERE (p_options->>'include_full_order_data')::boolean = TRUE
    )
        SELECT jsonb_agg(jsonb_build_object(
            'id', o.id, 'order_symbol', o.order_symbol, 'order_sequence', o.order_sequence, 'created_at', o.created_at, 'updated_at', o.updated_at, 'price', o.price, 'state', o.state, 'currency_code', o.currency_code,
            'waitlistSummary',CASE WHEN o.state='waitlisted' OR o.source_waitlist_order_id IS NOT NULL
              OR EXISTS(SELECT 1 FROM eshop.waitlist_offers WHERE order_id=o.id)
              THEN o.waitlist_summary END,
            'isActive',(o.waitlist_summary->>'isActive')::boolean,
            'allowedActions',public.get_order_allowed_actions_internal_v1(o.id,o.waitlist_summary),
            'paymentChannel',CASE WHEN o.data ? 'ticketBatchOrigin' THEN 'cash' END,
            'batchId',(SELECT b.id FROM eshop.ticket_batches b WHERE b.stock_order_id=o.id),
            'source_waitlist_order_id',o.source_waitlist_order_id,
            'form_id', o.form,
            'form', jsonb_build_object('id', o.form),
            'data', CASE
                WHEN (p_options->>'include_full_order_data')::BOOLEAN = TRUE THEN o.data || jsonb_build_object('tickets', sd.snapshots->o.id::text)
                ELSE jsonb_build_object('name', o.data->>'name', 'surname', o.data->>'surname', 'email', o.data->>'email', 'note', o.data->>'note')
            END,
            'payment_info', o.payment_info, 'note_hidden', o.note_hidden
        ))
        INTO ordersData
        FROM selected_orders o CROSS JOIN seating_data sd;

    -- Extract order IDs from the (potentially filtered) ordersData JSONB
    WITH order_ids AS (
        SELECT (order_obj->>'id')::BIGINT AS id
        FROM jsonb_array_elements(COALESCE(ordersData, '[]'::jsonb)) order_obj
    )
    -- Fetch relevant order-product-ticket data based on extracted order IDs
    SELECT jsonb_agg(jsonb_build_object('id', opt.id, 'order', opt."order", 'product', opt.product, 'ticket', opt.ticket))
    INTO orderProductTicketsData
    FROM eshop.order_product_ticket opt
    WHERE opt."order" IN (SELECT id FROM order_ids);

    -- One statement keeps the bulk context and stored payment values on the
    -- same snapshot. Reuse pending totals and each account's warning as well.
    WITH selected_order_payments AS MATERIALIZED (
        SELECT (order_obj->>'id')::bigint AS order_id, (order_obj->>'payment_info')::bigint AS payment_id
        FROM jsonb_array_elements(COALESCE(ordersData, '[]'::jsonb)) order_obj
    ), payment_contexts AS MATERIALIZED (
        SELECT jsonb_object_agg(c.order_id, c.context) AS contexts
        FROM public.payment_method_contexts_internal(
            ARRAY(SELECT order_id FROM selected_order_payments), v_orders_grid
        ) c
    ), payment_ids AS MATERIALIZED (
        SELECT DISTINCT payment_id FROM selected_order_payments WHERE payment_id IS NOT NULL
    ), grid_payment_owners AS MATERIALIZED (
        -- The grid needs trustworthy per-order controls. A payment with
        -- multiple owners has no unambiguous context for those controls.
        SELECT o.payment_info, min(o.id)::text AS order_id
        FROM eshop.orders o JOIN payment_ids p ON p.payment_id = o.payment_info
        WHERE v_orders_grid
        GROUP BY o.payment_info
        HAVING count(*) = 1
    ), selected_payments AS MATERIALIZED (
        SELECT pi.*, pc.contexts->(CASE WHEN v_orders_grid THEN owner.order_id
            ELSE (SELECT id::text FROM eshop.orders WHERE payment_info = pi.id) END) AS operation_context
        FROM eshop.payment_info pi
        JOIN payment_ids p ON p.payment_id = pi.id
        CROSS JOIN payment_contexts pc
        LEFT JOIN grid_payment_owners owner ON owner.payment_info = pi.id
    ), bank_warnings AS MATERIALIZED (
        SELECT scope.bank_account,public.bank_sync_warning(scope.bank_account) AS warning
        FROM (SELECT DISTINCT bank_account FROM selected_payments) scope
    )
    SELECT jsonb_agg(jsonb_build_object(
        'id', pi.id, 'payment_method', pi.payment_method, 'bank_account', pi.bank_account, 'variable_symbol', pi.variable_symbol, 'amount', pi.amount, 'deposit_amount', pi.deposit_amount,
        'deposit_deadline', pi.deposit_deadline, 'paid', pi.paid, 'returned', pi.returned, 'net',coalesce(pi.paid,0)-coalesce(pi.returned,0)+public.cancellation_participation_delta_internal(pi.id),
        'pending',coalesce((pi.operation_context->>'pending')::numeric,0),
        'paymentOperations',pi.operation_context, 'deadline', pi.deadline, 'currency_code', pi.currency_code, 'data', pi.data,
        'bank_sync_warning', bw.warning
    ))
    INTO paymentInfoData
    FROM selected_payments pi
    JOIN bank_warnings bw ON bw.bank_account IS NOT DISTINCT FROM pi.bank_account;

    -- Conditionally fetch orders history and related users based on p_options
    IF (p_options->>'include_orders_history')::BOOLEAN = TRUE THEN
        -- First, fetch the history records
        WITH order_ids AS (
            SELECT (order_obj->>'id')::BIGINT AS id
            FROM jsonb_array_elements(COALESCE(ordersData, '[]'::jsonb)) order_obj
        )
        SELECT jsonb_agg(jsonb_build_object(
            'id', oh.id, 'created_at', oh.created_at, 'created_by', oh.created_by, 'data', oh.data,
            'order', oh."order", 'order_symbol', (SELECT o.order_symbol FROM eshop.orders o WHERE o.id=oh."order"), 'order_sequence', (SELECT o.order_sequence FROM eshop.orders o WHERE o.id=oh."order"), 'state', oh.state, 'price', oh.price, 'currency_code', oh.currency_code
        ))
        INTO ordersHistoryData
        FROM eshop.orders_history oh
        WHERE oh."order" IN (SELECT id FROM order_ids);

        -- Second, fetch the unique users who created those history records
        WITH user_ids AS (
            SELECT DISTINCT (history_obj->>'created_by')::UUID AS id
            FROM jsonb_array_elements(COALESCE(ordersHistoryData, '[]'::jsonb)) history_obj
            WHERE history_obj->>'created_by' IS NOT NULL
        )
        SELECT jsonb_agg(jsonb_build_object(
            'id', ui.id,
            'name', ui.name,
            'surname', ui.surname,
            'email_readonly', ui.email_readonly
        ))
        INTO usersData
        FROM public.user_info ui
        WHERE ui.id IN (SELECT id FROM user_ids);
    END IF;


    -- Return combined data
    RETURN jsonb_build_object(
        'code', 200,
        'occasion_id', v_occasion_id,
        'data', jsonb_build_object(
            'spots', COALESCE(spotsData, '[]'::jsonb),
            'products', COALESCE(productsData, '[]'::jsonb),
            'product_types', COALESCE(productTypesData, '[]'::jsonb),
            'tickets', COALESCE(ticketsData, '[]'::jsonb),
            'orders', COALESCE(ordersData, '[]'::jsonb),
            'order_product_ticket', COALESCE(orderProductTicketsData, '[]'::jsonb),
            'payment_info', COALESCE(paymentInfoData, '[]'::jsonb),
            'forms', COALESCE(formsData, '[]'::jsonb),
            'orders_history', COALESCE(ordersHistoryData, '[]'::jsonb),
            'users', COALESCE(usersData, '[]'::jsonb)
        )
    );
END;
$$;

-- SOURCE: eshop_orders/get_orders_tab_data.sql
CREATE OR REPLACE FUNCTION public.get_orders_tab_data(
    p_occasion_link TEXT,
    p_notification_group JSONB DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
    v_orders_data JSONB;
    v_forms_data JSONB;
    v_notification_ids JSONB := '[]'::jsonb;
BEGIN

    SELECT get_orders(p_occasion_link, NULL, '{"orders_grid":true}'::jsonb) INTO v_orders_data;

    IF (v_orders_data->>'code')::INT <> 200 THEN
          RAISE EXCEPTION 'get_orders failed: %', v_orders_data->>'message';
    END IF;

    SELECT get_all_forms_with_fields(p_occasion_link) INTO v_forms_data;

    IF (v_forms_data->>'code')::INT <> 200 THEN
          RAISE EXCEPTION 'get_all_forms_with_fields failed: %', v_forms_data->>'message';
    END IF;

    v_orders_data:=jsonb_set(v_orders_data,'{data,orders}',coalesce((SELECT jsonb_agg(o) FROM jsonb_array_elements(v_orders_data#>'{data,orders}') o WHERE o->>'state' IS DISTINCT FROM 'stock'),'[]'));
    IF p_notification_group IS NOT NULL THEN
      SELECT public.notification_center_order_selection(
        (v_orders_data->>'occasion_id')::bigint,p_notification_group) INTO v_notification_ids;
      -- Keep only records in the independently authorized orders response.
      SELECT coalesce(jsonb_agg(o->'id'),'[]'::jsonb) INTO v_notification_ids
      FROM jsonb_array_elements(v_orders_data#>'{data,orders}') o
      WHERE (o->>'id')::bigint IN (SELECT value::bigint FROM jsonb_array_elements_text(v_notification_ids));
    END IF;
    IF p_notification_group->>'markRead'='true' THEN
      PERFORM public.mark_notification_center_view_item_read(
        (p_notification_group->>'organization')::bigint,p_notification_group);
    END IF;
    -- No orders means no delivery status. Do not resolve an ambiguous event slug.
    RETURN (v_orders_data->'data') || jsonb_build_object('notification_order_ids',v_notification_ids,'forms', v_forms_data->'data', 'email_delivery',
      CASE WHEN jsonb_array_length(v_orders_data#>'{data,orders}') = 0
        THEN '{}'::jsonb
        ELSE public.get_order_email_summaries(
          (v_orders_data->>'occasion_id')::bigint,
          ARRAY(SELECT (ord->>'id')::bigint
            FROM jsonb_array_elements(v_orders_data#>'{data,orders}') ord))
      END);
END;
$$;
REVOKE ALL ON FUNCTION public.get_orders_tab_data(text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_orders_tab_data(text,jsonb) TO anon,authenticated,service_role;
