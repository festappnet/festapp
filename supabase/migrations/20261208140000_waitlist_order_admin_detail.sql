-- Project waitlist entries without admission integrity errors.

-- SOURCE: eshop_orders/get_order_admin_detail.sql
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
