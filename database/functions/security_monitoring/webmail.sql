CREATE TABLE IF NOT EXISTS security_monitoring.webmail_download (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 export_id uuid NOT NULL REFERENCES mail.webmail_exports(id) ON DELETE CASCADE,
 organization bigint NOT NULL,
 actor uuid NOT NULL,
 issued_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 state text CHECK (state IN ('stream_complete','stream_error','stream_cancelled','object_missing')),
 bytes bigint CHECK (bytes BETWEEN 0 AND 2147483648)
);
CREATE INDEX IF NOT EXISTS security_monitoring_webmail_download_export
 ON security_monitoring.webmail_download(export_id);
ALTER TABLE security_monitoring.webmail_download OWNER TO postgres;
REVOKE ALL ON TABLE security_monitoring.webmail_download FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_webmail_lease_internal(
 p_export uuid,p_organization bigint,p_actor uuid
) RETURNS uuid LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE v_id uuid;
BEGIN
 IF NOT EXISTS(SELECT FROM security_monitoring.source_scope WHERE organization=p_organization AND exports) THEN
  RETURN NULL;
 END IF;
 INSERT INTO security_monitoring.webmail_download(export_id,organization,actor)
 VALUES(p_export,p_organization,p_actor) RETURNING id INTO v_id;
 RETURN v_id;
EXCEPTION WHEN OTHERS THEN
 RAISE LOG 'festapp_security_monitoring_loss scope=% kind=webmail_export reason=lease_observation',p_organization;
 RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_webmail_lease_internal(uuid,bigint,uuid)
 FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.security_monitoring_webmail_result_internal(
 p_download uuid,p_state text,p_bytes bigint
) RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE v_download security_monitoring.webmail_download;
BEGIN
 IF p_state IS NULL OR p_state NOT IN ('stream_complete','stream_error','stream_cancelled','object_missing')
   OR p_bytes IS NULL OR p_bytes NOT BETWEEN 0 AND 2147483648
   OR (p_state='object_missing' AND p_bytes<>0) THEN RETURN false; END IF;
 UPDATE security_monitoring.webmail_download SET state=p_state,bytes=p_bytes
 WHERE id=p_download AND state IS NULL
 RETURNING * INTO v_download;
 IF NOT FOUND THEN
  RETURN EXISTS(SELECT FROM security_monitoring.webmail_download
                WHERE id=p_download AND state=p_state AND bytes=p_bytes);
 END IF;
 PERFORM public.security_monitoring_enqueue_internal('webmail_export',v_download.organization,NULL,NULL,
  v_download.actor,NULL,v_download.id,jsonb_build_object('state',p_state,'bytes',p_bytes),false);
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.security_monitoring_webmail_result_internal(uuid,text,bigint)
 FROM PUBLIC, anon, authenticated, service_role;
