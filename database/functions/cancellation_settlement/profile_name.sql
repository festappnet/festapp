CREATE TABLE eshop.cancellation_policy_names (
 unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
 profile_id uuid NOT NULL,
 name text NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 120),
 PRIMARY KEY (unit_id,profile_id)
);

ALTER TABLE eshop.cancellation_policy_names ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_policy_names FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.cancellation_policy_display_name_internal(p_unit bigint,p_profile uuid,p_fallback text)
RETURNS text LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT coalesce((SELECT name FROM eshop.cancellation_policy_names WHERE unit_id=p_unit AND profile_id=p_profile),p_fallback)
$$;

CREATE OR REPLACE FUNCTION public.rename_cancellation_policy(p_unit bigint,p_profile uuid,p_name text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 IF auth.uid() IS NULL OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
  RAISE insufficient_privilege;
 END IF;
 PERFORM 1 FROM public.units WHERE id=p_unit FOR UPDATE;
 IF NOT FOUND OR public.can_manage_unit_configuration(p_unit) IS NOT TRUE THEN
  RAISE insufficient_privilege;
 END IF;
 IF length(btrim(coalesce(p_name,''))) NOT BETWEEN 1 AND 120 THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_POLICY_NAME_INVALID';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM eshop.cancellation_policies WHERE unit_id=p_unit AND profile_id=p_profile)
  AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_policy_drafts WHERE unit_id=p_unit AND profile_id=p_profile) THEN
  RAISE invalid_parameter_value USING MESSAGE='CANCELLATION_POLICY_PROFILE_UNKNOWN';
 END IF;
 INSERT INTO eshop.cancellation_policy_names(unit_id,profile_id,name)
 VALUES(p_unit,p_profile,btrim(p_name))
 ON CONFLICT(unit_id,profile_id) DO UPDATE SET name=excluded.name;
END $$;

REVOKE ALL ON FUNCTION public.cancellation_policy_display_name_internal(bigint,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.rename_cancellation_policy(bigint,uuid,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.rename_cancellation_policy(bigint,uuid,text) TO authenticated;
