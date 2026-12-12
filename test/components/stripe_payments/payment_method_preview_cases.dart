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
import 'package:fstapp/components/forms/waitlist_commands.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../support/fixtures/client_command_response_fixture.dart';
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
  const capabilities = [
    'cash_reservations',
    'no_payment_deadline',
    'form_pages_v1',
    'product_buyer_fields_v1',
    'contribution_v1',
    'contribution_settings_v1',
    'contribution_currency_settings_v1',
  ];
  Future<FormHolder> confirm(
    WidgetTester tester, {
    required Map<String, dynamic> payments,
    double totalPrice = 100,
    String surface = 'web',
    String? choose,
    String? paymentType,
  }) async {
    final h = holder()..paymentType = paymentType;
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

  // The same merge FormPage._sendOrder applies to the mounted form answers
  // before sending a checkout or a waitlist offer acceptance.
  Map<String, dynamic> order(FormHolder h, String surface) =>
      {'form': 'form-key', 'email': 'buyer@example.test'}
        ..addAll(h.orderSubmissionFields(surface));

  testWidgets(
    'bank chosen next to a ready card provider is submitted as bank',
    (tester) async {
      final h = await confirm(
        tester,
        payments: bankAndCard(),
        choose: 'bank',
        paymentType: 'deposit',
      );
      expect(order(h, 'web'), {
        'form': 'form-key',
        'email': 'buyer@example.test',
        'payment_type': 'deposit',
        'payment_method': 'bank',
        'client_capabilities': capabilities,
      });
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
      expect(order(h, 'embed'), {
        'form': 'form-key',
        'email': 'buyer@example.test',
        'payment_type': 'full',
        'payment_method': 'bank',
        'client_capabilities': capabilities,
      });
    },
  );
  testWidgets('cash-only order declares cash reservation support', (
    tester,
  ) async {
    final h = await confirm(
      tester,
      payments: {
        'available': ['cash'],
        'cashEnabled': true,
        'cash': {'available': true},
        'bank': {'available': false},
      },
    );
    expect(order(h, 'web'), {
      'form': 'form-key',
      'email': 'buyer@example.test',
      'payment_type': 'full',
      'payment_method': 'cash',
      'client_capabilities': capabilities,
    });
  });
  testWidgets('card order keeps hosted fields and forces full payment', (
    tester,
  ) async {
    final h = await confirm(
      tester,
      payments: bankAndCard(),
      totalPrice: 123.45,
      paymentType: 'deposit',
    );
    expect(order(h, 'web'), {
      'form': 'form-key',
      'email': 'buyer@example.test',
      'payment_type': 'full',
      'payment_method': 'stripe',
      'client_capabilities': capabilities,
      'expected_payment_amount_minor': 12345,
      'expected_payment_currency': 'CZK',
      'stripe_connection_id': connection,
      'payment_surface': 'web',
    });
  });
  testWidgets('free order declares capabilities without a payment method', (
    tester,
  ) async {
    final h = await confirm(tester, payments: bankAndCard(), totalPrice: 0);
    expect(order(h, 'web'), {
      'form': 'form-key',
      'email': 'buyer@example.test',
      'payment_type': 'full',
      'client_capabilities': capabilities,
    });
  });
  test('waitlist offer acceptance sends the same checkout fields', () async {
    // As confirmed by the preview for bank chosen next to a card provider.
    final h = holder()
      ..paymentType = 'full'
      ..paymentMethod = 'bank';
    final sent = <Map<String, dynamic>>[];
    final client = SupabaseClient(
      'https://example.test',
      'test-key',
      authOptions: const AuthClientOptions(autoRefreshToken: false),
      httpClient: MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        sent.add(body);
        return http.Response(
          jsonEncode(
            commandResponseFixture(body['commandId'], data: {'code': 200}),
          ),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);
    final details = order(h, 'web');
    await WaitlistCommands(client).accept(
      offerId: 'offer',
      token: 'capability',
      ticketIds: [1],
      orderDetails: details,
    );
    expect(sent.single['orderDetails'], details);
    expect(sent.single['orderDetails']['payment_method'], 'bank');
    expect(sent.single['orderDetails']['client_capabilities'], capabilities);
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
