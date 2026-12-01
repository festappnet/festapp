-- Prepare the movement audit lookup in its own transaction before changing webhook tables.

-- SOURCE: eshop_transactions/payment_pairing_lookup.sql
-- Keep first-attribution checks bounded by the history of one movement.
CREATE INDEX IF NOT EXISTS transaction_pairing_events_snapshot_idx
 ON eshop.transaction_pairing_events(transaction_snapshot_id);
