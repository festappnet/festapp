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
