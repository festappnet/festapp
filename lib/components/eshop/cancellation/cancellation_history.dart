import '../views/payment_operation_flow.dart';

import 'package:festapp_core/formatting.dart';
import 'package:fstapp/data_services/client_sync/client_command_identity.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'cancellation_api.dart';
import 'cancellation_dialog.dart';
import 'cancellation_contract_editor.dart';
import 'cancellation_receipt_dialog.dart';
import 'cancellation_strings.dart';

class CancellationHistory extends StatefulWidget {
  const CancellationHistory({
    super.key,
    required this.order,
    required this.canOfferManual,
    required this.orderCancelled,
    required this.canEdit,
    required this.onChanged,
  });
  final int order;
  final bool canOfferManual;
  final bool orderCancelled;
  final bool canEdit;
  final VoidCallback onChanged;

  @override
  State<CancellationHistory> createState() => _CancellationHistoryState();
}

class _CancellationHistoryState extends State<CancellationHistory> {
  final _api = CancellationApi(Supabase.instance.client);
  late Future<CancellationData> _load;
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _load = _api.context(widget.order);
  }

  String t(String key) => CancellationStrings.text(context, key);

  String _money(Object? value, Object? currency) {
    if (value == null) return t('reviewStatus');
    return '${formatExactDisplayNumber(value.toString(), locale: Localizations.localeOf(context).toLanguageTag())} $currency';
  }

  Future<void> _open(
    CancellationData data, {
    String? caseId,
    CancellationData? reviewDraft,
  }) async {
    final changed = await CancellationDialog.open(
      context,
      api: _api,
      order: widget.order,
      capabilities: data,
      caseId: caseId,
      reviewDraft: reviewDraft,
      ticketIds: (reviewDraft?['tickets'] as List?)?.cast<int>(),
    );
    if (!mounted || !changed) return;
    setState(() => _load = _api.context(widget.order));
    widget.onChanged();
  }

  Future<void> _prepareRefund(
    CancellationData data,
    String caseId,
    int revision,
    Object amount,
  ) async {
    final changed = await showOrderPaymentOperationDialog(
      context,
      orderId: widget.order,
      unitId: data['unit'] as int,
      refund: true,
      cancellationCase: caseId,
      cancellationRevision: revision,
      initialRefundAmount: amount.toString(),
    );
    if (!mounted || changed != true) return;
    setState(() => _load = _api.context(widget.order));
    widget.onChanged();
  }

  Future<void> _recordCash() async {
    final changed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => CancellationReceiptDialog(api: _api, order: widget.order),
    );
    if (mounted && changed == true) {
      setState(() => _load = _api.context(widget.order));
      widget.onChanged();
    }
  }

  Future<void> _recordEvidence(CancellationData data) async {
    final changed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => CancellationContractEditor(
        api: _api,
        order: widget.order,
        data: data,
      ),
    );
    if (mounted && changed == true) {
      setState(() => _load = _api.context(widget.order));
      widget.onChanged();
    }
  }

  Future<void> _resend(String caseId, int revision) async {
    setState(() => _sending = true);
    await ExceptionHandler.guard(
      context,
      futureFunction: () => _api.resend(
        widget.order,
        caseId,
        revision,
        ClientCommandIdentity.newCommandId(),
      ),
    );
    if (mounted) setState(() => _sending = false);
  }

  Future<void> _confirmAccounting(String caseId, int revision) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AppAlertDialog(
        title: Text(t('invoiceAccountingDone')),
        content: Text(t('invoiceAccountingConfirm')),
        onClose: () => Navigator.pop(dialog),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: Text(t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(t('invoicePreparePayment')),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() => _sending = true);
    await ExceptionHandler.guard(
      context,
      showAsDialog: true,
      futureFunction: () =>
          _api.confirmInvoiceAccounting(widget.order, caseId, revision),
    );
    if (!mounted) return;
    setState(() {
      _sending = false;
      _load = _api.context(widget.order);
    });
  }

  Widget _case(CancellationData data, Map entry) {
    final revisions = (entry['revisions'] as List).cast<Map>();
    final last = revisions.last;
    final invoiceState = last['invoiceState'];
    final invoicePending = invoiceState == 'pending';
    final invoiceAccounting = invoiceState == 'accounting';
    final invoiceAttention = invoiceState == 'attention';
    final live = entry['live'] as Map? ?? {};
    final caseId = entry['caseId'] as String;
    final currency = last['currency'];
    final locale = Localizations.localeOf(context).toLanguageTag();
    final effective = DateTime.parse(entry['effectiveAt'] as String).toLocal();
    final balance = live['balance'] as num?;
    final pending = live['pending'] as num? ?? 0;
    final placeCount = (entry['tickets'] as List?)?.length;
    final pendingLabel = '${t('pending')} · ${_money(pending, currency)}';
    final pendingCoversRefund =
        balance != null && balance <= 0 && pending > 0 && pending >= -balance;
    final result = pendingCoversRefund
        ? pendingLabel
        : live['directionBlocked'] == true
        ? t('blockedDue')
        : balance == null
        ? t(last['status'] == 'waiting_rate' ? 'waitingRate' : 'reviewStatus')
        : balance == 0
        ? t('even')
        : '${t(balance > 0 ? 'customerDue' : 'refund')} ${_money(balance.abs(), currency)}';
    return ExpansionTile(
      key: PageStorageKey(caseId),
      initiallyExpanded:
          invoicePending ||
          invoiceAccounting ||
          invoiceAttention ||
          (balance == null && widget.canEdit && data['canAdjust'] == true),
      tilePadding: EdgeInsets.zero,
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      title: Text(result),
      subtitle: Text(
        [
          if (placeCount != null)
            CancellationStrings.places(context, placeCount),
          DateFormat.yMd(locale).add_jm().format(effective),
          if (pending > 0 && !pendingCoversRefund) pendingLabel,
        ].join(' · '),
      ),
      children: [
        if (live['needsReview'] == true) Text(t('updated')),
        if (invoiceAccounting)
          Text(t('invoiceReview'))
        else if (invoicePending || invoiceAttention)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              t(
                invoicePending
                    ? 'invoicePreparing'
                    : switch (last['invoiceReason']) {
                        'payment_received' => 'invoiceLatePayment',
                        'accounting_document' => 'invoiceHasAccounting',
                        'create_rejected' => 'invoiceCreationRejected',
                        'replacement_uncertain' =>
                          'invoiceReplacementUncertain',
                        _ => 'invoiceNeedsCheck',
                      },
              ),
            ),
          )
        else if ((invoiceState, last['invoiceDocument']) case (
          'ready',
          final num id,
        ))
          Text('${t('invoicePrepared')} · #$id')
        else if (invoiceState == null &&
            last['invoiceReview'] == true &&
            (balance ?? 0) > 0)
          Text(t('legacyInvoiceReview')),
        for (final revision in revisions.reversed)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              '${t('confirmed')} ${_money(revision['balance'], currency)}',
            ),
            subtitle: Text(
              [
                DateFormat.yMd(locale)
                    .add_jm()
                    .format(DateTime.parse(revision['at'] as String).toLocal()),
                if (revision['proposal'] != null)
                  '${t('proposal')} ${_money(revision['proposal'], currency)}',
                if (revision['fx'] case final Map fx when fx['rate'] != null)
                  '${t(fx['mode'] == 'manual' ? 'manualFx' : 'rate')} ${fx['units']} EUR = ${_money(fx['rate'], 'CZK')}',
                if (revision['fx']?['fixingOn'] case final String fixingOn)
                  '${t('usedFixing')} ${DateFormat.yMd(locale).format(DateTime.parse(fixingOn))}',
                if (revision['refundDueOn'] case final String date)
                  "${t('refundDueOn')} · ${DateFormat.yMd(locale).format(DateTime.parse(date))}",
                if (revision['note'] != null) revision['note'].toString(),
              ].join('\n'),
            ),
          ),
        if (last['payment'] case final Map payment)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SelectableText(
              [
                _money(payment['amount'], payment['currency']),
                payment['account'],
                payment['creditorReference'] ?? payment['variableSymbol'],
              ].join(' · '),
            ),
          ),
        if (widget.canEdit)
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (live['canRefund'] == true &&
                  (live['sourceRefundAmount'] as num? ?? 0) > 0)
                OutlinedButton(
                  onPressed: () => _prepareRefund(
                    data,
                    caseId,
                    last['revision'] as int,
                    live['sourceRefundAmount']!,
                  ),
                  child: Text(t('prepareRefund')),
                ),
              if (data['canAdjust'] == true &&
                  last['invoiceCanRevise'] != false)
                OutlinedButton(
                  onPressed: () => _open(data, caseId: caseId),
                  child: Text(
                    t(balance == null ? 'completeSettlement' : 'revise'),
                  ),
                ),
              if (data['canAdjust'] == true &&
                  last['invoiceCanConfirm'] == true)
                FilledButton(
                  onPressed: _sending || live['needsReview'] == true
                      ? null
                      : () =>
                            _confirmAccounting(caseId, last['revision'] as int),
                  child: Text(t('invoiceAccountingDone')),
                ),
              if (invoicePending)
                TextButton(
                  onPressed: () =>
                      setState(() => _load = _api.context(widget.order)),
                  child: Text(t('refresh')),
                )
              else if (!invoiceAttention && !invoiceAccounting)
                TextButton(
                  onPressed: _sending
                      ? null
                      : () => _resend(caseId, last['revision'] as int),
                  child: Text(t('resend')),
                ),
            ],
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<CancellationData>(
    future: _load,
    builder: (_, snapshot) {
      final data = snapshot.data;
      if (data == null) {
        return snapshot.hasError
            ? TextButton(
                onPressed: () =>
                    setState(() => _load = _api.context(widget.order)),
                child: Text(t('refresh')),
              )
            : const SizedBox.shrink();
      }
      final cases = (data['cases'] as List).cast<Map>();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.canEdit &&
              data['canAdjust'] == true &&
              (data['configured'] == true || cases.isNotEmpty) &&
              (data['contractTickets'] as List).isNotEmpty)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: () => _recordEvidence(data),
                child: Text(t('contractEvidence')),
              ),
            ),
          if (widget.canEdit &&
              data['canAdjust'] == true &&
              (data['configured'] == true || cases.isNotEmpty))
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: _recordCash,
                child: Text(t('recordCash')),
              ),
            ),
          if (widget.canEdit && data['reviewDraft'] is Map)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: () => _open(
                  data,
                  reviewDraft: CancellationData.from(
                    data['reviewDraft'] as Map,
                  ),
                ),
                child: Text(t('resumeReview')),
              ),
            ),
          if (widget.orderCancelled || cases.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(
              t(
                widget.orderCancelled
                    ? 'orderFullyCancelled'
                    : 'orderPartiallyCancelled',
              ),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            for (final entry in cases) _case(data, entry),
          ],
          if (widget.canOfferManual &&
              widget.canEdit &&
              data['canAdjust'] == true &&
              data['configured'] != true &&
              cases.isEmpty)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: () => _open(data),
                child: Text(t('settlement')),
              ),
            ),
        ],
      );
    },
  );
}
