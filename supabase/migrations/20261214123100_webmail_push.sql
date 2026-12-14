-- Deliver new mail through the existing notification outbox.

ALTER TABLE public.log_notifications ALTER COLUMN occasion DROP NOT NULL;
ALTER TABLE public.log_notifications ADD CONSTRAINT log_notifications_webmail_scope
 CHECK (occasion IS NOT NULL OR coalesce(data->>'kind', '') = 'webmail_incoming');

-- SOURCE: webmail/push.sql
CREATE TABLE mail.webmail_push_settings (
 organization bigint PRIMARY KEY REFERENCES mail.webmail_settings(organization) ON DELETE CASCADE,
 app_id uuid NOT NULL,
 api_key text NOT NULL CHECK (length(btrim(api_key)) > 0)
);
REVOKE ALL ON TABLE mail.webmail_push_settings FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_webmail_push_delivery_config(p_organization_id bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE result jsonb;
BEGIN
 PERFORM public.require_service_role();
 SELECT jsonb_build_object('app_id',s.app_id,'api_key',s.api_key)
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
 SELECT s.mobile_ios,s.mobile_android,
  left(i.content->>'subject',240) AS notification_subject,
  left(i.content->>'text',480) AS notification_text,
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
  'notification_subject',delivery.notification_subject,'notification_text',delivery.notification_text,
  'notification_html',delivery.notification_html);
END $$;
REVOKE ALL ON FUNCTION public.admit_webmail_push_internal(public.log_notifications) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: notifications/dispatch_log_notification.sql
CREATE OR REPLACE FUNCTION public.dispatch_log_notification_v1(p_notification uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE endpoint text; webhook_token text; message jsonb;
BEGIN
 SELECT r.endpoint INTO endpoint FROM public.notification_runtime r WHERE singleton;
 IF endpoint IS NULL THEN RETURN; END IF; -- Unconfigured local/rehearsal runtime.
 SELECT decrypted_secret INTO webhook_token FROM vault.decrypted_secrets WHERE name='festapp_notify_webhook_token_v1';
 IF webhook_token IS NULL OR length(webhook_token)<32 THEN RAISE configuration_limit_exceeded USING MESSAGE='notification webhook token missing'; END IF;
 SELECT to_jsonb(n) INTO message FROM public.log_notifications n WHERE id=p_notification;
 IF message IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='notification intent missing'; END IF;
 PERFORM net.http_post(url:=endpoint,headers:=jsonb_build_object('Authorization','Bearer '||webhook_token,'Content-Type','application/json'),
  body:=jsonb_build_object('record',message),
  timeout_milliseconds:=CASE WHEN message#>>'{data,kind}'='webmail_incoming' THEN 18000 ELSE 4000 END);
END $$;

-- SOURCE: abuse/push.sql
CREATE OR REPLACE FUNCTION public.admit_notification_delivery_v1(p_notification uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE n public.log_notifications; o public.occasions; policy jsonb; max_age bigint;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO n FROM public.log_notifications WHERE id=p_notification FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege USING MESSAGE='notification unavailable'; END IF;
 IF n.occasion IS NULL AND n.data->>'kind'='webmail_incoming' THEN
  RETURN public.admit_webmail_push_internal(n);
 END IF;
 SELECT * INTO STRICT o FROM public.occasions WHERE id=n.occasion;
 IF n.organization IS DISTINCT FROM o.organization THEN RAISE insufficient_privilege USING MESSAGE='notification scope mismatch'; END IF;
 policy:=public.abuse_effective_rules_v1('push.delivery',o.unit,o.organization);
 SELECT (r->>'base_limit')::bigint INTO max_age FROM jsonb_array_elements(policy->'rules') r WHERE r->>'rule_key'='push.delivery.age.seconds';
 IF max_age IS NULL THEN RAISE configuration_limit_exceeded USING MESSAGE='abuse_policy_missing'; END IF;
 IF n.created_at>statement_timestamp() OR n.created_at<statement_timestamp()-make_interval(secs=>max_age::integer) THEN
  RAISE invalid_parameter_value USING MESSAGE='notification expired'; END IF;
 IF n.abuse_admitted_at IS NULL THEN
  PERFORM public.charge_notification_intent_v1(n.occasion,n.user_id,n."to",n.heading,n.content);
  UPDATE public.log_notifications SET abuse_admitted_at=statement_timestamp() WHERE id=n.id;
 END IF;
 IF NOT public.abuse_charge_v1(public.abuse_effective_rules_v1('push.dispatch',o.unit,o.organization),jsonb_build_object('unit',o.unit,'global','all'),'{}',true) THEN RETURN jsonb_build_object('allowed',false); END IF;
 RETURN to_jsonb(n)||jsonb_build_object('occasion_link',o.link,'allowed',true);
END $$;

-- SOURCE: webmail/transport.sql
CREATE OR REPLACE FUNCTION public.webmail_receive(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE box uuid; b mail.webmail_boxes; new_id uuid:=gen_random_uuid(); parent uuid; original uuid; original_key text; stored_size bigint;
 fingerprint text:=p_data->>'digest'; header_ids text[]; rule jsonb; destination text:='inbox';
 tags text[]:='{}'; content_data jsonb; reply mail.webmail_items; sender text; incoming_from text:=lower(p_data->>'from');
BEGIN
 PERFORM public.require_service_role();
 box:=(public.webmail_resolve_recipient(p_data->>'recipient')->>'mailboxId')::uuid;
 IF box IS NULL OR (p_data ? 'mailboxId' AND (p_data->>'mailboxId')::uuid IS DISTINCT FROM box)
  OR coalesce(fingerprint,'') !~ '^[0-9a-f]{64}$' OR p_data->>'rawKey' IS NULL
  OR p_data->>'rawKey' !~ ('^mail/'||box||'/incoming/'||fingerprint||'/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/original[.]eml$')
  OR coalesce((p_data->>'rawSize')::bigint,-1) NOT BETWEEN 0 AND 26214400
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_data->'attachments') f WHERE (f->>'id')::uuid IS NULL
    OR coalesce((f->>'size')::bigint,-1) NOT BETWEEN 0 AND 26214400)
 THEN RAISE EXCEPTION 'webmail_invalid_route'; END IF;
 PERFORM 1 FROM mail.webmail_settings s JOIN mail.webmail_boxes x ON x.organization=s.organization WHERE x.id=box FOR SHARE OF s;
 SELECT * INTO STRICT b FROM mail.webmail_boxes WHERE id=box FOR UPDATE;
 IF (public.webmail_resolve_recipient(p_data->>'recipient')->>'mailboxId')::uuid IS DISTINCT FROM box
 THEN RAISE EXCEPTION 'webmail_invalid_route'; END IF;
 SELECT id,raw_key INTO original,original_key FROM mail.webmail_items WHERE mailbox=box AND digest=fingerprint;
 IF FOUND THEN
  IF original_key IS DISTINCT FROM p_data->>'rawKey' THEN
   PERFORM public.webmail_detach_incoming_internal(p_data->>'rawKey',p_data->'attachments');
  END IF;
  RETURN jsonb_build_object('mailboxId',box,'id',original,'duplicate',true);
 END IF;
 header_ids:=ARRAY[trim(both '<>' FROM p_data->>'inReplyTo')]||
  ARRAY(SELECT trim(both '<>' FROM value) FROM jsonb_array_elements_text(p_data->'references'));
 SELECT i.thread_id INTO parent FROM mail.webmail_items i WHERE i.mailbox=box AND i.internet_id=ANY(header_ids)
 ORDER BY array_position(header_ids,i.internet_id),changed_at DESC LIMIT 1;
 IF parent IS NULL THEN
  SELECT i.thread_id INTO parent FROM mail.webmail_items i JOIN mail.webmail_deliveries d
   ON (d.mailbox,d.item,d.revision)=(i.mailbox,i.id,i.revision)
   JOIN public.email_messages q ON q.message_id=d.queue_id
   WHERE i.mailbox=box AND q.provider_message_id IN
    (SELECT split_part(h,'@',1) FROM unnest(header_ids) h WHERE h LIKE '%amazonses.com')
   ORDER BY i.changed_at DESC LIMIT 1;
 END IF;
 FOR rule IN SELECT value FROM jsonb_array_elements(b.rules) LOOP
  IF rule->>'field' IN ('from','subject') AND length(rule->>'contains')>0 AND
   strpos(lower(p_data->>(rule->>'field')),lower(rule->>'contains'))>0 THEN
   IF rule->>'folder'=ANY(b.folders||ARRAY['inbox','archive','trash','spam']) THEN destination:=rule->>'folder'; END IF;
   IF rule->>'label'=ANY(b.labels) THEN tags:=array_append(tags,rule->>'label'); END IF;
  END IF;
 END LOOP;
 content_data:=jsonb_build_object('from',coalesce(p_data->>'from',''),'to',coalesce(p_data->'to','[]'),
  'replyTo',coalesce(p_data->'replyTo','[]'),'cc',coalesce(p_data->'cc','[]'),'bcc','[]'::jsonb,'subject',coalesce(p_data->>'subject',''),
  'html',coalesce(p_data->>'html',''),'text',coalesce(p_data->>'text',''),'attachments',coalesce((SELECT jsonb_agg(value-'key') FROM jsonb_array_elements(p_data->'attachments')),'[]'));
 stored_size:=(p_data->>'rawSize')::bigint+coalesce((SELECT sum((value->>'size')::bigint) FROM jsonb_array_elements(p_data->'attachments')),0);
 IF NOT public.webmail_space_internal(box,stored_size+octet_length(content_data::text))
  OR EXISTS(SELECT 1 FROM mail.webmail_purge_jobs j WHERE j.object_key=p_data->>'rawKey') THEN
  PERFORM public.webmail_detach_incoming_internal(p_data->>'rawKey',p_data->'attachments');
  RETURN jsonb_build_object('mailboxId',box,'id',NULL,'quotaExceeded',true);
 END IF;
 UPDATE mail.webmail_boxes SET used_bytes=used_bytes+stored_size+octet_length(content_data::text) WHERE id=box;
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,labels,digest,raw_key,internet_id,content,incoming_bytes,trashed_at)
 VALUES(box,new_id,coalesce(parent,new_id),'received',destination,tags,fingerprint,p_data->>'rawKey',
  nullif(trim(both '<>' FROM p_data->>'messageId'),''),content_data,stored_size,CASE WHEN destination='trash' THEN now() END);
 -- Do not let a bad or rate-limited automatic response roll back inbound mail.
 IF p_data->'autoReplyAllowed'='true' AND destination NOT IN ('trash','spam') AND b.vacation<>''
  AND incoming_from ~ '^[a-z0-9._%+-]+@[a-z0-9.-]+$'
  AND NOT EXISTS(SELECT 1 FROM mail.webmail_addresses WHERE address=incoming_from)
  AND NOT EXISTS(SELECT 1 FROM mail.webmail_items i WHERE i.mailbox=box AND i.changed_at>now()-interval '7 days'
   AND i.content->'automatic'='true' AND i.content->'to' ? incoming_from) THEN
  BEGIN
   SELECT address INTO sender FROM mail.webmail_addresses WHERE mailbox=box AND is_primary;
   IF public.can_send_webmail(box,b.vacation_actor,sender) THEN
    INSERT INTO mail.webmail_items(mailbox,id,thread_id,author,kind,folder,reply_to_id,content)
    VALUES(box,gen_random_uuid(),coalesce(parent,new_id),b.vacation_actor,'draft','drafts',new_id,
     jsonb_build_object('from',sender,'to',jsonb_build_array(incoming_from),'cc','[]'::jsonb,'bcc','[]'::jsonb,
      'subject','Automatická odpověď','text',b.vacation,'html','','automatic',true,'attachments','[]'::jsonb))
    RETURNING * INTO reply;
    IF NOT public.webmail_space_internal(box,reply.body_bytes) THEN RAISE EXCEPTION 'webmail_quota_exceeded'; END IF;
    UPDATE mail.webmail_boxes SET used_bytes=used_bytes+reply.body_bytes WHERE id=box;
    PERFORM public.webmail_submit_internal(reply,now());
   END IF;
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target) VALUES(b.organization,'vacation_failed',box,new_id::text);
  END;
 END IF;
 IF destination NOT IN ('trash','spam') THEN
  BEGIN
   PERFORM public.webmail_enqueue_incoming_push_internal(box,new_id);
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO mail.webmail_audit(organization,action,mailbox,target)
    VALUES(b.organization,'incoming_push_failed',box,new_id::text);
  END;
 END IF;
 RETURN jsonb_build_object('mailboxId',box,'id',new_id,'duplicate',false);
END $$;
