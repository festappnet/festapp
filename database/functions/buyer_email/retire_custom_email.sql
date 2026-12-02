DROP FUNCTION public.enqueue_custom_email_for_actor_v1(uuid,text,jsonb,text,jsonb,text,text,text,timestamptz);
DROP FUNCTION public.can_send_custom_email(bigint);
DROP FUNCTION public.can_send_custom_email_as_actor_internal_v1(uuid,bigint);
DROP FUNCTION public.custom_email_send_rule(boolean,boolean);
