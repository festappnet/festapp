-- The mailbox read flag cannot identify which recipient personally read a message.
ALTER TABLE mail.webmail_flags ADD COLUMN read_by_actor boolean;
