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
  PERFORM cron.schedule('festapp_canonical_process_email_queue','*/1 * * * *','CALL public.run_email_delivery_recovery()');
  PERFORM cron.schedule('festapp_canonical_email_history','*/1 * * * *','CALL public.run_email_history_maintenance()');
  PERFORM cron.schedule('festapp_organizer_sender_dns','*/5 * * * *','SELECT public.wake_organizer_sender_dns_checks()');
  PERFORM public.configure_cancellation_cnb_refresh(p_project_url);
END;
$func$;
