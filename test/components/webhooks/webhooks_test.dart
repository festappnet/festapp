import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:festapp_core/time.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/components/users/user_info_model.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/webhooks/webhook_section.dart';
import 'package:fstapp/components/webhooks/webhook_service.dart';
import 'package:fstapp/components/webhooks/webhook_strings.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../../support/fixtures/rights_context_fixture.dart';
import '../../support/fixtures/widget_environment_fixture.dart';

class Backend {
  bool lostCreate = false;
  bool supportsOrderCreated = false;
  Map<String, dynamic>? catalog;
  String? deliveryType;
  bool ready = true, created = false, conflict = false, network = false;
  String? rejection;
  Completer<void>? rotation;
  bool denyActivity = false;
  int page = 0, polls = 0;
  final calls = <(String, Map<String, dynamic>)>[];
  Map<String, dynamic> row = {
    'id': '00000000-0000-4000-8000-000000000001',
    'label': 'Ball accounting',
    'destinationHost': 'example.org',
    'formId': null,
    'formTitle': null,
    'state': 'active',
    'version': 1,
    'queued': 1,
    'succeeded': 0,
    'failed': 0,
    'previousKeyExpiresAt': null,
  };
  Future<Map<String, dynamic>> rpc(
    String op,
    Map<String, dynamic> input,
  ) async {
    calls.add((op, Map.of(input)));
    if (op == 'get_event_webhooks') {
      return {
        'ready': ready,
        'limit': 10,
        if (supportsOrderCreated)
          'supportedEventTypes': [
            'net.festapp.order.payment_received.v1',
            'net.festapp.order.created.v1',
          ],
        ...?catalog,
        'forms': [
          {'id': 12, 'title': 'Ball tickets'},
        ],
        'webhooks': created ? [Map.of(row)] : [],
      };
    }
    if (op == 'get_event_webhook_activity') {
      if (denyActivity) {
        throw const PostgrestException(message: 'forbidden', code: '42501');
      }
      if (input['p_before'] != null) page++;
      polls++;
      return {
        'queuedWithoutDelivery': 0,
        'deliveries': [
          {
            'id': input['p_before'] == null
                ? 'test-delivery'
                : 'older-delivery',
            'type': deliveryType ?? 'test',
            'eventType': ?deliveryType,
            'orderId': 42,
            'state': polls >= 3 ? 'succeeded' : 'pending',
            'attempts': 1,
            'createdAt': '2026-12-27T12:00:00Z',
            'httpStatus': polls >= 3 ? 204 : null,
            'history': [
              {'at': '2026-12-27T12:00:00Z', 'attempt': 1, 'status': 204},
            ],
          },
        ],
        'next': input['p_before'] == null
            ? {'createdAt': '2026-12-27T12:00:00Z', 'id': 'test-delivery'}
            : null,
        'changes': input['p_before'] == null
            ? [
                {
                  'action': 'created',
                  'at': '2026-12-27T12:00:00Z',
                  'actorName': 'Alice',
                },
              ]
            : [],
      };
    }
    if (network) {
      network = false;
      throw const SocketException('offline');
    }
    if (lostCreate) {
      lostCreate = false;
      created = true;
      row['id'] = input['p_id'];
      throw const SocketException('response lost');
    }
    if (rejection != null) {
      final code = rejection;
      rejection = null;
      throw PostgrestException(message: 'rejected', code: code);
    }
    if (conflict) {
      conflict = false;
      row['version'] = 2;
      throw const PostgrestException(
        message: 'webhook version changed',
        code: 'PT409',
      );
    }
    if (op == 'create_event_webhook' || op == 'create_event_webhook_v2') {
      created = true;
      row['eventTypes'] = input['p_event_types'];
      return {'webhook': row, 'signingSecret': 'whsec_new'};
    }
    if (op == 'set_event_webhook_state') {
      row['state'] = input['p_state'];
      row['version']++;
    }
    if (op == 'rotate_event_webhook_secret') {
      await rotation?.future;
      row['previousKeyExpiresAt'] = '2026-12-27T13:00:00Z';
      return {'webhook': Map.of(row), 'signingSecret': 'whsec_rotated'};
    }
    if (op == 'delete_event_webhook') {
      created = false;
      return {'deleted': true};
    }
    if (op == 'test_event_webhook') {
      polls = 0;
      return {'deliveryId': 'test-delivery'};
    }
    return {'webhook': Map.of(row)};
  }

  Iterable<Map<String, dynamic>> writes(String op) =>
      calls.where((c) => c.$1 == op).map((c) => c.$2);
}

void main() {
  setUpAll(OccasionTimeContext.initializeTimeZones);
  WidgetEnvironmentFixture.register();
  late WidgetEnvironmentFixture environment;
  setUpAll(() {
    environment = WidgetEnvironmentFixture(
      locale: const Locale('en'),
      translations: jsonDecode(
        File('assets/translations/en.json').readAsStringSync(),
      ),
    );
  });
  Future<void> pump(
    WidgetTester tester,
    Backend backend, {
    bool allowed = true,
  }) async {
    const toast = MethodChannel('PonnamKarthik/fluttertoast');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      toast,
      (_) async => true,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        toast,
        null,
      ),
    );
    final rights = RightsContextFixture(
      context: OccasionLinkModel(
        occasion: OccasionModel(
          id: 7,
          isOpen: true,
          isHidden: false,
          isPromoted: false,
        ),
        userInfo: UserInfoModel(id: 'test-organizer'),
        capabilities: {AuthorizationCapabilities.ordersWebhooksWrite: allowed},
      ),
    );
    addTearDown(rights.dispose);
    await environment.pumpWidget(
      tester,
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: SingleChildScrollView(
            child: WebhookSection(
              occasionId: 7,
              service: WebhookService(rpc: backend.rpc),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final target = find.text(label).last;
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> closeDetail(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.close).last);
    await tester.pumpAndSettle();
  }

  Future<void> detail(WidgetTester tester, Backend b) async {
    b.created = true;
    await pump(tester, b);
    await tap(tester, 'Ball accounting');
  }

  Future<void> draft(WidgetTester tester, Backend b) async {
    await pump(tester, b);
    await tap(tester, WebhookStrings.add);
    await tester.enterText(find.byType(TextFormField).at(0), 'Ball accounting');
    await tester.enterText(
      find.byType(TextFormField).at(1),
      'https://example.org/hook',
    );
  }

  testWidgets('webhooks hidden without capability', (tester) async {
    final b = Backend();
    await pump(tester, b, allowed: false);
    expect(find.text(WebhookStrings.title), findsNothing);
    expect(b.calls, isEmpty);
  });
  testWidgets('webhooks unavailable blocks creation', (tester) async {
    await pump(tester, Backend()..ready = false);
    expect(find.text(WebhookStrings.unavailable), findsOneWidget);
    expect(
      tester
          .widget<ButtonStyleButton>(
            find.ancestor(
              of: find.text(WebhookStrings.add),
              matching: find.bySubtype<ButtonStyleButton>(),
            ),
          )
          .onPressed,
      isNull,
    );
  });
  testWidgets('worker recovery enables creation without leaving settings', (
    tester,
  ) async {
    final b = Backend()..ready = false;
    await pump(tester, b);
    b.ready = true;
    await tap(tester, WebhookStrings.refresh);
    expect(find.text(WebhookStrings.unavailable), findsNothing);
    await tap(tester, WebhookStrings.add);
    expect(find.text(WebhookStrings.create), findsOneWidget);
  });
  testWidgets(
    'expired retry reports the webhook created by the lost response',
    (tester) async {
      final b = Backend()..lostCreate = true;
      await draft(tester, b);
      await tap(tester, WebhookStrings.create);
      b.rejection = '22023';
      await tap(tester, WebhookStrings.retry);
      expect(find.text(WebhookStrings.alreadyCreated), findsWidgets);
      expect(find.text(WebhookStrings.create), findsNothing);
      await tap(tester, WebhookStrings.close);
      expect(b.writes('create_event_webhook').length, 2);
      expect(find.text('Ball accounting'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
    },
  );
  testWidgets('create reveals secret once and requires saved action', (
    tester,
  ) async {
    final b = Backend();
    await draft(tester, b);
    await tap(tester, WebhookStrings.create);
    expect(find.text('whsec_new'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('whsec_new'), findsOneWidget);
    await tap(tester, WebhookStrings.saved);
    expect(find.text('whsec_new'), findsNothing);
    await tap(tester, 'Ball accounting');
    expect(find.text('whsec_new'), findsNothing);
    RightsService.invalidateCapabilities();
    await tester.pumpAndSettle();
    expect(find.text('Ball accounting'), findsNothing);
    expect(find.text(WebhookStrings.forbidden), findsOneWidget);
  });
  testWidgets('organizer can subscribe to order creation alone', (
    tester,
  ) async {
    final b = Backend()..supportsOrderCreated = true;
    await draft(tester, b);
    await tap(tester, WebhookStrings.value('payment'));
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, WebhookStrings.create),
          )
          .onPressed,
      isNull,
    );
    await tap(tester, WebhookStrings.value('orderCreated'));
    await tap(tester, WebhookStrings.create);
    expect(b.writes('create_event_webhook_v2').single['p_event_types'], [
      'net.festapp.order.created.v1',
    ]);
    await tap(tester, WebhookStrings.saved);
    await tap(tester, 'Ball accounting');
    expect(find.text(WebhookStrings.value('orderCreated')), findsOneWidget);
  });
  testWidgets('server catalog drives selection, details and delivery history', (
    tester,
  ) async {
    const future = 'net.festapp.example.future.v1';
    const unavailable = 'net.festapp.example.offline.v1';
    final b = Backend()
      ..deliveryType = future
      ..catalog = {
        'supportedEventTypes': [future],
        'eventCatalog': [
          {
            'id': future,
            'labels': {'en': 'New event'},
          },
          {
            'id': unavailable,
            'labels': {'en': 'Unavailable event'},
            'defaultSelected': true,
          },
        ],
      };
    await draft(tester, b);
    expect(find.text('Unavailable event'), findsNothing);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, WebhookStrings.create),
          )
          .onPressed,
      isNull,
    );
    await tap(tester, 'New event');
    await tap(tester, WebhookStrings.create);
    expect(b.writes('create_event_webhook_v2').single['p_event_types'], [
      future,
    ]);
    await tap(tester, WebhookStrings.saved);
    await tap(tester, 'Ball accounting');
    expect(find.text('New event'), findsOneWidget);
    expect(find.textContaining('New event · '), findsOneWidget);
    expect(find.text(WebhookStrings.sendTest), findsOneWidget);
    b.row['deliveryReady'] = false;
    await closeDetail(tester);
    await tap(tester, 'Ball accounting');
    expect(find.text(WebhookStrings.unavailable), findsOneWidget);
    expect(find.text(WebhookStrings.sendTest), findsNothing);
    expect(find.text(WebhookStrings.pause), findsOneWidget);
  });
  testWidgets('create retry preserves command and subscription ids', (
    tester,
  ) async {
    final b = Backend()..network = true;
    await draft(tester, b);
    await tap(tester, WebhookStrings.create);
    await tap(tester, WebhookStrings.retry);
    final writes = b.writes('create_event_webhook').toList();
    expect(writes.length, 2);
    expect(writes[1], writes[0]);
    await tap(tester, WebhookStrings.saved);
    await tester.pump(const Duration(seconds: 10));
  });
  testWidgets('server rejection explains the limit and unlocks the form', (
    tester,
  ) async {
    final b = Backend()..rejection = '54000';
    await draft(tester, b);
    await tap(tester, WebhookStrings.create);
    expect(find.text(WebhookStrings.limitReached), findsWidgets);
    await tap(tester, WebhookStrings.create);
    final writes = b.writes('create_event_webhook').toList();
    expect(writes.length, 2);
    expect(writes[1]['p_command'], isNot(writes[0]['p_command']));
    await tap(tester, WebhookStrings.saved);
    await tester.pump(const Duration(seconds: 10));
  });
  testWidgets('URL validation rejects unsafe destinations before RPC', (
    tester,
  ) async {
    final b = Backend();
    await draft(tester, b);
    for (final url in [
      'http://example.org',
      'https://127.0.0.1',
      'https://host.local',
      'https://example.org:8443',
      'https://user@example.org',
      'https://example.org/#x',
      'https://example.org%2f.local',
      'https://example.0x7f',
    ]) {
      await tester.enterText(find.byType(TextFormField).at(1), url);
      await tap(tester, WebhookStrings.create);
      expect(find.text(WebhookStrings.urlHint), findsOneWidget);
    }
    expect(b.writes('create_event_webhook'), isEmpty);
  });
  testWidgets('pause and resume use expected version', (tester) async {
    final b = Backend();
    await detail(tester, b);
    await tap(tester, WebhookStrings.pause);
    expect(find.text(WebhookStrings.pauseConfirm), findsOneWidget);
    expect(b.row['state'], 'active');
    await tap(tester, WebhookStrings.pause);
    expect(b.row['state'], 'paused');
    expect(find.text(WebhookStrings.pauseWarning), findsOneWidget);
    await tap(tester, WebhookStrings.resume);
    expect(b.row['state'], 'active');
    expect(
      b.writes('set_event_webhook_state').map((p) => p['p_expected_version']),
      [1, 2],
    );
  });
  testWidgets('version conflict reloads and explains current state', (
    tester,
  ) async {
    final b = Backend()..conflict = true;
    await detail(tester, b);
    await tap(tester, WebhookStrings.pause);
    await tap(tester, WebhookStrings.pause);
    expect(find.text(WebhookStrings.conflict), findsOneWidget);
    await tap(tester, WebhookStrings.pause);
    await tap(tester, WebhookStrings.pause);
    expect(b.writes('set_event_webhook_state').last['p_expected_version'], 2);
  });
  testWidgets('rotation confirms overlap and reveals new key', (tester) async {
    final b = Backend();
    await detail(tester, b);
    await tap(tester, WebhookStrings.rotate);
    expect(find.text(WebhookStrings.rotateConfirm), findsOneWidget);
    expect(b.writes('rotate_event_webhook_secret'), isEmpty);
    await tap(tester, WebhookStrings.rotate);
    expect(find.text('whsec_rotated'), findsOneWidget);
    expect(find.textContaining(WebhookStrings.overlap), findsWidgets);
    await tap(tester, WebhookStrings.saved);
    b.rotation = Completer<void>();
    await tap(tester, WebhookStrings.rotate);
    final confirm = find.text(WebhookStrings.rotate).last;
    await tester.tap(confirm);
    await tester.pump();
    expect(b.writes('rotate_event_webhook_secret'), hasLength(2));
    b.denyActivity = true;
    await tap(tester, WebhookStrings.more);
    expect(find.text(WebhookStrings.forbidden), findsOneWidget);
    b.rotation!.complete();
    await tester.pumpAndSettle();
    expect(find.text(WebhookStrings.forbidden), findsOneWidget);
    expect(find.text('whsec_rotated'), findsNothing);
  });
  testWidgets('delete requires confirmation', (tester) async {
    final b = Backend();
    await detail(tester, b);
    await tap(tester, WebhookStrings.delete);
    expect(b.writes('delete_event_webhook'), isEmpty);
    await tap(tester, WebhookStrings.cancel);
    expect(b.created, isTrue);
    await tap(tester, WebhookStrings.delete);
    await tap(tester, WebhookStrings.delete);
    expect(b.created, isFalse);
    expect(find.text(WebhookStrings.empty), findsOneWidget);
  });
  testWidgets('test polls activity and reports result', (tester) async {
    final b = Backend();
    await detail(tester, b);
    await tap(tester, WebhookStrings.sendTest);
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
    }
    expect(find.textContaining('Test: Succeeded'), findsOneWidget);
    final count = b.polls;
    await tester.pump(const Duration(seconds: 10));
    expect(b.polls, count);
    await closeDetail(tester);
  });
  testWidgets('history paging preserves change names and expands attempts', (
    tester,
  ) async {
    final b = Backend();
    await detail(tester, b);
    await tap(tester, WebhookStrings.more);
    expect(b.page, 1);
    await tap(tester, WebhookStrings.changes);
    expect(find.textContaining('Alice'), findsOneWidget);
    await tap(tester, 'Test · Pending');
    expect(find.textContaining('· HTTP 204'), findsWidgets);
    expect(find.textContaining('${WebhookStrings.orderId} 42'), findsWidgets);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is SelectableText && widget.data == 'older-delivery',
      ),
      findsOneWidget,
    );
  });
  testWidgets('webhooks fit a narrow phone and keyboard navigation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final b = Backend();
    await draft(tester, b);
    expect(tester.takeException(), isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tap(tester, WebhookStrings.cancel);
    await tester.pumpWidget(const SizedBox.shrink());
    await detail(tester, b);
    expect(tester.takeException(), isNull);
    await closeDetail(tester);
  });
}
