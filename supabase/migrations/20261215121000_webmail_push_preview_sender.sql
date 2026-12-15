-- Project bounded sender and message text for authorized mail push previews.

-- SOURCE: webmail/push.sql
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
 WHERE s.organization=n.organization AND s.enabled AND (s.mobile_ios OR s.mobile_android)
 AND i.kind='received' AND i.deleted_at IS NULL AND i.folder NOT IN ('spam','trash')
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
