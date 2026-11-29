-- Share pending email bank observations between account pagination and Unit payment summaries.

-- SOURCE: eshop_bank_sync/bank_sync_email_confirmation.sql
CREATE OR REPLACE FUNCTION public.bank_sync_email_pending_rows_internal(p_connection bigint)
RETURNS SETOF eshop.bank_sync_inbox LANGUAGE sql STABLE AS $$
 SELECT i.* FROM eshop.bank_sync_inbox i
 WHERE i.connection_id=p_connection
   AND i.payload->'data'->>'source' ~ '(^|_)email$'
   AND i.outcome IN ('quarantined_identity','quarantined_conflict') AND i.resolution IS NULL
   AND (i.payload->'data'->>'amount_cents')::numeric>0
   AND i.delivery_id=(public.bank_sync_email_source_row_internal(i.connection_id,i.remote_transaction_id)).delivery_id;
$$;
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
