-- Share rolling bulk reservations and bound newsletter admission by live queue capacity.

-- SOURCE: newsletter/capacity.sql
-- Operator ceilings. Existing tenants retain both reviewed limits.
ALTER TABLE public.newsletter_delivery_activation
 DROP CONSTRAINT newsletter_delivery_activation_max_recipients_check,
 DROP CONSTRAINT newsletter_delivery_activation_max_daily_check,
 ADD CHECK (max_recipients BETWEEN 1 AND 1000),
 ADD CHECK (max_daily BETWEEN 1 AND 86400);

-- Existing campaigns have no scheduled continuation. The recipient's order
-- and digest are frozen before it enters the email queue. No staged plaintext.
ALTER TABLE public.newsletter_campaigns ADD COLUMN next_batch_at timestamptz;
ALTER TABLE public.newsletter_recipients
 ADD COLUMN skipped_at timestamptz,
 ADD COLUMN retry_at timestamptz NOT NULL DEFAULT '-infinity';
CREATE INDEX newsletter_campaign_due_idx ON public.newsletter_campaigns(next_batch_at,id)
 WHERE state='queued' AND next_batch_at IS NOT NULL;
CREATE INDEX newsletter_waiting_idx ON public.newsletter_recipients(campaign_id,retry_at,id)
 WHERE NOT test AND message_id IS NULL AND skipped_at IS NULL;

-- Both producers take the buyer-email:capacity transaction lock before admission.
-- Sending/unknown attempts already consume quota. Reserve only unstarted work here.
CREATE OR REPLACE FUNCTION public.bulk_email_remaining_internal(cap public.email_capacity,at_time timestamptz,rate_limit numeric DEFAULT NULL)
RETURNS numeric LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT CASE WHEN cap.quota_at IS NULL OR cap.quota_at<at_time-interval '15 minutes'
   OR cap.daily_quota IS NULL OR cap.provider_sent_24h IS NULL OR cap.provider_sent_24h<0
   OR (cap.shared_account AND cap.allocated_daily IS NULL) THEN 0
 ELSE greatest(0,floor(least(rate_limit,public.buyer_email_daily_ceiling_internal(cap)-cap.provider_sent_24h
  -(SELECT count(*) FROM public.email_attempts WHERE began_at>at_time-interval '24 hours'
    AND (began_at>cap.quota_at OR state IN ('sending','unknown')) AND state IN ('sending','accepted','unknown')))
  -(SELECT count(*) FROM public.email_messages WHERE message_kind IN ('buyer_notice','newsletter')
    AND workflow_state IN ('pending','retry_wait','preparing','blocked') AND (expires_at IS NULL OR expires_at>at_time))))
 END;
$$;
REVOKE ALL ON FUNCTION public.bulk_email_remaining_internal(public.email_capacity,timestamptz,numeric)
 FROM PUBLIC,anon,authenticated,service_role;

-- Project the same scoped rules and conservative rolling buckets as admit_email_intent_v1
-- and abuse_charge_v1. Recipient and payload checks still run for every enqueue.
CREATE OR REPLACE FUNCTION public.newsletter_policy_remaining_internal(p_actor uuid,p_unit bigint,p_org bigint)
RETURNS bigint LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH rules AS (
  SELECT r.*,CASE r.scope_kind WHEN 'actor' THEN p_actor::text WHEN 'unit' THEN p_unit::text
    WHEN 'organization' THEN p_org::text END scope_id
  FROM unnest(ARRAY['email.ordinary','email.actor','email.backlog']) budget
  CROSS JOIN LATERAL jsonb_populate_recordset(NULL::public.abuse_policy_rules,
    public.abuse_effective_rules_v1(budget,p_unit,p_org)->'rules') r
  WHERE r.scope_kind IN ('actor','unit','organization') AND r.kind IN ('rolling','occupancy')
 ), growth AS (
  SELECT coalesce((SELECT least(verified_orders,1000000000) FROM public.abuse_unit_evidence
    WHERE unit=p_unit AND measured_at>statement_timestamp()-interval '15 minutes'),0) AS n
 ), backlog AS (
  SELECT count(*) AS org_count,count(*) FILTER(WHERE unit=p_unit) AS unit_count
  FROM public.email_messages WHERE organization=p_org AND admission_class='ordinary'
    AND workflow_state IN ('pending','blocked','preparing','sending','retry_wait','unknown')
 )
 SELECT CASE WHEN count(*)=5 THEN min(least(r.hard_cap,r.base_limit+growth.n*r.growth_increment)-
   CASE WHEN r.kind='occupancy' THEN CASE WHEN r.scope_kind='unit' THEN backlog.unit_count ELSE backlog.org_count END
   ELSE (SELECT coalesce(sum(u.amount),0) FROM public.abuse_budget_usage u
     WHERE u.rule_key=r.rule_key AND u.scope_id=r.scope_id AND u.bucket_at>=
       to_timestamp(floor(extract(epoch FROM statement_timestamp())/r.bucket_seconds)*r.bucket_seconds)
       -make_interval(secs=>r.window_seconds)) END) ELSE 0 END
 FROM rules r CROSS JOIN growth CROSS JOIN backlog;
$$;
REVOKE ALL ON FUNCTION public.newsletter_policy_remaining_internal(uuid,bigint,bigint)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_remaining_internal(a public.newsletter_delivery_activation,p_actor uuid,p_unit bigint)
RETURNS integer LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH snapshot AS MATERIALIZED (SELECT clock_timestamp() AS t)
 SELECT CASE WHEN a.organization IS NULL OR cap.singleton IS NULL OR cap.paused OR cap.circuit_until>t
   OR cap.max_rate IS NULL OR cap.max_rate<=0 OR (cap.shared_account AND (cap.allocated_rate IS NULL OR cap.allocated_rate<=0))
   OR EXISTS(SELECT FROM public.email_messages WHERE organization=a.organization AND message_kind='newsletter'
     AND complained_at>t-interval '24 hours') THEN 0
 ELSE greatest(0,least(a.max_recipients,public.newsletter_policy_remaining_internal(p_actor,p_unit,a.organization),
   a.max_daily-(SELECT count(*) FROM public.newsletter_recipients r
     JOIN public.newsletter_runs rr ON rr.id=r.run_id JOIN public.newsletter_campaigns z ON z.id=r.campaign_id
     WHERE z.organization=a.organization AND rr.expires_at>t AND r.message_id IS NOT NULL),
   public.bulk_email_remaining_internal(cap,t,
   -- Runs expire in 24 hours. Never assume more than one newsletter start per second.
   floor(86400*least(1,cap.rate_factor*least(cap.max_rate*0.8,CASE WHEN cap.shared_account THEN cap.allocated_rate END)))
   )
 ))::integer END
 FROM snapshot LEFT JOIN public.email_capacity cap ON cap.singleton;
$$;
REVOKE ALL ON FUNCTION public.newsletter_remaining_internal(public.newsletter_delivery_activation,uuid,bigint)
 FROM PUBLIC,anon,authenticated,service_role;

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

 IF p_action IN ('history','status') THEN
  IF p_action='status' THEN
   SELECT * INTO b FROM public.buyer_email_batches z WHERE z.occasion=o.id AND z.organization=o.organization
    AND z.unit_id=o.unit AND (z.kind='notice' OR z.actor=p_actor) AND z.created_at>now()-interval '90 days'
    AND (z.id=(p_input->>'batchId')::uuid OR (request IS NOT NULL AND z.id=(
     SELECT r.batch_id FROM public.buyer_email_requests r
      WHERE r.actor=p_actor AND r.request_id=request AND r.occasion=o.id)));
   IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='buyer_email_not_found'; END IF;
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

-- SOURCE: newsletter/commands.sql
CREATE OR REPLACE FUNCTION public.newsletter_audience_internal(c public.newsletter_campaigns,p_identity jsonb)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH candidates AS (
  SELECT DISTINCT ON (contact.email_digest) x.order_id,encode(contact.email_digest,'hex') digest
  FROM public.form_newsletter_consents x CROSS JOIN LATERAL
   public.newsletter_contact_internal(x.order_id,c.form_ids,c.occasion,c.unit_id,p_identity) contact
  WHERE x.form_id=ANY(c.form_ids) AND x.unit_id=c.unit_id
  ORDER BY contact.email_digest,contact.consented_at DESC,x.order_id DESC
 )
 SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r.digest),'[]'::jsonb) FROM candidates r;
$$;
REVOKE ALL ON FUNCTION public.newsletter_audience_internal(public.newsletter_campaigns,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_campaign_summary_internal(c public.newsletter_campaigns)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',c.id,'title',c.title,'revision',c.revision,'state',c.state,
  'formIds',c.form_ids,'senderId',c.sender_id,'queuedAt',c.queued_at,
  'counts',coalesce((
   SELECT jsonb_object_agg(state,total) FROM (
    SELECT CASE WHEN r.message_id IS NOT NULL THEN coalesce(public.email_reporting_state(m),'unavailable')
     WHEN r.skipped_at IS NOT NULL THEN 'skipped' WHEN c.state='stopped' THEN 'cancelled'
     ELSE 'waiting' END state,count(*) total
    FROM public.newsletter_recipients r LEFT JOIN public.email_messages m ON m.message_id=r.message_id
    WHERE r.campaign_id=c.id AND NOT r.test
    GROUP BY 1
   ) counts
  ),'{}'::jsonb));
$$;
REVOKE ALL ON FUNCTION public.newsletter_campaign_summary_internal(public.newsletter_campaigns) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.enqueue_newsletter_recipient_internal(
 c public.newsletter_campaigns,run public.newsletter_runs,p_order bigint,p_email text,p_test boolean
) RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE r public.newsletter_recipients; queued jsonb;
BEGIN
 IF p_test THEN
  INSERT INTO public.newsletter_recipients(campaign_id,run_id,email_digest,test,request_id)
  VALUES(c.id,run.id,extensions.digest(lower(p_email),'sha256'),true,run.id) RETURNING * INTO r;
 ELSE
  UPDATE public.newsletter_recipients SET run_id=run.id
   WHERE campaign_id=c.id AND NOT test AND order_id=p_order AND email_digest=extensions.digest(lower(p_email),'sha256')
    AND message_id IS NULL AND skipped_at IS NULL RETURNING * INTO STRICT r;
  INSERT INTO public.newsletter_unsubscribe_tokens(token_digest,unit_id,email_digest)
  VALUES(extensions.digest(public.newsletter_token_internal(r.id),'sha256'),c.unit_id,r.email_digest);
 END IF;
 queued:=public.enqueue_email('newsletter',
   jsonb_build_object('organization',c.organization,'occasion',c.occasion,'unit',c.unit_id,'actor_id',run.actor),
   p_email,jsonb_build_object('newsletter_recipient',r.id),r.id::text,'NEWSLETTER',now(),run.expires_at);
 UPDATE public.newsletter_recipients SET message_id=(queued->>'message_id')::uuid WHERE id=r.id;
END $$;
REVOKE ALL ON FUNCTION public.enqueue_newsletter_recipient_internal(public.newsletter_campaigns,public.newsletter_runs,bigint,text,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- Caller holds the campaign row. Both admission paths take locks in campaign,
-- bulk order. A lost transaction leaves the frozen recipients ready for retry.
CREATE OR REPLACE FUNCTION public.advance_newsletter_internal(c public.newsletter_campaigns,p_first boolean)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE a public.newsletter_delivery_activation; original public.newsletter_runs; wave public.newsletter_runs;
 identity jsonb; live jsonb; slots integer; candidate record; detail text;
BEGIN
 IF c.state<>'queued' OR NOT pg_try_advisory_xact_lock(hashtextextended('buyer-email:capacity',0)) THEN RETURN; END IF;
 SELECT * INTO STRICT original FROM public.newsletter_runs WHERE id=c.confirm_id AND campaign_id=c.id AND actor=c.actor;
 SELECT * INTO a FROM public.newsletter_delivery_activation WHERE organization=c.organization;
 -- Missing activation is an operator pause. A new generation, revoked sender or
 -- loss of organizer authority must never silently change the approved sender.
 IF NOT FOUND THEN RETURN; END IF;
 live:=public.newsletter_render_snapshot_internal(c);
 IF NOT public.newsletter_authority_internal(c.actor,c.occasion) OR live IS NULL
    OR live->'organizerRevision' IS DISTINCT FROM original.render_context->'organizerRevision'
    OR live->'activationGeneration' IS DISTINCT FROM original.render_context->'activationGeneration'
    OR live->'senderVerifiedAt' IS DISTINCT FROM original.render_context->'senderVerifiedAt'
    OR live->'from' IS DISTINCT FROM original.render_context->'from' THEN
  UPDATE public.newsletter_campaigns SET state='stopped',next_batch_at=NULL WHERE id=c.id;
  RETURN;
 END IF;
 slots:=least(CASE WHEN p_first THEN 1000 ELSE 100 END,
   public.newsletter_remaining_internal(a,c.actor,c.unit_id));
 IF slots<=0 THEN RETURN; END IF;
 identity:=public.get_verified_unit_identity_internal(c.unit_id);
 IF p_first THEN wave:=original; END IF;
 FOR candidate IN
  WITH pending AS MATERIALIZED (
   SELECT id,order_id,email_digest FROM public.newsletter_recipients
   WHERE campaign_id=c.id AND NOT test AND message_id IS NULL AND skipped_at IS NULL
     AND retry_at<=statement_timestamp()
   ORDER BY retry_at,id LIMIT slots
  )
  SELECT r.id,r.order_id,contact.email FROM pending r
  LEFT JOIN LATERAL public.newsletter_contact_internal(r.order_id,c.form_ids,c.occasion,c.unit_id,identity) contact
    ON contact.email_digest=r.email_digest
 LOOP
  IF candidate.email IS NULL THEN
   UPDATE public.newsletter_recipients SET skipped_at=clock_timestamp() WHERE id=candidate.id;
   CONTINUE;
  END IF;
  IF wave.id IS NULL THEN
   INSERT INTO public.newsletter_runs(id,campaign_id,actor,sender_id,content,render_context,expires_at)
   VALUES(extensions.gen_random_uuid(),c.id,c.actor,original.sender_id,original.content,original.render_context,
     clock_timestamp()+interval '24 hours') RETURNING * INTO wave;
  END IF;
  BEGIN
   PERFORM public.enqueue_newsletter_recipient_internal(c,wave,candidate.order_id,candidate.email,false);
  EXCEPTION WHEN SQLSTATE 'PT429' THEN
   GET STACKED DIAGNOSTICS detail = PG_EXCEPTION_DETAIL;
   IF SQLERRM<>'abuse_limit_exceeded' OR coalesce(detail::jsonb->>'ruleKey','') NOT LIKE 'email.ordinary.recipient.%' THEN
    EXIT;
   END IF;
   -- An exhausted mailbox must not block other subscribers.
   UPDATE public.newsletter_recipients SET retry_at=clock_timestamp()+
    make_interval(secs=>greatest(60,(detail::jsonb->>'retryAfterSeconds')::int)) WHERE id=candidate.id;
  END;
 END LOOP;
 IF NOT p_first AND wave.id IS NOT NULL AND NOT EXISTS(
    SELECT FROM public.newsletter_recipients WHERE campaign_id=c.id AND run_id=wave.id) THEN
  DELETE FROM public.newsletter_runs WHERE id=wave.id;
 END IF;
 IF NOT EXISTS(SELECT FROM public.newsletter_recipients WHERE campaign_id=c.id AND NOT test
    AND message_id IS NULL AND skipped_at IS NULL) THEN
  UPDATE public.newsletter_campaigns SET next_batch_at=NULL WHERE id=c.id;
 END IF;
END $$;
REVOKE ALL ON FUNCTION public.advance_newsletter_internal(public.newsletter_campaigns,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- The existing minute recovery job is the clock, even with no due email.
-- SKIP LOCKED avoids waiting for confirmation, stop or another recovery.
CREATE OR REPLACE FUNCTION public.continue_newsletters_internal()
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE c public.newsletter_campaigns;
BEGIN
 SELECT * INTO c FROM public.newsletter_campaigns
 WHERE state='queued' AND next_batch_at<=statement_timestamp()
 ORDER BY next_batch_at,id LIMIT 1 FOR UPDATE SKIP LOCKED;
 IF NOT FOUND THEN RETURN; END IF;
 UPDATE public.newsletter_campaigns SET next_batch_at=clock_timestamp()+interval '30 seconds' WHERE id=c.id;
 BEGIN
  PERFORM public.advance_newsletter_internal(c,false);
 EXCEPTION WHEN OTHERS THEN
  UPDATE public.newsletter_campaigns SET next_batch_at=clock_timestamp()+interval '5 minutes' WHERE id=c.id;
  -- Isolate a broken campaign from transactional email recovery, without PII.
  RAISE WARNING 'newsletter continuation failed campaign=% sqlstate=%',c.id,SQLSTATE;
 END;
END $$;
REVOKE ALL ON FUNCTION public.continue_newsletters_internal() FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_command(p_actor uuid,p_occasion bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o public.occasions; c public.newsletter_campaigns; a public.newsletter_delivery_activation;
 v_campaign_id uuid; command_id uuid; forms bigint[]; sender uuid; recipient text; audience jsonb;
 render_context jsonb; identity jsonb; binding text; v_title text; run public.newsletter_runs;
 remaining integer;
BEGIN
 PERFORM public.require_service_role();
 IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' OR octet_length(p_input::text)>90000 THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
 END IF;
 SELECT * INTO o FROM public.occasions WHERE id=p_occasion FOR SHARE;
 IF NOT FOUND OR NOT public.newsletter_authority_internal(p_actor,o.id) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_forbidden';
 END IF;
 PERFORM 1 FROM public.units WHERE public.units.id=o.unit FOR SHARE;
 PERFORM 1 FROM public.unit_users WHERE unit=o.unit AND "user"=p_actor FOR SHARE;
 PERFORM 1 FROM public.occasion_users WHERE occasion=o.id AND "user"=p_actor FOR SHARE;
 PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=o.unit FOR SHARE;
 IF NOT public.newsletter_authority_internal(p_actor,o.id) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_forbidden';
 END IF;
 identity:=public.get_verified_unit_identity_internal(o.unit);
 SELECT * INTO a FROM public.newsletter_delivery_activation WHERE organization=o.organization FOR SHARE;
 IF p_action='list' THEN
  RETURN jsonb_build_object('available',a.organization IS NOT NULL AND identity IS NOT NULL AND public.newsletter_collection_enabled_internal(o.features),
   'verified',identity IS NOT NULL,'maxRecipients',public.newsletter_remaining_internal(a,p_actor,o.unit),'defaultFrom',a.default_from,
   'forms',coalesce((SELECT jsonb_agg(jsonb_build_object('id',f.id,'title',f.title) ORDER BY f.id) FROM public.forms f
    WHERE f.occasion=o.id AND public.normalize_form_metadata_internal(f.data)#>'{newsletter,enabled}'='true'::jsonb),'[]'),
   'campaigns',coalesce((SELECT jsonb_agg(public.newsletter_campaign_summary_internal(camp) ORDER BY camp.created_at DESC) FROM
    (SELECT * FROM public.newsletter_campaigns z WHERE z.occasion=o.id AND z.organization=o.organization
     AND z.unit_id=o.unit ORDER BY z.created_at DESC LIMIT 50) camp),'[]'),
   'senders',coalesce((SELECT jsonb_agg(jsonb_build_object('id',d.id,'address',d.address,'verified',true) ORDER BY d.address)
    FROM public.organizer_email_senders d WHERE d.unit_id=o.unit AND d.disabled_at IS NULL
      AND d.verified_at IS NOT NULL AND d.allow_newsletter),'[]'));
 END IF;
 v_campaign_id:=(p_input->>'campaignId')::uuid;
 IF v_campaign_id IS NULL THEN RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_campaign'; END IF;
 SELECT * INTO c FROM public.newsletter_campaigns z WHERE z.id=v_campaign_id
   AND z.occasion=o.id AND z.organization=o.organization AND z.unit_id=o.unit FOR UPDATE;
 IF p_action='get' OR p_action='stop' THEN
  IF c.id IS NULL THEN RAISE SQLSTATE 'PT404' USING MESSAGE='newsletter_campaign_missing'; END IF;
  IF p_action='stop' AND c.state<>'stopped' THEN
   UPDATE public.newsletter_campaigns z SET state='stopped',next_batch_at=NULL WHERE z.id=c.id RETURNING * INTO c;
  END IF;
  RETURN public.newsletter_campaign_summary_internal(c)||CASE WHEN p_action='get'
    THEN jsonb_build_object('content',c.content) ELSE '{}'::jsonb END;
 END IF;
 IF identity IS NULL OR NOT public.newsletter_collection_enabled_internal(o.features) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_unavailable';
 END IF;
 IF p_action='save' THEN
  v_title:=btrim(p_input->>'title');
  sender:=(p_input->>'senderId')::uuid;
  SELECT array_agg(DISTINCT value::bigint ORDER BY value::bigint) INTO forms
   FROM jsonb_array_elements_text(p_input->'formIds') x(value);
  IF v_title IS NULL OR length(v_title) NOT BETWEEN 1 AND 160 OR coalesce(cardinality(forms),0) NOT BETWEEN 1 AND 30
   OR EXISTS(SELECT 1 FROM unnest(forms) f(id) WHERE NOT EXISTS(SELECT 1 FROM public.forms z WHERE z.id=f.id AND z.occasion=o.id))
   OR (sender IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.organizer_email_senders d
      WHERE d.id=sender AND d.unit_id=o.unit AND d.verified_at IS NOT NULL AND d.disabled_at IS NULL AND d.allow_newsletter))
   OR p_input->>'contentHash' IS NULL OR p_input->>'contentHash' !~ '^[0-9a-f]{64}$'
   OR jsonb_typeof(p_input->'content') IS DISTINCT FROM 'object' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_draft';
  END IF;
  IF c.id IS NULL THEN
   IF coalesce((p_input->>'revision')::int,0)<>0 THEN RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_draft'; END IF;
   INSERT INTO public.newsletter_campaigns(id,occasion,organization,unit_id,actor,title,form_ids,sender_id,content_hash,content)
   VALUES(v_campaign_id,o.id,o.organization,o.unit,p_actor,v_title,forms,sender,p_input->>'contentHash',p_input->'content')
   ON CONFLICT DO NOTHING RETURNING * INTO c;
   IF c.id IS NULL THEN RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_draft'; END IF;
  ELSIF c.state<>'draft' OR c.revision IS DISTINCT FROM (p_input->>'revision')::int THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_draft';
  ELSE
   UPDATE public.newsletter_campaigns z SET title=v_title,form_ids=forms,sender_id=sender,
    content_hash=p_input->>'contentHash',content=p_input->'content',revision=c.revision+1,
    preview_hash=NULL,previewed_at=NULL WHERE z.id=c.id RETURNING * INTO c;
  END IF;
  RETURN public.newsletter_campaign_summary_internal(c);
 END IF;
 IF c.id IS NULL THEN RAISE SQLSTATE 'PT404' USING MESSAGE='newsletter_campaign_missing'; END IF;
 command_id:=(p_input->>'requestId')::uuid;
 IF p_action='confirm' AND c.confirm_id=command_id AND c.actor=p_actor THEN
  RETURN public.newsletter_campaign_summary_internal(c);
 END IF;
 IF p_action='test' AND EXISTS(SELECT 1 FROM public.newsletter_runs r
   WHERE r.id=command_id AND r.actor=p_actor AND r.campaign_id=c.id) THEN RETURN public.newsletter_campaign_summary_internal(c); END IF;
 IF c.state<>'draft' OR c.revision IS DISTINCT FROM (p_input->>'revision')::int THEN
  RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_draft';
 END IF;
 render_context:=public.newsletter_render_snapshot_internal(c);
 IF render_context IS NULL THEN RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_delivery_disabled'; END IF;
 IF p_action IN ('preview','confirm') THEN
  audience:=public.newsletter_audience_internal(c,identity);
  binding:=encode(extensions.digest(jsonb_build_array(p_actor,c.revision,c.content_hash,c.form_ids,
    c.sender_id,render_context,audience)::text,'sha256'),'hex');
  IF p_action='preview' THEN
   UPDATE public.newsletter_campaigns z SET preview_hash=binding,previewed_at=clock_timestamp() WHERE z.id=c.id;
   RETURN public.newsletter_campaign_summary_internal(c)||jsonb_build_object(
    'maxRecipients',public.newsletter_remaining_internal(a,p_actor,o.unit),'count',jsonb_array_length(audience),'previewKey',binding,'content',c.content,'context',render_context,
    'testAvailable',public.buyer_email_test_address_internal(p_actor,c.organization) IS NOT NULL);
  END IF;
  IF command_id IS NULL OR binding IS DISTINCT FROM p_input->>'previewKey' OR c.preview_hash IS DISTINCT FROM binding
   OR c.previewed_at IS NULL OR c.previewed_at<clock_timestamp()-interval '10 minutes'
   OR jsonb_array_length(audience)=0 OR jsonb_array_length(audience) IS DISTINCT FROM (p_input->>'confirmedCount')::int THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_preview';
  END IF;
 ELSIF p_action='test' THEN
  recipient:=public.buyer_email_test_address_internal(p_actor,c.organization);
  IF recipient IS NULL OR command_id IS NULL THEN RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_test_address_unverified'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('buyer-email:capacity',0));
  remaining:=public.newsletter_remaining_internal(a,p_actor,o.unit);
  IF coalesce(remaining,0)<1 OR (SELECT count(*) FROM public.newsletter_recipients r
   JOIN public.newsletter_runs rr ON rr.id=r.run_id WHERE rr.actor=p_actor AND r.test AND rr.expires_at>now())>=3 THEN
   RAISE SQLSTATE 'PT429' USING MESSAGE='newsletter_send_budget';
  END IF;
 ELSE RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_action';
 END IF;
 INSERT INTO public.newsletter_runs(id,campaign_id,actor,sender_id,content,render_context,expires_at)
 VALUES(command_id,c.id,p_actor,c.sender_id,c.content,render_context,clock_timestamp()+interval '24 hours')
 RETURNING * INTO run;
 IF p_action='test' THEN
  PERFORM public.enqueue_newsletter_recipient_internal(c,run,NULL,recipient,true);
 ELSE
  UPDATE public.newsletter_campaigns z SET state='queued',queued_at=clock_timestamp(),confirm_id=command_id,
   actor=p_actor,next_batch_at=clock_timestamp() WHERE z.id=c.id RETURNING * INTO c;
  INSERT INTO public.newsletter_recipients(campaign_id,run_id,order_id,email_digest)
   SELECT c.id,run.id,x.order_id,decode(x.digest,'hex') FROM jsonb_to_recordset(audience) AS x(order_id bigint,digest text);
  PERFORM public.advance_newsletter_internal(c,true);
  SELECT * INTO STRICT c FROM public.newsletter_campaigns z WHERE z.id=v_campaign_id;
 END IF;
 RETURN public.newsletter_campaign_summary_internal(c);
END $$;
REVOKE ALL ON FUNCTION public.newsletter_command(uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.newsletter_command(uuid,bigint,text,jsonb) TO service_role;

-- SOURCE: emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.recover_email_delivery() RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 -- Admit a bounded batch before taking the global worker gate.
 PERFORM public.continue_newsletters_internal();
 PERFORM 1 FROM public.email_capacity FOR UPDATE;
 PERFORM public.recover_email_leases();
 UPDATE public.email_messages SET workflow_state='expired',lease_token=NULL,lease_until=NULL
 WHERE expires_at<now() AND workflow_state IN ('pending','retry_wait','blocked','preparing');
 -- Erase sensitive body after terminal state/expiry; retain correlation and dedupe tombstones.
 UPDATE public.email_messages SET prepared=NULL,data=data-'ciphertext'
 WHERE message_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue','deletion_confirm','deletion_complete','sale_opening_opened','newsletter')
 AND (workflow_state IN ('accepted','dead','cancelled','suppressed','expired') OR expires_at<now()) AND prepared IS NOT NULL;
 UPDATE public.email_messages SET prepared=NULL,data=jsonb_build_object('command_id',data->'command_id')
 WHERE created_at<now()-interval '30 days' AND workflow_state IN ('accepted','dead','cancelled','suppressed','expired') AND prepared IS NOT NULL;
 PERFORM public.notification_center_prepared_invalidate(e.id) FROM public.email_messages m JOIN public.notification_center_events e
  ON e.organization=m.organization AND e.kind='email_problem' AND e.data->>'messageId'=m.message_id::text
  WHERE m.message_kind='sale_opening_opened' AND m.expires_at<now()-interval '30 days' AND m.workflow_state NOT IN ('sending','unknown') AND m.recipient IS NOT NULL;
 UPDATE public.email_messages SET recipient=NULL,prepared=NULL,data='{}'
 WHERE message_kind IN ('sale_opening_opened','newsletter') AND expires_at<now()-interval '30 days'
 AND workflow_state NOT IN ('sending','unknown');
 UPDATE public.newsletter_runs run SET content='{}',render_context='{}'
 WHERE run.expires_at<now()-interval '30 days'
   AND run.content<>'{}'::jsonb
   AND NOT EXISTS(SELECT FROM public.newsletter_campaigns c WHERE c.id=run.campaign_id
     AND c.confirm_id=run.id AND c.state='queued' AND c.next_batch_at IS NOT NULL)
   AND NOT EXISTS(SELECT 1 FROM public.newsletter_recipients r JOIN public.email_messages m ON m.message_id=r.message_id
     WHERE r.run_id=run.id AND m.workflow_state IN ('pending','retry_wait','blocked','preparing','sending','unknown'));
 PERFORM public.maintain_buyer_email_internal();
 DELETE FROM public.email_confirmation_receipts WHERE expires_at<now();
 DELETE FROM public.email_delivery_events WHERE received_at<now()-interval '90 days';
 PERFORM public.apply_email_post_actions();
 PERFORM public.reconcile_email_events();
 PERFORM public.wake_email_worker();
END $$;
