-- Release offline browser purchases at order acceptance and enable paid-return cohorts on verified storefronts.

-- SOURCE: eshop_forms/card_purchase_timing.sql
-- Enable paid-return cohorts only for storefronts running the receiver.
ALTER TABLE analytics.organization_policy
 ADD COLUMN IF NOT EXISTS card_return_origins text[] NOT NULL DEFAULT '{}';

CREATE OR REPLACE FUNCTION public.form_card_return_receiver_enabled_internal(p_order bigint,p_method text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(
  SELECT FROM (
   SELECT organization_id,return_base_url FROM eshop.stripe_checkout_attempts
    WHERE p_method='stripe' AND order_id=p_order
   UNION ALL
   SELECT organization_id,return_base_url FROM eshop.gopay_attempts
    WHERE p_method='gopay' AND order_id=p_order
   UNION ALL
   SELECT organization_id,return_base_url FROM eshop.barion_attempts
    WHERE p_method='barion' AND order_id=p_order
  ) attempt
  JOIN analytics.organization_policy policy ON policy.organization=attempt.organization_id
  WHERE substring(attempt.return_base_url FROM '^https://[^/?#]+')=ANY(policy.card_return_origins)
 );
$$;
REVOKE ALL ON FUNCTION public.form_card_return_receiver_enabled_internal(bigint,text) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_forms/form_measurement_decision.sql
-- Evaluate each form's current configuration once per caller. The order
-- cohort, visitor consent and payment evidence are checked by their own owners.
CREATE OR REPLACE FUNCTION public.form_measurement_decision_internal(p_form bigint)
RETURNS TABLE(requested_enabled boolean,organization_allowed boolean,organization_enabled boolean,
 unit_enabled boolean,privacy_policy_valid boolean,runtime_supported boolean,destination_configured boolean,
 policy_revision bigint,conversion_eligible boolean,browser_eligible boolean,capi_unit bigint,purchase_timing text)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH scope AS MATERIALIZED (
  SELECT public.normalize_form_metadata_internal(f.data)->'analytics' settings,
   coalesce(p.enabled,false) organization_allowed,coalesce(p.revision,0) policy_revision,
   coalesce(org.data->'FORM_MEASUREMENT_ENABLED'='true'::jsonb,false) organization_enabled,
   coalesce(u.data->'measurement_enabled'='true'::jsonb,false) unit_enabled,
   coalesce(length(u.data->>'measurement_privacy_url') BETWEEN 1 AND 2048
    AND (u.data->>'measurement_privacy_url') ~ (public.configuration_settings_contract_internal_v1()#>>'{unit,measurement_privacy_url,pattern}'),false)
    privacy_policy_valid,
   public.form_measurement_runtime_supported_internal(r.runtime_profile,r.runtime_origin,r.parent_origins) runtime_supported,
   coalesce(nullif(btrim(u.data->>'measurement_gtm_container'),''),nullif(u.data->>'measurement_scripts','')) IS NOT NULL destination_configured,
   public.is_demo_occasion(f.occasion) demo,
   c.unit connector_unit,c.paused_at
  FROM public.forms f JOIN public.occasions o ON o.id=f.occasion
  JOIN public.units u ON u.id=o.unit AND u.organization=o.organization
  JOIN public.organizations org ON org.id=o.organization
  LEFT JOIN analytics.organization_policy p ON p.organization=o.organization
  LEFT JOIN analytics.unit_runtime r ON r.unit=u.id
  LEFT JOIN analytics.meta_purchase_forms m ON m.form=f.id AND m.unit=u.id
  LEFT JOIN analytics.meta_purchase_connectors c ON c.unit=m.unit AND c.enabled
  WHERE f.id=p_form
 ), readiness AS (
  SELECT scope.*,coalesce(settings->'enabled'='true'::jsonb,false) requested_enabled,
   coalesce(settings->'enabled'='true'::jsonb,false) AND organization_allowed AND organization_enabled
    AND unit_enabled AND privacy_policy_valid conversion_eligible
  FROM scope
 )
 SELECT d.requested_enabled,d.organization_allowed,d.organization_enabled,d.unit_enabled,d.privacy_policy_valid,
  d.runtime_supported AND NOT d.demo,d.destination_configured,d.policy_revision,d.conversion_eligible,
  d.conversion_eligible AND d.runtime_supported AND NOT d.demo AND d.destination_configured,
  CASE WHEN NOT d.demo AND d.paused_at IS NULL THEN d.connector_unit END,
  -- Preserve the legacy cohort for hosted cards whose return is still served
  -- by an older web build. The snapshot publisher chooses timing per payment.
  CASE WHEN (d.connector_unit IS NOT NULL AND NOT d.demo) OR d.settings->>'purchase_timing'='paid'
   THEN 'paid' ELSE 'order' END
 FROM readiness d;
$$;
REVOKE ALL ON FUNCTION public.form_measurement_decision_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_forms/form_measurement_publisher.sql
-- Business callers own authorization, replay and their transaction. Only
-- these four business moments may mint a conversion identity.
CREATE OR REPLACE FUNCTION public.publish_form_measurement_event_internal(p_event text,p_order bigint)
RETURNS uuid LANGUAGE plpgsql VOLATILE SET search_path=public,extensions AS $$
DECLARE
 o eshop.orders;
 decision record;
 fact_kind text;
 items jsonb;
 total numeric;
 payload jsonb;
 identity uuid:=gen_random_uuid();
 published uuid;
 brand text;
 payment_method text;
BEGIN
 IF (p_event IN ('checkout_finalized','waitlist_registered','waitlist_offer_accepted','order_fully_paid')) IS NOT TRUE THEN
  RAISE invalid_parameter_value USING MESSAGE='Unknown form measurement event';
 END IF;
 BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF NOT FOUND THEN RETURN NULL; END IF;

 fact_kind:=CASE
  WHEN p_event='order_fully_paid' THEN 'order_fully_paid'
  WHEN p_event='waitlist_registered' AND o.state='waitlisted' THEN 'waitlist'
  WHEN p_event IN ('checkout_finalized','waitlist_offer_accepted') AND o.state IS DISTINCT FROM 'waitlisted' THEN
   CASE WHEN o.price=0 THEN 'free_registration'
        WHEN o.price>0 AND trim(o.currency_code) ~ '^[A-Z]{3}$' THEN 'purchase' END
 END;
 IF fact_kind IS NULL THEN RETURN NULL; END IF;

 SELECT c.event_id INTO published FROM analytics.conversion_facts c WHERE c."order"=p_order AND c.kind=fact_kind;
 IF FOUND THEN RETURN published; END IF;

 IF p_event='order_fully_paid' THEN
  -- Payment owners hold the order and payment locks. A write failure must
  -- abort settlement so its retry can publish in the same transaction.
  IF NOT public.form_paid_conversion_eligible_internal(p_order) THEN RETURN NULL; END IF;
 ELSE
  SELECT * INTO decision FROM public.form_measurement_decision_internal(o.form);
  IF decision.conversion_eligible IS NOT TRUE THEN RETURN NULL; END IF;
 END IF;

 IF p_event='order_fully_paid' THEN
  payload:=jsonb_build_object('value',o.price,'currency',trim(o.currency_code));
 ELSIF fact_kind IN ('waitlist','free_registration') THEN
  payload:=jsonb_build_object('event','generate_lead','event_id',identity,'currency',coalesce(nullif(trim(o.currency_code),''),'CZK'),
   'value',0,'lead_source',fact_kind);
 ELSE
  -- Freeze the checkout cohort even if there is no safe browser item projection.
  SELECT pi.payment_method INTO payment_method FROM eshop.payment_info pi WHERE pi.id=o.payment_info;
  payload:=jsonb_build_object('purchase_timing',CASE
   WHEN public.form_card_return_receiver_enabled_internal(o.id,payment_method) THEN 'card_paid'
   WHEN public.payment_method_is_online_internal(payment_method) THEN decision.purchase_timing
   ELSE 'order' END,
   'capi_required',p_event='checkout_finalized' AND decision.capi_unit IS NOT NULL);
  BEGIN
  SELECT title INTO brand FROM public.occasions WHERE id=o.occasion;
  -- Labels stay out of the grouping: they cannot split a line or change the total.
  SELECT jsonb_agg(jsonb_build_object('item_id','product_'||x.id,'item_name',x.title,'price',x.price,'quantity',x.quantity)||
    jsonb_strip_nulls(jsonb_build_object('item_category',nullif(left(btrim(x.category),100),''),'item_brand',nullif(left(btrim(brand),100),''))) ORDER BY x.id,x.price),
   sum(x.price*x.quantity) INTO items,total
  FROM (SELECT p->>'id' id,p->>'title' title,(p->>'price')::numeric price,count(*) quantity,min(p->>'type_title') category
   FROM jsonb_array_elements(o.data->'tickets') t CROSS JOIN LATERAL jsonb_array_elements(t->'products') p
   GROUP BY p->>'id',p->>'title',(p->>'price')::numeric) x;
  IF jsonb_array_length(items) BETWEEN 1 AND 200 AND total=o.price THEN
   payload:=payload||jsonb_build_object('event','purchase','event_id',identity,'ecommerce',jsonb_build_object('transaction_id',identity,
    'currency',trim(o.currency_code),'value',o.price,'items',items,'payment_type',
    CASE WHEN public.payment_method_is_online_internal(payment_method) THEN 'card' ELSE 'bank_transfer' END)
    ||CASE WHEN payment_method='cash' THEN '{"payment_method":"cash"}'::jsonb ELSE '{}'::jsonb END);
  END IF;
  EXCEPTION WHEN OTHERS THEN NULL; -- Preserve the cohort without exporting invalid browser lines.
  END;
 END IF;

 INSERT INTO analytics.conversion_facts("order",kind,event_id,payload)
 VALUES(p_order,fact_kind,identity,payload)
 ON CONFLICT("order",kind) DO NOTHING
 RETURNING event_id INTO published;
 IF NOT FOUND THEN
  SELECT c.event_id INTO published FROM analytics.conversion_facts c WHERE c."order"=p_order AND c.kind=fact_kind;
 END IF;
 RETURN published;
 EXCEPTION WHEN OTHERS THEN
  IF p_event='order_fully_paid' THEN RAISE; END IF;
  -- Optional measurement cannot stop checkout or waitlist registration.
  RETURN NULL;
 END;
END $$;
REVOKE ALL ON FUNCTION public.publish_form_measurement_event_internal(text,bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_forms/form_datalayer.sql
CREATE OR REPLACE FUNCTION public.form_purchase_datalayer_internal(p_order bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT CASE WHEN cohort.timing IN ('order','card_paid')
 THEN snapshot.payload||jsonb_build_object('event_id',snapshot.event_id)
 ELSE jsonb_set(snapshot.payload,'{ecommerce,transaction_id}',to_jsonb(paid.event_id::text))
   ||jsonb_build_object('event_id',paid.event_id)
 -- Paid means the eligible full-payment fact exists; a paid deposit stays pending.
 END ||jsonb_build_object('payment_status',CASE WHEN paid.event_id IS NOT NULL THEN 'paid' ELSE 'pending' END)
 ||jsonb_build_object('meta_purchase_allowed',NOT public.form_order_purchase_capi_required_internal(o.id)
   AND meta.expires_at>statement_timestamp(),
   'meta_purchase_expires_at',floor(extract(epoch FROM meta.expires_at)*1000)::bigint) FROM eshop.orders o
 JOIN analytics.conversion_facts snapshot ON snapshot."order"=o.id AND snapshot.kind=public.form_measurement_subscription_kind_internal('web_purchase_snapshot')
 LEFT JOIN analytics.conversion_facts paid ON paid."order"=o.id AND paid.kind=public.form_measurement_subscription_kind_internal('web_paid_purchase')
 CROSS JOIN LATERAL (SELECT coalesce(snapshot.payload->>'purchase_timing','order') AS timing) cohort
 CROSS JOIN LATERAL (SELECT CASE WHEN cohort.timing='order'
   THEN snapshot.created_at ELSE paid.created_at END + interval '47 hours' expires_at) meta
 WHERE o.id=p_order AND jsonb_typeof(snapshot.payload->'ecommerce')='object'
 AND EXISTS(SELECT FROM public.form_measurement_decision_internal(o.form) d WHERE d.conversion_eligible)
 -- Keep timing frozen at order creation. New hosted cards and legacy
 -- paid-mode orders both require a still-eligible full payment.
 AND (cohort.timing='order' OR
   (cohort.timing IN ('paid','card_paid') AND paid.event_id IS NOT NULL
    AND public.form_paid_conversion_eligible_internal(o.id)
    AND snapshot.payload#>'{ecommerce,value}'=paid.payload->'value'
    AND snapshot.payload#>'{ecommerce,currency}'=paid.payload->'currency'));
$$;

-- SOURCE: eshop_forms/meta_purchase_worker.sql
CREATE OR REPLACE FUNCTION public.claim_meta_purchase_deliveries(p_limit integer)
RETURNS TABLE(order_id bigint, lease uuid) LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN QUERY
 WITH due AS (
  SELECT d.order_id FROM analytics.meta_purchase_deliveries d
  JOIN analytics.meta_purchase_connectors c ON c.unit=d.unit
  JOIN analytics.conversion_facts f ON f."order"=d.order_id AND f.kind=public.form_measurement_subscription_kind_internal('meta_purchase')
  WHERE d.status='pending' AND c.enabled AND c.paused_at IS NULL
    AND public.form_order_purchase_capi_required_internal(d.order_id) IS TRUE
    AND d.next_attempt_at<=clock_timestamp() AND (d.lease_until IS NULL OR d.lease_until<=clock_timestamp())
  ORDER BY d.next_attempt_at,d.order_id LIMIT least(greatest(coalesce(p_limit,1),1),20)
  FOR UPDATE OF d SKIP LOCKED
 )
 UPDATE analytics.meta_purchase_deliveries d SET lease=gen_random_uuid(),lease_until=clock_timestamp()+interval '2 minutes',prepared=false,prepared_at=NULL
 FROM due WHERE d.order_id=due.order_id RETURNING d.order_id,d.lease;
END $$;
CREATE OR REPLACE FUNCTION public.prepare_meta_purchase_delivery(p_order_id bigint,p_lease uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 delivery analytics.meta_purchase_deliveries;
 connector analytics.meta_purchase_connectors;
 fact analytics.conversion_facts;
 o eshop.orders;
 token text; connector_unit bigint; invalid_reason text;
BEGIN
 PERFORM public.require_service_role();
 -- Follow the same connector -> delivery order as disconnect and finish.
 SELECT unit INTO connector_unit FROM analytics.meta_purchase_deliveries WHERE order_id=p_order_id;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO connector FROM analytics.meta_purchase_connectors WHERE unit=connector_unit FOR NO KEY UPDATE;
 -- Serialize short prepares before a possible credential pause; never upgrade
 -- two concurrent shared connector locks to an update lock.
 IF NOT FOUND OR connector.enabled IS DISTINCT FROM true OR connector.paused_at IS NOT NULL THEN RETURN NULL; END IF;
 SELECT * INTO delivery FROM analytics.meta_purchase_deliveries
 WHERE order_id=p_order_id AND status='pending' AND lease=p_lease AND lease_until>clock_timestamp() AND NOT prepared
 FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF delivery.unit IS DISTINCT FROM connector.unit THEN RETURN NULL; END IF;
 SELECT * INTO fact FROM analytics.conversion_facts WHERE "order"=p_order_id AND kind=public.form_measurement_subscription_kind_internal('meta_purchase');
 SELECT * INTO o FROM eshop.orders WHERE id=p_order_id;
 -- Closed reason vocabulary; the first matching guard owns the outcome.
 invalid_reason:=CASE
  WHEN delivery.connector_revision IS DISTINCT FROM connector.revision THEN 'connector_changed'
  WHEN public.form_order_purchase_capi_required_internal(p_order_id) IS DISTINCT FROM true
    OR (SELECT d.capi_unit FROM public.form_measurement_decision_internal(o.form) d) IS DISTINCT FROM connector.unit
    OR fact.payload IS DISTINCT FROM jsonb_build_object('value',o.price,'currency',trim(o.currency_code))
    OR NOT public.form_paid_conversion_eligible_internal(p_order_id) THEN 'order_ineligible'
  WHEN delivery.consent_revision IS DISTINCT FROM public.meta_purchase_consent_revision_internal(o.form)
    OR public.meta_purchase_snapshot_valid_internal(delivery.unit,delivery.consent_snapshot) IS DISTINCT FROM true
    OR delivery.consent_at>fact.created_at
    OR delivery.consent_at<clock_timestamp()-interval '30 days' THEN 'consent_invalid'
  WHEN fact.created_at<clock_timestamp()-interval '7 days' THEN 'payment_too_old'
  WHEN delivery.attempts>=6 THEN 'attempts_exhausted'
 END;
 IF invalid_reason IS NOT NULL THEN
  UPDATE analytics.meta_purchase_deliveries SET status='invalid',error_code=invalid_reason,done_at=clock_timestamp(),
   lease=NULL,lease_until=NULL,consent_snapshot=NULL,email_hash=NULL,phone_hash=NULL,fbp=NULL,fbc=NULL,client_ip=NULL,client_agent=NULL,source_url=NULL
  WHERE order_id=p_order_id;
  RETURN NULL;
 END IF;
 SELECT decrypted_secret INTO token FROM vault.decrypted_secrets WHERE id=connector.vault_secret;
 IF coalesce(length(token),0) NOT BETWEEN 16 AND 4096 THEN
  UPDATE analytics.meta_purchase_connectors SET paused_at=clock_timestamp()
  WHERE unit=connector.unit AND revision=connector.revision;
  RETURN NULL;
 END IF;
 -- Recheck retention even if claim used an older worker or cleanup was bounded.
 IF delivery.consent_at<=clock_timestamp()-interval '7 days' THEN delivery.client_ip:=NULL; END IF;
 UPDATE analytics.meta_purchase_deliveries SET client_ip=delivery.client_ip,attempts=attempts+1,prepared=true,prepared_at=clock_timestamp() WHERE order_id=p_order_id;
 RETURN jsonb_build_object('dataset',connector.dataset,'accessToken',token,'testEventCode',connector.test_event_code,
  -- Order-time browser purchases and CAPI share one identity, so Meta can
  -- deduplicate an organizer Pixel that still sends Purchase (48 h window).
  'eventId',CASE WHEN public.form_order_purchase_timing_internal(p_order_id) IN ('order','card_paid') THEN coalesce((SELECT c.event_id
   FROM analytics.conversion_facts c WHERE c."order"=p_order_id
    AND c.kind=public.form_measurement_subscription_kind_internal('web_purchase_snapshot')),fact.event_id) ELSE fact.event_id END,
  'eventTime',floor(extract(epoch FROM fact.created_at)),
  'value',fact.payload->'value','currency',fact.payload->>'currency',
  'phoneHash',CASE WHEN delivery.phone_hash ~ '^[0-9a-f]{64}$' THEN delivery.phone_hash END,'fbp',public.meta_purchase_browser_id_internal(delivery.fbp),
  'fbc',public.meta_purchase_browser_id_internal(delivery.fbc),'clientIp',host(delivery.client_ip),
  'emailHash',delivery.email_hash,'clientAgent',delivery.client_agent,'sourceUrl',delivery.source_url);
END $$;
CREATE OR REPLACE FUNCTION public.wake_meta_purchase_worker()
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE endpoint text;
BEGIN
 IF NOT EXISTS(
  SELECT FROM analytics.meta_purchase_deliveries d
  JOIN analytics.meta_purchase_connectors c ON c.unit=d.unit AND c.enabled AND c.paused_at IS NULL
  JOIN analytics.conversion_facts f ON f."order"=d.order_id AND f.kind=public.form_measurement_subscription_kind_internal('meta_purchase')
  WHERE d.status='pending' AND d.next_attempt_at<=clock_timestamp()
   AND (d.lease_until IS NULL OR d.lease_until<=clock_timestamp())
   -- Same cohort filter as claiming, so unclaimable rows do not wake the worker.
   AND public.form_order_purchase_capi_required_internal(d.order_id) IS TRUE
) THEN RETURN; END IF;
 SELECT regexp_replace(worker_url,'/process-email-queue$','/process-meta-purchases') INTO endpoint
 FROM public.email_capacity
 WHERE worker_url LIKE '%/process-email-queue';
 IF endpoint IS NULL THEN RETURN; END IF;
 PERFORM net.http_post(url:=endpoint,body:=jsonb_build_object('requestSecret',public.generate_request_secret(120)),
   timeout_milliseconds:=90000);
END $$;

-- SOURCE: eshop_waitlist/order_overview.sql
CREATE OR REPLACE FUNCTION public.get_customer_order_overview_internal(p_token text,p_order_id bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE root eshop.orders; cap eshop.waitlist_capabilities; occ public.occasions; f public.forms;
 ids bigint[]; result jsonb;
BEGIN
 PERFORM set_config('response.headers','[{"Cache-Control":"no-store"},{"Referrer-Policy":"no-referrer"}]',true);
 SELECT * INTO root FROM eshop.orders WHERE id=p_order_id AND source_waitlist_order_id IS NULL;
 SELECT * INTO occ FROM public.occasions WHERE id=root.occasion;
 SELECT * INTO f FROM public.forms WHERE id=root.form AND occasion=occ.id;
 SELECT * INTO cap FROM eshop.waitlist_capabilities WHERE token_hash=encode(extensions.digest(p_token,'sha256'),'hex')
 AND kind='order_view' AND order_id=root.id AND form_id=f.id AND organization_id=occ.organization
 AND revoked_at IS NULL AND expires_at>statement_timestamp();
 IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' OR cap.token_hash IS NULL THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
 SELECT array_agg(id) INTO ids FROM eshop.orders WHERE id=root.id OR (source_waitlist_order_id=root.id AND NOT (
  NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE "order"=eshop.orders.id)
  AND EXISTS(SELECT 1 FROM eshop.waitlist_acceptance_attempts WHERE target_order_id=eshop.orders.id AND source_order_id=root.id AND state='aborted')));
 -- Reject malformed provenance rather than expanding an apparently related scope.
 IF EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=ANY(ids) AND (o.form IS DISTINCT FROM f.id OR o.occasion IS DISTINCT FROM occ.id))
 OR EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.tickets t ON t.id=x.ticket WHERE x."order"=ANY(ids)
  AND (t.occasion<>occ.id OR EXISTS(SELECT 1 FROM eshop.order_product_ticket y WHERE y.ticket=t.id AND y."order" IS DISTINCT FROM x."order")))
 OR EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=ANY(ids) AND o.source_waitlist_order_id=root.id AND NOT EXISTS(
  SELECT 1 FROM eshop.waitlist_offer_slots s JOIN eshop.waitlist_offers w ON w.id=s.offer_id
  JOIN eshop.order_product_ticket x ON x.ticket=s.ticket_id AND x."order"=o.id
  WHERE w.order_id=root.id AND w.form_id=f.id AND s.form_id=f.id AND s.outcome='accepted' AND s.resulting_order_id=o.id))
 OR EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x."order"=ANY(ids) AND x."order"<>root.id AND NOT EXISTS(
  SELECT 1 FROM eshop.waitlist_offer_slots s JOIN eshop.waitlist_offers w ON w.id=s.offer_id
  WHERE s.ticket_id=x.ticket AND s.resulting_order_id=x."order" AND s.outcome='accepted' AND w.order_id=root.id AND w.form_id=f.id))
 THEN RAISE EXCEPTION 'INVALID_CAPABILITY'; END IF;
 SELECT jsonb_build_object('code',200,'root',jsonb_build_object('id',root.id,'symbol',root.order_symbol,'createdAt',root.created_at,'state',root.state,'title',occ.title,'formLink',f.link,'communicationTone',public.effective_form_metadata_internal(f.data,(SELECT data FROM public.units WHERE id=occ.unit))->>'communication_tone','hasTickets',public.uses_ticket_terminology_internal(occ.features)),
 'timeline',(SELECT coalesce(jsonb_agg(event ORDER BY happened,sort_key),'[]') FROM (
  SELECT root.created_at happened,'0' sort_key,jsonb_build_object('kind',CASE WHEN root.state='waitlisted' THEN 'waitlist_entered' ELSE 'order_ordered' END,'at',root.created_at,'symbol',root.order_symbol) event
  WHERE root.state='waitlisted' OR NOT EXISTS(SELECT 1 FROM eshop.orders_history WHERE "order"=root.id AND state='ordered')
  UNION ALL
  SELECT w.created_at,'1'||w.id::text,jsonb_build_object('kind','places_offered','at',w.created_at)
  FROM eshop.waitlist_offers w WHERE w.order_id=root.id AND w.form_id=f.id
  UNION ALL
  SELECT s.updated_at,'2'||s.id::text,jsonb_build_object('kind','offer_'||s.outcome,'at',s.updated_at)
  FROM eshop.waitlist_offer_slots s JOIN eshop.waitlist_offers w ON w.id=s.offer_id
  WHERE w.order_id=root.id AND w.form_id=f.id AND s.form_id=f.id AND s.outcome IN ('accepted','declined','cancelled','expired')
  UNION ALL
  SELECT t.created_at,'4'||t.id::text,jsonb_build_object('kind',CASE WHEN m.voided THEN 'payment_adjustment_voided' WHEN m.is_refund THEN 'refund' WHEN t.amount>0 THEN 'payment_received' ELSE 'payment_adjustment' END,
   'at',t.created_at,'timeKind','recorded','amount',t.amount,'currency',trim(t.currency),'symbol',o.order_symbol,
   'paymentMethod',CASE WHEN b.type='CASH' THEN 'cash' WHEN nullif(trim(b.account_number),'') IS NOT NULL THEN 'bank' END,
   'recipientAccount',CASE WHEN b.type<>'CASH' THEN coalesce(nullif(trim(b.account_number_human_readable),''),nullif(trim(b.account_number),'')) END)
  FROM eshop.orders o JOIN eshop.transactions t ON t.payment_info=o.payment_info JOIN LATERAL public.payment_transaction_movements_internal(o.payment_info) m ON m.transaction_id=t.id LEFT JOIN eshop.bank_accounts b ON b.id=t.bank_account_id WHERE o.id=ANY(ids) AND t.created_at IS NOT NULL
  UNION ALL
  SELECT h.created_at,'3'||h.id::text,jsonb_build_object(
   'kind',CASE WHEN h.state IS DISTINCT FROM h.previous_state THEN 'order_'||h.state ELSE 'order_changed' END,
   'at',h.created_at,'symbol',h.order_symbol,'previousState',h.previous_state,'state',h.state,
   'previousTotal',CASE WHEN h.price IS DISTINCT FROM h.previous_price AND h.previous_state IS NOT NULL THEN h.previous_price END,
   'total',h.price,'currency',h.currency_code,
   'itemsChanged',h.previous_state IS NOT NULL AND h.items IS DISTINCT FROM h.previous_items,
   'itemsBefore',CASE WHEN h.previous_state IS NOT NULL AND h.items IS DISTINCT FROM h.previous_items THEN h.previous_items END,
   'itemsAfter',CASE WHEN h.previous_state IS NOT NULL AND h.items IS DISTINCT FROM h.previous_items THEN h.items END,
   'detailsChanged',h.previous_state IS NOT NULL AND h.details IS DISTINCT FROM h.previous_details)
  FROM (SELECT snapshots.*,lag(state) OVER w previous_state,lag(price) OVER w previous_price,
   lag(items) OVER w previous_items,lag(details) OVER w previous_details FROM (
    SELECT h.id,h.created_at,h."order",h.state,h.price,coalesce(h.currency_code,o.currency_code) currency_code,o.order_symbol,
     (SELECT coalesce(jsonb_agg(jsonb_build_object('id',p->'id','ticketId',t->'id','ticketSymbol',t->>'ticket_symbol','title',p->>'title','price',p->'price') ORDER BY t->>'id',p->>'id'),'[]')
      FROM jsonb_array_elements(coalesce(h.data->'tickets','[]')) t
      CROSS JOIN LATERAL jsonb_array_elements(coalesce(t->'products','[]')) p) items,
     jsonb_build_object('fields',coalesce(h.data->'fields',h.data#>'{input_data,fields}'),'tickets',
      (SELECT jsonb_agg(jsonb_build_object('id',t->'id','fields',t->'fields') ORDER BY t->>'id') FROM jsonb_array_elements(coalesce(h.data->'tickets','[]')) t)) details
    FROM eshop.orders_history h JOIN eshop.orders o ON o.id=h."order" WHERE h."order"=ANY(ids)
      AND h.state IN ('ordered','paid','sent','storno') AND (h.price IS NOT NULL OR h.data ? 'tickets')
   ) snapshots WINDOW w AS (PARTITION BY "order" ORDER BY created_at,id)) h
  WHERE h.state IS DISTINCT FROM h.previous_state OR h.price IS DISTINCT FROM h.previous_price
   OR h.items IS DISTINCT FROM h.previous_items OR h.details IS DISTINCT FROM h.previous_details
 ) events),
 'organizationIdentity',CASE WHEN occ.organization=(SELECT organization FROM public.units WHERE id=occ.unit) THEN public.get_verified_unit_identity_internal(occ.unit) END,
 'allowedActions',public.customer_order_actions_internal(root.id),'changeRequests',public.customer_order_change_requests_internal(root.id),
 'serverTime',statement_timestamp(),'accessExpiresAt',cap.expires_at,'actions',jsonb_build_array('refresh'),
 'people',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'label',public.customer_ticket_label_internal(t.id,f.id),'symbol',t.ticket_symbol,
  'answers',public.customer_order_answers_internal(f.id,t.data,true),'effectiveLifecycle',CASE WHEN (SELECT state FROM eshop.orders WHERE id=x."order")='preparing_payment' THEN 'preparing' ELSE public.get_effective_waitlist_ticket_lifecycle_internal(t.id) END,'currentOrderId',x."order") ORDER BY t.id),'[]')
  FROM (SELECT DISTINCT "order",ticket FROM eshop.order_product_ticket WHERE "order"=ANY(ids)) x JOIN eshop.tickets t ON t.id=x.ticket),
 'offers',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',w.id,'expiresAt',w.expires_at,
  'pendingPlaces',(SELECT count(*) FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND outcome='pending' AND w.expires_at>statement_timestamp()),
  'effectiveStatus',CASE WHEN w.expires_at<=statement_timestamp() THEN 'expired'
   WHEN EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND outcome='pending') THEN 'pending'
   WHEN EXISTS(SELECT 1 FROM eshop.waitlist_offer_slots WHERE offer_id=w.id AND outcome IN ('declined','cancelled')) THEN 'cancelled' ELSE 'accepted' END)
  ORDER BY w.created_at,w.id),'[]') FROM eshop.waitlist_offers w WHERE w.order_id=root.id AND w.form_id=f.id),
 'orders',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',o.id,'symbol',o.order_symbol,'state',o.state,'total',o.price,'currency',o.currency_code,
  'discount',o.data->'discount',
  'metaAnalytics',public.form_meta_purchase_datalayer_internal(o.id),
  -- Paid cohorts and hosted card payments release purchase when the buyer returns.
  -- Card purchases stay replayable only shortly after payment, not on a ticket check weeks later.
  'analytics',CASE WHEN public.form_order_purchase_timing_internal(o.id)='paid' OR (public.form_order_purchase_timing_internal(o.id)='card_paid' AND EXISTS(SELECT FROM analytics.conversion_facts pf
   WHERE pf."order"=o.id AND pf.kind=public.form_measurement_subscription_kind_internal('web_paid_purchase')
    AND pf.created_at>statement_timestamp()-interval '47 hours')) THEN public.form_purchase_datalayer_internal(o.id) END,
  'payment',public.customer_order_payment_internal(o.id),
  'answers',public.customer_order_answers_internal(f.id,o.data,false),
  'ticketIds',(SELECT coalesce(jsonb_agg(t.id ORDER BY t.id),'[]') FROM public.get_order_tickets_internal(o.id) t),
  'items',CASE WHEN o.state='preparing_payment' THEN '[]'::jsonb ELSE (SELECT coalesce(jsonb_agg(jsonb_build_object(
   'ticketId',t->'id','id',p->'id','title',p->>'title','spotTitle',p->>'spot_title','spotGroupTitle',p->>'spot_group_title','spotGroupKind',p->>'spot_group_kind','placement',p->'placement','isStanding',coalesce((p->>'is_standing')::boolean,false),'standingAreaTitle',p->>'standing_area_title','price',p->'price','basePrice',p->'base_price','discountAmount',p->'discount_amount','currency',p->>'currency_code') ORDER BY (t->>'id')::bigint,
    (SELECT min(coalesce(ff."order",0)) FROM public.form_fields ff WHERE ff.form=f.id AND ff.product_type=product.product_type) NULLS LAST,
    coalesce(product."order",0),product.id),'[]')
   FROM jsonb_array_elements(public.order_tickets_with_seating_internal(o.id,o.data->'tickets')) t CROSS JOIN LATERAL jsonb_array_elements(coalesce(t->'products','[]')) p
   JOIN eshop.products product ON product.id=(p->>'id')::bigint
   WHERE EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x."order"=o.id AND x.ticket=(t->>'id')::bigint AND x.product=(p->>'id')::bigint)) END,
  'tickets',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'label',public.customer_ticket_label_internal(t.id,f.id),'rawState',t.state,
   'displayStatus',CASE t.state WHEN 'ordered' THEN 'awaiting_payment' WHEN 'paid' THEN 'unused' WHEN 'sent' THEN 'unused' WHEN 'used' THEN 'used' WHEN 'storno' THEN 'cancelled' ELSE 'unknown' END,
   'usageStatus',CASE t.state WHEN 'ordered' THEN 'unused' WHEN 'paid' THEN 'unused' WHEN 'sent' THEN 'unused' WHEN 'used' THEN 'used' WHEN 'storno' THEN 'cancelled' ELSE 'unknown' END) ORDER BY t.id),'[]')
   FROM public.get_order_tickets_internal(o.id) t)) ORDER BY o.id),'[]')
  FROM eshop.orders o WHERE o.id=ANY(ids) AND o.state IS DISTINCT FROM 'waitlisted')) INTO result;
 result:=result||jsonb_build_object('measurementFormLink',f.link);
 IF EXISTS(SELECT FROM analytics.meta_purchase_deliveries d
   WHERE d.order_id=ANY(ids) AND d.revoked_at IS NULL AND d.status IN ('pending','sent')) THEN
  result:=result||'{"metaPurchaseConsent":true}'::jsonb;
 END IF;
 RETURN result;
EXCEPTION WHEN OTHERS THEN RETURN jsonb_build_object('code',403,'errorCode','INVALID_CAPABILITY');
END $$;
