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
