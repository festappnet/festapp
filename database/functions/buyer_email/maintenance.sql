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
