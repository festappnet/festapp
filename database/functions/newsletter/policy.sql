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

CREATE OR REPLACE FUNCTION public.newsletter_unit_authority_internal(p_actor uuid,p_unit bigint)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT FROM public.unit_users um
  WHERE um.unit=p_unit AND um."user"=p_actor AND NOT public.is_demo_unit(p_unit)
   AND public.active_membership(um.is_manager,false));
$$;
REVOKE ALL ON FUNCTION public.newsletter_unit_authority_internal(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_source_allowed_internal(
 p_actor uuid,p_unit bigint,p_organization bigint,p_occasion bigint,p_form bigint,p_active boolean
) RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT FROM public.forms f JOIN public.occasions o ON o.id=f.occasion
  WHERE f.id=p_form AND o.unit=p_unit AND o.organization=p_organization AND (p_occasion IS NULL OR o.id=p_occasion)
   AND public.newsletter_authority_internal(p_actor,o.id)
   AND (NOT p_active OR (public.newsletter_collection_enabled_internal(o.features)
    AND public.normalize_form_metadata_internal(f.data)#>'{newsletter,enabled}'='true'::jsonb)));
$$;
REVOKE ALL ON FUNCTION public.newsletter_source_allowed_internal(uuid,bigint,bigint,bigint,bigint,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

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
REVOKE ALL ON FUNCTION public.newsletter_campaign_authority_internal(uuid,public.newsletter_campaigns,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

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
REVOKE ALL ON FUNCTION public.newsletter_contact_internal(bigint,bigint[],bigint,bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;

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
