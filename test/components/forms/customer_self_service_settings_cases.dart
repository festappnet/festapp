import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:festapp_core/time.dart' as tz;
import 'package:fstapp/components/features/feature.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_settings_editor.dart';
import 'package:fstapp/components/forms/customer_order_changes.dart';
import 'package:fstapp/components/forms/form_strings.dart';
import 'package:fstapp/components/forms/models/form_editor_draft.dart';
import 'package:fstapp/components/forms/views/customer_self_service_settings.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:fstapp/widgets/time_data_range_picker.dart';

import '../../support/fixtures/rights_context_fixture.dart';
import '../../support/fixtures/widget_environment_fixture.dart';

void main() {
  WidgetEnvironmentFixture.register();
  setUpAll(tz.OccasionTimeContext.initializeTimeZones);
  final helpEnvironment = WidgetEnvironmentFixture(
    locale: const Locale('en'),
    translations: jsonDecode(
      File('assets/translations/en.json').readAsStringSync(),
    ),
  );
  testWidgetsWithEnvironment(
    () => helpEnvironment,
    'self-service configure dialog explains where form rules are configured',
    (tester) async {
      final feature = SimpleFeature(
        code: FeatureConstants.customerSelfService,
        isEnabled: true,
      );
      await helpEnvironment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: Builder(
              builder: (context) =>
                  buildFeatureSettingsEditor(context, feature, occasionId: 7),
            ),
          ),
        ),
      );
      expect(
        find.textContaining('Settings - Customer self-service'),
        findsOneWidget,
      );
      expect(find.byType(SwitchListTile), findsNothing);
    },
  );
  testWidgetsWithEnvironment(
    () => helpEnvironment,
    'resale setting requires an explicit payout account and card fee',
    (tester) async {
      final rights = RightsContextFixture(
        context: OccasionLinkModel(
          occasion: OccasionModel(
            isOpen: true,
            isHidden: false,
            isPromoted: false,
            features: [
              SimpleFeature(
                code: FeatureConstants.customerSelfService,
                isEnabled: true,
              ),
            ],
          ),
        ),
      );
      addTearDown(rights.dispose);
      final form = FormEditorDraft(id: 1, occasionId: 7);
      form.definition = form.definition.copyWith(
        customerSelfService: {
          'policy': <String, dynamic>{},
          'payoutBankAccounts': [
            {
              'id': 42,
              'title': 'Friends of Dance Association',
              'supported_currencies': ['CZK'],
            },
          ],
        },
      );
      final formKey = GlobalKey<FormState>();
      await helpEnvironment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: Form(
                key: formKey,
                child: CustomerSelfServiceSettings(
                  form: form,
                  canEdit: true,
                  onChanged: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(form.customerPolicyDirty, isFalse);
      await tester.tap(find.text('Ticket transfers and resale'));
      await tester.pumpAndSettle();
      final free = find.widgetWithText(SwitchListTile, 'Allow free transfers');
      expect(tester.widget<SwitchListTile>(free).value, isFalse);
      expect(find.text('Allow resale by bank transfer'), findsNothing);
      expect(find.text('Allow resale through Stripe'), findsNothing);
      expect(
        find.text(
          'Before enabling paid resale, contact the platform administrator '
          'to verify payments and payouts.',
        ),
        findsOneWidget,
      );
      expect(form.customerPolicyDirty, isFalse);
      await tester.tap(find.text('Allow free transfers'));
      await tester.pumpAndSettle();
      final bank = find.text('Allow resale by bank transfer');
      await tester.ensureVisible(bank);
      await tester.tap(bank);
      await tester.pumpAndSettle();
      final stripe = find.text('Allow resale through Stripe');
      await tester.ensureVisible(stripe);
      await tester.tap(stripe);
      await tester.pumpAndSettle();
      expect(formKey.currentState!.validate(), isFalse);
      final dropdown = find.byType(DropdownButtonFormField<int>);
      await tester.ensureVisible(dropdown);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Friends of Dance Association').last);
      await tester.pumpAndSettle();
      final fields = find.byType(TextFormField);
      await tester.ensureVisible(fields.first);
      await tester.enterText(fields.first, '1,25');
      await tester.ensureVisible(fields.last);
      await tester.enterText(fields.last, '3,50');
      await tester.pumpAndSettle();
      expect(formKey.currentState!.validate(), isTrue);
      final policy = form.toEditedJson()['customer_self_service'] as Map;
      expect(policy['transfer'], {
        'enabled': true,
        'bank': true,
        'payout_bank_account': 42,
        'stripe_fee': {'bps': 125, 'fixed': '3.50'},
      });
    },
  );

  for (final enabled in [false, true]) {
    final environment = WidgetEnvironmentFixture(
      locale: const Locale('en'),
      translations: jsonDecode(
        File('assets/translations/en.json').readAsStringSync(),
      ),
    );
    testWidgetsWithEnvironment(
      () => environment,
      'self-service feature $enabled exposes setup state without enabling customer operations',
      (tester) async {
        final rights = RightsContextFixture(
          context: OccasionLinkModel(
            occasion: OccasionModel(
              isOpen: true,
              isHidden: false,
              isPromoted: false,
              features: [
                SimpleFeature(
                  code: FeatureConstants.customerSelfService,
                  isEnabled: enabled,
                ),
              ],
            ),
          ),
        );
        addTearDown(rights.dispose);
        final form = FormEditorDraft(id: 1, occasionId: 7);
        if (enabled) {
          form.definition = form.definition.copyWith(
            customerSelfService: {
              'policy': {
                'move': {'enabled': true, 'targets': <dynamic>[]},
              },
            },
          );
        }
        final formKey = GlobalKey<FormState>();
        final originalPolicy = jsonEncode(form.definition.customerSelfService);
        await environment.pumpWidget(
          tester,
          MaterialApp(
            builder: DependencyMaterialBridge.builder,
            home: Scaffold(
              body: SingleChildScrollView(
                child: Form(
                  key: formKey,
                  child: CustomerSelfServiceSettings(
                    form: form,
                    canEdit: true,
                    onChanged: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(FormStrings.orderCancellation), findsOneWidget);
        expect(
          find.text('Ticket transfers and resale'),
          enabled ? findsOneWidget : findsNothing,
        );
        expect(
          find.text(customerChangeText(enabled ? 'notConfigured' : 'offHelp')),
          findsOneWidget,
        );
        expect(form.customerPolicyDirty, isFalse);
        expect(jsonEncode(form.definition.customerSelfService), originalPolicy);
        expect(find.text('CustomerSelfService.move'), findsNothing);
        expect(find.text('CustomerSelfService.termHelp'), findsNothing);
        expect(find.byType(TimeDatePicker), findsNothing);
        expect(find.byType(SwitchListTile), findsNothing);
        await tester.tap(find.text(FormStrings.orderCancellation));
        await tester.pumpAndSettle();
        final cancellation = find.widgetWithText(
          SwitchListTile,
          customerChangeText('cancel'),
        );
        final control = tester.widget<SwitchListTile>(cancellation);
        expect(control.value, isFalse);
        if (enabled) {
          await tester.ensureVisible(cancellation);
          await tester.tap(cancellation);
          await tester.pumpAndSettle();
          expect(form.customerPolicyDirty, isTrue);
          final policy = form.toEditedJson()['customer_self_service'] as Map;
          expect(policy['cancel']['enabled'], isTrue);
          expect(policy['cancel'].containsKey('allowed_until'), isFalse);
          expect(formKey.currentState!.validate(), isTrue);
          expect(
            find.text(customerChangeText('deadlineDefault')),
            findsOneWidget,
          );
          expect(policy['cancel']['mode'], 'approval_required');
          expect(policy['cancel']['refund_mode'], 'none');
          expect(policy.containsKey('move'), isFalse);
          expect(find.byType(TimeDatePicker), findsOneWidget);
          final deadline = tester.widget<TimeDatePicker>(
            find.byType(TimeDatePicker),
          );
          expect(deadline.dateLabel, customerChangeText('deadlineDate'));
          expect(deadline.timeLabel, customerChangeText('deadlineTime'));
          expect(find.text(FormStrings.cancellationIncomplete), findsOneWidget);
        } else {
          expect(control.onChanged, isNull);
        }
      },
    );
  }
}
