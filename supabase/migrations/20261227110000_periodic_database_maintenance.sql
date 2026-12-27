-- Rebase closed campaigns on their first remaining contact retention deadline.
WITH retention AS (
 SELECT campaign_id,min(closed_at)+interval '30 days 1 microsecond' AS due_at
 FROM public.sale_opening_subscriptions WHERE closed_at IS NOT NULL GROUP BY campaign_id
), deadlines AS (
 SELECT c.id,coalesce(r.due_at,'infinity') AS due_at FROM public.sale_opening_campaigns c
 LEFT JOIN retention r ON r.campaign_id=c.id WHERE c.closed_at IS NOT NULL
)
UPDATE public.sale_opening_campaigns c SET next_maintenance_at=d.due_at
FROM deadlines d WHERE d.id=c.id AND c.closed_at IS NOT NULL AND c.next_maintenance_at IS DISTINCT FROM d.due_at;

-- SOURCE: abuse/email.sql
CREATE OR REPLACE FUNCTION public.refresh_abuse_unit_evidence_v1() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE u record; previous public.abuse_unit_evidence; cap bigint; n integer;
 due_units bigint[]:='{}'; sample_units bigint[]:='{}'; capped_units bigint[]:='{}';
BEGIN
 PERFORM public.require_service_role();
 SELECT hard_cap/greatest(growth_increment,1)+1 INTO cap FROM public.abuse_policy_rules WHERE rule_key='email.ordinary.unit.day';
 IF cap IS NULL THEN RAISE configuration_limit_exceeded USING MESSAGE='abuse_policy_missing'; END IF;
 FOR u IN
  SELECT candidate.id FROM (
   (SELECT units.id,NULL::timestamptz AS measured_at FROM public.units
    WHERE NOT EXISTS(SELECT 1 FROM public.abuse_unit_evidence e WHERE e.unit=units.id)
    ORDER BY units.id LIMIT 20)
   UNION ALL
   (SELECT e.unit,e.measured_at FROM public.abuse_unit_evidence e
    WHERE e.measured_at<statement_timestamp()-interval '5 minutes'
    ORDER BY e.measured_at,e.unit LIMIT 20)
  ) candidate
  ORDER BY candidate.measured_at NULLS FIRST,candidate.id LIMIT 20
 LOOP
  IF NOT pg_try_advisory_xact_lock(hashtextextended('abuse-growth:'||u.id,0)) THEN CONTINUE; END IF;
  SELECT * INTO previous FROM public.abuse_unit_evidence WHERE unit=u.id;
  IF previous.measured_at>=statement_timestamp()-interval '5 minutes' THEN CONTINUE; END IF;
  due_units:=array_append(due_units,u.id);
  IF previous.verified_orders>=cap THEN
   capped_units:=array_append(capped_units,u.id);
  ELSE
   sample_units:=array_append(sample_units,u.id);
  END IF;
 END LOOP;
 IF cardinality(due_units)=0 THEN RETURN 0; END IF;
 -- Reuse the bounded candidate scan for smaller units. For units at the cap
 -- (including previously capped units), stream proof per order and stop at
 -- the cap. A previous count only chooses a plan, never the refreshed value.
 WITH paid AS MATERIALIZED (
  SELECT b.unit,o.* FROM unnest(sample_units) AS b(unit)
  CROSS JOIN LATERAL (
   SELECT ord.id,ord.payment_info,ord.currency_code,ord.price
   FROM public.occasions occ JOIN eshop.orders ord ON ord.occasion=occ.id
   WHERE occ.unit=b.unit AND ord.state IN ('paid','sent') AND ord.price>0 LIMIT cap
  ) o
 ), large AS MATERIALIZED (
  SELECT unit FROM unnest(capped_units) AS b(unit)
  UNION ALL
  SELECT unit FROM paid GROUP BY unit HAVING count(*)=cap
 ), verified_orders AS (
  SELECT o.unit,o.id FROM paid o
  JOIN eshop.transactions t ON t.payment_info=o.payment_info AND t.currency=o.currency_code
  WHERE NOT EXISTS(SELECT 1 FROM large l WHERE l.unit=o.unit)
    AND EXISTS(SELECT 1 FROM eshop.bank_transaction_identities i WHERE i.transaction_id=t.id)
  GROUP BY o.unit,o.id,o.price HAVING sum(t.amount)>=o.price
 ), totals AS (
  SELECT unit,count(*) AS verified FROM verified_orders GROUP BY unit
  UNION ALL
  SELECT l.unit,(SELECT count(*) FROM (
   SELECT ord.id FROM eshop.orders ord JOIN public.occasions occ ON occ.id=ord.occasion
   WHERE occ.unit=l.unit AND ord.state IN ('paid','sent') AND ord.price>0
    AND (SELECT coalesce(sum(t.amount),0) FROM eshop.transactions t
     WHERE t.payment_info=ord.payment_info AND t.currency=ord.currency_code
      AND EXISTS(SELECT 1 FROM eshop.bank_transaction_identities i WHERE i.transaction_id=t.id))>=ord.price
   LIMIT cap
  ) proof) FROM large l
 )
 INSERT INTO public.abuse_unit_evidence(unit,verified_orders,measured_at)
 SELECT unit,coalesce(verified,0),statement_timestamp()
 FROM unnest(due_units) AS batch(unit) LEFT JOIN totals USING(unit)
 ON CONFLICT(unit) DO UPDATE SET verified_orders=excluded.verified_orders,measured_at=excluded.measured_at;
 GET DIAGNOSTICS n=ROW_COUNT;
 RETURN n;
END $$;

-- SOURCE: sale_opening_notifications/maintenance.sql
CREATE INDEX IF NOT EXISTS sale_opening_maintenance_due_idx
 ON public.sale_opening_campaigns(next_maintenance_at,id) WHERE next_maintenance_at<'infinity';
CREATE INDEX IF NOT EXISTS sale_opening_retention_idx
 ON public.sale_opening_subscriptions(campaign_id,closed_at,id) WHERE closed_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS sale_opening_intent_retry_idx
 ON public.email_messages((data->>'campaign_id'))
 WHERE message_kind='sale_opening_opened' AND workflow_state='cancelled' AND last_error='intent_invalid';

CREATE OR REPLACE FUNCTION public.maintain_sale_opening_notifications(p_limit integer DEFAULT 100)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE f record; c public.sale_opening_campaigns; s record; n integer:=0; a jsonb; counts jsonb; expired_ids uuid[];
 tick timestamptz:=clock_timestamp(); due_at timestamptz; end_at timestamptz; can_dispatch boolean; quota_hit boolean:=false;
BEGIN
 PERFORM public.require_service_role();
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE invalid_parameter_value USING MESSAGE='sale opening batch limit'; END IF;
 FOR f IN SELECT forms.id,forms.occasion FROM public.forms forms JOIN public.sale_opening_campaigns x ON x.form_id=forms.id
  WHERE x.next_maintenance_at<'infinity' AND x.next_maintenance_at<=tick
  ORDER BY x.next_maintenance_at,x.id LIMIT p_limit
 LOOP
  -- Scope lock precedes the form lock, matching save and public commands.
  IF NOT pg_try_advisory_xact_lock(hashtextextended('sale-opening-maintenance:'||f.id,0)) THEN CONTINUE; END IF;
  PERFORM public.lock_blueprint_scope_internal(ARRAY[f.occasion]);
  PERFORM 1 FROM public.forms WHERE id=f.id FOR UPDATE SKIP LOCKED;
  IF NOT FOUND THEN CONTINUE; END IF;
  SELECT * INTO c FROM public.sale_opening_campaigns WHERE form_id=f.id FOR UPDATE;
  IF NOT FOUND OR c.next_maintenance_at>tick THEN CONTINUE; END IF;
  due_at:='infinity';
  end_at:=NULL;
  can_dispatch:=false;
  IF c.closed_at IS NULL THEN
   IF c.phase<>'cancelled' THEN
    a:=public.get_form_availability_snapshot_internal(f.id,tick);
    end_at:=(a->>'endAt')::timestamptz;
    IF a->>'gate'='open' AND (c.phase IN ('armed','dispatching') OR EXISTS(
     SELECT 1 FROM public.email_messages m WHERE m.message_kind='sale_opening_opened'
      AND m.data->>'campaign_id'=c.id::text AND m.workflow_state='cancelled' AND m.last_error='intent_invalid'
    )) THEN
     can_dispatch:=public.get_form_registration_mode_internal(f.id,tick) IN ('regular','blueprint');
    END IF;
   END IF;

   IF c.phase='armed' AND can_dispatch THEN
    UPDATE public.sale_opening_campaigns SET phase='dispatching',opened_at=clock_timestamp(),revision=revision+1
     WHERE id=c.id RETURNING * INTO c;
   END IF;
   IF c.phase='dispatching' AND can_dispatch AND c.opened_at+interval '24 hours'>clock_timestamp() THEN
    FOR s IN SELECT sub.id FROM public.sale_opening_subscriptions sub WHERE sub.campaign_id=c.id AND sub.state='active'
     AND NOT EXISTS(SELECT 1 FROM public.email_messages m WHERE m.message_kind='sale_opening_opened'
      AND m.dedupe_key=c.id||':'||sub.id||':opened') ORDER BY sub.created_at,sub.id LIMIT p_limit-n
    LOOP
     BEGIN
      PERFORM public.enqueue_sale_opening_internal(s.id,'sale_opening_opened'); n:=n+1;
     EXCEPTION WHEN SQLSTATE 'PT429' THEN quota_hit:=true; END;
     EXIT WHEN quota_hit;
    END LOOP;
    IF NOT quota_hit AND NOT EXISTS(SELECT 1 FROM public.sale_opening_subscriptions sub WHERE sub.campaign_id=c.id AND sub.state='active'
     AND NOT EXISTS(SELECT 1 FROM public.email_messages m WHERE m.message_kind='sale_opening_opened' AND m.dedupe_key=c.id||':'||sub.id||':opened')) THEN
     UPDATE public.sale_opening_campaigns SET phase='completed' WHERE id=c.id RETURNING * INTO c;
    END IF;
   END IF;
   -- Temporary closures preserve the original intent. The live gate and
   -- attempt fence still own the decision to retry.
   IF NOT quota_hit AND can_dispatch AND c.opened_at+interval '24 hours'>clock_timestamp() THEN
    UPDATE public.email_messages m SET workflow_state='pending',target_time=clock_timestamp(),prepared=NULL,prepared_hash=NULL,prepared_at=NULL,
     lease_token=NULL,lease_until=NULL,last_error=NULL
    WHERE m.message_kind='sale_opening_opened' AND m.data->>'campaign_id'=c.id::text
     AND m.workflow_state='cancelled' AND m.last_error='intent_invalid' AND public.sale_opening_intent_valid_internal(m)
     AND NOT EXISTS(SELECT 1 FROM public.email_attempts at WHERE at.message_id=m.message_id AND at.state IN ('sending','accepted','unknown'));
   END IF;
   IF c.phase='cancelled' OR c.opened_at+interval '24 hours'<=clock_timestamp() OR end_at<clock_timestamp() THEN
    UPDATE public.sale_opening_campaigns SET phase=CASE WHEN phase='cancelled' THEN phase ELSE 'completed' END,
     closed_at=coalesce(closed_at,clock_timestamp()) WHERE id=c.id AND closed_at IS NULL;
    UPDATE public.sale_opening_subscriptions SET state='closed',closed_at=clock_timestamp()
     WHERE campaign_id=c.id AND state='active';
   ELSIF c.phase='armed' AND a->>'gate'='before_start' THEN
    due_at:=least((a->>'startAt')::timestamptz,end_at+interval '1 microsecond');
   ELSIF c.phase='dispatching' AND can_dispatch AND NOT quota_hit THEN
    -- Rotate a campaign with more work behind older due campaigns.
    due_at:=clock_timestamp();
   ELSE
    -- Orders and holds can change capacity. Align retries with the minute
    -- scheduler so small variations in cron start time do not skip a tick.
    due_at:=least(date_trunc('minute',clock_timestamp())+interval '1 minute',
     c.opened_at+interval '24 hours',end_at+interval '1 microsecond');
   END IF;
  END IF;
  -- Retain anonymous totals before deleting contacts and encrypted token sources.
  SELECT array_agg(id) INTO expired_ids FROM (SELECT id FROM public.sale_opening_subscriptions WHERE campaign_id=c.id
   AND closed_at<tick-interval '30 days' ORDER BY closed_at,id LIMIT 100) expired;
  IF expired_ids IS NOT NULL THEN
   SELECT jsonb_object_agg(state,total) INTO counts FROM (
    SELECT state,count(*) total FROM public.sale_opening_subscriptions WHERE id=ANY(expired_ids) GROUP BY state) totals;
   UPDATE public.sale_opening_campaigns SET retained_counts=(SELECT jsonb_object_agg(key,total) FROM (
    SELECT key,sum(value::bigint) total FROM (SELECT * FROM jsonb_each_text(retained_counts) UNION ALL SELECT * FROM jsonb_each_text(counts)) x GROUP BY key) y) WHERE id=c.id;
   DELETE FROM public.sale_opening_subscriptions WHERE id=ANY(expired_ids);
  END IF;
  UPDATE public.sale_opening_campaigns SET next_maintenance_at=least(due_at,(
   SELECT closed_at+interval '30 days 1 microsecond' FROM public.sale_opening_subscriptions
   WHERE campaign_id=c.id AND closed_at IS NOT NULL ORDER BY closed_at,id LIMIT 1))
   WHERE id=c.id;
  EXIT WHEN n>=p_limit OR quota_hit;
 END LOOP;
 RETURN n;
END $$;
REVOKE ALL ON FUNCTION public.maintain_sale_opening_notifications(integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.maintain_sale_opening_notifications(integer) TO service_role;

-- SOURCE: sale_opening_notifications/settings.sql
CREATE OR REPLACE FUNCTION public.sync_sale_opening_settings_internal(p_form bigint,p_previous jsonb)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE f public.forms; d jsonb; c public.sale_opening_campaigns; a jsonb; enabled boolean;
BEGIN
 SELECT * INTO STRICT f FROM public.forms WHERE id=p_form;
 d:=public.normalize_form_metadata_internal(f.data);
 IF coalesce(public.normalize_form_metadata_internal(p_previous)#>>'{schedule,countdown_title}','') LIKE '%form-sale-opening-notification%'
  AND coalesce(d#>>'{schedule,countdown_title}','') NOT LIKE '%form-sale-opening-notification%'
  AND coalesce((d#>>'{sale_opening_notifications,enabled}')::boolean,false) THEN
  d:=jsonb_set(d,'{sale_opening_notifications,collection_paused}','true');
  UPDATE public.forms SET data=d WHERE id=p_form;
 END IF;
 enabled:=coalesce((d#>>'{sale_opening_notifications,enabled}')::boolean,false);
 SELECT * INTO c FROM public.sale_opening_campaigns WHERE form_id=p_form FOR UPDATE;
 a:=public.get_form_availability_snapshot_internal(p_form);
 IF enabled AND c.id IS NULL THEN
  IF NOT f.is_open OR (a->>'startAt')::timestamptz IS NULL OR (a->>'startAt')::timestamptz<=clock_timestamp()
   OR public.is_demo_occasion(f.occasion) THEN RAISE invalid_parameter_value USING MESSAGE='sale_opening_requires_future_public_form'; END IF;
  INSERT INTO public.sale_opening_campaigns(form_id,next_maintenance_at)
   VALUES(p_form,least((a->>'startAt')::timestamptz,(a->>'endAt')::timestamptz+interval '1 microsecond'));
 ELSIF c.id IS NOT NULL AND c.phase<>'cancelled' THEN
  IF NOT enabled THEN
   UPDATE public.sale_opening_campaigns SET phase='cancelled',revision=revision+1,closed_at=clock_timestamp(),
    next_maintenance_at=clock_timestamp() WHERE id=c.id;
   UPDATE public.sale_opening_subscriptions SET state='closed',closed_at=clock_timestamp(),version=version+1
    WHERE campaign_id=c.id AND state='active';
   UPDATE public.sale_opening_capabilities SET revoked_at=clock_timestamp() WHERE subscription_id IN
    (SELECT id FROM public.sale_opening_subscriptions WHERE campaign_id=c.id) AND revoked_at IS NULL;
  ELSIF (a->>'startAt')::timestamptz IS NULL THEN
   RAISE invalid_parameter_value USING MESSAGE='explicitly_end_sale_opening_notifications_before_removing_date';
  ELSIF c.closed_at IS NULL THEN
   -- Settings are saved under the form lock. Wake a possible reopening, or
   -- move an armed campaign to the new start boundary.
   UPDATE public.sale_opening_campaigns SET next_maintenance_at=least(next_maintenance_at,
    CASE WHEN c.phase='armed' AND a->>'gate'='before_start' THEN
     least((a->>'startAt')::timestamptz,(a->>'endAt')::timestamptz+interval '1 microsecond')
    ELSE clock_timestamp() END)
   WHERE id=c.id AND next_maintenance_at>clock_timestamp();
  END IF;
 ELSIF enabled AND c.phase='cancelled' THEN
  RAISE invalid_parameter_value USING MESSAGE='sale_opening_campaign_already_ended';
 END IF;
END $$;

-- SOURCE: sale_opening_notifications/commands.sql
-- The button records a direct request for one opening notification. Only the
-- unsubscribe capability is generated/encrypted at the trusted Edge boundary.
CREATE OR REPLACE FUNCTION public.sale_opening_notification_command(p_operation text,p_payload jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE fid bigint; c public.sale_opening_campaigns; s public.sale_opening_subscriptions; cap public.sale_opening_capabilities;
 email text; language text; projection jsonb; h text; o public.occasions;
BEGIN
 PERFORM public.require_service_role();
 IF p_payload IS NULL OR jsonb_typeof(p_payload)<>'object' OR octet_length(p_payload::text)>16384 THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid sale opening request'; END IF;
 IF p_operation='subscribe' THEN fid:=public.resolve_form_link_internal(p_payload->>'formLink');
 ELSIF p_operation='unsubscribe' AND coalesce(p_payload->>'tokenHash','') ~ '^[0-9a-f]{64}$' THEN
  SELECT x.form_id INTO fid FROM public.sale_opening_capabilities a
   JOIN public.sale_opening_subscriptions b ON b.id=a.subscription_id
   JOIN public.sale_opening_campaigns x ON x.id=b.campaign_id WHERE a.token_hash=p_payload->>'tokenHash';
 ELSE RAISE invalid_parameter_value USING MESSAGE='invalid sale opening action'; END IF;
 PERFORM public.lock_blueprint_scope_internal(ARRAY[(SELECT occasion FROM public.forms WHERE id=fid)]);
 PERFORM 1 FROM public.forms WHERE id=fid FOR UPDATE;
 IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='sale_opening_link_invalid'; END IF;
 SELECT * INTO c FROM public.sale_opening_campaigns WHERE form_id=fid FOR UPDATE;
 IF p_operation='subscribe' THEN
  projection:=public.get_sale_opening_projection_internal(fid);
  IF NOT coalesce((projection->>'canSubscribe')::boolean,false) THEN RAISE invalid_parameter_value USING MESSAGE='sale_opening_collection_unavailable'; END IF;
  email:=lower(btrim(p_payload->>'email')); language:=p_payload->>'lang';
  IF email IS NULL OR length(email)>320 OR email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'
   OR language IS NULL OR language NOT IN ('cs','en','sk','de','pl','uk') THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid sale opening contact'; END IF;
  IF EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=email) THEN RETURN '{"ok":true}'::jsonb; END IF;
  SELECT * INTO s FROM public.sale_opening_subscriptions WHERE campaign_id=c.id AND email_normalized=email;
  IF s.state='active' THEN RETURN '{"ok":true}'::jsonb; END IF;
  SELECT occ.* INTO STRICT o FROM public.occasions occ JOIN public.forms f ON f.occasion=occ.id WHERE f.id=fid;
  -- Collection creates no email, but still consumes the existing bounded
  -- ordinary recipient/tenant admission before inserting/locking a contact.
  PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.ordinary',o.unit,o.organization),
   jsonb_build_object('unit',o.unit,'organization',o.organization,'recipient',public.abuse_recipient_key_v1(email)),jsonb_build_object('growth',0));
  h:=p_payload#>>'{unsubscribe,hash}';
  IF coalesce(h,'') !~ '^[0-9a-f]{64}$' OR jsonb_typeof(p_payload#>'{unsubscribe,envelope}') IS DISTINCT FROM 'object'
   OR p_payload#>>'{unsubscribe,envelope,v}' IS DISTINCT FROM '1'
   OR length(coalesce(p_payload#>>'{unsubscribe,envelope,ciphertext}',''))<32 THEN
   RAISE invalid_parameter_value USING MESSAGE='sale_opening_encrypted_source_required'; END IF;
  IF s.id IS NULL THEN
   INSERT INTO public.sale_opening_subscriptions(campaign_id,email_normalized,lang,state) VALUES(c.id,email,language,'active') RETURNING * INTO s;
  ELSE
   UPDATE public.sale_opening_capabilities SET revoked_at=clock_timestamp() WHERE subscription_id=s.id AND revoked_at IS NULL;
   UPDATE public.sale_opening_subscriptions SET state='active',version=s.version+1,lang=language,closed_at=NULL,
    created_at=clock_timestamp() WHERE id=s.id RETURNING * INTO s;
  END IF;
  INSERT INTO public.sale_opening_capabilities(token_hash,subscription_id,purpose,source_version,envelope,expires_at)
   VALUES(h,s.id,'unsubscribe',s.version,p_payload#>'{unsubscribe,envelope}','infinity');
 ELSE
  SELECT * INTO cap FROM public.sale_opening_capabilities WHERE token_hash=p_payload->>'tokenHash' AND purpose='unsubscribe' FOR UPDATE;
  IF cap.token_hash IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='sale_opening_link_invalid'; END IF;
  SELECT * INTO s FROM public.sale_opening_subscriptions WHERE id=cap.subscription_id FOR UPDATE;
  IF cap.expires_at<=clock_timestamp() OR cap.source_version<>s.version THEN RAISE invalid_parameter_value USING MESSAGE='sale_opening_link_expired'; END IF;
  IF s.state='unsubscribed' THEN RETURN '{"ok":true}'::jsonb; END IF;
  IF cap.revoked_at IS NOT NULL OR c.phase='cancelled' OR s.state='closed' THEN RAISE invalid_parameter_value USING MESSAGE='sale_opening_link_invalid'; END IF;
  UPDATE public.sale_opening_subscriptions SET state='unsubscribed',closed_at=clock_timestamp()
   WHERE id=s.id RETURNING * INTO s;
  UPDATE public.sale_opening_campaigns SET next_maintenance_at=s.closed_at+interval '30 days 1 microsecond'
   WHERE id=c.id AND next_maintenance_at>s.closed_at+interval '30 days 1 microsecond';
  UPDATE public.email_messages SET workflow_state='cancelled',lease_token=NULL,lease_until=NULL
   WHERE data->>'subscription_id'=s.id::text AND message_kind='sale_opening_opened'
   AND workflow_state IN ('pending','blocked','retry_wait','preparing');
 END IF;
 RETURN jsonb_build_object('ok',true);
END $$;
REVOKE ALL ON FUNCTION public.sale_opening_notification_command(text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.sale_opening_notification_command(text,jsonb) TO service_role;

-- SOURCE: cron/apply_planned_changes.sql
CREATE OR REPLACE FUNCTION public.apply_planned_changes_client_sync_v1()
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_candidate record; v_change eshop.planned_changes%ROWTYPE;
  v_product eshop.products%ROWTYPE; v_occasion bigint; v_impacts jsonb; v_changed integer;
  v_failure text;
BEGIN
  PERFORM public.require_client_sync_service_role_v1();
  -- Serializes workers, including backlog across multiple instants of one product.
  IF NOT pg_try_advisory_xact_lock(7310420261004::bigint) THEN RETURN; END IF;
  -- Hold all due products in ID order for the transaction. The former time/ID
  -- loop could lock product B then A while a wave move locked A then B.
  PERFORM 1 FROM eshop.products p WHERE EXISTS(SELECT 1 FROM eshop.planned_changes pc
    WHERE pc.subject_id=p.id AND pc.change_type IN ('products.price','products.is_hidden')
     AND NOT public.is_demo_occasion(pc.occasion) AND pc.change_time<=now() AND NOT pc.applied AND pc.failed_at IS NULL)
    ORDER BY p.id FOR UPDATE;
  FOR v_candidate IN SELECT id,subject_id,change_type FROM eshop.planned_changes
    WHERE NOT public.is_demo_occasion(occasion) AND change_time<=now() AND NOT applied AND failed_at IS NULL ORDER BY change_time,id
  LOOP
    -- Same lock order as editor commands: subject, then plan. Recheck after lock.
    IF v_candidate.change_type IN ('products.price','products.is_hidden') THEN
      PERFORM 1 FROM eshop.products WHERE id=v_candidate.subject_id FOR UPDATE;
    ELSIF v_candidate.change_type='forms.is_open' THEN
      PERFORM 1 FROM public.forms WHERE id=v_candidate.subject_id FOR UPDATE;
    END IF;
    SELECT * INTO v_change FROM eshop.planned_changes WHERE id=v_candidate.id FOR UPDATE;
    IF NOT FOUND OR v_change.applied OR v_change.failed_at IS NOT NULL OR v_change.change_time>now() THEN CONTINUE; END IF;
    BEGIN
      v_changed:=0; v_occasion:=NULL; v_impacts:='[]'::jsonb;
      IF v_change.change_type IN ('products.price','products.is_hidden') THEN
        SELECT * INTO v_product FROM eshop.products WHERE id=v_change.subject_id;
        IF NOT FOUND THEN RAISE EXCEPTION 'INVALID_SUBJECT'; END IF;
        SELECT occasion INTO v_occasion FROM eshop.product_types WHERE id=v_product.product_type;
        IF v_occasion IS NULL OR v_change.occasion IS DISTINCT FROM v_occasion
          OR v_product.occasion IS DISTINCT FROM v_occasion THEN RAISE EXCEPTION 'INVALID_OCCASION'; END IF;
        IF v_change.change_type='products.price' THEN
          PERFORM public.validate_product_price(v_change.new_value::numeric,v_product.data,v_product.currency_code);
          UPDATE eshop.products SET price=v_change.new_value::numeric,updated_at=now()
          WHERE id=v_change.subject_id AND price IS DISTINCT FROM v_change.new_value::numeric;
        ELSE
          UPDATE eshop.products SET is_hidden=v_change.new_value::boolean,updated_at=now()
          WHERE id=v_change.subject_id AND is_hidden IS DISTINCT FROM v_change.new_value::boolean;
        END IF;
        GET DIAGNOSTICS v_changed=ROW_COUNT;
      ELSIF v_change.change_type='forms.is_open' THEN
        SELECT occasion INTO v_occasion FROM public.forms WHERE id=v_change.subject_id;
        IF NOT FOUND THEN RAISE EXCEPTION 'INVALID_SUBJECT'; END IF;
        IF v_occasion IS NULL OR v_change.occasion IS DISTINCT FROM v_occasion THEN RAISE EXCEPTION 'INVALID_OCCASION'; END IF;
        UPDATE public.forms SET is_open=v_change.new_value::boolean,
          data=CASE WHEN v_change.new_value::boolean THEN jsonb_set(coalesce(data,'{}'::jsonb),'{schedule}',
            coalesce(data->'schedule','{}'::jsonb)||'{"sale_preparation":false}'::jsonb) ELSE data END
          WHERE id=v_change.subject_id AND is_open IS DISTINCT FROM v_change.new_value::boolean;
        GET DIAGNOSTICS v_changed=ROW_COUNT;
      ELSE RAISE EXCEPTION 'UNKNOWN_CHANGE_TYPE'; END IF;
      IF v_changed>0 THEN
        IF v_change.change_type='forms.is_open' THEN
          UPDATE public.sale_opening_campaigns SET next_maintenance_at=clock_timestamp()
          WHERE form_id=v_change.subject_id AND phase<>'cancelled' AND closed_at IS NULL
            AND next_maintenance_at>clock_timestamp();
          INSERT INTO public.client_aggregate_versions(aggregate_type,scope_type,scope_id,aggregate_id,version)
          VALUES('form','occasion',v_occasion,v_change.subject_id::text,1)
          ON CONFLICT(aggregate_type,scope_type,scope_id,aggregate_id) DO UPDATE
          SET version=public.client_aggregate_versions.version+1,updated_at=clock_timestamp();
          PERFORM public.record_client_sync_commit_v1(v_occasion,'inventory.form.planned','inventory',
            jsonb_build_array(jsonb_build_object('entityType','form','entityId',v_change.subject_id,
              'operation','update','safeLabel','Scheduled form change','changedFields',jsonb_build_array('is_open'))),
            '{}','[]','[]','service','planned_change:'||v_change.id::text);
        ELSE
        PERFORM public.advance_ticketing_authoring_version_internal_v1('product',v_occasion,v_change.subject_id);
        SELECT COALESCE(jsonb_agg(jsonb_build_object('component','private_inventory','userId',ou."user")),'[]'::jsonb)
          INTO v_impacts FROM eshop.order_product_ticket opt JOIN public.occasion_users ou
          ON ou.ticket=opt.ticket AND ou.occasion=v_occasion WHERE opt.product=v_change.subject_id;
        PERFORM public.record_client_sync_commit_v1(v_occasion,
          'inventory.product.planned','inventory',jsonb_build_array(jsonb_build_object(
          'entityType','product','entityId',v_change.subject_id,'operation','update',
          'safeLabel','Scheduled product change','changedFields',jsonb_build_array(split_part(v_change.change_type,'.',2)))),
          '{}',v_impacts,'[]','service','planned_change:'||v_change.id::text);
        END IF;
      END IF;
      UPDATE eshop.planned_changes SET applied=true,revision=revision+1 WHERE id=v_change.id;
    EXCEPTION WHEN OTHERS THEN
      -- This subtransaction rolls back price AND sync on any failure.
      v_failure := CASE WHEN SQLERRM IN ('INVALID_SUBJECT','INVALID_OCCASION','UNKNOWN_CHANGE_TYPE',
        'INVALID_PRODUCT_PRICE','DEPOSIT_AMOUNT_TOO_HIGH') THEN SQLERRM
        WHEN SQLSTATE IN ('22P02','22003') THEN 'INVALID_VALUE' ELSE 'APPLICATION_FAILED' END;
      UPDATE eshop.planned_changes SET failed_at=clock_timestamp(),failure_code=v_failure,revision=revision+1 WHERE id=v_change.id;
    END;
  END LOOP;
END; $$;

-- SOURCE: others/update_occasion.sql
CREATE OR REPLACE FUNCTION public.update_occasion_internal_v1(input_data JSONB)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
SET search_path = public, extensions
 AS $$
 DECLARE
     updated_occ public.occasions;
     occ_id BIGINT;
     now TIMESTAMPTZ := NOW();
     final_unit BIGINT;

     -- Variable for the determined support flag
     is_app_supported BOOLEAN;

     -- Variable to help find the organization to check settings
     v_org_id BIGINT;

     -- Variables for feature handling
     new_blueprint_id BIGINT;
     v_form_id BIGINT;
     v_form_blueprint BIGINT;
     v_form_link TEXT;
     v_email_order record;

     input_features JSONB;
     old_features JSONB;
     old_unit bigint;
     old_start_time timestamptz;
     old_end_time timestamptz;
     old_sync_enabled boolean := false;
     processed_features JSONB;
     feature JSONB;
     form_feature_found BOOLEAN;
 BEGIN
     -- Validate input data. Raise an exception if it's missing or empty.
     IF input_data IS NULL OR input_data = '{}'::jsonb THEN
         RAISE EXCEPTION 'Input data is missing or empty';
     END IF;

     -- 1. Identify the Organization ID
     IF (input_data->>'id') IS NOT NULL THEN
         -- Case A: UPDATE - Get organization from the existing occasion
         SELECT organization INTO v_org_id
         FROM public.occasions
         WHERE id = (input_data->>'id')::BIGINT;
     ELSE
         -- Case B: INSERT - Try to get organization from input
         v_org_id := (input_data->>'organization')::BIGINT;

         -- Case C: INSERT fallback - If org is missing, try to get it via the Unit
         IF v_org_id IS NULL AND (input_data->>'unit') IS NOT NULL THEN
            SELECT organization INTO v_org_id
            FROM public.units
            WHERE id = (input_data->>'unit')::BIGINT;
         END IF;
     END IF;

     -- 2. Fetch the setting from public.organizations.data
     -- Defaults to TRUE if the organization or the key is not found to ensure backward compatibility
     IF v_org_id IS NOT NULL THEN
         SELECT COALESCE((data->>'IS_APP_SUPPORTED')::BOOLEAN, false)
         INTO is_app_supported
         FROM public.organizations
         WHERE id = v_org_id;
     ELSE
         is_app_supported := false;
     END IF;

     -- Ensure is_app_supported is not null (redundant safety check)
     is_app_supported := COALESCE(is_app_supported, false);

     --
     -- Prepare features based on is_app_supported flag
     --
     input_features := COALESCE(input_data->'features', '[]'::jsonb);
     processed_features := '[]'::jsonb;

     IF NOT is_app_supported THEN
         -- If the app is not supported, we must enable the 'form' feature.
         form_feature_found := false;
         -- Loop through existing features to find and enable the form feature
         FOR feature IN SELECT * FROM jsonb_array_elements(input_features)
         LOOP
             IF feature->>'code' = 'form' THEN
                 -- If form feature exists, ensure it is enabled
                 feature := feature || '{"is_enabled": true}';
                 form_feature_found := true;
             END IF;
             processed_features := processed_features || feature;
         END LOOP;

         -- If the form feature was not found in the original array, add it.
         IF NOT form_feature_found THEN
             processed_features := processed_features || '{"code": "form", "is_enabled": true}';
         END IF;
     ELSE
         -- If app is supported, use features as they were provided.
         processed_features := input_features;
     END IF;

     -- Determine if this is an UPDATE or INSERT based on the presence of an 'id'
     occ_id := (input_data->>'id')::BIGINT;

     IF occ_id IS NOT NULL THEN
         PERFORM public.lock_blueprint_scope_internal(ARRAY[occ_id]);
         PERFORM public.check_occasion_writable(occ_id);
         -- This is an UPDATE operation

         -- Check for the existence of the occasion and get its current unit
         SELECT unit, features, start_time, end_time, is_order_synchronization_enabled
         INTO old_unit,old_features,old_start_time,old_end_time,old_sync_enabled
         FROM public.occasions WHERE id=occ_id FOR UPDATE;
         IF NOT FOUND THEN
             RAISE EXCEPTION 'Occasion with ID % not found', occ_id;
         END IF;

         processed_features := public.merge_ticket_layout_features(old_features, processed_features, input_data->'ticket_layout_change');
         IF public.room_rules_feature_enabled_internal(old_features) THEN
           SELECT coalesce(jsonb_agg(CASE
             WHEN item->>'code' = 'services' AND NOT item ? 'room_rules_enabled'
                  AND public.room_rules_feature_enabled_internal(jsonb_build_array(
                      item || '{"is_enabled":true,"room_rules_enabled":true}'))
             THEN item || '{"room_rules_enabled":true}' ELSE item END ORDER BY position), '[]')
           INTO processed_features FROM jsonb_array_elements(processed_features) WITH ORDINALITY AS config(item,position);
         END IF;
         PERFORM public.validate_ticket_layout_references(occ_id, f->'layout') FROM jsonb_array_elements(processed_features) f WHERE f->>'code'='ticket' AND f ? 'layout';

         -- Determine the final unit, allowing it to be updated.
         final_unit := COALESCE((input_data->>'unit')::BIGINT, old_unit);

         -- Security check: ensure the current user has editor rights on the target unit.
         IF NOT public.can_edit_occasion(occ_id,final_unit) THEN
             RAISE insufficient_privilege USING MESSAGE = 'unit editor required';
         END IF;

         IF (input_data ? 'organization' AND (input_data->>'organization')::bigint IS DISTINCT FROM v_org_id)
           OR NOT EXISTS(SELECT 1 FROM public.units WHERE id=final_unit AND organization=v_org_id) THEN
           RAISE insufficient_privilege USING MESSAGE='Occasion tenant cannot change'; END IF;

         IF jsonb_path_exists(coalesce(old_features,'[]'), '$[*] ? (@.code == "blueprint" && @.is_enabled == true)')
           AND NOT jsonb_path_exists(processed_features, '$[*] ? (@.code == "blueprint" && @.is_enabled == true)') THEN
           IF EXISTS(SELECT 1 FROM public.forms WHERE occasion=occ_id AND blueprint IS NOT NULL)
             OR EXISTS(SELECT 1 FROM eshop.spots WHERE occasion=occ_id AND blueprint IS NOT NULL AND
               (order_product_ticket IS NOT NULL OR (secret IS NOT NULL AND secret_expiration_time>clock_timestamp()))) THEN
             RAISE EXCEPTION 'ASSIGNMENTS_EXIST'; END IF;
         END IF;

         UPDATE public.occasions
            SET customer_self_service_epoch=customer_self_service_epoch+CASE
                  WHEN (SELECT coalesce(jsonb_agg(f ORDER BY f::text),'[]'::jsonb) FROM jsonb_array_elements(coalesce(old_features,'[]')) f WHERE f->>'code'='customer_self_service')
                    IS DISTINCT FROM
                    (SELECT coalesce(jsonb_agg(f ORDER BY f::text),'[]'::jsonb) FROM jsonb_array_elements(processed_features) f WHERE f->>'code'='customer_self_service')
                  THEN 1 ELSE 0 END,
                updated_at  = now,
                title       = COALESCE(input_data->>'title', title),
                description = COALESCE(input_data->>'description', description),
                link        = public.reserve_public_link_internal('occasion',occ_id,input_data->>'link',false),
                data        = COALESCE(input_data->'data', data),
                is_hidden   = COALESCE((input_data->>'is_hidden')::BOOLEAN, is_hidden),
                is_open     = COALESCE((input_data->>'is_open')::BOOLEAN, is_open),
                is_promoted = COALESCE((input_data->>'is_promoted')::BOOLEAN, is_promoted),
                start_time  = COALESCE((input_data->>'start_time')::TIMESTAMPTZ, start_time),
                end_time    = COALESCE((input_data->>'end_time')::TIMESTAMPTZ, end_time),
                organization = COALESCE((input_data->>'organization')::BIGINT, organization),
                services    = COALESCE(input_data->'services', services),
                unit        = final_unit,
                is_order_synchronization_enabled=COALESCE((input_data->>'is_order_synchronization_enabled')::boolean,is_order_synchronization_enabled),
                features    = processed_features -- Use the processed features
          WHERE id = occ_id
          RETURNING * INTO updated_occ;

         IF public.room_rules_feature_enabled_internal(processed_features)
            IS DISTINCT FROM public.room_rules_feature_enabled_internal(old_features)
            OR (public.room_rules_feature_enabled_internal(processed_features)
                AND jsonb_path_query_first(processed_features, '$[*] ? (@.code == "services").services_mode')
                    IS DISTINCT FROM
                    jsonb_path_query_first(old_features, '$[*] ? (@.code == "services").services_mode')) THEN
           PERFORM 1 FROM public.inventory_pools WHERE occasion=occ_id ORDER BY id FOR UPDATE;
           PERFORM public.assert_room_pool_setup_internal(id)
             FROM public.inventory_pools WHERE occasion=occ_id ORDER BY id;
         END IF;

     ELSE
         -- This is an INSERT operation

         -- For new occasions, the 'unit' field is mandatory.
         final_unit := (input_data->>'unit')::BIGINT;
         IF final_unit IS NULL THEN
             RAISE EXCEPTION 'The "unit" field is required for new occasions';
         END IF;

         -- Security check for the new occasion's unit.
         IF NOT public.can_create_occasion(final_unit) THEN
             RAISE insufficient_privilege USING MESSAGE = 'unit editor required';
         END IF;

         -- We still need to default 'reminder_is_enabled' for the 'form' feature if not specified.
         -- We do this on the already processed_features array.
         input_features := processed_features; -- Use the result from the is_app_supported logic
         processed_features := '[]'::jsonb;
         FOR feature IN SELECT * FROM jsonb_array_elements(input_features)
         LOOP
             -- If the current feature is the 'form' feature
             IF feature->>'code' = 'form' THEN
                 -- And if 'reminder_is_enabled' is NOT specified, default it to true.
                 IF NOT (feature ? 'reminder_is_enabled') THEN
                     feature := feature || '{"reminder_is_enabled": true}';
                 END IF;
             END IF;
             processed_features := processed_features || feature::jsonb;
         END LOOP;

         processed_features := public.merge_ticket_layout_features('[]', processed_features, input_data->'ticket_layout_change', true);

         INSERT INTO public.occasions(
             created_at, updated_at, title, description, link, data,
             is_hidden, is_open, is_promoted, start_time, end_time, organization,
             services, unit, features
         )
         VALUES(
             now, now,
             COALESCE(input_data->>'title', ''),
             COALESCE(input_data->>'description', ''),
             '',
             COALESCE(input_data->'data', '{}'::jsonb),
             COALESCE((input_data->>'is_hidden')::BOOLEAN, false),
             COALESCE((input_data->>'is_open')::BOOLEAN, true),
             COALESCE((input_data->>'is_promoted')::BOOLEAN, false),
             (input_data->>'start_time')::TIMESTAMPTZ,
             (input_data->>'end_time')::TIMESTAMPTZ,
             (input_data->>'organization')::BIGINT,
             COALESCE(input_data->'services', '{}'::jsonb),
             final_unit,
             processed_features
         )
         RETURNING * INTO updated_occ;

         -- Set the occ_id from the newly created record for subsequent logic
         occ_id := updated_occ.id;
         UPDATE public.occasions SET link=public.reserve_public_link_internal('occasion',occ_id,input_data->>'link',true) WHERE id=occ_id RETURNING * INTO updated_occ;
     END IF;

     PERFORM public.validate_ticket_layout_references(occ_id, f->'layout') FROM jsonb_array_elements(processed_features) f WHERE f->>'code'='ticket' AND f ? 'layout';
     --
     -- Post-update/insert feature handling
     --

     -- Check if form feature is enabled and handle related logic.
     -- This will now be triggered if is_app_supported was false (based on organization settings).
     IF jsonb_path_exists(updated_occ.features, '$[*] ? (@.code == "form" && @.is_enabled == true)') THEN
         -- Create a default form if one doesn't exist for the occasion
         IF NOT EXISTS (SELECT 1 FROM public.forms WHERE occasion = occ_id) THEN
             v_form_link := NULLIF(btrim(input_data->>'form_link'), '');
             IF input_data->>'id' IS NULL THEN
               PERFORM public.create_initial_occasion_form_internal_v1(occ_id,v_form_link,'Registration');
             ELSE
               PERFORM public.create_form(occ_id,v_form_link,'Registration');
             END IF;
         END IF;
     END IF;

     IF old_unit IS NOT NULL AND old_unit IS DISTINCT FROM updated_occ.unit THEN
         -- The unit owns both bank availability and the queued delivery scope.
         PERFORM public.queue_payment_reminders_for_payments_internal(occ_id,NULL);
     ELSIF old_unit IS NOT NULL AND (old_features IS DISTINCT FROM updated_occ.features
       OR old_start_time IS DISTINCT FROM updated_occ.start_time) THEN
         PERFORM public.queue_payment_reminders_for_payments_internal(occ_id,ARRAY(
           SELECT DISTINCT p.id FROM eshop.orders o
           JOIN eshop.payment_info p ON p.id=o.payment_info
           JOIN public.forms f ON f.id=o.form AND f.occasion=occ_id
           CROSS JOIN LATERAL public.payment_reminder_schedule_internal(old_features,old_start_time,f.data) previous_schedule
           CROSS JOIN LATERAL public.payment_reminder_schedule_internal(updated_occ.features,updated_occ.start_time,f.data) next_schedule
           WHERE o.occasion=occ_id AND p.payment_method='bank'
             AND p.data#>>'{payment_policy,mode}' IS DISTINCT FROM 'none'
             AND (previous_schedule.lead_seconds IS DISTINCT FROM next_schedule.lead_seconds OR
               (p.deposit_amount IS NOT NULL AND previous_schedule.deposit_deadline IS DISTINCT FROM next_schedule.deposit_deadline))
             AND public.payment_provider_call_internal('bank','form_availability',
               jsonb_build_object('formId',f.id))->'available'='true'::jsonb
         ));
     END IF;
     IF updated_occ.is_order_synchronization_enabled AND (
       NOT coalesce(old_sync_enabled,false) OR (
        NOT jsonb_path_exists(coalesce(old_features,'[]'), '$[*] ? (@.code == "ticket" && @.is_enabled == true)')
        AND jsonb_path_exists(updated_occ.features, '$[*] ? (@.code == "ticket" && @.is_enabled == true)'))) THEN
       FOR v_email_order IN SELECT id FROM eshop.orders WHERE occasion=occ_id AND state='paid' LOOP
         PERFORM public.enqueue_paid_order_tickets(v_email_order.id);
       END LOOP;
     END IF;
     PERFORM public.enqueue_wallet_scope_internal(occ_id);
     -- Check if the blueprint feature is enabled in the final, saved state
     IF jsonb_path_exists(updated_occ.features, '$[*] ? (@.code == "blueprint" && @.is_enabled == true)') THEN
         -- Prepare a plan even when all forms use capacity/waitlisting.
         SELECT id INTO new_blueprint_id FROM eshop.blueprints
          WHERE occasion=occ_id AND (SELECT count(*) FROM eshop.blueprints WHERE occasion=occ_id)=1;
         IF new_blueprint_id IS NULL AND NOT EXISTS(SELECT 1 FROM eshop.blueprints WHERE occasion=occ_id) THEN
             INSERT INTO eshop.blueprints(occasion, organization, created_at, updated_at,layout)
             VALUES (occ_id, COALESCE(updated_occ.organization, 1), now, now,
              '{"schemaVersion":2,"symbolSetVersion":1,"canvas":{"x":0,"y":0,"width":1120,"height":2080,"fill":"#ffffffff"},"styles":{},"seatingDefaults":{},"textPolicy":{"language":"und","direction":"auto"},"nodes":[],"selectionUnits":[],"attachments":[],"sections":[],"presets":[]}'::jsonb)
             RETURNING id INTO new_blueprint_id;
         END IF;

         -- Saved seat selectors use the plan immediately. Ordinary forms keep
         -- their product choices, capacity and waitlist until that selector is enabled.
         PERFORM public.sync_form_blueprint_internal(id) FROM public.forms WHERE occasion=occ_id ORDER BY id;
     END IF;
     IF old_unit IS NOT NULL AND old_end_time IS DISTINCT FROM updated_occ.end_time THEN
         -- An inherited end date can make even a future campaign due. The
         -- scope lock serializes this with form saves and the maintenance worker.
         UPDATE public.sale_opening_campaigns c SET next_maintenance_at=clock_timestamp()
         FROM public.forms f WHERE f.id=c.form_id AND f.occasion=occ_id
           AND c.phase<>'cancelled' AND c.closed_at IS NULL AND c.next_maintenance_at>clock_timestamp();
     END IF;
 END;
 $$;
