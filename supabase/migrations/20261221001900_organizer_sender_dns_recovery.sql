-- Verify pending sender domains and notify the verified organizer through the email queue.

ALTER TABLE public.organizer_email_senders ADD COLUMN next_dns_check_at timestamptz NOT NULL DEFAULT now();
CREATE INDEX organizer_email_senders_due_dns_idx ON public.organizer_email_senders(next_dns_check_at,id)
  WHERE verified_at IS NULL AND disabled_at IS NULL AND dkim_records <> '[]'::jsonb;

-- SOURCE: organizer_email/settings.sql
CREATE OR REPLACE FUNCTION public.manage_organizer_email_senders(p_unit bigint,p_action text,p_input jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_verified boolean; v_address text; v_sender public.organizer_email_senders;
BEGIN
 IF auth.uid() IS NULL OR NOT coalesce(public.get_is_manager_on_unit(p_unit),false)
   OR public.is_demo_unit(p_unit) THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_forbidden';
 END IF;
 IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' OR octet_length(p_input::text)>4096 THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_input';
 END IF;
 IF p_action<>'list' THEN
  -- Serialize address changes and defaults for this organizer.
  PERFORM 1 FROM public.units WHERE id=p_unit FOR UPDATE;
  PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=p_unit FOR SHARE;
  IF NOT coalesce(public.get_is_manager_on_unit(p_unit),false) THEN
   RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_forbidden';
  END IF;
 END IF;
 v_verified:=public.get_verified_unit_identity_internal(p_unit) IS NOT NULL;
 IF p_action='request' THEN
  IF NOT v_verified THEN RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_verification_required'; END IF;
  v_address:=lower(btrim(p_input->>'address'));
  IF public.email_address_is_valid(v_address) IS NOT TRUE OR length(v_address)>254
   OR split_part(v_address,'@',2) !~ '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.])+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
   OR split_part(v_address,'@',2) ~ '(^|[.])(festapp[.]net|vstupenky[.]online)$' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_sender';
  END IF;
  SELECT * INTO v_sender FROM public.organizer_email_senders WHERE unit_id=p_unit AND address=v_address;
  IF NOT FOUND OR v_sender.disabled_at IS NOT NULL THEN
   IF (SELECT count(*) FROM public.organizer_email_senders WHERE unit_id=p_unit AND disabled_at IS NULL)>=10 THEN
    RAISE SQLSTATE 'PT429' USING MESSAGE='organizer_email_sender_limit';
   END IF;
   INSERT INTO public.organizer_email_senders(unit_id,address,challenge)
   VALUES(p_unit,v_address,coalesce((SELECT challenge FROM public.organizer_email_senders
     WHERE unit_id=p_unit AND domain=split_part(v_address,'@',2) AND disabled_at IS NULL
     ORDER BY created_at LIMIT 1),encode(extensions.gen_random_bytes(24),'hex')))
   ON CONFLICT(unit_id,address) DO UPDATE SET challenge=excluded.challenge,verified_at=NULL,disabled_at=NULL,dkim_records='[]',next_dns_check_at=now();
  END IF;
 ELSIF p_action IN ('disable','newsletter','order_default') THEN
  IF p_input->>'senderId' IS NOT NULL THEN
   SELECT * INTO v_sender FROM public.organizer_email_senders
   WHERE id=(p_input->>'senderId')::uuid AND unit_id=p_unit AND disabled_at IS NULL FOR UPDATE;
   IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='organizer_email_sender_missing'; END IF;
  END IF;
  IF p_action='disable' AND v_sender.id IS NOT NULL THEN
   UPDATE public.organizer_email_senders SET disabled_at=clock_timestamp() WHERE id=v_sender.id;
   UPDATE public.organizer_email_sender_defaults SET order_sender_id=NULL WHERE unit_id=p_unit AND order_sender_id=v_sender.id;
  ELSIF p_action='newsletter' AND v_sender.id IS NOT NULL AND jsonb_typeof(p_input->'enabled')='boolean' THEN
   IF p_input->'enabled'='true'::jsonb AND (NOT v_verified OR v_sender.verified_at IS NULL) THEN
    RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_verification_required';
   END IF;
   UPDATE public.organizer_email_senders SET allow_newsletter=(p_input->>'enabled')::boolean WHERE id=v_sender.id;
  ELSIF p_action='order_default' THEN
   IF v_sender.id IS NOT NULL AND (NOT v_verified OR v_sender.verified_at IS NULL) THEN
    RAISE SQLSTATE 'PT403' USING MESSAGE='organizer_email_verification_required';
   END IF;
   INSERT INTO public.organizer_email_sender_defaults(unit_id,order_sender_id) VALUES(p_unit,v_sender.id)
   ON CONFLICT(unit_id) DO UPDATE SET order_sender_id=excluded.order_sender_id;
  ELSE
   RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_input';
  END IF;
 ELSIF p_action<>'list' THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='organizer_email_invalid_input';
 END IF;
 RETURN jsonb_build_object('verified',v_verified,
  'orderSenderId',(SELECT order_sender_id FROM public.organizer_email_sender_defaults WHERE unit_id=p_unit),
  'senders',coalesce((SELECT jsonb_agg(jsonb_build_object(
    'id',d.id,'address',d.address,'verified',d.verified_at IS NOT NULL,'allowNewsletter',d.allow_newsletter,
    'dnsName','_festapp-newsletter.'||d.domain,'dnsValue',d.challenge,'dkimRecords',d.dkim_records) ORDER BY d.address)
    FROM public.organizer_email_senders d WHERE d.unit_id=p_unit AND d.disabled_at IS NULL),'[]'));
END $$;
REVOKE ALL ON FUNCTION public.manage_organizer_email_senders(bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.manage_organizer_email_senders(bigint,text,jsonb) TO authenticated;

-- SOURCE: organizer_email/provisioning.sql
-- The provisioning worker calls this after checking the exact DNS proof and SES identity.
CREATE OR REPLACE FUNCTION public.verify_organizer_email_sender(p_sender uuid,p_challenge text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE
 s public.organizer_email_senders;
 identity jsonb;
 organization_id bigint;
 recipient text;
 locale text;
 verified_time timestamptz;
 message jsonb;
BEGIN
 PERFORM public.require_service_role();
 SELECT unit_id INTO s.unit_id FROM public.organizer_email_senders WHERE id=p_sender;
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT organization INTO organization_id FROM public.units WHERE id=s.unit_id FOR UPDATE;
 PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=s.unit_id FOR SHARE;
 SELECT * INTO s FROM public.organizer_email_senders WHERE id=p_sender FOR UPDATE;
 IF NOT FOUND OR s.challenge IS DISTINCT FROM p_challenge OR s.disabled_at IS NOT NULL THEN RETURN false; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('newsletter-sender:'||s.domain,0));
 IF EXISTS(SELECT 1 FROM public.organizer_email_senders d
   WHERE d.domain=s.domain AND d.unit_id<>s.unit_id AND d.verified_at IS NOT NULL AND d.disabled_at IS NULL) THEN
  RAISE SQLSTATE 'PT409' USING MESSAGE='newsletter_sender_domain_in_use';
 END IF;
 identity:=public.get_verified_unit_identity_internal(s.unit_id);
 IF identity IS NULL THEN RETURN false; END IF;
 IF s.verified_at IS NOT NULL THEN RETURN true; END IF;
 IF jsonb_array_length(s.dkim_records)<>3 THEN RETURN false; END IF;
 verified_time:=clock_timestamp();
 UPDATE public.organizer_email_senders SET verified_at=verified_time WHERE id=s.id;

 -- Send from the platform to the current verified organizer's contact address.
 recipient:=public.normalize_order_email_contact(identity->>'contactEmail');
 IF public.email_address_is_valid(recipient) IS TRUE THEN
  SELECT data->>'DEFAULT_LANGUAGE' INTO locale FROM public.organizations WHERE id=organization_id;
  message:=public.enqueue_email('custom',jsonb_build_object('organization',organization_id,'unit',s.unit_id),
   recipient,jsonb_build_object('senderId',s.id,'address',s.address,'verifiedAt',verified_time,'lang',locale),
   'organizer-sender-verified:'||s.id||':'||extract(epoch FROM verified_time),
   'ORGANIZER_SENDER_VERIFIED',now(),now()+interval '30 days');
  UPDATE public.email_messages SET tracking_policy='disabled' WHERE message_id=(message->>'message_id')::uuid;
 END IF;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.verify_organizer_email_sender(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.verify_organizer_email_sender(uuid,text) TO service_role;

CREATE OR REPLACE FUNCTION public.stage_organizer_email_sender_dkim(p_sender uuid,p_challenge text,p_records jsonb)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE s public.organizer_email_senders; value jsonb; token text;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO s FROM public.organizer_email_senders WHERE id=p_sender FOR UPDATE;
 IF NOT FOUND OR s.challenge IS DISTINCT FROM p_challenge OR s.disabled_at IS NOT NULL THEN RETURN false; END IF;
 IF jsonb_typeof(p_records) IS DISTINCT FROM 'array' OR jsonb_array_length(p_records)<>3 THEN RETURN false; END IF;
 FOR value IN SELECT element FROM jsonb_array_elements(p_records) element LOOP
   token:=split_part(value->>'name','.',1);
   IF token IS NULL OR token !~ '^[a-z0-9]{20,64}$'
     OR (value->>'name') IS DISTINCT FROM token||'._domainkey.'||s.domain
     OR (value->>'value') !~ ('^'||token||'[.]dkim([.][a-z0-9-]+)*[.]amazonses[.]com$')
     OR (value->>'value') IS NULL THEN RETURN false; END IF;
 END LOOP;
 UPDATE public.organizer_email_senders SET dkim_records=p_records WHERE id=s.id;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.stage_organizer_email_sender_dkim(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.stage_organizer_email_sender_dkim(uuid,text,jsonb) TO service_role;

-- SOURCE: organizer_email/dns_recovery.sql
-- Only addresses that passed the initial TXT check and have DKIM instructions
-- enter the automatic check. Reserve work before making external calls.
CREATE OR REPLACE FUNCTION public.claim_organizer_sender_dns_checks()
RETURNS TABLE(id uuid, domain text, challenge text) LANGUAGE plpgsql SECURITY DEFINER
SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN QUERY
 WITH due AS (
  SELECT s.id FROM public.organizer_email_senders s
  WHERE s.verified_at IS NULL AND s.disabled_at IS NULL AND s.dkim_records <> '[]'::jsonb
    AND s.next_dns_check_at<=now() AND public.get_verified_unit_identity_internal(s.unit_id) IS NOT NULL
  ORDER BY s.next_dns_check_at,s.id LIMIT 10 FOR UPDATE SKIP LOCKED
 )
 UPDATE public.organizer_email_senders s SET next_dns_check_at=now()+interval '30 minutes'
 FROM due WHERE s.id=due.id RETURNING s.id,s.domain,s.challenge;
END $$;
REVOKE ALL ON FUNCTION public.claim_organizer_sender_dns_checks() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.claim_organizer_sender_dns_checks() TO service_role;

CREATE OR REPLACE FUNCTION public.wake_organizer_sender_dns_checks()
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE worker text;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.organizer_email_senders s
  WHERE s.verified_at IS NULL AND s.disabled_at IS NULL AND s.dkim_records <> '[]'::jsonb
    AND s.next_dns_check_at<=now() AND public.get_verified_unit_identity_internal(s.unit_id) IS NOT NULL)
 THEN RETURN; END IF;
 SELECT worker_url INTO worker FROM public.email_capacity WHERE NOT paused;
 IF worker !~ '/process-email-queue$' OR worker IS NULL THEN RETURN; END IF;
 PERFORM net.http_post(
  url:=regexp_replace(worker,'/process-email-queue$','/organizer-email-sender'),
  body:=jsonb_build_object('requestSecret',public.generate_request_secret(120)),
  timeout_milliseconds:=60000);
END $$;
REVOKE ALL ON FUNCTION public.wake_organizer_sender_dns_checks() FROM PUBLIC,anon,authenticated,service_role;

SELECT cron.schedule('festapp_organizer_sender_dns','*/5 * * * *','SELECT public.wake_organizer_sender_dns_checks()');

-- SOURCE: emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.email_intent_valid(p_message public.email_messages) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_order eshop.orders; v_pi eshop.payment_info; v_occ public.occasions; v_form public.forms; v_feature jsonb; v_deposit jsonb; v_template_epoch bigint; template_audit jsonb; bank_enabled boolean;
BEGIN
 IF p_message.message_kind='webmail_unread_digest' THEN
  PERFORM public.require_service_role();
  RETURN public.webmail_digest_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='webmail' THEN
  PERFORM public.require_service_role();
  RETURN public.webmail_intent_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='newsletter' THEN
  PERFORM public.require_service_role();
  RETURN public.newsletter_intent_valid_internal(p_message);
 END IF;
 IF p_message.message_kind='buyer_notice' THEN
  PERFORM public.require_service_role();
  RETURN public.buyer_email_intent_valid_internal(p_message,clock_timestamp());
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='MEASUREMENT_APPROVAL_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM analytics.unit_measurement_request q JOIN public.units u ON u.id=q.unit
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE q.unit=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND q.revision=coalesce((p_message.data->>'request_revision')::integer,1)
    AND public.unit_measurement_approval_internal(u.id)->'approved'='false'::jsonb
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 -- Messages queued by older releases expire without notifying anyone.
 IF p_message.message_kind='custom' AND p_message.code='META_CAPI_APPROVAL_REQUEST' THEN
  RETURN false;
 END IF;
 IF p_message.message_kind='admin_notification_digest' THEN
  RETURN p_message.recipient IS NOT DISTINCT FROM public.get_user_delivery_email(p_message.recipient_user)
   AND coalesce(jsonb_array_length(public.notification_center_email_context_internal(p_message.notification_dispatch_id,p_message.recipient_user)->'items'),0)>0;
 END IF;

 PERFORM public.require_service_role();
 IF public.is_demo_occasion(p_message.occasion) THEN RETURN false; END IF;
 IF p_message.expires_at<=now() THEN RETURN false; END IF;
 IF p_message.message_kind='sign_in' AND EXISTS(SELECT 1 FROM public.occasion_users ou
   WHERE ou.occasion=p_message.occasion AND ou."user"=p_message.recipient_user AND (ou.is_editor OR ou.is_editor_view OR ou.is_manager)) THEN
  RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_INVITATION' THEN
  RETURN EXISTS(SELECT 1 FROM public.access_invitations i WHERE i.message_id=p_message.message_id
   AND i.accepted_at IS NULL AND public.access_invitation_valid_internal_v1(i)
   AND i.email=p_message.recipient AND i.occasion IS NOT DISTINCT FROM p_message.occasion AND i.unit=p_message.unit AND i.organization=p_message.organization);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='TEAM_ACCESS_NOTICE' THEN
  RETURN public.can_manage_member_access_as_actor_internal_v1(p_message.producer_actor,
   CASE WHEN p_message.occasion IS NULL THEN 'unit' ELSE 'occasion' END,coalesce(p_message.occasion,p_message.unit))
   AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
   AND CASE WHEN p_message.occasion IS NULL THEN EXISTS(SELECT 1 FROM public.unit_users WHERE unit=p_message.unit AND "user"=p_message.recipient_user)
    ELSE EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=p_message.occasion AND "user"=p_message.recipient_user) END;
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_REQUEST' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organization_users ou ON ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND p.status='pending'
    AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(ou."user")=p_message.recipient);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='UNIT_VERIFICATION_APPROVED' THEN
  RETURN EXISTS(SELECT 1 FROM public.unit_legal_profiles p JOIN public.units u ON u.id=p.unit_id
   JOIN public.organizations o ON o.id=u.organization
   WHERE p.unit_id=p_message.unit AND u.organization=p_message.organization AND NOT public.is_demo_unit(u.id)
    AND o.data->'UNIT_VERIFICATION_APPROVAL_EMAIL'='true'::jsonb
    AND p.status='verified' AND p.reviewed_organization_id=u.organization AND p.revision=p_message.source_version
    AND public.get_user_delivery_email(p_message.recipient_user)=p_message.recipient
    AND ((p.reviewed_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.organization_users ou
     WHERE ou.organization=u.organization AND ou."user"=p_message.recipient_user AND ou.is_admin))
    OR (p.submitted_by=p_message.recipient_user AND EXISTS(
     SELECT 1 FROM public.unit_users uu
     WHERE uu.unit=u.id AND uu."user"=p_message.recipient_user AND uu.is_manager))));
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORGANIZER_SENDER_VERIFIED' THEN
  RETURN EXISTS(SELECT 1 FROM public.organizer_email_senders s JOIN public.units u ON u.id=s.unit_id
   WHERE s.id::text=p_message.data->>'senderId' AND s.unit_id=p_message.unit
    AND u.organization=p_message.organization AND s.disabled_at IS NULL
    AND s.verified_at=(p_message.data->>'verifiedAt')::timestamptz AND s.address=p_message.data->>'address'
    AND public.normalize_order_email_contact(
     public.get_verified_unit_identity_internal(s.unit_id)->>'contactEmail')=p_message.recipient);
 END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_confirmation' THEN RETURN false; END IF;
 IF p_message.message_kind='sale_opening_opened' THEN
  RETURN public.sale_opening_intent_valid_internal(p_message);
 END IF;
 IF p_message.order_id IS NULL THEN
  IF p_message.recipient_user IS NOT NULL AND p_message.message_kind<>'deletion_complete' THEN
   IF p_message.message_kind<>'gotrue' AND public.get_user_delivery_email(p_message.recipient_user) IS DISTINCT FROM p_message.recipient THEN RETURN false; END IF;
   IF p_message.data ? 'sign_in_code_version' AND NOT EXISTS(SELECT 1 FROM public.sign_in_codes WHERE user_id=p_message.recipient_user AND version::text=p_message.data->>'sign_in_code_version' AND expires_at>now() AND consumed_at IS NULL AND attempts<5) THEN RETURN false; END IF;
   IF p_message.data ? 'password_version' AND NOT EXISTS(SELECT 1 FROM auth.users WHERE id=p_message.recipient_user AND encode(extensions.digest(encrypted_password,'sha256'),'hex')=p_message.data->>'password_version') THEN RETURN false; END IF;
   IF p_message.data ? 'reset_hash' AND NOT EXISTS(SELECT 1 FROM public.user_reset_token WHERE "user"=p_message.recipient_user AND encode(extensions.digest(token::text,'sha256'),'hex')=p_message.data->>'reset_hash') THEN RETURN false; END IF;
  END IF;
  IF p_message.data ? 'deletion_request' AND NOT EXISTS(SELECT 1 FROM public.account_deletion_requests WHERE id=(p_message.data->>'deletion_request')::uuid AND status IN ('email_pending','email_sent') AND expires_at>now()) THEN RETURN false; END IF;
  IF p_message.data ? 'google_attempt' AND NOT EXISTS(SELECT 1 FROM public.external_login_attempts WHERE id=(p_message.data->>'google_attempt')::uuid AND mailbox_hash=p_message.data->>'mailbox_hash' AND expires_at>now() AND NOT mailbox_verified) THEN RETURN false; END IF;
  RETURN true;
 END IF;
 SELECT * INTO v_order FROM eshop.orders WHERE id=p_message.order_id;
 IF v_order.id IS NULL OR v_order.occasion<>p_message.occasion THEN RETURN false; END IF;
 IF p_message.data->>'repair_payment_fingerprint' IS NOT NULL AND p_message.data->>'repair_payment_fingerprint' IS DISTINCT FROM public.order_email_payment_fingerprint(v_order.id) THEN RETURN false; END IF;
 IF p_message.message_kind='custom' AND p_message.code='ORDER_OVERVIEW' THEN
  RETURN v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.order_overview_sources s JOIN eshop.waitlist_capabilities c USING(token_hash)
   WHERE s.command_id=(p_message.data->>'order_overview_command')::uuid AND c.kind='order_view'
   AND c.order_id=v_order.id AND c.form_id=v_order.form AND c.organization_id=p_message.organization
   AND c.revoked_at IS NULL AND c.expires_at>now() AND s.expires_at=c.expires_at);
 END IF;
 IF p_message.message_kind='waitlist_confirmation' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='waitlist_offer' THEN
  RETURN v_order.state='waitlisted' AND v_order.data->>'email'=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.waitlist_offers w JOIN eshop.waitlist_offer_slots s ON s.offer_id=w.id
   WHERE w.id=(p_message.data->>'offer_id')::uuid AND w.order_id=v_order.id AND w.expires_at>clock_timestamp() AND s.outcome='pending');
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  v_template_epoch:=coalesce((SELECT e.revision FROM eshop.payment_template_epochs e WHERE e.occasion_id=v_order.occasion),0);
  bank_enabled:=coalesce(public.payment_method_policy_enabled_internal(v_occ.unit,'bank'),false);
  IF p_message.data ? 'paymentTemplateEpoch' THEN
   IF (p_message.data->>'paymentTemplateEpoch')::bigint IS DISTINCT FROM v_template_epoch THEN RETURN false; END IF;
  ELSIF p_message.prepared IS NOT NULL AND (NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method)) THEN
   -- An encrypted legacy snapshot has no attestation for the current template.
   -- Preserve it as audit; a new authorized preparation must replace the intent.
   RETURN false;
  END IF;
  IF NOT bank_enabled OR public.payment_method_is_online_internal(v_pi.payment_method) THEN
   template_audit:=public.payment_template_audit_internal(v_order.occasion);
   IF template_audit->'compatible' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  END IF;
 END IF;
 IF p_message.message_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice') THEN
  IF p_message.data#>>'{collectionAction,policyRevision}' IS NULL THEN RETURN false; END IF;
  IF public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}' THEN RETURN false; END IF;
 END IF;
 IF p_message.data#>'{collectionAction,allowed}'='true'::jsonb THEN
 IF (
  public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb OR
  public.payment_collection_action_internal(v_order.id)->'policyRevision' IS DISTINCT FROM p_message.data#>'{collectionAction,policyRevision}') THEN RETURN false; END IF;
 END IF;
 IF p_message.message_kind='order_storno' THEN
  IF EXISTS(SELECT 1 FROM eshop.order_deletion_fences WHERE order_id=v_order.id) THEN RETURN false; END IF;
  IF NOT p_message.data ? 'cancellationSettlement' THEN RETURN true; END IF;
  RETURN public.normalize_order_email_contact(v_order.data->>'email')=p_message.recipient AND EXISTS(
   SELECT 1 FROM eshop.cancellation_cases c JOIN eshop.cancellation_revisions r ON r.case_id=c.id
   LEFT JOIN eshop.cancellation_payment_instructions i ON i.case_id=r.case_id AND i.revision=r.revision
   WHERE c.order_id=v_order.id AND c.id::text=p_message.data#>>'{cancellationSettlement,caseId}'
    AND r.revision::text=p_message.data#>>'{cancellationSettlement,revision}'
    AND r.revision=(SELECT max(newer.revision) FROM eshop.cancellation_revisions newer WHERE newer.case_id=c.id)
    AND coalesce(i.details,'null'::jsonb)=p_message.data#>'{cancellationSettlement,payment}'
    AND (r.confirmed_balance IS NULL OR (public.cancellation_case_balance_internal(c.id)->>'balance')::numeric=r.confirmed_balance)
  );
 END IF;
 IF v_order.state IN ('storno','expired','preparing_payment') THEN RETURN false; END IF;
 IF p_message.message_kind='order_tickets'
  AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x."order"=v_order.id AND public.ticket_transfer_completed_internal(x.ticket))
  AND NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.tickets t ON t.id=x.ticket
    WHERE x."order"=v_order.id AND t.state IN ('paid','sent','used') AND NOT public.ticket_transfer_completed_internal(t.id)) THEN
  RETURN false;
 END IF;
 IF p_message.message_kind IN ('order_payment_notice','order_tickets') THEN
  IF EXISTS(SELECT 1 FROM eshop.payment_info WHERE id=v_order.payment_info AND public.payment_method_is_online_internal(payment_method))
   AND public.provider_order_payment_projection_internal(v_order.id)->>'admissionState' IS DISTINCT FROM 'valid' THEN RETURN false; END IF;
  RETURN v_order.state IN ('paid','sent') AND v_order.email_payment_version=p_message.source_version
   AND (p_message.data->>'manual'='true' OR v_order.data->>'email'=p_message.recipient);
 END IF;
 IF p_message.message_kind='order_confirmation' THEN
  RETURN public.order_checkout_email_kind_internal(v_order.id)='order_confirmation'
   AND v_order.state IN ('ordered','paid') AND v_order.email_payment_version=p_message.source_version
   AND v_order.data->>'email'=p_message.recipient;
 END IF;
 IF p_message.message_kind='order_reminder' THEN
  IF public.payment_collection_action_internal(v_order.id)->'allowed' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
  SELECT * INTO v_pi FROM eshop.payment_info WHERE id=v_order.payment_info;
  IF v_pi.payment_method<>'bank' OR v_pi.data#>>'{payment_policy,mode}'='none' THEN RETURN false; END IF;
  SELECT * INTO v_occ FROM public.occasions WHERE id=v_order.occasion;
  SELECT * INTO v_form FROM public.forms WHERE id=v_order.form;
  SELECT x INTO v_feature FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='form';
  SELECT x INTO v_deposit FROM jsonb_array_elements(v_occ.features) x WHERE x->>'code'='deposit';
  IF p_message.target_time<now()-interval '7 days' OR p_message.source_version IS DISTINCT FROM v_pi.email_reminder_version
   OR coalesce((v_feature->>'is_enabled')::boolean,false)=false
   OR coalesce((v_form.data->>'is_reminder_enabled')::boolean,(v_feature->>'reminder_is_enabled')::boolean,true)=false THEN RETURN false; END IF;
  IF (p_message.data->>'is_deposit_reminder')::boolean IS TRUE THEN
   RETURN v_order.state IN ('paid','sent') AND v_pi.deposit_amount IS NOT NULL AND coalesce(v_pi.paid,0)-coalesce(v_pi.returned,0)+public.cancellation_participation_delta_internal(v_pi.id)<v_pi.amount
    AND (v_deposit->>'is_enabled')::boolean IS TRUE AND v_deposit->>'deposit_deadline' IS DISTINCT FROM 'on_site';
  END IF;
  RETURN v_order.state='ordered' AND v_pi.deadline IS NOT NULL AND coalesce((v_pi.data->>'current_version_reminded')::boolean,false)=false;
 END IF;
 RETURN true;
END $$;

-- SOURCE: abuse/email.sql
CREATE OR REPLACE FUNCTION public.email_admission_class_v1(m public.email_messages) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; pi eshop.payment_info; commitment boolean:=false;
BEGIN
 IF m.message_kind='admin_notification_digest' AND m.organization IS NULL AND m.recipient_user IS NOT NULL
  AND EXISTS(SELECT 1 FROM public.notification_center_email_dispatches d WHERE d.id=m.notification_dispatch_id AND d.recipient=m.recipient_user) THEN RETURN 'notification'; END IF;

 -- Sender verification confirmations use transactional capacity only while
 -- their organizer, contact and exact verified sender still match.
 IF m.message_kind='custom' AND m.code='ORGANIZER_SENDER_VERIFIED'
  AND public.email_intent_valid(m) THEN RETURN 'transactional'; END IF;

 IF m.message_kind IN ('order_tickets','order_payment_notice','order_storno') AND m.order_id IS NOT NULL THEN
  SELECT * INTO o FROM eshop.orders WHERE id=m.order_id;
  commitment:=((m.message_kind IN ('order_tickets','order_payment_notice') AND o.state IN ('paid','sent')) OR (m.message_kind='order_storno' AND o.state='storno')) AND o.occasion=m.occasion AND o.email_payment_version=m.source_version
   AND m.recipient IS NOT DISTINCT FROM o.data->>'email'
   AND m.dedupe_key=o.id||':'||o.email_payment_version||':'||coalesce(m.recipient,'')||CASE WHEN m.message_kind='order_storno' THEN ':storno' ELSE ':false' END
   AND NOT m.data ? 'requested_by';
 END IF;
 IF commitment THEN RETURN 'commitment'; END IF;
 -- A delivery orchestration marker is only issued by the private checkout and reminder producers.
 -- Bind it to the current order recipient, kind, and generation before assigning capacity.
 IF m.order_id IS NOT NULL AND m.data ? 'systemOrderDelivery'
    AND NOT m.data ?| ARRAY['requested_by','manual','recipient'] THEN
  SELECT * INTO o FROM eshop.orders WHERE id=m.order_id AND occasion=m.occasion;
  IF FOUND AND m.recipient IS NOT NULL AND m.recipient=o.data->>'email' THEN
   IF m.message_kind='order_confirmation' AND m.data->>'systemOrderDelivery'='checkout'
      AND m.data ? 'command_id' AND m.dedupe_key=public.order_email_automatic_key_internal(o.id,o.email_payment_version,m.recipient)
      AND m.source_version=o.email_payment_version AND o.state IN ('ordered','paid','preparing_payment')
   THEN RETURN 'transactional'; END IF;
   IF m.message_kind='order_reminder' AND m.data->>'systemOrderDelivery'='payment_reminder' THEN
    SELECT * INTO pi FROM eshop.payment_info WHERE id=o.payment_info;
    IF FOUND AND pi.payment_method='bank' AND m.source_version=pi.email_reminder_version
       AND m.dedupe_key=o.id||':'||pi.email_reminder_version||':'||m.recipient||':'||coalesce(m.data->>'is_deposit_reminder','false')
    THEN RETURN 'transactional'; END IF;
   END IF;
  END IF;
 END IF;
 RETURN CASE WHEN m.message_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue') THEN 'auth' ELSE 'ordinary' END;
END $$;

-- SOURCE: seed/crons.sql
CREATE OR REPLACE FUNCTION public.setup_crons(p_project_url TEXT)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = public, extensions, pg_temp
AS $func$
BEGIN
  PERFORM public.require_service_role();

  -- Schedule the apply_planned_changes cron job (runs every minute)
  PERFORM cron.schedule(
    'apply_planned_changes',
    '*/1 * * * *',
    'SELECT apply_planned_changes()'
  );

  -- BankSync owns bank polling. This job recovers durable control intents.
  -- Scoped health observation is configured explicitly with configure_bank_sync_health_monitor.
  PERFORM cron.schedule('festapp_canonical_bank_sync_reconcile','*/5 * * * *',
    format($$SELECT net.http_post(url:='%s/functions/v1/bank-sync-reconcile',
      body:=jsonb_build_object('requestSecret',public.generate_request_secret(3600)),
      timeout_milliseconds:=360000)$$,p_project_url));

  -- The protected worker alternates delivery/repair/backfill with a commit per RPC.
  -- Retire direct, co-timed drains to avoid starving a work class on the lease.
  PERFORM cron.unschedule(jobid) FROM cron.job WHERE jobname IN ('festapp_canonical_notification_center_delivery','festapp_canonical_notification_center_prepare');
  PERFORM public.configure_notification_center_worker(p_project_url);
  PERFORM cron.schedule('festapp_canonical_notification_center_wake','1 second','SELECT public.wake_notification_center()');
  PERFORM cron.schedule('festapp_canonical_notification_center_project','*/1 * * * *','SELECT public.maintain_notification_center(100)');
  PERFORM cron.schedule('festapp_canonical_sale_opening_notifications','*/1 * * * *','SELECT public.maintain_sale_opening_notifications(100)');
  PERFORM cron.schedule('festapp_canonical_waitlist_expiry','*/1 * * * *','SELECT public.expire_waitlist_offers(100)');
  PERFORM cron.schedule('festapp_canonical_process_email_queue','*/1 * * * *','SELECT public.recover_email_delivery()');
  PERFORM cron.schedule('festapp_organizer_sender_dns','*/5 * * * *','SELECT public.wake_organizer_sender_dns_checks()');
  PERFORM public.configure_cancellation_cnb_refresh(p_project_url);
END;
$func$;
