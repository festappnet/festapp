CREATE OR REPLACE FUNCTION public.buyer_email_authority_internal(p_actor uuid,p_occasion bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT identity.value||jsonb_build_object('generation',a.generation)
 FROM public.occasions o JOIN public.units u ON u.id=o.unit AND u.organization=o.organization
 CROSS JOIN LATERAL (SELECT public.get_verified_unit_identity_internal(u.id) value OFFSET 0) identity
 JOIN public.buyer_email_activation a ON a.organization=o.organization
 JOIN public.unit_users um ON um.unit=u.id AND um."user"=p_actor
 JOIN public.occasion_users om ON om.occasion=o.id AND om."user"=p_actor
 WHERE o.id=p_occasion AND NOT public.is_demo_unit(u.id) AND NOT public.is_demo_occasion(o.id)
  AND public.email_address_is_valid(identity.value->>'contactEmail')
  AND public.active_membership(um.is_manager,false)
  AND public.order_read_rule(om.is_editor_order_view,false,false);
$$;
REVOKE ALL ON FUNCTION public.buyer_email_authority_internal(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.can_send_buyer_email(p_occasion bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.buyer_email_authority_internal(auth.uid(),p_occasion) IS NOT NULL;
$$;
REVOKE ALL ON FUNCTION public.can_send_buyer_email(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.can_send_buyer_email(bigint) TO authenticated,service_role;

-- Follow membership authoring's occasion → Unit order and verification's Unit
-- → profile order. Shared row locks also fence direct membership revocation.
CREATE OR REPLACE FUNCTION public.lock_buyer_email_authority_internal(p_actor uuid,p_occasion bigint)
RETURNS public.occasions LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE resource public.occasions;
BEGIN
 SELECT * INTO resource FROM public.occasions WHERE id=p_occasion FOR SHARE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM 1 FROM public.units WHERE id=resource.unit FOR SHARE;
 PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=resource.unit FOR SHARE;
 PERFORM 1 FROM public.buyer_email_activation WHERE organization=resource.organization FOR SHARE;
 PERFORM 1 FROM public.unit_users WHERE unit=resource.unit AND "user"=p_actor FOR SHARE;
 PERFORM 1 FROM public.occasion_users WHERE occasion=p_occasion AND "user"=p_actor FOR SHARE;
 RETURN resource;
END $$;
REVOKE ALL ON FUNCTION public.lock_buyer_email_authority_internal(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;
