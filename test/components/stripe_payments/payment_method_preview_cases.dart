import 'package:fstapp/widgets/dependency_material_bridge.dart';

import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/forms/models/form_editor_draft.dart';
import 'package:fstapp/components/forms/models/holder_models/form_holder.dart';
import 'package:fstapp/components/forms/models/holder_models/ticket_holder.dart';
import 'package:fstapp/components/forms/views/order_preview_screen.dart';

import '../../support/fixtures/widget_environment_fixture.dart';

const connection = '12345678-1234-4234-8234-123456789abc';
Map<String, dynamic> options() => {
  'configured': {'bank': true, 'stripe': true},
  'available': ['stripe', 'bank'],
  'supportedSurfaces': ['web'],
  'recipient': {'connectionId': connection, 'name': 'Organizer'},
  'reservationSeconds': 1860,
};
void main() {
  WidgetEnvironmentFixture.register();
  late Map<String, dynamic> catalog;
  setUpAll(() {
    catalog = jsonDecode(
      File('assets/translations/cs.json').readAsStringSync(),
    );
  });
  WidgetEnvironmentFixture env() => WidgetEnvironmentFixture(
    locale: const Locale('cs'),
    translations: catalog,
  );
  FormHolder holder() =>
      FormHolder(
          fields: [
            TicketHolder(id: 1, fieldType: 'ticket', maxTickets: 1, fields: []),
          ],
          isCardDesign: true,
        )
        ..controller = (FormHolderController(
          globalKey: GlobalKey<FormBuilderState>(),
        )..currencyCode = 'CZK');
  testWidgets(
    'A05/A07 preview submits the displayed amount, currency and recipient snapshot',
    (tester) async {
      final h = holder(), raw = options();
      int sent = 0;
      await env().pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: OrderPreviewScreen(
              formHolder: h,
              totalPrice: 123.45,
              payments: raw,
              onSendPressed: () => sent++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('123,45'), findsWidgets);
      raw['recipient']['connectionId'] = 'changed';
      h.controller!.currencyCode = 'EUR';
      await tester.ensureVisible(
        find.text(catalog['PaymentMethods']['orderAndPay']),
      );
      await tester.tap(find.text(catalog['PaymentMethods']['orderAndPay']));
      expect(sent, 1);
      expect(h.paymentMethod, 'stripe');
      expect(h.paymentAmountMinor, 12345);
      expect(h.paymentCurrency, 'CZK');
      expect(h.paymentConnectionId, connection);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'bank-only order submits without displaying a redundant payment choice',
    (tester) async {
      final h = holder();
      int sent = 0;
      await env().pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: OrderPreviewScreen(
              formHolder: h,
              totalPrice: 100,
              payments: {
                'available': ['bank'],
                'bank': {'available': true},
              },
              onSendPressed: () => sent++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(catalog['PaymentMethods']['title']), findsNothing);
      expect(find.text(catalog['PaymentMethods']['bank']), findsNothing);
      final submit = find.byType(FilledButton);
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      expect(sent, 1);
      expect(h.paymentMethod, 'bank');
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'A06 unavailable paid order cannot submit and free order has no payment choice',
    (tester) async {
      final h = holder();
      int sent = 0;
      final fixture = env();
      await fixture.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: OrderPreviewScreen(
              formHolder: h,
              totalPrice: 123.45,
              payments: {...options(), 'available': []},
              onSendPressed: () => sent++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      expect(sent, 0);
      await fixture.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: OrderPreviewScreen(
              key: const ValueKey('free'),
              formHolder: h,
              totalPrice: 0,
              payments: options(),
              onSendPressed: () => sent++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(RadioListTile<String>), findsNothing);
      await tester.ensureVisible(
        find.text(catalog['PaymentMethods']['finishFree']),
      );
      await tester.tap(find.text(catalog['PaymentMethods']['finishFree']));
      expect(sent, 1);
      expect(h.paymentMethod, isNull);
    },
  );
  Map<String, dynamic> bankAndCard() => {
    ...options(),
    'bank': {'available': true},
  };
  Future<FormHolder> confirm(
    WidgetTester tester, {
    required Map<String, dynamic> payments,
    double totalPrice = 100,
    String surface = 'web',
    String? choose,
  }) async {
    final h = holder();
    await env().pumpWidget(
      tester,
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: OrderPreviewScreen(
            formHolder: h,
            totalPrice: totalPrice,
            payments: payments,
            paymentSurface: surface,
            onSendPressed: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    if (choose != null) {
      final option = find.text(catalog['PaymentMethods'][choose]);
      await tester.ensureVisible(option);
      await tester.tap(option);
      await tester.pumpAndSettle();
    }
    final submit = find.byType(FilledButton);
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    expect(tester.takeException(), isNull);
    return h;
  }

  testWidgets(
    'bank chosen next to a ready card provider is submitted as bank',
    (tester) async {
      final h = await confirm(tester, payments: bankAndCard(), choose: 'bank');
      expect(h.paymentOrderFields('web'), {'payment_method': 'bank'});
    },
  );
  testWidgets(
    'the only method shown in an embed without a choice is still submitted',
    (tester) async {
      final h = await confirm(
        tester,
        payments: bankAndCard(),
        surface: 'embed',
      );
      expect(find.byType(RadioListTile<String>), findsNothing);
      expect(h.paymentOrderFields('embed'), {'payment_method': 'bank'});
    },
  );
  testWidgets('cash-only order submits cash', (tester) async {
    final h = await confirm(
      tester,
      payments: {
        'available': ['cash'],
        'cashEnabled': true,
        'cash': {'available': true},
        'bank': {'available': false},
      },
    );
    expect(h.paymentOrderFields('web'), {'payment_method': 'cash'});
  });
  testWidgets('card order keeps its hosted checkout fields', (tester) async {
    final h = await confirm(
      tester,
      payments: bankAndCard(),
      totalPrice: 123.45,
    );
    expect(h.paymentOrderFields('web'), {
      'payment_method': 'stripe',
      'client_capabilities': ['cash_reservations', 'no_payment_deadline'],
      'payment_type': 'full',
      'expected_payment_amount_minor': 12345,
      'expected_payment_currency': 'CZK',
      'stripe_connection_id': connection,
      'payment_surface': 'web',
    });
  });
  testWidgets('free order submits no payment method', (tester) async {
    final h = await confirm(tester, payments: bankAndCard(), totalPrice: 0);
    expect(h.paymentOrderFields('web'), isEmpty);
  });
  test('A06 editor save retains chosen configuration and excludes server availability', () {
    final draft = FormEditorDraft.fromJson({
      'id': 1,
      'data': {
        'payments': {'bankEnabled': false, 'stripeConnectionId': connection},
      },
      'payments': options(),
    });
    final saved = draft.toEditedJson();
    expect(saved.containsKey('payments'), isFalse);
    expect(saved.containsKey('data'), isFalse);
    expect(
      saved['settings']['payments']['providerConnections']['stripe'],
      connection,
    );
    expect(saved['settings']['payments']['bankEnabled'], isFalse);
  });
}
