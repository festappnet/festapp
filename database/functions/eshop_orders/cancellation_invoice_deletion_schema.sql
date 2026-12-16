ALTER TABLE eshop.order_deletion_fences
 ADD COLUMN cancellation_document_refs jsonb NOT NULL DEFAULT '{}',
 ADD COLUMN cancellation_invoices_deleted boolean NOT NULL DEFAULT false;
