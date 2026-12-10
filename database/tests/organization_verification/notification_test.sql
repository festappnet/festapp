-- Synthetic, transaction-local tenant; runner rolls back every fixture and RPC write.
CREATE FUNCTION pg_temp.legal_fixture() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE org bigint; other_org bigint; un bigint; spare bigint; manager uuid:=gen_random_uuid(); admin uuid:=gen_random_uuid(); outsider uuid:=gen_random_uuid(); editor uuid:=gen_random_uuid();
BEGIN
 INSERT INTO public.organizations(title,data) VALUES('Legal fixture','{"DEFAULT_URL":"https://example.invalid"}') RETURNING id INTO org;
 INSERT INTO public.organizations(title) VALUES('Other legal fixture') RETURNING id INTO other_org;
 INSERT INTO public.units(title,organization) VALUES('Legal fixture',org) RETURNING id INTO un;
 INSERT INTO public.units(title,organization) VALUES('Spare legal fixture',org) RETURNING id INTO spare;
 INSERT INTO auth.users(id,email) VALUES(manager,manager||'@example.invalid'),(admin,admin||'@example.invalid'),(outsider,outsider||'@example.invalid'),(editor,editor||'@example.invalid');
 INSERT INTO public.user_info(id,organization) VALUES(manager,org),(admin,org),(outsider,other_org),(editor,org);
 UPDATE public.user_info SET email_readonly=id||'@example.invalid' WHERE id IN (manager,admin,outsider,editor);
 INSERT INTO public.unit_users(unit,"user",is_manager,is_editor) VALUES(un,manager,true,true),(spare,manager,true,true),(un,editor,false,true);
 INSERT INTO public.organization_users(organization,"user",is_admin) VALUES(org,admin,true),(other_org,outsider,true);
 PERFORM set_config('request.jwt.claim.sub',manager::text,true);
 RETURN jsonb_build_object('organization',org,'otherOrganization',other_org,'unit',un,'spare',spare,'manager',manager,'admin',admin,'outsider',outsider,'editor',editor);
END $$;
CREATE FUNCTION pg_temp.legal_data() RETURNS jsonb LANGUAGE sql AS $$
 SELECT '{"legalName":"  Kulturní spolek  ","countryCode":"cz","registrationNumber":"27074358","address":{"street":"Dlouhá 1","city":"Praha","postalCode":"11000"},"contactEmail":"PUBLIC@example.invalid","website":"https://example.invalid"}'::jsonb;
$$;
DO $$
DECLARE x jsonb:=pg_temp.legal_fixture(); un bigint:=(x->>'unit')::bigint; org bigint:=(x->>'organization')::bigint; r jsonb; m public.email_messages;
BEGIN
 UPDATE public.organizations SET data=coalesce(data,'{}')||'{"DEFAULT_URL":"https://example.invalid"}' WHERE id=org;
 PERFORM public.save_unit_legal_profile(un,0,pg_temp.legal_data());
 PERFORM public.submit_unit_verification(un,1);
 PERFORM assert_eq((SELECT count(*) FROM public.email_messages WHERE organization=org AND unit=un AND code='UNIT_VERIFICATION_REQUEST'),1::bigint,'submission must notify the tenant owner');
 SELECT * INTO m FROM public.email_messages WHERE organization=org AND unit=un AND code='UNIT_VERIFICATION_REQUEST';
 PERFORM assert_eq(m.recipient,public.get_user_delivery_email((x->>'admin')::uuid),'only tenant administrator receives request');
 PERFORM assert_eq(m.recipient_user,(x->>'admin')::uuid,'recipient identity retained');
 PERFORM assert_eq(m.data->>'review_url','https://example.invalid/organizationEdit/'||org,'link opens platform review queue');
 PERFORM assert_eq(m.tracking_policy,'disabled'::text,'private admin request has no tracking');
 PERFORM public.enqueue_unit_verification_request(un);
 PERFORM public.submit_unit_verification(un,2);
 PERFORM assert_eq((SELECT count(*) FROM public.email_messages WHERE organization=org AND code='UNIT_VERIFICATION_REQUEST'),1::bigint,'retry does not duplicate notice');
 PERFORM assert_false(has_function_privilege('authenticated','public.enqueue_unit_verification_request(bigint)','EXECUTE'),'applicants cannot invoke internal producer');
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM assert_true(public.email_intent_valid(m),'pending request for active admin is deliverable');
 UPDATE public.organization_users SET is_admin=false WHERE organization=org AND "user"=(x->>'admin')::uuid;
 PERFORM assert_false(public.email_intent_valid(m),'removed administrator cannot receive private request');
 UPDATE public.organization_users SET is_admin=true WHERE organization=org AND "user"=(x->>'admin')::uuid;
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 PERFORM public.save_unit_legal_profile(un,2,pg_temp.legal_data()||'{"legalName":"Changed after submission"}');
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM assert_false(public.email_intent_valid(m),'superseded request is not delivered');
END $$;

DO $$
DECLARE
 x jsonb:=pg_temp.legal_fixture();
 un bigint:=(x->>'unit')::bigint;
 org bigint:=(x->>'organization')::bigint;
 applicant uuid:=(x->>'manager')::uuid;
 reviewer uuid:=(x->>'admin')::uuid;
 another_admin uuid:=(x->>'editor')::uuid;
 sent_to_applicant public.email_messages;
 sent_to_reviewer public.email_messages;
BEGIN
 UPDATE public.organizations SET data=data||'{"UNIT_VERIFICATION_APPROVAL_EMAIL":true}' WHERE id=org;
 INSERT INTO public.organization_users(organization,"user",is_admin) VALUES(org,another_admin,true);
 PERFORM public.save_unit_legal_profile(un,0,pg_temp.legal_data());
 PERFORM public.submit_unit_verification(un,1);
 PERFORM set_config('request.jwt.claim.sub',reviewer::text,true);
 PERFORM assert_eq(public.review_unit_verification(un,2,'approve',NULL,'PRIVATE NOTE','PRIVATE SOURCE')->>'code','200'::text,'review approved');
 PERFORM assert_eq(public.review_unit_verification(un,2,'approve',NULL,NULL,'source')->>'code','409'::text,'stale review retry conflicts');
 PERFORM assert_eq((SELECT array_agg(recipient_user ORDER BY recipient_user) FROM public.email_messages
  WHERE unit=un AND code='UNIT_VERIFICATION_APPROVED'),
  ARRAY(SELECT unnest(ARRAY[applicant,reviewer]) ORDER BY 1),'only applicant and approving admin get one email each');
 SELECT * INTO STRICT sent_to_applicant FROM public.email_messages
  WHERE unit=un AND code='UNIT_VERIFICATION_APPROVED' AND recipient_user=applicant;
 SELECT * INTO STRICT sent_to_reviewer FROM public.email_messages
  WHERE unit=un AND code='UNIT_VERIFICATION_APPROVED' AND recipient_user=reviewer;
 PERFORM assert_eq(sent_to_applicant.recipient,public.get_user_delivery_email(applicant),'deliver to the submitting account');
 PERFORM assert_eq(sent_to_reviewer.recipient,public.get_user_delivery_email(reviewer),'deliver to the reviewing account');
 PERFORM assert_eq(sent_to_applicant.source_version,3::bigint,'confirmation tied to the approved revision');
 PERFORM assert_eq(sent_to_applicant.tracking_policy,'disabled'::text,'approval confirmation has no tracking');
 PERFORM assert_eq(sent_to_reviewer.tracking_policy,'disabled'::text,'reviewer confirmation has no tracking');
 PERFORM assert_false(sent_to_applicant.data::text LIKE '%PRIVATE%','approval never includes internal evidence or notes');
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM assert_true(public.email_intent_valid(sent_to_applicant),'approval for the applicant is deliverable');
 PERFORM assert_true(public.email_intent_valid(sent_to_reviewer),'approval for the approving admin is deliverable');
 UPDATE public.organizations SET data=data-'UNIT_VERIFICATION_APPROVAL_EMAIL' WHERE id=org;
 PERFORM assert_false(public.email_intent_valid(sent_to_applicant),'disabling tenant notifications also disables queued confirmations');
 UPDATE public.organizations SET data=data||'{"UNIT_VERIFICATION_APPROVAL_EMAIL":true}' WHERE id=org;
 UPDATE public.organization_users SET is_admin=false WHERE organization=org AND "user"=reviewer;
 PERFORM assert_false(public.email_intent_valid(sent_to_reviewer),'removed admin cannot receive approval email');
 UPDATE public.organization_users SET is_admin=true WHERE organization=org AND "user"=reviewer;
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 PERFORM public.review_unit_verification(un,3,'revoke','Approval withdrawn');
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM assert_false(public.email_intent_valid(sent_to_applicant),'revoked approval is not deliverable');
 PERFORM assert_false(public.email_intent_valid(sent_to_reviewer),'revoked approval is not deliverable to reviewer');
END $$;

DO $$
DECLARE x jsonb:=pg_temp.legal_fixture(); un bigint:=(x->>'unit')::bigint; org bigint:=(x->>'organization')::bigint;
BEGIN
 UPDATE public.organizations SET data=data||'{"UNIT_VERIFICATION_APPROVAL_EMAIL":true}' WHERE id=org;
 INSERT INTO public.organization_users(organization,"user",is_admin) VALUES(org,(x->>'manager')::uuid,true);
 PERFORM public.save_unit_legal_profile(un,0,pg_temp.legal_data());
 PERFORM public.submit_unit_verification(un,1);
 PERFORM public.review_unit_verification(un,2,'approve',NULL,NULL,'source');
 PERFORM assert_eq((SELECT count(*) FROM public.email_messages WHERE unit=un AND code='UNIT_VERIFICATION_APPROVED'),
  1::bigint,'an applicant who approves their own request receives one email');
END $$;

DO $$
DECLARE x jsonb:=pg_temp.legal_fixture(); un bigint:=(x->>'unit')::bigint;
BEGIN
 PERFORM public.save_unit_legal_profile(un,0,pg_temp.legal_data());
 PERFORM public.submit_unit_verification(un,1);
 PERFORM set_config('request.jwt.claim.sub',x->>'admin',true);
 PERFORM assert_eq(public.review_unit_verification(un,2,'approve',NULL,NULL,'source')->>'code','200'::text,
  'non-opted-in tenant can still approve');
 PERFORM assert_eq((SELECT count(*) FROM public.email_messages WHERE unit=un AND code='UNIT_VERIFICATION_APPROVED'),
  0::bigint,'tenant without opt-in never queues approval emails');
END $$;
