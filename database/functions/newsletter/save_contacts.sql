-- Called only after newsletter_command locks and verifies the organizer and actor.
CREATE OR REPLACE FUNCTION public.newsletter_save_contacts_internal(
 p_actor uuid,p_unit bigint,p_identity jsonb,p_input jsonb
) RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE
 edits jsonb:=p_input->'updates'; removals jsonb:=p_input->'removals'; imports jsonb:=p_input->'contacts';
 edit jsonb; change_id uuid; ids uuid[]; address text; target_digest bytea;
 given_name text; family_name text; removed integer:=0;
 result jsonb:='{"added":0,"skipped":0}';
BEGIN
 IF jsonb_typeof(edits) IS DISTINCT FROM 'array' OR jsonb_typeof(removals) IS DISTINCT FROM 'array'
    OR jsonb_typeof(imports) IS DISTINCT FROM 'array' OR jsonb_typeof(p_input->'consentConfirmed') IS DISTINCT FROM 'boolean'
    OR jsonb_typeof(p_input->'organizerRevision') IS DISTINCT FROM 'number' THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
 END IF;
 IF jsonb_array_length(edits)>100 OR jsonb_array_length(removals)>100 OR jsonb_array_length(imports)>100
    OR (jsonb_array_length(imports)>0 AND p_input->'consentConfirmed'<>'true'::jsonb) THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
 END IF;
 IF p_input->>'organizerRevision' IS DISTINCT FROM p_identity->>'revision' THEN
  RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_contacts_changed';
 END IF;
 SELECT array_agg(DISTINCT id) INTO ids FROM (
  SELECT (item->>'contactId')::uuid id FROM jsonb_array_elements(edits) item
  UNION ALL SELECT value::uuid FROM jsonb_array_elements_text(removals)
 ) requested WHERE id IS NOT NULL;
 IF coalesce(cardinality(ids),0)<>jsonb_array_length(edits)+jsonb_array_length(removals) THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
 END IF;
 -- Use the legacy import order across every operation, including withdrawals.
 FOR address IN
  SELECT lower(email) FROM public.newsletter_external_contacts
   WHERE unit_id=p_unit AND organizer_revision=(p_identity->>'revision')::bigint AND id=ANY(ids)
  UNION SELECT lower(btrim(item->>'email')) FROM jsonb_array_elements(imports) item
  ORDER BY 1
 LOOP
  PERFORM pg_advisory_xact_lock(public.newsletter_recipient_lock_key_internal(p_unit,extensions.digest(address,'sha256')));
 END LOOP;
 FOR edit IN SELECT value FROM jsonb_array_elements(edits) LOOP
  IF NOT (edit ?& ARRAY['firstName','lastName','previousFirstName','previousLastName']) THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
  END IF;
  given_name:=public.newsletter_contact_name_internal(edit->'firstName');
  family_name:=public.newsletter_contact_name_internal(edit->'lastName');
  -- Accept a replay of an already committed save, never overwrite a later edit.
  UPDATE public.newsletter_external_contacts e SET first_name=given_name,last_name=family_name
   WHERE e.id=(edit->>'contactId')::uuid AND e.unit_id=p_unit
    AND e.organizer_revision=(p_identity->>'revision')::bigint
    AND EXISTS(SELECT FROM public.newsletter_external_eligible_internal(p_unit,p_identity,e.id))
    AND ((e.first_name,e.last_name) IS NOT DISTINCT FROM (given_name,family_name)
     OR (e.first_name,e.last_name) IS NOT DISTINCT FROM
      (public.newsletter_contact_name_internal(edit->'previousFirstName'),
       public.newsletter_contact_name_internal(edit->'previousLastName')));
  IF NOT FOUND THEN RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_contacts_changed'; END IF;
 END LOOP;
 FOR change_id IN SELECT value::uuid FROM jsonb_array_elements_text(removals) LOOP
  SELECT email_digest INTO target_digest FROM public.newsletter_external_contacts
   WHERE id=change_id AND unit_id=p_unit AND organizer_revision=(p_identity->>'revision')::bigint;
  IF FOUND THEN
   PERFORM public.newsletter_suppress_internal(p_unit,target_digest);
   removed:=removed+1;
  END IF;
 END LOOP;
 IF jsonb_array_length(imports)>0 THEN
  result:=public.newsletter_external_command_internal(p_actor,p_unit,p_identity,'importContacts',p_input);
 END IF;
 RETURN result||jsonb_build_object('updated',jsonb_array_length(edits),'removed',removed);
EXCEPTION WHEN data_exception THEN RAISE SQLSTATE 'PT400' USING MESSAGE='newsletter_invalid_input';
END $$;
REVOKE ALL ON FUNCTION public.newsletter_save_contacts_internal(uuid,bigint,jsonb,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;
