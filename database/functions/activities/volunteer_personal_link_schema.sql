ALTER TABLE public.volunteer_signup_settings
 ADD COLUMN personal_links_only boolean NOT NULL DEFAULT false;

CREATE TABLE public.volunteer_signup_links (
 id uuid PRIMARY KEY DEFAULT extensions.gen_random_uuid(),
 occasion_id bigint NOT NULL,
 user_id uuid NOT NULL,
 token_hash bytea NOT NULL UNIQUE,
 expires_at timestamptz NOT NULL,
 UNIQUE (occasion_id,user_id),
 FOREIGN KEY (occasion_id,user_id) REFERENCES public.occasion_users(occasion,"user") ON DELETE CASCADE
);

ALTER TABLE public.volunteer_signup_links ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.volunteer_signup_links FROM PUBLIC,anon,authenticated,service_role;
