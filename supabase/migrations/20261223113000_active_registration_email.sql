-- Include unpaid active registrations and bind optional waitlist recipients to the preview.

-- SOURCE: buyer_email/registration_scope.sql
-- The server owns the confirmed audience, including through delivery retries.
ALTER TABLE public.buyer_email_previews ADD COLUMN include_waitlist boolean NOT NULL DEFAULT false;
ALTER TABLE public.buyer_email_batches ADD COLUMN include_waitlist boolean NOT NULL DEFAULT false;

-- SOURCE: buyer_email/audience.sql
CREATE OR REPLACE FUNCTION public.buyer_email_order_eligible_internal(o eshop.orders,p_at timestamptz)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 -- Registration events address the active order list. Ticket sales retain
 -- their admission, dispute and refund checks.
 SELECT CASE WHEN EXISTS (
  SELECT 1 FROM public.occasions oc WHERE oc.id=o.occasion
    AND NOT public.uses_ticket_terminology_internal(oc.features)
 ) THEN o.state IN ('created','ordered','paid','sent')
 ELSE o.state IN ('ordered','paid','sent')
 AND EXISTS (
  SELECT 1 FROM eshop.order_product_ticket x
  LEFT JOIN eshop.tickets t ON t.id=x.ticket
  WHERE x."order"=o.id AND x.product IS NOT NULL
    AND (x.ticket IS NULL OR t.state IN ('ordered','paid','sent','used'))
 )
 AND EXISTS (
  SELECT 1 FROM eshop.payment_info p WHERE p.id=o.payment_info
   AND CASE
    WHEN public.payment_method_is_online_internal(p.payment_method) THEN
     o.state IN ('paid','sent') AND public.provider_order_payment_projection_internal(o.id)->>'admissionState'='valid'
    WHEN o.state IN ('paid','sent') THEN
     coalesce(o.price,0)=0 OR (coalesce(p.paid,0)-coalesce(p.returned,0)>0)
    ELSE p.payment_method IN ('bank','cash')
     AND coalesce(public.payment_due_at_internal(coalesce(p.paid,0)-coalesce(p.returned,0),
         p.deposit_amount,p.deposit_deadline,p.deadline)>p_at,p.payment_method='cash')
   END
  UNION ALL SELECT 1 WHERE o.payment_info IS NULL AND o.price=0 AND o.state IN ('paid','sent')
 ) END;
$$;
CREATE OR REPLACE FUNCTION public.buyer_email_waitlist_eligible_internal(o eshop.orders)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT CASE WHEN o.state='waitlisted' AND EXISTS (
  SELECT 1 FROM public.occasions oc WHERE oc.id=o.occasion
    AND NOT public.uses_ticket_terminology_internal(oc.features)
 ) THEN (public.get_waitlist_summary_internal(o.id)->>'isActive')::boolean ELSE false END;
$$;
CREATE OR REPLACE FUNCTION public.buyer_email_scoped_audience_internal(p_occasion bigint,p_include_waitlist boolean)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH candidates AS MATERIALIZED (
  SELECT o FROM eshop.orders o WHERE o.occasion=p_occasion AND (
   o.state IN ('ordered','paid','sent') OR (o.state='created'
    AND NOT public.uses_ticket_terminology_internal((SELECT features FROM public.occasions WHERE id=p_occasion)))
   OR (p_include_waitlist AND o.state='waitlisted' AND public.buyer_email_waitlist_eligible_internal(o)))
  ORDER BY o.id LIMIT 5001
 ), contacts AS MATERIALIZED (
  SELECT (c.o).id, CASE WHEN public.email_address_is_valid(btrim((c.o).data->>'email'))
    THEN btrim((c.o).data->>'email') END address
  FROM candidates c WHERE (SELECT count(*)<=5000 FROM candidates)
   AND ((c.o).state='waitlisted' OR public.buyer_email_order_eligible_internal(c.o,statement_timestamp()))
 ), addresses AS MATERIALIZED (
  SELECT public.abuse_recipient_key_v1(address) key,(array_agg(address ORDER BY id))[1] address,
   array_agg(id ORDER BY id) orders, jsonb_agg(jsonb_build_array(id,address) ORDER BY id) facts
  FROM contacts WHERE address IS NOT NULL GROUP BY key
 ), grouped AS MATERIALIZED (
  SELECT a.*,EXISTS(SELECT 1 FROM public.email_suppressions s WHERE s.recipient=lower(a.address)) suppressed
  FROM addresses a
 )
 SELECT jsonb_build_object(
  'overflow',(SELECT count(*)>5000 FROM candidates),
  'missing',(SELECT count(*) FROM contacts WHERE address IS NULL),
  'suppressed',count(*) FILTER(WHERE suppressed),
  'recipients',count(*) FILTER(WHERE NOT suppressed),
  'hash',encode(extensions.digest(coalesce(jsonb_agg(facts ORDER BY key) FILTER(WHERE NOT suppressed),'[]')::text,'sha256'),'hex'),
  'audience',coalesce(jsonb_agg(jsonb_build_object('key',key,'address',address,'orders',orders,'facts',facts) ORDER BY key)
    FILTER(WHERE NOT suppressed),'[]'))
 FROM grouped;
$$;
CREATE OR REPLACE FUNCTION public.buyer_email_audience_internal(p_occasion bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.buyer_email_scoped_audience_internal(p_occasion,false);
$$;
REVOKE ALL ON FUNCTION public.buyer_email_waitlist_eligible_internal(eshop.orders) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.buyer_email_scoped_audience_internal(bigint,boolean) FROM PUBLIC,anon,authenticated,service_role;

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
 v_include_waitlist boolean:=false;
 scopes jsonb; batch_kind text; cap public.email_capacity;
BEGIN
 PERFORM public.require_service_role();
 -- Denied actors must not take locks on another tenant's resources.
 IF public.buyer_email_authority_internal(p_actor,p_occasion) IS NULL THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='buyer_email_forbidden';
 END IF;
 IF p_input ? 'includeWaitlist' AND (p_action<>'preview' OR jsonb_typeof(p_input->'includeWaitlist')<>'boolean') THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input';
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
  v_include_waitlist:=CASE WHEN p_action='send' THEN preview.include_waitlist
    ELSE coalesce((p_input->>'includeWaitlist')::boolean,false) AND NOT public.uses_ticket_terminology_internal(o.features) END;
  audience:=public.buyer_email_scoped_audience_internal(o.id,v_include_waitlist);
  total:=(audience->>'recipients')::integer;
  IF (audience->>'overflow')::boolean OR total>500 THEN
   IF p_action='preview' THEN
    -- Keep preview work charged when the bounded audience scan rejects it.
    RETURN jsonb_build_object('error','buyer_email_audience_limit');
   END IF;
   RAISE SQLSTATE 'PT429' USING MESSAGE='buyer_email_audience_limit';
  END IF;
  IF p_action='preview' THEN
   INSERT INTO public.buyer_email_previews(occasion,unit_id,organization,actor,revision,generation,content_hash,audience_hash,render_context_hash,include_waitlist)
   VALUES(o.id,o.unit,o.organization,p_actor,rev,activation_generation,draft_hash,audience->>'hash',v_render_hash,v_include_waitlist) RETURNING * INTO preview;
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
 INSERT INTO public.buyer_email_batches(occasion,unit_id,organization,actor,revision,generation,kind,content_hash,audience_hash,content,render_context,render_context_hash,total,include_waitlist)
 VALUES(o.id,o.unit,o.organization,p_actor,rev,activation_generation,batch_kind,draft_hash,selected_hash,p_input->'content',v_render_context,v_render_hash,total,v_include_waitlist)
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

-- SOURCE: buyer_email/delivery.sql
CREATE OR REPLACE FUNCTION public.buyer_email_intent_valid_internal(m public.email_messages,p_at timestamptz)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT coalesce((
  SELECT b.content IS NOT NULL AND b.expires_at>p_at
   AND b.organization=m.organization AND b.occasion=m.occasion AND b.unit_id=m.unit
   AND (identity.value->>'unitId')::bigint=b.unit_id
   AND (identity.value->>'revision')::bigint=b.revision
   AND (identity.value->>'generation')::uuid=b.generation
   AND CASE b.kind WHEN 'test' THEN
     public.buyer_email_test_address_internal(b.actor,b.organization)=m.recipient
    ELSE EXISTS(
      SELECT 1 FROM public.buyer_email_sources s JOIN eshop.orders o ON o.id=s.order_id
      WHERE s.message_id=m.message_id AND o.occasion=b.occasion
       AND lower(btrim(o.data->>'email'))=lower(m.recipient)
       AND public.email_address_is_valid(btrim(o.data->>'email'))
       AND (public.buyer_email_order_eligible_internal(o,p_at)
         OR (b.include_waitlist AND public.buyer_email_waitlist_eligible_internal(o))))
    END
   FROM public.buyer_email_batches b
   CROSS JOIN LATERAL (SELECT public.buyer_email_authority_internal(b.actor,b.occasion) value OFFSET 0) identity
   WHERE b.id=m.buyer_email_batch_id
 ),false);
$$;
