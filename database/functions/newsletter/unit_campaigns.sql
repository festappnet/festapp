-- Occasion, when present on older campaigns, is historical delivery context.
-- Unit ownership outlives removal of any source event.
ALTER TABLE public.newsletter_campaigns
 DROP CONSTRAINT newsletter_campaigns_occasion_fkey,
 ALTER COLUMN occasion DROP NOT NULL;
ALTER TABLE public.newsletter_delivery_activation ALTER COLUMN activity_tracking_enabled SET DEFAULT true;
CREATE INDEX newsletter_campaigns_unit_history_idx ON public.newsletter_campaigns(unit_id,created_at DESC,id);
