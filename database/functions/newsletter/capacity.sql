-- Operator ceilings. Existing tenants retain both reviewed limits.
ALTER TABLE public.newsletter_delivery_activation
 DROP CONSTRAINT newsletter_delivery_activation_max_recipients_check,
 DROP CONSTRAINT newsletter_delivery_activation_max_daily_check,
 ADD CHECK (max_recipients BETWEEN 1 AND 1000),
 ADD CHECK (max_daily BETWEEN 1 AND 86400);

-- Existing campaigns have no scheduled continuation. The recipient's order
-- and digest are frozen before it enters the email queue. No staged plaintext.
ALTER TABLE public.newsletter_campaigns ADD COLUMN next_batch_at timestamptz;
ALTER TABLE public.newsletter_recipients
 ADD COLUMN skipped_at timestamptz,
 ADD COLUMN retry_at timestamptz NOT NULL DEFAULT '-infinity';
CREATE INDEX newsletter_campaign_due_idx ON public.newsletter_campaigns(next_batch_at,id)
 WHERE state='queued' AND next_batch_at IS NOT NULL;
CREATE INDEX newsletter_waiting_idx ON public.newsletter_recipients(campaign_id,retry_at,id)
 WHERE NOT test AND message_id IS NULL AND skipped_at IS NULL;

-- Both producers take the buyer-email:capacity transaction lock before admission.
-- Sending/unknown attempts already consume quota. Reserve only unstarted work here.
CREATE OR REPLACE FUNCTION public.bulk_email_remaining_internal(cap public.email_capacity,at_time timestamptz,rate_limit numeric DEFAULT NULL)
RETURNS numeric LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT CASE WHEN cap.quota_at IS NULL OR cap.quota_at<at_time-interval '15 minutes'
   OR cap.daily_quota IS NULL OR cap.provider_sent_24h IS NULL OR cap.provider_sent_24h<0
   OR (cap.shared_account AND cap.allocated_daily IS NULL) THEN 0
 ELSE greatest(0,floor(least(rate_limit,public.buyer_email_daily_ceiling_internal(cap)-cap.provider_sent_24h
  -(SELECT count(*) FROM public.email_attempts WHERE began_at>at_time-interval '24 hours'
    AND (began_at>cap.quota_at OR state IN ('sending','unknown')) AND state IN ('sending','accepted','unknown')))
  -(SELECT count(*) FROM public.email_messages WHERE message_kind IN ('buyer_notice','newsletter')
    AND workflow_state IN ('pending','retry_wait','preparing','blocked') AND (expires_at IS NULL OR expires_at>at_time))))
 END;
$$;
REVOKE ALL ON FUNCTION public.bulk_email_remaining_internal(public.email_capacity,timestamptz,numeric)
 FROM PUBLIC,anon,authenticated,service_role;

-- Project the same scoped rules and conservative rolling buckets as admit_email_intent_v1
-- and abuse_charge_v1. Recipient and payload checks still run for every enqueue.
CREATE OR REPLACE FUNCTION public.newsletter_policy_remaining_internal(p_actor uuid,p_unit bigint,p_org bigint)
RETURNS bigint LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH rules AS (
  SELECT r.*,CASE r.scope_kind WHEN 'actor' THEN p_actor::text WHEN 'unit' THEN p_unit::text
    WHEN 'organization' THEN p_org::text END scope_id
  FROM unnest(ARRAY['email.ordinary','email.actor','email.backlog']) budget
  CROSS JOIN LATERAL jsonb_populate_recordset(NULL::public.abuse_policy_rules,
    public.abuse_effective_rules_v1(budget,p_unit,p_org)->'rules') r
  WHERE r.scope_kind IN ('actor','unit','organization') AND r.kind IN ('rolling','occupancy')
 ), growth AS (
  SELECT coalesce((SELECT least(verified_orders,1000000000) FROM public.abuse_unit_evidence
    WHERE unit=p_unit AND measured_at>statement_timestamp()-interval '15 minutes'),0) AS n
 ), backlog AS (
  SELECT count(*) AS org_count,count(*) FILTER(WHERE unit=p_unit) AS unit_count
  FROM public.email_messages WHERE organization=p_org AND admission_class='ordinary'
    AND workflow_state IN ('pending','blocked','preparing','sending','retry_wait','unknown')
 )
 SELECT CASE WHEN count(*)=5 THEN min(least(r.hard_cap,r.base_limit+growth.n*r.growth_increment)-
   CASE WHEN r.kind='occupancy' THEN CASE WHEN r.scope_kind='unit' THEN backlog.unit_count ELSE backlog.org_count END
   ELSE (SELECT coalesce(sum(u.amount),0) FROM public.abuse_budget_usage u
     WHERE u.rule_key=r.rule_key AND u.scope_id=r.scope_id AND u.bucket_at>=
       to_timestamp(floor(extract(epoch FROM statement_timestamp())/r.bucket_seconds)*r.bucket_seconds)
       -make_interval(secs=>r.window_seconds)) END) ELSE 0 END
 FROM rules r CROSS JOIN growth CROSS JOIN backlog;
$$;
REVOKE ALL ON FUNCTION public.newsletter_policy_remaining_internal(uuid,bigint,bigint)
 FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.newsletter_remaining_internal(a public.newsletter_delivery_activation,p_actor uuid,p_unit bigint)
RETURNS integer LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH snapshot AS MATERIALIZED (SELECT clock_timestamp() AS t)
 SELECT CASE WHEN a.organization IS NULL OR cap.singleton IS NULL OR cap.paused OR cap.circuit_until>t
   OR cap.max_rate IS NULL OR cap.max_rate<=0 OR (cap.shared_account AND (cap.allocated_rate IS NULL OR cap.allocated_rate<=0))
   OR EXISTS(SELECT FROM public.email_messages WHERE organization=a.organization AND message_kind='newsletter'
     AND complained_at>t-interval '24 hours') THEN 0
 ELSE greatest(0,least(a.max_recipients,public.newsletter_policy_remaining_internal(p_actor,p_unit,a.organization),
   a.max_daily-(SELECT count(*) FROM public.newsletter_recipients r
     JOIN public.newsletter_runs rr ON rr.id=r.run_id JOIN public.newsletter_campaigns z ON z.id=r.campaign_id
     WHERE z.organization=a.organization AND rr.expires_at>t AND r.message_id IS NOT NULL),
   public.bulk_email_remaining_internal(cap,t,
   -- Runs expire in 24 hours. Never assume more than one newsletter start per second.
   floor(86400*least(1,cap.rate_factor*least(cap.max_rate*0.8,CASE WHEN cap.shared_account THEN cap.allocated_rate END)))
   )
 ))::integer END
 FROM snapshot LEFT JOIN public.email_capacity cap ON cap.singleton;
$$;
REVOKE ALL ON FUNCTION public.newsletter_remaining_internal(public.newsletter_delivery_activation,uuid,bigint)
 FROM PUBLIC,anon,authenticated,service_role;

-- The test allowance belongs to the actor across drafts. Each slot expires
-- independently, 24 hours after the corresponding test was queued.
CREATE OR REPLACE FUNCTION public.newsletter_test_availability_internal(
 p_actor uuid,p_verified boolean,p_remaining integer
)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH slots AS (
  SELECT coalesce(array_agg(nr.expires_at ORDER BY nr.expires_at),ARRAY[]::timestamptz[]) expires
  FROM public.newsletter_runs nr JOIN public.newsletter_recipients r ON r.run_id=nr.id
  WHERE nr.actor=p_actor AND r.test AND nr.expires_at>now()
 ), budget AS (
  SELECT expires,cardinality(expires) used,20 test_limit FROM slots
 )
 SELECT jsonb_build_object(
  'status',CASE WHEN p_verified IS NOT TRUE THEN 'unverified'
    WHEN used>=test_limit THEN 'daily_limit'
    WHEN coalesce(p_remaining,0)<1 THEN 'capacity' ELSE 'ready' END,
  'limit',test_limit,'remaining',greatest(test_limit-used,0),
  'retryAt',CASE WHEN p_verified AND used>=test_limit THEN expires[used-test_limit+1] END
 ) FROM budget;
$$;
REVOKE ALL ON FUNCTION public.newsletter_test_availability_internal(uuid,boolean,integer)
 FROM PUBLIC,anon,authenticated,service_role;
