import 'package:fstapp/components/eshop/order_item_strings.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/components/forms/card_payment_strings.dart';
import 'package:fstapp/components/stripe_payments/card_refund_decision_api.dart';
import 'package:collection/collection.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:material_ui/material_ui.dart';
import 'package:festapp_core/eshop.dart';
import 'package:fstapp/components/eshop/db_eshop.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:fstapp/services/toast_helper.dart';
import 'package:fstapp/services/utilities_all.dart';
import 'package:fstapp/styles/styles_config.dart';
import 'package:fstapp/theme_config.dart';
import 'package:fstapp/components/eshop/views/search_products_screen.dart';
import 'order_update_email_dialog.dart';
import 'package:fstapp/components/eshop/views/product_info_panel.dart';
import 'package:fstapp/components/_shared/common_strings.dart';

import '../orders_strings.dart';
import '../order_detail_strings.dart';
import '../models/order_model.dart';
import 'edit_price_dialog.dart';
import 'package:fstapp/components/stripe_payments/card_refund_decision_panel.dart';

class ProductsDialog extends StatefulWidget {
  final int ticketId;
  const ProductsDialog(
      {super.key, required this.ticketId, this.loadTicket, this.refundApi});
  final Future<TicketDetailsBundle?> Function(int)? loadTicket;
  final CardRefundDecisionApi? refundApi;

  @override
  State<ProductsDialog> createState() => _ProductsDialogState();
}

class _ProductsDialogState extends State<ProductsDialog> {
  bool _loading = true;
  bool get _isProviderPayment => _bundle?.order.isProviderPayment == true;
  bool get _multipleAdmissions =>
      _bundle?.admission['registrationCombination'] != true &&
      ((_bundle?.admission['spotCount'] as int? ?? 0) > 1 ||
          _orig.where((p) => p.productTypeString == ProductModel.spotType).length > 1);
  bool get _ambiguous => _multipleAdmissions ||
      _bundle?.admission['reason'] == 'ADMISSION_DATA_AMBIGUOUS';
  bool get _canEditProducts => _canManageOrder && !_isProviderPayment &&
      _bundle!.canEditProducts && !_ambiguous && _bundle!.ticket.batch == null &&
      !{'used', 'waitlisted'}.contains(_bundle!.ticket.state);
  bool get _canManageOrder =>
      !_loading &&
      _bundle != null &&
      _bundle!.order.canEdit &&
      _bundle!.ticket.state != OrderModel.stornoState;
  TicketDetailsBundle? _bundle;
  List<ProductModel> _orig = [], _current = [];
  final _additions = <int, TicketProductAddition>{};
  int _quantity(ProductModel product) =>
      product.orderItemId == null ? _additions[product.id]?.quantity ?? 1 : 1;

  double _sumOrig = 0, _sumCur = 0;

  @override
  void initState() {
    super.initState();
    _fetch();
  }

  Future<void> _fetch() async {
    if (!mounted) return;
    setState(() => _loading = true);
    _bundle = await (widget.loadTicket ??
        DbEshop.getProductsForTicket)(widget.ticketId);
    if (!mounted) return;
    if (_bundle != null) {
      _orig =
          _bundle!.ticket.relatedProducts?.map((p) => p.copyWith()).toList() ??
              [];
      _current =
          _bundle!.ticket.relatedProducts?.map((p) => p.copyWith()).toList() ??
              [];
      _additions.clear();
      _recalc();
    }
    setState(() => _loading = false);
  }

  String _money(double amount) => Utilities.formatPrice(context, amount,
      decimalDigits: 2, currencyCode: _bundle?.order.currencyCode);

  void _recalc() {
    _sumOrig = _orig.fold(0, (s, p) => s + (p.price ?? 0));
    _sumCur = _current.fold(0, (s, p) => s + (p.price ?? 0) * _quantity(p));
  }

  Future<void> _add() async {
    if (!_canEditProducts) return;
    final added = await Navigator.of(context).push<List<TicketProductAddition>>(
      MaterialPageRoute(
        builder: (_) => SearchProductsScreen(
          ticketId: widget.ticketId,
          alreadySelected: _current,
          pendingProductIds: _additions.keys.toSet(),
        ),
      ),
    );
    if (mounted && added != null && added.isNotEmpty) {
      setState(() {
        for (final addition in added) {
          _additions[addition.product.id!] = addition;
          _current.add(addition.product);
        }
        _recalc();
      });
    }
  }

  bool _sameItem(ProductModel a, ProductModel b) =>
      (a.id, a.orderItemId) == (b.id, b.orderItemId);

  void _remove(ProductModel p) {
    if (!_canEditProducts || p.productTypeString == ProductModel.spotType) return;
    setState(() {
      _current.removeWhere((c) => _sameItem(c, p));
      if (p.orderItemId == null) _additions.remove(p.id);
      _recalc();
    });
  }

  void _addBack(ProductModel p) {
    if (!_canEditProducts || p.productTypeString == ProductModel.spotType) return;
    setState(() {
      _current.add(p.copyWith());
      _recalc();
    });
  }

  Future<void> _editPrice(ProductModel product) async {
    if (!_canEditProducts) return;
    final newPrice = await showDialog<double>(
      context: context,
      builder: (context) {
        return EditPriceDialog(initialPrice: product.price ?? 0);
      },
    );

    if (newPrice != null) {
      setState(() {
        final pIndex = _current.indexWhere((p) => _sameItem(p, product));
        if (pIndex != -1) {
          _current[pIndex] = _current[pIndex].copyWith(price: newPrice);
          _recalc();
        }
      });
    }
  }

  Future<void> _save() async {
    if (!_canEditProducts) return;
    setState(() => _loading = true);
    try {
      // The rpc call now either returns the success data or throws an exception.
      await DbEshop.updateProductsForOrder(
        widget.ticketId,
        [
          for (final product in _current)
            {
              'id': product.id,
              'price': product.price,
              if (product.orderItemId case final id?)
                'order_product_ticket_id': id
              else if (_additions[product.id] case final addition?) ...{
                'quantity': addition.quantity,
                'customization': addition.answers,
              },
            },
        ],
      );

      // If we reach here, the call was successful.
      if (mounted) {
        ToastHelper.Show(context, OrdersStrings.productsUpdateSuccess);
        _fetch(); // Refresh data
      }
    } catch (e) {
      // If the call fails, a PostgrestException will be caught here.
      if (mounted) {
        setState(() => _loading = false);
        final reason = e is PostgrestException ? e.message :
            e is StateError ? e.message : null;
        if (reason == 'ADMISSION_CHANGE_REQUIRES_COMMAND' || reason == 'ADMISSION_DATA_AMBIGUOUS') {
          ToastHelper.Show(context, OrderDetailStrings.admissionReason(reason!),
              severity: ToastSeverity.NotOk);
          await _fetch();
          return;
        }
        ExceptionHandler.handle(
          context,
          error: e,
          defaultMessage: OrdersStrings.productsUpdateFailed,
        );
      }
    }
  }

  bool get _hasUnsavedChanges =>
      _additions.isNotEmpty || !sameProductSelection(_orig, _current);

  Future<void> _showSendUpdateConfirmDialog() async {
    if (!_canManageOrder || _hasUnsavedChanges) return;
    await _fetch();
    if (!mounted || !_canManageOrder) return;
    final order = _bundle?.order;
    final payment = _bundle?.paymentInfo;
    if (order == null) return;

    final confirmed = await showOrderUpdateEmailDialog(
      context,
      email: order.data?["email"] ?? "N/A",
      changes: _bundle!.changes,
      ticketId: widget.ticketId,
      balance: (order.price ?? 0) - (payment?.paid ?? 0),
    );

    if (confirmed && mounted) {
      setState(() => _loading = true);
      try {
        await DbEshop.sendTicketOrderUpdateEmail(_bundle!.order.id!);
      } catch (e) {
        if (mounted) {
          ToastHelper.Show(context, OrdersStrings.sendEmailFailed,
              severity: ToastSeverity.NotOk);
          setState(() => _loading = false);
          await _fetch();
          return;
        }
      }
      if (mounted) {
        ToastHelper.Show(context, OrdersStrings.sendEmailSuccess);
        await _fetch();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // figure out added vs removed
    final added =
        _current.where((p) => !_orig.any((o) => _sameItem(o, p))).toList();
    final removed =
        _orig.where((p) => !_current.any((c) => _sameItem(c, p))).toList();

    // build unified list: orig items first (incl. removed), then newly added
    final allItems = [..._orig, ...added];

    final customerName = _bundle?.order.data != null
        ? "${_bundle!.order.data!["name"] ?? ""} ${_bundle!.order.data!["surname"] ?? ""}"
        : OrderItemStrings.dialogTitleFallback;

    // Combine order symbol and customer name for the title
    final dialogTitle =
        "${_bundle?.order.orderSymbol ?? ""} $customerName".trim();

    return AppAlertDialog(
      onClose: () => Navigator.of(context).pop(false),
      insetPadding: const EdgeInsets.all(16),
      titlePadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      title: Row(
        children: [
          Expanded(child: SelectableText(dialogTitle)),
        ],
      ),
      content: _loading
          ? const SizedBox(
              height: 120, child: Center(child: CircularProgressIndicator()))
          : SizedBox(
              width: StylesConfig.formMaxWidth,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_bundle != null) ...[
                      ProductInfoPanel(
                        order: _bundle!.order,
                        paymentInfo: _bundle!.paymentInfo,
                        ticket: _bundle!.ticket,
                        orderHistory: _bundle!.orderHistory,
                        onSendUpdate: !_canManageOrder || _hasUnsavedChanges
                            ? null
                            : _showSendUpdateConfirmDialog,
                      ),
                      if (_bundle!.order.id != null)
                        CardRefundDecisionPanel(
                          orderId: _bundle!.order.id!,
                          allowEdit: _canManageOrder && !_hasUnsavedChanges,
                          onChanged: _fetch,
                          api: widget.refundApi,
                        ),
                      if (_isProviderPayment)
                        Padding(
                          padding: const EdgeInsets.only(top: 16),
                          child: Text(
                              CardPaymentStrings.text('productsImmutable')),
                        ),
                      if (_ambiguous)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(OrderDetailStrings.admissionReason(
                            'ADMISSION_DATA_AMBIGUOUS', multiple: _multipleAdmissions)),
                        ),
                      if (_ambiguous)
                        for (final place in (_bundle!.admission['recordedPlaces'] as List? ?? []).whereType<String>())
                          Text(OrderDetailStrings.recordedPlace(place)),
                      const Divider(height: 32),
                    ],
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      spacing: 12, runSpacing: 8,
                      children: [
                        _buildTotalColumn(
                            OrdersStrings.originalPrice, _sumOrig),
                        _buildTotalColumn(OrdersStrings.currentPrice, _sumCur),
                        _buildChangeColumn(),
                      ],
                    ),
                    const SizedBox(height: 16),
                    if (allItems.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 24.0),
                        child: SelectableText(OrdersStrings.noProducts),
                      )
                    else
                      ListView.separated(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        itemCount: allItems.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 8),
                        itemBuilder: (_, i) {
                          final p = allItems[i];
                          final pCurrent =
                              _current.firstWhereOrNull((c) => _sameItem(c, p));
                          final pOrig =
                              _orig.firstWhereOrNull((o) => _sameItem(o, p));

                          final isAdded = added.any((x) => _sameItem(x, p));
                          final isRemoved = removed.any((x) => _sameItem(x, p));
                          final isPriceChanged = !isAdded &&
                              !isRemoved &&
                              pCurrent != null &&
                              pOrig != null &&
                              pCurrent.price != pOrig.price;

                          final priceText = isAdded
                              ? "+${_money((pCurrent?.price ?? 0) * _quantity(p))}"
                              : isRemoved
                                  ? "-${_money(p.price ?? 0)}"
                                  : isPriceChanged
                                      ? "${_money(pCurrent.price ?? 0)} (${_money(pOrig.price ?? 0)})"
                                      : _money(p.price ?? 0);

                          final priceColor = isAdded
                              ? Colors.green
                              : isRemoved
                                  ? Colors.red
                                  : isPriceChanged
                                      ? Colors.orange.shade700
                                      : null;

                          return Card(
                            color: isAdded
                                ? Colors.green
                                    .withOpacityUniversal(context, 0.05)
                                : isRemoved
                                    ? Colors.red
                                        .withOpacityUniversal(context, 0.05)
                                    : isPriceChanged
                                        ? Colors.orange
                                            .withOpacityUniversal(context, 0.05)
                                        : null,
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8)),
                            elevation: 1,
                            child: ListTile(
                              title: SelectableText(_quantity(p) > 1
                                  ? '${p.title ?? ""} × ${_quantity(p)}'
                                  : p.title ?? ""),
                              subtitle: SelectableText(
                                  p.productTypeTitleString ?? ""),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  SelectableText(
                                    priceText,
                                    style: TextStyle(
                                        fontWeight: FontWeight.bold,
                                        color: priceColor),
                                  ),
                                  const SizedBox(width: 8),
                                  if (!isRemoved && !_isProviderPayment && !_ambiguous)
                                    IconButton(
                                      icon: const Icon(Icons.edit_outlined),
                                      tooltip: OrdersStrings.editPriceTooltip,
                                      onPressed:
                                          !_canEditProducts || pCurrent == null
                                              ? null
                                              : () => _editPrice(pCurrent),
                                    ),
                                  if (!_isProviderPayment && !_ambiguous && p.productTypeString != ProductModel.spotType)
                                    IconButton(
                                      icon: Icon(isRemoved
                                          ? Icons.add
                                          : Icons.delete_outline),
                                      tooltip: isRemoved
                                          ? OrdersStrings.addBackTooltip
                                          : OrdersStrings.removeTooltip,
                                      onPressed: !_canEditProducts
                                          ? null
                                          : () => isRemoved
                                              ? _addBack(p)
                                              : _remove(p),
                                    ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    const SizedBox(height: 12),
                    if (!_isProviderPayment && !_ambiguous)
                      Align(
                        alignment: Alignment.centerRight,
                        child: ElevatedButton.icon(
                          onPressed: _canEditProducts ? _add : null,
                          icon: const Icon(Icons.add_shopping_cart),
                          label: Text(OrdersStrings.addProductsButton),
                        ),
                      ),
                  ],
                ),
              ),
            ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(CommonStrings.storno),
        ),
        if (!_isProviderPayment && !_ambiguous)
          ElevatedButton(
            onPressed: _canEditProducts && _hasUnsavedChanges ? _save : null,
            child: Text(CommonStrings.save),
          ),
      ],
    );
  }

  Widget _buildTotalColumn(String label, double sum) {
    return Column(
      children: [
        SelectableText(label,
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        SelectableText(_money(sum)),
      ],
    );
  }

  Widget _buildChangeColumn() {
    final diff = _sumCur - _sumOrig;
    Color? color;
    String text;
    if (diff > 0) {
      color = Colors.green;
      text = "+${_money(diff)}";
    } else if (diff < 0) {
      color = Colors.red;
      text = _money(diff);
    } else {
      text = _money(diff);
    }

    return Column(
      children: [
        SelectableText(OrdersStrings.priceChange,
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        SelectableText(
          text,
          style: color != null
              ? TextStyle(color: color, fontWeight: FontWeight.bold)
              : const TextStyle(fontWeight: FontWeight.bold),
        ),
      ],
    );
  }
}
