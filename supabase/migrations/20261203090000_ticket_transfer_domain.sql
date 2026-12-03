-- Install ticket transfer, resale settlement and buyer access without enabling the feature.

-- SOURCE: payment_providers/bank_transfer_recipient.sql
-- The stored instructions and preview use the same normalized bank recipient.
CREATE OR REPLACE FUNCTION public.bank_transfer_recipient_internal(
 p_iban text,p_name text,p_currency text)
RETURNS TABLE(iban text,recipient_name text)
LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 iban:=public.canonical_payment_reference_account_internal(p_iban);
 recipient_name:=trim(p_name);
 IF recipient_name IS NULL OR length(recipient_name) NOT BETWEEN 1 AND 70
    OR recipient_name ~ '[[:cntrl:]]' THEN
  RAISE EXCEPTION 'REFUND_RECIPIENT_INVALID';
 END IF;
 IF p_currency='CZK' AND iban NOT LIKE 'CZ%' THEN
  RAISE EXCEPTION 'SPD_DOMESTIC_ACCOUNT_REQUIRED';
 END IF;
 RETURN NEXT;
END $$;
REVOKE ALL ON FUNCTION public.bank_transfer_recipient_internal(text,text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.bank_transfer_recipient_internal(text,text,text) TO postgres;

-- SOURCE: ticket_resales/schema.sql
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

-- SOURCE: ticket_resales/wallet_schema.sql
-- Wallet identities never change which holder they belong to. A transferred
-- ticket reserves a fresh identity for both providers while sharing admission.
ALTER TABLE eshop.ticket_wallet_capabilities
 ADD COLUMN transfer_id uuid REFERENCES eshop.ticket_transfers(id) ON DELETE RESTRICT,
 ADD CONSTRAINT ticket_wallet_capabilities_transfer_id_key UNIQUE (transfer_id);

-- SOURCE: ticket_resales/wallet.sql
-- Provider projections and reconciliation take a Wallet identity. Resolve it
-- to the existing inventory ticket only within the trusted Wallet domain.
CREATE OR REPLACE FUNCTION public.ticket_wallet_source_ticket_internal(p_wallet_ticket bigint)
RETURNS bigint LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT CASE WHEN c.transfer_id IS NULL THEN p_wallet_ticket ELSE r.ticket_id END
 FROM (SELECT p_wallet_ticket AS id) input
 LEFT JOIN eshop.ticket_wallet_capabilities c ON c.ticket_id=input.id
 LEFT JOIN eshop.ticket_transfers r ON r.id=c.transfer_id AND r.state='completed';
$$;

CREATE OR REPLACE FUNCTION public.prepare_ticket_transfer_wallet_internal(p_transfer uuid)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE r eshop.ticket_transfers; o public.occasions; f jsonb;
BEGIN
 SELECT * INTO r FROM eshop.ticket_transfers WHERE id=p_transfer AND state='completed';
 IF r.id IS NULL THEN RETURN; END IF;
 SELECT * INTO o FROM public.occasions WHERE id=r.occasion_id AND organization=r.organization_id;
 SELECT feature INTO f FROM jsonb_array_elements(o.features) feature WHERE feature->>'code'='ticket';
 IF NOT coalesce((f->>'is_enabled')::boolean,false)
  OR NOT public.ticket_wallet_enabled(f)
  OR o.start_time IS NULL OR o.end_time IS NULL OR o.end_time<=now() OR nullif(btrim(o.title),'') IS NULL
  OR NOT EXISTS(SELECT 1 FROM eshop.ticket_wallet_integrations i
    WHERE i.organization=r.organization_id AND NOT i.paused AND (i.publishing_ready OR i.apple_publishing_ready))
  OR EXISTS(SELECT 1 FROM eshop.ticket_wallet_capabilities WHERE transfer_id=r.id)
  OR EXISTS(SELECT 1 FROM eshop.ticket_wallet_audit WHERE token_hash=r.buyer_token_hash)
  OR EXISTS(SELECT 1 FROM eshop.ticket_wallet_collections WHERE token_hash=r.buyer_token_hash)
 THEN RETURN; END IF;
 -- Reserve from the same sequence so neither a previous Wallet object nor
 -- a future inventory ticket can share this provider identity.
 INSERT INTO eshop.ticket_wallet_capabilities(
  ticket_id,transfer_id,organization,occasion,order_id,token_hash,sealed,recipient,message_id,expires_at,event_end_at)
 VALUES(nextval('eshop.tickets_id_seq'),r.id,r.organization_id,r.occasion_id,r.order_id,
  r.buyer_token_hash,'{}',r.buyer_email,r.id,o.end_time+interval '7 days',o.end_time)
 ON CONFLICT DO NOTHING;
END $$;

CREATE OR REPLACE FUNCTION public.ticket_transfer_buyer_wallet_internal(p_transfer uuid)
RETURNS text LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE origin text; wallet_ticket bigint;
BEGIN
 SELECT i.web_origin,c.ticket_id INTO origin,wallet_ticket
 FROM eshop.ticket_wallet_capabilities c JOIN eshop.ticket_wallet_integrations i ON i.organization=c.organization
 WHERE c.transfer_id=p_transfer AND NOT i.paused AND (i.publishing_ready OR i.apple_publishing_ready);
 IF origin IS NOT NULL AND public.ticket_wallet_state_internal(wallet_ticket) IN ('ACTIVE','COMPLETED') THEN
  RETURN origin;
 END IF;
 RETURN NULL;
END $$;

REVOKE ALL ON FUNCTION public.ticket_wallet_source_ticket_internal(bigint),
 public.prepare_ticket_transfer_wallet_internal(uuid),public.ticket_transfer_buyer_wallet_internal(uuid)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.ticket_wallet_source_ticket_internal(bigint),
 public.prepare_ticket_transfer_wallet_internal(uuid),public.ticket_transfer_buyer_wallet_internal(uuid)
 TO postgres;

-- SOURCE: ticket_resales/finance_schema.sql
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

-- SOURCE: ticket_resales/finance_quote.sql
CREATE OR REPLACE FUNCTION public.ticket_transfer_quote_internal(
 p_form bigint,p_method text,p_gross numeric,p_currency text,p_rule jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE fee numeric:=0; bps integer; fixed numeric;
BEGIN
 IF p_form IS NULL OR p_method IS NULL OR p_method NOT IN ('free','bank','stripe')
    OR p_currency IS NULL OR p_currency NOT IN ('EUR','CZK','USD','GBP','PLN')
    OR p_gross IS NULL OR NOT (p_gross BETWEEN 0 AND 9999999999.99)
    OR p_gross<>round(p_gross,2) OR ((p_method='free')<>(p_gross=0)) THEN
  RAISE EXCEPTION 'TICKET_RESALE_QUOTE_INVALID';
 END IF;
 IF p_method='stripe' THEN
  IF coalesce(p_rule->>'bps','') !~ '^[0-9]{1,5}$'
     OR coalesce(p_rule->>'fixed','') !~ '^[0-9]{1,10}([.][0-9]{1,2})?$' THEN
   RAISE EXCEPTION 'TICKET_RESALE_FEE_RULE_REQUIRED';
  END IF;
  bps:=(p_rule->>'bps')::integer;
  fixed:=(p_rule->>'fixed')::numeric;
  fee:=round(p_gross*bps/10000,2)+fixed;
  IF bps>10000 OR fee>=p_gross THEN RAISE EXCEPTION 'TICKET_RESALE_FEE_INVALID'; END IF;
 END IF;
 RETURN jsonb_build_object('gross',round(p_gross,2)::text,'fee',round(fee,2)::text,
  'net',round(p_gross-fee,2)::text,'currency',p_currency);
END $$;

CREATE OR REPLACE FUNCTION public.ticket_resale_reference_internal(p_payout boolean)
RETURNS text LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 serial text:=nextval('eshop.ticket_resale_reference_seq')::text;
 tag text:=CASE WHEN p_payout THEN 'TP' ELSE 'TC' END;
 -- ASCII letters expanded per ISO 11649, followed by RF00 (271500).
 digits text:=CASE WHEN p_payout THEN '2925' ELSE '2912' END;
BEGIN
 RETURN 'RF'||lpad((98-mod((digits||serial||'271500')::numeric,97))::text,2,'0')||tag||serial;
END $$;

CREATE OR REPLACE FUNCTION public.ticket_resale_bank_instructions_internal(p_transfer uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('iban',public.canonical_payment_reference_account_internal(c.physical_account),
  'recipientName',coalesce(nullif(b.creditor_name,''),b.title),'amount',t.gross::text,'currency',t.currency,
  'reference',f.collection_reference,'creditorReference',f.collection_reference,'message',f.collection_reference)
 FROM eshop.ticket_transfers t JOIN eshop.ticket_resale_finances f ON f.transfer_id=t.id
 JOIN eshop.bank_sync_connections c ON c.id=f.bank_sync_connection_id
 JOIN eshop.bank_accounts b ON b.id=t.payout_bank_account_id WHERE t.id=p_transfer AND t.method='bank'
$$;

CREATE OR REPLACE FUNCTION public.prepare_ticket_resale_finance_internal(p_transfer uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE t eshop.ticket_transfers; f eshop.ticket_resale_finances; bank eshop.bank_accounts; conn uuid; bank_conn bigint;
BEGIN
 SELECT * INTO STRICT t FROM eshop.ticket_transfers WHERE id=p_transfer FOR UPDATE;
 IF t.method='free' THEN RETURN '{}'::jsonb; END IF;
 SELECT * INTO STRICT bank FROM eshop.bank_accounts WHERE id=t.payout_bank_account_id
  AND type IS DISTINCT FROM 'CASH' AND NOT public.is_demo_bank_account(id)
  AND t.currency=ANY(supported_currencies)
  AND EXISTS(SELECT 1 FROM eshop.bank_account_users a WHERE a.bank_account=bank_accounts.id
   AND a.is_admin AND public.notification_center_bank_admin(bank_accounts.id,a."user"))
  AND EXISTS(SELECT 1 FROM eshop.unit_bank_accounts link JOIN public.occasions o ON o.unit=link.unit
   WHERE link.bank_account=bank_accounts.id AND o.id=t.occasion_id AND o.organization=t.organization_id);
 SELECT c.id INTO bank_conn FROM eshop.bank_sync_connections c
 WHERE (c.bank_account_id=bank.id OR EXISTS(SELECT 1 FROM eshop.bank_sync_account_aliases a WHERE a.connection_id=c.id AND a.bank_account_id=bank.id))
  AND c.mode='api' AND c.state IN ('connected','degraded') AND c.legacy_blocked_at IS NOT NULL
  AND public.try_payment_reference_account_internal(c.physical_account)=public.canonical_payment_reference_account_internal(bank.account_number)
  AND t.currency IN ('CZK','EUR') AND (t.currency<>'EUR' OR c.refund_rf_verified)
  AND NOT EXISTS(SELECT 1 FROM eshop.bank_sync_operations op WHERE op.operation='suspend' AND op.state IN ('pending','running','uncertain')
   AND (op.bank_account_id IN (bank.id,c.bank_account_id) OR EXISTS(SELECT 1 FROM eshop.bank_sync_account_aliases a
   WHERE a.connection_id=c.id AND a.bank_account_id=op.bank_account_id)));
 IF bank_conn IS NULL THEN RAISE EXCEPTION 'TICKET_RESALE_BANK_SYNC_REQUIRED'; END IF;
 PERFORM 1 FROM public.bank_transfer_recipient_internal(t.seller_iban,t.seller_name,t.currency);
 IF t.fee IS NULL OR t.gross IS NULL OR t.fee<0 OR t.gross<=t.fee OR (t.method='bank' AND t.fee<>0) THEN
  RAISE EXCEPTION 'TICKET_RESALE_QUOTE_INVALID'; END IF;
 SELECT * INTO f FROM eshop.ticket_resale_finances WHERE transfer_id=t.id;
 IF NOT FOUND THEN
  IF t.method='stripe' THEN
   SELECT public.payment_provider_connection_internal(data->'payments','stripe') INTO conn FROM public.forms WHERE id=t.form_id;
   IF conn IS NULL OR NOT (public.stripe_form_payment_availability_internal(t.form_id)->'available' ? 'stripe') THEN
    RAISE EXCEPTION 'TICKET_RESALE_STRIPE_UNAVAILABLE'; END IF;
  END IF;
  INSERT INTO eshop.ticket_resale_finances(transfer_id,bank_sync_connection_id,collection_reference,payout_reference,stripe_connection_id)
   VALUES(t.id,bank_conn,public.ticket_resale_reference_internal(false),public.ticket_resale_reference_internal(true),conn) RETURNING * INTO f;
 END IF;
 IF t.method='stripe' THEN RETURN '{}'::jsonb; END IF;
 RETURN public.ticket_resale_bank_instructions_internal(t.id);
END $$;

CREATE OR REPLACE FUNCTION public.activate_ticket_resale_payout_internal(p_transfer uuid)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
BEGIN
 UPDATE eshop.ticket_resale_finances f SET payout_due_at=coalesce(f.payout_due_at,clock_timestamp())
 FROM eshop.ticket_transfers t WHERE t.id=p_transfer AND t.id=f.transfer_id AND t.state='completed' AND f.buyer_verified_at IS NOT NULL;
 IF NOT FOUND THEN RAISE EXCEPTION 'TICKET_RESALE_PAYOUT_UNFUNDED'; END IF;
END $$;

REVOKE ALL ON FUNCTION public.ticket_transfer_quote_internal(bigint,text,numeric,text,jsonb),
 public.ticket_resale_bank_instructions_internal(uuid),public.ticket_resale_reference_internal(boolean),public.prepare_ticket_resale_finance_internal(uuid),
 public.activate_ticket_resale_payout_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: ticket_resales/finance_bank.sql
-- Only the persisted, verified bank feed reaches this function. Keep unrelated
-- transactions available to the existing order/refund matcher.
CREATE OR REPLACE FUNCTION public.observe_ticket_resale_bank_internal(p_transaction bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 movement eshop.transactions; sale eshop.ticket_transfers; finance eshop.ticket_resale_finances;
 existing eshop.ticket_resale_bank_facts; matches uuid[]; movement_refs text[]; purpose text;
 recipient text; reason text:='verified'; order_id bigint; completed boolean;
BEGIN
 SELECT * INTO movement FROM eshop.transactions WHERE id=p_transaction FOR UPDATE;
 IF NOT FOUND OR movement.ingest_source IS DISTINCT FROM 'banksync_api'
  OR public.is_demo_bank_account(movement.bank_account_id) THEN RETURN jsonb_build_object('matched',false); END IF;
 SELECT * INTO existing FROM eshop.ticket_resale_bank_facts WHERE transaction_id=movement.id;
 IF FOUND THEN RETURN jsonb_build_object('matched',true,'status',existing.result,'transferId',existing.transfer_id); END IF;
 SELECT array_agg(value) INTO movement_refs FROM public.bank_transaction_signals_internal(movement.vs,
  movement.payer_reference,movement.message_for_recipient,movement.user_identification,movement.comment) WHERE kind='rf';
 IF movement_refs IS NULL THEN RETURN jsonb_build_object('matched',false); END IF;
 SELECT array_agg(f.transfer_id) INTO matches FROM eshop.ticket_resale_finances f
 JOIN eshop.ticket_transfers t ON t.id=f.transfer_id
 WHERE (f.collection_reference=ANY(movement_refs) OR f.payout_reference=ANY(movement_refs))
  AND (t.payout_bank_account_id=movement.bank_account_id OR public.bank_sync_accounts_match(movement.id,t.payout_bank_account_id));
 IF matches IS NULL THEN RETURN jsonb_build_object('matched',false); END IF;
 IF cardinality(matches)<>1 OR cardinality(movement_refs)<>1 THEN RETURN jsonb_build_object('matched',true,'status','ambiguous_reference'); END IF;
 SELECT t.order_id INTO STRICT order_id FROM eshop.ticket_transfers t WHERE t.id=matches[1];
 PERFORM public.lock_customer_order_change_internal(order_id);
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=matches[1] FOR UPDATE;
 SELECT * INTO STRICT finance FROM eshop.ticket_resale_finances WHERE transfer_id=sale.id FOR UPDATE;
 purpose:=CASE WHEN movement_refs[1]=finance.collection_reference THEN 'collection' ELSE 'payout' END;
 IF EXISTS(SELECT 1 FROM public.bank_sync_api_review_row_internal(movement.id) r WHERE r.delivery_id IS NOT NULL
    AND r.resolution->>'action' IS DISTINCT FROM 'api_distinct') THEN
  -- A later review-resolution replay can match this same bank fact.
  RETURN jsonb_build_object('matched',true,'status','duplicate_review_required','transferId',sale.id);
 END IF;
 IF NOT EXISTS(SELECT 1 FROM eshop.bank_transaction_identities i JOIN eshop.bank_sync_connections c
  ON c.instance_id=i.instance_id AND c.provider=i.provider AND c.physical_account=i.physical_account
  WHERE i.transaction_id=movement.id AND i.identity_kind='movement' AND c.id=finance.bank_sync_connection_id) THEN
  reason:='bank_identity_mismatch';
 ELSIF EXISTS(SELECT 1 FROM public.bank_transaction_reference_candidates_internal(movement) candidates
  WHERE cardinality(candidates.payment_ids)>0) THEN reason:='conflicting_order_reference';
 ELSIF movement.payment_info IS NOT NULL OR EXISTS(SELECT 1 FROM eshop.refund_settlements WHERE transaction_id=movement.id) THEN
  reason:='already_allocated';
 ELSIF upper(trim(movement.currency::text)) IS DISTINCT FROM sale.currency THEN reason:='currency_mismatch';
 ELSIF purpose='collection' THEN
  IF sale.method<>'bank' OR movement.amount IS DISTINCT FROM sale.gross THEN reason:='amount_or_method_mismatch';
  ELSIF finance.buyer_verified_at IS NOT NULL THEN reason:='duplicate_payment';
  ELSIF sale.state<>'awaiting_payment' OR sale.accepted_at IS NULL OR sale.expires_at<=clock_timestamp()
      OR movement.date IS NULL OR movement.date::date<(sale.accepted_at AT TIME ZONE 'UTC')::date THEN reason:='outside_payment_window'; END IF;
 ELSE
  recipient:=public.try_payment_reference_account_internal(CASE WHEN movement.counter_account LIKE '%/%'
   OR movement.counter_account ~ '^[A-Za-z]{2}' THEN movement.counter_account ELSE movement.counter_account||'/'||movement.bank_code END);
  IF finance.payout_due_at IS NULL OR sale.state<>'completed' OR movement.date IS NULL
   OR movement.date::date<(finance.payout_due_at AT TIME ZONE 'UTC')::date THEN reason:='payout_not_due';
  ELSIF finance.payout_settled_at IS NOT NULL THEN reason:='duplicate_payout';
  ELSIF movement.amount IS DISTINCT FROM -(sale.gross-sale.fee) THEN reason:='amount_mismatch';
  ELSIF recipient IS DISTINCT FROM public.canonical_payment_reference_account_internal(sale.seller_iban) THEN reason:='recipient_mismatch'; END IF;
 END IF;
 INSERT INTO eshop.ticket_resale_bank_facts(transaction_id,transfer_id,purpose,result,reason)
 VALUES(movement.id,sale.id,purpose,CASE WHEN reason='verified' THEN 'verified' ELSE 'review' END,reason);
 IF reason='verified' AND purpose='collection' THEN
  UPDATE eshop.ticket_resale_finances SET buyer_verified_at=clock_timestamp() WHERE transfer_id=sale.id;
  completed:=public.complete_ticket_transfer_internal(sale.id);
 ELSIF reason='verified' THEN
  UPDATE eshop.ticket_resale_finances SET payout_settled_at=clock_timestamp() WHERE transfer_id=sale.id;
 END IF;
 RETURN jsonb_build_object('matched',true,'status',CASE WHEN completed IS FALSE THEN 'needs_review' ELSE reason END,'transferId',sale.id);
END $$;
REVOKE ALL ON FUNCTION public.observe_ticket_resale_bank_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_ticket_resale_payouts(p_bank_account bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE entries jsonb;
BEGIN
 IF public.can_manage_bank_account(p_bank_account) IS NOT TRUE OR public.get_is_admin_on_bank_account(p_bank_account) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 SELECT coalesce(jsonb_agg(row_data ORDER BY due_at DESC),'[]'::jsonb) INTO entries FROM (
  SELECT f.payout_due_at due_at,jsonb_build_object('transferId',t.id,'orderId',t.order_id,'ticketId',t.ticket_id,
   'recipientIban',public.canonical_payment_reference_account_internal(t.seller_iban),'recipientName',t.seller_name,
   'amount',(t.gross-t.fee)::text,'currency',t.currency,'reference',f.payout_reference,
   'dueAt',f.payout_due_at,'settledAt',f.payout_settled_at,
   'status',CASE WHEN f.payout_settled_at IS NOT NULL THEN 'settled'
    WHEN EXISTS(SELECT 1 FROM eshop.ticket_resale_bank_facts b WHERE b.transfer_id=t.id AND b.purpose='payout' AND b.result='review')
     THEN 'review' ELSE 'pending' END) row_data
  FROM eshop.ticket_transfers t JOIN eshop.ticket_resale_finances f ON f.transfer_id=t.id
  WHERE t.payout_bank_account_id=p_bank_account AND f.payout_due_at IS NOT NULL
   AND (f.payout_settled_at IS NOT NULL OR (f.stripe_refund_observed_at IS NULL AND f.stripe_dispute_observed_at IS NULL))
 ) payouts;
 RETURN entries;
END $$;
REVOKE ALL ON FUNCTION public.get_ticket_resale_payouts(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_ticket_resale_payouts(bigint) TO authenticated;

-- SOURCE: ticket_resales/finance_recovery.sql
-- An unpaid invitation releases its ticket when the hold expires. Financial
-- identities outlive the hold so a delayed bank or Stripe payment remains traceable.
CREATE OR REPLACE FUNCTION public.ticket_transfer_reservation_active_internal(p_transfer uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM eshop.ticket_transfers t
  LEFT JOIN eshop.ticket_resale_finances f ON f.transfer_id=t.id WHERE t.id=p_transfer
  AND (t.state IN ('completed','needs_review') OR (t.state IN ('offered','awaiting_payment')
   AND (t.expires_at>statement_timestamp() OR f.buyer_verified_at IS NOT NULL))))
$$;

CREATE OR REPLACE FUNCTION public.release_ticket_transfer_internal(p_transfer uuid,p_cancel boolean)
RETURNS text LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE sale eshop.ticket_transfers; oid bigint;
BEGIN
 SELECT t.order_id INTO STRICT oid FROM eshop.ticket_transfers t WHERE t.id=p_transfer;
 PERFORM public.lock_customer_order_change_internal(oid);
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=p_transfer FOR UPDATE;
 IF sale.state NOT IN ('offered','awaiting_payment') THEN RETURN sale.state; END IF;
 IF sale.expires_at>clock_timestamp() AND p_cancel IS NOT TRUE THEN RETURN sale.state; END IF;
 IF EXISTS(SELECT 1 FROM eshop.ticket_resale_finances WHERE transfer_id=p_transfer AND buyer_verified_at IS NOT NULL) THEN
  RETURN sale.state;
 END IF;
 -- A recipient who accepted still has time to send money. Explicit withdrawal
 -- is only available before acceptance; expiry uses the deadline both parties saw.
 IF p_cancel IS TRUE AND sale.accepted_at IS NOT NULL AND sale.expires_at>clock_timestamp() THEN RETURN sale.state; END IF;
 UPDATE eshop.ticket_transfers SET state=CASE WHEN expires_at<=clock_timestamp() THEN 'expired' ELSE 'cancelled' END
 WHERE id=sale.id RETURNING state INTO sale.state;
 RETURN sale.state;
END $$;

-- Distinct from the seller payout queue: these items are investigated by the
-- bank administrator. Acknowledging a discrepancy is never evidence of a refund.
CREATE OR REPLACE FUNCTION public.get_ticket_resale_finance_reviews(p_bank_account bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE entries jsonb;
BEGIN
 IF public.can_manage_bank_account(p_bank_account) IS NOT TRUE OR public.get_is_admin_on_bank_account(p_bank_account) IS NOT TRUE THEN
  RAISE insufficient_privilege; END IF;
 WITH sales AS (
  SELECT t.id,t.order_id,t.ticket_id,t.method,t.gross,t.fee,t.currency,t.state,f.collection_reference,
   f.payout_reference,f.stripe_payment_review,f.stripe_session_id,f.stripe_intent_id,f.stripe_paid_at,
   f.stripe_refund_observed_at,f.stripe_dispute_observed_at,f.payout_settled_at
  FROM eshop.ticket_transfers t JOIN eshop.ticket_resale_finances f ON f.transfer_id=t.id
  WHERE t.payout_bank_account_id=p_bank_account
 ), issues AS (
  SELECT s.id,s.order_id,s.ticket_id,s.method,s.state,b.observed_at,
   jsonb_build_object('source','bank','purpose',b.purpose,'reason',b.reason,'transactionId',b.transaction_id,
    'amount',m.amount::text,'currency',trim(m.currency),'reference',CASE WHEN b.purpose='collection' THEN s.collection_reference ELSE s.payout_reference END,
    'expectedAmount',CASE WHEN b.purpose='collection' THEN s.gross::text ELSE (s.fee-s.gross)::text END,'expectedCurrency',s.currency) details
  FROM sales s JOIN eshop.ticket_resale_bank_facts b ON b.transfer_id=s.id JOIN eshop.transactions m ON m.id=b.transaction_id
  WHERE b.result='review' OR (b.purpose='collection' AND b.result='verified' AND s.state='needs_review')
  UNION ALL
  SELECT s.id,s.order_id,s.ticket_id,s.method,s.state,s.stripe_paid_at,
   jsonb_build_object('source','stripe','purpose','collection','reason','paid_without_transfer','sessionId',s.stripe_session_id,
    'paymentIntentId',s.stripe_intent_id,'amount',s.gross::text,'currency',s.currency)
  FROM sales s WHERE s.stripe_payment_review AND s.stripe_refund_observed_at IS NULL AND s.stripe_dispute_observed_at IS NULL
  UNION ALL
  SELECT s.id,s.order_id,s.ticket_id,s.method,s.state,observed.at,
   jsonb_build_object('source','stripe','purpose','collection','reason',observed.reason,
    'paymentIntentId',s.stripe_intent_id,'saleAmount',s.gross::text,'currency',s.currency,
    'payoutSettledAt',s.payout_settled_at)
  FROM sales s CROSS JOIN LATERAL (VALUES ('stripe_refund',s.stripe_refund_observed_at),
   ('stripe_dispute',s.stripe_dispute_observed_at)) observed(reason,at) WHERE observed.at IS NOT NULL
 ) SELECT coalesce(jsonb_agg(details||jsonb_build_object('transferId',id,'orderId',order_id,'ticketId',ticket_id,
   'method',method,'state',state,'observedAt',observed_at) ORDER BY observed_at DESC,id),'[]') INTO entries FROM issues;
 RETURN entries;
END $$;

REVOKE ALL ON FUNCTION public.ticket_transfer_reservation_active_internal(uuid),public.release_ticket_transfer_internal(uuid,boolean),
 public.get_ticket_resale_finance_reviews(bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_ticket_resale_finance_reviews(bigint) TO authenticated;

-- SOURCE: ticket_resales/finance_stripe.sql
-- Service RPCs sit behind the buyer-capability endpoint and the verified Stripe
-- provider reader. Never accept payment facts from the checkout return URL.
CREATE OR REPLACE FUNCTION public.ticket_resale_stripe_context(p_transfer uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE sale eshop.ticket_transfers; finance eshop.ticket_resale_finances; conn eshop.stripe_connections;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=p_transfer AND method='stripe';
 SELECT * INTO STRICT finance FROM eshop.ticket_resale_finances WHERE transfer_id=sale.id;
 SELECT * INTO STRICT conn FROM eshop.stripe_connections WHERE id=finance.stripe_connection_id;
 RETURN jsonb_build_object('transferId',sale.id,'accountId',conn.account_id,'livemode',conn.livemode,
  'amountMinor',(sale.gross*100)::bigint,'currency',sale.currency,'sessionId',finance.stripe_session_id,
  'expiresAt',sale.expires_at,'createdAt',sale.created_at,'state',sale.state,'canCreate',coalesce(
   sale.state='awaiting_payment' AND sale.accepted_at IS NOT NULL AND sale.expires_at>=now()+interval '31 minutes'
   AND finance.stripe_session_id IS NULL AND (public.stripe_form_payment_availability_internal(sale.form_id)->'available' ? 'stripe')
   AND conn.id=(SELECT public.payment_provider_connection_internal(data->'payments','stripe') FROM public.forms WHERE id=sale.form_id),false));
END $$;

CREATE OR REPLACE FUNCTION public.bind_ticket_resale_stripe_session(
 p_transfer uuid,p_account text,p_livemode boolean,p_session text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE context jsonb;
BEGIN
 PERFORM public.require_service_role();
 PERFORM 1 FROM eshop.ticket_resale_finances WHERE transfer_id=p_transfer FOR UPDATE;
 context:=public.ticket_resale_stripe_context(p_transfer);
 IF context->>'accountId' IS DISTINCT FROM p_account OR (context->>'livemode')::boolean IS DISTINCT FROM p_livemode
  OR coalesce(p_session,'') !~ '^cs_[A-Za-z0-9_]{1,250}$'
  OR (context->>'sessionId' IS NOT NULL AND context->>'sessionId'<>p_session) THEN
  RAISE EXCEPTION 'TICKET_RESALE_STRIPE_SESSION_CONFLICT'; END IF;
 UPDATE eshop.ticket_resale_finances SET stripe_session_id=p_session WHERE transfer_id=p_transfer;
 RETURN context||jsonb_build_object('sessionId',p_session,'canCreate',false);
END $$;

CREATE OR REPLACE FUNCTION public.record_ticket_resale_stripe_payment(
 p_transfer uuid,p_account text,p_livemode boolean,p_session text,p_intent text,p_amount_minor bigint,
 p_currency text,p_paid_at timestamptz,p_processor_fee_minor bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE sale eshop.ticket_transfers; finance eshop.ticket_resale_finances; conn eshop.stripe_connections;
 order_id bigint; completed boolean:=false;
BEGIN
 PERFORM public.require_service_role();
 SELECT t.order_id INTO STRICT order_id FROM eshop.ticket_transfers t WHERE t.id=p_transfer AND t.method='stripe';
 PERFORM public.lock_customer_order_change_internal(order_id);
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=p_transfer FOR UPDATE;
 SELECT * INTO STRICT finance FROM eshop.ticket_resale_finances WHERE transfer_id=sale.id FOR UPDATE;
 SELECT * INTO STRICT conn FROM eshop.stripe_connections WHERE id=finance.stripe_connection_id;
 IF conn.account_id IS DISTINCT FROM p_account OR conn.livemode IS DISTINCT FROM p_livemode
  OR finance.stripe_session_id IS NULL OR finance.stripe_session_id IS DISTINCT FROM p_session
  OR coalesce(p_intent,'') !~ '^pi_[A-Za-z0-9]{1,250}$' OR p_amount_minor IS DISTINCT FROM (100*sale.gross)::bigint
  OR upper(p_currency) IS DISTINCT FROM sale.currency OR p_paid_at IS NULL OR p_paid_at>clock_timestamp()+interval '1 minute'
  OR p_processor_fee_minor<0 OR (finance.stripe_intent_id IS NOT NULL AND
   (finance.stripe_intent_id<>p_intent OR (finance.stripe_paid_at IS NOT NULL AND finance.stripe_paid_at<>p_paid_at)))
  OR (finance.processor_fee_minor IS NOT NULL AND p_processor_fee_minor IS NOT NULL AND finance.processor_fee_minor<>p_processor_fee_minor)
 THEN RAISE EXCEPTION 'TICKET_RESALE_STRIPE_FACT_CONFLICT'; END IF;
 UPDATE eshop.ticket_resale_finances SET stripe_intent_id=p_intent,stripe_paid_at=p_paid_at,
  processor_fee_minor=coalesce(processor_fee_minor,p_processor_fee_minor),buyer_verified_at=coalesce(buyer_verified_at,clock_timestamp())
 WHERE transfer_id=sale.id;
 IF sale.state='completed' THEN completed:=true;
 ELSIF finance.stripe_refund_observed_at IS NULL AND finance.stripe_dispute_observed_at IS NULL
   AND sale.state='awaiting_payment' AND sale.accepted_at IS NOT NULL AND p_paid_at>=date_trunc('second',sale.accepted_at)
   AND p_paid_at<=sale.expires_at AND sale.expires_at>clock_timestamp() THEN
  completed:=public.complete_ticket_transfer_internal(sale.id);
 END IF;
 IF NOT completed THEN
  UPDATE eshop.ticket_resale_finances SET stripe_payment_review=true WHERE transfer_id=sale.id;
  IF sale.state IN ('offered','awaiting_payment') THEN
   UPDATE eshop.ticket_transfers SET state='needs_review' WHERE id=sale.id;
  END IF;
 END IF;
 RETURN jsonb_build_object('matched',true,'status',CASE WHEN completed THEN 'completed' ELSE 'needs_review' END,'transferId',sale.id);
END $$;

REVOKE ALL ON FUNCTION public.ticket_resale_stripe_context(uuid),public.bind_ticket_resale_stripe_session(uuid,text,boolean,text),
 public.record_ticket_resale_stripe_payment(uuid,text,boolean,text,text,bigint,text,timestamptz,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ticket_resale_stripe_context(uuid),public.bind_ticket_resale_stripe_session(uuid,text,boolean,text),
 public.record_ticket_resale_stripe_payment(uuid,text,boolean,text,text,bigint,text,timestamptz,bigint) TO service_role;

-- Some refund/dispute events carry only the connected account and PaymentIntent.
CREATE OR REPLACE FUNCTION public.find_ticket_resale_stripe_transfer(p_account text,p_livemode boolean,p_intent text)
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE result uuid;
BEGIN
 PERFORM public.require_service_role();
 SELECT f.transfer_id INTO result FROM eshop.ticket_resale_finances f
 JOIN eshop.stripe_connections c ON c.id=f.stripe_connection_id
 WHERE c.account_id=p_account AND c.livemode=p_livemode AND f.stripe_intent_id=p_intent;
 RETURN result;
END $$;

CREATE OR REPLACE FUNCTION public.record_ticket_resale_stripe_review(
 p_transfer uuid,p_account text,p_livemode boolean,p_intent text,p_reason text,p_session text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE sale eshop.ticket_transfers; finance eshop.ticket_resale_finances; conn eshop.stripe_connections; oid bigint;
BEGIN
 PERFORM public.require_service_role();
 SELECT t.order_id INTO STRICT oid FROM eshop.ticket_transfers t WHERE t.id=p_transfer AND method='stripe';
 PERFORM public.lock_customer_order_change_internal(oid);
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=p_transfer FOR UPDATE;
 SELECT * INTO STRICT finance FROM eshop.ticket_resale_finances WHERE transfer_id=p_transfer FOR UPDATE;
 SELECT * INTO STRICT conn FROM eshop.stripe_connections WHERE id=finance.stripe_connection_id;
 IF conn.account_id IS DISTINCT FROM p_account OR conn.livemode IS DISTINCT FROM p_livemode
  OR coalesce(p_intent,'') !~ '^pi_[A-Za-z0-9]{1,250}$' OR p_reason IS NULL OR p_reason NOT IN ('refund','dispute')
  OR finance.stripe_session_id IS NULL OR (p_session IS NOT NULL AND p_session<>finance.stripe_session_id)
  OR (finance.stripe_intent_id IS NULL AND p_session IS NULL)
  OR (finance.stripe_intent_id IS NOT NULL AND finance.stripe_intent_id<>p_intent) THEN
  RAISE EXCEPTION 'TICKET_RESALE_STRIPE_REVIEW_CONFLICT';
 END IF;
 UPDATE eshop.ticket_resale_finances SET stripe_intent_id=p_intent,
  stripe_refund_observed_at=CASE WHEN p_reason='refund' THEN coalesce(stripe_refund_observed_at,clock_timestamp()) ELSE stripe_refund_observed_at END,
  stripe_dispute_observed_at=CASE WHEN p_reason='dispute' THEN coalesce(stripe_dispute_observed_at,clock_timestamp()) ELSE stripe_dispute_observed_at END
 WHERE transfer_id=p_transfer;
 RETURN jsonb_build_object('matched',true,'status','needs_review','transferId',p_transfer);
END $$;

REVOKE ALL ON FUNCTION public.find_ticket_resale_stripe_transfer(text,boolean,text),
 public.record_ticket_resale_stripe_review(uuid,text,boolean,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.find_ticket_resale_stripe_transfer(text,boolean,text),
 public.record_ticket_resale_stripe_review(uuid,text,boolean,text,text,text) TO service_role;

-- SOURCE: ticket_resales/eligibility.sql
CREATE OR REPLACE FUNCTION public.ticket_transfer_completed_internal(p_ticket bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM eshop.ticket_transfers WHERE ticket_id=p_ticket AND state='completed')
$$;

-- An active offer freezes offline admission. A resolved transfer remains
-- online-only so captured identity never outruns the revocation.
CREATE OR REPLACE FUNCTION public.ticket_transfer_admission_online_only_internal(p_ticket bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(SELECT 1 FROM eshop.ticket_transfers WHERE ticket_id=p_ticket
  AND public.ticket_transfer_reservation_active_internal(id))
$$;

CREATE OR REPLACE FUNCTION public.ticket_transfer_ticket_eligible_internal(p_order bigint,p_ticket bigint)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT EXISTS(
  SELECT 1 FROM eshop.orders o JOIN eshop.tickets t ON t.id=p_ticket AND t.occasion=o.occasion
  WHERE o.id=p_order AND o.state IN ('paid','sent') AND t.state IN ('paid','sent') AND t.ticket_symbol IS NOT NULL
   AND o.source_waitlist_order_id IS NULL AND NOT EXISTS(SELECT 1 FROM eshop.orders child WHERE child.source_waitlist_order_id=o.id)
   AND NOT EXISTS(SELECT 1 FROM eshop.order_deletion_fences d WHERE d.order_id=o.id)
   AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=t.id AND x."order"=o.id)
   AND NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=t.id AND x."order"<>o.id)
   AND public.provider_ticket_admission_allowed_internal(t.id)
 )
$$;

CREATE OR REPLACE FUNCTION public.ticket_transfer_rule_methods_internal(p_form bigint,p_rule jsonb,p_currency text)
RETURNS text[] LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE methods text[]:=ARRAY['free']; bank_id bigint; scope_unit bigint; stripe jsonb;
BEGIN
 IF p_rule->'enabled' IS DISTINCT FROM 'true'::jsonb THEN RETURN '{}'::text[]; END IF;
 IF NOT (p_rule ? 'payout_bank_account') THEN RETURN methods; END IF;
 bank_id:=(p_rule->>'payout_bank_account')::bigint;
 SELECT oc.unit INTO scope_unit FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion WHERE f.id=p_form;
 IF NOT EXISTS(SELECT 1 FROM eshop.unit_bank_accounts link JOIN eshop.bank_accounts b ON b.id=link.bank_account
  JOIN eshop.bank_sync_connections c ON c.bank_account_id=b.id
     OR EXISTS(SELECT 1 FROM eshop.bank_sync_account_aliases a WHERE a.bank_account_id=b.id AND a.connection_id=c.id)
  WHERE link.unit=scope_unit AND b.id=bank_id AND c.state IN ('connected','degraded')
   AND p_currency IN ('CZK','EUR') AND p_currency=ANY(b.supported_currencies)
   AND c.mode='api' AND c.legacy_blocked_at IS NOT NULL
   AND (p_currency<>'EUR' OR c.refund_rf_verified)
   AND NOT public.is_demo_bank_account(b.id)
   AND EXISTS(SELECT 1 FROM eshop.bank_account_users a WHERE a.bank_account=b.id
    AND a.is_admin AND public.notification_center_bank_admin(b.id,a."user")))
 THEN RETURN methods; END IF;
 IF p_rule->'bank'='true'::jsonb AND public.payment_method_policy_enabled_internal(scope_unit,'bank') THEN
  methods:=array_append(methods,'bank');
 END IF;
 IF p_rule ? 'stripe_fee' THEN
  stripe:=public.stripe_form_payment_availability_internal(p_form);
  IF stripe->'available' ? 'stripe' THEN methods:=array_append(methods,'stripe'); END IF;
 END IF;
 RETURN methods;
END $$;

CREATE OR REPLACE FUNCTION public.ticket_transfer_max_price_internal(p_order bigint,p_ticket bigint)
RETURNS numeric LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN original.amount>0 AND o.price>0 THEN
  least(99999999.99,trunc(least(o.price,original.amount)*3,2)) END
 FROM eshop.orders o
 CROSS JOIN LATERAL (
  SELECT sum((product->>'price')::numeric) amount
  FROM jsonb_array_elements(coalesce(o.data->'tickets','[]')) sale_ticket
  CROSS JOIN LATERAL jsonb_array_elements(coalesce(sale_ticket->'products','[]')) product
  WHERE sale_ticket->>'id'=p_ticket::text
 ) original
 WHERE o.id=p_order AND NOT (o.data ? 'discount')
$$;

CREATE OR REPLACE FUNCTION public.ticket_transfer_overview_internal(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; rule jsonb; methods text[]:='{}'; eligible jsonb:='[]'; price_limits jsonb:='{}'; offers jsonb;
BEGIN
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 rule:=public.customer_order_policy_internal(o.form)#>'{policy,transfer}';
 IF public.customer_order_operation_enabled_internal(o.form,'transfer') THEN
  methods:=public.ticket_transfer_rule_methods_internal(o.form,rule,trim(o.currency_code));
  SELECT coalesce(jsonb_agg(t.id ORDER BY t.id),'[]') INTO eligible
  FROM public.get_order_tickets_internal(o.id) t
  WHERE public.ticket_transfer_ticket_eligible_internal(o.id,t.id)
   AND NOT public.ticket_transfer_admission_online_only_internal(t.id);
  IF methods && ARRAY['bank','stripe'] THEN
   SELECT coalesce(jsonb_object_agg(ticket_id,jsonb_build_object('maximum',price::text,'currency',trim(o.currency_code))), '{}')
   INTO price_limits
   FROM (SELECT id AS ticket_id,public.ticket_transfer_max_price_internal(o.id,id::bigint) AS price
    FROM jsonb_array_elements_text(eligible) AS ticket(id)) limits
   WHERE price>0;
  END IF;
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.id,'ticketId',r.ticket_id,'method',r.method,
  'status',CASE WHEN r.state IN ('offered','awaiting_payment') AND NOT public.ticket_transfer_reservation_active_internal(r.id)
    THEN 'expired' ELSE r.state END,
  'canWithdraw',r.state='offered' AND r.accepted_at IS NULL AND r.expires_at>statement_timestamp(),
  'gross',r.gross::text,'fee',r.fee::text,'sellerNet',(r.gross-r.fee)::text,'currency',r.currency,'expiresAt',r.expires_at)
  ORDER BY r.created_at DESC),'[]') INTO offers
 FROM eshop.ticket_transfers r WHERE r.order_id=o.id;
 RETURN jsonb_build_object('eligibleTicketIds',eligible,'priceLimits',price_limits,'methods',to_jsonb(methods),'offers',offers,
  'stripeFee',CASE WHEN 'stripe'=ANY(methods) THEN jsonb_build_object('rateBps',rule#>'{stripe_fee,bps}','fixed',rule#>>'{stripe_fee,fixed}') END);
END $$;

REVOKE ALL ON FUNCTION public.ticket_transfer_completed_internal(bigint),
 public.ticket_transfer_admission_online_only_internal(bigint),
 public.ticket_transfer_ticket_eligible_internal(bigint,bigint),
 public.ticket_transfer_rule_methods_internal(bigint,jsonb,text),
 public.ticket_transfer_max_price_internal(bigint,bigint),
 public.ticket_transfer_overview_internal(bigint)
FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.ticket_transfer_completed_internal(bigint),
 public.ticket_transfer_admission_online_only_internal(bigint),
 public.ticket_transfer_ticket_eligible_internal(bigint,bigint),
 public.ticket_transfer_rule_methods_internal(bigint,jsonb,text),
 public.ticket_transfer_max_price_internal(bigint,bigint),
 public.ticket_transfer_overview_internal(bigint) TO postgres;

-- SOURCE: ticket_resales/lifecycle.sql
CREATE OR REPLACE FUNCTION public.preview_ticket_transfer_internal(p_order bigint,p_payload jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; t eshop.tickets; oc public.occasions; config jsonb; rule jsonb;
 method text:=p_payload->>'method'; buyer text:=lower(btrim(p_payload->>'buyerEmail'));
 amount numeric; max_price numeric; quote jsonb; snapshot jsonb; existing eshop.ticket_transfers;
BEGIN
 IF p_payload ? 'withdrawTransferId' THEN
  IF p_payload-'withdrawTransferId'<>'{}'::jsonb OR
     coalesce(p_payload->>'withdrawTransferId','') !~ '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' THEN
   RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_INPUT_INVALID';
  END IF;
  SELECT * INTO STRICT existing FROM eshop.ticket_transfers WHERE id=(p_payload->>'withdrawTransferId')::uuid AND order_id=p_order;
  config:=public.customer_order_policy_internal(existing.form_id);
  IF existing.state<>'offered' OR existing.accepted_at IS NOT NULL OR existing.expires_at<=statement_timestamp() OR
     NOT public.customer_order_operation_enabled_internal(existing.form_id,'transfer') THEN
   RAISE serialization_failure USING MESSAGE='TICKET_TRANSFER_CONFLICT';
  END IF;
  RETURN jsonb_build_object('code',200,'operation','transfer','effect','transfer_withdraw',
   'ticketId',existing.ticket_id,'ticketLabel',public.customer_ticket_label_internal(existing.ticket_id,existing.form_id),
   'policyRevision',config->'revision','expiresAt',statement_timestamp()+interval '5 minutes',
   'fingerprint',encode(extensions.digest(jsonb_build_array(existing.id,existing.state,config->'revision')::text,'sha256'),'hex'));
 END IF;
 IF jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
  OR p_payload-ARRAY['ticketId','buyerEmail','method','amount','sellerIban','sellerName']<>'{}'::jsonb
  OR jsonb_typeof(p_payload->'ticketId') IS DISTINCT FROM 'number' OR p_payload->>'ticketId' !~ '^[1-9][0-9]{0,17}$'
  OR jsonb_typeof(p_payload->'buyerEmail') IS DISTINCT FROM 'string' OR length(buyer)>254
  OR public.email_address_is_valid(buyer) IS NOT TRUE
  OR method IS NULL OR method NOT IN ('free','bank','stripe')
 THEN RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_INPUT_INVALID'; END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 SELECT * INTO STRICT t FROM eshop.tickets WHERE id=(p_payload->>'ticketId')::bigint;
 config:=public.customer_order_policy_internal(o.form);
 rule:=config#>'{policy,transfer}';
 IF NOT public.customer_order_operation_enabled_internal(o.form,'transfer') OR oc.start_time IS NULL
  OR NOT method=ANY(public.ticket_transfer_rule_methods_internal(o.form,rule,trim(o.currency_code)))
  OR lower(btrim(o.data->>'email')) IS NOT DISTINCT FROM buyer
  OR NOT public.ticket_transfer_ticket_eligible_internal(o.id,t.id)
 THEN RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_UNAVAILABLE'; END IF;
 IF public.ticket_transfer_admission_online_only_internal(t.id) THEN
  RAISE serialization_failure USING MESSAGE='TICKET_TRANSFER_ALREADY_EXISTS';
 END IF;
 PERFORM public.check_batch_ticket_print_immutable_internal(ARRAY[t.id]);
 PERFORM public.check_blueprint_selection_units_internal(ARRAY(
  SELECT s.id FROM eshop.spots s JOIN eshop.order_product_ticket x ON x.id=s.order_product_ticket WHERE x.ticket=t.id));
 IF method='free' THEN
  IF p_payload ?| ARRAY['amount','sellerIban','sellerName'] THEN RAISE invalid_parameter_value; END IF;
  amount:=0;
 ELSE
  IF jsonb_typeof(p_payload->'amount') IS DISTINCT FROM 'string' OR p_payload->>'amount' !~ '^[0-9]{1,8}(\.[0-9]{1,2})?$'
   OR jsonb_typeof(p_payload->'sellerIban') IS DISTINCT FROM 'string' OR length(p_payload->>'sellerIban')>64
   OR jsonb_typeof(p_payload->'sellerName') IS DISTINCT FROM 'string'
  THEN RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_AMOUNT_INVALID'; END IF;
  amount:=(p_payload->>'amount')::numeric;
  max_price:=public.ticket_transfer_max_price_internal(o.id,t.id);
  IF amount<=0 OR max_price IS NULL OR amount>max_price
  THEN RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_AMOUNT_INVALID'; END IF;
  PERFORM 1 FROM public.bank_transfer_recipient_internal(p_payload->>'sellerIban',p_payload->>'sellerName',trim(o.currency_code));
 END IF;
 quote:=public.ticket_transfer_quote_internal(o.form,method,amount,trim(o.currency_code),rule->'stripe_fee');
 snapshot:=jsonb_build_object('order',o.id,'form',o.form,'ticket',t.id,'ticketUpdatedAt',t.updated_at,
  'policyRevision',config->'revision','epoch',oc.customer_self_service_epoch,'payload',p_payload,'quote',quote,
  'start',oc.start_time);
 RETURN quote||jsonb_build_object('code',200,'operation','transfer','effect','transfer_offer',
  'method',method,'sellerNet',quote->>'net','ticketId',t.id,'ticketLabel',public.customer_ticket_label_internal(t.id,o.form),
  'policyRevision',config->'revision','expiresAt',statement_timestamp()+interval '5 minutes',
  'fingerprint',encode(extensions.digest(snapshot::text,'sha256'),'hex'));
END $$;

CREATE OR REPLACE FUNCTION public.create_ticket_transfer_internal(p_order bigint,p_payload jsonb,p_preview jsonb,p_id uuid,p_delivery jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; t eshop.ticket_transfers; rule jsonb;
 selected_ticket_id bigint:=(p_preview->>'ticketId')::bigint;
 method text:=p_preview->>'method'; buyer text:=lower(btrim(p_payload->>'buyerEmail'));
 iban text; holder text; old_id uuid;
BEGIN
 IF p_preview->>'effect'='transfer_withdraw' THEN
  old_id:=(p_payload->>'withdrawTransferId')::uuid;
  IF public.release_ticket_transfer_internal(old_id,true)<>'cancelled' THEN
   RAISE serialization_failure USING MESSAGE='TICKET_TRANSFER_CONFLICT';
  END IF;
  INSERT INTO eshop.customer_order_change_events(command_id,order_id,operation,outcome)
   VALUES(p_id,p_order,'transfer','transfer_withdraw');
  RETURN jsonb_build_object('code',200,'effect','transfer_withdraw','orderId',p_order,'transferId',old_id);
 END IF;
 IF p_delivery->>'tokenHash' IS NULL OR p_delivery->>'tokenHash'!~'^[a-f0-9]{64}$'
  OR p_delivery->>'recipient' IS DISTINCT FROM buyer
  OR p_delivery->>'contentHash' IS NULL OR p_delivery->>'contentHash'!~'^[a-f0-9]{64}$'
  OR jsonb_typeof(p_delivery->'email') IS DISTINCT FROM 'object'
 THEN RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_EMAIL_INVALID'; END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 rule:=public.customer_order_policy_internal(o.form)#>'{policy,transfer}';
 PERFORM public.ticket_transfer_assert_offline_safe_internal(selected_ticket_id);
 FOR old_id IN SELECT r.id FROM eshop.ticket_transfers r WHERE r.ticket_id=selected_ticket_id
  AND r.state IN ('offered','awaiting_payment') AND r.expires_at<=clock_timestamp()
 LOOP
  PERFORM public.release_ticket_transfer_internal(old_id,false);
 END LOOP;
 IF method<>'free' THEN
  SELECT recipient.iban,recipient.recipient_name INTO STRICT iban,holder
  FROM public.bank_transfer_recipient_internal(p_payload->>'sellerIban',p_payload->>'sellerName',trim(o.currency_code)) recipient;
 END IF;
 INSERT INTO eshop.ticket_transfers(id,ticket_id,order_id,form_id,organization_id,occasion_id,method,state,
  buyer_email,seller_iban,seller_name,payout_bank_account_id,gross,fee,currency,expires_at,buyer_token_hash)
 VALUES(p_id,selected_ticket_id,o.id,o.form,oc.organization,oc.id,method,'offered',buyer,iban,holder,
  CASE WHEN method<>'free' THEN (rule->>'payout_bank_account')::bigint END,
  (p_preview->>'gross')::numeric,(p_preview->>'fee')::numeric,trim(o.currency_code),
  least(oc.start_time,clock_timestamp()+interval '24 hours'),p_delivery->>'tokenHash')
 RETURNING * INTO t;
 IF method<>'free' THEN PERFORM public.prepare_ticket_resale_finance_internal(t.id); END IF;
 PERFORM public.enqueue_prepared_email('custom',
  jsonb_build_object('organization',oc.organization,'occasion',oc.id,'unit',oc.unit,'tracking_policy','none'),
  buyer,p_delivery->'email','ticket-transfer:'||t.id,p_delivery->>'contentHash','CUSTOMER_ORDER_CHANGE',t.expires_at);
 INSERT INTO eshop.customer_order_change_events(command_id,order_id,operation,outcome)
 VALUES(p_id,o.id,'transfer','transfer_offer');
 RETURN jsonb_build_object('code',200,'effect','transfer_offer','orderId',o.id,'transferId',p_id);
END $$;

CREATE OR REPLACE FUNCTION public.complete_ticket_transfer_internal(p_transfer uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE r eshop.ticket_transfers; old_symbol text; new_symbol text;
BEGIN
 SELECT * INTO STRICT r FROM eshop.ticket_transfers WHERE id=p_transfer;
 PERFORM public.lock_customer_order_change_internal(r.order_id);
 SELECT * INTO STRICT r FROM eshop.ticket_transfers WHERE id=p_transfer FOR UPDATE;
 IF r.state='completed' THEN RETURN true; END IF;
 IF r.state NOT IN ('offered','awaiting_payment')
  OR r.accepted_at IS NULL OR r.expires_at<=clock_timestamp()
  OR NOT public.ticket_transfer_ticket_eligible_internal(r.order_id,r.ticket_id)
 THEN
  IF r.method<>'free' THEN UPDATE eshop.ticket_transfers SET state='needs_review' WHERE id=r.id; END IF;
  RETURN false;
 END IF;
 BEGIN
  PERFORM public.check_batch_ticket_print_immutable_internal(ARRAY[r.ticket_id]);
  PERFORM public.check_blueprint_selection_units_internal(ARRAY(
   SELECT s.id FROM eshop.spots s JOIN eshop.order_product_ticket x ON x.id=s.order_product_ticket WHERE x.ticket=r.ticket_id));
  PERFORM public.ticket_transfer_assert_offline_safe_internal(r.ticket_id);
 EXCEPTION WHEN SQLSTATE '55000' OR check_violation OR invalid_parameter_value THEN
  IF r.method<>'free' THEN UPDATE eshop.ticket_transfers SET state='needs_review' WHERE id=r.id; END IF;
  RETURN false;
 END;
 SELECT ticket_symbol INTO STRICT old_symbol FROM eshop.tickets WHERE id=r.ticket_id;
 new_symbol:=public.generate_ticket_symbol(r.organization_id,r.occasion_id);
 IF new_symbol IS NULL OR new_symbol=old_symbol THEN RAISE serialization_failure USING MESSAGE='TICKET_TRANSFER_QR_COLLISION'; END IF;
 UPDATE eshop.tickets SET ticket_symbol=new_symbol,updated_at=clock_timestamp() WHERE id=r.ticket_id;
 UPDATE eshop.ticket_transfers SET state='completed',completed_at=clock_timestamp() WHERE id=r.id;
 PERFORM public.ticket_transfer_revoke_wallet_internal(r.ticket_id);
 PERFORM public.prepare_ticket_transfer_wallet_internal(r.id);
 IF r.method<>'free' THEN
  PERFORM public.activate_ticket_resale_payout_internal(r.id);
  PERFORM public.publish_ticket_resale_payout_internal(r.id);
 END IF;
 RETURN true;
END $$;

REVOKE ALL ON FUNCTION public.preview_ticket_transfer_internal(bigint,jsonb),
 public.create_ticket_transfer_internal(bigint,jsonb,jsonb,uuid,jsonb),
 public.complete_ticket_transfer_internal(uuid)
FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.preview_ticket_transfer_internal(bigint,jsonb),
 public.create_ticket_transfer_internal(bigint,jsonb,jsonb,uuid,jsonb),
 public.complete_ticket_transfer_internal(uuid) TO postgres;

-- SOURCE: ticket_resales/buyer.sql
CREATE OR REPLACE FUNCTION public.ticket_transfer_buyer_gateway(p_action text,p_token text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE r eshop.ticket_transfers; oc public.occasions; f public.forms; status text; instructions jsonb; ticket_label text;
BEGIN
 PERFORM public.require_client_sync_service_role_v1();
 IF p_action IS NULL OR p_action NOT IN ('status','accept','download') OR p_token IS NULL OR p_token!~'^[a-f0-9]{64}$' THEN
  RAISE invalid_parameter_value USING MESSAGE='TICKET_TRANSFER_INPUT_INVALID';
 END IF;
 SELECT * INTO r FROM eshop.ticket_transfers WHERE buyer_token_hash=encode(extensions.digest(p_token,'sha256'),'hex');
 IF r.id IS NULL THEN RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_UNAVAILABLE'; END IF;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=r.occasion_id;
 SELECT * INTO STRICT f FROM public.forms WHERE id=r.form_id AND occasion=oc.id;
 IF oc.end_time IS NULL OR oc.end_time+interval '7 days'<=clock_timestamp() THEN
  RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_UNAVAILABLE';
 END IF;

 IF p_action='download' THEN
  IF r.state<>'completed' THEN RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_UNAVAILABLE'; END IF;
  RETURN public.ticket_transfer_buyer_document_internal(r.id);
 END IF;

 IF p_action='accept' THEN
  PERFORM public.lock_customer_order_change_internal(r.order_id);
  SELECT * INTO STRICT r FROM eshop.ticket_transfers WHERE id=r.id FOR UPDATE;
  IF r.state='offered' THEN
   IF r.expires_at<=clock_timestamp() THEN
    UPDATE eshop.ticket_transfers SET state='expired' WHERE id=r.id;
   ELSE
    IF NOT public.customer_order_operation_enabled_internal(r.form_id,'transfer')
     OR NOT public.ticket_transfer_ticket_eligible_internal(r.order_id,r.ticket_id)
    THEN RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_UNAVAILABLE'; END IF;
    UPDATE eshop.ticket_transfers SET accepted_at=clock_timestamp(),
     state=CASE WHEN r.method='free' THEN 'offered' ELSE 'awaiting_payment' END WHERE id=r.id;
    IF r.method='free' AND NOT public.complete_ticket_transfer_internal(r.id) THEN
     RAISE serialization_failure USING MESSAGE='TICKET_TRANSFER_CONFLICT';
    END IF;
   END IF;
  END IF;
  SELECT * INTO STRICT r FROM eshop.ticket_transfers WHERE id=r.id;
 END IF;

 status:=CASE WHEN r.state IN ('offered','awaiting_payment') AND NOT public.ticket_transfer_reservation_active_internal(r.id)
  THEN 'expired' WHEN r.state='completed' AND NOT public.provider_ticket_admission_allowed_internal(r.ticket_id)
  THEN 'needs_review' ELSE r.state END;
 IF r.method='bank' AND status='awaiting_payment' AND r.expires_at>clock_timestamp() THEN
  instructions:=public.ticket_resale_bank_instructions_internal(r.id);
 END IF;
 -- Show what is being transferred, without repeating the original attendee's
 -- submitted name in a link issued to somebody else.
 SELECT string_agg(items.label, ' · ' ORDER BY items.label) INTO ticket_label
 FROM (
  SELECT DISTINCT nullif(concat_ws(' / ', nullif(btrim(p.title),''),
    nullif(btrim(s.title),'')), '') label
  FROM eshop.order_product_ticket opt
  LEFT JOIN eshop.products p ON p.id=opt.product AND p.occasion=r.occasion_id
  LEFT JOIN eshop.spots s ON s.order_product_ticket=opt.id AND s.occasion=r.occasion_id
  WHERE opt.ticket=r.ticket_id AND opt."order"=r.order_id
 ) items;
 RETURN jsonb_build_object('code',200,'transferId',r.id,'status',status,'method',r.method,
  'eventTitle',oc.title,'ticketLabel',ticket_label,
  'gross',r.gross::text,'fee',r.fee::text,'sellerNet',(r.gross-r.fee)::text,'currency',r.currency,
  'bankInstructions',instructions,'expiresAt',r.expires_at,
  'walletOrigin',CASE WHEN status='completed' THEN public.ticket_transfer_buyer_wallet_internal(r.id) END,
  'formLink',f.link,'webLink',(SELECT data->>'DEFAULT_URL' FROM public.organizations WHERE id=r.organization_id));
END $$;

REVOKE ALL ON FUNCTION public.ticket_transfer_buyer_gateway(text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.ticket_transfer_buyer_gateway(text,text) TO service_role;

-- SOURCE: ticket_resales/notification.sql
CREATE OR REPLACE FUNCTION public.publish_ticket_resale_payout_internal(p_transfer uuid)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE sale eshop.ticket_transfers;
BEGIN
 SELECT * INTO STRICT sale FROM eshop.ticket_transfers WHERE id=p_transfer AND state='completed';
 PERFORM public.notification_center_publish_internal(sale.organization_id,sale.occasion_id,
  'ticket_resale_payout','ticket-resale-payout:'||sale.id,
  jsonb_build_object('bankAccountId',sale.payout_bank_account_id,'transferId',sale.id));
END $$;
REVOKE ALL ON FUNCTION public.publish_ticket_resale_payout_internal(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.publish_ticket_resale_payout_internal(uuid) TO postgres;

-- SOURCE: customer_order_changes/policy.sql
CREATE OR REPLACE FUNCTION public.normalize_customer_order_policy_internal(p_policy jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE op record; rule jsonb; field jsonb; result jsonb:='{}';
BEGIN
 IF p_policy IS NULL OR jsonb_typeof(p_policy)<>'object' OR octet_length(p_policy::text)>16384
  OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_policy) k WHERE k NOT IN ('edit','cancel','transfer')) THEN
  RAISE invalid_parameter_value USING MESSAGE='invalid customer change policy'; END IF;
 FOR op IN SELECT * FROM jsonb_each(p_policy) LOOP
  rule:=op.value;
  IF op.key='transfer' THEN
   IF jsonb_typeof(rule) IS DISTINCT FROM 'object'
    OR jsonb_typeof(rule->'enabled') IS DISTINCT FROM 'boolean'
    OR rule-ARRAY['enabled','bank','stripe_fee','payout_bank_account']<>'{}'::jsonb
    OR (rule ? 'bank' AND jsonb_typeof(rule->'bank') IS DISTINCT FROM 'boolean')
    OR (rule ? 'payout_bank_account' AND (jsonb_typeof(rule->'payout_bank_account') IS DISTINCT FROM 'number'
       OR rule->>'payout_bank_account' !~ '^[1-9][0-9]{0,17}$'))
    OR ((rule->'bank'='true'::jsonb OR rule ? 'stripe_fee') AND NOT rule ? 'payout_bank_account')
    OR (rule ? 'stripe_fee' AND (jsonb_typeof(rule->'stripe_fee') IS DISTINCT FROM 'object'
       OR (rule->'stripe_fee')-ARRAY['bps','fixed']<>'{}'::jsonb
       OR jsonb_typeof(rule#>'{stripe_fee,bps}') IS DISTINCT FROM 'number'
       OR rule#>>'{stripe_fee,bps}' !~ '^[0-9]{1,4}$'
       OR jsonb_typeof(rule#>'{stripe_fee,fixed}') IS DISTINCT FROM 'string'
       OR rule#>>'{stripe_fee,fixed}' !~ '^[0-9]{1,6}(\.[0-9]{1,2})?$')) THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid ticket transfer policy';
   END IF;
   IF rule ? 'stripe_fee' AND (rule#>>'{stripe_fee,bps}')::integer=0 AND (rule#>>'{stripe_fee,fixed}')::numeric=0 THEN
    RAISE invalid_parameter_value USING MESSAGE='ticket resale card fee required';
   END IF;
   result:=result||jsonb_build_object(op.key,rule);
   CONTINUE;
  END IF;
  IF jsonb_typeof(rule)<>'object' OR jsonb_typeof(rule->'enabled') IS DISTINCT FROM 'boolean'
   OR EXISTS(SELECT 1 FROM jsonb_object_keys(rule) k WHERE k NOT IN ('enabled','allowed_until',
     'fields','mode','reason_required','refund_mode')) THEN
   RAISE invalid_parameter_value USING MESSAGE='invalid customer operation policy'; END IF;
  IF (op.key<>'cancel' AND rule->'enabled'='true'::jsonb) OR rule ? 'allowed_until' THEN
   IF jsonb_typeof(rule->'allowed_until') IS DISTINCT FROM 'string'
    OR rule->>'allowed_until' !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$' THEN
    RAISE invalid_parameter_value USING MESSAGE='customer operation deadline required'; END IF;
   PERFORM (rule->>'allowed_until')::timestamptz;
  END IF;
  IF op.key='cancel' THEN
   IF rule->>'mode' IS NULL OR rule->>'mode' NOT IN ('automatic','approval_required')
    OR jsonb_typeof(rule->'reason_required') IS DISTINCT FROM 'boolean'
    OR rule->>'refund_mode' IS NULL OR rule->>'refund_mode' NOT IN ('none','automatic','manual') THEN
    RAISE invalid_parameter_value USING MESSAGE='invalid cancellation mode'; END IF;
   IF rule ?| ARRAY['fields','targets'] THEN RAISE invalid_parameter_value USING MESSAGE='invalid cancellation keys'; END IF;
  ELSIF op.key='edit' THEN
   IF rule ?| ARRAY['mode','reason_required','refund_mode','targets'] OR jsonb_typeof(rule->'fields') IS DISTINCT FROM 'array'
    OR jsonb_array_length(rule->'fields')>100 THEN RAISE invalid_parameter_value USING MESSAGE='invalid customer editable fields'; END IF;
   FOR field IN SELECT value FROM jsonb_array_elements(rule->'fields') LOOP
    IF jsonb_typeof(field)<>'object' OR NOT field ?& ARRAY['id','type'] OR field-ARRAY['id','type']<>'{}'::jsonb
     OR jsonb_typeof(field->'id') IS DISTINCT FROM 'number' OR field->>'id' !~ '^[0-9]+$'
     OR field->>'type' IS NULL OR field->>'type' NOT IN ('name','surname','phone','text','city','address','select_one') THEN
     RAISE invalid_parameter_value USING MESSAGE='customer field not editable'; END IF;
   END LOOP;
   IF (SELECT count(*) FROM jsonb_array_elements(rule->'fields'))<>(SELECT count(DISTINCT value->>'id') FROM jsonb_array_elements(rule->'fields')) THEN
    RAISE invalid_parameter_value USING MESSAGE='duplicate customer field'; END IF;
  END IF;
  result:=result||jsonb_build_object(op.key,rule);
 END LOOP;
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION public.save_customer_order_policy_internal(p_form bigint,p_policy jsonb)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE normalized jsonb; previous jsonb; fid bigint; rule jsonb; field jsonb; automatic_refund boolean;
BEGIN
 normalized:=public.normalize_customer_order_policy_internal(p_policy);
 automatic_refund:=normalized#>'{cancel,enabled}'='true'::jsonb AND normalized#>>'{cancel,refund_mode}'='automatic';
 IF public.can_manage_customer_order_policy(p_form,coalesce(automatic_refund,false)) IS NOT TRUE THEN
  RAISE insufficient_privilege USING MESSAGE='customer policy editor required'; END IF;
 SELECT occasion INTO STRICT fid FROM public.forms WHERE id=p_form;
 PERFORM public.lock_blueprint_scope_internal(ARRAY[fid]);
 PERFORM 1 FROM public.forms WHERE id=p_form FOR UPDATE;
 SELECT policy INTO previous FROM eshop.customer_order_change_policies WHERE form_id=p_form FOR UPDATE;
 IF previous ? 'transfer' AND NOT normalized ? 'transfer' THEN
  normalized:=normalized||jsonb_build_object('transfer',previous->'transfer');
 END IF;
 rule:=normalized->'transfer';
 IF rule IS DISTINCT FROM previous->'transfer' AND rule->'enabled'='true'::jsonb AND rule ? 'payout_bank_account' THEN
  IF NOT public.get_is_admin_on_bank_account((rule->>'payout_bank_account')::bigint)
   OR NOT EXISTS(SELECT 1 FROM eshop.unit_bank_accounts l JOIN public.occasions o ON o.unit=l.unit
      WHERE o.id=fid AND l.bank_account=(rule->>'payout_bank_account')::bigint)
  THEN RAISE insufficient_privilege USING MESSAGE='ticket resale bank account editor required'; END IF;
 END IF;
 FOR field IN SELECT value FROM jsonb_array_elements(coalesce(normalized#>'{edit,fields}','[]')) LOOP
  IF NOT EXISTS(SELECT 1 FROM public.form_fields f WHERE f.form=p_form AND f.id=(field->>'id')::bigint
    AND f.type=field->>'type' AND NOT coalesce(f.is_hidden,false) AND f.product_type IS NULL) THEN
   RAISE invalid_parameter_value USING MESSAGE='customer field scope or type invalid'; END IF;
 END LOOP;
 -- Submitted answers are customer read-only in this release, including contact
 -- fields. Retain legacy input validation but never persist an enabled edit rule.
 IF normalized ? 'edit' THEN normalized:=jsonb_set(normalized,'{edit}','{"enabled":false,"fields":[]}'::jsonb); END IF;
 IF previous IS NOT DISTINCT FROM normalized THEN RETURN; END IF;
 INSERT INTO eshop.customer_order_change_policies(form_id,revision,policy,updated_by)
 VALUES(p_form,1,normalized,auth.uid()) ON CONFLICT(form_id) DO UPDATE
 SET revision=eshop.customer_order_change_policies.revision+1,policy=excluded.policy,
  updated_at=clock_timestamp(),updated_by=auth.uid();
END $$;
CREATE OR REPLACE FUNCTION public.customer_order_operation_enabled_internal(p_form bigint,p_operation text)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT coalesce((SELECT p.policy#>ARRAY[p_operation,'enabled']='true'::jsonb
  AND coalesce(nullif(p.policy#>>ARRAY[p_operation,'allowed_until'],'')::timestamptz,o.start_time)>statement_timestamp()
  AND jsonb_path_exists(coalesce(o.features,'[]'),'$[*] ? (@.code == "customer_self_service" && @.is_enabled == true)')
  FROM public.forms f JOIN public.occasions o ON o.id=f.occasion
  JOIN eshop.customer_order_change_policies p ON p.form_id=f.id
  WHERE f.id=p_form AND p_operation IN ('cancel','transfer')),false);
$$;

-- SOURCE: customer_order_changes/commands.sql
CREATE OR REPLACE FUNCTION public.customer_order_change_gateway(p_action text,p_token text,p_order bigint DEFAULT NULL,
 p_operation text DEFAULT NULL,p_payload jsonb DEFAULT '{}',p_command uuid DEFAULT NULL,p_fingerprint text DEFAULT NULL,
 p_delivery jsonb DEFAULT NULL,p_ip_hash text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE parent eshop.waitlist_capabilities; cap eshop.customer_order_change_capabilities;
 o eshop.orders; oc public.occasions; preview jsonb; limits eshop.customer_order_change_limits; receipt jsonb; result jsonb; users uuid[];
BEGIN
 PERFORM public.require_client_sync_service_role_v1();
 IF p_action IS NULL OR p_action NOT IN ('challenge_context','challenge','resolve','preview','command') THEN RAISE invalid_parameter_value; END IF;
 IF p_action IN ('challenge_context','challenge') THEN
  parent:=public.customer_change_read_scope_internal(p_token,p_order);
  PERFORM public.lock_customer_order_change_internal(parent.order_id);
  parent:=public.customer_change_read_scope_internal(p_token,p_order);
  SELECT * INTO STRICT o FROM eshop.orders WHERE id=parent.order_id;
  SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
  preview:=public.preview_customer_order_change_internal(o.id,p_operation,p_payload);
  IF p_action='challenge' THEN
   IF p_ip_hash IS NULL OR p_ip_hash!~'^[a-f0-9]{64}$' OR p_delivery->>'tokenHash' IS NULL OR p_delivery->>'tokenHash'!~'^[a-f0-9]{64}$'
    OR jsonb_typeof(p_delivery->'source') IS DISTINCT FROM 'object' OR jsonb_typeof(p_delivery->'email') IS DISTINCT FROM 'object'
    OR p_delivery->>'contentHash' IS NULL OR p_delivery->>'contentHash'!~'^[a-f0-9]{64}$' THEN RAISE invalid_parameter_value; END IF;
   PERFORM pg_advisory_xact_lock(hashtextextended('customer-change-order:'||o.id,0));
   PERFORM pg_advisory_xact_lock(hashtextextended('customer-change-ip:'||p_ip_hash,0));
   SELECT * INTO STRICT limits FROM eshop.customer_order_change_limits WHERE singleton;
   IF EXISTS(SELECT 1 FROM eshop.customer_order_change_attempts WHERE (order_id=o.id OR ip_hash=p_ip_hash)
     AND created_at>clock_timestamp()-make_interval(secs=>limits.minimum_seconds))
    OR (SELECT count(*) FROM eshop.customer_order_change_attempts WHERE order_id=o.id AND created_at>clock_timestamp()-interval '1 hour')>=limits.hourly_limit
    OR (SELECT count(*) FROM eshop.customer_order_change_attempts WHERE ip_hash=p_ip_hash AND created_at>clock_timestamp()-interval '1 hour')>=limits.hourly_limit THEN
     RETURN jsonb_build_object('code',202); END IF;
   INSERT INTO eshop.customer_order_change_attempts(order_id,ip_hash) VALUES(o.id,p_ip_hash);
   INSERT INTO eshop.customer_order_change_capabilities(token_hash,parent_hash,organization_id,form_id,order_id,operation,proposal_hash,
    policy_revision,feature_epoch,expires_at)
   VALUES(p_delivery->>'tokenHash',parent.token_hash,oc.organization,o.form,o.id,p_operation,
    encode(extensions.digest(p_payload::text,'sha256'),'hex'),(preview->>'policyRevision')::bigint,oc.customer_self_service_epoch,clock_timestamp()+interval '10 minutes') RETURNING * INTO cap;
   INSERT INTO eshop.customer_order_change_sources VALUES(cap.id,p_delivery->'source',p_delivery->>'contentHash');
   PERFORM public.enqueue_prepared_email('custom',jsonb_build_object('organization',oc.organization,'occasion',oc.id,'unit',oc.unit,'tracking_policy','none'),
    o.data->>'email',p_delivery->'email','customer-change:'||cap.id,p_delivery->>'contentHash','CUSTOMER_ORDER_CHANGE',cap.expires_at);
   RETURN jsonb_build_object('code',202);
  END IF;
  RETURN jsonb_build_object('code',200,'orderId',o.id,'recipient',o.data->>'email','organization',oc.organization,'occasion',oc.id,'unit',oc.unit,
   'webLink',(SELECT data->>'DEFAULT_URL' FROM public.organizations WHERE id=oc.organization),
   'locale',coalesce((SELECT data->>'DEFAULT_LANGUAGE' FROM public.organizations WHERE id=oc.organization),'cs'),'preview',preview);
 END IF;
 -- A customer scope is always recovered from the stored credential, never orderId.
 cap:=public.authorize_customer_change_internal(p_token,p_command);
 IF p_order IS NOT NULL AND p_order<>cap.order_id THEN RAISE insufficient_privilege USING MESSAGE='INVALID_CAPABILITY'; END IF;
 IF p_action='resolve' THEN
  RETURN jsonb_build_object('code',200,'orderId',cap.order_id,'operation',cap.operation,
    'source',(SELECT sealed FROM eshop.customer_order_change_sources WHERE capability_id=cap.id),
    'transferDelivery',CASE WHEN cap.operation='transfer' THEN
      (SELECT jsonb_build_object('webLink',org.data->>'DEFAULT_URL','formLink',f.link,
       'locale',coalesce(org.data->>'DEFAULT_LANGUAGE','cs'),'eventTitle',occasion.title)
       FROM public.forms f JOIN public.occasions occasion ON occasion.id=f.occasion
       JOIN public.organizations org ON org.id=occasion.organization WHERE f.id=cap.form_id) END);
 END IF;
 PERFORM public.lock_customer_order_change_internal(cap.order_id);
 cap:=public.authorize_customer_change_internal(p_token,p_command);
 IF p_operation IS DISTINCT FROM cap.operation OR encode(extensions.digest(p_payload::text,'sha256'),'hex') IS DISTINCT FROM cap.proposal_hash THEN
  RAISE insufficient_privilege USING MESSAGE='INVALID_CAPABILITY'; END IF;
 IF p_action='preview' THEN
  preview:=public.preview_customer_order_change_internal(cap.order_id,cap.operation,p_payload);
  UPDATE eshop.customer_order_change_capabilities SET preview_hash=preview->>'fingerprint',preview_expires_at=(preview->>'expiresAt')::timestamptz WHERE id=cap.id;
  RETURN preview;
 END IF;
 IF p_command IS NULL THEN RAISE invalid_parameter_value; END IF;
 receipt:=public.begin_anonymous_client_mutation_v1(p_command,'orders.customer.'||cap.operation,
  (SELECT occasion FROM eshop.orders WHERE id=cap.order_id),cap.id,encode(extensions.digest(jsonb_build_object('capability',cap.id,'operation',cap.operation,'payload',p_payload,'fingerprint',p_fingerprint)::text,'sha256'),'hex'));
 IF receipt->>'disposition'='replay' THEN RETURN receipt->'response'; END IF;
 preview:=public.preview_customer_order_change_internal(cap.order_id,cap.operation,p_payload);
 IF p_fingerprint IS NULL OR cap.preview_expires_at IS NULL OR cap.preview_expires_at<=clock_timestamp() OR cap.preview_hash IS DISTINCT FROM p_fingerprint OR preview->>'fingerprint' IS DISTINCT FROM p_fingerprint THEN RAISE EXCEPTION 'CUSTOMER_CHANGE_CONFLICT' USING ERRCODE='40001'; END IF;
 PERFORM public.admit_order_mutation_scope_internal((SELECT occasion FROM eshop.orders WHERE id=cap.order_id),(SELECT count(*) FROM public.get_order_tickets_internal(cap.order_id)),'customer-order:'||cap.order_id);
 SELECT coalesce(array_agg("user"),'{}') INTO users FROM public.occasion_users WHERE occasion=(SELECT occasion FROM eshop.orders WHERE id=cap.order_id);
 IF cap.operation='transfer' THEN
  result:=public.create_ticket_transfer_internal(cap.order_id,p_payload,preview,p_command,p_delivery);
 ELSE
  result:=public.apply_customer_order_change_internal(cap.order_id,cap.operation,p_payload,preview,p_command);
 END IF;
 UPDATE eshop.customer_order_change_capabilities SET consumed_by=p_command,consumed_form_id=(SELECT form FROM eshop.orders WHERE id=cap.order_id) WHERE id=cap.id;
 RETURN public.complete_profile_inventory_membership_mutation_v1(p_command,(SELECT occasion FROM eshop.orders WHERE id=cap.order_id),
  'orders.customer.'||cap.operation,jsonb_build_array(jsonb_build_object('entityType','order','entityId',cap.order_id,'operation','update',
  'changedFields',jsonb_build_array(cap.operation))),users,result,'unknown');
END $$;

-- SOURCE: customer_order_changes/preview.sql
CREATE OR REPLACE FUNCTION public.customer_order_actions_internal(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; policy jsonb; op text; rule jsonb; actions jsonb:='[]'; enabled boolean; reason text;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 policy:=public.customer_order_policy_internal(o.form)->'policy';
 FOREACH op IN ARRAY ARRAY['cancel'] LOOP
  rule:=policy->op;
  enabled:=public.customer_order_operation_enabled_internal(o.form,op);
  reason:=CASE WHEN NOT enabled THEN 'policy_unavailable'
   WHEN o.state NOT IN ('ordered','created','paid','sent') THEN 'order_unavailable'
   WHEN EXISTS(SELECT 1 FROM eshop.customer_order_change_requests WHERE order_id=o.id AND operation=op AND status='open') THEN 'request_pending'
   WHEN o.source_waitlist_order_id IS NOT NULL OR EXISTS(SELECT 1 FROM eshop.orders WHERE source_waitlist_order_id=o.id)
    OR EXISTS(SELECT 1 FROM public.get_order_tickets_internal(o.id) WHERE state='waitlisted') THEN 'waitlist_family'
   ELSE NULL END;
  actions:=actions||jsonb_build_array(jsonb_build_object('operation',op,'enabled',reason IS NULL,'reason',reason,
   'allowedUntil',coalesce(nullif(rule->>'allowed_until','')::timestamptz,(SELECT start_time FROM public.occasions WHERE id=o.occasion)),'mode',rule->'mode','reasonRequired',rule->'reason_required',
   'refundMode',rule->'refund_mode','tickets',CASE WHEN op='cancel' AND reason IS NULL THEN (SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'label',public.customer_ticket_label_internal(t.id,o.form)) ORDER BY t.id),'[]') FROM public.get_order_tickets_internal(o.id) t WHERE t.state NOT IN ('used','storno','expired','stock','waitlisted','preparing_payment') AND NOT public.ticket_transfer_admission_online_only_internal(t.id)) ELSE '[]'::jsonb END));
 END LOOP;
 RETURN actions;
END $$;
CREATE OR REPLACE FUNCTION public.preview_customer_order_change_internal(p_order bigint,p_operation text,p_payload jsonb,p_staff boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; oc public.occasions; rule jsonb; rev bigint; effect text; blocked text; reason text;
 f public.form_fields; ticket_id bigint; patch record; finance jsonb; amount numeric:=0;
 selected bigint[]; partial boolean:=false; selected_price numeric;
 snapshot jsonb; fields jsonb; current_value jsonb; all_payload jsonb;
BEGIN
 IF p_operation='edit' THEN RAISE insufficient_privilege USING MESSAGE='CUSTOMER_ANSWERS_READ_ONLY'; END IF;
 IF p_operation='transfer' AND NOT p_staff THEN
  RETURN public.preview_ticket_transfer_internal(p_order,p_payload);
 END IF;
 IF p_operation IS NULL OR p_operation NOT IN ('cancel','withdraw') OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
  OR octet_length(p_payload::text)>32768 THEN RAISE invalid_parameter_value USING MESSAGE='CUSTOMER_CHANGE_INPUT_INVALID'; END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=p_order;
 SELECT * INTO STRICT oc FROM public.occasions WHERE id=o.occasion;
 SELECT revision,policy->p_operation INTO rev,rule FROM eshop.customer_order_change_policies WHERE form_id=o.form;
 IF NOT p_staff AND NOT (CASE WHEN p_operation='withdraw' THEN public.customer_order_feature_enabled_internal(o.form) ELSE public.customer_order_operation_enabled_internal(o.form,p_operation) END) THEN
  RAISE insufficient_privilege USING MESSAGE='CUSTOMER_CHANGE_UNAVAILABLE'; END IF;
 IF p_operation='withdraw' THEN
  IF p_payload-ARRAY['requestId']<>'{}'::jsonb OR NOT EXISTS(SELECT 1 FROM eshop.customer_order_change_requests
   WHERE id=(p_payload->>'requestId')::uuid AND order_id=o.id AND status='open') THEN
   RAISE EXCEPTION 'CUSTOMER_CHANGE_CONFLICT' USING ERRCODE='40001'; END IF;
  effect:='withdraw';
 ELSE
  IF NOT p_staff AND p_operation='cancel' AND EXISTS(SELECT 1 FROM eshop.customer_order_change_requests WHERE order_id=o.id AND operation=p_operation AND status='open') THEN RAISE EXCEPTION 'CUSTOMER_REQUEST_ALREADY_OPEN' USING ERRCODE='40001'; END IF;
  IF o.state NOT IN ('created','ordered','paid','sent') OR o.source_waitlist_order_id IS NOT NULL
   OR EXISTS(SELECT 1 FROM eshop.orders WHERE source_waitlist_order_id=o.id)
   OR EXISTS(SELECT 1 FROM public.get_order_tickets_internal(o.id) WHERE state IN ('waitlisted','stock','preparing_payment')) THEN
   RAISE EXCEPTION 'CUSTOMER_ORDER_UNAVAILABLE' USING ERRCODE='40001'; END IF;
  IF EXISTS(SELECT 1 FROM eshop.order_deletion_fences WHERE order_id=o.id) THEN RAISE EXCEPTION 'CUSTOMER_ORDER_UNAVAILABLE' USING ERRCODE='40001'; END IF;
  IF p_operation='cancel' AND p_payload ? 'ticketIds' THEN
   IF jsonb_typeof(p_payload->'ticketIds') IS DISTINCT FROM 'array' OR jsonb_array_length(p_payload->'ticketIds') NOT BETWEEN 1 AND 1000
    OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_payload->'ticketIds') id WHERE jsonb_typeof(id)<>'number' OR id::text!~'^[1-9][0-9]*$') THEN RAISE invalid_parameter_value USING MESSAGE='CUSTOMER_TICKET_SELECTION_INVALID'; END IF;
   SELECT array_agg(value::bigint ORDER BY value::bigint) INTO selected FROM jsonb_array_elements_text(p_payload->'ticketIds');
   IF cardinality(selected)<>(SELECT count(DISTINCT id) FROM unnest(selected) id) OR EXISTS(SELECT 1 FROM unnest(selected) chosen(id) WHERE NOT EXISTS(SELECT 1 FROM public.get_order_tickets_internal(o.id) t WHERE t.id=chosen.id AND t.state NOT IN ('storno','expired','stock','waitlisted','preparing_payment'))) THEN RAISE invalid_parameter_value USING MESSAGE='CUSTOMER_TICKET_SELECTION_INVALID'; END IF;
   IF EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=ANY(selected) AND x."order"<>o.id) THEN RAISE insufficient_privilege USING MESSAGE='CUSTOMER_TICKET_SCOPE_INVALID'; END IF;
   partial:=cardinality(selected)<(SELECT count(*) FROM public.get_order_tickets_internal(o.id) WHERE state NOT IN ('storno','expired'));
  ELSE SELECT array_agg(id ORDER BY id) INTO selected FROM public.get_order_tickets_internal(o.id); END IF;
  IF p_operation='cancel' AND EXISTS(SELECT 1 FROM unnest(coalesce(selected,'{}')) id
     WHERE public.ticket_transfer_admission_online_only_internal(id)) THEN
   RAISE insufficient_privilege USING MESSAGE='TICKET_TRANSFER_CANCELLATION_REQUIRES_SUPPORT';
  END IF;
  -- Mutability/print guards below are translated into a request only for a
  -- supported request operation. No exception can commit a partial mutation.
  IF EXISTS(SELECT 1 FROM public.get_order_tickets_internal(o.id) WHERE state='used' AND id=ANY(selected)) THEN blocked:='used_ticket'; END IF;
  BEGIN
   PERFORM public.check_batch_ticket_print_immutable_internal(selected);
  EXCEPTION WHEN SQLSTATE '55000' THEN blocked:='immutable_print'; END;
  IF EXISTS(SELECT 1 FROM eshop.orders WHERE id=o.id AND (data ? 'fakturoid_invoice_id' OR data ? 'invoice_id'))
   OR EXISTS(SELECT 1 FROM eshop.external_services WHERE unit=oc.unit AND type='FAKTUROID')
   OR EXISTS(SELECT 1 FROM eshop.replacement_invoice_preparations WHERE order_id=o.id AND state NOT IN ('failed','cancelled')) THEN blocked:='invoice_review'; END IF;
  -- All provider/bank/cash facts and reservations come from the existing engine.
  finance:=public.payment_method_context_internal(o.id);
  amount:=coalesce((finance->>'net')::numeric,0);
  IF p_operation='cancel' THEN
   IF p_payload-ARRAY['reason','ticketIds']<>'{}'::jsonb OR (p_payload ? 'reason' AND jsonb_typeof(p_payload->'reason')<>'string') THEN
    RAISE invalid_parameter_value USING MESSAGE='CUSTOMER_CHANGE_INPUT_INVALID'; END IF;
   reason:=public.validate_customer_cancellation_reason_internal(rule,p_payload->>'reason');
   effect:=CASE WHEN NOT p_staff AND rule->>'mode'='approval_required' THEN 'request_cancel'
    WHEN blocked IS NOT NULL THEN 'request_cancel' ELSE 'cancel' END;
   IF amount>0 THEN
    IF rule->>'refund_mode'='none' THEN effect:='request_cancel';blocked:='paid_order_requires_review';
    ELSIF rule->>'refund_mode'='manual' THEN effect:=CASE WHEN effect='cancel' THEN 'cancel_manual_refund' ELSE effect END;
    ELSIF effect='cancel' THEN
     IF finance->'invalidIdentity' IS DISTINCT FROM 'false'::jsonb OR (finance->>'pending')::numeric<>0
      OR (finance->>'available')::numeric IS DISTINCT FROM amount
      OR public.provider_order_payment_projection_internal(o.id)->>'status' IN ('disputed','unknown','action_required')
      OR public.provider_order_payment_projection_internal(o.id)->'reconciliationPending'='true'::jsonb
      OR NOT EXISTS(SELECT 1 FROM eshop.payment_info pi JOIN eshop.payment_providers pp ON pp.provider_key=pi.payment_method
        WHERE pi.id=o.payment_info AND pp.hosted_checkout AND pp.refund_write_supported AND pp.refund_write_enabled
        AND public.payment_provider_call_internal(pi.payment_method,'refund_binding',jsonb_build_object('orderId',o.id)) IS NOT NULL) THEN
       effect:='request_cancel';blocked:='refund_requires_review';
     ELSE effect:='cancel_refund'; END IF;
    END IF;
   ELSIF amount<0 OR finance->'invalidIdentity'='true'::jsonb OR coalesce((finance->>'pending')::numeric,0)>0
    OR EXISTS(SELECT 1 FROM eshop.payment_info pi WHERE pi.id=o.payment_info AND public.payment_method_is_online_internal(pi.payment_method)) THEN
    -- No-money online checkout may still collect. Customer cannot manufacture
    -- provider expiry or free a reservation while collection is uncertain.
    effect:='request_cancel';blocked:='collection_unresolved';
   END IF;
   IF partial THEN
    -- The existing bank/cash partial-cancellation owner reduces only selected
    -- sale lines. Online admission/refund selection stays with its provider owner.
    SELECT coalesce(sum((product->>'price')::numeric),0) INTO selected_price FROM jsonb_array_elements(coalesce(o.data->'tickets','[]')) ticket CROSS JOIN LATERAL jsonb_array_elements(coalesce(ticket->'products','[]')) product WHERE (ticket->>'id')::bigint=ANY(selected);
    IF EXISTS(SELECT 1 FROM eshop.payment_info pi WHERE pi.id=o.payment_info AND (public.payment_method_is_online_internal(pi.payment_method) OR pi.deposit_amount IS NOT NULL)) OR (amount>0 AND amount<o.price) OR o.data ? 'discount' OR selected_price<0 OR selected_price>o.price THEN effect:='request_cancel';blocked:='partial_finance_requires_review'; END IF;
    BEGIN PERFORM public.assert_order_discount_unchanged_internal(o.id);
    EXCEPTION WHEN raise_exception THEN IF SQLERRM='DISCOUNTED_ORDER_PRICE_IMMUTABLE' THEN effect:='request_cancel';blocked:='discount_requires_review'; ELSE RAISE;END IF;END;
    IF (SELECT count(*) FROM jsonb_array_elements(coalesce(o.data->'tickets','[]')) sale_ticket WHERE (sale_ticket->>'id')::bigint=ANY(selected))<>cardinality(selected)
     OR (SELECT coalesce(sum((product->>'price')::numeric),0) FROM jsonb_array_elements(coalesce(o.data->'tickets','[]')) sale_ticket CROSS JOIN LATERAL jsonb_array_elements(coalesce(sale_ticket->'products','[]')) product) IS DISTINCT FROM o.price THEN effect:='request_cancel';blocked:='partial_snapshot_requires_review'; END IF;
    amount:=least(greatest(amount,0),selected_price);
   END IF;
   BEGIN PERFORM public.check_blueprint_selection_units_internal(ARRAY(SELECT s.id FROM eshop.spots s JOIN eshop.order_product_ticket x ON x.id=s.order_product_ticket WHERE x.ticket=ANY(selected)));
   EXCEPTION WHEN invalid_parameter_value OR check_violation THEN effect:='request_cancel';blocked:='seat_selection_requires_review'; END;
   IF finance->'invalidIdentity'='true'::jsonb OR coalesce((finance->>'pending')::numeric,0)>0
    OR public.provider_order_payment_projection_internal(o.id)->>'status' IN ('disputed','unknown','action_required')
    OR public.provider_order_payment_projection_internal(o.id)->'reconciliationPending'='true'::jsonb THEN
    effect:='request_cancel';blocked:='finance_requires_review'; END IF;
  END IF;
 END IF;
 snapshot:=jsonb_build_object('form',o.form,'state',o.state,'data',o.data,'price',o.price,'payment',o.payment_info,
  'policyRevision',rev,'epoch',oc.customer_self_service_epoch,'effect',effect,'payload',p_payload,'finance',finance-ARRAY['methods','requests'],
  'refunds',(SELECT jsonb_agg(jsonb_build_object('id',rr.id,'status',rr.status,'amount',rr.amount) ORDER BY rr.id) FROM eshop.refund_requests rr WHERE rr.order_id=o.id),
  'requests',public.customer_order_change_requests_internal(o.id),
  'definitions',(SELECT jsonb_agg(to_jsonb(definition) ORDER BY definition.id) FROM public.form_fields definition WHERE definition.form=o.form),
  'allocations',(SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM eshop.order_product_ticket x WHERE x."order"=o.id),
  'tickets',(SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.get_order_tickets_internal(o.id) t));
 RETURN jsonb_build_object('code',200,'operation',p_operation,'effect',effect,'reason',blocked,'refundAmount',CASE WHEN effect='cancel_refund' THEN amount ELSE 0 END,
  'partial',partial,'ticketIds',to_jsonb(selected),'currency',o.currency_code,'policyRevision',rev,'expiresAt',statement_timestamp()+interval '5 minutes',
  'fingerprint',encode(extensions.digest(snapshot::text,'sha256'),'hex'));
END $$;

-- SOURCE: payment_providers/builtin.sql
CREATE OR REPLACE FUNCTION public.bank_payment_provider_internal(p_operation text,p_args jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE ready jsonb; r eshop.refund_requests; iban text; name text; pi_id bigint; cfg jsonb; bank boolean; p_form bigint; resale jsonb;
BEGIN
 IF p_operation IN ('observe_payment','observe_refund') THEN
  resale:=public.observe_ticket_resale_bank_internal((p_args->>'transactionId')::bigint);
  IF resale->'matched'='true'::jsonb THEN
   IF p_operation='observe_payment' THEN
    RETURN jsonb_build_object('verdict',CASE WHEN resale->>'status'='verified' THEN 'paired' ELSE 'unmatched' END,'ticketResale',resale);
   END IF;
   RETURN resale;
  END IF;
  IF p_operation='observe_payment' THEN
   RETURN public.match_bank_transaction((p_args->>'transactionId')::bigint);
  END IF;
  RETURN public.observe_bank_refund_internal((p_args->>'transactionId')::bigint);
 ELSIF p_operation='initialize_payment' THEN
  INSERT INTO eshop.payment_info(amount,deposit_amount,currency_code,created_at,payment_method)
   VALUES((p_args->>'amount')::numeric,CASE WHEN p_args#>>'{input,payment_type}'='full' THEN NULL ELSE nullif((p_args->>'deposit')::numeric,0) END,
    p_args->>'currency',(p_args->>'createdAt')::timestamptz,'bank') RETURNING id INTO pi_id;
  RETURN jsonb_build_object('paymentInfoId',pi_id);
 ELSIF p_operation='form_availability' THEN
  p_form:=(p_args->>'formId')::bigint;
  SELECT data->'payments' INTO cfg FROM public.forms WHERE id=p_form;
  bank:=FOUND AND coalesce(cfg->'bankEnabled','false')='true'::jsonb;
  bank:=bank AND EXISTS(SELECT 1 FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion
   JOIN eshop.unit_bank_accounts link ON link.unit=oc.unit JOIN eshop.bank_accounts b ON b.id=link.bank_account
   WHERE f.id=p_form AND (f.bank_account IS NULL OR f.bank_account=b.id) AND b.type IS DISTINCT FROM 'CASH');
  -- Checkout selects a receiving account for the order's currency. Different
  -- currencies may be covered by different accounts linked to the same unit.
  bank:=bank AND NOT EXISTS(SELECT 1 FROM public.forms f JOIN public.occasions oc ON oc.id=f.occasion
   JOIN public.form_fields ff ON ff.form=f.id JOIN eshop.products p ON p.product_type=ff.product_type
   WHERE f.id=p_form AND NOT coalesce(ff.is_hidden,false) AND NOT coalesce(p.is_hidden,false) AND p.price>0
   AND NOT EXISTS(SELECT 1 FROM eshop.unit_bank_accounts link JOIN eshop.bank_accounts b ON b.id=link.bank_account
    WHERE link.unit=oc.unit AND (f.bank_account IS NULL OR f.bank_account=b.id) AND b.type IS DISTINCT FROM 'CASH'
    AND coalesce(b.supported_currencies,'{}'::text[]) @> ARRAY[trim(p.currency_code)]));
  RETURN jsonb_build_object('providerId','bank','configured',bank,'available',bank,'supportedSurfaces','[]'::jsonb);
 ELSIF p_operation='operation_capabilities' THEN
  ready:=public.bank_refund_readiness_internal((p_args->>'orderId')::bigint);
  RETURN jsonb_build_object('id','bank','displayName','Bank transfer','record',false,
   'instructions',EXISTS(SELECT 1 FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info
    WHERE o.id=(p_args->>'orderId')::bigint AND pi.payment_method='bank' AND public.can_read_orders(o.occasion)
    AND ((trim(pi.currency_code)='CZK' AND pi.variable_symbol IS NOT NULL)
     OR (trim(pi.currency_code)='EUR' AND public.is_valid_creditor_reference(pi.creditor_reference)))),
   'refund',(CASE WHEN p_args ? 'permissions' THEN coalesce((p_args#>>'{permissions,can_refund_bank}')::boolean,false)
    ELSE public.can_prepare_order_bank_refund((p_args->>'orderId')::bigint) END) AND ready IS NOT NULL,
   'reason',CASE WHEN ready IS NULL THEN 'original_reference_or_bank_sync_unavailable' END,'verification','bank_event');
 ELSIF p_operation='prepare_refund' THEN
  SELECT * INTO STRICT r FROM eshop.refund_requests WHERE id=(p_args->>'requestId')::uuid;
  ready:=public.bank_refund_readiness_internal(r.order_id);
  IF ready IS NULL THEN RAISE EXCEPTION 'BANK_REFUND_NOT_READY'; END IF;
  SELECT recipient.iban,recipient.recipient_name INTO STRICT iban,name
  FROM public.bank_transfer_recipient_internal(p_args->>'recipientIban',p_args->>'recipientName',r.currency) recipient;
  UPDATE eshop.refund_requests SET payload=payload||jsonb_build_object('instructions',ready||jsonb_build_object(
    'recipientIban',iban,'recipientName',name,'amount',r.amount::text,'currency',r.currency)),
   source_account=(SELECT bank_account FROM eshop.payment_info WHERE id=r.payment_info),reference_namespace=ready->>'namespace',
   variable_symbol=(ready->>'variableSymbol')::bigint,creditor_reference=ready->>'creditorReference'
   WHERE id=r.id;
  RETURN jsonb_build_object('nextAction','show_bank_instructions');
 END IF;
 RAISE EXCEPTION 'PAYMENT_OPERATION_UNAVAILABLE';
END $$;

-- SOURCE: payment_providers/operations.sql
CREATE OR REPLACE FUNCTION public.get_bank_refund_instructions(input_data jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; pi eshop.payment_info; c jsonb; cap jsonb; amount numeric; iban text; name text;
 bank_account bigint; requested_transfer uuid; payout record;
BEGIN
 IF input_data ? 'transferId' THEN
  bank_account:=(input_data->>'bankAccountId')::bigint;
  requested_transfer:=(input_data->>'transferId')::uuid;
  IF public.can_manage_bank_account(bank_account) IS NOT TRUE
   OR public.get_is_admin_on_bank_account(bank_account) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
  SELECT t.gross-t.fee amount,trim(t.currency) currency,f.payout_reference reference,recipient.iban,recipient.recipient_name
  INTO payout
  FROM eshop.ticket_transfers t
  JOIN eshop.ticket_resale_finances f ON f.transfer_id=t.id
  CROSS JOIN LATERAL public.bank_transfer_recipient_internal(t.seller_iban,t.seller_name,trim(t.currency)) recipient
  WHERE t.id=requested_transfer AND t.payout_bank_account_id=bank_account AND t.state='completed'
   AND f.payout_due_at IS NOT NULL AND f.payout_settled_at IS NULL
   AND f.stripe_refund_observed_at IS NULL AND f.stripe_dispute_observed_at IS NULL
   AND NOT EXISTS(SELECT 1 FROM eshop.ticket_resale_bank_facts b
    WHERE b.transfer_id=t.id AND b.purpose='payout' AND b.result='review');
  IF NOT FOUND THEN RAISE EXCEPTION 'TICKET_RESALE_PAYOUT_UNAVAILABLE'; END IF;
  RETURN jsonb_build_object('code',200,'instructions',jsonb_build_object(
   'purpose','ticket_resale_payout_instruction','method','bank','verification','bank_event','allowed',true,
   'transferId',requested_transfer,'bankAccountId',bank_account,'recipientIban',payout.iban,'recipientName',payout.recipient_name,
   'amount',payout.amount::text,'currency',payout.currency,'reference',payout.reference));
 END IF;
 SELECT * INTO STRICT o FROM eshop.orders WHERE id=(input_data->>'orderId')::bigint;
 IF NOT public.can_read_orders(o.occasion) THEN RAISE insufficient_privilege; END IF;
 PERFORM public.payment_policy_fence_internal(oc.organization) FROM public.occasions oc WHERE oc.id=o.occasion;
 SELECT * INTO STRICT pi FROM eshop.payment_info WHERE id=o.payment_info;
 c:=public.payment_method_context_internal(o.id);
 SELECT value INTO cap FROM jsonb_array_elements(c->'methods') WHERE value->>'id'='bank';
 IF cap->'instructions' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'PAYMENT_REFUND_UNAVAILABLE'; END IF;
 IF input_data->>'currency' IS DISTINCT FROM trim(pi.currency_code) THEN RAISE EXCEPTION 'PAYMENT_CURRENCY_MISMATCH'; END IF;
 IF jsonb_typeof(input_data->'amount') IS DISTINCT FROM 'string' OR input_data->>'amount' !~ '^[0-9]{1,8}(\.[0-9]{1,2})?$' THEN RAISE EXCEPTION 'PAYMENT_AMOUNT_INVALID'; END IF;
 amount:=(input_data->>'amount')::numeric;
 IF amount<=0 OR amount>(c->>'available')::numeric THEN RAISE EXCEPTION 'REFUND_AVAILABLE_EXCEEDED'; END IF;
 SELECT recipient.iban,recipient.recipient_name INTO STRICT iban,name
 FROM public.bank_transfer_recipient_internal(input_data->>'recipientIban',input_data->>'recipientName',trim(pi.currency_code)) recipient;
 RETURN jsonb_build_object('code',200,'sourceOrderId',o.id,'instructions',jsonb_build_object('purpose','bank_refund_instruction','method','bank','verification','bank_event','allowed',true,'sourceOrderId',o.id,'sourcePaymentId',pi.id,'sourceMethod',pi.payment_method,'recipientIban',iban,'recipientName',name,
  'amount',amount::text,'currency',trim(pi.currency_code),'variableSymbol',pi.variable_symbol::text,
  'creditorReference',pi.creditor_reference,'reference',CASE WHEN trim(pi.currency_code)='EUR' THEN pi.creditor_reference ELSE pi.variable_symbol::text END));
END $$;

-- SOURCE: notification_center/center_policy.sql
CREATE OR REPLACE FUNCTION public.notification_center_event_relevant_internal(
 e public.notification_center_events,p_anchor timestamptz)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT CASE WHEN e.kind='provider_problem' THEN e.status NOT IN ('recovered','resolved') AND EXISTS(
  SELECT 1 FROM eshop.provider_connection_notification_incidents i WHERE i.organization=e.organization AND i.provider=e.data->>'provider'
   AND i.connection_id::text=e.data->>'connectionId' AND i.unit::text=e.data->>'unitId' AND i.active AND i.incident_id::text=e.data->>'incidentId')
 WHEN e.kind='ticket_resale_payout' THEN EXISTS(
  SELECT 1 FROM eshop.ticket_resale_finances f JOIN eshop.ticket_transfers t ON t.id=f.transfer_id
  WHERE t.id::text=e.data->>'transferId' AND t.payout_bank_account_id::text=e.data->>'bankAccountId'
   AND t.organization_id=e.organization AND f.payout_due_at IS NOT NULL AND f.payout_settled_at IS NULL
   AND f.stripe_refund_observed_at IS NULL AND f.stripe_dispute_observed_at IS NULL)
 WHEN e.kind='payment_problem' THEN e.status NOT IN ('recovered','resolved') AND EXISTS(
  SELECT 1 FROM eshop.payment_notification_incidents i JOIN eshop.orders o ON o.payment_info=i.payment_id
   JOIN public.occasions oc ON oc.id=o.occasion AND oc.organization=e.organization
  WHERE i.active AND i.incident_id::text=e.data->>'incidentId' AND o.occasion=e.occasion
   AND o.id=CASE WHEN e.data->>'orderId' ~ '^[0-9]{1,18}$' THEN (e.data->>'orderId')::bigint END)
 WHEN e.kind IN ('email_problem','bank_problem')
  THEN e.status NOT IN ('recovered','resolved') AND public.notification_center_bank_episode_current(e)
  ELSE (e.kind<>'order_payment_received' OR e.status NOT IN ('resolved','recovered')) AND e.occurred_at>=p_anchor-interval '30 days'
   AND (e.kind<>'order_created' OR coalesce(
    (SELECT o.state FROM eshop.orders o
     WHERE o.id=CASE WHEN e.data->>'orderId' ~ '^[0-9]{1,18}$'
      THEN (e.data->>'orderId')::bigint END AND o.occasion=e.occasion),
    e.status,'')<>'storno')
   AND (e.kind<>'occasion_joined' OR (public.notification_center_app_supported_internal(e.organization) AND EXISTS(
    SELECT 1 FROM public.occasion_users m
    JOIN public.user_info u ON u.id=m."user" AND u.organization=e.organization
    WHERE m.occasion=e.occasion AND m."user"::text=e.data->>'userId'))) END;
$$;

-- SOURCE: scanning/admission.sql
CREATE OR REPLACE FUNCTION public.scanner_lookup_ticket_internal(p_session uuid,p_token text,p_symbol text,p_ticket bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE s public.scanner_sessions; cfg public.scanner_settings; tid bigint; result jsonb;
BEGIN
 s:=public.scanner_session_internal(p_session,p_token);
 IF NOT public.admit_scan_access_v1(s.occasion_id,true) THEN RETURN jsonb_build_object('code',429,'reason','abuse_limit_exceeded','server_time',now()); END IF;
 SELECT * INTO cfg FROM public.scanner_settings WHERE occasion_id=s.occasion_id;
 IF p_ticket IS NOT NULL AND NOT coalesce((cfg.config#>>'{manual_search,tickets}')::boolean,false) THEN
  RAISE insufficient_privilege USING MESSAGE='manual_search_disabled';
 END IF;
 IF p_ticket IS NOT NULL THEN
  SELECT t.id INTO tid FROM eshop.tickets t WHERE t.occasion=s.occasion_id AND t.id=p_ticket;
 ELSE
  SELECT t.id INTO tid FROM eshop.tickets t WHERE t.occasion=s.occasion_id AND t.ticket_symbol=p_symbol LIMIT 1;
 END IF;
 IF p_ticket IS NULL AND tid IS NULL AND p_symbol ~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' THEN
  SELECT t.id INTO tid FROM public.occasion_users ou JOIN eshop.tickets t ON t.id=ou.ticket WHERE ou.occasion=s.occasion_id AND ou."user"=p_symbol::uuid AND t.occasion=s.occasion_id AND NOT public.ticket_transfer_completed_internal(t.id) LIMIT 1;
 END IF;
 SELECT dto INTO result FROM public.scanner_ticket_projection_internal(s.occasion_id,cfg.config,tid) WHERE ticket_id=tid;
 IF result IS NOT NULL THEN result:=result||jsonb_build_object('can_reset_password',public.scanner_can_reset_password_internal(s.occasion_id,tid)); END IF;
 RETURN jsonb_build_object('code',CASE WHEN result IS NULL THEN 404 ELSE 200 END,'reason',CASE WHEN result IS NULL THEN 'not_found' ELSE 'found' END,
 'data',result,'settings_revision',cfg.revision,'server_time',now());
END $$;

-- SOURCE: ticket_wallet/capabilities.sql
CREATE OR REPLACE FUNCTION public.prepare_ticket_wallet(p_message uuid,p_ticket bigint,p_hash text DEFAULT NULL,p_sealed jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE m public.email_messages; o public.occasions; f jsonb; c eshop.ticket_wallet_capabilities; i eshop.ticket_wallet_integrations;
BEGIN
 PERFORM public.require_service_role();
 IF p_hash IS NOT NULL AND (EXISTS(SELECT 1 FROM eshop.ticket_wallet_audit WHERE token_hash=p_hash) OR EXISTS(SELECT 1 FROM eshop.ticket_wallet_collections WHERE token_hash=p_hash)) THEN RETURN NULL; END IF;
 SELECT * INTO m FROM public.email_messages WHERE message_id=p_message;
 IF m.message_kind IS DISTINCT FROM 'order_tickets' OR NOT public.email_intent_valid(m)
 OR NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket WHERE ticket=p_ticket AND "order"=m.order_id) THEN
  RAISE insufficient_privilege USING MESSAGE='Wallet unavailable'; END IF;
 SELECT oc.* INTO o FROM public.occasions oc JOIN eshop.orders ord ON ord.occasion=oc.id WHERE ord.id=m.order_id AND oc.id=m.occasion AND oc.organization=m.organization;
 SELECT x INTO f FROM jsonb_array_elements(o.features) x WHERE x->>'code'='ticket';
 SELECT * INTO i FROM eshop.ticket_wallet_integrations WHERE organization=m.organization AND (publishing_ready OR apple_publishing_ready);
 IF NOT coalesce((f->>'is_enabled')::boolean,false) OR NOT public.ticket_wallet_enabled(f) OR i.organization IS NULL
 OR nullif(btrim(o.title),'') IS NULL OR (o.data->>'timezone' IS NOT NULL AND NOT EXISTS(SELECT 1 FROM pg_timezone_names WHERE name=o.data->>'timezone'))
 OR o.end_time IS NULL OR o.start_time IS NULL OR o.end_time+interval '7 days'<=now() THEN RETURN NULL; END IF;
 -- Serialize issuance/reissue on the existing ticket; revoked rows never disappear.
 PERFORM 1 FROM eshop.tickets WHERE id=p_ticket AND occasion=m.occasion AND state IN ('paid','sent','used') AND ticket_symbol IS NOT NULL AND public.provider_ticket_admission_allowed_internal(id) FOR UPDATE;
 IF NOT FOUND OR public.ticket_transfer_completed_internal(p_ticket) THEN RETURN NULL; END IF;
 PERFORM public.refresh_ticket_wallet_term_internal(p_ticket);
 SELECT * INTO c FROM eshop.ticket_wallet_capabilities WHERE ticket_id=p_ticket;
 IF c.reissue_after IS NOT NULL AND m.created_at>c.reissue_after AND p_hash IS NOT NULL AND p_sealed IS NOT NULL THEN
  UPDATE eshop.ticket_wallet_capabilities SET token_hash=p_hash,sealed=p_sealed,recipient=m.recipient,message_id=m.message_id,
   revoked_at=NULL,reissue_after=NULL,event_end_at=o.end_time,expires_at=o.end_time+interval '7 days' WHERE ticket_id=p_ticket RETURNING * INTO c;
  PERFORM public.enqueue_ticket_wallet_internal(ARRAY[p_ticket]);
 END IF;
 IF c.ticket_id IS NULL AND p_hash IS NOT NULL AND p_sealed IS NOT NULL THEN
  INSERT INTO eshop.ticket_wallet_capabilities(ticket_id,organization,occasion,order_id,token_hash,sealed,recipient,message_id,expires_at,event_end_at)
  VALUES(p_ticket,m.organization,m.occasion,m.order_id,p_hash,p_sealed,m.recipient,m.message_id,o.end_time+interval '7 days',o.end_time) RETURNING * INTO c;
 END IF;
 IF c.reissue_after IS NOT NULL AND m.created_at>c.reissue_after AND p_hash IS NULL THEN c.ticket_id:=NULL; END IF;
 IF c.ticket_id IS NOT NULL AND (c.revoked_at IS NOT NULL OR c.expires_at<=now() OR c.recipient IS DISTINCT FROM m.recipient
 OR c.organization<>m.organization OR c.occasion<>m.occasion OR c.order_id<>m.order_id) THEN RETURN NULL; END IF;
 RETURN jsonb_build_object('organization',m.organization,'occasion',m.occasion,'ticketId',p_ticket,'issuer',i.issuer,
 'environment',i.environment,'webOrigin',i.web_origin,'badgeUrls',i.badge_urls,
 'providers',jsonb_build_object('google',i.publishing_ready,'apple',i.apple_publishing_ready),
 'collectionEnabled',i.collection_enabled,'source',CASE WHEN c.ticket_id IS NOT NULL THEN jsonb_build_object('sealed',c.sealed,'tokenHash',c.token_hash,'generation',c.generation) END);
END $$;
CREATE OR REPLACE FUNCTION public.ticket_transfer_revoke_wallet_internal(p_ticket bigint)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
BEGIN
 UPDATE eshop.ticket_wallet_capabilities SET revoked_at=coalesce(revoked_at,clock_timestamp()) WHERE ticket_id=p_ticket;
 UPDATE eshop.apple_ticket_wallet_passes SET next_check=now() WHERE ticket_id=p_ticket AND next_check>now();
 PERFORM public.enqueue_ticket_wallet_internal(ARRAY[p_ticket]);
END $$;

-- SOURCE: ticket_wallet/collections.sql
CREATE OR REPLACE FUNCTION public.ticket_wallet_scope_internal(p_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE c eshop.ticket_wallet_capabilities; b eshop.ticket_wallet_collections; i eshop.ticket_wallet_integrations;
 member jsonb; tickets jsonb:='[]'; common jsonb; item jsonb; result jsonb; v_state text;
BEGIN
 PERFORM public.require_service_role();
 IF p_hash !~ '^[a-f0-9]{64}$' THEN RETURN NULL; END IF;
 PERFORM public.refresh_ticket_wallet_term_internal((SELECT ticket_id FROM eshop.ticket_wallet_capabilities WHERE token_hash=p_hash));
 SELECT * INTO c FROM eshop.ticket_wallet_capabilities WHERE token_hash=p_hash AND revoked_at IS NULL AND expires_at>now() AND reissue_after IS NULL
  AND (transfer_id IS NOT NULL OR NOT public.ticket_transfer_completed_internal(ticket_id));
 IF c.ticket_id IS NOT NULL THEN
  SELECT * INTO i FROM eshop.ticket_wallet_integrations WHERE organization=c.organization AND NOT paused;
 ELSE
  UPDATE eshop.ticket_wallet_collections x SET event_end_at=o.end_time,expires_at=o.end_time+interval '7 days'
   FROM public.occasions o WHERE x.token_hash=p_hash AND x.revoked_at IS NULL AND x.occasion=o.id AND x.organization=o.organization
    AND o.end_time IS NOT NULL AND x.event_end_at IS DISTINCT FROM o.end_time;
  SELECT * INTO b FROM eshop.ticket_wallet_collections WHERE token_hash=p_hash AND revoked_at IS NULL AND expires_at>now();
  IF b.id IS NULL THEN RETURN NULL; END IF;
  SELECT * INTO i FROM eshop.ticket_wallet_integrations WHERE organization=b.organization AND collection_enabled AND NOT paused;
 END IF;
 IF i.organization IS NULL THEN RETURN NULL; END IF;
 common:=jsonb_build_object('organization',i.organization,'occasion',coalesce(c.occasion,b.occasion),'issuer',i.issuer,'environment',i.environment,
  'webOrigin',i.web_origin,'providers',jsonb_build_object('google',i.publishing_ready,'apple',i.apple_publishing_ready),
  'applePassTypeIdentifier',i.apple_pass_type_identifier,'appleTeamIdentifier',i.apple_team_identifier);
 IF c.ticket_id IS NOT NULL THEN
  item:=common||jsonb_build_object('ticketId',c.ticket_id,'capabilityHash',c.token_hash,'projection',public.ticket_wallet_projection_internal(c.ticket_id));
  result:=item||jsonb_build_object('kind','ticket','tickets',jsonb_build_array(item),'ticketCount',1,'originalCount',1,'state',item#>>'{projection,state}');
 ELSE
  FOR member IN SELECT value FROM jsonb_array_elements(b.members) LOOP
   PERFORM public.refresh_ticket_wallet_term_internal((member->>'ticketId')::bigint);
   SELECT * INTO c FROM eshop.ticket_wallet_capabilities WHERE ticket_id=(member->>'ticketId')::bigint AND token_hash=member->>'tokenHash'
    AND generation=(member->>'generation')::integer AND organization=b.organization AND occasion=b.occasion AND order_id=b.order_id
    AND recipient=b.recipient AND revoked_at IS NULL AND reissue_after IS NULL AND expires_at>now();
   IF c.ticket_id IS NULL THEN CONTINUE; END IF;
   v_state:=public.ticket_wallet_state_internal(c.ticket_id);
   IF v_state<>'ACTIVE' THEN CONTINUE; END IF;
   tickets:=tickets||jsonb_build_array(common||jsonb_build_object('ticketId',c.ticket_id,'capabilityHash',c.token_hash,'projection',jsonb_build_object('state',v_state)));
  END LOOP;
  IF jsonb_array_length(tickets)=0 THEN RETURN NULL; END IF;
  result:=common||jsonb_build_object('kind','collection','tickets',tickets,'ticketCount',jsonb_array_length(tickets),'originalCount',jsonb_array_length(b.members),'state','ACTIVE');
 END IF;
 RETURN result||jsonb_build_object('revision',encode(extensions.digest(result::text,'sha256'),'hex'));
END $$;

-- SOURCE: ticket_wallet/projection.sql
CREATE OR REPLACE FUNCTION public.ticket_wallet_state_internal(p_ticket bigint)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE t eshop.tickets; o public.occasions; f jsonb; c eshop.ticket_wallet_capabilities; state text;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO c FROM eshop.ticket_wallet_capabilities WHERE ticket_id=p_ticket;
 SELECT * INTO t FROM eshop.tickets WHERE id=public.ticket_wallet_source_ticket_internal(p_ticket);
 SELECT oc.* INTO o FROM public.occasions oc JOIN eshop.orders ord ON ord.occasion=oc.id WHERE ord.id=c.order_id;
 SELECT x INTO f FROM jsonb_array_elements(o.features) x WHERE x->>'code'='ticket';
 state:='INACTIVE';
 IF t.id IS NOT NULL AND t.occasion=c.occasion AND o.organization=c.organization
 AND coalesce((f->>'is_enabled')::boolean,false) AND c.revoked_at IS NULL
 AND o.start_time IS NOT NULL AND o.end_time IS NOT NULL AND nullif(btrim(o.title),'') IS NOT NULL
 AND t.ticket_symbol IS NOT NULL AND t.state IN ('paid','sent','used')
 AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.orders ord ON ord.id=x."order"
  WHERE x.ticket=t.id AND ord.id=c.order_id AND ord.occasion=t.occasion AND ord.state IN ('paid','sent'))
 AND NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.orders ord ON ord.id=x."order"
  WHERE x.ticket=t.id AND (ord.occasion IS DISTINCT FROM t.occasion OR ord.state NOT IN ('paid','sent')))
 AND public.provider_ticket_admission_allowed_internal(t.id)
 AND (c.transfer_id IS NOT NULL OR NOT public.ticket_transfer_completed_internal(t.id)) THEN
  state:=CASE WHEN o.end_time<=now() OR c.expires_at<=now() THEN 'EXPIRED' WHEN t.state='used' THEN 'COMPLETED' ELSE 'ACTIVE' END;
 END IF;
 RETURN state;
END $$;
CREATE OR REPLACE FUNCTION public.ticket_wallet_projection_internal(p_ticket bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE t eshop.tickets; o public.occasions; f jsonb; c eshop.ticket_wallet_capabilities; state text; details jsonb;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO c FROM eshop.ticket_wallet_capabilities WHERE ticket_id=p_ticket;
 SELECT * INTO t FROM eshop.tickets WHERE id=public.ticket_wallet_source_ticket_internal(p_ticket);
 SELECT oc.* INTO o FROM public.occasions oc JOIN eshop.orders ord ON ord.occasion=oc.id WHERE ord.id=c.order_id;
 SELECT x INTO f FROM jsonb_array_elements(o.features) x WHERE x->>'code'='ticket';
 state:=public.ticket_wallet_state_internal(p_ticket);
 IF t.id IS NOT NULL THEN
  SELECT x INTO details FROM jsonb_array_elements(public.get_tickets_with_details(c.order_id)) x WHERE (x->>'id')::bigint=t.id;
 END IF;
 RETURN jsonb_build_object('state',state,
 'branding',(SELECT jsonb_build_object('APP_NAME',data->'APP_NAME','DEFAULT_URL',data->'DEFAULT_URL','WALLET_LOGO_URL',data->'WALLET_LOGO_URL') FROM public.organizations WHERE id=o.organization),
 'ticket',jsonb_build_object('id',t.id,'ticket_symbol',CASE WHEN c.transfer_id IS NOT NULL OR NOT public.ticket_transfer_completed_internal(t.id) THEN t.ticket_symbol END,
 'order_product_ticket',(SELECT coalesce(jsonb_agg(x||jsonb_build_object('product',jsonb_build_object('title',p.title))),'[]') FROM jsonb_array_elements(details->'order_product_ticket') x LEFT JOIN eshop.products p ON p.id=(x->>'product')::bigint)),
 'occasion',jsonb_build_object('id',o.id,'organization',o.organization,'title',o.title,'start_time',o.start_time,'end_time',o.end_time,
 'ticketFeature',jsonb_build_object('ticket_type',f->'ticket_type','background',f->'background','lightColor',f->'lightColor','layout',f->'layout','wallet_appearance',f->'wallet_appearance'),
 'data',jsonb_build_object('place_name',o.data->'place_name','timezone',o.data->'timezone','logo',o.data->'logo')));
END $$;

-- SOURCE: ticket_wallet/sync.sql
CREATE OR REPLACE FUNCTION public.claim_ticket_wallet(p_ticket bigint DEFAULT NULL,p_object text DEFAULT NULL,p_class text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE q eshop.ticket_wallet_work; w eshop.ticket_wallet_objects; c eshop.ticket_wallet_capabilities;
 i eshop.ticket_wallet_integrations; lease_id uuid:=extensions.gen_random_uuid(); projection jsonb; added boolean;
BEGIN
 PERFORM public.require_service_role();
 IF p_ticket IS NOT NULL AND p_object IS NOT NULL THEN
  SELECT * INTO c FROM eshop.ticket_wallet_capabilities WHERE ticket_id=p_ticket AND revoked_at IS NULL AND expires_at>now();
  SELECT * INTO i FROM eshop.ticket_wallet_integrations WHERE organization=c.organization;
  IF c.ticket_id IS NULL OR i.organization IS NULL OR i.paused OR p_object NOT LIKE i.issuer||'.%' OR p_class NOT LIKE i.issuer||'.%' THEN RETURN NULL; END IF;
  INSERT INTO eshop.ticket_wallet_objects(ticket_id,organization,occasion,issuer,environment,object_id,class_id)
  VALUES(c.ticket_id,c.organization,c.occasion,i.issuer,i.environment,p_object,p_class) ON CONFLICT(ticket_id) DO NOTHING;
  added:=FOUND;
  IF added THEN PERFORM public.enqueue_wallet_class_internal(p_ticket); END IF;
  -- An explicit Save retries through the same owner; it cannot steal a lease.
  PERFORM public.enqueue_ticket_wallet_internal(ARRAY[p_ticket]);
 END IF;
 WITH tenant_turns AS MATERIALIZED (
  SELECT organization,max(claimed_at) last_claim FROM eshop.ticket_wallet_work GROUP BY organization
 )
 SELECT work.* INTO q FROM eshop.ticket_wallet_work work
 JOIN tenant_turns turns ON turns.organization=work.organization WHERE kind IN ('class','object')
 AND requested>applied AND due_at<=now() AND (lease_until IS NULL OR lease_until<=clock_timestamp())
 AND EXISTS(SELECT 1 FROM eshop.ticket_wallet_integrations integ WHERE integ.organization=work.organization AND NOT integ.paused)
 AND (p_ticket IS NULL OR (kind='object' AND ticket_id=p_ticket) OR (kind='class' AND resource=(SELECT class_id FROM eshop.ticket_wallet_objects WHERE ticket_id=p_ticket)))
 AND (kind='class' OR EXISTS(SELECT 1 FROM eshop.ticket_wallet_work cls JOIN eshop.ticket_wallet_objects obj ON obj.class_id=cls.resource
  WHERE cls.kind='class' AND obj.ticket_id=work.ticket_id AND cls.applied>0)
  OR NOT EXISTS(SELECT 1 FROM eshop.tickets WHERE id=public.ticket_wallet_source_ticket_internal(work.ticket_id))
  OR EXISTS(SELECT 1 FROM eshop.ticket_wallet_capabilities WHERE ticket_id=work.ticket_id AND revoked_at IS NOT NULL))
 ORDER BY turns.last_claim,dirty_since,CASE WHEN kind='class' THEN 0 ELSE 1 END,resource LIMIT 1 FOR UPDATE OF work SKIP LOCKED;
 IF q.resource IS NULL THEN RETURN NULL; END IF;
 PERFORM pg_advisory_xact_lock_shared(hashtextextended('wallet-claim:'||q.organization,0));
 IF NOT EXISTS(SELECT 1 FROM eshop.ticket_wallet_integrations WHERE organization=q.organization AND NOT paused) THEN RETURN NULL; END IF;
 UPDATE eshop.ticket_wallet_work SET claimed_at=clock_timestamp(),lease=lease_id,lease_until=clock_timestamp()+interval '45 seconds',captured=requested,
 boundary_at=CASE WHEN q.kind='object' THEN (SELECT min(t) FROM (
  SELECT o.start_time t FROM public.occasions o WHERE o.id=q.occasion UNION ALL
  SELECT o.end_time FROM public.occasions o WHERE o.id=q.occasion UNION ALL
  SELECT cap.expires_at FROM eshop.ticket_wallet_capabilities cap WHERE cap.ticket_id=q.ticket_id) times WHERE t>now()) ELSE NULL END
 WHERE provider=q.provider AND kind=q.kind AND resource=q.resource;
 SELECT * INTO w FROM eshop.ticket_wallet_objects WHERE ticket_id=q.ticket_id;
 projection:=public.ticket_wallet_projection_internal(q.ticket_id);
 IF q.kind='class' THEN
  SELECT jsonb_build_object('state','ACTIVE','ticket',jsonb_build_object('ticket_symbol','class-metadata'),
   'branding',(SELECT jsonb_build_object('APP_NAME',data->'APP_NAME','DEFAULT_URL',data->'DEFAULT_URL','WALLET_LOGO_URL',data->'WALLET_LOGO_URL') FROM public.organizations WHERE id=q.organization),
   'occasion',jsonb_build_object('id',o.id,'title',o.title,'start_time',o.start_time,'end_time',o.end_time,'data',o.data,
   'ticketFeature',(SELECT f FROM jsonb_array_elements(o.features) f WHERE f->>'code'='ticket')))
   INTO projection FROM public.occasions o WHERE id=q.occasion AND organization=q.organization;
 END IF;
 RETURN jsonb_build_object('kind',q.kind,'resource',q.resource,'version',q.requested,'ticketId',w.ticket_id,'organization',w.organization,
 'occasion',w.occasion,'issuer',w.issuer,'environment',w.environment,'objectId',w.object_id,'classId',w.class_id,'lease',lease_id,'projection',projection);
END $$;

-- SOURCE: ticket_wallet/enqueue.sql
CREATE OR REPLACE FUNCTION public.enqueue_ticket_wallet_internal(p_tickets bigint[])
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE w eshop.ticket_wallet_objects;
BEGIN
 FOR w IN SELECT * FROM eshop.ticket_wallet_objects WHERE ticket_id IN(
  SELECT unnest(p_tickets)
  UNION
  SELECT c.ticket_id FROM eshop.ticket_transfers r JOIN eshop.ticket_wallet_capabilities c ON c.transfer_id=r.id
  WHERE r.ticket_id=ANY(p_tickets) AND r.state='completed'
 ) ORDER BY ticket_id LOOP
  INSERT INTO eshop.ticket_wallet_work(kind,resource,organization,occasion,ticket_id)
  VALUES('object',w.object_id,w.organization,w.occasion,w.ticket_id)
  ON CONFLICT(provider,kind,resource) DO UPDATE SET requested=ticket_wallet_work.requested+1,
   due_at=least(ticket_wallet_work.due_at,now()),
   dirty_since=CASE WHEN ticket_wallet_work.requested=ticket_wallet_work.applied THEN now() ELSE ticket_wallet_work.dirty_since END;
 END LOOP;
END $$;

-- SOURCE: notification_center/shared.sql
CREATE OR REPLACE FUNCTION public.notification_center_bank_display_internal(e public.notification_center_events,p_recipient uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE payload jsonb:='{}'; account bigint; un bigint; impacts jsonb;
BEGIN
 IF e.kind='ticket_resale_payout' THEN
  SELECT link.bank_account,un.id INTO account,un
  FROM eshop.unit_bank_accounts link JOIN public.units un ON un.id=link.unit
  JOIN public.unit_users roles ON roles.unit=un.id AND roles."user"=p_recipient AND roles.is_manager
  WHERE link.bank_account=(e.data->>'bankAccountId')::bigint AND un.organization=e.organization
   AND public.notification_center_bank_admin(link.bank_account,p_recipient)
  ORDER BY un.id LIMIT 1;
  IF account IS NOT NULL THEN RETURN jsonb_build_object('bankAccountId',account,'unitId',un); END IF;
  RETURN payload;
 END IF;
 IF e.kind<>'bank_problem' THEN RETURN payload; END IF;
  SELECT bu.bank_account,u.id INTO account,un FROM eshop.bank_sync_connections c JOIN eshop.bank_account_users bu
   ON bu.bank_account=c.bank_account_id OR bu.bank_account IN(SELECT bank_account_id FROM eshop.bank_sync_account_aliases WHERE connection_id=c.id)
   JOIN eshop.unit_bank_accounts uba ON uba.bank_account=bu.bank_account JOIN public.units u ON u.id=uba.unit
   WHERE c.id=(e.data->>'bankConnectionId')::bigint AND bu."user"=p_recipient AND public.notification_center_bank_admin(bu.bank_account,p_recipient) AND u.organization=e.organization AND EXISTS(SELECT 1 FROM public.unit_users um WHERE um.unit=u.id AND um."user"=p_recipient AND um.is_manager) ORDER BY u.id LIMIT 1;
  IF account IS NOT NULL THEN payload:=payload||jsonb_build_object('bankAccountId',account,'unitId',un); END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',oc.id,'title',oc.title,'link',oc.link)),'[]') INTO impacts
   FROM public.occasions oc JOIN public.occasion_users ou ON ou.occasion=oc.id AND ou."user"=p_recipient AND ou.is_editor_order_view
   WHERE oc.organization=e.organization AND oc.id=ANY(e.affected_occasions);
  payload:=payload||jsonb_build_object('affectedOccasions',impacts);
 RETURN payload;
END $$;
