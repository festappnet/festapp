-- Include the event organizer in authorized notification display metadata.

-- SOURCE: notification_center/shared.sql
CREATE OR REPLACE FUNCTION public.notification_center_event_display_internal(e public.notification_center_events)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,extensions AS $$
 SELECT jsonb_build_object('organizationId',e.organization,'organizationTitle',org.title,
  'occasionId',e.occasion,'occasionLink',oc.link,'occasionTitle',oc.title,'occasionOrganizerTitle',u.title,
  'webLink',org.data->>'DEFAULT_URL')
 FROM public.organizations org LEFT JOIN public.occasions oc ON oc.id=e.occasion AND oc.organization=org.id
 LEFT JOIN public.units u ON u.id=oc.unit AND u.organization=oc.organization WHERE org.id=e.organization;
$$;
CREATE OR REPLACE FUNCTION public.notification_center_bank_display_internal(e public.notification_center_events,p_recipient uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=public,extensions AS $$
DECLARE payload jsonb:='{}'; account bigint; un bigint; impacts jsonb;
BEGIN
 IF e.kind='ticket_resale_payout' THEN
  SELECT link.bank_account,un.id INTO account,un
  FROM eshop.unit_bank_accounts link JOIN public.units un ON un.id=link.unit
  JOIN public.unit_users roles ON roles.unit=un.id AND roles."user"=p_recipient AND roles.is_manager
  WHERE link.bank_account=(e.data->>'bankAccountId')::bigint AND un.organization=e.organization
   AND public.notification_center_bank_admin(link.bank_account,p_recipient)
  ORDER BY un.id LIMIT 1;
  IF account IS NOT NULL THEN RETURN jsonb_build_object('bankAccountId',account,'unitId',un); END IF;
  RETURN payload;
 END IF;
 IF e.kind<>'bank_problem' THEN RETURN payload; END IF;
  SELECT bu.bank_account,u.id INTO account,un FROM eshop.bank_sync_connections c JOIN eshop.bank_account_users bu
   ON bu.bank_account=c.bank_account_id OR bu.bank_account IN(SELECT bank_account_id FROM eshop.bank_sync_account_aliases WHERE connection_id=c.id)
   JOIN eshop.unit_bank_accounts uba ON uba.bank_account=bu.bank_account JOIN public.units u ON u.id=uba.unit
   WHERE c.id=(e.data->>'bankConnectionId')::bigint AND bu."user"=p_recipient AND public.notification_center_bank_admin(bu.bank_account,p_recipient) AND u.organization=e.organization AND EXISTS(SELECT 1 FROM public.unit_users um WHERE um.unit=u.id AND um."user"=p_recipient AND um.is_manager) ORDER BY u.id LIMIT 1;
  IF account IS NOT NULL THEN payload:=payload||jsonb_build_object('bankAccountId',account,'unitId',un); END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',oc.id,'title',oc.title,'link',oc.link,'organizerTitle',u.title)),'[]') INTO impacts
   FROM public.occasions oc JOIN public.occasion_users ou ON ou.occasion=oc.id AND ou."user"=p_recipient AND ou.is_editor_order_view
   LEFT JOIN public.units u ON u.id=oc.unit AND u.organization=oc.organization
   WHERE oc.organization=e.organization AND oc.id=ANY(e.affected_occasions);
  payload:=payload||jsonb_build_object('affectedOccasions',impacts);
 RETURN payload;
END $$;
REVOKE ALL ON FUNCTION public.notification_center_event_display_internal(public.notification_center_events) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.notification_center_bank_display_internal(public.notification_center_events,uuid) FROM PUBLIC,anon,authenticated,service_role;
