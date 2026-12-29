-- test-setup: database/tests/eshop/fixtures/product_buyer_fields.sql
-- Real order and operator command boundaries. The enclosing transaction owns
-- every event, receipt, test customer, product and email intent.
BEGIN;
SELECT set_config('request.jwt.claim.role','service_role',true);
SELECT set_config('festapp.email_wake','scheduled',true);

CREATE FUNCTION pg_temp.buy(form_key uuid, selection jsonb, command uuid DEFAULT gen_random_uuid())
RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.create_ticket_order_client_sync_v1(jsonb_build_object('form',form_key,'email','buyer@example.invalid',
  'ticket',selection,'form_revision',public.get_customer_form_revision_internal((SELECT id FROM forms WHERE key=form_key),'regular'),
  'client_capabilities','["form_pages_v1","product_buyer_fields_v1"]'::jsonb),command,'ca000000-0000-0000-0000-000000000001')
$$;
CREATE FUNCTION pg_temp.person(admission bigint,field_id bigint,product bigint,answers jsonb DEFAULT NULL,qty integer DEFAULT NULL)
RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('fields',jsonb_build_array(jsonb_build_object('product_type',admission),
 jsonb_strip_nulls(jsonb_build_object('_subFieldId',field_id,'product_type',product,'quantity',qty,'customization',answers))))
$$;
DO $$
DECLARE oc bigint; fid bigint; fk uuid; entry_id bigint; gift_field bigint; item record; ids bigint[]; actor uuid;
 note_def jsonb:='{"id":"note","label":"Věnování","type":"text","required":false}';
 size_def jsonb:='{"id":"size","label":"Velikost","type":"select","required":true,"options":[{"id":"s","label":"S"},{"id":"m","label":"M"},{"id":"l","label":"L"}]}';
 request jsonb; result jsonb; order_id bigint; tid bigint; line_id bigint; first_line bigint; first_sale jsonb;
 sale_ticket jsonb; response jsonb; revision text; first_revision text; fingerprint text; command uuid:=gen_random_uuid(); count_history bigint; before_total bigint;
 hidden_id bigint; scan_code text:=gen_random_uuid()::text; symbol text; show_price boolean; view_token text:=repeat('d',64);
BEGIN
 first_sale:=pg_temp.gift_catalog();
 oc:=(first_sale->>'occasion')::bigint; fid:=(first_sale->>'form')::bigint; fk:=(first_sale->>'key')::uuid;
 actor:=(first_sale->>'actor')::uuid; entry_id:=(first_sale->>'admission')::bigint; gift_field:=(first_sale->>'giftField')::bigint;
 SELECT array_agg(value::bigint ORDER BY n) INTO ids FROM jsonb_array_elements_text(first_sale->'products') WITH ORDINALITY p(value,n);
 PERFORM assert_eq(public.get_form_by_link((SELECT link FROM forms WHERE id=fid))::jsonb->>'errorCode',
  'PRODUCT_BUYER_FIELDS_CLIENT_UPDATE_REQUIRED','old checkout must not silently omit optional answers');
 PERFORM assert_true(NOT public.product_buyer_fields_valid_internal(jsonb_build_array(size_def,size_def)),'reject duplicate stable IDs');
 PERFORM assert_true(NOT public.product_buyer_fields_valid_internal(jsonb_build_array(note_def,note_def||'{"id":"extra"}')),'one text question');
 PERFORM assert_eq(public.product_buyer_answers_internal(ids[1],jsonb_build_array(note_def),jsonb_build_object('note',repeat('🎁',500)))->0->>'value',
  repeat('🎁',500),'500 unicode characters accepted');
 BEGIN
  PERFORM public.product_buyer_answers_internal(ids[1],jsonb_build_array(note_def),jsonb_build_object('note',repeat('ž',501)));
  RAISE EXCEPTION 'long text accepted';
 EXCEPTION WHEN raise_exception THEN IF position('PRODUCT_BUYER_ANSWER_INVALID' IN SQLERRM)=0 THEN RAISE; END IF; END;
 request:=jsonb_build_array(pg_temp.person(entry_id,gift_field,ids[1],'{"note":"Pro Annu <3"}'),
  pg_temp.person(entry_id,gift_field,ids[2],'{"size":"m","note":"Jiný dárek"}',2));
 result:=pg_temp.buy(fk,request,command);
 PERFORM assert_eq(result->>'code','200',concat('candle + 2 shirts: ',left(result::text,450)));
 order_id:=(result#>>'{data,order,id}')::bigint;
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=order_id),570::numeric,'exact total');
 PERFORM assert_eq((SELECT count(DISTINCT ticket) FROM eshop.order_product_ticket WHERE "order"=order_id),2::bigint,'two people');
 SELECT ticket,min(id),max(id) INTO tid,first_line,line_id FROM eshop.order_product_ticket WHERE "order"=order_id AND product=ids[2] GROUP BY ticket;
 PERFORM assert_true(first_line<>line_id,'shirts have separate unit IDs');
 SELECT data INTO first_sale FROM eshop.orders WHERE id=order_id;
 PERFORM assert_eq((SELECT count(*) FROM jsonb_array_elements(first_sale->'tickets') t,
  LATERAL jsonb_array_elements(t->'products') p WHERE p->>'id'=ids[2]::text AND p#>>'{buyer_answers,0,optionLabel}'='M'),
  2::bigint,'both shirts own the checked size');
 PERFORM assert_true(NOT EXISTS(SELECT 1 FROM eshop.orders_history WHERE "order"=order_id AND (data->'input_data')::text LIKE '%Pro Annu%'),'history contains only canonical private answers');
 PERFORM assert_true(public.get_order_details_for_email(order_id)::text NOT LIKE '%Pro Annu%','email payload excludes buyer text');
 -- A legacy scanner reads the whole order, including this ticket's sibling.
 INSERT INTO public.occasions_hidden(secret) VALUES(scan_code) RETURNING id INTO hidden_id;
 UPDATE public.occasions SET occasion_hidden=hidden_id WHERE id=oc;
 SELECT ticket_symbol INTO STRICT symbol FROM eshop.tickets WHERE id=tid;
 FOREACH show_price IN ARRAY ARRAY[true,false] LOOP
  INSERT INTO public.scanner_settings(occasion_id,config) VALUES(oc,jsonb_set(public.scanner_default_settings_internal(oc),'{sensitive,price}',to_jsonb(show_price)))
   ON CONFLICT(occasion_id) DO UPDATE SET config=excluded.config;
  SET LOCAL ROLE anon;
  response:=public.scan_ticket(symbol,scan_code);
  PERFORM assert_eq(response->>'code','200',concat('legacy scanner: ',response->>'message'));
  PERFORM assert_eq(response->'order' ? 'price',show_price,'scanner price visibility remains unchanged');
  PERFORM assert_true(NOT jsonb_path_exists(response,'$.**.buyer_answers') AND response::text NOT LIKE '%Pro Annu%','legacy scan hides both units and sibling answers');
  response:=public.scan_ticket_v2(symbol,scan_code);
  PERFORM assert_eq(response->>'code','200',concat('inventory scanner: ',response->>'message'));
  PERFORM assert_true(NOT jsonb_path_exists(response,'$.**.buyer_answers') AND response::text NOT LIKE '%Pro Annu%','inventory scan hides both units and sibling answers');
  response:=public.get_all_tickets_for_scan(scan_code);
  PERFORM assert_eq(jsonb_array_length(response),2,'both tickets remain available for scanning');
  PERFORM assert_true(NOT jsonb_path_exists(response,'$.**.buyer_answers') AND response::text NOT LIKE '%Pro Annu%','offline scan hides both units and sibling answers');
  RESET ROLE;
 END LOOP;
 PERFORM assert_eq(pg_temp.buy(fk,request,command)#>>'{data,order,id}',order_id::text,'public replay returns same order');
 BEGIN
  PERFORM pg_temp.buy(fk,jsonb_set(request,'{0,fields,1,customization,note}','"Changed during retry"'),command);
  RAISE EXCEPTION 'changed anonymous note replayed';
 EXCEPTION WHEN invalid_parameter_value THEN
  IF position('different request data' IN SQLERRM)=0 THEN RAISE; END IF;
 END;
 SELECT count(*) INTO before_total FROM eshop.orders WHERE form=fid;
 FOR item IN SELECT * FROM (VALUES
 (pg_temp.person(entry_id,gift_field,ids[2],'{}',1),'PRODUCT_BUYER_ANSWER_REQUIRED'),
 (pg_temp.person(entry_id,gift_field,ids[2],'{"size":"xl"}',1),'PRODUCT_BUYER_ANSWER_INVALID'),
 (pg_temp.person(entry_id,gift_field,ids[2],'{"size":"m","foreign":"x"}',1),'PRODUCT_BUYER_ANSWER_INVALID'),
 (pg_temp.person(entry_id,gift_field,ids[3],'{"color":"blue"}',2),'PRODUCT_QUANTITY_INVALID'),
 (pg_temp.person(entry_id,gift_field,ids[1],NULL),'PRODUCT_CAPACITY_EXCEEDED')) v(person,reason) LOOP
  response:=pg_temp.buy(fk,jsonb_build_array(item.person));
  PERFORM assert_true(response::text LIKE '%'||item.reason||'%',concat('expected rejection ',item.reason,': ',left(response::text,330)));
 END LOOP;
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders WHERE form=fid),before_total,'atomic failed checkouts');
 response:=pg_temp.buy(fk,jsonb_build_array(pg_temp.person(entry_id,gift_field,ids[2],'{"size":"s"}',1)));
 PERFORM assert_eq(response->>'code','200','last shirt');
 response:=pg_temp.buy(fk,jsonb_build_array(pg_temp.person(entry_id,gift_field,ids[2],'{"size":"l"}',1)));
 PERFORM assert_true(response::text LIKE '%PRODUCT_CAPACITY_EXCEEDED%','stock is shared across sizes');
 response:=pg_temp.buy(fk,jsonb_build_array(pg_temp.person(entry_id,gift_field,ids[3],'{"color":"blue"}'),
  pg_temp.person(entry_id,gift_field,ids[4]),pg_temp.person(entry_id,gift_field,ids[5],'{"color":"natural","note":"Děkujeme"}')));
 PERFORM assert_eq(response->>'code','200','remaining three gifts');
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=(response#>>'{data,order,id}')::bigint),300::numeric,'second gift total');
 PERFORM assert_eq((SELECT array_agg(n ORDER BY pos) FROM unnest(ids) WITH ORDINALITY a(id,pos)
  CROSS JOIN LATERAL (SELECT count(*)::int AS n FROM eshop.order_product_ticket i WHERE i.product=a.id) q),ARRAY[1,3,1,1,1],'per-product sold counts');

 UPDATE eshop.products SET buyer_fields=jsonb_build_array(jsonb_set(size_def,'{options}','[{"id":"l","label":"Velká"},{"id":"xl","label":"XL"}]')) WHERE id=ids[2];
 response:=public.get_order_admin_detail(order_id,oc); revision:=response#>>'{data,orderRevision}'; first_revision:=revision;
 PERFORM assert_eq(length(revision),64,'editor exposes expected aggregate revision');
 SELECT value INTO sale_ticket FROM jsonb_array_elements(response#>'{data,tickets}') WHERE value->>'id'=tid::text;
 PERFORM assert_true(EXISTS(SELECT 1 FROM jsonb_array_elements(sale_ticket->'items') i WHERE i->>'id'=line_id::text AND i->'canEditBuyerAnswers'='true'),'authorized exact line editable');
 SELECT count(*) INTO count_history FROM eshop.orders_history WHERE "order"=order_id;
 fingerprint:=public.order_email_payment_fingerprint(order_id); command:=gen_random_uuid();
 response:=public.update_order_product_buyer_answers_client_sync_v1(order_id,tid,line_id,revision,'{"size":"l","note":"Opraveno"}',command);
 PERFORM assert_eq(response->>'code','200',concat('operator correction: ',response));
 PERFORM assert_eq(public.update_order_product_buyer_answers_client_sync_v1(order_id,tid,line_id,revision,'{"size":"l","note":"Opraveno"}',command)->>'code','200','replay');
 response:=public.update_order_product_buyer_answers_client_sync_v1(order_id,tid,first_line,revision,'{"size":"l"}',gen_random_uuid());
 PERFORM assert_eq(response->>'code','409','stale concurrent writer loses');
 revision:=public.operator_order_revision_internal_v1(order_id);
 PERFORM assert_true(revision<>first_revision,'order revision changed');
 response:=public.update_order_product_buyer_answers_client_sync_v1(order_id,tid,line_id,revision,'{"size":"l","note":"Opraveno"}',gen_random_uuid());
 PERFORM assert_eq(response->>'code','200','no-op');
 response:=public.update_order_product_buyer_answers_client_sync_v1(order_id,tid,line_id,revision,'{"size":"xl"}',gen_random_uuid());
 PERFORM assert_true(response::text LIKE '%PRODUCT_BUYER_ANSWER_INVALID%','cannot introduce size absent at sale');
 PERFORM assert_eq(public.order_email_payment_fingerprint(order_id),fingerprint,'payment fingerprint stable');
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders_history WHERE "order"=order_id),count_history+1,'exactly one audit snapshot');
 PERFORM assert_true(EXISTS(SELECT 1 FROM eshop.orders_history WHERE "order"=order_id AND created_by=actor AND data::text LIKE '%Opraveno%'),'named audit actor');
 SELECT data INTO result FROM eshop.orders WHERE id=order_id;
 PERFORM assert_true(EXISTS(SELECT 1 FROM jsonb_array_elements(result->'tickets') t,LATERAL jsonb_array_elements(t->'products') p
  WHERE p->>'order_product_ticket_id'=line_id::text AND p#>>'{buyer_answers,0,optionLabel}'='L'),'sold label persists');
 PERFORM assert_true(EXISTS(SELECT 1 FROM jsonb_array_elements(result->'tickets') t,LATERAL jsonb_array_elements(t->'products') p
  WHERE p->>'order_product_ticket_id'=first_line::text AND p#>>'{buyer_answers,0,optionLabel}'='M'),'sibling unchanged');
 -- Customer rights never imply an operator write. Exercise a real unrelated user.
 PERFORM public.create_user_for_test('other_gift_buyer_'||oc,'other-gift-'||oc||'@example.invalid');
 PERFORM set_config('request.jwt.claim.sub',public.get_user_id('other_gift_buyer_'||oc)::text,true);
 BEGIN
  PERFORM public.update_order_product_buyer_answers_client_sync_v1(order_id,tid,line_id,revision,'{"size":"s"}',gen_random_uuid());
  RAISE EXCEPTION 'foreign user edited an order';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 PERFORM set_config('request.jwt.claim.sub',actor::text,true);
 BEGIN
  PERFORM public.update_order_product_buyer_answers_client_sync_v1(order_id,tid,first_line+999999,revision,'{}',gen_random_uuid());
  RAISE EXCEPTION 'foreign unit accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 -- A stricter catalog policy cannot invalidate units already bought.
 UPDATE eshop.products SET max_per_participant=1,maximum=1,title='New catalog title' WHERE id=ids[2];
 SELECT jsonb_agg(jsonb_build_object('id',p->'id','price',CASE WHEN p->>'order_product_ticket_id'=line_id::text THEN 245 ELSE (p->>'price')::numeric END,
  'order_product_ticket_id',p->'order_product_ticket_id') ORDER BY (p->>'order_product_ticket_id')::bigint)
 INTO request FROM jsonb_array_elements(result->'tickets') t CROSS JOIN LATERAL jsonb_array_elements(t->'products') p WHERE t->>'id'=tid::text;
 response:=public.update_ticket_products_client_sync_v1(tid,request,gen_random_uuid());
 PERFORM assert_eq(response->>'code','200',concat('exact historical units may be retained after lowering cap: ',response));
 PERFORM assert_eq((SELECT price FROM eshop.orders WHERE id=order_id),565::numeric,'exact line repricing changes only five crowns');
 PERFORM assert_true((SELECT net_price FROM eshop.order_product_ticket WHERE id=line_id)=245,'sold unit price synchronized');
 PERFORM assert_eq((SELECT count(*) FROM eshop.order_product_ticket WHERE ticket=tid AND product=ids[2]),2::bigint,'retained stock units preserved');
 PERFORM assert_true((SELECT data::text NOT LIKE '%New catalog title%' FROM eshop.orders WHERE id=order_id),'retained units preserve sale-time catalog labels');
 PERFORM public.issue_order_overview_internal(order_id,jsonb_build_object('tokenHash',encode(extensions.digest(view_token,'sha256'),'hex'),
  'contentHash',repeat('f',64),'sealed',jsonb_build_object('ciphertext','test')),gen_random_uuid());
 response:=public.get_customer_order_overview_internal(view_token,order_id);
 PERFORM assert_eq(response->>'code','200','customer view available');
 PERFORM assert_true(EXISTS(SELECT FROM jsonb_array_elements(response->'timeline') event,
  LATERAL jsonb_array_elements(nullif(event->'itemsAfter','null'::jsonb)) changed WHERE changed->>'orderItemId'=line_id::text AND
  changed->'changedBuyerFieldLabels'='["Velikost","Věnování"]'), 'customer history identifies both changed questions');
 PERFORM assert_true((response->'timeline')::text NOT LIKE '%Opraveno%' AND (response->'timeline')::text NOT LIKE '%Jiný dárek%'
  AND NOT jsonb_path_exists(response,'$.**._answerFields'),'history excludes private values');
 INSERT INTO eshop.ticket_transfers(id,ticket_id,order_id,form_id,organization_id,occasion_id,method,state,buyer_email,gross,fee,currency,accepted_at,completed_at,expires_at,buyer_token_hash)
 VALUES(gen_random_uuid(),tid,order_id,fid,(SELECT organization FROM public.occasions WHERE id=oc),oc,'free','completed','next@example.test',
  0,0,'CZK',now(),now(),now()+interval '1 hour',encode(extensions.digest(gen_random_uuid()::text,'sha256'),'hex'));
 response:=public.get_customer_order_overview_internal(view_token,order_id);
 PERFORM assert_eq(response->>'code','200','original order token still sees its own order');
 PERFORM assert_true(NOT jsonb_path_exists(response,'$.**.changedBuyerFieldLabels') AND response::text NOT LIKE '%Opraveno%',
  'completed transfer hides the transferred unit and its change labels');
 PERFORM assert_true(NOT has_function_privilege('anon','public.product_buyer_fields_valid_internal(jsonb)','execute')
  AND has_function_privilege('authenticated','public.product_buyer_fields_valid_internal(jsonb)','execute')
  AND has_function_privilege('service_role','public.product_buyer_fields_valid_internal(jsonb)','execute'),
  'catalog validator allows catalog writers and excludes anonymous calls');
 PERFORM assert_true(NOT has_function_privilege('anon','public.update_order_product_buyer_answers_client_sync_v1(bigint,bigint,bigint,text,jsonb,uuid)','execute'),'no anonymous write grant');
END $$;

DO $$
DECLARE f jsonb:=pg_temp.gift_catalog(); oc bigint:=(f->>'occasion')::bigint; org bigint:=(f->>'organization')::bigint;
 un bigint:=(f->>'unit')::bigint; fid bigint:=(f->>'form')::bigint; actor uuid:=(f->>'actor')::uuid;
 shirt bigint:=(f#>>'{products,1}')::bigint; r jsonb; preview jsonb; payload jsonb; p jsonb; cmd uuid; client uuid:=gen_random_uuid();
BEGIN
 FOREACH p IN ARRAY ARRAY[
  jsonb_build_object('fields',jsonb_build_array(jsonb_build_object('product_type',f->'admission','_subFieldId',f->'admissionField'))),
  pg_temp.person((f->>'admission')::bigint,(f->>'giftField')::bigint,shirt,'{"size":"s"}',2)
 ] LOOP
  payload:=jsonb_build_object('email','admin-order@example.invalid','ticket',jsonb_build_array(p));
  preview:=public.preview_admin_form_order(oc,org,un,fid,payload);
  PERFORM assert_eq(preview->>'code','200',concat('configured administrative preview: ',preview));
  UPDATE eshop.products SET buyer_fields=jsonb_set(buyer_fields,'{0,label}',to_jsonb((buyer_fields#>>'{0,label}')||'!')) WHERE id=shirt;
  cmd:=gen_random_uuid();
  r:=public.create_admin_form_order(oc,org,un,fid,payload,preview->>'confirmationHash',actor,cmd,client);
  PERFORM assert_eq(r->>'errorCode','ORDER_CHANGED_REPREVIEW_REQUIRED','catalog change invalidates administrative preview');
  preview:=public.preview_admin_form_order(oc,org,un,fid,payload);
  r:=public.create_admin_form_order(oc,org,un,fid,payload,preview->>'confirmationHash',actor,cmd,client);
  PERFORM assert_eq(r->>'code','200',concat('configured administrative confirmation: ',r));
  PERFORM assert_eq(public.create_admin_form_order(oc,org,un,fid,payload,preview->>'confirmationHash',actor,cmd,client)#>>'{data,order,id}',
   r#>>'{data,order,id}','administrative replay retains exact order');
 END LOOP;
 PERFORM assert_eq((SELECT count(*) FROM eshop.orders WHERE form=fid),2::bigint,'two confirmed administrative orders');
END $$;

DO $$
DECLARE f jsonb:=pg_temp.gift_catalog(); shirt bigint:=(f#>>'{products,1}')::bigint; form_id bigint:=(f->>'form')::bigint;
 oc bigint:=(f->>'occasion')::bigint; person jsonb; payload jsonb; q jsonb; altered jsonb; r jsonb; oid bigint;
 choice jsonb; extra bigint; fields jsonb; constrained jsonb; bp bigint; pool bigint; ctx bigint; revision text;
BEGIN
 UPDATE public.occasions SET features='[{"code":"discount_codes","is_enabled":true}]' WHERE id=oc;
 PERFORM public.save_discount_code(oc,'{"code":"GIFT10","kind":"percent","value":1000,"isActive":true}');
 person:=pg_temp.person((f->>'admission')::bigint,(f->>'giftField')::bigint,shirt,'{"size":"s"}',2);
 payload:=jsonb_build_object('form',f->'key','email','coupon@example.invalid','ticket',jsonb_build_array(person),
  'form_revision',public.get_customer_form_revision_internal(form_id,'regular'),
  'client_capabilities','["product_buyer_fields_v1","form_pages_v1"]'::jsonb,'discount','{"code":"GIFT10"}'::jsonb);
 q:=public.quote_order_discount(payload);
 PERFORM assert_eq(q->>'code','200',concat('configured quote: ',q));
 PERFORM assert_eq((q#>>'{quote,net}')::numeric,450::numeric,'discount on two units');
 altered:=jsonb_set(payload,'{ticket,0,fields,1,customization,note}','"For a friend"',true);
 PERFORM assert_eq(public.quote_order_discount(altered)#>>'{quote,fingerprint}',q#>>'{quote,fingerprint}','text does not reprice quote');
 altered:=jsonb_set(altered,'{discount,fingerprint}',q#>'{quote,fingerprint}');
 r:=public.create_ticket_order_client_sync_v1(altered,gen_random_uuid(),gen_random_uuid());
 PERFORM assert_eq(r->>'code','200',concat('discounted multi-unit checkout: ',r));
 oid:=(r#>>'{data,order,id}')::bigint;
 PERFORM assert_eq((SELECT sum(net_price) FROM eshop.order_product_ticket WHERE "order"=oid),450::numeric,'per-unit discount totals reconcile');
 PERFORM assert_eq((SELECT pi.amount FROM eshop.orders o JOIN eshop.payment_info pi ON pi.id=o.payment_info WHERE o.id=oid),450::numeric,'payment matches quote');

 FOREACH choice IN ARRAY ARRAY['0'::jsonb,'-1','1.5','"2"','21','null'] LOOP
  BEGIN
   PERFORM public.checked_product_quantity_internal(shirt,choice);
   RAISE EXCEPTION 'invalid quantity accepted';
  EXCEPTION WHEN raise_exception THEN IF position('PRODUCT_QUANTITY_INVALID' IN SQLERRM)=0 THEN RAISE; END IF; END;
 END LOOP;
 FOREACH fields IN ARRAY ARRAY[
  '[{"note":"ordinary","customization":{"note":"unscoped"}}]'::jsonb,
  '[{"note":"ordinary","quantity":2}]'::jsonb,
  jsonb_build_array(person#>'{fields,1}',person#>'{fields,1}')] LOOP
  BEGIN
   PERFORM public.normalize_form_ticket_answers_internal(form_id,jsonb_build_array(jsonb_build_object('fields',fields)));
   RAISE EXCEPTION 'invalid transport accepted';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM='invalid transport accepted' THEN RAISE; END IF; END;
 END LOOP;
 BEGIN
  PERFORM public.normalize_form_ticket_answers_internal(form_id,'[{"spot_customization":{"note":"unselected"}}]');
  RAISE EXCEPTION 'unselected seat accepted';
 EXCEPTION WHEN raise_exception THEN IF position('PRODUCT_BUYER_CUSTOMIZATION_INVALID' IN SQLERRM)=0 THEN RAISE; END IF; END;
 PERFORM assert_true(NOT public.product_allows_quantity_internal((f->>'admission')::bigint,
   (SELECT product_type FROM eshop.products WHERE id=(f->>'admission')::bigint)),'one admission per participant');
 -- Config survives an older product DTO that edits only a price/title.
 r:=public.update_product_client_sync_v1(jsonb_build_object('id',shirt,'occasion',oc,'title','Tričko pro hosty'),gen_random_uuid());
 PERFORM assert_eq(r->>'code','200',concat('legacy editor: ',r));
 PERFORM assert_eq((SELECT max_per_participant FROM eshop.products WHERE id=shirt),2,'old editor preserves quantity');
 PERFORM assert_eq((SELECT jsonb_array_length(buyer_fields) FROM eshop.products WHERE id=shirt),2,'old editor preserves product questions');
 -- A later binding makes each selected ticket a single allocated unit.
 INSERT INTO eshop.blueprints(occasion,organization,title) VALUES(oc,(f->>'organization')::bigint,'Festival') RETURNING id INTO bp;
 UPDATE public.forms SET blueprint=bp WHERE id=form_id;
 revision:=public.get_customer_form_revision_internal(form_id,'sale');
 INSERT INTO public.inventory_pools(occasion,title,type,sellable_capacity) VALUES(oc,'Standing','generic',2) RETURNING id INTO pool;
 INSERT INTO public.inventory_contexts(inventory_pool,title) VALUES(pool,'Standing') RETURNING id INTO ctx;
 INSERT INTO eshop.blueprint_area_bindings(blueprint,node_id,inventory_context,product) VALUES(bp,gen_random_uuid(),ctx,shirt);
 r:=public.get_form_editor_bundle_internal(form_id,false);
 PERFORM assert_eq((SELECT p->>'allows_quantity' FROM jsonb_array_elements(r#>'{data,products}') p WHERE p->>'id'=shirt::text),
  'false','Editor quantity eligibility follows area bindings');
 PERFORM assert_eq((SELECT p->>'ordered_count' FROM jsonb_array_elements(r#>'{data,products}') p WHERE p->>'id'=shirt::text),
  '2','Editor ordered count retains both non-cancelled units');
 PERFORM assert_true(revision<>public.get_customer_form_revision_internal(form_id,'sale'),'late binding changes effective form revision');
 PERFORM assert_eq((SELECT p->>'max_per_participant' FROM jsonb_array_elements(public.blueprint_form_product_catalog_internal(form_id)) p WHERE p->>'id'=shirt::text),'1','blueprint projected limit');
 r:=public.get_form_by_link(jsonb_build_object('form_link',f->'slug','client_capabilities','["form_pages_v1","product_buyer_fields_v1","cash_reservations","no_payment_deadline"]'::jsonb));
 PERFORM assert_true(jsonb_path_exists(r,'$.**.products[*] ? (@.id == $id && @.max_per_participant == 1)',jsonb_build_object('id',shirt)),'regular product projected limit after binding');
 r:=public.get_products_for_ticket_all_available((SELECT ticket FROM eshop.order_product_ticket WHERE product=shirt LIMIT 1));
 PERFORM assert_eq((SELECT p->>'max_per_participant' FROM jsonb_array_elements(r->'data') p WHERE p->>'id'=shirt::text),'1','organizer projected limit');
END $$;
ROLLBACK;
