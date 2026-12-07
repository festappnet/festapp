-- Opt-in exact bank email pairing for a selected event.

-- SOURCE: eshop_bank_sync/bank_sync_review_schema.sql
-- Internal ingestion evidence is separate from the bounded BankSync receipt.
CREATE TABLE IF NOT EXISTS eshop.bank_sync_email_automation (
 connection_id bigint PRIMARY KEY REFERENCES eshop.bank_sync_connections(id) ON DELETE CASCADE,
 occasion_id bigint NOT NULL REFERENCES public.occasions(id) ON DELETE CASCADE
);
ALTER TABLE eshop.bank_sync_email_automation ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.bank_sync_email_automation FROM PUBLIC,anon,authenticated,service_role;

ALTER TABLE eshop.bank_sync_inbox ADD COLUMN IF NOT EXISTS diagnostics jsonb;
CREATE INDEX IF NOT EXISTS transactions_email_confirmed_review_idx
 ON eshop.transactions(bank_account_id,amount,date) WHERE ingest_source='banksync_email_confirmed';
CREATE INDEX IF NOT EXISTS transactions_bank_email_duplicate_idx
 ON eshop.transactions(bank_account_id,date)
 WHERE ingest_source IN ('banksync_email_confirmed','banksync_api','fio_api','legacy_api','legacy');
CREATE INDEX IF NOT EXISTS bank_sync_inbox_unresolved_queue_idx
 ON eshop.bank_sync_inbox(connection_id,received_at,delivery_id) WHERE resolution IS NULL;
CREATE INDEX IF NOT EXISTS bank_sync_inbox_email_observation_idx
 ON eshop.bank_sync_inbox(connection_id,remote_transaction_id,received_at,delivery_id)
 WHERE (payload->'data'->>'source') ~ '(^|_)email$';
CREATE INDEX IF NOT EXISTS bank_sync_inbox_api_review_idx
 ON eshop.bank_sync_inbox(((diagnostics->>'transaction_id')::bigint))
 WHERE diagnostics->>'reason'='stored_unpaired_possible_duplicate';

CREATE UNIQUE INDEX IF NOT EXISTS bank_sync_inbox_reviewed_email_receipt_uidx
 ON eshop.bank_sync_inbox(((resolution->>'existing_transaction_id')::bigint))
 WHERE resolution->>'action'='api_same_movement';

CREATE TABLE IF NOT EXISTS eshop.bank_sync_review_signing_key (
 singleton boolean PRIMARY KEY CHECK(singleton),
 secret bytea NOT NULL DEFAULT extensions.gen_random_bytes(32)
);
INSERT INTO eshop.bank_sync_review_signing_key(singleton) VALUES(true) ON CONFLICT DO NOTHING;
ALTER TABLE eshop.bank_sync_review_signing_key ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.bank_sync_review_signing_key FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE IF NOT EXISTS eshop.bank_sync_api_review_events (
 instance_id text NOT NULL,
 consumer_app_id text NOT NULL,
 delivery_id text NOT NULL,
 revision integer NOT NULL CHECK(revision>0),
 decision jsonb NOT NULL,
 PRIMARY KEY(instance_id,consumer_app_id,delivery_id,revision),
 FOREIGN KEY(instance_id,consumer_app_id,delivery_id)
   REFERENCES eshop.bank_sync_inbox(instance_id,consumer_app_id,delivery_id)
);
ALTER TABLE eshop.bank_sync_api_review_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.bank_sync_api_review_events FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: eshop_bank_sync/bank_sync_email_confirmation.sql
-- Compare possible email duplicates by bank-local date.
CREATE OR REPLACE FUNCTION public.bank_sync_fact_dates_match_internal(p_tx eshop.transactions,p_data jsonb,p_days integer)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE SET search_path=public,extensions AS $$
DECLARE tx_day date; incoming_day date; v_shift interval; v_offset integer;
BEGIN
 IF p_tx.ingest_source IN ('legacy','legacy_api','fio_api')
   AND p_data->>'date_offset_min' ~ '^-?[0-9]{1,3}$' THEN
  v_offset:=(p_data->>'date_offset_min')::integer;
 END IF;
 IF abs(v_offset)<=840 THEN
  v_shift:=make_interval(mins=>v_offset);
  tx_day:=(p_tx.date+v_shift)::date;
  incoming_day:=(((p_data->>'date')::timestamptz AT TIME ZONE 'UTC')+v_shift)::date;
 ELSE
  tx_day:=((p_tx.date AT TIME ZONE 'UTC') AT TIME ZONE 'Europe/Prague')::date;
  incoming_day:=((p_data->>'date')::timestamptz AT TIME ZONE 'Europe/Prague')::date;
 END IF;
 RETURN abs(tx_day-incoming_day)<=p_days;
END;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_fact_dates_match_internal(eshop.transactions,jsonb,integer) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.bank_sync_counter_account_internal(p_account text,p_code text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 WITH parts AS (
  SELECT nullif(upper(regexp_replace(coalesce(p_account,''),'[[:space:]]','','g')),'') AS account,
    nullif(regexp_replace(coalesce(p_code,''),'[[:space:]]','','g'),'') AS code
 ), formatted AS (
  SELECT CASE WHEN code IS NULL OR account LIKE '%/%' OR account ~ '^[A-Z]{2}'
    THEN account ELSE account||'/'||code END AS account
  FROM parts
 )
 SELECT CASE WHEN account IS NOT NULL THEN coalesce(public.try_payment_reference_account_internal(account),account) END
 FROM formatted;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_counter_account_internal(text,text) FROM PUBLIC,anon,authenticated,service_role;

-- A match is a review hint. These fields can be identical for separate
-- transfers, and email can omit references or counter-account details.
CREATE OR REPLACE FUNCTION public.bank_sync_email_possible_duplicate_internal(p_tx eshop.transactions,p_data jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 WITH stored_signals AS MATERIALIZED (
   SELECT * FROM public.bank_transaction_signals_internal(p_tx.vs,p_tx.payer_reference,
     p_tx.message_for_recipient,p_tx.user_identification,p_tx.comment)
 ), incoming_signals AS MATERIALIZED (
   SELECT * FROM public.bank_transaction_signals_internal(p_data->>'raw_vs',p_data->>'payer_reference',
     p_data->>'message',p_data->>'user_identification',p_data->>'comment')
 ), accounts AS (
   SELECT public.bank_sync_counter_account_internal(p_tx.counter_account,p_tx.bank_code) AS stored,
     public.bank_sync_counter_account_internal(p_data->>'counter_account',p_data->>'bank_code') AS incoming
 )
 SELECT p_tx.amount IS NOT DISTINCT FROM (p_data->>'amount_cents')::numeric/100
  AND upper(trim(p_tx.currency)) IS NOT DISTINCT FROM upper(trim(p_data->>'currency'))
  AND public.bank_sync_fact_dates_match_internal(p_tx,p_data,1)
  AND (EXISTS(SELECT FROM stored_signals JOIN incoming_signals USING(kind,value))
    OR (NOT EXISTS(SELECT FROM stored_signals JOIN incoming_signals USING(kind))
      AND (stored=incoming OR stored IS NULL OR incoming IS NULL)))
 FROM accounts;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_email_possible_duplicate_internal(eshop.transactions,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- The connection lock held by the caller serializes both sides of ingestion.
CREATE OR REPLACE FUNCTION public.bank_sync_email_duplicate_candidates_internal(p_connection bigint,p_data jsonb,p_confirmed_only boolean)
RETURNS bigint[] LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH accounts AS (
  SELECT bank_account_id FROM eshop.bank_sync_connections WHERE id=p_connection
  UNION SELECT bank_account_id FROM eshop.bank_sync_account_aliases WHERE connection_id=p_connection
 ), prefiltered AS MATERIALIZED (
  SELECT t AS fact FROM accounts a JOIN eshop.transactions t ON t.bank_account_id=a.bank_account_id
  WHERE t.amount=(p_data->>'amount_cents')::numeric/100
   AND t.date BETWEEN ((p_data->>'date')::timestamptz AT TIME ZONE 'UTC')-interval '2 days'
                  AND ((p_data->>'date')::timestamptz AT TIME ZONE 'UTC')+interval '2 days'
   AND upper(trim(t.currency))=upper(trim(p_data->>'currency'))
   AND CASE WHEN p_confirmed_only THEN t.ingest_source='banksync_email_confirmed'
      AND NOT EXISTS(SELECT FROM eshop.bank_sync_inbox r
       WHERE r.resolution->>'action'='api_same_movement'
         AND (r.resolution->>'existing_transaction_id')::bigint=t.id)
     ELSE t.ingest_source IN ('banksync_email_confirmed','banksync_api','fio_api','legacy_api','legacy') END
 )
 SELECT coalesce(array_agg((fact).id::bigint ORDER BY (fact).id),'{}'::bigint[]) FROM prefiltered
 WHERE public.bank_sync_email_possible_duplicate_internal(fact,p_data);
$$;
REVOKE ALL ON FUNCTION public.bank_sync_email_duplicate_candidates_internal(bigint,jsonb,boolean) FROM PUBLIC,anon,authenticated,service_role;

-- Compare across aliases internally. Project only the details the actor can
-- read on each ledger account. A single redacted hint keeps the review visible.
CREATE OR REPLACE FUNCTION public.bank_sync_email_possible_duplicates_view_internal(p_ids bigint[])
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH candidates AS MATERIALIZED (
   SELECT t.*,public.can_read_bank_transactions(t.bank_account_id) AS can_read
   FROM eshop.transactions t WHERE t.id=ANY(p_ids)
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('transaction_id',t.id,'ingest_source',t.ingest_source,
  'transaction_paired',t.payment_info IS NOT NULL,
  'order_symbol',CASE WHEN o.occasion IS NOT NULL AND public.can_read_orders(o.occasion) THEN o.order_symbol END,
  'order_number',CASE WHEN o.occasion IS NOT NULL AND public.can_read_orders(o.occasion) THEN o.order_sequence END,
  'facts',jsonb_build_object('amount_cents',round(t.amount*100)::bigint,'currency',trim(t.currency),
    'date',t.date AT TIME ZONE 'UTC','raw_vs',nullif(trim(t.vs),''),'counter_account',t.counter_account,
    'bank_code',t.bank_code,'payer_reference',t.payer_reference)) ORDER BY t.id),'[]'::jsonb)
  || CASE WHEN EXISTS(SELECT FROM candidates WHERE NOT can_read)
    THEN '[{"restricted":true}]'::jsonb ELSE '[]'::jsonb END
 FROM candidates t LEFT JOIN eshop.orders o ON o.payment_info=t.payment_info WHERE t.can_read;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_email_possible_duplicates_view_internal(bigint[]) FROM PUBLIC,anon,authenticated,service_role;

-- Bind decisions to the current candidates without exposing restricted IDs.
CREATE OR REPLACE FUNCTION public.bank_sync_review_token_internal(p_inbox eshop.bank_sync_inbox,p_ids bigint[])
RETURNS text LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT encode(extensions.hmac(convert_to(jsonb_build_array(auth.uid(),p_inbox.connection_id,
   p_inbox.delivery_id,p_inbox.body_sha256,p_inbox.resolution,p_ids,
   (SELECT jsonb_agg(jsonb_build_array(t.id,t.payment_info) ORDER BY t.id)
    FROM eshop.transactions t WHERE t.id=ANY(p_ids)))::text,'UTF8'),secret,'sha256'),'hex')
 FROM eshop.bank_sync_review_signing_key WHERE singleton;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_review_token_internal(eshop.bank_sync_inbox,bigint[]) FROM PUBLIC,anon,authenticated,service_role;

-- A BankSync observation can have more than one transport delivery.
CREATE OR REPLACE FUNCTION public.bank_sync_email_source_row_internal(p_connection bigint,p_remote_id text)
RETURNS eshop.bank_sync_inbox LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT i FROM eshop.bank_sync_inbox i
 WHERE i.connection_id=p_connection AND i.remote_transaction_id=p_remote_id
  AND i.payload->'data'->>'source' ~ '(^|_)email$'
  AND i.outcome IN ('quarantined_identity','quarantined_conflict')
  AND (i.payload->'data'->>'amount_cents')::numeric>0
 ORDER BY (i.resolution IS NULL),i.received_at,i.delivery_id LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_email_source_row_internal(bigint,text) FROM PUBLIC,anon,authenticated,service_role;

-- Account authorization is completed before callers read any inbox facts,
-- digests or resolutions. In particular an alias alone grants no source access.
CREATE OR REPLACE FUNCTION public.bank_sync_email_authorized_connection_internal(p_bank_account bigint)
RETURNS eshop.bank_sync_connections LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE v_connection eshop.bank_sync_connections;
BEGIN
 PERFORM public.check_is_admin_for_bank_account(p_bank_account);
 SELECT bc.* INTO v_connection FROM eshop.bank_sync_connections bc WHERE bc.bank_account_id=p_bank_account
  OR EXISTS(SELECT FROM eshop.bank_sync_account_aliases a WHERE a.bank_account_id=p_bank_account AND a.connection_id=bc.id);
 IF v_connection.id IS NULL THEN RAISE EXCEPTION 'BANK_SYNC_OBSERVATION_NOT_FOUND'; END IF;
 PERFORM public.check_is_admin_for_bank_account(v_connection.bank_account_id);
 RETURN v_connection;
END;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_email_authorized_connection_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- One payable/editable target set for suggestions, manual lookup and mutation.
-- Paid/sent deposit orders remain eligible while a balance is outstanding.
CREATE OR REPLACE FUNCTION public.bank_sync_email_payable_targets_for_ids_internal(p_account bigint,p_currency text,p_ids bigint[])
RETURNS TABLE(payment_info_id bigint,order_id bigint,occasion_id bigint,candidate jsonb)
LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH eligible AS MATERIALIZED (
  SELECT pi.id,pi.amount,pi.currency_code,pi.variable_symbol,o.id AS order_id,o.occasion,o.order_symbol,o.order_sequence,o.state,o.data
  FROM eshop.payment_info pi JOIN eshop.orders o ON o.payment_info=pi.id JOIN public.occasions oc ON oc.id=o.occasion
  WHERE pi.id=ANY(p_ids) AND pi.bank_account=p_account AND pi.payment_method='bank'
   AND upper(trim(pi.currency_code))=upper(trim(p_currency)) AND pi.amount>0
   AND (o.state IN ('created','ordered','expired')
     OR (o.state IN ('paid','sent') AND pi.deposit_amount>0))
   AND NOT public.is_demo_occasion(o.occasion) AND NOT public.is_demo_bank_account(p_account)
   AND public.can_write_orders(o.occasion)
   AND EXISTS(SELECT FROM eshop.unit_bank_accounts a WHERE a.unit=oc.unit AND a.bank_account=p_account)
 ), totals AS MATERIALIZED (
  SELECT * FROM public.payment_financial_totals_bulk_internal((SELECT coalesce(array_agg(id::bigint),'{}'::bigint[]) FROM eligible))
 )
 SELECT e.id::bigint,e.order_id::bigint,e.occasion::bigint,jsonb_build_object(
  'payment_info_id',e.id,'order_id',e.order_id,'order_symbol',e.order_symbol,'order_number',e.order_sequence,
  'state',e.state,'customer_name',concat_ws(' ',coalesce(e.data->>'name',e.data->>'first_name'),coalesce(e.data->>'surname',e.data->>'last_name')),
  'customer_email',e.data->>'email','variable_symbol',e.variable_symbol::text,
  'remaining_due',greatest(e.amount-t.available,0),'currency',upper(trim(e.currency_code)))
 FROM eligible e JOIN totals t ON t.payment_id=e.id WHERE e.amount>t.available;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_email_payable_targets_for_ids_internal(bigint,text,bigint[]) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.bank_sync_email_lookup_signals_internal(p_query text)
RETURNS TABLE(kind text,value text) LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT 'vs',substring(trim(p_query) FROM '(?i)^(?:(?:VS|variabilní symbol)[[:space:]]*[:=-]?[[:space:]]*)?([0-9]{1,10})$')::bigint::text
 WHERE trim(coalesce(p_query,'')) ~ '(?i)^(?:(?:VS|variabilní symbol)[[:space:]]*[:=-]?[[:space:]]*)?[0-9]{1,10}$'
 UNION SELECT 'rf',public.normalize_creditor_reference(p_query)
 WHERE p_query IS NOT NULL AND public.is_valid_creditor_reference(p_query);
$$;
REVOKE ALL ON FUNCTION public.bank_sync_email_lookup_signals_internal(text) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.bank_sync_email_candidates_internal(p_account bigint,p_facts jsonb,p_query text DEFAULT NULL)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH signals AS MATERIALIZED (
  SELECT * FROM public.bank_transaction_signals_internal(p_facts->>'raw_vs',p_facts->>'payer_reference',
    p_facts->>'message',p_facts->>'user_identification',p_facts->>'comment') WHERE p_query IS NULL
  UNION SELECT * FROM public.bank_sync_email_lookup_signals_internal(p_query) WHERE p_query IS NOT NULL
 ), matched AS MATERIALIZED (
  SELECT pi.id FROM signals s JOIN eshop.payment_info pi ON pi.variable_symbol=CASE WHEN s.kind='vs' THEN s.value::bigint END
   WHERE s.kind='vs' AND pi.bank_account=p_account AND pi.payment_method='bank'
    AND upper(trim(pi.currency_code))=upper(trim(p_facts->>'currency'))
  UNION SELECT pi.id FROM signals s JOIN eshop.payment_info pi ON pi.creditor_reference=s.value
   WHERE s.kind='rf' AND pi.bank_account=p_account AND pi.payment_method='bank'
    AND upper(trim(pi.currency_code))=upper(trim(p_facts->>'currency'))
  UNION SELECT pi.id FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info
   WHERE p_query IS NOT NULL
    AND (o.order_symbol=trim(p_query) OR o.order_symbol=upper(trim(p_query))
      OR (trim(p_query) ~ '^[0-9]{1,18}$' AND o.order_sequence=trim(p_query)::bigint))
    AND pi.bank_account=p_account AND pi.payment_method='bank'
    AND upper(trim(pi.currency_code))=upper(trim(p_facts->>'currency'))
 )
 SELECT coalesce(jsonb_agg(target.candidate||jsonb_build_object('amount_matches',
  (target.candidate->>'remaining_due')::numeric=(p_facts->>'amount_cents')::numeric/100,
  'vs_matches',target.candidate->>'variable_symbol'=(
   SELECT value FROM public.bank_transaction_signals_internal(p_facts->>'raw_vs',NULL,NULL) WHERE kind='vs'
  )) ORDER BY target.order_id),'[]')
 FROM public.bank_sync_email_payable_targets_for_ids_internal(p_account,p_facts->>'currency',
   (SELECT coalesce(array_agg(id::bigint),'{}'::bigint[]) FROM matched)) target;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_email_candidates_internal(bigint,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.find_bank_sync_email_targets_v1(p_bank_account_id bigint,p_facts jsonb,p_query text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.bank_sync_email_authorized_connection_internal(p_bank_account_id);
 IF p_query IS NULL OR length(trim(p_query)) NOT BETWEEN 1 AND 100 OR octet_length(p_facts::text)>65536 THEN
  RAISE EXCEPTION 'BANK_SYNC_LOOKUP_INVALID'; END IF;
 RETURN public.bank_sync_email_candidates_internal(p_bank_account_id,p_facts,p_query);
END;
$$;
REVOKE ALL ON FUNCTION public.find_bank_sync_email_targets_v1(bigint,jsonb,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.find_bank_sync_email_targets_v1(bigint,jsonb,text) TO authenticated;

-- Keyset paging is stable when earlier rows are resolved by another admin.
-- Keep the queue and its Unit summary on the same unresolved source rows.
-- This SQL set function can inline so the queue's cursor stays indexable.
CREATE OR REPLACE FUNCTION public.bank_sync_email_pending_rows_internal(p_connection bigint)
RETURNS SETOF eshop.bank_sync_inbox LANGUAGE sql STABLE AS $$
 SELECT i.* FROM eshop.bank_sync_inbox i
 WHERE i.connection_id=p_connection
   AND i.payload->'data'->>'source' ~ '(^|_)email$'
   AND i.outcome IN ('quarantined_identity','quarantined_conflict') AND i.resolution IS NULL
   AND (i.payload->'data'->>'amount_cents')::numeric>0
   AND i.delivery_id=(public.bank_sync_email_source_row_internal(i.connection_id,i.remote_transaction_id)).delivery_id;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_email_pending_rows_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Each connection is counted once. The account choices are restricted to the
-- requested Unit; every choice and the canonical connection account must pass
-- the same live account rules used by the read and confirmation operations.
CREATE OR REPLACE FUNCTION public.get_unit_bank_email_queue_summary_v1(p_unit_id bigint)
RETURNS TABLE(connection_id bigint,accounts jsonb,pending_count bigint)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 IF public.can_manage_unit_bank_accounts(p_unit_id) IS DISTINCT FROM true THEN
  RAISE insufficient_privilege USING MESSAGE='User is not manager.';
 END IF;
 RETURN QUERY
 WITH linked_connections AS MATERIALIZED (
  SELECT c.id,jsonb_agg(jsonb_build_object('id',ba.id,'title',ba.title,'account_number',ba.account_number)
    ORDER BY ba.id<>c.bank_account_id,ba.id) AS account_choices
  FROM eshop.unit_bank_accounts u
  JOIN eshop.bank_accounts ba ON ba.id=u.bank_account
  LEFT JOIN eshop.bank_sync_account_aliases a ON a.bank_account_id=ba.id
  JOIN eshop.bank_sync_connections c ON c.bank_account_id=ba.id OR c.id=a.connection_id
  WHERE u.unit=p_unit_id AND ba.type<>'CASH'
    AND public.can_manage_bank_account(ba.id)
    AND public.can_manage_bank_account(c.bank_account_id)
  GROUP BY c.id
 )
 SELECT linked.id,linked.account_choices,
  (SELECT count(*) FROM public.bank_sync_email_pending_rows_internal(linked.id))
 FROM linked_connections linked
 ORDER BY linked.id;
END;
$$;
REVOKE ALL ON FUNCTION public.get_unit_bank_email_queue_summary_v1(bigint) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_unit_bank_email_queue_summary_v1(bigint) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_bank_sync_email_queue_page_v1(p_bank_account_id bigint,p_limit integer DEFAULT 50,p_cursor jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_connection eshop.bank_sync_connections; v_result jsonb; v_limit integer:=least(greatest(coalesce(p_limit,50),1),100);
BEGIN
 v_connection:=public.bank_sync_email_authorized_connection_internal(p_bank_account_id);
 SELECT coalesce(jsonb_agg(item ORDER BY received_at,delivery_id),'[]') INTO v_result FROM (
  SELECT i.received_at,i.delivery_id,jsonb_build_object('delivery_id',i.delivery_id,'body_sha256',i.body_sha256,
   'facts',i.payload->'data','received_at',i.received_at,
   'possible_duplicates',public.bank_sync_email_possible_duplicates_view_internal(d.ids),
   'duplicate_review_token',CASE WHEN cardinality(d.ids)>0 THEN public.bank_sync_review_token_internal(i,d.ids) END,
   'candidates',public.bank_sync_email_candidates_internal(p_bank_account_id,i.payload->'data')) AS item
  FROM public.bank_sync_email_pending_rows_internal(v_connection.id) i
  CROSS JOIN LATERAL (SELECT public.bank_sync_email_duplicate_candidates_internal(
    v_connection.id,i.payload->'data',false) AS ids) d
  WHERE (p_cursor IS NULL OR (i.received_at,i.delivery_id)>
     ((p_cursor->>'received_at')::timestamptz,p_cursor->>'delivery_id'))
  ORDER BY i.received_at,i.delivery_id LIMIT v_limit+1
 ) q;
 RETURN jsonb_build_object('items',(SELECT coalesce(jsonb_agg(value ORDER BY ordinality),'[]')
   FROM jsonb_array_elements(v_result) WITH ORDINALITY WHERE ordinality<=v_limit),
  'next_cursor',CASE WHEN jsonb_array_length(v_result)>v_limit THEN jsonb_build_object(
    'received_at',v_result->(v_limit-1)->'received_at','delivery_id',v_result->(v_limit-1)->'delivery_id') END);
END;
$$;
REVOKE ALL ON FUNCTION public.get_bank_sync_email_queue_page_v1(bigint,integer,jsonb) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.get_bank_sync_email_queue_page_v1(bigint,integer,jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.bank_sync_store_email_transaction_internal(p_bank_account bigint,p_data jsonb)
RETURNS bigint LANGUAGE sql SET search_path=public,extensions AS $$
 INSERT INTO eshop.transactions(bank_account_id,amount,currency,date,vs,ks,ss,payer_reference,
  message_for_recipient,counter_account,counter_account_name,bank_code,bank_name,user_identification,comment,ingest_source)
 VALUES(p_bank_account,(p_data->>'amount_cents')::numeric/100,upper(trim(p_data->>'currency')),
  (p_data->>'date')::timestamptz AT TIME ZONE 'UTC',nullif(p_data->>'raw_vs',''),p_data->>'ks',p_data->>'ss',
  p_data->>'payer_reference',p_data->>'message',p_data->>'counter_account',p_data->>'sender_name',p_data->>'bank_code',
  p_data->>'bank_name',p_data->>'user_identification',p_data->>'comment','banksync_email_confirmed') RETURNING id;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_store_email_transaction_internal(bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- Caller holds the payment policy fence, delivery lock and connection lock.
CREATE OR REPLACE FUNCTION public.bank_sync_auto_pair_email_internal(p_connection bigint,p_delivery text)
RETURNS bigint LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE
 v_connection eshop.bank_sync_connections;
 v_inbox eshop.bank_sync_inbox;
 v_data jsonb;
 v_order eshop.orders;
 v_payment eshop.payment_info;
 v_occasion bigint;
 v_payment_ids bigint[];
 v_vs bigint;
 v_amount numeric;
 v_date timestamptz;
 v_transaction_id bigint;
BEGIN
 SELECT * INTO v_connection FROM eshop.bank_sync_connections WHERE id=p_connection FOR UPDATE;
 SELECT a.occasion_id INTO v_occasion FROM eshop.bank_sync_email_automation a
 JOIN public.occasions o ON o.id=a.occasion_id
 JOIN eshop.unit_bank_accounts u ON u.unit=o.unit AND u.bank_account=v_connection.bank_account_id
 WHERE a.connection_id=p_connection;
 IF v_occasion IS NULL OR v_connection.provider<>'RAIFFEISENBANK' OR v_connection.mode<>'email'
   OR v_connection.state<>'connected' OR v_connection.legacy_blocked_at IS NULL
   OR public.is_demo_occasion(v_occasion) OR public.is_demo_bank_account(v_connection.bank_account_id) THEN
  RETURN NULL;
 END IF;
 SELECT * INTO v_inbox FROM eshop.bank_sync_inbox
 WHERE instance_id=v_connection.instance_id AND consumer_app_id=v_connection.consumer_app_id
   AND connection_id=p_connection AND delivery_id=p_delivery FOR UPDATE;
 v_data:=v_inbox.payload->'data';
 IF v_inbox.delivery_id IS NULL OR v_inbox.epoch IS DISTINCT FROM v_connection.epoch OR v_inbox.resolution IS NOT NULL
   OR (v_inbox.outcome IS NOT NULL AND v_inbox.outcome<>'quarantined_identity')
   OR v_connection.pairing_code IS NULL OR v_inbox.payload->>'pairing_code' IS DISTINCT FROM v_connection.pairing_code
   OR v_data->>'source' IS DISTINCT FROM 'email' OR v_data->>'identity_kind' IS DISTINCT FROM 'observation'
   OR v_data->>'identity_provenance' IS DISTINCT FROM 'authenticated_email_unverified_movement'
   OR v_data->>'direction' IS DISTINCT FROM 'incoming' OR v_data->>'currency' IS DISTINCT FROM 'CZK'
   OR (v_data->>'raw_vs' ~ '^[0-9]{1,10}$') IS DISTINCT FROM true THEN
  RETURN NULL;
 END IF;
 v_vs:=(v_data->>'raw_vs')::bigint;
 v_amount:=(v_data->>'amount_cents')::numeric/100;
 v_date:=(v_data->>'date')::timestamptz;
 IF v_vs=0 OR v_amount<=0 OR v_date IS NULL OR v_date>v_inbox.received_at
   OR cardinality(public.bank_sync_email_duplicate_candidates_internal(p_connection,v_data,false))>0
   OR EXISTS(SELECT FROM eshop.bank_sync_inbox i WHERE i.connection_id=p_connection
     AND i.remote_transaction_id=v_inbox.remote_transaction_id AND i.resolution IS NOT NULL) THEN
  RETURN NULL;
 END IF;
 SELECT array_agg(p.id ORDER BY p.id) INTO v_payment_ids FROM eshop.payment_info p
 WHERE p.bank_account=v_connection.bank_account_id AND p.variable_symbol=v_vs AND p.currency_code='CZK';
 IF cardinality(v_payment_ids) IS DISTINCT FROM 1 THEN RETURN NULL; END IF;
 SELECT * INTO v_order FROM eshop.orders WHERE payment_info=v_payment_ids[1] AND occasion=v_occasion;
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[v_order.id]);
 SELECT * INTO v_order FROM eshop.orders WHERE id=v_order.id;
 SELECT * INTO v_payment FROM eshop.payment_info WHERE id=v_payment_ids[1] FOR UPDATE;
 IF v_order.occasion IS DISTINCT FROM v_occasion OR v_order.payment_info IS DISTINCT FROM v_payment.id
   OR v_order.state IS DISTINCT FROM 'ordered' OR v_date<date_trunc('minute',v_order.created_at)
   OR v_payment.bank_account IS DISTINCT FROM v_connection.bank_account_id
   OR v_payment.variable_symbol IS DISTINCT FROM v_vs OR v_payment.currency_code IS DISTINCT FROM 'CZK'
   OR v_payment.payment_method IS DISTINCT FROM 'bank' OR v_payment.amount IS DISTINCT FROM v_amount
   OR EXISTS(SELECT FROM public.bank_transaction_signals_internal(v_data->>'raw_vs',v_data->>'payer_reference',
     v_data->>'message',v_data->>'user_identification',v_data->>'comment') s
     WHERE s.kind='rf' AND s.value IS DISTINCT FROM v_payment.creditor_reference)
   OR coalesce(v_payment.paid,0)<>0 OR coalesce(v_payment.returned,0)<>0
   OR EXISTS(SELECT FROM eshop.transactions WHERE payment_info=v_payment.id) THEN
  RETURN NULL;
 END IF;
 v_transaction_id:=public.bank_sync_store_email_transaction_internal(v_connection.bank_account_id,v_data);
 PERFORM public.apply_transaction_pairing(v_transaction_id,v_payment.id,'automatic_email_reference','service',
   jsonb_build_object('delivery_id',p_delivery));
 UPDATE eshop.bank_sync_inbox SET resolved_at=now(),resolution=jsonb_build_object(
   'action','confirmed','confirmation_mode','automatic','confirmed_at',now(),
   'transaction_id',v_transaction_id,'payment_info_id',v_payment.id,'transaction_paired',true)
 WHERE instance_id=v_inbox.instance_id AND consumer_app_id=v_inbox.consumer_app_id AND delivery_id=p_delivery;
 RETURN v_transaction_id;
END;
$$;
REVOKE ALL ON FUNCTION public.bank_sync_auto_pair_email_internal(bigint,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.confirm_bank_sync_email_observation(
 p_bank_account_id bigint,p_delivery_id text,p_payment_info_id bigint,
 p_expected_body_sha256 text,p_checked_internet_banking boolean,p_not_duplicate boolean DEFAULT false,
 p_duplicate_review_token text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 v_connection eshop.bank_sync_connections; v_inbox eshop.bank_sync_inbox; v_payment eshop.payment_info;
 v_source eshop.bank_sync_inbox; v_review_token text;
 v_data jsonb; v_transaction_id bigint; v_result jsonb; v_organization bigint; v_unit bigint; v_occasion bigint; v_order bigint; v_ids bigint[];
BEGIN
 v_connection:=public.bank_sync_email_authorized_connection_internal(p_bank_account_id);
 -- Order authorization also precedes inbox access, digest tests and replay.
 SELECT oc.organization,oc.unit,oc.id,o.id INTO v_organization,v_unit,v_occasion,v_order FROM eshop.orders o
 JOIN public.occasions oc ON oc.id=o.occasion WHERE o.payment_info=p_payment_info_id;
 IF v_occasion IS NULL THEN RAISE EXCEPTION 'BANK_SYNC_TARGET_MISMATCH'; END IF;
 PERFORM public.check_is_editor_order_on_occasion(v_occasion);
 IF NOT EXISTS(SELECT FROM eshop.payment_info WHERE id=p_payment_info_id AND bank_account=p_bank_account_id) THEN
  RAISE EXCEPTION 'BANK_SYNC_TARGET_MISMATCH';
 END IF;
 IF p_checked_internet_banking IS DISTINCT FROM true THEN RAISE EXCEPTION 'BANK_SYNC_ATTESTATION_REQUIRED'; END IF;
 -- Recovery of an existing bank receipt is independent of new-sales policy.
 PERFORM public.payment_policy_fence_internal(v_organization);
 PERFORM pg_advisory_xact_lock(hashtextextended(v_connection.instance_id||':'||v_connection.consumer_app_id||':'||p_delivery_id,0));
 SELECT * INTO v_connection FROM eshop.bank_sync_connections WHERE id=v_connection.id FOR UPDATE;
 PERFORM public.check_is_admin_for_bank_account(v_connection.bank_account_id);
 SELECT * INTO v_inbox FROM eshop.bank_sync_inbox WHERE instance_id=v_connection.instance_id
  AND consumer_app_id=v_connection.consumer_app_id AND delivery_id=p_delivery_id AND connection_id=v_connection.id FOR UPDATE;
 IF v_inbox.delivery_id IS NULL THEN RAISE EXCEPTION 'BANK_SYNC_OBSERVATION_NOT_FOUND'; END IF;
 IF v_inbox.body_sha256 IS DISTINCT FROM p_expected_body_sha256 THEN RAISE EXCEPTION 'BANK_SYNC_DELIVERY_CONFLICT'; END IF;
 IF (v_inbox.payload->'data'->>'source' ~ '(^|_)email$') IS DISTINCT FROM true THEN
  RAISE EXCEPTION 'BANK_SYNC_NOT_CONFIRMABLE'; END IF;
 v_source:=public.bank_sync_email_source_row_internal(v_inbox.connection_id,v_inbox.remote_transaction_id);
 IF v_source.delivery_id IS NULL THEN RAISE EXCEPTION 'BANK_SYNC_NOT_CONFIRMABLE'; END IF;
 IF v_source.payload->'data' IS DISTINCT FROM v_inbox.payload->'data' THEN
  RAISE EXCEPTION 'BANK_SYNC_OBSERVATION_CONFLICT';
 END IF;
 v_inbox:=v_source;
 IF v_inbox.resolution IS NOT NULL THEN
  IF v_inbox.resolution->>'action'='confirmed' AND (v_inbox.resolution->>'payment_info_id')::bigint=p_payment_info_id THEN
   RETURN (v_inbox.resolution-'possible_duplicate_transaction_ids')||jsonb_build_object('transaction_paired',coalesce((SELECT t.payment_info IS NOT NULL
     FROM eshop.transactions t WHERE t.id=(v_inbox.resolution->>'transaction_id')::bigint),false));
  END IF;
  RAISE EXCEPTION 'BANK_SYNC_ALREADY_RESOLVED';
 END IF;
 v_data:=v_inbox.payload->'data';
 IF v_inbox.outcome IS NULL OR v_inbox.outcome NOT IN ('quarantined_identity','quarantined_conflict')
  OR (v_data->>'source' ~ '(^|_)email$') IS DISTINCT FROM true
  OR ((v_data->>'amount_cents')::numeric>0) IS DISTINCT FROM true OR v_connection.legacy_blocked_at IS NULL THEN
  RAISE EXCEPTION 'BANK_SYNC_NOT_CONFIRMABLE'; END IF;
 SELECT * INTO v_payment FROM eshop.payment_info WHERE id=p_payment_info_id;
 IF v_payment.bank_account IS DISTINCT FROM p_bank_account_id OR v_payment.payment_method IS DISTINCT FROM 'bank'
   OR upper(trim(v_payment.currency_code)) IS DISTINCT FROM upper(trim(v_data->>'currency')) THEN
  RAISE EXCEPTION 'BANK_SYNC_TARGET_MISMATCH'; END IF;
 v_ids:=public.bank_sync_email_duplicate_candidates_internal(v_connection.id,v_data,false);
 IF cardinality(v_ids)>0 OR p_not_duplicate IS TRUE THEN
  PERFORM 1 FROM eshop.transactions WHERE id=ANY(v_ids) ORDER BY id FOR UPDATE;
  v_review_token:=public.bank_sync_review_token_internal(v_inbox,v_ids);
  IF p_not_duplicate IS DISTINCT FROM true OR p_duplicate_review_token IS DISTINCT FROM v_review_token THEN
   RETURN jsonb_build_object('action','possible_duplicate','transaction_paired',false,
     'duplicate_review_token',v_review_token,
     'possible_duplicates',public.bank_sync_email_possible_duplicates_view_internal(v_ids));
  END IF;
 END IF;
 IF NOT EXISTS(SELECT FROM public.bank_sync_email_payable_targets_for_ids_internal(p_bank_account_id,v_data->>'currency',ARRAY[p_payment_info_id])
   WHERE payment_info_id=p_payment_info_id AND occasion_id=v_occasion) THEN RAISE EXCEPTION 'BANK_SYNC_TARGET_MISMATCH'; END IF;
 v_transaction_id:=public.bank_sync_store_email_transaction_internal(v_connection.bank_account_id,v_data);
 -- Acquire the same order/payment locks as pairing, then validate eligibility
 -- again. A concurrent confirmation cannot turn a paid order into an overpayment.
 PERFORM public.lock_order_capacity_scope_internal(ARRAY[v_order]);
 PERFORM 1 FROM eshop.payment_info WHERE id=p_payment_info_id FOR UPDATE;
 IF NOT EXISTS(SELECT FROM public.bank_sync_email_payable_targets_for_ids_internal(p_bank_account_id,v_data->>'currency',ARRAY[p_payment_info_id])
   WHERE payment_info_id=p_payment_info_id AND occasion_id=v_occasion) THEN RAISE EXCEPTION 'BANK_SYNC_TARGET_MISMATCH'; END IF;
 v_result:=jsonb_build_object('action','confirmed','actor_id',auth.uid(),'confirmed_at',now(),
  'payment_info_id',p_payment_info_id,'transaction_id',v_transaction_id,'facts',v_data,'checked_internet_banking',true,
  'not_duplicate',p_not_duplicate IS TRUE,'possible_duplicate_transaction_ids',coalesce(to_jsonb(v_ids),'[]'),
  'transaction_paired',true);
 UPDATE eshop.bank_sync_inbox SET resolution=v_result,resolved_at=now()
 WHERE instance_id=v_inbox.instance_id AND consumer_app_id=v_inbox.consumer_app_id AND delivery_id=v_inbox.delivery_id;
 PERFORM public.apply_transaction_pairing(v_transaction_id,p_payment_info_id,'email_admin_confirmation','user',
  jsonb_build_object('delivery_id',p_delivery_id,'checked_internet_banking',true,'not_duplicate',p_not_duplicate IS TRUE));
 -- Pairing locked the stored order and payment. Recheck scope and permissions;
 -- payable state was intentionally consumed by the successful paid transition.
 PERFORM public.check_is_editor_order_on_occasion(v_occasion);
 IF NOT EXISTS(SELECT FROM eshop.payment_info target_payment JOIN eshop.orders o ON o.payment_info=target_payment.id
   JOIN public.occasions oc ON oc.id=o.occasion JOIN eshop.unit_bank_accounts a ON a.unit=oc.unit AND a.bank_account=target_payment.bank_account
   WHERE target_payment.id=p_payment_info_id AND target_payment.bank_account=p_bank_account_id AND target_payment.payment_method='bank'
    AND upper(trim(target_payment.currency_code))=upper(trim(v_data->>'currency')) AND oc.id=v_occasion AND oc.unit=v_unit AND oc.organization=v_organization) THEN
  RAISE EXCEPTION 'BANK_SYNC_TARGET_MISMATCH'; END IF;
 RETURN v_result-'possible_duplicate_transaction_ids';
END;
$$;
REVOKE ALL ON FUNCTION public.confirm_bank_sync_email_observation(bigint,text,bigint,text,boolean,boolean,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.confirm_bank_sync_email_observation(bigint,text,bigint,text,boolean,boolean,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.dismiss_bank_sync_email_observation(p_bank_account_id bigint,p_delivery_id text,p_expected_body_sha256 text,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_connection eshop.bank_sync_connections; v_inbox eshop.bank_sync_inbox; v_source eshop.bank_sync_inbox; v_result jsonb;
BEGIN
 v_connection:=public.bank_sync_email_authorized_connection_internal(p_bank_account_id);
 IF length(trim(p_reason)) NOT BETWEEN 1 AND 240 OR p_reason IS NULL THEN RAISE EXCEPTION 'BANK_SYNC_DISMISS_REASON_REQUIRED'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(v_connection.instance_id||':'||v_connection.consumer_app_id||':'||p_delivery_id,0));
 SELECT * INTO v_connection FROM eshop.bank_sync_connections WHERE id=v_connection.id FOR UPDATE;
 PERFORM public.check_is_admin_for_bank_account(v_connection.bank_account_id);
 SELECT * INTO v_inbox FROM eshop.bank_sync_inbox WHERE instance_id=v_connection.instance_id AND consumer_app_id=v_connection.consumer_app_id
  AND connection_id=v_connection.id AND delivery_id=p_delivery_id FOR UPDATE;
 IF v_inbox.delivery_id IS NULL THEN RAISE EXCEPTION 'BANK_SYNC_OBSERVATION_NOT_FOUND'; END IF;
 IF v_inbox.body_sha256 IS DISTINCT FROM p_expected_body_sha256 THEN RAISE EXCEPTION 'BANK_SYNC_DELIVERY_CONFLICT'; END IF;
 IF (v_inbox.payload->'data'->>'source' ~ '(^|_)email$') IS DISTINCT FROM true THEN
  RAISE EXCEPTION 'BANK_SYNC_NOT_CONFIRMABLE'; END IF;
 -- Dismiss the same source observation for all of its transport deliveries.
 v_source:=public.bank_sync_email_source_row_internal(v_inbox.connection_id,v_inbox.remote_transaction_id);
 IF v_source.delivery_id IS NULL THEN RAISE EXCEPTION 'BANK_SYNC_NOT_CONFIRMABLE'; END IF;
 IF v_source.payload->'data' IS DISTINCT FROM v_inbox.payload->'data' THEN
  RAISE EXCEPTION 'BANK_SYNC_OBSERVATION_CONFLICT';
 END IF;
 v_inbox:=v_source;
 IF v_inbox.resolution IS NOT NULL THEN
  IF v_inbox.resolution->>'action'='dismissed' AND v_inbox.resolution->>'reason'=trim(p_reason) THEN RETURN v_inbox.resolution; END IF;
  RAISE EXCEPTION 'BANK_SYNC_ALREADY_RESOLVED';
 END IF;
 IF (v_inbox.payload->'data'->>'source' ~ '(^|_)email$') IS DISTINCT FROM true OR v_inbox.outcome IS NULL OR v_inbox.outcome NOT IN ('quarantined_identity','quarantined_conflict') THEN RAISE EXCEPTION 'BANK_SYNC_NOT_CONFIRMABLE'; END IF;
 v_result:=jsonb_build_object('action','dismissed','actor_id',auth.uid(),'resolved_at',now(),'reason',trim(p_reason),'facts',v_inbox.payload->'data');
 UPDATE eshop.bank_sync_inbox SET resolution=v_result,resolved_at=now()
  WHERE instance_id=v_inbox.instance_id AND consumer_app_id=v_inbox.consumer_app_id AND delivery_id=v_inbox.delivery_id;
 RETURN v_result;
END;
$$;
REVOKE ALL ON FUNCTION public.dismiss_bank_sync_email_observation(bigint,text,text,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.dismiss_bank_sync_email_observation(bigint,text,text,text) TO authenticated;

-- SOURCE: eshop_bank_sync/ingest_bank_sync_transaction.sql
CREATE OR REPLACE FUNCTION public.ingest_bank_sync_transaction(
  p_instance_id text, p_consumer_app_id text, p_body_sha256 text, p_envelope jsonb
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
  v_data jsonb := p_envelope->'data';
  v_delivery text := p_envelope->>'delivery_id';
  v_connection eshop.bank_sync_connections%ROWTYPE;
  v_inbox eshop.bank_sync_inbox%ROWTYPE;
  v_tx eshop.transactions%ROWTYPE;
  v_ids bigint[];
  v_identity text := v_data->>'transaction_id';
  v_amount numeric;
  v_date timestamptz;
  v_outcome text;
  v_match jsonb;
  v_receipt jsonb;
  v_source_id bigint;
  v_command_id bigint;
  v_refund jsonb;
  v_possible_duplicate_ids bigint[];
  v_skip_matching boolean:=false;
  v_email_organization bigint;
  v_email_transaction_id bigint;
BEGIN
  PERFORM public.require_service_role();
  IF p_consumer_app_id IS DISTINCT FROM 'festapp' OR nullif(p_instance_id,'') IS NULL
    OR p_body_sha256 IS NULL OR p_body_sha256 !~ '^[0-9a-f]{64}$'
    OR p_envelope->>'event' IS DISTINCT FROM 'transaction.received'
    OR p_envelope->>'event_version' IS DISTINCT FROM '2'
    OR v_delivery IS NULL OR v_delivery !~ '^[0-9A-HJKMNP-TV-Z]{26}$'
    OR v_data->>'currency' IS NULL OR v_data->>'currency' NOT IN ('CZK','EUR','USD')
    OR jsonb_typeof(v_data->'amount_cents') IS DISTINCT FROM 'number'
    OR v_data->>'amount_cents' !~ '^-?[0-9]+$'
    OR abs((v_data->>'amount_cents')::numeric)>9007199254740991
    OR v_data->>'id' IS NULL OR v_data->>'bank_account_id' IS NULL
    OR v_data->>'date' IS NULL OR v_data->>'date' !~ 'T.*(Z|[+-][0-9]{2}:[0-9]{2})$' THEN
    RAISE EXCEPTION 'BANK_SYNC_INVALID_ENVELOPE';
  END IF;
  v_amount := (v_data->>'amount_cents')::numeric/100;
  v_date := (v_data->>'date')::timestamptz;
  IF v_data->>'direction' IS DISTINCT FROM (CASE WHEN v_amount>0 THEN 'incoming' WHEN v_amount<0 THEN 'outgoing' ELSE 'zero' END) THEN
    RAISE EXCEPTION 'BANK_SYNC_INVALID_DIRECTION';
  END IF;

  IF v_data->>'source'='email' AND v_amount>0 THEN
    SELECT o.organization INTO v_email_organization
    FROM eshop.bank_sync_connections c JOIN eshop.bank_sync_email_automation a ON a.connection_id=c.id
    JOIN public.occasions o ON o.id=a.occasion_id
    WHERE c.instance_id=p_instance_id AND c.consumer_app_id=p_consumer_app_id
      AND c.remote_bank_account_id=v_data->>'bank_account_id';
    IF FOUND THEN PERFORM public.payment_policy_fence_internal(v_email_organization); END IF;
  END IF;
  -- Lock order: policy fence -> delivery advisory -> connection -> ledger/order/payment.
  -- Legacy writers hold the same account row barrier before any ledger writes.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_instance_id||':'||p_consumer_app_id||':'||v_delivery,0));
  SELECT * INTO v_inbox FROM eshop.bank_sync_inbox
    WHERE instance_id=p_instance_id AND consumer_app_id=p_consumer_app_id AND delivery_id=v_delivery;
  IF FOUND THEN
    IF v_inbox.body_sha256<>p_body_sha256 THEN RAISE EXCEPTION 'BANK_SYNC_DELIVERY_CONFLICT'; END IF;
    RETURN v_inbox.receipt;
  END IF;
  SELECT * INTO v_connection FROM eshop.bank_sync_connections
    WHERE instance_id=p_instance_id AND consumer_app_id=p_consumer_app_id
      AND remote_bank_account_id=v_data->>'bank_account_id' FOR UPDATE;
  INSERT INTO eshop.bank_sync_inbox(instance_id,consumer_app_id,delivery_id,body_sha256,event_version,
    remote_transaction_id,connection_id,epoch,payload)
    VALUES(p_instance_id,p_consumer_app_id,v_delivery,p_body_sha256,'2',v_data->>'id',v_connection.id,v_connection.epoch,p_envelope);

  IF v_connection.id IS NULL THEN v_outcome:='quarantined_scope';
  ELSIF v_connection.state='shadow' THEN v_outcome:='shadow_recorded';
  ELSIF v_connection.state NOT IN ('connected','degraded') OR v_connection.legacy_blocked_at IS NULL THEN v_outcome:='quarantined_scope';
  ELSIF v_data->>'identity_kind' IS DISTINCT FROM 'movement'
    OR v_data->>'identity_provenance' IS DISTINCT FROM 'fio_api_column22'
    OR v_data->>'source' IS DISTINCT FROM 'fio_api'
    OR v_connection.provider<>'FIO' OR nullif(v_identity,'') IS NULL THEN
    v_outcome:='quarantined_identity';
    IF (v_data->>'source' ~ '(^|_)email$') AND v_amount>0 THEN
      IF v_email_organization IS NOT NULL THEN
        v_email_transaction_id:=public.bank_sync_auto_pair_email_internal(v_connection.id,v_delivery);
      END IF;
      IF v_email_transaction_id IS NULL THEN
        v_possible_duplicate_ids:=public.bank_sync_email_duplicate_candidates_internal(v_connection.id,v_data,false);
      ELSE
        SELECT * INTO v_tx FROM eshop.transactions WHERE id=v_email_transaction_id;
        v_outcome:='paired';
      END IF;
    END IF;
  ELSE
    SELECT t.* INTO v_tx FROM eshop.bank_transaction_identities i
      JOIN eshop.transactions t ON t.id=i.transaction_id
      WHERE i.instance_id=p_instance_id AND i.provider=v_connection.provider
        AND i.physical_account=v_connection.physical_account AND i.identity_kind='movement' AND i.identity_value=v_identity
      FOR UPDATE OF t;
    IF v_tx.id IS NULL AND v_identity ~ '^[0-9]{1,19}$' AND v_identity::numeric<=9223372036854775807 THEN
      v_source_id:=v_identity::bigint;
      SELECT array_agg(id ORDER BY id) INTO v_ids FROM eshop.transactions
        WHERE transaction_id=v_source_id AND ingest_source='fio_api'
          AND (bank_account_id=v_connection.bank_account_id OR bank_account_id IN
            (SELECT bank_account_id FROM eshop.bank_sync_account_aliases WHERE connection_id=v_connection.id));
      IF cardinality(v_ids)>1 THEN v_outcome:='quarantined_conflict';
      ELSIF cardinality(v_ids)=1 THEN SELECT * INTO v_tx FROM eshop.transactions WHERE id=v_ids[1] FOR UPDATE;
      END IF;
    END IF;
    -- Keep each proven API movement and its own identity. If a manually
    -- confirmed email might describe it, leave the new credit for review.
    IF v_outcome IS NULL AND v_tx.id IS NULL AND v_amount>0 THEN
      v_possible_duplicate_ids:=public.bank_sync_email_duplicate_candidates_internal(v_connection.id,v_data,true);
      v_skip_matching:=cardinality(v_possible_duplicate_ids)>0;
    END IF;
    IF v_outcome IS NULL AND v_tx.id IS NOT NULL THEN
      IF NOT public.bank_sync_existing_facts_match(v_tx,v_data) THEN
        v_outcome:='quarantined_conflict';
      ELSE v_outcome:='already_ingested';
      END IF;
    END IF;
    IF v_outcome IS NULL THEN
      IF v_data->>'command_id' ~ '^[0-9]{1,19}$' AND (v_data->>'command_id')::numeric<=9223372036854775807 THEN
        v_command_id:=(v_data->>'command_id')::bigint;
      END IF;
      INSERT INTO eshop.transactions(transaction_id,bank_account_id,amount,currency,date,vs,ks,ss,
        command_id,payer_reference,message_for_recipient,counter_account,counter_account_name,bank_code,bank_name,
        user_identification,transaction_type,performed_by,comment,ingest_source)
        VALUES(v_source_id,v_connection.bank_account_id,v_amount,v_data->>'currency',v_date AT TIME ZONE 'UTC',
          nullif(v_data->>'raw_vs',''),nullif(v_data->>'ks',''),nullif(v_data->>'ss',''),v_command_id,
          v_data->>'payer_reference',v_data->>'message',v_data->>'counter_account',v_data->>'sender_name',
          v_data->>'bank_code',v_data->>'bank_name',v_data->>'user_identification',v_data->>'transaction_type',
          v_data->>'performed_by',v_data->>'comment','banksync_api') RETURNING * INTO v_tx;
      INSERT INTO eshop.bank_transaction_identities(instance_id,provider,physical_account,identity_kind,identity_value,transaction_id)
        VALUES(p_instance_id,v_connection.provider,v_connection.physical_account,'movement',v_identity,v_tx.id);
      IF v_amount<0 THEN v_outcome:='stored_outgoing';
      ELSIF v_amount=0 THEN v_outcome:='stored_zero';
      ELSIF v_skip_matching THEN v_outcome:='unmatched';
      ELSE
        v_match:=public.payment_provider_call_internal('bank','observe_payment',jsonb_build_object('transactionId',v_tx.id));
        v_outcome:=v_match->>'verdict';
        IF v_outcome NOT IN ('paired','unmatched','ambiguous','ineligible','already_paired') OR v_outcome IS NULL THEN
          RAISE EXCEPTION 'BANK_SYNC_MATCHER_INVALID_RESULT';
        END IF;
        IF v_outcome='already_paired' THEN v_outcome:='already_ingested'; END IF;
      END IF;
    END IF;
    IF v_outcome<>'quarantined_conflict' THEN
      INSERT INTO eshop.bank_transaction_identities(instance_id,provider,physical_account,identity_kind,identity_value,transaction_id)
        VALUES(p_instance_id,v_connection.provider,v_connection.physical_account,'movement',v_identity,v_tx.id)
        ON CONFLICT (instance_id,provider,physical_account,identity_kind,identity_value) DO UPDATE
          SET transaction_id=eshop.bank_transaction_identities.transaction_id
          WHERE eshop.bank_transaction_identities.transaction_id=EXCLUDED.transaction_id;
      IF NOT FOUND THEN RAISE EXCEPTION 'BANK_SYNC_IDENTITY_CONFLICT'; END IF;
      INSERT INTO eshop.bank_transaction_identities(instance_id,provider,physical_account,identity_kind,identity_value,transaction_id)
        VALUES(p_instance_id,v_connection.provider,v_connection.physical_account,'remote_transaction',v_data->>'id',v_tx.id)
        ON CONFLICT (instance_id,provider,physical_account,identity_kind,identity_value) DO UPDATE
          SET transaction_id=eshop.bank_transaction_identities.transaction_id
          WHERE eshop.bank_transaction_identities.transaction_id=EXCLUDED.transaction_id;
      IF NOT FOUND THEN RAISE EXCEPTION 'BANK_SYNC_IDENTITY_CONFLICT'; END IF;
    END IF;
  END IF;
  IF v_tx.id IS NOT NULL AND v_tx.amount<0 AND NOT v_skip_matching AND v_outcome IN ('stored_outgoing','already_ingested') THEN
    v_refund:=public.payment_provider_call_internal('bank','observe_refund',jsonb_build_object('transactionId',v_tx.id));
  END IF;
  v_receipt:=jsonb_build_object('ok',true,'receipt_version',1,'delivery_id',v_delivery,'outcome',v_outcome,'refund',v_refund);
  UPDATE eshop.bank_sync_inbox SET outcome=v_outcome,receipt=v_receipt,committed_at=now(),
    diagnostics=jsonb_build_object('transaction_id',v_tx.id,
      'possible_duplicate_transaction_ids',coalesce(to_jsonb(v_possible_duplicate_ids),'[]'),
      'reason',CASE WHEN v_skip_matching THEN 'stored_unpaired_possible_duplicate' END)
    WHERE instance_id=p_instance_id AND consumer_app_id=p_consumer_app_id AND delivery_id=v_delivery;
  UPDATE eshop.bank_sync_connections SET receiver_commit_at=now(),
    last_error=CASE WHEN v_outcome LIKE 'quarantined_%' THEN v_outcome ELSE last_error END WHERE id=v_connection.id;
  RETURN v_receipt;
END;
$$;
REVOKE ALL ON FUNCTION public.ingest_bank_sync_transaction(text,text,text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ingest_bank_sync_transaction(text,text,text,jsonb) TO service_role;
