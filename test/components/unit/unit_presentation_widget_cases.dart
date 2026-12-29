import 'dart:convert';

import 'package:auto_route/auto_route.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/app_router.gr.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/components/unit/unit_model.dart';
import 'package:fstapp/components/unit/views/occasion_card.dart';
import 'package:fstapp/components/unit/views/unit_page.dart';
import 'package:fstapp/components/users/widgets/account_passkey_panel.dart';
import 'package:fstapp/components/users/widgets/manager_passkey_policy.dart';
import 'package:fstapp/router_service.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../../support/fixtures/local_app_storage_fixture.dart';
import '../../support/fixtures/localization_log_fixture.dart';
import '../../support/fixtures/rights_context_fixture.dart';
import '../../support/fixtures/root_supabase_fixture.dart';
import 'unit_sidebar_overlay_cases.dart' as suite0;
import 'unit_context_switch_cases.dart' as suite1;
import 'unit_commands_cases.dart' as suite2;

// Standard binding, default locale; scoped resources stay with their source.
void main() {
  group('unit_sidebar_overlay', suite0.main);
  group('unit_context_switch', suite1.main);
  group('unit_commands', suite2.main);

  test('switching organizations keeps the current administration tab', () {
    expect(
      RouterService.unitSwitchPath(10, Uri.parse('/unit/1/edit/users')),
      'unit/10/edit/users',
    );
    expect(
      RouterService.unitSwitchPath(
        10,
        Uri.parse('/unit/1/edit/bank-accounts/99/connection?draft=true'),
      ),
      'unit/10/edit/bank-accounts',
    );
    expect(
      RouterService.unitSwitchPath(10, Uri.parse('/event/admin/users')),
      'unit/10/edit',
    );
  });

  testWidgets('checking readers includes editors and administrators', (
    tester,
  ) async {
    final logs = LocalizationLogFixture.install(expectedMissingCatalog: true);
    addTearDown(logs.dispose);
    var access = PasskeyPolicyAccess.off;
    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, setState) => PasskeyPolicyRoles(
              access: access,
              onChanged: (value) => setState(() => access = value),
            ),
          ),
        ),
      ),
    );
    final boxes = find.byType(CheckboxListTile);
    await tester.tap(boxes.at(2));
    await tester.pumpAndSettle();
    expect(tester.widgetList<CheckboxListTile>(boxes).map((w) => w.value), [
      true,
      true,
      true,
    ]);
    await tester.tap(boxes.at(1));
    await tester.pumpAndSettle();
    expect(tester.widgetList<CheckboxListTile>(boxes).map((w) => w.value), [
      true,
      false,
      false,
    ]);
  });

  testWidgets(
    'organization passkey change can be confirmed without an audit note',
    (tester) async {
      final logs = LocalizationLogFixture.install(expectedMissingCatalog: true);
      addTearDown(logs.dispose);
      final calls = <(bool, String)>[];
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => AccountPasskeyPanel(
                    alignment: Alignment.center,
                    scopeLabel: 'Spolek Lípa',
                    identity: 'Jana Nováková',
                    organizationScope: true,
                    recovery: null,
                    assign: true,
                    change: (preview, reason) async {
                      calls.add((preview, reason));
                      return preview ? 'preview' : 'saved';
                    },
                  ),
                ),
                child: const Text('Open settings'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open settings'));
      await tester.pumpAndSettle();
      final action = find.byType(FilledButton);
      expect(tester.widget<FilledButton>(action).onPressed, isNotNull);
      expect(find.byType(TextField), findsNothing);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(calls, [(true, '')]);
      expect(find.text('Jana Nováková'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
      expect(tester.widget<FilledButton>(action).onPressed, isNotNull);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(calls, [(true, ''), (false, '')]);
      expect(find.byType(AccountPasskeyPanel), findsNothing);
    },
  );

  group('occasion_catalogue', () {
    setUpAll(TimeHelper.initializeTimeZone);

    testWidgets(
      'nested catalogue preserves the occasion and separates price from the title',
      (tester) async {
        final storage = (await tester.runAsync(LocalAppStorageFixture.open))!;
        addTearDown(storage.dispose);
        final now = DateTime.now().toUtc();
        final supabase = (await tester.runAsync(
          () => RootSupabaseFixture.open((request) {
            final response = switch (request.url.pathSegments.last) {
              'get_public_occasions' => {
                'id': 7,
                'occasions': [
                  {
                    'id': 15,
                    'link': 'adventni-pout',
                    'title': 'Adventní duchovní obnova',
                    'start_time': now
                        .add(const Duration(days: 3))
                        .toIso8601String(),
                    'end_time': now
                        .add(const Duration(days: 9))
                        .toIso8601String(),
                    'features': [
                      {
                        'code': 'form',
                        'is_enabled': true,
                        'external_price': '5900 Kč + 170 €',
                      },
                    ],
                  },
                ],
              },
              'get_app_config_v219' => {
                'code': 200,
                'unit': {'id': 7},
              },
              final unexpected => throw StateError(
                'Unexpected fixture request: $unexpected',
              ),
            };
            return http.Response(
              jsonEncode(response),
              200,
              request: request,
              headers: {'content-type': 'application/json'},
            );
          }),
        ))!;
        addTearDown(supabase.dispose);
        final rights = RightsContextFixture(
          context: OccasionLinkModel(
            unit: UnitModel(id: 7),
            occasion: OccasionModel(
              id: 14,
              link: 'default',
              isOpen: true,
              isHidden: false,
              isPromoted: false,
            ),
          ),
        );
        addTearDown(rights.dispose);
        final router = RootStackRouter.build(
          routes: [
            NamedRouteDef(
              name: 'TestOccasionShell',
              path: '/:${AppRouter.linkFormatted}',
              builder: (_, _) => const AutoRouter(),
              children: [AutoRoute(page: UnitRoute.page, path: 'unit')],
            ),
          ],
        );
        addTearDown(router.dispose);
        await tester.pumpWidget(
          MaterialApp.router(
            builder: DependencyMaterialBridge.builder,
            routerConfig: router.config(
              deepLinkBuilder: (_) => const DeepLink.path('/default/unit'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byType(UnitPage),
          findsOneWidget,
          reason: '${router.stack}',
        );
        for (
          var i = 0;
          i < 10 && find.byType(OccasionCard).evaluate().isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump();
        }
        expect(
          supabase.requests.map((request) => request.url.pathSegments.last),
          ['get_public_occasions'],
        );
        expect(RightsService.currentOccasionId(), 14);
        final card = find.byType(OccasionCard);
        final title = find.text('Adventní duchovní obnova');
        final price = find.text('5900\u00a0Kč + 170\u00a0€');
        final arrow = find.descendant(
          of: card,
          matching: find.byIcon(Icons.arrow_forward),
        );
        expect(card, findsOneWidget);
        expect(
          tester.getTopLeft(price).dy,
          greaterThan(tester.getBottomLeft(title).dy),
        );
        expect(
          tester.getCenter(arrow).dx,
          greaterThan(tester.getCenter(price).dx),
        );
        expect(tester.takeException(), isNull);
      },
    );
  });
}
