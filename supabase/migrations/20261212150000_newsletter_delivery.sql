-- Newsletter campaigns use the canonical email queue with a separate SES sender.

-- SOURCE: organizer_email/schema.sql
CREATE TABLE public.organizer_email_senders (
  id uuid PRIMARY KEY DEFAULT extensions.gen_random_uuid(),
  unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
  address text NOT NULL CHECK (public.email_address_is_valid(address) AND address=lower(address)),
  domain text GENERATED ALWAYS AS (split_part(address,'@',2)) STORED,
  challenge text NOT NULL DEFAULT encode(extensions.gen_random_bytes(24),'hex'),
  created_at timestamptz NOT NULL DEFAULT now(),
  dkim_records jsonb NOT NULL DEFAULT '[]'::jsonb,
  verified_at timestamptz,
  allow_newsletter boolean NOT NULL DEFAULT true,
  disabled_at timestamptz,
  UNIQUE (unit_id,address)
);
CREATE INDEX organizer_email_senders_domain_idx ON public.organizer_email_senders(domain,unit_id)
  WHERE verified_at IS NOT NULL AND disabled_at IS NULL;

CREATE TABLE public.organizer_email_sender_defaults (
  unit_id bigint PRIMARY KEY REFERENCES public.units(id) ON DELETE CASCADE,
  order_sender_id uuid REFERENCES public.organizer_email_senders(id) ON DELETE SET NULL
);
ALTER TABLE public.organizer_email_senders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.organizer_email_sender_defaults ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.organizer_email_senders,public.organizer_email_sender_defaults
 FROM PUBLIC,anon,authenticated,service_role;

ALTER TABLE public.email_attempts ADD COLUMN submitted_from text,
  ADD COLUMN sender_resolution text CHECK(sender_resolution IN ('organizer','platform_fallback'));

-- SOURCE: organizer_email/provisioning.sql
-- The provisioning worker calls this after checking the exact DNS proof and SES identity.
CREATE OR REPLACE FUNCTION public.verify_organizer_email_sender(p_sender uuid,p_challenge text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE s public.organizer_email_senders;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO s FROM public.organizer_email_senders WHERE id=p_sender FOR UPDATE;
 IF NOT FOUND OR s.challenge IS DISTINCT FROM p_challenge OR s.disabled_at IS NOT NULL THEN RETURN false; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('newsletter-sender:'||s.domain,0));
 IF EXISTS(SELECT 1 FROM public.organizer_email_senders d
   WHERE d.domain=s.domain AND d.unit_id<>s.unit_id AND d.verified_at IS NOT NULL AND d.disabled_at IS NULL) THEN
  RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_sender_domain_in_use';
 END IF;
 IF public.get_verified_unit_identity_internal(s.unit_id) IS NULL THEN RETURN false; END IF;
 UPDATE public.organizer_email_senders SET verified_at=clock_timestamp() WHERE id=s.id;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.verify_organizer_email_sender(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.verify_organizer_email_sender(uuid,text) TO service_role;

CREATE OR REPLACE FUNCTION public.stage_organizer_email_sender_dkim(p_sender uuid,p_challenge text,p_records jsonb)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE s public.organizer_email_senders; value jsonb; token text;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO s FROM public.organizer_email_senders WHERE id=p_sender FOR UPDATE;
 IF NOT FOUND OR s.challenge IS DISTINCT FROM p_challenge OR s.disabled_at IS NOT NULL THEN RETURN false; END IF;
 IF jsonb_typeof(p_records) IS DISTINCT FROM 'array' OR jsonb_array_length(p_records)<>3 THEN RETURN false; END IF;
 FOR value IN SELECT element FROM jsonb_array_elements(p_records) element LOOP
   token:=split_part(value->>'name','.',1);
   IF token IS NULL OR token !~ '^[a-z0-9]{20,64}$'
     OR (value->>'name') IS DISTINCT FROM token||'._domainkey.'||s.domain
     OR (value->>'value') !~ ('^'||token||'[.]dkim([.][a-z0-9-]+)*[.]amazonses[.]com$')
     OR (value->>'value') IS NULL THEN RETURN false; END IF;
 END LOOP;
 UPDATE public.organizer_email_senders SET dkim_records=p_records WHERE id=s.id;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.stage_organizer_email_sender_dkim(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.stage_organizer_email_sender_dkim(uuid,text,jsonb) TO service_role;

-- SOURCE: organizer_email/settings.sql
CREATE OR REPLACE FUNCTION public.manage_organizer_email_senders(p_unit bigint,p_action text,p_input jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_verified boolean; v_address text; v_sender public.organizer_email_senders;
BEGIN
 IF auth.uid() IS NULL OR NOT coalesce(public.get_is_manager_on_unit(p_unit),false)
   OR public.is_demo_unit(p_unit) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_forbidden';
 END IF;
 IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' OR octet_length(p_input::text)>4096 THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_input';
 END IF;
 IF p_action<>'list' THEN
  -- Serialize address changes and defaults for this organizer.
  PERFORM 1 FROM public.units WHERE id=p_unit FOR UPDATE;
  PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=p_unit FOR SHARE;
  IF NOT coalesce(public.get_is_manager_on_unit(p_unit),false) THEN
   RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_forbidden';
  END IF;
 END IF;
 v_verified:=public.get_verified_unit_identity_internal(p_unit) IS NOT NULL;
 IF p_action='request' THEN
  IF NOT v_verified THEN RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_verification_required'; END IF;
  v_address:=lower(btrim(p_input->>'address'));
  IF public.email_address_is_valid(v_address) IS NOT TRUE OR length(v_address)>254
   OR split_part(v_address,'@',2) !~ '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.])+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
   OR split_part(v_address,'@',2) ~ '(^|[.])(festapp[.]net|vstupenky[.]online)$' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_sender';
  END IF;
  SELECT * INTO v_sender FROM public.organizer_email_senders WHERE unit_id=p_unit AND address=v_address;
  IF NOT FOUND OR v_sender.disabled_at IS NOT NULL THEN
   IF (SELECT count(*) FROM public.organizer_email_senders WHERE unit_id=p_unit AND disabled_at IS NULL)>=10 THEN
    RAISE SQLSTATE 'PT429' USING MESSAGE='organizer_email_sender_limit';
   END IF;
   INSERT INTO public.organizer_email_senders(unit_id,address,challenge)
   VALUES(p_unit,v_address,coalesce((SELECT challenge FROM public.organizer_email_senders
     WHERE unit_id=p_unit AND domain=split_part(v_address,'@',2) AND disabled_at IS NULL
     ORDER BY created_at LIMIT 1),encode(extensions.gen_random_bytes(24),'hex')))
   ON CONFLICT(unit_id,address) DO UPDATE SET challenge=excluded.challenge,verified_at=NULL,disabled_at=NULL,dkim_records='[]';
  END IF;
 ELSIF p_action IN ('disable','newsletter','order_default') THEN
  IF p_input->>'senderId' IS NOT NULL THEN
   SELECT * INTO v_sender FROM public.organizer_email_senders
   WHERE id=(p_input->>'senderId')::uuid AND unit_id=p_unit AND disabled_at IS NULL FOR UPDATE;
   IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='organizer_email_sender_missing'; END IF;
  END IF;
  IF p_action='disable' AND v_sender.id IS NOT NULL THEN
   UPDATE public.organizer_email_senders SET disabled_at=clock_timestamp() WHERE id=v_sender.id;
   UPDATE public.organizer_email_sender_defaults SET order_sender_id=NULL WHERE unit_id=p_unit AND order_sender_id=v_sender.id;
  ELSIF p_action='newsletter' AND v_sender.id IS NOT NULL AND jsonb_typeof(p_input->'enabled')='boolean' THEN
   IF p_input->'enabled'='true'::jsonb AND (NOT v_verified OR v_sender.verified_at IS NULL) THEN
    RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_verification_required';
   END IF;
   UPDATE public.organizer_email_senders SET allow_newsletter=(p_input->>'enabled')::boolean WHERE id=v_sender.id;
  ELSIF p_action='order_default' THEN
   IF v_sender.id IS NOT NULL AND (NOT v_verified OR v_sender.verified_at IS NULL) THEN
    RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_verification_required';
   END IF;
   INSERT INTO public.organizer_email_sender_defaults(unit_id,order_sender_id) VALUES(p_unit,v_sender.id)
   ON CONFLICT(unit_id) DO UPDATE SET order_sender_id=excluded.order_sender_id;
  ELSE
   RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_input';
  END IF;
 ELSIF p_action<>'list' THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_input';
 END IF;
 RETURN jsonb_build_object('verified',v_verified,
  'orderSenderId',(SELECT order_sender_id FROM public.organizer_email_sender_defaults WHERE unit_id=p_unit),
  'senders',coalesce((SELECT jsonb_agg(jsonb_build_object(
    'id',d.id,'address',d.address,'verified',d.verified_at IS NOT NULL,'allowNewsletter',d.allow_newsletter,
    'dnsName','_festapp-newsletter.'||d.domain,'dnsValue',d.challenge,'dkimRecords',d.dkim_records) ORDER BY d.address)
    FROM public.organizer_email_senders d WHERE d.unit_id=p_unit AND d.disabled_at IS NULL),'[]'));
END $$;
REVOKE ALL ON FUNCTION public.manage_organizer_email_senders(bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.manage_organizer_email_senders(bigint,text,jsonb) TO authenticated;

-- SOURCE: organizer_email/order_delivery.sql
CREATE OR REPLACE FUNCTION public.organizer_order_sender_internal(p_unit bigint,p_organization bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',s.id,'address',s.address,'challenge',s.challenge,
  'verifiedAt',s.verified_at,'organizerRevision',identity.value->'revision')
 FROM public.organizer_email_sender_defaults prefs
 JOIN public.units u ON u.id=prefs.unit_id AND u.organization=p_organization
 JOIN public.organizer_email_senders s ON s.id=prefs.order_sender_id AND s.unit_id=u.id
 CROSS JOIN LATERAL (SELECT public.get_verified_unit_identity_internal(u.id) value OFFSET 0) identity
 WHERE prefs.unit_id=p_unit AND s.disabled_at IS NULL AND s.verified_at IS NOT NULL AND identity.value IS NOT NULL
   AND NOT public.is_demo_unit(u.id);
$$;
REVOKE ALL ON FUNCTION public.organizer_order_sender_internal(bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_organizer_order_email_sender(p_message uuid,p_token uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN (
  SELECT jsonb_build_object('sender',public.organizer_order_sender_internal(o.unit,m.organization),
    'priorResolution',(SELECT a.sender_resolution FROM public.email_attempts a
      WHERE a.message_id=m.message_id AND a.lease_token IS DISTINCT FROM p_token AND a.sender_resolution IS NOT NULL
      ORDER BY a.began_at DESC,a.attempt_id DESC LIMIT 1))
  FROM public.email_messages m
  JOIN public.occasions o ON o.id=m.occasion AND o.unit=m.unit AND o.organization=m.organization
  JOIN eshop.orders ord ON ord.id=m.order_id AND ord.occasion=o.id
  WHERE m.message_id=p_message AND m.lease_token=p_token AND m.lease_until>now()
   AND m.workflow_state IN ('preparing','sending') AND NOT public.is_demo_occasion(o.id)
   AND m.message_kind IN ('order_confirmation','order_reminder','order_payment_notice','order_update','order_storno','order_tickets')
 );
END $$;
REVOKE ALL ON FUNCTION public.get_organizer_order_email_sender(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_organizer_order_email_sender(uuid,uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.record_organizer_order_sender_attempt(p_attempt uuid,p_token uuid,p_address text,p_resolution text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 IF public.email_address_is_valid(p_address) IS NOT TRUE OR p_resolution NOT IN ('organizer','platform_fallback') THEN
  RETURN false;
 END IF;
 UPDATE public.email_attempts a SET submitted_from=p_address,sender_resolution=p_resolution
 FROM public.email_messages m WHERE a.attempt_id=p_attempt AND a.lease_token=p_token AND a.state='sending'
   AND a.submitted_from IS NULL AND m.message_id=a.message_id AND m.lease_token=p_token
   AND m.lease_until>now() AND m.order_id IS NOT NULL
   AND m.message_kind IN ('order_confirmation','order_reminder','order_payment_notice','order_update','order_storno','order_tickets');
 RETURN FOUND;
END $$;
REVOKE ALL ON FUNCTION public.record_organizer_order_sender_attempt(uuid,uuid,text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.record_organizer_order_sender_attempt(uuid,uuid,text,text) TO service_role;

-- SOURCE: newsletter/schema.sql
CREATE TABLE public.newsletter_delivery_activation (
  organization bigint PRIMARY KEY REFERENCES public.organizations(id) ON DELETE CASCADE,
  generation uuid NOT NULL DEFAULT extensions.gen_random_uuid(),
  default_from text NOT NULL CHECK (public.email_address_is_valid(default_from)),
  max_recipients integer NOT NULL CHECK (max_recipients BETWEEN 1 AND 100),
  max_daily integer NOT NULL CHECK (max_daily BETWEEN 1 AND 2000)
);

CREATE TABLE public.newsletter_campaigns (
  id uuid PRIMARY KEY,
  occasion bigint NOT NULL REFERENCES public.occasions(id) ON DELETE CASCADE,
  organization bigint NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
  actor uuid NOT NULL,
  title text NOT NULL,
  form_ids bigint[] NOT NULL,
  sender_id uuid REFERENCES public.organizer_email_senders(id),
  revision integer NOT NULL DEFAULT 1,
  state text NOT NULL DEFAULT 'draft' CHECK (state IN ('draft','queued','stopped')),
  content_hash text NOT NULL,
  content jsonb NOT NULL,
  preview_hash text,
  previewed_at timestamptz,
  confirm_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  queued_at timestamptz
);
CREATE INDEX newsletter_campaigns_history_idx ON public.newsletter_campaigns(occasion,created_at DESC,id);

-- Keep a withdrawal link usable even after its originating campaign is removed.
CREATE TABLE public.newsletter_unsubscribe_tokens (
  token_digest bytea PRIMARY KEY,
  unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
  email_digest bytea NOT NULL,
  redeemed_at timestamptz
);

CREATE TABLE public.newsletter_token_secret (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  secret bytea NOT NULL
);
INSERT INTO public.newsletter_token_secret(secret) VALUES(extensions.gen_random_bytes(32));

CREATE TABLE public.newsletter_runs (
  id uuid PRIMARY KEY,
  campaign_id uuid NOT NULL REFERENCES public.newsletter_campaigns(id) ON DELETE CASCADE,
  actor uuid NOT NULL,
  sender_id uuid REFERENCES public.organizer_email_senders(id),
  content jsonb NOT NULL,
  render_context jsonb NOT NULL,
  expires_at timestamptz NOT NULL
);

CREATE TABLE public.newsletter_recipients (
  id uuid PRIMARY KEY DEFAULT extensions.gen_random_uuid(),
  campaign_id uuid NOT NULL REFERENCES public.newsletter_campaigns(id) ON DELETE CASCADE,
  run_id uuid NOT NULL REFERENCES public.newsletter_runs(id) ON DELETE CASCADE,
  order_id bigint REFERENCES eshop.orders(id) ON DELETE SET NULL,
  email_digest bytea NOT NULL,
  test boolean NOT NULL DEFAULT false,
  request_id uuid,
  message_id uuid UNIQUE,
  CHECK ((test AND request_id IS NOT NULL) OR (NOT test AND request_id IS NULL))
);
CREATE UNIQUE INDEX newsletter_recipient_dedupe_idx ON public.newsletter_recipients(campaign_id,email_digest) WHERE NOT test;
CREATE UNIQUE INDEX newsletter_test_dedupe_idx ON public.newsletter_recipients(campaign_id,request_id) WHERE test;

ALTER TABLE public.newsletter_delivery_activation ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.newsletter_campaigns ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.newsletter_unsubscribe_tokens ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.newsletter_token_secret ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.newsletter_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.newsletter_recipients ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.newsletter_delivery_activation,public.newsletter_campaigns,
  public.newsletter_unsubscribe_tokens,public.newsletter_token_secret,
  public.newsletter_runs,public.newsletter_recipients FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: newsletter/policy.sql
CREATE OR REPLACE FUNCTION public.newsletter_authority_internal(p_actor uuid,p_occasion bigint)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(
  SELECT 1 FROM public.occasions o JOIN public.units u ON u.id=o.unit AND u.organization=o.organization
  JOIN public.unit_users um ON um.unit=u.id AND um."user"=p_actor
  JOIN public.occasion_users om ON om.occasion=o.id AND om."user"=p_actor
  WHERE o.id=p_occasion AND NOT public.is_demo_unit(u.id) AND NOT public.is_demo_occasion(o.id)
    AND public.active_membership(um.is_manager,false)
    AND public.order_read_rule(om.is_editor_order_view,false,false)
 );
$$;
REVOKE ALL ON FUNCTION public.newsletter_authority_internal(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_contact_internal(p_order bigint,p_forms bigint[],p_occasion bigint,p_unit bigint,p_identity jsonb)
RETURNS TABLE(email text,email_digest bytea,consented_at timestamptz)
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT address.value,c.email_digest,c.consented_at
 FROM public.form_newsletter_consents c
 JOIN eshop.orders ord ON ord.id=c.order_id AND ord.occasion=p_occasion AND ord.form=c.form_id
 JOIN public.forms f ON f.id=c.form_id AND f.occasion=p_occasion
 LEFT JOIN public.newsletter_optouts opt ON opt.unit_id=c.unit_id AND opt.email_digest=c.email_digest
 CROSS JOIN LATERAL (SELECT btrim(ord.data->>'email') value OFFSET 0) address
 WHERE c.order_id=p_order AND c.form_id=ANY(p_forms) AND c.unit_id=p_unit
   AND c.organizer_revision=(p_identity->>'revision')::bigint
   AND public.normalize_form_metadata_internal(f.data)#>'{newsletter,enabled}'='true'::jsonb
   AND c.privacy_url=public.normalize_form_metadata_internal(f.data)#>>'{newsletter,privacy_url}'
   AND public.email_address_is_valid(address.value)
   AND extensions.digest(lower(address.value),'sha256')=c.email_digest
   AND (opt.withdrawn_at IS NULL OR c.consented_at>opt.withdrawn_at)
   AND NOT EXISTS(SELECT 1 FROM public.email_suppressions s WHERE s.recipient=lower(address.value));
$$;
REVOKE ALL ON FUNCTION public.newsletter_contact_internal(bigint,bigint[],bigint,bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_render_snapshot_internal(p_campaign public.newsletter_campaigns)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('title',o.title,'organizer',identity.value->>'legalName',
  'organizerRevision',identity.value->'revision','replyTo',identity.value->>'contactEmail',
  'activationGeneration',a.generation,'senderVerifiedAt',sd.verified_at,
  'locale',coalesce(o.data->>'language',org.data->>'DEFAULT_LANGUAGE','cs'),
  'tone',public.resolve_communication_tone(u.data->>'communication_tone'),
  'privacyUrls',(SELECT coalesce(jsonb_agg(DISTINCT value),'[]') FROM (
    SELECT public.normalize_form_metadata_internal(f.data)#>>'{newsletter,privacy_url}' value
    FROM public.forms f WHERE f.id=ANY(p_campaign.form_ids) AND f.occasion=o.id
   ) notices WHERE value IS NOT NULL),
  'wrapperHtml',banner.state->>'wrapperHtml','bannerUrl',nullif(banner.state->>'effectiveUrl',''),
  'from',CASE WHEN p_campaign.sender_id IS NULL THEN a.default_from ELSE sd.address END)
 FROM public.occasions o JOIN public.units u ON u.id=o.unit AND u.organization=o.organization
 JOIN public.organizations org ON org.id=o.organization
 JOIN public.newsletter_delivery_activation a ON a.organization=o.organization
 LEFT JOIN public.organizer_email_senders sd ON sd.id=p_campaign.sender_id AND sd.unit_id=u.id
   AND sd.verified_at IS NOT NULL AND sd.disabled_at IS NULL AND sd.allow_newsletter
 CROSS JOIN LATERAL (SELECT public.get_verified_unit_identity_internal(u.id) value OFFSET 0) identity
 CROSS JOIN LATERAL (SELECT public.get_email_banner_state_internal(
  jsonb_build_object('organization',o.organization,'unit',o.unit,'occasion',o.id)) state OFFSET 0) banner
 WHERE o.id=p_campaign.occasion AND u.id=p_campaign.unit_id AND org.id=p_campaign.organization
   AND public.newsletter_collection_enabled_internal(o.features)
   AND public.email_address_is_valid(identity.value->>'contactEmail')
   AND (p_campaign.sender_id IS NULL OR sd.id IS NOT NULL);
$$;
REVOKE ALL ON FUNCTION public.newsletter_render_snapshot_internal(public.newsletter_campaigns) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_token_internal(p_recipient uuid)
RETURNS text LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT encode(extensions.hmac(convert_to(p_recipient::text,'UTF8'),secret,'sha256'),'hex')
 FROM public.newsletter_token_secret;
$$;
REVOKE ALL ON FUNCTION public.newsletter_token_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_recipient_lock_key_internal(p_unit bigint,p_digest bytea)
RETURNS bigint LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT hashtextextended('newsletter:'||p_unit||':'||encode(p_digest,'hex'),0);
$$;
REVOKE ALL ON FUNCTION public.newsletter_recipient_lock_key_internal(bigint,bytea) FROM PUBLIC,anon,authenticated,service_role;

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
     SELECT 1 FROM public.newsletter_contact_internal(r.order_id,c.form_ids,c.occasion,c.unit_id,identity.value) answer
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
 IF NOT r.test THEN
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
 INSERT INTO public.newsletter_optouts(unit_id,email_digest,withdrawn_at)
 VALUES(proof.unit_id,proof.email_digest,redeemed)
 ON CONFLICT(unit_id,email_digest) DO UPDATE SET withdrawn_at=greatest(newsletter_optouts.withdrawn_at,excluded.withdrawn_at);
END $$;
REVOKE ALL ON FUNCTION public.withdraw_newsletter_consent(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.withdraw_newsletter_consent(text) TO service_role;

-- SOURCE: newsletter/commands.sql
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

-- SOURCE: others/email_template_commands.sql
CREATE OR REPLACE FUNCTION public.get_email_template_preview_context(
 p_entity_type text,p_entity_id bigint,p_organization bigint,p_unit bigint,p_code text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE context jsonb; catalog jsonb; result jsonb;
BEGIN
 context:=public.check_email_template_scope_internal(p_entity_type,p_entity_id,p_organization,p_unit);
 catalog:=public.get_email_template_catalog(p_entity_type,p_entity_id,p_organization,p_unit,p_code);
 result:=public.get_email_template_and_wrapper(p_code,context)||jsonb_build_object('context',context);
 IF p_code IN ('TICKET_ORDER_CONFIRMATION','TICKET_ORDER_REMINDER','TICKET_ORDER_PAYMENT_DONE','TICKET_ORDER_UPDATE','TICKET_ORDER_STORNO')
   AND context->>'unit' IS NOT NULL THEN
  result:=result||jsonb_build_object('senderAddress',public.organizer_order_sender_internal(
    (context->>'unit')::bigint,(context->>'organization')::bigint)->>'address');
 END IF;
 IF octet_length(result::text)>1048576 THEN RAISE program_limit_exceeded USING MESSAGE='email preview too large'; END IF;
 PERFORM public.check_email_template_scope_internal(p_entity_type,p_entity_id,p_organization,p_unit);
 RETURN result;
END $$;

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
    WHERE r.id=(p_data->>'newsletter_recipient')::uuid AND c.occasion=v_occ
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
CREATE OR REPLACE FUNCTION public.email_intent_valid(p_message public.email_messages) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_order eshop.orders; v_pi eshop.payment_info; v_occ public.occasions; v_form public.forms; v_feature jsonb; v_deposit jsonb; v_template_epoch bigint; template_audit jsonb; bank_enabled boolean;
BEGIN
 IF p_message.message_kind='newsletter' THEN
  PERFORM public.require_service_role();
  RETURN public.newsletter_intent_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='buyer_notice' THEN
  PERFORM public.require_service_role();
  RETURN public.buyer_email_intent_valid_internal(p_message,clock_timestamp());
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='MEASUREMENT_APPROVAL_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM analytics.unit_measurement_request q JOIN public.units u ON u.id=q.unit
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE q.unit=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND q.revision=coalesce((p_message.data->>'request_revision')::integer,1)
    AND public.unit_measurement_approval_internal(u.id)->'approved'='false'::jsonb
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 -- Messages queued by older releases expire without notifying anyone.
 IF p_message.message_kind='custom' AND p_message.code='META_CAPI_APPROVAL_REQUEST' THEN
  RETURN false;
 END IF;
 IF p_message.message_kind='admin_notification_digest' THEN
  RETURN p_message.recipient IS NOT DISTINCT FROM public.get_user_delivery_email(p_message.recipient_user)
   AND coalesce(jsonb_array_length(public.notification_center_email_context_internal(p_message.notification_dispatch_id,p_message.recipient_user)->'items'),0)>0;
 END IF;

 PERFORM public.require_service_role();
 IF public.is_demo_occasion(p_message.occasion) THEN RETURN false; END IF;
 IF p_message.expires_at<=now() THEN RETURN false; END IF;
 IF p_message.message_kind='sign_in' AND EXISTS(SELECT 1 FROM public.occasion_users ou
   WHERE ou.occasion=p_message.occasion AND ou."user"=p_message.recipient_user AND (ou.is_editor OR ou.is_editor_view OR ou.is_manager)) THEN
  RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_INVITATION' THEN
  RETURN EXISTS(SELECT 1 FROM public.access_invitations i WHERE i.message_id=p_message.message_id
   AND i.accepted_at IS NULL AND public.access_invitation_valid_internal_v1(i)
   AND i.email=p_message.recipient AND i.occasion IS NOT DISTINCT FROM p_message.occasion AND i.unit=p_message.unit AND i.organization=p_message.organization);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_ACCESS_NOTICE' THEN
  RETURN public.can_manage_member_access_as_actor_internal_v1(p_message.producer_actor,
   CASE WHEN p_message.occasion IS NULL THEN 'unit' ELSE 'occasion' END,coalesce(p_message.occasion,p_message.unit))
   AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
   AND CASE WHEN p_message.occasion IS NULL THEN EXISTS(SELECT 1 FROM public.unit_users WHERE unit=p_message.unit AND "user"=p_message.recipient_user)
    ELSE EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=p_message.occasion AND "user"=p_message.recipient_user) END;
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND p.status='pending'
    AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_APPROVED' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organizations o ON o.id=u.organization
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND o.data->'UNIT_VERIFICATION_APPROVAL_EMAIL'='true'::jsonb
    AND p.status='verified' AND p.reviewed_organization_id=u.organization AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
    AND ((p.reviewed_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.organization_users ou
     WHERE ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin))
    OR (p.submitted_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.unit_users uu
     WHERE uu.unit=u.id AND uu."user"=p_message.recipient_user AND uu.is_manager))));
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_confirmation' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_opened' THEN
  RETURN public.sale_opening_intent_valid_internal(p_message);
 END IF;
 IF p_message.order_id IS NULL THEN
  IF p_message.recipient_user IS NOT NULL AND p_message.message_kind<>'deletion_complete' THEN
   IF p_message.message_kind<>'gotrue' AND public.get_user_delivery_email(p_message.recipient_user) IS DISTINCT FROM p_message.recipient THEN RETURN false; END IF;
   IF p_message.data ? 'sign_in_code_version' AND NOT EXISTS(SELECT 1 FROM public.sign_in_codes WHERE user_id=p_message.recipient_user AND version::text=p_message.data->>'sign_in_code_version' AND expires_at>now() AND consumed_at IS NULL AND attempts<5) THEN RETURN false; END IF;
   IF p_message.data ? 'password_version' AND NOT EXISTS(SELECT 1 FROM auth.users WHERE id=p_message.recipient_user AND encode(extensions.digest(encrypted_password,'sha256'),'hex')=p_message.data->>'password_version') THEN RETURN false; END IF;
   IF p_message.data ? 'reset_hash' AND NOT EXISTS(SELECT 1 FROM public.user_reset_token WHERE "user"=p_message.recipient_user AND encode(extensions.digest(token::text,'sha256'),'hex')=p_message.data->>'reset_hash') THEN RETURN false; END IF;
  END IF;
  IF p_message.data ? 'deletion_request' AND NOT EXISTS(SELECT 1 FROM public.account_deletion_requests WHERE id=(p_message.data->>'deletion_request')::uuid AND status IN ('email_pending','email_sent') AND expires_at>now()) THEN RETURN false; END IF;
  IF p_message.data ? 'google_attempt' AND NOT EXISTS(SELECT 1 FROM public.external_login_attempts WHERE id=(p_message.data->>'google_attempt')::uuid AND mailbox_hash=p_message.data->>'mailbox_hash' AND expires_at>now() AND NOT mailbox_verified) THEN RETURN false; END IF;
  RETURN true;
 END IF;
 SELECT * INTO v_order FROM eshop.orders WHERE id=p_message.order_id;
 IF v_order.id IS NULL OR v_order.occasion<>p_message.occasion THEN RETURN false; END IF;
 IF p_message.data->>'repair_payment_fingerprint' IS NOT NULL AND p_message.data->>'repair_payment_fingerprint' IS DISTINCT FROM public.order_email_payment_fingerprint(v_order.id) THEN RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN
  RETURN v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.order_overview_sources s JOIN eshop.waitlist_capabilities c USING(token_hash)
   WHERE s.command_id=(p_message.data->>'order_overview_command')::uuid AND c.kind='order_view'
   AND c.order_id=v_order.id AND c.form_id=v_order.form AND c.organization_id=p_message.organization
   AND c.revoked_at IS NULL AND c.expires_at>now() AND s.expires_at=c.expires_at);
 END IF;
 IF p_message.message_kind='waitlist_confirmation' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='waitlist_offer' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.waitlist_offers w JOIN eshop.waitlist_offer_slots s ON s.offer_id=w.id
   WHERE w.id=(p_message.data->>'offer_id')::uuid AND w.order_id=v_order.id AND w.expires_at>clock_timestamp() AND s.outcome='pending');
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  v_template_epoch:=coalesce((SELECT e.revision FROM eshop.payment_template_epochs e WHERE e.occasion_id=v_order.occasion),0);
  bank_enabled:=coalesce(public.payment_method_policy_enabled_internal(v_occ.unit,'bank'),false);
  IF p_message.data ? 'paymentTemplateEpoch' THEN
   IF (p_message.data->>'paymentTemplateEpoch')::bigint IS DISTINCT FROM v_template_epoch THEN RETURN false; END IF;
  ELSIF p_message.prepared IS NOT NULL AND (NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method)) THEN
   -- An encrypted legacy snapshot has no attestation for the current template.
   -- Preserve it as audit; a new authorized preparation must replace the intent.
   RETURN false;
  END IF;
  IF NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method) THEN
   template_audit:=public.payment_template_audit_internal(v_order.occasion);
   IF template_audit->'compatible' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  END IF;
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice') THEN
  IF p_message.data#>>'{collectionAction,policyRevision}' IS NULL THEN RETURN false; END IF;
  IF public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}' THEN RETURN false; END IF;
 END IF;
 IF p_message.data#>'{collectionAction,allowed}'='true'::jsonb THEN
 IF (
  public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb OR
  public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}') THEN RETURN false; END IF;
 END IF;
 IF p_message.message_kind='order_storno' THEN RETURN true; END IF;
 IF v_order.state IN ('storno','expired','preparing_payment') THEN RETURN false; END IF;
 IF p_message.message_kind='order_tickets'
  AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x."order"=v_order.id AND public.ticket_transfer_completed_internal(x.ticket))
  AND NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.tickets t ON t.id=x.ticket
    WHERE x."order"=v_order.id AND t.state IN ('paid','sent','used') AND NOT public.ticket_transfer_completed_internal(t.id)) THEN
  RETURN false;
 END IF;
 IF p_message.message_kind IN ('order_payment_notice','order_tickets') THEN
  IF EXISTS(SELECT 1 FROM eshop.payment_info WHERE id=v_order.payment_info AND public.payment_method_is_online_internal(payment_method))
   AND public.provider_order_payment_projection_internal(v_order.id)->>'admissionState' IS DISTINCT FROM 'valid' THEN RETURN false; END IF;
  RETURN v_order.state IN ('paid','sent') AND v_order.email_payment_version=p_message.source_version
   AND (p_message.data->>'manual'='true' OR v_order.data->>'email'=p_message.recipient);
 END IF;
 IF p_message.message_kind='order_confirmation' THEN
  RETURN public.order_checkout_email_kind_internal(v_order.id)='order_confirmation'
   AND v_order.state IN ('ordered','paid') AND v_order.email_payment_version=p_message.source_version
   AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='order_reminder' THEN
  IF public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  IF v_pi.payment_method<>'bank' OR v_pi.data#>>'{payment_policy,mode}'='none' THEN RETURN false; END IF;
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_form FROM public.forms WHERE id=v_order.form;
  SELECT x INTO v_feature FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='form';
  SELECT x INTO v_deposit FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='deposit';
  IF p_message.target_time<now()-interval '7 days' OR p_message.source_version IS DISTINCT FROM v_pi.email_reminder_version
   OR coalesce((v_feature->>'is_enabled')::boolean,false)=false
   OR coalesce((v_form.data->>'is_reminder_enabled')::boolean,(v_feature->>'reminder_is_enabled')::boolean,true)=false THEN RETURN false; END IF;
  IF (p_message.data->>'is_deposit_reminder')::boolean IS TRUE THEN
   RETURN v_order.state IN ('paid','sent') AND v_pi.deposit_amount IS NOT NULL AND coalesce(v_pi.paid,0)-coalesce(v_pi.returned,0)<v_pi.amount
    AND (v_deposit->>'is_enabled')::boolean IS TRUE AND v_deposit->>'deposit_deadline' IS DISTINCT FROM 'on_site';
  END IF;
  RETURN v_order.state='ordered' AND v_pi.deadline IS NOT NULL AND coalesce((v_pi.data->>'current_version_reminded')::boolean,false)=false;
 END IF;
 RETURN true;
END $$;
CREATE OR REPLACE FUNCTION public.claim_email() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_row public.email_messages; v_cap public.email_capacity; v_attempt uuid; v_token uuid:=extensions.gen_random_uuid(); v_wait integer;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO v_cap FROM public.email_capacity FOR UPDATE;
 PERFORM public.recover_email_leases();
 UPDATE public.email_capacity SET heartbeat_at=now() WHERE singleton;
 IF v_cap.paused OR v_cap.quota_at IS NULL OR v_cap.quota_at<now()-interval '15 minutes' OR v_cap.circuit_until>now()
  OR (SELECT count(*) FROM public.email_messages WHERE workflow_state='preparing' AND lease_until>now())>=v_cap.max_preparing THEN RETURN NULL; END IF;
 SELECT (x->>'base_limit')::integer INTO v_wait FROM jsonb_array_elements(public.abuse_effective_rules_v1('email.dispatch',NULL,NULL)->'rules') x;
 IF v_wait IS NULL THEN RAISE configuration_limit_exceeded USING MESSAGE='abuse_policy_missing'; END IF;
 SELECT * INTO v_row FROM public.email_messages m
 WHERE workflow_state IN ('pending','retry_wait') AND target_time<=now()
 AND (m.prepared IS NOT NULL OR m.message_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue','order_confirmation')
  OR (SELECT count(*) FROM public.email_messages heavy WHERE heavy.workflow_state='preparing' AND heavy.lease_until>now() AND heavy.prepared IS NULL
   AND heavy.message_kind NOT IN ('registration','sign_in','reset_password','google_mailbox','gotrue','order_confirmation'))<greatest(1,v_cap.max_preparing-1))
 AND (m.message_kind NOT IN ('buyer_notice','newsletter') OR NOT EXISTS(
  SELECT 1 FROM public.email_messages bulk WHERE bulk.message_kind IN ('buyer_notice','newsletter')
   AND bulk.workflow_state='preparing' AND bulk.lease_until>now()))
 AND NOT EXISTS(SELECT 1 FROM public.email_messages prior WHERE prior.order_id=m.order_id AND prior.message_kind='order_confirmation'
  AND m.message_kind<>'order_confirmation' AND prior.workflow_state NOT IN ('accepted','cancelled','expired'))
 ORDER BY CASE WHEN m.message_kind='newsletter' THEN 95 WHEN m.message_kind='buyer_notice' THEN 90 WHEN m.message_kind='admin_notification_digest' THEN 80 WHEN m.created_at<=now()-make_interval(secs=>v_wait) THEN 0 ELSE priority END,
 (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.organization=m.organization AND served.last_claimed_at IS NOT NULL) NULLS FIRST,
 CASE WHEN m.unit IS NULL THEN (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.organization=m.organization AND served.unit IS NULL AND served.last_claimed_at IS NOT NULL)
 ELSE (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.unit=m.unit AND served.last_claimed_at IS NOT NULL) END NULLS FIRST,target_time,id FOR UPDATE SKIP LOCKED LIMIT 1;
 IF v_row.id IS NULL THEN RETURN NULL; END IF;
 IF NOT public.email_intent_valid(v_row) THEN
  UPDATE public.email_messages SET workflow_state=CASE WHEN expires_at<=now() THEN 'expired' ELSE 'cancelled' END,last_error=CASE WHEN v_row.message_kind='admin_notification_digest' AND v_row.recipient IS DISTINCT FROM public.get_user_delivery_email(v_row.recipient_user) THEN 'destination_changed' ELSE 'intent_invalid' END WHERE id=v_row.id;
  RETURN jsonb_build_object('skipped',true);
 END IF;
 IF v_row.message_kind='admin_notification_digest' AND v_row.prepared IS NULL THEN
  PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.notification.prepare',NULL,NULL),
   jsonb_build_object('global','all','recipient',v_row.recipient_user::text));
 END IF;
 UPDATE public.email_messages SET workflow_state='preparing',last_claimed_at=now(),lease_token=v_token,lease_until=now()+interval '90 seconds' WHERE id=v_row.id RETURNING * INTO v_row;
 INSERT INTO public.email_attempts(message_id,lease_token,state) VALUES(v_row.message_id,v_token,'preparing') RETURNING attempt_id INTO v_attempt;
 RETURN to_jsonb(v_row)||jsonb_build_object('attempt_id',v_attempt);
END $$;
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
  UPDATE public.email_messages SET workflow_state='sending',attempt_count=attempt_count+1 WHERE id=v_row.id;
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
CREATE OR REPLACE FUNCTION public.finish_email_attempt(p_attempt uuid,p_token uuid,p_outcome text,p_provider_id text DEFAULT NULL,p_error text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_a public.email_attempts; v_m public.email_messages; v_delay integer;
BEGIN
 PERFORM public.require_service_role();
 PERFORM 1 FROM public.email_capacity FOR UPDATE;
 SELECT * INTO v_a FROM public.email_attempts WHERE attempt_id=p_attempt FOR UPDATE;
 SELECT * INTO v_m FROM public.email_messages WHERE message_id=v_a.message_id FOR UPDATE;
 IF v_a.lease_token IS DISTINCT FROM p_token OR v_m.lease_token IS DISTINCT FROM p_token THEN RAISE EXCEPTION 'stale_email_completion'; END IF;
 IF v_a.state='accepted' THEN RETURN; END IF;
 IF p_outcome NOT IN ('accepted','retry','dead','unknown','preparation_failed') THEN RAISE EXCEPTION 'invalid_email_outcome'; END IF;
 IF p_outcome='accepted' AND (p_provider_id IS NULL OR v_a.state NOT IN ('sending','unknown')) THEN RAISE EXCEPTION 'invalid_email_acceptance'; END IF;
 IF p_outcome IN ('retry','dead','unknown') AND v_a.state<>'sending' THEN RAISE EXCEPTION 'invalid_email_failure'; END IF;
 IF p_outcome='preparation_failed' AND v_a.state<>'preparing' THEN RAISE EXCEPTION 'invalid_email_preparation_failure'; END IF;
 IF v_m.message_kind IN ('buyer_notice','newsletter') AND p_outcome='preparation_failed' AND NOT public.email_intent_valid(v_m) THEN
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='intent_invalid' WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state='cancelled',last_error='intent_invalid',
   lease_token=NULL,lease_until=NULL WHERE id=v_m.id;
  RETURN;
 END IF;
 IF p_outcome='accepted' THEN
  UPDATE public.email_capacity SET provider_outage_streak=0,probe_until=NULL,probe_attempt=NULL,circuit_until=NULL WHERE probe_attempt=p_attempt;
  UPDATE public.email_attempts SET state='accepted',provider_message_id=p_provider_id,finished_at=now() WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state='accepted',provider_message_id=p_provider_id,accepted_at=coalesce(accepted_at,now()),last_error=NULL WHERE id=v_m.id;
 ELSE
  v_delay:=(ARRAY[15,60,300,1800,7200])[least(greatest(v_m.attempt_count,1),5)];
  UPDATE public.email_attempts SET state=CASE WHEN p_outcome='unknown' THEN 'unknown' ELSE 'not_accepted' END,error_code=p_error,finished_at=now() WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state=CASE WHEN p_outcome='unknown' THEN 'unknown' WHEN p_outcome='dead' OR attempt_count+CASE WHEN p_outcome='preparation_failed' THEN 1 ELSE 0 END>=8 THEN 'dead' ELSE 'retry_wait' END,
   attempt_count=attempt_count+CASE WHEN p_outcome='preparation_failed' THEN 1 ELSE 0 END,
   target_time=now()+make_interval(secs=>v_delay*(0.8+random()*0.4)),last_error=left(p_error,100),lease_until=NULL WHERE id=v_m.id;
  IF p_outcome='unknown' THEN UPDATE public.email_capacity SET provider_outage_streak=least(provider_outage_streak+1,10),
   probe_until=NULL,probe_attempt=NULL,circuit_until=now()+make_interval(secs=>least(300,30*power(2,least(provider_outage_streak,4)))::double precision) WHERE singleton; END IF;
  PERFORM public.notification_center_email_internal(v_m.message_id);
  IF p_error='throttled' THEN UPDATE public.email_capacity SET rate_factor=greatest(rate_factor/2,0.01),probe_until=NULL,probe_attempt=NULL,circuit_until=now()+interval '15 seconds' WHERE singleton; END IF;
 END IF;
 PERFORM public.reconcile_email_events();
 PERFORM public.notification_center_email_internal(v_m.message_id);
END $$;
CREATE OR REPLACE FUNCTION public.recover_email_delivery() RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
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
   AND NOT EXISTS(SELECT 1 FROM public.newsletter_recipients r JOIN public.email_messages m ON m.message_id=r.message_id
     WHERE r.run_id=run.id AND m.workflow_state IN ('pending','retry_wait','blocked','preparing','sending','unknown'));
 PERFORM public.maintain_buyer_email_internal();
 DELETE FROM public.email_confirmation_receipts WHERE expires_at<now();
 DELETE FROM public.email_delivery_events WHERE received_at<now()-interval '90 days';
 PERFORM public.apply_email_post_actions();
 PERFORM public.reconcile_email_events();
 PERFORM public.wake_email_worker();
END $$;

-- SOURCE: notification_center/email.sql
CREATE OR REPLACE FUNCTION public.notification_center_email_internal(p_message uuid,p_at timestamptz DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE m public.email_messages; a public.notification_center_organizations; old public.notification_center_source_state;
 reason text; fact_at timestamptz; ev uuid; seen jsonb; key text:='email:'||p_message; due_at timestamptz;
BEGIN
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IN ('admin_notification_digest','buyer_notice','newsletter') THEN RETURN; END IF;
 IF NOT FOUND THEN RETURN; END IF;
 PERFORM pg_advisory_xact_lock_shared(hashtextextended('notification-center-organization:'||m.organization,0));
 p_at:=coalesce(p_at,clock_timestamp());
 SELECT * INTO a FROM public.notification_center_organizations WHERE organization=m.organization FOR SHARE;
 IF NOT FOUND THEN RETURN; END IF;
 -- Cancellation retires recovery of the original order messages. Provider
 -- callbacks can arrive later; preserve their audit facts without re-alerting.
 -- A failed cancellation notice is a separate, still relevant incident.
 IF m.order_id IS NOT NULL AND m.message_kind<>'order_storno' AND EXISTS(
  SELECT 1 FROM eshop.orders o WHERE o.id=m.order_id AND o.occasion=m.occasion AND o.state='storno') THEN
  PERFORM public.notification_center_prepared_invalidate(ev.id) FROM public.notification_center_events ev WHERE ev.organization=m.organization AND ev.source_key=key AND ev.status<>'recovered';
  UPDATE public.notification_center_events SET status='recovered'
   WHERE organization=m.organization AND source_key=key AND kind='email_problem';
  RETURN;
 END IF;
 reason:=public.email_reporting_state(m);
 -- A failed preparation/send is an incident now, even while the queue retries.
 -- Reserve the grace period for ordinary waiting and brief rate limiting.
 IF reason IN ('retry_wait','unknown') AND nullif(m.last_error,'') IS NOT NULL
    AND m.last_error<>'throttled' AND (m.expires_at IS NULL OR m.expires_at>p_at) THEN
  reason:=CASE WHEN m.last_error='preparation_failed' THEN 'rendering_failure' ELSE 'delayed' END;
 END IF;
 SELECT * INTO old FROM public.notification_center_source_state WHERE organization=m.organization AND source_key=key FOR UPDATE;
 due_at:=coalesce((old.state->>'dueAt')::timestamptz,m.target_time);
 IF reason IN ('unknown','retry_wait','pending','preparing','delay') THEN
  IF m.expires_at<=p_at OR m.workflow_state IN ('cancelled','expired') THEN reason:=NULL;
  ELSIF p_at<due_at+interval '30 minutes' AND NOT coalesce((m.message_kind='waitlist_offer' AND m.expires_at<=p_at+interval '5 minutes'),false) THEN reason:=NULL;
  ELSE reason:='delayed'; END IF;
 END IF;
 IF reason='suppressed' AND EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(m.recipient) AND created_at<m.created_at) THEN reason:=NULL; END IF;
 IF reason NOT IN ('complaint','bounce','reject','rendering_failure','dead','suppressed','delayed','post_action_failed') THEN reason:=NULL; END IF;
 fact_at:=CASE reason WHEN 'complaint' THEN m.complained_at WHEN 'bounce' THEN m.bounced_at
 WHEN 'reject' THEN (SELECT min(provider_time) FROM public.email_delivery_events WHERE message_id=m.message_id AND event_type='reject')
 WHEN 'rendering_failure' THEN (SELECT min(provider_time) FROM public.email_delivery_events WHERE message_id=m.message_id AND event_type='rendering_failure')
 WHEN 'delayed' THEN least(p_at,due_at+interval '30 minutes') ELSE p_at END;
 seen:=coalesce(old.state->'seen','[]');
 IF reason IS NOT NULL AND coalesce(fact_at,p_at)>=a.initialized_at AND NOT seen ? reason THEN
  ev:=public.notification_center_publish_internal(m.organization,m.occasion,'email_problem',key,
    jsonb_build_object('messageId',m.message_id,'messageKind',m.message_kind,'reason',reason),NULL,coalesce(fact_at,p_at));
  IF ev IS NOT NULL AND old.state->>'eventId'=ev::text THEN
   PERFORM public.notification_center_prepared_invalidate((old.state->>'eventId')::uuid);
   UPDATE public.notification_center_events SET attention_revision=attention_revision+1,status='active',
    data=data||jsonb_build_object('reason',reason) WHERE id=(old.state->>'eventId')::uuid;
   PERFORM public.notification_center_capture_recipients_internal((old.state->>'eventId')::uuid,NULL);
  END IF;
  seen:=seen||jsonb_build_array(reason);
 ELSIF reason IS NULL AND old.state->>'eventId' IS NOT NULL
  AND (m.order_id IS NULL OR m.message_kind NOT IN ('order_confirmation','order_tickets'))
  AND public.email_reporting_state(m) IN ('delivery','open','click','accepted') THEN
  PERFORM public.notification_center_prepared_invalidate((old.state->>'eventId')::uuid);
  UPDATE public.notification_center_events SET status='recovered' WHERE id=(old.state->>'eventId')::uuid;
 END IF;
 INSERT INTO public.notification_center_source_state(organization,source_key,state)
 VALUES(m.organization,key,jsonb_build_object('reason',reason,'seen',seen,'dueAt',due_at,'eventId',coalesce(ev::text,old.state->>'eventId')))
 ON CONFLICT(organization,source_key) DO UPDATE SET state=excluded.state,observed_at=p_at;
 PERFORM public.notification_center_reconcile_order_email_internal(m.order_id);
END $$;

-- SOURCE: emails/email_reporting.sql
CREATE OR REPLACE FUNCTION public.get_email_delivery_page(p_occasion bigint,p_before bigint DEFAULT NULL,p_limit integer DEFAULT 30,p_order bigint DEFAULT NULL,p_kind text DEFAULT NULL,p_state text DEFAULT NULL,p_organization bigint DEFAULT NULL,p_user uuid DEFAULT NULL,p_since timestamptz DEFAULT NULL,p_orders_only boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_result jsonb;v_org bigint;
BEGIN
 v_org:=coalesce(p_organization,(SELECT organization FROM public.occasions WHERE id=p_occasion));
 IF NOT coalesce(public.email_report_allowed(v_org,p_occasion,p_user),false) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'invalid_page_limit'; END IF;
 IF p_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND occasion=p_occasion) THEN RAISE EXCEPTION 'email_scope_mismatch'; END IF;
 SELECT coalesce(jsonb_agg(x ORDER BY id DESC),'[]') INTO v_result FROM (
 SELECT id,message_id,message_kind,recipient,order_id,(SELECT o.order_symbol FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion WHERE o.id=m.order_id AND oc.organization=m.organization AND o.occasion=m.occasion) order_symbol,created_at,accepted_at,delivered_at,bounced_at,complained_at,opened_at,clicked_at,
 public.email_reporting_state(m) state,tracking_policy,post_action_state,last_error FROM public.email_messages m
 WHERE organization=v_org AND message_kind NOT IN ('admin_notification_digest','buyer_notice','newsletter') AND (p_occasion IS NULL OR occasion=p_occasion OR (p_user IS NOT NULL AND occasion IS NULL))
 AND (p_user IS NULL OR recipient_user=p_user) AND (p_since IS NULL OR created_at>=p_since) AND (p_before IS NULL OR id<p_before) AND (p_order IS NULL OR order_id=p_order)
 AND (m.message_kind NOT IN ('sale_opening_confirmation','sale_opening_opened') OR public.can_read_sale_opening_subscribers(m.occasion))
 AND (NOT coalesce(p_orders_only,false) OR order_id IS NOT NULL)
 AND (p_kind IS NULL OR message_kind=p_kind) AND (p_state IS NULL OR public.email_reporting_state(m)=p_state)
 ORDER BY id DESC LIMIT p_limit) x;
 RETURN v_result;
END $$;
CREATE OR REPLACE FUNCTION public.get_email_delivery_detail(p_message uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE m public.email_messages;
BEGIN
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IN ('admin_notification_digest','buyer_notice','newsletter') THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF m.message_id IS NULL THEN RAISE EXCEPTION 'email_detail_not_available'; END IF;
 IF NOT (CASE WHEN m.message_kind IN ('sale_opening_confirmation','sale_opening_opened') THEN public.can_read_sale_opening_subscribers(m.occasion) ELSE coalesce(public.email_report_allowed(m.organization,m.occasion),false) END) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN jsonb_build_object('message',jsonb_build_object('id',m.message_id,'kind',m.message_kind,'recipient',m.recipient,'created_at',m.created_at,'state',public.email_reporting_state(m),'tracking_policy',m.tracking_policy,'opened_at',m.opened_at,'clicked_at',m.clicked_at,'post_action',m.post_action_state,'last_error',m.last_error,'provider_id',m.provider_message_id,'requested_by',m.data->>'requested_by'),
 'attempts',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',attempt_id,'state',state,'at',created_at,'error',error_code,'provider_id',provider_message_id) ORDER BY created_at),'[]') FROM public.email_attempts WHERE message_id=p_message),
 'events',(SELECT coalesce(jsonb_agg(jsonb_build_object('type',event_type,'at',provider_time) ORDER BY provider_time),'[]') FROM (SELECT event_type,provider_time FROM public.email_delivery_events WHERE message_id=p_message ORDER BY provider_time DESC LIMIT 100) e));
END $$;
CREATE OR REPLACE FUNCTION public.get_email_delivery_overview(p_occasion bigint,p_organization bigint DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_org bigint;
BEGIN
 v_org:=coalesce(p_organization,(SELECT organization FROM public.occasions WHERE id=p_occasion));
 IF NOT coalesce(public.email_report_allowed(v_org,p_occasion),false) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN (SELECT jsonb_build_object('messages',count(*),'accepted',count(*) FILTER(WHERE accepted_at IS NOT NULL),
 'delivered',count(*) FILTER(WHERE delivered_at IS NOT NULL),'bounced',count(*) FILTER(WHERE bounced_at IS NOT NULL),
 'complained',count(*) FILTER(WHERE complained_at IS NOT NULL),'opened_messages',count(*) FILTER(WHERE opened_at IS NOT NULL),
 'clicked_messages',count(*) FILTER(WHERE clicked_at IS NOT NULL),'tracking_coverage',count(*) FILTER(WHERE tracking_policy<>'disabled'),
 'unknown',count(*) FILTER(WHERE workflow_state='unknown'),'dead',count(*) FILTER(WHERE workflow_state='dead'),
 'feedback_overdue',count(*) FILTER(WHERE accepted_at BETWEEN now()-interval '1 day' AND now()-interval '30 minutes' AND NOT EXISTS(SELECT 1 FROM public.email_delivery_events e WHERE e.message_id=email_messages.message_id))) FROM public.email_messages WHERE organization=v_org AND message_kind NOT IN ('admin_notification_digest','buyer_notice','newsletter') AND (p_occasion IS NULL OR occasion=p_occasion));
END $$;
