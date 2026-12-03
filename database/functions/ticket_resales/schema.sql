-- Offers retain the original inventory and purchase history. The recipient
-- credential identifies one ticket and never confers access to the order.
CREATE TABLE eshop.ticket_transfers (
 id uuid PRIMARY KEY,
 ticket_id bigint NOT NULL REFERENCES eshop.tickets(id) ON DELETE RESTRICT,
 order_id bigint NOT NULL REFERENCES eshop.orders(id) ON DELETE RESTRICT,
 form_id bigint NOT NULL REFERENCES public.forms(id) ON DELETE RESTRICT,
 organization_id bigint NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
 occasion_id bigint NOT NULL REFERENCES public.occasions(id) ON DELETE RESTRICT,
 method text NOT NULL CHECK (method IN ('free','bank','stripe')),
 state text NOT NULL CHECK (state IN ('offered','awaiting_payment','completed','cancelled','expired','needs_review')),
 buyer_email text NOT NULL,
 seller_iban text,
 seller_name text,
 payout_bank_account_id bigint REFERENCES eshop.bank_accounts(id) ON DELETE RESTRICT,
 gross numeric(12,2) NOT NULL,
 fee numeric(12,2) NOT NULL,
 currency text NOT NULL,
 accepted_at timestamptz,
 expires_at timestamptz NOT NULL,
 completed_at timestamptz,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 buyer_token_hash text UNIQUE NOT NULL CHECK (buyer_token_hash ~ '^[0-9a-f]{64}$'),
 CHECK ((method='free' AND gross=0 AND fee=0 AND payout_bank_account_id IS NULL
          AND seller_iban IS NULL AND seller_name IS NULL)
        OR (method IN ('bank','stripe') AND gross>0 AND fee>=0 AND fee<gross
          AND payout_bank_account_id IS NOT NULL AND seller_iban IS NOT NULL AND seller_name IS NOT NULL)),
 CHECK (method<>'bank' OR fee=0),
 CHECK ((state='completed')=(completed_at IS NOT NULL)),
 CHECK (state NOT IN ('awaiting_payment','completed') OR accepted_at IS NOT NULL),
 CHECK (expires_at>created_at)
);

CREATE UNIQUE INDEX ticket_transfers_active_ticket ON eshop.ticket_transfers(ticket_id)
 WHERE state IN ('offered','awaiting_payment','completed','needs_review');
CREATE INDEX ticket_transfers_order ON eshop.ticket_transfers(order_id,created_at DESC);
ALTER TABLE eshop.ticket_transfers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.ticket_transfers FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON eshop.ticket_transfers TO postgres;

ALTER TABLE eshop.customer_order_change_capabilities
 DROP CONSTRAINT customer_order_change_capabilities_operation_check,
 ADD CONSTRAINT customer_order_change_capabilities_operation_check
 CHECK (operation IN ('edit','cancel','withdraw','transfer'));
