CREATE OR REPLACE FUNCTION public.buyer_email_order_eligible_internal(o eshop.orders,p_at timestamptz)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 -- Registration events address the active order list. Ticket sales retain
 -- their admission, dispute and refund checks.
 SELECT CASE WHEN EXISTS (
  SELECT 1 FROM public.occasions oc WHERE oc.id=o.occasion
    AND NOT public.uses_ticket_terminology_internal(oc.features)
 ) THEN o.state IN ('created','ordered','paid','sent')
 ELSE o.state IN ('ordered','paid','sent')
 AND EXISTS (
  SELECT 1 FROM eshop.order_product_ticket x
  LEFT JOIN eshop.tickets t ON t.id=x.ticket
  WHERE x."order"=o.id AND x.product IS NOT NULL
    AND (x.ticket IS NULL OR t.state IN ('ordered','paid','sent','used'))
 )
 AND EXISTS (
  SELECT 1 FROM eshop.payment_info p WHERE p.id=o.payment_info
   AND CASE
    WHEN public.payment_method_is_online_internal(p.payment_method) THEN
     o.state IN ('paid','sent') AND public.provider_order_payment_projection_internal(o.id)->>'admissionState'='valid'
    WHEN o.state IN ('paid','sent') THEN
     coalesce(o.price,0)=0 OR (coalesce(p.paid,0)-coalesce(p.returned,0)>0)
    ELSE p.payment_method IN ('bank','cash')
     AND coalesce(public.payment_due_at_internal(coalesce(p.paid,0)-coalesce(p.returned,0),
         p.deposit_amount,p.deposit_deadline,p.deadline)>p_at,p.payment_method='cash')
   END
  UNION ALL SELECT 1 WHERE o.payment_info IS NULL AND o.price=0 AND o.state IN ('paid','sent')
 ) END;
$$;
REVOKE ALL ON FUNCTION public.buyer_email_order_eligible_internal(eshop.orders,timestamptz) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.buyer_email_waitlist_eligible_internal(o eshop.orders)
RETURNS boolean LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT CASE WHEN o.state='waitlisted' AND EXISTS (
  SELECT 1 FROM public.occasions oc WHERE oc.id=o.occasion
    AND NOT public.uses_ticket_terminology_internal(oc.features)
 ) THEN (public.get_waitlist_summary_internal(o.id)->>'isActive')::boolean ELSE false END;
$$;
REVOKE ALL ON FUNCTION public.buyer_email_waitlist_eligible_internal(eshop.orders) FROM PUBLIC,anon,authenticated,service_role;

-- A single statement reads one snapshot. Both the exact selected spelling and
-- all source rows are part of the digest, independently of recipient count.
CREATE OR REPLACE FUNCTION public.buyer_email_scoped_audience_internal(p_occasion bigint,p_include_waitlist boolean)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 WITH candidates AS MATERIALIZED (
  SELECT o FROM eshop.orders o WHERE o.occasion=p_occasion AND (
   o.state IN ('ordered','paid','sent') OR (o.state='created'
    AND NOT public.uses_ticket_terminology_internal((SELECT features FROM public.occasions WHERE id=p_occasion)))
   OR (p_include_waitlist AND o.state='waitlisted' AND public.buyer_email_waitlist_eligible_internal(o)))
  ORDER BY o.id LIMIT 5001
 ), contacts AS MATERIALIZED (
  SELECT (c.o).id, CASE WHEN public.email_address_is_valid(btrim((c.o).data->>'email'))
    THEN btrim((c.o).data->>'email') END address
  FROM candidates c WHERE (SELECT count(*)<=5000 FROM candidates)
   AND ((c.o).state='waitlisted' OR public.buyer_email_order_eligible_internal(c.o,statement_timestamp()))
 ), addresses AS MATERIALIZED (
  SELECT public.abuse_recipient_key_v1(address) key,(array_agg(address ORDER BY id))[1] address,
   array_agg(id ORDER BY id) orders, jsonb_agg(jsonb_build_array(id,address) ORDER BY id) facts
  FROM contacts WHERE address IS NOT NULL GROUP BY key
 ), grouped AS MATERIALIZED (
  SELECT a.*,EXISTS(SELECT 1 FROM public.email_suppressions s WHERE s.recipient=lower(a.address)) suppressed
  FROM addresses a
 )
 SELECT jsonb_build_object(
  'overflow',(SELECT count(*)>5000 FROM candidates),
  'missing',(SELECT count(*) FROM contacts WHERE address IS NULL),
  'suppressed',count(*) FILTER(WHERE suppressed),
  'recipients',count(*) FILTER(WHERE NOT suppressed),
  'hash',encode(extensions.digest(coalesce(jsonb_agg(facts ORDER BY key) FILTER(WHERE NOT suppressed),'[]')::text,'sha256'),'hex'),
  'audience',coalesce(jsonb_agg(jsonb_build_object('key',key,'address',address,'orders',orders,'facts',facts) ORDER BY key)
    FILTER(WHERE NOT suppressed),'[]'))
 FROM grouped;
$$;
REVOKE ALL ON FUNCTION public.buyer_email_scoped_audience_internal(bigint,boolean) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.buyer_email_audience_internal(p_occasion bigint)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT public.buyer_email_scoped_audience_internal(p_occasion,false);
$$;
REVOKE ALL ON FUNCTION public.buyer_email_audience_internal(bigint) FROM PUBLIC,anon,authenticated,service_role;

-- Use a consumed mailbox proof on the linked identity, tied to the current
-- Auth address. Profile overrides and administrative Auth confirmations
-- cannot satisfy this predicate.
CREATE OR REPLACE FUNCTION public.buyer_email_test_address_internal(p_actor uuid,p_org bigint)
RETURNS text LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT a.email FROM public.external_login_attempts a
 JOIN public.external_login_identities i ON i.organization=a.organization AND i.issuer=a.issuer
   AND i.subject=a.subject AND i.user_id=a.target_user
 JOIN auth.users u ON u.id=a.target_user
 WHERE a.organization=p_org AND a.target_user=p_actor AND a.status='consumed' AND a.mailbox_verified
  AND u.email=public.format_auth_email(p_org,a.email) AND coalesce(u.email_change,'')=''
  AND public.email_address_is_valid(a.email)
 ORDER BY a.created_at DESC LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.buyer_email_test_address_internal(uuid,bigint) FROM PUBLIC,anon,authenticated,service_role;
