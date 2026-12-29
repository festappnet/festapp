-- Exact-order read projection. This fingerprint is a read consistency token,
-- never authorization or a command fence. No registry, trigger, locks or writes.
CREATE OR REPLACE FUNCTION public.order_admin_places_internal(p_order bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH own AS (
  SELECT x.id item_id,x.ticket,x.product,o.occasion,o.form,o.state order_state,t.state ticket_state,
   count(*) FILTER (WHERE pt.type='spot') OVER(PARTITION BY x.ticket) primary_count,
   p.title product_title
  FROM eshop.orders o JOIN eshop.order_product_ticket x ON x."order"=o.id
  JOIN eshop.tickets t ON t.id=x.ticket AND t.occasion=o.occasion
  JOIN eshop.products p ON p.id=x.product AND p.occasion=o.occasion
  JOIN eshop.product_types pt ON pt.id=p.product_type WHERE o.id=p_order
 ), admission_integrity AS MATERIALIZED (
   SELECT ticket,public.ticket_admission_integrity_internal(p_order,ticket)->>'reason' AS problem,
    EXISTS(SELECT 1 FROM eshop.order_product_ticket other WHERE other.ticket=tickets.ticket AND other."order"<>p_order) foreign_order
   FROM (SELECT DISTINCT ticket FROM own) tickets
 ), places AS (
 SELECT x.*,integrity.problem AS admission_problem,s.id spot_id,coalesce(s.blueprint,ab.blueprint) blueprint_id,
 coalesce(sb.node_id,ab.node_id) node_id,sb.group_node,sb.selection_unit,
 s.title,coalesce(sb.blocked,false) blocked,ab.node_id IS NOT NULL standing,
 CASE WHEN s.blueprint IS NOT NULL OR ab.node_id IS NOT NULL THEN
  (SELECT count(*) FROM eshop.spots sp WHERE sp.order_product_ticket=x.item_id AND sp.blueprint IS NOT NULL)
 END addressed_count,
 integrity.foreign_order,
 ip.id IS NOT NULL capacity,
 ip.id pool_id, ip.type capacity_type, ic.block_date, ic."order" context_order,
 coalesce(nullif(btrim(ip.title),''),nullif(btrim(x.product_title),'')) pool_title,
 nullif(btrim(ic.title),'') context_title,
 nullif(btrim(room.title),'') resource_title,
 nullif(btrim(slot.title),'') slot_title,
 room.id IS NOT NULL resource_assigned,
 (coalesce(slot.resource,s.resource) IS NOT NULL AND room.id IS NULL
  OR s.resource_slot IS NOT NULL AND (slot.id IS NULL OR s.resource IS NOT NULL AND s.resource<>slot.resource)) capacity_conflict,
 EXISTS(SELECT 1 FROM jsonb_array_elements(coalesce(b.layout->'nodes','[]')) n WHERE n->>'id'=coalesce(sb.node_id,ab.node_id)::text) has_node,
 (SELECT n->>'label' FROM jsonb_array_elements(coalesce(b.layout->'nodes','[]')) n WHERE n->>'id'=sb.group_node::text) group_title,
 (SELECT n->>'label' FROM jsonb_array_elements(coalesce(b.layout->'nodes','[]')) n WHERE n->>'id'=coalesce(sb.node_id,ab.node_id)::text) node_title
 FROM own x JOIN admission_integrity integrity ON integrity.ticket=x.ticket JOIN eshop.spots s ON s.order_product_ticket=x.item_id AND s.occasion=x.occasion
 LEFT JOIN eshop.blueprint_seat_bindings sb ON sb.spot=s.id AND sb.blueprint=s.blueprint
 LEFT JOIN public.forms f ON f.id=x.form AND f.occasion=x.occasion
 LEFT JOIN eshop.blueprint_area_bindings ab ON s.blueprint IS NULL AND ab.inventory_context=s.inventory_context AND ab.product=x.product
   AND ab.blueprint=coalesce(f.blueprint,(SELECT min(candidate.blueprint) FROM eshop.blueprint_area_bindings candidate
     JOIN eshop.blueprints target ON target.id=candidate.blueprint WHERE candidate.inventory_context=s.inventory_context
       AND candidate.product=x.product AND target.occasion=x.occasion HAVING count(DISTINCT candidate.blueprint)=1))
 LEFT JOIN eshop.blueprints b ON b.id=coalesce(s.blueprint,ab.blueprint) AND b.occasion=x.occasion
 -- Capacity bookings are already linked to the exact order item. They do
 -- not need a seat binding or a primary seat product on the same ticket.
 LEFT JOIN public.inventory_contexts ic ON ic.id=s.inventory_context AND s.blueprint IS NULL AND ab.node_id IS NULL
 LEFT JOIN public.inventory_pools ip ON ip.id=ic.inventory_pool AND ip.occasion=x.occasion
 LEFT JOIN public.resource_slots slot ON ip.id IS NOT NULL AND slot.id=s.resource_slot
 LEFT JOIN public.resources room ON room.id=coalesce(slot.resource,s.resource) AND room.inventory_pool=ip.id
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object(
  'spotId',spot_id,'ticketId',ticket,'admissionItemId',item_id,'productId',product,
  'blueprintId',blueprint_id,'nodeId',node_id,'groupNodeId',group_node,'selectionUnitId',selection_unit,
  'title',CASE WHEN capacity THEN nullif(concat_ws(' · ',resource_title,
    CASE WHEN NOT capacity_conflict THEN coalesce(slot_title,nullif(nullif(btrim(title),''),resource_title)) END),'')
    ELSE coalesce(node_title,title) END,
  'groupTitle',CASE WHEN capacity THEN nullif(concat_ws(' · ',pool_title,nullif(context_title,pool_title)),'') ELSE group_title END,
  'standing',standing,
  'active',NOT capacity AND ticket_state NOT IN ('storno','waitlisted') AND order_state NOT IN ('storno','stock','waitlisted')
    AND admission_problem IS NULL AND primary_count=1 AND NOT foreign_order AND NOT blocked AND (standing OR addressed_count=1) AND has_node,
  'problem',CASE WHEN capacity THEN CASE
      WHEN foreign_order OR capacity_conflict THEN 'ADMISSION_DATA_AMBIGUOUS'
      WHEN ticket_state='storno' OR order_state='storno' THEN 'HISTORICAL'
    END
    WHEN admission_problem IS NOT NULL OR primary_count<>1 OR foreign_order OR addressed_count>1 THEN 'ADMISSION_DATA_AMBIGUOUS'
    WHEN ticket_state='storno' OR order_state='storno' THEN 'HISTORICAL'
    WHEN NOT has_node THEN 'PLACE_NOT_IN_CURRENT_PLAN' WHEN blocked THEN 'BLOCKED' END
 ) || CASE WHEN capacity THEN jsonb_build_object('capacity',jsonb_build_object(
   'type',capacity_type,'blockDate',CASE WHEN context_title IS NULL THEN block_date END,
   'resourceAssigned',resource_assigned
 )) ELSE '{}'::jsonb END ORDER BY item_id,
   CASE WHEN NOT capacity THEN 0 WHEN capacity_type='accommodation' THEN 1 ELSE 2 END,
   pool_id,context_order,block_date,spot_id,node_id),'[]') FROM places;
$$;
REVOKE ALL ON FUNCTION public.order_admin_places_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- One canonical placement snapshot/fingerprint. The plan reader must not rebuild
-- payment, form, or email projections just to validate its read consistency token.
CREATE OR REPLACE FUNCTION public.order_admin_placement_internal(p_order bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; places jsonb; tickets jsonb; plans jsonb; tr bigint;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF o.id IS NULL THEN RETURN NULL; END IF;
 places:=public.order_admin_places_internal(o.id);
 SELECT min(b.id) INTO tr FROM eshop.blueprints b CROSS JOIN LATERAL public.blueprint_seating_sources_internal(b.id) source WHERE b.occasion=o.occasion AND source.form_id=o.form HAVING count(*)=1;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'ticket_symbol',t.ticket_symbol,'state',t.state,
  'note',t.note,'note_hidden',t.note_hidden,'data',t.data,
  'snapshot',public.order_ticket_admission_snapshot_internal(coalesce((SELECT v FROM jsonb_array_elements(coalesce(o.data->'tickets','[]')) v WHERE v->>'id'=t.id::text),
    (SELECT v FROM eshop.orders_history h CROSS JOIN LATERAL jsonb_array_elements(coalesce(h.data->'tickets','[]')) v
     WHERE h."order"=o.id AND v->>'id'=t.id::text ORDER BY h.created_at DESC,h.id DESC LIMIT 1)),o.occasion),
  'items',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',x.id,'productId',x.product,
    'canEditBuyerAnswers',coalesce(public.can_write_orders(o.occasion),false)
    AND o.state NOT IN ('stock','waitlisted','preparing_payment','storno') AND t.state NOT IN ('waitlisted','storno')
    AND NOT EXISTS(SELECT 1 FROM eshop.ticket_batch_items b WHERE b.ticket_id=t.id)
    AND EXISTS(SELECT 1 FROM jsonb_array_elements(o.data->'tickets') snap
     CROSS JOIN LATERAL jsonb_array_elements(snap->'products') p WHERE snap->>'id'=t.id::text
      AND p->>'order_product_ticket_id'=x.id::text AND p->>'id'=x.product::text AND jsonb_array_length(p->'buyer_fields')>0)) ORDER BY x.id),'[]') FROM eshop.order_product_ticket x WHERE x."order"=o.id AND x.ticket=t.id),
  -- Waitlist entries have no admission to validate until they are accepted.
  'admission',CASE WHEN t.state='waitlisted'
    OR (o.state='waitlisted' AND t.state='storno' AND t.ticket_symbol IS NULL) THEN '{}'::jsonb
    ELSE coalesce((SELECT jsonb_strip_nulls(jsonb_build_object('category',a.category,'reason',a.reason))
      FROM public.seating_admissions_internal(tr) a WHERE a.order_id=o.id AND a.ticket_id=t.id),'{}')
      || jsonb_strip_nulls(public.ticket_admission_integrity_internal(o.id,t.id)-'productIds') END,
  'canMoveAdmission',public.can_write_orders(o.occasion) IS TRUE AND public.order_admission_blocker_internal(o.id,t.id) IS NULL,
  'batch',(SELECT jsonb_build_object('id',i.batch_id,'title',b.title,'ordinal',i.ordinal) FROM eshop.ticket_batch_items i JOIN eshop.ticket_batches b ON b.id=i.batch_id WHERE i.ticket_id=t.id)
 ) ORDER BY t.id),'[]') INTO tickets FROM eshop.tickets t
 WHERE t.occasion=o.occasion AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x WHERE x.ticket=t.id AND x."order"=o.id);
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',b.id,'title',b.title,'layoutRevision',b.layout_revision) ORDER BY b.id),'[]') INTO plans
 FROM eshop.blueprints b WHERE b.occasion=o.occasion AND EXISTS(SELECT 1 FROM jsonb_array_elements(places) v WHERE v->>'blueprintId'=b.id::text);
 RETURN jsonb_build_object('places',places,'tickets',tickets,'plans',plans,'placementFingerprint',md5(jsonb_build_object('order',o.id,'state',o.state,'form',o.form,'transition',tr,'places',places,'tickets',tickets)::text));
END $$;
REVOKE ALL ON FUNCTION public.order_admin_placement_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.get_order_admin_detail(p_order bigint,p_occasion bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE o eshop.orders; places jsonb; tickets jsonb; plans jsonb; actions jsonb; placement jsonb;
BEGIN
 SELECT * INTO o FROM eshop.orders WHERE id=p_order;
 IF o.id IS NULL OR o.occasion IS DISTINCT FROM p_occasion OR public.can_read_orders(o.occasion) IS NOT TRUE THEN
  RETURN jsonb_build_object('code',404,'message','Order unavailable'); END IF;
 placement:=public.order_admin_placement_internal(o.id);
 places:=placement->'places';tickets:=placement->'tickets';plans:=placement->'plans';
 -- Offer outcomes belong to individual waitlist entries. Keep them out of
 -- the shared seating fingerprint, since an offer can expire without a write.
 IF o.state='waitlisted' THEN
  SELECT coalesce(jsonb_agg(ticket || CASE WHEN ticket->>'state'='waitlisted' THEN
    jsonb_build_object('waitlistLifecycle',public.get_effective_waitlist_ticket_lifecycle_internal((ticket->>'id')::bigint))
    ELSE '{}'::jsonb END ORDER BY ordinal),'[]') INTO tickets
  FROM jsonb_array_elements(tickets) WITH ORDINALITY AS entries(ticket,ordinal);
 END IF;
 actions:=public.get_order_allowed_actions_internal_v1(o.id);
 RETURN jsonb_build_object('code',200,'data',jsonb_build_object(
  'orderRevision',public.operator_order_revision_internal_v1(o.id),'order',jsonb_build_object('id',o.id,'occasion',o.occasion,'form_id',o.form,'order_symbol',o.order_symbol,'order_sequence',o.order_sequence,
   'created_at',o.created_at,'updated_at',o.updated_at,'state',o.state,'price',o.price,'currency_code',o.currency_code,
   'data',o.data,'note_hidden',o.note_hidden,'allowedActions',actions,
   'canAddAdmission',public.can_write_orders(o.occasion) IS TRUE AND public.order_admission_blocker_internal(o.id,NULL) IS NULL
     AND EXISTS(SELECT 1 FROM public.order_admission_targets_internal(o.form)),
   'email_payment_version',o.email_payment_version,
   'email_payment_fingerprint',public.order_email_payment_fingerprint(o.id),
   'payment_method',(SELECT payment_method FROM eshop.payment_info WHERE id=o.payment_info)),
  'capabilities',jsonb_build_object('write',coalesce(public.can_write_orders(o.occasion),false),'allowedActions',actions,
   'editContribution',public.can_write_orders(o.occasion) IS TRUE AND public.can_edit_order_contribution_internal(o.id)),
  'payment',public.customer_order_payment_internal(o.id)-'transactions',
  'paymentOperations',public.payment_method_context_internal(o.id),
  'customerRequests',public.customer_order_change_requests_internal(o.id,public.can_write_orders(o.occasion)),
  -- Authorized admin metadata stays readable after payment. Never issue or
  -- regenerate instructions as a side effect of viewing an order.
  'bankPaymentDetails',(SELECT jsonb_build_object(
    'account',coalesce(b.account_number_human_readable,b.account_number),
    'iban',b.account_number,'creditorName',b.creditor_name,
    'referenceKind',CASE WHEN o.currency_code='EUR' THEN 'RF' ELSE 'VS' END,
    'reference',CASE WHEN o.currency_code='EUR' THEN pi.creditor_reference ELSE pi.variable_symbol::text END)
    FROM eshop.payment_info pi JOIN eshop.bank_accounts b ON b.id=pi.bank_account
    WHERE pi.id=o.payment_info AND pi.payment_method='bank'
      AND pi.currency_code=o.currency_code),
  'waitlistSummary',CASE WHEN o.state='waitlisted' OR o.source_waitlist_order_id IS NOT NULL THEN public.get_waitlist_summary_internal(o.id) END,
  'tickets',tickets,'places',places,'placesComplete',true,'plans',plans,
  'placementFingerprint',placement->>'placementFingerprint',
  'form',(SELECT jsonb_build_object('id',f.id,'title',f.title,'blueprint',f.blueprint) FROM public.forms f WHERE f.id=o.form AND f.occasion=o.occasion),
  'fields',(SELECT coalesce(jsonb_agg(to_jsonb(ff)||jsonb_build_object('product_type_data',
    CASE WHEN pt.id IS NOT NULL THEN jsonb_build_object('id',pt.id,'title',pt.title,'description',pt.description,'type',pt.type) END)
    ORDER BY ff."order",ff.id),'[]') FROM public.form_fields ff
    LEFT JOIN eshop.product_types pt ON pt.id=ff.product_type AND pt.occasion=o.occasion WHERE ff.form=o.form),
  'productCategories',(SELECT coalesce(jsonb_object_agg(p.id::text,p.product_type),'{}') FROM eshop.products p
    WHERE p.occasion=o.occasion AND EXISTS(SELECT 1 FROM jsonb_array_elements(tickets) t
      CROSS JOIN LATERAL jsonb_array_elements(coalesce(t#>'{snapshot,products}','[]')) pr WHERE pr->>'id'=p.id::text)),
  'answers',coalesce(o.data->'fields','[]'),
  'emailSummary',public.get_order_email_summary(o.id)
 ));
END $$;
REVOKE ALL ON FUNCTION public.get_order_admin_detail(bigint,bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_order_admin_detail(bigint,bigint) TO authenticated;
