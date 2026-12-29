import 'package:festapp_core/formatting.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../widgets/app_dialog.dart';
import '../../_shared/common_strings.dart';
import '../../bank_accounts/views/unit_bank_accounts_screen.dart';
import '../../forms/payment_method_strings.dart';
import '../cancellation/cancellation_api.dart';
import '../cancellation/cancellation_refund_options.dart';
import '../cancellation/cancellation_strings.dart';
import '../db_eshop.dart';
import '../db_orders.dart';
import '../models/payment_refund_recipient.dart';
import '../orders_strings.dart';
import '../payment_operation_strings.dart';
import 'order_payment_bank_options.dart';
import 'payment_operation_dialog.dart';
import 'search_transactions_dialog.dart';

/// Both the grid and order detail enter through the same authorized read.
Future<bool?> showOrderPaymentOperationDialog(
  BuildContext context, {
  required int orderId,
  required int unitId,
  bool refund = false,
  String? cancellationCase,
  int? cancellationRevision,
  String? initialRefundAmount,
}) => showDialog<bool>(
  context: context,
  builder: (_) => _PaymentOperationFlow(
    orderId: orderId,
    unitId: unitId,
    refund: refund,
    cancellationCase: cancellationCase,
    cancellationRevision: cancellationRevision,
    initialRefundAmount: initialRefundAmount,
  ),
);

class _PaymentOperationFlow extends StatefulWidget {
  const _PaymentOperationFlow({
    required this.orderId,
    required this.unitId,
    required this.refund,
    this.cancellationCase,
    this.cancellationRevision,
    this.initialRefundAmount,
  });
  final int orderId, unitId;
  final bool refund;
  final String? cancellationCase, initialRefundAmount;
  final int? cancellationRevision;
  @override
  State<_PaymentOperationFlow> createState() => _PaymentOperationFlowState();
}

class _PaymentOperationFlowState extends State<_PaymentOperationFlow> {
  GetTransactionsForOrderResponse? _data;
  Map<String, dynamic>? _pendingPayload;
  late final _api = CancellationApi(Supabase.instance.client);
  CancellationData? _cancellation;
  List<CancellationRefundOption> _options = const [];
  CancellationRefundOption? _selected;
  bool _historyOnly = false;
  bool _additional = false;
  num _additionalAvailable = 0;
  late bool _refund = widget.refund;
  bool _loading = true, _loadFailed = false, _refreshing = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final pending = await DbOrders.pendingPaymentOperation(widget.orderId);
      final data = await DbEshop.getTransactionsForOrder(widget.orderId);
      if (!mounted) return;
      final refund =
          widget.cancellationCase != null ||
          (pending != null
              ? pending['operation'] != 'record_payment'
              : widget.refund);
      final allowed =
          pending != null ||
          (refund
              ? data?.paymentOperations.canOpenRefund == true
              : data?.paymentOperations.canAddPayment == true);
      // A retry must reuse the original command. A pending transfer opens its
      // existing instructions before offering any new refund.
      CancellationData? cancellation;
      final reopen =
          data?.paymentOperations.requests.any(
            (request) =>
                const {
                  'pending',
                  'action_required',
                  'processing',
                  'unknown',
                }.contains(request['status']) &&
                (request['canReopen'] == true || request['canCancel'] == true),
          ) ??
          false;
      if (refund &&
          allowed &&
          pending == null &&
          !reopen &&
          widget.cancellationCase == null &&
          data?.paymentInfo?.isProvider == false) {
        final current = await _api.context(widget.orderId);
        if (!mounted) return;
        if ((current['cases'] as List).isNotEmpty) cancellation = current;
      }
      final options = cancellation == null
          ? const <CancellationRefundOption>[]
          : cancellationRefundOptions(cancellation);
      final additional =
          cancellation?['additionalRefundAvailable'] as num? ?? 0;
      setState(() {
        _additionalAvailable = additional;
        _additional = options.isEmpty && additional > 0;
        _cancellation = cancellation;
        _options = options;
        _historyOnly =
            refund &&
            options.isEmpty &&
            !_additional &&
            (cancellation != null
                ? data!.paymentOperations.canViewHistory
                : pending == null &&
                      !reopen &&
                      widget.cancellationCase == null &&
                      data?.paymentOperations.refundHistoryOnly == true);
        _selected = options.length == 1 && options.single.amount > 0
            ? options.single
            : null;
        _refund = refund;
        _pendingPayload = pending;
        _data = allowed && data?.paymentInfo?.currencyCode != null
            ? data
            : null;
        _loading = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadFailed = true;
        });
      }
    }
  }

  Future<void> _configure() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          appBar: AppBar(
            title: Text(PaymentMethodStrings.text('configureBank')),
          ),
          body: UnitBankAccountsScreen(
            unitId: _data!.actions.unitId ?? widget.unitId,
          ),
        ),
      ),
    );
    if (!mounted) return;
    setState(() => _refreshing = true);
    try {
      final updated = await DbEshop.getTransactionsForOrder(widget.orderId);
      if (mounted && updated != null) {
        setState(() {
          _data = updated;
        });
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _search(int account, {required bool readOnly}) async {
    final changed = await showDialog<bool>(
      context: context,
      builder: (_) => SearchTransactionsDialog(
        paymentInfoId: _data!.paymentInfo!.id!,
        bankAccount: account,
        unitId: _data!.actions.unitId ?? widget.unitId,
        readOnly: readOnly,
      ),
    );
    if (mounted && changed == true) Navigator.of(context).pop(true);
  }

  Widget _chooseCase() {
    String t(String key) => CancellationStrings.text(context, key);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final currency = _data!.paymentInfo!.currencyCode!;
    return AppAlertDialog(
      title: Text(
        _options.length > 1
            ? t('refundChoose')
            : PaymentOperationStrings.text('refund'),
      ),
      scrollable: true,
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_options.isEmpty) Text(t('refundNothingAvailable')),
            for (final option in _options) ...[
              if (option != _options.first) const Divider(height: 32),
              Text(
                [
                  if (option.effectiveAt case final date?)
                    DateFormat.yMd(locale).add_jm().format(date.toLocal()),
                  CancellationStrings.places(context, option.placeCount),
                ].join(' · '),
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              if (option.amount > 0)
                FilledButton(
                  onPressed: () => setState(() => _selected = option),
                  child: Text(
                    '${t('prepareRefund')} · ${formatExactDisplayNumber(option.amount.toString(), locale: locale)} $currency',
                  ),
                ),
            ],
          ],
        ),
      ),
      actions: [
        if (_additionalAvailable > 0)
          TextButton(
            onPressed: () => setState(() => _additional = true),
            child: Text(t('refundAdditional')),
          ),
        if (_data!.paymentOperations.requests.any(
          (r) => r['canCorrect'] == true,
        ))
          TextButton(
            onPressed: () => setState(() => _historyOnly = true),
            child: Text(PaymentOperationStrings.text('correctRefund')),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(CommonStrings.close),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading || _loadFailed || _data == null) {
      return AppAlertDialog(
        onClose: () => Navigator.of(context).pop(),
        title: Text(
          _refund
              ? PaymentOperationStrings.text('refund')
              : OrdersStrings.addCashPaymentTitle,
        ),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_loading) ...[
                const LinearProgressIndicator(),
                const SizedBox(height: 12),
                Text(CommonStrings.loading),
              ] else
                Text(
                  PaymentOperationStrings.text(
                    _loadFailed ? 'loadFailed' : 'unavailable',
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(CommonStrings.close),
          ),
          if (_loadFailed)
            TextButton(onPressed: _load, child: Text(CommonStrings.retry)),
        ],
      );
    }
    if (_cancellation != null &&
        _selected == null &&
        !_historyOnly &&
        !_additional) {
      return _chooseCase();
    }
    return PaymentOperationDialog(
      key: ValueKey(_additional),
      additionalRefundLimit: _additional
          ? _additionalAvailable.toString()
          : null,
      onAdditionalRefund:
          !_additional && _selected != null && _additionalAvailable > 0
          ? () => setState(() => _additional = true)
          : null,
      orderId: widget.orderId,
      context: _data!.paymentOperations,
      refund: _refund,
      refundRecipients: PaymentRefundRecipient.fromTransactions(
        _data!.transactions,
        _data!.paymentInfo!.currencyCode!,
      ),
      initialPendingPayload: _pendingPayload,
      historyOnly: _historyOnly,
      cancellationCase: _additional
          ? null
          : _selected?.caseId ?? widget.cancellationCase,
      cancellationRevision: _additional
          ? null
          : _selected?.revision ?? widget.cancellationRevision,
      initialRefundAmount: _additional
          ? null
          : _selected?.amount.toString() ?? widget.initialRefundAmount,
      currency: _data!.paymentInfo!.currencyCode!,
      bankOptions: OrderPaymentBankOptions(
        actions: _data!.actions,
        onConfigure: _refreshing ? null : _configure,
        onPair: _data!.actions.pairingAccountId == null
            ? null
            : () => _search(_data!.actions.pairingAccountId!, readOnly: false),
      ),
    );
  }
}
