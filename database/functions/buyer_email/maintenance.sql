CREATE OR REPLACE FUNCTION public.maintain_buyer_email_internal()
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
BEGIN
 -- Keep one actual provider-accepted message per batch before clearing the queue payloads.
 UPDATE public.buyer_email_batches b SET sent_snapshot=public.buyer_email_sent_snapshot_internal(b)
 WHERE b.sent_snapshot IS NULL AND b.expires_at>=now()-interval '30 days'
  AND EXISTS(SELECT 1 FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id
   AND m.prepared IS NOT NULL AND m.accepted_at IS NOT NULL);
 UPDATE public.buyer_email_batches SET sent_snapshot=NULL
 WHERE sent_snapshot IS NOT NULL AND expires_at<now()-interval '30 days';

 UPDATE public.email_messages m SET prepared=NULL,prepared_hash=NULL,prepared_at=NULL
 FROM public.buyer_email_batches b WHERE b.id=m.buyer_email_batch_id AND m.prepared IS NOT NULL
  AND (m.workflow_state IN ('accepted','dead','cancelled','suppressed','expired')
   OR (m.workflow_state='unknown' AND b.expires_at<now()-interval '30 days'));

 -- Redact resolved messages independently of unresolved siblings. Their
 -- state and provider correlation remain available for the batch aggregate.
 UPDATE public.email_messages m SET recipient=NULL,prepared=NULL,data='{}'
 FROM public.buyer_email_batches b WHERE b.id=m.buyer_email_batch_id AND b.expires_at<now()-interval '30 days'
  AND m.workflow_state NOT IN ('sending','unknown') AND m.recipient IS NOT NULL;
 UPDATE public.email_delivery_events e SET recipient=''
 FROM public.email_messages m JOIN public.buyer_email_batches b ON b.id=m.buyer_email_batch_id
 WHERE e.message_id=m.message_id AND e.recipient<>'' AND b.expires_at<now()-interval '30 days'
  AND m.workflow_state NOT IN ('sending','unknown');
 DELETE FROM public.buyer_email_sources s USING public.email_messages m,public.buyer_email_batches b
 WHERE s.message_id=m.message_id AND m.buyer_email_batch_id=b.id AND b.expires_at<now()-interval '30 days'
  AND m.workflow_state NOT IN ('sending','unknown');

 UPDATE public.buyer_email_batches b SET content=NULL,render_context=NULL
 WHERE content IS NOT NULL AND (expires_at<now() OR NOT EXISTS(
   SELECT 1 FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id
     AND m.workflow_state IN ('blocked','pending','preparing','sending','retry_wait','unknown')));

 UPDATE public.buyer_email_batches b SET archived_counts=public.buyer_email_counts_internal(b.id)
 WHERE expires_at<now()-interval '30 days' AND archived_counts IS NULL AND NOT EXISTS(
  SELECT 1 FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id
   AND m.workflow_state IN ('sending','unknown'));
 UPDATE public.email_messages m SET buyer_email_batch_id=NULL
 FROM public.buyer_email_batches b WHERE b.id=m.buyer_email_batch_id AND b.archived_counts IS NOT NULL AND b.created_at<now()-interval '90 days';
 DELETE FROM public.buyer_email_previews WHERE expires_at<now();
 DELETE FROM public.buyer_email_batches b WHERE created_at<now()-interval '90 days'
  AND NOT EXISTS(SELECT 1 FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id);
END $$;
REVOKE ALL ON FUNCTION public.maintain_buyer_email_internal() FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.delete_buyer_email_occasion_internal(p_occasion bigint)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
BEGIN
 UPDATE public.email_attempts a SET state='cancelled',finished_at=now(),error_code='occasion_deleted'
 FROM public.email_messages m WHERE a.message_id=m.message_id AND m.message_kind='buyer_notice'
  AND m.occasion=p_occasion AND a.state='preparing';
 UPDATE public.email_messages SET
  workflow_state=CASE WHEN workflow_state IN ('blocked','pending','retry_wait','preparing') THEN 'cancelled' ELSE workflow_state END,
  recipient=CASE WHEN workflow_state IN ('sending','unknown') THEN recipient END,
  prepared=NULL,prepared_hash=NULL,occasion=NULL,unit=NULL
 WHERE occasion=p_occasion AND message_kind='buyer_notice';
 UPDATE public.buyer_email_batches SET content=NULL,render_context=NULL,sent_snapshot=NULL,expires_at=least(expires_at,now()) WHERE occasion=p_occasion;
 DELETE FROM public.buyer_email_previews WHERE occasion=p_occasion;
 DELETE FROM public.buyer_email_requests WHERE occasion=p_occasion;
END $$;
REVOKE ALL ON FUNCTION public.delete_buyer_email_occasion_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
