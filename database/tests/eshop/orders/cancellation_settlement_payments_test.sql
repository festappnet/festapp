-- test-setup: database/tests/helpers/payment_lifecycle_fixture.sql
-- test-setup: database/tests/helpers/refund_operation_fixture.sql
UPDATE public.email_capacity SET paused=true,worker_url=NULL;

DO $$
DECLARE x jsonb:=pg_temp.refund_fixture(); config jsonb; checkout jsonb; quote jsonb; r jsonb;
 unit_id bigint:=(x->>'unit')::bigint; occasion_id bigint:=(x->>'occasion')::bigint;
 v_order_id bigint; ticket_ids bigint[]; movement bigint; late_movement bigint; v_case uuid:=gen_random_uuid();
 refund_id uuid:=gen_random_uuid(); payment eshop.payment_info; p jsonb; input jsonb; price_lines jsonb;
 code_id bigint; start_at timestamptz; recipient text:=public.canonical_payment_reference_account_internal('1234/2010');
BEGIN
 start_at:=((now() AT TIME ZONE 'Europe/Prague')::date+interval '30 days 18 hours') AT TIME ZONE 'Europe/Prague';
 UPDATE public.occasions SET start_time=start_at,end_time=start_at+interval '2 days',
  features=features||'[{"code":"discount_codes","is_enabled":true},
    {"code":"deposit","is_enabled":true,"deposit_mode":"virtual"}]' WHERE id=occasion_id;
 UPDATE eshop.products SET data=coalesce(data,'{}')||'{"meta_surcharge":{"amount":170}}'
  WHERE id=(x->>'product')::bigint;
 config:='{"name":"Podmínky vzdělávacích akcí","scope":"unit","formIds":[],"timezone":"Europe/Prague",
   "startSource":"occasion","basis":"net","currency":"CZK","dueDays":14,
   "reasons":{"withdrawal":"bands"},"bands":[{"from":0,"to":35,"method":"percent","value":50}]}'
  ||jsonb_build_object('fxMode','contract','fixingDate',(now() AT TIME ZONE 'Europe/Prague')::date,
       'fixedRate',25,'fixingEvidence','Sjednaný kurz pro zkoušku');
 SET LOCAL ROLE authenticated;
 PERFORM public.publish_cancellation_policy(unit_id,0,now(),config);
 code_id:=(public.save_discount_code(occasion_id,'{"code":"WORKSHOP15","kind":"percent","value":1500,"isActive":true}')->>'id')::bigint;
 RESET ROLE;
 checkout:=jsonb_build_object('form',(SELECT key FROM public.forms WHERE id=(x->>'form')::bigint),
   'email','workshop-'||gen_random_uuid()||'@example.invalid','discount','{"code":"WORKSHOP15"}'::jsonb,
   'ticket',(SELECT jsonb_agg(jsonb_build_object('fields',jsonb_build_array(jsonb_build_object('product_type',x->'product'))))
    FROM generate_series(1,2)));
 SET LOCAL ROLE authenticated;
 quote:=public.quote_order_discount(checkout);
 checkout:=jsonb_set(checkout,'{discount,fingerprint}',quote#>'{quote,fingerprint}');
 r:=public.create_ticket_order_client_sync_v1(checkout,gen_random_uuid(),gen_random_uuid());
 RESET ROLE;
 ASSERT r->>'status'='applied',r::text;
 v_order_id:=(r#>>'{data,order,id}')::bigint;
 SELECT * INTO STRICT payment FROM eshop.payment_info WHERE id=(SELECT o.payment_info FROM eshop.orders o WHERE o.id=v_order_id);
 SELECT array_agg(id ORDER BY id) INTO ticket_ids FROM public.get_order_tickets_internal(v_order_id);
 x:=x||jsonb_build_object('order',v_order_id,'payment',payment.id,'variableSymbol',payment.variable_symbol::text);
 ASSERT (SELECT (lines#>>'{0,net}')::numeric=850 AND (lines#>>'{0,discounts,0,source}')::bigint=code_id
         AND lines#>>'{0,onSite,currency}'='EUR' AND (lines#>>'{0,onSite,amount}')::numeric=170
         FROM eshop.cancellation_contracts c WHERE c.order_id=v_order_id);
 UPDATE eshop.products SET data=data||'{"meta_surcharge":{"amount":9999,"currency":"EUR"}}'
  WHERE id=(x->>'product')::bigint;
 SET LOCAL ROLE authenticated;
 p:=public.preview_cancellation_settlement(v_order_id,jsonb_build_object('effectiveAt',now(),'reason','withdrawal'));
 ASSERT (p->>'paid')::numeric=0 AND (p->>'confirmedBalance')::numeric=5100,p::text;
 ASSERT (p->>'calculationBasisAmount')::numeric=10200 AND
   (p#>>'{emailSnapshot,onSiteCharges,0,convertedAmount}')::numeric=8500,p::text;
 RESET ROLE;
 -- Existing contracts did not explicitly capture the on-site field.
 UPDATE eshop.cancellation_contracts c SET lines=(SELECT jsonb_agg(j-'onSite' ORDER BY n)
  FROM jsonb_array_elements(c.lines) WITH ORDINALITY AS l(j,n)) WHERE order_id=v_order_id;
 SET LOCAL ROLE authenticated;
 p:=public.preview_cancellation_settlement(v_order_id,jsonb_build_object('effectiveAt',now(),'reason','withdrawal',
   'tickets',ARRAY[ticket_ids[1]]));
 ASSERT (p->>'confirmedBalance')::numeric=2550 AND (p->>'paid')::numeric=0
   AND (p#>>'{onSiteCharges,0,amount}')::numeric=170,p::text;
 RESET ROLE;
 UPDATE eshop.discount_codes SET is_active=false,value=2500 WHERE id=code_id;
 movement:=pg_temp.payment_pair(x,1400);
 price_lines:=(SELECT jsonb_agg(jsonb_build_object('ticket',id,'currency','CZK','gross',1100,'net',850,
  'discounts',jsonb_build_array(jsonb_build_object('type','price','source','Původní skupinová nabídka','amount',100),
  jsonb_build_object('type','code','source',code_id,'amount',150)))) FROM unnest(ticket_ids) id);

 SET LOCAL ROLE authenticated;
 ASSERT public.record_cancellation_contract_addendum(v_order_id,0,start_at,price_lines,'Potvrzení sjednané ceny')=1;
 input:=jsonb_build_object('effectiveAt',now(),'reason','withdrawal','tickets',ARRAY[ticket_ids[1]],
  'allocations',jsonb_build_object(movement::text,550),'allocationEvidence','Rozpis původní úhrady','allocationConfirmed',true);
 p:=public.preview_cancellation_settlement(v_order_id,input);
 ASSERT (p->>'fee')::numeric=425 AND (p->>'balance')::numeric=-125,p::text;
 r:=public.confirm_cancellation_settlement(v_order_id,input,p->>'fingerprint',v_case);
 ASSERT (r->>'balance')::numeric=-125,r::text;
 RESET ROLE;
 ASSERT (SELECT t.state='storno' FROM eshop.tickets t WHERE t.id=ticket_ids[1]);
 ASSERT (SELECT t.state='paid' FROM eshop.tickets t WHERE t.id=ticket_ids[2]);
 ASSERT (SELECT o.price=850 FROM eshop.orders o WHERE o.id=v_order_id);
 ASSERT public.cancellation_participation_delta_internal(payment.id)=-550;

 SET LOCAL ROLE authenticated;
 input:=jsonb_build_object('operation','prepare_refund','orderId',v_order_id,
  'method','bank','amount','125','cancellationCase',v_case,'cancellationRevision',1,
  'recipientIban',recipient,'recipientName','Zákazník');
 ASSERT (public.preview_payment_operation(input)#>>'{preview,availableAfter}')::numeric=0;
 r:=public.command_payment_operation(input,refund_id);
 ASSERT public.get_payment_operation_context(v_order_id)#>>'{context,requests,0,cancellationCase}'=v_case::text;
 RESET ROLE;
 ASSERT (SELECT status='pending' FROM eshop.refund_requests WHERE id=refund_id),r::text;
 ASSERT (public.cancellation_case_balance_internal(v_case)->>'pending')::numeric=125;
 input:=jsonb_build_object('allocationConfirmed',true);
 SET LOCAL ROLE authenticated;
 p:=public.preview_cancellation_settlement(v_order_id,input,v_case);
 RESET ROLE;
 r:=pg_temp.refund_bank_event(x,390,100000);
 SELECT id INTO STRICT late_movement FROM eshop.transactions WHERE payment_info=payment.id AND amount=1000;
 ASSERT public.cancellation_case_balance_internal(v_case)->'needsReview'='true';
 ASSERT public.cancellation_has_pending_allocation_internal(payment.id);
 ASSERT public.cancellation_participation_delta_internal(payment.id)=-1550;
 ASSERT (public.cancellation_case_balance_internal(v_case)->>'balance')::numeric=-125;
 SET LOCAL ROLE authenticated;
 BEGIN
  PERFORM public.confirm_cancellation_settlement(v_order_id,input,p->>'fingerprint',gen_random_uuid(),v_case);
  RAISE EXCEPTION 'a new bank movement did not stale the preview';
 EXCEPTION WHEN serialization_failure THEN NULL; END;
 input:=input||jsonb_build_object('allocations',jsonb_build_object(late_movement::text,1000),
   'allocationEvidence','Doložená pozdní úhrada určená pro stornovanou osobu');
 p:=public.preview_cancellation_settlement(v_order_id,input,v_case);
 ASSERT (p->>'confirmedBalance')::numeric=-1125 AND (p->>'availableRefund')::numeric=1000,p::text;
 r:=public.confirm_cancellation_settlement(v_order_id,input,p->>'fingerprint',gen_random_uuid(),v_case);
 RESET ROLE;
 ASSERT r->>'revision'='2',r::text;
 ASSERT NOT public.cancellation_has_pending_allocation_internal(payment.id);
 r:=pg_temp.refund_bank_event(x,391,-12500);
 ASSERT r#>>'{refund,matched}'='true',r::text;
 ASSERT (public.cancellation_case_balance_internal(v_case)->>'balance')::numeric=-1000;
 ASSERT (public.cancellation_case_balance_internal(v_case)->>'pending')::numeric=0;
 ASSERT (SELECT t.state='paid' FROM eshop.tickets t WHERE t.id=ticket_ids[2]);
 ASSERT (SELECT count(*)=2 FROM public.email_messages m WHERE m.order_id=v_order_id AND m.message_kind='order_storno');
 ASSERT (SELECT m.workflow_state='cancelled' FROM public.email_messages m
         WHERE m.order_id=v_order_id AND m.data#>>'{cancellationSettlement,revision}'='1');
 -- The last cancellation uses only the remaining allocation of the original
 -- payment. The previous case keeps both its refund and its late allocation.
 input:=jsonb_build_object('effectiveAt',now(),'reason','withdrawal',
  'allocations',jsonb_build_object(movement::text,850),'allocationConfirmed',true,
  'allocationEvidence','Zbývající podíl původní úhrady');
 SET LOCAL ROLE authenticated;
 p:=public.preview_cancellation_settlement(v_order_id,input);
 ASSERT (p->>'confirmedBalance')::numeric=-425 AND p->'full'='true',p::text;
 r:=public.confirm_cancellation_settlement(v_order_id,input,p->>'fingerprint',gen_random_uuid());
 RESET ROLE;
 ASSERT (SELECT state='storno' FROM eshop.orders WHERE id=v_order_id);
 ASSERT (public.cancellation_case_balance_internal(v_case)->>'balance')::numeric=-1000;
 ASSERT (SELECT sum(amount)=1400 FROM eshop.cancellation_movement_allocations WHERE transaction_id=movement);
 -- Cash can be recorded separately while money remains reserved for both cases.
 input:=jsonb_build_object('operation','prepare_refund','orderId',v_order_id,'method','cash',
  'amount','80','currency','CZK','receivedAt',now(),'additionalRefund',true);
 SET LOCAL ROLE authenticated;
 ASSERT (public.get_cancellation_context(v_order_id)->>'additionalRefundAvailable')::numeric=850;
 BEGIN
  PERFORM public.preview_payment_operation(input||'{"amount":"850.01"}');
  RAISE EXCEPTION 'a discretionary refund consumed a confirmed obligation';
 EXCEPTION WHEN SQLSTATE 'PT409' THEN ASSERT SQLERRM='CANCELLATION_REFUND_LIMIT'; END;
 r:=public.preview_payment_operation(input);
 ASSERT r#>>'{preview,lifecyclePreserved}'='true';
 ASSERT (r#>>'{preview,availableAfter}')::numeric=770;
 r:=public.command_payment_operation(input,gen_random_uuid());
 RESET ROLE;
 ASSERT r->>'nextAction'='recorded' OR r#>>'{data,nextAction}'='recorded',r::text;
 ASSERT (SELECT count(*)=1 FROM eshop.refund_requests rr
         WHERE rr.order_id=v_order_id AND rr.method='cash' AND rr.amount=80 AND rr.status='succeeded'
         AND rr.payload->'additionalRefund'='true'::jsonb
         AND NOT EXISTS(SELECT 1 FROM eshop.cancellation_refund_links link WHERE link.request_id=rr.id));
 ASSERT (public.cancellation_case_balance_internal(v_case)->>'sourceRefundAmount')::numeric=1000;
 ASSERT (SELECT count(*)=2 FROM eshop.cancellation_revisions WHERE case_id=v_case);
 ASSERT (SELECT state='storno' FROM eshop.orders WHERE id=v_order_id);
 input:=input||jsonb_build_object('method','bank','amount','45',
  'recipientIban',recipient,'recipientName','Zákazník');
 SET LOCAL ROLE authenticated;
 r:=public.command_payment_operation(input,gen_random_uuid());
 ASSERT (public.get_cancellation_context(v_order_id)->>'additionalRefundAvailable')::numeric=725;
 RESET ROLE;
 ASSERT r#>>'{request,status}'='pending' OR r#>>'{data,request,status}'='pending',r::text;
 ASSERT (public.cancellation_case_balance_internal(v_case)->>'pending')::numeric=0;
 ASSERT (public.cancellation_case_balance_internal(v_case)->>'sourceRefundAmount')::numeric=1000;
END $$;

DO $$
DECLARE x jsonb:=pg_temp.refund_fixture(); unit_id bigint:=(x->>'unit')::bigint; v_order bigint:=(x->>'order')::bigint;
 v_case uuid:=gen_random_uuid(); tz_today date:=(now() AT TIME ZONE 'Europe/Prague')::date;
 preview jsonb; automatic jsonb; input jsonb; result jsonb; instruction eshop.cancellation_payment_instructions; symbol text;
BEGIN
 INSERT INTO eshop.cancellation_cnb_rates(requested_on,fixing_on,units,rate,source)
 VALUES(tz_today,tz_today,1,25,'CNB_API') ON CONFLICT(requested_on) DO UPDATE SET rate=25,units=1;
 UPDATE public.occasions SET start_time=now()+interval '8 days' WHERE id=(x->>'occasion')::bigint;
 PERFORM public.publish_cancellation_policy(unit_id,0,now(),
  '{"name":"Testovací pouť","scope":"unit","formIds":[],"timezone":"Europe/Prague","startSource":"occasion",
    "currency":"EUR","collectionCurrency":"EUR","basis":"gross","dueDays":14,"fallbackDays":0,
    "reasons":{"withdrawal":"bands"},"bands":[{"from":0,"to":31,"method":"percent","value":100}]}');
 PERFORM public.capture_cancellation_contract_internal(v_order,now());
 UPDATE eshop.cancellation_contracts SET lines=jsonb_build_array(jsonb_build_object(
  'ticket',(x->>'ticket')::bigint,'currency','EUR','gross',100,'net',100,'discounts','[]'::jsonb))
 WHERE order_id=v_order;
 input:=jsonb_build_object('reason','withdrawal','effectiveAt',now());
 SET LOCAL ROLE authenticated;
 preview:=public.preview_cancellation_settlement(v_order,input);
 ASSERT (preview->>'confirmedBalance')::numeric=1500 AND (preview->>'collectionAmount')::numeric=1500
   AND preview->>'collectionCurrency'='CZK',preview::text;
 automatic:=preview;
 BEGIN
  PERFORM public.preview_cancellation_settlement(v_order,input||'{"manualFxRate":"0"}');
  RAISE EXCEPTION 'zero exchange rate accepted';
 EXCEPTION WHEN invalid_parameter_value THEN ASSERT SQLERRM='CANCELLATION_MANUAL_RATE_INVALID'; END;
 input:=input||'{"manualFxRate":"20"}';
 BEGIN
  PERFORM public.confirm_cancellation_settlement(v_order,input,automatic->>'fingerprint',v_case);
  RAISE EXCEPTION 'modified rate accepted with the automatic preview fingerprint';
 EXCEPTION WHEN serialization_failure THEN ASSERT SQLERRM='CANCELLATION_PREVIEW_CHANGED'; END;
 preview:=public.preview_cancellation_settlement(v_order,input);
 ASSERT preview#>>'{fx,mode}'='manual' AND (preview#>>'{fx,rate}')::numeric=20
   AND (preview->>'collectionAmount')::numeric=1000 AND preview->>'currency'='CZK'
   AND (preview#>>'{fxConversions,0,toAmount}')::numeric=2000,preview::text;
 result:=public.confirm_cancellation_settlement(v_order,input,preview->>'fingerprint',v_case);
 RESET ROLE;
 SELECT * INTO STRICT instruction FROM eshop.cancellation_payment_instructions WHERE case_id=v_case AND revision=1;
 symbol:=instruction.details->>'variableSymbol';
 ASSERT instruction.details->>'currency'='CZK' AND (instruction.details->>'amount')::numeric=1000,instruction.details::text;
 ASSERT symbol IS DISTINCT FROM x->>'variableSymbol';
 ASSERT (SELECT data#>'{cancellationSettlement,payment}'=instruction.details FROM public.email_messages WHERE order_id=v_order AND message_kind='order_storno');
 ASSERT (SELECT data#>>'{cancellationSettlement,fx,mode}'='manual' AND
   (data#>>'{cancellationSettlement,fx,rate}')::numeric=20 FROM public.email_messages WHERE order_id=v_order AND message_kind='order_storno');
 result:=pg_temp.refund_bank_event(x,392,100000,symbol);
 ASSERT (SELECT paid=1000 AND currency_code='CZK' FROM eshop.payment_info WHERE id=instruction.payment_info_id),result::text;
 ASSERT (public.cancellation_case_balance_internal(v_case)->>'balance')::numeric=0;
 ASSERT (SELECT state='storno' FROM eshop.orders WHERE id=v_order);
 SET LOCAL ROLE authenticated;
 preview:=public.preview_cancellation_settlement(v_order,'{}',v_case);
 ASSERT public.get_cancellation_context(v_order)#>>'{cases,0,revisions,0,fx,mode}'='manual';
 RESET ROLE;
 ASSERT preview#>>'{fx,mode}'='manual' AND (preview#>>'{fx,rate}')::numeric=20,preview::text;
END $$;

-- A checkout using the legacy bank reference allocator still collects its
-- cancellation fee on the same account, with a different reference.
DO $$
DECLARE fixture jsonb:=pg_temp.payment_fixture(200); v_order bigint:=(fixture->>'order')::bigint;
 v_bank bigint:=(fixture->>'bank')::bigint; v_original eshop.payment_info;
 v_case uuid:=gen_random_uuid(); v_unit bigint; preview jsonb; input jsonb; result jsonb;
 instruction eshop.cancellation_payment_instructions; snapshot jsonb;
BEGIN
 SELECT unit INTO STRICT v_unit FROM public.occasions WHERE id=(fixture->>'occasion')::bigint;
 UPDATE public.occasions SET start_time=now()+interval '8 days' WHERE id=(fixture->>'occasion')::bigint;
 UPDATE eshop.bank_accounts SET account_number=v_bank::text||'/2010' WHERE id=v_bank;
 SELECT * INTO STRICT v_original FROM eshop.payment_info WHERE id=(fixture->>'payment')::bigint;
 ASSERT v_original.bank_account=v_bank AND v_original.variable_symbol IS NOT NULL;
 ASSERT NOT public.payment_reference_scope_enabled_internal((fixture->>'form')::bigint);
 PERFORM public.publish_cancellation_policy(v_unit,0,now(),
  '{"name":"Zkušební podmínky","scope":"unit","formIds":[],"timezone":"Europe/Prague",
    "startSource":"occasion","currency":"CZK","basis":"net","dueDays":14,
    "reasons":{"withdrawal":"bands"},"bands":[{"from":0,"to":31,"method":"percent","value":50}]}');
 PERFORM public.capture_cancellation_contract_internal(v_order,now());
 input:=jsonb_build_object('reason','withdrawal','effectiveAt',now());
 SET LOCAL ROLE authenticated;
 preview:=public.preview_cancellation_settlement(v_order,input);
 ASSERT (preview->>'collectionAccountId')::bigint=v_bank AND (preview->>'confirmedBalance')::numeric=500,preview::text;
 ASSERT (preview#>>'{emailSnapshot,payment,amount}')::numeric=500
   AND preview#>>'{emailSnapshot,payment,account}'=v_bank::text||'/2010'
   AND preview#>>'{emailSnapshot,payment,variableSymbol}' IS NULL,preview::text;
 RESET ROLE;
 ASSERT NOT EXISTS(SELECT 1 FROM eshop.cancellation_payment_instructions WHERE case_id=v_case);
 ASSERT NOT EXISTS(SELECT 1 FROM public.email_messages WHERE order_id=v_order AND message_kind='order_storno');
 SET LOCAL ROLE authenticated;
 result:=public.confirm_cancellation_settlement(v_order,input,preview->>'fingerprint',v_case);
 RESET ROLE;
 SELECT * INTO STRICT instruction FROM eshop.cancellation_payment_instructions WHERE case_id=v_case AND revision=1;
 ASSERT (SELECT bank_account=v_bank AND variable_symbol<>v_original.variable_symbol AND amount=500
         FROM eshop.payment_info WHERE id=instruction.payment_info_id);
 SELECT data->'cancellationSettlement' INTO STRICT snapshot FROM public.email_messages
 WHERE order_id=v_order AND message_kind='order_storno';
 ASSERT snapshot->'payment'=instruction.details AND (snapshot->>'calculatedFee')::numeric=500
   AND (snapshot->>'calculationBasisAmount')::numeric=1000 AND (snapshot#>>'{band,value}')::numeric=50,snapshot::text;
 ASSERT (snapshot-ARRAY['caseId','payment'])=((preview->'emailSnapshot')-ARRAY['caseId','payment']),snapshot::text;
 ASSERT ((snapshot->'payment')-ARRAY['variableSymbol','creditorReference'])=(preview#>'{emailSnapshot,payment}'),snapshot::text;
 ASSERT (SELECT state='storno' FROM eshop.orders WHERE id=v_order);
END $$;

-- Accounting approval releases one verified replacement request and one email.
DO $$
DECLARE fixture jsonb:=pg_temp.payment_fixture(200); v_order bigint:=(fixture->>'order')::bigint;
 v_bank bigint:=(fixture->>'bank')::bigint; v_case uuid:=gen_random_uuid(); v_unit bigint;
 preview jsonb; input jsonb; result jsonb; message jsonb; snapshot jsonb; job jsonb;
BEGIN
 SELECT unit INTO STRICT v_unit FROM public.occasions WHERE id=(fixture->>'occasion')::bigint;
 UPDATE public.occasions SET title='Silvestrovská pouť',start_time=now()+interval '8 days'
 WHERE id=(fixture->>'occasion')::bigint;
 UPDATE eshop.bank_accounts SET account_number=public.canonical_payment_reference_account_internal(v_bank::text||'/2010') WHERE id=v_bank;
 INSERT INTO eshop.external_services(unit,type,data) VALUES(v_unit,'FAKTUROID','{"slug":"fixture","subject_id":1,"cancellation_collection_enabled":true}');
 UPDATE eshop.orders SET data=data||'{"fakturoid_invoice_id":"test-invoice"}'::jsonb WHERE id=v_order;
 PERFORM pg_temp.payment_pair(fixture,200);
 PERFORM public.publish_cancellation_policy(v_unit,0,now(),
  '{"name":"Zkušební podmínky","scope":"unit","formIds":[],"timezone":"Europe/Prague",
    "startSource":"occasion","currency":"CZK","basis":"net","dueDays":14,
    "reasons":{"withdrawal":"bands"},"bands":[{"from":0,"to":31,"method":"percent","value":50}]}');
 PERFORM public.capture_cancellation_contract_internal(v_order,now());
 input:=jsonb_build_object('reason','withdrawal','effectiveAt',now());
 SET LOCAL ROLE authenticated;
 preview:=public.preview_cancellation_settlement(v_order,input);
 ASSERT (preview->>'invoiceWaitsForAccounting')::boolean AND preview->>'prepareInvoice'='false'
   AND (preview->>'confirmedBalance')::numeric=300,preview::text;
 result:=public.confirm_cancellation_settlement(v_order,input,preview->>'fingerprint',v_case);
 RESET ROLE;
 ASSERT NOT EXISTS(SELECT 1 FROM eshop.cancellation_payment_instructions WHERE case_id=v_case);
 ASSERT result#>>'{email,invoiceState}'='accounting',result::text;
 ASSERT NOT EXISTS(SELECT 1 FROM public.email_messages WHERE order_id=v_order AND message_kind='order_storno');
 SET LOCAL ROLE authenticated;
 ASSERT public.confirm_cancellation_invoice_accounting(v_order,v_case,1)->>'state'='pending';
 ASSERT public.confirm_cancellation_invoice_accounting(v_order,v_case,1)->>'state'='pending';
 RESET ROLE;
 ASSERT (SELECT count(*)=1 FROM eshop.cancellation_payment_instructions WHERE case_id=v_case);
 ASSERT NOT EXISTS(SELECT 1 FROM public.email_messages WHERE order_id=v_order AND message_kind='order_storno');
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 job:=public.claim_cancellation_invoice_preparation();
 ASSERT job->>'caseId'=v_case::text AND job->>'mode'='collect_after_accounting'
   AND job->>'occasionTitle'='Silvestrovská pouť',job::text;
 ASSERT NOT public.advance_cancellation_invoice_preparation(v_case,1,(job->>'token')::uuid,'repair_buyer_name',91);
 ASSERT public.advance_cancellation_invoice_preparation(v_case,1,(job->>'token')::uuid,'create');
 ASSERT NOT public.advance_cancellation_invoice_preparation(v_case,1,gen_random_uuid(),'repair_buyer_name',91);
 ASSERT public.advance_cancellation_invoice_preparation(v_case,1,(job->>'token')::uuid,'repair_buyer_name',91);
 ASSERT NOT EXISTS(SELECT 1 FROM public.email_messages WHERE order_id=v_order AND message_kind='order_storno');
 ASSERT public.advance_cancellation_invoice_preparation(v_case,1,(job->>'token')::uuid,'ready',91);
 ASSERT NOT public.advance_cancellation_invoice_preparation(v_case,1,(job->>'token')::uuid,'ready',91);
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 SELECT data INTO STRICT message FROM public.email_messages
 WHERE order_id=v_order AND message_kind='order_storno';
 snapshot:=message->'cancellationSettlement';
 ASSERT (message#>>'{cancellationInvoice,id}')::bigint=91 AND
   message#>>'{cancellationInvoice,commandId}'=job->>'commandId' AND
   message#>>'{cancellationInvoice,serviceId}'=job->>'serviceId',message::text;
 ASSERT snapshot->>'invoiceReview'='false' AND snapshot#>>'{payment,variableSymbol}' IS NOT NULL,snapshot::text;
 ASSERT (snapshot#>>'{payment,amount}')::numeric=300,snapshot::text;
 ASSERT (SELECT data->>'fakturoid_invoice_id'='test-invoice' FROM eshop.orders WHERE id=v_order);
 -- The external deletion preflight must refuse before acquiring a provider fence.
 SET LOCAL ROLE authenticated;
 BEGIN
  PERFORM public.get_order_deletion_context_v1(v_order,gen_random_uuid());
  RAISE EXCEPTION 'Settled order reached external deletion preflight';
 EXCEPTION WHEN raise_exception THEN
  ASSERT SQLERRM='ORDER_HAS_CANCELLATION_SETTLEMENT_HISTORY',SQLERRM;
 END;
 BEGIN
  PERFORM public.delete_order_client_sync_v1(v_order,gen_random_uuid());
  RAISE EXCEPTION 'Direct deletion removed an order with an issued settlement invoice';
 EXCEPTION WHEN raise_exception THEN
  ASSERT SQLERRM='ORDER_HAS_CANCELLATION_SETTLEMENT_HISTORY',SQLERRM;
 END;
 RESET ROLE;
 ASSERT EXISTS(SELECT 1 FROM eshop.orders WHERE id=v_order);
 ASSERT NOT EXISTS(SELECT 1 FROM eshop.order_deletion_fences WHERE order_id=v_order);
 ASSERT (SELECT replacement_id=91 FROM eshop.cancellation_invoice_preparations WHERE case_id=v_case);
END $$;

-- EUR stays the refund currency even when an older policy selected CZK.
DO $$
DECLARE fixture jsonb:=pg_temp.payment_fixture(); v_order bigint:=(fixture->>'order')::bigint;
 v_payment bigint:=(fixture->>'payment')::bigint; v_bank bigint:=(fixture->>'bank')::bigint;
 v_unit bigint; v_transaction bigint; v_case uuid:=gen_random_uuid(); preview jsonb; input jsonb; live jsonb;
 custom_date date; default_date date; default_fingerprint text;
 pending_recipient text:=public.canonical_payment_reference_account_internal('1234/2010');
BEGIN
 SELECT unit INTO STRICT v_unit FROM public.occasions WHERE id=(fixture->>'occasion')::bigint;
 UPDATE public.occasions SET start_time=now()+interval '8 days' WHERE id=(fixture->>'occasion')::bigint;
 UPDATE eshop.bank_accounts SET supported_currencies=ARRAY['CZK','EUR'],
  account_number=public.canonical_payment_reference_account_internal(v_bank::text||'/2010') WHERE id=v_bank;
 UPDATE eshop.payment_info SET currency_code='EUR' WHERE id=v_payment;
 UPDATE eshop.orders SET currency_code='EUR' WHERE id=v_order;
 INSERT INTO eshop.transactions(date,amount,currency,bank_account_id,transaction_type,counter_account)
 VALUES(now(),800,'EUR',v_bank,'manual','CZ6508000000192000145399') RETURNING id INTO v_transaction;
 PERFORM public.apply_transaction_pairing(v_transaction,v_payment,'test','system');
 PERFORM public.publish_cancellation_policy(v_unit,0,now(),
  '{"name":"Zkušební podmínky","scope":"unit","formIds":[],"timezone":"Europe/Prague",
    "startSource":"occasion","currency":"CZK","collectionCurrency":"CZK","basis":"net","dueDays":14,
    "reasons":{"withdrawal":"bands"},"bands":[{"from":0,"to":31,"method":"percent","value":50}]}');
 PERFORM public.capture_cancellation_contract_internal(v_order,now());
 input:=jsonb_build_object('reason','withdrawal','effectiveAt',now());
 SET LOCAL ROLE authenticated;
 preview:=public.preview_cancellation_settlement(v_order,input);
 ASSERT preview->>'currency'='EUR' AND preview->>'collectionCurrency'='EUR'
   AND (preview->>'confirmedBalance')::numeric=-300 AND preview->>'fx' IS NULL,preview::text;
 ASSERT preview#>>'{refundRouting,state}'='suggested'
   AND preview#>>'{refundRouting,destination}'='CZ6508000000192000145399'
   AND preview#>>'{refundRouting,destinationLabel}'='19-2000145399/0800'
   AND preview#>>'{refundRouting,bankName}'='Česká spořitelna'
   AND preview#>>'{emailSnapshot,refundRouting,paymentMethod}'='bank'
   AND preview#>>'{emailSnapshot,refundRouting,destinationLabel}'='19-2000145399/0800'
   AND preview#>>'{emailSnapshot,refundRouting,destinationEnding}'='5399'
   AND strpos((preview->'emailSnapshot')::text,'CZ6508000000192000145399')=0,preview::text;
 default_date:=(preview->>'dueOn')::date;
 default_fingerprint:=preview->>'fingerprint';
 custom_date:=default_date-4;
 BEGIN
  PERFORM public.preview_cancellation_settlement(v_order,input||'{"refundDueOn":"2000-01-01"}');
  ASSERT false,'A date before the effective day should fail';
 EXCEPTION WHEN invalid_parameter_value THEN
  ASSERT SQLERRM='CANCELLATION_REFUND_DATE_INVALID',SQLERRM;
 END;
 BEGIN
  PERFORM public.preview_cancellation_settlement(v_order,input||'{"refundDueOn":"2027-02-30"}');
  ASSERT false,'An invalid calendar date should fail';
 EXCEPTION WHEN invalid_parameter_value THEN
  ASSERT SQLERRM='CANCELLATION_REFUND_DATE_INVALID',SQLERRM;
 END;
 input:=input||jsonb_build_object('refundDueOn',custom_date);
 preview:=public.preview_cancellation_settlement(v_order,input);
 ASSERT (preview->>'dueOn')::date=custom_date AND
   (preview#>>'{emailSnapshot,dueOn}')::date=custom_date AND
   preview->>'fingerprint'<>default_fingerprint,preview::text;
 PERFORM public.confirm_cancellation_settlement(v_order,input,preview->>'fingerprint',v_case);
 ASSERT (public.get_cancellation_context(v_order)#>>'{cases,0,revisions,0,refundDueOn}')::date=custom_date;
 ASSERT (public.preview_cancellation_settlement(v_order,'{}',v_case)->>'dueOn')::date=custom_date;
 ASSERT (public.preview_cancellation_settlement(v_order,'{"refundDueOn":null}',v_case)->>'dueOn')::date=default_date;
 RESET ROLE;
 live:=public.cancellation_case_balance_internal(v_case);
 ASSERT live->>'currency'='EUR' AND (live->>'sourceRefundAmount')::numeric=300,live::text;
 ASSERT (SELECT data#>>'{cancellationSettlement,currency}'='EUR'
   AND (data#>>'{cancellationSettlement,balance}')::numeric=-300
   AND (data#>>'{cancellationSettlement,dueOn}')::date=custom_date
   AND data#>>'{cancellationSettlement,refundRouting,destinationEnding}'='5399'
   AND data#>>'{cancellationSettlement,refundRouting,destinationLabel}'='19-2000145399/0800'
   AND strpos((data->'cancellationSettlement')::text,'CZ6508000000192000145399')=0 FROM public.email_messages
   WHERE order_id=v_order AND message_kind='order_storno');
 INSERT INTO eshop.refund_requests(order_id,payment_info,method,amount,currency,status,payload)
 VALUES(v_order,v_payment,'bank',100,'EUR','pending',
  jsonb_build_object('instructions',jsonb_build_object('recipientIban',pending_recipient)));
 SET LOCAL ROLE authenticated;
 preview:=public.preview_cancellation_settlement(v_order,'{}',v_case);
 ASSERT preview#>>'{refundRouting,state}'='in_progress'
   AND preview#>>'{refundRouting,destination}'=pending_recipient
   AND preview#>>'{emailSnapshot,refundRouting,destinationLabel}'='1234/2010'
   AND preview#>>'{emailSnapshot,refundRouting,bankName}'='Fio banka'
   AND preview#>>'{refundRouting,originalAccounts,0}'='CZ6508000000192000145399',preview::text;
 RESET ROLE;
END $$;

-- An unpaid replacement and its original checkout are deleted through the
-- authorized provider fence before the canonical order command removes local data.
DO $$
DECLARE fixture jsonb:=pg_temp.payment_fixture();
 v_order bigint:=(fixture->>'order')::bigint; v_unit bigint;
 v_case uuid:=gen_random_uuid(); v_checkout uuid:=gen_random_uuid(); v_revision uuid:=gen_random_uuid();
 v_command uuid:=gen_random_uuid(); v_actor uuid:=auth.uid();
 v_payment bigint; v_service bigint; v_config jsonb;
 context jsonb; result jsonb;
BEGIN
 SELECT oc.unit INTO STRICT v_unit FROM public.occasions oc JOIN eshop.orders o ON o.occasion=oc.id
 WHERE o.id=v_order;
 UPDATE eshop.orders SET state='storno' WHERE id=v_order;
 v_config:='{"slug":"demo","subject_id":33,"cancellation_collection_enabled":true}';
 INSERT INTO eshop.external_services(unit,type,data) VALUES(v_unit,'FAKTUROID',v_config) RETURNING id INTO v_service;
 INSERT INTO eshop.cancellation_cases(id,order_id,tickets,requested_at,effective_at,reason,recorded_by)
 VALUES(v_case,v_order,'{}',now(),now(),'withdrawal',v_actor);
 INSERT INTO eshop.cancellation_revisions(case_id,revision,command_id,command_payload,author,calculation)
 VALUES(v_case,1,v_revision,'{}',v_actor,'{"status":"calculated"}');
 INSERT INTO eshop.payment_info(amount,variable_symbol,payment_method,currency_code)
 VALUES(179,228841,'bank','EUR') RETURNING id INTO v_payment;
 INSERT INTO eshop.cancellation_payment_instructions(case_id,revision,payment_info_id,details)
 VALUES(v_case,1,v_payment,'{"amount":179,"variableSymbol":228841,"currency":"EUR"}');
 INSERT INTO eshop.cancellation_invoice_preparations(case_id,revision,mode,checkout_command,service_id,account_scope,
    original_id,cancel_dispatched,create_dispatched)
 VALUES(v_case,1,'replace_unpaid',v_checkout,v_service,public.cancellation_fakturoid_scope_internal(v_config),818,true,true);

 SET LOCAL ROLE authenticated;
 context:=public.get_order_deletion_context_v1(v_order);
 ASSERT context->>'requiresFakturoid'='true',context::text;
 context:=public.get_order_deletion_context_v1(v_order,v_command);
 ASSERT context#>>'{cancellationInvoices,0,original,commandId}'=v_checkout::text;
 ASSERT context#>>'{cancellationInvoices,0,replacement,commandId}'=v_revision::text;
 ASSERT context#>>'{cancellationInvoices,0,replacement,dispatched}'='true';
 BEGIN
  PERFORM public.delete_order_client_sync_v1(v_order,v_command);
  RAISE EXCEPTION 'Deleted before provider acknowledged cleanup';
 EXCEPTION WHEN raise_exception THEN
  ASSERT SQLERRM='ORDER_HAS_CANCELLATION_SETTLEMENT_HISTORY',SQLERRM;
 END;
 BEGIN
  PERFORM public.record_cancellation_invoice_deletion(v_order,v_command);
  RAISE EXCEPTION 'Authenticated caller marked its own documents deleted';
 EXCEPTION WHEN insufficient_privilege THEN NULL;
 END;
 RESET ROLE;

 PERFORM set_config('request.jwt.claim.role','service_role',true);
 ASSERT (public.claim_cancellation_invoice_preparation()->>'caseId') IS DISTINCT FROM v_case::text,
  'Claimed a fenced job';
 PERFORM public.record_cancellation_invoice_deletion(v_order,v_command,v_revision,819);
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 SET LOCAL ROLE authenticated;
 context:=public.get_order_deletion_context_v1(v_order,v_command);
 ASSERT context->'documentRefs'->>v_revision::text='819';
 RESET ROLE;

 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM public.record_cancellation_invoice_deletion(v_order,v_command);
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 SET LOCAL ROLE authenticated;
 result:=public.delete_order_client_sync_v1(v_order,v_command);
 ASSERT result->>'code'='200',result::text;
 ASSERT public.delete_order_client_sync_v1(v_order,v_command)=result;
 RESET ROLE;
 ASSERT NOT EXISTS(SELECT 1 FROM eshop.orders WHERE id=v_order);
 ASSERT NOT EXISTS(SELECT 1 FROM eshop.payment_info WHERE id=v_payment);
 ASSERT NOT EXISTS(SELECT 1 FROM eshop.cancellation_cases WHERE id=v_case);
 ASSERT NOT EXISTS(SELECT 1 FROM eshop.cancellation_invoice_preparations WHERE case_id=v_case);
END $$;
