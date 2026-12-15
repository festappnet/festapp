-- Scope inferred seating worklists to matching offers and recorded placements.

-- SOURCE: blueprint/seating_context.sql
CREATE OR REPLACE FUNCTION public.blueprint_seating_sources_internal(p_blueprint bigint)
RETURNS TABLE(form_id bigint) LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 SELECT f.id FROM public.forms f JOIN eshop.blueprints b ON b.occasion=f.occasion AND b.id=p_blueprint
 -- A sole plan is not a form binding. Unlinked forms participate through
 -- a matching offer or a recorded placement, even after an offer is retired.
 WHERE f.blueprint=b.id OR (f.blueprint IS NULL AND (
   EXISTS(SELECT 1 FROM public.form_fields ff JOIN eshop.products p ON p.product_type=ff.product_type
     WHERE ff.form=f.id AND NOT ff.is_hidden AND p.occasion=b.occasion AND NOT p.is_hidden
       AND (EXISTS(SELECT 1 FROM eshop.blueprint_seat_bindings sb JOIN eshop.spots sp ON sp.id=sb.spot
                   WHERE sb.blueprint=b.id AND sp.product=p.id)
         OR EXISTS(SELECT 1 FROM eshop.blueprint_area_bindings ab WHERE ab.blueprint=b.id AND ab.product=p.id)))
   OR EXISTS(SELECT 1 FROM eshop.orders o JOIN eshop.order_product_ticket x ON x."order"=o.id
     JOIN eshop.spots s ON s.order_product_ticket=x.id AND s.occasion=b.occasion
     WHERE o.form=f.id AND o.occasion=b.occasion AND (s.blueprint=b.id OR (s.blueprint IS NULL AND
       -- Match order_admin_places_internal: generic inventory is a standing
       -- placement only if the product and context identify exactly one plan.
       b.id=(SELECT min(ab.blueprint) FROM eshop.blueprint_area_bindings ab
         JOIN eshop.blueprints target ON target.id=ab.blueprint AND target.occasion=b.occasion
         WHERE ab.inventory_context=s.inventory_context AND ab.product=x.product
         HAVING count(DISTINCT ab.blueprint)=1))))));
$$;
CREATE OR REPLACE FUNCTION public.seating_admissions_internal(p_blueprint bigint)
RETURNS TABLE(ticket_id bigint,item_id bigint,order_id bigint,form_id bigint,product_id bigint,spot_id bigint,
 category text,reason text,ticket_symbol text,order_symbol text,holder text,product_title text)
LANGUAGE sql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH scope AS (SELECT * FROM eshop.blueprints WHERE id=p_blueprint),
 sources AS (SELECT f.form_id AS form,s.id AS blueprint,s.occasion,form.blueprint IS NOT NULL AS linked
 FROM scope s CROSS JOIN LATERAL public.blueprint_seating_sources_internal(s.id) f
 JOIN public.forms form ON form.id=f.form_id),
 base AS (
 SELECT t.id ticket_id,t.occasion ticket_occasion,o.id order_id,o.form form_id,t.state ticket_state,o.state order_state,
 t.ticket_symbol,o.order_symbol,coalesce(public.get_waitlist_ticket_display_name_internal(o.form,t.data,o.data),'') holder,
 s.blueprint,s.occasion,s.linked,
 bool_or(EXISTS(SELECT 1 FROM eshop.spots sp WHERE sp.order_product_ticket=own.id
   AND sp.blueprint=s.blueprint)) AS placed_here,
 (SELECT count(DISTINCT x."order") FROM eshop.order_product_ticket x WHERE x.ticket=t.id) order_count,
 (SELECT count(*) FROM eshop.order_product_ticket x JOIN eshop.products p ON p.id=x.product
 JOIN eshop.product_types pt ON pt.id=p.product_type WHERE x.ticket=t.id AND x."order"=o.id AND pt.type='spot') primary_count,
 (SELECT min(x.id) FROM eshop.order_product_ticket x JOIN eshop.products p ON p.id=x.product
 JOIN eshop.product_types pt ON pt.id=p.product_type WHERE x.ticket=t.id AND x."order"=o.id AND pt.type='spot') item_id,
 CASE WHEN t.state='waitlisted' OR o.state='waitlisted' THEN public.get_effective_waitlist_ticket_lifecycle_internal(t.id) END waiting_state
 FROM sources s JOIN eshop.orders o ON o.form=s.form JOIN eshop.order_product_ticket own ON own."order"=o.id
 JOIN eshop.tickets t ON t.id=own.ticket
 WHERE t.state IS DISTINCT FROM 'storno' AND o.state NOT IN ('storno','stock')
 GROUP BY t.id,o.id,s.blueprint,s.occasion,s.linked),
 facts AS (
 SELECT a.*,x.product product_id,p.occasion product_occasion,p.title product_title,
 ARRAY(SELECT sp.id FROM eshop.spots sp JOIN eshop.blueprint_seat_bindings sb ON sb.spot=sp.id
 WHERE sp.order_product_ticket=a.item_id AND sp.product=x.product AND sb.blueprint=a.blueprint AND NOT sb.blocked) placements,
 EXISTS(SELECT 1 FROM eshop.spots sp WHERE sp.order_product_ticket=a.item_id AND sp.blueprint IS NOT NULL AND sp.blueprint<>a.blueprint) foreign_placement,
 EXISTS(SELECT 1 FROM eshop.spots sp JOIN eshop.blueprint_seat_bindings sb ON sb.spot=sp.id WHERE sb.blueprint=a.blueprint AND sp.product=x.product) addressed,
 EXISTS(SELECT 1 FROM eshop.blueprint_area_bindings ab WHERE ab.blueprint=a.blueprint AND ab.product=x.product) standing,
 EXISTS(SELECT 1 FROM eshop.ticket_batch_items bi WHERE bi.ticket_id=a.ticket_id) printed,
 EXISTS(SELECT 1 FROM jsonb_array_elements(coalesce(o.data->'tickets','[]')) tj
 WHERE tj->>'id'=a.ticket_id::text AND (SELECT count(*) FROM jsonb_array_elements(coalesce(tj->'products','[]')) pj WHERE pj->>'id'=x.product::text)=1) snapshot_valid,
 EXISTS(SELECT 1 FROM eshop.blueprint_area_bindings ab JOIN eshop.product_inventory_contexts pic ON pic.product=ab.product AND pic.inventory_context=ab.inventory_context
 WHERE ab.blueprint=a.blueprint AND ab.product=x.product AND
 (SELECT count(*) FROM eshop.spots sp WHERE sp.order_product_ticket=a.item_id AND sp.inventory_context=pic.inventory_context)>=pic.quantity)
 AND NOT EXISTS(SELECT 1 FROM eshop.product_inventory_contexts pic WHERE pic.product=x.product AND
 (SELECT count(*) FROM eshop.spots sp WHERE sp.order_product_ticket=a.item_id AND sp.inventory_context=pic.inventory_context)<>pic.quantity) standing_valid
 FROM base a LEFT JOIN eshop.order_product_ticket x ON x.id=a.item_id LEFT JOIN eshop.products p ON p.id=x.product
 JOIN eshop.orders o ON o.id=a.order_id),
 classified AS (
 SELECT f.*,CASE
 WHEN waiting_state IN ('waiting','offered') THEN NULL
 WHEN order_state='preparing_payment' THEN 'PAYMENT_PENDING'
 WHEN primary_count<>1 OR order_count<>1 OR ticket_occasion IS DISTINCT FROM occasion OR product_occasion IS DISTINCT FROM occasion OR NOT snapshot_valid THEN 'ADMISSION_DATA_AMBIGUOUS'
 WHEN foreign_placement THEN 'ADMISSION_ASSIGNED_ELSEWHERE'
 WHEN addressed AND standing THEN 'PLACEMENT_MODE_AMBIGUOUS'
 WHEN cardinality(placements)>1 THEN 'ADMISSION_DATA_AMBIGUOUS'
 WHEN cardinality(placements)=1 THEN NULL
 WHEN standing AND standing_valid THEN NULL
 WHEN ticket_state='used' THEN 'USED_TICKET_PROTECTED'
 WHEN printed THEN 'BATCH_TICKET_PRINT_IMMUTABLE'
 WHEN standing THEN 'INVENTORY_CONFLICT'
 WHEN NOT addressed THEN 'PRODUCT_MISMATCH' END problem
 FROM facts f
 -- A form can sell both ordinary registrations and plan admissions. Only
 -- explicit bindings require every sold product to have plan coverage.
 WHERE linked OR placed_here OR addressed OR standing
   OR ticket_state='waitlisted' OR order_state='waitlisted'
   -- An ambiguous ticket can have a matching second admission. Never rely
   -- on the representative (minimum) item to decide membership in that case.
   OR (primary_count>1 AND EXISTS(
     SELECT 1 FROM eshop.order_product_ticket other
     WHERE other.ticket=f.ticket_id AND other."order"=f.order_id AND (
       EXISTS(SELECT 1 FROM eshop.blueprint_seat_bindings sb JOIN eshop.spots sp ON sp.id=sb.spot
         WHERE sb.blueprint=f.blueprint AND sp.product=other.product)
       OR EXISTS(SELECT 1 FROM eshop.blueprint_area_bindings ab
         WHERE ab.blueprint=f.blueprint AND ab.product=other.product)))))
 SELECT DISTINCT ON(ticket_id) ticket_id,item_id,order_id,form_id,product_id,placements[1],
 CASE WHEN waiting_state='offered' THEN 'offered' WHEN waiting_state='waiting' OR ticket_state='waitlisted' OR order_state='waitlisted' THEN 'waiting'
 WHEN problem IS NOT NULL THEN 'blocked' WHEN cardinality(placements)=1 THEN 'assigned'
 WHEN standing THEN 'standing' ELSE 'unassigned' END,CASE WHEN problem IS NULL AND cardinality(placements)=1 AND ticket_state='used' THEN 'USED_TICKET_PROTECTED' WHEN problem IS NULL AND cardinality(placements)=1 AND printed THEN 'BATCH_TICKET_PRINT_IMMUTABLE' ELSE problem END,ticket_symbol,order_symbol,holder,product_title FROM classified ORDER BY ticket_id,order_id
$$;
REVOKE ALL ON FUNCTION public.blueprint_seating_sources_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.seating_admissions_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;
