-- Only adopt an unambiguous active legacy message. Historical rows keep their
-- original facts and are never queued or announced by the upgrade.
UPDATE public.email_messages m SET order_id=c.order_id
FROM eshop.customer_order_change_capabilities c
WHERE m.order_id IS NULL AND m.message_kind='custom' AND m.code='CUSTOMER_ORDER_CHANGE'
 AND m.dedupe_key='customer-change:'||c.id AND m.workflow_state IN ('pending','retry_wait','blocked','preparing')
 AND public.customer_change_email_valid_internal(m);
