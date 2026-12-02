INSERT INTO public.abuse_policy_rules(rule_key,budget_key,scope_kind,kind,window_seconds,bucket_seconds,base_limit,hard_cap) VALUES
 ('buyer_email.preview.actor','buyer_email.preview','actor','rolling',60,60,8,8),
 ('buyer_email.preview.organization','buyer_email.preview','organization','rolling',60,60,40,40),
 ('buyer_email.test.actor','buyer_email.test','actor','rolling',900,60,3,3),
 ('buyer_email.test.organization','buyer_email.test','organization','rolling',900,60,10,10),
 ('buyer_email.test.global','buyer_email.test','global','rolling',900,60,20,20),
 ('buyer_email.notice.actor','buyer_email.notice','actor','rolling',86400,3600,4,4),
 ('buyer_email.notice.unit','buyer_email.notice','unit','rolling',86400,3600,4,4),
 ('buyer_email.notice.organization','buyer_email.notice','organization','rolling',86400,3600,10,10),
 ('buyer_email.notice.global','buyer_email.notice','global','rolling',86400,3600,20,20);

-- Reserve a fifth of the otherwise usable rolling daily allocation.
CREATE OR REPLACE FUNCTION public.buyer_email_daily_ceiling_internal(c public.email_capacity)
RETURNS numeric LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT floor(0.72 * CASE WHEN c.shared_account THEN least(c.daily_quota,c.allocated_daily) ELSE c.daily_quota END);
$$;
REVOKE ALL ON FUNCTION public.buyer_email_daily_ceiling_internal(public.email_capacity) FROM PUBLIC,anon,authenticated,service_role;
