-- Store verified organizer buyer notices in the canonical email queue.

-- SOURCE: buyer_email/schema.sql
-- An absent row keeps the feature disabled. Only platform operators change it.
CREATE TABLE public.buyer_email_activation (
 organization bigint PRIMARY KEY REFERENCES public.organizations(id) ON DELETE CASCADE,
 generation uuid NOT NULL DEFAULT gen_random_uuid()
);

CREATE TABLE public.buyer_email_batches (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 occasion bigint NOT NULL,
 unit_id bigint NOT NULL,
 organization bigint NOT NULL,
 actor uuid NOT NULL,
 revision bigint NOT NULL,
 generation uuid NOT NULL,
 kind text NOT NULL CHECK (kind IN ('notice','test')),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 expires_at timestamptz NOT NULL DEFAULT now()+interval '24 hours',
 content_hash text NOT NULL,
 audience_hash text NOT NULL,
 content jsonb,
 render_context jsonb,
 render_context_hash text NOT NULL,
 total integer NOT NULL CHECK (total BETWEEN 1 AND 500),
 archived_counts jsonb
);
CREATE INDEX buyer_email_batches_expiry ON public.buyer_email_batches(expires_at);
CREATE INDEX buyer_email_batches_history ON public.buyer_email_batches(occasion,created_at DESC,id DESC);

CREATE TABLE public.buyer_email_previews (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 occasion bigint NOT NULL REFERENCES public.occasions(id) ON DELETE CASCADE,
 unit_id bigint NOT NULL,
 organization bigint NOT NULL,
 actor uuid NOT NULL,
 revision bigint NOT NULL,
 generation uuid NOT NULL,
 content_hash text NOT NULL,
 audience_hash text NOT NULL,
 render_context_hash text NOT NULL,
 expires_at timestamptz NOT NULL DEFAULT now()+interval '10 minutes',
 batch_id uuid REFERENCES public.buyer_email_batches(id) ON DELETE CASCADE
);

CREATE INDEX buyer_email_previews_expiry ON public.buyer_email_previews(expires_at);

CREATE TABLE public.buyer_email_requests (
 actor uuid NOT NULL,
 request_id uuid NOT NULL,
 occasion bigint NOT NULL,
 input_hash text NOT NULL,
 batch_id uuid NOT NULL REFERENCES public.buyer_email_batches(id) ON DELETE CASCADE,
 PRIMARY KEY (actor,request_id)
);

ALTER TABLE public.email_messages ADD COLUMN buyer_email_batch_id uuid
 REFERENCES public.buyer_email_batches(id);
CREATE INDEX buyer_email_messages_batch ON public.email_messages(buyer_email_batch_id)
 WHERE buyer_email_batch_id IS NOT NULL;

CREATE TABLE public.buyer_email_sources (
 message_id uuid NOT NULL REFERENCES public.email_messages(message_id) ON DELETE CASCADE,
 order_id bigint NOT NULL REFERENCES eshop.orders(id) ON DELETE CASCADE,
 PRIMARY KEY (message_id,order_id)
);
CREATE INDEX buyer_email_sources_order ON public.buyer_email_sources(order_id);

ALTER TABLE public.buyer_email_activation ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.buyer_email_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.buyer_email_previews ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.buyer_email_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.buyer_email_sources ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.buyer_email_activation,public.buyer_email_batches,
 public.buyer_email_previews,public.buyer_email_requests,public.buyer_email_sources
 FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: user_permissions/buyer_email.sql
CREATE OR REPLACE FUNCTION public.buyer_email_authority_internal(p_actor uuid,p_occasion bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT identity.value||jsonb_build_object('generation',a.generation)
 FROM public.occasions o JOIN public.units u ON u.id=o.unit AND u.organization=o.organization
 CROSS JOIN LATERAL (SELECT public.get_verified_unit_identity_internal(u.id) value OFFSET 0) identity
 JOIN public.buyer_email_activation a ON a.organization=o.organization
 JOIN public.unit_users um ON um.unit=u.id AND um."user"=p_actor
 JOIN public.occasion_users om ON om.occasion=o.id AND om."user"=p_actor
 WHERE o.id=p_occasion AND NOT public.is_demo_unit(u.id) AND NOT public.is_demo_occasion(o.id)
  AND public.email_address_is_valid(identity.value->>'contactEmail')
  AND public.active_membership(um.is_manager,false)
  AND public.order_read_rule(om.is_editor_order_view,false,false);
$$;
REVOKE ALL ON FUNCTION public.buyer_email_authority_internal(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.can_send_buyer_email(p_occasion bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.buyer_email_authority_internal(auth.uid(),p_occasion) IS NOT NULL;
$$;
REVOKE ALL ON FUNCTION public.can_send_buyer_email(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.can_send_buyer_email(bigint) TO authenticated,service_role;

-- Follow membership authoring's occasion → Unit order and verification's Unit
-- → profile order. Shared row locks also fence direct membership revocation.
CREATE OR REPLACE FUNCTION public.lock_buyer_email_authority_internal(p_actor uuid,p_occasion bigint)
RETURNS public.occasions LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE resource public.occasions;
BEGIN
 SELECT * INTO resource FROM public.occasions WHERE id=p_occasion FOR SHARE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM 1 FROM public.units WHERE id=resource.unit FOR SHARE;
 PERFORM 1 FROM public.unit_legal_profiles WHERE unit_id=resource.unit FOR SHARE;
 PERFORM 1 FROM public.buyer_email_activation WHERE organization=resource.organization FOR SHARE;
 PERFORM 1 FROM public.unit_users WHERE unit=resource.unit AND "user"=p_actor FOR SHARE;
 PERFORM 1 FROM public.occasion_users WHERE occasion=p_occasion AND "user"=p_actor FOR SHARE;
 RETURN resource;
END $$;
REVOKE ALL ON FUNCTION public.lock_buyer_email_authority_internal(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: user_permissions/context_capabilities.sql
CREATE OR REPLACE FUNCTION public.get_context_capabilities_v1(
  p_occasion bigint,p_occasion_user public.occasion_users,p_unit_user public.unit_users,
  p_admin boolean,p_demo boolean,p_demo_unit boolean,p_demo_read boolean,
  p_has_units boolean,p_current_unit_listed boolean,p_reception_enabled boolean)
RETURNS jsonb LANGUAGE plpgsql STABLE
SET search_path = public, extensions AS $$
DECLARE
 editor boolean := (NOT (p_demo) AND coalesce((p_occasion_user.is_editor),false));
 viewer boolean := ((p_demo_read) OR (NOT ((p_demo)) AND coalesce(((p_occasion_user.is_editor_view)),false)));
 manager boolean := (NOT (p_demo) AND coalesce((p_occasion_user.is_manager),false));
 unit_editor boolean := (NOT (p_demo_unit) AND coalesce((p_unit_user.is_editor),false));
 unit_manager boolean := (NOT (p_demo_unit) AND coalesce((p_unit_user.is_manager),false));
 admin boolean := coalesce(p_admin,false);
 actor_present boolean := auth.uid() IS NOT NULL;
 order_reader boolean; order_writer boolean; map_reader boolean;
 form_author boolean; layout_author boolean; administration_navigation boolean;
BEGIN
 -- Each repeated operation fact is evaluated once for this request's loaded
 -- rows. These are local booleans, never a persisted or token permission cache.
 SELECT ((((p_demo_read)) OR (NOT (((p_demo))) AND coalesce((((p_occasion_user.is_editor_order_view))),false)))),
   ((NOT ((p_demo)) AND coalesce(((p_occasion_user.is_editor_order)),false))),
   ((viewer) OR (editor)),((editor) OR (unit_editor)),
   p_occasion IS NOT NULL AND ((actor_present) AND coalesce((unit_editor),false)),
   ((p_demo_read) OR (editor) OR (manager) OR coalesce((p_unit_user.is_editor_view),false) OR (admin))
 INTO order_reader,order_writer,map_reader,form_author,layout_author,administration_navigation;
 RETURN jsonb_build_object(
    'ticket_layouts.read',layout_author,
    'ticket_layouts.write',layout_author,
    'orders.read',order_reader,
    'orders.buyer_email.send',public.can_send_buyer_email(p_occasion),
    'orders.write',order_writer,
    'occasions.delete',p_occasion IS NOT NULL AND unit_manager,
    'bank_accounts.unit.manage',unit_manager,
    'schedule.feedback.delete',admin,
    'navigation.email_history',admin,
    'orders.delete',p_occasion IS NOT NULL AND ((unit_manager) OR (unit_editor) OR (admin)),
    'occasions.create',((unit_manager) OR (unit_editor)),
    'occasions.write',p_occasion IS NOT NULL AND ((unit_editor) AND (unit_editor)),
    'users.write',p_occasion IS NOT NULL AND actor_present AND ((manager) OR (admin) OR (unit_editor)),
    'email_templates.occasion.read',((viewer) OR (order_reader)),
    'email_templates.occasion.write',((editor) OR (order_writer)),
    'email_templates.unit.read',((unit_manager) OR (unit_editor) OR coalesce((p_unit_user.is_editor_view),false)),
    'email_templates.unit.write',unit_editor,
    'media.occasion.write',((editor) OR (order_writer)),
    'media.unit.write',unit_editor,
    'unit.settings.write',unit_manager,
    'unit.legal_profile.write',unit_manager,
    'unit.administration.read',coalesce(p_unit_user.is_editor_view,false),
    'companions.assign',((actor_present) AND (editor)),
    'navigation.schedule_entry_check',(coalesce((p_occasion_user.is_approver),false)),
    'navigation.cleaning_crew',(coalesce((p_occasion_user.is_cleaning_crew),false)),
    'navigation.organization_settings',admin,
    'navigation.occasion_settings',unit_editor OR p_demo_read,
    'forms.create',p_occasion IS NOT NULL AND form_author,
    'forms.write',p_occasion IS NOT NULL AND NOT p_demo AND form_author,
    'forms.measurement.write',p_occasion IS NOT NULL AND (coalesce((form_author),false) AND NOT coalesce((p_demo),true)),
    'forms.delete',p_occasion IS NOT NULL AND form_author,
    'forms.catalog.read',p_occasion IS NOT NULL AND ((viewer) OR (order_reader) OR (form_author)),
    'forms.copy.source',(coalesce((p_occasion_user.is_editor_view),false) OR coalesce((p_unit_user.is_editor_view),false)),
    'forms.copy.target',editor,
    'occasions.editor.read',p_occasion IS NOT NULL AND (coalesce((viewer),false) OR coalesce((manager),false) OR coalesce((admin),false)),
    'news.write',editor) || jsonb_build_object(
    'schedule.write',editor,
    'schedule.editor.read',viewer,
    'schedule.participants.read',((viewer) OR (editor) OR (admin)),
    'schedule.feedback.read',((viewer) OR (admin)),
    'speakers.write',editor,
    'speakers.editor.read',viewer,
    'services.write',manager,
    'access.members.write',CASE WHEN p_occasion IS NULL THEN unit_manager ELSE ((manager) OR (admin)) END,
    'access.invitations.offer',unit_manager OR ((manager) OR (admin)),
    'access.invitations.read',unit_manager OR ((manager) OR (admin)),
    'access.invitations.revoke',unit_manager OR ((manager) OR (admin)),
    'access.credentials.send',p_occasion IS NOT NULL AND ((manager) OR (admin)),
    'participants.write',((manager) OR (admin)),
    'participants.contacts.read',((editor) OR (manager) OR (coalesce(p_occasion_user.is_approver,false))),
    'forms.sale_opening_subscribers.read',((editor) OR (manager) OR (coalesce(p_occasion_user.is_approver,false))),
    'groups.assignments.write',((editor) OR (((manager)) OR ((admin)) OR ((unit_editor)))),
    'blueprints.write',((editor) OR (manager)),
    'inventory.copy.target',((order_writer) OR (unit_manager)),
    'activities.write',editor,
    'activities.editor.read',map_reader,
    'information.write',editor,
    'unit_information.read',coalesce(p_unit_user.is_editor_view,false),
    'unit_information.write',unit_editor,
    'scanner.settings.write',((actor_present) AND ((editor) OR (order_writer))),
    'reception.use',((p_reception_enabled) AND (coalesce((p_occasion_user.is_receptionist),false) OR (manager) OR (admin))),
    'information.editor.read',viewer,
    'map.places.write',editor,
    'groups.editor.read',map_reader,
    'groups.create',editor,
    'map.editor.read',map_reader,
    'reception.participants.manage',((manager) OR (admin)),
    'unit_users.read',(coalesce((p_unit_user.is_manager),false) OR coalesce((p_unit_user.is_editor),false) OR coalesce((p_unit_user.is_editor_view),false)),
    'unit_users.write',unit_manager,
    'navigation.admin_app',administration_navigation,
    'navigation.admin_web',administration_navigation OR p_has_units,
    'navigation.administration',p_demo_read OR coalesce(p_unit_user.is_editor_view,false) OR viewer,
    'navigation.unit_workspace',(coalesce((p_current_unit_listed),false) OR coalesce((unit_editor),false) OR coalesce((unit_manager),false) OR coalesce((p_unit_user.is_editor_view),false)));
END;
$$;

-- SOURCE: buyer_email/retire_custom_email.sql
DROP FUNCTION public.enqueue_custom_email_for_actor_v1(uuid,text,jsonb,text,jsonb,text,text,text,timestamptz);
DROP FUNCTION public.can_send_custom_email(bigint);
DROP FUNCTION public.can_send_custom_email_as_actor_internal_v1(uuid,bigint);
DROP FUNCTION public.custom_email_send_rule(boolean,boolean);

-- SOURCE: user_permissions/email_operations.sql
-- Recipient identity facts protect the existing team-account invitation path.
-- This selects a delivery mode; it never grants the requesting actor permission.
CREATE OR REPLACE FUNCTION public.team_access_notice_rule(p_editor boolean,p_viewer boolean,p_manager boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT coalesce(p_editor,false) OR coalesce(p_viewer,false) OR coalesce(p_manager,false);
$$;
REVOKE ALL ON FUNCTION public.team_access_notice_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.team_access_notice_rule(boolean,boolean,boolean) TO postgres;

-- App-link delivery is a participant-management mutation. Recheck the verified
-- actor and stored recipient scope at durable enqueue, including dedupe replay.
CREATE OR REPLACE FUNCTION public.enqueue_participant_notice_for_actor_v1(
 p_actor uuid,p_kind text,p_context jsonb,p_recipient text,p_sealed jsonb,p_dedupe text,
 p_content_hash text,p_code text,p_expires timestamptz DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE resource public.occasions; recipient uuid:=(p_context->>'recipient_user')::uuid;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO resource FROM public.occasions WHERE id=(p_context->>'occasion')::bigint FOR SHARE;
 IF NOT FOUND OR coalesce(p_kind='app_links' AND p_code='APP_LINKS',false) IS NOT TRUE
   OR p_actor IS NULL OR public.is_demo_occasion(resource.id)
   OR (p_context->>'organization')::bigint IS DISTINCT FROM resource.organization
   OR (p_context->>'unit')::bigint IS DISTINCT FROM resource.unit
   OR NOT public.can_manage_occasion_users_as_actor_internal_v1(p_actor,resource.id)
   OR NOT EXISTS(SELECT 1 FROM public.occasion_users WHERE occasion=resource.id AND "user"=recipient
     AND (p_code='APP_LINKS' OR public.team_access_notice_rule(is_editor,is_editor_view,is_manager))) THEN
  RAISE insufficient_privilege USING MESSAGE='app links participant management required';
 END IF;
 RETURN public.enqueue_prepared_email(p_kind,p_context||jsonb_build_object('actor_id',p_actor,
   'organization',resource.organization,'unit',resource.unit,'occasion',resource.id),
   p_recipient,p_sealed,p_dedupe,p_content_hash,p_code,p_expires);
END $$;
REVOKE ALL ON FUNCTION public.enqueue_participant_notice_for_actor_v1(uuid,text,jsonb,text,jsonb,text,text,text,timestamptz) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.enqueue_participant_notice_for_actor_v1(uuid,text,jsonb,text,jsonb,text,text,text,timestamptz) TO service_role;

-- SOURCE: buyer_email/audience.sql
CREATE OR REPLACE FUNCTION public.buyer_email_order_eligible_internal(o eshop.orders,p_at timestamptz)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT o.state IN ('ordered','paid','sent')
 AND EXISTS (
  SELECT 1 FROM eshop.order_product_ticket x
  LEFT JOIN eshop.tickets t ON t.id=x.ticket
  WHERE x."order"=o.id AND x.product IS NOT NULL
    AND (x.ticket IS NULL OR t.state IN ('ordered','paid','sent','used'))
 )
 AND EXISTS (
  SELECT 1 FROM eshop.payment_info p WHERE p.id=o.payment_info
   AND CASE
    WHEN public.payment_method_is_online_internal(p.payment_method) THEN
     o.state IN ('paid','sent') AND public.provider_order_payment_projection_internal(o.id)->>'admissionState'='valid'
    WHEN o.state IN ('paid','sent') THEN
     coalesce(o.price,0)=0 OR (coalesce(p.paid,0)-coalesce(p.returned,0)>0)
    ELSE p.payment_method IN ('bank','cash')
     AND coalesce(public.payment_due_at_internal(coalesce(p.paid,0)-coalesce(p.returned,0),
         p.deposit_amount,p.deposit_deadline,p.deadline)>p_at,p.payment_method='cash')
   END
  UNION ALL SELECT 1 WHERE o.payment_info IS NULL AND o.price=0 AND o.state IN ('paid','sent')
 );
$$;
REVOKE ALL ON FUNCTION public.buyer_email_order_eligible_internal(eshop.orders,timestamptz) FROM PUBLIC,anon,authenticated,service_role;

-- A single statement reads one snapshot. Both the exact selected spelling and
-- all source rows are part of the digest, independently of recipient count.
CREATE OR REPLACE FUNCTION public.buyer_email_audience_internal(p_occasion bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH candidates AS MATERIALIZED (
  SELECT o FROM eshop.orders o WHERE o.occasion=p_occasion AND o.state IN ('ordered','paid','sent')
  ORDER BY o.id LIMIT 5001
 ), contacts AS MATERIALIZED (
  SELECT (c.o).id, CASE WHEN public.email_address_is_valid(btrim((c.o).data->>'email'))
    THEN btrim((c.o).data->>'email') END address
  FROM candidates c WHERE (SELECT count(*)<=5000 FROM candidates)
   AND public.buyer_email_order_eligible_internal(c.o,statement_timestamp())
 ), addresses AS MATERIALIZED (
  SELECT public.abuse_recipient_key_v1(address) key,(array_agg(address ORDER BY id))[1] address,
   array_agg(id ORDER BY id) orders, jsonb_agg(jsonb_build_array(id,address) ORDER BY id) facts
  FROM contacts WHERE address IS NOT NULL GROUP BY key
 ), grouped AS MATERIALIZED (
  SELECT a.*,EXISTS(SELECT 1 FROM public.email_suppressions s WHERE s.recipient=lower(a.address)) suppressed
  FROM addresses a
 )
 SELECT jsonb_build_object(
  'overflow',(SELECT count(*)>5000 FROM candidates),
  'missing',(SELECT count(*) FROM contacts WHERE address IS NULL),
  'suppressed',count(*) FILTER(WHERE suppressed),
  'recipients',count(*) FILTER(WHERE NOT suppressed),
  'hash',encode(extensions.digest(coalesce(jsonb_agg(facts ORDER BY key) FILTER(WHERE NOT suppressed),'[]')::text,'sha256'),'hex'),
  'audience',coalesce(jsonb_agg(jsonb_build_object('key',key,'address',address,'orders',orders,'facts',facts) ORDER BY key)
    FILTER(WHERE NOT suppressed),'[]'))
 FROM grouped;
$$;
REVOKE ALL ON FUNCTION public.buyer_email_audience_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Use a consumed mailbox proof on the linked identity, tied to the current
-- Auth address. Profile overrides and administrative Auth confirmations
-- cannot satisfy this predicate.
CREATE OR REPLACE FUNCTION public.buyer_email_test_address_internal(p_actor uuid,p_org bigint)
RETURNS text LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT a.email FROM public.external_login_attempts a
 JOIN public.external_login_identities i ON i.organization=a.organization AND i.issuer=a.issuer
   AND i.subject=a.subject AND i.user_id=a.target_user
 JOIN auth.users u ON u.id=a.target_user
 WHERE a.organization=p_org AND a.target_user=p_actor AND a.status='consumed' AND a.mailbox_verified
  AND u.email=public.format_auth_email(p_org,a.email) AND coalesce(u.email_change,'')=''
  AND public.email_address_is_valid(a.email)
 ORDER BY a.created_at DESC LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.buyer_email_test_address_internal(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: buyer_email/policy.sql
INSERT INTO public.abuse_policy_rules(rule_key,budget_key,scope_kind,kind,window_seconds,bucket_seconds,base_limit,hard_cap) VALUES
 ('buyer_email.preview.actor','buyer_email.preview','actor','rolling',60,60,8,8),
 ('buyer_email.preview.organization','buyer_email.preview','organization','rolling',60,60,40,40),
 ('buyer_email.test.actor','buyer_email.test','actor','rolling',900,60,3,3),
 ('buyer_email.test.organization','buyer_email.test','organization','rolling',900,60,10,10),
 ('buyer_email.test.global','buyer_email.test','global','rolling',900,60,20,20),
 ('buyer_email.notice.actor','buyer_email.notice','actor','rolling',86400,3600,4,4),
 ('buyer_email.notice.unit','buyer_email.notice','unit','rolling',86400,3600,4,4),
 ('buyer_email.notice.organization','buyer_email.notice','organization','rolling',86400,3600,10,10),
 ('buyer_email.notice.global','buyer_email.notice','global','rolling',86400,3600,20,20);

-- Reserve a fifth of the otherwise usable rolling daily allocation.
CREATE OR REPLACE FUNCTION public.buyer_email_daily_ceiling_internal(c public.email_capacity)
RETURNS numeric LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT floor(0.72 * CASE WHEN c.shared_account THEN least(c.daily_quota,c.allocated_daily) ELSE c.daily_quota END);
$$;
REVOKE ALL ON FUNCTION public.buyer_email_daily_ceiling_internal(public.email_capacity) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: abuse/policy.sql
CREATE OR REPLACE FUNCTION public.abuse_effective_rules_v1(p_budget text,p_unit bigint,p_org bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('revision',v.revision,'rules',coalesce(jsonb_agg(to_jsonb(r)||jsonb_build_object(
 'base_limit',coalesce(u.base_limit,o.base_limit,r.base_limit)) ORDER BY r.rule_key),'[]'::jsonb))
 FROM public.abuse_policy_revision v CROSS JOIN public.abuse_policy_rules r
 LEFT JOIN public.abuse_policy_overrides o ON o.rule_key=r.rule_key AND o.target_kind='organization'
  AND o.target_id=p_org AND r.scope_kind IN ('unit','organization') AND o.expires_at>statement_timestamp()
 LEFT JOIN public.abuse_policy_overrides u ON u.rule_key=r.rule_key AND u.target_kind='unit'
  AND u.target_id=p_unit AND r.scope_kind='unit' AND u.expires_at>statement_timestamp()
 WHERE r.budget_key=p_budget GROUP BY v.revision
 HAVING count(*)=CASE p_budget WHEN 'occasion.creation' THEN 8 WHEN 'occasion.copy' THEN 2 WHEN 'occasion.draft' THEN 7
  WHEN 'unit.creation' THEN 3 WHEN 'email.ordinary' THEN 4 WHEN 'email.auth' THEN 4
  WHEN 'email.backlog' THEN 4 WHEN 'email.auth.backlog' THEN 1 WHEN 'email.payload' THEN 1
  WHEN 'email.prepare' THEN 2 WHEN 'email.actor' THEN 1 WHEN 'email.dispatch' THEN 1 WHEN 'ticket.document' THEN 4 WHEN 'ticket.preview' THEN 4 WHEN 'bank.operation' THEN 3 WHEN 'stripe.connect' THEN 3 WHEN 'stripe.checkout' THEN 3 WHEN 'barion.checkout' THEN 3 WHEN 'gopay.checkout' THEN 3 WHEN 'order.creation' THEN 4 WHEN 'qr.global' THEN 1 WHEN 'qr.proof' THEN 1 WHEN 'qr.payload' THEN 1 WHEN 'spot.hold' THEN 3 WHEN 'image.upload' THEN 5 WHEN 'image.fetch' THEN 5 WHEN 'sync.snapshot' THEN 2 WHEN 'sync.work' THEN 1 WHEN 'hold.duration' THEN 1 WHEN 'auth.reset.source' THEN 2 WHEN 'organization.creation' THEN 1 WHEN 'auth.reset.account' THEN 1
  WHEN 'auth.google.source' THEN 1 WHEN 'auth.google.client' THEN 1 WHEN 'auth.google.global' THEN 1 WHEN 'auth.google.attempt' THEN 1 WHEN 'auth.google.proof' THEN 1
  WHEN 'scan.operation' THEN 2 WHEN 'scan.invalid.global' THEN 1 WHEN 'scan.invalid.source' THEN 1 WHEN 'scan.password' THEN 2 WHEN 'scan.export' THEN 2
  WHEN 'reception.create' THEN 1 WHEN 'reception.issue' THEN 1 WHEN 'reception.revoke' THEN 1 WHEN 'reception.cancel' THEN 1
  WHEN 'discount.quote' THEN 2 WHEN 'order.mutation' THEN 4 WHEN 'batch-create' THEN 1 WHEN 'batch-document' THEN 2
  WHEN 'push.delivery' THEN 10
  WHEN 'cleaning.report' THEN 3
  WHEN 'push.dispatch' THEN 2
  WHEN 'image.records' THEN 9 WHEN 'auth.password' THEN 2 WHEN 'document.output' THEN 4 WHEN 'image.storage' THEN 3 WHEN 'monitor.thresholds' THEN 6 WHEN 'auth.password.change' THEN 3
  WHEN 'email.notification' THEN 3 WHEN 'email.notification.backlog' THEN 4 WHEN 'email.notification.prepare' THEN 2 WHEN 'email.send.notification' THEN 3
  WHEN 'email.transactional' THEN 4 WHEN 'email.send.transactional' THEN 2
  WHEN 'email.ticket_resend' THEN 4 WHEN 'email.send.ticket_resend' THEN 4
  WHEN 'email.send.ordinary' THEN 2 WHEN 'email.send.auth' THEN 2 WHEN 'email.send.commitment' THEN 2
  WHEN 'buyer_email.preview' THEN 2 WHEN 'buyer_email.test' THEN 3 WHEN 'buyer_email.notice' THEN 4
  ELSE -1 END;
$$;

-- SOURCE: buyer_email/commands.sql
CREATE OR REPLACE FUNCTION public.buyer_email_counts_internal(p_batch uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH states AS (
  SELECT CASE public.email_reporting_state(m)
   WHEN 'delivery' THEN 'delivered'
   WHEN 'bounce' THEN 'undeliverable' WHEN 'complaint' THEN 'undeliverable'
   WHEN 'accepted' THEN 'accepted' WHEN 'delay' THEN 'accepted'
   WHEN 'dead' THEN 'failed' WHEN 'reject' THEN 'failed' WHEN 'rendering_failure' THEN 'failed'
   WHEN 'unknown' THEN 'unknown'
   WHEN 'cancelled' THEN 'skipped' WHEN 'expired' THEN 'skipped' WHEN 'suppressed' THEN 'skipped'
   ELSE 'waiting' END kind
  FROM public.email_messages m WHERE m.buyer_email_batch_id=p_batch
 ), grouped AS (SELECT kind,count(*) n FROM states GROUP BY kind)
 SELECT coalesce(jsonb_object_agg(kind,n),'{}') FROM grouped;
$$;
REVOKE ALL ON FUNCTION public.buyer_email_counts_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.buyer_email_summary_internal(b public.buyer_email_batches)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',b.id,'kind',b.kind,'total',b.total,'createdAt',b.created_at,
  'counts',coalesce(b.archived_counts,public.buyer_email_counts_internal(b.id)));
$$;
REVOKE ALL ON FUNCTION public.buyer_email_summary_internal(public.buyer_email_batches) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.buyer_email_command(p_actor uuid,p_occasion bigint,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o public.occasions; identity jsonb; v_render_context jsonb; v_render_hash text; rev bigint; activation_generation uuid; preview public.buyer_email_previews;
 b public.buyer_email_batches; cursor_row public.buyer_email_batches; receipt public.buyer_email_requests;
 audience jsonb; recipients jsonb; queued jsonb; item jsonb; message uuid;
 excluded_input jsonb:=coalesce(p_input->'excludedRecipientIds','[]');
 excluded_ids text[]:='{}'; selected_hash text;
 request uuid:=(p_input->>'requestId')::uuid; preview_id uuid:=(p_input->>'previewId')::uuid;
 draft_hash text:=p_input->>'contentHash'; input_hash text; address text; total integer;
 scopes jsonb; batch_kind text; cap public.email_capacity; used bigint;
BEGIN
 PERFORM public.require_service_role();
 -- Denied actors must not take locks on another tenant's resources.
 IF public.buyer_email_authority_internal(p_actor,p_occasion) IS NULL THEN
  RAISE SQLSTATE 'PT403' USING MESSAGE='buyer_email_forbidden';
 END IF;
 IF p_action IN ('send','test') THEN
  -- Same ordering for all writers. Separate request and occasion identities
  -- protect both cross-event request conflicts and multi-panel confirmations.
  PERFORM pg_advisory_xact_lock(hashtextextended('buyer-email:request:'||p_actor||':'||request,0));
  PERFORM pg_advisory_xact_lock(hashtextextended('buyer-email:occasion:'||p_occasion,0));
 END IF;
 o:=public.lock_buyer_email_authority_internal(p_actor,p_occasion);
 identity:=public.buyer_email_authority_internal(p_actor,p_occasion);
 IF identity IS NULL THEN RAISE SQLSTATE 'PT403' USING MESSAGE='buyer_email_forbidden'; END IF;
 rev:=(identity->>'revision')::bigint;
 activation_generation:=(identity->>'generation')::uuid;
 scopes:=jsonb_build_object('actor',p_actor,'unit',o.unit,'organization',o.organization,'global','all');

 IF p_action IN ('history','status') THEN
  IF p_action='status' THEN
   SELECT * INTO b FROM public.buyer_email_batches z WHERE z.occasion=o.id AND z.organization=o.organization
    AND z.unit_id=o.unit AND (z.kind='notice' OR z.actor=p_actor) AND z.created_at>now()-interval '90 days'
    AND (z.id=(p_input->>'batchId')::uuid OR (request IS NOT NULL AND z.id=(
     SELECT r.batch_id FROM public.buyer_email_requests r
      WHERE r.actor=p_actor AND r.request_id=request AND r.occasion=o.id)));
   IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='buyer_email_not_found'; END IF;
   RETURN public.buyer_email_summary_internal(b);
  END IF;
  IF p_input ? 'before' THEN
   SELECT * INTO cursor_row FROM public.buyer_email_batches
   WHERE id=(p_input->>'before')::uuid AND occasion=o.id AND organization=o.organization AND unit_id=o.unit
    AND (kind='notice' OR actor=p_actor);
   IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='buyer_email_not_found'; END IF;
  END IF;
  RETURN (SELECT jsonb_build_object('batches',coalesce(jsonb_agg(public.buyer_email_summary_internal(z)
   ORDER BY z.created_at DESC,z.id DESC),'[]')) FROM (
    SELECT * FROM public.buyer_email_batches z WHERE z.occasion=o.id AND z.organization=o.organization
     AND z.unit_id=o.unit AND (z.kind='notice' OR z.actor=p_actor)
     AND z.created_at>now()-interval '90 days'
     AND (cursor_row.id IS NULL OR (z.created_at,z.id)<(cursor_row.created_at,cursor_row.id))
    ORDER BY z.created_at DESC,z.id DESC LIMIT 20
   ) z);
 END IF;

 -- A notice covers the event across forms, so use the organizer's shared tone.
 SELECT jsonb_build_object('title',coalesce(o.title,''),
    'locale',coalesce(o.data->>'language',org.data->>'DEFAULT_LANGUAGE','cs'),
    'tone',public.resolve_communication_tone(u.data->>'communication_tone'),
    'wrapperHtml',banner.state->>'wrapperHtml','bannerUrl',nullif(banner.state->>'effectiveUrl',''))
 INTO v_render_context FROM public.units u JOIN public.organizations org ON org.id=u.organization
 CROSS JOIN LATERAL (SELECT public.get_email_banner_state_internal(
  jsonb_build_object('organization',o.organization,'unit',o.unit,'occasion',o.id)) state OFFSET 0) banner
 WHERE u.id=o.unit;
 v_render_hash:=encode(extensions.digest(v_render_context::text,'sha256'),'hex');
 IF p_action NOT IN ('preview','send','test') OR draft_hash IS NULL OR draft_hash !~ '^[a-f0-9]{64}$' THEN
  RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input';
 END IF;
 IF p_action='send' THEN
  IF jsonb_typeof(excluded_input)<>'array' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input';
  END IF;
  IF jsonb_array_length(excluded_input)>500 OR EXISTS (
   SELECT 1 FROM jsonb_array_elements(excluded_input) entry
   WHERE jsonb_typeof(entry)<>'string' OR entry#>>'{}' !~ '^[a-f0-9]{64}$'
  ) THEN RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input'; END IF;
  SELECT coalesce(array_agg(DISTINCT value ORDER BY value),'{}')
  INTO excluded_ids FROM jsonb_array_elements_text(excluded_input);
  IF cardinality(excluded_ids)<>jsonb_array_length(excluded_input) THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input';
  END IF;
 END IF;
 IF p_action IN ('send','test') THEN
  IF request IS NULL OR jsonb_typeof(p_input->'content') IS DISTINCT FROM 'object' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input';
  END IF;
  input_hash:=encode(extensions.digest(jsonb_build_array(p_action,o.id,preview_id,draft_hash,p_input->'confirmedCount',p_input->'operational',excluded_ids)::text,'sha256'),'hex');
  SELECT * INTO receipt FROM public.buyer_email_requests WHERE actor=p_actor AND request_id=request;
  IF FOUND THEN
   IF receipt.input_hash<>input_hash THEN RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_request_conflict'; END IF;
   SELECT * INTO STRICT b FROM public.buyer_email_batches WHERE id=receipt.batch_id;
   IF b.unit_id<>o.unit OR b.organization<>o.organization OR b.revision<>rev OR b.generation<>activation_generation THEN
    RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_preview_changed';
   END IF;
   RETURN public.buyer_email_summary_internal(b);
  END IF;
 END IF;

 IF p_action='preview' THEN
  PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('buyer_email.preview',o.unit,o.organization),scopes);
 ELSIF p_action='send' THEN
  IF preview_id IS NULL OR p_input->'operational' IS DISTINCT FROM 'true'::jsonb
    OR jsonb_typeof(p_input->'confirmedCount') IS DISTINCT FROM 'number' THEN
   RAISE SQLSTATE 'PT400' USING MESSAGE='buyer_email_invalid_input';
  END IF;
  SELECT * INTO preview FROM public.buyer_email_previews
    WHERE id=preview_id AND occasion=o.id AND actor=p_actor FOR UPDATE;
  IF NOT FOUND THEN RAISE SQLSTATE 'PT404' USING MESSAGE='buyer_email_preview_not_found'; END IF;
  IF preview.unit_id<>o.unit OR preview.organization<>o.organization
   OR preview.revision<>rev OR preview.generation<>activation_generation OR preview.render_context_hash<>v_render_hash OR preview.expires_at<=clock_timestamp() OR preview.content_hash<>draft_hash THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_preview_changed';
  END IF;
 END IF;

 IF p_action='test' THEN
  address:=public.buyer_email_test_address_internal(p_actor,o.organization);
  IF address IS NULL OR EXISTS(SELECT 1 FROM public.email_suppressions s WHERE s.recipient=lower(address)) THEN
   RAISE SQLSTATE 'PT403' USING MESSAGE='buyer_email_test_unavailable';
  END IF;
  total:=1;
  recipients:=jsonb_build_array(jsonb_build_object('key',public.abuse_recipient_key_v1(address),'address',address,'orders','[]'::jsonb));
  selected_hash:=public.abuse_recipient_key_v1(address);
  batch_kind:='test';
 ELSE
  audience:=public.buyer_email_audience_internal(o.id);
  total:=(audience->>'recipients')::integer;
  IF (audience->>'overflow')::boolean OR total>500 THEN
   IF p_action='preview' THEN
    -- Keep preview work charged when the bounded audience scan rejects it.
    RETURN jsonb_build_object('error','buyer_email_audience_limit');
   END IF;
   RAISE SQLSTATE 'PT429' USING MESSAGE='buyer_email_audience_limit';
  END IF;
  IF p_action='preview' THEN
   INSERT INTO public.buyer_email_previews(occasion,unit_id,organization,actor,revision,generation,content_hash,audience_hash,render_context_hash)
   VALUES(o.id,o.unit,o.organization,p_actor,rev,activation_generation,draft_hash,audience->>'hash',v_render_hash) RETURNING * INTO preview;
   RETURN (audience-'audience'-'hash'-'overflow')||jsonb_build_object('previewId',preview.id,'expiresAt',preview.expires_at,
    'testAvailable',public.buyer_email_test_address_internal(p_actor,o.organization) IS NOT NULL,
    'replyTo',identity->>'contactEmail',
    'recipientList',(SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',encode(extensions.digest(preview.id::text||':'||(r.value->>'key'),'sha256'),'hex'),
      'address',r.value->>'address') ORDER BY lower(r.value->>'address')),'[]')
     FROM jsonb_array_elements(audience->'audience') r))||v_render_context;
  END IF;
  IF preview.audience_hash IS DISTINCT FROM audience->>'hash' THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_audience_changed';
  END IF;

  -- Exclusion handles belong to this preview. Orders and addresses come from
  -- the current server snapshot, which must still match the original preview.
  SELECT coalesce(jsonb_agg(r.value ORDER BY r.ordinality),'[]'),
   encode(extensions.digest(coalesce(jsonb_agg(r.value->'facts' ORDER BY r.ordinality),'[]')::text,'sha256'),'hex')
  INTO recipients,selected_hash
  FROM jsonb_array_elements(audience->'audience') WITH ORDINALITY r
  WHERE NOT encode(extensions.digest(preview.id::text||':'||(r.value->>'key'),'sha256'),'hex')=ANY(excluded_ids);
  IF total-jsonb_array_length(recipients)<>cardinality(excluded_ids) THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_audience_changed';
  END IF;
  total:=jsonb_array_length(recipients);
  IF total=0 OR total IS DISTINCT FROM (p_input->>'confirmedCount')::integer THEN
   RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_audience_changed';
  END IF;
  SELECT * INTO b FROM public.buyer_email_batches z WHERE z.occasion=o.id AND z.unit_id=o.unit AND z.organization=o.organization
   AND z.kind='notice' AND z.revision=rev AND z.generation=activation_generation AND z.content_hash=draft_hash AND z.audience_hash=selected_hash AND z.render_context_hash=v_render_hash
   AND (preview.batch_id IS NULL OR z.id=preview.batch_id)
   AND z.created_at>clock_timestamp()-interval '10 minutes' ORDER BY z.created_at DESC LIMIT 1;
  IF FOUND THEN
   INSERT INTO public.buyer_email_requests VALUES(p_actor,request,o.id,input_hash,b.id);
   UPDATE public.buyer_email_previews SET batch_id=b.id WHERE id=preview.id;
   RETURN public.buyer_email_summary_internal(b);
  END IF;
  IF preview.batch_id IS NOT NULL THEN RAISE SQLSTATE 'PT409' USING MESSAGE='buyer_email_preview_used'; END IF;
  IF (SELECT count(*) FROM public.buyer_email_batches z WHERE z.occasion=o.id AND z.kind='notice'
     AND z.created_at>now()-interval '24 hours')>=2 OR EXISTS (
   SELECT 1 FROM public.buyer_email_batches z JOIN public.email_messages m ON m.buyer_email_batch_id=z.id
   WHERE z.occasion=o.id AND z.kind='notice' AND z.expires_at>now()
    AND m.workflow_state IN ('blocked','pending','preparing','sending','retry_wait','unknown')
  ) THEN RAISE SQLSTATE 'PT429' USING MESSAGE='buyer_email_event_budget'; END IF;
  batch_kind:='notice';
 END IF;

 PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('buyer_email.'||batch_kind,o.unit,o.organization),scopes);
 PERFORM pg_advisory_xact_lock(hashtextextended('buyer-email:capacity',0));
 SELECT * INTO STRICT cap FROM public.email_capacity;
 SELECT count(*) INTO used FROM public.email_attempts WHERE began_at>now()-interval '24 hours'
  AND (began_at>cap.quota_at OR state IN ('sending','unknown')) AND state IN ('sending','accepted','unknown');
 IF cap.quota_at IS NULL OR cap.quota_at<now()-interval '15 minutes' OR cap.daily_quota IS NULL
  OR (cap.shared_account AND cap.allocated_daily IS NULL)
  OR cap.provider_sent_24h+used+total+(SELECT count(*) FROM public.email_messages
    WHERE message_kind='buyer_notice' AND workflow_state IN ('pending','retry_wait','preparing','blocked') AND expires_at>now())
     > public.buyer_email_daily_ceiling_internal(cap)
 THEN RAISE SQLSTATE 'PT429' USING MESSAGE='buyer_email_capacity'; END IF;
 INSERT INTO public.buyer_email_batches(occasion,unit_id,organization,actor,revision,generation,kind,content_hash,audience_hash,content,render_context,render_context_hash,total)
 VALUES(o.id,o.unit,o.organization,p_actor,rev,activation_generation,batch_kind,draft_hash,selected_hash,p_input->'content',v_render_context,v_render_hash,total)
 RETURNING * INTO b;
 FOR item IN SELECT value FROM jsonb_array_elements(recipients) LOOP
  queued:=public.enqueue_email('buyer_notice',jsonb_build_object('organization',o.organization,'occasion',o.id,
   'unit',o.unit,'actor_id',p_actor,'buyer_email_batch_id',b.id),item->>'address','{}',
   b.id||':'||(item->>'key'),'BUYER_NOTICE',now(),b.expires_at);
  message:=(queued->>'message_id')::uuid;
  INSERT INTO public.buyer_email_sources(message_id,order_id)
   SELECT message,value::bigint FROM jsonb_array_elements_text(item->'orders');
 END LOOP;
 INSERT INTO public.buyer_email_requests VALUES(p_actor,request,o.id,input_hash,b.id);
 IF preview_id IS NOT NULL THEN UPDATE public.buyer_email_previews SET batch_id=b.id WHERE id=preview.id; END IF;
 RETURN public.buyer_email_summary_internal(b);
END $$;
REVOKE ALL ON FUNCTION public.buyer_email_command(uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.buyer_email_command(uuid,bigint,text,jsonb) TO service_role;

-- SOURCE: buyer_email/delivery.sql
CREATE OR REPLACE FUNCTION public.buyer_email_intent_valid_internal(m public.email_messages,p_at timestamptz)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT coalesce((
  SELECT b.content IS NOT NULL AND b.expires_at>p_at
   AND b.organization=m.organization AND b.occasion=m.occasion AND b.unit_id=m.unit
   AND (identity.value->>'unitId')::bigint=b.unit_id
   AND (identity.value->>'revision')::bigint=b.revision
   AND (identity.value->>'generation')::uuid=b.generation
   AND CASE b.kind WHEN 'test' THEN
     public.buyer_email_test_address_internal(b.actor,b.organization)=m.recipient
    ELSE EXISTS(
      SELECT 1 FROM public.buyer_email_sources s JOIN eshop.orders o ON o.id=s.order_id
      WHERE s.message_id=m.message_id AND o.occasion=b.occasion
       AND lower(btrim(o.data->>'email'))=lower(m.recipient)
       AND public.email_address_is_valid(btrim(o.data->>'email'))
       AND public.buyer_email_order_eligible_internal(o,p_at))
    END
   FROM public.buyer_email_batches b
   CROSS JOIN LATERAL (SELECT public.buyer_email_authority_internal(b.actor,b.occasion) value OFFSET 0) identity
   WHERE b.id=m.buyer_email_batch_id
 ),false);
$$;
REVOKE ALL ON FUNCTION public.buyer_email_intent_valid_internal(public.email_messages,timestamptz) FROM PUBLIC,anon,authenticated,service_role;

-- Fence authority before capacity. Then use the existing capacity → order
-- order shared by send permits and email post-actions.
CREATE OR REPLACE FUNCTION public.try_lock_buyer_email_intent_internal(m public.email_messages)
RETURNS boolean LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE b public.buyer_email_batches;
BEGIN
 SELECT * INTO b FROM public.buyer_email_batches WHERE id=m.buyer_email_batch_id;
 IF NOT FOUND THEN RETURN true; END IF;
 PERFORM public.lock_buyer_email_authority_internal(b.actor,b.occasion);
 IF b.kind='test' THEN
  -- Unlink and account deletion may lock proof rows in different orders.
  PERFORM 1 FROM public.external_login_identities
   WHERE user_id=b.actor AND organization=b.organization ORDER BY subject FOR SHARE NOWAIT;
  PERFORM 1 FROM public.external_login_attempts
   WHERE target_user=b.actor AND organization=b.organization AND status='consumed' ORDER BY id FOR SHARE NOWAIT;
  PERFORM 1 FROM auth.users WHERE id=b.actor FOR SHARE NOWAIT;
 ELSE
  PERFORM public.payment_policy_fence_internal(b.organization);
  PERFORM 1 FROM public.email_capacity FOR UPDATE;
  PERFORM 1 FROM public.buyer_email_sources s JOIN eshop.orders o ON o.id=s.order_id
    WHERE s.message_id=m.message_id AND o.occasion=b.occasion ORDER BY o.id FOR SHARE OF o NOWAIT;
  PERFORM 1 FROM eshop.payment_info p WHERE p.id IN (
   SELECT o.payment_info FROM public.buyer_email_sources s JOIN eshop.orders o ON o.id=s.order_id
   WHERE s.message_id=m.message_id AND o.occasion=b.occasion)
   ORDER BY p.id FOR SHARE NOWAIT;
 END IF;
 RETURN true;
EXCEPTION WHEN lock_not_available THEN
 -- Release the capacity lock along with the unsuccessful row locks. A
 -- contested buyer order must leave the queue available for essential mail.
 RETURN false;
END $$;
REVOKE ALL ON FUNCTION public.try_lock_buyer_email_intent_internal(public.email_messages) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_buyer_email_render_context(p_message uuid,p_token uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE m public.email_messages;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message AND lease_token=p_token
  AND message_kind='buyer_notice' AND workflow_state='preparing' AND lease_until>now();
 IF NOT FOUND OR NOT public.buyer_email_intent_valid_internal(m,clock_timestamp()) THEN RETURN NULL; END IF;
 RETURN (SELECT b.render_context||jsonb_build_object('content',b.content,'test',b.kind='test',
   'replyTo',public.get_verified_unit_identity_internal(b.unit_id)->>'contactEmail')
  FROM public.buyer_email_batches b WHERE b.id=m.buyer_email_batch_id);
END $$;
REVOKE ALL ON FUNCTION public.get_buyer_email_render_context(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_buyer_email_render_context(uuid,uuid) TO service_role;

-- SOURCE: buyer_email/maintenance.sql
CREATE OR REPLACE FUNCTION public.maintain_buyer_email_internal()
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
BEGIN
 UPDATE public.email_messages SET prepared=NULL,prepared_hash=NULL,prepared_at=NULL
 WHERE buyer_email_batch_id IS NOT NULL AND prepared IS NOT NULL
  AND workflow_state IN ('accepted','dead','cancelled','suppressed','expired','unknown');

 -- Redact resolved messages independently of unresolved siblings. Their
 -- state and provider correlation remain available for the batch aggregate.
 UPDATE public.email_messages m SET recipient=NULL,prepared=NULL,data='{}'
 FROM public.buyer_email_batches b WHERE b.id=m.buyer_email_batch_id AND b.expires_at<now()-interval '30 days'
  AND m.workflow_state NOT IN ('sending','unknown') AND m.recipient IS NOT NULL;
 UPDATE public.email_delivery_events e SET recipient=''
 FROM public.email_messages m JOIN public.buyer_email_batches b ON b.id=m.buyer_email_batch_id
 WHERE e.message_id=m.message_id AND e.recipient<>'' AND b.expires_at<now()-interval '30 days'
  AND m.workflow_state NOT IN ('sending','unknown');
 DELETE FROM public.buyer_email_sources s USING public.email_messages m,public.buyer_email_batches b
 WHERE s.message_id=m.message_id AND m.buyer_email_batch_id=b.id AND b.expires_at<now()-interval '30 days'
  AND m.workflow_state NOT IN ('sending','unknown');

 UPDATE public.buyer_email_batches b SET content=NULL,render_context=NULL
 WHERE content IS NOT NULL AND (expires_at<now() OR NOT EXISTS(
   SELECT 1 FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id
     AND m.workflow_state IN ('blocked','pending','preparing','sending','retry_wait','unknown')));

 UPDATE public.buyer_email_batches b SET archived_counts=public.buyer_email_counts_internal(b.id)
 WHERE expires_at<now()-interval '30 days' AND archived_counts IS NULL AND NOT EXISTS(
  SELECT 1 FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id
   AND m.workflow_state IN ('sending','unknown'));
 UPDATE public.email_messages m SET buyer_email_batch_id=NULL
 FROM public.buyer_email_batches b WHERE b.id=m.buyer_email_batch_id AND b.archived_counts IS NOT NULL AND b.created_at<now()-interval '90 days';
 DELETE FROM public.buyer_email_previews WHERE expires_at<now();
 DELETE FROM public.buyer_email_batches b WHERE created_at<now()-interval '90 days'
  AND NOT EXISTS(SELECT 1 FROM public.email_messages m WHERE m.buyer_email_batch_id=b.id);
END $$;
REVOKE ALL ON FUNCTION public.maintain_buyer_email_internal() FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.delete_buyer_email_occasion_internal(p_occasion bigint)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
BEGIN
 UPDATE public.email_attempts a SET state='cancelled',finished_at=now(),error_code='occasion_deleted'
 FROM public.email_messages m WHERE a.message_id=m.message_id AND m.message_kind='buyer_notice'
  AND m.occasion=p_occasion AND a.state='preparing';
 UPDATE public.email_messages SET
  workflow_state=CASE WHEN workflow_state IN ('blocked','pending','retry_wait','preparing') THEN 'cancelled' ELSE workflow_state END,
  recipient=CASE WHEN workflow_state IN ('sending','unknown') THEN recipient END,
  prepared=NULL,prepared_hash=NULL,occasion=NULL,unit=NULL
 WHERE occasion=p_occasion AND message_kind='buyer_notice';
 UPDATE public.buyer_email_batches SET content=NULL,render_context=NULL,expires_at=least(expires_at,now()) WHERE occasion=p_occasion;
 DELETE FROM public.buyer_email_previews WHERE occasion=p_occasion;
 DELETE FROM public.buyer_email_requests WHERE occasion=p_occasion;
END $$;
REVOKE ALL ON FUNCTION public.delete_buyer_email_occasion_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.enqueue_email(p_kind text,p_context jsonb,p_recipient text,p_data jsonb,p_dedupe text,
 p_code text DEFAULT '',p_not_before timestamptz DEFAULT now(),p_expires timestamptz DEFAULT NULL,
 p_order bigint DEFAULT NULL,p_version bigint DEFAULT NULL,p_post_action jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_hash text; v_tracking_policy text; v_row public.email_messages; v_org bigint:=(p_context->>'organization')::bigint; v_occ bigint:=(p_context->>'occasion')::bigint; v_unit bigint:=(p_context->>'unit')::bigint;
BEGIN
 IF p_code='BANK_SYNC_WARNING' THEN RAISE EXCEPTION 'bank_warning_producer_retired'; END IF;
 p_recipient:=public.normalize_order_email_contact(p_recipient);
 PERFORM public.check_occasion_writable(v_occ);
 IF current_user NOT IN ('postgres','service_role') THEN PERFORM public.require_service_role(); END IF;
 IF (v_org IS NULL AND p_kind<>'admin_notification_digest') OR p_kind NOT IN ('buyer_notice','admin_notification_digest','order_confirmation','order_payment_notice','order_tickets','order_reminder','order_update','order_storno','custom','registration','sign_in','reset_password','app_links','deletion_confirm','deletion_complete','google_mailbox','gotrue','waitlist_confirmation','waitlist_offer','sale_opening_opened')
 OR p_dedupe IS NULL OR length(p_dedupe)>512 OR (p_recipient IS NOT NULL AND (length(p_recipient)>320 OR position('@' in p_recipient)=0)) THEN RAISE EXCEPTION 'invalid_email_intent'; END IF;
 IF (v_org IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.organizations WHERE id=v_org)) OR
 (v_occ IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.occasions WHERE id=v_occ AND organization=v_org AND (NOT p_context ? 'unit' OR unit IS NOT DISTINCT FROM v_unit))) THEN RAISE EXCEPTION 'email_scope_mismatch'; END IF;
 IF p_kind='admin_notification_digest' THEN
  IF v_org IS NOT NULL OR v_occ IS NOT NULL OR v_unit IS NOT NULL OR p_order IS NOT NULL OR
   p_recipient IS DISTINCT FROM public.get_user_delivery_email((p_context->>'recipient_user')::uuid) OR
   NOT EXISTS(SELECT 1 FROM public.notification_center_email_dispatches d
    WHERE d.id=(p_data->>'dispatchId')::uuid AND d.recipient=(p_context->>'recipient_user')::uuid AND d.state IN ('collecting','queued')) THEN
   RAISE EXCEPTION 'email_recipient_scope_mismatch';
  END IF;
 END IF;
 IF p_kind='buyer_notice' THEN
  IF p_order IS NOT NULL OR p_context ? 'recipient_user' OR p_data IS DISTINCT FROM '{}'::jsonb
   OR NOT EXISTS(SELECT 1 FROM public.buyer_email_batches b
    WHERE b.id=(p_context->>'buyer_email_batch_id')::uuid AND b.occasion=v_occ
     AND b.organization=v_org AND b.unit_id=v_unit AND b.expires_at=p_expires
     AND b.actor=(p_context->>'actor_id')::uuid AND p_recipient IS NOT NULL
     AND p_dedupe=b.id||':'||public.abuse_recipient_key_v1(p_recipient))
  THEN RAISE EXCEPTION 'email_recipient_scope_mismatch'; END IF;
 END IF;
 IF p_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND occasion=v_occ) THEN RAISE EXCEPTION 'email_order_scope_mismatch'; END IF;
 IF v_occ IS NOT NULL THEN SELECT unit INTO v_unit FROM public.occasions WHERE id=v_occ; END IF;
 IF p_order IS NOT NULL AND p_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice') THEN
  p_data:=coalesce(p_data,'{}')||jsonb_build_object('collectionAction',public.payment_collection_action_internal(p_order));
 END IF;
 IF p_order IS NOT NULL AND p_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN
  p_data:=coalesce(p_data,'{}')||jsonb_build_object('paymentTemplateEpoch',coalesce((SELECT revision FROM eshop.payment_template_epochs WHERE occasion_id=v_occ),0));
 END IF;
 -- Snapshot the tenant default only for new unlocalized domain intents. Existing
 -- messages, explicit locales and prepared/encrypted Auth content are untouched.
 IF NOT coalesce(p_data,'{}'::jsonb) ? 'lang' AND
    (p_kind LIKE 'order_%' OR p_kind IN ('waitlist_confirmation','waitlist_offer','sale_opening_opened')) AND
    (SELECT data->>'DEFAULT_LANGUAGE' FROM public.organizations WHERE id=v_org)='en' THEN
   p_data:=coalesce(p_data,'{}'::jsonb)||'{"lang":"en"}'::jsonb;
 END IF;
 -- Waitlist links grant access to the order or offer and must never be click-tracked.
 v_tracking_policy:=CASE
  WHEN p_kind IN ('waitlist_confirmation','waitlist_offer') THEN 'open'
  WHEN p_kind LIKE 'order_%' OR p_kind IN ('app_links','custom') THEN
   CASE WHEN p_context->>'tracking_policy'='engagement' THEN 'engagement' ELSE 'open' END
  ELSE 'disabled'
 END;
 v_hash:=encode(extensions.digest(jsonb_build_object('context',p_context-'tracking_policy','recipient',p_recipient,'data',CASE WHEN p_order IS NOT NULL AND p_kind IN ('order_confirmation','order_update','order_reminder','order_payment_notice','order_storno','order_tickets') THEN p_data-'requested_by'-'collectionAction'-'paymentTemplateEpoch'-'systemOrderDelivery' ELSE p_data-'requested_by' END,'code',p_code,'version',p_version,'post',p_post_action)::text,'sha256'),'hex');
 IF p_kind='admin_notification_digest' THEN
 INSERT INTO public.email_messages(target_time,code,data,organization,occasion,unit,message_kind,dedupe_key,input_hash,recipient,recipient_user,order_id,source_version,expires_at,producer_actor,priority,workflow_state,post_action,tracking_policy,notification_dispatch_id)
 VALUES(p_not_before,p_code,p_data,v_org,v_occ,v_unit,p_kind,p_dedupe,v_hash,p_recipient,(p_context->>'recipient_user')::uuid,p_order,p_version,p_expires,coalesce((p_context->>'actor_id')::uuid,auth.uid()),
 CASE WHEN p_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue') THEN 0 WHEN p_kind='order_confirmation' THEN 10 ELSE 50 END,
 CASE WHEN p_not_before='infinity' THEN 'blocked' ELSE 'pending' END,p_post_action,v_tracking_policy,CASE WHEN p_kind='admin_notification_digest' THEN (p_data->>'dispatchId')::uuid END)
 ON CONFLICT(recipient_user,message_kind,dedupe_key) WHERE message_kind='admin_notification_digest' DO NOTHING RETURNING * INTO v_row;
 ELSE
 INSERT INTO public.email_messages(target_time,code,data,organization,occasion,unit,message_kind,dedupe_key,input_hash,recipient,recipient_user,order_id,source_version,expires_at,producer_actor,priority,workflow_state,post_action,tracking_policy,notification_dispatch_id,buyer_email_batch_id)
 VALUES(p_not_before,p_code,p_data,v_org,v_occ,v_unit,p_kind,p_dedupe,v_hash,p_recipient,(p_context->>'recipient_user')::uuid,p_order,p_version,p_expires,coalesce((p_context->>'actor_id')::uuid,auth.uid()),
 CASE WHEN p_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue') THEN 0 WHEN p_kind='order_confirmation' THEN 10 WHEN p_kind='buyer_notice' THEN 90 ELSE 50 END,
 CASE WHEN p_not_before='infinity' THEN 'blocked' ELSE 'pending' END,p_post_action,v_tracking_policy,CASE WHEN p_kind='admin_notification_digest' THEN (p_data->>'dispatchId')::uuid END,CASE WHEN p_kind='buyer_notice' THEN (p_context->>'buyer_email_batch_id')::uuid END)
 ON CONFLICT(organization,message_kind,dedupe_key) DO NOTHING RETURNING * INTO v_row;
 END IF;
 IF v_row.id IS NULL THEN
  SELECT * INTO v_row FROM public.email_messages WHERE (organization=v_org OR (p_kind='admin_notification_digest' AND recipient_user=(p_context->>'recipient_user')::uuid)) AND message_kind=p_kind AND dedupe_key=p_dedupe;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'email_active_notification_conflict'; END IF;
  IF v_row.input_hash<>v_hash THEN RAISE EXCEPTION 'email_dedupe_conflict'; END IF;
  RETURN jsonb_build_object('message_id',v_row.message_id,'state',v_row.workflow_state,'replayed',true);
 END IF;
 PERFORM public.admit_email_intent_v1(v_row.id);
 PERFORM public.notification_center_email_internal(v_row.message_id);
 IF p_not_before<=now() THEN PERFORM public.wake_email_worker(); END IF;
 RETURN jsonb_build_object('message_id',v_row.message_id,'state',v_row.workflow_state,'replayed',false);
END $$;
CREATE OR REPLACE FUNCTION public.email_intent_valid(p_message public.email_messages) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_order eshop.orders; v_pi eshop.payment_info; v_occ public.occasions; v_form public.forms; v_feature jsonb; v_deposit jsonb; v_template_epoch bigint; template_audit jsonb; bank_enabled boolean;
BEGIN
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
 IF p_message.message_kind='order_storno' THEN RETURN true; END IF;
 IF v_order.state IN ('storno','expired','preparing_payment') THEN RETURN false; END IF;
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
   RETURN v_order.state IN ('paid','sent') AND v_pi.deposit_amount IS NOT NULL AND coalesce(v_pi.paid,0)-coalesce(v_pi.returned,0)<v_pi.amount
    AND (v_deposit->>'is_enabled')::boolean IS TRUE AND v_deposit->>'deposit_deadline' IS DISTINCT FROM 'on_site';
  END IF;
  RETURN v_order.state='ordered' AND v_pi.deadline IS NOT NULL AND coalesce((v_pi.data->>'current_version_reminded')::boolean,false)=false;
 END IF;
 RETURN true;
END $$;
CREATE OR REPLACE FUNCTION public.claim_email() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_row public.email_messages; v_cap public.email_capacity; v_attempt uuid; v_token uuid:=extensions.gen_random_uuid(); v_wait integer;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO v_cap FROM public.email_capacity FOR UPDATE;
 PERFORM public.recover_email_leases();
 UPDATE public.email_capacity SET heartbeat_at=now() WHERE singleton;
 IF v_cap.paused OR v_cap.quota_at IS NULL OR v_cap.quota_at<now()-interval '15 minutes' OR v_cap.circuit_until>now()
  OR (SELECT count(*) FROM public.email_messages WHERE workflow_state='preparing' AND lease_until>now())>=v_cap.max_preparing THEN RETURN NULL; END IF;
 SELECT (x->>'base_limit')::integer INTO v_wait FROM jsonb_array_elements(public.abuse_effective_rules_v1('email.dispatch',NULL,NULL)->'rules') x;
 IF v_wait IS NULL THEN RAISE configuration_limit_exceeded USING MESSAGE='abuse_policy_missing'; END IF;
 SELECT * INTO v_row FROM public.email_messages m
 WHERE workflow_state IN ('pending','retry_wait') AND target_time<=now()
 AND (m.prepared IS NOT NULL OR m.message_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue','order_confirmation')
  OR (SELECT count(*) FROM public.email_messages heavy WHERE heavy.workflow_state='preparing' AND heavy.lease_until>now() AND heavy.prepared IS NULL
   AND heavy.message_kind NOT IN ('registration','sign_in','reset_password','google_mailbox','gotrue','order_confirmation'))<greatest(1,v_cap.max_preparing-1))
 AND (m.message_kind<>'buyer_notice' OR NOT EXISTS(
  SELECT 1 FROM public.email_messages bulk WHERE bulk.message_kind='buyer_notice'
   AND bulk.workflow_state='preparing' AND bulk.lease_until>now()))
 AND NOT EXISTS(SELECT 1 FROM public.email_messages prior WHERE prior.order_id=m.order_id AND prior.message_kind='order_confirmation'
  AND m.message_kind<>'order_confirmation' AND prior.workflow_state NOT IN ('accepted','cancelled','expired'))
 ORDER BY CASE WHEN m.message_kind='buyer_notice' THEN 90 WHEN m.message_kind='admin_notification_digest' THEN 80 WHEN m.created_at<=now()-make_interval(secs=>v_wait) THEN 0 ELSE priority END,
 (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.organization=m.organization AND served.last_claimed_at IS NOT NULL) NULLS FIRST,
 CASE WHEN m.unit IS NULL THEN (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.organization=m.organization AND served.unit IS NULL AND served.last_claimed_at IS NOT NULL)
 ELSE (SELECT max(served.last_claimed_at) FROM public.email_messages served WHERE served.unit=m.unit AND served.last_claimed_at IS NOT NULL) END NULLS FIRST,target_time,id FOR UPDATE SKIP LOCKED LIMIT 1;
 IF v_row.id IS NULL THEN RETURN NULL; END IF;
 IF NOT public.email_intent_valid(v_row) THEN
  UPDATE public.email_messages SET workflow_state=CASE WHEN expires_at<=now() THEN 'expired' ELSE 'cancelled' END,last_error=CASE WHEN v_row.message_kind='admin_notification_digest' AND v_row.recipient IS DISTINCT FROM public.get_user_delivery_email(v_row.recipient_user) THEN 'destination_changed' ELSE 'intent_invalid' END WHERE id=v_row.id;
  RETURN jsonb_build_object('skipped',true);
 END IF;
 IF v_row.message_kind='admin_notification_digest' AND v_row.prepared IS NULL THEN
  PERFORM public.abuse_charge_v1(public.abuse_effective_rules_v1('email.notification.prepare',NULL,NULL),
   jsonb_build_object('global','all','recipient',v_row.recipient_user::text));
 END IF;
 UPDATE public.email_messages SET workflow_state='preparing',last_claimed_at=now(),lease_token=v_token,lease_until=now()+interval '90 seconds' WHERE id=v_row.id RETURNING * INTO v_row;
 INSERT INTO public.email_attempts(message_id,lease_token,state) VALUES(v_row.message_id,v_token,'preparing') RETURNING attempt_id INTO v_attempt;
 RETURN to_jsonb(v_row)||jsonb_build_object('attempt_id',v_attempt);
END $$;
CREATE OR REPLACE FUNCTION public.begin_email_send(p_attempt uuid,p_token uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_attempt public.email_attempts; v_row public.email_messages; v_cap public.email_capacity; v_rate numeric; v_daily numeric; v_used numeric; v_detail text; v_retry integer; v_buyer_fenced boolean:=true;
BEGIN
 PERFORM public.require_service_role();
 PERFORM 1 FROM public.notification_center_email_profiles p JOIN public.email_messages m ON m.recipient_user=p.recipient
 JOIN public.email_attempts a ON a.message_id=m.message_id WHERE a.attempt_id=p_attempt AND m.message_kind='admin_notification_digest' FOR UPDATE OF p;

 PERFORM public.payment_policy_fence_internal(m.organization) FROM public.email_messages m
 JOIN public.email_attempts a ON a.message_id=m.message_id WHERE a.attempt_id=p_attempt AND m.order_id IS NOT NULL;
 PERFORM 1 FROM public.forms f JOIN public.sale_opening_campaigns c ON c.form_id=f.id
  JOIN public.email_messages m ON m.data->>'campaign_id'=c.id::text
  JOIN public.email_attempts a ON a.message_id=m.message_id
  WHERE a.attempt_id=p_attempt AND m.message_kind IN ('sale_opening_opened') FOR UPDATE OF f;
 SELECT m.* INTO v_row FROM public.email_messages m JOIN public.email_attempts a ON a.message_id=m.message_id
  WHERE a.attempt_id=p_attempt AND a.lease_token=p_token AND a.state='preparing' AND m.message_kind='buyer_notice';
 IF FOUND THEN v_buyer_fenced:=public.try_lock_buyer_email_intent_internal(v_row); END IF;
 SELECT * INTO v_cap FROM public.email_capacity FOR UPDATE;
 SELECT * INTO v_attempt FROM public.email_attempts WHERE attempt_id=p_attempt;
 SELECT * INTO v_row FROM public.email_messages WHERE message_id=v_attempt.message_id;
 IF v_row.order_id IS NOT NULL THEN PERFORM 1 FROM eshop.orders WHERE id=v_row.order_id FOR UPDATE; END IF;
 SELECT * INTO v_attempt FROM public.email_attempts WHERE attempt_id=p_attempt FOR UPDATE;
 SELECT * INTO v_row FROM public.email_messages WHERE message_id=v_attempt.message_id FOR UPDATE;
 IF v_attempt.lease_token IS DISTINCT FROM p_token OR v_row.lease_token IS DISTINCT FROM p_token THEN RAISE EXCEPTION 'stale_email_attempt'; END IF;
 IF v_attempt.state<>'preparing' THEN RETURN jsonb_build_object('disposition','replay','state',v_attempt.state); END IF;
 IF v_row.workflow_state<>'preparing' OR v_row.lease_until<=now() OR v_row.prepared IS NULL THEN RAISE EXCEPTION 'stale_email_attempt'; END IF;
 IF NOT v_buyer_fenced THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now()+interval '1 second',
   lease_token=NULL,lease_until=NULL,last_error='source_lock_deferred' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='source_lock_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 IF NOT public.email_intent_valid(v_row) OR EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(v_row.recipient)) THEN
  UPDATE public.email_messages SET last_error=CASE WHEN v_row.message_kind='admin_notification_digest' AND v_row.recipient IS DISTINCT FROM public.get_user_delivery_email(v_row.recipient_user) THEN 'destination_changed' ELSE 'intent_invalid' END,workflow_state=CASE WHEN EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(v_row.recipient)) THEN 'suppressed' ELSE 'cancelled' END WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now() WHERE attempt_id=p_attempt;
  PERFORM public.notification_center_email_internal(v_row.message_id);
  RETURN jsonb_build_object('disposition','cancelled');
 END IF;
 -- A partial acceptance can change a queued offer after its rendered snapshot
 -- was cached. Re-render within this same queue before granting a send permit.
 IF v_row.message_kind='waitlist_offer' AND
  (v_row.post_action->>'waitlist_pending_count')::bigint IS DISTINCT FROM
  (SELECT count(*) FROM eshop.waitlist_offer_slots
   WHERE offer_id=(v_row.data->>'offer_id')::uuid AND outcome='pending') THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now(),
   prepared=NULL,prepared_hash=NULL,prepared_at=NULL,
   post_action=post_action-'waitlist_pending_count',lease_token=NULL,lease_until=NULL,
   last_error='offer_snapshot_changed' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),
   error_code='offer_snapshot_changed' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 -- Only unstarted provider attempts can discard a stale Wallet snapshot.
 IF v_row.message_kind='order_tickets' AND v_row.post_action->>'wallet_fingerprint'
  IS DISTINCT FROM public.ticket_wallet_fingerprint(v_row.occasion) THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=now(),prepared=NULL,prepared_hash=NULL,prepared_at=NULL,
   post_action=post_action-'wallet_fingerprint',lease_token=NULL,lease_until=NULL,last_error='wallet_snapshot_changed' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='wallet_snapshot_changed' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 BEGIN
 v_rate:=CASE WHEN v_cap.shared_account THEN least(v_cap.max_rate*0.8,v_cap.allocated_rate) ELSE v_cap.max_rate*0.8 END*v_cap.rate_factor;
 v_daily:=CASE WHEN v_cap.shared_account THEN least(v_cap.daily_quota,v_cap.allocated_daily) ELSE v_cap.daily_quota END*0.9;
 -- Count all local starts since snapshot plus provider's rolling usage; conservative during drift.
 SELECT count(*) INTO v_used FROM public.email_attempts WHERE began_at>now()-interval '24 hours' AND (began_at>v_cap.quota_at OR state IN ('sending','unknown')) AND state IN ('sending','accepted','unknown');
 IF v_cap.paused OR v_cap.quota_at IS NULL OR v_cap.quota_at<now()-interval '15 minutes' OR v_rate IS NULL OR v_rate<=0 OR v_daily IS NULL
 OR (v_cap.shared_account AND (v_cap.allocated_rate IS NULL OR v_cap.allocated_daily IS NULL)) OR v_cap.provider_sent_24h+v_used>=v_daily
 OR (v_row.message_kind='buyer_notice' AND (
     v_cap.provider_sent_24h+v_used>=public.buyer_email_daily_ceiling_internal(v_cap)
     OR EXISTS(SELECT 1 FROM public.email_messages m WHERE m.message_kind='buyer_notice'
       AND m.workflow_state='sending' AND m.lease_until>now())
     OR EXISTS(SELECT 1 FROM public.email_messages m WHERE m.admission_class IN ('auth','commitment','transactional')
       AND ((m.workflow_state IN ('pending','retry_wait') AND m.target_time<=now())
         OR (m.workflow_state='preparing' AND m.lease_until>now()))
       AND (m.expires_at IS NULL OR m.expires_at>now()))))
 OR v_cap.next_send_at>now() OR v_cap.circuit_until>now()
 OR (v_cap.provider_outage_streak>0 AND v_cap.probe_until>now())
 OR (SELECT count(*) FROM public.email_messages WHERE workflow_state='sending' AND lease_until>now())>=v_cap.max_sending THEN
  UPDATE public.email_messages SET workflow_state='pending',target_time=greatest(now()+interval '1 second',coalesce(v_cap.next_send_at,now()),coalesce(v_cap.circuit_until,now()),coalesce(v_cap.probe_until,now())),lease_token=NULL,lease_until=NULL,last_error='capacity_deferred' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='capacity_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END IF;
 -- Recipient admission at enqueue does not protect against many future intents
 -- converging on one date. Meter the actual fenced send, with separate essential
 -- classes so ordinary bulk cannot consume Auth or accepted-order capacity.
 BEGIN
  PERFORM public.charge_email_send_recipient_internal_v1(v_row);
 EXCEPTION WHEN SQLSTATE 'PT429' THEN
  GET STACKED DIAGNOSTICS v_detail=PG_EXCEPTION_DETAIL;
  v_retry:=greatest(coalesce((v_detail::jsonb->>'retryAfterSeconds')::integer,60),1);
  UPDATE public.email_messages SET workflow_state='pending',target_time=now()+make_interval(secs=>v_retry),lease_token=NULL,lease_until=NULL,last_error='recipient_deferred' WHERE id=v_row.id;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='recipient_deferred' WHERE attempt_id=p_attempt;
  RETURN jsonb_build_object('disposition','deferred');
 END;
 UPDATE public.email_capacity SET next_send_at=clock_timestamp()+make_interval(secs=>(1/v_rate)::double precision),
 probe_until=CASE WHEN provider_outage_streak>0 THEN now()+interval '90 seconds' ELSE NULL END,
 probe_attempt=CASE WHEN provider_outage_streak>0 THEN p_attempt ELSE NULL END WHERE singleton;
 IF v_row.message_kind='admin_notification_digest' THEN
  WITH context AS MATERIALIZED(SELECT public.notification_center_email_context_internal(v_row.notification_dispatch_id,v_row.recipient_user) value),
  decision AS MATERIALIZED(SELECT CASE
   WHEN value IS NULL OR jsonb_array_length(value->'items')=0 THEN 'cancelled'
   WHEN value->>'address' IS DISTINCT FROM v_row.recipient THEN 'destination_changed'
   WHEN value->>'fingerprint' IS DISTINCT FROM v_row.post_action->>'notification_fingerprint' THEN 'snapshot_changed'
   ELSE 'send' END action FROM context),
  attempt AS(UPDATE public.email_attempts SET state=CASE WHEN decision.action='send' THEN 'sending' ELSE 'cancelled' END,
   began_at=CASE WHEN decision.action='send' THEN now() END,
   error_code=CASE WHEN decision.action<>'send' THEN decision.action END FROM decision WHERE attempt_id=p_attempt)
  UPDATE public.email_messages SET workflow_state=CASE WHEN decision.action='send' THEN 'sending' WHEN decision.action='snapshot_changed' THEN 'pending' ELSE 'cancelled' END,
   prepared=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared END,
   prepared_hash=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared_hash END,
   prepared_at=CASE WHEN decision.action='snapshot_changed' THEN NULL ELSE prepared_at END,
   post_action=CASE WHEN decision.action='snapshot_changed' THEN post_action-'notification_fingerprint' ELSE post_action END,
   attempt_count=attempt_count+(decision.action='send')::integer,
   last_error=CASE WHEN decision.action<>'send' THEN decision.action END,
   lease_token=CASE WHEN decision.action='send' THEN lease_token END,
   lease_until=CASE WHEN decision.action='send' THEN lease_until END
   FROM decision WHERE id=v_row.id RETURNING last_error INTO v_detail;
  IF v_detail IS NOT NULL THEN
   RAISE SQLSTATE 'PN001' USING MESSAGE=v_detail;
  END IF;
 ELSE
  UPDATE public.email_attempts SET state='sending',began_at=now() WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state='sending',attempt_count=attempt_count+1 WHERE id=v_row.id;
 END IF;
 RETURN jsonb_build_object('disposition','send','message',to_jsonb(v_row));
 EXCEPTION WHEN SQLSTATE 'PN001' THEN
  -- Metering, capacity reservation and final state changes roll back together.
  GET STACKED DIAGNOSTICS v_detail=MESSAGE_TEXT;
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code=v_detail WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state=CASE WHEN v_detail='snapshot_changed' THEN 'pending' ELSE 'cancelled' END,
   target_time=now(),prepared=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared END,
   prepared_hash=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared_hash END,
   prepared_at=CASE WHEN v_detail='snapshot_changed' THEN NULL ELSE prepared_at END,
   post_action=post_action-'notification_fingerprint',lease_token=NULL,lease_until=NULL,last_error=v_detail WHERE id=v_row.id;
  RETURN jsonb_build_object('disposition',CASE WHEN v_detail='snapshot_changed' THEN 'deferred' ELSE 'cancelled' END);
 END;

END $$;
CREATE OR REPLACE FUNCTION public.finish_email_attempt(p_attempt uuid,p_token uuid,p_outcome text,p_provider_id text DEFAULT NULL,p_error text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_a public.email_attempts; v_m public.email_messages; v_delay integer;
BEGIN
 PERFORM public.require_service_role();
 PERFORM 1 FROM public.email_capacity FOR UPDATE;
 SELECT * INTO v_a FROM public.email_attempts WHERE attempt_id=p_attempt FOR UPDATE;
 SELECT * INTO v_m FROM public.email_messages WHERE message_id=v_a.message_id FOR UPDATE;
 IF v_a.lease_token IS DISTINCT FROM p_token OR v_m.lease_token IS DISTINCT FROM p_token THEN RAISE EXCEPTION 'stale_email_completion'; END IF;
 IF v_a.state='accepted' THEN RETURN; END IF;
 IF p_outcome NOT IN ('accepted','retry','dead','unknown','preparation_failed') THEN RAISE EXCEPTION 'invalid_email_outcome'; END IF;
 IF p_outcome='accepted' AND (p_provider_id IS NULL OR v_a.state NOT IN ('sending','unknown')) THEN RAISE EXCEPTION 'invalid_email_acceptance'; END IF;
 IF p_outcome IN ('retry','dead','unknown') AND v_a.state<>'sending' THEN RAISE EXCEPTION 'invalid_email_failure'; END IF;
 IF p_outcome='preparation_failed' AND v_a.state<>'preparing' THEN RAISE EXCEPTION 'invalid_email_preparation_failure'; END IF;
 IF v_m.message_kind='buyer_notice' AND p_outcome='preparation_failed' AND NOT public.email_intent_valid(v_m) THEN
  UPDATE public.email_attempts SET state='cancelled',finished_at=now(),error_code='intent_invalid' WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state='cancelled',last_error='intent_invalid',
   lease_token=NULL,lease_until=NULL WHERE id=v_m.id;
  RETURN;
 END IF;
 IF p_outcome='accepted' THEN
  UPDATE public.email_capacity SET provider_outage_streak=0,probe_until=NULL,probe_attempt=NULL,circuit_until=NULL WHERE probe_attempt=p_attempt;
  UPDATE public.email_attempts SET state='accepted',provider_message_id=p_provider_id,finished_at=now() WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state='accepted',provider_message_id=p_provider_id,accepted_at=coalesce(accepted_at,now()),last_error=NULL WHERE id=v_m.id;
 ELSE
  v_delay:=(ARRAY[15,60,300,1800,7200])[least(greatest(v_m.attempt_count,1),5)];
  UPDATE public.email_attempts SET state=CASE WHEN p_outcome='unknown' THEN 'unknown' ELSE 'not_accepted' END,error_code=p_error,finished_at=now() WHERE attempt_id=p_attempt;
  UPDATE public.email_messages SET workflow_state=CASE WHEN p_outcome='unknown' THEN 'unknown' WHEN p_outcome='dead' OR attempt_count+CASE WHEN p_outcome='preparation_failed' THEN 1 ELSE 0 END>=8 THEN 'dead' ELSE 'retry_wait' END,
   attempt_count=attempt_count+CASE WHEN p_outcome='preparation_failed' THEN 1 ELSE 0 END,
   target_time=now()+make_interval(secs=>v_delay*(0.8+random()*0.4)),last_error=left(p_error,100),lease_until=NULL WHERE id=v_m.id;
  IF p_outcome='unknown' THEN UPDATE public.email_capacity SET provider_outage_streak=least(provider_outage_streak+1,10),
   probe_until=NULL,probe_attempt=NULL,circuit_until=now()+make_interval(secs=>least(300,30*power(2,least(provider_outage_streak,4)))::double precision) WHERE singleton; END IF;
  PERFORM public.notification_center_email_internal(v_m.message_id);
  IF p_error='throttled' THEN UPDATE public.email_capacity SET rate_factor=greatest(rate_factor/2,0.01),probe_until=NULL,probe_attempt=NULL,circuit_until=now()+interval '15 seconds' WHERE singleton; END IF;
 END IF;
 PERFORM public.reconcile_email_events();
 PERFORM public.notification_center_email_internal(v_m.message_id);
END $$;
CREATE OR REPLACE FUNCTION public.reconcile_email_events() RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_event record;
BEGIN
 PERFORM public.require_service_role();
 PERFORM 1 FROM public.email_capacity FOR UPDATE;
 WITH matched AS (UPDATE public.email_delivery_events e SET message_id=m.message_id FROM public.email_messages m
 WHERE e.message_id IS NULL AND (
  lower(e.recipient)=lower(m.recipient) OR (m.message_kind='buyer_notice' AND m.recipient IS NULL
   AND right(m.dedupe_key,64)=public.abuse_recipient_key_v1(e.recipient)))
 AND (m.provider_message_id=e.provider_message_id OR EXISTS(SELECT 1 FROM public.email_attempts a WHERE a.message_id=m.message_id AND a.attempt_id=e.attempt_id AND a.state IN ('sending','unknown','accepted'))) RETURNING e.message_id)
 UPDATE public.email_messages m SET feedback_pending=true WHERE m.message_id IN (SELECT message_id FROM matched);
 FOR v_event IN SELECT message_id,min(provider_time) FILTER(WHERE event_type='delivery') delivery,
 min(provider_time) FILTER(WHERE event_type='bounce') bounce,min(provider_time) FILTER(WHERE event_type='complaint') complaint,
 min(provider_time) FILTER(WHERE event_type='open') opened,min(provider_time) FILTER(WHERE event_type='click') clicked,
 min(provider_time) FILTER(WHERE event_type IN ('send','delivery','open','click','bounce','complaint','delay')) accepted,
 min(provider_message_id) provider_id,max(event_type) FILTER(WHERE event_type IN ('reject','rendering_failure','delay')) failure
 FROM public.email_delivery_events WHERE message_id IN (SELECT message_id FROM public.email_messages WHERE workflow_state IN ('sending','unknown') OR feedback_pending) GROUP BY message_id LOOP
  UPDATE public.email_messages SET delivered_at=least(delivered_at,v_event.delivery),bounced_at=least(bounced_at,v_event.bounce),complained_at=least(complained_at,v_event.complaint),
   opened_at=CASE WHEN tracking_policy<>'disabled' THEN least(opened_at,v_event.opened) ELSE NULL END,
   clicked_at=CASE WHEN tracking_policy='engagement' THEN least(clicked_at,v_event.clicked) ELSE NULL END,provider_failure=v_event.failure,
   accepted_at=coalesce(accepted_at,v_event.accepted),provider_message_id=coalesce(provider_message_id,v_event.provider_id),
   workflow_state=CASE WHEN v_event.accepted IS NOT NULL AND workflow_state IN ('sending','unknown') THEN 'accepted' ELSE workflow_state END,feedback_pending=false
  WHERE message_id=v_event.message_id;
  PERFORM public.notification_center_email_internal(v_event.message_id);
  UPDATE public.email_attempts SET state='accepted',provider_message_id=v_event.provider_id,finished_at=coalesce(finished_at,now())
  WHERE message_id=v_event.message_id AND state IN ('sending','unknown') AND v_event.accepted IS NOT NULL;
 INSERT INTO public.email_suppressions(recipient,reason)
 SELECT lower(recipient),CASE WHEN bool_or(event_type='complaint') THEN 'complaint' ELSE 'hard_bounce' END
 FROM public.email_delivery_events WHERE message_id=v_event.message_id AND recipient<>'' AND (event_type='complaint' OR (event_type='bounce' AND hard_bounce))
 GROUP BY lower(recipient)
 ON CONFLICT(recipient) DO UPDATE SET reason=CASE WHEN email_suppressions.reason='complaint' THEN 'complaint' ELSE excluded.reason END;
 -- Late verified feedback can still match a redacted buyer message using its
 -- existing dedupe HMAC. Apply suppression before clearing the event address.
 UPDATE public.email_delivery_events e SET recipient=''
 WHERE e.message_id=v_event.message_id AND e.recipient<>'' AND EXISTS(
  SELECT 1 FROM public.email_messages m WHERE m.message_id=e.message_id AND m.message_kind='buyer_notice' AND m.recipient IS NULL);
 UPDATE public.buyer_email_batches b SET archived_counts=public.buyer_email_counts_internal(b.id)
 FROM public.email_messages m WHERE m.message_id=v_event.message_id AND m.buyer_email_batch_id=b.id
  AND b.archived_counts IS NOT NULL;

 END LOOP;
END $$;
CREATE OR REPLACE FUNCTION public.recover_email_delivery() RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 PERFORM 1 FROM public.email_capacity FOR UPDATE;
 PERFORM public.recover_email_leases();
 UPDATE public.email_messages SET workflow_state='expired',lease_token=NULL,lease_until=NULL
 WHERE expires_at<now() AND workflow_state IN ('pending','retry_wait','blocked','preparing');
 -- Erase sensitive body after terminal state/expiry; retain correlation and dedupe tombstones.
 UPDATE public.email_messages SET prepared=NULL,data=data-'ciphertext'
 WHERE message_kind IN ('registration','sign_in','reset_password','google_mailbox','gotrue','deletion_confirm','deletion_complete','sale_opening_opened')
 AND (workflow_state IN ('accepted','dead','cancelled','suppressed','expired') OR expires_at<now()) AND prepared IS NOT NULL;
 UPDATE public.email_messages SET prepared=NULL,data=jsonb_build_object('command_id',data->'command_id')
 WHERE created_at<now()-interval '30 days' AND workflow_state IN ('accepted','dead','cancelled','suppressed','expired') AND prepared IS NOT NULL;
 PERFORM public.notification_center_prepared_invalidate(e.id) FROM public.email_messages m JOIN public.notification_center_events e
  ON e.organization=m.organization AND e.kind='email_problem' AND e.data->>'messageId'=m.message_id::text
  WHERE m.message_kind='sale_opening_opened' AND m.expires_at<now()-interval '30 days' AND m.workflow_state NOT IN ('sending','unknown') AND m.recipient IS NOT NULL;
 UPDATE public.email_messages SET recipient=NULL,prepared=NULL,data='{}'
 WHERE message_kind IN ('sale_opening_opened') AND expires_at<now()-interval '30 days'
 AND workflow_state NOT IN ('sending','unknown');
 PERFORM public.maintain_buyer_email_internal();
 DELETE FROM public.email_confirmation_receipts WHERE expires_at<now();
 DELETE FROM public.email_delivery_events WHERE received_at<now()-interval '90 days';
 PERFORM public.apply_email_post_actions();
 PERFORM public.reconcile_email_events();
 PERFORM public.wake_email_worker();
END $$;

-- SOURCE: emails/email_reporting.sql
CREATE OR REPLACE FUNCTION public.get_email_delivery_page(p_occasion bigint,p_before bigint DEFAULT NULL,p_limit integer DEFAULT 30,p_order bigint DEFAULT NULL,p_kind text DEFAULT NULL,p_state text DEFAULT NULL,p_organization bigint DEFAULT NULL,p_user uuid DEFAULT NULL,p_since timestamptz DEFAULT NULL,p_orders_only boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_result jsonb;v_org bigint;
BEGIN
 v_org:=coalesce(p_organization,(SELECT organization FROM public.occasions WHERE id=p_occasion));
 IF NOT coalesce(public.email_report_allowed(v_org,p_occasion,p_user),false) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'invalid_page_limit'; END IF;
 IF p_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=p_order AND occasion=p_occasion) THEN RAISE EXCEPTION 'email_scope_mismatch'; END IF;
 SELECT coalesce(jsonb_agg(x ORDER BY id DESC),'[]') INTO v_result FROM (
 SELECT id,message_id,message_kind,recipient,order_id,(SELECT o.order_symbol FROM eshop.orders o JOIN public.occasions oc ON oc.id=o.occasion WHERE o.id=m.order_id AND oc.organization=m.organization AND o.occasion=m.occasion) order_symbol,created_at,accepted_at,delivered_at,bounced_at,complained_at,opened_at,clicked_at,
 public.email_reporting_state(m) state,tracking_policy,post_action_state,last_error FROM public.email_messages m
 WHERE organization=v_org AND message_kind NOT IN ('admin_notification_digest','buyer_notice') AND (p_occasion IS NULL OR occasion=p_occasion OR (p_user IS NOT NULL AND occasion IS NULL))
 AND (p_user IS NULL OR recipient_user=p_user) AND (p_since IS NULL OR created_at>=p_since) AND (p_before IS NULL OR id<p_before) AND (p_order IS NULL OR order_id=p_order)
 AND (m.message_kind NOT IN ('sale_opening_confirmation','sale_opening_opened') OR public.can_read_sale_opening_subscribers(m.occasion))
 AND (NOT coalesce(p_orders_only,false) OR order_id IS NOT NULL)
 AND (p_kind IS NULL OR message_kind=p_kind) AND (p_state IS NULL OR public.email_reporting_state(m)=p_state)
 ORDER BY id DESC LIMIT p_limit) x;
 RETURN v_result;
END $$;
CREATE OR REPLACE FUNCTION public.get_email_delivery_detail(p_message uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE m public.email_messages;
BEGIN
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IN ('admin_notification_digest','buyer_notice') THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 IF m.message_id IS NULL THEN RAISE EXCEPTION 'email_detail_not_available'; END IF;
 IF NOT (CASE WHEN m.message_kind IN ('sale_opening_confirmation','sale_opening_opened') THEN public.can_read_sale_opening_subscribers(m.occasion) ELSE coalesce(public.email_report_allowed(m.organization,m.occasion),false) END) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN jsonb_build_object('message',jsonb_build_object('id',m.message_id,'kind',m.message_kind,'recipient',m.recipient,'created_at',m.created_at,'state',public.email_reporting_state(m),'tracking_policy',m.tracking_policy,'opened_at',m.opened_at,'clicked_at',m.clicked_at,'post_action',m.post_action_state,'last_error',m.last_error,'provider_id',m.provider_message_id,'requested_by',m.data->>'requested_by'),
 'attempts',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',attempt_id,'state',state,'at',created_at,'error',error_code,'provider_id',provider_message_id) ORDER BY created_at),'[]') FROM public.email_attempts WHERE message_id=p_message),
 'events',(SELECT coalesce(jsonb_agg(jsonb_build_object('type',event_type,'at',provider_time) ORDER BY provider_time),'[]') FROM (SELECT event_type,provider_time FROM public.email_delivery_events WHERE message_id=p_message ORDER BY provider_time DESC LIMIT 100) e));
END $$;
CREATE OR REPLACE FUNCTION public.get_email_delivery_overview(p_occasion bigint,p_organization bigint DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE v_org bigint;
BEGIN
 v_org:=coalesce(p_organization,(SELECT organization FROM public.occasions WHERE id=p_occasion));
 IF NOT coalesce(public.email_report_allowed(v_org,p_occasion),false) THEN RAISE EXCEPTION 'email_read_denied'; END IF;
 RETURN (SELECT jsonb_build_object('messages',count(*),'accepted',count(*) FILTER(WHERE accepted_at IS NOT NULL),
 'delivered',count(*) FILTER(WHERE delivered_at IS NOT NULL),'bounced',count(*) FILTER(WHERE bounced_at IS NOT NULL),
 'complained',count(*) FILTER(WHERE complained_at IS NOT NULL),'opened_messages',count(*) FILTER(WHERE opened_at IS NOT NULL),
 'clicked_messages',count(*) FILTER(WHERE clicked_at IS NOT NULL),'tracking_coverage',count(*) FILTER(WHERE tracking_policy<>'disabled'),
 'unknown',count(*) FILTER(WHERE workflow_state='unknown'),'dead',count(*) FILTER(WHERE workflow_state='dead'),
 'feedback_overdue',count(*) FILTER(WHERE accepted_at BETWEEN now()-interval '1 day' AND now()-interval '30 minutes' AND NOT EXISTS(SELECT 1 FROM public.email_delivery_events e WHERE e.message_id=email_messages.message_id))) FROM public.email_messages WHERE organization=v_org AND message_kind NOT IN ('admin_notification_digest','buyer_notice') AND (p_occasion IS NULL OR occasion=p_occasion));
END $$;

-- SOURCE: notification_center/email.sql
CREATE OR REPLACE FUNCTION public.notification_center_email_internal(p_message uuid,p_at timestamptz DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE m public.email_messages; a public.notification_center_organizations; old public.notification_center_source_state;
 reason text; fact_at timestamptz; ev uuid; seen jsonb; key text:='email:'||p_message; due_at timestamptz;
BEGIN
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IN ('admin_notification_digest','buyer_notice') THEN RETURN; END IF;
 IF NOT FOUND THEN RETURN; END IF;
 PERFORM pg_advisory_xact_lock_shared(hashtextextended('notification-center-organization:'||m.organization,0));
 p_at:=coalesce(p_at,clock_timestamp());
 SELECT * INTO a FROM public.notification_center_organizations WHERE organization=m.organization FOR SHARE;
 IF NOT FOUND THEN RETURN; END IF;
 -- Cancellation retires recovery of the original order messages. Provider
 -- callbacks can arrive later; preserve their audit facts without re-alerting.
 -- A failed cancellation notice is a separate, still relevant incident.
 IF m.order_id IS NOT NULL AND m.message_kind<>'order_storno' AND EXISTS(
  SELECT 1 FROM eshop.orders o WHERE o.id=m.order_id AND o.occasion=m.occasion AND o.state='storno') THEN
  PERFORM public.notification_center_prepared_invalidate(ev.id) FROM public.notification_center_events ev WHERE ev.organization=m.organization AND ev.source_key=key AND ev.status<>'recovered';
  UPDATE public.notification_center_events SET status='recovered'
   WHERE organization=m.organization AND source_key=key AND kind='email_problem';
  RETURN;
 END IF;
 reason:=public.email_reporting_state(m);
 -- A failed preparation/send is an incident now, even while the queue retries.
 -- Reserve the grace period for ordinary waiting and brief rate limiting.
 IF reason IN ('retry_wait','unknown') AND nullif(m.last_error,'') IS NOT NULL
    AND m.last_error<>'throttled' AND (m.expires_at IS NULL OR m.expires_at>p_at) THEN
  reason:=CASE WHEN m.last_error='preparation_failed' THEN 'rendering_failure' ELSE 'delayed' END;
 END IF;
 SELECT * INTO old FROM public.notification_center_source_state WHERE organization=m.organization AND source_key=key FOR UPDATE;
 due_at:=coalesce((old.state->>'dueAt')::timestamptz,m.target_time);
 IF reason IN ('unknown','retry_wait','pending','preparing','delay') THEN
  IF m.expires_at<=p_at OR m.workflow_state IN ('cancelled','expired') THEN reason:=NULL;
  ELSIF p_at<due_at+interval '30 minutes' AND NOT coalesce((m.message_kind='waitlist_offer' AND m.expires_at<=p_at+interval '5 minutes'),false) THEN reason:=NULL;
  ELSE reason:='delayed'; END IF;
 END IF;
 IF reason='suppressed' AND EXISTS(SELECT 1 FROM public.email_suppressions WHERE recipient=lower(m.recipient) AND created_at<m.created_at) THEN reason:=NULL; END IF;
 IF reason NOT IN ('complaint','bounce','reject','rendering_failure','dead','suppressed','delayed','post_action_failed') THEN reason:=NULL; END IF;
 fact_at:=CASE reason WHEN 'complaint' THEN m.complained_at WHEN 'bounce' THEN m.bounced_at
 WHEN 'reject' THEN (SELECT min(provider_time) FROM public.email_delivery_events WHERE message_id=m.message_id AND event_type='reject')
 WHEN 'rendering_failure' THEN (SELECT min(provider_time) FROM public.email_delivery_events WHERE message_id=m.message_id AND event_type='rendering_failure')
 WHEN 'delayed' THEN least(p_at,due_at+interval '30 minutes') ELSE p_at END;
 seen:=coalesce(old.state->'seen','[]');
 IF reason IS NOT NULL AND coalesce(fact_at,p_at)>=a.initialized_at AND NOT seen ? reason THEN
  ev:=public.notification_center_publish_internal(m.organization,m.occasion,'email_problem',key,
    jsonb_build_object('messageId',m.message_id,'messageKind',m.message_kind,'reason',reason),NULL,coalesce(fact_at,p_at));
  IF ev IS NOT NULL AND old.state->>'eventId'=ev::text THEN
   PERFORM public.notification_center_prepared_invalidate((old.state->>'eventId')::uuid);
   UPDATE public.notification_center_events SET attention_revision=attention_revision+1,status='active',
    data=data||jsonb_build_object('reason',reason) WHERE id=(old.state->>'eventId')::uuid;
   PERFORM public.notification_center_capture_recipients_internal((old.state->>'eventId')::uuid,NULL);
  END IF;
  seen:=seen||jsonb_build_array(reason);
 ELSIF reason IS NULL AND old.state->>'eventId' IS NOT NULL
  AND (m.order_id IS NULL OR m.message_kind NOT IN ('order_confirmation','order_tickets'))
  AND public.email_reporting_state(m) IN ('delivery','open','click','accepted') THEN
  PERFORM public.notification_center_prepared_invalidate((old.state->>'eventId')::uuid);
  UPDATE public.notification_center_events SET status='recovered' WHERE id=(old.state->>'eventId')::uuid;
 END IF;
 INSERT INTO public.notification_center_source_state(organization,source_key,state)
 VALUES(m.organization,key,jsonb_build_object('reason',reason,'seen',seen,'dueAt',due_at,'eventId',coalesce(ev::text,old.state->>'eventId')))
 ON CONFLICT(organization,source_key) DO UPDATE SET state=excluded.state,observed_at=p_at;
 PERFORM public.notification_center_reconcile_order_email_internal(m.order_id);
END $$;

-- SOURCE: others/delete_occasion.sql
CREATE OR REPLACE FUNCTION public.delete_occasion_internal_v1(oc bigint)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    unit_id BIGINT;
BEGIN
  PERFORM public.check_occasion_writable(oc);

  SELECT unit
  INTO unit_id
  FROM public.occasions
  WHERE id = oc FOR UPDATE;

  IF NOT public.can_delete_occasion_in_unit(unit_id) THEN RAISE EXCEPTION 'User is not manager.'; END IF;

  PERFORM public.notification_center_initialized_internal((SELECT organization FROM public.occasions WHERE id=oc));

-- ***********************************************************
  -- 0. SAFETY CHECK: Strict Order Check
  --    Prevent deletion if ANY order exists (even storno).
  -- ***********************************************************
  IF EXISTS (
      SELECT 1
      FROM eshop.orders
      WHERE occasion = oc
  ) THEN
      RAISE EXCEPTION 'Cannot delete occasion % because it contains orders (including storno).', oc;
  END IF;

  -- ***********************************************************
  -- 1. Delete records that depend on 'events'.
  -- ***********************************************************
  PERFORM public.lock_blueprint_scope_internal(ARRAY[oc]);
  DELETE FROM public.scanner_settings WHERE occasion_id=oc;

  DELETE FROM public.event_groups
    WHERE event_parent IN (SELECT id FROM public.events WHERE occasion = oc)
       OR event_child  IN (SELECT id FROM public.events WHERE occasion = oc);

  DELETE FROM public.event_roles
    WHERE event IN (SELECT id FROM public.events WHERE occasion = oc);

  DELETE FROM public.event_users
    WHERE event IN (SELECT id FROM public.events WHERE occasion = oc);

  DELETE FROM public.event_users_saved
    WHERE event IN (SELECT id FROM public.events WHERE occasion = oc);

  DELETE FROM public.exclusive_events
    WHERE event IN (SELECT id FROM public.events WHERE occasion = oc);

  -- ***********************************************************
  -- 2. Delete the 'events' themselves.
  -- ***********************************************************
  DELETE FROM public.events
    WHERE occasion = oc;

  -- ***********************************************************
  -- 3. Delete 'orders' dependent records.
  -- ***********************************************************
  DELETE FROM eshop.order_product_ticket
    WHERE "order" IN (SELECT id FROM eshop.orders WHERE occasion = oc);

  DELETE FROM eshop.orders_history
    WHERE "order" IN (SELECT id FROM eshop.orders WHERE occasion = oc);

  DELETE FROM eshop.bank_account_requests
    WHERE "order" IN (SELECT id FROM eshop.orders WHERE occasion = oc);

  -- ***********************************************************
  -- 4. Delete form-related records.
  -- ***********************************************************
  DELETE FROM public.form_fields
    WHERE form IN (SELECT id FROM public.forms WHERE occasion = oc);

  DELETE FROM public.notification_center_source_state WHERE source_key LIKE 'form-availability:%'
    AND (state->>'formId')::bigint IN (SELECT id FROM public.forms WHERE occasion=oc);
  DELETE FROM public.forms
    WHERE occasion = oc;

  -- ***********************************************************
  -- 5. Delete records from tables that reference the occasion directly.
  -- ***********************************************************
  DELETE FROM public.email_templates
    WHERE occasion = oc;

  DELETE FROM public.email_wrappers
    WHERE occasion = oc;

  DELETE FROM public.information
    WHERE occasion = oc;

  DELETE FROM public.information_hidden
    WHERE occasion = oc;

  DELETE FROM public.log_notifications
    WHERE occasion = oc;

  UPDATE public.email_messages SET workflow_state='cancelled',last_error='occasion_deleted',data='{}',prepared=NULL,recipient=NULL,occasion=NULL,unit=NULL
    WHERE occasion = oc AND message_kind<>'buyer_notice';

  PERFORM public.delete_buyer_email_occasion_internal(oc);

  DELETE FROM public.log_emails
    WHERE occasion = oc;

  DELETE FROM public.news
    WHERE occasion = oc;

  DELETE FROM public.occasion_users
    WHERE occasion = oc;

  DELETE FROM public.user_news
    WHERE occasion = oc;

  -- Resources can reference places and own slots referenced by copied spots.
  -- Remove them before places; slot references detach through their FK rules.
  DELETE FROM public.resources
    WHERE occasion = oc OR inventory_pool IN (
      SELECT id FROM public.inventory_pools WHERE occasion = oc);

  DELETE FROM public.places
    WHERE occasion = oc;

  DELETE FROM public.role_info
    WHERE occasion = oc;

  DELETE FROM public.user_groups
    WHERE "group" IN (SELECT id FROM public.user_group_info WHERE occasion = oc);

  DELETE FROM public.user_group_info
    WHERE occasion = oc;

  DELETE FROM public.exclusive_groups
    WHERE occasion = oc;

  -- ***********************************************************
  -- 6. Delete remaining records from the eshop schema.
  -- ***********************************************************
  PERFORM public.enqueue_wallet_scope_internal(oc);
  DELETE FROM eshop.tickets
    WHERE occasion = oc;

  -- Configuration bindings depend on seats/products as well as their plan.
  DELETE FROM eshop.blueprint_seat_bindings WHERE blueprint IN (SELECT id FROM eshop.blueprints WHERE occasion=oc);
  DELETE FROM eshop.blueprint_group_products WHERE blueprint IN (SELECT id FROM eshop.blueprints WHERE occasion=oc);
  DELETE FROM eshop.blueprint_area_bindings WHERE blueprint IN (SELECT id FROM eshop.blueprints WHERE occasion=oc);

  DELETE FROM eshop.spots
    WHERE occasion = oc;

  DELETE FROM eshop.products
    WHERE occasion = oc;

  DELETE FROM eshop.product_types
    WHERE occasion = oc;

  DELETE FROM eshop.planned_changes
    WHERE occasion = oc;

  DELETE FROM eshop.bank_account_requests
    WHERE occasion = oc;


  DELETE FROM eshop.blueprints
    WHERE occasion = oc;

  -- Blueprint area bindings and product mappings no longer retain contexts.
  DELETE FROM public.inventory_contexts
    WHERE inventory_pool IN (SELECT id FROM public.inventory_pools WHERE occasion = oc);
  DELETE FROM public.inventory_pools
    WHERE occasion = oc;

  -- Delete orders (Safe now: we checked for non-storno orders at step 0,
  -- and deleted dependents in step 3).
  DELETE FROM eshop.orders
    WHERE occasion = oc;

  -- ***********************************************************
  -- 7. Null out referencing images.
  -- ***********************************************************
  UPDATE public.images
    SET occasion = NULL
    WHERE occasion = oc;

  -- ***********************************************************
  -- 8. Finally, delete the occasion itself.
  -- ***********************************************************
  DELETE FROM public.occasions
    WHERE id = oc;

  RETURN;
END;
$$;
