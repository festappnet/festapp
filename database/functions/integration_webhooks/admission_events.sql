-- Called only by locked admission transitions. No user-supplied payload,
-- receiver configuration, delivery locks or network work on the writer path.
CREATE OR REPLACE FUNCTION public.emit_admission_webhook_internal(p_order bigint,p_ticket bigint)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=public,extensions AS $$
DECLARE
 typ text; oid bigint; oc bigint; org bigint; f bigint; occurred timestamptz;
 ev uuid:=gen_random_uuid(); recipients uuid[]; payload text; data jsonb; subject text; occurrence text:='';
BEGIN
 IF p_ticket IS NULL THEN
  typ:='net.festapp.order.cancelled.v1';
  SELECT o.id,o.occasion,o.form,c.organization,clock_timestamp() INTO oid,oc,f,org,occurred
   FROM eshop.orders o JOIN public.occasions c ON c.id=o.occasion WHERE o.id=p_order AND o.state='storno';
  subject:='orders/'||oid;
 ELSE
  typ:='net.festapp.ticket.checked_in.v1';
  -- Match the scanner projection's parent and require the stored occasion.
  SELECT o.id,t.occasion,o.form,c.organization,t.updated_at INTO oid,oc,f,org,occurred
   FROM eshop.tickets t JOIN public.occasions c ON c.id=t.occasion
   JOIN eshop.orders o ON o.id=(SELECT min(x."order") FROM eshop.order_product_ticket x WHERE x.ticket=t.id)
    AND o.occasion=t.occasion
   WHERE t.id=p_ticket AND t.state='used';
  subject:='tickets/'||p_ticket;
  -- The existing outbox discriminator distinguishes repeat admissions after
  -- an undo. A retry of the same accepted scan keeps its original receipt.
  occurrence:='check-in:'||p_ticket||':'||extract(epoch FROM occurred);
 END IF;
 IF oid IS NULL THEN RETURN; END IF;
 SELECT array_agg(coalesce(s.route_key,s.id)) INTO recipients
 FROM public.integration_webhook_subscriptions s
 WHERE s.owner='occasion' AND s.organization=org AND s.occasion=oc AND (s.form IS NULL OR s.form=f)
  AND s.state='active' AND typ=ANY(s.event_types);
 IF recipients IS NULL THEN RETURN; END IF;
 data:=jsonb_build_object('orderId',oid,'occasionId',oc,'formId',f);
 IF p_ticket IS NOT NULL THEN data:=data||jsonb_build_object('ticketId',p_ticket); END IF;
 payload:=jsonb_build_object('specversion','1.0','id',ev,'source','https://api.festapp.net/integrations/organizations/'||org,
  'type',typ,'subject',subject,'time',to_char(occurred AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'datacontenttype','application/json','data',data)::text;
 INSERT INTO public.integration_webhook_events(id,organization,occasion,order_id,form,event_type,ticket_id,payment_movement,body,pending_recipients)
 VALUES(ev,org,oc,oid,f,typ,p_ticket,occurrence,payload,recipients)
 ON CONFLICT(event_type,order_id,payment_movement) DO NOTHING;
END $$;
REVOKE ALL ON FUNCTION public.emit_admission_webhook_internal(bigint,bigint) FROM PUBLIC,anon,authenticated,service_role;
