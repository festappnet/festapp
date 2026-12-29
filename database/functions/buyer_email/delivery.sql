CREATE OR REPLACE FUNCTION public.buyer_email_intent_valid_internal(m public.email_messages,p_at timestamptz)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT coalesce((
  SELECT b.content IS NOT NULL AND b.expires_at>p_at
   AND b.organization=m.organization AND b.occasion=m.occasion AND b.unit_id=m.unit
   AND (identity.value->>'unitId')::bigint=b.unit_id
   AND (identity.value->>'revision')::bigint=b.revision
   AND (identity.value->>'generation')::uuid=b.generation
   AND CASE b.kind WHEN 'test' THEN
     public.buyer_email_test_address_internal(b.actor,b.organization)=m.recipient
    ELSE EXISTS(
      SELECT 1 FROM public.buyer_email_sources s JOIN eshop.orders o ON o.id=s.order_id
      WHERE s.message_id=m.message_id AND o.occasion=b.occasion
       AND lower(btrim(o.data->>'email'))=lower(m.recipient)
       AND public.email_address_is_valid(btrim(o.data->>'email'))
       AND (public.buyer_email_order_eligible_internal(o,p_at)
         OR (b.include_waitlist AND public.buyer_email_waitlist_eligible_internal(o))))
    END
   FROM public.buyer_email_batches b
   CROSS JOIN LATERAL (SELECT public.buyer_email_authority_internal(b.actor,b.occasion) value OFFSET 0) identity
   WHERE b.id=m.buyer_email_batch_id
 ),false);
$$;
REVOKE ALL ON FUNCTION public.buyer_email_intent_valid_internal(public.email_messages,timestamptz) FROM PUBLIC,anon,authenticated,service_role;

-- Fence authority before capacity. Then use the existing capacity → order
-- order shared by send permits and email post-actions.
CREATE OR REPLACE FUNCTION public.try_lock_buyer_email_intent_internal(m public.email_messages)
RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE b public.buyer_email_batches;
BEGIN
 SELECT * INTO b FROM public.buyer_email_batches WHERE id=m.buyer_email_batch_id;
 IF NOT FOUND THEN RETURN true; END IF;
 PERFORM public.lock_buyer_email_authority_internal(b.actor,b.occasion);
 IF b.kind='test' THEN
  -- Unlink and account deletion may lock proof rows in different orders.
  PERFORM 1 FROM public.external_login_identities
   WHERE user_id=b.actor AND organization=b.organization ORDER BY subject FOR SHARE NOWAIT;
  PERFORM 1 FROM public.external_login_attempts
   WHERE target_user=b.actor AND organization=b.organization AND status='consumed' ORDER BY id FOR SHARE NOWAIT;
  PERFORM 1 FROM auth.users WHERE id=b.actor FOR SHARE NOWAIT;
 ELSE
  PERFORM public.payment_policy_fence_internal(b.organization);
  PERFORM 1 FROM public.email_capacity FOR UPDATE;
  PERFORM 1 FROM public.buyer_email_sources s JOIN eshop.orders o ON o.id=s.order_id
    WHERE s.message_id=m.message_id AND o.occasion=b.occasion ORDER BY o.id FOR SHARE OF o NOWAIT;
  PERFORM 1 FROM eshop.payment_info p WHERE p.id IN (
   SELECT o.payment_info FROM public.buyer_email_sources s JOIN eshop.orders o ON o.id=s.order_id
   WHERE s.message_id=m.message_id AND o.occasion=b.occasion)
   ORDER BY p.id FOR SHARE NOWAIT;
 END IF;
 RETURN true;
EXCEPTION WHEN lock_not_available THEN
 -- Release the capacity lock along with the unsuccessful row locks. A
 -- contested buyer order must leave the queue available for essential mail.
 RETURN false;
END $$;
REVOKE ALL ON FUNCTION public.try_lock_buyer_email_intent_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_buyer_email_render_context(p_message uuid,p_token uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE m public.email_messages;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message AND lease_token=p_token
  AND message_kind='buyer_notice' AND workflow_state='preparing' AND lease_until>now();
 IF NOT FOUND OR NOT public.buyer_email_intent_valid_internal(m,clock_timestamp()) THEN RETURN NULL; END IF;
 RETURN (SELECT b.render_context||jsonb_build_object('content',b.content,'test',b.kind='test',
   'replyTo',public.get_verified_unit_identity_internal(b.unit_id)->>'contactEmail')
  FROM public.buyer_email_batches b WHERE b.id=m.buyer_email_batch_id);
END $$;
REVOKE ALL ON FUNCTION public.get_buyer_email_render_context(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_buyer_email_render_context(uuid,uuid) TO service_role;
