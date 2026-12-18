-- test-setup: database/tests/helpers/payment_lifecycle_fixture.sql
-- test-setup: database/tests/helpers/refund_operation_fixture.sql
DO $$
DECLARE
 x jsonb:=pg_temp.refund_fixture(); transfer uuid:=gen_random_uuid(); bank bigint:=(x->>'bank')::bigint;
 recipient text:=public.canonical_payment_reference_account_internal('1234/2010'); instructions jsonb;
 reference text; tx bigint; payout_input jsonb; outcome jsonb; original_paid numeric; queue jsonb; payout_event public.notification_center_events;
BEGIN
 UPDATE eshop.orders SET price=900,data=jsonb_build_object('tickets',jsonb_build_array(
  jsonb_build_object('id',x->'ticket','products','[{"price":499.99}]'::jsonb)))
 WHERE id=(x->>'order')::bigint;
 PERFORM assert_eq(public.ticket_transfer_max_price_internal((x->>'order')::bigint,(x->>'ticket')::bigint),
  1499.97::numeric,'price ceiling is three times the price of this ticket');
 UPDATE eshop.orders SET data=data||'{"discount":{}}'::jsonb WHERE id=(x->>'order')::bigint;
 PERFORM assert_true(public.ticket_transfer_max_price_internal((x->>'order')::bigint,(x->>'ticket')::bigint) IS NULL,
  'unknown discounted ticket amounts cannot be used as a resale basis');
 PERFORM assert_eq(public.ticket_transfer_quote_internal(1,'bank',33.33,'CZK',NULL)->>'fee','0.00','bank fee');
 PERFORM assert_eq(public.ticket_transfer_quote_internal(1,'stripe',33.33,'CZK','{"bps":150,"fixed":"1.00"}')->>'net','31.83','seller net after rounded fee');
 BEGIN
  PERFORM public.ticket_transfer_quote_internal(1,'stripe',10,'CZK','{}');
  RAISE EXCEPTION 'Missing Stripe rule allowed';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'TICKET_RESALE_FEE_RULE_REQUIRED' THEN RAISE; END IF; END;
 INSERT INTO eshop.ticket_transfers(id,ticket_id,order_id,form_id,organization_id,occasion_id,method,state,
  buyer_email,seller_iban,seller_name,payout_bank_account_id,gross,fee,currency,accepted_at,expires_at,buyer_token_hash)
 VALUES(transfer,(x->>'ticket')::bigint,(x->>'order')::bigint,(x->>'form')::bigint,(x->>'organization')::bigint,
  (x->>'occasion')::bigint,'bank','awaiting_payment','buyer@example.invalid',recipient,'Jana Nová',bank,
  300,0,'CZK',clock_timestamp(),clock_timestamp()+interval '1 day',encode(digest(transfer::text,'sha256'),'hex'));
 PERFORM assert_eq(public.release_ticket_transfer_internal(transfer,true),'awaiting_payment','accepted payment window preserved');
 instructions:=public.prepare_ticket_resale_finance_internal(transfer);
 PERFORM assert_true(public.is_valid_creditor_reference(instructions->>'creditorReference'),'valid buyer RF');
 SELECT payout_reference INTO reference FROM eshop.ticket_resale_finances WHERE transfer_id=transfer;
 PERFORM assert_true(public.is_valid_creditor_reference(reference) AND reference<>instructions->>'creditorReference','separate payout RF');
 SELECT paid INTO original_paid FROM eshop.payment_info WHERE id=(x->>'payment')::bigint;
 PERFORM pg_temp.refund_bank_event(x,51,29000,'','{}'::jsonb||jsonb_build_object('payer_reference',instructions->>'creditorReference'));
 SELECT id INTO STRICT tx FROM eshop.transactions WHERE bank_account_id=bank AND transaction_id=900051;
 outcome:=public.observe_ticket_resale_bank_internal(tx);
 PERFORM assert_eq((SELECT reason FROM eshop.ticket_resale_bank_facts WHERE transaction_id=tx),'amount_or_method_mismatch','partial credit kept for review');
 PERFORM assert_true((SELECT buyer_verified_at IS NULL FROM eshop.ticket_resale_finances WHERE transfer_id=transfer),'no issue on partial credit');
 -- Seed an already completed transfer to exercise settlement separately from scanner admission.
 UPDATE eshop.ticket_resale_finances SET buyer_verified_at=clock_timestamp() WHERE transfer_id=transfer;
 UPDATE eshop.ticket_transfers SET state='completed',completed_at=clock_timestamp() WHERE id=transfer;
 PERFORM public.activate_ticket_resale_payout_internal(transfer);
 PERFORM assert_true((SELECT resale_payouts_available FROM public.get_bank_accounts_for_unit_management((x->>'unit')::bigint)
  WHERE id=bank),'pending payouts remain available without an enabled resale policy');
 INSERT INTO public.notification_center_organizations(organization)
 VALUES((x->>'organization')::bigint) ON CONFLICT DO NOTHING;
 PERFORM public.publish_ticket_resale_payout_internal(transfer);
 PERFORM public.publish_ticket_resale_payout_internal(transfer);
 SELECT * INTO STRICT payout_event FROM public.notification_center_events
 WHERE source_key='ticket-resale-payout:'||transfer;
 PERFORM assert_true(public.notification_center_allowed(payout_event,auth.uid()),'payout alert visible to the bank administrator');
 PERFORM assert_true(EXISTS(SELECT 1 FROM public.notification_center_recipients alert
  WHERE alert.event_id=payout_event.id AND alert.recipient=auth.uid()),'authorized payout alert captured once');
 PERFORM assert_false(public.notification_center_allowed(payout_event,gen_random_uuid()),'payout alert hidden from foreign users');

 payout_input:=jsonb_build_object('bankAccountId',bank,'transferId',transfer,'amount','1.00');
 SET LOCAL ROLE authenticated;
 queue:=public.get_bank_refund_instructions(payout_input);
 PERFORM assert_eq(queue#>>'{instructions,purpose}','ticket_resale_payout_instruction','shared bank instructions identify payout');
 PERFORM assert_eq(queue#>>'{instructions,reference}',reference,'instructions carry the reference used by reconciliation');
 PERFORM assert_eq((queue#>>'{instructions,amount}')::numeric,300::numeric,'instructions use the stored seller proceeds');
 RESET ROLE;
 PERFORM pg_temp.refund_bank_event(x,52,-30000,'',jsonb_build_object('payer_reference',reference,'counter_account','9999'));
 SELECT id INTO STRICT tx FROM eshop.transactions WHERE bank_account_id=bank AND transaction_id=900052;
 PERFORM public.observe_ticket_resale_bank_internal(tx);
 PERFORM assert_eq((SELECT reason FROM eshop.ticket_resale_bank_facts WHERE transaction_id=tx),'recipient_mismatch','wrong payee unsettled');
 SET LOCAL ROLE authenticated;
 BEGIN
  PERFORM public.get_bank_refund_instructions(payout_input);
  RAISE EXCEPTION 'payout under review was offered a QR';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'TICKET_RESALE_PAYOUT_UNAVAILABLE' THEN RAISE; END IF; END;
 RESET ROLE;
 PERFORM pg_temp.refund_bank_event(x,53,-30000,'',jsonb_build_object('message',reference));
 SELECT id INTO STRICT tx FROM eshop.transactions WHERE bank_account_id=bank AND transaction_id=900053;
 PERFORM public.observe_ticket_resale_bank_internal(tx);
 outcome:=public.observe_ticket_resale_bank_internal(tx);
 PERFORM assert_eq(outcome->>'status','verified','replayed real debit');
 PERFORM assert_true((SELECT payout_settled_at IS NOT NULL FROM eshop.ticket_resale_finances WHERE transfer_id=transfer),'settled on exact facts');
 PERFORM assert_false(public.notification_center_event_relevant_internal(payout_event,clock_timestamp()),'settlement clears the payout task');
 PERFORM assert_eq((SELECT paid FROM eshop.payment_info WHERE id=(x->>'payment')::bigint),original_paid,'original purchase intact');
 PERFORM assert_true((SELECT payment_info IS NULL FROM eshop.transactions WHERE id=tx),'seller proceeds separate from refunds');
 SET LOCAL ROLE authenticated;
 queue:=public.get_ticket_resale_payouts(bank);
 PERFORM assert_eq(queue#>>'{0,status}','settled','authorized queue');
 PERFORM assert_eq(jsonb_array_length(public.get_ticket_resale_finance_reviews(bank)),2,'partial collection and wrong payout visible for recovery');
 BEGIN
  PERFORM public.get_bank_refund_instructions(payout_input);
  RAISE EXCEPTION 'settled payout was offered a QR';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'TICKET_RESALE_PAYOUT_UNAVAILABLE' THEN RAISE; END IF; END;
 PERFORM set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
 BEGIN
  PERFORM public.get_bank_refund_instructions(payout_input);
  RAISE EXCEPTION 'foreign user retrieved payout QR instructions';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
  PERFORM public.get_ticket_resale_payouts(bank);
  RAISE EXCEPTION 'foreign user saw payout instructions';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 RESET ROLE;
END $$;
