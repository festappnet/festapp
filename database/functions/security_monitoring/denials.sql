CREATE TABLE IF NOT EXISTS security_monitoring.log_signing_key (
 singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
 signing_key bytea NOT NULL CHECK (octet_length(signing_key)=32)
);
ALTER TABLE security_monitoring.log_signing_key OWNER TO postgres;
REVOKE ALL ON TABLE security_monitoring.log_signing_key FROM PUBLIC, anon, authenticated, service_role;

-- The caller preserves the original insufficient_privilege error. A LOG
-- survives the transaction abort. Authenticate the envelope because stderr
-- can also contain user-influenced diagnostic text.
CREATE OR REPLACE FUNCTION public.security_monitoring_export_denied_internal(p_occasion bigint,p_dataset text)
RETURNS void LANGUAGE plpgsql SET search_path = public, extensions AS $$
DECLARE v_org bigint; v_unit bigint; v_body text; v_key bytea; v_actor uuid;
BEGIN
 IF p_dataset NOT IN ('people','orders','report','feedback') THEN RETURN; END IF;
 SELECT o.organization,o.unit INTO v_org,v_unit FROM public.occasions o
 JOIN security_monitoring.source_scope scope ON scope.organization=o.organization AND scope.exports
 WHERE o.id=p_occasion;
 IF v_org IS NULL OR v_unit IS NULL THEN RETURN; END IF;
 SELECT id INTO v_actor FROM public.user_info WHERE id=auth.uid() AND organization=v_org;
 SELECT signing_key INTO v_key FROM security_monitoring.log_signing_key;
 IF NOT FOUND THEN
  RAISE LOG 'festapp_security_monitoring_loss scope=% kind=export_denied reason=no_log_key',v_org;
  RETURN;
 END IF;
 v_body:=jsonb_build_object('organization',v_org::text,'event',jsonb_build_object(
   'id',gen_random_uuid(),'version',1,
   'occurredAt',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
   'kind','export_denied','outcome','denied','unit',v_unit::text,'occasion',p_occasion::text,
   'actor',CASE WHEN auth.role()='service_role' THEN NULL ELSE v_actor END,
   'service',CASE WHEN auth.role()='service_role' THEN 'service_role' END,
   'delegatedActor',CASE WHEN auth.role()='service_role' THEN v_actor END,
   'subject',NULL,'correlation',NULL,'context',jsonb_build_object('dataset',p_dataset)))::text;
 RAISE LOG 'festapp_security_export_denied_v1 % %',
   encode(extensions.hmac(convert_to(v_body,'UTF8'),v_key,'sha256'),'hex'),v_body;
EXCEPTION WHEN OTHERS THEN
 RAISE LOG 'festapp_security_monitoring_loss scope=% kind=export_denied reason=log_observation',v_org;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_export_denied_internal(bigint,text) FROM PUBLIC, anon, authenticated, service_role;
