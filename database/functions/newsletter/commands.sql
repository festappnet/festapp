CREATE OR REPLACE FUNCTION public.newsletter_audience_internal(c public.newsletter_campaigns,p_identity jsonb)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH sources AS MATERIALIZED (
  SELECT x.order_id FROM public.form_newsletter_consents x
  WHERE x.form_id=ANY(c.form_ids) AND x.unit_id=c.unit_id
  ORDER BY x.order_id LIMIT 5001
 ), candidates AS (
  SELECT DISTINCT ON (contact.email_digest) s.order_id,contact.email,encode(contact.email_digest,'hex') digest
  FROM sources s CROSS JOIN LATERAL
   public.newsletter_contact_internal(s.order_id,c.form_ids,c.occasion,c.unit_id,p_identity) contact
  WHERE (SELECT count(*)<=5000 FROM sources)
  ORDER BY contact.email_digest,contact.consented_at DESC,s.order_id DESC LIMIT 101
 )
 SELECT CASE WHEN (SELECT count(*)>5000 FROM sources) THEN NULL
  ELSE coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.digest) FROM candidates r),'[]'::jsonb) END;
$$;
REVOKE ALL ON FUNCTION public.newsletter_audience_internal(public.newsletter_campaigns,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_campaign_summary_internal(c public.newsletter_campaigns)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',c.id,'title',c.title,'revision',c.revision,'state',c.state,
  'formIds',c.form_ids,'senderId',c.sender_id,'queuedAt',c.queued_at,
  'counts',coalesce((
   SELECT jsonb_object_agg(state,total) FROM (
    SELECT coalesce(public.email_reporting_state(m),'unavailable') state,count(*) total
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
 INSERT INTO public.newsletter_recipients(campaign_id,run_id,order_id,email_digest,test,request_id)
 VALUES(c.id,run.id,p_order,extensions.digest(lower(p_email),'sha256'),p_test,
  CASE WHEN p_test THEN run.id END) RETURNING * INTO r;
 IF NOT p_test THEN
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

CREATE OR REPLACE FUNCTION public.newsletter_command(p_actor uuid,p_occasion bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o public.occasions; c public.newsletter_campaigns; a public.newsletter_delivery_activation;
 v_campaign_id uuid; command_id uuid; forms bigint[]; sender uuid; recipient text; item jsonb; audience jsonb;
 render_context jsonb; identity jsonb; binding text; v_title text; run public.newsletter_runs;
 count_sent bigint;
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
   'verified',identity IS NOT NULL,'maxRecipients',a.max_recipients,'defaultFrom',a.default_from,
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
   UPDATE public.newsletter_campaigns z SET state='stopped' WHERE z.id=c.id RETURNING * INTO c;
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
  IF audience IS NULL OR jsonb_array_length(audience)>a.max_recipients THEN
   RAISE SQLSTATE 'PT422' USING MESSAGE='newsletter_audience_limit';
  END IF;
  binding:=encode(extensions.digest(jsonb_build_array(p_actor,c.revision,c.content_hash,c.form_ids,
    c.sender_id,render_context,audience)::text,'sha256'),'hex');
  IF p_action='preview' THEN
   UPDATE public.newsletter_campaigns z SET preview_hash=binding,previewed_at=clock_timestamp() WHERE z.id=c.id;
   RETURN public.newsletter_campaign_summary_internal(c)||jsonb_build_object(
    'count',jsonb_array_length(audience),'previewKey',binding,'content',c.content,'context',render_context,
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
  audience:=jsonb_build_array(jsonb_build_object('email',recipient));
 ELSE RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_action';
 END IF;
 -- Serialize budget allocation per tenant as well as respecting the global email send gate.
 PERFORM pg_advisory_xact_lock(hashtextextended('newsletter-budget:'||o.organization,0));
 SELECT count(*) INTO count_sent FROM public.newsletter_recipients r
  JOIN public.newsletter_runs rr ON rr.id=r.run_id JOIN public.newsletter_campaigns z ON z.id=r.campaign_id
  WHERE z.organization=o.organization AND rr.expires_at>now() AND r.message_id IS NOT NULL;
 IF count_sent+jsonb_array_length(audience)>a.max_daily
  OR (p_action='test' AND (SELECT count(*) FROM public.newsletter_recipients r
   JOIN public.newsletter_runs rr ON rr.id=r.run_id WHERE rr.actor=p_actor AND r.test AND rr.expires_at>now())>=3) THEN
  RAISE SQLSTATE 'PT429' USING MESSAGE='newsletter_send_budget';
 END IF;
 IF p_action='confirm' THEN
  UPDATE public.newsletter_campaigns z SET state='queued',queued_at=clock_timestamp(),confirm_id=command_id,
   actor=p_actor WHERE z.id=c.id RETURNING * INTO c;
 END IF;
 INSERT INTO public.newsletter_runs(id,campaign_id,actor,sender_id,content,render_context,expires_at)
 VALUES(command_id,c.id,p_actor,c.sender_id,c.content,render_context,clock_timestamp()+interval '24 hours')
 RETURNING * INTO run;
 FOR item IN SELECT value FROM jsonb_array_elements(audience) LOOP
  PERFORM public.enqueue_newsletter_recipient_internal(c,run,(item->>'order_id')::bigint,item->>'email',p_action='test');
 END LOOP;
 RETURN public.newsletter_campaign_summary_internal(c);
END $$;
REVOKE ALL ON FUNCTION public.newsletter_command(uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.newsletter_command(uuid,bigint,text,jsonb) TO service_role;
