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
