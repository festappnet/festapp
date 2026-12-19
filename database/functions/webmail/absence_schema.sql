-- NULL enabled preserves the automatic reply setting of existing mailboxes.
ALTER TABLE mail.webmail_boxes
 ADD COLUMN absence_enabled boolean,
 ADD COLUMN absence_starts_at timestamptz,
 ADD COLUMN absence_ends_at timestamptz,
 ADD COLUMN absence_auto_reply boolean NOT NULL DEFAULT false,
 ADD CONSTRAINT webmail_absence_window CHECK (
  (absence_starts_at IS NULL OR isfinite(absence_starts_at))
  AND (absence_ends_at IS NULL OR isfinite(absence_ends_at))
  AND (absence_starts_at IS NULL OR absence_ends_at IS NULL OR absence_starts_at<absence_ends_at)
 ),
 ADD CONSTRAINT webmail_absence_reply_text CHECK (
  absence_enabled IS DISTINCT FROM true OR NOT absence_auto_reply OR vacation ~ '[^[:space:]]'
 );
