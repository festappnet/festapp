-- Existing system defaults predate the optional detailed settlement slot.
-- Organizer, unit and event template bodies retain their authored slots.
UPDATE public.email_templates
SET html = CASE
  WHEN strpos(html, '{{orderCommunication}}') > 0 THEN regexp_replace(
    html, '[{][{]orderCommunication[}][}]',
    '{{orderCommunication}}' || E'\n{{cancellationSettlement}}'
  )
  ELSE html || E'\n{{cancellationSettlement}}'
END
WHERE code = 'TICKET_ORDER_STORNO'
  AND organization IS NULL AND unit IS NULL AND occasion IS NULL
  AND strpos(html, '{{cancellationSettlement}}') = 0;
