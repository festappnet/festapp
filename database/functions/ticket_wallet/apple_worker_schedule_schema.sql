-- NULL also identifies a lease issued before the scheduling migration.
ALTER TABLE eshop.apple_ticket_wallet_passes ADD COLUMN IF NOT EXISTS lease_next_check timestamptz;
