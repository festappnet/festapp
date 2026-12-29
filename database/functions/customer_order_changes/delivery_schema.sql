-- A bounded correlation record for authorized challenge requests.
CREATE TABLE eshop.customer_order_change_delivery_results (
 order_id bigint NOT NULL REFERENCES eshop.orders(id) ON DELETE CASCADE,
 parent_hash text NOT NULL,
 command_id uuid NOT NULL,
 proposal_hash text NOT NULL,
 organization bigint NOT NULL,
 occasion bigint NOT NULL,
 unit bigint,
 operation text NOT NULL CHECK (operation IN ('edit','cancel','withdraw','transfer')),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 reason text NOT NULL CHECK (reason IN ('processing','context','order_limit','shared_limit','email_recipient','email_service','preparation_failed','queued')),
 retry_at timestamptz,
 message_id uuid REFERENCES public.email_messages(message_id) ON DELETE SET NULL,
 PRIMARY KEY (order_id,parent_hash,command_id)
);
ALTER TABLE eshop.customer_order_change_delivery_results ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.customer_order_change_delivery_results FROM PUBLIC,anon,authenticated,service_role;
CREATE INDEX customer_change_delivery_cleanup ON eshop.customer_order_change_delivery_results(created_at);

INSERT INTO public.abuse_policy_rules
 (rule_key,budget_key,scope_kind,kind,window_seconds,bucket_seconds,base_limit,hard_cap)
VALUES
 ('email.customer_change.recipient.burst','email.customer_change','recipient','rolling',60,60,2,2),
 ('email.customer_change.recipient.day','email.customer_change','recipient','rolling',86400,3600,6,6),
 ('email.send.customer_change.recipient.burst','email.send.customer_change','recipient','rolling',60,60,2,2),
 ('email.send.customer_change.recipient.day','email.send.customer_change','recipient','rolling',86400,3600,6,6),
 ('customer_change.status.order','customer_change.status','recipient','rolling',60,60,30,30);

ALTER TABLE public.email_messages ADD COLUMN delivery_state_at timestamptz;

CREATE INDEX email_pending_expiry ON public.email_messages(expires_at,id)
 WHERE expires_at IS NOT NULL AND workflow_state IN ('pending','retry_wait','blocked','preparing');
