-- Record distinct newsletter activity consent and select a policy at the existing send fence.

-- SOURCE: newsletter/activity_tracking.sql
ALTER TABLE public.newsletter_delivery_activation
 ADD COLUMN activity_tracking_enabled boolean NOT NULL DEFAULT false;
ALTER TABLE public.form_newsletter_consents
 ADD COLUMN activity_consent_version integer CHECK (activity_consent_version=1);
ALTER TABLE public.newsletter_external_contacts
 ADD COLUMN activity_consented_at timestamptz,
 ADD COLUMN activity_consent_source text,
 ADD COLUMN activity_consent_version integer,
 ADD CHECK ((activity_consented_at IS NULL AND activity_consent_source IS NULL AND activity_consent_version IS NULL) OR
  (activity_consented_at IS NOT NULL AND isfinite(activity_consented_at)
   AND activity_consent_source IS NOT NULL AND length(activity_consent_source) BETWEEN 1 AND 200
   AND activity_consent_version IS NOT NULL AND activity_consent_version=1));

ALTER TABLE public.newsletter_unsubscribe_tokens ADD COLUMN activity_redeemed_at timestamptz;

CREATE TABLE public.newsletter_activity_optouts (
 unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
 email_digest bytea NOT NULL,
 withdrawn_at timestamptz NOT NULL,
 PRIMARY KEY(unit_id,email_digest)
);
ALTER TABLE public.newsletter_activity_optouts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.newsletter_activity_optouts FROM PUBLIC,anon,authenticated,service_role;

-- Resolve only the source already bound to this recipient. The existing send
-- fence holds its evidence and the same recipient lock as activity withdrawal.
CREATE OR REPLACE FUNCTION public.newsletter_activity_allowed_internal(m public.email_messages)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(
  SELECT FROM public.newsletter_recipients r
  JOIN public.newsletter_campaigns c ON c.id=r.campaign_id AND c.organization=m.organization AND c.unit_id=m.unit AND c.occasion=m.occasion
  JOIN public.newsletter_delivery_activation a ON a.organization=c.organization AND a.activity_tracking_enabled
  JOIN public.newsletter_runs run ON run.id=r.run_id AND run.campaign_id=c.id
  LEFT JOIN public.form_newsletter_consents f ON f.order_id=r.order_id AND f.unit_id=c.unit_id
   AND f.email_digest=r.email_digest AND to_jsonb(f.organizer_revision)=run.render_context->'organizerRevision'
   AND f.activity_consent_version=1
  LEFT JOIN public.newsletter_external_contacts e ON e.id=r.external_id AND e.unit_id=c.unit_id
   AND e.email_digest=r.email_digest AND to_jsonb(e.organizer_revision)=run.render_context->'organizerRevision'
   AND e.activity_consent_version=1
  LEFT JOIN public.newsletter_activity_optouts opt ON opt.unit_id=c.unit_id AND opt.email_digest=r.email_digest
  WHERE m.message_kind='newsletter' AND r.message_id=m.message_id AND NOT r.test
   AND coalesce(f.consented_at,e.activity_consented_at)>coalesce(opt.withdrawn_at,'-infinity'::timestamptz)
 );
$$;
REVOKE ALL ON FUNCTION public.newsletter_activity_allowed_internal(public.email_messages)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.withdraw_newsletter_activity(p_token text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE proof public.newsletter_unsubscribe_tokens;
BEGIN
 PERFORM public.require_service_role();
 IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' THEN RETURN; END IF;
 SELECT * INTO proof FROM public.newsletter_unsubscribe_tokens
  WHERE token_digest=extensions.digest(p_token,'sha256');
 IF NOT FOUND THEN RETURN; END IF;
 PERFORM pg_advisory_xact_lock(public.newsletter_recipient_lock_key_internal(proof.unit_id,proof.email_digest));
 UPDATE public.newsletter_unsubscribe_tokens SET activity_redeemed_at=clock_timestamp()
 WHERE token_digest=proof.token_digest AND activity_redeemed_at IS NULL;
 IF NOT FOUND THEN RETURN; END IF;
 INSERT INTO public.newsletter_activity_optouts(unit_id,email_digest,withdrawn_at)
 VALUES(proof.unit_id,proof.email_digest,clock_timestamp())
 ON CONFLICT(unit_id,email_digest) DO UPDATE SET withdrawn_at=greatest(newsletter_activity_optouts.withdrawn_at,excluded.withdrawn_at);
END $$;
REVOKE ALL ON FUNCTION public.withdraw_newsletter_activity(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.withdraw_newsletter_activity(text) TO service_role;

-- SOURCE: eshop_forms/newsletter_consent.sql
CREATE OR REPLACE FUNCTION public.capture_form_newsletter_consent_internal(
  p_order bigint, p_choice jsonb
) RETURNS void LANGUAGE sql VOLATILE SET search_path=public,extensions AS $$
  INSERT INTO public.form_newsletter_consents(
    order_id,form_id,unit_id,email_digest,consent_version,locale,
    organizer_revision,organizer_name,privacy_url,activity_consent_version
  )
  SELECT ord.id,f.id,u.id,extensions.digest(lower(btrim(ord.data->>'email')),'sha256'),1,
    CASE WHEN p_choice->>'locale' IN ('cs','de','en','es','pl','sk','uk') THEN p_choice->>'locale' ELSE 'en' END,
    (identity.value->>'revision')::bigint,identity.value->>'legalName',settings.value->>'privacy_url',
    CASE WHEN p_choice->'activityConsentVersion'='1'::jsonb THEN 1 END
  FROM eshop.orders ord
  JOIN public.forms f ON f.id=ord.form
  JOIN public.occasions o ON o.id=f.occasion
  JOIN public.units u ON u.id=o.unit AND u.organization=o.organization
  CROSS JOIN LATERAL (SELECT public.get_verified_unit_identity_internal(u.id) AS value OFFSET 0) identity
  CROSS JOIN LATERAL (SELECT public.normalize_form_metadata_internal(f.data)->'newsletter' AS value OFFSET 0) settings
  WHERE ord.id=p_order
    AND NOT public.is_demo_occasion(o.id)
    AND public.newsletter_collection_enabled_internal(o.features)
    AND settings.value->'enabled'='true'::jsonb
    AND p_choice->'version'='1'::jsonb
    AND p_choice->'unitId'=identity.value->'unitId'
    AND p_choice->'organizerRevision'=identity.value->'revision'
    AND p_choice->'privacyUrl'=settings.value->'privacy_url'
    AND settings.value->>'privacy_url' ~ '^https://[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?([/?#][^[:space:][:cntrl:]]*)?$'
    AND ord.data->>'email' IS NOT NULL AND btrim(ord.data->>'email')<>''
  ON CONFLICT (order_id) DO NOTHING;
$$;
REVOKE ALL ON FUNCTION public.capture_form_newsletter_consent_internal(bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: newsletter/external_contacts.sql
CREATE OR REPLACE FUNCTION public.newsletter_external_command_internal(
 p_actor uuid,p_unit bigint,p_identity jsonb,p_action text,p_input jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE v_offset integer; query text; v_digest bytea; v_revision bigint:=(p_identity->>'revision')::bigint;
 added integer:=0; activity_updated integer:=0; row_data jsonb; address text; proof text; consent_time timestamptz; given_name text; family_name text;
 export_after uuid; export_as_of timestamptz;
BEGIN
 IF p_action='contacts' THEN
  v_offset:=coalesce((p_input->>'offset')::integer,0);
  query:=lower(btrim(coalesce(p_input->>'search','')));
  IF v_offset<0 OR length(query)>254 THEN RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input'; END IF;
  RETURN (WITH matches AS MATERIALIZED (
    SELECT id,email,first_name,last_name,source,consented_at,activity_consented_at,activity_consent_source FROM public.newsletter_external_eligible_internal(p_unit,p_identity)
    WHERE strpos(lower(email),query)>0
       OR strpos(lower(concat_ws(' ',first_name,last_name)),query)>0
       OR strpos(lower(concat_ws(' ',last_name,first_name)),query)>0
   ) SELECT jsonb_build_object('total',(SELECT count(*) FROM matches),'contacts',
     coalesce(jsonb_agg(jsonb_build_object('id',id,'email',email,'source',source,'consentedAt',consented_at,'activityConsentedAt',activity_consented_at,'activityConsentSource',activity_consent_source,
      'firstName',first_name,'lastName',last_name)
      ORDER BY lower(email),id),'[]')) FROM (SELECT * FROM matches ORDER BY lower(email),id LIMIT 100 OFFSET v_offset) page);
 ELSIF p_action='exportContacts' THEN
  IF (p_input?'afterId') IS DISTINCT FROM (p_input?'asOf') THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
  END IF;
  export_after:=(p_input->>'afterId')::uuid;
  export_as_of:=coalesce((p_input->>'asOf')::timestamptz,clock_timestamp());
  IF NOT isfinite(export_as_of) OR export_as_of>clock_timestamp() THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
  END IF;
  -- Keep the import cutoff stable and recheck withdrawals on every page.
  RETURN (SELECT jsonb_build_object('asOf',export_as_of,'contacts',
   coalesce(jsonb_agg(jsonb_build_object('id',id,'email',email,'source',source,'consentedAt',consented_at,'activityConsentedAt',activity_consented_at,'activityConsentSource',activity_consent_source,
    'firstName',first_name,'lastName',last_name) ORDER BY id),'[]'))
   FROM (SELECT id,email,first_name,last_name,source,consented_at,activity_consented_at,activity_consent_source
    FROM public.newsletter_external_eligible_internal(p_unit,p_identity) e
    WHERE e.imported_at<=export_as_of AND (export_after IS NULL OR e.id>export_after)
    ORDER BY e.id LIMIT 100) page);
 ELSIF p_action='updateContactNames' THEN
  IF NOT (p_input ?& ARRAY['contactId','firstName','lastName']) OR p_input->>'contactId' IS NULL THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
  END IF;
  given_name:=public.newsletter_contact_name_internal(p_input->'firstName');
  family_name:=public.newsletter_contact_name_internal(p_input->'lastName');
  UPDATE public.newsletter_external_contacts SET first_name=given_name,last_name=family_name
   WHERE unit_id=p_unit AND organizer_revision=v_revision AND id=(p_input->>'contactId')::uuid;
  RETURN jsonb_build_object('updated',FOUND);
 ELSIF p_action='removeContact' THEN
  SELECT email_digest INTO v_digest FROM public.newsletter_external_contacts
   WHERE unit_id=p_unit AND organizer_revision=v_revision AND id=(p_input->>'contactId')::uuid;
  IF NOT FOUND THEN RETURN '{"removed":false}'::jsonb; END IF;
  PERFORM public.newsletter_suppress_internal(p_unit,v_digest);
  RETURN '{"removed":true}'::jsonb;
 END IF;
 IF p_action<>'importContacts' OR p_input->'consentConfirmed' IS DISTINCT FROM 'true'::jsonb
    OR jsonb_typeof(p_input->'contacts') IS DISTINCT FROM 'array' THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
 END IF;
 IF jsonb_array_length(p_input->'contacts') NOT BETWEEN 1 AND 100 THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
 END IF;
 -- Stable lock order for overlapping batches. Duplicate rows never replace evidence.
 FOR row_data IN SELECT item FROM jsonb_array_elements(p_input->'contacts') WITH ORDINALITY AS rows(item,pos)
   ORDER BY lower(btrim(item->>'email')),pos
 LOOP
  address:=btrim(row_data->>'email');
  proof:=btrim(row_data->>'source');
  IF jsonb_typeof(row_data->'email') IS DISTINCT FROM 'string' OR NOT public.email_address_is_valid(address)
     OR jsonb_typeof(row_data->'source') IS DISTINCT FROM 'string' OR length(proof) NOT BETWEEN 1 AND 200
     OR proof !~ '[^[:space:]]' OR jsonb_typeof(row_data->'consentedAt') IS DISTINCT FROM 'string'
     OR row_data->>'consentedAt' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,6})?Z$' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
  END IF;
  given_name:=public.newsletter_contact_name_internal(row_data->'firstName');
  family_name:=public.newsletter_contact_name_internal(row_data->'lastName');
  IF row_data ? 'activityConsentedAt' OR row_data ? 'activityConsentSource' THEN
   IF row_data->'activityConsentVersion' IS DISTINCT FROM '1'::jsonb
    OR jsonb_typeof(row_data->'activityConsentSource') IS DISTINCT FROM 'string'
    OR length(btrim(row_data->>'activityConsentSource')) NOT BETWEEN 1 AND 200
    OR jsonb_typeof(row_data->'activityConsentedAt') IS DISTINCT FROM 'string'
    OR row_data->>'activityConsentedAt' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,6})?Z$'
    OR (row_data->>'activityConsentedAt')::timestamptz>clock_timestamp() THEN
    RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
   END IF;
  END IF;
  consent_time:=(row_data->>'consentedAt')::timestamptz;
  IF consent_time>clock_timestamp() THEN RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input'; END IF;
  v_digest:=extensions.digest(lower(address),'sha256');
  PERFORM pg_advisory_xact_lock(public.newsletter_recipient_lock_key_internal(p_unit,v_digest));
  IF EXISTS(SELECT FROM public.newsletter_optouts WHERE unit_id=p_unit AND email_digest=v_digest)
     OR EXISTS(SELECT FROM public.email_suppressions WHERE recipient=lower(address)) THEN CONTINUE; END IF;
  INSERT INTO public.newsletter_external_contacts(unit_id,organizer_revision,email,first_name,last_name,consented_at,source,imported_by,
   activity_consented_at,activity_consent_source,activity_consent_version)
   VALUES(p_unit,v_revision,address,given_name,family_name,consent_time,proof,p_actor,
    (row_data->>'activityConsentedAt')::timestamptz,btrim(row_data->>'activityConsentSource'),
    CASE WHEN row_data?'activityConsentedAt' THEN 1 END) ON CONFLICT DO NOTHING;
  IF FOUND THEN
   added:=added+1;
  ELSIF row_data?'activityConsentedAt' THEN
   UPDATE public.newsletter_external_contacts e
    SET activity_consented_at=(row_data->>'activityConsentedAt')::timestamptz,
     activity_consent_source=btrim(row_data->>'activityConsentSource'),activity_consent_version=1
    WHERE e.unit_id=p_unit AND e.organizer_revision=v_revision AND e.email_digest=v_digest
     AND (row_data->>'activityConsentedAt')::timestamptz>coalesce(e.activity_consented_at,'-infinity'::timestamptz);
   IF FOUND THEN activity_updated:=activity_updated+1; END IF;
  END IF;
 END LOOP;
 RETURN jsonb_build_object('added',added,'skipped',jsonb_array_length(p_input->'contacts')-added-activity_updated)
  ||CASE WHEN activity_updated>0 THEN jsonb_build_object('activityUpdated',activity_updated) ELSE '{}'::jsonb END;
EXCEPTION WHEN data_exception THEN RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
END $$;
REVOKE ALL ON FUNCTION public.newsletter_external_command_internal(uuid,bigint,jsonb,text,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: newsletter/delivery.sql
CREATE OR REPLACE FUNCTION public.get_newsletter_render_context(p_message uuid,p_token uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE m public.email_messages; r public.newsletter_recipients; run public.newsletter_runs;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message AND message_kind='newsletter'
   AND lease_token=p_token AND workflow_state='preparing' AND lease_until>now();
 IF NOT FOUND OR NOT public.newsletter_intent_valid_internal(m) THEN RETURN NULL; END IF;
 SELECT * INTO STRICT r FROM public.newsletter_recipients WHERE id=(m.data->>'newsletter_recipient')::uuid;
 SELECT * INTO STRICT run FROM public.newsletter_runs WHERE id=r.run_id;
 RETURN run.render_context||jsonb_build_object(
   'content',run.content,'test',r.test,
   'activityAllowed',public.newsletter_activity_allowed_internal(m),
   'token',CASE WHEN NOT r.test THEN public.newsletter_token_internal(r.id) END,
   'customSender',run.sender_id IS NOT NULL,
   'senderChallenge',(SELECT challenge FROM public.organizer_email_senders WHERE id=run.sender_id));
END $$;
REVOKE ALL ON FUNCTION public.get_newsletter_render_context(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_newsletter_render_context(uuid,uuid) TO service_role;

-- SOURCE: emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.begin_email_send(p_attempt uuid,p_token uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_attempt public.email_attempts; v_row public.email_messages; v_cap public.email_capacity; v_rate numeric; v_daily numeric; v_used numeric; v_detail text; v_retry integer; v_bulk_fenced boolean:=true;
BEGIN
 PERFORM public.require_service_role();
 PERFORM 1 FROM public.notification_center_email_profiles p JOIN public.email_messages m ON m.recipient_user=p.recipient
 JOIN public.email_attempts a ON a.message_id=m.message_id WHERE a.attempt_id=p_attempt AND m.message_kind='admin_notification_digest' FOR UPDATE OF p;

 PERFORM public.payment_policy_fence_internal(m.organization) FROM public.email_messages m
 JOIN public.email_attempts a ON a.message_id=m.message_id WHERE a.attempt_id=p_attempt AND m.order_id IS NOT NULL;
 PERFORM 1 FROM public.forms f JOIN public.sale_opening_campaigns c ON c.form_id=f.id
  JOIN public.email_messages m ON m.data->>'campaign_id'=c.id::text
  JOIN public.email_attempts a ON a.message_id=m.message_id
  WHERE a.attempt_id=p_attempt AND m.message_kind IN ('sale_opening_opened') FOR UPDATE OF f;
 SELECT m.* INTO v_row FROM public.email_messages m JOIN public.email_attempts a ON a.message_id=m.message_id
  WHERE a.attempt_id=p_attempt AND a.lease_token=p_token AND a.state='preparing' AND m.message_kind IN ('buyer_notice','newsletter');
 IF FOUND THEN
  v_bulk_fenced:=CASE WHEN v_row.message_kind='newsletter' THEN public.try_lock_newsletter_intent_internal(v_row)
   ELSE public.try_lock_buyer_email_intent_internal(v_row) END;
 END IF;
 SELECT * INTO v_cap FROM public.email_capacity FOR UPDATE;
 SELECT * INTO v_attempt FROM public.email_attempts WHERE attempt_id=p_attempt;
 SELECT * INTO v_row FROM public.email_messages WHERE message_id=v_attempt.message_id;
 IF v_row.order_id IS NOT NULL THEN PERFORM 1 FROM eshop.orders WHERE id=v_row.order_id FOR UPDATE; END IF;
 SELECT * INTO v_attempt FROM public.email_attempts WHERE attempt_id=p_attempt FOR UPDATE;
 SELECT * INTO v_row FROM public.email_messages WHERE message_id=v_attempt.message_id FOR UPDATE;
 IF v_attempt.lease_token IS DISTINCT FROM p_token OR v_row.lease_token IS DISTINCT FROM p_token THEN RAISE EXCEPTION 'stale_email_attempt'; END IF;
 IF v_attempt.state<>'preparing' THEN RETURN jsonb_build_object('disposition','replay','state',v_attempt.state); END IF;
 IF v_row.workflow_state<>'preparing' OR v_row.lease_until<=now() OR v_row.prepared IS NULL THEN RAISE EXCEPTION 'stale_email_attempt'; END IF;
 IF NOT v_bulk_fenced THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now()+interval '1 second',
   lease_token=NULL,lease_until=NULL,last_error='source_lock_deferred' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='source_lock_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 IF NOT public.email_intent_valid(v_row) OR EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(v_row.recipient)) THEN
  UPDATE public.email_messages SET last_error=CASE WHEN v_row.message_kind='admin_notification_digest' AND v_row.recipient IS DISTINCT FROM public.get_user_delivery_email(v_row.recipient_user) THEN 'destination_changed' ELSE 'intent_invalid' END,workflow_state=CASE WHEN EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(v_row.recipient)) THEN 'suppressed' ELSE 'cancelled' END WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now() WHERE attempt_id=p_attempt;
  PERFORM public.notification_center_email_internal(v_row.message_id);
  RETURN jsonb_build_object('disposition','cancelled');
 END IF;
 -- A partial acceptance can change a queued offer after its rendered snapshot
 -- was cached. Re-render within this same queue before granting a send permit.
 IF v_row.message_kind='waitlist_offer' AND
  (v_row.post_action->>'waitlist_pending_count')::bigint IS DISTINCT FROM
  (SELECT count(*) FROM eshop.waitlist_offer_slots
   WHERE offer_id=(v_row.data->>'offer_id')::uuid AND outcome='pending') THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now(),
   prepared=NULL,prepared_hash=NULL,prepared_at=NULL,
   post_action=post_action-'waitlist_pending_count',lease_token=NULL,lease_until=NULL,
   last_error='offer_snapshot_changed' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),
   error_code='offer_snapshot_changed' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 -- Only unstarted provider attempts can discard a stale Wallet snapshot.
 IF v_row.message_kind='order_tickets' AND v_row.post_action->>'wallet_fingerprint'
  IS DISTINCT FROM public.ticket_wallet_fingerprint(v_row.occasion) THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now(),prepared=NULL,prepared_hash=NULL,prepared_at=NULL,
   post_action=post_action-'wallet_fingerprint',lease_token=NULL,lease_until=NULL,last_error='wallet_snapshot_changed' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='wallet_snapshot_changed' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 BEGIN
 v_rate:=CASE WHEN v_cap.shared_account THEN least(v_cap.max_rate*0.8,v_cap.allocated_rate) ELSE v_cap.max_rate*0.8 END*v_cap.rate_factor;
 v_daily:=CASE WHEN v_cap.shared_account THEN least(v_cap.daily_quota,v_cap.allocated_daily) ELSE v_cap.daily_quota END*0.9;
 -- Count all local starts since snapshot plus provider's rolling usage; conservative during drift.
 SELECT count(*) INTO v_used FROM public.email_attempts WHERE began_at>now()-interval '24 hours' AND (began_at>v_cap.quota_at OR state IN ('sending','unknown')) AND state IN ('sending','accepted','unknown');
 IF v_cap.paused OR v_cap.quota_at IS NULL OR v_cap.quota_at<now()-interval '15 minutes' OR v_rate IS NULL OR v_rate<=0 OR v_daily IS NULL
 OR (v_cap.shared_account AND (v_cap.allocated_rate IS NULL OR v_cap.allocated_daily IS NULL)) OR v_cap.provider_sent_24h+v_used>=v_daily
 OR (v_row.message_kind IN ('buyer_notice','newsletter') AND (
     v_cap.provider_sent_24h+v_used>=public.buyer_email_daily_ceiling_internal(v_cap)
     OR EXISTS(SELECT 1 FROM public.email_messages m WHERE m.message_kind IN ('buyer_notice','newsletter')
       AND m.workflow_state='sending' AND m.lease_until>now())
     OR EXISTS(SELECT 1 FROM public.email_messages m WHERE m.admission_class IN ('auth','commitment','transactional')
       AND ((m.workflow_state IN ('pending','retry_wait') AND m.target_time<=now())
         OR (m.workflow_state='preparing' AND m.lease_until>now()))
       AND (m.expires_at IS NULL OR m.expires_at>now()))))
 OR (v_row.message_kind='newsletter' AND (EXISTS(
   SELECT 1 FROM public.email_attempts a JOIN public.email_messages m ON m.message_id=a.message_id
   WHERE a.began_at>clock_timestamp()-interval '1 second' AND m.message_kind='newsletter'
 ) OR EXISTS(
   SELECT 1 FROM public.email_messages m WHERE m.organization=v_row.organization AND m.message_kind='newsletter'
    AND m.complained_at>now()-interval '24 hours'
 )))
 OR v_cap.next_send_at>now() OR v_cap.circuit_until>now()
 OR (v_cap.provider_outage_streak>0 AND v_cap.probe_until>now())
 OR (SELECT count(*) FROM public.email_messages WHERE workflow_state='sending' AND lease_until>now())>=v_cap.max_sending THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=greatest(now()+interval '1 second',coalesce(v_cap.next_send_at,now()),coalesce(v_cap.circuit_until,now()),coalesce(v_cap.probe_until,now())),lease_token=NULL,lease_until=NULL,last_error='capacity_deferred' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='capacity_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 -- Recipient admission at enqueue does not protect against many future intents
 -- converging on one date. Meter the actual fenced send, with separate essential
 -- classes so ordinary bulk cannot consume Auth or accepted-order capacity.
 BEGIN
  PERFORM public.charge_email_send_recipient_internal_v1(v_row);
 EXCEPTION WHEN SQLSTATE 'PT429' THEN
  GET STACKED DIAGNOSTICS v_detail=PG_EXCEPTION_DETAIL;
  v_retry:=greatest(coalesce((v_detail::jsonb->>'retryAfterSeconds')::integer,60),1);
  UPDATE public.email_messages SET workflow_state='pending',target_time=now()+make_interval(secs=>v_retry),lease_token=NULL,lease_until=NULL,last_error='recipient_deferred' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='recipient_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END;
 UPDATE public.email_capacity SET next_send_at=clock_timestamp()+make_interval(secs=>(1/v_rate)::double precision),
 probe_until=CASE WHEN provider_outage_streak>0 THEN now()+interval '90 seconds' ELSE NULL END,
 probe_attempt=CASE WHEN provider_outage_streak>0 THEN p_attempt ELSE NULL END WHERE singleton;
 IF v_row.message_kind='admin_notification_digest' THEN
  WITH context AS MATERIALIZED(SELECT public.notification_center_email_context_internal(v_row.notification_dispatch_id,v_row.recipient_user) value),
  decision AS MATERIALIZED(SELECT CASE
   WHEN value IS NULL OR jsonb_array_length(value->'items')=0 THEN 'cancelled'
   WHEN value->>'address' IS DISTINCT FROM v_row.recipient THEN 'destination_changed'
   WHEN value->>'fingerprint' IS DISTINCT FROM v_row.post_action->>'notification_fingerprint' THEN 'snapshot_changed'
   ELSE 'send' END action FROM context),
  attempt AS(UPDATE public.email_attempts SET state=CASE WHEN decision.action='send' THEN 'sending' ELSE 'cancelled' END,
   began_at=CASE WHEN decision.action='send' THEN now() END,
   error_code=CASE WHEN decision.action<>'send' THEN decision.action END FROM decision WHERE attempt_id=p_attempt)
  UPDATE public.email_messages SET workflow_state=CASE WHEN decision.action='send' THEN 'sending' WHEN decision.action='snapshot_changed' THEN 'pending' ELSE 'cancelled' END,
   prepared=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared END,
   prepared_hash=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared_hash END,
   prepared_at=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared_at END,
   post_action=CASE WHEN decision.action='snapshot_changed' THEN post_action-'notification_fingerprint' ELSE post_action END,
   attempt_count=attempt_count+(decision.action='send')::integer,
   last_error=CASE WHEN decision.action<>'send' THEN decision.action END,
   lease_token=CASE WHEN decision.action='send' THEN lease_token END,
   lease_until=CASE WHEN decision.action='send' THEN lease_until END
   FROM decision WHERE id=v_row.id RETURNING last_error INTO v_detail;
  IF v_detail IS NOT NULL THEN
   RAISE SQLSTATE 'PN001' USING MESSAGE=v_detail;
  END IF;
 ELSE
  UPDATE public.email_attempts SET state='sending',began_at=now() WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state='sending',attempt_count=attempt_count+1,
   tracking_policy=CASE WHEN v_row.message_kind<>'newsletter' THEN tracking_policy
    WHEN v_row.post_action->>'tracking_policy' IN ('open','engagement')
     AND public.newsletter_activity_allowed_internal(v_row) THEN v_row.post_action->>'tracking_policy'
    ELSE 'disabled' END
   WHERE id=v_row.id RETURNING tracking_policy INTO v_row.tracking_policy;
 END IF;
 RETURN jsonb_build_object('disposition','send','message',to_jsonb(v_row));
 EXCEPTION WHEN SQLSTATE 'PN001' THEN
  -- Metering, capacity reservation and final state changes roll back together.
  GET STACKED DIAGNOSTICS v_detail=MESSAGE_TEXT;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code=v_detail WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state=CASE WHEN v_detail='snapshot_changed' THEN 'pending' ELSE 'cancelled' END,
   target_time=now(),prepared=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared END,
   prepared_hash=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared_hash END,
   prepared_at=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared_at END,
   post_action=post_action-'notification_fingerprint',lease_token=NULL,lease_until=NULL,last_error=v_detail WHERE id=v_row.id;
  RETURN jsonb_build_object('disposition',CASE WHEN v_detail='snapshot_changed' THEN 'deferred' ELSE 'cancelled' END);
 END;

END $$;
