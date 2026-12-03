-- test-setup: database/tests/helpers/payment_lifecycle_fixture.sql
-- test-setup: database/tests/helpers/refund_operation_fixture.sql
DO $$
DECLARE
 x jsonb:=pg_temp.refund_fixture(); transfer uuid:=gen_random_uuid(); bank bigint:=(x->>'bank')::bigint;
 conn uuid; mark timestamptz:=clock_timestamp(); r jsonb; gross numeric:=50;
BEGIN
 INSERT INTO eshop.stripe_connections(organization_id,unit_id,account_id,livemode,state)
 VALUES((x->>'organization')::bigint,(x->>'unit')::bigint,'acct_ResaleHold',false,'connected') RETURNING id INTO conn;
 INSERT INTO eshop.ticket_transfers(id,ticket_id,order_id,form_id,organization_id,occasion_id,method,state,
  buyer_email,seller_iban,seller_name,payout_bank_account_id,gross,fee,currency,accepted_at,expires_at,buyer_token_hash)
 VALUES(transfer,(x->>'ticket')::bigint,(x->>'order')::bigint,(x->>'form')::bigint,(x->>'organization')::bigint,
  (x->>'occasion')::bigint,'stripe','awaiting_payment','buyer@example.invalid',
  public.canonical_payment_reference_account_internal('1234/2010'),'Jana Nová',bank,gross,1,'CZK',mark,
  mark+interval '1 day',encode(digest(transfer::text,'sha256'),'hex'));
 INSERT INTO eshop.ticket_resale_finances(transfer_id,bank_sync_connection_id,collection_reference,payout_reference,stripe_connection_id,stripe_session_id)
 VALUES(transfer,(x->>'connection')::bigint,public.ticket_resale_reference_internal(false),public.ticket_resale_reference_internal(true),conn,'cs_resalehold');
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 BEGIN
  PERFORM public.record_ticket_resale_stripe_review(transfer,'acct_ResaleHold',false,'pi_ResaleHold','dispute','cs_different');
  RAISE EXCEPTION 'wrong session accepted';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'TICKET_RESALE_STRIPE_REVIEW_CONFLICT' THEN RAISE; END IF; END;
 PERFORM public.record_ticket_resale_stripe_review(transfer,'acct_ResaleHold',false,'pi_ResaleHold','dispute','cs_resalehold');
 PERFORM assert_eq(public.find_ticket_resale_stripe_transfer('acct_ResaleHold',false,'pi_ResaleHold'),transfer,'metadata-free event lookup');
 r:=public.record_ticket_resale_stripe_payment(transfer,'acct_ResaleHold',false,'cs_resalehold','pi_ResaleHold',5000,'CZK',mark);
 PERFORM assert_eq(r->>'status','needs_review','out-of-order dispute blocks issuance');
 PERFORM assert_true((SELECT buyer_verified_at IS NOT NULL AND payout_due_at IS NULL FROM eshop.ticket_resale_finances WHERE transfer_id=transfer),
  'money fact retained without seller payout');
 -- A refund discovered after issuance suppresses outstanding transfer instructions.
 UPDATE eshop.ticket_transfers SET state='completed',completed_at=clock_timestamp() WHERE id=transfer;
 UPDATE eshop.ticket_resale_finances SET stripe_dispute_observed_at=NULL,stripe_payment_review=false WHERE transfer_id=transfer;
 PERFORM public.activate_ticket_resale_payout_internal(transfer);
 PERFORM public.record_ticket_resale_stripe_review(transfer,'acct_ResaleHold',false,'pi_ResaleHold','refund');
 PERFORM public.record_ticket_resale_stripe_review(transfer,'acct_ResaleHold',false,'pi_ResaleHold','refund');
 SET LOCAL ROLE authenticated;
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 PERFORM assert_eq(jsonb_array_length(public.get_ticket_resale_payouts(bank)),0,'refund removes unpaid seller instruction');
 r:=public.get_ticket_resale_finance_reviews(bank);
 PERFORM assert_eq(jsonb_array_length(r),1,'duplicate events create one review');
 PERFORM assert_eq(r#>>'{0,reason}','stripe_refund','reason visible to bank admin');
 RESET ROLE;
END $$;
