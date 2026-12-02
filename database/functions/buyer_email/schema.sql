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
