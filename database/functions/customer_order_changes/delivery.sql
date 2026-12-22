CREATE OR REPLACE FUNCTION public.is_customer_change_email_internal(m public.email_messages)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT m.message_kind='custom' AND m.code='CUSTOMER_ORDER_CHANGE' AND m.dedupe_key LIKE 'customer-change:%';
$$;
REVOKE ALL ON FUNCTION public.is_customer_change_email_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.is_customer_change_email_internal(public.email_messages) TO service_role;

CREATE OR REPLACE FUNCTION public.customer_change_email_valid_internal(m public.email_messages)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS (
  SELECT 1 FROM eshop.customer_order_change_capabilities cap
  JOIN eshop.customer_order_change_sources s ON s.capability_id=cap.id
  JOIN eshop.waitlist_capabilities parent ON parent.token_hash=cap.parent_hash AND parent.order_id=cap.order_id
  JOIN eshop.orders o ON o.id=cap.order_id AND o.form=cap.form_id
  JOIN public.forms f ON f.id=o.form AND f.occasion=o.occasion
  JOIN public.occasions oc ON oc.id=o.occasion
  JOIN eshop.customer_order_change_policies policy ON policy.form_id=f.id
  WHERE cap.id=CASE WHEN m.dedupe_key ~ '^customer-change:[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
   THEN split_part(m.dedupe_key,':',2)::uuid END
   AND (m.order_id IS NULL OR m.order_id=o.id)
   AND m.organization=oc.organization AND cap.organization_id=oc.organization
   AND m.occasion=oc.id AND m.unit IS NOT DISTINCT FROM oc.unit
   AND o.state NOT IN ('storno','expired','preparing_payment')
   AND m.recipient=public.normalize_order_email_contact(o.data->>'email')
   AND s.content_hash=m.data->>'content_hash' AND m.expires_at=cap.expires_at
   AND cap.expires_at>clock_timestamp() AND cap.revoked_at IS NULL AND cap.consumed_by IS NULL
   AND parent.expires_at>clock_timestamp() AND parent.revoked_at IS NULL AND parent.kind='order_view'
   AND parent.organization_id=oc.organization AND parent.form_id=f.id
   AND policy.revision=cap.policy_revision AND oc.customer_self_service_epoch=cap.feature_epoch
   AND CASE WHEN cap.operation='withdraw' THEN public.customer_order_feature_enabled_internal(f.id)
    ELSE public.customer_order_operation_enabled_internal(f.id,cap.operation) END
 );
$$;
REVOKE ALL ON FUNCTION public.customer_change_email_valid_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.customer_change_email_rules_internal(
 m public.email_messages,p_policy jsonb,p_budget text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE rules jsonb;
BEGIN
 IF NOT public.is_customer_change_email_internal(m) THEN RETURN p_policy; END IF;
 IF NOT public.customer_change_email_valid_internal(m) THEN
  RAISE invalid_parameter_value USING MESSAGE='customer_change_email_invalid';
 END IF;
 rules:=public.abuse_effective_rules_v1(p_budget,m.unit,m.organization)->'rules';
 IF coalesce(jsonb_array_length(rules),0)=0 THEN
  RAISE configuration_limit_exceeded USING MESSAGE='abuse_policy_missing';
 END IF;
 RETURN jsonb_set(p_policy,'{rules}',coalesce((
  SELECT jsonb_agg(r) FROM jsonb_array_elements(p_policy->'rules') r WHERE r->>'scope_kind'<>'recipient'
 ),'[]')||rules);
END $$;
REVOKE ALL ON FUNCTION public.customer_change_email_rules_internal(public.email_messages,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;
