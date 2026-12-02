-- Share notification batching and released form-link product catalog reads.
SET LOCAL ROLE postgres;
DROP FUNCTION
  public.notification_center_batch_internal(public.notification_center_events,public.notification_center_deliveries),
  public.notification_center_prepared_batch_at(public.notification_center_events,public.notification_center_deliveries,timestamptz)
RESTRICT;

-- SOURCE: notification_center/shared.sql
CREATE OR REPLACE FUNCTION public.notification_center_batch_internal(
 e public.notification_center_events,d public.notification_center_deliveries,p_anchor timestamptz,p_mark_own_action boolean)
RETURNS TABLE(batch_id text,is_read boolean,after_sequence bigint,through_sequence bigint,group_key text)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path=public,extensions AS $$
 WITH state AS (
  SELECT coalesce((SELECT read_through_sequence FROM public.notification_center_user_state
   WHERE organization=d.organization AND recipient=d.recipient),0) baseline,
   CASE WHEN e.occasion IS NOT NULL AND e.kind NOT IN ('email_problem','bank_problem','payment_problem','provider_problem')
    THEN 'occasion-kind:'||e.occasion||':'||e.kind ELSE 'event:'||e.id END key),
 receipt AS (
  SELECT b.* FROM public.notification_center_read_batches b,state s
  WHERE b.organization=d.organization AND b.recipient=d.recipient AND b.group_key=s.key
   AND b.read_at<=p_anchor AND d.sequence>b.after_sequence AND d.sequence<=b.through_sequence
  ORDER BY b.through_sequence,b.read_at,b.id LIMIT 1),
 bounds AS (
  SELECT s.*,greatest(s.baseline,coalesce((SELECT max(b.through_sequence)
   FROM public.notification_center_read_batches b WHERE b.organization=d.organization
    AND b.recipient=d.recipient AND b.group_key=s.key AND b.read_at<=p_anchor),0)) last_read,
   p_mark_own_action AND e.actor=d.recipient AND e.kind IN ('order_created','order_cancelled') own_action FROM state s)
 SELECT CASE WHEN coalesce(s.own_action,false) THEN s.key||':self'
   WHEN d.sequence<=s.baseline THEN s.key||':legacy'
   WHEN r.id IS NOT NULL THEN s.key||':batch:'||r.after_sequence
   ELSE s.key||':batch:'||s.last_read END,
  coalesce(s.own_action,false) OR d.sequence<=s.baseline OR r.id IS NOT NULL,
  CASE WHEN coalesce(s.own_action,false) OR d.sequence<=s.baseline THEN 0
   WHEN r.id IS NOT NULL THEN r.after_sequence ELSE s.last_read END,
  CASE WHEN coalesce(s.own_action,false) THEN d.sequence WHEN d.sequence<=s.baseline THEN s.baseline
   WHEN r.id IS NOT NULL THEN r.through_sequence ELSE d.sequence END,s.key
 FROM bounds s LEFT JOIN receipt r ON true;
$$;
REVOKE ALL ON FUNCTION public.notification_center_batch_internal(public.notification_center_events,public.notification_center_deliveries,timestamptz,boolean) FROM PUBLIC,anon,authenticated,service_role;

-- SOURCE: notification_center/prepared_projection.sql
CREATE OR REPLACE FUNCTION public.notification_center_prepared_apply(e public.notification_center_events,d public.notification_center_deliveries,p_anchor timestamptz DEFAULT clock_timestamp(),p_privacy jsonb DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SET search_path=public,extensions AS $$
#variable_conflict use_column
DECLARE old public.notification_center_view_members; b record; id text; visible boolean; places bigint; context jsonb; multi boolean; facts jsonb;
BEGIN
 SELECT * INTO old FROM public.notification_center_view_members WHERE organization=d.organization AND recipient=d.recipient AND event_id=d.event_id;
 IF FOUND AND old.sequence>d.sequence THEN RETURN; END IF;
 SELECT * INTO b FROM public.notification_center_batch_internal(e,d,p_anchor,false);
 id:=CASE WHEN e.kind IN ('email_problem','bank_problem','payment_problem','provider_problem') OR e.occasion IS NULL THEN e.id::text WHEN b.is_read THEN b.group_key||':history:read' ELSE b.batch_id||':unread' END;
 visible:=public.notification_center_prepared_policy(e,p_anchor,coalesce(p_privacy,(SELECT privacy FROM public.notification_center_projection_scopes WHERE organization=d.organization AND recipient=d.recipient)));
 facts:=public.notification_center_event_facts_internal(e);
 places:=nullif((facts->>'count')::bigint,0);
 context:=facts->'formContext';
 multi:=(facts->>'allowsMultiple')::boolean;
 IF old.eligible THEN
  UPDATE public.notification_center_batch_summaries SET activity_count=activity_count-1,known_count=known_count-(old.places IS NOT NULL)::int,
   places=places-coalesce(old.places,0),multiple_count=multiple_count-old.multiple::int
   WHERE organization=d.organization AND recipient=d.recipient AND id=old.batch_id;
 END IF;
 INSERT INTO public.notification_center_view_members(organization,recipient,event_id,sequence,attention_revision,source_revision,group_key,batch_id,is_read,after_sequence,through_sequence,eligible,occurred_at,expires_at,places,multiple)
 VALUES(d.organization,d.recipient,e.id,d.sequence,d.attention_revision,e.view_revision,b.group_key,id,b.is_read,b.after_sequence,b.through_sequence,visible,e.occurred_at,
  CASE WHEN e.kind NOT IN ('email_problem','bank_problem','payment_problem','provider_problem') THEN e.occurred_at+interval '30 days' END,places,multi)
 ON CONFLICT(organization,recipient,event_id) DO UPDATE SET sequence=excluded.sequence,attention_revision=excluded.attention_revision,source_revision=excluded.source_revision,
 group_key=excluded.group_key,batch_id=excluded.batch_id,is_read=excluded.is_read,after_sequence=excluded.after_sequence,through_sequence=excluded.through_sequence,
 eligible=excluded.eligible,occurred_at=excluded.occurred_at,expires_at=excluded.expires_at,places=excluded.places,multiple=excluded.multiple;
 DELETE FROM public.notification_center_member_subjects WHERE organization=d.organization AND recipient=d.recipient AND event_id=e.id;
 INSERT INTO public.notification_center_member_subjects(organization,recipient,event_id,subject)
 SELECT d.organization,d.recipient,e.id,subject FROM public.notification_center_prepared_subjects(e) subject ON CONFLICT DO NOTHING;
 IF visible THEN
  INSERT INTO public.notification_center_batch_summaries(organization,recipient,id,group_key,kind,occasion,is_read,after_sequence,through_sequence,activity_count,known_count,places,multiple_count,latest_at,latest_event,preview_events)
  VALUES(d.organization,d.recipient,id,b.group_key,e.kind,e.occasion,b.is_read,b.after_sequence,d.sequence,1,(places IS NOT NULL)::int,coalesce(places,0),multi::int,e.occurred_at,e.id,ARRAY[e.id])
  ON CONFLICT(organization,recipient,id) DO UPDATE SET activity_count=notification_center_batch_summaries.activity_count+1,
   known_count=notification_center_batch_summaries.known_count+excluded.known_count,places=notification_center_batch_summaries.places+excluded.places,
   multiple_count=notification_center_batch_summaries.multiple_count+excluded.multiple_count,is_read=excluded.is_read;
 END IF;
 IF old.batch_id IS NOT NULL AND old.batch_id<>id THEN PERFORM public.notification_center_prepared_refresh_summary(d.organization,d.recipient,old.batch_id); END IF;
 PERFORM public.notification_center_prepared_refresh_summary(d.organization,d.recipient,id);
END $$;

-- SOURCE: notification_center/prepared_views.sql
CREATE OR REPLACE FUNCTION public.notification_center_prepared_scope_member(e public.notification_center_events,d public.notification_center_deliveries,p_group text,p_id text,p_after bigint,p_through bigint,p_capture_at timestamptz DEFAULT NULL,p_capture_read boolean DEFAULT NULL)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT d.sequence>p_after AND d.sequence<=p_through AND CASE WHEN p_capture_at IS NULL THEN true WHEN p_group LIKE 'event:%' THEN true ELSE
  EXISTS(SELECT 1 FROM public.notification_center_batch_internal(e,d,p_capture_at,false) b WHERE (b.batch_id=regexp_replace(p_id,':(read|unread)$','') OR (p_id=p_group||':history:read' AND p_capture_read)) AND b.is_read=p_capture_read) END
 AND CASE WHEN p_group LIKE 'event:%' THEN 'event:'||e.id=p_group
 ELSE 'occasion-kind:'||e.occasion||':'||e.kind=p_group END
 AND CASE WHEN p_id ~ ':self$' THEN coalesce(e.actor=d.recipient,false)
 WHEN p_id ~ ':(batch:[0-9]+|legacy)$' AND e.kind IN ('order_created','order_cancelled') THEN e.actor IS DISTINCT FROM d.recipient ELSE true END;
$$;

-- SOURCE: notification_center/prepared_worker.sql
CREATE OR REPLACE FUNCTION public.prepare_notification_center_views(p_limit integer DEFAULT 100)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
#variable_conflict use_variable
DECLARE work record; s public.notification_center_projection_scopes; v public.notification_center_views;
 r public.notification_center_view_rows; e public.notification_center_events; d public.notification_center_deliveries; m public.notification_center_view_members;
 privacy jsonb; privacy_key text; read_rev bigint; last_id uuid; ids uuid[]; b record;
 n integer; processed integer:=0; budget integer:=greatest(1,least(coalesce(p_limit,100),100));
 error_code text;deadline timestamptz:=clock_timestamp()+interval '250 milliseconds'; previous_timeout text:=current_setting('lock_timeout');
BEGIN
 PERFORM public.notification_center_require_service();
 IF NOT pg_try_advisory_xact_lock(5831290471283) THEN RETURN 0; END IF;
 PERFORM set_config('lock_timeout','5ms',true);
 DELETE FROM public.notification_center_views WHERE token IN(SELECT token FROM public.notification_center_views WHERE expires_at<=clock_timestamp() ORDER BY expires_at LIMIT 100);
 FOR work IN SELECT vr.token,vr.position FROM public.notification_center_view_rows vr JOIN public.notification_center_views vw ON vw.token=vr.token
  JOIN public.notification_center_projection_scopes ps ON ps.organization=vw.organization AND ps.recipient=vw.recipient
  JOIN public.notification_center_user_state us ON us.organization=vw.organization AND us.recipient=vw.recipient
  WHERE vw.expires_at>clock_timestamp() AND (vr.next_attempt_at<=clock_timestamp() OR vr.repair_revision IS DISTINCT FROM ps.revision)
   AND (NOT vr.quarantined OR vr.repair_revision IS DISTINCT FROM ps.revision) AND ps.phase='ready' AND ps.pending_events=0 AND ps.pending_groups=0 AND NOT ps.privacy_pending
   AND (vr.state='preparing' OR vr.revision<>ps.revision OR vr.read_revision<>us.view_read_revision
    OR vr.privacy_key<>md5(public.notification_center_prepared_privacy(vw.organization)::text))
  ORDER BY vw.created_at,vr.position LIMIT 8 FOR UPDATE OF vr SKIP LOCKED LOOP
  BEGIN
   budget:=greatest(1,least(coalesce(p_limit,100),100)-processed);
   SELECT * INTO v FROM public.notification_center_views WHERE token=work.token;
   SELECT * INTO s FROM public.notification_center_projection_scopes WHERE organization=v.organization AND recipient=v.recipient FOR SHARE NOWAIT;
   SELECT * INTO r FROM public.notification_center_view_rows WHERE token=work.token AND position=work.position;
   SELECT view_read_revision INTO read_rev FROM public.notification_center_user_state WHERE organization=v.organization AND recipient=v.recipient;
   privacy:=public.notification_center_prepared_privacy(v.organization);privacy_key:=md5(privacy::text);
   IF r.repair_revision IS DISTINCT FROM s.revision OR r.repair_read_revision IS DISTINCT FROM read_rev OR r.repair_privacy_key IS DISTINCT FROM privacy_key THEN
    r.repair_cursor:=NULL;r.repair_count:=0;r.repair_known:=0;r.repair_places:=0;r.repair_multiple:=0;r.repair_unread:=0;r.repair_previews:='{}';
   END IF;
   n:=0;last_id:=r.repair_cursor;ids:=r.repair_previews;
   FOR m IN SELECT * FROM public.notification_center_view_members WHERE organization=v.organization AND recipient=v.recipient AND group_key=r.group_key
    AND (r.repair_cursor IS NULL OR event_id>r.repair_cursor) ORDER BY event_id LIMIT budget LOOP
    last_id:=m.event_id;n:=n+1;
    SELECT * INTO e FROM public.notification_center_events WHERE id=m.event_id;
    SELECT * INTO d FROM public.notification_center_deliveries WHERE event_id=m.event_id AND recipient=v.recipient AND sequence<=v.snapshot ORDER BY sequence DESC LIMIT 1;
    IF e.id IS NULL OR d.event_id IS NULL OR NOT public.notification_center_prepared_scope_member(e,d,r.group_key,r.id,r.after_sequence,r.through_sequence,v.anchor,r.capture_is_read)
     OR NOT public.notification_center_prepared_policy(e,v.anchor,privacy) THEN CONTINUE; END IF;
    SELECT * INTO b FROM public.notification_center_batch_internal(e,d,'infinity'::timestamptz,true);
    r.repair_count:=r.repair_count+1;r.repair_known:=r.repair_known+(m.places IS NOT NULL)::int;
    r.repair_places:=r.repair_places+coalesce(m.places,0);r.repair_multiple:=r.repair_multiple+m.multiple::int;r.repair_unread:=r.repair_unread+(NOT b.is_read)::int;
    ids:=array_append(ids,e.id);
   END LOOP;
   SELECT coalesce(array_agg(id ORDER BY occurred_at DESC,id DESC),'{}') INTO ids FROM(SELECT DISTINCT ev.id,ev.occurred_at FROM unnest(ids) p(event_id) JOIN public.notification_center_events ev ON ev.id=p.event_id ORDER BY ev.occurred_at DESC,ev.id DESC LIMIT 3) q;
   UPDATE public.notification_center_view_rows SET state=CASE WHEN n>=budget THEN 'preparing' WHEN r.repair_count=0 THEN 'removed' ELSE 'ready' END,
    repair_cursor=CASE WHEN n>=budget THEN last_id END,repair_revision=s.revision,repair_read_revision=read_rev,repair_privacy_key=privacy_key,
    repair_count=r.repair_count,repair_known=r.repair_known,repair_places=r.repair_places,repair_multiple=r.repair_multiple,repair_unread=r.repair_unread,repair_previews=ids,
    revision=CASE WHEN n<budget THEN s.revision ELSE revision END,read_revision=CASE WHEN n<budget THEN read_rev ELSE read_revision END,
    privacy_key=CASE WHEN n<budget THEN privacy_key ELSE notification_center_view_rows.privacy_key END,
    activity_count=CASE WHEN n<budget THEN r.repair_count ELSE activity_count END,known_count=CASE WHEN n<budget THEN r.repair_known ELSE known_count END,
    places=CASE WHEN n<budget THEN r.repair_places ELSE places END,multiple_count=CASE WHEN n<budget THEN r.repair_multiple ELSE multiple_count END,
    is_read=CASE WHEN n<budget THEN r.repair_unread=0 ELSE is_read END,
    latest_event=CASE WHEN n<budget THEN ids[1] ELSE latest_event END,preview_events=CASE WHEN n<budget THEN ids ELSE preview_events END
    WHERE token=r.token AND position=r.position;
   processed:=processed+greatest(n,1);
  EXCEPTION WHEN lock_not_available THEN NULL;
   WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS error_code=RETURNED_SQLSTATE;
    UPDATE public.notification_center_view_rows SET state='preparing',retry_count=retry_count+1,last_error_code=error_code,
     repair_revision=s.revision,repair_read_revision=read_rev,repair_privacy_key=privacy_key,repair_cursor=NULL,
     repair_count=0,repair_known=0,repair_places=0,repair_multiple=0,repair_unread=0,repair_previews='{}',
     quarantined=retry_count>=4,next_attempt_at=clock_timestamp()+make_interval(secs=>least(300,power(2,least(retry_count,8))*(0.9+random()*0.2)))
     WHERE token=work.token AND position=work.position;
    processed:=processed+1;
  END;
  EXIT WHEN processed>=budget OR clock_timestamp()>=deadline;
 END LOOP;
 PERFORM set_config('lock_timeout',previous_timeout,true);
 RETURN processed;
EXCEPTION WHEN lock_not_available THEN
 -- Relation locks (for example concurrent maintenance) can precede row-level
 -- SKIP LOCKED. This entire call rolls back; recovery retries durable work.
 PERFORM set_config('lock_timeout',previous_timeout,true);
 RETURN 0;
END $$;

-- SOURCE: public_links/legacy_readers.sql
CREATE OR REPLACE FUNCTION public.get_form_link_product_catalog_internal(p_form_link text,p_include_details boolean)
RETURNS json LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 occ_id bigint;
 product_types json;
 products json;
BEGIN
 PERFORM public.check_is_editor_order_view_via_form_link(p_form_link);
 SELECT f.occasion INTO occ_id FROM public.forms f WHERE f.id=public.resolve_form_link_internal(p_form_link);

 SELECT json_agg(jsonb_build_object('id',pt.id,'type',pt.type) ||
   CASE WHEN p_include_details THEN jsonb_build_object('title',pt.title) ELSE '{}'::jsonb END)
 INTO product_types
 FROM eshop.product_types pt WHERE pt.occasion=occ_id;

 SELECT json_agg(jsonb_build_object(
   'id',p.id,'title',p.title,'title_short',p.title_short,'product_type',p.product_type,
   'data',p.data,'price',p.price,'currency_code',p.currency_code,'is_hidden',p.is_hidden,
   'order',p."order",'maximum',p.maximum,'ordered_count',sales.ordered_count,
   'paid_count',sales.paid_count,'sent_count',sales.sent_count
 ) || CASE WHEN p_include_details THEN jsonb_build_object('description',p.description) ELSE '{}'::jsonb END)
 INTO products
 FROM eshop.products p
 JOIN eshop.product_types pt ON pt.id=p.product_type AND pt.occasion=occ_id
 CROSS JOIN LATERAL (
   SELECT count(*) ordered_count,
     count(*) FILTER(WHERE o.state='paid') paid_count,
     count(*) FILTER(WHERE o.state='sent') sent_count
   FROM eshop.order_product_ticket opt LEFT JOIN eshop.orders o ON o.id=opt."order"
   WHERE opt.product=p.id
 ) sales;

 RETURN json_build_object('product_types',coalesce(product_types,'[]'::json),'products',coalesce(products,'[]'::json));
END $$;
CREATE OR REPLACE FUNCTION public.get_products_and_types_from_occasion(form_link text)
RETURNS json LANGUAGE sql SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.get_form_link_product_catalog_internal(form_link,false);
$$;
CREATE OR REPLACE FUNCTION public.get_products_and_types_for_occasion(form_link text)
RETURNS json LANGUAGE sql SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.get_form_link_product_catalog_internal(form_link,true);
$$;
REVOKE ALL ON FUNCTION public.get_form_link_product_catalog_internal(text,boolean) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.get_products_and_types_from_occasion(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_products_and_types_from_occasion(text) TO PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.get_products_and_types_for_occasion(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_products_and_types_for_occasion(text) TO PUBLIC,anon,authenticated,service_role;
