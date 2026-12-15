-- Private versioned policy, contract evidence and settlement journal.
CREATE TABLE eshop.cancellation_policies (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  organization_id bigint NOT NULL REFERENCES public.organizations(id),
  unit_id bigint REFERENCES public.units(id),
  scope_unit bigint GENERATED ALWAYS AS (coalesce(unit_id,0)) STORED,
  profile_id uuid NOT NULL,
  version integer NOT NULL CHECK (version > 0),
  effective_at timestamptz NOT NULL,
  published_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  published_by uuid NOT NULL,
  rules jsonb NOT NULL,
  UNIQUE (organization_id, scope_unit, version)
);

CREATE TABLE eshop.cancellation_contracts (
  order_id bigint PRIMARY KEY REFERENCES eshop.orders(id) ON DELETE CASCADE,
  policy_id bigint REFERENCES eshop.cancellation_policies(id),
  starts_at timestamptz NOT NULL,
  captured_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  lines jsonb NOT NULL,
  evidence text NOT NULL,
  incomplete boolean NOT NULL DEFAULT false
);

CREATE TABLE eshop.cancellation_cnb_rates (
  requested_on date PRIMARY KEY,
  fixing_on date NOT NULL CHECK (fixing_on <= requested_on),
  units integer NOT NULL CHECK (units > 0),
  rate numeric(14,6) NOT NULL CHECK (rate > 0),
  source text NOT NULL CHECK (source IN ('CNB_API','CNB_TXT')),
  verified_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX cancellation_cnb_rates_fixing_idx ON eshop.cancellation_cnb_rates(fixing_on DESC);

CREATE TABLE eshop.cancellation_cases (
  id uuid PRIMARY KEY,
  order_id bigint NOT NULL REFERENCES eshop.orders(id) ON DELETE RESTRICT,
  policy_id bigint REFERENCES eshop.cancellation_policies(id),
  tickets bigint[] NOT NULL,
  requested_at timestamptz NOT NULL,
  effective_at timestamptz NOT NULL,
  reason text NOT NULL,
  recorded_by uuid NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  admission_xid xid8,
  UNIQUE (id, order_id)
);
CREATE INDEX cancellation_cases_order_idx ON eshop.cancellation_cases(order_id);

CREATE TABLE eshop.cancellation_revisions (
  case_id uuid NOT NULL REFERENCES eshop.cancellation_cases(id),
  revision integer NOT NULL CHECK (revision > 0),
  command_id uuid NOT NULL UNIQUE,
  command_payload jsonb NOT NULL,
  author uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  calculation jsonb NOT NULL,
  confirmed_fee numeric(14,2) CHECK (confirmed_fee >= 0),
  confirmed_balance numeric(14,2),
  note text,
  fallback_accepted boolean NOT NULL DEFAULT false,
  receipt jsonb,
  PRIMARY KEY (case_id, revision)
);

-- An allocation references the actual movement and preserves its original currency.
CREATE TABLE eshop.cancellation_movement_allocations (
  case_id uuid NOT NULL REFERENCES eshop.cancellation_cases(id),
  transaction_id bigint NOT NULL REFERENCES eshop.transactions(id) ON DELETE RESTRICT,
  amount numeric(14,2) NOT NULL CHECK (amount > 0),
  author uuid NOT NULL,
  evidence text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (case_id, transaction_id)
);
CREATE INDEX cancellation_movement_allocations_source_idx ON eshop.cancellation_movement_allocations(transaction_id);

ALTER TABLE eshop.cancellation_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE eshop.cancellation_contracts ENABLE ROW LEVEL SECURITY;
ALTER TABLE eshop.cancellation_cnb_rates ENABLE ROW LEVEL SECURITY;
ALTER TABLE eshop.cancellation_cases ENABLE ROW LEVEL SECURITY;
ALTER TABLE eshop.cancellation_revisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE eshop.cancellation_movement_allocations ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON eshop.cancellation_policies, eshop.cancellation_contracts,
  eshop.cancellation_cnb_rates, eshop.cancellation_cases, eshop.cancellation_revisions,
  eshop.cancellation_movement_allocations FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE eshop.cancellation_contract_addenda (
  order_id bigint NOT NULL REFERENCES eshop.cancellation_contracts(order_id) ON DELETE CASCADE,
  version int NOT NULL,
  starts_at timestamptz NOT NULL,
  lines jsonb NOT NULL,
  evidence text NOT NULL,
  author uuid NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (order_id,version)
);
ALTER TABLE eshop.cancellation_contract_addenda ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_contract_addenda FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE eshop.cancellation_payment_instructions (
  case_id uuid NOT NULL,
  revision int NOT NULL,
  payment_info_id bigint NOT NULL UNIQUE REFERENCES eshop.payment_info(id),
  details jsonb NOT NULL,
  PRIMARY KEY (case_id,revision),
  FOREIGN KEY (case_id,revision) REFERENCES eshop.cancellation_revisions(case_id,revision)
);
ALTER TABLE eshop.cancellation_payment_instructions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_payment_instructions FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE eshop.cancellation_refund_links (
  request_id uuid PRIMARY KEY REFERENCES eshop.refund_requests(id),
  case_id uuid NOT NULL,
  revision int NOT NULL,
  FOREIGN KEY (case_id,revision) REFERENCES eshop.cancellation_revisions(case_id,revision)
);
CREATE INDEX cancellation_refund_links_case_idx ON eshop.cancellation_refund_links(case_id);
ALTER TABLE eshop.cancellation_refund_links ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_refund_links FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE eshop.cancellation_cnb_fetches (
  requested_on date PRIMARY KEY,
  attempted_at timestamptz NOT NULL
);
ALTER TABLE eshop.cancellation_cnb_fetches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_cnb_fetches FROM PUBLIC,anon,authenticated,service_role;

-- Supporting evidence points at the existing transaction ledger. Linking an
-- on-site payment does not change ordinary checkout or admit another person.
CREATE TABLE eshop.cancellation_external_receipts (
  transaction_id bigint PRIMARY KEY REFERENCES eshop.transactions(id) ON DELETE RESTRICT,
  order_id bigint NOT NULL REFERENCES eshop.orders(id) ON DELETE RESTRICT,
  command_id uuid NOT NULL UNIQUE,
  evidence text NOT NULL,
  author uuid NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX cancellation_external_receipts_order_idx ON eshop.cancellation_external_receipts(order_id);
ALTER TABLE eshop.cancellation_external_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_external_receipts FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE eshop.cancellation_review_drafts (
  order_id bigint PRIMARY KEY REFERENCES eshop.orders(id) ON DELETE CASCADE,
  input jsonb NOT NULL,
  fingerprint text NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  assigned_to uuid NOT NULL
);
ALTER TABLE eshop.cancellation_review_drafts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_review_drafts FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE eshop.cancellation_policy_drafts (
  organization_id bigint NOT NULL REFERENCES public.organizations(id),
  unit_id bigint REFERENCES public.units(id),
  scope_unit bigint GENERATED ALWAYS AS (coalesce(unit_id,0)) STORED,
  profile_id uuid NOT NULL,
  revision int NOT NULL,
  base_version int NOT NULL,
  rules jsonb NOT NULL,
  effective_at timestamptz NOT NULL,
  author uuid NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (organization_id,scope_unit,profile_id)
);
ALTER TABLE eshop.cancellation_policy_drafts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_policy_drafts FROM PUBLIC,anon,authenticated,service_role;
CREATE INDEX cancellation_policies_profile_idx ON eshop.cancellation_policies(organization_id,scope_unit,profile_id,version DESC);

CREATE TABLE eshop.cancellation_receipt_review (
  transaction_id bigint PRIMARY KEY REFERENCES eshop.transactions(id) ON DELETE CASCADE,
  order_id bigint NOT NULL REFERENCES eshop.orders(id) ON DELETE CASCADE,
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  reviewed_at timestamptz,
  reviewed_by uuid,
  CHECK ((reviewed_at IS NULL)=(reviewed_by IS NULL))
);
CREATE INDEX cancellation_receipt_review_open_idx ON eshop.cancellation_receipt_review(order_id) WHERE reviewed_at IS NULL;
ALTER TABLE eshop.cancellation_receipt_review ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON eshop.cancellation_receipt_review FROM PUBLIC,anon,authenticated,service_role;
