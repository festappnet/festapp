CREATE TABLE public.organizer_email_senders (
  id uuid PRIMARY KEY DEFAULT extensions.gen_random_uuid(),
  unit_id bigint NOT NULL REFERENCES public.units(id) ON DELETE CASCADE,
  address text NOT NULL CHECK (public.email_address_is_valid(address) AND address=lower(address)),
  domain text GENERATED ALWAYS AS (split_part(address,'@',2)) STORED,
  challenge text NOT NULL DEFAULT encode(extensions.gen_random_bytes(24),'hex'),
  created_at timestamptz NOT NULL DEFAULT now(),
  dkim_records jsonb NOT NULL DEFAULT '[]'::jsonb,
  verified_at timestamptz,
  allow_newsletter boolean NOT NULL DEFAULT true,
  disabled_at timestamptz,
  UNIQUE (unit_id,address)
);
CREATE INDEX organizer_email_senders_domain_idx ON public.organizer_email_senders(domain,unit_id)
  WHERE verified_at IS NOT NULL AND disabled_at IS NULL;

CREATE TABLE public.organizer_email_sender_defaults (
  unit_id bigint PRIMARY KEY REFERENCES public.units(id) ON DELETE CASCADE,
  order_sender_id uuid REFERENCES public.organizer_email_senders(id) ON DELETE SET NULL
);
ALTER TABLE public.organizer_email_senders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.organizer_email_sender_defaults ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.organizer_email_senders,public.organizer_email_sender_defaults
 FROM PUBLIC,anon,authenticated,service_role;

ALTER TABLE public.email_attempts ADD COLUMN submitted_from text,
  ADD COLUMN sender_resolution text CHECK(sender_resolution IN ('organizer','platform_fallback'));
