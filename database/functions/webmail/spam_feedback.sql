ALTER TABLE mail.webmail_items ADD COLUMN spam_fingerprint text
 CHECK (spam_fingerprint ~ '^[0-9a-f]{64}$');

CREATE TABLE mail.webmail_spam_feedback (
 organization bigint NOT NULL REFERENCES mail.webmail_settings ON DELETE CASCADE,
 fingerprint text NOT NULL CHECK (fingerprint ~ '^[0-9a-f]{64}$'),
 spam boolean NOT NULL,
 expires_at timestamptz NOT NULL,
 PRIMARY KEY (organization,fingerprint)
);
CREATE INDEX webmail_spam_feedback_expiry ON mail.webmail_spam_feedback(expires_at);
ALTER TABLE mail.webmail_spam_feedback ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON mail.webmail_spam_feedback FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.webmail_reserve_classification(
 p_mailbox uuid,p_recipient text,p_digest text,p_authenticated_from text,p_spam_fingerprint text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE permit jsonb; shared_spam boolean;
BEGIN
 PERFORM public.require_service_role();
 -- Check paid participants without making an AI reservation.
 permit:=public.webmail_reserve_classification(p_mailbox,p_recipient,NULL,p_authenticated_from);
 IF permit->'paidParticipant'='true' THEN RETURN permit; END IF;
 IF lower(btrim(p_authenticated_from)) ~ '^[^@[:space:]]+@[^@[:space:]]+$' THEN
  SELECT f.spam INTO shared_spam FROM mail.webmail_addresses a JOIN mail.webmail_settings s USING(organization)
  JOIN mail.webmail_domains d ON d.organization=a.organization AND d.domain=a.domain
  JOIN mail.webmail_spam_feedback f ON f.organization=s.organization AND f.fingerprint=p_spam_fingerprint
  WHERE a.address=lower(btrim(p_recipient)) AND a.mailbox=p_mailbox
   AND s.enabled AND s.receive AND d.receive AND s.spam_enabled AND f.expires_at>now();
  IF FOUND THEN RETURN CASE WHEN shared_spam THEN '{"allowed":false,"reuseSpam":true}'::jsonb
   ELSE '{"allowed":false}'::jsonb END; END IF;
 END IF;
 RETURN public.webmail_reserve_classification(p_mailbox,p_recipient,p_digest);
END $$;
REVOKE ALL ON FUNCTION public.webmail_reserve_classification(uuid,text,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.webmail_reserve_classification(uuid,text,text,text,text) TO service_role;
