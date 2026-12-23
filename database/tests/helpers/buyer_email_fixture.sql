CREATE FUNCTION pg_temp.buyer_fixture() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE org bigint; un bigint; oc bigint; second bigint; actor uuid:=gen_random_uuid(); product_type bigint; product bigint;
BEGIN
 INSERT INTO public.organizations(title,data) VALUES('Buyer notice fixture','{"DEFAULT_LANGUAGE":"cs"}') RETURNING id INTO org;
 INSERT INTO public.units(title,organization) VALUES('Pořadatel fixture',org) RETURNING id INTO un;
 INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time)
 VALUES('Jarní koncert',org,un,gen_random_uuid()::text,now(),now()+interval '1 day') RETURNING id INTO oc;
 UPDATE public.occasions SET features='[{"code":"ticket","is_enabled":true}]' WHERE id=oc;
 INSERT INTO public.occasions(title,organization,unit,link,start_time,end_time)
 VALUES('Letní koncert',org,un,gen_random_uuid()::text,now(),now()+interval '1 day') RETURNING id INTO second;
 INSERT INTO auth.users(id) VALUES(actor);
 INSERT INTO public.user_info(id,organization) VALUES(actor,org);
 INSERT INTO public.unit_users(unit,"user",is_manager) VALUES(un,actor,true);
 INSERT INTO public.occasion_users(occasion,"user",is_editor_order_view) VALUES(oc,actor,true),(second,actor,true);
 INSERT INTO public.unit_legal_profiles(unit_id,revision,status,contact_email,reviewed_organization_id,reviewed_at)
 VALUES(un,1,'verified','organizer@example.com',org,now());
 INSERT INTO public.buyer_email_activation VALUES(org);
 INSERT INTO eshop.product_types(occasion,title,type) VALUES(oc,'Admission','select_one') RETURNING id INTO product_type;
 INSERT INTO eshop.products(occasion,product_type,title,price,currency_code)
 VALUES(oc,product_type,'Admission',100,'CZK') RETURNING id INTO product;
 RETURN jsonb_build_object('org',org,'unit',un,'occasion',oc,'other',second,'actor',actor,'product',product);
END $$;

CREATE FUNCTION pg_temp.buyer_order(f jsonb,address text,p_state text DEFAULT 'paid',p_ticket_state text DEFAULT 'paid',p_method text DEFAULT NULL,p_deadline timestamptz DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE oid bigint; tid bigint; pid bigint; oc bigint:=(f->>'occasion')::bigint; price numeric:=0;
BEGIN
 IF p_method IS NOT NULL THEN
  price:=100;
  INSERT INTO eshop.payment_info(amount,deadline,payment_method,currency_code)
   VALUES(price,p_deadline,p_method,'CZK') RETURNING id INTO pid;
 END IF;
 INSERT INTO eshop.orders(occasion,order_sequence,order_symbol,state,price,currency_code,payment_info,data)
 VALUES(oc,public.next_order_sequence(oc),public.generate_order_symbol(),p_state,CASE WHEN p_state='waitlisted' THEN NULL ELSE price END,'CZK',pid,jsonb_build_object('email',address))
 RETURNING id INTO oid;
 IF p_ticket_state IS NOT NULL THEN
  INSERT INTO eshop.tickets(occasion,state,ticket_symbol)
   VALUES(oc,p_ticket_state,CASE WHEN p_ticket_state='waitlisted' THEN NULL ELSE public.generate_ticket_symbol((f->>'org')::bigint,oc) END) RETURNING id INTO tid;
 END IF;
 INSERT INTO eshop.order_product_ticket("order",product,ticket) VALUES(oid,(f->>'product')::bigint,tid);
 RETURN oid;
END $$;

CREATE FUNCTION pg_temp.buyer_mailbox_proof(f jsonb,address text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE org bigint:=(f->>'org')::bigint; actor uuid:=(f->>'actor')::uuid; client text:=gen_random_uuid()::text;
BEGIN
 UPDATE auth.users SET email=public.format_auth_email(org,address) WHERE id=actor;
 INSERT INTO public.external_login_clients(client_id,organization,platform,origin,redirect_uri)
 VALUES(client,org,'web','https://fixture.example.invalid','https://fixture.example.invalid/callback');
 INSERT INTO public.external_login_identities(organization,user_id,issuer,subject)
 VALUES(org,actor,'https://accounts.google.com',client);
 INSERT INTO public.external_login_attempts(client_id,organization,status,challenge,state_hash,nonce_hash,issuer,subject,email,mailbox_verified,target_user)
 VALUES(client,org,'consumed',repeat('x',43),client,client,'https://accounts.google.com',client,address,true,actor);
END $$;
