-- SOURCE: eshop_bank_sync/bank_sync_email_confirmation.sql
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
   -- Separate authenticated notices from email-only parsers without movement
   -- IDs are independent. Delivery and remote transaction IDs handle retries.
   AND NOT (t.ingest_source='banksync_email_confirmed' AND NOT p_confirmed_only
    AND EXISTS (
     SELECT FROM eshop.bank_sync_connections c WHERE c.id=p_connection AND c.mode='email'
      AND c.provider IN ('CSOB','MONETA','CREDITAS','RAIFFEISENBANK','UNICREDIT','CSAS')
      AND p_data->>'source'='email'
      AND p_data->>'identity_kind'='observation'
      AND p_data->>'identity_provenance'='authenticated_email_unverified_movement'
      AND nullif(btrim(p_data->>'transaction_id'),'') IS NULL
    ))
 )
 SELECT coalesce(array_agg((fact).id::bigint ORDER BY (fact).id),'{}'::bigint[]) FROM prefiltered
 WHERE public.bank_sync_email_possible_duplicate_internal(fact,p_data);
$$;
REVOKE ALL ON FUNCTION public.bank_sync_email_duplicate_candidates_internal(bigint,jsonb,boolean) FROM PUBLIC,anon,authenticated,service_role;
