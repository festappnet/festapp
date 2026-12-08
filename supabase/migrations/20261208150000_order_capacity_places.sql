-- Show order capacity allocations alongside blueprint seating.

-- SOURCE: eshop_orders/get_order_admin_detail.sql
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
