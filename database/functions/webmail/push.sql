CREATE TABLE mail.webmail_push_settings (
 organization bigint PRIMARY KEY REFERENCES mail.webmail_settings(organization) ON DELETE CASCADE,
 app_id uuid NOT NULL,
 api_key text NOT NULL CHECK (length(btrim(api_key)) > 0),
 reply_min_app_version text CHECK (reply_min_app_version ~ '^[0-9]+[.][0-9]+[.][0-9]+$'),
 reply_label text NOT NULL DEFAULT 'Reply' CHECK (length(btrim(reply_label)) BETWEEN 1 AND 32)
);
REVOKE ALL ON TABLE mail.webmail_push_settings FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_webmail_push_delivery_config(p_organization_id bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE result jsonb;
BEGIN
 PERFORM public.require_service_role();
 SELECT jsonb_build_object('app_id',s.app_id,'api_key',s.api_key,
  'reply_min_app_version',s.reply_min_app_version,'reply_label',s.reply_label)
 INTO result FROM mail.webmail_push_settings s WHERE s.organization=p_organization_id;
 RETURN result;
END;
$$;
REVOKE ALL ON FUNCTION public.get_webmail_push_delivery_config(bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_webmail_push_delivery_config(bigint) TO service_role;

-- Publish through the existing notification intent and OneSignal delivery adapter.
CREATE OR REPLACE FUNCTION public.webmail_enqueue_incoming_push_internal(p_box uuid,p_item uuid)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE org bigint; recipients uuid[]; recipient uuid; notification uuid; policy jsonb; details jsonb;
BEGIN
 SELECT b.organization INTO org FROM mail.webmail_boxes b
 JOIN mail.webmail_settings s ON s.organization=b.organization
 JOIN mail.webmail_push_settings p ON p.organization=b.organization
 JOIN mail.webmail_items i ON i.mailbox=b.id AND i.id=p_item
 WHERE b.id=p_box AND s.enabled AND (s.mobile_ios OR s.mobile_android)
 AND i.kind='received' AND i.deleted_at IS NULL AND i.folder NOT IN ('spam','trash');
 IF NOT FOUND THEN RETURN; END IF;
 SELECT array_agg(m.actor ORDER BY m.actor) INTO recipients FROM mail.webmail_members m
 WHERE m.mailbox=p_box AND m.notify AND public.can_read_webmail(m.mailbox,m.actor);
 IF recipients IS NULL THEN RETURN; END IF;
 policy:=public.abuse_effective_rules_v1('push.delivery',NULL,org);
 details:=jsonb_build_object('kind','webmail_incoming','mailbox',p_box,'message',p_item);
 -- Automated mail scopes are independent from human actors and numeric unit IDs.
 PERFORM public.abuse_charge_v1(policy,jsonb_build_object('actor','mail:'||org,'unit','mail:'||org,
  'organization',org,'global','all'),
  jsonb_build_object('push.delivery.age.seconds',0,'push.payload.bytes',octet_length(details::text)+256,
   'push.delivery.targets',cardinality(recipients),'push.targets.unit.day',cardinality(recipients),
   'push.targets.organization.day',cardinality(recipients),'push.targets.global.day',cardinality(recipients)));
 FOREACH recipient IN ARRAY recipients LOOP
  INSERT INTO public.log_notifications(occasion,organization,user_id,"to",heading,content,data,abuse_admitted_at)
  VALUES(NULL,org,recipient,to_jsonb(recipient),'Pošta','Přišla vám nová zpráva.',details,statement_timestamp())
  RETURNING id INTO notification;
  PERFORM public.dispatch_log_notification_v1(notification);
 END LOOP;
EXCEPTION WHEN SQLSTATE 'PT429' THEN
 RETURN;
END $$;
REVOKE ALL ON FUNCTION public.webmail_enqueue_incoming_push_internal(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.admit_webmail_push_internal(p_notification public.log_notifications)
RETURNS jsonb LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE n public.log_notifications:=p_notification; delivery record;
 mailbox_id uuid:=(n.data->>'mailbox')::uuid; message_id uuid:=(n.data->>'message')::uuid;
BEGIN
 IF n.abuse_admitted_at IS NULL OR n."to" IS DISTINCT FROM to_jsonb(n.user_id)
  OR n.created_at>statement_timestamp() OR n.created_at<statement_timestamp()-interval '1 hour' THEN
  RETURN '{"allowed":false,"discarded":true}'::jsonb;
 END IF;
 SELECT s.mobile_ios,s.mobile_android,m.extended_preview,
  public.can_send_webmail(b.id,n.user_id,NULL) AS can_reply,
  left(coalesce(nullif(btrim(i.from_name),''),i.content->>'from'),320) AS notification_sender,
  left(i.content->>'subject',240) AS notification_subject,
  left(i.content->>'text',4096) AS notification_text,
  CASE WHEN coalesce(i.content->>'text','') !~ '[^[:space:]]'
    THEN left(i.content->>'html',16000) END AS notification_html
 INTO delivery FROM mail.webmail_settings s
 JOIN mail.webmail_boxes b ON b.organization=s.organization AND b.id=mailbox_id
 JOIN mail.webmail_members m ON m.mailbox=b.id AND m.actor=n.user_id AND m.notify
 JOIN mail.webmail_items i ON i.mailbox=b.id AND i.id=message_id
 LEFT JOIN mail.webmail_flags f ON f.mailbox=i.mailbox AND f.item=i.id AND f.actor=n.user_id
 WHERE s.organization=n.organization AND s.enabled AND (s.mobile_ios OR s.mobile_android)
 AND i.kind='received' AND i.deleted_at IS NULL AND i.folder NOT IN ('spam','trash')
 AND NOT coalesce(f.read_by_actor,(i.content->>'initialRead')::boolean,false)
 AND public.can_read_webmail(b.id,n.user_id);
 IF NOT FOUND THEN RETURN '{"allowed":false,"discarded":true}'::jsonb; END IF;
 IF NOT public.abuse_charge_v1(public.abuse_effective_rules_v1('push.dispatch',NULL,n.organization),
  jsonb_build_object('unit','mail:'||n.organization,'global','all'),'{}',true) THEN
  RETURN '{"allowed":false}'::jsonb;
 END IF;
 RETURN to_jsonb(n)||jsonb_build_object(
  'allowed',true,'mobile_ios',delivery.mobile_ios,'mobile_android',delivery.mobile_android,
  'extended_preview',delivery.extended_preview,'can_reply',delivery.can_reply,
  'notification_sender',delivery.notification_sender,
  'notification_subject',delivery.notification_subject,'notification_text',delivery.notification_text,
  'notification_html',delivery.notification_html);
END $$;
REVOKE ALL ON FUNCTION public.admit_webmail_push_internal(public.log_notifications) FROM PUBLIC,anon,authenticated,service_role;
