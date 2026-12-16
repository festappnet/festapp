import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/single_data_grid/data_grid_action_confirmation.dart';
import 'package:fstapp/services/dialog_helper.dart';
import '../db_orders.dart';
import '../models/order_model.dart';
import '../orders_strings.dart';

/// Resolve configuration without exposing the external service credentials.
Future<Future<void> Function(OrderModel)?> prepareOrderDeletion(
    BuildContext context, List<OrderModel> orders) async {
  final optionalInvoices = <int>{};
  final requiredInvoices = <int>{};
  for (final order in orders) {
    final deletion = await DbOrders.fakturoidDeletion(order.id!);
    if (deletion.required) {
      requiredInvoices.add(order.id!);
    } else if (deletion.available) {
      optionalInvoices.add(order.id!);
    }
  }
  if (!context.mounted) return null;
  final deleteInvoice = await showOrderDeleteDialog(
    context,
    orders: orders,
    hasFakturoid: optionalInvoices.isNotEmpty,
    requiresFakturoid: requiredInvoices.isNotEmpty,
  );
  if (deleteInvoice == null) return null;
  return (order) => DbOrders.deleteOrder(
    order,
    deleteFakturoidInvoice: requiredInvoices.contains(order.id) ||
        (deleteInvoice && optionalInvoices.contains(order.id)),
  );
}

/// null cancels; false deletes only orders; true includes eligible invoices.
Future<bool?> showOrderDeleteDialog(BuildContext context,
    {
      required List<OrderModel> orders,
      required bool hasFakturoid,
      bool requiresFakturoid = false,
    }) async {
  var deleteInvoice = false;
  final confirmed = await DialogHelper.showConfirmationDialogRich(
    context: context,
    title: CommonStrings.confirmRemoval,
    confirmButtonText: CommonStrings.delete,
    content: StatefulBuilder(
        builder: (context, setState) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: DataGridActionSummary(
                    items: orders,
                    message: OrdersStrings.deleteOrderNotice,
                  ),
                ),
                if (requiresFakturoid)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(OrdersStrings.deleteCancellationInvoicesNotice),
                  ),
                if (hasFakturoid)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: deleteInvoice,
                    title: Text(OrdersStrings.deleteFakturoidInvoice),
                    subtitle: Text(OrdersStrings.deleteFakturoidInvoiceHelp),
                    onChanged: (value) =>
                        setState(() => deleteInvoice = value ?? false),
                  ),
              ],
            )),
  );
  return confirmed ? deleteInvoice : null;
}
