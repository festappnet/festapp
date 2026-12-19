ALTER TABLE mail.webmail_members
 ADD COLUMN signature_use_template boolean,
 ADD COLUMN signature_html text CHECK (octet_length(signature_html)<=300000),
 ADD COLUMN signature_photo text CHECK (octet_length(signature_photo)<=262180
   AND signature_photo ~ '^data:image/(png|jpeg|gif);base64,[A-Za-z0-9+/]+={0,2}$');

ALTER TABLE mail.webmail_settings
 ADD COLUMN signature_template text NOT NULL DEFAULT 'off'
 CHECK (signature_template IN ('off','classic','portrait'));
