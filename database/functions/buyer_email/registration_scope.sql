-- The server owns the confirmed audience, including through delivery retries.
ALTER TABLE public.buyer_email_previews ADD COLUMN include_waitlist boolean NOT NULL DEFAULT false;
ALTER TABLE public.buyer_email_batches ADD COLUMN include_waitlist boolean NOT NULL DEFAULT false;
