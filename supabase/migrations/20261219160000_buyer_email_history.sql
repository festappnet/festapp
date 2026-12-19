-- Show scoped buyer email delivery outcomes and retain the accepted email snapshot for the address retention window.

-- SOURCE: buyer_email/history.sql
ALTER TABLE public.buyer_email_batches ADD COLUMN sent_snapshot jsonb;

-- Only called with a scoped batch, or by queue maintenance before it scrubs the payload.
CREATE OR REPLACE FUNCTION public.buyer_email_sent_snapshot_internal(b public.buyer_email_batches)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('content',m.prepared,'bannerUrl',b.render_context->>'bannerUrl')
 FROM public.email_messages m
 WHERE m.buyer_email_batch_id=b.id AND m.message_kind='buyer_notice'
  AND m.organization=b.organization AND m.unit=b.unit_id AND m.occasion=b.occasion
  AND m.prepared IS NOT NULL AND m.accepted_at IS NOT NULL
 ORDER BY m.accepted_at,m.message_id LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.buyer_email_sent_snapshot_internal(public.buyer_email_batches) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.buyer_email_detail_internal(b public.buyer_email_batches)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.buyer_email_summary_internal(b)||jsonb_build_object(
  'snapshot',CASE WHEN b.expires_at>=now()-interval '30 days'
   THEN coalesce(b.sent_snapshot,public.buyer_email_sent_snapshot_internal(b)) END,
  'recipients',CASE WHEN b.expires_at>=now()-interval '30 days' THEN (
   SELECT coalesce(jsonb_agg(jsonb_build_object(
    'address',m.recipient,'state',delivery.state,
    'stateAt',coalesce(public.email_reporting_state_at_internal(m,delivery.state),provider_event.at)
   ) ORDER BY lower(m.recipient),m.message_id),'[]')
   FROM public.email_messages m
   CROSS JOIN LATERAL (SELECT public.email_reporting_state(m) state) delivery
   LEFT JOIN LATERAL (
    SELECT max(e.provider_time) at FROM public.email_delivery_events e
    WHERE e.message_id=m.message_id AND e.event_type=delivery.state
   ) provider_event ON delivery.state IN ('delay','reject','rendering_failure')
   WHERE m.buyer_email_batch_id=b.id AND m.message_kind='buyer_notice'
    AND m.organization=b.organization AND m.unit=b.unit_id AND m.occasion=b.occasion
    AND m.recipient IS NOT NULL
  ) ELSE '[]'::jsonb END);
$$;
REVOKE ALL ON FUNCTION public.buyer_email_detail_internal(public.buyer_email_batches) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: buyer_email/commands.sql
CREATE OR REPLACE FUNCTION public.buyer_email_command(p_actor uuid,p_occasion bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o public.occasions; identity jsonb; v_render_context jsonb; v_render_hash text; rev bigint; activation_generation uuid; preview public.buyer_email_previews;
 b public.buyer_email_batches; cursor_row public.buyer_email_batches; receipt public.buyer_email_requests;
 audience jsonb; recipients jsonb; queued jsonb; item jsonb; message uuid;
 excluded_input jsonb:=coalesce(p_input->'excludedRecipientIds','[]');
 excluded_ids text[]:='{}'; selected_hash text;
 request uuid:=(p_input->>'requestId')::uuid; preview_id uuid:=(p_input->>'previewId')::uuid;
 draft_hash text:=p_input->>'contentHash'; input_hash text; address text; total integer;
 scopes jsonb; batch_kind text; cap public.email_capacity;
BEGIN
 PERFORM public.require_service_role();
 -- Denied actors must not take locks on another tenant's resources.
 IF public.buyer_email_authority_internal(p_actor,p_occasion) IS NULL THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='buyer_email_forbidden';
 END IF;
 IF p_action IN ('send','test') THEN
  -- Same ordering for all writers. Separate request and occasion identities
  -- protect both cross-event request conflicts and multi-panel confirmations.
  PERFORM pg_advisory_xact_lock(hashtextextended('buyer-email:request:'||p_actor||':'||request,0));
  PERFORM pg_advisory_xact_lock(hashtextextended('buyer-email:occasion:'||p_occasion,0));
 END IF;
 o:=public.lock_buyer_email_authority_internal(p_actor,p_occasion);
 identity:=public.buyer_email_authority_internal(p_actor,p_occasion);
 IF identity IS NULL THEN RAISE SQLSTATE 'PT403' USING MESSAGE='buyer_email_forbidden'; END IF;
 rev:=(identity->>'revision')::bigint;
 activation_generation:=(identity->>'generation')::uuid;
 scopes:=jsonb_build_object('actor',p_actor,'unit',o.unit,'organization',o.organization,'global','all');

 IF p_action='catalog' THEN
  RETURN CASE WHEN public.email_composition_enabled_internal(o.organization)
   THEN public.email_composition_event_internal(o)||'{"compositionKinds":["arrival"]}'::jsonb
   ELSE '{"compositionKinds":[]}'::jsonb END;
 END IF;
 IF p_action IN ('history','status','detail') THEN
  IF p_action IN ('status','detail') THEN
   SELECT * INTO b FROM public.buyer_email_batches z WHERE z.occasion=o.id AND z.organization=o.organization
    AND z.unit_id=o.unit AND (z.kind='notice' OR z.actor=p_actor) AND z.created_at>now()-interval '90 days'
    AND (z.id=(p_input->>'batchId')::uuid OR (p_action='status' AND request IS NOT NULL AND z.id=(
     SELECT r.batch_id FROM public.buyer_email_requests r
      WHERE r.actor=p_actor AND r.request_id=request AND r.occasion=o.id)));
   IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='buyer_email_not_found'; END IF;
   IF p_action='detail' THEN RETURN public.buyer_email_detail_internal(b); END IF;
   RETURN public.buyer_email_summary_internal(b);
  END IF;
  IF p_input ? 'before' THEN
   SELECT * INTO cursor_row FROM public.buyer_email_batches
   WHERE id=(p_input->>'before')::uuid AND occasion=o.id AND organization=o.organization AND unit_id=o.unit
    AND (kind='notice' OR actor=p_actor);
   IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='buyer_email_not_found'; END IF;
  END IF;
  RETURN (SELECT jsonb_build_object('batches',coalesce(jsonb_agg(public.buyer_email_summary_internal(z)
   ORDER BY z.created_at DESC,z.id DESC),'[]')) FROM (
    SELECT * FROM public.buyer_email_batches z WHERE z.occasion=o.id AND z.organization=o.organization
     AND z.unit_id=o.unit AND (z.kind='notice' OR z.actor=p_actor)
     AND z.created_at>now()-interval '90 days'
     AND (cursor_row.id IS NULL OR (z.created_at,z.id)<(cursor_row.created_at,cursor_row.id))
    ORDER BY z.created_at DESC,z.id DESC LIMIT 20
   ) z);
 END IF;

 -- A notice covers the event across forms, so use the organizer's shared tone.
 SELECT jsonb_build_object('title',coalesce(o.title,''),
    'locale',coalesce(o.data->>'language',org.data->>'DEFAULT_LANGUAGE','cs'),
    'tone',public.resolve_communication_tone(u.data->>'communication_tone'),
    'wrapperHtml',banner.state->>'wrapperHtml','bannerUrl',nullif(banner.state->>'effectiveUrl',''))
 INTO v_render_context FROM public.units u JOIN public.organizations org ON org.id=u.organization
 CROSS JOIN LATERAL (SELECT public.get_email_banner_state_internal(
  jsonb_build_object('organization',o.organization,'unit',o.unit,'occasion',o.id)) state OFFSET 0) banner
 WHERE u.id=o.unit;
 v_render_hash:=encode(extensions.digest(v_render_context::text,'sha256'),'hex');
 IF p_action NOT IN ('preview','send','test') OR draft_hash IS NULL OR draft_hash !~ '^[a-f0-9]{64}$' THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input';
 END IF;
 IF p_action='send' THEN
  IF jsonb_typeof(excluded_input)<>'array' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input';
  END IF;
  IF jsonb_array_length(excluded_input)>500 OR EXISTS (
   SELECT 1 FROM jsonb_array_elements(excluded_input) entry
   WHERE jsonb_typeof(entry)<>'string' OR entry#>>'{}' !~ '^[a-f0-9]{64}$'
  ) THEN RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input'; END IF;
  SELECT coalesce(array_agg(DISTINCT value ORDER BY value),'{}')
  INTO excluded_ids FROM jsonb_array_elements_text(excluded_input);
  IF cardinality(excluded_ids)<>jsonb_array_length(excluded_input) THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input';
  END IF;
 END IF;
 IF p_action IN ('send','test') THEN
  IF request IS NULL OR jsonb_typeof(p_input->'content') IS DISTINCT FROM 'object' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input';
  END IF;
  input_hash:=encode(extensions.digest(jsonb_build_array(p_action,o.id,preview_id,draft_hash,p_input->'confirmedCount',p_input->'operational',excluded_ids)::text,'sha256'),'hex');
  SELECT * INTO receipt FROM public.buyer_email_requests WHERE actor=p_actor AND request_id=request;
  IF FOUND THEN
   IF receipt.input_hash<>input_hash THEN RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_request_conflict'; END IF;
   SELECT * INTO STRICT b FROM public.buyer_email_batches WHERE id=receipt.batch_id;
   IF b.unit_id<>o.unit OR b.organization<>o.organization OR b.revision<>rev OR b.generation<>activation_generation THEN
    RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_preview_changed';
   END IF;
   RETURN public.buyer_email_summary_internal(b);
  END IF;
 END IF;

 IF p_input?'compositionKind' AND (p_input->>'compositionKind' IS DISTINCT FROM 'arrival'
   OR NOT public.email_composition_enabled_internal(o.organization)) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='buyer_email_composition_unavailable';
 END IF;
 IF p_action='preview' THEN
  PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('buyer_email.preview',o.unit,o.organization),scopes);
 ELSIF p_action='send' THEN
  IF preview_id IS NULL OR p_input->'operational' IS DISTINCT FROM 'true'::jsonb
    OR jsonb_typeof(p_input->'confirmedCount') IS DISTINCT FROM 'number' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input';
  END IF;
  SELECT * INTO preview FROM public.buyer_email_previews
    WHERE id=preview_id AND occasion=o.id AND actor=p_actor FOR UPDATE;
  IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='buyer_email_preview_not_found'; END IF;
  IF preview.unit_id<>o.unit OR preview.organization<>o.organization
   OR preview.revision<>rev OR preview.generation<>activation_generation OR preview.render_context_hash<>v_render_hash OR preview.expires_at<=clock_timestamp() OR preview.content_hash<>draft_hash THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_preview_changed';
  END IF;
 END IF;

 IF p_action='test' THEN
  address:=public.buyer_email_test_address_internal(p_actor,o.organization);
  IF address IS NULL OR EXISTS(SELECT 1 FROM public.email_suppressions s WHERE s.recipient=lower(address)) THEN
   RAISE SQLSTATE 'PT403' USING MESSAGE='buyer_email_test_unavailable';
  END IF;
  total:=1;
  recipients:=jsonb_build_array(jsonb_build_object('key',public.abuse_recipient_key_v1(address),'address',address,'orders','[]'::jsonb));
  selected_hash:=public.abuse_recipient_key_v1(address);
  batch_kind:='test';
 ELSE
  audience:=public.buyer_email_audience_internal(o.id);
  total:=(audience->>'recipients')::integer;
  IF (audience->>'overflow')::boolean OR total>500 THEN
   IF p_action='preview' THEN
    -- Keep preview work charged when the bounded audience scan rejects it.
    RETURN jsonb_build_object('error','buyer_email_audience_limit');
   END IF;
   RAISE SQLSTATE 'PT429' USING MESSAGE='buyer_email_audience_limit';
  END IF;
  IF p_action='preview' THEN
   INSERT INTO public.buyer_email_previews(occasion,unit_id,organization,actor,revision,generation,content_hash,audience_hash,render_context_hash)
   VALUES(o.id,o.unit,o.organization,p_actor,rev,activation_generation,draft_hash,audience->>'hash',v_render_hash) RETURNING * INTO preview;
   RETURN (audience-'audience'-'hash'-'overflow')||jsonb_build_object('previewId',preview.id,'expiresAt',preview.expires_at,
    'testAvailable',public.buyer_email_test_address_internal(p_actor,o.organization) IS NOT NULL,
    'replyTo',identity->>'contactEmail',
    'recipientList',(SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',encode(extensions.digest(preview.id::text||':'||(r.value->>'key'),'sha256'),'hex'),
      'address',r.value->>'address') ORDER BY lower(r.value->>'address')),'[]')
     FROM jsonb_array_elements(audience->'audience') r))||v_render_context;
  END IF;
  IF preview.audience_hash IS DISTINCT FROM audience->>'hash' THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_audience_changed';
  END IF;

  -- Exclusion handles belong to this preview. Orders and addresses come from
  -- the current server snapshot, which must still match the original preview.
  SELECT coalesce(jsonb_agg(r.value ORDER BY r.ordinality),'[]'),
   encode(extensions.digest(coalesce(jsonb_agg(r.value->'facts' ORDER BY r.ordinality),'[]')::text,'sha256'),'hex')
  INTO recipients,selected_hash
  FROM jsonb_array_elements(audience->'audience') WITH ORDINALITY r
  WHERE NOT encode(extensions.digest(preview.id::text||':'||(r.value->>'key'),'sha256'),'hex')=ANY(excluded_ids);
  IF total-jsonb_array_length(recipients)<>cardinality(excluded_ids) THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_audience_changed';
  END IF;
  total:=jsonb_array_length(recipients);
  IF total=0 OR total IS DISTINCT FROM (p_input->>'confirmedCount')::integer THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_audience_changed';
  END IF;
  SELECT * INTO b FROM public.buyer_email_batches z WHERE z.occasion=o.id AND z.unit_id=o.unit AND z.organization=o.organization
   AND z.kind='notice' AND z.revision=rev AND z.generation=activation_generation AND z.content_hash=draft_hash AND z.audience_hash=selected_hash AND z.render_context_hash=v_render_hash
   AND (preview.batch_id IS NULL OR z.id=preview.batch_id)
   AND z.created_at>clock_timestamp()-interval '10 minutes' ORDER BY z.created_at DESC LIMIT 1;
  IF FOUND THEN
   INSERT INTO public.buyer_email_requests VALUES(p_actor,request,o.id,input_hash,b.id);
   UPDATE public.buyer_email_previews SET batch_id=b.id WHERE id=preview.id;
   RETURN public.buyer_email_summary_internal(b);
  END IF;
  IF preview.batch_id IS NOT NULL THEN RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_preview_used'; END IF;
  IF (SELECT count(*) FROM public.buyer_email_batches z WHERE z.occasion=o.id AND z.kind='notice'
     AND z.created_at>now()-interval '24 hours')>=2 OR EXISTS (
   SELECT 1 FROM public.buyer_email_batches z JOIN public.email_messages m ON m.buyer_email_batch_id=z.id
   WHERE z.occasion=o.id AND z.kind='notice' AND z.expires_at>now()
    AND m.workflow_state IN ('blocked','pending','preparing','sending','retry_wait','unknown')
  ) THEN RAISE SQLSTATE 'PT429' USING MESSAGE='buyer_email_event_budget'; END IF;
  batch_kind:='notice';
 END IF;

 PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('buyer_email.'||batch_kind,o.unit,o.organization),scopes);
 PERFORM pg_advisory_xact_lock(hashtextextended('buyer-email:capacity',0));
 SELECT * INTO STRICT cap FROM public.email_capacity;
 IF total>public.bulk_email_remaining_internal(cap,clock_timestamp())
 THEN RAISE SQLSTATE 'PT429' USING MESSAGE='buyer_email_capacity'; END IF;
 INSERT INTO public.buyer_email_batches(occasion,unit_id,organization,actor,revision,generation,kind,content_hash,audience_hash,content,render_context,render_context_hash,total)
 VALUES(o.id,o.unit,o.organization,p_actor,rev,activation_generation,batch_kind,draft_hash,selected_hash,p_input->'content',v_render_context,v_render_hash,total)
 RETURNING * INTO b;
 FOR item IN SELECT value FROM jsonb_array_elements(recipients) LOOP
  queued:=public.enqueue_email('buyer_notice',jsonb_build_object('organization',o.organization,'occasion',o.id,
   'unit',o.unit,'actor_id',p_actor,'buyer_email_batch_id',b.id),item->>'address','{}',
   b.id||':'||(item->>'key'),'BUYER_NOTICE',now(),b.expires_at);
  message:=(queued->>'message_id')::uuid;
  INSERT INTO public.buyer_email_sources(message_id,order_id)
   SELECT message,value::bigint FROM jsonb_array_elements_text(item->'orders');
 END LOOP;
 INSERT INTO public.buyer_email_requests VALUES(p_actor,request,o.id,input_hash,b.id);
 IF preview_id IS NOT NULL THEN UPDATE public.buyer_email_previews SET batch_id=b.id WHERE id=preview.id; END IF;
 RETURN public.buyer_email_summary_internal(b);
END $$;
REVOKE ALL ON FUNCTION public.buyer_email_command(uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.buyer_email_command(uuid,bigint,text,jsonb) TO service_role;

-- SOURCE: buyer_email/maintenance.sql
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
