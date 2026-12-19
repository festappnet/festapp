-- Imported read state remains the default until a member changes it.
ALTER TABLE mail.webmail_items ADD COLUMN seen boolean;

-- With no historical timestamp for flag edits, keep a message read if any
-- member marked it read. Items without flags keep their existing default.
UPDATE mail.webmail_items AS i SET seen=prior.seen
 FROM (
  SELECT mailbox,item,bool_or(seen) AS seen FROM mail.webmail_flags GROUP BY mailbox,item
 ) prior
 WHERE i.mailbox=prior.mailbox AND i.id=prior.item
 AND prior.seen IS DISTINCT FROM coalesce((i.content->>'initialRead')::boolean,i.kind<>'received');

ALTER TABLE mail.webmail_flags DROP COLUMN seen;
