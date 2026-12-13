CREATE OR REPLACE FUNCTION public.newsletter_collection_enabled_internal(p_features jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
  SELECT coalesce(jsonb_path_exists(p_features,
    '$[*] ? (@.code == "newsletter_collection" && @.is_enabled == true)'),false);
$$;
REVOKE ALL ON FUNCTION public.newsletter_collection_enabled_internal(jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.can_enable_newsletter_collection(p_occasion bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT auth.uid() IS NOT NULL AND public.can_edit_occasion(p_occasion) AND EXISTS(
   SELECT 1 FROM public.occasions o JOIN public.units u ON u.id=o.unit AND u.organization=o.organization
   WHERE o.id=p_occasion AND NOT public.is_demo_occasion(o.id)
     AND public.get_verified_unit_identity_internal(u.id) IS NOT NULL);
$$;
REVOKE ALL ON FUNCTION public.can_enable_newsletter_collection(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.can_enable_newsletter_collection(bigint) TO authenticated;

CREATE TABLE public.form_newsletter_consents (
  order_id bigint PRIMARY KEY REFERENCES eshop.orders(id) ON DELETE CASCADE,
  form_id bigint NOT NULL REFERENCES public.forms(id) ON DELETE CASCADE,
  unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
  email_digest bytea NOT NULL,
  consented_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  consent_version integer NOT NULL,
  locale text NOT NULL,
  organizer_revision bigint NOT NULL,
  organizer_name text NOT NULL,
  privacy_url text NOT NULL
);
CREATE INDEX form_newsletter_consents_form_idx ON public.form_newsletter_consents(form_id);
ALTER TABLE public.form_newsletter_consents ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.form_newsletter_consents FROM PUBLIC,anon,authenticated,service_role;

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

CREATE TABLE public.newsletter_optouts (
  unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
  email_digest bytea NOT NULL,
  withdrawn_at timestamptz NOT NULL,
  PRIMARY KEY (unit_id,email_digest)
);

ALTER TABLE public.newsletter_optouts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.newsletter_optouts FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_form_newsletter_contacts(p_form bigint,p_after bigint DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_occasion bigint; v_unit bigint;
BEGIN
  SELECT o.id,o.unit INTO v_occasion,v_unit
  FROM public.forms f JOIN public.occasions o ON o.id=f.occasion WHERE f.id=p_form;
  IF v_occasion IS NULL OR NOT coalesce(public.can_read_participant_contacts(v_occasion),false) THEN
    RAISE insufficient_privilege USING MESSAGE='newsletter contacts required';
  END IF;
  RETURN (
    SELECT coalesce(jsonb_agg(to_jsonb(page) ORDER BY page.order_id),'[]'::jsonb)
    FROM (
      SELECT c.order_id,btrim(o.data->>'email') AS email,c.consented_at
      FROM public.form_newsletter_consents c JOIN eshop.orders o ON o.id=c.order_id AND o.form=c.form_id
      LEFT JOIN public.newsletter_optouts opt ON opt.unit_id=c.unit_id AND opt.email_digest=c.email_digest
      WHERE c.form_id=p_form AND c.unit_id=v_unit AND c.order_id>p_after
        AND (opt.withdrawn_at IS NULL OR c.consented_at>opt.withdrawn_at)
        AND extensions.digest(lower(btrim(o.data->>'email')),'sha256')=c.email_digest
      ORDER BY c.order_id LIMIT 250
    ) page
  );
END $$;
REVOKE ALL ON FUNCTION public.get_form_newsletter_contacts(bigint,bigint) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_form_newsletter_contacts(bigint,bigint) TO authenticated;
