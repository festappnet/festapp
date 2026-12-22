ALTER TABLE mail.webmail_members
 ADD COLUMN preferred_sender text,
 ADD COLUMN reply_sender_mode text NOT NULL DEFAULT 'default'
  CHECK (reply_sender_mode IN ('default','delivered'));

ALTER TABLE mail.webmail_deliveries ADD COLUMN sender_revoked boolean NOT NULL DEFAULT false;
