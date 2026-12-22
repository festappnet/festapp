import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/email_delivery/email_delivery_history.dart';
import 'package:fstapp/components/email_delivery/email_delivery_model.dart';
import 'package:fstapp/components/email_delivery/email_delivery_status_help.dart';
import 'package:fstapp/components/eshop/order_detail_strings.dart';
import 'package:fstapp/theme_config.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';

import '../../support/fixtures/widget_environment_fixture.dart';

void main() {
  WidgetEnvironmentFixture.register();
  setUpAll(() async {
    if (Platform.environment['FESTAPP_EMAIL_CAPTURE_DIR'] == null) return;
    await (FontLoader('Futura')
          ..addFont(rootBundle.load('fonts/Futura PT Book.ttf'))
          ..addFont(rootBundle.load('fonts/Futura PT Medium.ttf')))
        .load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  });

  Map<String, dynamic> row(
    int id,
    String state, {
    String kind = 'order_reminder',
    String? error,
    bool submitted = false,
  }) => {
    'id': id,
    'message_id': 'message-$id',
    'order_id': 42,
    'message_kind': kind,
    'state': state,
    'last_error': error,
    if (submitted) 'accepted_at': '2026-10-11T13:56:00Z',
    'recipient': 'host@example.invalid',
    'created_at': '2026-10-11T12:43:00Z',
  };

  Future<void> open(
    WidgetTester tester,
    Widget child, {
    bool dark = false,
  }) async {
    await tester.binding.setSurfaceSize(const Size(420, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final environment = WidgetEnvironmentFixture(
      locale: const Locale('cs'),
      translations: jsonDecode(
        File('assets/translations/cs.json').readAsStringSync(),
      ),
    );
    await environment.pumpWidget(
      tester,
      RepaintBoundary(
        key: const ValueKey('email-capture'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          locale: const Locale('cs'),
          supportedLocales: const [Locale('cs')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          themeMode: dark ? ThemeMode.dark : ThemeMode.light,
          theme: ThemeConfig.theme(brightness: Brightness.light),
          darkTheme: ThemeConfig.theme(brightness: Brightness.dark),
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(body: child),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> capture(WidgetTester tester, String name) async {
    final directory = Platform.environment['FESTAPP_EMAIL_CAPTURE_DIR'];
    if (directory == null) return;
    await tester.runAsync(() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const ValueKey('email-capture')),
      );
      final picture = await boundary.toImage(pixelRatio: 1);
      final bytes = await picture.toByteData(format: ui.ImageByteFormat.png);
      Directory(directory).createSync(recursive: true);
      File('$directory/$name.png')
          .writeAsBytesSync(bytes!.buffer.asUint8List());
      picture.dispose();
    });
  }

  testWidgets(
    'order timeline omits only unsent superseded reminder schedules and retains audit rows',
    (tester) async {
      final rows = [
        row(7, 'cancelled', error: 'reminder_superseded'),
        row(6, 'accepted', submitted: true),
        row(5, 'cancelled', error: 'reminder_superseded'),
        row(4, 'open', kind: 'order_confirmation', submitted: true),
        row(3, 'dead'),
        row(2, 'cancelled', kind: 'order_tickets'),
        row(1, 'cancelled', error: 'reminder_superseded', submitted: true),
        {
          ...row(0, 'expired', kind: 'custom'),
          'customer_change': true,
          'delivery': {
            'reason': 'capacity_expired',
            'state_at': '2026-10-11T13:56:00Z',
          },
        },
      ];
      Future<dynamic> read(String name, Map<String, dynamic> args) async {
        if (name == 'get_order_email_summary') {
          return {
            'unenqueued_changes': [
              {
                'created_at': '2026-10-11T13:58:00Z',
                'reason': 'email_recipient',
              },
            ],
          };
        }
        expect(name, 'get_email_delivery_page');
        expect(args['p_order'], 42);
        return rows;
      }

      final audit = await EmailDeliveryModel.loadHistory(read, {'p_order': 42});
      expect(audit.length, 8);
      expect(audit.where((m) => m.isSupersededReminderPlan).length, 2);
      await open(
        tester,
        SingleChildScrollView(
          child: EmailDeliveryTimeline(occasionId: 71, orderId: 42, read: read),
        ),
      );
      expect(find.byType(ExpansionTile), findsNWidgets(6));
      expect(find.text('Výzva ke změně objednávky'), findsNWidgets(2));
      expect(find.textContaining('Nezařazeno'), findsOneWidget);
      expect(find.textContaining('Při čekání na kapacitu služby'), findsOneWidget);
      expect(find.text('Připomínka platby'), findsNWidgets(3));
      expect(find.textContaining('Zrušeno'), findsNWidgets(2));
      expect(
        find.textContaining('Zprávu se nepodařilo odeslat'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await capture(tester, 'timeline');
    },
  );

  testWidgets(
    'order email history sorts messages and events by the actual timestamps',
    (tester) async {
      const created = '2026-12-12T06:46:22Z';
      const opened = '2026-12-13T06:47:04Z';
      const openedLabel = 'Zaznamenáno otevření';
      await open(
        tester,
        EmailDeliveryTimeline(
          occasionId: 71,
          orderId: 42,
          read: (name, args) async {
            if (name == 'get_email_delivery_page') {
              return [
                {
                  ...row(2, 'delivery', kind: 'order_confirmation'),
                  'created_at': created,
                },
                {...row(1, 'open'), 'created_at': created, 'opened_at': opened},
              ];
            }
            expect(name, 'get_email_delivery_detail');
            return {
              'message': {'state': 'open', 'opened_at': opened},
              'attempts': [
                {'state': 'not_accepted'},
                {'state': 'accepted', 'at': '2026-12-13T06:47:01.845Z'},
              ],
              'events': [
                {'type': 'open', 'at': opened},
                {'type': 'delivery', 'at': '2026-12-13T06:47:02.587Z'},
                {'type': 'send', 'at': '2026-12-13T07:47:01.671+01:00'},
              ],
            };
          },
        ),
      );

      expect(
        find.textContaining('$openedLabel · 13. 12. 2026'),
        findsOneWidget,
      );
      expect(find.textContaining('12. 12. 2026'), findsNothing);
      expect(
        find.text(
          'host@example.invalid · Doručeno poštovnímu serveru příjemce',
        ),
        findsOneWidget,
      );
      final reminder = find.text('Připomínka platby');
      expect(
        tester.getTopLeft(reminder).dy,
        lessThan(tester.getTopLeft(find.text('Potvrzení objednávky')).dy),
      );

      await tester.tap(reminder);
      await tester.pumpAndSettle();
      expect(find.text(openedLabel), findsNothing);
      expect(
        find.textContaining('$openedLabel - 13. 12. 2026'),
        findsOneWidget,
      );
      final detailRows = [
        find.textContaining('Přijato poskytovatelem - '),
        find.textContaining('Odesláno. Doručení zatím nepotvrzeno. - '),
        find.textContaining('Doručeno poštovnímu serveru příjemce - '),
        find.textContaining('$openedLabel - '),
        find.text('Poskytovatel zprávu nepřijal'),
      ];
      final positions = detailRows.map((row) => tester.getTopLeft(row).dy);
      expect(positions, orderedEquals(positions.toList()..sort()));
    },
  );

  testWidgets(
    'superseded schedule remains reachable through an explicit message target',
    (tester) async {
      await open(
        tester,
        EmailDeliveryTimeline(
          occasionId: 71,
          orderId: 42,
          messageId: 'message-1',
          read: (name, args) async {
            if (name == 'get_email_delivery_page')
              return [row(1, 'cancelled', error: 'reminder_superseded')];
            expect(name, 'get_email_delivery_detail');
            return {
              'message': {'tracking_policy': 'disabled'},
              'attempts': [],
              'events': [],
            };
          },
        ),
      );
      expect(find.byType(ExpansionTile), findsOneWidget);
      expect(find.textContaining('Zrušeno'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final dark in [false, true]) {
    testWidgets('visual tooltip uses actual grid icons dark=$dark', (
      tester,
    ) async {
      await open(
        tester,
        Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Row(
              children: [
                EmailDeliveryStatusHelp(
                  label: OrderDetailStrings.text('vyznam_stavu_a_diagnostiky'),
                  message: OrderDetailStrings.text('email_status_help'),
                  note: OrderDetailStrings.text(
                    'doruceni_postovnimu_serveru_neoveruje_totoznost_ani_precteni_otevreni_a_kliknuti_mohou_vzniknout_automaticky',
                  ),
                ),
                Expanded(
                  child: Text(
                    OrderDetailStrings.text('vyznam_stavu_a_diagnostiky'),
                  ),
                ),
              ],
            ),
          ),
        ),
        dark: dark,
      );
      await tester.tap(find.byIcon(Icons.info_outline));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('email-delivered-check')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('email-opened-checks')), findsOneWidget);
      expect(find.byIcon(Icons.forward_to_inbox), findsOneWidget);
      expect(find.byIcon(Icons.mark_email_unread_outlined), findsNWidgets(2));
      expect(find.textContaining('Zaznamenáno otevření'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await capture(tester, 'legend-${dark ? 'dark' : 'light'}');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
