-- Keep historical receipts and namespace new provider thread identities by the import manifest account.
ALTER TABLE mail.webmail_workspace_imports ADD COLUMN IF NOT EXISTS source_account text CHECK(source_account ~ '^[0-9a-f]{64}$');
CREATE INDEX IF NOT EXISTS webmail_workspace_account_thread ON mail.webmail_workspace_imports(mailbox,source_account,source_thread)
 WHERE source_account IS NOT NULL AND source_thread IS NOT NULL;
