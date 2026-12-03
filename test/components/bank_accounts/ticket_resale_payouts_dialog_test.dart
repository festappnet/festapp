import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/bank_accounts/supabase_bank_accounts.dart';
import 'package:fstapp/components/bank_accounts/views/ticket_resale_payouts_dialog.dart';
import 'package:fstapp/components/eshop/views/bank_transfer_instructions_view.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../support/fixtures/widget_environment_fixture.dart';

void main() {
  WidgetEnvironmentFixture.register();
  final environment = WidgetEnvironmentFixture(
    locale: const Locale('cs'),
    translations: jsonDecode(
      File('assets/translations/cs.json').readAsStringSync(),
    ) as Map<String, dynamic>,
  );

  testWidgetsWithEnvironment(
    () => environment,
    'opens the shared QR for a pending payout and hides it after settlement',
    (tester) async {
      final bank = _Bank();
      await environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: TicketResalePayoutsDialog(accountId: 42, bank: bank),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.qr_code));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(tester.takeException(), isNull);

      const payload =
          'SPD*1.0*ACC:CZ6508000000192000145399*AM:500.00*CC:CZK*MSG:RF71TP2';
      bank.instructions.complete({..._Bank.payout, 'payload': payload});
      await tester.pumpAndSettle();
      expect(find.byType(QrImageView), findsOneWidget);
      final view = tester.widget<BankTransferInstructionsView>(
        find.byType(BankTransferInstructionsView),
      );
      expect(view.instructions['payload'], payload);

      await tester.tap(find.byIcon(Icons.close).last);
      await tester.pumpAndSettle();
      bank.settled = true;
      await tester.tap(find.byIcon(Icons.refresh));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.qr_code), findsNothing);
    },
  );
}

class _Bank implements SupabaseBankAccounts {
  static const payout = {
    'transferId': '2c87c8d4-6558-4e3c-891c-451c946af33a',
    'amount': '500.00',
    'currency': 'CZK',
    'reference': 'RF71TP2',
    'recipientIban': 'CZ6508000000192000145399',
    'recipientName': 'Jana Nováková',
  };
  final instructions = Completer<Map<String, dynamic>>();
  bool settled = false;

  @override
  Future<List<Map<String, dynamic>>> getTicketResalePayouts(
    int accountId,
  ) async => [
    {...payout, 'status': settled ? 'settled' : 'pending'},
  ];

  @override
  Future<List<Map<String, dynamic>>> getTicketResaleFinanceReviews(
    int accountId,
  ) async => [];

  @override
  Future<Map<String, dynamic>> getTicketResalePayoutInstructions(
    int accountId,
    String transferId,
  ) {
    expect(accountId, 42);
    expect(transferId, payout['transferId']);
    return instructions.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
