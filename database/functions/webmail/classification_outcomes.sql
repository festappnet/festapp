ALTER TABLE billing.webmail_ai_attempts
 DROP CONSTRAINT webmail_ai_attempts_outcome_check,
 ADD CONSTRAINT webmail_ai_attempts_outcome_check CHECK(outcome IN ('keep','suspicious','spam','error'));
