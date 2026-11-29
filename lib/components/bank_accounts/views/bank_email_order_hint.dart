import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';

import '../../navigation/navigation_paths.dart';
import '../../navigation/root_route_navigation.dart';
import '../bank_account_strings.dart';
import '../db_bank_accounts.dart';

class BankEmailOrderHint extends StatefulWidget {
  const BankEmailOrderHint({super.key, required this.unitId});

  final int unitId;

  @override
  State<BankEmailOrderHint> createState() => _BankEmailOrderHintState();
}

class _BankEmailOrderHintState extends State<BankEmailOrderHint> {
  late Future<int> _count;

  @override
  void initState() {
    super.initState();
    _count = _load();
  }

  Future<int> _load() async {
    final groups = await DbBankAccounts.current.getUnitEmailQueueSummary(
      widget.unitId,
    );
    return groups.fold<int>(0, (count, group) => count + group.pendingCount);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _count,
    builder: (context, snapshot) {
      final count = snapshot.data ?? 0;
      if (count == 0) return const SizedBox.shrink();
      return Align(
        alignment: AlignmentDirectional.centerStart,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: TextButton.icon(
            onPressed: () async {
              await pushRootPath(
                context.router.root,
                NavigationPaths.unitIncomingPayments(widget.unitId),
              );
              if (mounted) setState(() => _count = _load());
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
