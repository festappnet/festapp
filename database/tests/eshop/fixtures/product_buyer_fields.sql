-- Call once per scenario in a disposable local DB. Other test connections
-- can use returned IDs once the caller commits fixture creation.
CREATE FUNCTION pg_temp.gift_catalog() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE org bigint; un bigint; oc bigint; fid bigint; fk uuid; bank bigint; entry_type bigint; entry_id bigint;
 gift_type bigint; gift_field bigint; item record; ids bigint[]:='{}'; gift bigint; actor uuid;
 note_def jsonb:='{"id":"note","label":"Věnování","type":"text","required":false}';
 size_def jsonb:='{"id":"size","label":"Velikost","type":"select","required":true,"options":[{"id":"s","label":"S"},{"id":"m","label":"M"},{"id":"l","label":"L"}]}';
 color_def jsonb:='{"id":"color","label":"Barva","type":"select","required":true,"options":[{"id":"natural","label":"Přírodní"},{"id":"blue","label":"Modrá"}]}';
 slug text; admission_field bigint;
BEGIN
 INSERT INTO organizations(title) VALUES('Dárkový festival') RETURNING id INTO org;
 INSERT INTO units(title,organization) VALUES('Festival',org) RETURNING id INTO un;
 INSERT INTO occasions(title,unit,organization,link,start_time,end_time) VALUES('Festival',un,org,gen_random_uuid()::text,now(),now()+interval '1 day') RETURNING id INTO oc;
 INSERT INTO forms(occasion,link,is_open) VALUES(oc,gen_random_uuid()::text,true) RETURNING id,key INTO fid,fk;
 PERFORM public.reserve_public_link_internal('occasion',oc,(SELECT link FROM occasions WHERE id=oc),true);
 slug:=public.reserve_public_link_internal('form',fid,NULL,true);
 UPDATE forms SET link=slug WHERE id=fid;
 INSERT INTO eshop.organization_payment_method_policies(organization_id,method,enabled) VALUES(org,'bank',true);
 INSERT INTO eshop.bank_accounts(title,type,account_number,supported_currencies) VALUES('Festival','FIO','123/0100',ARRAY['CZK']) RETURNING id INTO bank;
 INSERT INTO eshop.unit_bank_accounts(unit,bank_account) VALUES(un,bank);
 UPDATE forms SET bank_account=bank,data='{"payments":{"bankEnabled":true}}' WHERE id=fid;
 INSERT INTO eshop.product_types(title,type,occasion) VALUES('Vstup','spot',oc) RETURNING id INTO entry_type;
 INSERT INTO eshop.products(title,product_type,price,currency_code,occasion) VALUES('Vstup',entry_type,0,'CZK',oc) RETURNING id INTO entry_id;
 INSERT INTO form_fields(form,product_type,type,is_ticket_field) VALUES(fid,entry_type,'product_type',true) RETURNING id INTO admission_field;
 INSERT INTO eshop.product_types(title,type,occasion) VALUES('Dárky','other',oc) RETURNING id INTO gift_type;
 INSERT INTO form_fields(form,product_type,type,is_ticket_field,data) VALUES(fid,gift_type,'product_type',true,'{"selection_type":"select_one"}') RETURNING id INTO gift_field;
 PERFORM public.create_user_for_test('gift_editor_'||oc,'gift-'||oc||'@example.invalid');
 actor:=public.get_user_id('gift_editor_'||oc);
 UPDATE public.user_info SET organization=org WHERE id=actor;
 INSERT INTO occasion_users(occasion,"user",is_editor_order,is_editor_order_view,is_editor) VALUES(oc,actor,true,true,true);
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 FOR item IN SELECT * FROM (VALUES
 ('Dárková svíčka',70,1,1,jsonb_build_array(note_def)),
 ('Festivalové tričko',250,3,2,jsonb_build_array(size_def,note_def)),
 ('Plátěná taška',120,3,1,jsonb_build_array(color_def)),
 ('Pamětní placka',30,4,1,NULL::jsonb),
 ('Dárkový hrnek',150,5,1,jsonb_build_array(color_def,note_def))) g(title,price,maximum,per_person,fields) LOOP
  INSERT INTO eshop.products(title,product_type,price,currency_code,occasion,maximum,max_per_participant,buyer_fields)
   VALUES(item.title,gift_type,item.price,'CZK',oc,item.maximum,item.per_person,item.fields) RETURNING id INTO gift;
  ids:=array_append(ids,gift);
 END LOOP;
 RETURN jsonb_build_object('organization',org,'unit',un,'occasion',oc,'form',fid,'key',fk,'slug',slug,'actor',actor,'admission',entry_id,
  'admissionField',admission_field,'giftField',gift_field,'products',to_jsonb(ids));
END $$;
