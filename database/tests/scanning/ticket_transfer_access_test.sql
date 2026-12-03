-- test-setup: database/tests/scanning/fixture.sql
BEGIN;
DO $$
DECLARE fixture jsonb:=public.scanner_test_fixture(2);
 occasion bigint:=(fixture->>'occasion')::bigint; form bigint:=(fixture->>'form')::bigint;
 v_ticket bigint:=(fixture#>>'{tickets,0}')::bigint; transfer uuid:=extensions.gen_random_uuid();
 scan_code text:=fixture->>'scan_code'; order_id bigint; org bigint;
 old_qr text; new_qr text:='new-'||extensions.gen_random_uuid();
 buyer_token text:=encode(extensions.gen_random_bytes(32),'hex');
 order_token text:=encode(extensions.gen_random_bytes(32),'hex'); old_wallet_hash text:=repeat('b',64);
 session jsonb; sid uuid; token text; snapshot jsonb; old_lookup jsonb; new_lookup jsonb; r jsonb;
 name_field bigint; wallet_ticket bigint; buyer_wallet_hash text:=encode(extensions.digest(buyer_token,'sha256'),'hex');
 old_apple_serial text:='festapp_'||repeat('3',64); new_apple_serial text:='festapp_'||repeat('4',64);
 old_apple_hash text:=repeat('d',64); new_apple_hash text:=repeat('f',64);
BEGIN
 SELECT opt."order" INTO STRICT order_id FROM eshop.order_product_ticket opt WHERE opt.ticket=v_ticket;
 SELECT o.organization INTO STRICT org FROM public.occasions o WHERE o.id=occasion;
 UPDATE public.occasions SET features='[{"code":"ticket","is_enabled":true}]' WHERE id=occasion;
 SELECT ticket_symbol INTO old_qr FROM eshop.tickets WHERE id=v_ticket;
 INSERT INTO eshop.ticket_wallet_integrations(organization,issuer,environment,publishing_ready,web_origin,
  apple_publishing_ready,apple_pass_type_identifier,apple_team_identifier)
 VALUES(org,'1234','test',true,'https://wallet.example.test',true,'pass.net.festapp.tickets','ABCDEF1234');
 INSERT INTO eshop.ticket_wallet_capabilities(ticket_id,organization,occasion,order_id,token_hash,sealed,
   recipient,message_id,expires_at)
 VALUES(v_ticket,org,occasion,order_id,old_wallet_hash,'{}','puvodni.drzitel@example.test',
   extensions.gen_random_uuid(),now()+interval '2 days');

 PERFORM public.issue_order_overview_internal(order_id,jsonb_build_object(
   'tokenHash',encode(extensions.digest(order_token,'sha256'),'hex'),
   'contentHash',repeat('a',64),'sealed','{}'::jsonb),extensions.gen_random_uuid());
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 r:=public.register_apple_ticket_wallet(old_wallet_hash,old_apple_serial,'pass.net.festapp.tickets','ABCDEF1234',old_apple_hash,'{}');
 PERFORM assert_eq(r#>>'{projection,ticket,ticket_symbol}',old_qr,'old Apple pass starts with original QR');
 r:=public.claim_ticket_wallet(v_ticket,'1234.old_ticket','1234.event');
 PERFORM assert_true(r IS NOT NULL,'old Google identity exists before transfer');
 PERFORM public.finish_ticket_wallet((r->>'ticketId')::bigint,(r->>'lease')::uuid,true);
 PERFORM assert_eq(public.get_customer_ticket_document_data_v1(order_token,order_id,v_ticket)#>>'{ticket,ticket_symbol}',
   old_qr,'original customer can read the original ticket');
 PERFORM assert_true(public.get_customer_ticket_document_data_v1(repeat('e',64),order_id,v_ticket) IS NULL,
   'foreign order token never authorizes rendering');

 session:=public.open_scanner_session(scan_code);
 sid:=(session#>>'{data,session_id}')::uuid;token:=session#>>'{data,token}';
 old_lookup:=public.lookup_scanner_ticket(sid,token,old_qr);
 PERFORM assert_eq(old_lookup->>'code','200','original QR valid before transfer');
 snapshot:=public.prepare_scanner_snapshot(sid,token);
 PERFORM assert_eq(snapshot->>'code','200','offline grant captured');
 BEGIN
  PERFORM public.ticket_transfer_assert_offline_safe_internal(v_ticket);
  PERFORM assert_fail('active offline grant must fence transfer');
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM<>'TICKET_TRANSFER_OFFLINE_GRANT_ACTIVE' THEN RAISE; END IF;
 END;

 UPDATE public.scanner_snapshots SET expires_at=now()-interval '1 minute',created_at=now()-interval '2 minutes'
 WHERE session_id=sid;
 PERFORM public.ticket_transfer_assert_offline_safe_internal(v_ticket);
 INSERT INTO eshop.ticket_transfers(id,ticket_id,order_id,form_id,organization_id,occasion_id,
   method,state,buyer_email,gross,fee,currency,accepted_at,completed_at,expires_at,buyer_token_hash)
 VALUES(transfer,v_ticket,order_id,form,org,occasion,'free','completed','nova.drzetelka@example.test',
   0,0,'CZK',now(),now(),now()+interval '1 hour',encode(extensions.digest(buyer_token,'sha256'),'hex'));
 UPDATE eshop.tickets SET ticket_symbol=new_qr,updated_at=clock_timestamp() WHERE id=v_ticket;
 PERFORM public.ticket_transfer_revoke_wallet_internal(v_ticket);
 PERFORM public.prepare_ticket_transfer_wallet_internal(transfer);
 PERFORM public.prepare_ticket_transfer_wallet_internal(transfer);
 SELECT c.ticket_id INTO STRICT wallet_ticket FROM eshop.ticket_wallet_capabilities c WHERE c.transfer_id=transfer;
 PERFORM assert_true(wallet_ticket<>v_ticket,'the new holder receives a distinct provider identity');
 PERFORM assert_eq(public.ticket_transfer_buyer_wallet_internal(transfer),'https://wallet.example.test','buyer can open wallet chooser');
 r:=public.ticket_wallet_scope_internal(buyer_wallet_hash);
 PERFORM assert_eq((r->>'ticketId')::bigint,wallet_ticket,'recipient wallet context uses newly reserved identity');
 PERFORM assert_eq(r#>>'{projection,ticket,ticket_symbol}',new_qr,'recipient wallet receives only the new QR');
 r:=public.get_apple_ticket_wallet('pass.net.festapp.tickets',old_apple_serial,old_apple_hash);
 PERFORM assert_eq(r#>>'{projection,state}','INACTIVE','old Apple serial is inactive');
 PERFORM assert_eq(r#>>'{projection,ticket,ticket_symbol}',old_qr,'old Apple serial keeps only revoked barcode');
 r:=public.register_apple_ticket_wallet(buyer_wallet_hash,new_apple_serial,'pass.net.festapp.tickets','ABCDEF1234',new_apple_hash,'{}');
 PERFORM assert_eq(r#>>'{projection,ticket,ticket_symbol}',new_qr,'new Apple serial receives the replacement QR');
 r:=public.claim_ticket_wallet(wallet_ticket,'1234.new_ticket','1234.event');
 IF r->>'kind'='class' THEN
  PERFORM public.finish_ticket_wallet((r->>'ticketId')::bigint,(r->>'lease')::uuid,true);
  r:=public.claim_ticket_wallet(wallet_ticket);
 END IF;
 PERFORM assert_eq(r->>'objectId','1234.new_ticket','Google Save claims only the new provider object');
 PERFORM assert_eq(r#>>'{projection,ticket,ticket_symbol}',new_qr,'new Google object receives the replacement QR');
 PERFORM public.finish_ticket_wallet((r->>'ticketId')::bigint,(r->>'lease')::uuid,true);
 r:=public.claim_ticket_wallet(v_ticket);
 PERFORM assert_eq(r->>'objectId','1234.old_ticket','old Google worker still addresses its original object');
 PERFORM assert_eq(r#>>'{projection,state}','INACTIVE','old Google object is scheduled inactive');
 PERFORM assert_true(r#>>'{projection,ticket,ticket_symbol}' IS NULL,'old Google worker cannot receive the replacement QR');
 PERFORM assert_eq(public.ticket_wallet_state_internal(v_ticket),'INACTIVE','old Wallet state is inactive');
 PERFORM assert_true(public.ticket_wallet_projection_internal(v_ticket)#>>'{ticket,ticket_symbol}' IS NULL,
   'old Wallet object can never receive the new QR');
 PERFORM assert_true(public.ticket_wallet_scope_internal(old_wallet_hash) IS NULL,
   'previous Wallet link no longer resolves');
 PERFORM assert_true(public.get_customer_ticket_document_data_v1(order_token,order_id,v_ticket) IS NULL,
   'original bearer cannot download transferred document');
 PERFORM assert_eq(public.get_order_delivery_tickets_v1(order_id),'[]'::jsonb,'original order email cannot include transferred QR');
 r:=public.get_customer_order_overview(order_token,order_id);
 PERFORM assert_eq(r->>'code','200','original order history remains visible');
 PERFORM assert_eq(r#>'{orders,0,tickets}','[]'::jsonb,'transferred document removed from original order');
 PERFORM assert_true(r#>>'{people,0,symbol}' IS NULL,'rotated QR hidden in original order person details');
 INSERT INTO public.form_fields(form,type,title,is_ticket_field)
 VALUES(form,'name','Jméno držitele',true) RETURNING id INTO name_field;
 UPDATE eshop.tickets SET data=jsonb_build_object('fields',jsonb_build_array(
  jsonb_build_object(name_field::text,'Jméno původního držitele'))) WHERE id=v_ticket;
 PERFORM assert_eq(public.customer_ticket_label_internal(v_ticket,form),'Jméno původního držitele',
   'the old order may still identify its original holder');
 r:=public.ticket_transfer_buyer_gateway('status',buyer_token);
 PERFORM assert_eq(r->>'ticketLabel','Vstup do hlavního sálu',
   'recipient invitation shows the product instead of the original holder name');
 r:=public.ticket_transfer_buyer_gateway('download',buyer_token);
 PERFORM assert_eq(r#>>'{ticket,ticket_symbol}',new_qr,'recipient token downloads rotated document');
 PERFORM assert_eq(r->'order_data','{}'::jsonb,'recipient render excludes original purchase names');
 BEGIN
  PERFORM public.ticket_transfer_buyer_gateway('download',order_token);
  PERFORM assert_fail('original order token must not authorize recipient rendering');
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;

 PERFORM assert_eq(public.lookup_scanner_ticket(sid,token,old_qr)->>'code','404','old QR stopped resolving');
 new_lookup:=public.lookup_scanner_ticket(sid,token,new_qr);
 PERFORM assert_eq(new_lookup->>'code','200','new QR resolves in online scanner');
 PERFORM assert_eq(new_lookup#>>'{data,online_required}','true','new QR requires an online check');
 snapshot:=public.prepare_scanner_snapshot(sid,token);
 PERFORM assert_eq(snapshot#>>'{data,ticket_count}','1','fresh offline snapshot excludes only the transferred ticket');
 r:=public.sync_scanner_operations(sid,token,jsonb_build_array(jsonb_build_object(
  'operation_id',extensions.gen_random_uuid(),'origin_session_id',sid,'ticket_id',v_ticket,
  'action','admit_ticket','eligibility_fingerprint',old_lookup#>>'{data,eligibility_fingerprint}',
  'settings_revision',1,'captured_at',now())));
 PERFORM assert_eq(r#>>'{data,0,reason}','eligibility_changed','cached online QR proof fenced by rotated identity');
 PERFORM assert_eq(public.update_ticket_to_used(v_ticket,scan_code)->>'code','409','legacy ID-only confirm blocked');
 PERFORM assert_eq(public.confirm_ticket_to_used_v1(v_ticket,scan_code,old_qr)->>'code','409','old native QR proof rejected');
 PERFORM assert_eq(public.confirm_ticket_to_used_v1(v_ticket,scan_code,new_qr)->>'code','200','new native QR proof accepted');
END $$;
ROLLBACK;
