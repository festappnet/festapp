-- Clef Flash USD 0.038 per million input tokens. Reserve the entire context
-- before dispatch. Unknown usage stays charged at the ceiling for this month.
ALTER TABLE mail.webmail_settings
 ADD COLUMN spam_enabled boolean NOT NULL DEFAULT false,
 ADD COLUMN spam_budget_cents integer NOT NULL DEFAULT 100 CHECK(spam_budget_cents BETWEEN 1 AND 10000);

-- Metering is private. All access goes through the audited public mail RPCs.
CREATE SCHEMA billing;
REVOKE USAGE,CREATE ON SCHEMA billing FROM PUBLIC,anon,authenticated,service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA billing REVOKE ALL ON TABLES FROM PUBLIC,anon,authenticated,service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA billing REVOKE ALL ON SEQUENCES FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE billing.webmail_ai_months (
 organization bigint REFERENCES mail.webmail_settings ON DELETE CASCADE,
 period date NOT NULL,
 reserved_nanos bigint NOT NULL DEFAULT 0 CHECK(reserved_nanos>=0),
 spent_nanos bigint NOT NULL DEFAULT 0 CHECK(spent_nanos>=0),
 attempts integer NOT NULL DEFAULT 0,
 completed integer NOT NULL DEFAULT 0,
 spam integer NOT NULL DEFAULT 0,
 failures integer NOT NULL DEFAULT 0,
 skipped integer NOT NULL DEFAULT 0,
 last_failure text, last_failure_at timestamptz,
 input_tokens bigint NOT NULL DEFAULT 0, output_tokens bigint,
 latency_sum_ms bigint NOT NULL DEFAULT 0, latency_samples integer NOT NULL DEFAULT 0,
 PRIMARY KEY(organization,period)
);
CREATE TABLE billing.webmail_ai_attempts (
 organization bigint NOT NULL, period date NOT NULL, mailbox uuid NOT NULL, digest text NOT NULL,
 attempt_id uuid NOT NULL DEFAULT gen_random_uuid() UNIQUE,
 started_at timestamptz NOT NULL DEFAULT clock_timestamp(), finished_at timestamptz,
 model text NOT NULL DEFAULT 'clef-flash', pricing_version text NOT NULL DEFAULT '2026-12-15-38nUSD',
 prompt_version text NOT NULL DEFAULT 'mail-spam-v1',
 provider_request_id text, latency_ms integer, input_tokens integer, output_tokens integer,
 outcome text CHECK(outcome IN ('keep','spam','error')), failure text,
 PRIMARY KEY(mailbox,digest),
 FOREIGN KEY(organization,period) REFERENCES billing.webmail_ai_months ON DELETE CASCADE
);
CREATE INDEX webmail_ai_expiration ON billing.webmail_ai_attempts(organization,period);
ALTER TABLE billing.webmail_ai_months ENABLE ROW LEVEL SECURITY;
ALTER TABLE billing.webmail_ai_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON billing.webmail_ai_months,billing.webmail_ai_attempts FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_reserve_classification(p_mailbox uuid,p_recipient text,p_digest text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE org bigint; cap bigint; month_start date; hold constant bigint:=24576*38;
BEGIN
 PERFORM public.require_service_role();
 IF coalesce(p_digest,'') !~ '^[a-f0-9]{64}$' THEN RETURN '{"allowed":false}'; END IF;
 SELECT s.organization,s.spam_budget_cents::bigint*10000000 INTO org,cap
 FROM mail.webmail_settings s JOIN mail.webmail_addresses a USING(organization)
 JOIN mail.webmail_domains d ON d.domain=a.domain AND d.organization=s.organization
 WHERE a.address=lower(btrim(p_recipient)) AND a.mailbox=p_mailbox AND s.enabled AND s.receive AND d.receive AND s.spam_enabled
 FOR UPDATE OF s;
 IF NOT FOUND OR EXISTS(SELECT 1 FROM mail.webmail_items WHERE mailbox=p_mailbox AND digest=p_digest)
  OR EXISTS(SELECT 1 FROM billing.webmail_ai_attempts WHERE mailbox=p_mailbox AND digest=p_digest)
 THEN RETURN '{"allowed":false}'; END IF;
 month_start:=date_trunc('month',clock_timestamp() AT TIME ZONE 'UTC')::date;
 INSERT INTO billing.webmail_ai_months(organization,period) VALUES(org,month_start) ON CONFLICT DO NOTHING;
 UPDATE billing.webmail_ai_months SET reserved_nanos=reserved_nanos+hold,attempts=attempts+1
 WHERE organization=org AND period=month_start AND spent_nanos+reserved_nanos+hold<=cap;
 IF NOT FOUND THEN
  UPDATE billing.webmail_ai_months SET skipped=skipped+1 WHERE organization=org AND period=month_start;
  RETURN '{"allowed":false}';
 END IF;
 INSERT INTO billing.webmail_ai_attempts(organization,period,mailbox,digest) VALUES(org,month_start,p_mailbox,p_digest);
 -- Keep only recent replay keys. Monthly totals contain no message identifiers.
 DELETE FROM billing.webmail_ai_attempts WHERE ctid IN (SELECT ctid FROM billing.webmail_ai_attempts
  WHERE organization=org AND period<month_start-interval '1 month' LIMIT 20);
 RETURN '{"allowed":true}';
END $$;
REVOKE ALL ON FUNCTION public.webmail_reserve_classification(uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_reserve_classification(uuid,text,text) TO service_role;

CREATE OR REPLACE FUNCTION public.webmail_settle_classification_internal(org bigint,box uuid,fingerprint text,decision jsonb)
RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE billed_month date; tokens integer; output_count integer; elapsed integer; apply_verdict boolean;
 failure_code text; provider_id text; charged boolean; result text:=decision->>'outcome';
BEGIN
 IF result IS NULL OR result NOT IN ('spam','keep','error') THEN RETURN false; END IF;
 IF result='keep' AND decision->>'verdict'='suspicious' AND decision->>'promptVersion' IN ('mail-spam-v2','mail-spam-v3') THEN
  result:='suspicious';
 END IF;
 IF decision->>'model'='clef-flash' AND decision->>'tokens' ~ '^[1-9][0-9]{0,4}$' THEN
  tokens:=(decision->>'tokens')::integer;
  IF tokens>24576 THEN tokens:=NULL; END IF;
 END IF;
 charged:=tokens IS NOT NULL;
 IF NOT charged AND result<>'error' THEN RETURN false; END IF;
 IF decision->>'outputTokens' ~ '^[0-9]{1,5}$' AND charged THEN
  output_count:=(decision->>'outputTokens')::integer;
  IF output_count>24576 THEN output_count:=NULL; END IF;
 END IF;
 IF decision->>'latencyMs' ~ '^[0-9]{1,8}$' THEN elapsed:=(decision->>'latencyMs')::integer; END IF;
 IF decision->>'requestSource'='provider' AND decision->>'requestId' ~ '^[a-zA-Z0-9._:-]{1,128}$'
  THEN provider_id:=decision->>'requestId'; END IF;
 IF result='error' THEN
  failure_code:=CASE WHEN decision->>'error' IN ('allocation','plan','provider','timeout','rate_limit','invalid')
   THEN decision->>'error' ELSE 'invalid' END;
 END IF;
 -- No content, scores or raw provider diagnostics are retained. The durable
 -- attempt UUID remains the correlation key when the provider supplies none.
 UPDATE billing.webmail_ai_attempts SET finished_at=clock_timestamp(),outcome=result,failure=failure_code,
  input_tokens=tokens,output_tokens=output_count,latency_ms=elapsed,provider_request_id=provider_id,
  prompt_version=CASE WHEN decision->>'promptVersion' IN ('mail-spam-v2','mail-spam-v3') THEN decision->>'promptVersion' ELSE prompt_version END
 WHERE organization=org AND mailbox=box AND digest=fingerprint AND finished_at IS NULL
 RETURNING period INTO billed_month;
 IF NOT FOUND THEN RETURN false; END IF;
 apply_verdict:=result IN ('spam','suspicious') AND EXISTS(SELECT 1 FROM mail.webmail_settings
  WHERE organization=org AND enabled AND spam_enabled);
 UPDATE billing.webmail_ai_months SET
  reserved_nanos=reserved_nanos-CASE WHEN charged THEN 24576*38 ELSE 0 END,
  spent_nanos=spent_nanos+coalesce(tokens,0)*38,
  completed=completed+(result<>'error')::int,spam=spam+(apply_verdict AND result='spam')::int,
  failures=failures+(result='error')::int,last_failure=coalesce(failure_code,last_failure),
  last_failure_at=CASE WHEN result='error' THEN clock_timestamp() ELSE last_failure_at END,
  input_tokens=input_tokens+coalesce(tokens,0),
  output_tokens=CASE WHEN output_count IS NULL THEN output_tokens ELSE coalesce(output_tokens,0)+output_count END,
  latency_sum_ms=latency_sum_ms+coalesce(elapsed,0),latency_samples=latency_samples+(elapsed IS NOT NULL)::int
 WHERE organization=org AND period=billed_month;
 RETURN apply_verdict;
END $$;
REVOKE ALL ON FUNCTION public.webmail_settle_classification_internal(bigint,uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
