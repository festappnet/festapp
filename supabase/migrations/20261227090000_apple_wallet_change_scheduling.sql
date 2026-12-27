-- Schedule Apple Wallet checks on explicit changes, time boundaries and bounded repair.

-- SOURCE: ticket_wallet/apple_worker_schedule_schema.sql
-- NULL also identifies a lease issued before the scheduling migration.
ALTER TABLE eshop.apple_ticket_wallet_passes ADD COLUMN IF NOT EXISTS lease_next_check timestamptz;

-- SOURCE: ticket_wallet/projection.sql
CREATE OR REPLACE FUNCTION public.ticket_wallet_state_internal(p_ticket bigint)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE t eshop.tickets; o public.occasions; f jsonb; c eshop.ticket_wallet_capabilities; state text;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO c FROM eshop.ticket_wallet_capabilities WHERE ticket_id=p_ticket;
 SELECT * INTO t FROM eshop.tickets WHERE id=public.ticket_wallet_source_ticket_internal(p_ticket);
 SELECT oc.* INTO o FROM public.occasions oc JOIN eshop.orders ord ON ord.occasion=oc.id WHERE ord.id=c.order_id;
 SELECT x INTO f FROM jsonb_array_elements(o.features) x WHERE x->>'code'='ticket';
 state:='INACTIVE';
 IF t.id IS NOT NULL AND t.occasion=c.occasion AND o.organization=c.organization
 AND coalesce((f->>'is_enabled')::boolean,false) AND c.revoked_at IS NULL
 AND o.start_time IS NOT NULL AND o.end_time IS NOT NULL AND nullif(btrim(o.title),'') IS NOT NULL
 AND t.ticket_symbol IS NOT NULL AND t.state IN ('paid','sent','used')
 AND EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.orders ord ON ord.id=x."order"
  WHERE x.ticket=t.id AND ord.id=c.order_id AND ord.occasion=t.occasion AND ord.state IN ('paid','sent'))
 AND NOT EXISTS(SELECT 1 FROM eshop.order_product_ticket x JOIN eshop.orders ord ON ord.id=x."order"
  WHERE x.ticket=t.id AND (ord.occasion IS DISTINCT FROM t.occasion OR ord.state NOT IN ('paid','sent')))
 AND public.provider_ticket_admission_allowed_internal(t.id)
 AND (c.transfer_id IS NOT NULL OR NOT public.ticket_transfer_completed_internal(t.id)) THEN
  state:=CASE WHEN o.end_time<=now() OR (c.expires_at<=now() AND
   (c.event_end_at IS NOT DISTINCT FROM o.end_time OR c.reissue_after IS NOT NULL)) THEN 'EXPIRED' WHEN t.state='used' THEN 'COMPLETED' ELSE 'ACTIVE' END;
 END IF;
 RETURN state;
END $$;

-- SOURCE: ticket_wallet/enqueue.sql
CREATE OR REPLACE FUNCTION public.enqueue_ticket_wallet_internal(p_tickets bigint[])
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
DECLARE w eshop.ticket_wallet_objects; affected bigint[]; apple_ticket bigint;
BEGIN
 SELECT ARRAY(
  SELECT unnest(p_tickets)
  UNION
  SELECT c.ticket_id FROM eshop.ticket_transfers r JOIN eshop.ticket_wallet_capabilities c ON c.transfer_id=r.id
  WHERE r.ticket_id=ANY(p_tickets) AND r.state='completed'
 ) INTO affected;
 FOR w IN SELECT * FROM eshop.ticket_wallet_objects WHERE ticket_id=ANY(affected) ORDER BY ticket_id LOOP
  INSERT INTO eshop.ticket_wallet_work(kind,resource,organization,occasion,ticket_id)
  VALUES('object',w.object_id,w.organization,w.occasion,w.ticket_id)
  ON CONFLICT(provider,kind,resource) DO UPDATE SET requested=ticket_wallet_work.requested+1,
   due_at=least(ticket_wallet_work.due_at,now()),
   dirty_since=CASE WHEN ticket_wallet_work.requested=ticket_wallet_work.applied THEN now() ELSE ticket_wallet_work.dirty_since END;
 END LOOP;
 -- Same source IDs, including transferred passes. Lock in ticket order.
 FOR apple_ticket IN SELECT ticket_id FROM eshop.apple_ticket_wallet_passes
  WHERE ticket_id=ANY(affected) ORDER BY ticket_id FOR UPDATE LOOP
  UPDATE eshop.apple_ticket_wallet_passes SET next_check=now() WHERE ticket_id=apple_ticket AND next_check>now();
 END LOOP;
END $$;

-- SOURCE: ticket_wallet/capabilities.sql
CREATE OR REPLACE FUNCTION public.ticket_transfer_revoke_wallet_internal(p_ticket bigint)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
BEGIN
 UPDATE eshop.ticket_wallet_capabilities SET revoked_at=coalesce(revoked_at,clock_timestamp()) WHERE ticket_id=p_ticket;
 PERFORM public.enqueue_ticket_wallet_internal(ARRAY[p_ticket]);
END $$;

-- SOURCE: ticket_wallet/control.sql
CREATE OR REPLACE FUNCTION public.pause_ticket_wallet(p_organization bigint,p_paused boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 PERFORM pg_advisory_xact_lock(hashtextextended('wallet-claim:'||p_organization,0));
 UPDATE eshop.ticket_wallet_integrations SET paused=p_paused WHERE organization=p_organization;
 IF NOT FOUND THEN RAISE EXCEPTION 'wallet_integration_missing'; END IF;
 IF NOT p_paused THEN
  PERFORM public.enqueue_wallet_scope_internal(NULL,p_organization);
 END IF;
END $$;

-- SOURCE: ticket_wallet/maintenance.sql
CREATE OR REPLACE FUNCTION public.maintain_ticket_wallet(p_limit integer DEFAULT 100)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE s eshop.ticket_wallet_work; w eshop.ticket_wallet_objects; n integer:=0; last_id bigint; scope_tickets bigint[]; scope_done boolean; batch_size integer:=greatest(1,least(1000,p_limit));
BEGIN
 PERFORM public.require_service_role();
 -- Idempotent adoption includes never-synced, deleted and uncertain identities.
 -- No fake applied version. Legacy leases must have drained before cutover.
 FOR w IN SELECT o.* FROM eshop.ticket_wallet_objects o WHERE NOT EXISTS(
  SELECT 1 FROM eshop.ticket_wallet_work q WHERE q.kind='object' AND q.resource=o.object_id) OR NOT EXISTS(
  SELECT 1 FROM eshop.ticket_wallet_work cls WHERE cls.kind='class' AND cls.resource=o.class_id)
  ORDER BY o.ticket_id LIMIT batch_size LOOP
  PERFORM public.refresh_ticket_wallet_term_internal(w.ticket_id);
  PERFORM public.enqueue_wallet_class_internal(w.ticket_id);
  PERFORM public.enqueue_ticket_wallet_internal(ARRAY[w.ticket_id]);n:=n+1;
 END LOOP;
 SELECT * INTO s FROM eshop.ticket_wallet_work WHERE kind IN ('occasion','organization') AND requested>applied AND due_at<=now()
 ORDER BY dirty_since,kind,resource LIMIT 1 FOR UPDATE SKIP LOCKED;
 IF FOUND THEN
  IF s.cursor_version<>s.requested THEN s.cursor_ticket:=0; END IF;
  SELECT ARRAY(
   (SELECT ticket_id FROM eshop.ticket_wallet_objects WHERE organization=s.organization
    AND (s.kind='organization' OR occasion=s.occasion) AND ticket_id>s.cursor_ticket
    ORDER BY ticket_id LIMIT batch_size+1)
   UNION
   (SELECT ticket_id FROM eshop.apple_ticket_wallet_passes WHERE organization=s.organization
    AND (s.kind='organization' OR occasion=s.occasion) AND ticket_id>s.cursor_ticket
    ORDER BY ticket_id LIMIT batch_size+1)
   ORDER BY ticket_id LIMIT batch_size+1
  ) INTO scope_tickets;
  scope_done:=cardinality(scope_tickets)<=batch_size;
  scope_tickets:=scope_tickets[1:batch_size];
  FOREACH last_id IN ARRAY scope_tickets LOOP
   PERFORM public.refresh_ticket_wallet_term_internal(last_id);
   PERFORM public.enqueue_wallet_class_internal(last_id);
  END LOOP;
  PERFORM public.enqueue_ticket_wallet_internal(scope_tickets);
  last_id:=coalesce(scope_tickets[cardinality(scope_tickets)],s.cursor_ticket);
  n:=n+cardinality(scope_tickets);
  UPDATE eshop.ticket_wallet_work SET cursor_ticket=last_id,cursor_version=s.requested,captured=s.requested,
   applied=CASE WHEN scope_done THEN s.requested ELSE applied END
   WHERE provider=s.provider AND kind=s.kind AND resource=s.resource;
 END IF;
 -- Class repair is independently fenced; never acquire a class after object work.
 FOR s IN SELECT * FROM eshop.ticket_wallet_work WHERE kind='class' AND repair_at<=now()
  ORDER BY repair_at,resource LIMIT batch_size FOR UPDATE SKIP LOCKED LOOP
  UPDATE eshop.ticket_wallet_work SET requested=requested+1,due_at=least(due_at,now()),
   dirty_since=CASE WHEN requested=applied THEN now() ELSE dirty_since END,repair_at=now()+interval '1 day'
   WHERE provider=s.provider AND kind=s.kind AND resource=s.resource;
 END LOOP;
 -- Slow remote repair and precise time transitions use the same work owner.
 FOR s IN SELECT * FROM eshop.ticket_wallet_work WHERE kind='object'
  AND (repair_at<=now() OR boundary_at<=now()) ORDER BY least(repair_at,coalesce(boundary_at,repair_at)),resource LIMIT batch_size FOR UPDATE SKIP LOCKED LOOP
  PERFORM public.enqueue_ticket_wallet_internal(ARRAY[s.ticket_id]);
  UPDATE eshop.ticket_wallet_work SET repair_at=now()+interval '1 day',boundary_at=NULL WHERE provider=s.provider AND kind=s.kind AND resource=s.resource;
  n:=n+1;
 END LOOP;
 RETURN jsonb_build_object('scheduled',n);
END $$;

-- SOURCE: ticket_wallet/apple_updates.sql
CREATE OR REPLACE FUNCTION public.refresh_apple_ticket_wallet_internal(p_ticket bigint)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE w eshop.apple_ticket_wallet_passes; v_projection jsonb; fingerprint text;
BEGIN
 PERFORM public.require_service_role();
 SELECT * INTO w FROM eshop.apple_ticket_wallet_passes WHERE ticket_id=p_ticket FOR UPDATE;
 IF NOT FOUND THEN RETURN; END IF;
 -- The projection reads the current occasion term. Do not write capabilities
 -- while holding a pass lock: capability writers enqueue in the opposite order.
 v_projection:=public.ticket_wallet_projection_internal(p_ticket);
 -- Deleted/revoked tickets retain the last presentation, marked void, without losing identity.
 IF v_projection->>'state'='INACTIVE' THEN v_projection:=w.projection||jsonb_build_object('state','INACTIVE'); END IF;
 fingerprint:=encode(extensions.digest(v_projection::text,'sha256'),'hex');
 IF fingerprint IS DISTINCT FROM w.projection_hash THEN
  UPDATE eshop.apple_ticket_wallet_passes SET projection=v_projection,projection_hash=fingerprint,
   update_tag=nextval('eshop.apple_ticket_wallet_update_tag'),
   updated_at=greatest(date_trunc('second',clock_timestamp()),date_trunc('second',w.updated_at)+interval '1 second'),next_check=now()
  WHERE ticket_id=p_ticket;
 END IF;
END $$;
CREATE OR REPLACE FUNCTION public.claim_apple_ticket_wallet()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE w eshop.apple_ticket_wallet_passes; lease_id uuid; expires timestamptz; boundary timestamptz;
BEGIN
 PERFORM public.require_service_role();
 SELECT a.* INTO w FROM eshop.apple_ticket_wallet_passes a JOIN eshop.ticket_wallet_integrations i ON i.organization=a.organization
 WHERE NOT i.paused AND i.apple_pass_type_identifier=a.pass_type AND i.apple_team_identifier=a.team AND i.environment=a.environment
 AND a.next_check<=now() AND (a.lease_until IS NULL OR a.lease_until<=clock_timestamp())
 ORDER BY a.next_check,a.ticket_id FOR UPDATE OF a SKIP LOCKED LIMIT 1;
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM public.refresh_apple_ticket_wallet_internal(w.ticket_id);
 SELECT * INTO w FROM eshop.apple_ticket_wallet_passes WHERE ticket_id=w.ticket_id;
 IF w.projection->>'state' IN ('ACTIVE','COMPLETED') THEN
  boundary:=(w.projection#>>'{occasion,end_time}')::timestamptz;
  SELECT least(boundary,CASE WHEN c.event_end_at IS NOT DISTINCT FROM boundary OR c.reissue_after IS NOT NULL
   THEN c.expires_at END) INTO boundary FROM eshop.ticket_wallet_capabilities c WHERE c.ticket_id=w.ticket_id;
 END IF;
 lease_id:=extensions.gen_random_uuid();
 expires:=clock_timestamp()+interval '45 seconds';
 -- An abandoned claim becomes due at lease expiry. Explicit invalidation can
 -- lower next_check while a lease is active, and finish must preserve it.
 UPDATE eshop.apple_ticket_wallet_passes SET lease=lease_id,lease_until=expires,
  next_check=expires,lease_next_check=coalesce(boundary,'infinity') WHERE ticket_id=w.ticket_id;
 RETURN jsonb_build_object('ticketId',w.ticket_id,'lease',lease_id,'passTypeIdentifier',w.pass_type,'teamIdentifier',w.team,'updateTag',w.update_tag::text);
END $$;
CREATE OR REPLACE FUNCTION public.apple_wallet_push_targets(p_ticket bigint,p_lease uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE w eshop.apple_ticket_wallet_passes;
BEGIN
 PERFORM public.require_service_role();
 SELECT a.* INTO w FROM eshop.apple_ticket_wallet_passes a JOIN eshop.ticket_wallet_integrations i ON i.organization=a.organization
 WHERE a.ticket_id=p_ticket AND a.lease=p_lease AND a.lease_until>clock_timestamp()+interval '5 seconds'
 AND NOT i.paused AND i.apple_pass_type_identifier=a.pass_type AND i.apple_team_identifier=a.team AND i.environment=a.environment;
 IF NOT FOUND THEN RAISE EXCEPTION 'wallet_lease_lost'; END IF;
 RETURN (SELECT coalesce(jsonb_agg(x),'[]') FROM (SELECT DISTINCT d.push_token AS "pushToken" FROM eshop.apple_ticket_wallet_devices d
 WHERE d.serial=w.serial AND d.pass_type=w.pass_type AND d.notified_tag<w.update_tag ORDER BY d.push_token LIMIT 20) x);
END $$;
CREATE OR REPLACE FUNCTION public.finish_apple_ticket_wallet(p_ticket bigint,p_lease uuid,p_ok boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 UPDATE eshop.apple_ticket_wallet_passes w SET lease=NULL,lease_until=NULL,lease_next_check=NULL,
  failures=CASE WHEN p_ok THEN 0 ELSE least(failures+1,20) END,
  next_check=least(
   w.lease_next_check,
   CASE WHEN w.lease_next_check IS NULL AND w.next_check<=now() THEN w.next_check
        WHEN w.lease_next_check IS NOT NULL AND w.next_check<>w.lease_until THEN w.next_check END,
   CASE WHEN NOT p_ok THEN now()+make_interval(secs=>least(3600,15*power(2,least(failures,8)))::integer)
        WHEN EXISTS(SELECT 1 FROM eshop.apple_ticket_wallet_devices d WHERE d.serial=w.serial
         AND d.pass_type=w.pass_type AND d.notified_tag<w.update_tag) THEN now()
        WHEN w.lease_next_check IS NULL THEN now()+interval '1 minute'
        ELSE now()+interval '15 minutes' END)
 WHERE ticket_id=p_ticket AND lease=p_lease AND lease_until>clock_timestamp();
 RETURN FOUND;
END $$;
CREATE OR REPLACE FUNCTION public.list_apple_wallet_updates(p_device text,p_pass_type text,p_since text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE result jsonb; latest bigint; ticket bigint;
BEGIN
 PERFORM public.require_service_role();
 IF p_device IS NULL OR (length(p_device) NOT BETWEEN 16 AND 256 OR p_device !~ '^[A-Za-z0-9._-]+$') OR (p_since IS NOT NULL AND p_since !~ '^[0-9]{1,18}$') THEN RETURN NULL; END IF;
 -- Device library identifiers are opaque Apple capabilities, never a customer/ticket lookup.
 FOR ticket IN SELECT w.ticket_id FROM eshop.apple_ticket_wallet_passes w JOIN eshop.apple_ticket_wallet_devices d ON d.serial=w.serial AND d.pass_type=w.pass_type
 WHERE d.device=p_device AND d.pass_type=p_pass_type ORDER BY w.ticket_id LOOP
  PERFORM public.refresh_apple_ticket_wallet_internal(ticket);
 END LOOP;
 SELECT jsonb_agg(w.serial ORDER BY w.serial),max(w.update_tag) INTO result,latest
 FROM eshop.apple_ticket_wallet_passes w JOIN eshop.apple_ticket_wallet_devices d ON d.serial=w.serial AND d.pass_type=w.pass_type
 JOIN eshop.ticket_wallet_integrations i ON i.organization=w.organization AND NOT i.paused
 WHERE d.device=p_device AND d.pass_type=p_pass_type AND (p_since IS NULL OR w.update_tag>p_since::bigint);
 IF result IS NULL THEN RETURN NULL; END IF;
 RETURN jsonb_build_object('serialNumbers',result,'lastUpdated',latest::text);
END $$;

-- SOURCE: ticket_wallet/worker.sql
CREATE OR REPLACE FUNCTION public.wake_ticket_wallet_worker()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE target text;
BEGIN
 PERFORM public.require_service_role();
 PERFORM public.maintain_ticket_wallet(100);
 SELECT worker_url INTO target FROM eshop.ticket_wallet_worker WHERE singleton;
 IF target IS NULL OR (NOT EXISTS(SELECT 1 FROM eshop.ticket_wallet_work w JOIN eshop.ticket_wallet_integrations i ON i.organization=w.organization WHERE NOT i.paused AND w.kind IN ('class','object') AND w.requested>w.applied AND w.due_at<=now() AND (w.lease_until IS NULL OR w.lease_until<=now())) AND NOT EXISTS(SELECT 1 FROM eshop.apple_ticket_wallet_passes a JOIN eshop.ticket_wallet_integrations i ON i.organization=a.organization WHERE NOT i.paused AND i.apple_pass_type_identifier=a.pass_type AND i.apple_team_identifier=a.team
 AND i.environment=a.environment AND a.next_check<=now() AND (a.lease_until IS NULL OR a.lease_until<=clock_timestamp()))) THEN RETURN; END IF;
 PERFORM net.http_post(url:=target,body:=jsonb_build_object('requestSecret',public.generate_request_secret(120)),timeout_milliseconds:=5000);
END $$;
