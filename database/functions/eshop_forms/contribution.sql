-- A contribution belongs to the whole checkout. Product selection, inventory,
-- discounts and product deposits never include it.
CREATE OR REPLACE FUNCTION public.form_contribution_internal(p_form bigint,p_fields jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE field public.form_fields; answers jsonb; amount numeric;
BEGIN
 SELECT * INTO field FROM public.form_fields
 WHERE form=p_form AND type='contribution' AND NOT is_hidden;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT jsonb_agg(a->(field.id::text)) INTO answers
 FROM jsonb_array_elements(p_fields) a WHERE a ? field.id::text;
 IF answers IS NOT NULL THEN
  IF jsonb_array_length(answers)=1 AND jsonb_typeof(answers->0)='number' THEN
   amount:=(answers->>0)::numeric;
  END IF;
  IF amount IS NULL OR amount<0 OR amount>1000000 OR amount<>round(amount,2) THEN
   RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','INVALID_CONTRIBUTION',
    'fieldId',field.id,'message','Invalid contribution amount')::text;
  END IF;
 END IF;
 IF coalesce(amount,0)=0 THEN
  IF field.is_required THEN
   RAISE EXCEPTION '%',jsonb_build_object('code',400,'errorCode','CONTRIBUTION_REQUIRED',
    'fieldId',field.id,'message','A positive contribution is required')::text;
  END IF;
  RETURN NULL;
 END IF;
 RETURN jsonb_build_object('fieldId',field.id,'title',field.title,'amount',amount);
END $$;
REVOKE ALL ON FUNCTION public.form_contribution_internal(bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;

-- Old clients may skip an optional contribution. Required payment inputs
-- must be visible before a buyer starts an order or accepts an offer.
CREATE OR REPLACE FUNCTION public.form_requires_contribution_client_internal(p_form bigint,p_capabilities jsonb)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS (
  SELECT 1 FROM public.form_fields WHERE form=p_form AND type='contribution' AND NOT is_hidden
   AND (is_required AND NOT coalesce(p_capabilities ? 'contribution_v1',false)
        OR data ? 'contribution' AND NOT coalesce(p_capabilities ? 'contribution_settings_v1',false)
        OR (data->'contribution') ? 'currencyProfiles'
           AND NOT coalesce(p_capabilities ? 'contribution_currency_settings_v1',false))
 );
$$;
REVOKE ALL ON FUNCTION public.form_requires_contribution_client_internal(bigint,jsonb) FROM PUBLIC,anon,authenticated,service_role;
