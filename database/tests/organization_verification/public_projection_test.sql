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
DECLARE x jsonb:=pg_temp.legal_fixture(); un bigint:=(x->>'unit')::bigint; oc bigint; f bigint; oid bigint; newsletter_order bigint; choice jsonb; offer uuid; r jsonb; identity jsonb; token text:=repeat('e',64); link text:=gen_random_uuid()::text; keys text[];
BEGIN
 INSERT INTO public.occasions(title,unit,organization,link,start_time,end_time,features) VALUES('Legal public',un,(x->>'organization')::bigint,gen_random_uuid()::text,now(),now()+interval '1 day','[]') RETURNING id INTO oc;
 INSERT INTO public.forms(occasion,link,is_open) VALUES(oc,link,true) RETURNING id INTO f;
 PERFORM public.reserve_public_link_internal('form',f,link,true);
 PERFORM assert_true(public.get_verified_unit_identity_internal(un) IS NULL,'missing profile is private');
 BEGIN
   PERFORM public.apply_occasion_settings_intent_internal_v1(oc,
    '{"feature_changes":[{"code":"newsletter_collection","is_enabled":true}]}');
   RAISE EXCEPTION 'unverified organizer enabled newsletter signup';
 EXCEPTION WHEN SQLSTATE 'PT403' THEN
   IF SQLERRM<>'newsletter_organizer_verification_required' THEN RAISE; END IF;
 END;
 PERFORM public.save_unit_legal_profile(un,0,pg_temp.legal_data());
 PERFORM assert_true(public.get_verified_unit_identity_internal(un) IS NULL,'draft is private');
 PERFORM public.submit_unit_verification(un,1);
 PERFORM assert_true(public.get_verified_unit_identity_internal(un) IS NULL,'pending is private');
 PERFORM set_config('request.jwt.claim.sub',x->>'admin',true);
 PERFORM public.review_unit_verification(un,2,'approve',NULL,'SECRET-NOTE','SECRET-SOURCE');
 identity:=public.get_verified_unit_identity_internal(un);
 SELECT array_agg(key ORDER BY key) INTO keys FROM jsonb_object_keys(identity) key;
 PERFORM assert_eq(keys,ARRAY['address','contactEmail','countryCode','legalName','registrationNumber','revision','unitId','verifiedAt','website']::text[],'exact public whitelist with omitted empty optionals');
 PERFORM set_config('request.jwt.claim.sub','',true);
 r:=public.get_form_by_link(link)::jsonb;
 PERFORM assert_eq(r->>'code','200'::text,'open form succeeds');
 PERFORM assert_eq(r#>'{data,organizationIdentity}',identity,'open form identity');
 PERFORM assert_false(r::text LIKE '%SECRET-%','no private review leakage');
 UPDATE public.forms SET data=public.apply_form_settings_internal(data,
   '{"newsletter":{"enabled":true,"privacy_url":"https://example.invalid/privacy"}}') WHERE id=f;
 INSERT INTO eshop.orders(id,occasion,form,order_symbol,order_sequence,state,price,data)
 VALUES(nextval('eshop.orders_id_seq'),oc,f,'1A2C3E4F6G',2,'ordered',0,'{"email":"buyer@example.invalid"}')
 RETURNING id INTO newsletter_order;
 choice:=jsonb_build_object('version',1,'unitId',un,'organizerRevision',identity->'revision',
   'privacyUrl','https://example.invalid/privacy','locale','cs');
 PERFORM assert_false(public.get_effective_form_data(f)?'newsletter','event-level default hides signup on the public form');
 PERFORM public.capture_form_newsletter_consent_internal(newsletter_order,choice);
 PERFORM assert_false(EXISTS(SELECT FROM public.form_newsletter_consents WHERE order_id=newsletter_order),
   'event-level flag blocks a stale or fabricated opt-in');
 UPDATE public.occasions SET features=public.apply_occasion_settings_intent_internal_v1(oc,
   '{"feature_changes":[{"code":"newsletter_collection","is_enabled":true}]}')->'features' WHERE id=oc;
 PERFORM assert_true(public.get_effective_form_data(f)?'newsletter','public form projects signup after activation');
 PERFORM public.capture_form_newsletter_consent_internal(newsletter_order,NULL);
 PERFORM public.capture_form_newsletter_consent_internal(newsletter_order,choice||'{"privacyUrl":"https://old.example.invalid/"}');
 PERFORM assert_false(EXISTS(SELECT FROM public.form_newsletter_consents WHERE order_id=newsletter_order),
   'missing or stale consent creates no contact');
 PERFORM public.capture_form_newsletter_consent_internal(newsletter_order,choice);
 PERFORM public.capture_form_newsletter_consent_internal(newsletter_order,choice);
 PERFORM assert_eq((SELECT count(*) FROM public.form_newsletter_consents WHERE order_id=newsletter_order),
   1::bigint,'accepted choice is recorded once');
 PERFORM set_config('request.jwt.claim.sub',x->>'outsider',true);
 BEGIN
   PERFORM public.get_form_newsletter_contacts(f);
   RAISE EXCEPTION 'newsletter export exposed an unrelated form';
 EXCEPTION WHEN insufficient_privilege THEN NULL;
 END;
 INSERT INTO public.occasion_users(occasion,"user",is_editor) VALUES(oc,(x->>'editor')::uuid,true);
 PERFORM set_config('request.jwt.claim.sub',x->>'editor',true);
 PERFORM assert_eq(public.get_form_newsletter_contacts(f)#>>'{0,email}','buyer@example.invalid'::text,
   'authorized organizer can export the original buyer contact');
 -- Exercise the production command, immutable preview, sender restrictions and withdrawal.
 DECLARE
   actor uuid:=(x->>'manager')::uuid; campaign uuid:=gen_random_uuid(); request_id uuid:=gen_random_uuid();
   result jsonb; argument jsonb; queued public.email_messages; recipient_id uuid; token_text text;
   sender_id uuid; alternate uuid; draft_id uuid:=gen_random_uuid(); excluded text[]; challenge text; lease uuid:=gen_random_uuid(); order_message uuid;
 BEGIN
   INSERT INTO public.occasion_users(occasion,"user",is_editor_order_view) VALUES(oc,actor,true);
   PERFORM set_config('festapp.email_wake','scheduled',true);
   UPDATE public.email_capacity SET paused=false,quota_at=clock_timestamp(),daily_quota=50000,max_rate=14,
    provider_sent_24h=0,shared_account=true,allocated_daily=10000,allocated_rate=2,circuit_until=NULL,rate_factor=1;
   INSERT INTO public.newsletter_delivery_activation(organization,default_from,max_recipients,max_daily)
   VALUES((x->>'organization')::bigint,'news@news.example.invalid',5,10);
   PERFORM set_config('request.jwt.claim.sub',x->>'outsider',true);
   PERFORM assert_false(EXISTS(SELECT FROM public.get_newsletter_campaign_occasions(un,NULL)),
     'an unrelated actor cannot discover a unit newsletter event');
   BEGIN
     PERFORM public.manage_organizer_email_senders(un,'list');
     RAISE EXCEPTION 'cross-tenant sender settings access';
   EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
   END;
   PERFORM set_config('request.jwt.claim.sub',actor::text,true);
   PERFORM assert_eq((SELECT array_agg(id) FROM public.get_newsletter_campaign_occasions(un,NULL)),
     ARRAY[oc],'unit navigation lists only enabled authorized events');
   PERFORM assert_false(EXISTS(SELECT FROM public.get_newsletter_campaign_occasions(NULL,NULL)),
     'unscoped discovery is closed');
   PERFORM assert_false(EXISTS(SELECT FROM public.get_newsletter_campaign_occasions((x->>'spare')::bigint,oc)),
     'mismatched unit and occasion fail closed');
   PERFORM assert_true(EXISTS(SELECT FROM public.get_newsletter_campaign_occasions(NULL,oc) WHERE id=oc),
     'selected event navigation uses the same authority');
   PERFORM assert_true(has_function_privilege('authenticated','public.get_newsletter_campaign_occasions(bigint,bigint)','execute')
     AND NOT has_function_privilege('anon','public.get_newsletter_campaign_occasions(bigint,bigint)','execute')
     AND NOT has_function_privilege('service_role','public.get_newsletter_campaign_occasions(bigint,bigint)','execute'),
     'only authenticated clients have access to scoped navigation');
   result:=public.manage_organizer_email_senders(un,'request','{"address":"info@example.invalid"}')#>'{senders,0}';
   PERFORM assert_eq(result->>'verified','false'::text,'custom sender starts unverified');
   PERFORM assert_eq(result->>'dnsName','_festapp-newsletter.example.invalid'::text,'domain proof uses the sender domain');
   sender_id:=(result->>'id')::uuid; challenge:=result->>'dnsValue';
   BEGIN
     PERFORM public.manage_organizer_email_senders(un,'order_default',jsonb_build_object('senderId',sender_id));
     RAISE EXCEPTION 'unverified sender was set for order mail';
   EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
   END;
   PERFORM set_config('request.jwt.claim.role','service_role',true);
   PERFORM assert_eq(public.newsletter_unit_command(actor,un,'list','{}')->'compositionTargets','[]'::jsonb,
     'disabled organization has no public target catalog');
   UPDATE public.organizations SET data=data||'{"EMAIL_COMPOSITION_ENABLED":true}'::jsonb
    WHERE id=(x->>'organization')::bigint;
   PERFORM assert_eq(public.newsletter_unit_command(actor,un,'list','{}')->'compositionKinds',
     '["invitation","information"]'::jsonb,'newsletter catalog is scoped separately from notices');
   DECLARE
    unsaved uuid:=gen_random_uuid(); live jsonb;
   BEGIN
    live:=public.newsletter_unit_command(actor,un,'renderDraft',
      jsonb_build_object('campaignId',unsaved,'compositionKind','invitation','formIds',jsonb_build_array(f)));
    PERFORM assert_true(live#>>'{context,from}' IS NOT NULL AND NOT live?'recipientList'
      AND NOT live?'previewKey','live rendering only offers the verified presentation context');
    PERFORM assert_false(EXISTS(SELECT FROM public.newsletter_campaigns WHERE id=unsaved),
      'live rendering does not save the campaign');
    BEGIN
     PERFORM public.newsletter_unit_command((x->>'outsider')::uuid,un,'renderDraft',
      jsonb_build_object('campaignId',unsaved));
     RAISE EXCEPTION 'cross-tenant live newsletter preview accepted';
    EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
    END;
   END;
   PERFORM public.check_newsletter_composition_internal(actor,un,(x->>'organization')::bigint,NULL,
    jsonb_build_object('occasionId',oc,'kind','invitation','url','https://example.invalid/form/'||link));
   PERFORM public.check_newsletter_composition_internal(actor,un,(x->>'organization')::bigint,NULL,
    jsonb_build_object('occasionId',oc,'kind','information','url',NULL));
   PERFORM assert_true(EXISTS(SELECT FROM public.email_composition_targets_internal(
    actor,un,(x->>'organization')::bigint,oc) t
    WHERE t.kind='invitation' AND t.url='https://example.invalid/form/'||link),
    'destination is the canonical open form in the same Unit');
   PERFORM assert_false(EXISTS(SELECT FROM public.email_composition_targets_internal(
    (x->>'outsider')::uuid,un,(x->>'organization')::bigint,oc)),
    'destination catalog requires independent event access');
   PERFORM assert_false(EXISTS(SELECT FROM public.email_composition_targets_internal(
    actor,(x->>'spare')::bigint,(x->>'organization')::bigint,oc)),
    'another managed Unit does not grant access to this destination');
   UPDATE public.forms SET is_open=false WHERE id=f;
   PERFORM assert_false(EXISTS(SELECT FROM public.email_composition_targets_internal(
    actor,un,(x->>'organization')::bigint,oc) t WHERE t.kind='invitation'),
    'closing the destination withdraws the invitation action');
   UPDATE public.forms SET is_open=true WHERE id=f;
   BEGIN
    PERFORM public.check_newsletter_composition_internal(actor,un,(x->>'organization')::bigint,oc,jsonb_build_object(
      'occasionId',oc,'kind','invitation','url','https://foreign.invalid/form/'||link));
    RAISE EXCEPTION 'unrelated destination accepted';
   EXCEPTION WHEN SQLSTATE 'PT400' THEN
    IF SQLERRM<>'newsletter_invalid_target' THEN RAISE; END IF;
   END;
   -- Isolate queue reservations from the rolling-capacity checks below.
   DECLARE
    external_campaign uuid:=gen_random_uuid(); snapshot jsonb; contact_id uuid; evidence jsonb; correction jsonb;
    result jsonb; exported jsonb; argument jsonb; queued public.email_messages; recipient_id uuid;
    batch jsonb:='{"consentConfirmed":true,"contacts":[
      {"email":"buyer@example.invalid","source":"Subscription register","consentedAt":"2020-03-01T10:00:00Z"},
      {"email":"outside@example.invalid","firstName":"  Anna ","lastName":" Nováková ","source":"Signed list","consentedAt":"2020-04-02T09:00:00Z"},
      {"email":"OUTSIDE@example.invalid","source":"Duplicate","consentedAt":"2020-04-02T09:00:00Z"}
    ]}';
   BEGIN
    PERFORM assert_false(has_table_privilege('authenticated','public.newsletter_external_contacts','SELECT')
      OR has_table_privilege('service_role','public.newsletter_external_contacts','INSERT'),
      'external contacts are private to the checked command');
    BEGIN
     PERFORM public.newsletter_command((x->>'editor')::uuid,oc,'contacts','{}');
     RAISE EXCEPTION 'event editor accessed the organizer list';
    EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
    END;
    BEGIN
     PERFORM public.newsletter_command((x->>'editor')::uuid,oc,'exportContacts','{}');
     RAISE EXCEPTION 'event editor exported the organizer list';
    EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
    END;
    BEGIN
     PERFORM public.newsletter_command(actor,oc,'importContacts',batch-'consentConfirmed');
     RAISE EXCEPTION 'unconfirmed import';
    EXCEPTION WHEN SQLSTATE 'PT400' THEN NULL;
    END;
    BEGIN
     PERFORM public.newsletter_command(actor,oc,'importContacts',
       jsonb_set(batch,'{contacts,1,consentedAt}','"2999-01-01T00:00:00Z"'));
     RAISE EXCEPTION 'future consent accepted';
    EXCEPTION WHEN SQLSTATE 'PT400' THEN NULL;
    END;
    BEGIN
     PERFORM public.newsletter_command(actor,oc,'importContacts',
       jsonb_set(batch,'{contacts,1,firstName}',to_jsonb(E'Anna\nMarie'::text)));
     RAISE EXCEPTION 'imported a control character';
    EXCEPTION WHEN SQLSTATE 'PT400' THEN NULL;
    END;
    PERFORM assert_eq(public.newsletter_command(actor,oc,'list','{}')->>'externalCount','0'::text,
      'invalid batch rolls back all rows');
    PERFORM assert_eq(public.newsletter_command(actor,oc,'importContacts',batch),
      '{"added":2,"skipped":1}'::jsonb,'deduplicated import');
    exported:=public.newsletter_command(actor,oc,'exportContacts','{}');
    PERFORM assert_eq(jsonb_array_length(exported->'contacts'),2,'export contains all active contacts');
    PERFORM assert_true(EXISTS(SELECT FROM jsonb_array_elements(exported->'contacts') c
      WHERE c->>'email'='outside@example.invalid' AND c->>'firstName'='Anna'
       AND c->>'lastName'='Nováková' AND c->>'source'='Signed list'
       AND (c->>'consentedAt')::timestamptz='2020-04-02T09:00:00Z'::timestamptz),
      'export includes the consent record and optional names');
    PERFORM assert_eq(jsonb_array_length(public.newsletter_command(actor,oc,'exportContacts',
      jsonb_build_object('afterId',exported#>'{contacts,0,id}','asOf',exported->'asOf'))->'contacts'),
      1,'continue export after a contact exactly once');
    result:=public.newsletter_command(actor,oc,'contacts','{"search":"OUTSIDE","offset":0}');
    PERFORM assert_eq(result->>'total','1'::text,'search and count are scoped');
    PERFORM assert_eq(result#>>'{contacts,0,source}','Signed list'::text,'duplicate cannot overwrite evidence');
    contact_id:=(result#>>'{contacts,0,id}')::uuid;
    PERFORM assert_true(result#>>'{contacts,0,firstName}'='Anna' AND result#>>'{contacts,0,lastName}'='Nováková',
      'contact names are trimmed and retained on duplicate import');
    PERFORM assert_eq(public.newsletter_command(actor,oc,'contacts','{"search":"Nováková Anna"}')->>'total',
      '1'::text,'contacts can be found by surname followed by given name');
    PERFORM assert_eq(public.newsletter_command(actor,oc,'contacts','{"search":"Anna Nováková"}')->>'total',
      '1'::text,'contacts can be found by given name followed by surname');
    SELECT to_jsonb(e)-'first_name'-'last_name' INTO STRICT evidence
     FROM public.newsletter_external_contacts e WHERE e.id=contact_id;
    correction:=jsonb_build_object('contactId',contact_id,'firstName','Alena','lastName',NULL);
    DECLARE staged jsonb; buyer_id uuid;
    BEGIN
     SELECT id INTO STRICT buyer_id FROM public.newsletter_external_contacts WHERE unit_id=un AND email='buyer@example.invalid';
     staged:=jsonb_build_object('organizerRevision',exported->'organizerRevision','consentConfirmed',true,
       'contacts',jsonb_build_array(batch#>'{contacts,0}',(batch#>'{contacts,0}')||'{"email":"changed@example.invalid"}'),
       'updates',jsonb_build_array(correction||jsonb_build_object('previousFirstName',result#>'{contacts,0,firstName}',
         'previousLastName',result#>'{contacts,0,lastName}')),'removals',jsonb_build_array(buyer_id));
     BEGIN
      PERFORM public.newsletter_command((x->>'editor')::uuid,oc,'saveContacts',staged);
      RAISE EXCEPTION 'event editor committed organizer contact changes';
     EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
     END;
     BEGIN
      PERFORM public.newsletter_command(actor,oc,'saveContacts',staged||'{"consentConfirmed":false}');
      RAISE EXCEPTION 'saved contacts without consent';
     EXCEPTION WHEN SQLSTATE 'PT400' THEN NULL;
     END;
     BEGIN
      PERFORM public.newsletter_command(actor,oc,'saveContacts',staged||'{"organizerRevision":-1}');
      RAISE EXCEPTION 'saved contacts against a different organizer revision';
     EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL;
     END;
     BEGIN
      PERFORM public.newsletter_command(actor,oc,'exportContacts','{"organizerRevision":-1}');
      RAISE EXCEPTION 'continued reading a different organizer revision';
     EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL;
     END;
     BEGIN
      PERFORM public.newsletter_command(actor,oc,'saveContacts',jsonb_set(staged,'{updates,0,previousLastName}','null'));
      RAISE EXCEPTION 'overwrote a concurrent name change';
     EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL;
     END;
     BEGIN
      PERFORM public.newsletter_command(actor,oc,'saveContacts',jsonb_set(staged,'{contacts,1,source}','""'));
      RAISE EXCEPTION 'saved invalid evidence';
     EXCEPTION WHEN SQLSTATE 'PT400' THEN NULL;
     END;
     PERFORM assert_eq(public.newsletter_command(actor,oc,'exportContacts','{}')->'contacts',exported->'contacts',
       'invalid import also rolls back staged withdrawals and name changes');
     PERFORM assert_eq(public.newsletter_command(actor,oc,'saveContacts',staged),
       '{"added":1,"skipped":1,"updated":1,"removed":1}'::jsonb,'withdrawal wins over a simultaneous reimport');
     PERFORM assert_true(EXISTS(SELECT FROM public.newsletter_external_contacts e WHERE e.id=contact_id
       AND first_name=correction->>'firstName' AND last_name IS NULL AND to_jsonb(e)-'first_name'-'last_name'=evidence),
       'staged edit retains the original consent evidence');
     PERFORM assert_eq(public.newsletter_command(actor,oc,'saveContacts',staged),
       '{"added":0,"skipped":2,"updated":1,"removed":0}'::jsonb,'retry retains suppression and avoids duplicate imports');
     RAISE SQLSTATE 'ZX002';
    EXCEPTION WHEN SQLSTATE 'ZX002' THEN NULL;
    END;
    BEGIN
     PERFORM public.newsletter_command((x->>'editor')::uuid,oc,'updateContactNames',correction);
     RAISE EXCEPTION 'editor corrected external names without manager authority';
    EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
    END;
    BEGIN
     PERFORM public.newsletter_command(actor,oc,'updateContactNames',correction||jsonb_build_object('lastName',repeat('X',101)));
     RAISE EXCEPTION 'oversize name accepted';
    EXCEPTION WHEN SQLSTATE 'PT400' THEN NULL;
    END;
    PERFORM assert_eq(public.newsletter_command(actor,oc,'updateContactNames',
      correction||jsonb_build_object('contactId',gen_random_uuid())),'{"updated":false}'::jsonb,
      'unknown contact cannot be updated');
    result:=public.newsletter_command(actor,oc,'importContacts',jsonb_build_object(
      'consentConfirmed',true,'contacts',jsonb_build_array(jsonb_build_object(
       'email','outside@example.invalid','source','Duplicate mailing consent','consentedAt','2020-04-02T09:00:00Z',
       'activityConsentedAt','2020-05-01T10:00:00Z','activityConsentSource','Separate confirmation','activityConsentVersion',1))));
    PERFORM assert_eq(result->>'activityUpdated','1'::text,'a later opt-in enriches existing contact evidence');
    PERFORM assert_true(EXISTS(SELECT FROM public.newsletter_external_contacts WHERE id=contact_id
      AND source='Signed list' AND activity_consent_source='Separate confirmation'),
      'tracking import preserves original newsletter evidence');
    SELECT to_jsonb(e)-'first_name'-'last_name' INTO STRICT evidence
     FROM public.newsletter_external_contacts e WHERE e.id=contact_id;
    argument:=jsonb_build_object('campaignId',external_campaign,'revision',0,'title','External subscribers',
      'formIds',jsonb_build_array(f),'includeExternal',true,'contentHash',repeat('c',64),'content','{}'::jsonb);
    PERFORM public.newsletter_command(actor,oc,'save',argument);
    result:=public.newsletter_command(actor,oc,'preview',argument||'{"revision":1}');
    PERFORM assert_eq(result->'recipientList','["buyer@example.invalid","outside@example.invalid"]'::jsonb,
      'mixed sources are deduplicated and sorted');
    PERFORM assert_eq(result->'recipientNames','[null,"Anna Nováková"]'::jsonb,
      'optional preview names align with the sorted addresses');
    result:=public.newsletter_command(actor,oc,'save',(argument-'includeExternal')||'{"revision":1}');
    PERFORM assert_eq(result->'includeExternal','true'::jsonb,'legacy edits preserve the external source');
    result:=public.newsletter_command(actor,oc,'save',argument||'{"revision":2,"includeExternal":false}');
    PERFORM assert_eq(result->'includeExternal','false'::jsonb,'explicit deselection removes the external source');
    argument:=argument||'{"revision":3,"formIds":[]}';
    PERFORM public.newsletter_command(actor,oc,'save',argument);
    argument:=jsonb_build_object('campaignId',external_campaign,'revision',4);
    result:=public.newsletter_command(actor,oc,'preview',argument);
    PERFORM assert_eq(result->>'count','2'::text,'external consent alone is sufficient');
    snapshot:=argument||jsonb_build_object('previewKey',result->'previewKey','requestId',gen_random_uuid(),
      'confirmedCount',1,'excludedRecipientMask','01');
    PERFORM assert_eq(public.newsletter_command(actor,oc,'updateContactNames',correction),'{"updated":true}'::jsonb,
      'manager corrects names without changing the approved audience');
    PERFORM assert_true((SELECT first_name='Alena' AND last_name IS NULL
      AND to_jsonb(e)-'first_name'-'last_name'=evidence FROM public.newsletter_external_contacts e WHERE e.id=contact_id),
      'clearing a surname preserves the consent evidence');
    UPDATE public.email_capacity SET paused=true;
    PERFORM public.newsletter_command(actor,oc,'confirm',snapshot);
    PERFORM assert_eq((SELECT count(*) FROM public.newsletter_recipients WHERE campaign_id=external_campaign
      AND order_id IS NULL AND external_id=contact_id AND message_id IS NULL),1::bigint,'deferred recipient binds external proof');
    UPDATE public.email_capacity SET paused=false;
    UPDATE public.newsletter_campaigns SET next_batch_at='-infinity' WHERE id=external_campaign;
    PERFORM public.recover_scheduled_emails();
    SELECT id INTO STRICT recipient_id FROM public.newsletter_recipients WHERE campaign_id=external_campaign;
    SELECT * INTO STRICT queued FROM public.email_messages WHERE dedupe_key=recipient_id::text AND message_kind='newsletter';
    PERFORM assert_true(public.try_lock_newsletter_intent_internal(queued) AND public.email_intent_valid(queued),
      'deferred external recipient passes the send fence');
    PERFORM assert_false(to_jsonb(queued)::text ~ 'Anna|Nováková|Alena'
      OR EXISTS(SELECT FROM public.newsletter_runs rr WHERE rr.campaign_id=external_campaign
        AND to_jsonb(rr)::text ~ 'Anna|Nováková|Alena'),'names stay outside the delivery queue and render context');
    argument:=jsonb_build_object('campaignId',gen_random_uuid(),'revision',0,'title','Second external campaign',
      'formIds','[]'::jsonb,'includeExternal',true,'contentHash',repeat('c',64),'content','{}'::jsonb);
    PERFORM public.newsletter_unit_command(actor,un,'save',argument);
    argument:=jsonb_build_object('campaignId',argument->'campaignId','revision',1);
    result:=public.newsletter_unit_command(actor,un,'preview',argument);
    PERFORM assert_eq(result->'recipientNames','[null,"Alena"]'::jsonb,'new previews see the corrected name');
    PERFORM public.withdraw_newsletter_consent(public.newsletter_token_internal(recipient_id));
    PERFORM assert_false(EXISTS(SELECT FROM public.newsletter_external_contacts WHERE id=contact_id),
      'signed withdrawal erases the external contact including names');
    BEGIN
     PERFORM public.newsletter_unit_command(actor,un,'confirm',argument||jsonb_build_object(
       'previewKey',result->'previewKey','requestId',gen_random_uuid(),'confirmedCount',1));
     RAISE EXCEPTION 'subscriber withdrawal did not invalidate the original preview';
    EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL;
    END;
    PERFORM assert_false(public.email_intent_valid(queued),'withdrawal blocks external delivery');
    result:=public.newsletter_command(actor,oc,'contacts','{}');
    PERFORM assert_eq(result->>'total','1'::text,'withdrawal removes the external address');
    PERFORM assert_eq(jsonb_array_length(public.newsletter_command(actor,oc,'exportContacts','{}')->'contacts'),
      1,'withdrawn contacts are excluded from CSV export');
    PERFORM assert_true(result#>'{contacts,0,firstName}'='null'::jsonb AND result#>'{contacts,0,lastName}'='null'::jsonb,
      'unnamed contacts remain supported');
    PERFORM public.newsletter_command(actor,oc,'updateContactNames',correction||jsonb_build_object('contactId',result#>'{contacts,0,id}'));
    PERFORM public.newsletter_command(actor,oc,'removeContact',jsonb_build_object('contactId',result#>'{contacts,0,id}'));
    PERFORM assert_false(EXISTS(SELECT FROM public.newsletter_external_contacts WHERE unit_id=un),
      'manager removal erases previously added names');
    PERFORM assert_eq(public.newsletter_command(actor,oc,'importContacts',batch),
      '{"added":0,"skipped":3}'::jsonb,'import cannot reverse removal or a signed unsubscribe');
    PERFORM set_config('request.jwt.claim.sub',x->>'editor',true);
    PERFORM assert_eq(public.get_form_newsletter_contacts(f),'[]'::jsonb,'removal also suppresses prior form consent');
    RAISE SQLSTATE 'ZX001';
   EXCEPTION WHEN SQLSTATE 'ZX001' THEN NULL;
   END;
   argument:=jsonb_build_object('campaignId',campaign,'revision',0,'title','Newsletter fixture',
     'formIds',jsonb_build_array(f),'senderId',result->'id','contentHash',repeat('c',64),'content','{}'::jsonb);
   BEGIN
     PERFORM public.newsletter_command(actor,oc,'save',argument);
     RAISE EXCEPTION 'unverified sender was selectable';
   EXCEPTION WHEN SQLSTATE 'PT400' THEN NULL;
   END;
   PERFORM assert_false(EXISTS(SELECT 1 FROM public.claim_organizer_sender_dns_checks() due WHERE due.id=sender_id),
     'automatic DNS checks require staged DKIM records');
   PERFORM assert_true(public.stage_organizer_email_sender_dkim(sender_id,challenge,
      (SELECT jsonb_agg(jsonb_build_object(
        'name',repeat(prefix,24)||'._domainkey.example.invalid',
        'value',repeat(prefix,24)||'.dkim.eu-central-1.amazonses.com'))
       FROM unnest(ARRAY['a','b','c']) AS prefix)),
      'regional Easy DKIM records can be staged');
   PERFORM assert_true(EXISTS(SELECT 1 FROM public.claim_organizer_sender_dns_checks() due WHERE due.id=sender_id),
     'staged sender is claimed without another organizer action');
   PERFORM assert_false(EXISTS(SELECT 1 FROM public.claim_organizer_sender_dns_checks() due WHERE due.id=sender_id),
     'the lease prevents repeated automatic verification during the retry interval');
   UPDATE public.organizer_email_senders SET created_at=now()-interval '4 days',
    next_dns_check_at=now()-interval '1 second' WHERE id=sender_id;
   PERFORM assert_true(EXISTS(SELECT 1 FROM public.claim_organizer_sender_dns_checks() due WHERE due.id=sender_id),
     'the pending sender can still be retried after 72 hours');
   PERFORM assert_false(public.verify_organizer_email_sender(sender_id,challenge,NULL),'verification requires SES sending authorization');
   PERFORM assert_true(public.verify_organizer_email_sender(sender_id,challenge,'FestappOrganizerGateway'),'trusted verification promotes the sender');
   PERFORM assert_true(public.verify_organizer_email_sender(sender_id,challenge,'FestappOrganizerGateway'),'a repeated verification is idempotent');
   UPDATE public.organizer_email_senders SET sender_policy_synced_at=NULL,next_dns_check_at=now()-interval '1 second'
    WHERE id=sender_id;
   PERFORM assert_true(EXISTS(SELECT 1 FROM public.claim_organizer_sender_dns_checks() due WHERE due.id=sender_id),
    'already verified legacy sender is claimed for authorization reconciliation');
   PERFORM assert_true(public.verify_organizer_email_sender(sender_id,challenge,'FestappOrganizerGateway'),
    'legacy sender authorization reconciles without re-verifying the address');
   PERFORM assert_eq((SELECT count(*) FROM public.email_messages
    WHERE code='ORGANIZER_SENDER_VERIFIED' AND data->>'senderId'=sender_id::text),1::bigint,
    'verification queues only one confirmation email');
   SELECT * INTO STRICT queued FROM public.email_messages
    WHERE code='ORGANIZER_SENDER_VERIFIED' AND data->>'senderId'=sender_id::text;
   PERFORM assert_eq(queued.recipient,
    public.normalize_order_email_contact(public.get_verified_unit_identity_internal(un)->>'contactEmail'),
    'confirmation targets the organizer contact, not the configured sender');
   PERFORM assert_true(public.email_intent_valid(queued),'the organizer confirmation passes the send fence');
   PERFORM assert_eq(queued.admission_class,'transactional'::text,'confirmation preserves the marketing allowance');
   PERFORM assert_false(EXISTS(SELECT 1 FROM public.claim_organizer_sender_dns_checks() due WHERE due.id=sender_id),
     'verification stops the automatic checks');
   PERFORM public.manage_organizer_email_senders(un,'order_default',jsonb_build_object('senderId',sender_id));
   INSERT INTO public.organizer_email_senders(unit_id,address,verified_at)
     VALUES(un,'aaa@example.invalid',clock_timestamp()) RETURNING id INTO alternate;
   PERFORM assert_eq(public.newsletter_command(actor,oc,'list','{}')->>'preferredSenderId',sender_id::text,
     'configured verified order sender wins over the alphabetical fallback');
   INSERT INTO public.images(link,unit) VALUES('https://img.festapp.net/images/unit-example.jpg',un);
   BEGIN
    PERFORM public.newsletter_command(actor,oc,'save',argument||jsonb_build_object(
      'campaignId',draft_id,'imageUrls',jsonb_build_array('https://img.festapp.net/images/unit-example.jpg')));
    RAISE EXCEPTION 'a newsletter draft accepted an image outside its occasion';
   EXCEPTION WHEN SQLSTATE 'PT400' THEN
    IF SQLERRM<>'newsletter_invalid_image' THEN RAISE; END IF;
   END;
   INSERT INTO public.images(link,occasion) VALUES('https://img.festapp.net/images/occasion-example.jpg',oc);
   result:=public.newsletter_command(actor,oc,'save',(argument-'senderId')||jsonb_build_object(
     'campaignId',draft_id,'imageUrls',jsonb_build_array('https://img.festapp.net/images/occasion-example.jpg')));
   PERFORM assert_eq(result->>'senderId',sender_id::text,'a new draft without an explicit sender selects the verified default');
   result:=public.newsletter_command(actor,oc,'save',argument||jsonb_build_object('campaignId',draft_id,'revision',1,'senderId',NULL));
   PERFORM assert_true(result->'senderId'='null'::jsonb,'explicit platform choice persists');
   result:=public.newsletter_command(actor,oc,'save',(argument-'senderId')||jsonb_build_object('campaignId',draft_id,'revision',2));
   PERFORM assert_true(result->'senderId'='null'::jsonb,'existing platform draft is not silently switched');
   result:=public.enqueue_email('order_update',jsonb_build_object('organization',x->>'organization','occasion',oc,'unit',un),
      'buyer@example.invalid','{}',gen_random_uuid()::text,'TICKET_ORDER_UPDATE',now(),NULL,newsletter_order);
   order_message:=(result->>'message_id')::uuid;
   UPDATE public.email_messages SET lease_token=lease,lease_until=clock_timestamp()+interval '1 minute',workflow_state='preparing'
    WHERE message_id=order_message;
   PERFORM assert_eq(public.get_organizer_order_email_sender(order_message,lease)#>>'{sender,address}',
     'info@example.invalid'::text,'leased order resolves the approved organizer sender');
   PERFORM assert_true(public.get_organizer_order_email_sender(order_message,gen_random_uuid()) IS NULL,'unrelated lease is denied');
   PERFORM public.manage_organizer_email_senders(un,'newsletter',jsonb_build_object('senderId',sender_id,'enabled',false));
   BEGIN
     PERFORM public.newsletter_command(actor,oc,'save',argument);
     RAISE EXCEPTION 'address scoped to orders was selectable for a newsletter';
   EXCEPTION WHEN SQLSTATE 'PT400' THEN NULL;
   END;
   PERFORM assert_eq(public.newsletter_command(actor,oc,'list','{}')->>'preferredSenderId',alternate::text,
     'order-only sender cannot win over an eligible newsletter address');
   PERFORM public.manage_organizer_email_senders(un,'disable',jsonb_build_object('senderId',alternate));
   PERFORM public.manage_organizer_email_senders(un,'disable',jsonb_build_object('senderId',sender_id));
   PERFORM assert_eq(public.get_organizer_order_email_sender(order_message,lease)->'sender','null'::jsonb,
     'disabled sender falls back for order mail');
   result:=public.newsletter_unit_command(actor,un,'save',argument-'senderId');
   PERFORM assert_eq(result->>'state','draft'::text,'Unit campaign saved');
   PERFORM assert_true((SELECT occasion IS NULL FROM public.newsletter_campaigns WHERE id=campaign),
     'Unit campaign uses the form as a source without acquiring event ownership');
   PERFORM assert_eq(public.newsletter_unit_command(actor,un,'get',jsonb_build_object('campaignId',draft_id))->>'state',
     'draft'::text,'Unit history can open a legacy event draft');
   argument:=jsonb_build_object('campaignId',campaign,'revision',1);
   result:=public.newsletter_unit_command(actor,un,'preview',argument);
   PERFORM assert_eq(result->>'count','1'::text,'only the opted-in address is counted');
   PERFORM assert_eq(result->'recipientList','["buyer@example.invalid"]'::jsonb,'the review list contains only the address');
   BEGIN
    PERFORM public.newsletter_unit_command((x->>'outsider')::uuid,un,'preview',argument);
    RAISE EXCEPTION 'unauthorized preview exposed addresses';
   EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
   END;
   argument:=argument||jsonb_build_object('requestId',request_id,'previewKey',result->'previewKey','confirmedCount',1);
   PERFORM assert_eq(result->>'maxRecipients','5'::text,'reviewed campaign cap constrains headroom');
   UPDATE public.email_capacity SET quota_at=clock_timestamp()-interval '16 minutes';
   result:=public.newsletter_unit_command(actor,un,'confirm',argument);
   PERFORM assert_eq(result#>>'{counts,waiting}','1'::text,'stale quota schedules without queue admission');
   PERFORM assert_false(EXISTS(SELECT FROM public.email_messages WHERE message_kind='newsletter' AND unit=un),
     'stale quota enqueued no newsletter');
   UPDATE public.email_capacity SET quota_at=clock_timestamp(),allocated_rate=NULL;
   PERFORM assert_eq(public.newsletter_unit_command(actor,un,'list','{}')->>'maxRecipients','0'::text,
     'missing shared allocation cannot fall back to provider rate');
   UPDATE public.email_capacity SET allocated_rate=0.00004;
   PERFORM assert_eq(public.newsletter_unit_command(actor,un,'list','{}')->>'maxRecipients','3'::text,
     'slow shared rate bounds work within the run lifetime');
   UPDATE public.email_capacity SET allocated_rate=2,provider_sent_24h=7199;
   result:=public.newsletter_unit_command(actor,un,'confirm',argument);
   PERFORM assert_eq(result->>'state','queued'::text,'approved preview queues campaign');
   PERFORM public.newsletter_unit_command(actor,un,'confirm',argument);
   UPDATE public.newsletter_campaigns SET next_batch_at='-infinity' WHERE id=campaign;
   PERFORM public.recover_scheduled_emails();
   SELECT id INTO STRICT recipient_id FROM public.newsletter_recipients WHERE campaign_id=campaign;
   SELECT * INTO STRICT queued FROM public.email_messages WHERE dedupe_key=recipient_id::text AND message_kind='newsletter';
   PERFORM assert_eq(queued.recipient,'buyer@example.invalid'::text,'shared queue binds original opted-in email');
   PERFORM assert_true(public.email_intent_valid(queued),'newsletter is sendable before withdrawal');
   result:=public.newsletter_unit_command(actor,un,'contacts',jsonb_build_object('formId',f,'search','BUYER'));
   PERFORM assert_eq(result#>>'{contacts,0,email}',queued.recipient,'form subscribers use the eligible address');
   PERFORM assert_eq(result->>'total','1'::text,'form subscribers count distinct eligible addresses');
   BEGIN
    PERFORM public.newsletter_unit_command(actor,un,'contacts',jsonb_build_object('formId',-f));
    RAISE EXCEPTION 'subscriber list allowed an unrelated form';
   EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
   END;
   BEGIN
    PERFORM public.newsletter_unit_command((x->>'editor')::uuid,un,'contacts',jsonb_build_object('formId',f));
    RAISE EXCEPTION 'subscriber list allowed a regular member';
   EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
   END;
   result:=public.newsletter_unit_command(actor,un,'history','{"search":"NEWSLETTER FIXTURE"}');
   PERFORM assert_eq(result#>>'{campaigns,0,id}',campaign::text,'history includes the matching queued campaign');
   PERFORM assert_eq(public.newsletter_unit_command(actor,un,'history',
     jsonb_build_object('search','NEWSLETTER FIXTURE','afterId',campaign))->'campaigns',
     '[]'::jsonb,'history cursor excludes the leading campaign');
   BEGIN
    PERFORM public.newsletter_unit_command((x->>'editor')::uuid,un,'history','{}');
    RAISE EXCEPTION 'history allowed a regular member';
   EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
   END;
   PERFORM assert_eq(public.newsletter_unit_command(actor,un,'list','{}')->>'maxRecipients','0'::text,
     'pending newsletter reserves the last bulk slot');
   PERFORM assert_eq((SELECT public.bulk_email_remaining_internal(cap,clock_timestamp()) FROM public.email_capacity cap),
     0::numeric,'buyer notices share the same reservation');
   DECLARE
    report jsonb; next_page jsonb; test_recipient uuid:=gen_random_uuid(); waiting_recipient uuid:=gen_random_uuid();
    args jsonb:=jsonb_build_object('campaignId',campaign); v_run uuid;
   BEGIN
    SELECT run_id INTO v_run FROM public.newsletter_recipients WHERE id=recipient_id;
    INSERT INTO public.newsletter_recipients(id,campaign_id,run_id,email_digest,test,request_id)
    VALUES(test_recipient,campaign,v_run,extensions.digest('test@example.invalid','sha256'),true,gen_random_uuid()),
     (waiting_recipient,campaign,v_run,extensions.digest('removed@example.invalid','sha256'),false,NULL);
    report:=public.newsletter_unit_command(actor,un,'deliveryPage',args||'{"limit":1}');
    next_page:=public.newsletter_unit_command(actor,un,'deliveryPage',args||jsonb_build_object('limit',1,'afterId',report->'next'));
    PERFORM assert_eq(jsonb_array_length(report->'rows')+jsonb_array_length(next_page->'rows'),2,'campaign cursor iterates actual recipients');
    PERFORM assert_true(report#>>'{rows,0,id}'<>next_page#>>'{rows,0,id}','campaign report cursor advances');
    PERFORM assert_true((report||next_page)::text NOT LIKE '%'||test_recipient::text||'%','test messages excluded');
    report:=public.newsletter_unit_command(actor,un,'deliveryPage',args||'{"search":"BUYER@example.invalid"}');
    PERFORM assert_eq(report#>>'{rows,0,recipient}',queued.recipient,'search operates on canonical campaign address');
    report:=public.newsletter_unit_command(actor,un,'deliveryPage',args||'{"state":"waiting"}');
    PERFORM assert_eq(report#>>'{rows,0,id}',waiting_recipient::text,'waiting state uses same campaign projection');
    PERFORM assert_true(report#>>'{rows,0,recipient}' IS NULL,'unavailable frozen address stays private');
    UPDATE public.email_messages SET opened_at=clock_timestamp(),delivered_at=clock_timestamp(),
     bounced_at=clock_timestamp() WHERE message_id=queued.message_id;
    INSERT INTO public.email_delivery_events(event_key,provider_message_id,recipient,event_type,provider_time,message_id)
    VALUES(gen_random_uuid()::text,'test-provider-history',queued.recipient,'delivery',clock_timestamp()-interval '1 minute',queued.message_id),
     (gen_random_uuid()::text,'test-provider-history',queued.recipient,'bounce',clock_timestamp(),queued.message_id);
    report:=public.newsletter_unit_command(actor,un,'deliveryPage',args||'{"state":"open"}');
    PERFORM assert_eq(report#>>'{rows,0,state}','bounce'::text,'open filter preserves later delivery failure as latest state');
    report:=public.newsletter_unit_command(actor,un,'deliveryPage',args||'{"state":"confirmed"}');
    PERFORM assert_eq(report#>>'{rows,0,id}',recipient_id::text,'confirmed delivery includes earlier delivery before a bounce');
    PERFORM assert_eq((public.newsletter_unit_command(actor,un,'status',args)->>'deliveredCount')::bigint,
     1::bigint,'confirmed delivery is counted independently of latest activity');
    report:=public.newsletter_unit_command(actor,un,'deliveryDetail',args||jsonb_build_object('recipientId',recipient_id));
    PERFORM assert_eq(report#>>'{events,0,type}','delivery'::text,'shared detail keeps earlier delivery');
    PERFORM assert_eq(report#>>'{events,1,type}','bounce'::text,'shared detail retains later failure');
    BEGIN
     PERFORM public.newsletter_unit_command(actor,un,'deliveryDetail',args||jsonb_build_object('recipientId',test_recipient));
     RAISE EXCEPTION 'report exposed test recipient';
    EXCEPTION WHEN SQLSTATE 'PT404' THEN NULL;
    END;
    BEGIN
     PERFORM public.newsletter_unit_command((x->>'editor')::uuid,un,'deliveryPage',args);
     RAISE EXCEPTION 'report exposed recipients without organizer authority';
    EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL;
    END;
    BEGIN
     PERFORM public.newsletter_unit_command(actor,un,'deliveryPage',jsonb_build_object('campaignId',gen_random_uuid()));
     RAISE EXCEPTION 'report allowed an unrelated campaign';
    EXCEPTION WHEN SQLSTATE 'PT404' THEN NULL;
    END;
    DELETE FROM public.email_delivery_events WHERE message_id=queued.message_id;
    UPDATE public.email_messages SET opened_at=NULL,delivered_at=NULL,bounced_at=NULL WHERE message_id=queued.message_id;
    DELETE FROM public.newsletter_recipients WHERE id IN (test_recipient,waiting_recipient);
   END;
   DECLARE
    slots uuid[]:=ARRAY[]::uuid[];
    state jsonb; oldest timestamptz:=now()+interval '10 minutes'; idx integer; slot uuid;
   BEGIN
    PERFORM assert_false(has_function_privilege('anon',
     'public.newsletter_test_availability_internal(uuid,boolean,integer)','EXECUTE'),
     'anonymous callers cannot inspect another account''s test usage');
    PERFORM assert_false(has_function_privilege('authenticated',
     'public.newsletter_test_availability_internal(uuid,boolean,integer)','EXECUTE'),
     'authenticated callers must use the authorized newsletter command');
    PERFORM assert_false(has_function_privilege('service_role',
     'public.newsletter_test_availability_internal(uuid,boolean,integer)','EXECUTE'),
     'the test availability helper is private to the command owner');
    PERFORM assert_eq(public.newsletter_test_availability_internal(actor,false,1)->>'status','unverified'::text,
     'test availability identifies an unverified mailbox');
    PERFORM assert_eq(public.newsletter_test_availability_internal(actor,true,0)->>'status','capacity'::text,
     'shared capacity is distinct from the test window');
    FOR idx IN 1..20 LOOP
     slot:=gen_random_uuid();
     slots:=array_append(slots,slot);
     INSERT INTO public.newsletter_runs(id,campaign_id,actor,content,render_context,expires_at)
      VALUES(slot,campaign,actor,'{}','{}',oldest+make_interval(mins=>idx-1));
     INSERT INTO public.newsletter_recipients(campaign_id,run_id,email_digest,test,request_id)
      VALUES(campaign,slot,extensions.digest('test@example.invalid','sha256'),true,gen_random_uuid());
     IF idx=3 THEN
      state:=public.newsletter_test_availability_internal(actor,true,1);
      PERFORM assert_eq(state->>'status','ready'::text,'three tests leave the increased allowance available');
      PERFORM assert_eq((state->>'remaining')::int,17,'three tests use three of twenty slots');
     END IF;
    END LOOP;
    state:=public.newsletter_test_availability_internal(actor,true,1);
    PERFORM assert_eq((state->>'limit')::int,20,'the actor allowance is twenty tests');
    PERFORM assert_eq(state->>'status','daily_limit'::text,'twenty tests exhaust the actor allowance');
    PERFORM assert_eq((state->>'retryAt')::timestamptz,oldest,'the oldest active test releases the next slot');
    UPDATE public.newsletter_runs SET expires_at=now()-interval '1 second' WHERE id=slots[1];
    state:=public.newsletter_test_availability_internal(actor,true,1);
    PERFORM assert_eq(state->>'status','ready'::text,'expiry releases a slot without a calendar reset');
    PERFORM assert_eq((state->>'remaining')::int,1,'only one test slot is released');
    DELETE FROM public.newsletter_recipients WHERE run_id=ANY(slots);
    DELETE FROM public.newsletter_runs WHERE id=ANY(slots);
   END;
   token_text:=public.newsletter_token_internal(recipient_id);
   PERFORM assert_true(public.newsletter_activity_allowed_internal(queued),'newsletter activity is enabled by default');
   PERFORM assert_true((public.newsletter_unit_command(actor,un,'status',argument)->>'canStop')::boolean,
     'queued mail can be stopped');
   UPDATE public.email_messages SET workflow_state='accepted' WHERE message_id=queued.message_id;
   PERFORM assert_false((public.newsletter_unit_command(actor,un,'status',argument)->>'canStop')::boolean,
     'a provider-accepted message cannot be stopped');
   PERFORM assert_eq(public.newsletter_unit_command(actor,un,'stop',argument)->>'state','queued'::text,
     'an exhausted campaign cannot be stopped by a stale client');
   UPDATE public.email_messages SET workflow_state=queued.workflow_state WHERE message_id=queued.message_id;
   PERFORM public.withdraw_newsletter_activity(token_text);
   PERFORM assert_false(public.newsletter_activity_allowed_internal(queued),'withdrawal blocks tracking on prepared mail');
   PERFORM assert_true(public.email_intent_valid(queued),'activity withdrawal keeps subscription active');
   PERFORM public.withdraw_newsletter_consent(token_text);
   PERFORM assert_false(public.email_intent_valid(queued),'withdrawal blocks a prepared or queued newsletter');
   PERFORM set_config('request.jwt.claim.sub',x->>'editor',true);
   PERFORM assert_eq(public.get_form_newsletter_contacts(f),'[]'::jsonb,
    'contact export immediately respects withdrawal');
   UPDATE public.form_newsletter_consents SET consented_at=clock_timestamp()+interval '1 second' WHERE order_id=newsletter_order;
   PERFORM public.withdraw_newsletter_consent(token_text);
   PERFORM assert_true(public.email_intent_valid(queued),'token replay does not retract new consent');
   PERFORM public.newsletter_unit_command(actor,un,'stop',jsonb_build_object('campaignId',campaign));
   PERFORM assert_false(public.email_intent_valid(queued),'stopped campaign cannot send');
   PERFORM set_config('request.jwt.claim.role','',true);
   PERFORM set_config('request.jwt.claim.sub',x->>'editor',true);
   -- More than 5000 consent records, including duplicates. One audience, multiple rolling windows.
   PERFORM set_config('request.jwt.claim.role','service_role',true);
   UPDATE public.newsletter_delivery_activation SET max_recipients=1000,max_daily=86400
    WHERE organization=(x->>'organization')::bigint;
   UPDATE public.email_capacity SET provider_sent_24h=0;
   campaign:=gen_random_uuid();
   argument:=jsonb_build_object('campaignId',campaign,'revision',0,'title','Newsletter capacity',
     'formIds',jsonb_build_array(f),'contentHash',repeat('d',64),'content','{}'::jsonb);
   PERFORM public.newsletter_command(actor,oc,'save',argument);
   argument:=jsonb_build_object('campaignId',campaign,'revision',1);
   WITH inserted AS (
     INSERT INTO eshop.orders(occasion,form,order_symbol,order_sequence,state,price,data)
     SELECT oc,f,public.generate_order_symbol(),n+10,'ordered',0,jsonb_build_object('email','recipient-'||(1+(n-1)%1007)||'@example.invalid')
     FROM generate_series(1,5002) n RETURNING id,data
   )
   INSERT INTO public.form_newsletter_consents(order_id,form_id,unit_id,email_digest,consent_version,locale,organizer_revision,organizer_name,privacy_url)
   SELECT id,f,un,extensions.digest(data->>'email','sha256'),1,'cs',(identity->>'revision')::bigint,
     identity->>'legalName','https://example.invalid/privacy' FROM inserted;
   result:=public.newsletter_command(actor,oc,'preview',argument);
   PERFORM assert_eq(result->>'count','1008'::text,'full deduplicated audience beyond the former scan limit');
   PERFORM assert_eq(jsonb_array_length(result->'recipientList'),1008,'review addresses match the eligible count');
   excluded:=ARRAY[result#>>'{recipientList,0}',result#>>'{recipientList,8}'];
   argument:=argument||jsonb_build_object('requestId',gen_random_uuid(),'previewKey',result->'previewKey','confirmedCount',1006,
     'excludedRecipientMask','0101'||repeat('00',124));
   BEGIN
    PERFORM public.newsletter_command(actor,oc,'confirm',argument||'{"excludedRecipientMask":"01"}'::jsonb);
    RAISE EXCEPTION 'short exclusion mask accepted';
   EXCEPTION WHEN SQLSTATE 'PT400' THEN NULL;
   END;
   BEGIN
    PERFORM public.newsletter_command(actor,oc,'confirm',argument||'{"confirmedCount":1008}'::jsonb);
    RAISE EXCEPTION 'unadjusted confirmation count accepted';
   EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL;
   END;
   BEGIN
    UPDATE eshop.orders SET data='{"email":"changed@example.invalid"}' WHERE id=newsletter_order;
    PERFORM public.newsletter_command(actor,oc,'confirm',argument);
    RAISE EXCEPTION 'audience drift redirected selection';
   EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL;
   END;
   PERFORM assert_eq(result->>'maxRecipients','497'::text,'ordinary queue usage reduces the base unit allowance');
   INSERT INTO public.abuse_unit_evidence VALUES(un,200,clock_timestamp());
   UPDATE public.email_messages SET workflow_state='cancelled' WHERE unit=un;
   PERFORM assert_eq(public.newsletter_command(actor,oc,'list','{}')->>'maxRecipients','1000'::text,
     'earned growth remains bounded by the atomic and backlog limits');
   UPDATE public.newsletter_delivery_activation SET max_daily=1001 WHERE organization=(x->>'organization')::bigint;
   result:=public.newsletter_command(actor,oc,'confirm',argument);
   PERFORM assert_eq(result#>>'{counts,waiting}','6'::text,'remaining subscribers wait for the next window');
   PERFORM assert_false(EXISTS(SELECT FROM public.newsletter_recipients r JOIN eshop.orders ord ON ord.id=r.order_id
     WHERE r.campaign_id=campaign AND (ord.data->>'email')=ANY(excluded)),
     'excluded addresses are absent from both immediate and deferred recipients');
   BEGIN
    PERFORM public.newsletter_command(actor,oc,'confirm',argument||jsonb_build_object('excludedRecipientMask','0202'||repeat('00',124)));
    RAISE EXCEPTION 'changed exclusion set replayed a different approval';
   EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL;
   END;
   PERFORM public.newsletter_command(actor,oc,'confirm',argument);
   PERFORM assert_eq((SELECT count(*) FROM public.newsletter_recipients WHERE campaign_id=campaign AND message_id IS NOT NULL),
      1000::bigint,'full first wave reached the shared queue exactly once');
   PERFORM assert_eq(public.newsletter_command(actor,oc,'list','{}')->>'maxRecipients','0'::text,
     'active ordinary backlog consumes the available queue slots');
   UPDATE public.email_messages SET workflow_state='cancelled' WHERE unit=un;
   UPDATE public.newsletter_campaigns SET next_batch_at='-infinity' WHERE id=campaign;
   PERFORM public.recover_scheduled_emails();
   PERFORM assert_eq(public.newsletter_command(actor,oc,'get',argument)#>>'{counts,waiting}','6'::text,
     'free queue space cannot bypass rolling tenant allowance');
   -- Simulate expiry of the first window without modifying the approved snapshot.
   UPDATE public.newsletter_runs SET expires_at=now()-interval '25 hours' WHERE campaign_id=campaign;
   INSERT INTO public.newsletter_optouts(unit_id,email_digest,withdrawn_at)
    SELECT un,email_digest,clock_timestamp()+interval '10 seconds' FROM public.newsletter_recipients
    WHERE campaign_id=campaign AND message_id IS NULL AND order_id<>newsletter_order ORDER BY id LIMIT 1
    ON CONFLICT(unit_id,email_digest) DO UPDATE SET withdrawn_at=excluded.withdrawn_at;
   UPDATE eshop.orders SET data='{"email":"changed@example.invalid"}' WHERE id=(
    SELECT order_id FROM public.newsletter_recipients WHERE campaign_id=campaign AND message_id IS NULL
      AND order_id<>newsletter_order ORDER BY id DESC LIMIT 1);
   UPDATE public.newsletter_campaigns SET next_batch_at='-infinity' WHERE id=campaign;
   PERFORM public.recover_scheduled_emails();
   PERFORM public.recover_scheduled_emails();
   result:=public.newsletter_command(actor,oc,'status',argument);
   PERFORM assert_false(result?'content','status does not return the draft payload');
   PERFORM assert_eq(result->>'testState',NULL::text,'no test status is invented');
   PERFORM assert_eq(result#>>'{counts,skipped}','2'::text,'withdrawn and reassigned accounts never enter the queue');
   PERFORM assert_false((result->'counts')?'waiting','all eligible subscribers have advanced');
   PERFORM assert_eq((SELECT count(*) FROM public.newsletter_recipients r JOIN public.newsletter_runs rr ON rr.id=r.run_id
     WHERE r.campaign_id=campaign AND r.message_id IS NOT NULL AND rr.expires_at>now()),4::bigint,
     'second wave has its own fresh TTL and no duplicates');
   PERFORM assert_false(EXISTS(SELECT FROM public.email_messages WHERE unit=un AND recipient='changed@example.invalid'),
     'changed order cannot redirect consent');
   -- A stopped campaign must not be resumed by maintenance.
   campaign:=gen_random_uuid();
   PERFORM public.newsletter_command(actor,oc,'save',jsonb_build_object('campaignId',campaign,'revision',0,
     'title','Stop waiting newsletter','formIds',jsonb_build_array(f),'contentHash',repeat('f',64),'content','{}'::jsonb));
   argument:=jsonb_build_object('campaignId',campaign,'revision',1);
   UPDATE public.email_capacity SET paused=true;
   result:=public.newsletter_command(actor,oc,'preview',argument);
   argument:=argument||jsonb_build_object('requestId',gen_random_uuid(),'previewKey',result->'previewKey','confirmedCount',result->'count');
   PERFORM public.newsletter_command(actor,oc,'confirm',argument);
   -- Simulate a damaged snapshot. Recovery still expires unrelated queue work.
   UPDATE public.newsletter_campaigns SET confirm_id=gen_random_uuid(),next_batch_at='-infinity' WHERE id=campaign;
   UPDATE public.email_messages SET workflow_state='pending',expires_at=now()-interval '1 minute' WHERE message_id=order_message;
   PERFORM public.recover_scheduled_emails();
   PERFORM public.recover_email_delivery();
   PERFORM assert_eq((SELECT workflow_state FROM public.email_messages WHERE message_id=order_message),
     'expired'::text,'a faulty campaign cannot block ordinary recovery');
   PERFORM assert_true((SELECT next_batch_at>clock_timestamp()+interval '4 minutes' FROM public.newsletter_campaigns WHERE id=campaign),
     'unexpected continuation failure backs off');
   UPDATE public.newsletter_campaigns SET confirm_id=(argument->>'requestId')::uuid,next_batch_at='-infinity' WHERE id=campaign;
   PERFORM public.newsletter_command(actor,oc,'stop',argument);
   UPDATE public.email_capacity SET paused=false;
   PERFORM public.recover_scheduled_emails();
   PERFORM assert_false(EXISTS(SELECT FROM public.newsletter_recipients WHERE campaign_id=campaign AND message_id IS NOT NULL),
      'stopped waiting subscribers never enqueue');
   -- A separately confirmed plan cannot follow a reactivated sender generation.
   campaign:=gen_random_uuid();
   PERFORM public.newsletter_command(actor,oc,'save',jsonb_build_object('campaignId',campaign,'revision',0,
     'title','Revoked activation','formIds',jsonb_build_array(f),'contentHash',repeat('a',64),'content','{}'::jsonb));
   argument:=jsonb_build_object('campaignId',campaign,'revision',1);
   UPDATE public.email_capacity SET paused=true;
   result:=public.newsletter_command(actor,oc,'preview',argument);
   argument:=argument||jsonb_build_object('requestId',gen_random_uuid(),'previewKey',result->'previewKey','confirmedCount',result->'count');
   PERFORM public.newsletter_command(actor,oc,'confirm',argument);
   UPDATE public.newsletter_delivery_activation SET generation=gen_random_uuid() WHERE organization=(x->>'organization')::bigint;
   UPDATE public.newsletter_campaigns SET next_batch_at='-infinity' WHERE id=campaign;
   UPDATE public.email_capacity SET paused=false;
   PERFORM public.recover_scheduled_emails();
   PERFORM assert_eq(public.newsletter_command(actor,oc,'get',argument)->>'state','stopped'::text,
     'a new sender generation cannot inherit prior approval');
   DELETE FROM public.form_newsletter_consents WHERE form_id=f AND order_id<>newsletter_order;
   PERFORM set_config('request.jwt.claim.role','',true);
 END;
 UPDATE public.occasions SET features=public.apply_occasion_settings_intent_internal_v1(oc,
   '{"feature_changes":[{"code":"newsletter_collection","is_enabled":false}]}')->'features' WHERE id=oc;
 PERFORM assert_false(public.get_effective_form_data(f)?'newsletter','disabling the feature hides signup again');
 PERFORM assert_eq(public.get_form_newsletter_contacts(f)#>>'{0,email}','buyer@example.invalid'::text,
   'disabling signup preserves existing consent evidence');
 UPDATE eshop.orders SET data='{"email":"corrected@example.invalid"}' WHERE id=newsletter_order;
 PERFORM assert_eq(public.get_form_newsletter_contacts(f),'[]'::jsonb,
   'checkout email repair does not transfer newsletter consent');
 PERFORM set_config('request.jwt.claim.sub','',true);
 UPDATE public.forms SET is_open=false WHERE id=f;
 r:=public.get_form_by_link(link)::jsonb;
 PERFORM assert_eq(r->>'code','400'::text,'closed form reduced');
 PERFORM assert_eq(r#>'{data,organizationIdentity}',identity,'closed form identity');
 INSERT INTO eshop.orders(id,occasion,form,order_symbol,order_sequence,state,price,data) VALUES(nextval('eshop.orders_id_seq'),oc,f,'1A2C3E4F5G',1,'waitlisted',NULL,'{}') RETURNING id INTO oid;
 INSERT INTO eshop.waitlist_capabilities(token_hash,organization_id,form_id,order_id,kind,expires_at) VALUES(encode(extensions.digest(token,'sha256'),'hex'),(x->>'organization')::bigint,f,oid,'order_view',now()+interval '1 day');
 r:=public.get_customer_order_overview(token,oid);
 PERFORM assert_eq(r->>'code','200'::text,'valid overview capability');
 PERFORM assert_eq(r->'organizationIdentity',identity,'overview shares projection');
 r:=public.get_customer_order_overview(repeat('f',64),oid);
 PERFORM assert_eq(r->>'code','403'::text,'bad capability rejected');
 PERFORM assert_false(r?'organizationIdentity','bad capability leaks no identity');
 UPDATE eshop.waitlist_capabilities SET kind='manage' WHERE order_id=oid;
 r:=public.get_waitlist_offer_form(token,NULL,oid);
 PERFORM assert_eq(r->>'code','200'::text,'valid closed waitlist capability');
 PERFORM assert_eq(r#>'{form,organizationIdentity}',identity,'waitlist shares closed-enabled builder');
 INSERT INTO eshop.waitlist_offers(order_id,form_id,expires_at,revision) VALUES(oid,f,now()+interval '1 hour',1) RETURNING id INTO offer;
 UPDATE eshop.waitlist_capabilities SET kind='offer',offer_id=offer WHERE order_id=oid;
 r:=public.get_waitlist_offer_form(token,offer,NULL);
 PERFORM assert_eq(r->>'code','200'::text,'terminal offer authorized');
 PERFORM assert_eq(r->'organizationIdentity',identity,'terminal offer identity without form');
 PERFORM assert_eq(public.get_form_by_link('missing-'||link)::jsonb->>'code','404'::text,'missing form no identity');
 UPDATE public.occasions SET unit=(x->>'spare')::bigint WHERE id=oc;
 PERFORM assert_eq(public.get_form_by_link(link)::jsonb#>'{data,organizationIdentity}','null'::jsonb,'moving event uses new Unit identity');
 UPDATE public.occasions SET unit=un,organization=(x->>'otherOrganization')::bigint WHERE id=oc;
 PERFORM assert_eq(public.get_form_by_link(link)::jsonb#>'{data,organizationIdentity}','null'::jsonb,'mismatched occasion tenant hides identity');
END $$;
