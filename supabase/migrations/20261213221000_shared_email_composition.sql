-- Authorize structured email drafts and resolve public links within their stored tenant.

-- SOURCE: emails/composition.sql
-- Authoring only. Already accepted messages render from their sealed snapshot.
CREATE OR REPLACE FUNCTION public.email_composition_enabled_internal(p_organization bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT FROM public.organizations org WHERE org.id=p_organization
   AND org.data->'EMAIL_COMPOSITION_ENABLED'='true'::jsonb);
$$;
REVOKE ALL ON FUNCTION public.email_composition_enabled_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Resolve the same event, Unit and organization timezone precedence as waitlist.
-- The local timestamp has no offset so clients never use the device timezone.
CREATE OR REPLACE FUNCTION public.email_composition_event_internal(o public.occasions)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH config AS (
  SELECT array_remove(ARRAY[nullif(o.data->>'timezone',''),nullif(u.data->>'timezone',''),
    nullif(org.data->>'timezone','')],NULL) zones
  FROM public.units u JOIN public.organizations org ON org.id=u.organization
  WHERE u.id=o.unit AND org.id=o.organization
 ), resolved AS MATERIALIZED (
  SELECT CASE WHEN cardinality(zones)=0 THEN 'Europe/Prague' ELSE coalesce((
    SELECT name FROM pg_timezone_names WHERE name=ANY(config.zones)
    ORDER BY array_position(config.zones,name) LIMIT 1
   ),'Europe/Prague') END AS zone FROM config
 )
 SELECT jsonb_build_object('occasionId',o.id,'occasionTitle',o.title,'startTime',o.start_time,
  'timezone',zone,'localStartTime',o.start_time AT TIME ZONE zone,
  'venue',nullif(btrim(o.data->>'place_name'),'')) FROM resolved;
$$;
REVOKE ALL ON FUNCTION public.email_composition_event_internal(public.occasions) FROM PUBLIC,anon,authenticated,service_role;

-- A campaign's opt-in sources can be older forms. They never authorize the
-- destination event. Only expose events independently readable by this actor.
CREATE OR REPLACE FUNCTION public.email_composition_targets_internal(
 p_actor uuid,p_unit bigint,p_organization bigint,p_occasion bigint
) RETURNS TABLE(kind text,occasion_id bigint,title text,url text)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH events AS MATERIALIZED (
  SELECT o.id,o.title,o.link,o.features,o.is_open,o.is_hidden,
    org.data->>'IS_APP_SUPPORTED'='true' AS app,
    CASE WHEN org.data->>'DEFAULT_URL' ~ '^https://[a-zA-Z0-9.-]+(/[a-zA-Z0-9/_-]*)?$'
      THEN rtrim(org.data->>'DEFAULT_URL','/') END AS site
  FROM public.occasions o JOIN public.organizations org ON org.id=o.organization
  WHERE o.unit=p_unit AND o.organization=p_organization AND (p_occasion IS NULL OR o.id=p_occasion)
    AND public.email_composition_enabled_internal(o.organization)
    AND public.newsletter_authority_internal(p_actor,o.id)
 )
 SELECT 'information',e.id,e.title,CASE WHEN e.app AND e.is_open AND NOT e.is_hidden
    AND e.link ~ '^[A-Za-z0-9_-]+$'
    AND e.features @> '[{"code":"timetable","is_enabled":true}]'::jsonb
    THEN e.site||'/'||e.link||'/timetable' END FROM events e
 UNION ALL
 SELECT 'invitation',e.id,f.title,e.site||'/form/'||f.link
 FROM events e JOIN public.forms f ON f.occasion=e.id
 WHERE e.site IS NOT NULL AND f.is_open AND f.link ~ '^[A-Za-z0-9_-]+$';
$$;
REVOKE ALL ON FUNCTION public.email_composition_targets_internal(uuid,bigint,bigint,bigint)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.check_newsletter_composition_internal(
 p_actor uuid,p_unit bigint,p_organization bigint,p_occasion bigint,p_target jsonb
) RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE target_id bigint:=(p_target->>'occasionId')::bigint;
BEGIN
 IF p_target IS NULL THEN RETURN; END IF;
 IF NOT public.email_composition_enabled_internal(p_organization) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_composition_unavailable';
 END IF;
 IF target_id IS NULL OR (p_occasion IS NOT NULL AND target_id<>p_occasion) OR NOT EXISTS(
  SELECT FROM public.email_composition_targets_internal(p_actor,p_unit,p_organization,target_id) t
  WHERE t.kind=p_target->>'kind' AND (t.url=p_target->>'url' OR
    (t.kind='information' AND p_target->>'url' IS NULL))
 ) THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_target';
 END IF;
END $$;
REVOKE ALL ON FUNCTION public.check_newsletter_composition_internal(uuid,bigint,bigint,bigint,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: newsletter/commands.sql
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
CREATE OR REPLACE FUNCTION public.newsletter_command_internal(p_actor uuid,p_occasion bigint,p_unit bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE o public.occasions; u public.units; c public.newsletter_campaigns; a public.newsletter_delivery_activation;
 v_campaign_id uuid; command_id uuid; forms bigint[]; use_external boolean; sender uuid; recipient text; audience jsonb;
 render_context jsonb; identity jsonb; binding text; v_title text; run public.newsletter_runs;
 remaining integer; preferred_sender uuid; mask bytea; audience_count integer; confirmation_key text;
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
 IF p_action IN ('contacts','exportContacts','saveContacts','importContacts','updateContactNames','removeContact') THEN
  IF identity IS NULL OR (o.id IS NOT NULL AND NOT public.newsletter_collection_enabled_internal(o.features)) THEN
   RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_unavailable';
  END IF;
  IF p_action='saveContacts' THEN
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
  ));
 END IF;
 SELECT * INTO c FROM public.newsletter_campaigns z WHERE z.id=v_campaign_id
   AND (o.id IS NULL OR z.occasion=o.id) AND z.organization=u.organization AND z.unit_id=u.id
   AND public.newsletter_campaign_authority_internal(p_actor,z,false) FOR UPDATE;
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
   WHERE r.id=command_id AND r.actor=p_actor AND r.campaign_id=c.id) THEN RETURN public.newsletter_campaign_summary_internal(c); END IF;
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
   UPDATE public.newsletter_campaigns z SET preview_hash=binding,previewed_at=clock_timestamp() WHERE z.id=c.id;
   RETURN public.newsletter_campaign_summary_internal(c)||jsonb_build_object(
    'recipientList',(SELECT coalesce(jsonb_agg(item->'address' ORDER BY pos),'[]'::jsonb)
      FROM jsonb_array_elements(audience) WITH ORDINALITY AS x(item,pos)),
    -- Resolve names only for display after binding the immutable audience.
    'recipientNames',(SELECT coalesce(jsonb_agg(nullif(concat_ws(' ',e.first_name,e.last_name),'') ORDER BY pos),'[]'::jsonb)
      FROM jsonb_array_elements(audience) WITH ORDINALITY AS x(item,pos)
      LEFT JOIN public.newsletter_external_contacts e ON e.id=(item->>'external_id')::uuid
       AND e.unit_id=u.id AND e.organizer_revision=(identity->>'revision')::bigint),
    'maxRecipients',public.newsletter_remaining_internal(a,p_actor,u.id),'count',jsonb_array_length(audience),
    'previewKey',binding,'content',c.content,'context',render_context,
    'testAvailable',public.buyer_email_test_address_internal(p_actor,c.organization) IS NOT NULL);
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
  IF recipient IS NULL OR command_id IS NULL THEN RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_test_address_unverified'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('buyer-email:capacity',0));
  remaining:=public.newsletter_remaining_internal(a,p_actor,u.id);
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
   actor=p_actor,preview_hash=confirmation_key,next_batch_at=clock_timestamp() WHERE z.id=c.id RETURNING * INTO c;
  INSERT INTO public.newsletter_recipients(campaign_id,run_id,order_id,external_id,email_digest)
   SELECT c.id,run.id,x.order_id,x.external_id,decode(x.digest,'hex')
   FROM jsonb_to_recordset(audience) AS x(order_id bigint,external_id uuid,digest text);
  PERFORM public.advance_newsletter_internal(c,true);
  SELECT * INTO STRICT c FROM public.newsletter_campaigns z WHERE z.id=v_campaign_id;
 END IF;
 RETURN public.newsletter_campaign_summary_internal(c);
END $$;
REVOKE ALL ON FUNCTION public.newsletter_check_images_internal(bigint,bigint,bigint,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.newsletter_command_internal(uuid,bigint,bigint,text,jsonb)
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

 IF p_action='catalog' THEN
  RETURN CASE WHEN public.email_composition_enabled_internal(o.organization)
   THEN public.email_composition_event_internal(o)||'{"compositionKinds":["arrival"]}'::jsonb
   ELSE '{"compositionKinds":[]}'::jsonb END;
 END IF;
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
