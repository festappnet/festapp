-- Remove private routines whose callers already use the canonical owners.
-- RESTRICT protects views, defaults, triggers and other catalog dependencies.
DROP FUNCTION IF EXISTS
  public.apply_planned_changes_obsolete_v1(),
  public.generate_variable_symbol(bigint),
  public.notification_center_prepared_seal(bigint,text,bigint,bigint),
  public.stripe_ticket_admission_allowed_internal(bigint),
  public.stripe_ticket_requires_online_internal(bigint),
  public.admit_image_record_v1(text,bigint,bigint)
RESTRICT;
