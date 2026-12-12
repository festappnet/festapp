-- Bind imported newsletter consent to the verified organizer and freeze its source through delivery.

-- SOURCE: newsletter/external_contacts.sql
-- Only newsletter_command may accept organizer attestations. Never transfer an
-- address or its evidence to a different verified organizer revision.
CREATE TABLE public.newsletter_external_contacts (
 id uuid PRIMARY KEY DEFAULT extensions.gen_random_uuid(),
 unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
 organizer_revision bigint NOT NULL,
 email text NOT NULL CHECK (public.email_address_is_valid(email)),
 first_name text CHECK (length(first_name) BETWEEN 1 AND 100 AND first_name !~ '[[:cntrl:]]'),
 last_name text CHECK (length(last_name) BETWEEN 1 AND 100 AND last_name !~ '[[:cntrl:]]'),
 email_digest bytea GENERATED ALWAYS AS (extensions.digest(lower(email),'sha256')) STORED,
 consented_at timestamptz NOT NULL,
 source text NOT NULL CHECK (length(source) BETWEEN 1 AND 200 AND source ~ '[^[:space:]]'),
 imported_by uuid NOT NULL,
 imported_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 CHECK (isfinite(consented_at) AND consented_at<=imported_at),
 UNIQUE(unit_id,organizer_revision,email_digest)
);
ALTER TABLE public.newsletter_external_contacts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.newsletter_external_contacts FROM PUBLIC,anon,authenticated,service_role;

ALTER TABLE public.newsletter_campaigns ADD COLUMN include_external boolean NOT NULL DEFAULT false;
ALTER TABLE public.newsletter_recipients ADD COLUMN external_id uuid
 REFERENCES public.newsletter_external_contacts(id) ON DELETE SET NULL,
 ADD CHECK (external_id IS NULL OR (order_id IS NULL AND NOT test));
CREATE INDEX newsletter_recipients_external_idx ON public.newsletter_recipients(external_id) WHERE external_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.newsletter_external_eligible_internal(p_unit bigint,p_identity jsonb,p_id uuid DEFAULT NULL)
RETURNS SETOF public.newsletter_external_contacts LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT e.* FROM public.newsletter_external_contacts e
 WHERE (p_id IS NULL OR e.id=p_id) AND e.unit_id=p_unit AND e.organizer_revision=(p_identity->>'revision')::bigint
  AND NOT EXISTS(SELECT FROM public.newsletter_optouts w WHERE w.unit_id=e.unit_id AND w.email_digest=e.email_digest)
  AND NOT EXISTS(SELECT FROM public.email_suppressions s WHERE s.recipient=lower(e.email));
$$;
REVOKE ALL ON FUNCTION public.newsletter_external_eligible_internal(bigint,jsonb,uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Resolve only the approved evidence, even when another source now contains the same address.
CREATE OR REPLACE FUNCTION public.newsletter_frozen_contact_internal(
 c public.newsletter_campaigns,p_identity jsonb,p_order bigint,p_external uuid
) RETURNS TABLE(email text,email_digest bytea) LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT f.email,f.email_digest
 FROM public.newsletter_contact_internal(p_order,c.form_ids,c.occasion,c.unit_id,p_identity) f
 WHERE p_order IS NOT NULL
 UNION ALL
 SELECT e.email,e.email_digest FROM public.newsletter_external_eligible_internal(c.unit_id,p_identity,p_external) e
 WHERE c.include_external AND p_external IS NOT NULL AND e.id=p_external;
$$;
REVOKE ALL ON FUNCTION public.newsletter_frozen_contact_internal(public.newsletter_campaigns,jsonb,bigint,uuid)
 FROM PUBLIC,anon,authenticated,service_role;

-- All withdrawals, including removals by a manager, use the same delivery fence.
CREATE OR REPLACE FUNCTION public.newsletter_suppress_internal(p_unit bigint,p_digest bytea)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
BEGIN
 PERFORM pg_advisory_xact_lock(public.newsletter_recipient_lock_key_internal(p_unit,p_digest));
 INSERT INTO public.newsletter_optouts(unit_id,email_digest,withdrawn_at)
 VALUES(p_unit,p_digest,clock_timestamp())
 ON CONFLICT(unit_id,email_digest) DO UPDATE SET withdrawn_at=greatest(newsletter_optouts.withdrawn_at,excluded.withdrawn_at);
 DELETE FROM public.newsletter_external_contacts WHERE unit_id=p_unit AND email_digest=p_digest;
END $$;
REVOKE ALL ON FUNCTION public.newsletter_suppress_internal(bigint,bytea) FROM PUBLIC,anon,authenticated,service_role;

-- The optional names are contact metadata only, never consent or delivery inputs.
CREATE OR REPLACE FUNCTION public.newsletter_contact_name_internal(p_value jsonb)
RETURNS text LANGUAGE plpgsql IMMUTABLE SET search_path=public,extensions AS $$
DECLARE v_name text;
BEGIN
 IF p_value IS NULL OR p_value='null'::jsonb THEN RETURN NULL; END IF;
 v_name:=p_value#>>'{}';
 IF jsonb_typeof(p_value)<>'string' OR v_name ~ E'[\u0001-\u001F\u007F-\u009F]' THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
 END IF;
 v_name:=nullif(regexp_replace(v_name,'^[[:space:]]+|[[:space:]]+$','','g'),'');
 IF length(v_name)>100 THEN RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input'; END IF;
 RETURN v_name;
END $$;
REVOKE ALL ON FUNCTION public.newsletter_contact_name_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_external_command_internal(
 p_actor uuid,p_unit bigint,p_identity jsonb,p_action text,p_input jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE v_offset integer; query text; v_digest bytea; v_revision bigint:=(p_identity->>'revision')::bigint;
 added integer:=0; row_data jsonb; address text; proof text; consent_time timestamptz; given_name text; family_name text;
 export_after uuid; export_as_of timestamptz;
BEGIN
 IF p_action='contacts' THEN
  v_offset:=coalesce((p_input->>'offset')::integer,0);
  query:=lower(btrim(coalesce(p_input->>'search','')));
  IF v_offset<0 OR length(query)>254 THEN RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input'; END IF;
  RETURN (WITH matches AS MATERIALIZED (
    SELECT id,email,first_name,last_name,source,consented_at FROM public.newsletter_external_eligible_internal(p_unit,p_identity)
    WHERE strpos(lower(email),query)>0
       OR strpos(lower(concat_ws(' ',first_name,last_name)),query)>0
       OR strpos(lower(concat_ws(' ',last_name,first_name)),query)>0
   ) SELECT jsonb_build_object('total',(SELECT count(*) FROM matches),'contacts',
     coalesce(jsonb_agg(jsonb_build_object('id',id,'email',email,'source',source,'consentedAt',consented_at,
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
   coalesce(jsonb_agg(jsonb_build_object('id',id,'email',email,'source',source,'consentedAt',consented_at,
    'firstName',first_name,'lastName',last_name) ORDER BY id),'[]'))
   FROM (SELECT id,email,first_name,last_name,source,consented_at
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
  consent_time:=(row_data->>'consentedAt')::timestamptz;
  IF consent_time>clock_timestamp() THEN RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input'; END IF;
  v_digest:=extensions.digest(lower(address),'sha256');
  PERFORM pg_advisory_xact_lock(public.newsletter_recipient_lock_key_internal(p_unit,v_digest));
  IF EXISTS(SELECT FROM public.newsletter_optouts WHERE unit_id=p_unit AND email_digest=v_digest)
     OR EXISTS(SELECT FROM public.email_suppressions WHERE recipient=lower(address)) THEN CONTINUE; END IF;
  INSERT INTO public.newsletter_external_contacts(unit_id,organizer_revision,email,first_name,last_name,consented_at,source,imported_by)
   VALUES(p_unit,v_revision,address,given_name,family_name,consent_time,proof,p_actor) ON CONFLICT DO NOTHING;
  IF FOUND THEN added:=added+1; END IF;
 END LOOP;
 RETURN jsonb_build_object('added',added,'skipped',jsonb_array_length(p_input->'contacts')-added);
EXCEPTION WHEN data_exception THEN RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
END $$;
REVOKE ALL ON FUNCTION public.newsletter_external_command_internal(uuid,bigint,jsonb,text,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: newsletter/commands.sql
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

CREATE OR REPLACE FUNCTION public.newsletter_campaign_summary_internal(c public.newsletter_campaigns)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',c.id,'title',c.title,'revision',c.revision,'state',c.state,
  'formIds',c.form_ids,'includeExternal',c.include_external,'senderId',c.sender_id,'queuedAt',c.queued_at,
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

CREATE OR REPLACE FUNCTION public.newsletter_command(p_actor uuid,p_occasion bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o public.occasions; c public.newsletter_campaigns; a public.newsletter_delivery_activation;
 v_campaign_id uuid; command_id uuid; forms bigint[]; use_external boolean; sender uuid; recipient text; audience jsonb;
 render_context jsonb; identity jsonb; binding text; v_title text; run public.newsletter_runs;
 remaining integer; preferred_sender uuid; mask bytea; audience_count integer; confirmation_key text;
BEGIN
 PERFORM public.require_service_role();
 IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' OR
    octet_length(p_input::text)>(CASE WHEN p_action='importContacts' THEN 256000 ELSE 90000 END) THEN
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
 IF p_action IN ('contacts','exportContacts','importContacts','updateContactNames','removeContact') THEN
  IF identity IS NULL OR NOT public.newsletter_collection_enabled_internal(o.features) THEN
   RAISE SQLSTATE 'PT403' USING MESSAGE='newsletter_unavailable';
  END IF;
  RETURN public.newsletter_external_command_internal(p_actor,o.unit,identity,p_action,p_input);
 END IF;
 IF p_action='list' OR (p_action='save' AND NOT p_input?'senderId') THEN
  SELECT d.id INTO preferred_sender FROM public.organizer_email_senders d
   LEFT JOIN public.organizer_email_sender_defaults prefs ON prefs.unit_id=d.unit_id
   WHERE d.unit_id=o.unit AND d.disabled_at IS NULL AND d.verified_at IS NOT NULL AND d.allow_newsletter
   ORDER BY (prefs.order_sender_id=d.id) DESC NULLS LAST,d.address,d.id LIMIT 1;
 END IF;
 IF p_action='list' THEN
  RETURN jsonb_build_object('available',a.organization IS NOT NULL AND identity IS NOT NULL AND public.newsletter_collection_enabled_internal(o.features),
   'preferredSenderId',preferred_sender,'verified',identity IS NOT NULL,'maxRecipients',public.newsletter_remaining_internal(a,p_actor,o.unit),'defaultFrom',a.default_from,
   'externalCount',CASE WHEN identity IS NOT NULL AND public.newsletter_collection_enabled_internal(o.features)
     THEN (SELECT count(*) FROM public.newsletter_external_eligible_internal(o.unit,identity)) ELSE 0 END,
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
   OR EXISTS(SELECT 1 FROM unnest(forms) f(id) WHERE NOT EXISTS(SELECT 1 FROM public.forms z WHERE z.id=f.id AND z.occasion=o.id))
   OR (sender IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.organizer_email_senders d
      WHERE d.id=sender AND d.unit_id=o.unit AND d.verified_at IS NOT NULL AND d.disabled_at IS NULL AND d.allow_newsletter))
   OR p_input->>'contentHash' IS NULL OR p_input->>'contentHash' !~ '^[0-9a-f]{64}$'
   OR jsonb_typeof(p_input->'content') IS DISTINCT FROM 'object' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_draft';
  END IF;
  IF c.id IS NULL THEN
   IF coalesce((p_input->>'revision')::int,0)<>0 THEN RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_stale_draft'; END IF;
   INSERT INTO public.newsletter_campaigns(id,occasion,organization,unit_id,actor,title,form_ids,include_external,sender_id,content_hash,content)
   VALUES(v_campaign_id,o.id,o.organization,o.unit,p_actor,v_title,forms,use_external,sender,p_input->>'contentHash',p_input->'content')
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
       AND e.unit_id=o.unit AND e.organizer_revision=(identity->>'revision')::bigint),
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
  INSERT INTO public.newsletter_recipients(campaign_id,run_id,order_id,external_id,email_digest)
   SELECT c.id,run.id,x.order_id,x.external_id,decode(x.digest,'hex') FROM jsonb_to_recordset(audience) AS x(order_id bigint,external_id uuid,digest text);
  PERFORM public.advance_newsletter_internal(c,true);
  SELECT * INTO STRICT c FROM public.newsletter_campaigns z WHERE z.id=v_campaign_id;
 END IF;
 RETURN public.newsletter_campaign_summary_internal(c);
END $$;
REVOKE ALL ON FUNCTION public.newsletter_command(uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.newsletter_command(uuid,bigint,text,jsonb) TO service_role;

-- SOURCE: newsletter/delivery.sql
CREATE OR REPLACE FUNCTION public.newsletter_intent_valid_internal(p_message public.email_messages)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(
  SELECT 1 FROM public.newsletter_recipients r JOIN public.newsletter_campaigns c ON c.id=r.campaign_id
  JOIN public.newsletter_runs run ON run.id=r.run_id AND run.campaign_id=c.id AND run.actor=p_message.producer_actor
  JOIN public.occasions o ON o.id=c.occasion AND o.unit=c.unit_id AND o.organization=c.organization
  JOIN public.newsletter_delivery_activation a ON a.organization=c.organization
  LEFT JOIN public.organizer_email_senders sd ON sd.id=run.sender_id AND sd.unit_id=c.unit_id
     AND sd.verified_at IS NOT NULL AND sd.disabled_at IS NULL AND sd.allow_newsletter
  CROSS JOIN LATERAL (SELECT public.get_verified_unit_identity_internal(c.unit_id) value OFFSET 0) identity
  WHERE r.id=(p_message.data->>'newsletter_recipient')::uuid AND c.occasion=p_message.occasion
    AND c.organization=p_message.organization AND c.unit_id=p_message.unit
    AND p_message.expires_at>now() AND c.state<>'stopped'
    AND public.newsletter_authority_internal(p_message.producer_actor,c.occasion)
    AND public.newsletter_collection_enabled_internal(o.features)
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
REVOKE ALL ON FUNCTION public.newsletter_intent_valid_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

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
REVOKE ALL ON FUNCTION public.try_lock_newsletter_intent_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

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
   'token',CASE WHEN NOT r.test THEN public.newsletter_token_internal(r.id) END,
   'customSender',run.sender_id IS NOT NULL,
   'senderChallenge',(SELECT challenge FROM public.organizer_email_senders WHERE id=run.sender_id));
END $$;
REVOKE ALL ON FUNCTION public.get_newsletter_render_context(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_newsletter_render_context(uuid,uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.withdraw_newsletter_consent(p_token text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE proof public.newsletter_unsubscribe_tokens; redeemed timestamptz;
BEGIN
 PERFORM public.require_service_role();
 IF p_token IS NULL OR p_token !~ '^[0-9a-f]{64}$' THEN RETURN; END IF;
 SELECT * INTO proof FROM public.newsletter_unsubscribe_tokens
  WHERE token_digest=extensions.digest(p_token,'sha256');
 IF NOT FOUND THEN RETURN; END IF;
 PERFORM pg_advisory_xact_lock(public.newsletter_recipient_lock_key_internal(proof.unit_id,proof.email_digest));
 UPDATE public.newsletter_unsubscribe_tokens SET redeemed_at=clock_timestamp()
  WHERE token_digest=proof.token_digest AND redeemed_at IS NULL RETURNING redeemed_at INTO redeemed;
 IF NOT FOUND THEN RETURN; END IF;
 PERFORM public.newsletter_suppress_internal(proof.unit_id,proof.email_digest);
END $$;
REVOKE ALL ON FUNCTION public.withdraw_newsletter_consent(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.withdraw_newsletter_consent(text) TO service_role;
