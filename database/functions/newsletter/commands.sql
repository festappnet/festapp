CREATE OR REPLACE FUNCTION public.newsletter_audience_internal(c public.newsletter_campaigns,p_identity jsonb)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH sources AS (
  SELECT x.order_id,NULL::uuid external_id,contact.email,contact.email_digest,contact.consented_at
  FROM public.form_newsletter_consents x CROSS JOIN LATERAL
   public.newsletter_contact_internal(x.order_id,c.form_ids,c.occasion,c.unit_id,p_identity) contact
  WHERE x.form_id=ANY(c.form_ids) AND x.unit_id=c.unit_id
  UNION ALL
  SELECT NULL,e.id,e.email,e.email_digest,e.consented_at
  FROM public.newsletter_external_eligible_internal(c.unit_id,p_identity) e WHERE c.include_external
 ), candidates AS (
  SELECT DISTINCT ON (email_digest) order_id,external_id,email AS address,encode(email_digest,'hex') digest
  FROM sources ORDER BY email_digest,consented_at DESC,order_id DESC NULLS LAST
 )
 SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY lower(r.address),r.digest),'[]'::jsonb) FROM candidates r;
$$;
REVOKE ALL ON FUNCTION public.newsletter_audience_internal(public.newsletter_campaigns,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- A provider attempt already in flight cannot be recalled. The caller of
-- stop retains the campaign lock also used by the send/admission fences.
CREATE OR REPLACE FUNCTION public.newsletter_campaign_can_stop_internal(c public.newsletter_campaigns)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT c.state='queued' AND EXISTS (
  SELECT FROM public.newsletter_recipients r
  LEFT JOIN public.email_messages m ON m.message_id=r.message_id AND m.message_kind='newsletter'
   AND m.organization=c.organization AND m.occasion IS NOT DISTINCT FROM c.occasion AND m.unit=c.unit_id
  WHERE r.campaign_id=c.id AND NOT r.test
   AND ((r.message_id IS NULL AND r.skipped_at IS NULL)
    OR m.workflow_state IN ('pending','retry_wait','preparing','blocked'))
 );
$$;
REVOKE ALL ON FUNCTION public.newsletter_campaign_can_stop_internal(public.newsletter_campaigns)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_campaign_summary_internal(c public.newsletter_campaigns)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',c.id,'title',c.title,'revision',c.revision,'state',c.state,
  'formIds',c.form_ids,'includeExternal',c.include_external,'senderId',c.sender_id,'queuedAt',c.queued_at,
  'canStop',public.newsletter_campaign_can_stop_internal(c))||(
   SELECT jsonb_build_object('counts',coalesce(jsonb_object_agg(state,total),'{}'::jsonb),
    'deliveredCount',coalesce(sum(delivered),0))
   FROM (
    SELECT public.newsletter_recipient_state_internal(c,r,m) state,count(*) total,
     count(m.delivered_at) delivered
    FROM public.newsletter_recipients r LEFT JOIN public.email_messages m
     ON m.message_id=r.message_id AND m.message_kind='newsletter' AND m.organization=c.organization
      AND m.occasion IS NOT DISTINCT FROM c.occasion AND m.unit=c.unit_id
    WHERE r.campaign_id=c.id AND NOT r.test
    GROUP BY 1
   ) counts
  );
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
   WHERE campaign_id=c.id AND NOT test AND order_id IS NOT DISTINCT FROM p_order AND email_digest=extensions.digest(lower(p_email),'sha256')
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
 IF NOT public.newsletter_campaign_authority_internal(c.actor,c,true) OR live IS NULL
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
   SELECT id,order_id,external_id,email_digest FROM public.newsletter_recipients
   WHERE campaign_id=c.id AND NOT test AND message_id IS NULL AND skipped_at IS NULL
     AND retry_at<=statement_timestamp()
   ORDER BY retry_at,id LIMIT slots
  )
  SELECT r.id,r.order_id,contact.email FROM pending r
  LEFT JOIN LATERAL public.newsletter_frozen_contact_internal(c,identity,r.order_id,r.external_id) contact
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

CREATE OR REPLACE FUNCTION public.newsletter_check_images_internal(
 p_occasion bigint,p_unit bigint,p_campaign_occasion bigint,p_images jsonb
) RETURNS void LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
BEGIN
 IF p_images IS NULL THEN RETURN; END IF;
 IF jsonb_typeof(p_images) IS DISTINCT FROM 'array' THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_image';
 END IF;
 IF jsonb_array_length(p_images)>3 OR EXISTS (
  SELECT FROM jsonb_array_elements_text(p_images) image(url)
  WHERE NOT EXISTS (SELECT FROM public.images i WHERE i.link=image.url AND
   ((p_occasion IS NOT NULL AND i.occasion=p_occasion) OR (p_occasion IS NULL AND
    ((i.unit=p_unit AND i.occasion IS NULL) OR i.occasion=p_campaign_occasion))))
 ) THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_image';
 END IF;
END $$;
REVOKE ALL ON FUNCTION public.newsletter_check_images_internal(bigint,bigint,bigint,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_command_internal(p_actor uuid,p_occasion bigint,p_unit bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE o public.occasions; u public.units; c public.newsletter_campaigns; a public.newsletter_delivery_activation;
 v_campaign_id uuid; command_id uuid; forms bigint[]; use_external boolean; sender uuid; recipient text; audience jsonb;
 render_context jsonb; identity jsonb; binding text; v_title text; run public.newsletter_runs;
 remaining integer; preferred_sender uuid; mask bytea; audience_count integer; confirmation_key text;
 v_form bigint; v_offset integer; v_search text; v_cursor public.newsletter_campaigns; test_availability jsonb;
BEGIN
 PERFORM public.require_service_role();
 IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' OR
    octet_length(p_input::text)>(CASE WHEN p_action='saveContacts' THEN 512000 WHEN p_action='importContacts' THEN 256000 ELSE 90000 END) THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
 END IF;
 IF (p_occasion IS NULL)=(p_unit IS NULL) THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
 END IF;
 IF p_occasion IS NOT NULL THEN
  SELECT * INTO o FROM public.occasions WHERE id=p_occasion FOR SHARE;
  IF NOT FOUND OR NOT public.newsletter_authority_internal(p_actor,o.id) THEN
   RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_forbidden';
  END IF;
  PERFORM 1 FROM public.occasion_users WHERE occasion=o.id AND "user"=p_actor FOR SHARE;
 END IF;
 SELECT * INTO u FROM public.units WHERE id=coalesce(p_unit,o.unit) FOR SHARE;
 IF NOT FOUND OR (o.id IS NOT NULL AND u.organization<>o.organization) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_forbidden';
 END IF;
 PERFORM 1 FROM public.unit_users WHERE unit=u.id AND "user"=p_actor FOR SHARE;
 PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=u.id FOR SHARE;
 IF NOT public.newsletter_unit_authority_internal(p_actor,u.id)
  OR (o.id IS NOT NULL AND NOT public.newsletter_authority_internal(p_actor,o.id)) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_forbidden';
 END IF;
 identity:=public.get_verified_unit_identity_internal(u.id);
 SELECT * INTO a FROM public.newsletter_delivery_activation WHERE organization=u.organization FOR SHARE;
 IF a.mail_workspace_only AND p_input->>'workspace' IS DISTINCT FROM 'mail' THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_moved';
 END IF;
 IF p_action IN ('contacts','exportContacts','saveContacts','importContacts','updateContactNames','removeContact') THEN
  IF identity IS NULL OR (o.id IS NOT NULL AND NOT public.newsletter_collection_enabled_internal(o.features)) THEN
   RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_unavailable';
  END IF;
  IF p_action='contacts' AND p_input?'formId' THEN
   v_form:=(p_input->>'formId')::bigint;
   v_offset:=coalesce((p_input->>'offset')::integer,0);
   v_search:=lower(btrim(coalesce(p_input->>'search','')));
   IF v_form IS NULL OR v_offset<0 OR length(v_search)>254 THEN
    RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
   END IF;
   IF NOT public.newsletter_source_allowed_internal(p_actor,u.id,u.organization,o.id,v_form,true) THEN
    RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_forbidden';
   END IF;
   RETURN (WITH matches AS MATERIALIZED (
    SELECT DISTINCT ON (contact.email_digest) proof.order_id,contact.email,contact.consented_at
    FROM public.form_newsletter_consents proof
    CROSS JOIN LATERAL public.newsletter_contact_internal(proof.order_id,ARRAY[v_form],o.id,u.id,identity) contact
    WHERE proof.form_id=v_form AND proof.unit_id=u.id AND strpos(lower(contact.email),v_search)>0
    ORDER BY contact.email_digest,contact.consented_at DESC,proof.order_id DESC
   ) SELECT jsonb_build_object('total',(SELECT count(*) FROM matches),'contacts',
     coalesce(jsonb_agg(jsonb_build_object('id',order_id::text,'email',email,'consentedAt',consented_at)
      ORDER BY lower(email),order_id),'[]'::jsonb))
     FROM (SELECT * FROM matches ORDER BY lower(email),order_id LIMIT 100 OFFSET v_offset) page);
  ELSIF p_action='saveContacts' THEN
   RETURN public.newsletter_save_contacts_internal(p_actor,u.id,identity,p_input);
  ELSIF p_action IN ('contacts','exportContacts') THEN
   IF p_input?'organizerRevision' AND p_input->>'organizerRevision' IS DISTINCT FROM identity->>'revision' THEN
    RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_contacts_changed';
   END IF;
   RETURN public.newsletter_external_command_internal(p_actor,u.id,identity,p_action,p_input)
     ||jsonb_build_object('organizerRevision',(identity->>'revision')::bigint);
  END IF;
  RETURN public.newsletter_external_command_internal(p_actor,u.id,identity,p_action,p_input);
 END IF;
 IF p_action='list' OR (p_action='save' AND NOT p_input?'senderId') THEN
  SELECT d.id INTO preferred_sender FROM public.organizer_email_senders d
   LEFT JOIN public.organizer_email_sender_defaults prefs ON prefs.unit_id=d.unit_id
   WHERE d.unit_id=u.id AND d.disabled_at IS NULL AND d.verified_at IS NOT NULL AND d.allow_newsletter
   ORDER BY (prefs.order_sender_id=d.id) DESC NULLS LAST,d.address,d.id LIMIT 1;
 END IF;
 IF p_action='list' THEN
  RETURN jsonb_build_object('available',a.organization IS NOT NULL AND identity IS NOT NULL AND (o.id IS NULL OR public.newsletter_collection_enabled_internal(o.features)),
   'livePreviewAvailable',true,
   'compositionKinds',CASE WHEN public.email_composition_enabled_internal(u.organization) AND identity IS NOT NULL
      AND a.organization IS NOT NULL THEN '["invitation","information"]'::jsonb ELSE '[]'::jsonb END,
   'compositionTargets',CASE WHEN public.email_composition_enabled_internal(u.organization) AND identity IS NOT NULL
      AND a.organization IS NOT NULL THEN coalesce((
      SELECT jsonb_agg(public.email_composition_event_internal(ev)||
       jsonb_build_object('kind',t.kind,'title',t.title,'url',t.url) ORDER BY ev.start_time DESC,ev.id,t.kind,t.url)
      FROM public.email_composition_targets_internal(p_actor,u.id,u.organization,o.id) t
      JOIN public.occasions ev ON ev.id=t.occasion_id),'[]'::jsonb) ELSE '[]'::jsonb END,
   'preferredSenderId',preferred_sender,'verified',identity IS NOT NULL,'maxRecipients',public.newsletter_remaining_internal(a,p_actor,u.id),'defaultFrom',a.default_from,
   'externalCount',CASE WHEN identity IS NOT NULL AND (o.id IS NULL OR public.newsletter_collection_enabled_internal(o.features))
     THEN (SELECT count(*) FROM public.newsletter_external_eligible_internal(u.id,identity)) ELSE 0 END,
   'forms',coalesce((SELECT jsonb_agg(jsonb_build_object('id',f.id,'title',f.title,
      'occasionId',source.id,'occasionTitle',source.title) ORDER BY source.start_time DESC,f.id) FROM public.forms f
    JOIN public.occasions source ON source.id=f.occasion
    WHERE source.unit=u.id AND source.organization=u.organization AND (o.id IS NULL OR source.id=o.id)
      AND public.newsletter_source_allowed_internal(p_actor,u.id,u.organization,o.id,f.id,true)),'[]'),
   'campaigns',coalesce((SELECT jsonb_agg(public.newsletter_campaign_summary_internal(camp) ORDER BY camp.created_at DESC) FROM
    (SELECT * FROM public.newsletter_campaigns z WHERE z.unit_id=u.id AND z.organization=u.organization
      AND (o.id IS NULL OR z.occasion=o.id)
      AND public.newsletter_campaign_authority_internal(p_actor,z,false)
      ORDER BY z.created_at DESC LIMIT 50) camp),'[]'),
   'senders',coalesce((SELECT jsonb_agg(jsonb_build_object('id',d.id,'address',d.address,'verified',true) ORDER BY d.address)
    FROM public.organizer_email_senders d WHERE d.unit_id=u.id AND d.disabled_at IS NULL
      AND d.verified_at IS NOT NULL AND d.allow_newsletter),'[]'));
 END IF;
 IF p_action='history' THEN
  v_search:=lower(btrim(coalesce(p_input->>'search','')));
  IF length(v_search)>254 THEN RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input'; END IF;
  IF p_input?'afterId' THEN
   SELECT * INTO v_cursor FROM public.newsletter_campaigns z WHERE z.id=(p_input->>'afterId')::uuid
    AND z.unit_id=u.id AND z.organization=u.organization AND (o.id IS NULL OR z.occasion=o.id)
    AND z.queued_at IS NOT NULL AND public.newsletter_campaign_authority_internal(p_actor,z,false);
   IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='newsletter_campaign_missing'; END IF;
  END IF;
  RETURN (WITH matching AS MATERIALIZED (
   SELECT z.* FROM public.newsletter_campaigns z
   WHERE z.unit_id=u.id AND z.organization=u.organization AND (o.id IS NULL OR z.occasion=o.id)
    AND z.queued_at IS NOT NULL AND z.state<>'draft' AND strpos(lower(z.title),v_search)>0
    AND (v_cursor.id IS NULL OR (z.queued_at,z.id)<(v_cursor.queued_at,v_cursor.id))
    AND public.newsletter_campaign_authority_internal(p_actor,z,false)
   ORDER BY z.queued_at DESC,z.id DESC LIMIT 26
  ), page AS (SELECT * FROM matching ORDER BY queued_at DESC,id DESC LIMIT 25)
  SELECT jsonb_build_object(
   'campaigns',coalesce(jsonb_agg(public.newsletter_campaign_summary_internal(page) ORDER BY queued_at DESC,id DESC),'[]'::jsonb),
   'next',CASE WHEN (SELECT count(*) FROM matching)>25 THEN (SELECT id FROM page ORDER BY queued_at,id LIMIT 1) END)
  FROM page);
 END IF;
 v_campaign_id:=(p_input->>'campaignId')::uuid;
 IF v_campaign_id IS NULL THEN RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_campaign'; END IF;
 IF p_action='renderDraft' THEN
  IF identity IS NULL OR (o.id IS NOT NULL AND NOT public.newsletter_collection_enabled_internal(o.features)) THEN
   RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_unavailable';
  END IF;
  SELECT * INTO c FROM public.newsletter_campaigns z WHERE z.id=v_campaign_id
    AND (o.id IS NULL OR z.occasion=o.id) AND z.organization=u.organization AND z.unit_id=u.id
    AND public.newsletter_campaign_authority_internal(p_actor,z,false);
  IF c.id IS NULL THEN
   c.unit_id:=u.id;
   c.organization:=u.organization;
   c.occasion:=o.id;
  END IF;
  IF p_input?'compositionKind' AND NOT public.email_composition_enabled_internal(u.organization) THEN
   RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_composition_unavailable';
  END IF;
  PERFORM public.check_newsletter_composition_internal(p_actor,u.id,u.organization,o.id,p_input->'compositionTarget');
  PERFORM public.newsletter_check_images_internal(o.id,u.id,c.occasion,p_input->'imageUrls');
  c.sender_id:=(p_input->>'senderId')::uuid;
  -- Selected sources contribute public privacy notices only. No audience,
  -- campaign revision or send authorization is created by a live preview.
  c.form_ids:=ARRAY(
   SELECT value::bigint FROM jsonb_array_elements_text(coalesce(p_input->'formIds','[]')) AS f(value)
   WHERE public.newsletter_source_allowed_internal(p_actor,u.id,u.organization,o.id,value::bigint,true)
  );
  render_context:=public.newsletter_render_snapshot_internal(c);
  IF render_context IS NULL THEN RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_delivery_disabled'; END IF;
  RETURN jsonb_build_object('context',render_context,
    'compositionEnabled',public.email_composition_enabled_internal(u.organization));
 END IF;
 IF p_action IN ('status','deliveryPage','deliveryDetail') THEN
  SELECT * INTO c FROM public.newsletter_campaigns z WHERE z.id=v_campaign_id
   AND (o.id IS NULL OR z.occasion=o.id) AND z.organization=u.organization AND z.unit_id=u.id
   AND public.newsletter_campaign_authority_internal(p_actor,z,false);
  IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='newsletter_campaign_missing'; END IF;
  IF p_action='deliveryPage' THEN
   RETURN public.newsletter_delivery_page_internal(c,identity,p_input);
  ELSIF p_action='deliveryDetail' THEN
   RETURN public.newsletter_delivery_detail_internal(c,(p_input->>'recipientId')::uuid);
  END IF;
  RETURN public.newsletter_campaign_summary_internal(c)||jsonb_build_object('testState',(
   SELECT coalesce(public.email_reporting_state(m),'unavailable')
   FROM public.newsletter_recipients r JOIN public.newsletter_runs rr ON rr.id=r.run_id
   LEFT JOIN public.email_messages m ON m.message_id=r.message_id
   WHERE r.campaign_id=c.id AND r.test AND rr.actor=p_actor
   ORDER BY rr.expires_at DESC,rr.id DESC LIMIT 1
  ),'testAvailability',CASE WHEN c.state='draft' THEN public.newsletter_test_availability_internal(
    p_actor,public.buyer_email_test_address_internal(p_actor,c.organization) IS NOT NULL,
    public.newsletter_remaining_internal(a,p_actor,u.id)) END);
 END IF;
 SELECT * INTO c FROM public.newsletter_campaigns z WHERE z.id=v_campaign_id
   AND (o.id IS NULL OR z.occasion=o.id) AND z.organization=u.organization AND z.unit_id=u.id
   AND public.newsletter_campaign_authority_internal(p_actor,z,false) FOR UPDATE;
 IF p_action='deleteDraft' THEN
  IF c.id IS NULL THEN RAISE SQLSTATE 'PT404' USING MESSAGE='newsletter_campaign_missing'; END IF;
  IF c.state<>'draft' OR c.revision IS DISTINCT FROM (p_input->>'revision')::int THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_draft';
  END IF;
  IF EXISTS(
   SELECT FROM public.newsletter_recipients r JOIN public.email_messages m ON m.message_id=r.message_id
   WHERE r.campaign_id=c.id AND r.test AND m.message_kind='newsletter' AND m.workflow_state='sending'
  ) THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_test_in_progress';
  END IF;
  DELETE FROM public.newsletter_campaigns WHERE id=c.id;
  RETURN jsonb_build_object('deleted',true);
 END IF;
 IF p_action='get' OR p_action='stop' THEN
  IF c.id IS NULL THEN RAISE SQLSTATE 'PT404' USING MESSAGE='newsletter_campaign_missing'; END IF;
  IF p_action='stop' AND public.newsletter_campaign_can_stop_internal(c) THEN
   UPDATE public.newsletter_campaigns z SET state='stopped',next_batch_at=NULL WHERE z.id=c.id RETURNING * INTO c;
  END IF;
  RETURN public.newsletter_campaign_summary_internal(c)||CASE WHEN p_action='get'
    THEN jsonb_build_object('content',c.content) ELSE '{}'::jsonb END;
 END IF;
 IF identity IS NULL OR (o.id IS NOT NULL AND NOT public.newsletter_collection_enabled_internal(o.features)) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_unavailable';
 END IF;
 IF p_action='save' THEN
  PERFORM public.check_newsletter_composition_internal(p_actor,u.id,u.organization,o.id,p_input->'compositionTarget');
  PERFORM public.newsletter_check_images_internal(o.id,u.id,c.occasion,p_input->'imageUrls');
  v_title:=btrim(p_input->>'title');
  -- Explicit null means the platform sender. Omitting the field on an edit
  -- must preserve the original choice, including an older platform draft.
  sender:=CASE WHEN p_input?'senderId' THEN (p_input->>'senderId')::uuid
    WHEN c.id IS NULL THEN preferred_sender ELSE c.sender_id END;
  IF jsonb_typeof(p_input->'formIds') IS DISTINCT FROM 'array'
    OR (p_input?'includeExternal' AND jsonb_typeof(p_input->'includeExternal')<>'boolean') THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_draft';
  END IF;
  -- Older clients omit the external source when editing a mixed campaign.
  use_external:=coalesce((p_input->>'includeExternal')::boolean,c.include_external,false);
  SELECT coalesce(array_agg(DISTINCT value::bigint ORDER BY value::bigint),'{}'::bigint[]) INTO forms
   FROM jsonb_array_elements_text(p_input->'formIds') x(value);
  IF v_title IS NULL OR length(v_title) NOT BETWEEN 1 AND 160 OR cardinality(forms)>30
   OR (cardinality(forms)=0 AND NOT use_external)
   OR EXISTS(SELECT FROM unnest(forms) f(id) WHERE
    NOT public.newsletter_source_allowed_internal(p_actor,u.id,u.organization,coalesce(c.occasion,o.id),f.id,true))
   OR (sender IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.organizer_email_senders d
      WHERE d.id=sender AND d.unit_id=u.id AND d.verified_at IS NOT NULL AND d.disabled_at IS NULL AND d.allow_newsletter))
   OR p_input->>'contentHash' IS NULL OR p_input->>'contentHash' !~ '^[0-9a-f]{64}$'
   OR jsonb_typeof(p_input->'content') IS DISTINCT FROM 'object' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_draft';
  END IF;
  IF c.id IS NULL THEN
   IF coalesce((p_input->>'revision')::int,0)<>0 THEN RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_draft'; END IF;
   INSERT INTO public.newsletter_campaigns(id,occasion,organization,unit_id,actor,title,form_ids,include_external,sender_id,content_hash,content)
   VALUES(v_campaign_id,o.id,u.organization,u.id,p_actor,v_title,forms,use_external,sender,p_input->>'contentHash',p_input->'content')
   ON CONFLICT DO NOTHING RETURNING * INTO c;
   IF c.id IS NULL THEN RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_draft'; END IF;
  ELSIF c.state<>'draft' OR c.revision IS DISTINCT FROM (p_input->>'revision')::int THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_draft';
  ELSE
   UPDATE public.newsletter_campaigns z SET title=v_title,form_ids=forms,include_external=use_external,sender_id=sender,
    content_hash=p_input->>'contentHash',content=p_input->'content',revision=c.revision+1,
    preview_hash=NULL,previewed_at=NULL WHERE z.id=c.id RETURNING * INTO c;
  END IF;
  RETURN public.newsletter_campaign_summary_internal(c);
 END IF;
 IF c.id IS NULL THEN RAISE SQLSTATE 'PT404' USING MESSAGE='newsletter_campaign_missing'; END IF;
 PERFORM 1 FROM public.forms f JOIN public.occasions source ON source.id=f.occasion
  JOIN public.occasion_users ou ON ou.occasion=source.id AND ou."user"=p_actor
  WHERE f.id=ANY(c.form_ids) AND source.unit=u.id
  ORDER BY f.id FOR SHARE OF f,source,ou;
 IF NOT public.newsletter_campaign_authority_internal(p_actor,c,true) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_forbidden';
 END IF;
 command_id:=(p_input->>'requestId')::uuid;
 IF p_action='confirm' THEN
  -- The ordered preview is immutable. One low-bit-first flag per position
  -- keeps large exclusions compact without accepting addresses or order IDs.
  IF p_input?'excludedRecipientMask' THEN
   IF jsonb_typeof(p_input->'excludedRecipientMask')<>'string' OR
      p_input->>'excludedRecipientMask' !~ '^([0-9a-f]{2})+$' THEN
    RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
   END IF;
   mask:=decode(p_input->>'excludedRecipientMask','hex');
  END IF;
  confirmation_key:=CASE WHEN mask IS NULL THEN p_input->>'previewKey' ELSE
   encode(extensions.digest(jsonb_build_array(p_input->'previewKey',p_input->'confirmedCount',
    p_input->'excludedRecipientMask')::text,'sha256'),'hex') END;
  IF c.confirm_id=command_id AND c.actor=p_actor THEN
   IF confirmation_key IS DISTINCT FROM c.preview_hash OR (p_input->>'confirmedCount')::int IS DISTINCT FROM
      (SELECT count(*) FROM public.newsletter_recipients WHERE campaign_id=c.id AND NOT test) THEN
    RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_preview';
   END IF;
   RETURN public.newsletter_campaign_summary_internal(c);
  END IF;
 END IF;
 IF p_action='test' AND EXISTS(SELECT 1 FROM public.newsletter_runs r
   WHERE r.id=command_id AND r.actor=p_actor AND r.campaign_id=c.id) THEN
  test_availability:=public.newsletter_test_availability_internal(p_actor,
    public.buyer_email_test_address_internal(p_actor,c.organization) IS NOT NULL,
    public.newsletter_remaining_internal(a,p_actor,u.id));
  RETURN public.newsletter_campaign_summary_internal(c)||jsonb_build_object('testAvailability',test_availability);
 END IF;
 IF c.state<>'draft' OR c.revision IS DISTINCT FROM (p_input->>'revision')::int THEN
  RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_draft';
 END IF;
 PERFORM public.check_newsletter_composition_internal(p_actor,u.id,u.organization,o.id,p_input->'compositionTarget');
 render_context:=public.newsletter_render_snapshot_internal(c);
 IF render_context IS NULL THEN RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_delivery_disabled'; END IF;
 IF p_action IN ('preview','confirm') THEN
  audience:=public.newsletter_audience_internal(c,identity);
  binding:=encode(extensions.digest(jsonb_build_array(p_actor,c.id,c.revision,c.content_hash,c.form_ids,c.include_external,
    c.sender_id,render_context,audience)::text,'sha256'),'hex');
  IF p_action='preview' THEN
   remaining:=public.newsletter_remaining_internal(a,p_actor,u.id);
   test_availability:=public.newsletter_test_availability_internal(p_actor,
     public.buyer_email_test_address_internal(p_actor,c.organization) IS NOT NULL,remaining);
   UPDATE public.newsletter_campaigns z SET preview_hash=binding,previewed_at=clock_timestamp() WHERE z.id=c.id;
   RETURN public.newsletter_campaign_summary_internal(c)||jsonb_build_object(
    'recipientList',(SELECT coalesce(jsonb_agg(item->'address' ORDER BY pos),'[]'::jsonb)
      FROM jsonb_array_elements(audience) WITH ORDINALITY AS x(item,pos)),
    -- Resolve names only for display after binding the immutable audience.
    'recipientNames',(SELECT coalesce(jsonb_agg(nullif(concat_ws(' ',e.first_name,e.last_name),'') ORDER BY pos),'[]'::jsonb)
      FROM jsonb_array_elements(audience) WITH ORDINALITY AS x(item,pos)
      LEFT JOIN public.newsletter_external_contacts e ON e.id=(item->>'external_id')::uuid
       AND e.unit_id=u.id AND e.organizer_revision=(identity->>'revision')::bigint),
    'maxRecipients',remaining,'count',jsonb_array_length(audience),
    'previewKey',binding,'content',c.content,'context',render_context,
    'testAvailable',test_availability->>'status'='ready','testAvailability',test_availability);
  END IF;
  IF command_id IS NULL OR binding IS DISTINCT FROM p_input->>'previewKey' OR c.preview_hash IS DISTINCT FROM binding
   OR c.previewed_at IS NULL OR c.previewed_at<clock_timestamp()-interval '10 minutes' THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_preview';
  END IF;
  audience_count:=jsonb_array_length(audience);
  IF mask IS NOT NULL THEN
   IF length(mask)<>(audience_count+7)/8 THEN
    RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
   END IF;
   SELECT coalesce(jsonb_agg(item ORDER BY pos),'[]'::jsonb) INTO audience
    FROM jsonb_array_elements(audience) WITH ORDINALITY AS x(item,pos)
    WHERE get_bit(mask,(pos-1)::int)=0;
   IF jsonb_array_length(audience)<>audience_count-bit_count(mask) THEN
    RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
   END IF;
  END IF;
  IF jsonb_array_length(audience)=0 OR jsonb_array_length(audience) IS DISTINCT FROM (p_input->>'confirmedCount')::int THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_preview';
  END IF;
 ELSIF p_action='test' THEN
  recipient:=public.buyer_email_test_address_internal(p_actor,c.organization);
  IF recipient IS NULL OR command_id IS NULL THEN
   test_availability:=public.newsletter_test_availability_internal(p_actor,false,0);
   RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_test_address_unverified',DETAIL=test_availability::text;
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('buyer-email:capacity',0));
  remaining:=public.newsletter_remaining_internal(a,p_actor,u.id);
  test_availability:=public.newsletter_test_availability_internal(p_actor,true,remaining);
  IF test_availability->>'status'='daily_limit' THEN
   RAISE SQLSTATE 'PT429' USING MESSAGE='newsletter_test_limit',DETAIL=test_availability::text;
  END IF;
  IF test_availability->>'status'='capacity' THEN
   RAISE SQLSTATE 'PT429' USING MESSAGE='newsletter_send_budget',DETAIL=test_availability::text;
  END IF;
 ELSE RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_action';
 END IF;
 INSERT INTO public.newsletter_runs(id,campaign_id,actor,sender_id,content,render_context,expires_at)
 VALUES(command_id,c.id,p_actor,c.sender_id,c.content,render_context,clock_timestamp()+interval '24 hours')
 RETURNING * INTO run;
 IF p_action='test' THEN
  PERFORM public.enqueue_newsletter_recipient_internal(c,run,NULL,recipient,true);
  test_availability:=public.newsletter_test_availability_internal(p_actor,true,
    public.newsletter_remaining_internal(a,p_actor,u.id));
  RETURN public.newsletter_campaign_summary_internal(c)||jsonb_build_object('testAvailability',test_availability);
 ELSE
  UPDATE public.newsletter_campaigns z SET state='queued',queued_at=clock_timestamp(),confirm_id=command_id,
   actor=p_actor,preview_hash=confirmation_key,next_batch_at=clock_timestamp() WHERE z.id=c.id RETURNING * INTO c;
  INSERT INTO public.newsletter_recipients(campaign_id,run_id,order_id,external_id,email_digest)
   SELECT c.id,run.id,x.order_id,x.external_id,decode(x.digest,'hex')
   FROM jsonb_to_recordset(audience) AS x(order_id bigint,external_id uuid,digest text);
  PERFORM public.advance_newsletter_internal(c,true);
  SELECT * INTO STRICT c FROM public.newsletter_campaigns z WHERE z.id=v_campaign_id;
 END IF;
 RETURN public.newsletter_campaign_summary_internal(c);
END $$;
REVOKE ALL ON FUNCTION public.newsletter_command_internal(uuid,bigint,bigint,text,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_command(p_actor uuid,p_occasion bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.newsletter_command_internal(p_actor,p_occasion,NULL,p_action,p_input);
$$;
REVOKE ALL ON FUNCTION public.newsletter_command(uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.newsletter_command(uuid,bigint,text,jsonb) TO service_role;

CREATE OR REPLACE FUNCTION public.newsletter_unit_command(p_actor uuid,p_unit bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.newsletter_command_internal(p_actor,NULL,p_unit,p_action,p_input);
$$;
REVOKE ALL ON FUNCTION public.newsletter_unit_command(uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.newsletter_unit_command(uuid,bigint,text,jsonb) TO service_role;
