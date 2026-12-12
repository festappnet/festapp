CREATE OR REPLACE FUNCTION public.get_form_bundle_internal(p_form_id bigint,p_allow_closed boolean DEFAULT false)
RETURNS JSON LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = public, extensions AS $$
DECLARE
    allData JSON;
    generated_secret UUID := gen_random_uuid();
    form_exists BOOLEAN;
    is_editor_view BOOLEAN := false;
    occ_id BIGINT;
BEGIN
    -- Check if the form exists
    SELECT EXISTS (
        SELECT 1
        FROM public.forms
        WHERE id = p_form_id
    ) INTO form_exists;

    IF NOT form_exists THEN
        RETURN jsonb_build_object(
            'code', 404,
            'message', 'Form does not exist.'
        );
    END IF;

    SELECT occasion INTO occ_id FROM public.forms WHERE id = p_form_id;
    IF public.is_demo_occasion(occ_id) AND NOT public.can_read_demo_occasion(occ_id) THEN
        RETURN jsonb_build_object('code',404,'message','Form does not exist.');
    END IF;
    is_editor_view := public.can_read_orders(occ_id);


    IF NOT p_allow_closed AND NOT is_editor_view AND NOT EXISTS (
        SELECT 1
        FROM public.forms
        WHERE id = p_form_id AND is_open = true
    ) THEN
        -- If the form is closed, retrieve only the 'header_off' message
        SELECT jsonb_build_object(
            'code', 400,
            'data', jsonb_build_object(
                'organizationIdentity', (SELECT CASE WHEN o.organization=u.organization THEN public.get_verified_unit_identity_internal(u.id) END FROM public.occasions o JOIN public.units u ON u.id=o.unit WHERE o.id=f.occasion),
                'header_off', f.header_off,
                'seo', public.get_occasion_seo_data(f.link, 'form'),
                'is_open', f.is_open
            )
        )
        INTO allData
        FROM public.forms f
        WHERE f.id = p_form_id;

        RETURN allData;
    END IF;

    -- If the form is open, retrieve the full form data including dynamic product availability
    SELECT jsonb_build_object(
        'code', 200,
        'data', jsonb_build_object(
            'demo_simulation', public.is_demo_occasion(f.occasion),
            'organizationIdentity', CASE WHEN o.organization=(SELECT organization FROM public.units WHERE id=o.unit) THEN public.get_verified_unit_identity_internal(o.unit) END,
            'payments',public.form_payment_availability_internal(f.id),
            'capacity', public.get_form_capacity_snapshot_internal(f.id),
            'registrationMode',public.get_form_registration_mode_internal(f.id),
            'saleOpeningNotification',public.get_sale_opening_projection_internal(f.id),
            'participant_capacity',f.participant_capacity,'waitlist_enabled',f.waitlist_enabled,
            'show_remaining_capacity',f.show_remaining_capacity,'waitlist_offer_duration_seconds',f.waitlist_offer_duration_seconds,
            'id', f.id,
            'link', f.link,
            'key', f.key,
            'created_at', f.created_at,
            'data', public.get_effective_form_data(f.id),
            'type', f.type,
            'title', f.title,
            'seo', public.get_occasion_seo_data(f.link, 'form'),
            'is_open', f.is_open,
            'header', f.header,
            'header_off', f.header_off,
            'occasion', jsonb_build_object(
                'id', o.id,
                'title', o.title,
                'features', o.features,
                'start_time', o.start_time
            ),
            'blueprint', CASE WHEN jsonb_path_exists(o.features,
                '$[*] ? (@.code == "blueprint" && @.is_enabled == true)') THEN f.blueprint END,
            'deadline_duration_seconds', f.deadline_duration_seconds,
            'account_number', ba.account_number,
            'secret', generated_secret,
            'fields', (
                SELECT jsonb_agg(
                    jsonb_build_object(
                        'id', ff.id,
                        'page_id', ff.page_id,
                        'title', ff.title,
                        'description', ff.description,
                        'data', ff.data,
                        'type', ff.type,
                        'is_required', ff.is_required,
                        'is_hidden', ff.is_hidden,
                        'is_ticket_field', ff.is_ticket_field,
                        'order', ff."order",
                        'product_type_data', (
                            CASE
                                WHEN ff.product_type IS NOT NULL THEN
                                    jsonb_build_object(
                                        'id', pt.id,
                                        'title', pt.title,
                                        'description', pt.description,
                                        'type', pt.type,
                                        'data', pt.data,
                                        'occasion', pt.occasion,
                                        'products', (
                                            SELECT jsonb_agg(
                                                jsonb_build_object(
                                                    'id', p.id,
                                                    'title', p.title,
                                                    'description', p.description,
                                                    'price', p.price,
                                                    'currency_code', p.currency_code,
                                                    'data', p.data,'buyer_fields',coalesce(p.buyer_fields,'[]'),'max_per_participant',public.effective_product_quantity_limit_internal(p.id,p.product_type,p.max_per_participant),
                                                    'order', p."order",
                                                    'ordered_count', (
                                                        SELECT count(*)
                                                        FROM eshop.order_product_ticket opt
                                                        WHERE opt.product = p.id
                                                    ),
                                                    'maximum', p.maximum,
                                                    'requires_room_sex', CASE WHEN public.room_rules_feature_enabled_internal(o.features)
                                                       THEN public.room_product_requires_answer_internal(p.id) ELSE false END,
                                                    'is_dynamically_available', CASE
                                                        WHEN NOT is_product_dynamically_available(p.id) THEN false
                                                        WHEN NOT public.room_rules_feature_enabled_internal(o.features) THEN true
                                                        ELSE public.room_product_can_fit_internal(p.id) END
                                                ) ORDER BY COALESCE(p."order", 0)
                                            )
                                            FROM eshop.products p
                                            WHERE p.product_type = pt.id
                                              AND NOT p.is_hidden
                                        )
                                    )
                                ELSE NULL
                            END
                        )
                    ) ORDER BY COALESCE(ff."order", 0),ff.id
                )
                FROM public.form_fields ff
                LEFT JOIN eshop.product_types pt ON ff.product_type = pt.id
                -- For the structural ticket field, is_hidden disables ticket
                -- issuance, not the application and its nested price choices.
                WHERE ff.form = f.id AND (ff.is_hidden = false OR ff.type = 'ticket')
            )
        )
    )
    INTO allData
    FROM public.forms f
    LEFT JOIN eshop.bank_accounts ba ON f.bank_account = ba.id
    LEFT JOIN public.occasions o ON f.occasion = o.id
    WHERE f.id = p_form_id;

    RETURN jsonb_set(allData::jsonb,'{data}',(allData::jsonb->'data')||jsonb_build_object(
        'pages',public.get_form_pages_internal(p_form_id,coalesce(nullif(allData::jsonb#>'{data,fields}','null'),'[]')),
        'form_revision',public.get_customer_form_revision_internal(p_form_id,allData::jsonb#>>'{data,registrationMode}')
    ));
END;
$$;

REVOKE ALL ON FUNCTION public.get_form_bundle_internal(bigint,boolean) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.get_form_by_link(input_data jsonb)
RETURNS json LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
DECLARE f bigint; policy jsonb; method text; bundle jsonb;
BEGIN
 f:=public.resolve_form_link_internal(input_data->>'form_link');
 bundle:=public.get_form_bundle_internal(f,false);
 IF bundle->>'code'='200' THEN
  IF coalesce(bundle#>>'{data,registrationMode}','regular')<>'waitlist'
   AND public.form_requires_contribution_client_internal(f,input_data->'client_capabilities') THEN
   RETURN jsonb_build_object('code',400,'errorCode','CONTRIBUTION_CLIENT_UPDATE_REQUIRED',
    'data',jsonb_build_object('is_open',false,'header_off',
     '<p>Otevřete formulář na aktuálním webu Festappu nebo aktualizujte aplikaci.</p><p>Open the form on the current Festapp website or update the app.</p>'));
  END IF;
  IF coalesce(bundle#>>'{data,registrationMode}','regular')<>'waitlist'
   AND NOT coalesce(input_data->'client_capabilities' ? 'product_buyer_fields_v1',false)
   AND public.form_buyer_product_config_internal(f) IS NOT NULL THEN
   RETURN jsonb_build_object('code',400,'errorCode','PRODUCT_BUYER_FIELDS_CLIENT_UPDATE_REQUIRED',
    'data',jsonb_build_object('is_open',false,'header_off',
     '<p>Otevřete formulář na aktuálním webu Festappu nebo aktualizujte aplikaci.</p><p>Open the form on the current Festapp website or update the app.</p>'));
  END IF;
  IF NOT coalesce(input_data->'client_capabilities' ? 'form_pages_v1',false)
     AND EXISTS(SELECT 1 FROM public.form_pages WHERE form=f) THEN
   RETURN jsonb_build_object('code',400,'errorCode','FORM_PAGES_CLIENT_UPDATE_REQUIRED',
    'data',jsonb_build_object('is_open',false,'header_off',
     '<p>Otevřete formulář na aktuálním webu Festappu nebo aktualizujte aplikaci.</p><p>Open the form on the current Festapp website or update the app.</p>'));
  END IF;
  SELECT CASE WHEN data#>'{payments,cashEnabled}'='true'::jsonb THEN 'cash' ELSE 'bank' END INTO method FROM public.forms WHERE id=f;
  policy:=public.resolve_form_payment_policy_internal(f,method);
  PERFORM public.check_payment_client_capabilities_internal(policy,method,input_data->'client_capabilities');
 END IF;
 RETURN bundle;
EXCEPTION WHEN raise_exception THEN
 IF left(SQLERRM,1)='{' THEN RETURN SQLERRM::json; END IF; RAISE;
END $$;
CREATE OR REPLACE FUNCTION public.get_form_by_link(form_link text)
RETURNS json LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public,extensions AS $$
 SELECT public.get_form_by_link(jsonb_build_object('form_link',form_link));
$$;
REVOKE ALL ON FUNCTION public.get_form_by_link(jsonb),public.get_form_by_link(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_form_by_link(jsonb),public.get_form_by_link(text) TO anon,authenticated,service_role;
