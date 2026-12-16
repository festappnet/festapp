import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/single_data_grid/data_grid_action_confirmation.dart';
import 'package:fstapp/widgets/app_dialog.dart';

import '../db_orders.dart';
import '../models/order_model.dart';
import '../orders_strings.dart';

/// Resolve configuration without exposing the external service credentials.
Future<Future<void> Function(OrderModel)?> prepareOrderDeletion(
  BuildContext context,
  List<OrderModel> orders,
) async {
  final invoiceOrders = <int>{};
  var requiresFakturoid = false;
  for (final order in orders) {
    final deletion = await DbOrders.fakturoidDeletion(order.id!);
    if (deletion.available || deletion.required) invoiceOrders.add(order.id!);
    requiresFakturoid = requiresFakturoid || deletion.required;
  }
  if (!context.mounted) return null;
  final deleteInvoice = await showOrderDeleteDialog(
    context,
    orders: orders,
    hasFakturoid: invoiceOrders.isNotEmpty,
    requiresFakturoid: requiresFakturoid,
  );
  if (deleteInvoice == null) return null;
  return (order) => DbOrders.deleteOrder(
    order,
    deleteFakturoidInvoice: deleteInvoice && invoiceOrders.contains(order.id),
  );
}

/// Returns null when dismissed and the confirmed invoice choice otherwise.
Future<bool?> showOrderDeleteDialog(
  BuildContext context, {
  required List<OrderModel> orders,
  required bool hasFakturoid,
  bool requiresFakturoid = false,
}) {
  var deleteInvoice = false;
  return showDialog<bool>(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (context, setState) => AppAlertDialog(
        title: Text(CommonStrings.confirmRemoval),
        onClose: () => Navigator.pop(context),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: DataGridActionSummary(
                items: orders,
                message: OrdersStrings.deleteOrderNotice,
              ),
            ),
            if (hasFakturoid || requiresFakturoid)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: deleteInvoice,
                title: Text(OrdersStrings.deleteFakturoidInvoice),
                subtitle: Text(
                  requiresFakturoid
                      ? OrdersStrings.deleteCancellationInvoicesNotice
                      : OrdersStrings.deleteFakturoidInvoiceHelp,
                ),
                onChanged: (value) =>
                    setState(() => deleteInvoice = value ?? false),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(CommonStrings.storno),
          ),
          ElevatedButton(
            onPressed: requiresFakturoid && !deleteInvoice
                ? null
                : () => Navigator.pop(context, deleteInvoice),
            child: Text(CommonStrings.delete),
          ),
        ],
      ),
    ),
  );
}
