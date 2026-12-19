-- test-setup: database/tests/helpers/buyer_email_fixture.sql
DO $$
DECLARE f jsonb:=pg_temp.buyer_fixture(); foreign_tenant jsonb:=pg_temp.buyer_fixture();
 actor uuid:=(f->>'actor')::uuid; oc bigint:=(f->>'occasion')::bigint; un bigint:=(f->>'unit')::bigint;
 first_order bigint; duplicate bigint; draft jsonb:=jsonb_build_object('contentHash',repeat('a',64),'content','{"ciphertext":"fixture"}'::jsonb);
 first_preview jsonb; second_preview jsonb; request jsonb; outcome jsonb; row jsonb;
 mid uuid; other_actor uuid:=gen_random_uuid(); target_unit bigint; batch uuid; attempt uuid; lease uuid; essential uuid;
BEGIN
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 UPDATE public.email_messages SET workflow_state='cancelled' WHERE workflow_state IN ('blocked','pending','retry_wait','preparing');
 UPDATE public.email_capacity SET paused=false,shared_account=false,quota_at=now(),max_rate=10,daily_quota=1000,
  provider_sent_24h=0,worker_url=NULL,next_send_at=now(),circuit_until=NULL,probe_until=NULL,provider_outage_streak=0;
 first_order:=pg_temp.buyer_order(f,'Buyer@example.com');
 duplicate:=pg_temp.buyer_order(f,'buyer@EXAMPLE.COM','sent','used');
 PERFORM pg_temp.buyer_order(f,'buyer+1@example.com','ordered','ordered','bank',now()+interval '1 day');
 PERFORM pg_temp.buyer_order(f,'buyer+2@example.com','ordered',NULL,'cash');
 PERFORM pg_temp.buyer_order(f,'not-an-email');
 PERFORM pg_temp.buyer_order(f,'suppressed@example.com');
 INSERT INTO public.email_suppressions(recipient,reason) VALUES('suppressed@example.com','hard_bounce');
 PERFORM pg_temp.buyer_order(f,'too-late@example.com','ordered','ordered','bank',now()-interval '1 minute');
 PERFORM pg_temp.buyer_order(f,'cancelled@example.com','storno','storno');
 PERFORM pg_temp.buyer_order(f,'cancelled-item@example.com','sent','storno');
 PERFORM pg_temp.buyer_order(f,'unfinished@example.com','preparing_payment','ordered');
 PERFORM pg_temp.buyer_order(f,'waiting@example.com','waitlisted','waitlisted');
 PERFORM pg_temp.buyer_order(f||jsonb_build_object('occasion',f->'other'),'second-event@example.com');
 PERFORM pg_temp.buyer_order(foreign_tenant,'foreign@example.com');
 UPDATE public.units SET data=coalesce(data,'{}')||'{"email_banner":"https://img.festapp.net/images/unit-banner.jpg"}' WHERE id=un;
 INSERT INTO public.email_wrappers(unit,organization,title,html) VALUES(un,(f->>'org')::bigint,'Unit banner',
  public.email_banner_wrapper_internal('https://img.festapp.net/images/unit-banner.jpg','Unit banner'));
 first_preview:=public.buyer_email_command(actor,oc,'preview',draft);
 PERFORM assert_eq(first_preview->>'recipients','3','unique, eligible and scoped recipients');
 PERFORM assert_eq(first_preview->>'tone','formal','preview uses organizer tone');
 PERFORM assert_eq(first_preview->>'bannerUrl','https://img.festapp.net/images/unit-banner.jpg','preview inherits the organizer banner');
 PERFORM assert_true(first_preview->>'wrapperHtml' LIKE '%unit-banner.jpg%','preview uses the inherited wrapper');
 PERFORM assert_eq(first_preview->>'missing','1','invalid contact counted');
 PERFORM assert_eq(first_preview->>'suppressed','1','suppressed contact counted');
 PERFORM assert_false((first_preview->>'testAvailable')::boolean,'no mailbox proof');
 PERFORM assert_eq((SELECT string_agg(value->>'address',',' ORDER BY lower(value->>'address'))
  FROM jsonb_array_elements(first_preview->'recipientList')),
  'buyer+1@example.com,buyer+2@example.com,Buyer@example.com','preview only exposes usable addresses of this event');
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM jsonb_array_elements(first_preview->'recipientList') r
  WHERE r ? 'orders' OR r ? 'key' OR r ? 'facts'),'no order data or global keys in preview');
 request:=draft||jsonb_build_object('previewId',first_preview->'previewId','requestId',gen_random_uuid(),'confirmedCount',3,'operational',true);
 INSERT INTO auth.users(id) VALUES(other_actor);
 INSERT INTO public.user_info(id,organization) VALUES(other_actor,(f->>'org')::bigint);
 INSERT INTO public.unit_users(unit,"user",is_manager) VALUES(un,other_actor,true);
 INSERT INTO public.occasion_users(occasion,"user",is_editor_order_view) VALUES(oc,other_actor,true);
 BEGIN PERFORM public.buyer_email_command(other_actor,oc,'send',request); RAISE EXCEPTION 'cross-actor preview accepted';
 EXCEPTION WHEN SQLSTATE 'PT404' THEN NULL; END;
 UPDATE public.email_wrappers SET html=public.email_banner_wrapper_internal('https://img.festapp.net/images/updated-banner.jpg','New banner') WHERE unit=un;
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request); RAISE EXCEPTION 'changed banner accepted';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN PERFORM assert_eq(SQLERRM,'buyer_email_preview_changed','changed wrapper requires a new preview'); END;
 UPDATE public.email_wrappers SET html=first_preview->>'wrapperHtml' WHERE unit=un;
 UPDATE public.units SET data=coalesce(data,'{}')||'{"communication_tone":"informal"}' WHERE id=un;
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request); RAISE EXCEPTION 'changed template tone accepted';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN PERFORM assert_eq(SQLERRM,'buyer_email_preview_changed','changed tone requires a new preview'); END;
 UPDATE public.units SET data=coalesce(data,'{}')-'communication_tone' WHERE id=un;
 UPDATE eshop.orders SET data=jsonb_build_object('email','replacement@example.com') WHERE id IN (first_order,duplicate);
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request); RAISE EXCEPTION 'changed audience accepted';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN PERFORM assert_eq(SQLERRM,'buyer_email_audience_changed','changed same-sized audience'); END;
 UPDATE eshop.orders SET data=jsonb_build_object('email',CASE id WHEN first_order THEN 'Buyer@example.com' ELSE 'buyer@EXAMPLE.COM' END) WHERE id IN (first_order,duplicate);
 second_preview:=public.buyer_email_command(actor,oc,'preview',draft);
 outcome:=public.buyer_email_command(actor,oc,'send',request);
 batch:=(outcome->>'id')::uuid;
 PERFORM assert_eq(public.buyer_email_command(actor,oc,'send',request)->>'id',batch::text,'request replay');
 PERFORM assert_eq(public.buyer_email_command(actor,oc,'send',
  request||jsonb_build_object('requestId',gen_random_uuid(),'previewId',second_preview->'previewId'))->>'id',batch::text,'identical second panel');
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request||jsonb_build_object('contentHash',repeat('b',64)));
  RAISE EXCEPTION 'conflicting request replay accepted';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN PERFORM assert_eq(SQLERRM,'buyer_email_request_conflict','request conflict'); END;
 BEGIN PERFORM public.buyer_email_command(actor,(f->>'other')::bigint,'status',jsonb_build_object('batchId',batch));
  RAISE EXCEPTION 'cross-event read accepted';
 EXCEPTION WHEN SQLSTATE 'PT404' THEN NULL; END;
 BEGIN PERFORM public.buyer_email_command(actor,(f->>'other')::bigint,'detail',jsonb_build_object('batchId',batch));
  RAISE EXCEPTION 'cross-event detail accepted';
 EXCEPTION WHEN SQLSTATE 'PT404' THEN NULL; END;
 PERFORM assert_eq((SELECT count(*) FROM public.email_messages WHERE buyer_email_batch_id=batch),3::bigint,'one intent per address');
 mid:=(SELECT message_id FROM public.email_messages WHERE buyer_email_batch_id=batch AND recipient='Buyer@example.com');
 PERFORM assert_eq((SELECT count(*) FROM public.buyer_email_sources WHERE message_id=mid),2::bigint,'all original matching orders linked');
 -- A scope move can keep the same actor, tenant and numeric revision.
 INSERT INTO public.units(title,organization) VALUES('Second organizer', (f->>'org')::bigint) RETURNING id INTO target_unit;
 INSERT INTO public.unit_users(unit,"user",is_manager) VALUES(target_unit,actor,true);
 INSERT INTO public.unit_legal_profiles(unit_id,revision,status,contact_email,reviewed_organization_id,reviewed_at)
 VALUES(target_unit,1,'verified','second-organizer@example.com',(f->>'org')::bigint,now());
 UPDATE public.occasions SET unit=target_unit WHERE id=oc;
 PERFORM assert_true(public.can_send_buyer_email(oc),'new Unit could create its own batch');
 PERFORM assert_false((SELECT public.email_intent_valid(m) FROM public.email_messages m WHERE m.message_id=mid),'old batch cannot send under same numbered revision of a different unit');
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request); RAISE EXCEPTION 'cross-Unit replay accepted';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL; END;
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',
  request||jsonb_build_object('requestId',gen_random_uuid(),'previewId',second_preview->'previewId')); RAISE EXCEPTION 'cross-Unit preview accepted';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL; END;
 UPDATE public.occasions SET unit=un WHERE id=oc;
 PERFORM assert_eq(public.get_email_delivery_page(oc,p_kind=>'buyer_notice'),'[]'::jsonb,'bulk stays out of normal order email page');
 BEGIN PERFORM public.get_email_delivery_detail(mid); RAISE EXCEPTION 'normal reporting exposed buyer mail';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'email_read_denied' THEN RAISE; END IF; END;

 UPDATE public.email_messages SET created_at=now()-interval '2 hours' WHERE buyer_email_batch_id=batch;
 essential:=(public.enqueue_email('sign_in',jsonb_build_object('organization',f->'org'),
  'essential@example.com','{}','buyer-fixture-auth')->>'message_id')::uuid;
 row:=public.claim_email();
 PERFORM assert_eq(row->>'message_id',essential::text,'aged notice does not outrank sign-in');
 UPDATE public.email_messages SET workflow_state='cancelled' WHERE message_id=essential;
 row:=public.claim_email();
 attempt:=(row->>'attempt_id')::uuid;
 lease:=(row->>'lease_token')::uuid;
 PERFORM public.prepare_email((row->>'message_id')::uuid,lease,'{"ciphertext":"fixture"}','{}');
 UPDATE public.unit_legal_profiles SET status='revoked',revision=2 WHERE unit_id=un;
 PERFORM assert_eq(public.begin_email_send(attempt,lease)->>'disposition','cancelled','revocation after claim');
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request); RAISE EXCEPTION 'replay after revocation accepted';
 EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL; END;
 UPDATE public.unit_legal_profiles SET status='verified',revision=3 WHERE unit_id=un;
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request); RAISE EXCEPTION 'replay after different verification revision accepted';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL; END;
 WHILE (SELECT count(*) FROM public.email_messages WHERE buyer_email_batch_id=batch AND workflow_state='pending')>0 LOOP
  row:=public.claim_email();
  PERFORM assert_eq(row->>'skipped','true','reapproval does not resume old revision');
 END LOOP;
 PERFORM assert_eq(public.buyer_email_command(actor,oc,'status',jsonb_build_object('requestId',request->'requestId'))#>>'{counts,skipped}','3','exclusive aggregate outcome');
 PERFORM public.recover_email_delivery();
 PERFORM assert_true((SELECT content IS NULL AND render_context IS NULL FROM public.buyer_email_batches WHERE id=batch),'completed content is erased');
 PERFORM pg_temp.buyer_mailbox_proof(f,'verified-actor@example.invalid');
 outcome:=public.buyer_email_command(actor,oc,'test',draft||jsonb_build_object('requestId',gen_random_uuid()));
 row:=public.claim_email();
 PERFORM assert_eq(row->>'buyer_email_batch_id',outcome->>'id','test uses the same production queue');
 BEGIN PERFORM public.buyer_email_command(other_actor,oc,'detail',jsonb_build_object('batchId',outcome->'id'));
  RAISE EXCEPTION 'another sender could see a private test';
 EXCEPTION WHEN SQLSTATE 'PT404' THEN NULL; END;
 attempt:=(row->>'attempt_id')::uuid;
 lease:=(row->>'lease_token')::uuid;
 PERFORM public.prepare_email((row->>'message_id')::uuid,lease,'{"ciphertext":"fixture"}','{}');
 UPDATE auth.users SET email=public.format_auth_email((f->>'org')::bigint,'changed-actor@example.invalid') WHERE id=actor;
 PERFORM assert_eq(public.begin_email_send(attempt,lease)->>'disposition','cancelled','test address proof is checked again after claim');

END $$;

DO $$
DECLARE f jsonb:=pg_temp.buyer_fixture(); actor uuid:=(f->>'actor')::uuid;
 oc bigint:=(f->>'occasion')::bigint; un bigint:=(f->>'unit')::bigint; other_unit bigint;
 draft jsonb:=jsonb_build_object('contentHash',repeat('c',64),'content','{"ciphertext":"fixture"}'::jsonb);
 outcome jsonb; batch uuid;
BEGIN
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 UPDATE public.email_capacity SET quota_at=now(),daily_quota=10000,provider_sent_24h=0,shared_account=false,worker_url=NULL;
 PERFORM pg_temp.buyer_mailbox_proof(f,'delete-fixture@example.invalid');
 PERFORM public.buyer_email_command(actor,oc,'preview',draft);
 outcome:=public.buyer_email_command(actor,oc,'test',draft||jsonb_build_object('requestId',gen_random_uuid()));
 batch:=(outcome->>'id')::uuid;
 PERFORM public.delete_occasion_internal_v1(oc);
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.buyer_email_previews WHERE occasion=oc),'event deletes previews');
 PERFORM assert_true((SELECT content IS NULL AND render_context IS NULL FROM public.buyer_email_batches WHERE id=batch),'event deletion erases batch content');
 PERFORM assert_true(EXISTS(SELECT 1 FROM public.email_messages WHERE buyer_email_batch_id=batch
  AND occasion IS NULL AND unit IS NULL AND recipient IS NULL AND workflow_state='cancelled'),'event deletion cancels and redacts queued message');
 PERFORM public.delete_occasion_internal_v1((f->>'other')::bigint);
 INSERT INTO public.units(title,organization) VALUES('Other organizer',(f->>'org')::bigint) RETURNING id INTO other_unit;
 INSERT INTO public.unit_users(unit,"user",is_manager) VALUES(other_unit,actor,true);
 PERFORM public.delete_unit(un);
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.unit_legal_profiles WHERE unit_id=un),'unit deletion removes its verification authority');
END $$;

DO $$
DECLARE f jsonb:=pg_temp.buyer_fixture(); actor uuid:=(f->>'actor')::uuid; oc bigint:=(f->>'occasion')::bigint;
 p jsonb; another_preview jsonb; request jsonb; first_id text; second_id text; foreign_id text; batch uuid; report jsonb;
 draft jsonb:=jsonb_build_object('contentHash',repeat('c',64),'content',jsonb_build_object('ciphertext','fixture'));
BEGIN
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 UPDATE public.email_capacity SET quota_at=now(),daily_quota=10000,provider_sent_24h=0,shared_account=false;
 PERFORM pg_temp.buyer_order(f,'ana@example.com');
 PERFORM pg_temp.buyer_order(f,'bela@example.com');
 PERFORM pg_temp.buyer_order(f,'cyril@example.com');
 p:=public.buyer_email_command(actor,oc,'preview',draft);
 another_preview:=public.buyer_email_command(actor,oc,'preview',draft);
 first_id:=p#>>'{recipientList,0,id}';
 second_id:=p#>>'{recipientList,1,id}';
 foreign_id:=another_preview#>>'{recipientList,0,id}';
 PERFORM assert_true(first_id<>foreign_id,'recipient handles are scoped to one preview');
 request:=draft||jsonb_build_object('previewId',p->'previewId','requestId',gen_random_uuid(),'confirmedCount',2,'operational',true);
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request||jsonb_build_object('excludedRecipientIds',jsonb_build_array(foreign_id)));
  RAISE EXCEPTION 'foreign recipient handle accepted';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL; END;
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request||jsonb_build_object('excludedRecipientIds',jsonb_build_array(first_id,first_id)));
  RAISE EXCEPTION 'duplicate recipient handle accepted';
 EXCEPTION WHEN SQLSTATE 'PT400' THEN NULL; END;
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request||jsonb_build_object('excludedRecipientIds',jsonb_build_array(first_id),'confirmedCount',3));
  RAISE EXCEPTION 'mismatched count accepted';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL; END;
 PERFORM assert_false(EXISTS(SELECT 1 FROM public.buyer_email_batches WHERE occasion=oc),'invalid selection enqueues nothing');

 request:=request||jsonb_build_object('excludedRecipientIds',jsonb_build_array(first_id));
 batch:=(public.buyer_email_command(actor,oc,'send',request)->>'id')::uuid;
 PERFORM assert_eq((SELECT string_agg(recipient,',' ORDER BY recipient) FROM public.email_messages WHERE buyer_email_batch_id=batch),
  'bela@example.com,cyril@example.com','only the checked recipients are queued');
 PERFORM assert_eq(public.buyer_email_command(actor,oc,'send',request)->>'id',batch::text,'same exclusion can be retried');
 PERFORM assert_eq(public.buyer_email_command(actor,oc,'send',
  request||jsonb_build_object('previewId',another_preview->'previewId','requestId',gen_random_uuid(),
   'excludedRecipientIds',jsonb_build_array(foreign_id)))->>'id',batch::text,'equivalent selections across previews deduplicate');
 BEGIN PERFORM public.buyer_email_command(actor,oc,'send',request||jsonb_build_object('excludedRecipientIds',jsonb_build_array(second_id)));
  RAISE EXCEPTION 'same request accepted a different selection';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN PERFORM assert_eq(SQLERRM,'buyer_email_request_conflict','request binds selection'); END;
 report:=public.buyer_email_command(actor,oc,'detail',jsonb_build_object('batchId',batch));
 PERFORM assert_eq(report->'snapshot','null'::jsonb,'unaccepted mail has no sent snapshot');
 PERFORM assert_eq(report#>>'{recipients,0,address}','bela@example.com','detail shows the frozen address');
 PERFORM assert_eq(report#>>'{recipients,0,state}','pending','detail shows initial queue state');

 UPDATE public.email_messages SET prepared='{"ciphertext":"accepted fixture"}',workflow_state='accepted',
  provider_message_id='buyer-history-test',accepted_at=now(),delivered_at=now()
 WHERE buyer_email_batch_id=batch AND recipient='bela@example.com';
 UPDATE public.email_messages SET workflow_state='suppressed'
 WHERE buyer_email_batch_id=batch AND recipient='cyril@example.com';
 PERFORM public.maintain_buyer_email_internal();
 report:=public.buyer_email_command(actor,oc,'detail',jsonb_build_object('batchId',batch));
 PERFORM assert_eq(report#>>'{snapshot,content,ciphertext}','accepted fixture','accepted copy survives queue cleanup');
 PERFORM assert_eq(report#>>'{recipients,0,state}','delivery','provider delivery is visible per recipient');
 PERFORM assert_eq(report#>>'{recipients,1,state}','suppressed','skipped recipient keeps its actual state');
 PERFORM assert_true(report#>>'{recipients,0,stateAt}' IS NOT NULL,'delivery timestamp is visible');

 UPDATE public.buyer_email_batches SET expires_at=now()-interval '31 days' WHERE id=batch;
 report:=public.buyer_email_command(actor,oc,'detail',jsonb_build_object('batchId',batch));
 PERFORM assert_eq(report->'snapshot','null'::jsonb,'expired payload hidden before the next cleanup');
 PERFORM assert_eq(report->'recipients','[]'::jsonb,'expired addresses hidden before the next cleanup');
 PERFORM public.maintain_buyer_email_internal();
 PERFORM assert_true((SELECT sent_snapshot IS NULL FROM public.buyer_email_batches WHERE id=batch),'expired payload is erased');
 PERFORM assert_eq(public.buyer_email_command(actor,oc,'detail',jsonb_build_object('batchId',batch))#>>'{counts,delivered}',
  '1','retained aggregates stay readable');
END $$;
