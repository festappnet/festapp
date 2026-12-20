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
   ON CONFLICT(unit_id,address) DO UPDATE SET challenge=excluded.challenge,verified_at=NULL,disabled_at=NULL,dkim_records='[]',next_dns_check_at=now(),sender_policy_synced_at=NULL;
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
