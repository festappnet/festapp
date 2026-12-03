-- Each payment purpose has its own ISO 11649 reference. The letters distinguish
-- resale references from primary-order references generated from a numeric VS.
CREATE SEQUENCE eshop.ticket_resale_reference_seq AS bigint;
REVOKE ALL ON SEQUENCE eshop.ticket_resale_reference_seq FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE eshop.ticket_resale_finances (
 transfer_id uuid PRIMARY KEY REFERENCES eshop.ticket_transfers(id),
 bank_sync_connection_id bigint NOT NULL REFERENCES eshop.bank_sync_connections(id),
 collection_reference text NOT NULL UNIQUE,
 payout_reference text NOT NULL UNIQUE,
 stripe_connection_id uuid REFERENCES eshop.stripe_connections(id),
 stripe_session_id text UNIQUE,
 stripe_intent_id text,
 stripe_paid_at timestamptz,
 stripe_refund_observed_at timestamptz,
 stripe_dispute_observed_at timestamptz,
 stripe_payment_review boolean NOT NULL DEFAULT false,
 processor_fee_minor bigint CHECK(processor_fee_minor >= 0),
 buyer_verified_at timestamptz,
 payout_due_at timestamptz,
 payout_settled_at timestamptz,
 UNIQUE(stripe_connection_id,stripe_intent_id),
 CHECK(payout_settled_at IS NULL OR payout_due_at IS NOT NULL),
 CHECK(payout_due_at IS NULL OR buyer_verified_at IS NOT NULL)
);
CREATE TABLE eshop.ticket_resale_bank_facts (
 transaction_id bigint PRIMARY KEY REFERENCES eshop.transactions(id),
 transfer_id uuid NOT NULL REFERENCES eshop.ticket_resale_finances(transfer_id),
 purpose text NOT NULL CHECK(purpose IN ('collection','payout')),
 result text NOT NULL CHECK(result IN ('verified','review')),
 reason text NOT NULL,
 observed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE UNIQUE INDEX ticket_resale_verified_bank_fact
 ON eshop.ticket_resale_bank_facts(transfer_id,purpose) WHERE result='verified';
ALTER TABLE eshop.ticket_resale_finances ENABLE ROW LEVEL SECURITY;
ALTER TABLE eshop.ticket_resale_bank_facts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.ticket_resale_finances,eshop.ticket_resale_bank_facts FROM PUBLIC,anon,authenticated,service_role;
