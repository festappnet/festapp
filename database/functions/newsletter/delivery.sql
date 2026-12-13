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
   'activityAllowed',public.newsletter_activity_allowed_internal(m),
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
