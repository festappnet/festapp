-- Clef Flash USD 0.038 per million input tokens. Reserve the entire context
-- before dispatch. Unknown usage stays charged at the ceiling for this month.
ALTER TABLE mail.webmail_settings
 ADD COLUMN spam_enabled boolean NOT NULL DEFAULT false,
 ADD COLUMN spam_budget_cents integer NOT NULL DEFAULT 100 CHECK(spam_budget_cents BETWEEN 1 AND 10000);

CREATE TABLE mail.webmail_ai_months (
 organization bigint REFERENCES mail.webmail_settings ON DELETE CASCADE,
 period date NOT NULL,
 reserved_nanos bigint NOT NULL DEFAULT 0 CHECK(reserved_nanos>=0),
 spent_nanos bigint NOT NULL DEFAULT 0 CHECK(spent_nanos>=0),
 attempts integer NOT NULL DEFAULT 0,
 completed integer NOT NULL DEFAULT 0,
 spam integer NOT NULL DEFAULT 0,
 PRIMARY KEY(organization,period)
);
CREATE TABLE mail.webmail_ai_attempts (
 organization bigint NOT NULL, period date NOT NULL, mailbox uuid NOT NULL, digest text NOT NULL,
 settled boolean NOT NULL DEFAULT false,
 PRIMARY KEY(mailbox,digest),
 FOREIGN KEY(organization,period) REFERENCES mail.webmail_ai_months ON DELETE CASCADE
);
CREATE INDEX webmail_ai_expiration ON mail.webmail_ai_attempts(organization,period);
ALTER TABLE mail.webmail_ai_months ENABLE ROW LEVEL SECURITY;
ALTER TABLE mail.webmail_ai_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_ai_months,mail.webmail_ai_attempts FROM PUBLIC,anon,authenticated,service_role;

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
  OR EXISTS(SELECT 1 FROM mail.webmail_ai_attempts WHERE mailbox=p_mailbox AND digest=p_digest)
 THEN RETURN '{"allowed":false}'; END IF;
 month_start:=date_trunc('month',clock_timestamp() AT TIME ZONE 'UTC')::date;
 INSERT INTO mail.webmail_ai_months(organization,period) VALUES(org,month_start) ON CONFLICT DO NOTHING;
 UPDATE mail.webmail_ai_months SET reserved_nanos=reserved_nanos+hold,attempts=attempts+1
 WHERE organization=org AND period=month_start AND spent_nanos+reserved_nanos+hold<=cap;
 IF NOT FOUND THEN RETURN '{"allowed":false}'; END IF;
 INSERT INTO mail.webmail_ai_attempts(organization,period,mailbox,digest) VALUES(org,month_start,p_mailbox,p_digest);
 -- Keep only recent replay keys. Monthly totals contain no message identifiers.
 DELETE FROM mail.webmail_ai_attempts WHERE ctid IN (SELECT ctid FROM mail.webmail_ai_attempts
  WHERE organization=org AND period<month_start-interval '1 month' LIMIT 20);
 RETURN '{"allowed":true}';
END $$;
REVOKE ALL ON FUNCTION public.webmail_reserve_classification(uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_reserve_classification(uuid,text,text) TO service_role;

CREATE OR REPLACE FUNCTION public.webmail_settle_classification_internal(org bigint,box uuid,fingerprint text,decision jsonb)
RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE billed_month date; tokens integer; is_spam boolean;
BEGIN
 IF decision->>'outcome' IS NULL OR decision->>'outcome' NOT IN ('spam','keep')
  OR coalesce(decision->>'tokens','') !~ '^[1-9][0-9]{0,4}$' THEN RETURN false; END IF;
 tokens:=(decision->>'tokens')::integer;
 IF tokens>24576 THEN RETURN false; END IF;
 UPDATE mail.webmail_ai_attempts SET settled=true
 WHERE organization=org AND mailbox=box AND digest=fingerprint AND NOT settled RETURNING period INTO billed_month;
 IF NOT FOUND THEN RETURN false; END IF;
 is_spam:=decision->>'outcome'='spam' AND EXISTS(SELECT 1 FROM mail.webmail_settings
  WHERE organization=org AND enabled AND spam_enabled);
 UPDATE mail.webmail_ai_months SET reserved_nanos=reserved_nanos-24576*38,spent_nanos=spent_nanos+tokens*38,
  completed=completed+1,spam=spam+is_spam::int WHERE organization=org AND period=billed_month;
 RETURN is_spam;
END $$;
REVOKE ALL ON FUNCTION public.webmail_settle_classification_internal(bigint,uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
