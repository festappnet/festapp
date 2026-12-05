import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:fstapp/components/users/unit_user_model.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/data_services/rights_service.dart';
import '../../support/fixtures/root_supabase_fixture.dart';
import 'package:festapp_core/time.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:easy_localization/easy_localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/components/unit/unit_model.dart';
import 'package:fstapp/components/unit/unit_occasion_dashboard.dart';
import 'package:fstapp/components/unit/views/occasions_screen.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _Translations extends AssetLoader {
  const _Translations();
  @override
  Future<Map<String, dynamic>> load(String path, Locale locale) async =>
      jsonDecode(File('$path/${locale.languageCode}.json').readAsStringSync())
          as Map<String, dynamic>;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
      'landing is controlled only through card menus with one visible marker',
      (tester) async {
    tzdata.OccasionTimeContext.initializeTimeZones();
    tz.setLocalLocation(tz.getLocation('Europe/Prague'));
    SharedPreferences.setMockInitialValues({});
    await EasyLocalization.ensureInitialized();
    await initializeDateFormatting();
    int? selected = 1;
    final writes = <Map<String, dynamic>>[];
    await tester.runAsync(() => Supabase.initialize(
        url: 'https://fixture.invalid',
        anonKey: 'fixture',
        authOptions: const FlutterAuthClientOptions(
            autoRefreshToken: false,
            persistSession: false,
            detectSessionInUri: false),
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/set_unit_app_landing')) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            writes.add(body);
            expect(body['p_expected_occasion'], selected);
            selected = body['p_occasion'] as int?;
          }
          return http.Response(
              jsonEncode({
                'enabled': true,
                'can_manage': true,
                'occasion_id': selected,
                'occasion_title':
                    selected == null ? null : 'Slunovrat ${2025 + selected!}'
              }),
              200,
              request: request,
              headers: {'content-type': 'application/json'});
        })));
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => Supabase.instance.dispose());
    });
    final boundary = GlobalKey();
    await tester.pumpWidget(EasyLocalization(
        supportedLocales: const [Locale('cs')],
        startLocale: const Locale('cs'),
        path: 'assets/translations',
        assetLoader: const _Translations(),
        child: Builder(
            builder: (context) => MaterialApp(builder: DependencyMaterialBridge.builder,
                locale: context.locale,
                supportedLocales: context.supportedLocales,
                localizationsDelegates: [...context.localizationDelegates, ...GlobalMaterialLocalizations.delegates],
                theme: ThemeData(fontFamily: 'Roboto'),
                home: RepaintBoundary(
                    key: boundary,
                    child: OccasionsScreen(
                      unit: UnitModel(id: 999),
                      initialDashboard: UnitOccasionDashboard.fromJson({
                        'unit_id': 999,
                        'drafts': [],
                        'demo_catalog': {'items': []},
                        'app_landing': {
                          'enabled': true,
                          'can_manage': true,
                          'occasion_id': selected,
                          'occasion_title': 'Slunovrat 2026',
                        },
                        'occasions': [
                          for (final id in [1, 2, 3])
                            OccasionModel(
                                    id: id,
                                    title: 'Slunovrat ${2025 + id}',
                                    startTime: DateTime(2025 + id, 6, 18),
                                    endTime: DateTime(2025 + id, 6, 20),
                                    isOpen: id != 3,
                                    isHidden: false,
                                    isPromoted: false)
                                .toJson()
                        ],
                      }),
                    ))))));
    await tester.pumpAndSettle();
    expect(find.text('Aplikace se otevře akcí: Slunovrat 2026'), findsNothing);
    expect(find.byIcon(Icons.home), findsOneWidget);
    Finder menuFor(int id) => find.descendant(
        of: find.byKey(ValueKey<int>(id)),
        matching: find.byIcon(Icons.more_vert));
    await tester.tap(menuFor(3));
    await tester.pumpAndSettle();
    final setLanding = find.text('Nastavit jako výchozí akci aplikace');
    expect(setLanding, findsOneWidget);
    expect(find.text('V nastavení události zapněte volbu „Veřejné“.'),
        findsOneWidget);
    await tester.tap(setLanding);
    await tester.pumpAndSettle();
    expect(writes, isEmpty);
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    await tester.tap(menuFor(2));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nastavit jako výchozí akci aplikace'));
    await tester.pumpAndSettle();
    expect(selected, 2);
    expect(find.text('Aplikace se otevře akcí: Slunovrat 2027'), findsNothing);
    expect(find.byIcon(Icons.home), findsOneWidget);
    if (const bool.fromEnvironment('LANDING_PREVIEW')) {
      await tester.runAsync(() async {
        final image = await (boundary.currentContext!.findRenderObject()
                as RenderRepaintBoundary)
            .toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('/tmp/app-landing-preview.png')
            .writeAsBytes(data!.buffer.asUint8List());
        image.dispose();
      });
    }
    expect(find.text('Odebrat jako výchozí akci aplikace'), findsNothing);
    await tester.tap(menuFor(2));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Odebrat jako výchozí akci aplikace'));
    await tester.pumpAndSettle();
    expect(selected, isNull);
    expect(find.byIcon(Icons.home), findsNothing);
    expect(find.text('Aplikace se otevře přehledem karet akcí.'), findsNothing);
    expect(writes.length, 2);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
      'unit role labels never substitute for creation capabilities and revocation hides controls',
      (tester) async {
    tzdata.OccasionTimeContext.initializeTimeZones();
    tz.setLocalLocation(tz.getLocation('Europe/Prague'));
    SharedPreferences.setMockInitialValues({});
    await EasyLocalization.ensureInitialized();
    await initializeDateFormatting();
    var draftReads = 0;
    const expectedDraftReads = AppConfig.occasionSetupEnabled ? 1 : 0;
    final backend =
        await tester.runAsync(() => RootSupabaseFixture.open((request) async {
              if (request.url.path.endsWith('/get_occasion_setup_drafts')) {
                draftReads++;
                return http.Response('[]', 200,
                    request: request,
                    headers: {'content-type': 'application/json'});
              }
              return http.Response(
                  jsonEncode(
                      {'enabled': false, 'can_manage': false, 'items': []}),
                  200,
                  request: request,
                  headers: {'content-type': 'application/json'});
            }));
    final previous = RightsService.occasionLinkModel;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      RightsService.occasionLinkModelNotifier.value = previous;
      await tester.runAsync(() => backend!.dispose());
    });
    final unit = UnitModel(
        id: 999, unitUser: UnitUserModel(isEditor: true, isManager: true));
    RightsService.occasionLinkModelNotifier.value =
        OccasionLinkModel(unit: unit);
    await tester.pumpWidget(EasyLocalization(
        supportedLocales: const [Locale('cs')],
        startLocale: const Locale('cs'),
        path: 'assets/translations',
        assetLoader: const _Translations(),
        child: Builder(
            builder: (context) => MaterialApp(builder: DependencyMaterialBridge.builder,
                locale: context.locale,
                supportedLocales: context.supportedLocales,
                localizationsDelegates: [...context.localizationDelegates, ...GlobalMaterialLocalizations.delegates],
                home:
                    OccasionsScreen(unit: unit, initialOccasions: const [])))));
    await tester.pumpAndSettle();
    expect(draftReads, 0);
    expect(find.byKey(const ValueKey('add-button')), findsNothing);
    RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
        unit: unit,
        capabilities: {AuthorizationCapabilities.occasionsCreate: true});
    await tester.pumpAndSettle();
    expect(draftReads, expectedDraftReads);
    expect(find.byKey(const ValueKey('add-button')), findsOneWidget);
    RightsService.invalidateCapabilities();
    await tester.pumpAndSettle();
    expect(draftReads, expectedDraftReads);
    expect(find.byKey(const ValueKey('add-button')), findsNothing);
    RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
        unit: UnitModel(id: 1000),
        capabilities: {AuthorizationCapabilities.occasionsCreate: true});
    await tester.pumpAndSettle();
    expect(draftReads, expectedDraftReads,
        reason: 'a foreign unit projection cannot admit this screen');
    expect(find.byKey(const ValueKey('add-button')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
