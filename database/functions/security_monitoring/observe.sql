-- The inputs are persisted membership rows under the writer's existing locks.
-- Never persist the input object. Only explicit privilege flags cross this boundary.
CREATE OR REPLACE FUNCTION public.security_monitoring_roles_internal(p_membership jsonb)
RETURNS text[] LANGUAGE sql IMMUTABLE SET search_path = public, extensions AS $$
 SELECT ARRAY(
  SELECT key FROM unnest(ARRAY['is_manager','is_editor','is_editor_view','is_editor_order',
   'is_editor_order_view','is_receptionist','is_approver']) key
  WHERE p_membership->key='true'::jsonb
  UNION ALL SELECT 'cleaning_access'
  WHERE p_membership->'is_cleaning_crew'='true'::jsonb
    AND p_membership->'is_cleaning_blocked' IS DISTINCT FROM 'true'::jsonb
  ORDER BY 1
 );
$$;
REVOKE ALL ON FUNCTION public.security_monitoring_roles_internal(jsonb) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_membership_internal(
 p_unit bigint, p_occasion bigint, p_subject uuid, p_before jsonb, p_after jsonb,
 p_path text, p_correlation uuid DEFAULT NULL
) RETURNS void LANGUAGE plpgsql SET search_path = public, extensions AS $$
DECLARE
 v_before text[] := public.security_monitoring_roles_internal(p_before);
 v_after text[] := public.security_monitoring_roles_internal(p_after);
 v_org bigint;
BEGIN
 IF v_before=v_after THEN RETURN; END IF;
 IF p_occasion IS NULL THEN
  SELECT organization INTO STRICT v_org FROM public.units WHERE id=p_unit;
 ELSE
  SELECT organization,unit INTO STRICT v_org,p_unit FROM public.occasions WHERE id=p_occasion;
 END IF;
 PERFORM public.security_monitoring_enqueue_internal('permission_changed',v_org,p_unit,p_occasion,
  auth.uid(),p_subject,p_correlation,
  jsonb_build_object('before',v_before,'after',v_after,'path',p_path),
  NOT (v_before @> v_after));
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_membership_internal(bigint,bigint,uuid,jsonb,jsonb,text,uuid)
 FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_export_internal(
 p_occasion bigint, p_dataset text, p_rows integer
) RETURNS void LANGUAGE plpgsql SET search_path = public, extensions AS $$
DECLARE v_org bigint; v_unit bigint;
BEGIN
 IF p_dataset NOT IN ('people','orders','report','feedback') THEN RETURN; END IF;
 SELECT organization,unit INTO v_org,v_unit FROM public.occasions WHERE id=p_occasion;
 IF v_org IS NULL OR v_unit IS NULL THEN RETURN; END IF;
 PERFORM public.security_monitoring_enqueue_internal(
  CASE WHEN p_rows IS NULL THEN 'export_authorized' ELSE 'export_page' END,
  v_org,v_unit,p_occasion,auth.uid(),NULL,NULL,
  CASE WHEN p_rows IS NULL THEN jsonb_build_object('dataset',p_dataset)
       ELSE jsonb_build_object('dataset',p_dataset,'rows',p_rows) END,false);
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_export_internal(bigint,text,integer)
 FROM PUBLIC, anon, authenticated, service_role;
