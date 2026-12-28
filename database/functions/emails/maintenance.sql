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
