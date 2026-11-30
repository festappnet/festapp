import 'package:material_ui/material_ui.dart';

import '../../_shared/common_strings.dart';
import '../bank_account_strings.dart';
import '../bank_email_queue_summary.dart';
import '../supabase_bank_accounts.dart';
import 'bank_sync_email_queue.dart';

class BankAccountIncomingPaymentsView extends StatefulWidget {
  const BankAccountIncomingPaymentsView({
    super.key,
    required this.unitId,
    required this.accountId,
    required this.bank,
  });

  final int unitId;
  final int accountId;
  final SupabaseBankAccounts bank;

  @override
  State<BankAccountIncomingPaymentsView> createState() =>
      _BankAccountIncomingPaymentsViewState();
}

class _BankAccountIncomingPaymentsViewState
    extends State<BankAccountIncomingPaymentsView> {
  late Future<List<BankEmailQueueAccount>> _accounts;
  int? _pairingAccountId;

  @override
  void initState() {
    super.initState();
    _accounts = _load();
  }

  @override
  void didUpdateWidget(BankAccountIncomingPaymentsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.unitId != widget.unitId ||
        oldWidget.accountId != widget.accountId ||
        oldWidget.bank != widget.bank) {
      _pairingAccountId = null;
      _accounts = _load();
    }
  }

  Future<List<BankEmailQueueAccount>> _load() async {
    final accountId = widget.accountId;
    final groups = await widget.bank.getUnitEmailQueueSummary(widget.unitId);
    for (final group in groups) {
      if (group.accounts.any((account) => account.id == accountId)) {
        return group.accounts;
      }
    }
    return const [];
  }

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.all(16),
    child: FutureBuilder(
      future: _accounts,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const LinearProgressIndicator();
        }
        if (snapshot.hasError) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(CommonStrings.unexpectedError),
              TextButton(
                onPressed: () => setState(() => _accounts = _load()),
                child: Text(CommonStrings.retry),
              ),
            ],
          );
        }
        final accounts = snapshot.requireData;
        if (accounts.isEmpty) {
          return Text(BankAccountStrings.incomingPaymentsUnavailable);
        }
        final accountId = _pairingAccountId ?? widget.accountId;
        final bank = widget.bank;
        return Column(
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
                      child: Text(
                        account.label,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (value) => setState(() => _pairingAccountId = value),
              ),
              const SizedBox(height: 8),
              Text(BankAccountStrings.incomingPaymentsShared),
              const SizedBox(height: 16),
            ],
            BankSyncEmailQueue(
              key: ValueKey((widget.unitId, accountId)),
              readOnly: false,
              loadPage: (cursor) => bank.getEmailQueuePage(accountId, cursor),
              lookup: (facts, query) =>
                  bank.findEmailTargets(accountId, facts, query),
              dismiss: (row, reason) =>
                  bank.dismissEmail(accountId, row, reason),
              confirm: (row, payment, {bool notDuplicate = false}) =>
                  bank.confirmEmail(
                    accountId,
                    row,
                    payment,
                    notDuplicate: notDuplicate,
                  ),
            ),
          ],
        );
      },
    ),
  );
}
