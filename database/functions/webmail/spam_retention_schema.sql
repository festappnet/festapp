-- The rollout is opt-in. Existing Spam starts aging when its organization is enabled.
ALTER TABLE mail.webmail_settings ADD COLUMN spam_retention_started_at timestamptz;
ALTER TABLE mail.webmail_items ADD COLUMN spammed_at timestamptz;
CREATE INDEX webmail_spam_retention ON mail.webmail_items(mailbox,spammed_at)
 WHERE folder='spam' AND purged_at IS NULL;
