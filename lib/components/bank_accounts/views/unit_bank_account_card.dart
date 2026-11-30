import 'package:fstapp/data_services/rights_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/_shared/drag_handle_dots.dart';
import 'package:festapp_core/eshop.dart';

import '../bank_account_strings.dart';
import 'bank_account_sync_status.dart';

class UnitBankAccountCard extends StatelessWidget {
  final BankAccountModel account;
  final Set<String> primaryCurrencies;
  final int index;
  final VoidCallback? onOpen;
  final int pendingPayments;
  final VoidCallback? onOpenPayments;
  final VoidCallback? onHistory;
  final VoidCallback? onUnlink;
  final VoidCallback? onMoveUp;
  final VoidCallback? onMoveDown;
  final bool reordering;
  final Widget? selection;
  final bool showSyncHelp;

  const UnitBankAccountCard({
    super.key,
    required this.account,
    required this.primaryCurrencies,
    required this.index,
    this.onOpen,
    this.pendingPayments = 0,
    this.onOpenPayments,
    this.onHistory,
    this.onUnlink,
    this.onMoveUp,
    this.onMoveDown,
    this.reordering = false,
    this.selection,
    this.showSyncHelp = true,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final canReorder =
        selection == null && RightsService.canConfigureUnitBankAccounts();
    final localizations = MaterialLocalizations.of(context);
    // Inactive buttons and a stationary tap on the drag handle belong to the
    // action area too. Active controls still handle their own gestures first.
    final actions = GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onTap: onOpen == null ? null : () {},
      child: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (selection != null) selection!,
          if (onHistory != null)
            IconButton(
              tooltip: BankAccountStrings.bankAccount,
              icon: const Icon(Icons.history),
              onPressed: onHistory,
            ),
          if (onUnlink != null)
            IconButton(
              tooltip: BankAccountStrings.unlink,
              icon: const Icon(Icons.link_off),
              onPressed: onUnlink,
            ),
          if (canReorder && (onMoveUp != null || onMoveDown != null)) ...[
            IconButton(
              tooltip: localizations.reorderItemUp,
              icon: const Icon(Icons.arrow_upward),
              onPressed: reordering ? null : onMoveUp,
            ),
            IconButton(
              tooltip: localizations.reorderItemDown,
              icon: const Icon(Icons.arrow_downward),
              onPressed: reordering ? null : onMoveDown,
            ),
          ],
          if (canReorder)
            MouseRegion(
              cursor: reordering
                  ? SystemMouseCursors.basic
                  : SystemMouseCursors.grab,
              child: ReorderableDragStartListener(
                enabled: !reordering,
                index: index,
                child: const SizedBox(
                  width: 48,
                  height: 48,
                  child: ColoredBox(
                    color: Colors.transparent,
                    child: DragHandleDots(),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
    final identity = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          account.title ?? BankAccountStrings.untitled,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        if ((account.accountNumberHumanReadable ?? account.accountNumber)
            case final number?) ...[
          const SizedBox(height: 4),
          Text(number, style: Theme.of(context).textTheme.bodyMedium),
        ],
      ],
    );
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (onOpen == null)
          identity
        else
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Row(
              children: [
                Flexible(child: identity),
                const SizedBox(width: 8),
                const Icon(Icons.chevron_right),
              ],
            ),
          ),
        BankAccountSyncStatus(account: account, showHelp: showSyncHelp),
        if (account.supportedCurrencies.isNotEmpty) ...[
          const SizedBox(height: 4),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final currency in account.supportedCurrencies)
                Tooltip(
                  message: primaryCurrencies.contains(currency)
                      ? BankAccountStrings.primaryAccountFor(currency)
                      : BankAccountStrings.backupAccountFor(currency),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: primaryCurrencies.contains(currency)
                          ? colors.primaryContainer
                          : colors.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          currency,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: primaryCurrencies.contains(currency)
                                ? colors.onPrimaryContainer
                                : colors.onSurfaceVariant,
                          ),
                        ),
                        if (primaryCurrencies.contains(currency)) ...[
                          const SizedBox(width: 4),
                          Icon(
                            Icons.star,
                            size: 12,
                            color: colors.onPrimaryContainer,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ],
        if (pendingPayments > 0)
          TextButton.icon(
            onPressed: onOpenPayments,
            icon: const Icon(Icons.inbox_outlined),
            label: Text(
              BankAccountStrings.incomingPaymentsHint(
                pendingPayments,
                Localizations.localeOf(context).toString(),
              ),
            ),
          ),
      ],
    );
    return Card(
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: colors.outlineVariant),
      ),
      child: InkWell(
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth < 420) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    details,
                    const SizedBox(height: 8),
                    Align(alignment: Alignment.centerRight, child: actions),
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: details),
                  const SizedBox(width: 12),
                  actions,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
