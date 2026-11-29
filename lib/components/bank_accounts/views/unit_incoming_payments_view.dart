import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';

import '../../_shared/common_strings.dart';
import '../../navigation/navigation_paths.dart';
import '../../navigation/root_route_navigation.dart';
import '../bank_account_strings.dart';
import '../bank_email_queue_summary.dart';
import '../supabase_bank_accounts.dart';
import 'bank_sync_email_queue.dart';

class UnitIncomingPaymentsView extends StatefulWidget {
  const UnitIncomingPaymentsView({
    super.key,
    required this.unitId,
    required this.bank,
    this.focusedAccountId,
    this.connectionSettingsAccountId,
  });

  final int unitId;
  final SupabaseBankAccounts bank;
  final int? focusedAccountId;
  final int? connectionSettingsAccountId;

  @override
  State<UnitIncomingPaymentsView> createState() => _UnitIncomingPaymentsState();
}

class _UnitIncomingPaymentsState extends State<UnitIncomingPaymentsView> {
  late Future<List<BankEmailQueueSummary>> _summary;

  @override
  void initState() {
    super.initState();
    _summary = widget.bank.getUnitEmailQueueSummary(widget.unitId);
  }

  void _refresh() {
    setState(
      () => _summary = widget.bank.getUnitEmailQueueSummary(widget.unitId),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
      future: _summary,
      builder: (context, snapshot) {
        final groups = snapshot.data ?? const <BankEmailQueueSummary>[];
        bool isFocused(BankEmailQueueSummary group) => group.accounts.any(
          (account) => account.id == widget.focusedAccountId,
        );
        final paymentGroups = [
          ...groups.where(isFocused),
          ...groups.where(
            (group) => group.pendingCount > 0 && !isFocused(group),
          ),
        ];
        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 920),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Semantics(
                          header: true,
                          child: Text(
                            BankAccountStrings.emailQueue,
                            style: Theme.of(context).textTheme.titleLarge,
                          ),
                        ),
                      ),
                      IconButton(
                        onPressed:
                            snapshot.connectionState == ConnectionState.waiting
                            ? null
                            : _refresh,
                        tooltip: CommonStrings.refresh,
                        icon: const Icon(Icons.refresh),
                      ),
                    ],
                  ),
                  if (widget.connectionSettingsAccountId case final accountId?)
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: OutlinedButton.icon(
                        onPressed: () => pushRootPath(
                          context.router.root,
                          NavigationPaths.bankConnection(
                            accountId,
                            unitId: widget.unitId,
                          ),
                        ),
                        icon: const Icon(Icons.settings_outlined),
                        label: Text(
                          BankAccountStrings.bankAccountSettingsTitle,
                        ),
                      ),
                    ),
                  if (snapshot.connectionState == ConnectionState.waiting)
                    const LinearProgressIndicator()
                  else if (snapshot.hasError)
                    Row(
                      children: [
                        Expanded(child: Text(CommonStrings.unexpectedError)),
                        TextButton(
                          onPressed: _refresh,
                          child: Text(CommonStrings.retry),
                        ),
                      ],
                    )
                  else if (paymentGroups.isEmpty)
                    Text(BankAccountStrings.emailQueueEmpty)
                  else
                    for (final group in paymentGroups)
                      Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: _BankEmailConnectionQueue(
                          key: ValueKey((
                            group.connectionId,
                            widget.focusedAccountId,
                          )),
                          bank: widget.bank,
                          accounts: group.accounts,
                          focusedAccountId: widget.focusedAccountId,
                        ),
                      ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _BankEmailConnectionQueue extends StatefulWidget {
  const _BankEmailConnectionQueue({
    super.key,
    required this.bank,
    required this.accounts,
    required this.focusedAccountId,
  });

  final SupabaseBankAccounts bank;
  final List<BankEmailQueueAccount> accounts;
  final int? focusedAccountId;

  @override
  State<_BankEmailConnectionQueue> createState() =>
      _BankEmailConnectionQueueState();
}

class _BankEmailConnectionQueueState extends State<_BankEmailConnectionQueue> {
  int? _selection;

  @override
  Widget build(BuildContext context) {
    final selected = _selection ?? widget.focusedAccountId;
    final account = widget.accounts.firstWhere(
      (account) => account.id == selected,
      orElse: () => widget.accounts.first,
    );
    final bank = widget.bank;
    final accountId = account.id;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.accounts.length > 1)
          DropdownButtonFormField<int>(
            isExpanded: true,
            initialValue: accountId,
            decoration: InputDecoration(
              labelText: BankAccountStrings.selectAccount,
            ),
            items: [
              for (final choice in widget.accounts)
                DropdownMenuItem(
                  value: choice.id,
                  child: Text(choice.label, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (value) => setState(() => _selection = value),
          ),
        BankSyncEmailQueue(
          key: ValueKey(accountId),
          title: account.label,
          accountLabel: account.label,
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
        ),
      ],
    );
  }
}
