-- Scope newsletter campaigns to the organizer Unit and use default SES activity tracking.

-- SOURCE: newsletter/unit_campaigns.sql
-- Occasion, when present on older campaigns, is historical delivery context.
-- Unit ownership outlives removal of any source event.
ALTER TABLE public.newsletter_campaigns
 DROP CONSTRAINT newsletter_campaigns_occasion_fkey,
 ALTER COLUMN occasion DROP NOT NULL;
ALTER TABLE public.newsletter_delivery_activation ALTER COLUMN activity_tracking_enabled SET DEFAULT true;
UPDATE public.newsletter_delivery_activation SET activity_tracking_enabled=true WHERE NOT activity_tracking_enabled;
CREATE INDEX newsletter_campaigns_unit_history_idx ON public.newsletter_campaigns(unit_id,created_at DESC,id);

-- SOURCE: newsletter/policy.sql
CREATE OR REPLACE FUNCTION public.newsletter_unit_authority_internal(p_actor uuid,p_unit bigint)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT FROM public.unit_users um
  WHERE um.unit=p_unit AND um."user"=p_actor AND NOT public.is_demo_unit(p_unit)
   AND public.active_membership(um.is_manager,false));
$$;
CREATE OR REPLACE FUNCTION public.newsletter_source_allowed_internal(
 p_actor uuid,p_unit bigint,p_organization bigint,p_occasion bigint,p_form bigint,p_active boolean
) RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT FROM public.forms f JOIN public.occasions o ON o.id=f.occasion
  WHERE f.id=p_form AND o.unit=p_unit AND o.organization=p_organization AND (p_occasion IS NULL OR o.id=p_occasion)
   AND public.newsletter_authority_internal(p_actor,o.id)
   AND (NOT p_active OR (public.newsletter_collection_enabled_internal(o.features)
    AND public.normalize_form_metadata_internal(f.data)#>'{newsletter,enabled}'='true'::jsonb)));
$$;
CREATE OR REPLACE FUNCTION public.newsletter_campaign_authority_internal(p_actor uuid,c public.newsletter_campaigns,p_active boolean)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.newsletter_unit_authority_internal(p_actor,c.unit_id)
  AND (c.occasion IS NULL
   OR (NOT p_active AND NOT EXISTS(SELECT FROM public.occasions WHERE id=c.occasion))
   OR public.newsletter_authority_internal(p_actor,c.occasion))
  AND NOT EXISTS(SELECT FROM unnest(c.form_ids) f(id)
   WHERE (p_active OR EXISTS(SELECT FROM public.forms WHERE id=f.id))
    AND NOT public.newsletter_source_allowed_internal(p_actor,c.unit_id,c.organization,c.occasion,f.id,p_active));
$$;
CREATE OR REPLACE FUNCTION public.newsletter_contact_internal(p_order bigint,p_forms bigint[],p_occasion bigint,p_unit bigint,p_identity jsonb)
RETURNS TABLE(email text,email_digest bytea,consented_at timestamptz)
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT address.value,c.email_digest,c.consented_at
 FROM public.form_newsletter_consents c
 JOIN eshop.orders ord ON ord.id=c.order_id AND ord.form=c.form_id
 JOIN public.forms f ON f.id=c.form_id AND f.occasion=ord.occasion
 JOIN public.occasions o ON o.id=f.occasion AND o.unit=p_unit
  AND (p_occasion IS NULL OR o.id=p_occasion)
 LEFT JOIN public.newsletter_optouts opt ON opt.unit_id=c.unit_id AND opt.email_digest=c.email_digest
 CROSS JOIN LATERAL (SELECT btrim(ord.data->>'email') value OFFSET 0) address
 WHERE c.order_id=p_order AND c.form_id=ANY(p_forms) AND c.unit_id=p_unit
   AND c.organizer_revision=(p_identity->>'revision')::bigint
   AND public.newsletter_collection_enabled_internal(o.features)
   AND public.normalize_form_metadata_internal(f.data)#>'{newsletter,enabled}'='true'::jsonb
   AND c.privacy_url=public.normalize_form_metadata_internal(f.data)#>>'{newsletter,privacy_url}'
   AND public.email_address_is_valid(address.value)
   AND extensions.digest(lower(address.value),'sha256')=c.email_digest
   AND (opt.withdrawn_at IS NULL OR c.consented_at>opt.withdrawn_at)
   AND NOT EXISTS(SELECT 1 FROM public.email_suppressions s WHERE s.recipient=lower(address.value));
$$;
CREATE OR REPLACE FUNCTION public.newsletter_render_snapshot_internal(p_campaign public.newsletter_campaigns)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('title',coalesce(o.title,u.title),'organizer',identity.value->>'legalName',
  'organizerRevision',identity.value->'revision','replyTo',identity.value->>'contactEmail',
  'activationGeneration',a.generation,'senderVerifiedAt',sd.verified_at,
  'locale',coalesce(o.data->>'language',org.data->>'DEFAULT_LANGUAGE','cs'),
  'tone',public.resolve_communication_tone(u.data->>'communication_tone'),
  'privacyUrls',(SELECT coalesce(jsonb_agg(DISTINCT value),'[]') FROM (
    SELECT public.normalize_form_metadata_internal(f.data)#>>'{newsletter,privacy_url}' value
    FROM public.forms f JOIN public.occasions source ON source.id=f.occasion
    WHERE f.id=ANY(p_campaign.form_ids) AND source.unit=u.id AND source.organization=org.id
   ) notices WHERE value IS NOT NULL),
  'wrapperHtml',banner.state->>'wrapperHtml','bannerUrl',nullif(banner.state->>'effectiveUrl',''),
  'from',CASE WHEN p_campaign.sender_id IS NULL THEN a.default_from ELSE sd.address END)
 FROM public.units u
 JOIN public.organizations org ON org.id=u.organization
 LEFT JOIN public.occasions o ON o.id=p_campaign.occasion AND o.unit=u.id AND o.organization=u.organization
 JOIN public.newsletter_delivery_activation a ON a.organization=u.organization
 LEFT JOIN public.organizer_email_senders sd ON sd.id=p_campaign.sender_id AND sd.unit_id=u.id
   AND sd.verified_at IS NOT NULL AND sd.disabled_at IS NULL AND sd.allow_newsletter
 CROSS JOIN LATERAL (SELECT public.get_verified_unit_identity_internal(u.id) value OFFSET 0) identity
 CROSS JOIN LATERAL (SELECT public.get_email_banner_state_internal(
  jsonb_build_object('organization',u.organization,'unit',u.id,'occasion',o.id)) state OFFSET 0) banner
 WHERE u.id=p_campaign.unit_id AND org.id=p_campaign.organization
   AND (p_campaign.occasion IS NULL OR (o.id IS NOT NULL AND public.newsletter_collection_enabled_internal(o.features)))
   AND public.email_address_is_valid(identity.value->>'contactEmail')
   AND (p_campaign.sender_id IS NULL OR sd.id IS NOT NULL);
$$;
REVOKE ALL ON FUNCTION public.newsletter_unit_authority_internal(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.newsletter_source_allowed_internal(uuid,bigint,bigint,bigint,bigint,boolean)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.newsletter_campaign_authority_internal(uuid,public.newsletter_campaigns,boolean)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.newsletter_contact_internal(bigint,bigint[],bigint,bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.newsletter_render_snapshot_internal(public.newsletter_campaigns) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: newsletter/activity_tracking.sql
CREATE OR REPLACE FUNCTION public.newsletter_activity_allowed_internal(m public.email_messages)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(
  SELECT FROM public.newsletter_recipients r
  JOIN public.newsletter_campaigns c ON c.id=r.campaign_id AND c.organization=m.organization AND c.unit_id=m.unit
   AND c.occasion IS NOT DISTINCT FROM m.occasion
  JOIN public.newsletter_delivery_activation a ON a.organization=c.organization AND a.activity_tracking_enabled
  WHERE m.message_kind='newsletter' AND r.message_id=m.message_id AND NOT r.test
   AND NOT EXISTS(SELECT FROM public.newsletter_activity_optouts opt
    WHERE opt.unit_id=c.unit_id AND opt.email_digest=r.email_digest)
 );
$$;
REVOKE ALL ON FUNCTION public.newsletter_activity_allowed_internal(public.email_messages)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: newsletter/reporting.sql
CREATE OR REPLACE FUNCTION public.newsletter_delivery_page_internal(
 c public.newsletter_campaigns,p_identity jsonb,p_input jsonb
) RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE v_after uuid:=(p_input->>'afterId')::uuid;
 v_limit integer:=coalesce((p_input->>'limit')::int,50);
 v_search text:=lower(btrim(coalesce(p_input->>'search','')));
 v_state text:=nullif(p_input->>'state','');
 v_result jsonb;
BEGIN
 IF v_limit NOT BETWEEN 1 AND 100 OR length(v_search)>254 OR length(v_state)>40 THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
 END IF;
 IF c.state='draft' THEN RETURN jsonb_build_object('rows','[]'::jsonb,'next',NULL); END IF;
 WITH matching AS MATERIALIZED (
  SELECT r.id,m.message_id,'newsletter'::text message_kind,recipient.address recipient,
   r.order_id,ord.order_symbol,
   coalesce((
    SELECT max(e.provider_time) FROM public.email_delivery_events e
    WHERE e.message_id=m.message_id AND e.event_type=delivery.state
   ),m.complained_at,m.bounced_at,m.clicked_at,m.opened_at,m.delivered_at,m.accepted_at,r.skipped_at,m.created_at,c.queued_at) created_at,
   m.accepted_at,m.delivered_at,m.opened_at,m.clicked_at,m.bounced_at,m.complained_at,
   coalesce(m.tracking_policy,'disabled') tracking_policy,delivery.state
  FROM public.newsletter_recipients r
  LEFT JOIN public.email_messages m ON m.message_id=r.message_id
   AND m.message_kind='newsletter' AND m.organization=c.organization AND m.occasion IS NOT DISTINCT FROM c.occasion AND m.unit=c.unit_id
  LEFT JOIN eshop.orders ord ON ord.id=r.order_id AND ord.form=ANY(c.form_ids)
   AND EXISTS(SELECT FROM public.occasions source WHERE source.id=ord.occasion
    AND source.unit=c.unit_id AND source.organization=c.organization)
  LEFT JOIN LATERAL (
   SELECT contact.email FROM public.newsletter_frozen_contact_internal(c,p_identity,r.order_id,r.external_id) contact
   WHERE r.message_id IS NULL AND r.skipped_at IS NULL AND p_identity IS NOT NULL
    AND contact.email_digest=r.email_digest
   LIMIT 1
  ) frozen ON true
  CROSS JOIN LATERAL (SELECT coalesce(m.recipient,frozen.email) address) recipient
  CROSS JOIN LATERAL (SELECT public.newsletter_recipient_state_internal(c,r,m) state) delivery
  WHERE r.campaign_id=c.id AND NOT r.test AND (v_after IS NULL OR r.id>v_after)
   AND (v_state IS NULL OR delivery.state=v_state OR (v_state='open' AND m.opened_at IS NOT NULL)
    OR (v_state='click' AND m.clicked_at IS NOT NULL))
   AND (v_search='' OR position(v_search in lower(recipient.address))>0)
  ORDER BY r.id LIMIT (v_limit+1)
 ), page AS (SELECT * FROM matching ORDER BY id LIMIT v_limit)
 SELECT jsonb_build_object('rows',coalesce(jsonb_agg(page ORDER BY id),'[]'::jsonb),
  'next',CASE WHEN (SELECT count(*) FROM matching)>v_limit THEN (SELECT id FROM page ORDER BY id DESC LIMIT 1) END)
 INTO v_result FROM page;
 RETURN v_result;
END $$;
CREATE OR REPLACE FUNCTION public.newsletter_delivery_detail_internal(c public.newsletter_campaigns,p_recipient uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE r public.newsletter_recipients; m public.email_messages;
BEGIN
 SELECT * INTO r FROM public.newsletter_recipients WHERE id=p_recipient AND campaign_id=c.id AND NOT test;
 IF NOT FOUND OR c.state='draft' THEN RAISE SQLSTATE 'PT404' USING MESSAGE='newsletter_recipient_missing'; END IF;
 SELECT * INTO m FROM public.email_messages WHERE message_id=r.message_id AND message_kind='newsletter'
  AND organization=c.organization AND occasion IS NOT DISTINCT FROM c.occasion AND unit=c.unit_id;
 IF m.message_id IS NOT NULL THEN RETURN public.email_delivery_detail_internal(m); END IF;
 RETURN jsonb_build_object('message',jsonb_build_object('state',public.newsletter_recipient_state_internal(c,r,m),
  'tracking_policy','disabled'),'attempts','[]'::jsonb,'events','[]'::jsonb);
END $$;
REVOKE ALL ON FUNCTION public.newsletter_delivery_page_internal(public.newsletter_campaigns,jsonb,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.newsletter_delivery_detail_internal(public.newsletter_campaigns,uuid)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.enqueue_email(p_kind text,p_context jsonb,p_recipient text,p_data jsonb,p_dedupe text,
 p_code text DEFAULT '',p_not_before timestamptz DEFAULT now(),p_expires timestamptz DEFAULT NULL,
 p_order bigint DEFAULT NULL,p_version bigint DEFAULT NULL,p_post_action jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_hash text; v_tracking_policy text; v_row public.email_messages; v_org bigint:=(p_context->>'organization')::bigint; v_occ bigint:=(p_context->>'occasion')::bigint; v_unit bigint:=(p_context->>'unit')::bigint;
BEGIN
 IF p_code='BANK_SYNC_WARNING' THEN RAISE EXCEPTION 'bank_warning_producer_retired'; END IF;
 p_recipient:=public.normalize_order_email_contact(p_recipient);
 PERFORM public.check_occasion_writable(v_occ);
 IF current_user NOT IN ('postgres','service_role') THEN PERFORM public.require_service_role(); END IF;
 IF (v_org IS NULL AND p_kind<>'admin_notification_digest') OR p_kind NOT IN ('newsletter','buyer_notice','admin_notification_digest','order_confirmation','order_payment_notice','order_tickets','order_reminder','order_update','order_storno','custom','registration','sign_in','reset_password','app_links','deletion_confirm','deletion_complete','google_mailbox','gotrue','waitlist_confirmation','waitlist_offer','sale_opening_opened')
 OR p_dedupe IS NULL OR length(p_dedupe)>512 OR (p_recipient IS NOT NULL AND (length(p_recipient)>320 OR position('@' in p_recipient)=0)) THEN RAISE EXCEPTION 'invalid_email_intent'; END IF;
 IF (v_org IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.organizations WHERE id=v_org)) OR
 (v_occ IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.occasions WHERE id=v_occ AND organization=v_org AND (NOT p_context ? 'unit' OR unit IS NOT DISTINCT FROM v_unit))) THEN RAISE EXCEPTION 'email_scope_mismatch'; END IF;
 IF p_kind='admin_notification_digest' THEN
  IF v_org IS NOT NULL OR v_occ IS NOT NULL OR v_unit IS NOT NULL OR p_order IS NOT NULL OR
   p_recipient IS DISTINCT FROM public.get_user_delivery_email((p_context->>'recipient_user')::uuid) OR
   NOT EXISTS(SELECT 1 FROM public.notification_center_email_dispatches d
    WHERE d.id=(p_data->>'dispatchId')::uuid AND d.recipient=(p_context->>'recipient_user')::uuid AND d.state IN ('collecting','queued')) THEN
   RAISE EXCEPTION 'email_recipient_scope_mismatch';
  END IF;
 END IF;
 IF p_kind='buyer_notice' THEN
  IF p_order IS NOT NULL OR p_context ? 'recipient_user' OR p_data IS DISTINCT FROM '{}'::jsonb
   OR NOT EXISTS(SELECT 1 FROM public.buyer_email_batches b
    WHERE b.id=(p_context->>'buyer_email_batch_id')::uuid AND b.occasion=v_occ
     AND b.organization=v_org AND b.unit_id=v_unit AND b.expires_at=p_expires
     AND b.actor=(p_context->>'actor_id')::uuid AND p_recipient IS NOT NULL
     AND p_dedupe=b.id||':'||public.abuse_recipient_key_v1(p_recipient))
  THEN RAISE EXCEPTION 'email_recipient_scope_mismatch'; END IF;
 END IF;
 IF p_kind='newsletter' AND (
   p_order IS NOT NULL OR p_context ? 'recipient_user' OR p_dedupe IS DISTINCT FROM p_data->>'newsletter_recipient'
   OR NOT EXISTS(SELECT 1 FROM public.newsletter_recipients r
    JOIN public.newsletter_runs run ON run.id=r.run_id
    JOIN public.newsletter_campaigns c ON c.id=r.campaign_id AND c.id=run.campaign_id
    WHERE r.id=(p_data->>'newsletter_recipient')::uuid AND c.occasion IS NOT DISTINCT FROM v_occ
      AND c.organization=v_org AND c.unit_id=v_unit AND run.actor=(p_context->>'actor_id')::uuid
      AND run.expires_at=p_expires AND r.email_digest=extensions.digest(lower(p_recipient),'sha256'))
 ) THEN RAISE EXCEPTION 'email_recipient_scope_mismatch'; END IF;
 IF p_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND occasion=v_occ) THEN RAISE EXCEPTION 'email_order_scope_mismatch'; END IF;
 IF v_occ IS NOT NULL THEN SELECT unit INTO v_unit FROM public.occasions WHERE id=v_occ; END IF;
 IF p_order IS NOT NULL AND p_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice') THEN
  p_data:=coalesce(p_data,'{}')||jsonb_build_object('collectionAction',public.payment_collection_action_internal(p_order));
 END IF;
 IF p_order IS NOT NULL AND p_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN
  p_data:=coalesce(p_data,'{}')||jsonb_build_object('paymentTemplateEpoch',coalesce((SELECT revision FROM eshop.payment_template_epochs WHERE occasion_id=v_occ),0));
 END IF;
 -- Snapshot the tenant default only for new unlocalized domain intents. Existing
 -- messages, explicit locales and prepared/encrypted Auth content are untouched.
 IF NOT coalesce(p_data,'{}'::jsonb) ? 'lang' AND
    (p_kind LIKE 'order_%' OR p_kind IN ('waitlist_confirmation','waitlist_offer','sale_opening_opened')) AND
    (SELECT data->>'DEFAULT_LANGUAGE' FROM public.organizations WHERE id=v_org)='en' THEN
   p_data:=coalesce(p_data,'{}'::jsonb)||'{"lang":"en"}'::jsonb;
 END IF;
 -- Waitlist links grant access to the order or offer and must never be click-tracked.
 v_tracking_policy:=CASE
  WHEN p_kind IN ('waitlist_confirmation','waitlist_offer') THEN 'open'
  WHEN p_kind LIKE 'order_%' OR p_kind IN ('app_links','custom') THEN
   CASE WHEN p_context->>'tracking_policy'='engagement' THEN 'engagement' ELSE 'open' END
  ELSE 'disabled'
 END;
 v_hash:=encode(extensions.digest(jsonb_build_object('context',p_context-'tracking_policy','recipient',p_recipient,'data',CASE WHEN p_order IS NOT NULL AND p_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN p_data-'requested_by'-'collectionAction'-'paymentTemplateEpoch'-'systemOrderDelivery' ELSE p_data-'requested_by' END,'code',p_code,'version',p_version,'post',p_post_action)::text,'sha256'),'hex');
 IF p_kind='admin_notification_digest' THEN
 INSERT INTO public.email_messages(target_time,code,data,organization,occasion,unit,message_kind,dedupe_key,input_hash,recipient,recipient_user,order_id,source_version,expires_at,producer_actor,priority,workflow_state,post_action,tracking_policy,notification_dispatch_id)
 VALUES(p_not_before,p_code,p_data,v_org,v_occ,v_unit,p_kind,p_dedupe,v_hash,p_recipient,(p_context->>'recipient_user')::uuid,p_order,p_version,p_expires,coalesce((p_context->>'actor_id')::uuid,auth.uid()),
 CASE WHEN p_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue') THEN 0 WHEN p_kind='order_confirmation' THEN 10 ELSE 50 END,
 CASE WHEN p_not_before='infinity' THEN 'blocked' ELSE 'pending' END,p_post_action,v_tracking_policy,CASE WHEN p_kind='admin_notification_digest' THEN (p_data->>'dispatchId')::uuid END)
 ON CONFLICT(recipient_user,message_kind,dedupe_key) WHERE message_kind='admin_notification_digest' DO NOTHING RETURNING * INTO v_row;
 ELSE
 INSERT INTO public.email_messages(target_time,code,data,organization,occasion,unit,message_kind,dedupe_key,input_hash,recipient,recipient_user,order_id,source_version,expires_at,producer_actor,priority,workflow_state,post_action,tracking_policy,notification_dispatch_id,buyer_email_batch_id)
 VALUES(p_not_before,p_code,p_data,v_org,v_occ,v_unit,p_kind,p_dedupe,v_hash,p_recipient,(p_context->>'recipient_user')::uuid,p_order,p_version,p_expires,coalesce((p_context->>'actor_id')::uuid,auth.uid()),
 CASE WHEN p_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue') THEN 0 WHEN p_kind='order_confirmation' THEN 10 WHEN p_kind='buyer_notice' THEN 90 WHEN p_kind='newsletter' THEN 95 ELSE 50 END,
 CASE WHEN p_not_before='infinity' THEN 'blocked' ELSE 'pending' END,p_post_action,v_tracking_policy,CASE WHEN p_kind='admin_notification_digest' THEN (p_data->>'dispatchId')::uuid END,CASE WHEN p_kind='buyer_notice' THEN (p_context->>'buyer_email_batch_id')::uuid END)
 ON CONFLICT(organization,message_kind,dedupe_key) DO NOTHING RETURNING * INTO v_row;
 END IF;
 IF v_row.id IS NULL THEN
  SELECT * INTO v_row FROM public.email_messages WHERE (organization=v_org OR (p_kind='admin_notification_digest' AND recipient_user=(p_context->>'recipient_user')::uuid)) AND message_kind=p_kind AND dedupe_key=p_dedupe;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'email_active_notification_conflict'; END IF;
  IF v_row.input_hash<>v_hash THEN RAISE EXCEPTION 'email_dedupe_conflict'; END IF;
  RETURN jsonb_build_object('message_id',v_row.message_id,'state',v_row.workflow_state,'replayed',true);
 END IF;
 PERFORM public.admit_email_intent_v1(v_row.id);
 PERFORM public.notification_center_email_internal(v_row.message_id);
 IF p_not_before<=now() THEN PERFORM public.wake_email_worker(); END IF;
 RETURN jsonb_build_object('message_id',v_row.message_id,'state',v_row.workflow_state,'replayed',false);
END $$;

-- SOURCE: newsletter/commands.sql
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
CREATE OR REPLACE FUNCTION public.newsletter_campaign_summary_internal(c public.newsletter_campaigns)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',c.id,'title',c.title,'revision',c.revision,'state',c.state,
  'formIds',c.form_ids,'includeExternal',c.include_external,'senderId',c.sender_id,'queuedAt',c.queued_at,
  'canStop',public.newsletter_campaign_can_stop_internal(c),
  'counts',coalesce((
   SELECT jsonb_object_agg(state,total) FROM (
    SELECT public.newsletter_recipient_state_internal(c,r,m) state,count(*) total
    FROM public.newsletter_recipients r LEFT JOIN public.email_messages m
     ON m.message_id=r.message_id AND m.message_kind='newsletter' AND m.organization=c.organization
      AND m.occasion IS NOT DISTINCT FROM c.occasion AND m.unit=c.unit_id
    WHERE r.campaign_id=c.id AND NOT r.test
    GROUP BY 1
   ) counts
  ),'{}'::jsonb));
$$;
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
  IF p_input?'imageUrls' THEN
   IF jsonb_typeof(p_input->'imageUrls') IS DISTINCT FROM 'array' THEN
    RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_image';
   END IF;
   IF jsonb_array_length(p_input->'imageUrls')>3 OR EXISTS (
    SELECT FROM jsonb_array_elements_text(p_input->'imageUrls') image(url)
    WHERE NOT EXISTS (SELECT FROM public.images i WHERE i.link=image.url AND
     ((o.id IS NOT NULL AND i.occasion=o.id) OR (o.id IS NULL AND ((i.unit=u.id AND i.occasion IS NULL) OR
      (c.occasion IS NOT NULL AND i.occasion=c.occasion)))))
   ) THEN
    RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_image';
   END IF;
  END IF;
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
CREATE OR REPLACE FUNCTION public.newsletter_command(p_actor uuid,p_occasion bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.newsletter_command_internal(p_actor,p_occasion,NULL,p_action,p_input);
$$;
CREATE OR REPLACE FUNCTION public.newsletter_unit_command(p_actor uuid,p_unit bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.newsletter_command_internal(p_actor,NULL,p_unit,p_action,p_input);
$$;
REVOKE ALL ON FUNCTION public.newsletter_campaign_can_stop_internal(public.newsletter_campaigns)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.newsletter_campaign_summary_internal(public.newsletter_campaigns) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.advance_newsletter_internal(public.newsletter_campaigns,boolean)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.newsletter_command_internal(uuid,bigint,bigint,text,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.newsletter_command(uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.newsletter_command(uuid,bigint,text,jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.newsletter_unit_command(uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.newsletter_unit_command(uuid,bigint,text,jsonb) TO service_role;

-- SOURCE: newsletter/delivery.sql
CREATE OR REPLACE FUNCTION public.newsletter_intent_valid_internal(p_message public.email_messages)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(
  SELECT 1 FROM public.newsletter_recipients r JOIN public.newsletter_campaigns c ON c.id=r.campaign_id
  JOIN public.newsletter_runs run ON run.id=r.run_id AND run.campaign_id=c.id AND run.actor=p_message.producer_actor
  LEFT JOIN public.occasions o ON o.id=c.occasion AND o.unit=c.unit_id AND o.organization=c.organization
  JOIN public.newsletter_delivery_activation a ON a.organization=c.organization
  LEFT JOIN public.organizer_email_senders sd ON sd.id=run.sender_id AND sd.unit_id=c.unit_id
     AND sd.verified_at IS NOT NULL AND sd.disabled_at IS NULL AND sd.allow_newsletter
  CROSS JOIN LATERAL (SELECT public.get_verified_unit_identity_internal(c.unit_id) value OFFSET 0) identity
  WHERE r.id=(p_message.data->>'newsletter_recipient')::uuid AND c.occasion IS NOT DISTINCT FROM p_message.occasion
    AND c.organization=p_message.organization AND c.unit_id=p_message.unit
    AND p_message.expires_at>now() AND c.state<>'stopped'
    AND public.newsletter_campaign_authority_internal(p_message.producer_actor,c,true)
    AND (c.occasion IS NULL OR (o.id IS NOT NULL AND public.newsletter_collection_enabled_internal(o.features)))
    AND identity.value->'revision'=run.render_context->'organizerRevision'
    AND to_jsonb(a.generation)=run.render_context->'activationGeneration'
    AND coalesce(to_jsonb(sd.verified_at),'null'::jsonb)=run.render_context->'senderVerifiedAt'
    AND run.render_context->>'from'=
      CASE WHEN run.sender_id IS NULL
        THEN a.default_from ELSE sd.address END
    AND (CASE WHEN r.test THEN
      public.buyer_email_test_address_internal(p_message.producer_actor,c.organization)=p_message.recipient
    ELSE c.state='queued' AND EXISTS(
     SELECT 1 FROM public.newsletter_frozen_contact_internal(c,identity.value,r.order_id,r.external_id) answer
      WHERE answer.email=p_message.recipient AND answer.email_digest=r.email_digest
    ) END)
 );
$$;
CREATE OR REPLACE FUNCTION public.try_lock_newsletter_intent_internal(p_message public.email_messages)
RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE r public.newsletter_recipients; c public.newsletter_campaigns;
BEGIN
 SELECT * INTO r FROM public.newsletter_recipients WHERE id=(p_message.data->>'newsletter_recipient')::uuid;
 IF NOT FOUND THEN RETURN true; END IF;
 SELECT * INTO c FROM public.newsletter_campaigns WHERE id=r.campaign_id FOR SHARE NOWAIT;
 IF NOT FOUND THEN RETURN true; END IF;
 PERFORM 1 FROM public.occasions WHERE id=c.occasion FOR SHARE NOWAIT;
 PERFORM 1 FROM public.units WHERE id=c.unit_id FOR SHARE NOWAIT;
 PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=c.unit_id FOR SHARE NOWAIT;
 PERFORM 1 FROM public.newsletter_delivery_activation WHERE organization=c.organization FOR SHARE NOWAIT;
 PERFORM 1 FROM public.unit_users WHERE unit=c.unit_id AND "user"=p_message.producer_actor FOR SHARE NOWAIT;
 PERFORM 1 FROM public.forms f JOIN public.occasions o ON o.id=f.occasion
  JOIN public.occasion_users ou ON ou.occasion=o.id AND ou."user"=p_message.producer_actor
  WHERE f.id=ANY(c.form_ids) AND o.unit=c.unit_id
  ORDER BY f.id FOR SHARE OF f,o,ou NOWAIT;
 PERFORM 1 FROM public.occasion_users WHERE occasion=c.occasion AND "user"=p_message.producer_actor FOR SHARE NOWAIT;
 PERFORM 1 FROM public.organizer_email_senders WHERE id=(SELECT sender_id FROM public.newsletter_runs WHERE id=r.run_id) FOR SHARE NOWAIT;
 IF r.external_id IS NOT NULL THEN
  PERFORM 1 FROM public.newsletter_external_contacts WHERE id=r.external_id FOR SHARE NOWAIT;
 ELSIF NOT r.test THEN
  PERFORM 1 FROM public.forms f JOIN eshop.orders o ON o.form=f.id WHERE o.id=r.order_id FOR SHARE OF f,o NOWAIT;
 END IF;
 RETURN pg_try_advisory_xact_lock(public.newsletter_recipient_lock_key_internal(c.unit_id,r.email_digest));
EXCEPTION WHEN lock_not_available THEN RETURN false;
END $$;
REVOKE ALL ON FUNCTION public.newsletter_intent_valid_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.try_lock_newsletter_intent_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: newsletter/navigation.sql
CREATE OR REPLACE FUNCTION public.can_open_unit_newsletters(p_unit bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT auth.uid() IS NOT NULL AND public.newsletter_unit_authority_internal(auth.uid(),p_unit)
  AND public.get_verified_unit_identity_internal(p_unit) IS NOT NULL
  AND EXISTS(SELECT FROM public.units u JOIN public.newsletter_delivery_activation a ON a.organization=u.organization
   WHERE u.id=p_unit);
$$;
REVOKE ALL ON FUNCTION public.can_open_unit_newsletters(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.can_open_unit_newsletters(bigint) TO authenticated;
