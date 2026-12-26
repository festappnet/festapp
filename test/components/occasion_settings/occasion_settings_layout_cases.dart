import 'dart:convert';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/_shared/editor_action_bar.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/occasion_settings/occasion_settings_strings.dart';
import 'package:fstapp/components/features/deposit_feature.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/components/features/form_feature.dart';
import 'package:fstapp/components/features/services_feature.dart';
import 'package:fstapp/components/inventory/models/inventory_pool_model.dart';
import 'package:fstapp/components/inventory/models/inventory_pools_list_bundle.dart';
import 'package:fstapp/components/inventory/views/inventory_strings.dart';
import 'package:fstapp/components/navigation/navigation_paths.dart';
import 'package:fstapp/components/single_data_grid/admin_page_helper.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/components/features/ticket_feature.dart';
import 'package:fstapp/components/html/rich_html_editor.dart';
import 'package:fstapp/components/html/editable_html_field.dart';
import 'package:fstapp/components/occasion_settings/occasion_settings_layout.dart';
import 'package:fstapp/components/ticket_layout/views/ticket_settings.dart';
import 'package:fstapp/components/navigation/root_route_navigation.dart';
import 'package:fstapp/components/ticket_layout/ticket_layout_strings.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';

import '../../support/fixtures/occasion_settings_fixture.dart';
import '../../support/fixtures/rights_context_fixture.dart';
import '../../support/fixtures/widget_environment_fixture.dart';

void main() {
  WidgetEnvironmentFixture.register();
  late WidgetEnvironmentFixture environment;
  setUpAll(() async {
    environment = WidgetEnvironmentFixture(
      locale: const Locale('cs'),
      translations: jsonDecode(
        File('assets/translations/cs.json').readAsStringSync(),
      ),
    );
    await TimeHelper.initializeTimeZone();
  });

  testWidgetsWithEnvironment(
    () => environment,
    'ticket settings shortcut opens existing modal and can be used repeatedly',
    (tester) async {
      final rights = RightsContextFixture();
      addTearDown(rights.dispose);
      final fixture = OccasionSettingsFixture();
      fixture.installRights();
      final router = OccasionSettingsFixtureRouter(fixture);
      addTearDown(router.dispose);
      const target = '/ples-u-lipy/settings?feature=ticket';
      await environment.pumpWidget(
        tester,
        MaterialApp.router(
          builder: DependencyMaterialBridge.builder,
          routerConfig: router.config(
            deepLinkBuilder: (_) => DeepLink.path(target),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AppDialog), findsOneWidget);
      expect(find.byType(TicketSettings), findsOneWidget);
      expect(router.urlState.uri.toString(), target);
      final edit = find.widgetWithText(FilledButton, TicketLayoutStrings.edit);
      expect(tester.widget<FilledButton>(edit).onPressed, isNotNull);
      tester.widget<AppDialog>(find.byType(AppDialog)).onClose!();
      await tester.pumpAndSettle();
      expect(find.byType(AppDialog), findsNothing);
      expect(router.urlState.uri.toString(), '/ples-u-lipy/settings');
      await router.navigate(rootRouteForPath(router, target));
      await tester.pumpAndSettle();
      expect(find.byType(AppDialog), findsOneWidget);
      expect(find.byType(TicketSettings), findsOneWidget);
      expect(fixture.saves, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'ticket shortcut reopens its modal across retained tab navigation',
    (tester) async {
      final rights = RightsContextFixture();
      addTearDown(rights.dispose);
      final fixture = OccasionSettingsFixture()..installRights();
      final router = OccasionSettingsFixtureRouter(fixture, tabbed: true);
      addTearDown(router.dispose);
      await environment.pumpWidget(tester, MaterialApp.router(
        builder: DependencyMaterialBridge.builder,
        routerConfig: router.config(deepLinkBuilder: (_) => DeepLink.path('/ples-u-lipy/reservations/tickets')),
      ));
      await tester.pumpAndSettle();
      for (var attempt = 0; attempt < 3; attempt++) {
        await tester.tap(find.text('Nastavení vstupenek'));
        await tester.pumpAndSettle();
        expect(find.byType(AppDialog), findsOneWidget, reason: 'Open attempt $attempt');
        expect(find.byType(TicketSettings), findsOneWidget);
        expect(
          router.urlState.uri.toString(),
          '/ples-u-lipy/reservations/settings?feature=ticket',
        );
        tester.widget<AppDialog>(find.byType(AppDialog)).onClose!();
        await tester.pumpAndSettle();
        expect(find.byType(AppDialog), findsNothing);
        expect(router.urlState.uri.toString(), '/ples-u-lipy/reservations/settings');
        await tester.tap(find.text('Vstupenky'));
        await tester.pumpAndSettle();
        expect(router.urlState.uri.toString(), '/ples-u-lipy/reservations/tickets');
      }
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'feature dialog saves toggle and capacity mode together, preserving event drafts',
    (tester) async {
      final rights = RightsContextFixture();
      addTearDown(rights.dispose);
      final fixture = OccasionSettingsFixture()
        ..installRights(canReadOrders: true);
      final router = OccasionSettingsFixtureRouter(fixture);
      addTearDown(router.dispose);
      const target = '/ples-u-lipy/settings';
      await environment.pumpWidget(
        tester,
        MaterialApp.router(
          builder: DependencyMaterialBridge.builder,
          routerConfig: router.config(
            deepLinkBuilder: (_) => DeepLink.path(target),
          ),
        ),
      );
      await tester.pumpAndSettle();
      EditorActionBar actionBar() =>
          tester.widget<EditorActionBar>(find.byType(EditorActionBar));
      Future<void> open(String code) async {
        await router.navigate(
          rootRouteForPath(router, '$target?feature=$code'),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AppDialog), findsOneWidget);
      }

      Future<void> close() async {
        tester.widget<AppDialog>(find.byType(AppDialog)).onClose!();
        await tester.pumpAndSettle();
      }

      await open('map');
      await close();
      expect(actionBar().hasChanges, isFalse);
      await tester.enterText(
        find.widgetWithText(TextFormField, OccasionSettingsStrings.title),
        'Rozepsaný název akce',
      );
      await tester.pumpAndSettle();
      expect(actionBar().hasChanges, isTrue);
      await open(FeatureConstants.services);
      final dialog = find.byType(AppDialog);
      final toggle = find.descendant(
        of: dialog,
        matching: find.byType(SwitchListTile),
      );
      final save = find.descendant(
        of: dialog,
        matching: find.widgetWithText(FilledButton, CommonStrings.save),
      );
      tester.widget<SwitchListTile>(toggle).onChanged!(true);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
      final capacityMode = tester.widget<RadioListTile<String>>(
        find.widgetWithText(
          RadioListTile<String>,
          InventoryStrings.featureModeCapacityGroups,
        ),
      );
      capacityMode.onChanged!(FeatureConstants.servicesModeCapacityGroups);
      await tester.pumpAndSettle();
      expect(fixture.toggles, isEmpty);

      fixture.failToggle = true;
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(dialog, findsOneWidget);
      expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
      expect(fixture.saved.features.whereType<ServicesFeature>(), isEmpty);

      fixture.failToggle = false;
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(fixture.toggles, hasLength(2));
      expect(fixture.toggles.last, {
        'code': 'services',
        'is_enabled': true,
        'services_mode': 'capacity_groups',
        'room_rules_enabled': false,
      });
      expect(
        fixture.saved.features
            .whereType<ServicesFeature>()
            .single
            .isCapacityGroupsMode,
        isTrue,
      );
      expect(fixture.saved.title, 'Společenský ples U Lípy');
      expect(actionBar().hasChanges, isTrue);
      expect(fixture.saves, 0);
      await actionBar().onSave();
      await tester.pumpAndSettle();
      expect(fixture.featureChanges, isEmpty);
      expect(fixture.saved.title, 'Rozepsaný název akce');
      expect(actionBar().hasChanges, isFalse);

      fixture.installRights(canReadOrders: true);
      final tabs = AdministrationTabs.administration.map((tab) => tab.slug);
      expect(tabs, contains(NavigationPaths.inventoryPools));
      expect(tabs, isNot(contains(NavigationPaths.services)));
      final appRouter = AppRouter();
      addTearDown(appRouter.dispose);
      final matches = appRouter.matcher.match(
        '/ples-u-lipy/admin/inventory-pools/42/occupancy',
        includePrefixMatches: false,
      )!;
      var route = matches.last;
      while (route.children?.isNotEmpty ?? false) {
        route = route.children!.last;
      }
      expect(route.name, 'InventoryPoolOccupancyRoute');

      final pools = InventoryPoolsListBundle(
        occasion: fixture.saved,
        pools: [
          InventoryPoolModel(type: InventoryPoolType.accommodation),
          InventoryPoolModel(type: InventoryPoolType.food),
          InventoryPoolModel(type: InventoryPoolType.other),
        ],
        contextStocks: [],
      );
      expect(pools.pools.map((pool) => pool.type), InventoryPoolType.values);
      expect(
        AdministrationTabs.reservations.map((tab) => tab.slug),
        contains(NavigationPaths.inventoryPools),
      );

      fixture.saved.features.whereType<ServicesFeature>().single.mode =
          FeatureConstants.servicesModeStay;
      fixture.installRights(canReadOrders: true);
      expect(
        AdministrationTabs.administration.map((tab) => tab.slug),
        contains(NavigationPaths.services),
      );
      for (final section in [
        AdministrationTabs.administration,
        AdministrationTabs.reservations,
      ]) {
        expect(
          section.map((tab) => tab.slug),
          isNot(contains(NavigationPaths.inventoryPools)),
        );
      }
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'every available event feature has a save action inside its settings dialog',
    (tester) async {
      final rights = RightsContextFixture();
      addTearDown(rights.dispose);
      final fixture = OccasionSettingsFixture()..installRights();
      final router = OccasionSettingsFixtureRouter(fixture);
      addTearDown(router.dispose);
      const target = '/ples-u-lipy/settings';
      await environment.pumpWidget(
        tester,
        MaterialApp.router(
          builder: DependencyMaterialBridge.builder,
          routerConfig: router.config(
            deepLinkBuilder: (_) => DeepLink.path(target),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final availableFeatures = FeatureService.getDefaultFeatures().where(
        (feature) =>
            AppConfig.isAppSupported ||
            !FeatureService.appSupportedFeatures.contains(feature.code),
      );
      final dialog = find.byKey(const ValueKey('occasion-feature-dialog'));
      final save = find.descendant(
        of: dialog,
        matching: find.widgetWithText(FilledButton, CommonStrings.save),
      );
      for (final feature in availableFeatures) {
        await router.navigate(
          rootRouteForPath(router, '$target?feature=${feature.code}'),
        );
        await tester.pumpAndSettle();
        expect(save, findsOneWidget, reason: feature.code);
        expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
        if (feature.code == FeatureConstants.globalSearch) {
          final toggle = find.descendant(
            of: dialog,
            matching: find.byType(SwitchListTile),
          );
          tester.widget<SwitchListTile>(toggle).onChanged!(true);
          await tester.pumpAndSettle();
          await tester.tap(save);
        } else {
          tester.widget<AppDialog>(dialog).onClose!();
        }
        await tester.pumpAndSettle();
        expect(dialog, findsNothing, reason: feature.code);
      }
      expect(fixture.saves, 0);
      if (AppConfig.isAppSupported) {
        expect(fixture.toggles, [
          {'code': FeatureConstants.globalSearch, 'is_enabled': true},
        ]);
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'real page public save validates hidden enabled editor then writes exactly once',
    (tester) async {
      final rights = RightsContextFixture();
      addTearDown(rights.dispose);
      final fixture = OccasionSettingsFixture();
      fixture.saved.features.add(
        DepositFeature(
          code: FeatureConstants.deposit,
          isEnabled: true,
          depositDeadlineDays: -1,
        ),
      );
      fixture.installRights();
      final router = OccasionSettingsFixtureRouter(fixture);
      addTearDown(router.dispose);
      await environment.pumpWidget(
        tester,
        MaterialApp.router(
          builder: DependencyMaterialBridge.builder,
          routerConfig: router.config(
            deepLinkBuilder: (_) => DeepLink.path('/ples-u-lipy/settings'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester
          .widget<EditorActionBar>(find.byType(EditorActionBar))
          .onSave();
      await tester.pumpAndSettle();
      expect(fixture.saves, 0);
      final invalid = find.byWidgetPredicate(
        (w) => w is TextFormField && w.controller?.text == '-1',
      );
      expect(invalid, findsOneWidget);
      await tester.enterText(invalid, '7');
      await tester.pumpAndSettle();
      expect(
        tester.widget<EditorActionBar>(find.byType(EditorActionBar)).hasChanges,
        isTrue,
      );
      await tester
          .widget<EditorActionBar>(find.byType(EditorActionBar))
          .onSave();
      await tester.pumpAndSettle();
      expect(fixture.saves, 1);
      expect(fixture.refreshes, 1);
      expect(fixture.featureChanges, [
        {'code': FeatureConstants.deposit, 'deposit_deadline_days': 7},
      ]);
      expect(
        fixture.saved.features
            .where((feature) => feature.isEnabled)
            .map((feature) => feature.code),
        unorderedEquals([
          FeatureConstants.form,
          FeatureConstants.ticket,
          FeatureConstants.deposit,
        ]),
      );
      expect(
        fixture.saved.features
            .whereType<DepositFeature>()
            .first
            .depositDeadlineDays,
        7,
      );
      expect(fixture.ticketSaves, 0);
      final ticket = tester.widget<TicketSettings>(
        find.byType(TicketSettings, skipOffstage: false),
      );
      await ticket.onSave!(TicketFeature.fromJson(ticket.feature.toJson()));
      expect(fixture.ticketSaves, 1);
      expect(fixture.saves, 1);
      final editedField = find.byWidgetPredicate(
        (w) => w is TextFormField && w.controller?.text == '7',
      );
      final beforeDiscard = tester.state(editedField);
      await tester.enterText(editedField, '12');
      await tester.pumpAndSettle();
      await tester
          .widget<EditorActionBar>(find.byType(EditorActionBar))
          .onDiscard();
      await tester.pumpAndSettle();
      final restored = find.descendant(
        of: find.byKey(
          const ValueKey('feature-host-deposit'),
          skipOffstage: false,
        ),
        matching: find.byWidgetPredicate(
          (w) => w is TextFormField && w.controller?.text == '7',
          skipOffstage: false,
        ),
        skipOffstage: false,
      );
      expect(restored, findsOneWidget);
      expect(tester.state(restored), isNot(same(beforeDiscard)));
      expect(
        tester.widget<EditorActionBar>(find.byType(EditorActionBar)).hasChanges,
        isFalse,
      );
      final error = tester.takeException();
      expect(error, isNull, reason: error is Error ? error.stackTrace.toString() : null);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'details stay compact and active HTML draft survives desktop mobile resize and save',
    (tester) async {
      tester.view.physicalSize = const Size(1300, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final rights = RightsContextFixture();
      addTearDown(rights.dispose);
      final fixture = OccasionSettingsFixture();
      fixture.saved.features.whereType<FormFeature>().first
        ..formUseExternal = false
        ..formExternalPrice = '4500 Kč + 170 €';
      fixture.installRights();
      final router = OccasionSettingsFixtureRouter(fixture);
      addTearDown(router.dispose);
      await environment.pumpWidget(
        tester,
        MaterialApp.router(
          builder: DependencyMaterialBridge.builder,
          routerConfig: router.config(
            deepLinkBuilder: (_) => DeepLink.path('/ples-u-lipy/settings'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final title = find.byWidgetPredicate(
        (w) => w is TextFormField && w.initialValue == fixture.saved.title,
      );
      expect(tester.getSize(title).width, lessThanOrEqualTo(720));
      final layout = tester
          .widget<OccasionSettingsLayout>(find.byType(OccasionSettingsLayout))
          .controller;
      layout.reveal(OccasionSettingsChapter.appearance);
      await tester.pumpAndSettle();
      final priceLabel = find.widgetWithText(
        TextFormField,
        'Cena na kartě akce',
      );
      expect(priceLabel, findsOneWidget);
      final previewHeading = find.text('Náhled akce');
      final hideSwitch = find.widgetWithText(SwitchListTile, 'Skrýt');
      void expectOrder() {
        expect(
          tester.getTopLeft(priceLabel).dy,
          greaterThan(tester.getBottomLeft(previewHeading).dy),
        );
        expect(
          tester.getTopLeft(hideSwitch).dy,
          greaterThan(tester.getBottomLeft(priceLabel).dy),
        );
      }

      expectOrder();
      expect(
        tester.widget<TextFormField>(priceLabel).initialValue,
        '4500 Kč + 170 €',
      );
      await tester.ensureVisible(priceLabel);
      await tester.enterText(priceLabel, '4900 Kč + 120 €');
      await tester.pumpAndSettle();
      expect(
        tester.widget<EditorActionBar>(find.byType(EditorActionBar)).hasChanges,
        isTrue,
      );
      await tester
          .widget<EditorActionBar>(find.byType(EditorActionBar))
          .onSave();
      await tester.pumpAndSettle();
      expect(fixture.saves, 1);
      expect(fixture.featureChanges, [
        {'code': FeatureConstants.form, 'external_price': '4900 Kč + 120 €'},
      ]);
      await tester.ensureVisible(priceLabel);
      await tester.enterText(priceLabel, '');
      await tester.pumpAndSettle();
      await tester
          .widget<EditorActionBar>(find.byType(EditorActionBar))
          .onSave();
      await tester.pumpAndSettle();
      expect(fixture.saves, 2);
      expect(fixture.featureChanges, [
        {
          'code': FeatureConstants.form,
          'clear_fields': ['external_price'],
        },
      ]);
      expect(
        fixture.saved.features.whereType<FormFeature>().first.formExternalPrice,
        isNull,
      );
      final htmlField = find.byType(EditableHtmlField);
      final edit = find.descendant(
        of: htmlField,
        matching: find.byIcon(Icons.edit),
      );
      await tester.ensureVisible(edit);
      await tester.tap(edit);
      await tester.pumpAndSettle();
      final controller = tester
          .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
          .controller;
      controller.appendHtml('<p>Rozepsaná pozvánka na ples.</p>');
      await tester.pumpAndSettle();
      for (final width in [390.0, 820.0, 1300.0]) {
        tester.view.physicalSize = Size(width, 1000);
        await tester.pumpAndSettle();
        expectOrder();
        final current = tester.widget<RichHtmlEditor>(
          find.byType(RichHtmlEditor),
        );
        expect(current.controller, same(controller));
        expect(
          current.controller.html,
          contains('Rozepsaná pozvánka na ples.'),
        );
      }
      await tester
          .widget<EditorActionBar>(find.byType(EditorActionBar))
          .onSave();
      await tester.pumpAndSettle();
      expect(fixture.saves, 3);
      expect(
        fixture.saved.description,
        contains('Rozepsaná pozvánka na ples.'),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'mobile chapters preserve field identity and large text keeps actions reachable',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = OccasionSettingsLayoutController();
      addTearDown(controller.dispose);
      final fieldController = TextEditingController(text: 'Ples');
      addTearDown(fieldController.dispose);
      await environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: MediaQuery(
              data: const MediaQueryData(
                size: Size(390, 844),
                textScaler: TextScaler.linear(1.6),
              ),
              child: Column(
                children: [
                  Expanded(
                    child: OccasionSettingsLayout(
                      controller: controller,
                      details: TextField(controller: fieldController),
                      appearance: const Text('Obrázek a popis'),
                      features: const Text('Funkce akce'),
                      advanced: const Text('Pokročilé údaje'),
                    ),
                  ),
                  EditorActionBar(
                    hasChanges: true,
                    onSave: () async {},
                    onDiscard: () async {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final original = tester.state(find.byType(TextField));
      await tester.enterText(find.byType(TextField), 'Rozepsaný ples');
      controller.toggle(OccasionSettingsChapter.details);
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      controller.toggle(OccasionSettingsChapter.details);
      await tester.pumpAndSettle();
      expect(tester.state(find.byType(TextField)), same(original));
      expect(fieldController.text, 'Rozepsaný ples');
      final bar = tester.getRect(find.byType(EditorActionBar));
      expect(bar.bottom, lessThanOrEqualTo(844));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgetsWithEnvironment(
    () => environment,
    'chapter reveal never moves enclosing horizontal PageView during animation',
    (tester) async {
      final page = PageController();
      final layout = OccasionSettingsLayoutController();
      addTearDown(page.dispose);
      addTearDown(layout.dispose);
      await environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: PageView(
              controller: page,
              children: [
                OccasionSettingsLayout(
                  controller: layout,
                  details: const SizedBox(height: 1000),
                  appearance: const SizedBox(height: 1000),
                  features: const SizedBox(height: 1000),
                  advanced: const Text('Odkaz akce'),
                ),
                const Text('Jiná karta'),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      layout.reveal(OccasionSettingsChapter.advanced);
      for (var frame = 0; frame < 20; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(page.offset, 0);
      }
      expect(layout.scrollController.offset, greaterThan(0));
      expect(tester.takeException(), isNull);
    },
  );
}
