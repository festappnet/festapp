BEGIN;
DO $$
DECLARE org bigint; other_org bigint; usr uuid; reset uuid:=gen_random_uuid(); result jsonb; original text;
BEGIN
 INSERT INTO public.organizations(title) VALUES('Password reset retry validation fixture') RETURNING id INTO org;
 INSERT INTO public.organizations(title) VALUES('Other password reset fixture') RETURNING id INTO other_org;
 usr:=public.create_user_in_organization_with_data_pure(org,'retry@example.invalid','original-password','{}'::jsonb);
 SELECT encrypted_password INTO original FROM auth.users WHERE id=usr;
 INSERT INTO public.user_reset_token(token,"user") VALUES(reset,usr);
 SET LOCAL ROLE anon;
 IF public.check_password_reset_token_v1(reset, org) IS DISTINCT FROM true
    OR public.check_password_reset_token_v1(reset, other_org) IS DISTINCT FROM false
    OR public.check_password_reset_token_v1(gen_random_uuid(), org) IS DISTINCT FROM false THEN
  RAISE EXCEPTION 'Reset preflight did not distinguish valid, foreign and missing tokens';
 END IF;
 result:=public.set_user_password_token(reset,'valid-replacement-password',other_org);
 IF (result->>'code')::int<>403 THEN RAISE EXCEPTION 'Foreign organization accepted reset token'; END IF;
 RESET ROLE;
 IF NOT EXISTS(SELECT 1 FROM public.user_reset_token WHERE token=reset) THEN
  RAISE EXCEPTION 'Token check or wrong-organization attempt consumed the token';
 END IF;
 UPDATE public.user_reset_token SET created_at=now()-interval '31 minutes' WHERE token=reset;
 IF public.check_password_reset_token_v1(reset,org) IS DISTINCT FROM false THEN
  RAISE EXCEPTION 'Expired reset link was reported valid';
 END IF;
 result:=public.set_user_password_token(reset,'valid-replacement-password',org);
 IF (result->>'code')::int<>403 THEN RAISE EXCEPTION 'Expired reset link changed password'; END IF;
 UPDATE public.user_reset_token SET created_at=now() WHERE token=reset;

 FOREACH result IN ARRAY ARRAY[public.set_user_password_token(reset,'1234567'),public.set_user_password_token(reset,NULL)] LOOP
  IF (result->>'code')::int<>400 THEN RAISE EXCEPTION 'Weak/null password must return 400'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.user_reset_token WHERE token=reset) THEN RAISE EXCEPTION 'Invalid password consumed a valid reset token'; END IF;
  IF (SELECT encrypted_password FROM auth.users WHERE id=usr) IS DISTINCT FROM original THEN RAISE EXCEPTION 'Invalid password changed credentials'; END IF;
 END LOOP;
 result:=public.set_user_password_token(reset,'valid-replacement-password',org);
 IF (result->>'code')::int<>200 THEN RAISE EXCEPTION 'Corrected password could not use the preserved token'; END IF;
 IF EXISTS(SELECT 1 FROM public.user_reset_token WHERE token=reset) THEN RAISE EXCEPTION 'Successful reset did not consume token'; END IF;
 IF public.check_password_reset_token_v1(reset,org) IS DISTINCT FROM false THEN
  RAISE EXCEPTION 'Spent token passed read-only check';
 END IF;
 result:=public.set_user_password_token(reset,'another-valid-password');
 IF (result->>'code')::int<>403 THEN RAISE EXCEPTION 'Reset token could be reused after success'; END IF;
END $$;
ROLLBACK;
