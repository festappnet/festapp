CREATE OR REPLACE FUNCTION public.cancellation_contract_documents_internal(p_order bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT coalesce(jsonb_agg(jsonb_build_object('source',d.source,'reference',d.reference,
   'policy',p.id,'version',p.version,'name',p.rules->>'name','effectiveAt',p.effective_at) ORDER BY d.priority),'[]'::jsonb)
 FROM eshop.cancellation_contracts c
 JOIN eshop.cancellation_policies p ON p.id=c.policy_id
 CROSS JOIN LATERAL (SELECT CASE WHEN left(c.evidence,1)='{' THEN c.evidence::jsonb END AS backfill) e
 CROSS JOIN LATERAL (VALUES
   ('terms',nullif(btrim(p.rules->>'terms'),''),1),
   ('backfill',CASE WHEN e.backfill->>'source'='existing_agreed_terms'
     AND nullif(btrim(e.backfill->>'evidence'),'') IS DISTINCT FROM nullif(btrim(p.rules->>'terms'),'')
     THEN nullif(btrim(e.backfill->>'evidence'),'') END,2)
 ) d(source,reference,priority)
 WHERE c.order_id=p_order AND d.reference IS NOT NULL;
$$;

CREATE OR REPLACE FUNCTION public.record_cancellation_contract_document(
 p_order bigint,p_expected_version int,p_starts_at timestamptz,p_lines jsonb,p_document text
) RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE document jsonb;
BEGIN
 IF auth.uid() IS NULL OR public.can_adjust_cancellation_settlement(p_order) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 PERFORM public.lock_customer_order_change_internal(p_order);
 SELECT d INTO document FROM jsonb_array_elements(public.cancellation_contract_documents_internal(p_order)) d
 WHERE d->>'source'=p_document;
 IF document IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_CONTRACT_DOCUMENT_UNAVAILABLE'; END IF;
 RETURN public.record_cancellation_contract_addendum(p_order,p_expected_version,p_starts_at,p_lines,
  jsonb_build_object('kind','contract_document','source',document->'source',
    'policy',document->'policy','version',document->'version')::text);
END $$;
REVOKE ALL ON FUNCTION public.cancellation_contract_documents_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.record_cancellation_contract_document(bigint,int,timestamptz,jsonb,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.record_cancellation_contract_document(bigint,int,timestamptz,jsonb,text) TO authenticated;
