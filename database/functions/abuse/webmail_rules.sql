-- Correspondence has its own recipient budget at enqueue and at actual dispatch.
INSERT INTO public.abuse_policy_rules(rule_key,budget_key,scope_kind,kind,window_seconds,bucket_seconds,base_limit,hard_cap) VALUES
 ('email.webmail.recipient.burst','email.webmail','recipient','rolling',60,60,30,60),
 ('email.webmail.recipient.day','email.webmail','recipient','rolling',86400,3600,200,400),
 ('email.send.webmail.recipient.burst','email.send.webmail','recipient','rolling',60,60,30,60),
 ('email.send.webmail.recipient.day','email.send.webmail','recipient','rolling',86400,3600,200,400);
