CREATE TABLE public.newsletter_delivery_activation (
  organization bigint PRIMARY KEY REFERENCES public.organizations(id) ON DELETE CASCADE,
  generation uuid NOT NULL DEFAULT extensions.gen_random_uuid(),
  default_from text NOT NULL CHECK (public.email_address_is_valid(default_from)),
  max_recipients integer NOT NULL CHECK (max_recipients BETWEEN 1 AND 100),
  max_daily integer NOT NULL CHECK (max_daily BETWEEN 1 AND 2000)
);

CREATE TABLE public.newsletter_campaigns (
  id uuid PRIMARY KEY,
  occasion bigint NOT NULL REFERENCES public.occasions(id) ON DELETE CASCADE,
  organization bigint NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
  actor uuid NOT NULL,
  title text NOT NULL,
  form_ids bigint[] NOT NULL,
  sender_id uuid REFERENCES public.organizer_email_senders(id),
  revision integer NOT NULL DEFAULT 1,
  state text NOT NULL DEFAULT 'draft' CHECK (state IN ('draft','queued','stopped')),
  content_hash text NOT NULL,
  content jsonb NOT NULL,
  preview_hash text,
  previewed_at timestamptz,
  confirm_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  queued_at timestamptz
);
CREATE INDEX newsletter_campaigns_history_idx ON public.newsletter_campaigns(occasion,created_at DESC,id);

-- Keep a withdrawal link usable even after its originating campaign is removed.
CREATE TABLE public.newsletter_unsubscribe_tokens (
  token_digest bytea PRIMARY KEY,
  unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
  email_digest bytea NOT NULL,
  redeemed_at timestamptz
);

CREATE TABLE public.newsletter_token_secret (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  secret bytea NOT NULL
);
INSERT INTO public.newsletter_token_secret(secret) VALUES(extensions.gen_random_bytes(32));

CREATE TABLE public.newsletter_runs (
  id uuid PRIMARY KEY,
  campaign_id uuid NOT NULL REFERENCES public.newsletter_campaigns(id) ON DELETE CASCADE,
  actor uuid NOT NULL,
  sender_id uuid REFERENCES public.organizer_email_senders(id),
  content jsonb NOT NULL,
  render_context jsonb NOT NULL,
  expires_at timestamptz NOT NULL
);

CREATE TABLE public.newsletter_recipients (
  id uuid PRIMARY KEY DEFAULT extensions.gen_random_uuid(),
  campaign_id uuid NOT NULL REFERENCES public.newsletter_campaigns(id) ON DELETE CASCADE,
  run_id uuid NOT NULL REFERENCES public.newsletter_runs(id) ON DELETE CASCADE,
  order_id bigint REFERENCES eshop.orders(id) ON DELETE SET NULL,
  email_digest bytea NOT NULL,
  test boolean NOT NULL DEFAULT false,
  request_id uuid,
  message_id uuid UNIQUE,
  CHECK ((test AND request_id IS NOT NULL) OR (NOT test AND request_id IS NULL))
);
CREATE UNIQUE INDEX newsletter_recipient_dedupe_idx ON public.newsletter_recipients(campaign_id,email_digest) WHERE NOT test;
CREATE UNIQUE INDEX newsletter_test_dedupe_idx ON public.newsletter_recipients(campaign_id,request_id) WHERE test;

ALTER TABLE public.newsletter_delivery_activation ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.newsletter_campaigns ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.newsletter_unsubscribe_tokens ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.newsletter_token_secret ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.newsletter_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.newsletter_recipients ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.newsletter_delivery_activation,public.newsletter_campaigns,
  public.newsletter_unsubscribe_tokens,public.newsletter_token_secret,
  public.newsletter_runs,public.newsletter_recipients FROM PUBLIC,anon,authenticated,service_role;
