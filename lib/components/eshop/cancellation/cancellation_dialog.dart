import 'package:festapp_core/formatting.dart';
import 'package:fstapp/data_services/client_sync/client_command_identity.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'cancellation_api.dart';
import 'cancellation_strings.dart';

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
  }) async =>
      await showDialog<bool>(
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
      ) ==
      true;

  @override
  State<CancellationDialog> createState() => _CancellationDialogState();
}

class _CancellationDialogState extends State<CancellationDialog> {
  final _form = GlobalKey<FormState>();
  final _amount = TextEditingController();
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
  String _adjust = 'fee';
  String _surchargeCurrency = 'CZK';
  String? _command;
  bool _busy = false;
  bool _stale = true;
  bool _acceptFallback = false;
  bool _allocationConfirmed = false;
  bool _recalculate = false;
  bool _changedReview = false;

  bool get _canAdjust => widget.capabilities['canAdjust'] == true;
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

  String _result(CancellationData data) {
    final balance = (data['confirmedBalance'] as num?);
    if (balance == null) {
      final fx = data['fx'] as Map?;
      if (fx?['mode'] == 'unpublished') return t('unpublishedRate');
      return t(
        data['status'] == 'waiting_rate' ? 'waitingRate' : 'reviewStatus',
      );
    }
    if (balance == 0) return t('even');
    if (balance > 0) {
      return '${t('customerDue')} ${_money(data['collectionAmount'] ?? balance, data['collectionAmount'] == null ? data['currency'] : data['collectionCurrency'])}';
    }
    return '${t('refund')} ${_money(balance.abs(), data['currency'])}';
  }

  @override
  void initState() {
    super.initState();
    if (widget.reviewDraft case final input?) {
      _effective = DateTime.parse(input['effectiveAt'] as String).toLocal();
      final reason = input['reason'] as String?;
      if (reason != null && _reasons.contains(reason)) _reason = reason;
      _allocationConfirmed = input['allocationConfirmed'] == true;
      _allocationEvidence.text = input['allocationEvidence']?.toString() ?? '';
      if (input['allocations'] case final Map allocations) {
        for (final entry in allocations.entries) {
          _allocationInputs[int.parse(entry.key.toString())] =
              TextEditingController(text: entry.value.toString());
        }
      }
      _adjust = input.containsKey('balance') ? 'balance' : 'fee';
      _amount.text = input[_adjust]?.toString() ?? '';
      _note.text = input['note']?.toString() ?? '';
      if (input['surcharges'] case final List charges when charges.isNotEmpty) {
        final first = charges.first as Map;
        _surcharge.text = first['amount'].toString();
        _surchargeCurrency = first['currency'] as String;
        _surchargeEvidence.text = first['evidence'].toString();
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _calculate();
    });
  }

  @override
  void dispose() {
    for (final controller in [
      _amount,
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
    _stale = true;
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

  String _wire(TextEditingController field) =>
      field.text.trim().replaceAll(',', '.');

  CancellationData _input() {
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
      if (_amount.text.trim().isNotEmpty) _adjust: _wire(_amount),
      if (_note.text.trim().isNotEmpty) 'note': _note.text.trim(),
      if (_recalculate) 'recalculate': true,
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

  Future<void> _calculate({bool refreshRate = true}) async {
    if (_busy || _form.currentState?.validate() == false) return;
    final input = _input();
    setState(() {
      _busy = true;
      _acceptFallback = false;
    });
    final result = await ExceptionHandler.guard(
      context,
      showAsDialog: true,
      futureFunction: () async {
        final first = await widget.api.preview(
          widget.order,
          input,
          caseId: widget.caseId,
        );
        final fx = first['fx'] as Map?;
        if (refreshRate &&
            fx?['requestedOn'] is String &&
            fx?['mode'] != 'exact' &&
            fx?['mode'] != 'unpublished') {
          try {
            await widget.api.checkFixing(fx!['requestedOn'] as String);
          } on FunctionException {
            return first;
          }
          return widget.api.preview(widget.order, input, caseId: widget.caseId);
        }
        return first;
      },
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (result != null) {
        _preview = result;
        _stale = false;
        _command = null;
        _frozenInput = input;
        if (_surcharge.text.isEmpty) {
          _surchargeCurrency = result['currency'] as String;
        }
      }
    });
  }

  Future<void> _saveReview() async {
    final preview = _preview;
    if (_busy || _stale || preview == null) return;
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
    if (_busy || _stale || preview == null) return;
    final request = {
      ..._frozenInput!,
      if (preview['status'] != 'calculated') 'defer': true,
      if (_acceptFallback) 'acceptFallback': true,
    };
    final command = _command ??= ClientCommandIdentity.newCommandId();
    setState(() => _busy = true);
    var changed = false;
    final confirmed = await ExceptionHandler.guard(
      context,
      showAsDialog: true,
      futureFunction: () async {
        try {
          await widget.api.confirm(
            widget.order,
            request,
            preview['fingerprint'] as String,
            command,
            caseId: widget.caseId,
          );
          return true;
        } on PostgrestException catch (error) {
          if (error.message != 'CANCELLATION_PREVIEW_CHANGED') rethrow;
          changed = true;
          return false;
        }
      },
    );
    if (!mounted) return;
    if (confirmed == true) {
      Navigator.pop(context, true);
      return;
    }
    setState(() {
      _busy = false;
      _changedReview = changed;
    });
    if (changed) await _calculate();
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
    _edit();
  }

  Widget _label(String key, String value) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: Text('${t(key)}  $value'),
  );

  Widget _breakdown(CancellationData preview) {
    final fx = preview['fx'] as Map?;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 8),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      title: Text(t('breakdown')),
      children: [
        _label('days', preview['days'].toString()),
        if (preview['basis'] case final String basis) _label('basis', t(basis)),
        for (final price in (preview['prices'] as List? ?? []).cast<Map>()) ...[
          _label('gross', _money(price['gross'], price['currency'])),
          _label('discount', _money(price['discount'], price['currency'])),
          _label('net', _money(price['net'], price['currency'])),
        ],
        _label('fee', _money(preview['confirmedFee'])),
        _label('paid', _money(preview['paid'])),
        _label('returned', _money(preview['returned'])),
        _label('pending', _money(preview['pending'])),
        _label('available', _money(preview['availableRefund'])),
        if (preview['balance'] != preview['confirmedBalance'])
          _label('proposal', _money(preview['balance'])),
        if (fx != null) ...[
          _label('requestedFixing', _date(fx['requestedOn'])),
          if (fx['fixingOn'] != null) ...[
            _label('usedFixing', _date(fx['fixingOn'])),
            _label('age', '${fx['ageDays']}'),
            _label(
              'rate',
              '${_money(fx['rate'], 'CZK')} / ${fx['units']} EUR · ${fx['source']}',
            ),
          ],
        ],
      ],
    );
  }

  Widget _editMoney(CancellationData preview) {
    final currency = preview['currency'] as String;
    final movements = (preview['allocationCandidates'] as List? ?? [])
        .cast<Map>();
    final allocate =
        preview['automaticAllocation'] != true && movements.isNotEmpty;
    return ExpansionTile(
      title: Text(t('adjust')),
      tilePadding: EdgeInsets.zero,
      maintainState: true,
      children: [
        if (allocate) ...[
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Text(t('allocateHelp')),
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
            title: Text(t('check')),
            onChanged: _busy
                ? null
                : (value) {
                    _recalculate = value;
                    _edit();
                  },
          ),
        DropdownButtonFormField<String>(
          initialValue: _adjust,
          isExpanded: true,
          decoration: InputDecoration(labelText: t('adjust')),
          items: [
            DropdownMenuItem(
              value: 'fee',
              child: Text(t('fee'), overflow: TextOverflow.ellipsis),
            ),
            DropdownMenuItem(
              value: 'balance',
              child: Text(t('balanceEdit'), overflow: TextOverflow.ellipsis),
            ),
          ],
          onChanged: _busy
              ? null
              : (value) {
                  _adjust = value!;
                  _edit();
                },
        ),
        TextFormField(
          controller: _amount,
          enabled: !_busy,
          keyboardType: const TextInputType.numberWithOptions(
            decimal: true,
            signed: true,
          ),
          decoration: InputDecoration(labelText: '${t('value')} ($currency)'),
          validator: (value) => _price(value, signed: _adjust == 'balance'),
          onChanged: (_) => _edit(),
        ),
        TextFormField(
          controller: _note,
          enabled: !_busy,
          maxLength: 2000,
          decoration: InputDecoration(labelText: t('note')),
          onChanged: (_) => _edit(),
        ),
        Row(
          children: [
            Expanded(
              child: TextFormField(
                controller: _surcharge,
                enabled: !_busy,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(labelText: t('surcharge')),
                validator: _price,
                onChanged: (_) => _edit(),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 92,
              child: DropdownButtonFormField<String>(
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
            ),
          ],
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

  Widget _email(CancellationData preview) {
    final balance = preview['confirmedBalance'];
    final showSettlement =
        balance != null &&
        !(balance == 0 &&
            preview['confirmedFee'] == 0 &&
            preview['paid'] == 0 &&
            preview['returned'] == 0 &&
            preview['pending'] == 0);
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: Text(t('email')),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (preview['full'] != true) ...[
          _label('count', '${(preview['ticketIds'] as List).length}'),
          Text(t('emailPartial')),
        ] else
          Text(t('emailCancelled')),
        if (showSettlement)
          if (preview['directionBlocked'] == true)
            Text(t('emailPending'))
          else ...[
            Text(_result(preview)),
            if (balance != 0) _label('due', _date(preview['dueOn'])),
            if (preview['collectionAmount'] != null)
              if (preview['collectionAccount'] != null)
                _label('emailAccount', preview['collectionAccount'] as String)
              else
                Text(t('emailNoAccount')),
          ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    final fx = preview?['fx'] as Map?;
    final fallback =
        preview?['status'] == 'calculated' && fx?['mode'] == 'fallback';
    final close = _busy ? null : () => Navigator.pop(context, false);
    final confirmLabel = widget.caseId != null
        ? 'saveRevision'
        : preview?['status'] == 'calculated'
        ? 'confirm'
        : 'defer';
    return PopScope(
      canPop: !_busy,
      child: AppAlertDialog(
        title: Text(
          widget.orderLabel == null
              ? t('settlement')
              : '${t('settlement')} · ${widget.orderLabel}',
        ),
        onClose: close,
        dismissible: !_busy,
        scrollable: true,
        content: SizedBox(
          width: 570,
          child: Form(
            key: _form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.caseId == null) ...[
                  DropdownButtonFormField<String>(
                    initialValue: _reason,
                    isExpanded: true,
                    decoration: InputDecoration(labelText: t('reason')),
                    items: _reasons
                        .map(
                          (key) => DropdownMenuItem(
                            value: key,
                            child: Text(
                              const [
                                    'withdrawal',
                                    'nonpayment',
                                    'organizer',
                                    'extraordinary',
                                    'no_show',
                                    'other',
                                  ].contains(key)
                                  ? t(key)
                                  : key,
                              overflow: TextOverflow.ellipsis,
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
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(t('effectiveAt')),
                    subtitle: Text(
                      DateFormat.yMd(_locale).add_jm().format(_effective),
                    ),
                    onTap: _busy ? null : _pickEffective,
                    trailing: const Icon(Icons.calendar_today_outlined),
                  ),
                ],
                if (_busy) const LinearProgressIndicator(),
                if (_changedReview) Text(t('updated')),
                if (preview != null) ...[
                  const SizedBox(height: 12),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      _result(preview),
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  _breakdown(preview),
                  if (_canAdjust) _editMoney(preview),
                  _email(preview),
                  if (fallback) ...[
                    _label('requestedFixing', _date(fx!['requestedOn'])),
                    _label('usedFixing', _date(fx['fixingOn'])),
                    _label('age', '${fx['ageDays']}'),
                    _label(
                      'rate',
                      '${_money(fx['rate'], 'CZK')} / ${fx['units']} EUR',
                    ),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      value: _acceptFallback,
                      title: Text(t('acceptFixing')),
                      onChanged: _busy || _stale
                          ? null
                          : (value) => setState(() {
                              _acceptFallback = value == true;
                              _command = null;
                            }),
                    ),
                  ],
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: close, child: Text(t('cancel'))),
          if (_stale || preview == null)
            FilledButton(
              onPressed: _busy ? null : _calculate,
              child: Text(t('check')),
            )
          else ...[
            if (widget.caseId == null && preview['status'] != 'calculated')
              TextButton(
                onPressed: _busy ? null : _saveReview,
                child: Text(t('saveReview')),
              ),
            if (const {
              'missing',
              'fallback',
              'unpublished',
            }.contains(fx?['mode']))
              TextButton(
                onPressed: _busy ? null : _calculate,
                child: Text(t('tryRate')),
              ),
            FilledButton(
              onPressed: _busy || (fallback && !_acceptFallback)
                  ? null
                  : _confirm,
              child: Text(t(confirmLabel)),
            ),
          ],
        ],
      ),
    );
  }
}
