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
