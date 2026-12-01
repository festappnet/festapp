-- Keep first-attribution checks bounded by the history of one movement.
CREATE INDEX IF NOT EXISTS transaction_pairing_events_snapshot_idx
 ON eshop.transaction_pairing_events(transaction_snapshot_id);
