-- Enable paid-return cohorts only for storefronts running the receiver.
ALTER TABLE analytics.organization_policy
 ADD COLUMN IF NOT EXISTS card_return_origins text[] NOT NULL DEFAULT '{}';

CREATE OR REPLACE FUNCTION public.form_card_return_receiver_enabled_internal(p_order bigint,p_method text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT EXISTS(
  SELECT FROM (
   SELECT organization_id,return_base_url FROM eshop.stripe_checkout_attempts
    WHERE p_method='stripe' AND order_id=p_order
   UNION ALL
   SELECT organization_id,return_base_url FROM eshop.gopay_attempts
    WHERE p_method='gopay' AND order_id=p_order
   UNION ALL
   SELECT organization_id,return_base_url FROM eshop.barion_attempts
    WHERE p_method='barion' AND order_id=p_order
  ) attempt
  JOIN analytics.organization_policy policy ON policy.organization=attempt.organization_id
  WHERE substring(attempt.return_base_url FROM '^https://[^/?#]+')=ANY(policy.card_return_origins)
 );
$$;
REVOKE ALL ON FUNCTION public.form_card_return_receiver_enabled_internal(bigint,text) FROM PUBLIC,anon,authenticated,service_role;
