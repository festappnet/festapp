-- Forward-only email queue maintenance. Register jobs in the cron control database separately.
BEGIN;
SET LOCAL lock_timeout = '2s';

-- Source: database/functions/emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.recover_email_delivery() RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 PERFORM public.recover_email_leases();
 PERFORM public.expire_waiting_email_batch_internal(NULL,500);
 PERFORM public.apply_email_post_actions();
 PERFORM public.reconcile_email_events();
 PERFORM public.wake_email_worker();
END $$;
REVOKE ALL ON FUNCTION public.recover_email_delivery() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.recover_email_delivery() TO service_role;

-- Source: database/functions/webmail/unread_digest.sql
CREATE OR REPLACE FUNCTION public.enqueue_webmail_digests_internal(p_limit integer)
RETURNS integer LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE p mail.webmail_digest_profiles; age_interval interval; spacing interval; prior public.email_messages; snap jsonb; batch uuid;
 result jsonb; n integer:=0; next_due timestamptz; at_time timestamptz:=statement_timestamp();
BEGIN
 FOR p IN SELECT * FROM mail.webmail_digest_profiles WHERE due_at<=at_time ORDER BY due_at
  LIMIT least(greatest(1,p_limit),10) FOR UPDATE SKIP LOCKED LOOP
  BEGIN
   SELECT make_interval(hours=>s.digest_age_hours),make_interval(hours=>s.digest_interval_hours)
    INTO age_interval,spacing FROM mail.webmail_settings s WHERE s.organization=p.organization;
   SELECT * INTO prior FROM public.email_messages WHERE message_id=p.last_message;
   IF prior.workflow_state IN ('blocked','pending','preparing','sending','retry_wait','unknown') THEN
    UPDATE mail.webmail_digest_profiles SET due_at=at_time+interval '1 hour'
    WHERE organization=p.organization AND actor=p.actor;
    CONTINUE;
   END IF;
   IF prior.accepted_at>at_time-spacing THEN
    UPDATE mail.webmail_digest_profiles SET next_allowed=prior.accepted_at+spacing,
     due_at=prior.accepted_at+spacing WHERE organization=p.organization AND actor=p.actor;
    CONTINUE;
   END IF;
   IF NOT EXISTS(SELECT 1 FROM mail.webmail_digest_config c JOIN mail.webmail_settings s USING(organization)
     WHERE c.organization=p.organization AND c.started_at<=at_time AND s.enabled AND s.receive
      AND public.organizer_order_sender_internal(c.unit_id,c.organization)->>'id'=c.sender_id::text) THEN
    UPDATE mail.webmail_digest_profiles SET due_at=at_time+interval '1 hour'
     WHERE organization=p.organization AND actor=p.actor;
    CONTINUE;
   END IF;
   IF prior.workflow_state='cancelled' AND prior.last_error='intent_invalid'
     AND prior.accepted_at IS NULL AND prior.attempt_count=0 THEN
    UPDATE mail.webmail_digest_items SET dispatch=NULL
     WHERE dispatch=(prior.data->>'dispatch')::uuid AND actor=p.actor AND organization=p.organization
      AND received_at>=p.since_at;
    p.last_message:=NULL;
   END IF;
   batch:=gen_random_uuid();
   WITH chosen AS (
    SELECT ctid FROM mail.webmail_digest_items WHERE organization=p.organization AND actor=p.actor
     AND dispatch IS NULL AND received_at<=at_time-age_interval
     AND received_at>at_time-interval '21 days'
    ORDER BY received_at,mailbox,item LIMIT 250
   )
   UPDATE mail.webmail_digest_items SET dispatch=batch WHERE ctid IN (SELECT ctid FROM chosen);
   snap:=public.webmail_digest_snapshot_internal(p.organization,p.actor,batch);
   IF snap IS NOT NULL THEN
    result:=public.enqueue_email('webmail_unread_digest',jsonb_build_object('organization',p.organization,
     'unit',snap->'unit','recipient_user',p.actor),snap->>'address',snap->'payload',
     'webmail-unread:'||batch,'WEBMAIL_UNREAD_DIGEST',now(),at_time+interval '12 hours');
    p.next_allowed:=at_time+spacing;
    p.last_message:=(result->>'message_id')::uuid;
    n:=n+1;
   END IF;
   SELECT min(received_at)+age_interval INTO next_due FROM mail.webmail_digest_items
    WHERE organization=p.organization AND actor=p.actor AND dispatch IS NULL
     AND received_at>at_time-interval '21 days';
   -- Revisit a queued batch even without new mail. A cancelled snapshot
   -- may still contain unread items in another mailbox.
   UPDATE mail.webmail_digest_profiles SET last_message=p.last_message,next_allowed=p.next_allowed,
    due_at=CASE WHEN snap IS NOT NULL THEN p.next_allowed
     WHEN next_due IS NOT NULL THEN greatest(p.next_allowed,next_due) END
    WHERE organization=p.organization AND actor=p.actor;
  EXCEPTION WHEN SQLSTATE 'PT429' THEN
   UPDATE mail.webmail_digest_profiles SET due_at=at_time+interval '1 hour'
    WHERE organization=p.organization AND actor=p.actor;
  WHEN OTHERS THEN
   UPDATE mail.webmail_digest_profiles SET due_at=at_time+interval '5 minutes'
    WHERE organization=p.organization AND actor=p.actor;
   RAISE WARNING 'webmail digest recovery failed organization=% sqlstate=%',p.organization,SQLSTATE;
  END;
 END LOOP;
 RETURN n;
END $$;
REVOKE ALL ON FUNCTION public.enqueue_webmail_digests_internal(integer) FROM PUBLIC,anon,authenticated,service_role;

-- Source: database/functions/buyer_email/maintenance.sql
CREATE OR REPLACE FUNCTION public.maintain_buyer_email_internal()
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions SET lock_timeout='50ms' AS $$
DECLARE candidates uuid[]; batch public.buyer_email_batches; candidate uuid;
BEGIN
 -- Select before taking the capacity fence. Batches have at most 500 messages.
 SELECT array_agg(id) INTO candidates FROM (
  SELECT b.id FROM public.buyer_email_batches b
  WHERE (b.sent_snapshot IS NOT NULL AND b.expires_at<now()-interval '30 days')
   OR (b.content IS NOT NULL AND (b.expires_at<now() OR NOT EXISTS(
    SELECT FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id
     AND m.workflow_state IN ('blocked','pending','preparing','sending','retry_wait','unknown'))))
   OR EXISTS(SELECT FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id
    AND m.prepared IS NOT NULL
    AND (m.workflow_state IN ('accepted','dead','cancelled','suppressed','expired')
     OR (m.workflow_state='unknown' AND b.expires_at<now()-interval '30 days')))
   OR (b.expires_at<now()-interval '30 days' AND (
    (b.archived_counts IS NULL AND NOT EXISTS(SELECT FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id
     AND m.workflow_state IN ('sending','unknown')))
    OR EXISTS(SELECT FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id
     AND m.workflow_state NOT IN ('sending','unknown') AND (m.recipient IS NOT NULL
      OR EXISTS(SELECT FROM public.email_delivery_events e WHERE e.message_id=m.message_id AND e.recipient<>'')
      OR EXISTS(SELECT FROM public.buyer_email_sources s WHERE s.message_id=m.message_id)))))
   OR (b.created_at<now()-interval '90 days' AND (b.archived_counts IS NOT NULL OR NOT EXISTS(
    SELECT FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id)))
  ORDER BY b.expires_at,b.id LIMIT 4
 ) due;
 IF candidates IS NULL THEN RETURN; END IF;
 PERFORM 1 FROM public.email_capacity FOR UPDATE SKIP LOCKED;
 IF NOT FOUND THEN RETURN; END IF;

 FOREACH candidate IN ARRAY candidates LOOP
  BEGIN
   SELECT * INTO batch FROM public.buyer_email_batches WHERE id=candidate FOR UPDATE SKIP LOCKED;
   IF NOT FOUND THEN CONTINUE; END IF;
   -- Coordinate with provider confirmation and occasion deletion before
   -- reading or clearing the snapshot inputs.
   PERFORM 1 FROM public.email_messages WHERE buyer_email_batch_id=batch.id ORDER BY id FOR UPDATE NOWAIT;
   IF batch.expires_at>=now()-interval '30 days' THEN
    IF batch.sent_snapshot IS NULL AND EXISTS(SELECT FROM public.email_messages m
     WHERE m.buyer_email_batch_id=batch.id AND m.prepared IS NOT NULL AND m.accepted_at IS NOT NULL) THEN
     UPDATE public.buyer_email_batches SET sent_snapshot=public.buyer_email_sent_snapshot_internal(batch) WHERE id=batch.id;
    END IF;
   ELSE
    UPDATE public.buyer_email_batches SET sent_snapshot=NULL WHERE id=batch.id AND sent_snapshot IS NOT NULL;
    IF batch.archived_counts IS NULL AND NOT EXISTS(SELECT FROM public.email_messages m
     WHERE m.buyer_email_batch_id=batch.id AND m.workflow_state IN ('sending','unknown')) THEN
     UPDATE public.buyer_email_batches SET archived_counts=public.buyer_email_counts_internal(batch.id)
     WHERE id=batch.id RETURNING archived_counts INTO batch.archived_counts;
    END IF;
   END IF;

   UPDATE public.email_messages m SET prepared=NULL,prepared_hash=NULL,prepared_at=NULL
   WHERE m.buyer_email_batch_id=batch.id AND m.prepared IS NOT NULL
    AND (m.workflow_state IN ('accepted','dead','cancelled','suppressed','expired')
     OR (m.workflow_state='unknown' AND batch.expires_at<now()-interval '30 days'));

   IF batch.expires_at<now()-interval '30 days' THEN
    UPDATE public.email_messages m SET recipient=NULL,prepared=NULL,data='{}'
    WHERE m.buyer_email_batch_id=batch.id AND m.workflow_state NOT IN ('sending','unknown') AND m.recipient IS NOT NULL;
    UPDATE public.email_delivery_events e SET recipient=''
    FROM public.email_messages m WHERE e.message_id=m.message_id AND e.recipient<>''
     AND m.buyer_email_batch_id=batch.id AND m.workflow_state NOT IN ('sending','unknown');
    DELETE FROM public.buyer_email_sources s USING public.email_messages m
    WHERE s.message_id=m.message_id AND m.buyer_email_batch_id=batch.id
     AND m.workflow_state NOT IN ('sending','unknown');
   END IF;

   UPDATE public.buyer_email_batches b SET content=NULL,render_context=NULL
   WHERE id=batch.id AND content IS NOT NULL AND (expires_at<now() OR NOT EXISTS(
     SELECT FROM public.email_messages m WHERE m.buyer_email_batch_id=batch.id
      AND m.workflow_state IN ('blocked','pending','preparing','sending','retry_wait','unknown')));

   IF batch.created_at<now()-interval '90 days' THEN
    IF batch.archived_counts IS NOT NULL THEN
     UPDATE public.email_messages SET buyer_email_batch_id=NULL WHERE buyer_email_batch_id=batch.id;
    END IF;
    DELETE FROM public.buyer_email_batches b WHERE id=batch.id
     AND NOT EXISTS(SELECT FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id);
   END IF;
  EXCEPTION WHEN lock_not_available THEN
   -- Retry this batch on a later tick without retaining its partial changes.
   NULL;
  END;
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.maintain_buyer_email_internal() FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.maintain_buyer_email()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 PERFORM public.maintain_buyer_email_internal();
END $$;
REVOKE ALL ON FUNCTION public.maintain_buyer_email() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.maintain_buyer_email() TO service_role;

-- Source: database/functions/emails/maintenance.sql
-- Prepared payloads and still-identifiable campaign history are small subsets
-- of the delivery ledger. Use the same predicates in the bounded sweeps.
CREATE INDEX email_prepared_history ON public.email_messages(created_at,id)
 WHERE prepared IS NOT NULL;
CREATE INDEX email_campaign_redaction ON public.email_messages(expires_at,id)
 WHERE message_kind IN ('sale_opening_opened','newsletter')
 AND workflow_state NOT IN ('sending','unknown')
 AND (recipient IS NOT NULL OR prepared IS NOT NULL OR data IS DISTINCT FROM '{}'::jsonb);
CREATE INDEX email_confirmation_expiry ON public.email_confirmation_receipts(expires_at,token_hash);
CREATE INDEX email_event_retention ON public.email_delivery_events(received_at,event_key);
CREATE INDEX newsletter_run_retention ON public.newsletter_runs(expires_at,id)
 WHERE content IS DISTINCT FROM '{}'::jsonb OR render_context IS DISTINCT FROM '{}'::jsonb;

CREATE OR REPLACE FUNCTION public.recover_scheduled_emails()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 PERFORM public.continue_newsletters_internal();
 BEGIN
  PERFORM public.enqueue_webmail_digests_internal(10);
 EXCEPTION WHEN OTHERS THEN
  RAISE WARNING 'webmail_digest_recovery_failed %',SQLSTATE;
 END;
END $$;
REVOKE ALL ON FUNCTION public.recover_scheduled_emails() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.recover_scheduled_emails() TO service_role;

-- pg_cron executes this top-level CALL in the application database. Commit
-- producer locks before acquiring the delivery fence.
CREATE OR REPLACE PROCEDURE public.run_email_delivery_recovery()
LANGUAGE plpgsql AS $$
BEGIN
 PERFORM public.recover_scheduled_emails();
 COMMIT;
 PERFORM public.recover_email_delivery();
END $$;
REVOKE ALL ON PROCEDURE public.run_email_delivery_recovery() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON PROCEDURE public.run_email_delivery_recovery() TO service_role;

CREATE OR REPLACE FUNCTION public.maintain_email_history()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE candidate record;
BEGIN
 PERFORM public.require_service_role();

 -- Minute-level payload retirement. A started or ambiguous permit retains
 -- its correlation fields. Buyer payload retirement owns its own snapshot.
 WITH expired AS (
  SELECT id FROM public.email_messages WHERE prepared IS NOT NULL
   AND message_kind IN ('webmail_unread_digest','registration','sign_in','reset_password','google_mailbox',
    'gotrue','deletion_confirm','deletion_complete','sale_opening_opened','newsletter')
   AND (workflow_state IN ('accepted','dead','cancelled','suppressed','expired') OR expires_at<now())
  ORDER BY created_at,id LIMIT 500 FOR UPDATE SKIP LOCKED
 )
 UPDATE public.email_messages m SET prepared=NULL,data=CASE WHEN message_kind='webmail_unread_digest'
  THEN jsonb_build_object('dispatch',data->'dispatch') ELSE data-'ciphertext' END
 FROM expired WHERE m.id=expired.id;

 WITH expired AS (
  SELECT id FROM public.email_messages WHERE prepared IS NOT NULL AND buyer_email_batch_id IS NULL
   AND created_at<now()-interval '30 days' AND workflow_state IN ('accepted','dead','cancelled','suppressed','expired')
  ORDER BY created_at,id LIMIT 500 FOR UPDATE SKIP LOCKED
 )
 UPDATE public.email_messages m SET prepared=NULL,data=jsonb_build_object('command_id',data->'command_id')
  || CASE WHEN data->>'systemOrderDelivery'='checkout' THEN
      jsonb_build_object('systemOrderDelivery','checkout')
      || CASE WHEN data ? 'fakturoid_pending' THEN jsonb_build_object('fakturoid_pending',data->'fakturoid_pending')
              ELSE '{}'::jsonb END
     ELSE '{}'::jsonb END
 FROM expired WHERE m.id=expired.id;

 FOR candidate IN
  SELECT id,message_id,organization,message_kind,recipient FROM public.email_messages
  WHERE message_kind IN ('sale_opening_opened','newsletter') AND expires_at<now()-interval '30 days'
   AND workflow_state NOT IN ('sending','unknown')
   AND (recipient IS NOT NULL OR prepared IS NOT NULL OR data IS DISTINCT FROM '{}'::jsonb)
  ORDER BY expires_at,id LIMIT 500 FOR UPDATE SKIP LOCKED
 LOOP
  IF candidate.message_kind='sale_opening_opened' AND candidate.recipient IS NOT NULL THEN
   PERFORM public.notification_center_prepared_invalidate(e.id) FROM public.notification_center_events e
   WHERE e.organization=candidate.organization AND e.kind='email_problem'
    AND e.data->>'messageId'=candidate.message_id::text;
  END IF;
  UPDATE public.email_messages SET recipient=NULL,prepared=NULL,data='{}' WHERE id=candidate.id;
 END LOOP;

 WITH expired AS (
  SELECT run.id FROM public.newsletter_runs run WHERE run.expires_at<now()-interval '30 days'
   AND (run.content IS DISTINCT FROM '{}'::jsonb OR run.render_context IS DISTINCT FROM '{}'::jsonb)
   AND NOT EXISTS(SELECT FROM public.newsletter_campaigns c WHERE c.id=run.campaign_id
     AND c.confirm_id=run.id AND c.state='queued' AND c.next_batch_at IS NOT NULL)
   AND NOT EXISTS(SELECT 1 FROM public.newsletter_recipients r JOIN public.email_messages m ON m.message_id=r.message_id
     WHERE r.run_id=run.id AND m.workflow_state IN ('pending','retry_wait','blocked','preparing','sending','unknown'))
  ORDER BY run.expires_at,run.id LIMIT 100 FOR UPDATE OF run SKIP LOCKED
 )
 UPDATE public.newsletter_runs run SET content='{}',render_context='{}' FROM expired WHERE run.id=expired.id;

 DELETE FROM eshop.customer_order_change_delivery_results d WHERE d.ctid IN (
  SELECT x.ctid FROM eshop.customer_order_change_delivery_results x WHERE x.created_at<=now()-interval '30 days'
  ORDER BY x.created_at LIMIT 500 FOR UPDATE SKIP LOCKED);
 DELETE FROM public.email_confirmation_receipts WHERE token_hash IN (
  SELECT token_hash FROM public.email_confirmation_receipts WHERE expires_at<now()
  ORDER BY expires_at,token_hash LIMIT 500 FOR UPDATE SKIP LOCKED);
 DELETE FROM public.buyer_email_previews WHERE ctid IN (
  SELECT ctid FROM public.buyer_email_previews WHERE expires_at<now()
  ORDER BY expires_at LIMIT 500 FOR UPDATE SKIP LOCKED);
 DELETE FROM mail.webmail_digest_items WHERE ctid IN (
  SELECT ctid FROM mail.webmail_digest_items WHERE received_at<=now()-interval '21 days'
  ORDER BY received_at LIMIT 500 FOR UPDATE SKIP LOCKED);
END $$;
REVOKE ALL ON FUNCTION public.maintain_email_history() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.maintain_email_history() TO service_role;

CREATE OR REPLACE FUNCTION public.maintain_email_feedback_history()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF EXISTS(SELECT FROM public.email_delivery_events WHERE received_at<now()-interval '90 days') THEN
  -- Same ordering as feedback ingestion. Leave the batch for the next tick
  -- if a dispatcher or feedback transaction currently owns the fence.
  PERFORM 1 FROM public.email_capacity FOR UPDATE SKIP LOCKED;
  IF FOUND THEN
   DELETE FROM public.email_delivery_events WHERE event_key IN (
    SELECT event_key FROM public.email_delivery_events WHERE received_at<now()-interval '90 days'
    ORDER BY received_at,event_key LIMIT 500 FOR UPDATE SKIP LOCKED);
  END IF;
 END IF;
END $$;
REVOKE ALL ON FUNCTION public.maintain_email_feedback_history() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.maintain_email_feedback_history() TO service_role;

CREATE OR REPLACE PROCEDURE public.run_email_history_maintenance()
LANGUAGE plpgsql AS $$
BEGIN
 PERFORM public.maintain_email_history();
 COMMIT;
 PERFORM public.maintain_buyer_email();
 COMMIT;
 PERFORM public.maintain_email_feedback_history();
END $$;
REVOKE ALL ON PROCEDURE public.run_email_history_maintenance() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON PROCEDURE public.run_email_history_maintenance() TO service_role;

-- Source: database/functions/seed/crons.sql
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

NOTIFY pgrst,'reload schema';
COMMIT;
