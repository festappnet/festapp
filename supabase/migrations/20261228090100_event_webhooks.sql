-- Event-owned payment routing and private delivery core.
SET LOCAL lock_timeout='2s';
SET LOCAL statement_timeout='15s';
LOCK TABLE public.integration_webhook_subscriptions,public.integration_webhook_events,public.integration_webhook_deliveries,public.integration_webhook_commands IN ACCESS EXCLUSIVE MODE NOWAIT;
ALTER TABLE public.integration_webhook_subscriptions
 ALTER COLUMN actor DROP NOT NULL, ALTER COLUMN binding DROP NOT NULL, ALTER COLUMN expires_at DROP NOT NULL,
 ADD COLUMN IF NOT EXISTS owner text NOT NULL DEFAULT 'grant', ADD COLUMN IF NOT EXISTS label text,
 ADD COLUMN IF NOT EXISTS destination_host text, ADD COLUMN IF NOT EXISTS vault_secret uuid,
 ADD COLUMN IF NOT EXISTS last_served_at timestamptz;
ALTER TABLE public.integration_webhook_deliveries ADD COLUMN IF NOT EXISTS lease_authorized boolean NOT NULL DEFAULT false;
DO $$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.integration_webhook_subscriptions'::regclass AND conname='integration_webhook_owner_shape') THEN
  ALTER TABLE public.integration_webhook_subscriptions ADD CONSTRAINT integration_webhook_owner_shape CHECK(
   (owner='grant' AND actor IS NOT NULL AND binding IS NOT NULL AND expires_at IS NOT NULL
    AND label IS NULL AND destination_host IS NULL AND vault_secret IS NULL AND last_served_at IS NULL)
   OR (owner='occasion' AND actor IS NULL AND binding IS NULL AND unit IS NULL AND label IS NOT NULL AND destination_host IS NOT NULL
    AND event_types=ARRAY['net.festapp.order.payment_received.v1']::text[]
    AND ((state='deleted' AND expires_at IS NOT NULL AND vault_secret IS NULL)
      OR (state<>'deleted' AND expires_at IS NULL AND vault_secret IS NOT NULL))));
 END IF;
END $$;
CREATE INDEX IF NOT EXISTS integration_webhook_occasion_claim ON public.integration_webhook_subscriptions(last_served_at NULLS FIRST,id)
 WHERE owner='occasion' AND state='active';
CREATE INDEX IF NOT EXISTS integration_webhook_activity ON public.integration_webhook_deliveries(subscription,created_at DESC,id DESC);

-- SOURCE: user_permissions/operation_rules.sql
-- Private, immutable expression rules over verified facts. Resource predicates load
-- facts from live tables; the context owner reuses rows it already loaded in
-- the same request. Callers cannot execute these with fabricated role facts.
-- These expressions have no table lookup, mutable call, definer privilege or
-- unqualified function reference. Omitting SET lets PostgreSQL inline them.
-- Transactional command helpers keep their explicit search_path contract.
CREATE OR REPLACE FUNCTION public.active_membership(p_member boolean,p_demo boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT NOT p_demo AND coalesce(p_member,false);
$$;
CREATE OR REPLACE FUNCTION public.readable_membership(p_member boolean,p_demo boolean,p_demo_read boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT p_demo_read OR public.active_membership(p_member,p_demo);
$$;
CREATE OR REPLACE FUNCTION public.order_read_rule(p_member boolean,p_demo boolean,p_demo_read boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT public.readable_membership(p_member,p_demo,p_demo_read);
$$;
CREATE OR REPLACE FUNCTION public.order_write_rule(p_member boolean,p_demo boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT public.active_membership(p_member,p_demo);
$$;
CREATE OR REPLACE FUNCTION public.occasion_create_rule(p_manager boolean,p_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT p_manager OR p_editor;
$$;
CREATE OR REPLACE FUNCTION public.occasion_edit_rule(p_current_unit_editor boolean,p_target_unit_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT p_current_unit_editor AND p_target_unit_editor;
$$;
CREATE OR REPLACE FUNCTION public.order_delete_rule(p_unit_manager boolean,p_unit_editor boolean,p_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT p_unit_manager OR p_unit_editor OR p_admin;
$$;
CREATE OR REPLACE FUNCTION public.ticket_layout_rule(p_authenticated boolean,p_unit_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT p_authenticated AND coalesce(p_unit_editor,false);
$$;
CREATE OR REPLACE FUNCTION public.map_editor_read_rule(p_viewer boolean,p_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT p_viewer OR p_editor;
$$;
CREATE OR REPLACE FUNCTION public.occasion_users_write_rule(p_manager boolean,p_admin boolean,p_unit_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT p_manager OR p_admin OR p_unit_editor;
$$;
REVOKE ALL ON FUNCTION public.active_membership(boolean,boolean),
 public.readable_membership(boolean,boolean,boolean),
 public.order_read_rule(boolean,boolean,boolean),
 public.order_write_rule(boolean,boolean),
 public.occasion_create_rule(boolean,boolean),
 public.occasion_edit_rule(boolean,boolean),
 public.order_delete_rule(boolean,boolean,boolean),
 public.ticket_layout_rule(boolean,boolean),
 public.map_editor_read_rule(boolean,boolean),
 public.occasion_users_write_rule(boolean,boolean,boolean)
 FROM PUBLIC,anon,authenticated,service_role;
-- Historical SECURITY DEFINER boundaries are owned by postgres; granting this
-- trusted owner does not grant its member roles (anon/authenticated) execution.
GRANT EXECUTE ON FUNCTION public.active_membership(boolean,boolean),
 public.readable_membership(boolean,boolean,boolean),
 public.order_read_rule(boolean,boolean,boolean),
 public.order_write_rule(boolean,boolean),
 public.occasion_create_rule(boolean,boolean),
 public.occasion_edit_rule(boolean,boolean),
 public.order_delete_rule(boolean,boolean,boolean),
 public.ticket_layout_rule(boolean,boolean),
 public.map_editor_read_rule(boolean,boolean),
 public.occasion_users_write_rule(boolean,boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.unit_users_read_rule(p_manager boolean,p_editor boolean,p_viewer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT coalesce(p_manager,false) OR coalesce(p_editor,false) OR coalesce(p_viewer,false);
$$;
CREATE OR REPLACE FUNCTION public.participant_manage_rule(p_manager boolean,p_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT p_manager OR p_admin;
$$;
CREATE OR REPLACE FUNCTION public.administration_navigation_rule(p_demo_read boolean,p_editor boolean,p_manager boolean,p_unit_viewer boolean,p_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT p_demo_read OR p_editor OR p_manager OR coalesce(p_unit_viewer,false) OR p_admin;
$$;
REVOKE ALL ON FUNCTION public.unit_users_read_rule(boolean,boolean,boolean),
 public.participant_manage_rule(boolean,boolean),
 public.administration_navigation_rule(boolean,boolean,boolean,boolean,boolean)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.unit_users_read_rule(boolean,boolean,boolean),
 public.participant_manage_rule(boolean,boolean),
 public.administration_navigation_rule(boolean,boolean,boolean,boolean,boolean) TO postgres;

-- Feature policies consume the same verified, request-local membership facts.
CREATE OR REPLACE FUNCTION public.form_authoring_rule(p_editor boolean,p_unit_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_editor OR p_unit_editor; $$;
CREATE OR REPLACE FUNCTION public.form_catalog_read_rule(p_viewer boolean,p_order_reader boolean,p_author boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_viewer OR p_order_reader OR p_author; $$;
CREATE OR REPLACE FUNCTION public.form_copy_source_rule(p_viewer boolean,p_unit_viewer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_viewer,false) OR coalesce(p_unit_viewer,false); $$;
CREATE OR REPLACE FUNCTION public.scanner_settings_rule(p_authenticated boolean,p_editor boolean,p_order_writer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_authenticated AND (p_editor OR p_order_writer); $$;
CREATE OR REPLACE FUNCTION public.reception_enabled(p_features jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT pg_catalog.jsonb_path_exists(coalesce(p_features,'[]'::jsonb),'$[*] ? (@.code == "reception" && @.is_enabled == true)');
$$;
CREATE OR REPLACE FUNCTION public.reception_use_rule(p_enabled boolean,p_receptionist boolean,p_manager boolean,p_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_enabled AND (coalesce(p_receptionist,false) OR p_manager OR p_admin); $$;
REVOKE ALL ON FUNCTION public.form_authoring_rule(boolean,boolean),public.form_catalog_read_rule(boolean,boolean,boolean),
 public.form_copy_source_rule(boolean,boolean),public.scanner_settings_rule(boolean,boolean,boolean),
 public.reception_enabled(jsonb),public.reception_use_rule(boolean,boolean,boolean,boolean)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.form_authoring_rule(boolean,boolean),public.form_catalog_read_rule(boolean,boolean,boolean),
 public.form_copy_source_rule(boolean,boolean),public.scanner_settings_rule(boolean,boolean,boolean),
 public.reception_enabled(jsonb),public.reception_use_rule(boolean,boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.schedule_participants_read_rule(p_viewer boolean,p_editor boolean,p_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_viewer OR p_editor OR p_admin; $$;
REVOKE ALL ON FUNCTION public.schedule_participants_read_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.schedule_participants_read_rule(boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.schedule_feedback_read_rule(p_viewer boolean,p_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_viewer OR p_admin; $$;
REVOKE ALL ON FUNCTION public.schedule_feedback_read_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.schedule_feedback_read_rule(boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.participant_contacts_read_rule(p_editor boolean,p_manager boolean,p_approver boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_editor OR p_manager OR p_approver; $$;
REVOKE ALL ON FUNCTION public.participant_contacts_read_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.participant_contacts_read_rule(boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.group_assignments_write_rule(p_editor boolean,p_manager boolean,p_admin boolean,p_unit_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_editor OR public.occasion_users_write_rule(p_manager,p_admin,p_unit_editor); $$;
REVOKE ALL ON FUNCTION public.group_assignments_write_rule(boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.group_assignments_write_rule(boolean,boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.blueprint_write_rule(p_editor boolean,p_manager boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_editor OR p_manager; $$;
REVOKE ALL ON FUNCTION public.blueprint_write_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.blueprint_write_rule(boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.inventory_copy_target_rule(p_order_writer boolean,p_unit_manager boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_order_writer OR p_unit_manager; $$;
REVOKE ALL ON FUNCTION public.inventory_copy_target_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.inventory_copy_target_rule(boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.group_write_rule(p_editor boolean,p_group_admin boolean,p_writable boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_writable AND (p_editor OR coalesce(p_group_admin,false)); $$;
REVOKE ALL ON FUNCTION public.group_write_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.group_write_rule(boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.group_editor_read_rule(p_viewer boolean,p_editor boolean,p_group_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_viewer OR p_editor OR coalesce(p_group_admin,false); $$;
REVOKE ALL ON FUNCTION public.group_editor_read_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.group_editor_read_rule(boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.place_move_rule(p_editor boolean,p_group_admin boolean,p_private_place boolean,p_writable boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_writable AND (p_editor OR (coalesce(p_group_admin,false) AND p_private_place)); $$;
REVOKE ALL ON FUNCTION public.place_move_rule(boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.place_move_rule(boolean,boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.email_template_read_rule(p_viewer boolean,p_order_reader boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_viewer OR p_order_reader; $$;
REVOKE ALL ON FUNCTION public.email_template_read_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.email_template_read_rule(boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.email_template_write_rule(p_editor boolean,p_order_writer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_editor OR p_order_writer; $$;
REVOKE ALL ON FUNCTION public.email_template_write_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.email_template_write_rule(boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.unit_template_read_rule(p_manager boolean,p_editor boolean,p_viewer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_manager OR p_editor OR coalesce(p_viewer,false); $$;
REVOKE ALL ON FUNCTION public.unit_template_read_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.unit_template_read_rule(boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.occasion_media_upload_rule(p_editor boolean,p_order_writer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_editor OR p_order_writer; $$;
REVOKE ALL ON FUNCTION public.occasion_media_upload_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.occasion_media_upload_rule(boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.companion_assignment_rule(p_authenticated boolean,p_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_authenticated AND p_editor; $$;
REVOKE ALL ON FUNCTION public.companion_assignment_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.companion_assignment_rule(boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.occasion_editor_read_rule(p_viewer boolean,p_manager boolean,p_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT coalesce(p_viewer,false) OR coalesce(p_manager,false) OR coalesce(p_admin,false);
$$;
REVOKE ALL ON FUNCTION public.occasion_editor_read_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.occasion_editor_read_rule(boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.unit_landing_read_rule(p_admin boolean,p_viewer boolean,p_editor boolean,p_manager boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT coalesce(p_admin,false) OR coalesce(p_viewer,false) OR coalesce(p_editor,false) OR coalesce(p_manager,false);
$$;
REVOKE ALL ON FUNCTION public.unit_landing_read_rule(boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.unit_landing_read_rule(boolean,boolean,boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.unit_abuse_policy_read_rule(p_manager boolean,p_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_manager,false) OR coalesce(p_editor,false); $$;
REVOKE ALL ON FUNCTION public.unit_abuse_policy_read_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.unit_abuse_policy_read_rule(boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.client_activity_read_rule(p_manager boolean,p_unit_manager boolean,p_organization_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT coalesce(p_manager,false) OR coalesce(p_unit_manager,false) OR coalesce(p_organization_admin,false);
$$;
REVOKE ALL ON FUNCTION public.client_activity_read_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.client_activity_read_rule(boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.occasion_commit_read_rule(p_manager boolean,p_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_manager,false) OR coalesce(p_admin,false); $$;
REVOKE ALL ON FUNCTION public.occasion_commit_read_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.occasion_commit_read_rule(boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.client_commit_read_rule(p_occasion_access boolean,p_unit_access boolean,p_organization_access boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT coalesce(p_occasion_access,false) OR coalesce(p_unit_access,false) OR coalesce(p_organization_access,false);
$$;
REVOKE ALL ON FUNCTION public.client_commit_read_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.client_commit_read_rule(boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.occasion_context_read_rule(p_viewer boolean,p_manager boolean,p_member boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_viewer,false) OR coalesce(p_manager,false) OR coalesce(p_member,false); $$;
REVOKE ALL ON FUNCTION public.occasion_context_read_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.occasion_context_read_rule(boolean,boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.group_data_read_rule(p_viewer boolean,p_member boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_viewer,false) OR coalesce(p_member,false); $$;
REVOKE ALL ON FUNCTION public.group_data_read_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.group_data_read_rule(boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.group_members_read_rule(p_viewer boolean,p_editor boolean,p_member boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_viewer,false) OR coalesce(p_editor,false) OR coalesce(p_member,false); $$;
REVOKE ALL ON FUNCTION public.group_members_read_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.group_members_read_rule(boolean,boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.news_data_read_rule(p_public boolean,p_authenticated boolean,p_viewer boolean,p_manager boolean,p_admin boolean,p_member boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT p_public OR p_authenticated AND (coalesce(p_viewer,false) OR coalesce(p_manager,false) OR coalesce(p_admin,false) OR coalesce(p_member,false));
$$;
REVOKE ALL ON FUNCTION public.news_data_read_rule(boolean,boolean,boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.news_data_read_rule(boolean,boolean,boolean,boolean,boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.public_publication_actor_rule(p_editor boolean,p_admin boolean,p_unit_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_editor,false) OR coalesce(p_admin,false) OR coalesce(p_unit_editor,false); $$;
REVOKE ALL ON FUNCTION public.public_publication_actor_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.public_publication_actor_rule(boolean,boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.reviewed_blueprint_write_rule(p_regular boolean,p_demo boolean,p_raw_editor boolean,p_raw_manager boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT p_regular OR p_demo AND public.blueprint_write_rule(coalesce(p_raw_editor,false),coalesce(p_raw_manager,false)); $$;
REVOKE ALL ON FUNCTION public.reviewed_blueprint_write_rule(boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.reviewed_blueprint_write_rule(boolean,boolean,boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.event_attendance_read_rule(p_event_allowed boolean,p_viewer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_event_allowed,false) OR coalesce(p_viewer,false); $$;
REVOKE ALL ON FUNCTION public.event_attendance_read_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.event_attendance_read_rule(boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.unit_legal_profile_read_rule(p_manager boolean,p_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_manager,false) OR coalesce(p_admin,false); $$;
REVOKE ALL ON FUNCTION public.unit_legal_profile_read_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.unit_legal_profile_read_rule(boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.occasion_directory_read_rule(p_viewer boolean,p_order_viewer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_viewer,false) OR coalesce(p_order_viewer,false); $$;
REVOKE ALL ON FUNCTION public.occasion_directory_read_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.occasion_directory_read_rule(boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.unit_discovery_rule(p_editor boolean,p_manager boolean,p_viewer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_editor,false) OR coalesce(p_manager,false) OR coalesce(p_viewer,false); $$;
REVOKE ALL ON FUNCTION public.unit_discovery_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.unit_discovery_rule(boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.occasion_staff_navigation_rule(p_manager boolean,p_editor boolean,p_viewer boolean,p_order_editor boolean,p_order_viewer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_manager,false) OR coalesce(p_editor,false) OR coalesce(p_viewer,false) OR coalesce(p_order_editor,false) OR coalesce(p_order_viewer,false); $$;
REVOKE ALL ON FUNCTION public.occasion_staff_navigation_rule(boolean,boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.occasion_staff_navigation_rule(boolean,boolean,boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.operator_occasion_discovery_rule(p_unit_editor boolean,p_unit_manager boolean,p_unit_viewer boolean,p_manager boolean,p_editor boolean,p_viewer boolean,p_order_viewer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_unit_editor,false) OR coalesce(p_unit_manager,false) OR coalesce(p_unit_viewer,false) OR coalesce(p_manager,false) OR coalesce(p_editor,false) OR coalesce(p_viewer,false) OR coalesce(p_order_viewer,false); $$;
REVOKE ALL ON FUNCTION public.operator_occasion_discovery_rule(boolean,boolean,boolean,boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.operator_occasion_discovery_rule(boolean,boolean,boolean,boolean,boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.context_private_access_rule(p_viewer boolean,p_order_viewer boolean,p_unit_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_viewer,false) OR coalesce(p_order_viewer,false) OR coalesce(p_unit_editor,false); $$;
REVOKE ALL ON FUNCTION public.context_private_access_rule(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.context_private_access_rule(boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.unit_workspace_navigation_rule(p_listed boolean,p_editor boolean,p_manager boolean,p_viewer boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_listed,false) OR coalesce(p_editor,false) OR coalesce(p_manager,false) OR coalesce(p_viewer,false); $$;
REVOKE ALL ON FUNCTION public.unit_workspace_navigation_rule(boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.unit_workspace_navigation_rule(boolean,boolean,boolean,boolean) TO postgres;

-- Adding members preserves the older group-admin alternative, independently
-- from editing a group's configuration and its demo write restriction.
CREATE OR REPLACE FUNCTION public.group_members_write_rule(p_editor boolean,p_group_admin boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_editor,false) OR coalesce(p_group_admin,false); $$;
REVOKE ALL ON FUNCTION public.group_members_write_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.group_members_write_rule(boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.group_places_read_rule(p_authenticated boolean,p_member boolean,p_editor boolean,p_viewer boolean,p_demo boolean,p_demo_read boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT coalesce(p_authenticated,false) AND (coalesce(p_member,false) OR coalesce(p_editor,false) OR coalesce(p_viewer,false))
   AND (NOT p_demo OR coalesce(p_demo_read,false));
$$;
REVOKE ALL ON FUNCTION public.group_places_read_rule(boolean,boolean,boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.group_places_read_rule(boolean,boolean,boolean,boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.occasion_list_read_rule(p_viewer boolean,p_unit_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_viewer,false) OR coalesce(p_unit_editor,false); $$;
REVOKE ALL ON FUNCTION public.occasion_list_read_rule(boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.occasion_list_read_rule(boolean,boolean) TO postgres;
CREATE OR REPLACE FUNCTION public.demo_own_work_rule(p_unit_manager boolean,p_unit_editor boolean,p_occasion_manager boolean,p_occasion_editor boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT public.occasion_create_rule(p_unit_manager,p_unit_editor) OR public.blueprint_write_rule(p_occasion_editor,p_occasion_manager);
$$;
REVOKE ALL ON FUNCTION public.demo_own_work_rule(boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.demo_own_work_rule(boolean,boolean,boolean,boolean) TO postgres;

-- Closed-occasion enrolment combines the target's existing unit membership
-- with the actor's canonical participant-management decision. Target role
-- propagation remains separate and never copies the actor's privileges.
CREATE OR REPLACE FUNCTION public.closed_occasion_enrolment_rule(p_target_manager boolean,p_target_editor boolean,p_target_viewer boolean,p_actor_can_manage boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT public.unit_discovery_rule(p_target_editor,p_target_manager,p_target_viewer) OR coalesce(p_actor_can_manage,false);
$$;
REVOKE ALL ON FUNCTION public.closed_occasion_enrolment_rule(boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.closed_occasion_enrolment_rule(boolean,boolean,boolean,boolean) TO postgres;

-- Navigation admission preserves the original flag; data operations remain separate.
CREATE OR REPLACE FUNCTION public.schedule_entry_navigation_rule(p_approver boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_approver,false); $$;
REVOKE ALL ON FUNCTION public.schedule_entry_navigation_rule(boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.schedule_entry_navigation_rule(boolean) TO postgres;

-- Navigation admission preserves the original flag; data operations remain separate.
CREATE OR REPLACE FUNCTION public.cleaning_crew_navigation_rule(p_crew boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT coalesce(p_crew,false); $$;
REVOKE ALL ON FUNCTION public.cleaning_crew_navigation_rule(boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.cleaning_crew_navigation_rule(boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.event_webhook_manage_rule(p_actor boolean,p_demo boolean,p_same_organization boolean,p_manage_orders boolean,p_edit_occasion boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path=public,extensions AS $$
 SELECT coalesce(p_actor,false) AND NOT coalesce(p_demo,true) AND coalesce(p_same_organization,false)
  AND coalesce(p_manage_orders,false) AND coalesce(p_edit_occasion,false);
$$;
REVOKE ALL ON FUNCTION public.event_webhook_manage_rule(boolean,boolean,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: user_permissions/webhook_operations.sql
CREATE OR REPLACE FUNCTION public.can_manage_webhooks(p_occasion bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.can_read_orders(p_occasion) AND public.can_write_orders(p_occasion);
$$;
REVOKE ALL ON FUNCTION public.can_manage_webhooks(bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.can_manage_webhooks(bigint) TO authenticated;

CREATE OR REPLACE FUNCTION public.can_manage_event_webhooks(p_occasion bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_manage_rule(auth.uid() IS NOT NULL,public.is_demo_occasion(p_occasion),
  EXISTS(SELECT 1 FROM public.occasions o JOIN public.user_info u ON u.organization=o.organization AND u.id=auth.uid() WHERE o.id=p_occasion),
  public.can_manage_webhooks(p_occasion),public.can_edit_occasion(p_occasion));
$$;
REVOKE ALL ON FUNCTION public.can_manage_event_webhooks(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.can_manage_event_webhooks(bigint) TO authenticated;

-- SOURCE: user_permissions/context_capabilities.sql
-- Generated by automation/generate_authorization_projection.py from authored SQL rules.
-- Stable capability IDs. The context owner supplies its already-loaded,
-- identity-bound rows from this request, never a cache or caller role claims.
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
    'orders.webhooks.write',public.can_manage_event_webhooks(p_occasion),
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
REVOKE ALL ON FUNCTION public.get_context_capabilities_v1(bigint,public.occasion_users,public.unit_users,boolean,boolean,boolean,boolean,boolean,boolean,boolean)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_context_capabilities_v1(bigint,public.occasion_users,public.unit_users,boolean,boolean,boolean,boolean,boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.get_user_groups_for_context_internal_v1(
 p_occasion bigint,p_editor boolean,p_viewer boolean,p_writable boolean)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT coalesce(jsonb_object_agg(g.id,jsonb_build_object(
 'id',g.id,'title',g.title,'type',g.type,'place',g.place,'description',g.description,
 'occasion',g.occasion,'data',g.data,'is_admin',mine.is_admin,
 'capabilities',jsonb_build_object(
 'groups.write',public.group_write_rule(p_editor,mine.is_admin,p_writable),
 'groups.editor.read',public.group_editor_read_rule(p_viewer,p_editor,mine.is_admin),
 'map.place.move',public.place_move_rule(p_editor,mine.is_admin,coalesce(p.type='group' AND p.is_hidden,false),p_writable)))),
 '{}'::jsonb)
 FROM public.user_groups mine JOIN public.user_group_info g ON g.id=mine."group"
 LEFT JOIN public.places p ON p.id=g.place AND p.occasion=g.occasion
 WHERE mine."user"=auth.uid() AND g.occasion=p_occasion;
$$;
REVOKE ALL ON FUNCTION public.get_user_groups_for_context_internal_v1(bigint,boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_user_groups_for_context_internal_v1(bigint,boolean,boolean,boolean) TO postgres;

CREATE OR REPLACE FUNCTION public.get_sign_in_recipient_context_v1(p_user uuid,p_occasion bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 RETURN (SELECT jsonb_build_object('data',m.data,'is_editor',m.is_editor,
  'is_editor_view',m.is_editor_view,'is_manager',m.is_manager,
  'capabilities',jsonb_build_object(
    'emails.team_access_notice',public.team_access_notice_rule(m.is_editor,m.is_editor_view,m.is_manager)))
 FROM public.occasion_users m WHERE m."user"=p_user AND m.occasion=p_occasion);
END $$;
REVOKE ALL ON FUNCTION public.get_sign_in_recipient_context_v1(uuid,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_sign_in_recipient_context_v1(uuid,bigint) TO service_role;

CREATE OR REPLACE FUNCTION public.bank_context_capabilities(p_admin boolean,p_unit_manager boolean,p_demo boolean)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_object(
    'bank_accounts.write',public.bank_account_write_rule(p_admin,p_unit_manager,p_demo),
    'bank_accounts.users.write',public.bank_account_write_rule(p_admin,p_unit_manager,p_demo),
    'bank_sync.manage',public.bank_account_write_rule(p_admin,p_unit_manager,p_demo),
    'bank_transactions.manage',public.bank_account_write_rule(p_admin,p_unit_manager,p_demo));
$$;
REVOKE ALL ON FUNCTION public.bank_context_capabilities(boolean,boolean,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.bank_context_capabilities(boolean,boolean,boolean) TO postgres;

-- Organization administration has its own scope, including a unit-only
-- context. Occasion demo administration does not substitute for this fact.
CREATE OR REPLACE FUNCTION public.organization_context_capabilities(p_admin boolean)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_object(
   'organization.settings.write',coalesce(p_admin,false));
$$;
REVOKE ALL ON FUNCTION public.organization_context_capabilities(boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.organization_context_capabilities(boolean) TO postgres;

-- SOURCE: others/get_ticket_layout_write_contract_v1.sql
-- Generated by automation/generate_ticket_layout_write_contract.py.
-- A readiness probe, not a write dispatcher or a grant to any new executor.
CREATE OR REPLACE FUNCTION public.get_ticket_layout_write_contract_v1()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE ready boolean;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.user_info WHERE id=auth.uid()) THEN
  RAISE insufficient_privilege USING MESSAGE='authenticated user required'; END IF;
 SELECT coalesce(bool_and(p.oid IS NOT NULL AND md5(btrim(p.prosrc,E' \n\r\t'))=expected.body_md5
  AND p.prosecdef=expected.definer AND (EXISTS(SELECT 1 FROM unnest(p.proconfig) setting
   WHERE regexp_replace(setting,'[[:space:]]','','g')='search_path=public,extensions')=expected.needs_path)),false)
 INTO ready FROM (VALUES
  ('public.active_membership(boolean,boolean)','2dd31a8b531c745b2ed16af90e0260ea',false,false),
  ('public.administration_navigation_rule(boolean,boolean,boolean,boolean,boolean)','7a9559975e19ae53e8b15a23a4b8b68a',false,false),
  ('public.blueprint_write_rule(boolean,boolean)','0c68680b6879b48966f2bf3bc0210d37',false,false),
  ('public.can_create_occasion(bigint)','f13b39c68d18a53dbb79125c23d7dc23',true,true),
  ('public.can_delete_orders(bigint)','8db8081db5e65a6948f4cefe1b109f93',true,true),
  ('public.can_edit_occasion(bigint,bigint)','af8850fc3a3bed9a06274880669c340d',true,true),
  ('public.can_edit_ticket_layout(bigint)','bb45fdb1e72cd16860e9719c8f9ab84f',true,true),
  ('public.can_edit_ticket_layout_as_actor_internal_v1(uuid,bigint)','f6ee7e318387522f6146e13b3c4854f7',true,true),
  ('public.can_manage_occasion_participants(bigint)','8cb3dd4327ae5c9302da134994dd5d07',true,true),
  ('public.can_manage_unit_users(bigint)','700c32f30396d2bc5bb21553c2f42ca8',true,true),
  ('public.can_preview_ticket_readonly(bigint)','48efb47c1529b5106cbab4edf641fd0a',true,true),
  ('public.can_read_information_editor_bundle(bigint)','ba203be730cbf9acca46c0b3e63363ad',true,true),
  ('public.can_read_map_editor_bundle(bigint)','02c9fbcfcd61c8598e88407a9f3070fa',true,true),
  ('public.can_read_orders(bigint)','795b29c048acb37bc949683bfc586f43',true,true),
  ('public.can_read_ticket_layout(bigint)','50105a20a0ff5d89389f80e5dd9f891c',true,true),
  ('public.can_read_unit_users(bigint)','76b08038f169406ba1ba56652e44608e',true,true),
  ('public.can_write_orders(bigint)','680cbd3862cc0f6abc89d7d2497c7fb1',true,true),
  ('public.can_write_orders_as_actor_internal(uuid,bigint)','064d9d9fe95cfbb62ccbe39efa120a62',false,false),
  ('public.cleaning_crew_navigation_rule(boolean)','30e845096d248f7112e1d570bb489e6a',false,false),
  ('public.client_activity_read_rule(boolean,boolean,boolean)','002ce7bce477126bcdab9e94db022734',false,false),
  ('public.client_commit_read_rule(boolean,boolean,boolean)','229306cbca2f8a160f4d66b2598fc127',false,false),
  ('public.closed_occasion_enrolment_rule(boolean,boolean,boolean,boolean)','9f7f53c36711c06eb5a130dc339b325b',false,false),
  ('public.companion_assignment_rule(boolean,boolean)','7d53e2d7e2196b118c29f85cc90d0ab2',false,false),
  ('public.context_private_access_rule(boolean,boolean,boolean)','a187283398f1802a1b79b46963ff98b6',false,false),
  ('public.demo_own_work_rule(boolean,boolean,boolean,boolean)','3dd99e356714a2005743f678f09f7ae9',false,false),
  ('public.email_template_read_rule(boolean,boolean)','6501d868e3a245da411c8685a6c39406',false,false),
  ('public.email_template_write_rule(boolean,boolean)','ace7a31980f690d9f854ab8c0474ae25',false,false),
  ('public.event_attendance_read_rule(boolean,boolean)','e85f194d54fb7db63b079e5d689de085',false,false),
  ('public.event_webhook_manage_rule(boolean,boolean,boolean,boolean,boolean)','6cbd4577fdb13b269e995cc438221474',false,true),
  ('public.form_authoring_rule(boolean,boolean)','378d42348079d8d5df8ed0d914f5d007',false,false),
  ('public.form_catalog_read_rule(boolean,boolean,boolean)','7a7263f988a28c0272c14f0234b12563',false,false),
  ('public.form_copy_source_rule(boolean,boolean)','0fff049746a86488382290a67c8c9838',false,false),
  ('public.group_assignments_write_rule(boolean,boolean,boolean,boolean)','0221c1b7823f38a4d5afa4abe5e0912f',false,false),
  ('public.group_data_read_rule(boolean,boolean)','a5a4e0f5924790a0c9e68e79bc606a1e',false,false),
  ('public.group_editor_read_rule(boolean,boolean,boolean)','c1fd67eb4de0001ed5aaffb65d36b437',false,false),
  ('public.group_members_read_rule(boolean,boolean,boolean)','c8e7fdf47b08fac95a18ed026d4d07bc',false,false),
  ('public.group_members_write_rule(boolean,boolean)','46f6cef5344290b2caf0182185c3ce4e',false,false),
  ('public.group_places_read_rule(boolean,boolean,boolean,boolean,boolean,boolean)','937805bab351b685970512e7f5e6f285',false,false),
  ('public.group_write_rule(boolean,boolean,boolean)','3dd26a325ee3dd2e391136570cbc5f60',false,false),
  ('public.inventory_copy_target_rule(boolean,boolean)','604bd24712dc418a35616de6d38e0578',false,false),
  ('public.map_editor_read_rule(boolean,boolean)','3f4dc9022d50562b6a48d6e46b0c5928',false,false),
  ('public.merge_ticket_appearance_internal_v1(bigint,jsonb,jsonb)','90f400969c6f3faa1c01cda12c36d96b',false,true),
  ('public.merge_ticket_layout_features(jsonb,jsonb,jsonb,boolean)','d8c6d2e6a64880af2fa1e5553dbf85f5',false,true),
  ('public.news_data_read_rule(boolean,boolean,boolean,boolean,boolean,boolean)','f68f00938a5a8efee47af7edc0062f94',false,false),
  ('public.occasion_commit_read_rule(boolean,boolean)','f85d72057735264187b467f21764e2d9',false,false),
  ('public.occasion_context_read_rule(boolean,boolean,boolean)','b54f8cf02bc1580acba23e2497d1cc9f',false,false),
  ('public.occasion_create_rule(boolean,boolean)','faa2f799767b4c9edb52c58944b4a66b',false,false),
  ('public.occasion_directory_read_rule(boolean,boolean)','d4937332739a00292987baae5b876b2b',false,false),
  ('public.occasion_edit_rule(boolean,boolean)','1d4987935db34cc6011f633ef3f6f291',false,false),
  ('public.occasion_editor_read_rule(boolean,boolean,boolean)','1702aa0f9d1003c29f02ef70a017dee6',false,false),
  ('public.occasion_list_read_rule(boolean,boolean)','7ecb040f0c43bb540a15e2ab868ac31e',false,false),
  ('public.occasion_media_upload_rule(boolean,boolean)','ace7a31980f690d9f854ab8c0474ae25',false,false),
  ('public.occasion_staff_navigation_rule(boolean,boolean,boolean,boolean,boolean)','6c7cfeabfb173e0283543f575272d4d8',false,false),
  ('public.occasion_users_write_rule(boolean,boolean,boolean)','2a1ee1bc8a910030a6010ff778df7bc4',false,false),
  ('public.operator_occasion_discovery_rule(boolean,boolean,boolean,boolean,boolean,boolean,boolean)','939699b1b32832f4e2ad0c3af5f22210',false,false),
  ('public.order_delete_rule(boolean,boolean,boolean)','6fdbd70c92f774e10d2be6e0e30eb219',false,false),
  ('public.order_editor_membership_as_actor_internal(uuid,bigint)','aa05414eef3f73d8792cdaaa22023c39',false,false),
  ('public.order_read_rule(boolean,boolean,boolean)','d8acd43d69e2797bbd63063512eb4e69',false,false),
  ('public.order_write_rule(boolean,boolean)','4dd2fa01cd16e5c36983aa7aeb280d3f',false,false),
  ('public.participant_contacts_read_rule(boolean,boolean,boolean)','c371f5c035213b1fd9c8a5f15ba3c6e3',false,false),
  ('public.participant_manage_rule(boolean,boolean)','2ddebfa1df2bdd7becf910d5b619a3c0',false,false),
  ('public.place_move_rule(boolean,boolean,boolean,boolean)','73f870eaea9c56088435b4d80cbf5315',false,false),
  ('public.public_publication_actor_rule(boolean,boolean,boolean)','47ad63e39013d34b5a4105a18f04457d',false,false),
  ('public.readable_membership(boolean,boolean,boolean)','057c3a891e1c41c9b77dc8af67983e20',false,false),
  ('public.reception_enabled(jsonb)','0844ea35e4e7bfad821b8f09f81e8fbb',false,false),
  ('public.reception_use_rule(boolean,boolean,boolean,boolean)','99350a72fb204f5160cb72714b85882c',false,false),
  ('public.reviewed_blueprint_write_rule(boolean,boolean,boolean,boolean)','53eb537fe636ad48274e61bafb683e4a',false,false),
  ('public.save_occasion_client_sync_v1(bigint,uuid,bigint,jsonb)','56bf52d069b80a2ffa254509afdaa5a1',true,true),
  ('public.save_occasion_domain_command_internal_v1(bigint,uuid,bigint,jsonb)','2787b20708effd629dbfa16f72b03517',true,true),
  ('public.save_occasion_legacy_facade_internal_v1(jsonb)','eda19f32835616334b3adc0f4d2cd2f6',true,true),
  ('public.scanner_settings_rule(boolean,boolean,boolean)','2b1717b65933cede78c39b44f5d6230d',false,false),
  ('public.schedule_entry_navigation_rule(boolean)','f0258b7a3cc8e3a024dee1a96d34d407',false,false),
  ('public.schedule_feedback_read_rule(boolean,boolean)','a546bbfc24dce06e231e832a11ddb4b4',false,false),
  ('public.schedule_participants_read_rule(boolean,boolean,boolean)','7f6977ddb21f0e2044e154b4428275d1',false,false),
  ('public.ticket_delivery_mode(jsonb)','c2590b2701840fc3cba0df9e8d0359cd',false,true),
  ('public.ticket_layout_rule(boolean,boolean)','8bc8e0cd6a5a45d10d57f79cec655768',false,false),
  ('public.ticket_layout_uses_product_type(bigint,bigint)','dddc7962230734dd5835601b455d8bb4',false,true),
  ('public.ticket_wallet_enabled(jsonb)','ccbb73fd52b030315763e2be50b8e7a7',false,true),
  ('public.ticket_wallet_fingerprint(bigint)','e5418eafc472dc4076cf366b2e82df82',true,true),
  ('public.ticket_wallet_ready(bigint)','25dc8cba98b32f00f8f0980b207fa197',true,true),
  ('public.unit_abuse_policy_read_rule(boolean,boolean)','42fc89183ec978eccce36173bc6c3a50',false,false),
  ('public.unit_discovery_rule(boolean,boolean,boolean)','d49526989a25babf6f7ca9ba34b3061c',false,false),
  ('public.unit_landing_read_rule(boolean,boolean,boolean,boolean)','14e7808464b1206a6842240b8db567ff',false,false),
  ('public.unit_legal_profile_read_rule(boolean,boolean)','f85d72057735264187b467f21764e2d9',false,false),
  ('public.unit_template_read_rule(boolean,boolean,boolean)','a22a3f456bfac47bcc58b72c2ec5f75f',false,false),
  ('public.unit_users_read_rule(boolean,boolean,boolean)','a7131760aa20a35fa57d63f718037a34',false,false),
  ('public.unit_workspace_navigation_rule(boolean,boolean,boolean,boolean)','5ba3417d0406073b8ce9421770304558',false,false),
  ('public.update_occasion(jsonb)','0425e6f46c20d2c30a2ffd054619b2b0',true,true),
  ('public.update_occasion_182(jsonb)','bdcda71506ac0abb50a466bb18eb1cc7',true,true),
  ('public.update_occasion_203(jsonb)','916b23b47758d87e478b3b7d84a50ee2',true,true),
  ('public.update_occasion_internal_v1(jsonb)','718fe011244e84b52ab5ac375fa8378f',true,true),
  ('public.validate_ticket_layout(jsonb)','a69c5ebb2b3e7dcf241202182c4dfa4a',false,true),
  ('public.validate_ticket_layout_references(bigint,jsonb)','aad01d93c9f0a7035efa243caa3d5a20',false,true),
  ('public.validate_ticket_wallet_appearance(jsonb)','bdcc55cb2a986056fbae005acee1990c',false,true)
 ) expected(signature,body_md5,definer,needs_path)
 LEFT JOIN pg_proc p ON p.oid=to_regprocedure(expected.signature);
 ready:=ready AND NOT EXISTS(
  SELECT 1 FROM (VALUES('authenticated'),('anon')) actor(role_name)
  WHERE has_table_privilege(actor.role_name,'public.occasions','INSERT,UPDATE,DELETE,TRUNCATE')
   OR has_any_column_privilege(actor.role_name,'public.occasions','INSERT,UPDATE'))
 AND NOT EXISTS(SELECT 1 FROM (VALUES
  ('public.update_occasion_internal_v1(jsonb)'),
  ('public.save_occasion_domain_command_internal_v1(bigint,uuid,bigint,jsonb)'),
  ('public.save_occasion_legacy_facade_internal_v1(jsonb)')
 ) private(signature) WHERE has_function_privilege('authenticated',to_regprocedure(private.signature),'EXECUTE'))
 AND NOT EXISTS(SELECT 1 FROM (VALUES
  ('public.update_occasion(jsonb)'),('public.update_occasion_203(jsonb)'),('public.update_occasion_182(jsonb)'),
  ('public.save_occasion_client_sync_v1(bigint,uuid,bigint,jsonb)')
 ) boundary(signature) WHERE NOT has_function_privilege('authenticated',to_regprocedure(boundary.signature),'EXECUTE')
 OR has_function_privilege('anon',to_regprocedure(boundary.signature),'EXECUTE'));
 RETURN jsonb_build_object('family','ticket_layouts','contractVersion',1,'ready',coalesce(ready,false));
END $$;
REVOKE ALL ON FUNCTION public.get_ticket_layout_write_contract_v1() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_ticket_layout_write_contract_v1() TO authenticated;

-- SOURCE: integration_webhooks/event_webhook_admin.sql
CREATE OR REPLACE FUNCTION public.event_webhook_url_host_internal(p_url text)
RETURNS text LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE authority text; host text;
BEGIN
 IF p_url IS NULL OR length(p_url)>2048 OR octet_length(p_url)<>length(p_url) OR p_url ~ '[^!-~]' OR p_url !~* '^https://' OR position('#' IN p_url)>0
  OR position(chr(92) IN p_url)>0 THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook destination'; END IF;
 authority:=split_part(regexp_replace(p_url,'^https://','','i'),'/',1);
 authority:=split_part(authority,'?',1);
 IF authority ~ '[@%]' THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook destination'; END IF;
 host:=lower(regexp_replace(authority,':443$',''));
 IF host !~ '^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$' OR position('.' IN host)=0 OR host ~ '(^|\.)(localhost|local|internal)$'
  OR host ~ '(^|\.)([0-9]+|0x[0-9a-f]+)$' THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook destination'; END IF;
 RETURN host;
END $$;
REVOKE ALL ON FUNCTION public.event_webhook_url_host_internal(text) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.event_webhook_vault_internal(p_action text,p_id uuid,p_value jsonb,p_name text)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE result jsonb; secret_id uuid;
BEGIN
 IF p_action='read' THEN
  SELECT decrypted_secret::jsonb INTO STRICT result FROM vault.decrypted_secrets WHERE id=p_id;
 ELSIF p_action='write' THEN
  IF p_id IS NULL THEN
   SELECT vault.create_secret(p_value::text,p_name) INTO secret_id; result:=to_jsonb(secret_id);
  ELSE PERFORM vault.update_secret(p_id,p_value::text); result:=to_jsonb(p_id); END IF;
 ELSIF p_action='delete' THEN DELETE FROM vault.secrets WHERE id=p_id;
 ELSE RAISE EXCEPTION 'invalid vault operation'; END IF;
 RETURN result;
EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='webhook delivery unavailable';
END $$;
REVOKE ALL ON FUNCTION public.event_webhook_vault_internal(text,uuid,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.event_webhook_ready_internal()
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM public.event_webhook_worker_keys WHERE revoked_at IS NULL AND last_seen_at>statement_timestamp()-interval '5 minutes');
$$;
REVOKE ALL ON FUNCTION public.event_webhook_ready_internal() FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.event_webhook_queued_internal(p_id uuid)
RETURNS bigint LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT count(*) FROM public.integration_webhook_events e JOIN public.integration_webhook_subscriptions s ON s.id=p_id
 WHERE e.payment_recipients @> ARRAY[p_id] AND e.body IS NOT NULL AND e.created_at>statement_timestamp()-interval '7 days'
  AND e.occasion=s.occasion AND e.organization=s.organization AND (s.form IS NULL OR e.form=s.form)
  AND NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d WHERE d.subscription=p_id AND d.event=e.id);
$$;
REVOKE ALL ON FUNCTION public.event_webhook_queued_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.event_webhook_dto_internal(p_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',s.id,'label',s.label,'destinationHost',s.destination_host,'formId',s.form,'formTitle',CASE WHEN f.id IS NOT NULL THEN coalesce(nullif(trim(f.title),''),'#'||f.id) END,
  'state',s.state,'version',s.version,'createdAt',s.created_at,
  'previousKeyExpiresAt',(SELECT a.detail->'previousKeyExpiresAt' FROM public.integration_webhook_audit a
    WHERE a.occasion=s.occasion AND a.subscription=s.id AND a.action='secret_rotated'
     AND (a.detail->>'previousKeyExpiresAt')::timestamptz>statement_timestamp() ORDER BY a.at DESC,a.id DESC LIMIT 1),
  'queued',(SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=s.id AND state IN ('pending','leased'))+public.event_webhook_queued_internal(s.id),
  'succeeded',(SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=s.id AND state='succeeded' AND created_at>statement_timestamp()-interval '30 days'),
  'failed',(SELECT count(*) FROM public.integration_webhook_deliveries WHERE subscription=s.id AND state IN ('blocked','exhausted') AND created_at>statement_timestamp()-interval '30 days'),
  'lastAttemptAt',last_attempt.at,'lastStatus',last_attempt.status,'lastError',last_attempt.error)
 FROM public.integration_webhook_subscriptions s LEFT JOIN public.forms f ON f.id=s.form
 LEFT JOIN LATERAL (SELECT h->>'at' AS at,h->'status' AS status,h->'error' AS error FROM public.integration_webhook_deliveries d,
   LATERAL jsonb_array_elements(d.history) h WHERE d.subscription=s.id ORDER BY (h->>'at')::timestamptz DESC LIMIT 1) last_attempt ON true
 WHERE s.id=p_id AND s.owner='occasion';
$$;
REVOKE ALL ON FUNCTION public.event_webhook_dto_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_event_webhooks(p_occasion bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 IF public.can_manage_event_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 RETURN jsonb_build_object('ready',public.event_webhook_ready_internal(),'limit',10,
  'forms',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'title',coalesce(nullif(trim(title),''),'#'||id)) ORDER BY id),'[]') FROM public.forms WHERE occasion=p_occasion),
  'webhooks',(SELECT coalesce(jsonb_agg(public.event_webhook_dto_internal(id) ORDER BY created_at,id),'[]')
   FROM public.integration_webhook_subscriptions WHERE owner='occasion' AND occasion=p_occasion AND organization=(SELECT organization FROM public.occasions WHERE id=p_occasion) AND state<>'deleted'));
END $$;
REVOKE ALL ON FUNCTION public.get_event_webhooks(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_event_webhooks(bigint) TO authenticated;

CREATE OR REPLACE FUNCTION public.event_webhook_command_internal(p_occasion bigint,p_command uuid,p_id uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE s public.integration_webhook_subscriptions; receipt public.integration_webhook_audit; org bigint; form_id bigint;
 n timestamptz; h text; result jsonb; secret text; value jsonb; vault_id uuid; host text; ev uuid; delivery_id uuid; overlap timestamptz;
BEGIN
 IF public.can_manage_event_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 IF p_action IS NULL OR p_action NOT IN ('created','paused','resumed','secret_rotated','tested','deleted') THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook command'; END IF;
 IF p_command IS NULL OR p_id IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='webhook command identity required'; END IF;
 -- Match event settings and form deletion: form, occasion, then subscription.
 IF p_action='created' THEN form_id:=(p_input->>'form')::bigint;
 ELSE SELECT form INTO form_id FROM public.integration_webhook_subscriptions WHERE id=p_id AND owner='occasion' AND occasion=p_occasion; END IF;
 IF form_id IS NOT NULL THEN
  PERFORM 1 FROM public.forms WHERE id=form_id AND occasion=p_occasion FOR KEY SHARE;
  IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='webhook form unavailable'; END IF;
 END IF;
 SELECT organization INTO org FROM public.occasions WHERE id=p_occasion FOR KEY SHARE;
 IF NOT FOUND THEN RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 IF p_action IN ('created','tested') THEN PERFORM pg_advisory_xact_lock(hashtextextended('event-webhooks:'||p_occasion,0)); END IF;
 SELECT * INTO s FROM public.integration_webhook_subscriptions WHERE id=p_id AND owner='occasion' AND occasion=p_occasion FOR NO KEY UPDATE;
 IF public.can_manage_event_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 IF s.id IS NOT NULL AND s.organization<>org THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 n:=clock_timestamp();
 h:=encode(extensions.digest(convert_to(jsonb_build_array(p_action,p_id,p_input)::text,'UTF8'),'sha256'),'hex');
 SELECT * INTO receipt FROM public.integration_webhook_audit WHERE occasion=p_occasion AND command=p_command;
 IF FOUND THEN
  IF receipt.actor IS DISTINCT FROM auth.uid() OR receipt.action<>p_action OR receipt.subscription<>p_id OR receipt.detail->>'hash'<>h THEN
   RAISE invalid_parameter_value USING MESSAGE='webhook command changed'; END IF;
  IF p_action='deleted' THEN RETURN '{"deleted":true,"replayed":true}'; END IF;
  IF s.id IS NULL OR s.state='deleted' THEN RAISE invalid_parameter_value USING MESSAGE='webhook command expired'; END IF;
  IF p_action IN ('created','secret_rotated') THEN
   IF s.version IS DISTINCT FROM (receipt.detail->>'version')::integer OR receipt.at<=n-interval '15 minutes' THEN
    RAISE invalid_parameter_value USING MESSAGE='webhook command expired'; END IF;
   value:=public.event_webhook_vault_internal('read',s.vault_secret,NULL,NULL);
   RETURN jsonb_build_object('webhook',public.event_webhook_dto_internal(s.id),'signingSecret',value#>>'{keys,0,key}','replayed',true);
  END IF;
  IF p_action='tested' THEN RETURN jsonb_build_object('deliveryId',receipt.detail->'deliveryId','replayed',true); END IF;
  RETURN jsonb_build_object('webhook',public.event_webhook_dto_internal(s.id),'replayed',true);
 END IF;
 IF p_action='created' THEN
  IF s.id IS NOT NULL OR EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE id=p_id) THEN RAISE invalid_parameter_value USING MESSAGE='webhook identity reused'; END IF;
  IF NOT public.event_webhook_ready_internal() THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='webhook delivery unavailable'; END IF;
  IF p_input->>'label' IS NULL OR length(trim(p_input->>'label')) NOT BETWEEN 1 AND 100 OR p_input->>'label' ~ '[[:cntrl:]]' THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid webhook label'; END IF;
  host:=public.event_webhook_url_host_internal(p_input->>'url');
  IF (SELECT count(*) FROM public.integration_webhook_subscriptions WHERE owner='occasion' AND occasion=p_occasion AND state<>'deleted')>=10 THEN
   RAISE program_limit_exceeded USING MESSAGE='webhook capacity exhausted'; END IF;
  secret:='whsec_'||encode(extensions.gen_random_bytes(32),'base64');
  value:=jsonb_build_object('url',p_input->>'url','keys',jsonb_build_array(jsonb_build_object('key',secret)));
  vault_id:=gen_random_uuid();
  INSERT INTO public.integration_webhook_subscriptions(id,owner,organization,occasion,form,event_types,label,destination_host,vault_secret)
  VALUES(p_id,'occasion',org,p_occasion,form_id,ARRAY['net.festapp.order.payment_received.v1'],trim(p_input->>'label'),host,vault_id);
  vault_id:=(public.event_webhook_vault_internal('write',NULL,value,'event_webhook:'||p_id)#>>'{}')::uuid;
  UPDATE public.integration_webhook_subscriptions SET vault_secret=vault_id WHERE id=p_id RETURNING * INTO s;
 ELSE
  IF s.id IS NULL OR s.organization<>org THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
  IF s.state='deleted' OR (p_action<>'tested' AND s.version IS DISTINCT FROM (p_input->>'version')::integer) THEN
   RAISE EXCEPTION USING ERRCODE='PT409',MESSAGE='webhook version changed'; END IF;
  IF p_action IN ('paused','resumed') THEN
   UPDATE public.integration_webhook_subscriptions SET state=CASE WHEN p_action='paused' THEN 'paused' ELSE 'active' END,version=version+1 WHERE id=p_id RETURNING * INTO s;
  ELSIF p_action='secret_rotated' THEN
   value:=public.event_webhook_vault_internal('read',s.vault_secret,NULL,NULL);
   IF (value#>>'{keys,1,expiresAt}')::timestamptz>n THEN RAISE EXCEPTION USING ERRCODE='PT409',MESSAGE='webhook secret rotation in progress'; END IF;
   secret:='whsec_'||encode(extensions.gen_random_bytes(32),'base64'); overlap:=n+interval '1 hour';
   value:=jsonb_set(value,'{keys}',jsonb_build_array(jsonb_build_object('key',secret),jsonb_build_object('key',value#>>'{keys,0,key}','expiresAt',overlap)));
   PERFORM public.event_webhook_vault_internal('write',s.vault_secret,value,NULL);
   UPDATE public.integration_webhook_subscriptions SET version=version+1 WHERE id=p_id RETURNING * INTO s;
  ELSIF p_action='deleted' THEN
   vault_id:=s.vault_secret;
   UPDATE public.integration_webhook_subscriptions SET state='deleted',expires_at=n,vault_secret=NULL,version=version+1 WHERE id=p_id RETURNING * INTO s;
   UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL,lease_authorized=false WHERE subscription=p_id AND state IN ('pending','leased');
   PERFORM public.event_webhook_vault_internal('delete',vault_id,NULL,NULL);
  ELSIF p_action='tested' THEN
   IF NOT public.event_webhook_ready_internal() THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='webhook delivery unavailable'; END IF;
   IF s.state<>'active' THEN RAISE EXCEPTION USING ERRCODE='PT409',MESSAGE='webhook subscription inactive'; END IF;
   IF EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_events e ON e.id=d.event
     WHERE d.subscription=p_id AND e.event_type='net.festapp.webhook.test.v1' AND d.state IN ('pending','leased'))
    OR (SELECT count(*) FROM public.integration_webhook_audit WHERE occasion=p_occasion AND subscription=p_id AND action='tested' AND at>n-interval '1 hour')>=10
    OR (SELECT count(*) FROM public.integration_webhook_audit WHERE occasion=p_occasion AND action='tested' AND at>n-interval '1 hour')>=100 THEN
    RAISE program_limit_exceeded USING MESSAGE='webhook test capacity exhausted'; END IF;
   ev:=gen_random_uuid();
   INSERT INTO public.integration_webhook_events(id,organization,occasion,form,event_type,body)
   VALUES(ev,org,p_occasion,s.form,'net.festapp.webhook.test.v1',jsonb_build_object('specversion','1.0','id',ev,
    'source','https://api.festapp.net/integrations/organizations/'||org,'type','net.festapp.webhook.test.v1','subject','webhooks/test',
    'time',to_char(n AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'datacontenttype','application/json',
    'data',jsonb_build_object('test',true,'occasionId',p_occasion))::text);
   INSERT INTO public.integration_webhook_deliveries(subscription,event) VALUES(p_id,ev) RETURNING id INTO delivery_id;
  ELSE RAISE invalid_parameter_value USING MESSAGE='invalid webhook command'; END IF;
 END IF;
 -- Keep an event-scoped reference through account erasure without retaining the name.
 INSERT INTO public.integration_webhook_audit(occasion,subscription,actor,actor_reference,action,command,detail)
 VALUES(p_occasion,p_id,auth.uid(),encode(extensions.digest(convert_to(jsonb_build_array('event-webhook-audit',p_occasion,auth.uid())::text,'UTF8'),'sha256'),'hex'),
  p_action,p_command,jsonb_strip_nulls(jsonb_build_object('hash',h,'version',s.version,'deliveryId',delivery_id,'previousKeyExpiresAt',overlap)));
 IF p_action='deleted' THEN RETURN '{"deleted":true,"replayed":false}'; END IF;
 IF p_action='tested' THEN RETURN jsonb_build_object('deliveryId',delivery_id,'replayed',false); END IF;
 result:=jsonb_build_object('webhook',public.event_webhook_dto_internal(p_id),'replayed',false);
 IF secret IS NOT NULL THEN result:=result||jsonb_build_object('signingSecret',secret); END IF;
 RETURN result;
EXCEPTION WHEN unique_violation THEN RAISE invalid_parameter_value USING MESSAGE='webhook command changed';
END $$;
REVOKE ALL ON FUNCTION public.event_webhook_command_internal(bigint,uuid,uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.create_event_webhook(p_occasion bigint,p_command uuid,p_id uuid,p_label text,p_url text,p_form bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_command_internal(p_occasion,p_command,p_id,'created',jsonb_build_object('label',p_label,'url',p_url,'form',p_form));
$$;
REVOKE ALL ON FUNCTION public.create_event_webhook(bigint,uuid,uuid,text,text,bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.create_event_webhook(bigint,uuid,uuid,text,text,bigint) TO authenticated;

CREATE OR REPLACE FUNCTION public.set_event_webhook_state(p_occasion bigint,p_command uuid,p_id uuid,p_expected_version int,p_state text)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_command_internal(p_occasion,p_command,p_id,CASE WHEN p_state='paused' THEN 'paused' WHEN p_state='active' THEN 'resumed' ELSE NULL END,jsonb_build_object('version',p_expected_version,'state',p_state));
$$;
REVOKE ALL ON FUNCTION public.set_event_webhook_state(bigint,uuid,uuid,integer,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.set_event_webhook_state(bigint,uuid,uuid,integer,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.rotate_event_webhook_secret(p_occasion bigint,p_command uuid,p_id uuid,p_expected_version int)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_command_internal(p_occasion,p_command,p_id,'secret_rotated',jsonb_build_object('version',p_expected_version));
$$;
REVOKE ALL ON FUNCTION public.rotate_event_webhook_secret(bigint,uuid,uuid,integer) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.rotate_event_webhook_secret(bigint,uuid,uuid,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.delete_event_webhook(p_occasion bigint,p_command uuid,p_id uuid,p_expected_version int)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_command_internal(p_occasion,p_command,p_id,'deleted',jsonb_build_object('version',p_expected_version));
$$;
REVOKE ALL ON FUNCTION public.delete_event_webhook(bigint,uuid,uuid,integer) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.delete_event_webhook(bigint,uuid,uuid,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.test_event_webhook(p_occasion bigint,p_command uuid,p_id uuid)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.event_webhook_command_internal(p_occasion,p_command,p_id,'tested','{}'::jsonb);
$$;
REVOKE ALL ON FUNCTION public.test_event_webhook(bigint,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.test_event_webhook(bigint,uuid,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_event_webhook_activity(p_occasion bigint,p_id uuid,p_before jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE rows jsonb; cursor jsonb;
BEGIN
 IF public.can_manage_event_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE id=p_id AND owner='occasion' AND occasion=p_occasion AND organization=(SELECT organization FROM public.occasions WHERE id=p_occasion) AND state<>'deleted') THEN
  RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 IF p_before IS NOT NULL AND (jsonb_typeof(p_before) IS DISTINCT FROM 'object' OR p_before->>'createdAt' IS NULL OR p_before->>'id' IS NULL) THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid webhook activity cursor'; END IF;
 WITH page AS MATERIALIZED(SELECT d.*,e.order_id,e.event_type FROM public.integration_webhook_deliveries d
  JOIN public.integration_webhook_events e ON e.id=d.event WHERE d.subscription=p_id
   AND (p_before IS NULL OR (d.created_at,d.id)<((p_before->>'createdAt')::timestamptz,(p_before->>'id')::uuid))
  ORDER BY d.created_at DESC,d.id DESC LIMIT 26), visible AS(SELECT * FROM page ORDER BY created_at DESC,id DESC LIMIT 25)
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'type',CASE WHEN event_type='net.festapp.webhook.test.v1' THEN 'test' ELSE 'payment' END,
  'orderId',order_id,'state',state,'attempts',attempts,'httpStatus',http_status,'error',error_category,'createdAt',created_at,
  'nextDue',CASE WHEN state='pending' THEN next_due END,'history',(SELECT coalesce(jsonb_agg(h-'series'),'[]') FROM jsonb_array_elements(history) h))
  ORDER BY created_at DESC,id DESC),'[]'),
  CASE WHEN (SELECT count(*) FROM page)>25 THEN (SELECT jsonb_build_object('createdAt',created_at,'id',id) FROM visible ORDER BY created_at,id LIMIT 1) END
 INTO rows,cursor FROM visible;
 RETURN jsonb_build_object('queuedWithoutDelivery',public.event_webhook_queued_internal(p_id),'deliveries',rows,'next',cursor,
  'changes',CASE WHEN p_before IS NOT NULL THEN '[]'::jsonb ELSE (SELECT coalesce(jsonb_agg(jsonb_build_object('action',action,'at',at,'actorName',actor_name,'actorReference',left(actor_reference,16)) ORDER BY at DESC,id DESC),'[]')
   FROM (SELECT a.*,nullif(trim(concat_ws(' ',u.name,u.surname)),'') actor_name FROM public.integration_webhook_audit a
    LEFT JOIN public.user_info u ON u.id=a.actor WHERE a.occasion=p_occasion AND a.subscription=p_id ORDER BY a.at DESC,a.id DESC LIMIT 20) changes) END);
EXCEPTION WHEN data_exception THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook activity cursor';
END $$;
REVOKE ALL ON FUNCTION public.get_event_webhook_activity(bigint,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_event_webhook_activity(bigint,uuid,jsonb) TO authenticated;

-- SOURCE: integration_webhooks/webhooks.sql
CREATE OR REPLACE FUNCTION public.webhook_subscription_dto_internal(p_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('id',s.id,'occasionId',s.occasion,'formId',s.form,'version',s.version,'state',s.state,'expiresAt',s.expires_at)
 FROM public.integration_webhook_subscriptions s WHERE s.id=p_id;
$$;
CREATE OR REPLACE FUNCTION public.emit_order_webhook_internal(p_order bigint)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders%ROWTYPE; org bigint; ev uuid:=gen_random_uuid(); payload jsonb; body_text text;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='webhook order missing'; END IF;
 SELECT organization INTO org FROM public.occasions WHERE id=o.occasion;
 PERFORM pg_advisory_xact_lock(hashtextextended('integration-webhooks:'||org,0));
 IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions s WHERE s.occasion=o.occasion AND s.organization=org
   AND (s.form IS NULL OR s.form=o.form) AND 'net.festapp.order.created.v1'=ANY(s.event_types) AND s.state='active' AND s.expires_at>clock_timestamp()) THEN RETURN; END IF;
 IF EXISTS(SELECT 1 FROM public.integration_webhook_events WHERE event_type='net.festapp.order.created.v1' AND order_id=p_order) THEN RETURN; END IF;
 -- A bounded durable backlog never silently drops a committed occurrence.
 IF (SELECT count(*) FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_subscriptions s ON s.id=d.subscription
     WHERE s.organization=org AND s.owner='grant' AND d.state IN ('pending','leased')
       AND EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=d.event AND e.payment_movement=''))+(SELECT count(*) FROM public.integration_webhook_subscriptions s WHERE s.occasion=o.occasion AND s.organization=org AND (s.form IS NULL OR s.form=o.form) AND 'net.festapp.order.created.v1'=ANY(s.event_types) AND s.state='active' AND s.expires_at>clock_timestamp())>100000 THEN
   RAISE program_limit_exceeded USING MESSAGE='webhook backlog capacity exhausted'; END IF;
 payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||org,
   'type','net.festapp.order.created.v1','subject','orders/'||o.id,'time',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
   'datacontenttype','application/json','data',jsonb_build_object('orderId',o.id,'occasionId',o.occasion,'formId',o.form,
   'customer',jsonb_build_object('name',o.data->>'name','surname',o.data->>'surname','email',o.data->>'email','phone',o.data->>'phone'),
   'responses',coalesce(o.data->'fields','[]'::jsonb),
   'formFields',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',f.id,'title',f.title,'type',f.type) ORDER BY f.id),'[]') FROM public.form_fields f WHERE f.form=o.form AND NOT f.is_hidden),
   'tickets',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'responses',public.extract_ticket_answers_internal(o.form,jsonb_build_object('fields',t.data->'fields'))->'fields') ORDER BY t.id),'[]')
     FROM eshop.tickets t WHERE t.id IN(SELECT ticket FROM eshop.order_product_ticket WHERE "order"=o.id))));
 body_text:=payload::text;
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,body)
 VALUES(ev,org,o.occasion,o.id,o.form,'net.festapp.order.created.v1',body_text)
 ON CONFLICT(event_type,order_id,payment_movement) DO NOTHING;
 IF NOT FOUND THEN RETURN; END IF;
 INSERT INTO public.integration_webhook_deliveries(subscription,event)
 SELECT s.id,ev FROM public.integration_webhook_subscriptions s WHERE s.occasion=o.occasion AND s.organization=org
 AND (s.form IS NULL OR s.form=o.form) AND 'net.festapp.order.created.v1'=ANY(s.event_types) AND s.state='active' AND s.expires_at>clock_timestamp();
END $$;
CREATE OR REPLACE FUNCTION public.materialize_webhook_payment_internal(s public.integration_webhook_subscriptions,n timestamptz)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 -- A retry in backoff does not stop a newer receipt from getting its first
 -- attempt. The subscription lock serializes materialization and the unique
 -- delivery key preserves its identity for any later retry. Consuming the
 -- route removes it from the pending-recipient index in the same transaction.
 WITH next_event AS (
   SELECT e.id FROM public.integration_webhook_events e
   WHERE e.payment_recipients IS NOT NULL AND e.payment_recipients @> ARRAY[s.id] AND e.body IS NOT NULL
     AND e.created_at>n-interval '7 days' AND e.organization=s.organization AND e.occasion=s.occasion
     AND (s.form IS NULL OR e.form=s.form)
   ORDER BY e.created_at,e.id LIMIT 1 FOR NO KEY UPDATE SKIP LOCKED
 ), routed AS (
   UPDATE public.integration_webhook_events e
   SET payment_recipients=nullif(array_remove(e.payment_recipients,s.id),'{}'::uuid[])
   FROM next_event WHERE e.id=next_event.id RETURNING e.id
 )
 INSERT INTO public.integration_webhook_deliveries(subscription,event,next_due)
 SELECT s.id,id,n FROM routed ON CONFLICT(subscription,event) DO NOTHING;
END $$;
CREATE OR REPLACE FUNCTION public.webhook_delivery_internal(p_owner text,sid uuid,p_action text,p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE s public.integration_webhook_subscriptions; d public.integration_webhook_deliveries; receipt public.integration_webhook_events;
 n timestamptz; payload text; v_state text; secrets jsonb; valid_scope boolean;
BEGIN
 SELECT * INTO s FROM public.integration_webhook_subscriptions WHERE id=sid AND owner=p_owner FOR NO KEY UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 n:=clock_timestamp();
 IF p_owner='grant' AND s.expires_at<=n THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 IF p_owner='occasion' THEN
  IF p_action='claim_typed' THEN
   IF s.state<>'active' OR NOT EXISTS(SELECT 1 FROM public.occasions o WHERE o.id=s.occasion AND o.organization=s.organization)
    OR EXISTS(SELECT 1 FROM public.integration_webhook_deliveries WHERE subscription=sid AND state='leased' AND lease_until>n) THEN RETURN '{}'; END IF;
   IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries WHERE subscription=sid
     AND ((state='pending' AND next_due<=n) OR (state='leased' AND lease_until<=n))) THEN
    PERFORM public.materialize_webhook_payment_internal(s,n);
   END IF;
   SELECT * INTO d FROM public.integration_webhook_deliveries WHERE subscription=sid
    AND ((state='pending' AND next_due<=n) OR (state='leased' AND lease_until<=n))
    ORDER BY next_due,id LIMIT 1 FOR UPDATE SKIP LOCKED;
   IF NOT FOUND THEN RETURN '{}'; END IF;
  ELSE
   SELECT * INTO d FROM public.integration_webhook_deliveries WHERE id=(p_input->>'deliveryId')::uuid AND subscription=sid
    AND state='leased' AND lease=(p_input->>'lease')::uuid FOR UPDATE;
   IF NOT FOUND THEN
    RETURN CASE WHEN p_action='complete' THEN '{"completed":false}'::jsonb ELSE '{"authorized":false}'::jsonb END;
   END IF;
  END IF;
  IF p_action='complete' AND d.lease_until<=n THEN RETURN '{"completed":false}'; END IF;
  IF p_action='complete' THEN
   IF NOT d.lease_authorized OR s.state='deleted' THEN RETURN '{"completed":false}'; END IF;
   -- The worker sends a relative delay, so its clock cannot move a retry.
   p_input:=(p_input-'nextDue')||jsonb_build_object('nextDue',n+(p_input->>'retryInMs')::bigint*interval '1 millisecond');
  ELSE
   -- Every claimed candidate uses its turn, including one that cannot be sent.
   IF p_action='claim_typed' THEN UPDATE public.integration_webhook_subscriptions SET last_served_at=n WHERE id=sid; END IF;
   SELECT * INTO receipt FROM public.integration_webhook_events WHERE id=d.event;
   valid_scope:=receipt.occasion=s.occasion AND receipt.organization=s.organization AND (s.form IS NULL OR receipt.form=s.form)
    AND (receipt.event_type='net.festapp.webhook.test.v1' OR receipt.event_type=ANY(s.event_types))
    AND EXISTS(SELECT 1 FROM public.occasions o WHERE o.id=s.occasion AND o.organization=s.organization)
    AND (s.form IS NULL OR EXISTS(SELECT 1 FROM public.forms f WHERE f.id=s.form AND f.occasion=s.occasion))
    AND (receipt.order_id IS NULL OR EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=receipt.order_id AND o.occasion=receipt.occasion AND o.form IS NOT DISTINCT FROM receipt.form));
   IF s.state='deleted' OR valid_scope IS DISTINCT FROM TRUE THEN
    UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL,lease_authorized=false,error_category='revoked' WHERE id=d.id;
    RETURN CASE WHEN p_action='claim_typed' THEN '{"skipped":true}'::jsonb ELSE '{"authorized":false}'::jsonb END;
   END IF;
   IF receipt.body IS NULL OR receipt.created_at<=n-interval '7 days' OR d.first_attempt_at<=n-interval '72 hours'
    OR (d.attempts>=16 AND NOT d.lease_authorized) THEN
    UPDATE public.integration_webhook_deliveries SET state='exhausted',lease=NULL,lease_until=NULL,lease_authorized=false,error_category='expired' WHERE id=d.id;
    RETURN CASE WHEN p_action='claim_typed' THEN '{"skipped":true}'::jsonb ELSE '{"authorized":false}'::jsonb END;
   END IF;
   IF p_action='claim_typed' THEN
    BEGIN
     secrets:=public.event_webhook_vault_internal('read',s.vault_secret,NULL,NULL);
    EXCEPTION WHEN object_not_in_prerequisite_state THEN
     -- One unreadable destination must not stop delivery for other events.
     UPDATE public.integration_webhook_deliveries SET state='pending',lease=NULL,lease_until=NULL,lease_authorized=false,
      next_due=n+interval '5 minutes',error_category='destination' WHERE id=d.id;
     RETURN '{"skipped":true}';
    END;
    UPDATE public.integration_webhook_deliveries SET state='leased',lease=gen_random_uuid(),lease_until=n+interval '30 seconds',lease_authorized=false
     WHERE id=d.id RETURNING * INTO d;
    payload:=CASE WHEN receipt.event_type='net.festapp.order.payment_received.v1' THEN
     jsonb_set(receipt.body::jsonb,'{data,customer}','{"name":null,"surname":null,"email":null,"phone":null}')::text ELSE receipt.body END;
    RETURN jsonb_build_object('id',d.id,'eventId',d.event,'lease',d.lease,'version',s.version,'occasionId',s.occasion,
     'organizationId',s.organization,'url',secrets->>'url','destinationHost',s.destination_host,'body',payload);
   END IF;
   IF d.lease_until<=n OR s.state<>'active' OR s.version IS DISTINCT FROM (p_input->>'version')::integer THEN
    UPDATE public.integration_webhook_deliveries SET state='pending',lease=NULL,lease_until=NULL,lease_authorized=false,next_due=n WHERE id=d.id;
    RETURN '{"authorized":false}';
   END IF;
   IF NOT d.lease_authorized THEN
    UPDATE public.integration_webhook_deliveries SET attempts=attempts+1,first_attempt_at=coalesce(first_attempt_at,n),lease_authorized=true,
     lease_until=n+interval '30 seconds' WHERE id=d.id RETURNING * INTO d;
   END IF;
   secrets:=public.event_webhook_vault_internal('read',s.vault_secret,NULL,NULL);
   RETURN jsonb_build_object('authorized',true,'keys',(SELECT jsonb_agg(k) FROM jsonb_array_elements(secrets->'keys') k
    WHERE k->>'expiresAt' IS NULL OR (k->>'expiresAt')::timestamptz>n),'attempt',d.attempts,'firstAttemptAt',d.first_attempt_at,'now',n);
  END IF;
 END IF;
 IF p_action IN ('claim','claim_typed') THEN
   IF s.state<>'active' THEN RETURN '{}'::jsonb; END IF;
   IF EXISTS(SELECT 1 FROM public.integration_webhook_deliveries WHERE subscription=sid AND state='leased' AND lease_until>n) THEN RETURN '{}'::jsonb; END IF;
   IF p_action='claim_typed' AND 'net.festapp.order.payment_received.v1'=ANY(s.event_types) AND NOT EXISTS(
     SELECT 1 FROM public.integration_webhook_deliveries q JOIN public.integration_webhook_events e ON e.id=q.event
     WHERE q.subscription=sid AND e.payment_movement<>''
       AND ((q.state='pending' AND q.next_due<=n) OR (q.state='leased' AND q.lease_until<=n))
   ) THEN
     PERFORM public.materialize_webhook_payment_internal(s,n);
   END IF;
   SELECT q.* INTO d FROM public.integration_webhook_deliveries q
   WHERE q.subscription=sid AND ((q.state='pending' AND q.next_due<=n) OR (q.state='leased' AND q.lease_until<=n))
     AND (p_action='claim_typed' OR EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=q.event AND e.payment_movement=''))
   ORDER BY q.next_due,q.id LIMIT 1 FOR UPDATE OF q SKIP LOCKED;
   IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
   IF d.attempts>=16 OR d.first_attempt_at<=n-interval '72 hours' OR NOT EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=d.event AND e.body IS NOT NULL AND e.created_at>n-interval '7 days') THEN
     UPDATE public.integration_webhook_deliveries SET state='exhausted',lease=NULL,lease_until=NULL WHERE id=d.id;
     RETURN '{}'::jsonb;
   END IF;
   IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=d.event AND e.occasion=s.occasion AND e.organization=s.organization AND (s.form IS NULL OR e.form=s.form)
     AND (e.event_type='net.festapp.webhook.test.v1' OR e.event_type=ANY(s.event_types))
     AND (e.order_id IS NULL OR EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=e.order_id AND o.occasion=e.occasion AND o.form IS NOT DISTINCT FROM e.form))) THEN
     UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL WHERE id=d.id;
     RETURN '{}'::jsonb;
   END IF;
   UPDATE public.integration_webhook_deliveries SET state='leased',lease=gen_random_uuid(),lease_until=n+interval '30 seconds',
     attempts=attempts+1,first_attempt_at=coalesce(first_attempt_at,n) WHERE id=d.id RETURNING * INTO d;
   SELECT body INTO payload FROM public.integration_webhook_events WHERE id=d.event;
   RETURN jsonb_build_object('id',d.id,'eventId',d.event,'lease',d.lease,'attempt',d.attempts,'firstAttemptAt',d.first_attempt_at,'body',payload,'version',s.version);
 ELSIF p_action='authorize' THEN
   IF s.state<>'active' OR s.version IS DISTINCT FROM (p_input->>'expectedVersion')::integer THEN RAISE insufficient_privilege USING MESSAGE='dispatch binding changed'; END IF;
   IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries q JOIN public.integration_webhook_events e ON e.id=q.event
     WHERE q.id=(p_input->>'deliveryId')::uuid AND q.subscription=sid AND q.lease=(p_input->>'lease')::uuid AND q.state='leased' AND q.lease_until>n
     AND e.body IS NOT NULL AND e.created_at>n-interval '7 days' AND e.occasion=s.occasion AND e.organization=s.organization AND (s.form IS NULL OR e.form=s.form)
     AND (e.event_type='net.festapp.webhook.test.v1' OR e.event_type=ANY(s.event_types))
     AND (e.order_id IS NULL OR EXISTS(SELECT 1 FROM eshop.orders o WHERE o.id=e.order_id AND o.occasion=e.occasion AND o.form IS NOT DISTINCT FROM e.form))) THEN
     RAISE insufficient_privilege USING MESSAGE='dispatch lease expired'; END IF;
   RETURN jsonb_build_object('authorized',true);
 ELSIF p_action='complete' THEN
   v_state:=p_input->>'state';
   IF v_state IS NULL OR v_state NOT IN ('succeeded','pending','exhausted','blocked') OR (p_input->>'httpStatus')::integer NOT BETWEEN 200 AND 599
      OR (p_input->>'errorCategory') IS NOT NULL AND p_input->>'errorCategory' NOT IN ('network','timeout','destination','http','revoked') THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid completion'; END IF;
   IF v_state='pending' AND ((p_input->>'nextDue')::timestamptz IS NULL OR (p_input->>'nextDue')::timestamptz<n OR (p_input->>'nextDue')::timestamptz>n+interval '72 hours') THEN
     RAISE invalid_parameter_value USING MESSAGE='invalid retry deadline'; END IF;
   UPDATE public.integration_webhook_deliveries x SET state=v_state,lease=NULL,lease_until=NULL,
     next_due=coalesce((p_input->>'nextDue')::timestamptz,n),http_status=(p_input->>'httpStatus')::integer,error_category=p_input->>'errorCategory',
     history=(SELECT coalesce(jsonb_agg(value ORDER BY ord),'[]') FROM jsonb_array_elements(x.history||jsonb_build_array(jsonb_build_object('at',n,'series',x.series,'attempt',x.attempts,'status',p_input->'httpStatus','error',p_input->'errorCategory'))) WITH ORDINALITY v(value,ord) WHERE ord>jsonb_array_length(x.history)-14)
   WHERE x.id=(p_input->>'deliveryId')::uuid AND x.subscription=sid AND x.state='leased' AND x.lease=(p_input->>'lease')::uuid AND x.lease_until>n;
   IF NOT FOUND THEN RETURN jsonb_build_object('completed',false); END IF;
   IF (p_input->>'httpStatus')::integer=410 THEN
    UPDATE public.integration_webhook_subscriptions SET state='disabled',version=version+1 WHERE id=sid;
    IF p_owner='occasion' THEN
     INSERT INTO public.integration_webhook_audit(occasion,subscription,action) VALUES(s.occasion,sid,'disabled_by_receiver');
    END IF;
   END IF;
   RETURN jsonb_build_object('completed',true);

 END IF;
 RETURN '{}';
END $$;
CREATE OR REPLACE FUNCTION public.integration_webhook_api_v1(
 p_occasion bigint,p_organization bigint,p_unit bigint,p_binding text,p_action text,p_input jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE s public.integration_webhook_subscriptions%ROWTYPE; d public.integration_webhook_deliveries%ROWTYPE;
 sid uuid; cmd uuid; h text; result jsonb; prior public.integration_webhook_commands%ROWTYPE;
 occ_unit bigint; ev uuid; payload text; n timestamptz:=clock_timestamp(); v_state text;
 is_create boolean:=p_action IN ('create','create_typed');
BEGIN
 -- Same live resource/actor permission fence as the existing order adapter.
 PERFORM public.check_operator_order_scope_internal_v1(p_occasion,p_organization,p_unit,false);
 IF p_action NOT IN ('list','deliveries') AND public.can_manage_webhooks(p_occasion) IS DISTINCT FROM TRUE THEN
   RAISE insufficient_privilege USING MESSAGE='webhook management unavailable'; END IF;
 IF auth.uid() IS NULL OR p_binding IS NULL OR p_binding !~ '^[a-f0-9]{64}$' OR jsonb_typeof(p_input)<>'object'
   OR octet_length(p_input::text)>10240 OR p_action IS NULL OR p_action NOT IN
   ('list','create','create_typed','update','update_typed','delete','rotate_secret','test','deliveries','redeliver','claim','claim_typed','authorize','complete') THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid webhook operation'; END IF;
 SELECT unit INTO occ_unit FROM public.occasions WHERE id=p_occasion;
 IF p_action='list' THEN
   RETURN jsonb_build_object('subscriptions',(SELECT coalesce(jsonb_agg(public.webhook_subscription_dto_internal(id) ORDER BY created_at,id),'[]')
     FROM public.integration_webhook_subscriptions WHERE owner='grant' AND actor=auth.uid() AND binding=p_binding AND occasion=p_occasion AND organization=p_organization AND unit IS NOT DISTINCT FROM occ_unit AND state<>'deleted' AND expires_at>n));
 END IF;
 sid:=(p_input->>'subscriptionId')::uuid;
 IF sid IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='subscription identity required'; END IF;
 IF is_create AND p_input->>'formId' IS NOT NULL THEN
   -- Acquire the FK's domain lock before the fanout fence. Checkout holds this
   -- form before emitting; reversing these locks would deadlock registration.
   PERFORM 1 FROM public.forms WHERE id=(p_input->>'formId')::bigint AND occasion=p_occasion FOR KEY SHARE;
   IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='form scope mismatch'; END IF;
 END IF;
 IF is_create OR p_action IN ('update','update_typed','delete','rotate_secret') THEN
   PERFORM pg_advisory_xact_lock(hashtextextended('integration-webhooks:'||p_organization,0));
 END IF;
 IF NOT is_create THEN
   SELECT * INTO s FROM public.integration_webhook_subscriptions WHERE owner='grant' AND id=sid AND actor=auth.uid() AND binding=p_binding
     AND occasion=p_occasion AND organization=p_organization AND unit IS NOT DISTINCT FROM occ_unit FOR NO KEY UPDATE;
   IF NOT FOUND OR s.expires_at<=n THEN RAISE insufficient_privilege USING MESSAGE='webhook subscription unavailable'; END IF;
 END IF;
 n:=clock_timestamp();
 IF is_create OR p_action IN ('update','update_typed','delete','rotate_secret','test','redeliver') THEN
   cmd:=(p_input->>'commandId')::uuid;
   IF cmd IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='command identity required'; END IF;
   h:=encode(extensions.digest(convert_to(jsonb_build_array(p_action,p_occasion,p_organization,p_input)::text,'UTF8'),'sha256'),'hex');
   -- Actor-wide command lock also serializes test/redeliver commands.
   PERFORM pg_advisory_xact_lock(hashtextextended('webhook-command:'||auth.uid()||':'||cmd,0));
   SELECT * INTO prior FROM public.integration_webhook_commands WHERE actor=auth.uid() AND binding=p_binding AND id=cmd;
   IF FOUND THEN
     IF prior.request_hash<>h THEN RAISE invalid_parameter_value USING MESSAGE='webhook command changed'; END IF;
     IF prior.expires_at<=n THEN RAISE invalid_parameter_value USING MESSAGE='webhook command expired'; END IF;
     IF NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions x WHERE x.id=sid AND x.owner='grant' AND x.actor=auth.uid() AND x.binding=p_binding AND x.organization=p_organization AND x.occasion=p_occasion AND x.unit IS NOT DISTINCT FROM occ_unit AND x.expires_at>n AND (x.state<>'deleted' OR p_action='delete')) THEN
       RAISE insufficient_privilege USING MESSAGE='webhook receipt scope unavailable'; END IF;
     RETURN prior.response||jsonb_build_object('replayed',true);
   END IF;
 END IF;
 IF is_create THEN
   IF (p_input->>'expiresAt')::timestamptz<=n OR (p_input->>'expiresAt')::timestamptz>n+interval '366 days'
     OR p_input->>'expiresAt' IS NULL THEN RAISE invalid_parameter_value USING MESSAGE='invalid subscription expiry'; END IF;
   IF EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions WHERE id=sid) THEN RAISE invalid_parameter_value USING MESSAGE='subscription identity reused'; END IF;
   IF (SELECT count(*) FROM public.integration_webhook_subscriptions WHERE owner='grant' AND actor=auth.uid() AND binding=p_binding AND occasion=p_occasion AND state<>'deleted' AND expires_at>n)>=10 THEN
     RAISE program_limit_exceeded USING MESSAGE='subscription capacity exhausted'; END IF;
   IF p_input->>'formId' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.forms WHERE id=(p_input->>'formId')::bigint AND occasion=p_occasion) THEN
     RAISE invalid_parameter_value USING MESSAGE='form scope mismatch'; END IF;
   IF p_action='create_typed' THEN
     IF jsonb_typeof(p_input->'eventTypes') IS DISTINCT FROM 'array' THEN
       RAISE invalid_parameter_value USING MESSAGE='invalid webhook event types'; END IF;
     IF jsonb_array_length(p_input->'eventTypes') NOT BETWEEN 1 AND 2
       OR (SELECT count(DISTINCT value) FROM jsonb_array_elements(p_input->'eventTypes'))<>jsonb_array_length(p_input->'eventTypes')
       OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_input->'eventTypes') v
         WHERE jsonb_typeof(v)<>'string' OR v#>>'{}' NOT IN ('net.festapp.order.created.v1','net.festapp.order.payment_received.v1'))
       OR NOT (p_input->'eventTypes' ? 'net.festapp.order.payment_received.v1') THEN
       RAISE invalid_parameter_value USING MESSAGE='invalid webhook event types'; END IF;
   ELSIF p_input ? 'eventTypes' THEN
     RAISE invalid_parameter_value USING MESSAGE='use typed webhook create';
   END IF;
   INSERT INTO public.integration_webhook_subscriptions(id,actor,organization,occasion,unit,form,binding,expires_at,event_types)
   VALUES(sid,auth.uid(),p_organization,p_occasion,occ_unit,(p_input->>'formId')::bigint,p_binding,(p_input->>'expiresAt')::timestamptz,
    CASE WHEN p_action='create_typed' THEN ARRAY(SELECT jsonb_array_elements_text(p_input->'eventTypes')) ELSE ARRAY['net.festapp.order.created.v1'] END)
   RETURNING * INTO s;
   result:=jsonb_build_object('subscription',public.webhook_subscription_dto_internal(sid));
   IF p_action='create_typed' THEN result:=result||jsonb_build_object('eventTypes',s.event_types); END IF;
 ELSIF p_action IN ('update','update_typed','delete','rotate_secret') THEN
   IF s.state='deleted' OR s.version IS DISTINCT FROM (p_input->>'expectedVersion')::integer THEN RAISE EXCEPTION USING ERRCODE='PT409',MESSAGE='webhook version changed'; END IF;
   IF (p_action='update' AND 'net.festapp.order.payment_received.v1'=ANY(s.event_types))
    OR (p_action='update_typed' AND ('net.festapp.order.payment_received.v1'<>ALL(s.event_types) OR p_input ? 'url')) THEN
     RAISE invalid_parameter_value USING MESSAGE='payment subscriptions require typed state updates';
   END IF;
   v_state:=CASE WHEN p_action='delete' THEN 'deleted' WHEN p_action IN ('update','update_typed') THEN p_input->>'state' ELSE s.state END;
   IF v_state IS NULL OR v_state NOT IN ('active','paused','deleted') THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook state'; END IF;
   UPDATE public.integration_webhook_subscriptions SET state=v_state,version=version+1 WHERE id=sid;
   IF v_state='deleted' THEN UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL WHERE subscription=sid AND state IN ('pending','leased'); END IF;
   result:=jsonb_build_object('subscription',public.webhook_subscription_dto_internal(sid));
 ELSIF p_action='test' THEN
   IF s.state<>'active' THEN RAISE invalid_parameter_value USING MESSAGE='subscription inactive'; END IF;
   ev:=gen_random_uuid();
   payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||p_organization,
    'type','net.festapp.webhook.test.v1','subject','webhooks/test','time',to_char(n AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'datacontenttype','application/json','data',jsonb_build_object('test',true,'occasionId',p_occasion))::text;
   INSERT INTO public.integration_webhook_events(id,organization,occasion,form,event_type,body) VALUES(ev,p_organization,p_occasion,s.form,'net.festapp.webhook.test.v1',payload);
   INSERT INTO public.integration_webhook_deliveries(subscription,event) VALUES(sid,ev) RETURNING * INTO d;
   result:=jsonb_build_object('deliveryId',d.id);
 ELSIF p_action='redeliver' THEN
   IF s.state<>'active' THEN RAISE invalid_parameter_value USING MESSAGE='subscription inactive'; END IF;
   UPDATE public.integration_webhook_deliveries x SET state='pending',attempts=0,series=series+1,first_attempt_at=NULL,next_due=n,lease=NULL,lease_until=NULL
   WHERE x.id=(p_input->>'deliveryId')::uuid AND x.subscription=sid AND x.state IN ('succeeded','exhausted')
     AND EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.id=x.event AND e.body IS NOT NULL AND e.created_at>n-interval '7 days')
   RETURNING * INTO d;
   IF NOT FOUND THEN RAISE invalid_parameter_value USING MESSAGE='delivery not redeliverable'; END IF;
   result:=jsonb_build_object('deliveryId',d.id);
 ELSIF p_action='deliveries' THEN
   RETURN jsonb_build_object('deliveries',(SELECT coalesce(jsonb_agg(x.dto ORDER BY x.id DESC),'[]') FROM (
    SELECT q.id,q.created_at,jsonb_build_object('id',q.id,'eventId',q.event,'state',q.state,'attempts',q.attempts,'series',q.series,'httpStatus',q.http_status,'errorCategory',q.error_category,'history',q.history) dto
    FROM public.integration_webhook_deliveries q WHERE q.subscription=sid AND ((p_input->>'before') IS NULL OR q.id<(p_input->>'before')::uuid)
    ORDER BY q.id DESC LIMIT 50) x));
 ELSIF p_action IN ('claim','claim_typed','authorize','complete') THEN
   RETURN public.webhook_delivery_internal('grant',sid,p_action,p_input);

 END IF;
 result:=result||jsonb_build_object('commandId',cmd,'replayed',false);
 INSERT INTO public.integration_webhook_commands(id,binding,actor,request_hash,response,expires_at) VALUES(cmd,p_binding,auth.uid(),h,result,CASE WHEN is_create THEN (p_input->>'expiresAt')::timestamptz ELSE s.expires_at END);
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION public.purge_integration_webhooks_internal()
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 -- Preserve delivery diagnostics for receipts that expired before the worker
 -- could claim them. A body past retention can never be dispatched or recovered.
 WITH expiring AS MATERIALIZED (
   SELECT id,payment_recipients FROM public.integration_webhook_events
   WHERE body IS NOT NULL AND created_at<clock_timestamp()-interval '7 days'
   ORDER BY created_at,id LIMIT 10000 FOR UPDATE SKIP LOCKED
 ), expired_deliveries AS (
   INSERT INTO public.integration_webhook_deliveries(subscription,event,state,error_category)
   SELECT s.id,e.id,'exhausted','expired'
   FROM expiring e CROSS JOIN LATERAL unnest(e.payment_recipients) recipient(id)
   JOIN public.integration_webhook_subscriptions s ON s.id=recipient.id AND s.state<>'deleted'
   ON CONFLICT(subscription,event) DO NOTHING
 )
 UPDATE public.integration_webhook_events SET body=NULL,payment_recipients=NULL WHERE id IN(SELECT id FROM expiring);
 UPDATE public.integration_webhook_deliveries SET state='blocked',lease=NULL,lease_until=NULL WHERE id IN(
   SELECT d.id FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_subscriptions s ON s.id=d.subscription
   WHERE d.state IN ('pending','leased') AND (s.expires_at<=clock_timestamp() OR s.state='deleted') LIMIT 10000);
 UPDATE public.integration_webhook_deliveries SET state='exhausted',lease=NULL,lease_until=NULL WHERE id IN(
   SELECT d.id FROM public.integration_webhook_deliveries d JOIN public.integration_webhook_events e ON e.id=d.event
   WHERE d.state IN ('pending','leased') AND (d.state='pending' OR d.lease_until<=clock_timestamp())
     AND (e.body IS NULL OR d.first_attempt_at<=clock_timestamp()-interval '72 hours') LIMIT 10000);
 DELETE FROM public.integration_webhook_deliveries WHERE id IN(SELECT id FROM public.integration_webhook_deliveries WHERE created_at<clock_timestamp()-interval '30 days' LIMIT 10000);
 DELETE FROM public.integration_webhook_events WHERE id IN(SELECT e.id FROM public.integration_webhook_events e WHERE e.body IS NULL AND e.payment_recipients IS NULL AND e.created_at<clock_timestamp()-interval '7 days' AND NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d WHERE d.event=e.id) LIMIT 10000);
 DELETE FROM vault.secrets WHERE id IN(SELECT v.id FROM vault.secrets v
  WHERE v.name ~ '^event_webhook:[a-f0-9-]{36}$'
   AND NOT EXISTS(SELECT 1 FROM public.integration_webhook_subscriptions s WHERE s.owner='occasion' AND s.vault_secret=v.id AND s.state<>'deleted')
  ORDER BY v.created_at,v.id LIMIT 1000);
 DELETE FROM public.integration_webhook_audit WHERE at<clock_timestamp()-interval '2 years';
 DELETE FROM public.integration_webhook_commands WHERE expires_at<=clock_timestamp();
 DELETE FROM public.integration_webhook_subscriptions WHERE expires_at<clock_timestamp()-interval '30 days';
END $$;
REVOKE ALL ON FUNCTION public.webhook_subscription_dto_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.emit_order_webhook_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.materialize_webhook_payment_internal(public.integration_webhook_subscriptions,timestamptz) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.webhook_delivery_internal(text,uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.integration_webhook_api_v1(bigint,bigint,bigint,text,text,jsonb) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.integration_webhook_api_v1(bigint,bigint,bigint,text,text,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.purge_integration_webhooks_internal() FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: integration_webhooks/event_webhook_worker.sql
CREATE OR REPLACE FUNCTION public.provision_event_webhook_worker_internal(p_key_hash text)
RETURNS uuid LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE result uuid;
BEGIN
 IF p_key_hash IS NULL OR p_key_hash !~ '^[a-f0-9]{64}$' THEN RAISE invalid_parameter_value USING MESSAGE='invalid worker key hash'; END IF;
 LOCK TABLE public.event_webhook_worker_keys IN EXCLUSIVE MODE;
 SELECT key_id INTO result FROM public.event_webhook_worker_keys WHERE key_hash=p_key_hash AND revoked_at IS NULL;
 IF FOUND THEN RETURN result; END IF;
 IF (SELECT count(*) FROM public.event_webhook_worker_keys WHERE revoked_at IS NULL)>=2 THEN
  RAISE program_limit_exceeded USING MESSAGE='worker key capacity exhausted'; END IF;
 INSERT INTO public.event_webhook_worker_keys(key_hash) VALUES(p_key_hash) RETURNING key_id INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.provision_event_webhook_worker_internal(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.provision_event_webhook_worker_internal(text) TO postgres;

CREATE OR REPLACE FUNCTION public.revoke_event_webhook_worker_internal(p_key_id uuid)
RETURNS void LANGUAGE sql SECURITY INVOKER SET search_path=public,extensions AS $$
 UPDATE public.event_webhook_worker_keys SET revoked_at=clock_timestamp() WHERE key_id=p_key_id AND revoked_at IS NULL;
$$;
REVOKE ALL ON FUNCTION public.revoke_event_webhook_worker_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.revoke_event_webhook_worker_internal(uuid) TO postgres;

CREATE OR REPLACE FUNCTION public.event_webhook_worker_v1(p_key text,p_action text,p_input jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE worker uuid; s public.integration_webhook_subscriptions; n timestamptz:=clock_timestamp();
BEGIN
 SELECT key_id INTO worker FROM public.event_webhook_worker_keys
 WHERE p_key ~ '^[A-Za-z0-9_-]{43}$' AND key_hash=encode(extensions.digest(convert_to(p_key,'UTF8'),'sha256'),'hex') AND revoked_at IS NULL;
 IF worker IS NULL THEN RAISE insufficient_privilege USING MESSAGE='webhook worker unavailable'; END IF;
 WITH heartbeat AS (SELECT key_id FROM public.event_webhook_worker_keys WHERE key_id=worker AND revoked_at IS NULL
  AND (last_seen_at IS NULL OR last_seen_at<n-interval '60 seconds') FOR UPDATE SKIP LOCKED)
 UPDATE public.event_webhook_worker_keys k SET last_seen_at=n FROM heartbeat h WHERE k.key_id=h.key_id;
 IF p_action IS NULL OR p_action NOT IN ('claim','authorize','complete') OR jsonb_typeof(p_input) IS DISTINCT FROM 'object'
  OR octet_length(p_input::text)>4096 THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook worker operation'; END IF;
 IF p_action='claim' THEN
  SELECT x.* INTO s FROM public.integration_webhook_subscriptions x
  WHERE x.owner='occasion' AND x.state='active'
   AND EXISTS(SELECT 1 FROM public.occasions o WHERE o.id=x.occasion AND o.organization=x.organization)
   AND NOT EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d WHERE d.subscription=x.id AND d.state='leased' AND d.lease_until>n)
   AND (EXISTS(SELECT 1 FROM public.integration_webhook_deliveries d WHERE d.subscription=x.id
     AND ((d.state='pending' AND d.next_due<=n) OR (d.state='leased' AND d.lease_until<=n)))
    OR EXISTS(SELECT 1 FROM public.integration_webhook_events e WHERE e.payment_recipients @> ARRAY[x.id]
     AND e.body IS NOT NULL AND e.created_at>n-interval '7 days' AND e.organization=x.organization AND e.occasion=x.occasion
     AND (x.form IS NULL OR e.form=x.form)))
  ORDER BY x.last_served_at NULLS FIRST,x.id LIMIT 1 FOR NO KEY UPDATE OF x SKIP LOCKED;
  IF NOT FOUND THEN RETURN '{}'; END IF;
  RETURN public.webhook_delivery_internal('occasion',s.id,'claim_typed',p_input);
 END IF;
 SELECT x.* INTO s FROM public.integration_webhook_subscriptions x JOIN public.integration_webhook_deliveries d ON d.subscription=x.id
  WHERE x.owner='occasion' AND d.id=(p_input->>'deliveryId')::uuid;
 IF NOT FOUND THEN RETURN CASE WHEN p_action='complete' THEN '{"completed":false}'::jsonb ELSE '{"authorized":false}'::jsonb END; END IF;
 -- Match event settings and form deletion: form, occasion (audit FK), subscription.
 IF s.form IS NOT NULL THEN PERFORM 1 FROM public.forms WHERE id=s.form FOR KEY SHARE; END IF;
 PERFORM 1 FROM public.occasions WHERE id=s.occasion FOR KEY SHARE;
 IF NOT FOUND THEN RETURN CASE WHEN p_action='complete' THEN '{"completed":false}'::jsonb ELSE '{"authorized":false}'::jsonb END; END IF;
 RETURN public.webhook_delivery_internal('occasion',s.id,p_action,p_input);
EXCEPTION WHEN data_exception THEN RAISE invalid_parameter_value USING MESSAGE='invalid webhook worker operation';
END $$;
REVOKE ALL ON FUNCTION public.event_webhook_worker_v1(text,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.event_webhook_worker_v1(text,text,jsonb) TO anon,authenticated;

-- SOURCE: integration_webhooks/payment_received.sql
-- Canonical payment writers hold the order/payment locks and supply a financial fact.
CREATE OR REPLACE FUNCTION public.emit_payment_received_webhook_internal(
 p_order bigint,p_movement text,p_method text,p_amount numeric,p_currency text,p_paid_at timestamptz,
 p_late boolean,p_awaiting_decision boolean)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; org bigint; ev uuid:=gen_random_uuid(); total numeric; balance numeric;
 purchase_id text; recipients uuid[]; has_grant boolean; customer jsonb; payload text; typ constant text:='net.festapp.order.payment_received.v1';
BEGIN
 IF p_amount::text IN ('NaN','Infinity','-Infinity') THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid payment webhook amount'; END IF;
 IF p_amount IS NOT NULL AND p_amount*100<>trunc(p_amount*100) THEN
  RAISE invalid_parameter_value USING MESSAGE='payment webhook amount requires whole cents'; END IF;
 IF p_amount IS NULL OR p_amount<=0 THEN RETURN; END IF;
 p_currency:=upper(trim(p_currency));
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 IF coalesce(o.price,0)<=0 THEN RETURN; END IF;
 SELECT organization INTO STRICT org FROM public.occasions WHERE id=o.occasion;
 SELECT array_agg(s.id),bool_or(s.owner='grant') INTO recipients,has_grant FROM public.integration_webhook_subscriptions s
 WHERE s.organization=org AND s.occasion=o.occasion AND (s.form IS NULL OR s.form=o.form)
 AND typ=ANY(s.event_types) AND s.state='active'
 AND (s.owner='occasion' OR (s.owner='grant' AND s.expires_at>clock_timestamp()));
 IF recipients IS NULL THEN RETURN; END IF;

 SELECT net_received INTO STRICT total FROM public.payment_financial_totals_internal(o.payment_info);
 balance:=greatest(o.price-total,0);
 purchase_id:=public.form_purchase_datalayer_internal(p_order)#>>'{ecommerce,transaction_id}';
 -- Order edits may contain arbitrary text. Bound each optional contact before
 -- encoding the receipt so legacy data cannot exceed the outbox body limit.
 SELECT jsonb_object_agg(field,CASE WHEN has_grant AND octet_length(o.data->>field)<=4096 THEN o.data->>field END)
 INTO customer FROM unnest(ARRAY['name','surname','email','phone']) fields(field);
 payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||org,
  'type',typ,'subject','orders/'||o.id,'time',to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'datacontenttype','application/json','data',jsonb_build_object(
   'orderId',o.id,'occasionId',o.occasion,'formId',o.form,'paymentId',encode(extensions.digest(convert_to(jsonb_build_array(org,o.id,p_movement)::text,'UTF8'),'sha256'),'hex'),
   'method',p_method,'amount',round(p_amount,2)::text,'currency',p_currency,'paidTotal',round(total,2)::text,'orderPrice',round(o.price,2)::text,
   'remaining',round(balance,2)::text,'fullyPaid',balance=0,'late',p_late,'awaitingDecision',p_awaiting_decision,
   'paidAt',to_char(p_paid_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'transactionId',purchase_id,
   'customer',customer))::text;
 -- Routing is frozen with the fact. The authorized worker materializes deliveries
 -- independently, so endpoint capacity never delays the financial transaction.
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,payment_movement,body,payment_recipients)
 VALUES(ev,org,o.occasion,o.id,o.form,typ,p_movement,payload,recipients)
 ON CONFLICT(event_type,order_id,payment_movement) DO NOTHING;
END $$;
REVOKE ALL ON FUNCTION public.emit_payment_received_webhook_internal(bigint,text,text,numeric,text,timestamptz,boolean,boolean)
 FROM PUBLIC,anon,authenticated,service_role;

-- Only connector ingest calls this owner, with the identities just inserted in
-- its ledger transaction. Reconciliation of historical movements never backfills.
CREATE OR REPLACE FUNCTION public.publish_new_provider_payment_webhooks_internal(
 p_provider text,p_attempt uuid,p_movement_ids text[])
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE args jsonb:=jsonb_build_object('attemptId',p_attempt); context jsonb; fact jsonb; received_at timestamptz;
BEGIN
 IF cardinality(p_movement_ids)=0 THEN RETURN; END IF;
 context:=public.payment_provider_call_internal(p_provider,'effect_context',args);
 IF context->'livemode' IS DISTINCT FROM 'true'::jsonb THEN RETURN; END IF;
 FOR fact IN SELECT value FROM jsonb_array_elements(public.payment_provider_call_internal(p_provider,'notification_facts',args))
  WHERE value->>'identity'=ANY(p_movement_ids)
 LOOP
  received_at:=(fact->>'occurredAt')::timestamptz;
  PERFORM public.emit_payment_received_webhook_internal((context->>'orderId')::bigint,p_provider||':'||(fact->>'identity'),'card',
   (fact->>'amount')::numeric,fact->>'currency',received_at,received_at>(context->>'reservationExpiresAt')::timestamptz,
   CASE WHEN context->'incomplete' IS DISTINCT FROM 'false'::jsonb THEN NULL
    ELSE context->'decisions' ? 'late_payment' AND context->>'state'='action_required' END);
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.publish_new_provider_payment_webhooks_internal(text,uuid,text[])
 FROM PUBLIC,anon,authenticated,service_role;
