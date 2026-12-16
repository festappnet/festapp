import 'package:fstapp/components/features/feature.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/services/utilities_all.dart';
import 'package:fstapp/components/eshop/payment_operation_strings.dart';
import 'package:venue_seat_picker/venue_seat_picker.dart';
import 'package:fstapp/components/eshop/order_symbol_cell.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:flutter/material.dart' as sdk;
import 'package:fstapp/components/notification_center/notification_center_bell.dart';
import 'package:fstapp/app_router.gr.dart';
import 'package:fstapp/components/navigation/routed_tab_scaffold.dart';

import 'dart:async';

import '../../support/navigation_fixture.dart';
import '../../support/fixtures/client_command_response_fixture.dart';
import '../../support/fixtures/local_storage_fixture.dart';

import 'package:fstapp/components/navigation/root_route_navigation.dart';
import 'package:fstapp/components/notification_center/notification_center_controller.dart';
import 'package:fstapp/components/notification_center/notification_center_panel.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/components/eshop/views/order_email_repair_dialog.dart';

import 'dart:convert';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/time.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/components/eshop/views/orders_content.dart';
import 'package:fstapp/components/eshop/views/order_detail_view.dart';
import 'package:fstapp/components/eshop/views/order_payment_summary.dart';
import 'package:fstapp/components/eshop/views/transactions_dialog.dart';
import 'package:fstapp/components/eshop/eshop_column_ids.dart';
import 'package:fstapp/components/eshop/models/order_model.dart';
import 'package:fstapp/components/single_data_grid/single_table_data_grid.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// Supabase's storage fixture uses its shared_preferences dependency.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _Router extends RootStackRouter {
  _Router({this.outsideFocus});
  final FocusNode? outsideFocus;
  @override
  List<AutoRoute> get routes => [
    AutoRoute(
      path: '/:${AppRouter.linkFormatted}/reservations/blueprint',
      page: PageInfo(
        'BlueprintFixture',
        builder: (_) => const Text('Blueprint fixture'),
      ),
    ),
    AutoRoute(
      path: '/:${AppRouter.linkFormatted}',
      page: PageInfo(
        'OrdersFixture',
        builder: (_) => Scaffold(
          appBar: outsideFocus == null
              ? null
              : AppBar(
                  title: Focus(
                    focusNode: outsideFocus,
                    onKeyEvent: (_, event) =>
                        event.logicalKey == LogicalKeyboardKey.escape
                        ? KeyEventResult.handled
                        : KeyEventResult.ignored,
                    child: const Text('Outside detail control'),
                  ),
                ),
          body: const OrdersContent(),
        ),
      ),
    ),
  ];
}

class _ProductionShapeRouter extends RootStackRouter {
  _ProductionShapeRouter({this.showBell = false, this.outsideFocus});
  final FocusNode? outsideFocus;
  final bool showBell;
  AutoRoute fixture(AutoRoute route) {
    if (route is RedirectRoute) return route;
    Widget build(BuildContext context) {
      switch (route.name) {
        case 'ReservationsRoute':
          return Scaffold(
            appBar: showBell || outsideFocus != null
                ? AppBar(
                    actions: showBell ? const [NotificationCenterBell()] : null,
                    title: outsideFocus == null
                        ? null
                        : Focus(
                            focusNode: outsideFocus,
                            onKeyEvent: (_, event) =>
                                event.logicalKey == LogicalKeyboardKey.escape
                                ? KeyEventResult.handled
                                : KeyEventResult.ignored,
                            child: const Text('Outside detail control'),
                          ),
                  )
                : null,
            body: const AutoRouter(),
          );
        case 'ReservationsTabsRoute':
          return const RoutedTabScaffold(
            tabs: [
              RoutedTabDefinition(
                slug: 'orders',
                route: OrdersNavigationRoute(),
                label: 'Orders',
                icon: Icons.list,
              ),
            ],
          );
        case 'OrdersNavigationRoute':
          return const AutoRouter();
        case 'OrdersTabsRoute':
          return const RoutedTabScaffold(
            tabs: [
              RoutedTabDefinition(
                slug: 'current',
                route: OrdersCurrentRoute(),
                label: 'Current',
                icon: Icons.list,
              ),
              RoutedTabDefinition(
                slug: 'history',
                route: OrdersHistoryRoute(),
                label: 'History',
                icon: Icons.history,
              ),
            ],
          );
        case 'OrdersCurrentRoute':
          return const OrdersContent();
        default:
          return Text(route.name);
      }
    }

    return route.copyWith(
      guards: [],
      page: PageInfo(route.name, builder: (_) => Builder(builder: build)),
      children: route.children?.map(fixture).toList(),
    );
  }

  @override
  List<AutoRoute> get routes => [
    AutoRoute(
      path: '/unit/:id/edit',
      page: PageInfo(
        'UnitFixture',
        builder: (_) => Scaffold(
          appBar: showBell
              ? AppBar(actions: const [NotificationCenterBell()])
              : null,
          body: const Text('Unit'),
        ),
      ),
    ),
    ...AppRouter().routes
        .where((route) => route.name == 'ReservationsRoute')
        .map(fixture),
  ];
}

class _Translations extends AssetLoader {
  @override
  Future<Map<String, dynamic>> load(String path, Locale locale) async =>
      jsonDecode(File('assets/translations/cs.json').readAsStringSync())
          as Map<String, dynamic>;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  registerLocalStorageFixture();
  var fail = false;
  var includeOrder = false;
  Completer<void>? orderDeleted;
  var repairReads = 0;
  var historyAfterWaitlist = false;
  var groupSelection = false;
  var bellEntry = false;
  var incidentEntry = false;
  var detailNavigation = false;
  var overduePayment = false;
  var waitlistPayment = false;
  var refundedPayment = false;
  var bankDetails = false;
  var planPreview = false;
  var planRevision = 3;
  Completer<void>? firstPlanGate;
  final planRequests = <Map<String, dynamic>>[];
  var fullPlanDownloads = 0;
  final planDocument = VenueLayoutDocument.empty().copyWith(
    nodes: [
      LayoutNode(
        id: '00000000-0000-4000-8000-000000000001',
        kind: 'seat',
        width: 20,
        height: 20,
      ),
    ],
  );
  Map<String, dynamic>? groupRequest;
  setUp(() {
    final previous = RightsService.occasionLinkModelNotifier.value;
    RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
      occasion: OccasionModel(
        id: 1,
        unit: 1,
        link: 'empty',
        isOpen: true,
        isHidden: false,
        isPromoted: false,
      ),
    );
    addTearDown(() => RightsService.occasionLinkModelNotifier.value = previous);
  });
  setUpAll(() async {
    // Register this shared font before widget fake-async zones and only once.
    final loader = FontLoader('NotificationPreviewFont')
      ..addFont(
        Future.value(
          ByteData.sublistView(
            File('test/fixtures/ticket_fonts/Roboto.ttf').readAsBytesSync(),
          ),
        ),
      );
    await loader.load();
    SharedPreferences.setMockInitialValues({});
    await EasyLocalization.ensureInitialized();
    await Supabase.initialize(
      url: 'https://fixture.invalid',
      publishableKey: 'fixture',
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        localStorage: EmptyLocalStorage(),
      ),
      httpClient: MockClient((request) async {
        final isOrders = request.url.path.endsWith('/get_orders_tab_data');
        if (orderDeleted != null) {
          final command = request.url.pathSegments.last;
          if (command == 'get_order_deletion_context_v1') {
            return http.Response(
              '{"hasFakturoid":false}',
              200,
              request: request,
              headers: {'content-type': 'application/json'},
            );
          }
          if (command == 'delete_order_client_sync_v1') {
            final body = jsonDecode(request.body);
            expect(body['p_order'], 4);
            includeOrder = false;
            orderDeleted!.complete();
            return http.Response(
              jsonEncode(commandResponseFixture(body['p_command_id'])),
              200,
              request: request,
              headers: {'content-type': 'application/json'},
            );
          }
        }
        if (bellEntry &&
            (request.url.path.endsWith(
                  '/get_notification_center_prepared_badge',
                ) ||
                request.url.path.endsWith('/get_notification_center_view'))) {
          final overview = request.url.path.endsWith(
            '/get_notification_center_view',
          );
          return http.Response(
            jsonEncode({
              'enabled': true,
              'viewSupported': true,
              'state': 'ready',
              'feedSupported': true,
              'timelineSupported': true,
              'dailySupported': true,
              'unread': true,
              'lastSequence': 7,
              'readThrough': 0,
              if (overview) ...{
                'viewToken': '00000000-0000-4000-8000-000000000007',
                'acknowledged': true,
                'snapshot': 7,
                'snapshotAt': DateTime.now().toUtc().toIso8601String(),
                'previousReadThrough': 0,
                'items': [
                  {
                    'id': 'occasion-kind:1:order_created',
                    'kind': incidentEntry ? 'email_problem' : 'order_created',
                    'occasionId': 1,
                    'occasionTitle': 'Ples',
                    'occasionLink': 'empty',
                    'sequence': 7,
                    'occurredAt': DateTime.now().toUtc().toIso8601String(),
                    'data': {
                      if (!incidentEntry) 'activityCount': 6,
                      if (incidentEntry) ...{
                        'orderId': 4,
                        'messageId': 'problem',
                      },
                      if (!incidentEntry) 'relatedOrders': true,
                      if (!incidentEntry) 'placeCount': 6,
                      if (!incidentEntry)
                        'previewContacts': [
                          {'name': 'Jan', 'surname': 'Novák'},
                        ],
                    },
                  },
                ],
                'occasions': [],
              },
            }),
            200,
            request: request,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (isOrders && groupSelection)
          groupRequest = jsonDecode(request.body) as Map<String, dynamic>;
        if (request.url.path.endsWith('/get_order_history')) {
          repairReads++;
          if (historyAfterWaitlist) {
            final order = {
              'id': 4,
              'order_sequence': 4,
              'occasion': 1,
              'order_symbol': 'ORDER4',
              'state': 'ordered',
              'price': 1350,
              'currency_code': 'CZK',
              'updated_at': '2026-11-10T12:00:01Z',
              'data': <String, dynamic>{},
            };
            return http.Response(
              jsonEncode({
                'code': 200,
                'data': {
                  'order': order,
                  'history': [
                    {
                      'id': 7,
                      'order': 4,
                      'created_at': '2026-11-10T12:00:00Z',
                      'state': 'ordered',
                      'price': null,
                      'currency_code': 'CZK',
                      'data': {'action': 'waitlist_accept'},
                    },
                    {
                      ...order,
                      'id': 8,
                      'order': 4,
                      'created_at': order['updated_at'],
                    },
                  ],
                  'users': [],
                },
              }),
              200,
              request: request,
              headers: {'content-type': 'application/json'},
            );
          }
        }
        if (fail && isOrders) {
          return http.Response(
            jsonEncode({'message': 'Unavailable', 'code': 'XX000'}),
            500,
            request: request,
            headers: {'content-type': 'application/json'},
          );
        }
        if (request.url.path.endsWith('/get_transactions_for_order')) {
          return http.Response(
            jsonEncode({
              'order_state': waitlistPayment ? 'waitlisted' : 'ordered',
              if (!waitlistPayment) 'payment_info': {
                'id': 7,
                'variable_symbol': 270104,
                'amount': 1350,
                'paid': refundedPayment ? 1200 : 0,
                'returned': refundedPayment ? 1200 : 0,
                'net': 0,
                'currency_code': 'CZK',
              },
              'transactions': [],
            }),
            200,
            request: request,
            headers: {'content-type': 'application/json'},
          );
        }
        if (planPreview &&
            request.url.path.endsWith('/get_order_blueprint_view')) {
          final args = Map<String, dynamic>.from(jsonDecode(request.body));
          planRequests.add(args);
          if (args['p_order'] == 4 && firstPlanGate != null)
            await firstPlanGate!.future;
          final full = args['p_known_layout_revision'] != planRevision;
          if (full) fullPlanDownloads++;
          return http.Response(
            jsonEncode({
              'code': 200,
              'data': {
                'id': 81,
                'occasion': 1,
                'title': 'Hall',
                'layout_revision': planRevision,
                'placementFingerprint': 'fixture-${args['p_order']}',
                'seatStates': [
                  {
                    'nodeId': planDocument.nodes.single.id,
                    'title': 'Seat',
                    'state': args['p_order'] == 5 ? 'used' : 'ordered',
                    'blocked': false,
                    'hasProduct': true,
                  },
                ],
                if (full) 'layout': planDocument.toJson(),
                if (full) 'resources': {},
              },
            }),
            200,
            request: request,
            headers: {'content-type': 'application/json'},
          );
        }
        if (detailNavigation &&
            request.url.path.endsWith('/get_order_admin_detail')) {
          final id = jsonDecode(request.body)['p_order'];
          return http.Response(
            jsonEncode({
              'code': 200,
              'data': {
                'order': {
                  'id': id,
                  'occasion': 1,
                  'order_symbol': 'ORDER$id',
                  'state': 'ordered',
                  'currency_code': 'CZK',
                  'price': 0,
                  'data': {'email': 'customer@example.invalid'},
                },
                'capabilities': {'write': false},
                if (bankDetails)
                  'bankPaymentDetails': {
                    'account': '19-2000145399/0800',
                    'iban': 'CZ6508000000192000145399',
                    'referenceKind': 'VS',
                    'reference': '270104',
                  },
                'payment': overduePayment
                    ? {
                        'status': 'unpaid',
                        'received': 0,
                        'returned': 0,
                        'overdue': true,
                        'dueNow': 1350,
                        'totalOutstanding': 1350,
                        'dueAt': '2026-10-01T12:00:00Z',
                      }
                    : {'status': 'free', 'received': 0, 'returned': 0},
                'tickets': [],
                'answers': [],
                'fields': [],
                'places': [
                  if (id == 5)
                    {
                      'blueprintId': 81,
                      'nodeId': 'saved-seat',
                      'ticketId': 55,
                      'active': true,
                      'title': 'Seat A',
                    },
                ],
                'plans': [
                  if (planPreview)
                    {'id': 81, 'title': 'Hall', 'layoutRevision': planRevision},
                ],
                'placementFingerprint': planPreview ? 'fixture-$id' : 'fixture',
              },
            }),
            200,
            request: request,
            headers: {'content-type': 'application/json'},
          );
        }
        final data = isOrders
            ? {
                for (final key in [
                  'orders',
                  'spots',
                  'products',
                  'product_types',
                  'tickets',
                  'payment_info',
                  'forms',
                  'order_product_ticket',
                  'orders_history',
                  'users',
                ])
                  key: key == 'orders' && includeOrder
                      ? [
                          {
                            'id': 4,
                            'order_sequence': 4,
                            'order_symbol': 'ORDER4',
                            'occasion': 1,
                            'state': 'ordered',
                            'currency_code': 'CZK',
                            'data': {'email': 'customer@example.invalid'},
                          },
                        ]
                      : <dynamic>[],
              }
            : {'id': 1, 'unit': 1, 'link': 'empty', 'data': {}, 'features': []};
        if (isOrders && groupSelection) {
          data['orders'] = [
            for (final id in [4, 5, 6, 7, 8, 9, 10])
              {
                'id': id,
                'created_at': '2026-10-27T12:00:00Z',
                'order_sequence': id,
                'order_symbol': 'ORDER$id',
                'occasion': 1,
                'state':
                    groupRequest?['p_notification_group']?['id']
                                .toString()
                                .contains('order_cancelled') ==
                            true &&
                        id != 10
                    ? 'storno'
                    : 'ordered',
                'currency_code': 'CZK',
                'data': {'email': 'customer@example.invalid'},
              },
          ];
          data['notification_order_ids'] = [4, 5, 6, 7, 8, 9];
        }
        return http.Response(
          jsonEncode(data),
          200,
          request: request,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
  });
  tearDownAll(() => Supabase.instance.dispose());

  Future<void> recoverFixtureSession() async {
    const actor = '00000000-0000-4000-8000-000000000001';
    final token = base64Url
        .encode(
          utf8.encode(
            jsonEncode({
              'exp': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
              'sub': actor,
            }),
          ),
        )
        .replaceAll('=', '');
    await Supabase.instance.client.auth.recoverSession(
      jsonEncode({
        'access_token': 'eyJhbGciOiJIUzI1NiJ9.$token.fixture',
        'refresh_token': 'fixture',
        'token_type': 'bearer',
        'expires_in': 3600,
        'user': {
          'id': actor,
          'aud': 'authenticated',
          'role': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      }),
    );
  }

  Future<void> showOrders(
    WidgetTester tester, {
    String path = '/empty',
    Size viewport = const Size(1500, 1000),
    RootStackRouter? externalRouter,
  }) async {
    // Keep MediaQuery and layout constraints on the same desktop viewport.
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = viewport;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.binding.setSurfaceSize(viewport);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final router = externalRouter ?? _Router();
    addTearDown(router.dispose);
    await tester.pumpWidget(
      EasyLocalization(
        supportedLocales: const [Locale('cs')],
        startLocale: const Locale('cs'),
        path: 'unused',
        assetLoader: _Translations(),
        child: Builder(
          builder: (context) => MaterialApp.router(
            builder: (context, child) => DependencyMaterialBridge.builder(
              context,
              sdk.Material(child: child),
            ),
            locale: context.locale,
            supportedLocales: context.supportedLocales,
            localizationsDelegates: [
              ...context.localizationDelegates,
              ...GlobalMaterialLocalizations.delegates,
            ],
            routerConfig: router.config(
              deepLinkBuilder: (_) => DeepLink.path(path),
            ),
          ),
        ),
      ),
    );
    if (includeOrder) {
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
    } else {
      await tester.pumpAndSettle();
    }
  }

  testWidgets('confirmed deletion closes the open order and clears its URL', (
    tester,
  ) async {
    includeOrder = true;
    detailNavigation = true;
    final deleted = Completer<void>();
    orderDeleted = deleted;
    const toast = MethodChannel('PonnamKarthik/fluttertoast');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      toast,
      (_) async => true,
    );
    addTearDown(() {
      includeOrder = false;
      detailNavigation = false;
      orderDeleted = null;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(toast, null);
    });
    RightsService.occasionLinkModelNotifier.value = RightsService
        .occasionLinkModel!
        .copyWith(capabilities: {AuthorizationCapabilities.ordersDelete: true});
    await recoverFixtureSession();
    addTearDown(() => Supabase.instance.client.auth.signOut());
    final router = _ProductionShapeRouter();
    await showOrders(
      tester,
      externalRouter: router,
      path: '/empty/reservations/orders/current?orderId=4&orderTab=tickets'
          '&orderTicketId=12&orderMessageId=old&filter=keep',
    );
    await tester.pumpAndSettle();
    final detail = find.byType(OrderDetailView);
    expect(detail, findsOneWidget);
    tester.widget<OrderDetailView>(detail).controller.note.text = 'Draft note';
    final grid = tester.widget<SingleTableDataGrid<OrderModel>>(
      find.byType(SingleTableDataGrid<OrderModel>),
    ).controller;
    grid.deletedRows.add(grid.rows.single);
    grid.stateManager.notifyListeners();
    await tester.pumpAndSettle();
    final save = find.widgetWithText(ElevatedButton, 'Uložit změny');
    expect(tester.widget<ElevatedButton>(save).onPressed, isNotNull);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.text('Potvrdit smazání'), findsOneWidget);
    await tester.tap(find.text('Zrušit').last);
    await tester.pumpAndSettle();
    expect(detail, findsOneWidget);
    expect(deleted.isCompleted, isFalse);

    await tester.tap(save);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Smazat').last);
    for (var i = 0; i < 100 && detail.evaluate().isNotEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(deleted.isCompleted, isTrue);
    expect(detail, findsNothing);
    expect(router.urlState.uri.queryParameters, {'filter': 'keep'});
  });

  for (final source in ['/unit/2/edit', '/other/reservations/orders/current']) {
    testWidgets('notification order closes after opening from $source', (
      tester,
    ) async {
      fail = false;
      includeOrder = true;
      detailNavigation = true;
      addTearDown(() {
        includeOrder = false;
        detailNavigation = false;
      });
      final router = _ProductionShapeRouter();
      await showOrders(
        tester,
        externalRouter: router,
        path: source,
        viewport: const Size(390, 900),
      );
      unawaited(
        pushRootPath(
          router,
          '/empty/reservations/orders/current?orderId=4&orderMessageId=problem&filter=keep',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(OrderDetailView), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close).last);
      await tester.pumpAndSettle();
      expect(find.byType(OrderDetailView), findsNothing);
      expect(router.urlState.uri.queryParameters, {'filter': 'keep'});
      expect(tester.takeException(), isNull);
    });
  }

  for (final productionShape in [false, true]) {
    testWidgets(
      'Escape closes detail before an outside control consumes the event nested=$productionShape',
      (tester) async {
        fail = false;
        includeOrder = true;
        detailNavigation = true;
        addTearDown(() {
          includeOrder = false;
          detailNavigation = false;
        });
        final outside = FocusNode();
        addTearDown(outside.dispose);
        final router = productionShape
            ? _ProductionShapeRouter(outsideFocus: outside)
            : _Router(outsideFocus: outside);
        await showOrders(
          tester,
          externalRouter: router,
          path: productionShape
              ? '/empty/reservations/orders/current?orderId=4'
              : '/empty?orderId=4',
        );
        expect(find.byType(OrderDetailView), findsOneWidget);
        outside.requestFocus();
        await tester.pumpAndSettle();
        expect(outside.hasPrimaryFocus, isTrue);
        // A dialog can leave focus on its caller (disabled/replaced controls).
        final host = tester.element(find.byType(OrdersContent));
        unawaited(
          showDialog<void>(
            context: host,
            requestFocus: false,
            builder: (_) => const Dialog(child: Text('Dialog above detail')),
          ),
        );
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byType(OrderDetailView), findsOneWidget);
        expect(router.urlState.uri.queryParameters['orderId'], '4');
        if (find.text('Dialog above detail').evaluate().isNotEmpty) {
          Navigator.of(host, rootNavigator: true).pop();
          await tester.pumpAndSettle();
        }
        // Also protect a root dialog when focus is left inside the detail.
        Focus.of(tester.element(find.byIcon(Icons.close).last)).requestFocus();
        await tester.pumpAndSettle();
        unawaited(
          showDialog<void>(
            context: host,
            requestFocus: false,
            builder: (_) => const Dialog(child: Text('Dialog above detail')),
          ),
        );
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byType(OrderDetailView), findsOneWidget);
        expect(router.urlState.uri.queryParameters['orderId'], '4');
        if (find.text('Dialog above detail').evaluate().isNotEmpty) {
          Navigator.of(host, rootNavigator: true).pop();
          await tester.pumpAndSettle();
        }
        outside.requestFocus();
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(
          router.urlState.uri.queryParameters.containsKey('orderId'),
          isFalse,
        );
        expect(find.byType(OrderDetailView), findsNothing);
      },
    );
  }

  testWidgets(
    'new occasion without orders shows an empty state, not an error',
    (tester) async {
      fail = false;
      await showOrders(tester);
      expect(find.text('Zatím nejsou žádné objednávky.'), findsOneWidget);
      expect(find.text('Došlo k neočekávané chybě.'), findsNothing);
      // Symbols remain the explicit detail entry point after moving the
      // customer overview action into the detail header.
      final grid = tester.widget<SingleTableDataGrid<OrderModel>>(
        find.byType(SingleTableDataGrid<OrderModel>),
      );
      final overview = grid.controller.columns.singleWhere(
        (column) => column.field == EshopColumnIds.ORDER_SYMBOL,
      );
      expect(overview.readOnly, isTrue);
      expect(overview.renderer, isNotNull);
    },
  );

  for (final (agreementEnabled, writable) in [
    (true, true),
    (false, true),
    (true, false),
  ]) {
    testWidgets(
      'agreement column respects feature=$agreementEnabled and write=$writable',
      (tester) async {
        RightsService.occasionLinkModel!.occasion!.features.add(
          SimpleFeature(code: 'contract', isEnabled: agreementEnabled),
        );
        RightsService.occasionLinkModelNotifier.value = RightsService
            .occasionLinkModel!
            .copyWith(
              capabilities: {AuthorizationCapabilities.ordersWrite: writable},
            );
        fail = false;
        await showOrders(tester);

        final grid = tester.widget<SingleTableDataGrid<OrderModel>>(
          find.byType(SingleTableDataGrid<OrderModel>),
        );
        final agreementColumns = grid.controller.columns.where(
          (column) => column.field == EshopColumnIds.ORDER_CONTRACT_DOWNLOAD,
        );
        if (agreementEnabled && writable) {
          final agreement = agreementColumns.single;
          final columns = grid.controller.columns;
          final index = columns.indexOf(agreement);
          expect(agreement.title, isEmpty);
          expect(agreement.width, 60);
          expect(agreement.renderer, isNotNull);
          expect(columns[index - 1].field, EshopColumnIds.ORDER_WAITLIST);
          expect(columns[index + 1].field, EshopColumnIds.ORDER_PRICE);
        } else {
          expect(agreementColumns, isEmpty);
        }
      },
    );
  }

  testWidgets('failed request remains an error with retry', (tester) async {
    fail = true;
    await showOrders(tester);
    expect(find.text('Došlo k neočekávané chybě.'), findsOneWidget);
    expect(find.text('Zatím nejsou žádné objednávky.'), findsNothing);
    fail = false;
    await tester.tap(find.text('Zkusit znovu'));
    await tester.pumpAndSettle();
    expect(find.text('Zatím nejsou žádné objednávky.'), findsOneWidget);
    expect(find.text('Došlo k neočekávané chybě.'), findsNothing);
  });
  testWidgets('history shows the first price after waitlist acceptance', (
    tester,
  ) async {
    fail = false;
    includeOrder = true;
    detailNavigation = true;
    historyAfterWaitlist = true;
    OccasionTimeContext.initializeTimeZones();
    addTearDown(() {
      includeOrder = false;
      detailNavigation = false;
      historyAfterWaitlist = false;
    });
    await showOrders(tester, path: '/empty?orderId=4&orderTab=history');
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('1350'), findsOneWidget);
    expect(find.text('Přijato'), findsOneWidget);
  });

  testWidgets(
    'payments show server overdue notice above canonical transactions',
    (tester) async {
      fail = false;
      includeOrder = true;
      detailNavigation = true;
      overduePayment = true;
      addTearDown(() {
        includeOrder = false;
        detailNavigation = false;
        overduePayment = false;
      });
      await showOrders(tester, path: '/empty?orderId=4&orderTab=payments');
      await tester.pumpAndSettle();
      expect(find.text('Po splatnosti'), findsOneWidget);
      expect(find.byType(OrderPaymentsContent), findsOneWidget);
      expect(find.textContaining('2026'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Po splatnosti')).dy,
        lessThan(tester.getTopLeft(find.byType(OrderPaymentsContent)).dy),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'whole-order plan navigation carries every selected place to the main editor',
    (tester) async {
      fail = false;
      includeOrder = true;
      detailNavigation = true;
      addTearDown(() {
        includeOrder = false;
        detailNavigation = false;
      });
      final router = _Router();
      await showOrders(
        tester,
        path: '/empty?orderId=4',
        externalRouter: router,
      );
      tester.widget<OrderDetailView>(find.byType(OrderDetailView)).onOpenPlan!(
        81,
        {'seat-b', 'seat-a'},
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(router.urlState.uri.path, '/empty/reservations/blueprint');
      expect(router.urlState.uri.queryParameters, {
        'blueprintId': '81',
        'blueprintNodeIds': 'seat-a,seat-b',
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'payment destination is separate from transactions and reference appears once',
    (tester) async {
      fail = false;
      includeOrder = true;
      detailNavigation = true;
      bankDetails = true;
      addTearDown(() {
        includeOrder = false;
        detailNavigation = false;
        bankDetails = false;
      });
      await showOrders(tester, path: '/empty?orderId=4&orderTab=payments');
      await tester.pumpAndSettle();
      expect(find.text('Platební údaje'), findsOneWidget);
      expect(find.text('19-2000145399/0800'), findsOneWidget);
      expect(find.text('270104'), findsOneWidget);
      expect(find.byType(OrderPaymentsContent), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'payments use canonical transactions body without duplicate bank reference or summary',
    (tester) async {
      fail = false;
      includeOrder = true;
      detailNavigation = true;
      refundedPayment = true;
      addTearDown(() {
        includeOrder = false;
        detailNavigation = false;
        refundedPayment = false;
      });
      await showOrders(tester, path: '/empty?orderId=4&orderTab=payments');
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.byType(OrderPaymentsContent), findsOneWidget);
      expect(find.byType(OrderPaymentSummary), findsNothing);
      expect(find.textContaining('Variabilní symbol'), findsOneWidget);
      final addPayment = find.widgetWithText(ElevatedButton, 'Přidat platbu');
      expect(addPayment, findsOneWidget);
      expect(
        tester.getTopLeft(find.textContaining('Variabilní symbol')).dy -
            tester.getBottomLeft(addPayment).dy,
        greaterThanOrEqualTo(12),
      );
      expect(find.textContaining('Reference platby'), findsNothing);
      final paymentContent = find.byType(OrderPaymentsContent);
      for (final label in ['Částka', 'Zaplaceno', 'Vráceno']) {
        expect(
          find.descendant(of: paymentContent, matching: find.text(label)),
          findsOneWidget,
        );
      }
      expect(
        find.descendant(
          of: paymentContent,
          matching: find.text(
            Utilities.formatPrice(
              tester.element(paymentContent),
              1200,
              currencyCode: 'CZK',
              decimalDigits: 2,
            ),
          ),
        ),
        findsNWidgets(2),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('waitlist shows why there is no payment history', (tester) async {
    fail = false;
    includeOrder = true;
    detailNavigation = true;
    waitlistPayment = true;
    addTearDown(() {
      includeOrder = false;
      detailNavigation = false;
      waitlistPayment = false;
    });

    await showOrders(tester, path: '/empty?orderId=4&orderTab=payments');
    await tester.pumpAndSettle();

    expect(
      find.text('Přihláška je na čekací listině. Platba zatím není potřeba.'),
      findsOneWidget,
    );
    expect(
      find.text(PaymentOperationStrings.text('ledgerIncomplete')),
      findsNothing,
    );
    expect(find.widgetWithText(ElevatedButton, 'Přidat platbu'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Orders symbol cells omit copy while keeping their open action', (
    tester,
  ) async {
    fail = false;
    includeOrder = true;
    addTearDown(() => includeOrder = false);
    await showOrders(tester);
    final cells = find.byType(OrderSymbolCell);
    expect(cells, findsWidgets);
    for (final cell in tester.widgetList<OrderSymbolCell>(cells)) {
      expect(cell.showCopy, isFalse);
      expect(cell.onOpen, isNotNull);
    }
    expect(
      find.descendant(of: cells, matching: find.byIcon(Icons.copy)),
      findsNothing,
    );
  });

  for (final productionShape in [false, true]) {
    testWidgets(
      'symbol click reuses plan and retains the Orders screen production=$productionShape',
      (tester) async {
        fail = false;
        includeOrder = true;
        groupSelection = true;
        detailNavigation = true;
        planPreview = true;
        planRevision = 3;
        planRequests.clear();
        fullPlanDownloads = 0;
        addTearDown(() {
          includeOrder = false;
          groupSelection = false;
          detailNavigation = false;
          planPreview = false;
        });
        final router = productionShape ? _ProductionShapeRouter() : _Router();
        await showOrders(
          tester,
          externalRouter: router,
          path: productionShape
              ? '/empty/reservations/orders/current?orderId=4&orderTab=tickets'
              : '/empty?orderId=4&orderTab=tickets',
        );
        await tester.pumpAndSettle();
        VenueLayoutViewer viewer() =>
            tester.widget(find.byType(VenueLayoutViewer));
        final firstDocument = viewer().document;
        final ordersOwner = tester.state(find.byType(OrdersContent));
        expect(
          find.byKey(const ValueKey(('contact-email', 4)), skipOffstage: false),
          findsNothing,
          reason: 'An order opened on Tickets must not construct the hidden Overview form',
        );
        expect(fullPlanDownloads, 1);
        await tester.tap(find.text('ORDER5').first);
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.pumpAndSettle();
        expect(
          tester.state(find.byType(OrdersContent)),
          same(ordersOwner),
          reason: 'Symbol navigation must retain the owner of the plan cache',
        );
        expect(planRequests, hasLength(2));
        expect(
          planRequests.last['p_known_layout_revision'],
          3,
          reason: 'Switching on one plan must not download unchanged geometry and rendering resources again',
        );
        expect(fullPlanDownloads, 1);
        expect(viewer().document, same(firstDocument));
        expect(
          (viewer().seatPresentation[planDocument.nodes.single.id]
              as Map)['state'],
          'used',
          reason: 'Occupancy must remain freshly authorized for the new order',
        );
        planRevision = 4;
        await tester.tap(find.text('ORDER4').first);
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.pumpAndSettle();
        expect(planRequests, hasLength(3));
        expect(
          fullPlanDownloads,
          2,
          reason: 'A changed saved revision must invalidate cached geometry',
        );
        expect(viewer().document, isNot(same(firstDocument)));
        tester
            .widget<OrderDetailView>(find.byType(OrderDetailView))
            .onTab('overview');
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey(('contact-email', 4))),
          findsOneWidget,
          reason: 'Opening Overview later must still create its editing fields',
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'a slow previous order cannot hold or replace the next plan preview',
    (tester) async {
      fail = false;
      includeOrder = true;
      groupSelection = true;
      detailNavigation = true;
      planPreview = true;
      planRevision = 3;
      planRequests.clear();
      fullPlanDownloads = 0;
      final pending = Completer<void>();
      firstPlanGate = pending;
      addTearDown(() {
        if (!pending.isCompleted) pending.complete();
        firstPlanGate = null;
        includeOrder = false;
        groupSelection = false;
        detailNavigation = false;
        planPreview = false;
      });
      final router = _Router();
      await showOrders(
        tester,
        externalRouter: router,
        path: '/empty?orderId=4&orderTab=tickets',
      );
      expect(planRequests, hasLength(1));
      await tester.tap(find.text('ORDER5').first);
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();
      expect(planRequests, hasLength(2));
      final viewer = tester.widget<VenueLayoutViewer>(
        find.byType(VenueLayoutViewer),
      );
      expect(
        (viewer.seatPresentation[planDocument.nodes.single.id] as Map)['state'],
        'used',
      );
      pending.complete();
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<VenueLayoutViewer>(find.byType(VenueLayoutViewer))
            .document,
        same(viewer.document),
      );
      expect(
        (tester
                .widget<VenueLayoutViewer>(find.byType(VenueLayoutViewer))
                .seatPresentation[planDocument.nodes.single.id]
            as Map)['state'],
        'used',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('symbol navigation retains selected tab and clears old targets', (
    tester,
  ) async {
    fail = false;
    includeOrder = true;
    groupSelection = true;
    detailNavigation = true;
    addTearDown(() {
      detailNavigation = false;
      includeOrder = false;
      groupSelection = false;
    });
    final router = _Router();
    await showOrders(
      tester,
      externalRouter: router,
      path: '/empty?orderId=4&orderTab=tickets&orderTicketId=123&orderMessageId=old',
    );
    await tester.tap(find.text('ORDER5'));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    final query = router.urlState.uri.queryParameters;
    expect(query['orderId'], '5');
    expect(query['orderTab'], 'tickets');
    expect(query.containsKey('orderTicketId'), isFalse);
    expect(query.containsKey('orderMessageId'), isFalse);
    expect(
      tester.widget<OrderDetailView>(find.byType(OrderDetailView)).tab,
      'tickets',
    );
    await tester.ensureVisible(find.byIcon(Icons.location_searching));
    await tester.tap(find.byIcon(Icons.location_searching));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(router.urlState.uri.path, '/empty/reservations/blueprint');
    expect(router.urlState.uri.queryParameters, {
      'blueprintId': '81',
      'blueprintNodeId': 'saved-seat',
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('closing mobile detail restores the order row highlight', (
    tester,
  ) async {
    fail = false;
    includeOrder = true;
    detailNavigation = true;
    addTearDown(() {
      includeOrder = false;
      detailNavigation = false;
    });
    await showOrders(
      tester,
      path: '/empty?orderId=4',
      viewport: const Size(390, 844),
    );
    expect(find.byType(OrderDetailView), findsOneWidget);
    final grid = tester
        .widget<SingleTableDataGrid<OrderModel>>(
          find.byType(SingleTableDataGrid<OrderModel>, skipOffstage: false),
        )
        .controller;
    await tester.tap(find.byIcon(Icons.close).last);
    await tester.pumpAndSettle();
    expect(find.byType(OrderDetailView), findsNothing);
    expect(grid.stateManager.currentCell?.value, 'ORDER4');
    expect(grid.stateManager.hasFocus, isTrue);
    expect(grid.stateManager.checkedRows, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final source in ['', '&orderMessageId=old-resolved-message']) {
    testWidgets(
      'notification selects a healthy order without email repair: $source',
      (tester) async {
        fail = false;
        includeOrder = true;
        repairReads = 0;
        addTearDown(() => includeOrder = false);
        await showOrders(tester, path: '/empty?orderId=4$source');
        expect(find.byType(OrderEmailRepairDialog), findsNothing);
        expect(repairReads, 0);
        final grid = tester
            .widget<SingleTableDataGrid<OrderModel>>(
              find.byType(SingleTableDataGrid<OrderModel>),
            )
            .controller;
        expect(grid.stateManager.currentCell?.value, 'ORDER4');
        expect(grid.stateManager.hasFocus, isTrue);
        await tester.pump(const Duration(seconds: 3));
        expect(grid.stateManager.hasFocus, isTrue);
        final current = grid.stateManager.currentCell!.key;
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(grid.stateManager.currentCell!.key, isNot(current));
      },
    );
  }

  for (final selectedKind in ['order_created', 'order_cancelled']) {
    testWidgets(
      '$selectedKind navigation selects all six matching rows in the existing orders RPC',
      (tester) async {
        fail = false;
        includeOrder = true;
        groupSelection = true;
        groupRequest = null;
        addTearDown(() {
          includeOrder = false;
          groupSelection = false;
        });
        final group = {
          'id': 'occasion-kind:1:$selectedKind',
          'organization': 3,
          'snapshot': 7,
          'timezone': 'Europe/Prague',
        };
        await showOrders(
          tester,
          path: Uri(
            path: '/empty',
            queryParameters: {'notificationGroup': jsonEncode(group)},
          ).toString(),
        );
        final grid = tester
            .widget<SingleTableDataGrid<OrderModel>>(
              find.byType(SingleTableDataGrid<OrderModel>),
            )
            .controller;
        expect(
          grid.stateManager.refRows.originalList.map(
            (row) => grid.stateManager.isSelectedRow(row.key),
          ),
          [true, true, true, true, true, true, false],
        );
        expect(groupRequest?['p_notification_group'], group);
        expect(find.byType(OrderEmailRepairDialog), findsNothing);
      },
    );
  }

  testWidgets(
    'group notification selects orders when the real retained tab is already open',
    (tester) async {
      fail = false;
      includeOrder = true;
      groupSelection = true;
      groupRequest = null;
      addTearDown(() {
        includeOrder = false;
        groupSelection = false;
      });
      final router = FixtureRouter(Access())
        ..ordersCurrentBuilder = (_) => const Material(child: OrdersContent());
      await showOrders(
        tester,
        path: '/empty/reservations/orders/current',
        externalRouter: router,
      );
      final group = {
        'id': 'occasion-kind:1:order_created',
        'organization': 3,
        'snapshot': 7,
        'timezone': 'Europe/Prague',
      };
      unawaited(
        pushRootPath(
          router,
          Uri(
            path: '/empty/reservations/orders/current',
            queryParameters: {'notificationGroup': jsonEncode(group)},
          ).toString(),
        ),
      );
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final grids = find.byType(SingleTableDataGrid<OrderModel>);
      final grid = tester
          .widget<SingleTableDataGrid<OrderModel>>(grids.last)
          .controller;
      expect(groupRequest?['p_notification_group'], group);
      expect(
        grid.stateManager.refRows.originalList.map(
          (row) => grid.stateManager.isSelectedRow(row.key),
        ),
        [true, true, true, true, true, true, false],
      );
      await grid.reloadIfClean();
      await tester.pumpAndSettle();
      expect(
        grid.stateManager.refRows.originalList.map(
          (row) => grid.stateManager.isSelectedRow(row.key),
        ),
        [true, true, true, true, true, true, false],
        reason:
            'automatic clean reload must preserve the notification selection',
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final returnFromHistory in [false, true]) {
    testWidgets(
      'production route shape applies group after retained tab return=$returnFromHistory',
      (tester) async {
        fail = false;
        includeOrder = true;
        groupSelection = true;
        groupRequest = null;
        addTearDown(() {
          includeOrder = false;
          groupSelection = false;
        });
        final router = _ProductionShapeRouter();
        const path = '/empty/reservations/orders/current';
        await showOrders(tester, path: path, externalRouter: router);
        if (returnFromHistory) {
          unawaited(
            router.navigate(
              rootRouteForPath(router, '/empty/reservations/orders/history'),
            ),
          );
          for (var i = 0; i < 20; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
        }
        final group = {
          'id': 'occasion-kind:1:order_created',
          'organization': 3,
          'snapshot': 7,
          'timezone': 'Europe/Prague',
        };
        unawaited(
          pushRootPath(
            router,
            Uri(
              path: path,
              queryParameters: {'notificationGroup': jsonEncode(group)},
            ).toString(),
          ),
        );
        for (var i = 0; i < 50; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        final grid = tester
            .widget<SingleTableDataGrid<OrderModel>>(
              find.byType(SingleTableDataGrid<OrderModel>).last,
            )
            .controller;
        expect(groupRequest?['p_notification_group'], group);
        expect(
          grid.stateManager.refRows.originalList.map(
            (row) => grid.stateManager.isSelectedRow(row.key),
          ),
          [true, true, true, true, true, true, false],
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final kind in ['order_created', 'order_cancelled']) {
    testWidgets(
      'localized $kind names fit one line and metadata retains exact counts',
      (tester) async {
        final c = NotificationCenterController();
        addTearDown(c.dispose);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        c.snapshotAt = DateTime(2026, 10, 27);
        c.items = [
          NotificationItem.fromJson({
            'id': 'names',
            'kind': kind,
            'occasionId': 1,
            'occasionTitle': 'Ples',
            'day': '2026-10-26',
            'data': {
              'activityCount': 8,
              'placeCount': 18,
              'relatedOrders': true,
              'previewContacts': [
                {'name': 'Jana', 'surname': 'Czernérová'},
                {'name': 'Radomír', 'surname': 'Káňa'},
                {'name': 'Miroslav', 'surname': 'Krajíček'},
              ],
            },
          }),
        ];
        for (final width in [800.0, 390.0, 320.0]) {
          tester.view.physicalSize = Size(width, 1200);
          tester.view.devicePixelRatio = 1;
          await tester.pumpWidget(
            EasyLocalization(
              supportedLocales: const [Locale('cs')],
              startLocale: const Locale('cs'),
              path: 'unused',
              assetLoader: _Translations(),
              child: Builder(
                builder: (context) => MaterialApp(
                  builder: DependencyMaterialBridge.builder,
                  locale: context.locale,
                  supportedLocales: context.supportedLocales,
                  localizationsDelegates: [
                    ...context.localizationDelegates,
                    ...GlobalMaterialLocalizations.delegates,
                  ],
                  theme: ThemeData(fontFamily: 'NotificationPreviewFont'),
                  home: NotificationCenterPanel(
                    controller: c,
                    onDetail: (_) {},
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final preview = tester.widget<Text>(
            find.byKey(const ValueKey('notification-preview-names')),
          );
          expect(preview.maxLines, 1);
          if (width >= 390) {
            expect(preview.data, contains('Jana Czernérová'));
            expect(preview.data, contains('další'));
          } else {
            expect(
              preview.data,
              anyOf(
                contains('Jana Czernérová'),
                kind == 'order_cancelled'
                    ? '8 stornovaných objednávek'
                    : '8 nových objednávek',
              ),
            );
          }
          expect(preview.data, isNot(contains('…')));
          expect(find.text('Včera · 8 objednávek · 18 míst'), findsOneWidget);
          expect(
            find.text(
              kind == 'order_cancelled'
                  ? 'Stornované objednávky'
                  : 'Nové objednávky',
            ),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('notification-age-names')),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        }
        c.items.first.data.remove('placeCount');
        c.items.first.data['allowsMultiple'] = true;
        c.notifyListeners();
        await tester.pumpAndSettle();
        expect(find.textContaining('Počet míst není dostupný'), findsOneWidget);
        c.items.first.data['allowsMultiple'] = false;
        c.notifyListeners();
        await tester.pumpAndSettle();
        expect(find.textContaining('Počet míst není dostupný'), findsNothing);
      },
    );
  }
  testWidgets(
    'email problem opened from another unit closes through the cross',
    (tester) async {
      fail = false;
      includeOrder = true;
      detailNavigation = true;
      bellEntry = true;
      incidentEntry = true;
      addTearDown(() {
        includeOrder = false;
        detailNavigation = false;
        bellEntry = false;
        incidentEntry = false;
      });
      await recoverFixtureSession();
      final router = _ProductionShapeRouter(showBell: true);
      await showOrders(
        tester,
        path: '/unit/2/edit',
        externalRouter: router,
        viewport: const Size(390, 900),
      );
      final dynamic bellState = tester.state(
        find.byType(NotificationCenterBell),
      );
      final NotificationCenterController c = bellState.controller;
      await tester.runAsync(c.refreshBadge);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(NotificationCenterBell));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(
          const ValueKey('notification-item-occasion-kind:1:order_created'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(OrderDetailView), findsOneWidget);
      expect(router.urlState.uri.queryParameters['orderMessageId'], 'problem');
      await tester.tap(find.byIcon(Icons.close).last);
      await tester.pumpAndSettle();
      expect(find.byType(OrderDetailView), findsNothing);
      expect(
        router.urlState.uri.queryParameters.containsKey('orderId'),
        isFalse,
      );
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'actual bell click selects matching order rows through production routing',
    (tester) async {
      fail = false;
      includeOrder = true;
      groupSelection = true;
      bellEntry = true;
      groupRequest = null;
      addTearDown(() {
        includeOrder = false;
        groupSelection = false;
        bellEntry = false;
      });
      await recoverFixtureSession();
      final router = _ProductionShapeRouter(showBell: true);
      await showOrders(
        tester,
        path: '/empty/reservations/orders/current',
        externalRouter: router,
      );
      await tester.pumpAndSettle();
      expect(find.byType(NotificationCenterBell), findsOneWidget);
      final dynamic bellState = tester.state(
        find.byType(NotificationCenterBell),
      );
      final NotificationCenterController c = bellState.controller;
      await tester.runAsync(c.refreshBadge);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(NotificationCenterBell));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(
          const ValueKey('notification-item-occasion-kind:1:order_created'),
        ),
      );
      for (var i = 0; i < 50; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final grid = tester
          .widget<SingleTableDataGrid<OrderModel>>(
            find.byType(SingleTableDataGrid<OrderModel>).last,
          )
          .controller;
      expect(groupRequest?['p_notification_group']?['snapshot'], 7);
      final visibleChecks = tester
          .widgetList<sdk.Checkbox>(find.byType(sdk.Checkbox))
          .map((x) => x.value)
          .toList();
      expect(
        visibleChecks.where((x) => x == true),
        isEmpty,
        reason: 'notification selection must not check bulk-action checkboxes',
      );
      expect(
        grid.stateManager.refRows.originalList.map(
          (row) => grid.stateManager.isSelectedRow(row.key),
        ),
        [true, true, true, true, true, true, false],
      );
    },
  );
}
