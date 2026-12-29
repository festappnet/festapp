BEGIN;

CREATE FUNCTION pg_temp.export_actor(who uuid,sid uuid,method text DEFAULT 'password',level text DEFAULT 'aal1')
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM set_config('request.jwt.claim.sub',who::text,true);
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 PERFORM set_config('request.jwt.claims',jsonb_build_object('role','authenticated','sub',who,'session_id',sid,
  'aal',level,'exp',floor(extract(epoch FROM clock_timestamp()+interval '1 hour')),
  'amr',jsonb_build_array(jsonb_build_object('method',method,'timestamp',floor(extract(epoch FROM statement_timestamp())))))::text,true);
END $$;

CREATE FUNCTION pg_temp.export_denied(action text,payload jsonb,reason text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM public.webmail_export(action,payload);
 RAISE EXCEPTION 'Export unexpectedly accepted %',action;
EXCEPTION WHEN insufficient_privilege THEN
 IF SQLERRM<>reason THEN RAISE; END IF;
END $$;

DO $$
DECLARE
 org bigint; foreign_org bigint; actor uuid:=gen_random_uuid(); colleague uuid:=gen_random_uuid();
 box uuid:=gen_random_uuid(); foreign_box uuid:=gen_random_uuid(); primary_id uuid:=gen_random_uuid();
 proof_session uuid:=gen_random_uuid(); other_session uuid:=gen_random_uuid(); other_actor_session uuid:=gen_random_uuid();
 inbox_item uuid:=gen_random_uuid(); spam_item uuid:=gen_random_uuid(); draft_item uuid:=gen_random_uuid(); archived uuid:=gen_random_uuid();
 id uuid; lease uuid; challenge uuid; second_proof uuid; data jsonb; receipt jsonb; job jsonb;
 rows jsonb; proof_key text:=repeat('a',43); now_time timestamptz;
 counts jsonb:='{"selected":2,"original":1,"reconstructed":0,"skipped":1,"missingAttachments":0,"originalHeadersChecked":true}';
BEGIN
 IF has_table_privilege('authenticated','mail.webmail_exports','SELECT')
   OR has_table_privilege('service_role','mail.webmail_export_proofs','UPDATE')
   OR has_function_privilege('anon','public.webmail_export(text,jsonb)','EXECUTE')
   OR has_function_privilege('authenticated','public.webmail_export_worker(text,jsonb)','EXECUTE') THEN
  RAISE EXCEPTION 'Private export ownership escaped its RPC boundary';
 END IF;
 INSERT INTO public.organizations(title) VALUES('Archiv programu') RETURNING organizations.id INTO org;
 INSERT INTO public.organizations(title) VALUES('Jiná organizace') RETURNING organizations.id INTO foreign_org;
 INSERT INTO auth.users(id,email) VALUES(actor,org||'+jana@example.invalid'),(colleague,org||'+petr@example.invalid');
 INSERT INTO public.user_info(id,organization,email_readonly) VALUES(actor,org,'jana@example.invalid'),(colleague,org,'petr@example.invalid');
 INSERT INTO public.organization_users(organization,"user",is_admin) VALUES(org,colleague,true);
 INSERT INTO auth.sessions(id,user_id,aal) VALUES(primary_id,actor,'aal1'),(other_session,actor,'aal1'),(other_actor_session,colleague,'aal1');
 INSERT INTO mail.webmail_settings(organization,enabled,receive) VALUES(org,true,true),(foreign_org,true,true);
 INSERT INTO mail.webmail_boxes(id,organization,name,folders)
  VALUES(box,org,'Registrace','{}'),(foreign_box,foreign_org,'Jiná schránka','{}');
 INSERT INTO mail.webmail_domains(organization,domain) VALUES(org,'archive.example.invalid');
 INSERT INTO mail.webmail_addresses(address,mailbox,organization,is_primary)
  VALUES('program@archive.example.invalid',box,org,true);
 INSERT INTO mail.webmail_members(mailbox,actor,manage) VALUES(box,actor,false),(box,colleague,false);
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,changed_at,labels,raw_key,content)
  VALUES(box,inbox_item,inbox_item,'received','inbox','2026-12-01 02:00:00+00',ARRAY['Program'],'example-original','{}'),
   (box,spam_item,spam_item,'received','spam','2026-12-01 02:00:00+00','{}',NULL,'{}'),
   (box,draft_item,draft_item,'draft','trash','2026-12-01 02:00:00+00','{}',NULL,'{}'),
   (box,archived,archived,'received','Program','2026-12-01 02:00:00+00','{}',NULL,'{"gmailLabels":["Import"]}');

 data:=jsonb_build_object('organization',org,'mailboxId',box);
 PERFORM pg_temp.export_actor(actor,primary_id);
 PERFORM assert_eq(public.webmail_export('available',data),'false','A read-only member has no export section');
 PERFORM pg_temp.export_denied('list',data,'webmail_export_denied');
 PERFORM assert_true((public.webmail('attachment_scope',jsonb_build_object('mailboxId',box,'messageId',inbox_item,'raw',true))->>'ok')::boolean,
  'Shared reader still has their existing original download');
 PERFORM pg_temp.export_actor(colleague,other_actor_session);
 PERFORM assert_eq(public.webmail_export('available',data),'false','Organization administration alone does not grant export');
 PERFORM pg_temp.export_denied('access_set',data||jsonb_build_object('userId',colleague,'allowed',true),'webmail_export_denied');
 PERFORM public.webmail('member',data||jsonb_build_object('userId',actor,'manage',true,'sendAs','[]'::jsonb));
 PERFORM pg_temp.export_actor(actor,primary_id);
 PERFORM assert_eq(public.webmail_export('available',data),'true','An assigned mailbox manager can export');
 PERFORM pg_temp.export_denied('list',data||jsonb_build_object('organization',foreign_org),'webmail_export_denied');
 PERFORM pg_temp.export_denied('list',data||jsonb_build_object('organization',foreign_org,'mailboxId',foreign_box),'webmail_export_denied');
 PERFORM assert_true(public.webmail_export('folders',data) ? 'Program','A removed folder is available while it still contains visible mail');
 PERFORM assert_eq((public.webmail_export('begin_create',data||'{"scope":{}}')->>'total')::int,2,'Default includes retained custom folders and excludes spam and trashed drafts');
 PERFORM assert_eq((public.webmail_export('begin_create',data||'{"scope":{"folders":["spam","trash"]}}')->>'total')::int,1,'Explicit spam includes one message');
 receipt:=public.webmail_export('begin_create',data||'{"scope":{}}');
 PERFORM public.webmail_export('cancel_proof',jsonb_build_object('challenge',receipt->>'challenge'));
 PERFORM pg_temp.export_denied('bind_passkey',jsonb_build_object('challenge',receipt->>'challenge','codeChallenge',proof_key),
  'webmail_export_proof_required');
 receipt:=public.webmail_export('begin_create',data||'{"scope":{"folders":["inbox","Program"],"from":"2026-12-01","to":"2026-12-01"}}');
 PERFORM assert_eq((receipt->>'total')::int,2,'Preview is scoped to the requested UTC day');
 challenge:=(receipt->>'challenge')::uuid;
 PERFORM pg_temp.export_denied('create',data||jsonb_build_object('challenge',challenge),'webmail_export_proof_required');
 PERFORM pg_temp.export_denied('verify',jsonb_build_object('challenge',challenge),'webmail_export_proof_required');
 PERFORM public.webmail_export('bind_passkey',jsonb_build_object('challenge',challenge,'codeChallenge',proof_key));
 UPDATE mail.webmail_export_proofs SET requested_at=statement_timestamp()-interval '10 seconds' WHERE webmail_export_proofs.id=challenge;
 now_time:=statement_timestamp()-interval '1 second';
 INSERT INTO auth.sessions(id,user_id,created_at,updated_at,aal) VALUES(proof_session,actor,now_time,now_time,'aal1');
 INSERT INTO auth.mfa_amr_claims(id,session_id,created_at,updated_at,authentication_method)
  VALUES(gen_random_uuid(),proof_session,now_time,now_time,'passkey');
 INSERT INTO public.account_passkey_primary_proofs(session_id,organization,code_challenge) VALUES(proof_session,org,repeat('b',43));
 PERFORM pg_temp.export_actor(colleague,other_actor_session);
 PERFORM pg_temp.export_denied('verify',jsonb_build_object('challenge',challenge),'webmail_export_proof_required');
 PERFORM pg_temp.export_actor(actor,proof_session,'passkey');
 PERFORM pg_temp.export_denied('verify',jsonb_build_object('challenge',challenge),'webmail_export_proof_required');
 UPDATE public.account_passkey_primary_proofs SET code_challenge=proof_key WHERE session_id=proof_session;
 PERFORM public.webmail_export('verify',jsonb_build_object('challenge',challenge));
 PERFORM pg_temp.export_denied('verify',jsonb_build_object('challenge',challenge),'webmail_export_proof_required');
 PERFORM pg_temp.export_denied('create',data||jsonb_build_object('challenge',challenge),'webmail_export_proof_required');
 PERFORM pg_temp.export_actor(actor,primary_id);
 job:=public.webmail_export('create',data||jsonb_build_object('challenge',challenge,'scope','{"folders":["spam"]}'::jsonb));
 id:=(job->>'id')::uuid;
 PERFORM assert_eq(job->'scope',receipt->'scope','Creation uses the confirmed scope even when a caller supplies another');
 PERFORM assert_eq(public.webmail_export('create',data||jsonb_build_object('challenge',challenge))->>'id',id::text,'Create replay is idempotent');
 PERFORM pg_temp.export_denied('authorize',data||jsonb_build_object('exportId',id),'webmail_export_denied');

 -- A new arrival cannot enter the snapshot. A purged message never leaks to the Worker.
 INSERT INTO mail.webmail_items(mailbox,id,thread_id,kind,folder,changed_at,content)
  VALUES(box,gen_random_uuid(),gen_random_uuid(),'received','inbox','2026-12-01 04:00:00+00','{}');
 UPDATE mail.webmail_items SET purged_at=clock_timestamp(),deleted_at=clock_timestamp() WHERE mailbox=box AND webmail_items.id=archived;
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('request.jwt.claims','{"role":"service_role"}',true);
 receipt:=public.webmail_export_worker('claim',jsonb_build_object('id',id));
 lease:=(receipt->>'lease')::uuid;
 PERFORM assert_eq(public.webmail_export_worker('claim',jsonb_build_object('id',id)),NULL::jsonb,'Duplicate queue delivery cannot claim a live lease');
 PERFORM public.webmail_export_worker('fail',jsonb_build_object('id',id,'lease',lease,'reason','processing'));
 PERFORM assert_eq(public.webmail_export_worker('claim',jsonb_build_object('id',id)),NULL::jsonb,'Transient failures back off before another claim');
 PERFORM assert_eq(public.webmail_export_worker('page',jsonb_build_object('id',id,'lease',lease,'folder','inbox')),NULL::jsonb,'A failed lease cannot read message data');
 UPDATE mail.webmail_exports SET next_attempt_at=clock_timestamp() WHERE webmail_exports.id=(receipt->>'id')::uuid;
 receipt:=public.webmail_export_worker('claim',jsonb_build_object('id',id));
 lease:=(receipt->>'lease')::uuid;
 rows:=public.webmail_export_worker('page',jsonb_build_object('id',id,'lease',lease,'folder','inbox'));
 PERFORM assert_eq(jsonb_array_length(rows),1,'New mail does not move the cursor or enter the snapshot');
 PERFORM assert_eq(rows#>>'{0,source,rawKey}','example-original','Selection uses the stored item key');
 rows:=public.webmail_export_worker('page',jsonb_build_object('id',id,'lease',lease,'folder','Program'));
 PERFORM assert_eq(rows#>'{0,source}','null'::jsonb,'Purged item is in the manifest but unavailable');
 PERFORM assert_eq(public.webmail_export_worker('finish',jsonb_build_object('id',id,'lease',lease,'counts',counts)),
  '{"stored":true}','Partial outcome can be published after purge during processing');

 data:=data||jsonb_build_object('exportId',id);
 PERFORM pg_temp.export_actor(actor,primary_id);
 INSERT INTO security_monitoring.source_scope(organization,exports) VALUES(org,true);
 receipt:=public.webmail_export('authorize',data);
 PERFORM assert_eq(receipt->>'lease',lease::text,'The fresh creation proof is attached to this export and session');
 PERFORM assert_true(receipt ? 'downloadId','authorized request carries a separate opaque audit identity');
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM assert_eq(public.webmail_export_worker('download_result',jsonb_build_object(
   'downloadId',receipt->>'downloadId','state','stream_complete','bytes',253))->>'recorded','true','service records terminal outcome');
 PERFORM assert_eq(public.webmail_export_worker('download_result',jsonb_build_object(
   'downloadId',receipt->>'downloadId','state','stream_complete','bytes',253))->>'recorded','true','same observation replays');
 PERFORM assert_eq(public.webmail_export_worker('download_result',jsonb_build_object(
   'downloadId',receipt->>'downloadId','state','stream_cancelled','bytes',100))->>'recorded','false','outcome cannot be overwritten');
 PERFORM assert_true((SELECT count(*)=1 FROM security_monitoring.outbox WHERE organization=org
   AND kind='webmail_export' AND correlation=(receipt->>'downloadId')::uuid
   AND context @> '{"state":"stream_complete","bytes":253}'),'only one scoped off-host observation');
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 BEGIN
  UPDATE mail.webmail_exports e SET counts=e.counts-'originalHeadersChecked' WHERE e.id=(data->>'exportId')::uuid;
  PERFORM pg_temp.export_denied('authorize',data,'webmail_export_denied');
  RAISE SQLSTATE 'P0101';
 EXCEPTION WHEN SQLSTATE 'P0101' THEN NULL;
 END;
 PERFORM pg_temp.export_actor(actor,other_session);
 PERFORM pg_temp.export_denied('authorize',data,'webmail_export_proof_required');
 PERFORM pg_temp.export_actor(actor,primary_id);
 UPDATE mail.webmail_export_proofs SET verified_until=clock_timestamp()-interval '1 second' WHERE webmail_export_proofs.id=challenge;
 PERFORM pg_temp.export_denied('authorize',data,'webmail_export_proof_required');
 receipt:=public.webmail_export('begin_download',data);
 second_proof:=(receipt->>'challenge')::uuid;
 PERFORM pg_temp.export_actor(actor,proof_session,'passkey');
 PERFORM pg_temp.export_denied('verify',jsonb_build_object('challenge',second_proof),'webmail_export_proof_required');

 PERFORM pg_temp.export_actor(colleague,other_actor_session);
 rows:=public.webmail('organization_users',data||jsonb_build_object('query',actor))->0;
 rows:=public.webmail('user_mailboxes',data||jsonb_build_object('userId',actor,'expectedRevision',rows->>'revision',
  'grants',jsonb_build_array(jsonb_build_object('mailboxId',box,'manage',false,'sendAs','[]'::jsonb))));
 PERFORM pg_temp.export_actor(actor,primary_id);
 PERFORM pg_temp.export_denied('authorize',data,'webmail_export_denied');
 PERFORM pg_temp.export_actor(colleague,other_actor_session);
 PERFORM public.webmail('user_mailboxes',data||jsonb_build_object('userId',actor,'expectedRevision',rows->>'revision',
  'grants',jsonb_build_array(jsonb_build_object('mailboxId',box,'manage',true,'sendAs','[]'::jsonb))));
 PERFORM pg_temp.export_actor(actor,primary_id);
 PERFORM assert_eq(public.webmail_export('available',data),'true','A restored manager can create a new export');
 PERFORM pg_temp.export_denied('authorize',data,'webmail_export_denied');
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('request.jwt.claims','{"role":"service_role"}',true);
 PERFORM assert_eq(jsonb_array_length(public.webmail_export_worker('sweep','{}')->'delete'),2,'Revocation and the failed attempt schedule the ready archive for deletion');
END $$;

ROLLBACK;
