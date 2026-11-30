import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';

import '../../navigation/navigation_paths.dart';
import '../../navigation/root_route_navigation.dart';
import '../bank_account_strings.dart';
import '../bank_email_queue_summary.dart';
import '../db_bank_accounts.dart';

class BankEmailOrderHint extends StatefulWidget {
  const BankEmailOrderHint({super.key, required this.unitId});

  final int unitId;

  @override
  State<BankEmailOrderHint> createState() => _BankEmailOrderHintState();
}

class _BankEmailOrderHintState extends State<BankEmailOrderHint> {
  late Future<List<BankEmailQueueSummary>> _groups;

  @override
  void initState() {
    super.initState();
    _groups = _load();
  }

  @override
  void didUpdateWidget(BankEmailOrderHint oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.unitId != widget.unitId) _groups = _load();
  }

  Future<List<BankEmailQueueSummary>> _load() async {
    final groups = await DbBankAccounts.current.getUnitEmailQueueSummary(
      widget.unitId,
    );
    return groups
        .where((group) => group.pendingCount > 0 && group.accounts.isNotEmpty)
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _groups,
    builder: (context, snapshot) {
      final groups = snapshot.data;
      if (snapshot.connectionState != ConnectionState.done ||
          groups == null ||
          groups.isEmpty) {
        return const SizedBox.shrink();
      }
      final count = groups.fold<int>(
        0,
        (count, group) => count + group.pendingCount,
      );
      final unitId = widget.unitId;
      final path = groups.length == 1
          ? NavigationPaths.bankIncomingPayments(
              unitId,
              groups.single.accounts.first.id,
            )
          : NavigationPaths.unitBankAccounts(unitId);
      return Align(
        alignment: AlignmentDirectional.centerStart,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: TextButton.icon(
            onPressed: () async {
              await pushRootPath(context.router.root, path);
              if (mounted) setState(() => _groups = _load());
            },
            icon: const Icon(Icons.inbox_outlined),
            label: Text(
              BankAccountStrings.incomingPaymentsHint(
                count,
                Localizations.localeOf(context).toString(),
              ),
            ),
          ),
        ),
      );
    },
  );
}
