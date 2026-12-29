-- test-setup: database/tests/blueprint/fixtures.sql
-- test-setup: database/tests/helpers/canonical_blueprint_order_fixture.sql
-- test-setup: database/tests/helpers/high_volume_email_fixture.sql
-- Form overrides remain distinct from inherited occasion defaults.
DO $$
DECLARE
    v_org_id bigint;
    v_unit_id bigint;
    v_occasion_id bigint;
    v_form_id bigint;
    v_form_key uuid;
    v_product_type_id bigint;
    v_product_id bigint;
    v_spot_id bigint;
    v_acc_id bigint;
    v_secret_id bigint;
    v_input_data jsonb;
    v_result jsonb;
    v_order_id bigint;
    v_payment_info_id bigint;
    v_reminder_count bigint;
    v_stale_id bigint;
    v_fresh_id bigint;
    v_deadline_case int;
    v_editor uuid;
    v_editor_form_id bigint;
    v_form_save jsonb;
    v_burst_limit numeric;
    v_reminder_version bigint;
    v_deferred_message uuid;
    v_superseded_message uuid;
    v_recipient_scope text;
    v_burst_usage numeric;
    v_claim jsonb;
BEGIN
    -- ==================================================================
    -- Setup: minimal org/occasion/form/order with deadline + reminder enabled
    -- ==================================================================

    INSERT INTO public.organizations (title) VALUES ('Grace Org') RETURNING id INTO v_org_id;
    INSERT INTO eshop.organization_payment_method_policies(organization_id,method,enabled) VALUES(v_org_id,'bank',true);
    INSERT INTO public.units (title, organization) VALUES ('Grace Unit', v_org_id) RETURNING id INTO v_unit_id;

    INSERT INTO eshop.secrets (secret) VALUES ('grace_secret') RETURNING id INTO v_secret_id;
    INSERT INTO eshop.bank_accounts (title, supported_currencies, secret, type)
    VALUES ('Grace Bank', ARRAY['CZK'], v_secret_id, 'FIO') RETURNING id INTO v_acc_id;
    INSERT INTO eshop.unit_bank_accounts (unit, bank_account, priority) VALUES (v_unit_id, v_acc_id, 1);

    INSERT INTO public.occasions (
        title, unit, link, start_time, end_time, organization, features
    )
    VALUES (
        'Grace Occasion', v_unit_id,
        'grace-occ-' || floor(random()*100000)::text,
        NOW() + interval '30 days',
        NOW() + interval '31 days',
        v_org_id,
        '[{"code": "form", "is_enabled": true, "reminder_is_enabled": true, "reminder_interval_seconds": 259200}]'::jsonb
    )
    RETURNING id INTO v_occasion_id;

    INSERT INTO public.forms (title, occasion, is_open, data)
    VALUES ('Grace Form', v_occasion_id, true, '{}'::jsonb)
    RETURNING id, key INTO v_form_id, v_form_key;
    UPDATE public.forms SET data=coalesce(data,'{}')||'{"payments":{"bankEnabled":true}}'::jsonb WHERE id=v_form_id;

    INSERT INTO eshop.product_types (title, occasion, type)
    VALUES ('Grace PT', v_occasion_id, 'spot')
    RETURNING id INTO v_product_type_id;

    INSERT INTO public.form_fields (form, product_type) VALUES (v_form_id, v_product_type_id);

    INSERT INTO eshop.products (title, product_type, currency_code, price, is_hidden, occasion)
    VALUES ('Grace Product', v_product_type_id, 'CZK', 1000, false, v_occasion_id)
    RETURNING id INTO v_product_id;

    INSERT INTO eshop.spots (title, product, occasion, secret)
    VALUES ('Grace Spot', v_product_id, v_occasion_id, gen_random_uuid())
    RETURNING id INTO v_spot_id;

    v_input_data := jsonb_build_object(
        'form', v_form_key,
        'email', 'grace@example.com',
        'secret', (SELECT secret FROM eshop.spots WHERE id = v_spot_id),
        'ticket', jsonb_build_array(jsonb_build_object('spot', v_spot_id))
    );
    v_input_data:=pg_temp.prepare_order_fixture_input(v_input_data);
    SELECT create_ticket_order(v_input_data) INTO v_result;
    PERFORM assert_eq((v_result->>'code')::int, 200, 'Setup: Order creation should succeed: '||v_result::text);
    v_order_id := (v_result->'order'->>'id')::bigint;

    SELECT payment_info INTO v_payment_info_id FROM eshop.orders WHERE id=v_order_id;
    PERFORM assert_true((SELECT abs(extract(epoch FROM (deadline-created_at))-604800)<10 FROM eshop.payment_info WHERE id=v_payment_info_id), 'Missing form deadline inherits seven-day fallback');
    PERFORM assert_true(EXISTS(SELECT 1 FROM public.email_messages m JOIN eshop.payment_info pi ON pi.id=v_payment_info_id WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND m.workflow_state NOT IN ('cancelled','expired') AND m.target_time=pi.deadline-interval '3 days' AND public.email_intent_valid(m)), 'Absent override inherits enabled and event interval');

    -- Capacity saves on the same occasion must work even when a buyer's
    -- transactional email budget is already exhausted.
    PERFORM public.create_user_for_test('reminder-form-editor','reminder-form-editor@example.invalid');
    v_editor:=public.get_user_id('reminder-form-editor');
    UPDATE public.user_info SET organization=v_org_id WHERE id=v_editor;
    INSERT INTO public.unit_users(unit,"user",is_editor) VALUES(v_unit_id,v_editor,true);
    INSERT INTO public.occasion_users(occasion,"user",is_editor,is_editor_view)
        VALUES(v_occasion_id,v_editor,true,true);
    INSERT INTO public.forms(title,occasion,data)
        VALUES('At the venue',v_occasion_id,'{"payments":{"bankEnabled":true}}')
        RETURNING id INTO v_editor_form_id;
    SELECT email_reminder_version INTO v_reminder_version FROM eshop.payment_info WHERE id=v_payment_info_id;
    SELECT base_limit INTO v_burst_limit FROM public.abuse_policy_rules
        WHERE rule_key='email.transactional.recipient.burst';
    UPDATE public.abuse_policy_rules SET base_limit=1 WHERE rule_key='email.transactional.recipient.burst';
    PERFORM set_config('request.jwt.claim.sub',v_editor::text,true);
    PERFORM set_config('request.jwt.claim.role','authenticated',true);
    v_form_save:=jsonb_build_object('id',v_editor_form_id,'occasion',v_occasion_id,
        'settings',jsonb_build_object('is_reminder_enabled',true,'reminder_interval_seconds',259200));
    SET LOCAL ROLE authenticated;
    FOR capacity IN 20..21 LOOP
        v_result:=public.update_form_client_sync_v1(v_form_save||jsonb_build_object('participant_capacity',capacity),gen_random_uuid());
        PERFORM assert_eq(v_result->>'status','applied','Capacity save succeeds with an exhausted email budget');
    END LOOP;
    RESET ROLE;
    PERFORM assert_eq((SELECT participant_capacity FROM public.forms WHERE id=v_editor_form_id),21,'Both capacity saves persisted');
    PERFORM assert_eq((SELECT email_reminder_version FROM eshop.payment_info WHERE id=v_payment_info_id),v_reminder_version,'Capacity saves leave the existing reminder generation intact');
    -- Explicit settings identical to the inherited values are a no-op for
    -- an existing bank order, even while the recipient is rate limited.
    SET LOCAL ROLE authenticated;
    v_result:=public.update_form_client_sync_v1(jsonb_build_object('id',v_form_id,'occasion',v_occasion_id,
        'settings','{"is_reminder_enabled":true,"reminder_interval_seconds":259200}'::jsonb),gen_random_uuid());
    PERFORM assert_eq(v_result->>'status','applied','An equivalent form override does not enqueue');
    v_result:=public.update_form_client_sync_v1(jsonb_build_object('id',v_form_id,'occasion',v_occasion_id,
        'settings','{"is_reminder_enabled":null,"reminder_interval_seconds":null}'::jsonb),gen_random_uuid());
    PERFORM assert_eq(v_result->>'status','applied','Restoring equivalent inheritance does not enqueue');
    RESET ROLE;
    PERFORM assert_eq((SELECT email_reminder_version FROM eshop.payment_info WHERE id=v_payment_info_id),
        v_reminder_version,'Equivalent settings leave the reminder generation intact');
    -- Changing the reminder interval on this other form is also isolated.
    SET LOCAL ROLE authenticated;
    v_result:=public.update_form_client_sync_v1(v_form_save||
        '{"settings":{"reminder_interval_seconds":172800}}'::jsonb,gen_random_uuid());
    PERFORM assert_eq(v_result->>'status','applied','Another form can change its own reminder settings');
    RESET ROLE;
    PERFORM assert_eq((SELECT email_reminder_version FROM eshop.payment_info WHERE id=v_payment_info_id),v_reminder_version,'A separate form never replaces this payment reminder');
    -- Saving event details with the same effective reminder settings also
    -- leaves pending reminders alone, even at the exhausted recipient limit.
    PERFORM set_config('request.jwt.claim.role','service_role',true);
    PERFORM public.update_occasion_internal_v1(jsonb_build_object('id',v_occasion_id,'title','Updated event',
        'features',(SELECT features FROM public.occasions WHERE id=v_occasion_id)));
    PERFORM public.update_occasion_internal_v1(jsonb_build_object('id',v_occasion_id,
        'start_time',now()+interval '29 days',
        'features',(SELECT features FROM public.occasions WHERE id=v_occasion_id)||
            '[{"code":"deposit","is_enabled":true,"deposit_deadline_days":2}]'::jsonb));
    PERFORM assert_eq((SELECT email_reminder_version FROM eshop.payment_info WHERE id=v_payment_info_id),
        v_reminder_version,'Event title, start and deposit changes leave an ordinary reminder intact');
    UPDATE public.abuse_policy_rules SET base_limit=v_burst_limit WHERE rule_key='email.transactional.recipient.burst';
    PERFORM public.update_occasion_internal_v1(jsonb_build_object('id',v_occasion_id,
        'features','[{"code":"form","is_enabled":true,"reminder_interval_seconds":216000}]'::jsonb));
    v_reminder_version:=v_reminder_version+1;
    PERFORM assert_eq((SELECT email_reminder_version FROM eshop.payment_info WHERE id=v_payment_info_id),
        v_reminder_version,'An inherited event interval replaces the affected payment reminder once');
    PERFORM assert_true(EXISTS(SELECT 1 FROM public.email_messages m JOIN eshop.payment_info pi ON pi.id=v_payment_info_id
        WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND m.target_time=pi.deadline-interval '60 hours'
          AND m.workflow_state='pending' AND public.email_intent_valid(m)), 'Replacement follows the inherited event interval');
    PERFORM set_config('request.jwt.claim.role','authenticated',true);

    SET LOCAL ROLE authenticated;
    v_result:=public.update_form_client_sync_v1(jsonb_build_object('id',v_form_id,'occasion',v_occasion_id,
        'settings',jsonb_build_object('reminder_interval_seconds',172800)),gen_random_uuid());
    PERFORM assert_eq(v_result->>'status','applied','A changed reminder interval saves');
    RESET ROLE;
    PERFORM assert_eq((SELECT email_reminder_version FROM eshop.payment_info WHERE id=v_payment_info_id),v_reminder_version+1,'A changed interval replaces the affected payment reminder once');
    PERFORM set_config('request.jwt.claim.role','service_role',true);
    PERFORM assert_true(EXISTS(SELECT 1 FROM public.email_messages m JOIN eshop.payment_info pi ON pi.id=v_payment_info_id
        WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND m.target_time=pi.deadline-interval '2 days'
          AND m.workflow_state='pending' AND public.email_intent_valid(m)), 'Replacement follows the new interval');

    PERFORM public.update_occasion_internal_v1(jsonb_build_object('id',v_occasion_id,
        'features','[{"code":"form","is_enabled":true,"reminder_interval_seconds":259200}]'::jsonb));
    PERFORM assert_eq((SELECT email_reminder_version FROM eshop.payment_info WHERE id=v_payment_info_id),
        v_reminder_version+1,'Changing the event default preserves the form override');

    -- The real reminder change commits even if this buyer's rolling budget
    -- is full. The worker must still charge the budget before preparing it.
    v_recipient_scope:=public.abuse_recipient_key_v1('grace@example.com');
    SELECT sum(amount) INTO v_burst_usage FROM public.abuse_budget_usage
      WHERE rule_key='email.transactional.recipient.burst' AND scope_id=v_recipient_scope;
    UPDATE public.abuse_policy_rules SET base_limit=1 WHERE rule_key='email.transactional.recipient.burst';
    PERFORM set_config('request.jwt.claim.role','authenticated',true);
    SET LOCAL ROLE authenticated;
    v_result:=public.update_form_client_sync_v1(jsonb_build_object('id',v_form_id,'occasion',v_occasion_id,
        'settings',jsonb_build_object('reminder_interval_seconds',129600)),gen_random_uuid());
    PERFORM assert_eq(v_result->>'status','applied','A real reminder change saves at the recipient limit');
    RESET ROLE;
    PERFORM set_config('request.jwt.claim.role','service_role',true);
    SELECT m.message_id INTO v_deferred_message
    FROM public.email_messages m JOIN eshop.payment_info pi ON pi.id=v_payment_info_id
    WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND m.source_version=pi.email_reminder_version
      AND m.admission_pending AND m.workflow_state='pending' AND m.target_time=pi.deadline-interval '36 hours';
    PERFORM assert_true(v_deferred_message IS NOT NULL,'The replacement waits in the original queue with the new schedule');

    v_superseded_message:=v_deferred_message;
    PERFORM set_config('request.jwt.claim.role','authenticated',true);
    SET LOCAL ROLE authenticated;
    v_result:=public.update_form_client_sync_v1(jsonb_build_object('id',v_form_id,'occasion',v_occasion_id,
        'settings',jsonb_build_object('reminder_interval_seconds',108000)),gen_random_uuid());
    PERFORM assert_eq(v_result->>'status','applied','A second reminder change saves at the recipient limit');
    RESET ROLE;
    PERFORM set_config('request.jwt.claim.role','service_role',true);
    PERFORM assert_true((SELECT workflow_state='cancelled' AND NOT public.email_intent_valid(m)
      FROM public.email_messages m WHERE message_id=v_superseded_message),'The earlier deferred generation is superseded');
    SELECT m.message_id INTO STRICT v_deferred_message
    FROM public.email_messages m JOIN eshop.payment_info pi ON pi.id=v_payment_info_id
    WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND m.source_version=pi.email_reminder_version
      AND m.admission_pending AND m.workflow_state='pending' AND m.target_time=pi.deadline-interval '30 hours';
    PERFORM assert_eq((SELECT sum(amount) FROM public.abuse_budget_usage
      WHERE rule_key='email.transactional.recipient.burst' AND scope_id=v_recipient_scope),v_burst_usage,'Deferral consumes no recipient budget');

    -- Move just this synthetic message to its due time and finish the
    -- confirmation prerequisite. No provider request is made by this fixture.
    UPDATE public.email_messages SET target_time='infinity'
      WHERE message_id<>v_deferred_message AND workflow_state IN ('pending','retry_wait');
    UPDATE public.email_messages SET workflow_state='accepted' WHERE order_id=v_order_id AND message_kind='order_confirmation';
    UPDATE public.email_messages SET target_time=now() WHERE message_id=v_deferred_message;
    UPDATE public.email_capacity SET paused=false,quota_at=now(),circuit_until=NULL;
    v_claim:=public.claim_email();
    PERFORM assert_eq(v_claim->>'skipped','true','A due reminder still waits while its recipient is limited');
    PERFORM assert_true((SELECT admission_pending AND target_time>now() FROM public.email_messages
      WHERE message_id=v_deferred_message),'The worker backs off instead of preparing the deferred intent');

    -- Age out the recipient's charge while leaving the test limit active.
    UPDATE public.abuse_budget_usage SET bucket_at=bucket_at-interval '2 hours'
      WHERE rule_key='email.transactional.recipient.burst' AND scope_id=v_recipient_scope;
    UPDATE public.email_messages SET target_time=now() WHERE message_id=v_deferred_message;
    v_claim:=public.claim_email();
    PERFORM assert_eq(v_claim->>'message_id',v_deferred_message::text,'The same reminder is claimed when admission is available');
    PERFORM assert_eq(v_claim->>'admission_pending','false','Admission completes before preparing the reminder');
    PERFORM assert_eq((SELECT sum(amount) FROM public.abuse_budget_usage WHERE rule_key='email.transactional.recipient.burst'
      AND scope_id=v_recipient_scope AND bucket_at>=now()-interval '1 minute'),1::numeric,'The worker charges the recipient exactly once');

    PERFORM set_config('request.jwt.claim.role','authenticated',true);
    SET LOCAL ROLE authenticated;
    v_result:=public.update_form_client_sync_v1(jsonb_build_object('id',v_form_id,'occasion',v_occasion_id,
        'settings',jsonb_build_object('reminder_interval_seconds',86400)),gen_random_uuid());
    PERFORM assert_eq(v_result->>'status','applied','A further change keeps the replacement waiting');
    RESET ROLE;
    PERFORM set_config('request.jwt.claim.role','service_role',true);
    UPDATE public.email_messages m SET target_time=now(),expires_at=now()-interval '1 second'
    WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND m.admission_pending AND m.workflow_state='pending'
    RETURNING m.message_id INTO STRICT v_deferred_message;
    v_claim:=public.claim_email();
    PERFORM assert_eq(v_claim->>'skipped','true','The worker skips an expired deferred reminder');
    PERFORM assert_true((SELECT workflow_state='expired' FROM public.email_messages WHERE message_id=v_deferred_message),
      'An expired deferred reminder is terminal');
    PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.email_attempts WHERE message_id=v_deferred_message),
      'An expired deferred reminder never starts a delivery attempt');
    PERFORM assert_eq((SELECT sum(amount) FROM public.abuse_budget_usage WHERE rule_key='email.transactional.recipient.burst'
      AND scope_id=v_recipient_scope AND bucket_at>=now()-interval '1 minute'),1::numeric,'Expiry does not consume any budget');
    UPDATE public.abuse_policy_rules SET base_limit=v_burst_limit WHERE rule_key='email.transactional.recipient.burst';

    PERFORM set_config('request.jwt.claim.sub','',true);
    PERFORM set_config('request.jwt.claim.role','',true);

    UPDATE public.forms SET data=coalesce(data,'{}')||'{"is_reminder_enabled":false}' WHERE id=v_form_id;
    PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.email_messages m WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND public.email_intent_valid(m)), 'Explicit false invalidates queued reminder at send time');
    PERFORM public.queue_payment_reminders(v_occasion_id,0);
    PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.email_messages m WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND m.workflow_state NOT IN ('cancelled','expired')), 'Explicit false suppresses queue');

    UPDATE public.occasions SET features='[{"code":"form","is_enabled":true,"reminder_is_enabled":false,"reminder_interval_seconds":259200}]' WHERE id=v_occasion_id;
    UPDATE public.forms SET data=coalesce(data,'{}')||'{"is_reminder_enabled":true,"reminder_interval_seconds":86400}' WHERE id=v_form_id;
    PERFORM public.queue_payment_reminders(v_occasion_id,0);
    PERFORM assert_true(EXISTS(SELECT 1 FROM public.email_messages m JOIN eshop.payment_info pi ON pi.id=v_payment_info_id WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND m.workflow_state NOT IN ('cancelled','expired') AND m.target_time=pi.deadline-interval '1 day' AND public.email_intent_valid(m)), 'Form true and interval override event false and three-day interval');

    UPDATE public.forms SET data=jsonb_build_object('payments',data->'payments') WHERE id=v_form_id;
    PERFORM public.queue_payment_reminders(v_occasion_id,0);
    PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.email_messages m WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND m.workflow_state NOT IN ('cancelled','expired')), 'Clearing overrides restores disabled event default');

    UPDATE public.occasions SET features='[{"code":"form","is_enabled":true}]' WHERE id=v_occasion_id;
    PERFORM public.queue_payment_reminders(v_occasion_id,0);
    PERFORM assert_true(EXISTS(SELECT 1 FROM public.email_messages m JOIN eshop.payment_info pi ON pi.id=v_payment_info_id WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND m.workflow_state NOT IN ('cancelled','expired') AND m.target_time=pi.deadline-interval '1 day' AND public.email_intent_valid(m)), 'Missing event values default to enabled and one day');

    UPDATE public.occasions SET features='[{"code":"form","is_enabled":false}]' WHERE id=v_occasion_id;
    UPDATE public.forms SET data=coalesce(data,'{}')||'{"is_reminder_enabled":true}' WHERE id=v_form_id;
    PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.email_messages m WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND public.email_intent_valid(m)), 'Disabled form feature prevents delivery even with explicit form enable');
    PERFORM public.queue_payment_reminders(v_occasion_id,0);
    PERFORM assert_true(NOT EXISTS(SELECT 1 FROM public.email_messages m WHERE m.order_id=v_order_id AND m.message_kind='order_reminder' AND m.workflow_state NOT IN ('cancelled','expired')), 'Disabled form feature prevents queue');

    -- The inheritance checks above are finished. Keep that buyer out of the
    -- following independent checkout cases: each finalization rebuilds the
    -- occasion reminder queue, which otherwise hits its real recipient quota.
    UPDATE eshop.orders SET state='storno' WHERE id=v_order_id;

    -- Real order finalization must use occasion defaults, explicit form values,
    -- and zero without confusing any of them with an absent override.
    UPDATE public.occasions SET features='[{"code":"form","is_enabled":true,"deadline_duration_seconds":432000}]' WHERE id=v_occasion_id;
    FOR v_deadline_case IN 1..3 LOOP
        UPDATE public.forms SET deadline_duration_seconds=CASE v_deadline_case WHEN 1 THEN NULL WHEN 2 THEN 345600 ELSE 0 END WHERE id=v_form_id;
        INSERT INTO eshop.spots (title,product,occasion,secret)
        VALUES ('Deadline precedence spot',v_product_id,v_occasion_id,gen_random_uuid()) RETURNING id INTO v_spot_id;
        -- Each deadline case is a different buyer; reusing one recipient here
        -- tests the real email burst quota instead of deadline inheritance.
        v_input_data:=jsonb_build_object('form',v_form_key,'email','deadline-'||v_deadline_case||'@example.invalid',
            'secret',(SELECT secret FROM eshop.spots WHERE id=v_spot_id),
            'ticket',jsonb_build_array(jsonb_build_object('spot',v_spot_id)));
        v_input_data:=pg_temp.prepare_order_fixture_input(v_input_data);
        SELECT create_ticket_order(v_input_data) INTO v_result;
        PERFORM assert_eq((v_result->>'code')::int,200,'Deadline precedence order creation');
        v_order_id:=(v_result->'order'->>'id')::bigint;
        SELECT payment_info INTO v_payment_info_id FROM eshop.orders WHERE id=v_order_id;
        PERFORM assert_true((SELECT abs(extract(epoch FROM (deadline-created_at))-
            CASE v_deadline_case WHEN 1 THEN 432000 WHEN 2 THEN 345600 ELSE 0 END)<10
            FROM eshop.payment_info WHERE id=v_payment_info_id),
            'Actual deadline uses occasion, explicit form, and zero precedence');
    END LOOP;
END $$;
