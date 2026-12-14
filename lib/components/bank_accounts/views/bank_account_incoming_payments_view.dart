import 'package:material_ui/material_ui.dart';

import '../bank_account_strings.dart';
import '../bank_email_queue_summary.dart';
import '../supabase_bank_accounts.dart';
import 'bank_sync_email_queue.dart';

class BankAccountIncomingPaymentsView extends StatefulWidget {
  const BankAccountIncomingPaymentsView({
    super.key,
    required this.accountId,
    required this.accounts,
    required this.bank,
    this.onEmpty,
  });

  final int accountId;
  final List<BankEmailQueueAccount> accounts;
  final SupabaseBankAccounts bank;
  final ValueChanged<String?>? onEmpty;

  @override
  State<BankAccountIncomingPaymentsView> createState() =>
      _BankAccountIncomingPaymentsViewState();
}

class _BankAccountIncomingPaymentsViewState
    extends State<BankAccountIncomingPaymentsView> {
  int? _pairingAccountId;

  @override
  Widget build(BuildContext context) {
    final accounts = widget.accounts;
    final accountId = _pairingAccountId ?? widget.accountId;
    final bank = widget.bank;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (accounts.length > 1) ...[
            DropdownButtonFormField<int>(
              key: ValueKey(widget.accountId),
              isExpanded: true,
              initialValue: accountId,
              decoration: InputDecoration(
                labelText: BankAccountStrings.incomingPaymentsPairingAccount,
              ),
              items: [
                for (final account in accounts)
                  DropdownMenuItem(
                    value: account.id,
                    child: Text(account.label, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (value) => setState(() => _pairingAccountId = value),
            ),
            const SizedBox(height: 8),
            Text(BankAccountStrings.incomingPaymentsShared),
            const SizedBox(height: 16),
          ],
          BankSyncEmailQueue(
            key: ValueKey((widget.accountId, accountId)),
            readOnly: false,
            loadPage: (cursor) => bank.getEmailQueuePage(accountId, cursor),
            lookup: (facts, query) =>
                bank.findEmailTargets(accountId, facts, query),
            dismiss: (row, reason) => bank.dismissEmail(accountId, row, reason),
            confirm: (row, payment, {bool notDuplicate = false}) =>
                bank.confirmEmail(
                  accountId,
                  row,
                  payment,
                  notDuplicate: notDuplicate,
                ),
            onEmpty: widget.onEmpty,
          ),
        ],
      ),
    );
  }
}
