-- Called under the same organization lock as the grant edit and send permit.
-- Clear preferences for lost grants and persist revocation on queued revisions
-- even if the grant is restored later.
CREATE OR REPLACE FUNCTION public.webmail_fence_revoked_senders_internal(
 p_organization bigint,p_mailbox uuid,p_actor uuid)
RETURNS void LANGUAGE sql SET search_path=public,extensions AS $$
 UPDATE mail.webmail_members m SET preferred_sender=NULL
 FROM mail.webmail_boxes b
 WHERE b.id=m.mailbox AND b.organization=p_organization AND (p_mailbox IS NULL OR b.id=p_mailbox)
  AND (p_actor IS NULL OR m.actor=p_actor) AND m.preferred_sender IS NOT NULL
  AND NOT EXISTS (
   SELECT 1 FROM public.webmail_send_addresses_internal(b.id,m.actor,false) a
   WHERE a.address=m.preferred_sender);

 UPDATE mail.webmail_deliveries d SET sender_revoked=true
 FROM mail.webmail_items i JOIN mail.webmail_boxes b ON b.id=i.mailbox, public.email_messages q
 WHERE (d.mailbox,d.item,d.revision)=(i.mailbox,i.id,i.revision)
  AND q.message_id=d.queue_id AND q.organization=b.organization AND q.message_kind='webmail'
  AND b.organization=p_organization AND (p_mailbox IS NULL OR b.id=p_mailbox)
  AND (p_actor IS NULL OR i.author=p_actor)
  AND i.kind='outgoing' AND NOT d.sender_revoked
  AND q.workflow_state IN ('pending','retry_wait','preparing','blocked')
  AND NOT EXISTS (
   SELECT 1 FROM public.webmail_send_addresses_internal(b.id,i.author,false) a
   WHERE a.address=i.content->>'from');
$$;
REVOKE ALL ON FUNCTION public.webmail_fence_revoked_senders_internal(bigint,uuid,uuid)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_intent_valid_internal(p_message public.email_messages)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS (
  SELECT 1 FROM mail.webmail_deliveries d
  JOIN mail.webmail_items i ON (i.mailbox,i.id,i.revision)=(d.mailbox,d.item,d.revision)
  JOIN mail.webmail_boxes b ON b.id=i.mailbox
  WHERE d.queue_id=p_message.message_id AND NOT d.sender_revoked AND p_message.message_kind='webmail' AND i.deleted_at IS NULL
    AND i.kind='outgoing' AND p_message.producer_actor=i.author AND b.organization=p_message.organization
    AND d.recipient=p_message.recipient AND i.content->>'from' IS NOT NULL
    AND public.can_send_webmail(i.mailbox,i.author,i.content->>'from'));
$$;
REVOKE ALL ON FUNCTION public.webmail_intent_valid_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_webmail_render_context(p_message uuid,p_token uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE q public.email_messages;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO q FROM public.email_messages WHERE message_id=p_message AND lease_token=p_token
  AND workflow_state IN ('preparing','sending') AND lease_until>now();
 IF NOT FOUND OR NOT public.webmail_intent_valid_internal(q) THEN RETURN NULL; END IF;
 RETURN (SELECT (i.content-'bcc')||jsonb_build_object('mailboxId',i.mailbox,'inReplyTo',r.internet_id,
   'references',coalesce(r.content->'rfcReferences','[]'::jsonb))
   FROM mail.webmail_deliveries d JOIN mail.webmail_items i ON i.id=d.item AND i.mailbox=d.mailbox
   LEFT JOIN mail.webmail_items r ON r.mailbox=i.mailbox AND r.id=i.reply_to_id WHERE d.queue_id=q.message_id);
END $$;
REVOKE ALL ON FUNCTION public.get_webmail_render_context(uuid,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_webmail_render_context(uuid,uuid) TO service_role;

-- The draft row is locked by the caller. A sent revision is immutable until a
-- successful cancellation fences *all* its recipients before preparation.
CREATE OR REPLACE FUNCTION public.webmail_submit_internal(i mail.webmail_items,p_when timestamptz)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE org bigint; destinations text[]; dest text; receipt jsonb;
 mailbox_hourly_limit constant integer:=1000; retry_at timestamptz;
 submitted_at timestamptz:=statement_timestamp();
BEGIN
 SELECT organization INTO STRICT org FROM mail.webmail_boxes WHERE id=i.mailbox FOR UPDATE;
 IF i.kind<>'draft' OR i.content->>'from' IS NULL OR NOT public.can_send_webmail(i.mailbox,i.author,i.content->>'from')
 THEN RAISE EXCEPTION 'webmail_send_denied'; END IF;
 SELECT array_agg(DISTINCT lower(btrim(value)) ORDER BY lower(btrim(value))) INTO destinations FROM jsonb_array_elements_text(
  (i.content->'to')||(i.content->'cc')||(i.content->'bcc'));
 IF coalesce(cardinality(destinations),0) NOT BETWEEN 1 AND 50 OR
  jsonb_array_length(i.content->'to')+jsonb_array_length(i.content->'cc')+jsonb_array_length(i.content->'bcc')>50 OR EXISTS (
  SELECT 1 FROM unnest(destinations) a WHERE a IS NULL OR length(a)>254 OR a !~ '^[a-z0-9._%+!-]+@[a-z0-9.-]+\.[a-z0-9-]+$')
  OR i.content->>'subject' ~ '[[:cntrl:]]' OR length(i.content->>'subject')>400
  OR NOT isfinite(p_when) THEN RAISE EXCEPTION 'webmail_invalid_message'; END IF;
 -- The mailbox lock serializes submissions. Find when the whole batch fits.
 SELECT q.created_at+interval '1 hour' INTO retry_at
 FROM mail.webmail_deliveries d JOIN public.email_messages q ON q.message_id=d.queue_id
 WHERE d.mailbox=i.mailbox AND q.created_at>submitted_at-interval '1 hour'
 ORDER BY q.created_at DESC
 OFFSET (mailbox_hourly_limit-cardinality(destinations)) LIMIT 1;
 IF FOUND THEN
  RAISE SQLSTATE 'PT429' USING MESSAGE='webmail_hourly_limit',
   DETAIL=jsonb_build_object('retryAfterSeconds',greatest(1,ceil(extract(epoch FROM retry_at-submitted_at))::integer))::text;
 END IF;
 UPDATE mail.webmail_items SET kind='outgoing',folder='outbox',send_at=p_when,changed_at=clock_timestamp()
 WHERE mailbox=i.mailbox AND id=i.id;
 FOREACH dest IN ARRAY destinations LOOP
  receipt:=public.enqueue_email('webmail',jsonb_build_object('organization',org,'actor_id',i.author),dest,
   jsonb_build_object('item',i.id,'mailbox',i.mailbox),concat_ws(':',i.mailbox,i.id,i.revision,dest),
   'WEBMAIL',p_when);
  INSERT INTO mail.webmail_deliveries VALUES(i.mailbox,i.id,i.revision,dest,(receipt->>'message_id')::uuid);
 END LOOP;
 INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(org,i.author,'send',i.mailbox,i.id::text);
END $$;
REVOKE ALL ON FUNCTION public.webmail_submit_internal(mail.webmail_items,timestamptz) FROM PUBLIC,anon,authenticated,service_role;
