-- Wallet identities never change which holder they belong to. A transferred
-- ticket reserves a fresh identity for both providers while sharing admission.
ALTER TABLE eshop.ticket_wallet_capabilities
 ADD COLUMN transfer_id uuid REFERENCES eshop.ticket_transfers(id) ON DELETE RESTRICT,
 ADD CONSTRAINT ticket_wallet_capabilities_transfer_id_key UNIQUE (transfer_id);
