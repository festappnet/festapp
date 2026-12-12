-- Scope newsletter navigation, prefer verified senders and bind recipient selections to previews.

-- SOURCE: newsletter/navigation.sql
CREATE OR REPLACE FUNCTION public.get_newsletter_campaign_occasions(
  p_unit bigint, p_occasion bigint
)
RETURNS TABLE(id bigint, title text, start_time timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path=public,extensions AS $$
  SELECT o.id, o.title, o.start_time
  FROM public.occasions o
  WHERE auth.uid() IS NOT NULL
    AND (p_unit IS NOT NULL OR p_occasion IS NOT NULL)
    AND (p_unit IS NULL OR o.unit=p_unit)
    AND (p_occasion IS NULL OR o.id=p_occasion)
    AND public.newsletter_collection_enabled_internal(o.features)
    AND public.newsletter_authority_internal(auth.uid(),o.id)
  ORDER BY o.start_time DESC NULLS LAST,o.id DESC;
$$;
REVOKE ALL ON FUNCTION public.get_newsletter_campaign_occasions(bigint,bigint)
  FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_newsletter_campaign_occasions(bigint,bigint)
  TO authenticated;

-- SOURCE: newsletter/commands.sql
CREATE OR REPLACE FUNCTION public.newsletter_audience_internal(c public.newsletter_campaigns,p_identity jsonb)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH candidates AS (
  SELECT DISTINCT ON (contact.email_digest) x.order_id,contact.email AS address,encode(contact.email_digest,'hex') digest
  FROM public.form_newsletter_consents x CROSS JOIN LATERAL
   public.newsletter_contact_internal(x.order_id,c.form_ids,c.occasion,c.unit_id,p_identity) contact
  WHERE x.form_id=ANY(c.form_ids) AND x.unit_id=c.unit_id
  ORDER BY contact.email_digest,contact.consented_at DESC,x.order_id DESC
 )
 SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY lower(r.address),r.digest),'[]'::jsonb) FROM candidates r;
$$;
CREATE OR REPLACE FUNCTION public.newsletter_command(p_actor uuid,p_occasion bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o public.occasions; c public.newsletter_campaigns; a public.newsletter_delivery_activation;
 v_campaign_id uuid; command_id uuid; forms bigint[]; sender uuid; recipient text; audience jsonb;
 render_context jsonb; identity jsonb; binding text; v_title text; run public.newsletter_runs;
 remaining integer; preferred_sender uuid; mask bytea; audience_count integer; confirmation_key text;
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
 IF p_action='list' OR (p_action='save' AND NOT p_input?'senderId') THEN
  SELECT d.id INTO preferred_sender FROM public.organizer_email_senders d
   LEFT JOIN public.organizer_email_sender_defaults prefs ON prefs.unit_id=d.unit_id
   WHERE d.unit_id=o.unit AND d.disabled_at IS NULL AND d.verified_at IS NOT NULL AND d.allow_newsletter
   ORDER BY (prefs.order_sender_id=d.id) DESC NULLS LAST,d.address,d.id LIMIT 1;
 END IF;
 IF p_action='list' THEN
  RETURN jsonb_build_object('available',a.organization IS NOT NULL AND identity IS NOT NULL AND public.newsletter_collection_enabled_internal(o.features),
   'preferredSenderId',preferred_sender,'verified',identity IS NOT NULL,'maxRecipients',public.newsletter_remaining_internal(a,p_actor,o.unit),'defaultFrom',a.default_from,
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
  -- Explicit null means the platform sender. Omitting the field on an edit
  -- must preserve the original choice, including an older platform draft.
  sender:=CASE WHEN p_input?'senderId' THEN (p_input->>'senderId')::uuid
    WHEN c.id IS NULL THEN preferred_sender ELSE c.sender_id END;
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
 render_context:=public.newsletter_render_snapshot_internal(c);
 IF render_context IS NULL THEN RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_delivery_disabled'; END IF;
 IF p_action IN ('preview','confirm') THEN
  audience:=public.newsletter_audience_internal(c,identity);
  binding:=encode(extensions.digest(jsonb_build_array(p_actor,c.id,c.revision,c.content_hash,c.form_ids,
    c.sender_id,render_context,audience)::text,'sha256'),'hex');
  IF p_action='preview' THEN
   UPDATE public.newsletter_campaigns z SET preview_hash=binding,previewed_at=clock_timestamp() WHERE z.id=c.id;
   RETURN public.newsletter_campaign_summary_internal(c)||jsonb_build_object(
    'recipientList',(SELECT coalesce(jsonb_agg(item->'address' ORDER BY pos),'[]'::jsonb)
      FROM jsonb_array_elements(audience) WITH ORDINALITY AS x(item,pos)),
    'maxRecipients',public.newsletter_remaining_internal(a,p_actor,o.unit),'count',jsonb_array_length(audience),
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
   actor=p_actor,preview_hash=confirmation_key,next_batch_at=clock_timestamp() WHERE z.id=c.id RETURNING * INTO c;
  INSERT INTO public.newsletter_recipients(campaign_id,run_id,order_id,email_digest)
   SELECT c.id,run.id,x.order_id,decode(x.digest,'hex') FROM jsonb_to_recordset(audience) AS x(order_id bigint,digest text);
  PERFORM public.advance_newsletter_internal(c,true);
  SELECT * INTO STRICT c FROM public.newsletter_campaigns z WHERE z.id=v_campaign_id;
 END IF;
 RETURN public.newsletter_campaign_summary_internal(c);
END $$;
