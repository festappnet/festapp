import 'dart:async';

import 'package:festapp_core/eshop.dart';
import 'package:festapp_core/formatting.dart';
import 'package:fstapp/components/email_templates/db_email_templates.dart';
import 'package:fstapp/components/email_templates/email_composition_editor.dart';
import 'package:fstapp/components/email_templates/email_preview_html.dart';
import 'package:fstapp/data_services/client_sync/client_command_identity.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../views/payment_operation_flow.dart';
import 'cancellation_api.dart';
import 'cancellation_receipt_dialog.dart';
import 'cancellation_strings.dart';

enum _ReviewAction { cancelWithoutPolicy }

typedef _Refund = ({int unit, String caseId, int revision, String amount});

class CancellationDialog extends StatefulWidget {
  const CancellationDialog({
    super.key,
    required this.api,
    required this.order,
    required this.capabilities,
    this.ticketIds,
    this.caseId,
    this.orderLabel,
    this.reviewDraft,
  });

  final CancellationApi api;
  final int order;
  final CancellationData capabilities;
  final List<int>? ticketIds;
  final String? caseId;
  final String? orderLabel;
  final CancellationData? reviewDraft;

  static Future<bool> open(
    BuildContext context, {
    required CancellationApi api,
    required int order,
    required CancellationData capabilities,
    List<int>? ticketIds,
    String? caseId,
    String? orderLabel,
    CancellationData? reviewDraft,
  }) async {
    final result = await showDialog<Object>(
      context: context,
      barrierDismissible: false,
      builder: (_) => CancellationDialog(
        api: api,
        order: order,
        capabilities: capabilities,
        ticketIds: ticketIds,
        caseId: caseId,
        orderLabel: orderLabel,
        reviewDraft: reviewDraft,
      ),
    );
    return _finish(context, order, result);
  }

  /// Open the review before requesting the order's cancellation terms.
  ///
  /// The standard command is only available after the server confirms the
  /// order has no assigned policy.
  static Future<bool> reviewOrder(
    BuildContext context, {
    required CancellationApi api,
    required int order,
    required List<Widget> items,
    required Future<bool> Function() cancelWithoutPolicy,
    required bool Function() canContinue,
    List<int>? ticketIds,
    String? orderLabel,
  }) async {
    final result = await showDialog<Object>(
      context: context,
      barrierDismissible: false,
      builder: (dialog) => _LoadCancellationReview(
        load: () => api.context(order),
        orderLabel: orderLabel ?? '#$order',
        ticketIds: ticketIds,
        canContinue: canContinue,
        buildReview: (context, capabilities, draft) =>
            capabilities['configured'] == true
            ? CancellationDialog(
                api: api,
                order: order,
                capabilities: capabilities,
                reviewDraft: draft,
                ticketIds: ticketIds,
                orderLabel: orderLabel,
              )
            : _standardReview(
                context,
                fullOrder: ticketIds == null,
                items: items,
              ),
      ),
    );
    if (result == _ReviewAction.cancelWithoutPolicy) {
      return context.mounted && canContinue() && await cancelWithoutPolicy();
    }
    return _finish(context, order, result);
  }

  static Future<bool> _finish(
    BuildContext context,
    int order,
    Object? result,
  ) async {
    if (result is! _Refund) return result == true;
    if (!context.mounted) return true;
    final prepare = await showDialog<bool>(
      context: context,
      builder: (dialog) => AppAlertDialog(
        title: Text(CancellationStrings.text(dialog, 'refundAfterCancelTitle')),
        content: Text(
          CancellationStrings.text(dialog, 'refundAfterCancelBody'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(CancellationStrings.text(dialog, 'refundLater')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(CancellationStrings.text(dialog, 'refundNow')),
          ),
        ],
      ),
    );
    if (prepare == true && context.mounted) {
      await showOrderPaymentOperationDialog(
        context,
        orderId: order,
        unitId: result.unit,
        refund: true,
        cancellationCase: result.caseId,
        cancellationRevision: result.revision,
        initialRefundAmount: result.amount,
      );
    }
    return true;
  }

  static Future<bool> reviewWithoutPolicy(
    BuildContext context, {
    required bool fullOrder,
    required List<Widget> items,
  }) async =>
      await showDialog<Object>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) =>
            _standardReview(dialog, fullOrder: fullOrder, items: items),
      ) ==
      _ReviewAction.cancelWithoutPolicy;

  @override
  State<CancellationDialog> createState() => _CancellationDialogState();
}

Widget _reviewFrame(
  BuildContext context, {
  Key? key,
  required String title,
  required Widget content,
  required VoidCallback? close,
  List<Widget>? actions,
}) => AppAlertDialog(
  key: key,
  title: Text(title, textAlign: TextAlign.start),
  insetPadding: EdgeInsets.symmetric(
    horizontal: MediaQuery.sizeOf(context).width < 520 ? 8 : 32,
    vertical: 12,
  ),
  onClose: close,
  dismissible: close != null,
  scrollable: true,
  content: SizedBox(width: 570, child: content),
  actions: actions,
);

Widget _standardReview(
  BuildContext context, {
  required bool fullOrder,
  required List<Widget> items,
}) {
  String t(String key) => CancellationStrings.text(context, key);
  void close() => Navigator.pop(context, false);
  return _reviewFrame(
    context,
    key: const ValueKey('cancellation-without-policy'),
    title: t(
      !fullOrder
          ? 'selectedPlaces'
          : items.length == 1
          ? 'wholeCancellation'
          : 'wholeOrdersCancellation',
    ),
    close: close,
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ...items,
        const SizedBox(height: 12),
        Text(t('refundInPayments')),
        if (fullOrder) ...[
          const SizedBox(height: 4),
          Text(t('cancellationEmailNotice')),
        ],
      ],
    ),
    actions: [
      TextButton(onPressed: close, child: Text(t('cancel'))),
      FilledButton(
        onPressed: () =>
            Navigator.pop(context, _ReviewAction.cancelWithoutPolicy),
        child: Text(t(fullOrder ? 'cancelSelectedOrders' : 'cancelPlaces')),
      ),
    ],
  );
}

class _LoadCancellationReview extends StatefulWidget {
  const _LoadCancellationReview({
    required this.load,
    required this.orderLabel,
    required this.ticketIds,
    required this.canContinue,
    required this.buildReview,
  });

  final Future<CancellationData> Function() load;
  final String orderLabel;
  final List<int>? ticketIds;
  final bool Function() canContinue;
  final Widget Function(BuildContext, CancellationData, CancellationData?)
  buildReview;

  @override
  State<_LoadCancellationReview> createState() =>
      _LoadCancellationReviewState();
}

class _LoadCancellationReviewState extends State<_LoadCancellationReview> {
  late Future<CancellationData> _request = widget.load();
  bool? _resume;

  CancellationData? _matchingDraft(CancellationData data) {
    final draft = data['reviewDraft'];
    if (data['configured'] != true || draft is! Map) return null;
    final tickets = widget.ticketIds;
    final saved = draft['tickets'];
    if (tickets == null) {
      if (saved != null) return null;
    } else if (saved is! List ||
        saved.length != tickets.length ||
        !saved.toSet().containsAll(tickets)) {
      return null;
    }
    return CancellationData.from(draft);
  }

  @override
  Widget build(BuildContext context) {
    String t(String key) => CancellationStrings.text(context, key);
    void close() => Navigator.pop(context, false);

    return FutureBuilder<CancellationData>(
      future: _request,
      builder: (context, snapshot) {
        final loading = snapshot.connectionState != ConnectionState.done;
        final unavailable =
            !widget.canContinue() ||
            (!loading &&
                snapshot.hasData &&
                snapshot.data!['canCancel'] != true);
        if (!loading && !unavailable && snapshot.hasData) {
          final data = snapshot.data!;
          final draft = _matchingDraft(data);
          if (draft != null && _resume == null) {
            return _reviewFrame(
              context,
              title: t(
                widget.ticketIds == null
                    ? 'wholeCancellation'
                    : 'selectedPlaces',
              ),
              close: close,
              content: Text('${widget.orderLabel} · ${t('draftAvailable')}'),
              actions: [
                TextButton(onPressed: close, child: Text(t('cancel'))),
                TextButton(
                  onPressed: () => setState(() => _resume = false),
                  child: Text(t('startNewReview')),
                ),
                FilledButton(
                  onPressed: () => setState(() => _resume = true),
                  child: Text(t('resumeReview')),
                ),
              ],
            );
          }
          return widget.buildReview(
            context,
            data,
            _resume == true ? draft : null,
          );
        }
        final retry = !loading && !unavailable;
        return _reviewFrame(
          context,
          title: t(
            widget.ticketIds == null ? 'wholeCancellation' : 'selectedPlaces',
          ),
          close: close,
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                widget.orderLabel,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 12),
              Semantics(
                liveRegion: true,
                child: Text(
                  t(
                    unavailable
                        ? 'reviewUnavailable'
                        : loading
                        ? 'loadingOrderTerms'
                        : 'orderTermsLoadError',
                  ),
                ),
              ),
              if (loading && !unavailable) ...[
                const SizedBox(height: 8),
                const LinearProgressIndicator(),
              ],
            ],
          ),
          actions: [
            TextButton(onPressed: close, child: Text(t('cancel'))),
            if (retry)
              FilledButton(
                onPressed: () {
                  final request = widget.load();
                  setState(() {
                    _request = request;
                  });
                },
                child: Text(t('retryOrderTerms')),
              ),
          ],
        );
      },
    );
  }
}

Widget _cancellationCard(
  BuildContext context, {
  required Widget child,
  bool error = false,
}) {
  final colors = Theme.of(context).colorScheme;
  return Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: error
          ? colors.errorContainer
          : Color.alphaBlend(
              colors.primary.withValues(alpha: 0.06),
              colors.surfaceContainerHigh,
            ),
      borderRadius: BorderRadius.circular(12),
    ),
    child: child,
  );
}

class _CancellationDialogState extends State<CancellationDialog> {
  final _form = GlobalKey<FormState>();
  Future<CancellationData?>? _emailPreview;
  final _adjustments = ExpansibleController();
  final _amountFocus = FocusNode();
  final _allocationStart = GlobalKey();
  final _rateStart = GlobalKey();
  final _amount = TextEditingController();
  final _inlineBalance = TextEditingController();
  bool _editingBalance = false;
  String? _unroundedBalance;
  Timer? _debounce;
  int _previewRevision = 0;
  bool _calculating = false;
  bool _checkingFixing = false;
  String? _fixingFeedback;
  final _manualFxRate = TextEditingController();
  bool _editingFx = false;
  String? _appliedFxRate;
  String? _fxError;
  final _note = TextEditingController();
  final _allocationEvidence = TextEditingController();
  final _surcharge = TextEditingController();
  final _surchargeEvidence = TextEditingController();
  final _allocationInputs = <int, TextEditingController>{};
  CancellationData? _preview;
  CancellationData? _frozenInput;
  late String _reason = _reasons.contains('withdrawal')
      ? 'withdrawal'
      : _reasons.first;
  late final List<String> _reasons = [
    ...(widget.capabilities['reasons'] as Map? ?? {}).keys.cast<String>(),
    if (!(widget.capabilities['reasons'] as Map? ?? {}).containsKey('other'))
      'other',
  ];
  DateTime _effective = DateTime.now();
  DateTime? _refundDueOn;
  bool _refundDueEdited = false;
  String _adjust = 'balance';
  bool _amountEdited = false;
  String _surchargeCurrency = 'CZK';
  String? _command;
  bool _busy = false;
  bool _stale = true;
  bool _previewFailed = false;
  bool _acceptFallback = false;
  bool _allocationConfirmed = false;
  bool _recalculate = false;
  bool _changedReview = false;

  bool get _simulationOnly => widget.capabilities['simulationOnly'] == true;
  bool get _canAdjust =>
      !_simulationOnly && widget.capabilities['canAdjust'] == true;
  String t(String key) => CancellationStrings.text(context, key);
  String get _locale => Localizations.localeOf(context).toLanguageTag();
  String _date(Object? value) {
    final date = DateTime.tryParse(value?.toString() ?? '');
    return date == null ? '' : DateFormat.yMd(_locale).format(date);
  }

  String _money(Object? value, [Object? currency]) {
    if (value == null) return '-';
    return '${formatExactDisplayNumber(value.toString(), locale: _locale)} ${currency ?? _preview?['currency'] ?? ''}'
        .trim();
  }

  String _direction(CancellationData data) {
    if (_simulationOnly) return t('modelOnly');
    final balance = data['confirmedBalance'] as num?;
    if (balance == null) {
      final fx = data['fx'] as Map?;
      if (fx?['mode'] == 'unpublished') return t('unpublishedRate');
      return t(switch (data['status']) {
        'waiting_rate' => 'waitingRate',
        'review_allocation' => 'reviewAllocation',
        'review_external' => 'reviewExternal',
        _ => 'reviewStatus',
      });
    }
    return t(_directionKey(data, balance));
  }

  String _directionKey(CancellationData data, num balance) {
    if (balance == 0) return 'even';
    if (data['directionBlocked'] == true) return 'blockedDue';
    if (balance > 0 &&
        data['invoiceReview'] == true &&
        data['prepareInvoice'] != true) {
      return 'invoiceReviewDue';
    }
    return balance > 0 ? 'customerDue' : 'refund';
  }

  String _resultAmount(CancellationData data) {
    final balance = data['confirmedBalance'] as num;
    if (balance > 0 && data['collectionAmount'] != null) {
      return _money(data['collectionAmount'], data['collectionCurrency']);
    }
    return _money(balance.abs(), data['currency']);
  }

  @override
  void initState() {
    super.initState();
    if (widget.reviewDraft case final input?) {
      _effective = DateTime.parse(input['effectiveAt'] as String).toLocal();
      final reason = input['reason'] as String?;
      if (reason != null && _reasons.contains(reason)) _reason = reason;
      _note.text = input['note']?.toString() ?? '';
      if (!_simulationOnly) _restoreFinancialDraft(input);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _calculate();
    });
  }

  void _restoreFinancialDraft(CancellationData input) {
    _refundDueEdited = input.containsKey('refundDueOn');
    _refundDueOn = DateTime.tryParse(input['refundDueOn']?.toString() ?? '');
    _allocationConfirmed = input['allocationConfirmed'] == true;
    _allocationEvidence.text = input['allocationEvidence']?.toString() ?? '';
    if (input['allocations'] case final Map allocations) {
      for (final entry in allocations.entries) {
        _allocationInputs[int.parse(entry.key.toString())] =
            TextEditingController(text: entry.value.toString());
      }
    }
    _adjust = input.containsKey('fee') ? 'fee' : 'balance';
    _amount.text = input[_adjust]?.toString() ?? '';
    _amountEdited = _amount.text.isNotEmpty;
    if (_canAdjust && input['manualFxRate'] != null) {
      _appliedFxRate = input['manualFxRate'].toString();
    }
    if (input['surcharges'] case final List charges when charges.isNotEmpty) {
      final first = charges.first as Map;
      _surcharge.text = first['amount'].toString();
      _surchargeCurrency = first['currency'] as String;
      _surchargeEvidence.text = first['evidence'].toString();
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _adjustments.dispose();
    _amountFocus.dispose();
    for (final controller in [
      _amount,
      _inlineBalance,
      _manualFxRate,
      _note,
      _allocationEvidence,
      _surcharge,
      _surchargeEvidence,
      ..._allocationInputs.values,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _edit() => setState(() {
    _debounce?.cancel();
    _previewRevision++;
    _calculating = false;
    _emailPreview = null;
    _stale = true;
    _previewFailed = false;
    _fixingFeedback = null;
    _command = null;
    _acceptFallback = false;
  });

  String? _price(String? raw, {bool signed = false}) {
    if (raw == null || raw.trim().isEmpty) return null;
    return RegExp(
          signed ? r'^-?\d{1,9}([,.]\d{1,2})?$' : r'^\d{1,9}([,.]\d{1,2})?$',
        ).hasMatch(raw.trim())
        ? null
        : t('number');
  }

  String? _validateFx(String? raw) {
    final rate = (raw ?? '').trim().replaceAll(',', '.');
    return RegExp(r'^\d{1,7}(\.\d{1,6})?$').hasMatch(rate) &&
            num.parse(rate) > 0
        ? null
        : t('invalidFxRate');
  }

  String _wire(TextEditingController field) =>
      field.text.trim().replaceAll(',', '.');

  // The signed settlement currency amount can differ from the collection amount.
  void _prefillAmount(CancellationData preview) {
    final value =
        preview[_adjust == 'fee' ? 'confirmedFee' : 'confirmedBalance'];
    _amount.text = _editableAmount(value);
  }

  String _editableAmount(Object? value) =>
      value?.toString().replaceAll(
        '.',
        NumberFormat.decimalPattern(_locale).symbols.DECIMAL_SEP,
      ) ??
      '';

  CancellationData _input(String? manualFxRate) {
    final allocated = <String, String>{
      for (final entry in _allocationInputs.entries)
        if ((num.tryParse(_wire(entry.value)) ?? 0) > 0)
          entry.key.toString(): _wire(entry.value),
    };
    return {
      'effectiveAt': _effective.toUtc().toIso8601String(),
      'reason': _reason,
      if (widget.ticketIds != null) 'tickets': widget.ticketIds,
      if (allocated.isNotEmpty) 'allocations': allocated,
      if (allocated.isNotEmpty)
        'allocationEvidence': _allocationEvidence.text.trim(),
      if (_allocationConfirmed) 'allocationConfirmed': true,
      if (_amountEdited) _adjust: _wire(_amount),
      if (_refundDueEdited)
        'refundDueOn': _refundDueOn?.toIso8601String().split('T').first,
      if (_note.text.trim().isNotEmpty) 'note': _note.text.trim(),
      if (_recalculate) 'recalculate': true,
      if (_canAdjust && manualFxRate != null) 'manualFxRate': manualFxRate,
      if (_surcharge.text.trim().isNotEmpty)
        'surcharges': [
          {
            'amount': _wire(_surcharge),
            'currency': _surchargeCurrency,
            'evidence': _surchargeEvidence.text.trim(),
          },
        ],
    };
  }

  Future<void> _calculate({
    bool refreshRate = true,
    bool automatic = false,
    String? recheckFixing,
    ({String? rate})? fxChange,
  }) async {
    if (_busy || _calculating) return;
    _debounce?.cancel();
    final invalid = _form.currentState?.validateGranularly();
    if (invalid != null && invalid.isNotEmpty) {
      final field = invalid.first;
      if (field.widget.key != const ValueKey('cancellation-inline-balance')) {
        _adjustments.expand();
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (field.mounted) {
          Scrollable.ensureVisible(field.context, alignment: 0.3);
        }
      });
      return;
    }
    final inlineFixing = recheckFixing != null;
    final oldFixing = _preview?['fx'] as Map?;
    final input = _input(fxChange == null ? _appliedFxRate : fxChange.rate);
    final revision = ++_previewRevision;
    bool current() => mounted && revision == _previewRevision;
    setState(() {
      _calculating = automatic;
      _busy = !automatic;
      _checkingFixing = inlineFixing;
      _fixingFeedback = null;
      if (!inlineFixing && fxChange == null) {
        _stale = true;
        _previewFailed = false;
        _acceptFallback = false;
      }
    });
    Future<CancellationData> load() async {
      if (recheckFixing != null) {
        try {
          await widget.api.checkFixing(recheckFixing);
        } on FunctionException catch (error) {
          // The dated endpoint also returns 503 when ČNB still serves the
          // previous business day. Read the current preview to distinguish
          // that expected state from an unavailable fixing.
          if (error.status != 503 ||
              !const {'unpublished', 'previous'}.contains(oldFixing?['mode'])) {
            rethrow;
          }
          // A read also picks up an exact fixing stored by a concurrent check.
          // After the publication window the preview can require a fallback.
        }
        return widget.api.preview(widget.order, input, caseId: widget.caseId);
      }
      final first = await widget.api.preview(
        widget.order,
        input,
        caseId: widget.caseId,
      );
      final fx = first['fx'] as Map?;
      if (refreshRate &&
          first['fxFrozen'] != true &&
          fx?['requestedOn'] is String &&
          const {'fallback', 'missing', 'unpublished'}.contains(fx?['mode'])) {
        try {
          await widget.api.checkFixing(fx!['requestedOn'] as String);
          return await widget.api.preview(
            widget.order,
            input,
            caseId: widget.caseId,
          );
        } on Exception {
          // A failed refresh never discards a snapshot the server already returned.
          return first;
        }
      }
      return first;
    }

    // A background calculation must never interrupt typing with an error
    // dialog. Explicit retries still show the detailed server error.
    CancellationData? result;
    if (automatic || inlineFixing) {
      try {
        result = await load();
      } on Exception {
        result = null;
      }
    } else {
      result = await ExceptionHandler.guard(
        context,
        showAsDialog: true,
        futureFunction: load,
      );
    }
    if (!current()) return;
    final calculated = result;
    setState(() {
      _calculating = false;
      _busy = false;
      _checkingFixing = false;
      _previewFailed = !inlineFixing && fxChange == null && calculated == null;
      if (inlineFixing) {
        final newFixing = calculated?['fx'] as Map?;
        _fixingFeedback = calculated == null
            ? 'fixingCheckFailed'
            : switch (newFixing?['mode']) {
                'exact' => 'fixingVerified',
                'unpublished' => 'fixingNotPublished',
                'previous' => null,
                _ => 'fixingNotAvailable',
              };
        if (calculated != null &&
            const [
              'mode',
              'rate',
              'units',
              'fixingOn',
              'requestedOn',
              'ageDays',
            ].any((key) => oldFixing?[key] != newFixing?[key])) {
          _acceptFallback = false;
        }
      }
      if (calculated != null) {
        _preview = calculated;
        _emailPreview = null;
        _stale = false;
        _command = null;
        _frozenInput = input;
        if (!_amountEdited) _prefillAmount(calculated);
        if (fxChange != null || calculated['fx'] == null) {
          _appliedFxRate = calculated['fx'] == null ? null : fxChange?.rate;
          _editingFx = false;
          _fxError = null;
          _acceptFallback = false;
        }
        if (_surcharge.text.isEmpty) {
          _surchargeCurrency = calculated['currency'] as String;
        }
      }
    });
  }

  Future<void> _saveReview() async {
    final preview = _preview;
    if (_busy || _stale || _editingFx || preview == null) return;
    setState(() => _busy = true);
    final saved = await ExceptionHandler.guardVoid(
      context,
      futureFunction: () => widget.api.saveReview(
        widget.order,
        _frozenInput!,
        preview['fingerprint'] as String,
      ),
    );
    if (!mounted) return;
    if (saved) {
      Navigator.pop(context, true);
    } else {
      setState(() => _busy = false);
    }
  }

  Future<void> _confirm() async {
    final preview = _preview;
    if (_busy || _stale || _editingFx || preview == null) return;
    final request = {
      ..._frozenInput!,
      if (preview['status'] != 'calculated') 'defer': true,
      if (_acceptFallback) 'acceptFallback': true,
    };
    final command = _command ??= ClientCommandIdentity.newCommandId();
    setState(() => _busy = true);
    var changed = false;
    final confirmed = await ExceptionHandler.guard<CancellationData?>(
      context,
      showAsDialog: true,
      futureFunction: () async {
        try {
          return await widget.api.confirm(
            widget.order,
            request,
            preview['fingerprint'] as String,
            command,
            caseId: widget.caseId,
          );
        } on PostgrestException catch (error) {
          if (error.message != 'CANCELLATION_PREVIEW_CHANGED') rethrow;
          changed = true;
          return null;
        }
      },
    );
    if (!mounted) return;
    if (confirmed != null) {
      final email = confirmed['email'];
      if (email is Map && email['reason'] == 'invoice_preparation') {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(t('invoicePreparing'))));
      } else if (email is Map && email['reason'] == 'no_recipient') {
        final message = t(
          confirmed['payment'] is Map
              ? 'emailNoRecipientSharePayment'
              : 'emailNoRecipient',
        );
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(message)));
      }
      final refund = await _availableRefund(confirmed);
      if (mounted) Navigator.pop<Object>(context, refund ?? true);
      return;
    }
    setState(() {
      _busy = false;
      _changedReview = changed;
    });
    if (changed) await _calculate();
  }

  Future<_Refund?> _availableRefund(CancellationData receipt) async {
    final caseId = receipt['caseId'];
    final revision = receipt['revision'];
    final balance = receipt['balance'];
    if (caseId is! String ||
        revision is! int ||
        balance is! num ||
        balance >= 0) {
      return null;
    }

    // The settlement is committed. A failed read must never invite a second
    // confirmation. Refund preparation remains available in the case history.
    final CancellationData data;
    try {
      data = await widget.api.context(widget.order);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(t('refundLoadFailed'))));
      }
      return null;
    }
    if (!mounted) return null;
    final unit = data['unit'];
    final cases = data['cases'];
    if (unit is! int || cases is! List) return null;
    for (final entry in cases.whereType<Map>()) {
      if (entry['caseId'] != caseId) continue;
      final revisions = entry['revisions'];
      final live = entry['live'];
      if (revisions is! List ||
          revisions.isEmpty ||
          revisions.last is! Map ||
          revisions.last['revision'] != revision ||
          live is! Map ||
          live['canRefund'] != true ||
          live['directionBlocked'] == true) {
        return null;
      }
      final amount = live['sourceRefundAmount'];
      if (amount is! num || amount <= 0) return null;
      return (
        unit: unit,
        caseId: caseId,
        revision: revision,
        amount: amount.toString(),
      );
    }
    return null;
  }

  Future<void> _pickEffective() async {
    final date = await showDatePicker(
      context: context,
      initialDate: _effective,
      firstDate: DateTime(2000),
      lastDate: DateTime.now(),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_effective),
    );
    if (time == null || !mounted) return;
    _effective = DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    );
    if (_refundDueEdited) _refundDueOn = null;
    _edit();
  }

  Future<void> _pickRefundDate(DateTime current, DateTime first) async {
    final date = await showDatePicker(
      context: context,
      helpText: t('refundDueOn'),
      initialDate: current,
      firstDate: first,
      lastDate: DateTime(9999, 12, 31),
    );
    if (!mounted || date == null || date == current) return;
    _refundDueEdited = true;
    _refundDueOn = date;
    _edit();
    await _calculate(refreshRate: false);
  }

  String _bankAccountLabel(String iban, {String? label, String? bankName}) {
    final cz = IbanUtils.parseCzIban(iban);
    final bank =
        bankName ?? cz?.bankName ?? IbanUtils.parseSkIban(iban)?.bankName;
    final number =
        label ??
        (cz == null
            ? iban
            : '${cz.prefix == '0' ? '' : '${cz.prefix}-'}${cz.number}/${cz.bankCode}');
    return bank == null || bank.isEmpty ? number : '$number · $bank';
  }

  Widget _refundAccounts(CancellationData preview) {
    final routing = preview['refundRouting'];
    if (routing is! Map) return const SizedBox.shrink();
    final sources = (routing['originalAccounts'] as List? ?? [])
        .whereType<String>()
        .map((account) => _bankAccountLabel(account));
    final destination = routing['destination'];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 20),
        if (sources.isNotEmpty)
          _label('refundOriginalAccounts', sources.join(' · '))
        else if (preview['paymentMethod'] == 'cash')
          _label('refundOriginalPayment', t('refundCash')),
        _label(
          routing['state'] == 'in_progress' && destination != null
              ? 'refundPendingAccount'
              : destination != null
              ? 'refundSuggestedAccount'
              : 'refundDestination',
          destination is String
              ? _bankAccountLabel(
                  destination,
                  label: routing['destinationLabel'] as String?,
                  bankName: routing['bankName'] as String?,
                )
              : t('refundAccountUnconfirmed'),
        ),
      ],
    );
  }

  Widget _refundDate(CancellationData preview) {
    final current = DateTime.tryParse(preview['dueOn']?.toString() ?? '');
    final first = DateTime.tryParse(preview['effectiveDay']?.toString() ?? '');
    if (current == null || first == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Wrap(
        spacing: 12,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(t('refundDueOn')),
          if (_canAdjust)
            OutlinedButton.icon(
              key: const ValueKey('cancellation-refund-date'),
              onPressed: _busy ? null : () => _pickRefundDate(current, first),
              icon: const Icon(Icons.calendar_today_outlined, size: 18),
              label: Text(_date(current)),
            )
          else
            Text(_date(current)),
          if (_canAdjust && preview['refundDueOnOverride'] != null)
            TextButton(
              key: const ValueKey('cancellation-refund-date-reset'),
              onPressed: _busy
                  ? null
                  : () async {
                      _refundDueEdited = true;
                      _refundDueOn = null;
                      _edit();
                      await _calculate(refreshRate: false);
                    },
              child: Text(t('refundDateDefault')),
            ),
        ],
      ),
    );
  }

  Widget _label(String key, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: SizedBox(
      width: double.infinity,
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        spacing: 12,
        runSpacing: 4,
        children: [
          Text(t(key), style: Theme.of(context).textTheme.bodyMedium),
          Text(value, style: Theme.of(context).textTheme.titleSmall),
        ],
      ),
    ),
  );

  String? _adjustment(CancellationData preview) {
    if (preview['confirmedFee'] == null) return null;
    if (_amountEdited && preview['confirmedFee'] != preview['fee']) {
      return 'customAmount';
    }
    if (widget.caseId != null &&
        !_recalculate &&
        preview['confirmedFee'] != preview['fee'])
      return 'previousFee';
    return null;
  }

  String _policyRate(CancellationData preview) {
    if (preview['unpaidReservation'] == true) return t('unpaidReservationFree');
    final band = preview['band'] as Map?;
    final branch = (preview['reasons'] as Map?)?[preview['reason'] ?? _reason];
    return switch (band?['method']) {
      'percent' =>
        '${formatExactDisplayNumber(band!['value'].toString(), locale: _locale)}${t(preview['basis'] == 'gross' ? 'grossRate' : 'netRate')}',
      'fixed' =>
        '${_money(band!['value'], band['currency'])} ${t(band['per'] == 'ticket' ? 'ticketRate' : 'orderRate')}',
      'zero' => t('noBaseFee'),
      'review' => t('reviewDay'),
      _ when branch == 'bands' => t('reviewGap'),
      _ when preview['band'] == null && preview['status'] != 'calculated' => t(
        'reviewReason',
      ),
      _ => '',
    };
  }

  String _rule(CancellationData preview) {
    final rate = _policyRate(preview);
    final days = preview['days'] as int?;
    final adjustment = _adjustment(preview);
    final surcharge = preview['surchargeTotal'] as num?;
    return [
      if (days != null) CancellationStrings.timing(context, days),
      if (adjustment != null) t(adjustment),
      if (rate.isNotEmpty && adjustment == null) rate,
      if (rate.isNotEmpty && adjustment != null) '${t('policyRate')} - $rate',
      if (adjustment == null && surcharge != null && surcharge > 0)
        '${t('withSurcharge')} ${_money(surcharge)}'
      else if (adjustment == null &&
          surcharge == null &&
          (preview['surcharges'] as List? ?? []).isNotEmpty)
        t('withSurcharge'),
    ].join(' · ');
  }

  Widget _policyLink(CancellationData preview) {
    final title = '${t('appliedTerms')} · v${preview['policyVersion']}';
    final band = preview['band'] as Map?;
    final rate = _policyRate(preview);
    return TextButton(
      key: const ValueKey('cancellation-policy-link'),
      onPressed: () => showDialog<void>(
        context: context,
        builder: (dialog) => AppAlertDialog(
          title: Text(title),
          scrollable: true,
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _label(
                  'reason',
                  CancellationStrings.reasonLabel(
                    context,
                    preview['reason'] as String? ?? _reason,
                    labels: widget.capabilities['reasonLabels'] as Map?,
                  ),
                ),
                if (preview['days'] != null)
                  _label('days', '${preview['days']}'),
                if (band?['from'] != null)
                  _label(
                    'appliedBand',
                    band?['to'] == null
                        ? '${band!['from']}+'
                        : "${band!['from']} - ${band['to']}",
                  ),
                if (rate.isNotEmpty) _label('policyRate', rate),
                if (band?['method'] == 'percent' &&
                    preview['calculationBasisAmount'] != null)
                  _label('basis', _money(preview['calculationBasisAmount'])),
                if (preview['fee'] != null)
                  _label('policyFee', _money(preview['fee'])),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: Text(t('close')),
            ),
          ],
        ),
      ),
      child: Text(
        title,
        style: const TextStyle(decoration: TextDecoration.underline),
      ),
    );
  }

  Widget _resultButton(CancellationData preview) {
    final theme = Theme.of(context);
    final amount = Text(
      _resultAmount(preview),
      style: theme.textTheme.headlineMedium?.copyWith(
        fontWeight: FontWeight.w700,
        color: theme.colorScheme.primary,
      ),
    );
    if (!_canAdjust) return amount;
    return Tooltip(
      message: t('editBalance'),
      child: TextButton.icon(
        key: const ValueKey('cancellation-edit-balance'),
        style: TextButton.styleFrom(padding: EdgeInsets.zero),
        onPressed: _busy
            ? null
            : () {
                final text = _editableAmount(preview['confirmedBalance']);
                _inlineBalance.value = TextEditingValue(
                  text: text,
                  selection: TextSelection(
                    baseOffset: 0,
                    extentOffset: text.length,
                  ),
                );
                setState(() {
                  if (_unroundedBalance != null &&
                      preview['confirmedBalance'] !=
                          num.tryParse(_wire(_amount))) {
                    _unroundedBalance = null;
                  }
                  _editingBalance = true;
                });
              },
        iconAlignment: IconAlignment.end,
        icon: const Icon(Icons.edit_outlined),
        label: amount,
      ),
    );
  }

  void _resetAmount(CancellationData preview) {
    _editingBalance = false;
    _unroundedBalance = null;
    _amountEdited = false;
    _prefillAmount(preview);
    _edit();
    // Validate after removing the old, possibly invalid inline field.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _calculate();
    });
  }

  void _updateBalance(String value, {bool typed = false}) {
    if (typed) {
      _unroundedBalance = null;
    } else {
      _inlineBalance.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
    }
    _adjust = 'balance';
    _amountEdited = true;
    _amount.text = value;
    _edit();
    if (value.isNotEmpty && _price(value, signed: true) == null) {
      _debounce = Timer(
        const Duration(milliseconds: 400),
        () => _calculate(refreshRate: false, automatic: true),
      );
    }
  }

  String _flipBalanceSign(String value) =>
      value.startsWith('-') ? value.substring(1) : '-$value';

  Widget _balanceEditor(CancellationData preview) {
    String? validate(String? value) => (value ?? '').trim().isEmpty
        ? t('required')
        : _price(value, signed: true);
    final raw = _inlineBalance.text.trim();
    final amount = validate(raw) == null
        ? num.tryParse(_wire(_inlineBalance))
        : null;
    final whole = amount?.round();
    final rounded = whole?.toString();
    final canRound =
        rounded != null &&
        amount != whole &&
        _price(rounded, signed: true) == null;
    final isRefund = raw.startsWith('-');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 12),
        TextFormField(
          key: const ValueKey('cancellation-inline-balance'),
          controller: _inlineBalance,
          enabled: !_busy,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(
            decimal: true,
            signed: true,
          ),
          textInputAction: TextInputAction.done,
          style: Theme.of(context).textTheme.titleLarge,
          decoration: InputDecoration(
            labelText: t('adjustBalance'),
            suffixText: preview['currency'] as String,
            border: const OutlineInputBorder(),
            errorMaxLines: 5,
          ),
          autovalidateMode: AutovalidateMode.onUserInteraction,
          validator: validate,
          onChanged: (value) => _updateBalance(value, typed: true),
          onFieldSubmitted: (_) {
            if (_stale) {
              _calculate(refreshRate: false, automatic: true);
            } else {
              setState(() => _editingBalance = false);
            }
          },
        ),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            TextButton(
              key: const ValueKey('cancellation-flip-balance'),
              onPressed: _busy || amount == null
                  ? null
                  : () {
                      if (_unroundedBalance case final value?) {
                        _unroundedBalance = _flipBalanceSign(value);
                      }
                      _updateBalance(_flipBalanceSign(raw));
                    },
              child: Text(t(isRefund ? 'switchToPayment' : 'switchToRefund')),
            ),
            if (canRound || _unroundedBalance != null)
              FilterChip(
                key: const ValueKey('cancellation-round-balance'),
                label: Text(t('roundBalance')),
                selected: _unroundedBalance != null,
                onSelected: _busy
                    ? null
                    : (selected) {
                        final value = selected ? rounded! : _unroundedBalance!;
                        _unroundedBalance = selected ? raw : null;
                        _updateBalance(value);
                      },
              ),
          ],
        ),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          children: [
            if (_amountEdited)
              TextButton.icon(
                key: const ValueKey('cancellation-reset'),
                icon: const Icon(Icons.restore),
                label: Text(t('resetAmount')),
                onPressed: _busy ? null : () => _resetAmount(preview),
              ),
            TextButton(
              key: const ValueKey('cancellation-balance-done'),
              onPressed: _busy || _stale
                  ? null
                  : () => setState(() => _editingBalance = false),
              child: Text(t('done')),
            ),
          ],
        ),
      ],
    );
  }

  Widget _summary(CancellationData? preview) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final balance = preview?['confirmedBalance'] as num?;
    final showingResult = preview != null && !_stale;
    final rule = showingResult ? _rule(preview) : '';
    final terms = showingResult && preview['policyVersion'] != null
        ? _policyLink(preview)
        : null;
    final status = showingResult
        ? _direction(preview)
        : t(
            _busy || _calculating || (_debounce?.isActive ?? false)
                ? 'calculating'
                : _previewFailed
                ? 'loadError'
                : 'stalePreview',
          );

    return Column(
      key: const ValueKey('cancellation-result'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          liveRegion: true,
          child: _cancellationCard(
            context,
            error: _previewFailed,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 12,
                  children: [
                    Text(
                      status,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: _previewFailed ? colors.onErrorContainer : null,
                      ),
                    ),
                    if (balance == null && terms != null) terms,
                  ],
                ),
                if (_editingBalance && preview != null) _balanceEditor(preview),
                if (showingResult) ...[
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 12,
                    children: [
                      if (balance != null && !_editingBalance)
                        _resultButton(preview)
                      else if (balance != null &&
                          balance > 0 &&
                          preview['collectionCurrency'] != preview['currency'])
                        Text(
                          _resultAmount(preview),
                          style: theme.textTheme.titleLarge,
                        ),
                      if (balance != null && terms != null) terms,
                    ],
                  ),
                  if (rule.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        rule,
                        key: const ValueKey('cancellation-rule'),
                      ),
                    ),
                  if (_simulationOnly)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(t('modelHelp')),
                    ),
                  if (preview['prepareInvoice'] == true)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        t(
                          balance == 0
                              ? 'invoiceCancelOld'
                              : 'invoiceReplaceOld',
                        ),
                      ),
                    )
                  else if (balance != null &&
                      _directionKey(preview, balance) == 'invoiceReviewDue')
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        t(
                          preview['invoiceWaitsForAccounting'] == true
                              ? _invoiceReviewKey(preview)
                              : 'legacyInvoiceReview',
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
        if (showingResult) ...[const SizedBox(height: 16), _breakdown(preview)],
        if (preview != null && preview['fx'] != null && (!_stale || _editingFx))
          _exchangeRate(preview),
        if (showingResult && balance != null && balance < 0) ...[
          const Divider(height: 24),
          _refundDate(preview),
          _refundAccounts(preview),
        ],
      ],
    );
  }

  List<Widget> _conversionRows(CancellationData preview) {
    final fx = preview['fx'] as Map;
    final mode = fx['mode'];
    final units = fx['units'] ?? 1;
    final conversions = (preview['fxConversions'] as List? ?? []).cast<Map>();
    final charges = (preview['surcharges'] as List? ?? []).cast<Map>();
    final balance = preview['confirmedBalance'] as num?;
    final theme = Theme.of(context);

    Widget formula(
      String key,
      Object? from,
      Object? source,
      Object? to,
      Object? target,
    ) {
      final rate = formatExactDisplayNumber(
        fx['rate'].toString(),
        locale: _locale,
      );
      final factor = units == 1 ? rate : '($rate ÷ $units)';
      final operator = source == 'EUR' ? '×' : '÷';
      return Text(
        '${_money(from, source)} $operator $factor = ${_money(to, target)}',
        key: ValueKey(key),
        style: theme.textTheme.titleMedium,
      );
    }

    return [
      _label(switch (mode) {
        'manual' => 'manualFx',
        'exact' => 'dailyFixing',
        'previous' => 'previousFixing',
        'fallback' => 'fallbackFixing',
        'historical' => 'historicalFixing',
        'contract' => 'contractFixing',
        _ => 'rate',
      }, '$units EUR = ${_money(fx['rate'], 'CZK')}'),
      if (conversions.isNotEmpty) ...[
        Text(t('convertedBasis')),
        for (final (index, row) in conversions.indexed)
          formula(
            'cancellation-fx-base-$index',
            row['fromAmount'],
            row['fromCurrency'],
            row['toAmount'],
            row['toCurrency'],
          ),
      ],
      if (charges.length == 1 &&
          charges.single['currency'] != preview['currency'] &&
          preview['surchargeTotal'] != null) ...[
        Text(t('surcharge')),
        formula(
          'cancellation-fx-surcharge',
          charges.single['amount'],
          charges.single['currency'],
          preview['surchargeTotal'],
          preview['currency'],
        ),
      ],
      if (balance != null &&
          balance > 0 &&
          preview['collectionAmount'] != null &&
          preview['collectionCurrency'] != null &&
          preview['collectionCurrency'] != preview['currency']) ...[
        Text(t('convertedPayment')),
        formula(
          'cancellation-fx-collection',
          balance,
          preview['currency'],
          preview['collectionAmount'],
          preview['collectionCurrency'],
        ),
      ],
    ];
  }

  Future<void> _applyFx() async {
    final error = _validateFx(_manualFxRate.text);
    if (error != null) {
      setState(() => _fxError = error);
      return;
    }
    await _calculate(fxChange: (rate: _wire(_manualFxRate)));
  }

  Widget _exchangeRate(CancellationData preview) {
    final theme = Theme.of(context);
    final fx = preview['fx'] as Map;
    final mode = fx['mode'];
    final frozen = preview['fxFrozen'] == true;
    final requestedOn = fx['requestedOn'];
    final usable =
        !const {'unpublished', 'missing'}.contains(mode) && fx['rate'] != null;
    return Column(
      key: const ValueKey('cancellation-fx'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 24),
        Text(
          t('settlementExchangeRate'),
          key: _rateStart,
          style: theme.textTheme.titleSmall,
        ),
        const SizedBox(height: 4),
        if (!_stale) ...[
          if (mode == 'previous')
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                t(frozen ? 'frozenFixingHelp' : 'previousFixingHelp'),
              ),
            ),
          if (usable) ..._conversionRows(preview),
          if (mode != 'manual' && fx['requestedOn'] != null)
            _label('requestedFixing', _date(fx['requestedOn'])),
          if (usable && fx['fixingOn'] != null) ...[
            _label('usedFixing', _date(fx['fixingOn'])),
            if (fx['ageDays'] != null) _label('age', '${fx['ageDays']}'),
          ],
          if (mode == 'fallback' && preview['status'] == 'calculated')
            Material(
              type: MaterialType.transparency,
              child: CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _acceptFallback,
                title: Text(t('acceptFixing')),
                onChanged: _busy
                    ? null
                    : (value) => setState(() {
                        _acceptFallback = value == true;
                        _command = null;
                      }),
              ),
            ),
        ],
        if (_canAdjust && _editingFx) ...[
          const SizedBox(height: 12),
          TextFormField(
            key: const ValueKey('cancellation-fx-rate'),
            controller: _manualFxRate,
            enabled: !_busy,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textInputAction: TextInputAction.done,
            decoration: InputDecoration(
              labelText: t('fixedRate'),
              border: const OutlineInputBorder(),
              errorText: _fxError,
              errorMaxLines: 6,
            ),
            onChanged: (_) {
              if (_fxError != null) setState(() => _fxError = null);
            },
            onFieldSubmitted: (_) => _applyFx(),
          ),
          const SizedBox(height: 4),
          Text(t('manualFxHint'), style: theme.textTheme.bodyMedium),
        ],
        Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (_canAdjust && !_editingFx)
              TextButton.icon(
                key: const ValueKey('cancellation-fx-edit'),
                onPressed: _busy || _calculating
                    ? null
                    : () {
                        _manualFxRate.text = _editableAmount(
                          usable ? fx['rate'] : null,
                        );
                        setState(() => _editingFx = true);
                      },
                icon: const Icon(Icons.edit_outlined, size: 18),
                label: Text(t('editFx')),
              ),
            if (_canAdjust && _editingFx) ...[
              FilledButton.tonal(
                key: const ValueKey('cancellation-fx-apply'),
                onPressed: _busy || _calculating ? null : _applyFx,
                child: Text(t('applyFx')),
              ),
              TextButton(
                key: const ValueKey('cancellation-fx-discard'),
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        _editingFx = false;
                        _fxError = null;
                      }),
                child: Text(t('discardFx')),
              ),
            ],
            if (_canAdjust && !_editingFx && _appliedFxRate != null)
              TextButton(
                key: const ValueKey('cancellation-fx-reset'),
                onPressed: _busy || _calculating
                    ? null
                    : () => _calculate(fxChange: (rate: null)),
                child: Text(
                  t(
                    widget.caseId != null && !_recalculate
                        ? 'resetFrozenFx'
                        : 'resetFx',
                  ),
                ),
              ),
            if (!_stale &&
                !_editingFx &&
                !frozen &&
                requestedOn is String &&
                const {
                  'missing',
                  'fallback',
                  'unpublished',
                  'previous',
                }.contains(mode))
              IconButton(
                key: const ValueKey('cancellation-fx-recheck'),
                tooltip: t('tryRate'),
                onPressed: _busy || _calculating
                    ? null
                    : () => _calculate(recheckFixing: requestedOn),
                icon: _checkingFixing
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh, size: 18),
              ),
            if (_checkingFixing)
              Semantics(liveRegion: true, child: Text(t('checkingFixing'))),
          ],
        ),
        if (_busy && _editingFx)
          Semantics(liveRegion: true, child: Text(t('calculating'))),
        if (_fixingFeedback case final feedback?)
          Semantics(
            liveRegion: true,
            child: Text(t(feedback), style: theme.textTheme.bodyMedium),
          ),
      ],
    );
  }

  Widget _breakdown(CancellationData preview) {
    final balance = preview['confirmedBalance'] as num?;
    final prices = (preview['prices'] as List? ?? []).cast<Map>();
    final onSiteCharges = (preview['onSiteCharges'] as List? ?? [])
        .whereType<Map>()
        .toList();
    final convertedPrices = {
      for (final entry
          in (preview['fxConversions'] as List? ?? []).whereType<Map>())
        entry['fromCurrency']: entry['toAmount'],
    };
    final band = preview['band'] as Map?;
    final basis = preview['basis'] == 'gross' ? 'gross' : 'net';
    final tickets = preview['ticketIds'] as List? ?? widget.ticketIds;
    final pending = (preview['pending'] as num? ?? 0) > 0;
    final adjusted = _adjustment(preview) != null;
    final surcharge = preview['surchargeTotal'] as num?;
    final basisAmount = preview['calculationBasisAmount'];
    final basisLabel = basisAmount != null
        ? _money(basisAmount)
        : onSiteCharges.isEmpty && prices.length == 1
        ? _money(prices.single[basis], prices.single['currency'])
        : null;
    final theme = Theme.of(context);
    final showPrices =
        prices.length > 1 ||
        prices.any(
          (price) =>
              (price['discount'] as num? ?? 0) != 0 ||
              price['currency'] != preview['currency'] ||
              band?['method'] != 'percent',
        );
    final formula = switch (band?['method']) {
      'percent' when basisLabel != null =>
        "${formatExactDisplayNumber(band!['value'].toString(), locale: _locale)}${t('percentSign')} × $basisLabel",
      'fixed' when band?['per'] == 'ticket' && tickets != null =>
        "${_money(band!['value'], band['currency'])} × ${tickets.length}",
      _ => null,
    };

    String basisComponent(Object? amount, Object? currency, Object? converted) {
      final original = _money(amount, currency);
      return converted != null && currency != preview['currency']
          ? '$original → ${_money(converted)}'
          : original;
    }

    Widget step(String sign, String label, String value, {bool total = false}) {
      final style = total
          ? theme.textTheme.titleMedium
          : theme.textTheme.bodyMedium;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 30,
              child: Text(sign, style: theme.textTheme.titleMedium),
            ),
            Expanded(
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                spacing: 12,
                runSpacing: 4,
                children: [
                  Text(t(label), style: style),
                  Text(
                    value,
                    style: style?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Column(
      key: const ValueKey('cancellation-breakdown'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(t('breakdown'), style: theme.textTheme.titleSmall),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerLow,
            border: Border.all(color: theme.colorScheme.outlineVariant),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (onSiteCharges.isNotEmpty)
                for (final price in prices)
                  _label(
                    basis,
                    basisComponent(
                      price[basis],
                      price['currency'],
                      convertedPrices[price['currency']],
                    ),
                  ),
              for (final charge in onSiteCharges)
                _label(
                  'onSiteFeeBasis',
                  basisComponent(
                    charge['amount'],
                    charge['currency'],
                    charge['convertedAmount'],
                  ),
                ),
              if (onSiteCharges.isNotEmpty && basisAmount != null) ...[
                _label('basis', _money(basisAmount)),
                const Divider(height: 16),
              ],
              if (formula != null)
                Text(
                  formula,
                  key: const ValueKey('cancellation-formula'),
                  style: theme.textTheme.titleMedium,
                ),
              if (surcharge != null && surcharge > 0)
                step('+', 'surcharge', _money(surcharge))
              else if (surcharge == null)
                for (final charge
                    in (preview['surcharges'] as List? ?? []).cast<Map>())
                  step(
                    '+',
                    'surcharge',
                    _money(charge['amount'], charge['currency']),
                  ),
              if (adjusted && preview['fee'] != null)
                step('=', 'policyFee', _money(preview['fee'])),
              if (balance != null)
                step(
                  formula != null && !adjusted ? '=' : '',
                  adjusted ? 'adjustedFee' : 'fee',
                  _money(preview['confirmedFee']),
                ),
              if (preview['paid'] != null)
                step('−', 'appliedPayment', _money(preview['paid'])),
              if ((preview['returned'] as num? ?? 0) > 0)
                step('+', 'priorRefunds', _money(preview['returned'])),
              if (balance != null) ...[
                const Divider(height: 16),
                step(
                  '=',
                  balance == 0 ? 'difference' : _directionKey(preview, balance),
                  _money(balance),
                  total: true,
                ),
              ],
            ],
          ),
        ),
        if (preview['balance'] case final num original
            when balance != null && original != balance)
          _label(
            'proposal',
            original == 0
                ? t('even')
                : '${t(original > 0 ? 'customerDue' : 'refund')} ${_money(original.abs())}',
          ),
        if (pending) _label('pending', _money(preview['pending'])),
        if (pending && balance != null && balance < 0)
          _label('available', _money(preview['availableRefund'])),
        if (showPrices)
          Material(
            type: MaterialType.transparency,
            child: ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text(t('priceDetail')),
              children: [
                for (final price in prices) ...[
                  _label('gross', _money(price['gross'], price['currency'])),
                  if ((price['discount'] as num? ?? 0) != 0)
                    _label(
                      'discount',
                      '− ${_money(price['discount'], price['currency'])}',
                    ),
                  _label('net', _money(price['net'], price['currency'])),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Future<void> _recordCash() async {
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          CancellationReceiptDialog(api: widget.api, order: widget.order),
    );
    if (!mounted || saved != true) return;
    // A new movement invalidates the signed balance and allocation approval.
    _allocationConfirmed = false;
    _frozenInput = null;
    if (_editingBalance || (_adjust == 'balance' && _amountEdited)) {
      _resetAmount(_preview!);
      return;
    }
    _edit();
    await _calculate();
  }

  Widget _editMoney(CancellationData preview) {
    final currency = preview['currency'] as String;
    final movements = (preview['allocationCandidates'] as List? ?? [])
        .cast<Map>();
    final allocate =
        preview['automaticAllocation'] != true && movements.isNotEmpty;
    return ExpansionTile(
      key: const ValueKey('cancellation-adjust'),
      controller: _adjustments,
      expansionAnimationStyle: AnimationStyle.noAnimation,
      title: Text(t('adjust')),
      initiallyExpanded:
          _amountEdited ||
          _surcharge.text.isNotEmpty ||
          const {'review', 'review_allocation'}.contains(preview['status']),
      childrenPadding: const EdgeInsets.symmetric(vertical: 12),
      tilePadding: EdgeInsets.zero,
      maintainState: true,
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton(
            onPressed: _busy || _calculating || _editingFx ? null : _recordCash,
            child: Text(t('recordCash')),
          ),
        ),
        if (allocate) ...[
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Text(t('allocateHelp'), key: _allocationStart),
          ),
          for (final movement in movements)
            TextFormField(
              key: ValueKey(movement['id']),
              enabled: !_busy,
              controller: _allocationInputs.putIfAbsent(
                movement['id'] as int,
                TextEditingController.new,
              ),
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(
                labelText:
                    '#${movement['id']} · ${_money(movement['available'], movement['currency'])}',
              ),
              onChanged: (_) => _edit(),
              validator: _price,
            ),
          TextFormField(
            controller: _allocationEvidence,
            enabled: !_busy,
            maxLength: 1000,
            decoration: InputDecoration(labelText: t('allocationEvidence')),
            onChanged: (_) => _edit(),
            validator: (value) =>
                _allocationInputs.values.any(
                      (c) => (num.tryParse(_wire(c)) ?? 0) > 0,
                    ) &&
                    (value ?? '').trim().isEmpty
                ? t('required')
                : null,
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(t('allocationConfirmed')),
            value: _allocationConfirmed,
            onChanged: _busy
                ? null
                : (value) {
                    _allocationConfirmed = value == true;
                    _edit();
                  },
          ),
        ],
        if (widget.caseId != null)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: _recalculate,
            title: Text(t('revisionRecalculate')),
            onChanged: _busy
                ? null
                : (value) {
                    _recalculate = value;
                    _edit();
                  },
          ),
        if (!_editingBalance) ...[
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Text(
              t('adjustField'),
              style: Theme.of(context).textTheme.labelLarge,
            ),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            key: const ValueKey('cancellation-mode'),
            initialValue: _adjust,
            isExpanded: true,
            isDense: false,
            itemHeight: null,
            decoration: const InputDecoration(
              contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              border: OutlineInputBorder(),
            ),
            items: [
              DropdownMenuItem(value: 'fee', child: Text(t('fee'))),
              DropdownMenuItem(
                value: 'balance',
                child: Text(t('adjustBalance')),
              ),
            ],
            onChanged: _busy
                ? null
                : (value) {
                    if (value == null || value == _adjust) return;
                    final removedOverride = _amountEdited;
                    setState(() {
                      _adjust = value;
                      _amountEdited = false;
                      _prefillAmount(preview);
                    });
                    if (removedOverride) _edit();
                  },
          ),
          const SizedBox(height: 12),
          TextFormField(
            key: const ValueKey('cancellation-amount'),
            focusNode: _amountFocus,
            controller: _amount,
            enabled: !_busy,
            keyboardType: const TextInputType.numberWithOptions(
              decimal: true,
              signed: true,
            ),
            decoration: InputDecoration(
              labelText: t(_adjust == 'fee' ? 'fee' : 'adjustBalance'),
              suffixText: currency,
              border: const OutlineInputBorder(),
              helperText: _adjust == 'balance' ? t('amountHelp') : null,
              helperMaxLines: 5,
            ),
            validator: (value) {
              if (!_amountEdited) return null;
              if ((value ?? '').trim().isEmpty) return t('required');
              return _price(value, signed: _adjust == 'balance');
            },
            onChanged: (_) {
              _amountEdited = true;
              _edit();
            },
          ),
          if (_amountEdited)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton.icon(
                key: const ValueKey('cancellation-reset'),
                icon: const Icon(Icons.restore),
                label: Text(t('resetAmount')),
                onPressed: _busy ? null : () => _resetAmount(preview),
              ),
            ),
        ],
        TextFormField(
          controller: _note,
          enabled: !_busy,
          maxLength: 2000,
          decoration: InputDecoration(labelText: t('note')),
          onChanged: (_) => _edit(),
        ),
        TextFormField(
          controller: _surcharge,
          enabled: !_busy,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(labelText: t('surcharge')),
          validator: _price,
          onChanged: (_) => _edit(),
        ),
        DropdownButtonFormField<String>(
          isExpanded: true,
          initialValue: _surchargeCurrency,
          decoration: InputDecoration(labelText: t('currency')),
          items: const [
            DropdownMenuItem(value: 'CZK', child: Text('CZK')),
            DropdownMenuItem(value: 'EUR', child: Text('EUR')),
          ],
          onChanged: _busy
              ? null
              : (value) {
                  _surchargeCurrency = value!;
                  _edit();
                },
        ),
        if (_surcharge.text.isNotEmpty)
          TextFormField(
            controller: _surchargeEvidence,
            enabled: !_busy,
            maxLength: 500,
            decoration: InputDecoration(labelText: t('surchargeEvidence')),
            validator: (value) =>
                (value ?? '').trim().isEmpty ? t('required') : null,
            onChanged: (_) => _edit(),
          ),
      ],
    );
  }

  Future<CancellationData?> _loadEmail(
    CancellationData preview,
    CancellationData input,
  ) async {
    try {
      return await widget.api.previewEmail(
        widget.order,
        input,
        preview['fingerprint'] as String,
        caseId: widget.caseId,
      );
    } on Exception {
      return null;
    }
  }

  Future<void> _reviewAndConfirm(String confirmLabel) async {
    final preview = _preview;
    final input = _frozenInput;
    if (_busy || _stale || _editingFx || preview == null || input == null) {
      return;
    }
    final revision = _previewRevision;
    final email = _emailPreview ??= _loadEmail(preview, input);
    final outcome = await showDialog<bool>(
      context: context,
      builder: (dialog) => FutureBuilder<CancellationData?>(
        future: email,
        builder: (_, snapshot) {
          final loading = snapshot.connectionState != ConnectionState.done;
          final message = snapshot.data;
          final hasRecipient = message != null && message['skipped'] != true;
          return AppAlertDialog(
            title: Text(
              t(message?['skipped'] == true ? 'reviewCancellation' : 'email'),
            ),
            onClose: () => Navigator.pop(dialog),
            scrollable: true,
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 16,
            ),
            content: SizedBox(
              width: 640,
              child: loading
                  ? const LinearProgressIndicator()
                  : _email(preview, message),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: Text(t('back')),
              ),
              if (!loading && message == null)
                FilledButton(
                  onPressed: () => Navigator.pop(dialog, false),
                  child: Text(t('retryEmail')),
                )
              else if (message != null)
                FilledButton(
                  key: const ValueKey('cancellation-confirm'),
                  onPressed: () => Navigator.pop(dialog, true),
                  child: Text(
                    t(
                      hasRecipient &&
                              preview['invoiceWaitsForAccounting'] != true
                          ? 'confirmSendEmail'
                          : confirmLabel,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
    if (!mounted || outcome == null || revision != _previewRevision) return;
    if (outcome) {
      await _confirm();
    } else {
      await _calculate(refreshRate: false);
    }
  }

  String _invoiceReviewKey(CancellationData preview) =>
      (preview['paid'] as num? ?? 0) > 0
      ? 'invoiceReviewPaid'
      : 'invoiceReview';

  Widget _email(CancellationData preview, CancellationData? message) {
    final theme = Theme.of(context);
    final inlineImages = emailPreviewInlinePngs(
      message?['inlineImages'] as List? ?? const [],
    );
    return Column(
      key: const ValueKey('cancellation-email'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (preview['invoiceWaitsForAccounting'] == true)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(t(_invoiceReviewKey(preview))),
          ),
        if (widget.caseId == null && preview['status'] != 'calculated') ...[
          Text(
            t(
              _simulationOnly
                  ? 'modelHelp'
                  : preview['full'] == false
                  ? 'deferPartialEmailHelp'
                  : 'deferEmailHelp',
            ),
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 12),
        ],
        if (message == null)
          Text(t('emailUnavailable'))
        else if (message['skipped'] == true)
          Text(t('emailMissingRecipient'))
        else ...[
          if (message['pendingReference'] == true)
            Text(t('paymentReference'))
          else if ((preview['confirmedBalance'] as num? ?? 0) > 0 &&
              preview['directionBlocked'] != true &&
              preview['invoiceReview'] != true)
            Text(
              t(
                preview['collectionAmount'] == null
                    ? 'emailNoAmount'
                    : 'emailNoAccount',
              ),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          if (inlineImages.isNotEmpty) Text(t('paymentQrPreview')),
          if (message['pendingInvoice'] == true)
            Text(t('pendingInvoiceAttachment')),
          const SizedBox(height: 8),
          EmailPreviewVariants(
            html: EmailReceivedMessage(
              maxWidth: 680,
              subject: message['subject'] as String,
              senderAddress: message['from'] as String,
              recipientLabel: message['to'] as String,
              html: message['html'] as String,
              imageBytesResolver: (source) => inlineImages[source],
              allowedRemoteImageSources: EmailAuthoringContext(
                senderAddress: '',
                wrapperHtml: message['wrapper'] as String?,
              ).bannerImageSources,
              preserveMessageColors: true,
            ),
          ),
        ],
      ],
    );
  }

  Widget _cancellationFields({required bool sideBySide}) {
    final reason = DropdownButtonFormField<String>(
      initialValue: _reason,
      isExpanded: true,
      isDense: false,
      itemHeight: null,
      decoration: InputDecoration(
        labelText: t('reason'),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        border: const OutlineInputBorder(),
      ),
      items: _reasons
          .map(
            (key) => DropdownMenuItem(
              value: key,
              child: Text(
                CancellationStrings.reasonLabel(
                  context,
                  key,
                  labels: widget.capabilities['reasonLabels'] as Map?,
                ),
              ),
            ),
          )
          .toList(),
      onChanged: _busy
          ? null
          : (value) {
              _reason = value!;
              _edit();
            },
    );
    final effectiveDate = ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(t('effectiveAt')),
      subtitle: Text(DateFormat.yMd(_locale).add_jm().format(_effective)),
      onTap: _busy ? null : _pickEffective,
      trailing: const Icon(Icons.calendar_today_outlined),
    );
    if (!sideBySide) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [reason, effectiveDate],
      );
    }
    return Row(
      children: [
        Expanded(child: reason),
        const SizedBox(width: 24),
        Expanded(child: effectiveDate),
      ],
    );
  }

  ({String label, VoidCallback open})? _settlementStep(
    CancellationData? preview,
  ) {
    if (preview == null || _simulationOnly) return null;

    void reveal(BuildContext? Function() target, {bool expand = false}) {
      if (expand) _adjustments.expand();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final field = target();
        if (field != null) {
          Scrollable.ensureVisible(field, alignment: 0.25);
        }
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }

    return switch (preview['status']) {
      'review' when _canAdjust && preview['paid'] != null && !_editingBalance =>
        (
          label: 'enterAmount',
          open: () => reveal(() {
            _amountFocus.requestFocus();
            return _amountFocus.context;
          }, expand: true),
        ),
      'review_allocation'
          when _canAdjust &&
              preview['automaticAllocation'] != true &&
              (preview['allocationCandidates'] as List?)?.isNotEmpty == true =>
        (
          label: 'assignPayments',
          open: () =>
              reveal(() => _allocationStart.currentContext, expand: true),
        ),
      'waiting_rate' when preview['fx'] != null => (
        label: 'settlementExchangeRate',
        open: () => reveal(() => _rateStart.currentContext),
      ),
      _ => null,
    };
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    final fx = preview?['fx'] as Map?;
    final fallback =
        preview?['status'] == 'calculated' && fx?['mode'] == 'fallback';
    final close = _busy ? null : () => Navigator.pop(context, false);
    final full = preview?['full'] as bool? ?? widget.ticketIds == null;
    final count = (preview?['ticketIds'] as List? ?? widget.ticketIds)?.length;
    final scopeTitle = widget.caseId != null
        ? 'settlementRevision'
        : full
        ? 'wholeCancellation'
        : 'selectedPlaces';
    final settlementStep = _settlementStep(preview);
    final confirmLabel = widget.caseId != null
        ? 'saveRevision'
        : preview?['status'] != 'calculated'
        ? 'defer'
        : full
        ? 'cancelBooking'
        : 'cancelPlaces';
    final media = MediaQuery.of(context);
    final inlineActions =
        media.size.height - media.viewInsets.bottom < 420 ||
        media.textScaler.scale(16) > 24;
    final actions = [
      TextButton(onPressed: close, child: Text(t('cancel'))),
      if (!_stale &&
          widget.caseId == null &&
          preview != null &&
          preview['status'] != 'calculated')
        TextButton(
          onPressed: _busy || _editingFx ? null : _saveReview,
          child: Text(t('saveReview')),
        ),
      if (_stale || preview == null)
        FilledButton(
          key: const ValueKey('cancellation-check'),
          onPressed: _busy || _calculating || _editingFx ? null : _calculate,
          child: Text(t('check')),
        )
      else if (preview['status'] != 'calculated' && !_simulationOnly) ...[
        TextButton(
          key: const ValueKey('cancellation-email-review'),
          onPressed: _busy || _editingFx
              ? null
              : () => _reviewAndConfirm(confirmLabel),
          child: Text(t(confirmLabel), textAlign: TextAlign.center),
        ),
        if (settlementStep != null)
          FilledButton(
            key: const ValueKey('cancellation-settle'),
            onPressed: _busy || _editingFx ? null : settlementStep.open,
            child: Text(t(settlementStep.label), textAlign: TextAlign.center),
          ),
      ] else
        FilledButton(
          key: const ValueKey('cancellation-email-review'),
          onPressed: _busy || _editingFx || (fallback && !_acceptFallback)
              ? null
              : () => _reviewAndConfirm(confirmLabel),
          child: Text(t('continueToEmail'), textAlign: TextAlign.center),
        ),
    ];
    return PopScope(
      canPop: !_busy,
      child: _reviewFrame(
        context,
        title: t(scopeTitle),
        close: close,
        content: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 12,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    widget.orderLabel ?? '#${widget.order}',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  if (widget.caseId != null || count != null)
                    Text(
                      [
                        if (widget.caseId != null)
                          t(full ? 'wholeBooking' : 'selectedPlaces'),
                        if (count != null)
                          CancellationStrings.places(context, count),
                      ].join(' · '),
                      key: const ValueKey('cancellation-scope'),
                    ),
                ],
              ),
              if (widget.caseId == null) ...[
                const SizedBox(height: 16),
                _cancellationFields(
                  sideBySide:
                      media.size.width >= 640 &&
                      media.textScaler.scale(16) <= 21,
                ),
                const SizedBox(height: 12),
              ] else
                const SizedBox(height: 12),
              if (widget.caseId == null && !full)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(t('partialCancellationScope')),
                ),
              if ((_busy || _calculating) && !_checkingFixing)
                const LinearProgressIndicator(),
              if (_changedReview && !_stale)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    t('updated'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              _summary(preview),
              if (preview != null && _canAdjust) _editMoney(preview),
              if (inlineActions) AppDialogActions(actions: actions),
            ],
          ),
        ),
        actions: inlineActions ? null : actions,
      ),
    );
  }
}
