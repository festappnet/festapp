-- Prepare the movement audit lookup in its own transaction before changing webhook tables.
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '30s';

-- SOURCE: eshop_transactions/payment_pairing_lookup.sql
-- Keep first-attribution checks bounded by the history of one movement.
CREATE INDEX IF NOT EXISTS transaction_pairing_events_snapshot_idx
 ON eshop.transaction_pairing_events(transaction_snapshot_id);
-- Older exact corrections recorded the new movement on the source audit row.
CREATE INDEX IF NOT EXISTS transaction_pairing_events_correction_idx
 ON eshop.transaction_pairing_events((details->>'correctionTransactionId')) WHERE method='exact_cash_correction';
