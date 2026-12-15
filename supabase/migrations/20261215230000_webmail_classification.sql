-- Opt-in Cloudflare mail classification with a per-organization USD budget.

-- SOURCE: webmail/classification.sql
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
DECLARE billed_month date; tokens integer; output_count integer; elapsed integer; is_spam boolean;
 failure_code text; provider_id text; charged boolean; result text:=decision->>'outcome';
BEGIN
 IF result IS NULL OR result NOT IN ('spam','keep','error') THEN RETURN false; END IF;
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
  input_tokens=tokens,output_tokens=output_count,latency_ms=elapsed,provider_request_id=provider_id
 WHERE organization=org AND mailbox=box AND digest=fingerprint AND finished_at IS NULL
 RETURNING period INTO billed_month;
 IF NOT FOUND THEN RETURN false; END IF;
 is_spam:=result='spam' AND EXISTS(SELECT 1 FROM mail.webmail_settings
  WHERE organization=org AND enabled AND spam_enabled);
 UPDATE billing.webmail_ai_months SET
  reserved_nanos=reserved_nanos-CASE WHEN charged THEN 24576*38 ELSE 0 END,
  spent_nanos=spent_nanos+coalesce(tokens,0)*38,
  completed=completed+(result<>'error')::int,spam=spam+is_spam::int,
  failures=failures+(result='error')::int,last_failure=coalesce(failure_code,last_failure),
  last_failure_at=CASE WHEN result='error' THEN clock_timestamp() ELSE last_failure_at END,
  input_tokens=input_tokens+coalesce(tokens,0),
  output_tokens=CASE WHEN output_count IS NULL THEN output_tokens ELSE coalesce(output_tokens,0)+output_count END,
  latency_sum_ms=latency_sum_ms+coalesce(elapsed,0),latency_samples=latency_samples+(elapsed IS NOT NULL)::int
 WHERE organization=org AND period=billed_month;
 RETURN is_spam;
END $$;
REVOKE ALL ON FUNCTION public.webmail_settle_classification_internal(bigint,uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: webmail/manage.sql
CREATE OR REPLACE FUNCTION public.webmail_admin_internal(p_action text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE org bigint:=(p_data->>'organization')::bigint; box uuid:=(p_data->>'mailboxId')::uuid;
 actor_id uuid:=nullif(p_data->>'userId','')::uuid;
 login_email text:=lower(btrim(p_data->>'email')); matches uuid[];
 address_list text[]; result jsonb:='{"ok":true}';
BEGIN
 IF public.can_manage_organization_settings(org) IS NOT TRUE THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
 IF p_action='mail_admin_directory' THEN
  RETURN public.webmail_directory_internal(org,p_data->>'query',(p_data->>'limit')::integer,(p_data->>'offset')::integer,NULL,true);
 END IF;
 IF p_action='organization_users' THEN
  RETURN public.webmail_organization_users_internal(org,p_data->>'query',(p_data->>'limit')::integer,(p_data->>'offset')::integer);
 END IF;
 IF p_action='admin' AND p_data->'classificationSettings'='true' THEN
  RETURN (SELECT jsonb_build_object('enabled',coalesce(s.enabled,false),'spamEnabled',coalesce(s.spam_enabled,false),
   'budgetCents',coalesce(s.spam_budget_cents,100),'spentNanos',coalesce(m.spent_nanos,0),
   'reservedNanos',coalesce(m.reserved_nanos,0),'attempts',coalesce(m.attempts,0),
   'completed',coalesce(m.completed,0),'spam',coalesce(m.spam,0),
   'failures',coalesce(m.failures,0),'skipped',coalesce(m.skipped,0),
   'lastFailure',m.last_failure,'lastFailureAt',m.last_failure_at,
   'inputTokens',coalesce(m.input_tokens,0),'outputTokens',m.output_tokens,
   'avgLatencyMs',m.latency_sum_ms/nullif(m.latency_samples,0),
   'exhausted',coalesce(m.spent_nanos+m.reserved_nanos+24576*38>s.spam_budget_cents::bigint*10000000,false))
   FROM (SELECT org AS organization) x LEFT JOIN mail.webmail_settings s USING(organization)
   LEFT JOIN billing.webmail_ai_months m ON m.organization=x.organization
    AND m.period=date_trunc('month',statement_timestamp() AT TIME ZONE 'UTC')::date);
 END IF;
 IF p_action='admin' THEN
  RETURN jsonb_build_object('domains',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'domain',d.domain,'receive',d.receive,'send',d.send) ORDER BY d.domain)
   FROM mail.webmail_domains d WHERE d.organization=org),'[]'),
   'mailboxes',coalesce((SELECT jsonb_agg(jsonb_build_object('id',b.id,'name',b.name,
    'address',(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND is_primary),
    'aliases',ARRAY(SELECT address FROM mail.webmail_addresses WHERE mailbox=b.id AND NOT is_primary),
    'members',coalesce((SELECT jsonb_agg(jsonb_build_object('userId',m.actor,'manage',m.manage,
     'email',(SELECT u.email_readonly FROM public.user_info u JOIN auth.users a ON a.id=u.id
       WHERE u.id=m.actor AND u.organization=org AND a.deleted_at IS NULL
       AND lower(a.email)=org::text||'+'||lower(btrim(u.email_readonly))),
     'sendAs',m.send_as)) FROM mail.webmail_members m WHERE m.mailbox=b.id),'[]')) ORDER BY b.name)
    FROM mail.webmail_boxes b WHERE b.organization=org),'[]'));
 END IF;
 INSERT INTO mail.webmail_settings(organization) VALUES(org) ON CONFLICT DO NOTHING;
 PERFORM 1 FROM mail.webmail_settings WHERE organization=org FOR UPDATE;
 IF p_action='user_mailboxes' THEN
  IF public.can_manage_organization_settings(org) IS NOT TRUE THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
  RETURN public.webmail_set_user_mailboxes_internal(org,actor_id,p_data->'grants',p_data->>'expectedRevision');
 END IF;
 IF p_action='configure' THEN
  IF (p_data ? 'spamEnabled' AND jsonb_typeof(p_data->'spamEnabled')<>'boolean')
    OR (p_data ? 'spamBudgetCents' AND (jsonb_typeof(p_data->'spamBudgetCents')<>'number'
      OR p_data->>'spamBudgetCents' !~ '^[1-9][0-9]{0,4}$')) THEN RAISE EXCEPTION 'webmail_invalid_settings'; END IF;
  UPDATE mail.webmail_settings SET spam_enabled=coalesce((p_data->>'spamEnabled')::boolean,spam_enabled),
   spam_budget_cents=coalesce((p_data->>'spamBudgetCents')::integer,spam_budget_cents),enabled=coalesce((p_data->>'enabled')::boolean,enabled),
   history_cutoff=CASE WHEN p_data ? 'historyCutoff' THEN (p_data->>'historyCutoff')::timestamptz ELSE history_cutoff END,
   receive=coalesce((p_data->>'receive')::boolean,receive),mobile_ios=coalesce((p_data->>'mobileIos')::boolean,mobile_ios),
   digest_age_hours=coalesce((p_data->>'digestAgeHours')::integer,digest_age_hours),
   digest_interval_hours=coalesce((p_data->>'digestIntervalHours')::integer,digest_interval_hours),
   trash_retention_days=coalesce((p_data->>'trashRetentionDays')::int,trash_retention_days),
   mailbox_quota_bytes=coalesce((p_data->>'mailboxQuotaBytes')::bigint,mailbox_quota_bytes),
   mobile_android=coalesce((p_data->>'mobileAndroid')::boolean,mobile_android) WHERE organization=org;
  IF p_data ?| ARRAY['digestAgeHours','digestIntervalHours'] THEN
   -- Re-evaluate the oldest pending receipt against the new thresholds on the next tick.
   UPDATE mail.webmail_digest_profiles SET due_at=statement_timestamp()
    WHERE organization=org AND due_at IS NOT NULL;
  END IF;
  IF (p_data->>'enabled')::boolean IS FALSE THEN
   -- Sending/unknown attempts must finish or reconcile under the normal SES fence.
   UPDATE public.email_attempts a SET state='cancelled',finished_at=clock_timestamp(),error_code='webmail_disabled'
    FROM public.email_messages q WHERE q.organization=org AND q.message_kind='webmail'
    AND q.message_id=a.message_id AND q.lease_token=a.lease_token AND q.workflow_state='preparing' AND a.state='preparing';
   UPDATE public.email_messages SET workflow_state='blocked',last_error='webmail_review_required',
    lease_token=NULL,lease_until=NULL WHERE organization=org AND message_kind='webmail'
    AND workflow_state IN ('pending','retry_wait','preparing');
  END IF;
 ELSIF p_action='domain' THEN
  -- Request only. A trusted operator enables each direction after DNS/SES verification.
  INSERT INTO mail.webmail_domains(domain,organization) VALUES(lower(btrim(p_data->>'domain')),org);
 ELSIF p_action='mailbox' THEN
  box:=(p_data->>'id')::uuid;
  IF box IS NULL THEN
   INSERT INTO mail.webmail_boxes(organization,name) VALUES(org,p_data->>'name') RETURNING id INTO box;
  ELSE
   UPDATE mail.webmail_boxes SET name=p_data->>'name' WHERE id=box AND organization=org;
   IF NOT FOUND THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
   DELETE FROM mail.webmail_addresses WHERE mailbox=box;
  END IF;
  address_list:=ARRAY[lower(btrim(p_data->>'address'))]||ARRAY(SELECT lower(btrim(value)) FROM jsonb_array_elements_text(p_data->'aliases'));
  INSERT INTO mail.webmail_addresses(address,mailbox,organization,is_primary)
   SELECT a,box,org,idx=1 FROM unnest(address_list) WITH ORDINALITY AS t(a,idx);
  UPDATE mail.webmail_members SET send_as=ARRAY(SELECT a FROM unnest(send_as) a WHERE a=ANY(address_list)) WHERE mailbox=box;
  result:=jsonb_build_object('id',box);
 ELSIF p_action='member' THEN
  IF NOT EXISTS(SELECT 1 FROM mail.webmail_boxes WHERE id=box AND organization=org) THEN RAISE EXCEPTION 'webmail_admin_denied'; END IF;
  -- Resolve only the tenant's exact sign-in identity. Delivery aliases and
  -- similarly spelled Gmail addresses do not identify a mailbox principal.
  IF p_data ? 'email' THEN
   IF coalesce(login_email,'') !~ '^[^@[:space:]]+@[^@[:space:]]+$'
      OR octet_length(org::text||'+'||login_email)>254 THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
   SELECT array_agg(u.id) INTO matches FROM public.user_info u
    WHERE u.organization=org AND lower(btrim(u.email_readonly))=login_email;
   IF coalesce(cardinality(matches),0)<>1 OR (actor_id IS NOT NULL AND actor_id<>matches[1]) OR
    NOT EXISTS(SELECT 1 FROM auth.users a WHERE a.id=matches[1] AND a.email=public.format_auth_email(org,login_email)
     AND a.deleted_at IS NULL AND NOT a.is_anonymous) THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
   actor_id:=matches[1];
  END IF;
  IF actor_id IS NULL THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
  result:=jsonb_build_object('ok',true,'userId',actor_id);
  IF (p_data->>'remove')::boolean THEN
   DELETE FROM mail.webmail_members WHERE actor=actor_id AND mailbox=box;
  ELSE
   address_list:=ARRAY(SELECT DISTINCT lower(value) FROM jsonb_array_elements_text(p_data->'sendAs'));
   IF NOT public.webmail_organization_member_internal(org,actor_id)
    OR EXISTS(SELECT unnest(address_list) EXCEPT SELECT address FROM mail.webmail_addresses WHERE mailbox=box)
   THEN RAISE EXCEPTION 'webmail_invalid_member'; END IF;
   INSERT INTO mail.webmail_members(mailbox,actor,manage,send_as)
    VALUES(box,actor_id,coalesce((p_data->>'manage')::boolean,false),address_list)
    ON CONFLICT(mailbox,actor) DO UPDATE SET manage=excluded.manage,send_as=excluded.send_as;
  END IF;
 ELSE RAISE EXCEPTION 'webmail_invalid_action'; END IF;
 INSERT INTO mail.webmail_audit(organization,actor,action,mailbox,target) VALUES(org,auth.uid(),p_action,box,
   CASE WHEN p_action='configure' THEN (p_data-'organization')::text ELSE coalesce(actor_id::text,p_data->>'domain',p_data->>'address') END);
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.webmail_admin_internal(text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: webmail/transport.sql
CREATE OR REPLACE FUNCTION public.webmail_receive(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid; b mail.webmail_boxes; new_id uuid:=gen_random_uuid(); parent uuid; original uuid; original_key text; stored_size bigint;
 fingerprint text:=p_data->>'digest'; header_ids text[]; rule jsonb; destination text:='inbox';
 tags text[]:='{}'; content_data jsonb; reply mail.webmail_items; sender text; incoming_from text:=lower(p_data->>'from');
 delivery text:=p_data->>'deliveryId'; raw_hash text:=p_data->>'rawHash'; receipt mail.webmail_inbound_receipts;
 delivery_result jsonb; silent_recovery boolean:=coalesce(p_data->'recoverySilent'='true',false);
BEGIN
 PERFORM public.require_service_role();
 IF p_data ? 'deliveryId' THEN
  IF coalesce(delivery,'') !~ '^[0-9a-f]{64}$' OR coalesce(raw_hash,'') !~ '^[0-9a-f]{64}$'
   OR p_data->>'mailboxId' IS NULL THEN RAISE EXCEPTION 'webmail_invalid_delivery'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('webmail:inbound:'||delivery,0));
  SELECT * INTO receipt FROM mail.webmail_inbound_receipts r WHERE r.delivery_id=delivery;
  IF FOUND THEN
   IF receipt.mailbox IS DISTINCT FROM (p_data->>'mailboxId')::uuid OR receipt.raw_hash IS DISTINCT FROM raw_hash
    THEN RETURN '{"blocked":"receipt_conflict"}'; END IF;
   RETURN receipt.result;
  END IF;
 END IF;
 box:=(public.webmail_resolve_recipient(p_data->>'recipient')->>'mailboxId')::uuid;
 IF box IS NULL OR (p_data ? 'mailboxId' AND (p_data->>'mailboxId')::uuid IS DISTINCT FROM box) THEN
  IF delivery IS NOT NULL THEN RETURN '{"blocked":"route_changed"}'; END IF;
  RAISE EXCEPTION 'webmail_invalid_route';
 END IF;
 IF coalesce(fingerprint,'') !~ '^[0-9a-f]{64}$' OR p_data->>'rawKey' IS NULL
  OR p_data->>'rawKey' !~ ('^mail/'||box||'/incoming/'||fingerprint||'/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/original[.]eml$')
  OR coalesce((p_data->>'rawSize')::bigint,-1) NOT BETWEEN 0 AND 26214400
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_data->'attachments') f WHERE (f->>'id')::uuid IS NULL
    OR coalesce((f->>'size')::bigint,-1) NOT BETWEEN 0 AND 26214400)
 THEN RAISE EXCEPTION 'webmail_invalid_route'; END IF;
 PERFORM 1 FROM mail.webmail_settings s JOIN mail.webmail_boxes x ON x.organization=s.organization WHERE x.id=box FOR SHARE OF s;
 SELECT * INTO b FROM mail.webmail_boxes WHERE id=box FOR UPDATE;
 IF NOT FOUND OR (public.webmail_resolve_recipient(p_data->>'recipient')->>'mailboxId')::uuid IS DISTINCT FROM box THEN
  IF delivery IS NOT NULL THEN RETURN '{"blocked":"route_changed"}'; END IF;
  RAISE EXCEPTION 'webmail_invalid_route';
 END IF;
 SELECT id,raw_key INTO original,original_key FROM mail.webmail_items WHERE mailbox=box AND digest=fingerprint;
 IF FOUND THEN
  IF original_key IS DISTINCT FROM p_data->>'rawKey' THEN
   PERFORM public.webmail_detach_incoming_internal(p_data->>'rawKey',p_data->'attachments');
  END IF;
  delivery_result:=jsonb_build_object('mailboxId',box,'id',original,'duplicate',true);
  IF delivery IS NOT NULL THEN
   INSERT INTO mail.webmail_inbound_receipts(delivery_id,mailbox,raw_hash,result) VALUES(delivery,box,raw_hash,delivery_result);
  END IF;
  RETURN delivery_result;
 END IF;
 header_ids:=ARRAY[trim(both '<>' FROM p_data->>'inReplyTo')]||
  ARRAY(SELECT trim(both '<>' FROM value) FROM jsonb_array_elements_text(p_data->'references'));
 SELECT i.thread_id INTO parent FROM mail.webmail_items i WHERE i.mailbox=box AND i.internet_id=ANY(header_ids)
 ORDER BY array_position(header_ids,i.internet_id),changed_at DESC LIMIT 1;
 IF parent IS NULL THEN
  SELECT i.thread_id INTO parent FROM mail.webmail_items i JOIN mail.webmail_deliveries d
   ON (d.mailbox,d.item,d.revision)=(i.mailbox,i.id,i.revision)
   JOIN public.email_messages q ON q.message_id=d.queue_id
   WHERE i.mailbox=box AND q.provider_message_id IN
    (SELECT split_part(h,'@',1) FROM unnest(header_ids) h WHERE h LIKE '%amazonses.com')
   ORDER BY i.changed_at DESC LIMIT 1;
 END IF;
 -- A mailbox's explicit folder rules win over automatic filing.
 IF p_data ? 'classification' THEN
  BEGIN
   IF public.webmail_settle_classification_internal(b.organization,box,fingerprint,p_data->'classification')
    THEN destination:='spam'; END IF;
  EXCEPTION WHEN OTHERS THEN
   destination:='inbox';
  END;
 END IF;
 FOR rule IN SELECT value FROM jsonb_array_elements(b.rules) LOOP
  IF rule->>'field' IN ('from','subject') AND length(rule->>'contains')>0 AND
   strpos(lower(p_data->>(rule->>'field')),lower(rule->>'contains'))>0 THEN
   IF rule->>'folder'=ANY(b.folders||ARRAY['inbox','archive','trash','spam']) THEN destination:=rule->>'folder'; END IF;
   IF rule->>'label'=ANY(b.labels) THEN tags:=array_append(tags,rule->>'label'); END IF;
  END IF;
 END LOOP;
 content_data:=public.webmail_reference_data_internal(p_data)||jsonb_build_object('from',coalesce(p_data->>'from',''),'to',coalesce(p_data->'to','[]'),
  'replyTo',coalesce(p_data->'replyTo','[]'),'cc',coalesce(p_data->'cc','[]'),'bcc','[]'::jsonb,'subject',coalesce(p_data->>'subject',''),
  'html',coalesce(p_data->>'html',''),'text',coalesce(p_data->>'text',''),'attachments',coalesce((SELECT jsonb_agg(value-'key') FROM jsonb_array_elements(p_data->'attachments')),'[]'));
 stored_size:=(p_data->>'rawSize')::bigint+coalesce((SELECT sum((value->>'size')::bigint) FROM jsonb_array_elements(p_data->'attachments')),0);
 IF NOT public.webmail_space_internal(box,stored_size+octet_length(content_data::text))
  OR EXISTS(SELECT 1 FROM mail.webmail_purge_jobs j WHERE j.object_key=p_data->>'rawKey') THEN
  IF delivery IS NULL THEN
   PERFORM public.webmail_detach_incoming_internal(p_data->>'rawKey',p_data->'attachments');
  END IF;
  RETURN jsonb_build_object('mailboxId',box,'id',NULL,'quotaExceeded',true);
 END IF;
 UPDATE mail.webmail_boxes SET used_bytes=used_bytes+stored_size+octet_length(content_data::text) WHERE id=box;
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,labels,digest,raw_key,internet_id,from_name,content,incoming_bytes,trashed_at)
 VALUES(box,new_id,coalesce(parent,new_id),'received',destination,tags,fingerprint,p_data->>'rawKey',
  nullif(trim(both '<>' FROM p_data->>'messageId'),''),
  nullif(btrim(left(p_data->>'fromName',160)),''),content_data,stored_size,CASE WHEN destination='trash' THEN now() END);
 IF NOT (delivery IS NOT NULL AND silent_recovery) AND destination='inbox' AND p_data->'digestEligible'='true' THEN
  BEGIN
   PERFORM public.webmail_digest_receive_internal(box,new_id);
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target) VALUES(b.organization,'digest_capture_failed',box,new_id::text);
  END;
 END IF;
 -- Do not let a bad or rate-limited automatic response roll back inbound mail.
 IF NOT (delivery IS NOT NULL AND silent_recovery) AND p_data->'autoReplyAllowed'='true' AND destination NOT IN ('trash','spam') AND b.vacation<>''
  AND incoming_from ~ '^[a-z0-9._%+-]+@[a-z0-9.-]+$'
  AND NOT EXISTS(SELECT 1 FROM mail.webmail_addresses WHERE address=incoming_from)
  AND NOT EXISTS(SELECT 1 FROM mail.webmail_items i WHERE i.mailbox=box AND i.changed_at>now()-interval '7 days'
   AND i.content->'automatic'='true' AND i.content->'to' ? incoming_from) THEN
  BEGIN
   SELECT address INTO sender FROM mail.webmail_addresses WHERE mailbox=box AND is_primary;
   IF public.can_send_webmail(box,b.vacation_actor,sender) THEN
    INSERT INTO mail.webmail_items(mailbox,id,thread_id,author,kind,folder,reply_to_id,content)
    VALUES(box,gen_random_uuid(),coalesce(parent,new_id),b.vacation_actor,'draft','drafts',new_id,
     jsonb_build_object('from',sender,'to',jsonb_build_array(incoming_from),'cc','[]'::jsonb,'bcc','[]'::jsonb,
      'subject','Automatická odpověď','text',b.vacation,'html','','automatic',true,'attachments','[]'::jsonb))
    RETURNING * INTO reply;
    IF NOT public.webmail_space_internal(box,reply.body_bytes) THEN RAISE EXCEPTION 'webmail_quota_exceeded'; END IF;
    UPDATE mail.webmail_boxes SET used_bytes=used_bytes+reply.body_bytes WHERE id=box;
    PERFORM public.webmail_submit_internal(reply,now());
   END IF;
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target) VALUES(b.organization,'vacation_failed',box,new_id::text);
  END;
 END IF;
 IF NOT (delivery IS NOT NULL AND silent_recovery) AND destination NOT IN ('trash','spam') THEN
  BEGIN
   PERFORM public.webmail_enqueue_incoming_push_internal(box,new_id);
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target)
    VALUES(b.organization,'incoming_push_failed',box,new_id::text);
  END;
 END IF;
 delivery_result:=jsonb_build_object('mailboxId',box,'id',new_id,'duplicate',false);
 IF delivery IS NOT NULL THEN
  INSERT INTO mail.webmail_inbound_receipts(delivery_id,mailbox,raw_hash,result) VALUES(delivery,box,raw_hash,delivery_result);
 END IF;
 RETURN delivery_result;
END $$;
REVOKE ALL ON FUNCTION public.webmail_resolve_recipient(text),public.webmail_register_upload(jsonb),
 public.webmail_receive(jsonb),public.webmail_verify_domain(bigint,text,boolean,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_resolve_recipient(text),public.webmail_register_upload(jsonb),
 public.webmail_receive(jsonb),public.webmail_verify_domain(bigint,text,boolean,boolean) TO service_role;
