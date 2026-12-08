-- Move membership and event history to the surviving Gmail account.

-- SOURCE: organization/gmail_merge_memberships.sql
-- A retired profile is an audit identity. Live memberships and the
-- historical event data on those memberships belong to the surviving login.
CREATE OR REPLACE FUNCTION public.consolidate_gmail_merge_memberships_internal_v1(
  p_organization bigint, p_retired uuid, p_retained uuid
)
RETURNS void
LANGUAGE plpgsql
SET search_path = public, extensions AS $$
DECLARE
  v_merge public.organization_gmail_account_merges%rowtype;
  v_unit public.unit_users%rowtype;
  v_event public.occasion_users%rowtype;
  v_bank eshop.bank_account_users%rowtype;
  v_commit uuid;
  v_signup_occasions bigint[];
  v_group_occasions bigint[];

  v_actor_kind text := CASE WHEN auth.uid() IS NULL THEN 'break_glass' ELSE 'user' END;
  v_reason text := 'Consolidate verified Gmail account memberships and event history';
BEGIN
  IF auth.uid() IS NULL AND session_user <> 'postgres'
     OR auth.uid() IS NOT NULL AND public.can_manage_organization_settings(p_organization) IS NOT TRUE THEN
    RAISE insufficient_privilege;
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('user-sign-in-email:' || p_organization::text, 0));
  SELECT * INTO v_merge FROM public.organization_gmail_account_merges
  WHERE organization=p_organization AND retired_user=p_retired AND retained_user=p_retained;
  IF NOT FOUND OR NOT EXISTS (
    SELECT FROM auth.users a WHERE a.id=p_retired AND a.email IS NULL AND a.banned_until='infinity'
  ) OR NOT EXISTS (
    SELECT FROM public.user_info p
    WHERE p.id=p_retained AND p.organization=p_organization AND p.email_readonly=v_merge.retained_email
  ) THEN
    RAISE EXCEPTION 'gmail_consolidation_identity_changed';
  END IF;

  -- This operation can move the rights of a retired account only within
  -- the organization in which the administrator selected the identity.
  IF EXISTS (
    SELECT FROM public.organization_users r WHERE r."user"=p_retired AND r.organization<>p_organization
  ) OR EXISTS (
    SELECT FROM public.unit_users r JOIN public.units u ON u.id=r.unit
    WHERE r."user"=p_retired AND (
      u.organization IS DISTINCT FROM p_organization OR public.is_demo_unit(u.id))
  ) OR EXISTS (
    SELECT FROM public.occasion_users r LEFT JOIN public.occasions o ON o.id=r.occasion
    WHERE r."user"=p_retired AND (
      o.organization IS DISTINCT FROM p_organization OR public.is_demo_occasion(o.id))
  ) OR EXISTS (
    SELECT FROM eshop.orders_history h LEFT JOIN eshop.orders x ON x.id=h."order"
    LEFT JOIN public.occasions o ON o.id=x.occasion
    WHERE h.created_by=p_retired AND o.organization IS DISTINCT FROM p_organization
  ) THEN
    RAISE EXCEPTION 'gmail_consolidation_scope_changed';
  END IF;

  -- Bank access has its own role boundary. A tenant admin must already
  -- hold the bank-management grant to add a missing bank role.
  FOR v_bank IN SELECT * FROM eshop.bank_account_users WHERE "user"=p_retired ORDER BY bank_account,id FOR UPDATE LOOP
    PERFORM 1 FROM eshop.bank_accounts WHERE id=v_bank.bank_account FOR UPDATE;
    IF NOT EXISTS (
      SELECT FROM eshop.unit_bank_accounts l JOIN public.units u ON u.id=l.unit
      WHERE l.bank_account=v_bank.bank_account AND u.organization=p_organization
    ) OR EXISTS (
      SELECT FROM eshop.unit_bank_accounts l JOIN public.units u ON u.id=l.unit
      WHERE l.bank_account=v_bank.bank_account AND u.organization IS DISTINCT FROM p_organization
    ) THEN
      RAISE EXCEPTION 'gmail_consolidation_bank_scope_changed';
    END IF;
    IF NOT EXISTS (
      SELECT FROM eshop.bank_account_users b WHERE b.bank_account=v_bank.bank_account AND b."user"=p_retained
        AND (NOT v_bank.is_admin OR b.is_admin) AND (NOT v_bank.is_support OR b.is_support)
    ) THEN
      IF auth.uid() IS NULL OR public.can_manage_bank_account(v_bank.bank_account) IS NOT TRUE THEN
        RAISE insufficient_privilege USING MESSAGE='gmail_consolidation_bank_access_required';
      END IF;
      PERFORM public.require_bank_authoring_scope_internal(v_bank.bank_account,NULL);
      UPDATE eshop.bank_account_users SET is_admin=is_admin OR v_bank.is_admin,
        is_support=is_support OR v_bank.is_support WHERE bank_account=v_bank.bank_account AND "user"=p_retained;
      IF NOT FOUND THEN
        UPDATE eshop.bank_account_users SET "user"=p_retained WHERE id=v_bank.id;
        CONTINUE;
      END IF;
    END IF;
    DELETE FROM eshop.bank_account_users WHERE id=v_bank.id;
  END LOOP;

  INSERT INTO public.organization_users AS m ("user",organization,is_admin,is_hidden)
  SELECT p_retained,organization,is_admin,is_hidden FROM public.organization_users
  WHERE organization=p_organization AND "user"=p_retired
  ON CONFLICT (organization,"user") DO UPDATE SET
    is_admin=coalesce(m.is_admin,false) OR coalesce(excluded.is_admin,false),
    is_hidden=coalesce(m.is_hidden,false) OR coalesce(excluded.is_hidden,false);
  DELETE FROM public.organization_users WHERE organization=p_organization AND "user"=p_retired;

  SELECT array_agg(DISTINCT e.occasion) INTO v_signup_occasions
  FROM public.event_users s JOIN public.events e ON e.id=s.event WHERE s."user"=p_retired;
  SELECT array_agg(DISTINCT g.occasion) INTO v_group_occasions
  FROM public.user_group_info g
  WHERE g.leader=p_retired
     OR EXISTS(SELECT FROM public.user_groups m WHERE m."group"=g.id AND m."user"=p_retired);
  IF EXISTS (
    SELECT FROM unnest(coalesce(v_signup_occasions,'{}')||coalesce(v_group_occasions,'{}')) AS scope(id)
    WHERE NOT EXISTS (SELECT FROM public.occasion_users m WHERE m."user"=p_retired AND m.occasion=scope.id)
  ) OR EXISTS (
    SELECT FROM public.event_users_saved s JOIN public.events e ON e.id=s.event
    JOIN public.occasions o ON o.id=e.occasion
    WHERE s."user"=p_retired AND (o.organization IS DISTINCT FROM p_organization OR public.is_demo_occasion(o.id))
  ) THEN
    RAISE EXCEPTION 'gmail_consolidation_participation_scope_changed';
  END IF;

  INSERT INTO public.event_users AS m(event,"user",created_at)
  SELECT event,p_retained,created_at FROM public.event_users WHERE "user"=p_retired
  ON CONFLICT(event,"user") DO UPDATE SET created_at=least(m.created_at,excluded.created_at);
  DELETE FROM public.event_users WHERE "user"=p_retired;

  INSERT INTO public.event_users_saved AS m(event,"user",created_at)
  SELECT event,p_retained,created_at FROM public.event_users_saved WHERE "user"=p_retired
  ON CONFLICT(event,"user") DO UPDATE SET created_at=least(m.created_at,excluded.created_at);
  DELETE FROM public.event_users_saved WHERE "user"=p_retired;

  INSERT INTO public.user_groups AS m("user","group",is_admin)
  SELECT p_retained,"group",is_admin FROM public.user_groups WHERE "user"=p_retired
  ON CONFLICT("user","group") DO UPDATE SET is_admin=m.is_admin OR excluded.is_admin;
  DELETE FROM public.user_groups WHERE "user"=p_retired;
  UPDATE public.user_group_info SET leader=p_retained WHERE leader=p_retired;

  FOR v_event IN SELECT * FROM public.occasion_users WHERE "user"=p_retired ORDER BY occasion FOR UPDATE LOOP
    IF coalesce(jsonb_typeof(v_event.data),'object')<>'object' OR EXISTS (
      SELECT FROM public.occasion_users m WHERE m.occasion=v_event.occasion AND m."user"=p_retained AND (
        m.ticket IS NOT NULL AND v_event.ticket IS NOT NULL AND m.ticket<>v_event.ticket
        OR m.role IS NOT NULL AND v_event.role IS NOT NULL AND m.role<>v_event.role
        OR m.services IS NOT NULL AND v_event.services IS NOT NULL AND m.services<>v_event.services
        OR coalesce(jsonb_typeof(m.data),'object')<>'object'
      )
    ) THEN
      RAISE EXCEPTION 'gmail_consolidation_event_history_conflict';
    END IF;

    INSERT INTO public.occasion_users AS m
      (occasion,"user",created_at,data,role,services,ticket,is_editor,is_manager,is_approved,is_approver,
       is_editor_view,is_editor_order,is_editor_order_view,is_cleaning_crew,is_cleaning_blocked,is_receptionist)
    VALUES (
      v_event.occasion,p_retained,v_event.created_at,
      coalesce(v_event.data,'{}')||jsonb_build_object('email',v_merge.retained_email),
      v_event.role,v_event.services,v_event.ticket,v_event.is_editor,v_event.is_manager,
      v_event.is_approved,v_event.is_approver,v_event.is_editor_view,v_event.is_editor_order,
      v_event.is_editor_order_view,v_event.is_cleaning_crew,v_event.is_cleaning_blocked,v_event.is_receptionist
    )
    ON CONFLICT (occasion,"user") DO UPDATE SET
      created_at=least(m.created_at,excluded.created_at),
      data=excluded.data||coalesce(m.data,'{}')||jsonb_build_object('email',v_merge.retained_email),
      role=coalesce(m.role,excluded.role), services=coalesce(m.services,excluded.services),
      ticket=coalesce(m.ticket,excluded.ticket),
      is_editor=m.is_editor OR excluded.is_editor, is_manager=m.is_manager OR excluded.is_manager,
      is_approved=m.is_approved OR excluded.is_approved, is_approver=m.is_approver OR excluded.is_approver,
      is_editor_view=m.is_editor_view OR excluded.is_editor_view,
      is_editor_order=m.is_editor_order OR excluded.is_editor_order,
      is_editor_order_view=m.is_editor_order_view OR excluded.is_editor_order_view,
      is_cleaning_crew=m.is_cleaning_crew OR excluded.is_cleaning_crew,
      is_cleaning_blocked=m.is_cleaning_blocked OR excluded.is_cleaning_blocked,
      is_receptionist=m.is_receptionist OR excluded.is_receptionist;

    -- These are the membership foreign keys. A conflicting relationship
    -- aborts the transaction instead of letting the old row cascade.
    UPDATE public.user_companions SET
      "user"=CASE WHEN "user"=p_retired THEN p_retained ELSE "user" END,
      companion=CASE WHEN companion=p_retired THEN p_retained ELSE companion END
    WHERE occasion=v_event.occasion AND (p_retired IN ("user",companion));
    DELETE FROM public.user_login_qr_credentials WHERE occasion=v_event.occasion AND "user"=p_retired;
    DELETE FROM public.occasion_users WHERE occasion=v_event.occasion AND "user"=p_retired;

    INSERT INTO public.client_aggregate_versions (aggregate_type,scope_type,scope_id,aggregate_id,version)
    VALUES ('occasion_user','occasion',v_event.occasion,p_retained::text,1)
    ON CONFLICT (aggregate_type,scope_type,scope_id,aggregate_id) DO UPDATE
      SET version=public.client_aggregate_versions.version+1,updated_at=clock_timestamp();
    PERFORM public.record_client_sync_commit_v1(v_event.occasion,'profile.gmail_merge.consolidate','profile',
      jsonb_build_array(
        jsonb_build_object('entityType','occasion_user','entityId',p_retired,'operation','delete','safeLabel','Retired membership'),
        jsonb_build_object('entityType','occasion_user','entityId',p_retained,'operation','update','safeLabel','Consolidated membership',
          'changedFields',jsonb_build_array('membership','rights','profile','services'))),
      CASE WHEN v_event.occasion=ANY(v_signup_occasions) THEN ARRAY['live_public'] ELSE '{}'::text[] END,
      jsonb_build_array(jsonb_build_object('component','private_profile','userId',p_retained)),
      '[]'::jsonb,v_actor_kind,v_reason);
  END LOOP;

  FOR v_unit IN SELECT * FROM public.unit_users WHERE "user"=p_retired ORDER BY unit FOR UPDATE LOOP
    INSERT INTO public.unit_users AS m ("user",unit,created_at,data,is_manager,is_editor,is_editor_view)
    VALUES (p_retained,v_unit.unit,v_unit.created_at,v_unit.data,v_unit.is_manager,v_unit.is_editor,v_unit.is_editor_view)
    ON CONFLICT (unit,"user") DO UPDATE SET created_at=least(m.created_at,excluded.created_at),
      data=coalesce(excluded.data,'{}')||coalesce(m.data,'{}'),
      is_manager=m.is_manager OR excluded.is_manager,is_editor=m.is_editor OR excluded.is_editor,
      is_editor_view=m.is_editor_view OR excluded.is_editor_view;
    DELETE FROM public.unit_users WHERE unit=v_unit.unit AND "user"=p_retired;

    INSERT INTO public.client_aggregate_versions (aggregate_type,scope_type,scope_id,aggregate_id,version)
    VALUES ('unit_user','unit',v_unit.unit,p_retained::text,1)
    ON CONFLICT (aggregate_type,scope_type,scope_id,aggregate_id) DO UPDATE
      SET version=public.client_aggregate_versions.version+1,updated_at=clock_timestamp();
    INSERT INTO public.client_commits(unit,actor_id,actor_kind,source,change_class,reason)
    VALUES (v_unit.unit,auth.uid(),v_actor_kind,'profile.gmail_merge.consolidate','profile',v_reason)
    RETURNING commit_id INTO v_commit;
    INSERT INTO public.client_commit_items(commit_id,item_index,entity_type,entity_id,operation,safe_label,changed_fields)
    VALUES (v_commit,0,'unit_user',p_retired::text,'delete','Retired organizer membership',ARRAY['membership']),
           (v_commit,1,'unit_user',p_retained::text,'update','Consolidated organizer membership',ARRAY['membership','rights']);
    PERFORM public.publish_unit_user_access_change_internal_v1(v_commit,v_unit.unit,p_retained);
    PERFORM public.fanout_unit_catalog_v1(v_commit,v_unit.unit);
  END LOOP;

  UPDATE eshop.orders_history SET created_by=p_retained WHERE created_by=p_retired;
END $$;
REVOKE ALL ON FUNCTION public.consolidate_gmail_merge_memberships_internal_v1(bigint,uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;

-- SOURCE: organization/gmail_account_merges.sql
CREATE OR REPLACE FUNCTION public.merge_organization_gmail_accounts_v1(
  p_organization bigint, p_retained_user uuid, p_retired_users uuid[]
)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  v_group record;
  v_email text;
  v_locale text;
  v_notice jsonb;
BEGIN
  IF public.can_manage_organization_settings(p_organization) IS NOT TRUE
     OR public.get_account_assurance_v1() IS DISTINCT FROM 'allowed' THEN
    RAISE insufficient_privilege;
  END IF;

  IF NOT coalesce(cardinality(p_retired_users) > 0 AND p_retained_user <> ALL(p_retired_users), false) THEN
    RAISE EXCEPTION 'gmail_merge_group_unavailable';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('user-sign-in-email:' || p_organization::text, 0));
  IF (
    SELECT count(*) FROM public.organization_gmail_account_merges m
    WHERE m.organization = p_organization AND m.retained_user = p_retained_user
      AND m.retired_user = ANY(p_retired_users)
  ) = cardinality(p_retired_users) THEN
    RETURN;
  END IF;

  PERFORM p.id FROM public.user_info p
  WHERE p.organization = p_organization AND (p.id = p_retained_user OR p.id = ANY(p_retired_users))
  ORDER BY p.id FOR UPDATE;

  PERFORM a.id FROM auth.users a JOIN public.user_info p ON p.id = a.id
  WHERE p.organization = p_organization AND (a.id = p_retained_user OR a.id = ANY(p_retired_users))
  ORDER BY a.id FOR UPDATE OF a;

  SELECT p.email_readonly INTO v_email FROM public.user_info p
  WHERE p.organization = p_organization AND p.id = p_retained_user;
  SELECT * INTO v_group FROM public.find_organization_gmail_accounts_v1(p_organization, v_email);
  IF NOT FOUND OR NOT v_group.can_merge OR v_group.retained_user IS DISTINCT FROM p_retained_user
     OR cardinality(v_group.retired_users) <> cardinality(p_retired_users)
     OR NOT v_group.retired_users @> p_retired_users
     OR NOT p_retired_users @> v_group.retired_users THEN
    RAISE EXCEPTION 'gmail_merge_group_unavailable';
  END IF;

  -- Retain the old profiles and their historical references while retiring
  -- their sign-in addresses and credentials. Memberships stay on their UUIDs.
  UPDATE public.user_info SET email_readonly = NULL WHERE id = ANY(p_retired_users);
  UPDATE auth.users
  SET email = NULL, phone = NULL, encrypted_password = NULL,
      confirmation_token = '', recovery_token = '', email_change = '',
      email_change_token_new = '', email_change_token_current = '',
      phone_change = '', phone_change_token = '', reauthentication_token = '',
      banned_until = 'infinity', updated_at = now()
  WHERE id = ANY(p_retired_users);
  DELETE FROM auth.one_time_tokens WHERE user_id = ANY(p_retired_users);
  DELETE FROM public.sign_in_codes WHERE user_id = ANY(p_retired_users);
  DELETE FROM public.user_reset_token WHERE "user" = ANY(p_retired_users);
  DELETE FROM public.existing_user_session_leases WHERE user_id = ANY(p_retired_users);
  DELETE FROM public.external_login_identities WHERE organization = p_organization AND user_id = ANY(p_retired_users);
  DELETE FROM auth.identities WHERE user_id = ANY(p_retired_users);
  UPDATE auth.refresh_tokens SET revoked = true WHERE user_id = ANY(p_retired_users::text[]);
  DELETE FROM auth.sessions WHERE user_id = ANY(p_retired_users);

  IF EXISTS (
    SELECT FROM unnest(v_group.retired_emails::text[]) AS alias(email)
    CROSS JOIN LATERAL public.lookup_sign_in_email_internal(p_organization, alias.email) AS match(value)
    WHERE match.value->>'status' IS DISTINCT FROM 'alias'
      OR (match.value->>'userId')::uuid IS DISTINCT FROM p_retained_user
  ) THEN
    RAISE EXCEPTION 'gmail_merge_group_unavailable';
  END IF;

  INSERT INTO public.organization_gmail_account_merges
    (organization, retired_user, retained_user, retired_email, retained_email, actor)
  SELECT p_organization, retired.id, p_retained_user, retired.email, v_group.retained_email, auth.uid()
  FROM unnest(v_group.retired_users::uuid[], v_group.retired_emails::text[]) AS retired(id, email);

  PERFORM public.consolidate_gmail_merge_memberships_internal_v1(p_organization, retired.id, p_retained_user)
  FROM unnest(p_retired_users) AS retired(id);

  SELECT o.data->>'DEFAULT_LANGUAGE' INTO v_locale FROM public.organizations o WHERE o.id = p_organization;
  v_notice := public.enqueue_email(
    'custom', jsonb_build_object('organization', p_organization), v_group.retained_email,
    jsonb_build_object('lang', coalesce(v_locale, 'cs')),
    'gmail-account-merge:' || encode(extensions.digest(v_group.retired_users::text, 'sha256'), 'hex'),
    'GMAIL_ACCOUNT_MERGED'
  );
  UPDATE public.email_messages SET tracking_policy = 'disabled'
  WHERE message_id = (v_notice->>'message_id')::uuid;
END $$;
REVOKE ALL ON FUNCTION public.merge_organization_gmail_accounts_v1(bigint,uuid,uuid[]) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.merge_organization_gmail_accounts_v1(bigint,uuid,uuid[]) TO authenticated;
