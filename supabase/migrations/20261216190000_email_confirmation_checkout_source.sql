-- Preserve the original checkout identity for repeat confirmations and payment documents.

-- SOURCE: eshop/get_order_details_for_email.sql
CREATE OR REPLACE FUNCTION public.get_order_details_for_email(p_order_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
    result_data jsonb;
    v_changes jsonb;
    form_fields_data jsonb;
    form_data jsonb;
    form_key uuid;
    latest_history_id bigint;
    v_reply_to_email TEXT;
    v_checkout record;
    v_fakturoid_completed boolean;
BEGIN
    -- Retrieve the order, occasion, payment info, and bank account as separate objects
    SELECT jsonb_build_object(
        'order', to_jsonb(o.*) || jsonb_build_object('data', o.data || jsonb_build_object(
          'tickets', public.order_tickets_with_seating_internal(o.id,o.data->'tickets'))),
        'occasion', to_jsonb(occ)||jsonb_build_object('locale',coalesce((SELECT data->>'DEFAULT_LANGUAGE' FROM public.organizations WHERE id=occ.organization),'cs')),
        -- Same statement snapshot as the ticket feature used by delivery.
        'wallet', jsonb_build_object(
          'feature',(SELECT f FROM jsonb_array_elements(occ.features) f WHERE f->>'code'='ticket'),
          'fingerprint',public.ticket_wallet_fingerprint(occ.id)),
        'payment_info', to_jsonb(pi.*)||jsonb_build_object('participation_net',coalesce(pi.paid,0)-coalesce(pi.returned,0)+public.cancellation_participation_delta_internal(pi.id),'collectionAction',public.payment_collection_action_internal(o.id),'providerPayment',CASE WHEN public.payment_method_is_online_internal(pi.payment_method) THEN public.provider_order_payment_projection_internal(o.id) END),
        'bank_account', CASE
            WHEN upper(o.currency_code) = 'EUR'
              AND ba.id IS NOT NULL
              AND nullif(trim(ba.creditor_name), '') IS NULL
            THEN jsonb_set(
              to_jsonb(ba.*),
              '{creditor_name}',
              to_jsonb(left(trim(regexp_replace(org.title, '[[:space:][:cntrl:]]+', ' ', 'g')), 70))
            )
            ELSE to_jsonb(ba.*)
        END
    )
    INTO result_data
    FROM eshop.orders AS o
    LEFT JOIN public.occasions AS occ ON o.occasion = occ.id
    LEFT JOIN public.organizations AS org ON occ.organization = org.id
    LEFT JOIN eshop.payment_info AS pi ON o.payment_info = pi.id
    LEFT JOIN eshop.bank_accounts AS ba ON pi.bank_account = ba.id
    WHERE o.id = p_order_id;

    -- Check if the order was found
    IF result_data IS NULL THEN
        RETURN jsonb_build_object('code', 404, 'message', 'Order not found.');
    END IF;

    -- Email resends have a new command ID. Provider documents and pay links
    -- belong to the immutable checkout command for this particular order.
    SELECT m.data->>'command_id' AS command_id,
           m.data->>'systemOrderDelivery'='checkout' AS canonical,
           m.data ? 'fakturoid_pending' AS invoice_pending_recorded
      INTO v_checkout
      FROM public.email_messages m
      JOIN public.occasions c ON c.id=m.occasion AND c.organization=m.organization
      WHERE m.order_id=p_order_id AND c.id=(result_data#>>'{occasion,id}')::bigint
        AND m.message_kind='order_confirmation'
        AND m.data->>'command_id' ~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
        AND (m.data->>'systemOrderDelivery'='checkout' OR EXISTS (
          SELECT 1 FROM public.client_mutation_receipts r
          WHERE r.command_id=CASE WHEN m.data->>'command_id' ~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
                                  THEN (m.data->>'command_id')::uuid END AND r.occasion=m.occasion
            AND r.command_name IN ('inventory.order.create','inventory.order.replace','inventory.waitlist.accept')
            AND (
              (r.response#>>'{data,order,id}'=m.order_id::text AND r.response->>'status'='applied')
              OR EXISTS (
                SELECT 1 FROM public.client_commit_items i
                WHERE i.commit_id=r.commit_id AND i.entity_type='order'
                  AND i.entity_id=m.order_id::text AND i.operation='insert'
              )
            )
        ))
      ORDER BY (m.data->>'systemOrderDelivery'='checkout') DESC NULLS LAST, m.id
      LIMIT 1;
    v_fakturoid_completed := CASE
      WHEN v_checkout.canonical IS TRUE THEN NOT v_checkout.invoice_pending_recorded
      ELSE EXISTS (
        SELECT 1 FROM public.client_commits c
        JOIN public.client_commit_items i USING (commit_id)
        WHERE c.occasion=(result_data#>>'{occasion,id}')::bigint AND c.source='fakturoid.order.complete'
          AND i.entity_type='order' AND i.entity_id=p_order_id::text
      )
    END;
    result_data := result_data || jsonb_build_object(
      'checkout_command_id', v_checkout.command_id,
      'requires_fakturoid_invoice', v_fakturoid_completed
    );

    -- Call the function you provided to get the email
    SELECT get_reply_to_email_for_order(p_order_id) INTO v_reply_to_email;

    -- Add the email to the result data. jsonb_build_object handles NULLs gracefully.
    result_data := result_data || jsonb_build_object('reply_to', v_reply_to_email);


    v_changes := public.get_order_change_summary_v1(p_order_id);
    latest_history_id := (v_changes->>'latestHistoryId')::bigint;
    result_data := result_data || jsonb_build_object(
      'latest_history_id', latest_history_id,
      'reference_history', v_changes#>'{referenceOrder,data}',
      'order_changes', v_changes);

    -- Extract the form's unique key from the order's data
    form_key := (result_data->'order'->'data'->>'form')::uuid;

    -- If a form key exists, fetch all associated form fields
    IF form_key IS NOT NULL THEN
        -- 2. Modified query to fetch both form_fields and form_data at the same time
        SELECT
            jsonb_object_agg(ff.id, to_jsonb(ff.*)), -- All fields
            public.effective_form_metadata_internal(f.data, u.data) -- Communication metadata without analytics policy
        INTO
            form_fields_data,
            form_data
        FROM
            public.form_fields AS ff
        JOIN
            public.forms AS f ON ff.form = f.id
        JOIN public.occasions form_occasion ON form_occasion.id = f.occasion
        JOIN public.units u ON u.id = form_occasion.unit
        WHERE
            f.key = form_key
        GROUP BY
            f.id, u.data; -- Group by the form used for effective data

        -- If form fields were found, add them to the result data
        IF form_fields_data IS NOT NULL THEN
            result_data := result_data || jsonb_build_object('form_fields', form_fields_data);
        END IF;

        -- 3. Added this block to merge the form_data
        IF form_data IS NOT NULL THEN
            result_data := result_data || jsonb_build_object('form_data', form_data);
        END IF;
    END IF;

    -- Return a success response with the collected data
    RETURN jsonb_build_object('code', 200, 'data', public.redact_product_buyer_data_internal(result_data));

END;
$$;
-- The worker is the external consumer. Already-authorized definer commands
-- (contact repair) share this read owner without granting it to clients.
REVOKE ALL ON FUNCTION public.get_order_details_for_email(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_order_details_for_email(bigint) TO service_role;

-- SOURCE: emails/email_queue.sql
CREATE OR REPLACE FUNCTION public.recover_email_delivery() RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,extensions AS $$
BEGIN
 PERFORM public.require_service_role();
 -- Admit a bounded batch before taking the global worker gate.
 PERFORM public.continue_newsletters_internal();
 BEGIN
  PERFORM public.enqueue_webmail_digests_internal(10);
 EXCEPTION WHEN OTHERS THEN
  -- Keep unrelated recovery available even if a tenant configuration fails.
  RAISE WARNING 'webmail_digest_recovery_failed %',SQLSTATE;
 END;
 PERFORM 1 FROM public.email_capacity FOR UPDATE;
 PERFORM public.recover_email_leases();
 UPDATE public.email_messages SET workflow_state='expired',lease_token=NULL,lease_until=NULL
 WHERE expires_at<now() AND workflow_state IN ('pending','retry_wait','blocked','preparing');
 -- Erase sensitive body after terminal state/expiry; retain correlation and dedupe tombstones.
 UPDATE public.email_messages SET prepared=NULL,data=CASE WHEN message_kind='webmail_unread_digest'
  THEN jsonb_build_object('dispatch',data->'dispatch') ELSE data-'ciphertext' END
 WHERE message_kind IN ('webmail_unread_digest','registration','sign_in','reset_password','google_mailbox','gotrue','deletion_confirm','deletion_complete','sale_opening_opened','newsletter')
 AND (workflow_state IN ('accepted','dead','cancelled','suppressed','expired') OR expires_at<now()) AND prepared IS NOT NULL;
 UPDATE public.email_messages SET prepared=NULL,data=jsonb_build_object('command_id',data->'command_id')
  || CASE WHEN data->>'systemOrderDelivery'='checkout' THEN
      jsonb_build_object('systemOrderDelivery','checkout')
      || CASE WHEN data ? 'fakturoid_pending' THEN jsonb_build_object('fakturoid_pending',data->'fakturoid_pending')
              ELSE '{}'::jsonb END
     ELSE '{}'::jsonb END
 WHERE created_at<now()-interval '30 days' AND workflow_state IN ('accepted','dead','cancelled','suppressed','expired') AND prepared IS NOT NULL;
 PERFORM public.notification_center_prepared_invalidate(e.id) FROM public.email_messages m JOIN public.notification_center_events e
  ON e.organization=m.organization AND e.kind='email_problem' AND e.data->>'messageId'=m.message_id::text
  WHERE m.message_kind='sale_opening_opened' AND m.expires_at<now()-interval '30 days' AND m.workflow_state NOT IN ('sending','unknown') AND m.recipient IS NOT NULL;
 UPDATE public.email_messages SET recipient=NULL,prepared=NULL,data='{}'
 WHERE message_kind IN ('sale_opening_opened','newsletter') AND expires_at<now()-interval '30 days'
 AND workflow_state NOT IN ('sending','unknown');
 UPDATE public.newsletter_runs run SET content='{}',render_context='{}'
 WHERE run.expires_at<now()-interval '30 days'
   AND run.content<>'{}'::jsonb
   AND NOT EXISTS(SELECT FROM public.newsletter_campaigns c WHERE c.id=run.campaign_id
     AND c.confirm_id=run.id AND c.state='queued' AND c.next_batch_at IS NOT NULL)
   AND NOT EXISTS(SELECT 1 FROM public.newsletter_recipients r JOIN public.email_messages m ON m.message_id=r.message_id
     WHERE r.run_id=run.id AND m.workflow_state IN ('pending','retry_wait','blocked','preparing','sending','unknown'));
 PERFORM public.maintain_buyer_email_internal();
 DELETE FROM public.email_confirmation_receipts WHERE expires_at<now();
 DELETE FROM public.email_delivery_events WHERE received_at<now()-interval '90 days';
 PERFORM public.apply_email_post_actions();
 PERFORM public.reconcile_email_events();
 PERFORM public.wake_email_worker();
END $$;
