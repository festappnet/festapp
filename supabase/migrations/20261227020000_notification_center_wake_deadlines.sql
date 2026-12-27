-- Recover notification work using indexed deadlines and bounded discovery.

-- SOURCE: notification_center/prepared_wake.sql
-- pg_net publishes only after the surrounding domain transaction commits.
-- This is a coalesced synchronization hint, never a second business queue.
CREATE OR REPLACE FUNCTION public.notification_center_prepared_wake()
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE url text;
BEGIN
 IF current_setting('festapp.notification_wake',true)='scheduled' THEN RETURN; END IF;
 UPDATE public.notification_center_maintenance SET next_at=clock_timestamp()+interval '1 second',wake_error=NULL
 WHERE name='delivery-wake' AND worker_url IS NOT NULL AND next_at<=clock_timestamp()
  AND ctid IN(SELECT ctid FROM public.notification_center_maintenance WHERE name='delivery-wake' FOR UPDATE SKIP LOCKED)
 RETURNING worker_url INTO url;
 IF url IS NULL THEN RETURN; END IF;
 PERFORM set_config('festapp.notification_wake','scheduled',true);
 BEGIN
  PERFORM net.http_post(url:=url,body:=jsonb_build_object('requestSecret',public.generate_request_secret(120)),timeout_milliseconds:=5000);
 EXCEPTION WHEN OTHERS THEN
  UPDATE public.notification_center_maintenance SET wake_error='wake_failed' WHERE name='delivery-wake'
   AND ctid IN(SELECT ctid FROM public.notification_center_maintenance WHERE name='delivery-wake' FOR UPDATE SKIP LOCKED);
 END;
END $$;
REVOKE ALL ON FUNCTION public.notification_center_prepared_wake() FROM PUBLIC,anon,authenticated,service_role;
-- Global time ranges must be seekable without scanning future views or
-- digest envelopes in backoff. The scope and delivery queues already have indexes.
CREATE INDEX IF NOT EXISTS notification_center_view_due ON public.notification_center_views(expires_at);
CREATE INDEX IF NOT EXISTS notification_center_email_dispatch_due
 ON public.notification_center_email_dispatches((greatest(due_at,next_attempt_at)),recipient)
 WHERE state='collecting';
-- Start missing-profile discovery at required events, even when large amounts
-- of optional history have no email cursor to advance.
CREATE INDEX IF NOT EXISTS notification_center_required_email_events
 ON public.notification_center_events(occurred_at,id)
 WHERE public.notification_center_email_required_kind_internal(kind);

INSERT INTO public.notification_center_maintenance(name) VALUES('wake-discovery')
 ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION public.wake_notification_center()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE due timestamptz:=clock_timestamp();
BEGIN
 PERFORM public.notification_center_require_service();
 IF NOT EXISTS(SELECT 1 FROM public.notification_center_maintenance
  WHERE name='delivery-wake' AND worker_url IS NOT NULL AND next_at<=due) THEN RETURN; END IF;

 IF EXISTS(SELECT 1 FROM public.notification_center_events e JOIN public.notification_center_recipients r ON r.event_id=e.id
   WHERE e.projected_revision<e.attention_revision AND r.eligible_revision=e.attention_revision
    AND r.processed_revision<r.eligible_revision
    AND (r.retry_revision<>r.eligible_revision OR (NOT r.quarantined AND r.next_attempt_at<=due)))
  OR EXISTS(SELECT 1 FROM public.notification_center_projection_scopes WHERE next_check_at<=due AND NOT quarantined)
  OR EXISTS(SELECT 1 FROM public.notification_center_views WHERE expires_at<=due)
  OR EXISTS(SELECT 1 FROM public.notification_center_email_dispatches d
   WHERE d.state='collecting' AND greatest(d.due_at,d.next_attempt_at)<=due
    AND EXISTS(SELECT 1 FROM public.notification_center_email_profiles p WHERE p.recipient=d.recipient)
    AND NOT EXISTS(SELECT 1 FROM public.email_messages m WHERE m.recipient_user=d.recipient AND m.message_kind='admin_notification_digest'
      AND m.workflow_state IN ('blocked','pending','preparing','sending','retry_wait','unknown'))) THEN
  PERFORM public.notification_center_prepared_wake();
  RETURN;
 END IF;

 -- View revisions, live privacy and eligibility for initial email collection
 -- are derived across tables. Probe them at most every 15 seconds, including
 -- after a worker stops between commits. This clock stores no work or eligibility.
 UPDATE public.notification_center_maintenance SET next_at=due+interval '15 seconds'
 WHERE name='wake-discovery' AND next_at<=due AND ctid IN(
  SELECT ctid FROM public.notification_center_maintenance WHERE name='wake-discovery' AND next_at<=due FOR UPDATE SKIP LOCKED);
 IF NOT FOUND THEN RETURN; END IF;
 IF EXISTS(WITH privacy AS MATERIALIZED(
  SELECT organization,md5(public.notification_center_prepared_privacy(organization)::text) key
  FROM (SELECT DISTINCT organization FROM public.notification_center_views WHERE expires_at>due) active
 )
 SELECT 1 FROM public.notification_center_views v
  JOIN privacy USING(organization)
  JOIN public.notification_center_view_rows r USING(token)
  JOIN public.notification_center_projection_scopes s USING(organization,recipient)
  JOIN public.notification_center_user_state u USING(organization,recipient)
  WHERE v.expires_at>due AND s.phase='ready' AND s.pending_events=0 AND s.pending_groups=0 AND NOT s.privacy_pending
   AND (r.next_attempt_at<=due OR r.repair_revision IS DISTINCT FROM s.revision)
   AND (NOT r.quarantined OR r.repair_revision IS DISTINCT FROM s.revision)
   AND (r.state='preparing' OR r.revision<>s.revision OR r.read_revision<>u.view_read_revision
    OR r.privacy_key<>privacy.key))
  OR EXISTS(SELECT 1 FROM public.notification_center_user_state u
   JOIN public.notification_center_email_profiles p USING(recipient)
   JOIN public.notification_center_organizations a USING(organization)
   WHERE u.email_scanned_sequence<u.last_delivery_sequence AND a.email_collection_started_at IS NOT NULL)
  OR EXISTS(SELECT 1 FROM public.notification_center_user_state u
   JOIN public.notification_center_organizations a USING(organization)
   JOIN public.user_info ui ON ui.id=u.recipient
   JOIN public.notification_center_deliveries d ON d.organization=u.organization AND d.recipient=u.recipient AND d.sequence>u.email_scanned_sequence
   JOIN public.notification_center_events e ON e.id=d.event_id
   WHERE u.email_scanned_sequence<u.last_delivery_sequence AND a.email_collection_started_at IS NOT NULL
    AND e.occurred_at>=a.email_collection_started_at AND public.notification_center_email_required_kind_internal(e.kind)
    AND NOT EXISTS(SELECT 1 FROM public.notification_center_email_profiles p WHERE p.recipient=u.recipient))
  OR EXISTS(SELECT 1 FROM public.notification_center_email_profiles p
   WHERE p.collected_at<due-interval '1 day' AND EXISTS(SELECT 1 FROM public.notification_center_email_items i
    WHERE i.recipient=p.recipient AND i.admitted_at<due-interval '90 days')) THEN
  PERFORM public.notification_center_prepared_wake();
 END IF;
END $$;
REVOKE ALL ON FUNCTION public.wake_notification_center() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.wake_notification_center() TO service_role;

CREATE OR REPLACE FUNCTION public.continue_notification_center()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.notification_center_require_service();
 PERFORM public.notification_center_prepared_wake();
END $$;
REVOKE ALL ON FUNCTION public.continue_notification_center() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.continue_notification_center() TO service_role;

CREATE OR REPLACE FUNCTION public.configure_notification_center_worker(p_project_url text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.notification_center_require_service();
 IF p_project_url IS NULL OR p_project_url !~ '^https?://[^/?#[:space:]]+/?$' THEN RAISE invalid_parameter_value USING MESSAGE='notification_worker_origin_required'; END IF;
 INSERT INTO public.notification_center_maintenance(name,worker_url) VALUES('delivery-wake',rtrim(p_project_url,'/')||'/functions/v1/process-notification-center')
 ON CONFLICT(name) DO UPDATE SET worker_url=excluded.worker_url,next_at='-infinity',wake_error=NULL;
END $$;
REVOKE ALL ON FUNCTION public.configure_notification_center_worker(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.configure_notification_center_worker(text) TO service_role;

-- SOURCE: seed/crons.sql
CREATE OR REPLACE FUNCTION public.setup_crons(p_project_url TEXT)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = public, extensions, pg_temp
AS $func$
BEGIN
  PERFORM public.require_service_role();

  -- Schedule the apply_planned_changes cron job (runs every minute)
  PERFORM cron.schedule(
    'apply_planned_changes',
    '*/1 * * * *',
    'SELECT apply_planned_changes()'
  );

  -- BankSync owns bank polling. This job recovers durable control intents.
  -- Scoped health observation is configured explicitly with configure_bank_sync_health_monitor.
  PERFORM cron.schedule('festapp_canonical_bank_sync_reconcile','*/5 * * * *',
    format($$SELECT net.http_post(url:='%s/functions/v1/bank-sync-reconcile',
      body:=jsonb_build_object('requestSecret',public.generate_request_secret(3600)),
      timeout_milliseconds:=360000)$$,p_project_url));

  -- The protected worker alternates delivery/repair/backfill with a commit per RPC.
  -- Retire direct, co-timed drains to avoid starving a work class on the lease.
  PERFORM cron.unschedule(jobid) FROM cron.job WHERE jobname IN ('festapp_canonical_notification_center_delivery','festapp_canonical_notification_center_prepare');
  PERFORM public.configure_notification_center_worker(p_project_url);
  PERFORM cron.schedule('festapp_canonical_notification_center_wake','1 second','SELECT public.wake_notification_center()');
  PERFORM cron.schedule('festapp_canonical_notification_center_project','*/1 * * * *','SELECT public.maintain_notification_center(100)');
  -- This legacy job runs the same global maintenance, despite its tenant suffix.
  PERFORM cron.unschedule(jobid) FROM cron.job WHERE database=current_database()
   AND jobname='festapp_notification_center_3' AND command='SELECT public.maintain_notification_center(100)';
  PERFORM cron.schedule('festapp_canonical_sale_opening_notifications','*/1 * * * *','SELECT public.maintain_sale_opening_notifications(100)');
  PERFORM cron.schedule('festapp_canonical_waitlist_expiry','*/1 * * * *','SELECT public.expire_waitlist_offers(100)');
  PERFORM cron.schedule('festapp_canonical_process_email_queue','*/1 * * * *','SELECT public.recover_email_delivery()');
  PERFORM cron.schedule('festapp_organizer_sender_dns','*/5 * * * *','SELECT public.wake_organizer_sender_dns_checks()');
  PERFORM public.configure_cancellation_cnb_refresh(p_project_url);
END;
$func$;
