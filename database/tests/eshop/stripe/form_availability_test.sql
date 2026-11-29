DO $$
DECLARE org bigint; u bigint; occ bigint; f bigint; pt bigint; p bigint; conn uuid; available jsonb; bank bigint;
BEGIN
 INSERT INTO public.organizations(title,data) VALUES('Card form tenant','{"DEFAULT_URL":"https://tickets.example"}') RETURNING id INTO org;
 INSERT INTO public.units(title,organization) VALUES('Card form organizer',org) RETURNING id INTO u;
 INSERT INTO eshop.organization_payment_method_policies(organization_id,method,enabled) SELECT organization,m,true FROM public.units CROSS JOIN unnest(ARRAY['bank','stripe']) m WHERE id=u ON CONFLICT(organization_id,method) DO UPDATE SET enabled=true;
 INSERT INTO eshop.payment_method_policy_scopes(organization_id,preferred_method) SELECT organization,'stripe' FROM public.units WHERE id=u ON CONFLICT DO NOTHING;
 INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time)
 VALUES('Card forms',org,u,'card-form-'||extensions.gen_random_uuid(),now(),now()+interval '2 days') RETURNING id INTO occ;
 INSERT INTO public.forms(occasion,data,is_open,key) VALUES(occ,'{"payments":{"bankEnabled":true}}',true,extensions.gen_random_uuid()) RETURNING id INTO f;
 INSERT INTO eshop.product_types(occasion,title,type) VALUES(occ,'Card tickets','spot') RETURNING id INTO pt;
 INSERT INTO eshop.products(product_type,occasion,title,price,currency_code) VALUES(pt,occ,'Ticket',123.45,'CZK') RETURNING id INTO p;
 INSERT INTO public.form_fields(form,product_type,type) VALUES(f,pt,'product_type');
 INSERT INTO eshop.bank_accounts(title,type,supported_currencies) VALUES('Bank receiver','FIO',ARRAY['CZK']) RETURNING id INTO bank;
 INSERT INTO eshop.unit_bank_accounts(unit,bank_account,priority) VALUES(u,bank,0);
 available:=public.form_payment_availability_internal(f);
 PERFORM assert_eq(available->'available','["bank"]'::jsonb,'old forms retain bank, card defaults off');
 BEGIN
  PERFORM public.reserve_public_link_internal('occasion',occ,'stripe',true);RAISE EXCEPTION 'payment route shadowed by occasion';
 EXCEPTION WHEN invalid_parameter_value THEN IF SQLERRM<>'Reserved public link' THEN RAISE; END IF; END;
 INSERT INTO eshop.stripe_connections(organization_id,unit_id,account_id,livemode,state,paused,model_verified,charges_enabled,card_payments_active)
 VALUES(org,u,'acct_formFixture',false,'connected',false,true,true,true) RETURNING id INTO conn;
 UPDATE public.forms SET data=jsonb_build_object('payments',jsonb_build_object('bankEnabled',true,'stripeConnectionId',conn)) WHERE id=f;
 PERFORM public.validate_form_payment_configuration_internal(f);
 PERFORM assert_eq(public.form_payment_availability_internal(f)->>'stripeUnavailableReason','payments_disabled','connection alone never enables card');
 INSERT INTO eshop.stripe_runtime_policy(organization_id,livemode,new_payments_enabled,online_admission_verified,reservation_policy_verified,dispute_policy_accepted,supported_surfaces)
 VALUES(org,false,true,true,true,true,ARRAY['web']);
 available:=public.form_payment_availability_internal(f);
 PERFORM assert_eq(available->'available','["bank", "stripe"]'::jsonb,'both configured methods offered');
 PERFORM assert_eq(available#>>'{recipient,name}','Card form organizer','missing Stripe public name retains the bound organizer identity');
 UPDATE public.forms SET data=jsonb_build_object('payments',jsonb_build_object('bankEnabled',false,'stripeConnectionId',conn)) WHERE id=f;
 PERFORM public.validate_form_payment_configuration_internal(f);
 PERFORM assert_eq(public.form_payment_availability_internal(f)->'available','["stripe"]'::jsonb,'Stripe-only excludes bank on the server');
 UPDATE public.forms SET data='{"payments":{"bankEnabled":false}}'::jsonb WHERE id=f;
 BEGIN
  PERFORM public.validate_form_payment_configuration_internal(f);RAISE EXCEPTION 'no configured payment method accepted';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'PAYMENT_CONFIGURATION_INCOMPLETE' THEN RAISE; END IF; END;
 UPDATE public.forms SET data=jsonb_build_object('payments',jsonb_build_object('bankEnabled',true,'stripeConnectionId',conn)) WHERE id=f;
 PERFORM assert_true(NOT available::text LIKE '%acct_%','safe projection excludes provider account identity');
 PERFORM assert_eq(public.assert_stripe_form_payable_internal(f,conn,'web'),conn,'server checks receiver and surface');
 BEGIN
  PERFORM public.assert_stripe_form_payable_internal(f,extensions.gen_random_uuid(),'web');RAISE EXCEPTION 'receiver spoof accepted';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'STRIPE_RECIPIENT_CHANGED' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.assert_stripe_form_payable_internal(f,conn,'native');RAISE EXCEPTION 'unverified surface accepted';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'STRIPE_SURFACE_UNVERIFIED' THEN RAISE; END IF; END;
 UPDATE eshop.stripe_connections SET paused=true WHERE id=conn;
 available:=public.form_payment_availability_internal(f);
 PERFORM assert_true((available#>>'{configured,stripe}')::boolean,'pause retains editor choice');
 PERFORM assert_eq(available->'available','["bank"]'::jsonb,'pause disables new card attempts');
 UPDATE eshop.stripe_connections SET paused=false,payouts_enabled=false WHERE id=conn;
 PERFORM assert_true(public.form_payment_availability_internal(f)->'available' ? 'stripe','payout restrictions alone do not disable charges');
 UPDATE eshop.products SET data='{"deposit":{"amount":10}}' WHERE id=p;
 PERFORM assert_eq(public.stripe_form_compatibility_internal(f),'deposit_unsupported','MVP deposit rejection');
 UPDATE eshop.products SET data='{"meta_surcharge":{"amount":10}}' WHERE id=p;
 PERFORM assert_eq(public.stripe_form_compatibility_internal(f),'surcharge_unsupported','virtual surcharge rejection');
 UPDATE eshop.products SET data='{}' WHERE id=p;
 INSERT INTO eshop.external_services(unit,type) VALUES(u,'FAKTUROID');
 PERFORM assert_eq(public.stripe_form_compatibility_internal(f),'fakturoid_unsupported','Fakturoid rejection stays on server');
END $$;
-- A bank transfer chosen next to a ready card provider is a paid order. The
-- submitted method is authoritative; a missing one is never guessed while the
-- form offers several methods.
DO $$
DECLARE org bigint; u bigint; occ bigint; f bigint; pt bigint; p bigint; conn uuid; bank bigint; payload jsonb; result jsonb; oid bigint; orders_before bigint;
 client uuid:=extensions.gen_random_uuid();
BEGIN
 PERFORM set_config('request.jwt.claim.role','service_role',true);
 PERFORM set_config('request.jwt.claim.sub','',true);
 INSERT INTO public.organizations(title,data) VALUES('Bank and card tenant','{"DEFAULT_URL":"https://tickets.example"}') RETURNING id INTO org;
 INSERT INTO public.units(title,organization) VALUES('Bank and card organizer',org) RETURNING id INTO u;
 INSERT INTO eshop.organization_payment_method_policies(organization_id,method,enabled) SELECT organization,m,true FROM public.units CROSS JOIN unnest(ARRAY['bank','stripe']) m WHERE id=u ON CONFLICT(organization_id,method) DO UPDATE SET enabled=true;
 INSERT INTO eshop.payment_method_policy_scopes(organization_id,preferred_method) SELECT organization,'stripe' FROM public.units WHERE id=u ON CONFLICT DO NOTHING;
 INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time)
 VALUES('Bank and card',org,u,'bank-card-'||extensions.gen_random_uuid(),now(),now()+interval '2 days') RETURNING id INTO occ;
 INSERT INTO eshop.stripe_connections(organization_id,unit_id,account_id,livemode,state,paused,model_verified,charges_enabled,card_payments_active)
 VALUES(org,u,'acct_bankChoiceFixture',false,'connected',false,true,true,true) RETURNING id INTO conn;
 -- Card is verified for the web only, so an embedded checkout shows bank alone.
 INSERT INTO eshop.stripe_runtime_policy(organization_id,livemode,new_payments_enabled,online_admission_verified,reservation_policy_verified,dispute_policy_accepted,supported_surfaces)
 VALUES(org,false,true,true,true,true,ARRAY['web']);
 INSERT INTO public.forms(occasion,data,is_open,key) VALUES(occ,jsonb_build_object('payments',jsonb_build_object('bankEnabled',true,'stripeConnectionId',conn)),true,extensions.gen_random_uuid()) RETURNING id INTO f;
 INSERT INTO eshop.product_types(occasion,title,type) VALUES(occ,'Bank or card tickets','spot') RETURNING id INTO pt;
 INSERT INTO eshop.products(product_type,occasion,title,price,currency_code,is_hidden) VALUES(pt,occ,'Ticket',123.45,'CZK',false) RETURNING id INTO p;
 INSERT INTO public.form_fields(form,product_type,type) VALUES(f,pt,'product_type');
 INSERT INTO eshop.bank_accounts(title,type,supported_currencies) VALUES('Bank receiver','FIO',ARRAY['CZK']) RETURNING id INTO bank;
 INSERT INTO eshop.unit_bank_accounts(unit,bank_account,priority) VALUES(u,bank,0);
 PERFORM public.validate_form_payment_configuration_internal(f);
 PERFORM assert_eq(public.form_payment_availability_internal(f)->'available','["bank", "stripe"]'::jsonb,'both methods are offered');
 payload:=jsonb_build_object('form',(SELECT key FROM public.forms WHERE id=f),'email','bank-choice@example.test',
  'client_capabilities',jsonb_build_array('cash_reservations','no_payment_deadline'),
  'ticket',jsonb_build_array(jsonb_build_object('fields',jsonb_build_array(jsonb_build_object('product_type',p)))));
 SELECT count(*) INTO orders_before FROM eshop.orders WHERE form=f;
 result:=public.create_ticket_order_client_sync_v1(payload,extensions.gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,code}','1013','a paid order without a method is refused: '||result::text);
 PERFORM assert_eq(result#>>'{data,message}','PAYMENT_METHOD_REQUIRED','the server never guesses among offered methods');
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders WHERE form=f),orders_before,'a refused order creates nothing');
 result:=public.create_ticket_order_client_sync_v1(payload||'{"payment_method":"bank"}'::jsonb,extensions.gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,code}','200','bank chosen next to a ready card provider succeeds: '||result::text);
 oid:=(result#>>'{data,order,id}')::bigint;
 PERFORM assert_eq((SELECT pi.payment_method FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info WHERE o.id=oid),'bank','order records the chosen bank transfer');
 PERFORM assert_eq((SELECT pi.bank_account FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info WHERE o.id=oid),bank,'bank order is paid to the organizer account');
 PERFORM assert_eq((SELECT count(*) FROM eshop.stripe_checkout_attempts WHERE order_id=oid),0::bigint,'bank order never creates a card checkout');
 -- Without a payment deadline, the order is accepted only from a client that
 -- declares it can present one; current web and native checkouts do.
 UPDATE public.forms SET data=data||'{"payment_deadline":{"mode":"none"}}'::jsonb WHERE id=f;
 SELECT count(*) INTO orders_before FROM eshop.orders WHERE form=f;
 result:=public.create_ticket_order_client_sync_v1((payload-'client_capabilities')||'{"payment_method":"bank"}'::jsonb,extensions.gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,errorCode}','PAYMENT_CLIENT_UPDATE_REQUIRED','an undeclared client cannot receive an order without a deadline: '||result::text);
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders WHERE form=f),orders_before,'a refused client creates no order');
 result:=public.create_ticket_order_client_sync_v1(payload||'{"payment_method":"bank"}'::jsonb,extensions.gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,code}','200','bank without a deadline succeeds with declared capabilities: '||result::text);
 oid:=(result#>>'{data,order,id}')::bigint;
 PERFORM assert_true((SELECT pi.payment_method='bank' AND pi.deadline IS NULL FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info WHERE o.id=oid),'bank order has no payment deadline');
 -- Cash is offered alone. The method and the cash capability are both declared.
 UPDATE public.forms SET data='{"payments":{"bankEnabled":false,"cashEnabled":true,"cashInstructions":"Pay at the entrance.","providerConnections":{}}}'::jsonb,bank_account=NULL WHERE id=f;
 DELETE FROM eshop.unit_bank_accounts WHERE unit=u;
 PERFORM public.validate_form_payment_configuration_internal(f);
 PERFORM assert_eq(public.form_payment_availability_internal(f)->'available','["cash"]'::jsonb,'cash alone is offered');
 SELECT count(*) INTO orders_before FROM eshop.orders WHERE form=f;
 result:=public.create_ticket_order_client_sync_v1((payload-'client_capabilities')||'{"payment_method":"cash"}'::jsonb,extensions.gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,errorCode}','PAYMENT_CLIENT_UPDATE_REQUIRED','an undeclared client cannot receive a cash reservation: '||result::text);
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders WHERE form=f),orders_before,'a refused cash client creates no order');
 result:=public.create_ticket_order_client_sync_v1(payload||'{"payment_method":"cash"}'::jsonb,extensions.gen_random_uuid(),client);
 PERFORM assert_eq(result#>>'{data,code}','200','cash with declared capabilities succeeds: '||result::text);
 oid:=(result#>>'{data,order,id}')::bigint;
 PERFORM assert_eq((SELECT pi.payment_method FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info WHERE o.id=oid),'cash','order records cash');
END $$;
