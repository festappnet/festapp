-- Keep receipt data aligned with _shared/abuseLimit.ts for raw PostgREST errors.
CREATE OR REPLACE FUNCTION public.checkout_limit_internal(p_detail text)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path=public,extensions AS $$
DECLARE detail jsonb; rule text; retry numeric;
BEGIN
 BEGIN
  detail:=p_detail::jsonb;
 EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
  detail:=NULL;
 END;
 rule:=detail->>'ruleKey';
 IF jsonb_typeof(detail->'retryAfterSeconds')='number' THEN
  retry:=(detail->>'retryAfterSeconds')::numeric;
 END IF;
 RETURN jsonb_strip_nulls(jsonb_build_object(
  'code',429,'errorCode','ABUSE_LIMIT_EXCEEDED',
  'message','Capacity is temporarily limited. Try again later.',
  'limitReason',CASE WHEN rule LIKE 'email.%' AND strpos(rule,'.recipient.')>0 THEN 'email_recipient'
                     WHEN rule LIKE 'email.%' THEN 'email_service' ELSE 'service' END,
  'retryAfterSeconds',CASE WHEN retry BETWEEN 1 AND 604800 AND retry=trunc(retry) THEN retry::integer END,
  'needsPolicyChange',CASE WHEN jsonb_typeof(detail->'needsPolicyChange')='boolean' THEN detail->'needsPolicyChange' END));
END $$;
REVOKE ALL ON FUNCTION public.checkout_limit_internal(text) FROM PUBLIC,anon,authenticated;
